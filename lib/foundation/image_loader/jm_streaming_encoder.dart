/// Full-resolution JM restoration without an extra complete reordered raster.
///
/// The caller owns decode admission and serializes decode/encode jobs. PNG uses
/// one zlib stream and bounded IDAT chunks. Large JPEG pages retain the original
/// quality-100 / 4:4:4 encoder, with an 8-row restart interval between strips.
library;

import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:image/image.dart' as img;

import '../jm_download_image_encoding.dart';

const _idatBytes = 64 << 10;
const _legacyExactPixels = 65536;
final _maximumExactInteger = BigInt.from(0x1fffffffffffff);

/// Numeric diagnostics only; no source URL, book identity or image contents.
class JmStreamingEncoderLimit implements Exception {
  const JmStreamingEncoderLimit(this.reason,
      {required this.width,
      required this.height,
      this.maximumOutputBytes,
      this.attemptedBytes});

  final String reason;
  final int width, height;
  final int? maximumOutputBytes, attemptedBytes;

  @override
  String toString() => 'JM streaming encoder limit: ${jsonEncode({
            'reason': reason,
            'width': width,
            'height': height,
            if (maximumOutputBytes != null)
              'maximumOutputBytes': maximumOutputBytes,
            if (attemptedBytes != null) 'attemptedBytes': attemptedBytes,
          })}';
}

BigInt _ceilDiv(BigInt value, int divisor) =>
    (value + BigInt.from(divisor - 1)) ~/ BigInt.from(divisor);

/// A hard output upper bound for static 8-bit RGBA PNG, including IDAT framing.
///
/// F = 4WH + H includes one filter byte per row. zlib's documented
/// `deflateBound` for the default level/memLevel (6/8) is
/// `F + (F >> 12) + (F >> 14) + (F >> 25) + 13`; a stored-block-only estimate
/// is NOT an upper bound because deflate may emit 16 KiB symbol blocks, as the
/// 3000x3600 noise fixture proved. The two-byte zlib header and four-byte
/// Adler-32 trailer are covered by the 57-byte PNG/IEND reserve. Callers count
/// this capacity exactly once; a returned buffer is a zero-copy view of it.
int jmStreamingPngCapacity(int width, int height) {
  _validateDimensions(width, height);
  final w = BigInt.from(width), h = BigInt.from(height);
  final filtered = w * h * BigInt.from(4) + h;
  final deflate = filtered +
      (filtered >> 12) +
      (filtered >> 14) +
      (filtered >> 25) +
      BigInt.from(13);
  final capacity = deflate +
      BigInt.from(57) +
      _ceilDiv(deflate, _idatBytes) * BigInt.from(12);
  if (capacity > _maximumExactInteger) {
    throw JmStreamingEncoderLimit('capacity-arithmetic',
        width: width, height: height);
  }
  return capacity.toInt();
}

/// Hard output upper bound for the legacy quality-100 / 4:4:4 JPEG path.
///
/// The 4.5-bytes-per-pixel term is calibrated against a deterministic opaque
/// 3000x3600 noise fixture: actual 44,342,356 bytes (4.11 B/px) leaves 10.7 %
/// headroom under 49,648,576 bytes. The result is the **larger** of that
/// calibration bound and [jmStreamingPngCapacity], because the PNG deflate
/// bound is only ~4.0 B/px and would otherwise truncate a legitimate JPEG
/// stream. The same value is used by admission and by the encoder's counting
/// sink; callers count it once, never twice.
int jpegOutputCap(int width, int height) {
  _validateDimensions(width, height);
  final pixels = BigInt.from(width) * BigInt.from(height);
  // 4.5 * P => (9 * P) ~/ 2, kept in integers so admission matches exactly.
  final jpeg = (pixels * BigInt.from(9)) ~/ BigInt.two + BigInt.from(1 << 20);
  final png = BigInt.from(jmStreamingPngCapacity(width, height));
  // The PNG deflate bound is ~4.0 B/px, below the measured 4.11 B/px JPEG
  // noise worst case, so it cannot cap the JPEG stream for large rasters.
  return (jpeg > png ? jpeg : png).toInt();
}

/// Small images with bounded complete MCU counts keep the exact old JPEG scan.
bool useClassicJmJpegEncoder(int width, int height) {
  if (width <= 0 || height <= 0 || width > 65535 || height > 65535) {
    return false;
  }
  final w = BigInt.from(width), h = BigInt.from(height);
  final mcus = ((w + BigInt.from(7)) ~/ BigInt.from(8)) *
      ((h + BigInt.from(7)) ~/ BigInt.from(8));
  return w * h <= BigInt.from(_legacyExactPixels) && mcus <= BigInt.from(2048);
}

/// Additional workspace for the large-page, 8-row JPEG strip path.
///
/// This is the single scratch formula shared with admission: the eight-row
/// source raster (8 * 4 * W), the encoder's growing output and its small tables,
/// and 128 KiB slack. Old double-counted strip bounds (1024W + 65,536) are
/// deliberately gone: they modelled four times the real eight-row raster plus
/// an eight MiB table allowance that the strip path never allocates.
int jmJpegScratchBytes(int width) {
  if (width <= 0 || width > 65535) {
    throw ArgumentError.value(width, 'width', 'Invalid JPEG width');
  }
  return (BigInt.from(width) * BigInt.from(32) + BigInt.from(640 << 10))
      .toInt();
}

/// Encode exactly the original block reversal, retaining every source pixel.
///
/// No URL, file or decoder is accepted here. [rgba] must be straight RGBA from
/// the already admitted Flutter decoder. A rejected output is never returned.
/// The returned buffer is a zero-copy view of one [maximumOutputBytes]-sized
/// allocation; it is not a second compact copy.
Uint8List encodeJmReorderedRgba(Uint8List rgba,
    {required int width,
    required int height,
    required int segments,
    required JmDownloadImageEncoding encoding,
    required int maximumOutputBytes}) {
  _validateRequest(rgba,
      width: width,
      height: height,
      segments: segments,
      encoding: encoding,
      maximumOutputBytes: maximumOutputBytes);
  final output = _BoundedOutput(width, height, maximumOutputBytes);
  encodeJmReorderedRgbaToSink(rgba,
      width: width,
      height: height,
      segments: segments,
      encoding: encoding,
      maximumOutputBytes: maximumOutputBytes,
      output: output);
  return output.finish();
}

/// Streams the reordered encoding into [output] without a complete in-memory
/// destination. Every write is counted against [maximumOutputBytes] before it
/// reaches the sink, so a file path never preallocates the whole output.
void encodeJmReorderedRgbaToSink(Uint8List rgba,
    {required int width,
    required int height,
    required int segments,
    required JmDownloadImageEncoding encoding,
    required int maximumOutputBytes,
    required Sink<List<int>> output}) {
  _validateRequest(rgba,
      width: width,
      height: height,
      segments: segments,
      encoding: encoding,
      maximumOutputBytes: maximumOutputBytes);
  final rows = _ReorderedRows(rgba, width, height, segments);
  final sink =
      _CountingSink(output, maximumOutputBytes, width: width, height: height);
  if (encoding == JmDownloadImageEncoding.legacyJpeg &&
      useClassicJmJpegEncoder(width, height)) {
    // Preserve the exact old JPEG byte stream for existing small fixtures.
    final raster = img.Image(width: width, height: height, numChannels: 4);
    final pixels = raster.toUint8List();
    for (var y = 0; y < height; ++y) {
      rows.copyRow(y, pixels, y * rows.rowBytes);
    }
    final encoded = img.JpegEncoder(quality: 100)
        .encode(raster, chroma: img.JpegChroma.yuv444);
    // The classic admission counts OutputBuffer's old+grown storage and this
    // compact copy. It deliberately does not allocate a second PNG-cap buffer.
    sink.add(encoded);
    return;
  }
  if (encoding == JmDownloadImageEncoding.losslessPng) {
    _encodePng(rows, sink);
  } else {
    _encodeJpegStrips(rows, sink);
  }
}

void _validateRequest(Uint8List rgba,
    {required int width,
    required int height,
    required int segments,
    required JmDownloadImageEncoding encoding,
    required int maximumOutputBytes}) {
  _validateDimensions(width, height);
  if (segments <= 0 || segments > 20) {
    throw ArgumentError.value(segments, 'segments', 'Invalid JM segment count');
  }
  if (maximumOutputBytes <= 0) {
    throw ArgumentError.value(
        maximumOutputBytes, 'maximumOutputBytes', 'Must be positive');
  }
  final expected = BigInt.from(width) * BigInt.from(height) * BigInt.from(4);
  if (expected > BigInt.from(rgba.length)) {
    throw ArgumentError('JM source RGBA does not contain the complete raster');
  }
  if (encoding == JmDownloadImageEncoding.legacyJpeg &&
      (width > 65535 || height > 65535)) {
    throw JmStreamingEncoderLimit('jpeg-dimensions',
        width: width, height: height);
  }
}

void _validateDimensions(int width, int height) {
  if (width <= 0 || height <= 0 || width > 0x7fffffff || height > 0x7fffffff) {
    throw ArgumentError('Invalid JM raster dimensions');
  }
}

/// Last source block includes all remainder rows, exactly as in the old code.
class _ReorderedRows {
  _ReorderedRows(this.bytes, this.width, this.height, this.segments)
      : rowBytes = width * 4,
        blockRows = height ~/ segments,
        lastRows = height ~/ segments + height % segments;

  final Uint8List bytes;
  final int width, height, segments, rowBytes, blockRows, lastRows;

  int sourceOffset(int outputRow) {
    if (outputRow < lastRows) {
      return ((segments - 1) * blockRows + outputRow) * rowBytes;
    }
    final remaining = outputRow - lastRows;
    final block = segments - 2 - remaining ~/ blockRows;
    return (block * blockRows + remaining % blockRows) * rowBytes;
  }

  void copyRow(int outputRow, Uint8List destination, int destinationOffset) {
    destination.setRange(destinationOffset, destinationOffset + rowBytes, bytes,
        sourceOffset(outputRow));
  }
}

/// Byte-level output shared by the memory and file encoders.
abstract class _JmOutput implements Sink<List<int>> {
  void admit(int count);
  void byte(int value);
  void uint16(int value);
  void uint32(int value);
  @override
  void add(List<int> bytes, [int start = 0, int? end]);
}

class _BoundedOutput implements _JmOutput {
  _BoundedOutput(this.width, this.height, int capacity)
      : _bytes = Uint8List(capacity);

  final int width, height;
  final Uint8List _bytes;
  int length = 0;

  @override
  void admit(int count) {
    if (count < 0 || count > _bytes.length - length) {
      throw JmStreamingEncoderLimit('output-capacity',
          width: width,
          height: height,
          maximumOutputBytes: _bytes.length,
          attemptedBytes: length + count);
    }
  }

  @override
  void byte(int value) {
    admit(1);
    _bytes[length++] = value;
  }

  @override
  void uint16(int value) {
    admit(2);
    _bytes[length++] = (value >> 8) & 255;
    _bytes[length++] = value & 255;
  }

  @override
  void uint32(int value) {
    admit(4);
    _bytes[length++] = (value >> 24) & 255;
    _bytes[length++] = (value >> 16) & 255;
    _bytes[length++] = (value >> 8) & 255;
    _bytes[length++] = value & 255;
  }

  @override
  void add(List<int> bytes, [int start = 0, int? end]) {
    end ??= bytes.length;
    final count = end - start;
    admit(count);
    _bytes.setRange(length, length + count, bytes, start);
    length += count;
  }

  @override
  void close() {}

  Uint8List finish() => Uint8List.sublistView(_bytes, 0, length);
}

/// Counting sink for file output: no whole-output allocation, and the cap is
/// enforced before the caller's sink sees an oversized write.
class _CountingSink implements _JmOutput {
  _CountingSink(this.output, this.maximumOutputBytes,
      {required this.width, required this.height});

  final Sink<List<int>> output;
  final int maximumOutputBytes, width, height;
  int length = 0;

  @override
  void admit(int count) {
    if (count < 0 || count > maximumOutputBytes - length) {
      throw JmStreamingEncoderLimit('output-capacity',
          width: width,
          height: height,
          maximumOutputBytes: maximumOutputBytes,
          attemptedBytes: length + count);
    }
  }

  @override
  void byte(int value) {
    admit(1);
    output.add([value]);
    length++;
  }

  @override
  void uint16(int value) {
    admit(2);
    output.add([(value >> 8) & 255, value & 255]);
    length += 2;
  }

  @override
  void uint32(int value) {
    admit(4);
    output.add([
      (value >> 24) & 255,
      (value >> 16) & 255,
      (value >> 8) & 255,
      value & 255,
    ]);
    length += 4;
  }

  @override
  void add(List<int> bytes, [int start = 0, int? end]) {
    end ??= bytes.length;
    final count = end - start;
    admit(count);
    if (start == 0 && end == bytes.length) {
      output.add(bytes);
    } else if (bytes is Uint8List) {
      output.add(Uint8List.sublistView(bytes, start, end));
    } else {
      output.add(bytes.sublist(start, end));
    }
    length += count;
  }

  @override
  void close() {}
}

const _pngSignature = <int>[137, 80, 78, 71, 13, 10, 26, 10];
const _ihdr = <int>[73, 72, 68, 82];
const _idat = <int>[73, 68, 65, 84];
const _iend = <int>[73, 69, 78, 68];

void _pngChunk(_JmOutput output, List<int> type, Uint8List bytes) {
  output.admit(12 + bytes.length);
  output.uint32(bytes.length);
  output.add(type);
  output.add(bytes);
  output.uint32(getCrc32(bytes, getCrc32(type)));
}

void _encodePng(_ReorderedRows rows, _JmOutput output) {
  output.add(_pngSignature);
  final header = ByteData(13)
    ..setUint32(0, rows.width)
    ..setUint32(4, rows.height)
    ..setUint8(8, 8) // Eight bits per channel.
    ..setUint8(9, 6); // Straight RGBA; no interlace.
  _pngChunk(output, _ihdr, header.buffer.asUint8List());
  final idat = _IdatSink(output);
  final zlib = io.ZLibEncoder(
          level: 6, windowBits: 15, memLevel: 8, strategy: 0, raw: false)
      .startChunkedConversion(idat);
  final filtered = Uint8List(rows.rowBytes + 1)..[0] = 4; // Paeth.
  var previous = -1;
  try {
    for (var y = 0; y < rows.height; ++y) {
      final current = rows.sourceOffset(y);
      for (var x = 0; x < rows.rowBytes; ++x) {
        final a = x < 4 ? 0 : rows.bytes[current + x - 4];
        final b = previous < 0 ? 0 : rows.bytes[previous + x];
        final c = previous < 0 || x < 4 ? 0 : rows.bytes[previous + x - 4];
        final p = a + b - c;
        final pa = (p - a).abs(), pb = (p - b).abs(), pc = (p - c).abs();
        final predictor = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c);
        filtered[x + 1] = (rows.bytes[current + x] - predictor) & 255;
      }
      zlib.add(filtered);
      previous = current;
    }
    zlib.close();
  } catch (_) {
    // Closing a failed stream can also hit the same output cap. Preserve the
    // original error and never expose the partially filled local output.
    try {
      zlib.close();
    } catch (_) {}
    rethrow;
  }
  _pngChunk(output, _iend, Uint8List(0));
}

class _IdatSink implements Sink<List<int>> {
  _IdatSink(this.output);
  final _JmOutput output;
  final _pending = Uint8List(_idatBytes);
  int _length = 0;

  @override
  void add(List<int> data) {
    var offset = 0;
    while (offset < data.length) {
      final available = _pending.length - _length;
      final count =
          data.length - offset < available ? data.length - offset : available;
      _pending.setRange(_length, _length + count, data, offset);
      _length += count;
      offset += count;
      if (_length == _pending.length) _flush();
    }
  }

  void _flush() {
    if (_length == 0) return;
    _pngChunk(output, _idat, Uint8List.sublistView(_pending, 0, _length));
    _length = 0;
  }

  @override
  void close() => _flush();
}

void _encodeJpegStrips(_ReorderedRows rows, _JmOutput output) {
  final encoder = img.JpegEncoder(quality: 100);
  final raster = img.Image(width: rows.width, height: 8, numChannels: 4);
  final pixels = raster.toUint8List();
  _JpegEntropyTables? entropy;
  var restart = 0;
  for (var top = 0; top < rows.height; top += 8) {
    final count = rows.height - top < 8 ? rows.height - top : 8;
    // Its storage remains eight rows; only the active height changes for the
    // final strip. The original encoder therefore clamps bottom padding to the
    // same last pixel, including its existing transparency/background behavior.
    raster.data!.height = count;
    for (var y = 0; y < count; ++y) {
      rows.copyRow(top + y, pixels, y * rows.rowBytes);
    }
    final encoded = encoder.encode(raster, chroma: img.JpegChroma.yuv444);
    final markers = _jpegMarkers(encoded);
    entropy ??= _JpegEntropyTables(encoded, markers.sos);
    final scanEnd =
        entropy.scanEnd(encoded, markers.scan, (rows.width + 7) ~/ 8);
    if (top == 0) {
      // The tables and 4:4:4 SOF are the original package encoder's output.
      // Only the whole-image height and a restart interval are changed.
      encoded[markers.sof + 5] = (rows.height >> 8) & 255;
      encoded[markers.sof + 6] = rows.height & 255;
      output.add(encoded, 0, markers.sos);
      output.add(const [255, 221]); // DRI.
      output.uint16(4);
      output.uint16((rows.width + 7) ~/ 8);
      output.add(encoded, markers.sos, markers.scan);
    } else {
      // Each independently encoded strip resets the three DC predictors and
      // ends its scan with JPEG's all-one fill bits, as restart markers require.
      output.add([255, 208 + restart]);
      restart = (restart + 1) & 7;
    }
    output.add(encoded, markers.scan, scanEnd);
  }
  output.add(const [255, 217]); // EOI.
}

({int sof, int sos, int scan}) _jpegMarkers(Uint8List bytes) {
  if (bytes.length < 4 ||
      bytes[0] != 255 ||
      bytes[1] != 216 ||
      bytes[bytes.length - 2] != 255 ||
      bytes[bytes.length - 1] != 217) {
    throw StateError('JM strip encoder did not produce a complete JPEG');
  }
  var cursor = 2, sof = -1;
  while (cursor + 3 < bytes.length) {
    if (bytes[cursor] != 255) {
      throw StateError('JM strip encoder produced an invalid JPEG header');
    }
    final marker = bytes[cursor + 1];
    final length = (bytes[cursor + 2] << 8) | bytes[cursor + 3];
    final end = cursor + 2 + length;
    if (length < 2 || end > bytes.length - 2) {
      throw StateError('JM strip encoder produced an invalid JPEG segment');
    }
    if (marker == 192) {
      if (length != 17 || bytes[cursor + 9] != 3) {
        throw StateError('JM strip encoder changed its baseline JPEG contract');
      }
      // All three component sampling factors must remain 1x1 (4:4:4).
      for (final offset in const [11, 14, 17]) {
        if (bytes[cursor + offset] != 17) {
          throw StateError('JM strip encoder changed JPEG chroma sampling');
        }
      }
      sof = cursor;
    }
    if (marker == 218) {
      if (sof < 0) throw StateError('JM strip JPEG has no baseline frame');
      return (sof: sof, sos: cursor, scan: end);
    }
    cursor = end;
  }
  throw StateError('JM strip JPEG has no entropy scan');
}

/// Consume entropy symbols, not pixels or coefficient rasters. image 4.9.1
/// appends a complete FF00 fill byte when its scan is already byte-aligned.
/// That standalone-JPEG tolerance must not leak into a restart boundary: some
/// decoders stop at the extra fill byte instead of reaching the RST marker.
/// A real final FF00 entropy byte must remain intact, so suffix matching alone
/// is insufficient. The first strip's standard Huffman tables are reused.
class _JpegEntropyTables {
  _JpegEntropyTables(Uint8List bytes, int sos) {
    final tables = <int, _JpegHuffman>{};
    var cursor = 2;
    while (cursor < sos) {
      final marker = bytes[cursor + 1];
      final end = cursor + 2 + ((bytes[cursor + 2] << 8) | bytes[cursor + 3]);
      if (marker == 196) {
        var table = cursor + 4;
        while (table < end) {
          final id = bytes[table++];
          if (id >> 4 > 1 || (id & 15) > 3 || table + 16 > end) {
            throw StateError('JM strip JPEG has invalid Huffman tables');
          }
          final counts = Uint8List.sublistView(bytes, table, table + 16);
          table += 16;
          var count = 0;
          for (final value in counts) {
            count += value;
          }
          if (count == 0 || count > 256 || table + count > end) {
            throw StateError('JM strip JPEG has invalid Huffman symbols');
          }
          tables[id] = _JpegHuffman(
              counts, Uint8List.sublistView(bytes, table, table + count));
          table += count;
        }
      }
      cursor = end;
    }
    if (bytes[sos + 4] != 3) {
      throw StateError('JM strip JPEG changed its entropy component count');
    }
    for (var component = 0; component < 3; ++component) {
      final selector = bytes[sos + 6 + component * 2];
      final dc = tables[selector >> 4], ac = tables[16 + (selector & 15)];
      if (dc == null || ac == null) {
        throw StateError('JM strip JPEG has no selected Huffman table');
      }
      _components.add((dc: dc, ac: ac));
    }
  }

  final _components = <({_JpegHuffman dc, _JpegHuffman ac})>[];

  int scanEnd(Uint8List bytes, int scan, int mcus) {
    final bits = _JpegBits(bytes, scan);
    for (var mcu = 0; mcu < mcus; ++mcu) {
      for (final component in _components) {
        bits.skip(component.dc.read(bits));
        var coefficient = 1;
        while (coefficient < 64) {
          final symbol = component.ac.read(bits);
          final size = symbol & 15, zeros = symbol >> 4;
          if (size == 0) {
            if (zeros == 0) break; // EOB.
            if (zeros != 15) {
              throw StateError('JM strip JPEG has an invalid zero run');
            }
            coefficient += 16;
          } else {
            coefficient += zeros;
            if (coefficient >= 64) {
              throw StateError('JM strip JPEG has too many coefficients');
            }
            bits.skip(size);
            coefficient++;
          }
        }
        if (coefficient > 64) {
          throw StateError('JM strip JPEG has an overflowing zero run');
        }
      }
    }
    bits.verifyFill();
    final end = bytes.length - 2;
    if (bits.offset == end) return end;
    if (bits.remaining == 0 &&
        bits.offset + 2 == end &&
        bytes[bits.offset] == 255 &&
        bytes[bits.offset + 1] == 0) {
      return bits.offset; // Only a proven extra complete fill byte is removed.
    }
    throw StateError('JM strip JPEG has unexpected entropy tail bytes');
  }
}

class _JpegHuffman {
  _JpegHuffman(Uint8List counts, Uint8List symbols)
      : _nodes = Uint16List((symbols.length * 16 + 1) * 3) {
    var next = 1, code = 0, symbol = 0;
    for (var length = 1; length <= 16; ++length) {
      for (var i = 0; i < counts[length - 1]; ++i) {
        if (code >= 1 << length) {
          throw StateError('JM strip JPEG has oversubscribed Huffman codes');
        }
        var node = 0;
        for (var bit = length - 1; bit >= 0; --bit) {
          if (_nodes[node * 3 + 2] != 0) {
            throw StateError('JM strip JPEG has overlapping Huffman codes');
          }
          final branch = node * 3 + ((code >> bit) & 1);
          if (_nodes[branch] == 0) _nodes[branch] = next++;
          node = _nodes[branch];
        }
        if (_nodes[node * 3] != 0 ||
            _nodes[node * 3 + 1] != 0 ||
            _nodes[node * 3 + 2] != 0) {
          throw StateError('JM strip JPEG has duplicate Huffman codes');
        }
        _nodes[node * 3 + 2] = symbols[symbol++] + 1;
        code++;
      }
      code <<= 1;
    }
  }

  final Uint16List _nodes;

  int read(_JpegBits bits) {
    var node = 0;
    for (var depth = 0; depth < 16; ++depth) {
      node = _nodes[node * 3 + bits.read()];
      if (node == 0) {
        throw StateError('JM strip JPEG contains an invalid Huffman code');
      }
      final symbol = _nodes[node * 3 + 2];
      if (symbol != 0) return symbol - 1;
    }
    throw StateError('JM strip JPEG has an overlong Huffman code');
  }
}

class _JpegBits {
  _JpegBits(this.bytes, this.offset);
  final Uint8List bytes;
  int offset, remaining = 0, _value = 0;

  void _load() {
    if (offset >= bytes.length - 2) {
      throw StateError('JM strip JPEG has incomplete entropy');
    }
    _value = bytes[offset++];
    if (_value == 255 && (offset >= bytes.length - 2 || bytes[offset++] != 0)) {
      throw StateError('JM strip JPEG has an unexpected entropy marker');
    }
    remaining = 8;
  }

  int read() {
    if (remaining == 0) _load();
    return (_value >> --remaining) & 1;
  }

  void skip(int count) {
    while (count > 0) {
      if (remaining == 0) _load();
      final take = count < remaining ? count : remaining;
      remaining -= take;
      count -= take;
    }
  }

  void verifyFill() {
    final mask = (1 << remaining) - 1;
    if ((_value & mask) != mask) {
      throw StateError('JM strip JPEG does not end with valid fill bits');
    }
  }
}
