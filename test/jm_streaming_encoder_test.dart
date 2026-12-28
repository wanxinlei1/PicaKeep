import 'dart:io' as io;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/foundation/image_loader/jm_streaming_encoder.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';

class _CollectSink implements Sink<List<int>> {
  // copy: true because the PNG path reuses its pending IDAT buffer; a real
  // IOSink consumes each chunk synchronously.
  final _builder = BytesBuilder(copy: true);

  @override
  void add(List<int> data) => _builder.add(data);

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

Uint8List _noise(int width, int height) {
  final bytes = Uint8List(width * height * 4);
  var state = 0x5a17beef;
  for (var i = 0; i < bytes.length; ++i) {
    state = (state ^ (state << 13)) & 0xffffffff;
    state = (state ^ (state >>> 17)) & 0xffffffff;
    state = (state ^ (state << 5)) & 0xffffffff;
    bytes[i] = state & 255;
  }
  // Include both fully transparent RGB and fractional straight alpha without
  // making the entire noisy alpha plane compressible.
  bytes.setRange(0, 4, const [201, 99, 17, 0]);
  if (bytes.length >= 8) bytes.setRange(4, 8, const [31, 187, 81, 127]);
  if (bytes.length >= 12) bytes[11] = 255;
  return bytes;
}

/// Independent old algorithm: explicit source bands, reversed, per-pixel copy.
/// It intentionally does not use the new row-offset helper or encoder output.
img.Image _legacyRaster(Uint8List rgba, int width, int height, int segments) {
  final source = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: rgba.buffer,
      bytesOffset: rgba.offsetInBytes,
      numChannels: 4,
      order: img.ChannelOrder.rgba);
  final restored = img.Image(width: width, height: height, numChannels: 4);
  final sizes = List<int>.filled(segments, height ~/ segments);
  sizes[sizes.length - 1] += height % segments;
  final starts = <int>[];
  var sourceY = 0;
  for (final size in sizes) {
    starts.add(sourceY);
    sourceY += size;
  }
  var targetY = 0;
  for (var band = sizes.length - 1; band >= 0; --band) {
    for (var row = 0; row < sizes[band]; ++row, ++targetY) {
      for (var x = 0; x < width; ++x) {
        final pixel = source.getPixel(x, starts[band] + row);
        restored.setPixelRgba(x, targetY, pixel.r, pixel.g, pixel.b, pixel.a);
      }
    }
  }
  expect(targetY, height);
  return restored;
}

void _expectAllPixels(img.Image actual, img.Image expected) {
  expect(actual.width, expected.width);
  expect(actual.height, expected.height);
  expect(actual.numChannels, expected.numChannels);
  expect(actual.toUint8List(), orderedEquals(expected.toUint8List()));
}

Uint8List _encode(Uint8List rgba, int width, int height, int segments,
        JmDownloadImageEncoding mode, {int? maximumOutputBytes}) =>
    encodeJmReorderedRgba(rgba,
        width: width,
        height: height,
        segments: segments,
        encoding: mode,
        maximumOutputBytes:
            maximumOutputBytes ?? jmStreamingPngCapacity(width, height));

// Independent bitwise CRC implementation rather than the encoder's archive CRC.
int _crc32(List<int> bytes) {
  var crc = 0xffffffff;
  for (final value in bytes) {
    crc ^= value;
    for (var bit = 0; bit < 8; ++bit) {
      crc = (crc >>> 1) ^ ((crc & 1) == 0 ? 0 : 0xedb88320);
    }
  }
  return (crc ^ 0xffffffff) & 0xffffffff;
}

List<({String type, Uint8List data})> _pngChunks(Uint8List bytes) {
  expect(bytes.take(8), orderedEquals([137, 80, 78, 71, 13, 10, 26, 10]));
  final chunks = <({String type, Uint8List data})>[];
  final view = ByteData.sublistView(bytes);
  var offset = 8;
  while (offset < bytes.length) {
    expect(offset + 12, lessThanOrEqualTo(bytes.length));
    final length = view.getUint32(offset);
    final end = offset + 12 + length;
    expect(end, lessThanOrEqualTo(bytes.length));
    final type = String.fromCharCodes(bytes.sublist(offset + 4, offset + 8));
    final data = Uint8List.sublistView(bytes, offset + 8, end - 4);
    final crc = _crc32(Uint8List.sublistView(bytes, offset + 4, end - 4));
    expect(view.getUint32(end - 4), crc, reason: '$type CRC');
    chunks.add((type: type, data: data));
    offset = end;
  }
  expect(offset, bytes.length);
  expect(chunks.first.type, 'IHDR');
  expect(chunks.last.type, 'IEND');
  expect(chunks.last.data, isEmpty);
  return chunks;
}

({int width, int height, int interval, int scan, List<int> restarts})
    _jpegContract(Uint8List bytes) {
  expect(bytes.take(2), orderedEquals([255, 216]));
  expect(bytes.skip(bytes.length - 2), orderedEquals([255, 217]));
  var offset = 2, width = -1, height = -1, interval = -1, scan = -1;
  final quantizationIds = <int>[];
  while (offset + 4 <= bytes.length) {
    expect(bytes[offset], 255);
    final marker = bytes[offset + 1];
    final length = (bytes[offset + 2] << 8) | bytes[offset + 3];
    expect(length, greaterThanOrEqualTo(2));
    final end = offset + 2 + length;
    expect(end, lessThanOrEqualTo(bytes.length));
    if (marker == 192) {
      height = (bytes[offset + 5] << 8) | bytes[offset + 6];
      width = (bytes[offset + 7] << 8) | bytes[offset + 8];
      expect(bytes[offset + 4], 8);
      expect(bytes[offset + 9], 3);
      expect([
        bytes[offset + 11],
        bytes[offset + 14],
        bytes[offset + 17]
      ], everyElement(17), reason: 'All components remain YUV444');
    } else if (marker == 219) {
      var table = offset + 4;
      while (table < end) {
        quantizationIds.add(bytes[table]);
        expect(bytes[table] >> 4, 0);
        expect(bytes.sublist(table + 1, table + 65), everyElement(1),
            reason: 'Quality 100 quantization values');
        table += 65;
      }
      expect(table, end);
    } else if (marker == 221) {
      expect(length, 4);
      interval = (bytes[offset + 4] << 8) | bytes[offset + 5];
    } else if (marker == 218) {
      scan = end;
      break;
    }
    offset = end;
  }
  expect(quantizationIds, orderedEquals([0, 1]));
  expect(width, greaterThan(0));
  expect(height, greaterThan(0));
  expect(scan, greaterThan(0));
  final restarts = <int>[];
  for (var i = scan; i < bytes.length - 2; ++i) {
    if (bytes[i] != 255) continue;
    final code = bytes[++i];
    if (code == 0) continue; // Entropy byte stuffing.
    expect(code, inInclusiveRange(208, 215));
    restarts.add(code - 208);
  }
  return (
    width: width,
    height: height,
    interval: interval,
    scan: scan,
    restarts: restarts
  );
}

int _firstRestart(Uint8List bytes, int scan) {
  for (var i = scan; i < bytes.length - 2; ++i) {
    if (bytes[i] != 255) continue;
    final marker = bytes[++i];
    if (marker == 0) continue;
    expect(marker, 208);
    return i - 1;
  }
  throw StateError('Fixture JPEG has no restart boundary');
}

// Fixed, opaque fixtures found by the neutral Dart probe. Seed 7's first scan
// has a whole extra FF00 padding byte; seed 12's FF00 contains actual entropy.
Uint8List _entropyTailFixture(int seed) {
  const width = 256, height = 257;
  final source = Uint8List(width * height * 4);
  for (var i = 3; i < source.length; i += 4) {
    source[i] = 255;
  }
  var state = seed;
  for (var i = 0; i < width * 8 * 4; ++i) {
    state = (state ^ (state << 13)) & 0xffffffff;
    state = (state ^ (state >>> 17)) & 0xffffffff;
    state = (state ^ (state << 5)) & 0xffffffff;
    if ((i & 3) != 3) source[i] = state & 255;
  }
  return source;
}

Uint8List _firstStandaloneStrip(Uint8List source) => img.encodeJpg(
    img.Image.fromBytes(
        width: 256,
        height: 8,
        bytes: source.buffer,
        numChannels: 4,
        order: img.ChannelOrder.rgba),
    quality: 100,
    chroma: img.JpegChroma.yuv444);

void _expectTypedCap(Uint8List source, int width, int height, int segments,
    JmDownloadImageEncoding mode, int maximum) {
  final before = Uint8List.fromList(source);
  Uint8List? returned;
  expect(
      () => returned = _encode(source, width, height, segments, mode,
          maximumOutputBytes: maximum),
      throwsA(isA<JmStreamingEncoderLimit>()
          .having((e) => e.reason, 'reason', 'output-capacity')
          .having((e) => e.width, 'width', width)
          .having((e) => e.height, 'height', height)
          .having((e) => e.maximumOutputBytes, 'cap', maximum)
          .having((e) => e.attemptedBytes, 'attempted', greaterThan(maximum))));
  expect(returned, isNull);
  expect(source, orderedEquals(before));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('tiny height keeps all rows in last segment, straight alpha and views',
      () {
    const width = 7, height = 3, segments = 20;
    final packed = Uint8List(width * height * 4 + 16)..fillRange(0, 16, 239);
    final source = Uint8List.sublistView(packed, 11, 11 + width * height * 4);
    source.setAll(0, _noise(width, height));
    final before = Uint8List.fromList(source);
    final encoded = _encode(
        source, width, height, segments, JmDownloadImageEncoding.losslessPng);
    final decoded = img.decodePng(encoded)!;
    _expectAllPixels(decoded, _legacyRaster(source, width, height, segments));
    expect(decoded.toUint8List(), orderedEquals(before));
    expect(decoded.getPixel(0, 0).r, 201);
    expect(decoded.getPixel(0, 0).a, 0);
    expect(source, orderedEquals(before));
    expect(packed.take(11), everyElement(239));
  });

  test('noisy 64x53 PNG preserves every pixel and all last-band remainder rows',
      () {
    const width = 64, height = 53, segments = 10;
    final source = _noise(width, height);
    final before = Uint8List.fromList(source);
    final encoded = _encode(
        source, width, height, segments, JmDownloadImageEncoding.losslessPng);
    _expectAllPixels(img.decodePng(encoded)!,
        _legacyRaster(source, width, height, segments));
    _pngChunks(encoded);
    expect(source, orderedEquals(before));
  });

  test('128x129 PNG spans bounded IDATs with independently valid CRC and Paeth',
      () {
    const width = 128, height = 129, segments = 14;
    final source = _noise(width, height);
    final encoded = _encode(
        source, width, height, segments, JmDownloadImageEncoding.losslessPng);
    final chunks = _pngChunks(encoded);
    final idats = chunks.where((c) => c.type == 'IDAT').toList();
    expect(idats.length, greaterThanOrEqualTo(2));
    expect(idats.map((c) => c.data.length),
        everyElement(inInclusiveRange(1, 64 << 10)));
    final compressed = BytesBuilder(copy: false);
    for (final chunk in idats) {
      compressed.add(chunk.data);
    }
    final filtered = io.ZLibDecoder().convert(compressed.takeBytes());
    expect(filtered.length, (width * 4 + 1) * height);
    for (var y = 0; y < height; ++y) {
      expect(filtered[y * (width * 4 + 1)], 4, reason: 'Paeth row $y');
    }
    _expectAllPixels(img.decodePng(encoded)!,
        _legacyRaster(source, width, height, segments));
  });

  test('classic JPEG stays byte-identical to independent old full encoder', () {
    const width = 17, height = 31, segments = 10;
    final source = _noise(width, height);
    final before = Uint8List.fromList(source);
    expect(useClassicJmJpegEncoder(width, height), isTrue);
    final reference = img.encodeJpg(
        _legacyRaster(source, width, height, segments),
        quality: 100,
        chroma: img.JpegChroma.yuv444);
    final encoded = _encode(
        source, width, height, segments, JmDownloadImageEncoding.legacyJpeg,
        maximumOutputBytes: 64 << 10);
    expect(encoded, orderedEquals(reference));
    _expectAllPixels(img.decodeJpg(encoded)!, img.decodeJpg(reference)!);
    expect(source, orderedEquals(before));
  });

  test('strip JPEG preserves all legacy decoded pixels across edges and tail',
      () {
    const width = 257, height = 273, segments = 10;
    final source = _noise(width, height);
    final before = Uint8List.fromList(source);
    expect(useClassicJmJpegEncoder(width, height), isFalse);
    final reference = img.encodeJpg(
        _legacyRaster(source, width, height, segments),
        quality: 100,
        chroma: img.JpegChroma.yuv444);
    final encoded = _encode(
        source, width, height, segments, JmDownloadImageEncoding.legacyJpeg);
    final contract = _jpegContract(encoded);
    expect(contract.width, width);
    expect(contract.height, height);
    expect(contract.interval, (width + 7) ~/ 8);
    expect(contract.restarts,
        orderedEquals(List.generate((height + 7) ~/ 8 - 1, (i) => i & 7)));
    _expectAllPixels(img.decodeJpg(encoded)!, img.decodeJpg(reference)!);
    expect(source, orderedEquals(before));
  });

  test('skinny <=65536 pixels with >2048 MCUs selects strip JPEG correctly',
      () {
    const width = 3, height = 16385, segments = 20;
    final source = _noise(width, height);
    expect(width * height, lessThanOrEqualTo(65536));
    expect(((width + 7) ~/ 8) * ((height + 7) ~/ 8), greaterThan(2048));
    expect(useClassicJmJpegEncoder(width, height), isFalse);
    final reference = img.encodeJpg(
        _legacyRaster(source, width, height, segments),
        quality: 100,
        chroma: img.JpegChroma.yuv444);
    final encoded = _encode(
        source, width, height, segments, JmDownloadImageEncoding.legacyJpeg,
        maximumOutputBytes: 4 << 20);
    final contract = _jpegContract(encoded);
    expect(contract.width, width);
    expect(contract.height, height);
    expect(contract.interval, 1);
    expect(contract.restarts,
        orderedEquals(List.generate((height + 7) ~/ 8 - 1, (i) => i & 7)));
    _expectAllPixels(img.decodeJpg(encoded)!, img.decodeJpg(reference)!);
  });

  test('JPEG restart boundary removes only proven extra complete FF00 fill',
      () {
    const width = 256, height = 257;
    final source = _entropyTailFixture(7);
    final standalone = _firstStandaloneStrip(source);
    expect(standalone.sublist(standalone.length - 4), [255, 0, 255, 217]);
    final encoded =
        _encode(source, width, height, 1, JmDownloadImageEncoding.legacyJpeg);
    final contract = _jpegContract(encoded);
    final boundary = _firstRestart(encoded, contract.scan);
    expect(encoded.sublist(boundary - 2, boundary),
        standalone.sublist(standalone.length - 6, standalone.length - 4));
    expect(encoded.sublist(boundary - 2, boundary), isNot([255, 0]));
    final reference = img.encodeJpg(_legacyRaster(source, width, height, 1),
        quality: 100, chroma: img.JpegChroma.yuv444);
    _expectAllPixels(img.decodeJpg(encoded)!, img.decodeJpg(reference)!);
  });

  test('JPEG restart boundary preserves legitimate final FF00 entropy byte',
      () {
    const width = 256, height = 257;
    final source = _entropyTailFixture(12);
    final standalone = _firstStandaloneStrip(source);
    expect(standalone.sublist(standalone.length - 4), [255, 0, 255, 217]);
    final encoded =
        _encode(source, width, height, 1, JmDownloadImageEncoding.legacyJpeg);
    final contract = _jpegContract(encoded);
    final boundary = _firstRestart(encoded, contract.scan);
    expect(encoded.sublist(boundary - 2, boundary), [255, 0]);
    final reference = img.encodeJpg(_legacyRaster(source, width, height, 1),
        quality: 100, chroma: img.JpegChroma.yuv444);
    _expectAllPixels(img.decodeJpg(encoded)!, img.decodeJpg(reference)!);
  });

  test(
      'PNG hard output cap throws typed limit without returning partial data',
      () => _expectTypedCap(
          _noise(64, 53), 64, 53, 10, JmDownloadImageEncoding.losslessPng, 33));

  test(
      'classic JPEG hard output cap throws typed limit and preserves source',
      () => _expectTypedCap(
          _noise(17, 31), 17, 31, 10, JmDownloadImageEncoding.legacyJpeg, 32));

  test(
      'strip JPEG hard output cap throws typed limit without returning data',
      () => _expectTypedCap(_noise(257, 273), 257, 273, 10,
          JmDownloadImageEncoding.legacyJpeg, 64));

  test('JPEG rejects a width that would truncate its 16-bit frame header', () {
    const width = 65536, height = 1;
    expect(
        () => _encode(_noise(width, height), width, height, 2,
            JmDownloadImageEncoding.legacyJpeg, maximumOutputBytes: 1024),
        throwsA(isA<JmStreamingEncoderLimit>()
            .having((e) => e.reason, 'reason', 'jpeg-dimensions')
            .having((e) => e.width, 'width', width)
            .having((e) => e.height, 'height', height)));
  });

  Uint8List compressible(int width, int height) {
    final bytes = Uint8List(width * height * 4);
    for (var y = 0; y < height; ++y) {
      for (var x = 0; x < width; ++x) {
        final offset = (y * width + x) * 4;
        bytes[offset] = x & 255;
        bytes[offset + 1] = y & 255;
        bytes[offset + 2] = 40;
        bytes[offset + 3] = 255;
      }
    }
    return bytes;
  }

  test(
      'PNG capacity is the zlib deflateBound hard bound and finish is zero-copy',
      () {
    const width = 600, height = 800;
    final capacity = jmStreamingPngCapacity(width, height);
    // F = 4WH + H includes one filter byte per row; deflateBound then adds the
    // zlib framing and one 12-byte IDAT chunk header per 64 KiB.
    const filtered = 4 * width * height + height;
    const bound =
        filtered + (filtered >> 12) + (filtered >> 14) + (filtered >> 25) + 13;
    expect(capacity, bound + 57 + ((bound + 65535) ~/ 65536) * 12,
        reason: 'capacity formula must stay a hard upper bound, not a guess');
    final source = compressible(width, height);
    final result = encodeJmReorderedRgba(source,
        width: width,
        height: height,
        segments: 10,
        encoding: JmDownloadImageEncoding.losslessPng,
        maximumOutputBytes: capacity);
    expect(result.length, lessThanOrEqualTo(capacity));
    expect(result.length, lessThan(result.buffer.lengthInBytes),
        reason: 'compressible content must not fill the hard bound');
    expect(result.buffer.lengthInBytes, capacity,
        reason: 'finish() must return a zero-copy view of the bounded buffer');
    expect(img.decodePng(result), isNotNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('3000x3600 noisy PNG stays within the zlib deflateBound', () {
    const width = 3000, height = 3600;
    final capacity = jmStreamingPngCapacity(width, height);
    expect(capacity, 43224774);
    final source = _noise(width, height);
    final result = encodeJmReorderedRgba(source,
        width: width,
        height: height,
        segments: 10,
        encoding: JmDownloadImageEncoding.losslessPng,
        maximumOutputBytes: capacity);
    expect(result.length, lessThanOrEqualTo(capacity));
    // Noise is expected to sit almost exactly on zlib's deflateBound; that is
    // the design, not a bug. Only exceeding the capacity would be a failure.
    expect(capacity - result.length, lessThanOrEqualTo(64 << 10));
    expect(result.buffer.lengthInBytes, capacity);
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('JPEG scratch is the real strip workspace and validates width', () {
    expect(jmJpegScratchBytes(3000), lessThanOrEqualTo(768 << 10));
    expect(jmJpegScratchBytes(60000), 32 * 60000 + (640 << 10));
    expect(() => jmJpegScratchBytes(0), throwsArgumentError);
    expect(() => jmJpegScratchBytes(65536), throwsArgumentError);
  });

  test('3000x3600 worst-case JPEG stays under the calibrated output cap', () {
    const width = 3000, height = 3600;
    final cap = jpegOutputCap(width, height);
    expect(cap, 49648576);
    final source = _noise(width, height);
    for (var i = 3; i < source.length; i += 4) {
      source[i] = 255;
    }
    final builder = _CollectSink();
    encodeJmReorderedRgbaToSink(source,
        width: width,
        height: height,
        segments: 10,
        encoding: JmDownloadImageEncoding.legacyJpeg,
        maximumOutputBytes: cap,
        output: builder);
    final bytes = builder.takeBytes();
    expect(bytes.length, lessThanOrEqualTo(cap));
    expect(cap - bytes.length, greaterThanOrEqualTo(cap ~/ 10),
        reason:
            '4.5 B/px must leave at least ten percent headroom for this page');
    // Both independent decoders must accept the 3000-wide strip stream.
    final decoded = img.decodeJpg(bytes);
    expect(decoded, isNotNull);
    expect([decoded!.width, decoded.height], [width, height]);
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('Flutter decodes the 3000-wide strip JPEG stream', () async {
    const width = 3000, height = 8;
    final source = _noise(width, height);
    final cap = jpegOutputCap(width, height);
    final builder = _CollectSink();
    encodeJmReorderedRgbaToSink(source,
        width: width,
        height: height,
        segments: 1,
        encoding: JmDownloadImageEncoding.legacyJpeg,
        maximumOutputBytes: cap,
        output: builder);
    final bytes = builder.takeBytes();
    expect(img.decodeJpg(bytes), isNotNull);
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    ui.Image? image;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      expect([descriptor.width, descriptor.height], [width, height]);
      codec = await descriptor.instantiateCodec();
      image = (await codec.getNextFrame()).image;
      expect([image.width, image.height], [width, height]);
    } finally {
      image?.dispose();
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('memory and sink encoders are byte-identical', () {
    for (final mode in JmDownloadImageEncoding.values) {
      const width = 257, height = 273;
      final source = _noise(width, height);
      final cap = mode == JmDownloadImageEncoding.legacyJpeg
          ? jpegOutputCap(width, height)
          : jmStreamingPngCapacity(width, height);
      final builder = _CollectSink();
      encodeJmReorderedRgbaToSink(source,
          width: width,
          height: height,
          segments: 10,
          encoding: mode,
          maximumOutputBytes: cap,
          output: builder);
      final memory = encodeJmReorderedRgba(source,
          width: width,
          height: height,
          segments: 10,
          encoding: mode,
          maximumOutputBytes: cap);
      expect(builder.takeBytes(), orderedEquals(memory), reason: mode.value);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
