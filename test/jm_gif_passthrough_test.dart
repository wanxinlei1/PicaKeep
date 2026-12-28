import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/foundation/image_loader/jm_image_recombine.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_work_scheduler.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';

Uint8List _gif() {
  img.Image frame(int red, int blue) {
    final image = img.Image(width: 3, height: 21, withPalette: true);
    image.palette!.setRgb(1, red, 0, blue);
    for (var y = 0; y < image.height; y++) {
      for (var x = 0; x < image.width; x++) {
        image.setPixelIndex(x, y, 1);
      }
    }
    return image;
  }

  return (img.GifEncoder(repeat: 3)
        // GifEncoder.addFrame 的 duration 单位为 1/100 秒。
        ..addFrame(frame(255, 0), duration: 8)
        ..addFrame(frame(0, 255), duration: 13))
      .finish()!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('jm_gif_passthrough_');
  });
  tearDown(() async {
    JmRecombine.stageHookForTesting = null;
    await root.delete(recursive: true);
  });

  for (final version in [0x37, 0x39]) {
    for (final encoding in JmDownloadImageEncoding.values) {
      test(
          'GIF8${String.fromCharCode(version)}a 在 ${encoding.value} 下两种输出均保留原件',
          () async {
        final bytes = _gif()..[4] = version;
        final stages = <JmRecombineStage>[];
        JmRecombine.stageHookForTesting = (stage, _) async {
          stages.add(stage);
        };
        final memory = await JmRecombine.recombine(bytes,
            epsId: '220981',
            scrambleId: kJmScrambleId,
            pictureName: 'gif-mislabeled',
            originalExtension: '.jpg',
            encoding: encoding);
        final staging = File('${root.path}/page.part');
        final file = await JmRecombine.recombineToFile(bytes,
            epsId: '220981',
            scrambleId: kJmScrambleId,
            pictureName: 'gif-mislabeled',
            originalExtension: '.webp',
            encoding: encoding,
            stagingPath: staging.path);
        expect(identical(memory.bytes, bytes), isTrue);
        expect(memory.extension, '.gif');
        expect(file.extension, '.gif');
        expect(file.length, bytes.length);
        expect(await staging.readAsBytes(), bytes);
        expect(stages, isEmpty, reason: 'GIF 不解码、不重排、不重新编码');
        expect(JmRecombine.reservedBytesForTesting, 0);
      });
    }
  }

  test('原样结果交给 SDK 后仍有两帧、各帧时长、循环次数和不同像素', () async {
    final bytes = _gif();
    final result = await JmRecombine.recombine(bytes,
        epsId: '220981',
        scrambleId: kJmScrambleId,
        pictureName: 'animated',
        originalExtension: '.jpg');
    final buffer = await ui.ImmutableBuffer.fromUint8List(result.bytes);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      codec = await descriptor.instantiateCodec();
      expect(codec.frameCount, 2);
      expect(codec.repetitionCount, 3);
      for (final (duration, rgb) in [
        (80, [255, 0, 0]),
        (130, [0, 0, 255]),
      ]) {
        final frame = await codec.getNextFrame();
        try {
          expect(frame.duration.inMilliseconds, duration);
          expect((frame.image.width, frame.image.height), (3, 21));
          final pixels = await frame.image
              .toByteData(format: ui.ImageByteFormat.rawStraightRgba);
          expect(pixels!.buffer.asUint8List(pixels.offsetInBytes, 3), rgb);
        } finally {
          frame.image.dispose();
        }
      }
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  });

  test('GIF 不重组章节也纠正后缀，64 MiB 独立输入上限仍有效', () async {
    // 只验证输入边界，不把填充体当成可播放的 GIF。
    final bytes = Uint8List(JmRecombineLimits.maximumEncodedBytes + 1)
      ..setRange(0, 6, [0x47, 0x49, 0x46, 0x38, 0x39, 0x61]);
    final exact =
        Uint8List.sublistView(bytes, 0, JmRecombineLimits.maximumEncodedBytes);
    final result = await JmRecombine.recombine(exact,
        epsId: '100',
        scrambleId: kJmScrambleId,
        pictureName: 'input-limit',
        originalExtension: '.jpg');
    expect(identical(result.bytes, exact), isTrue);
    expect(result.extension, '.gif');
    final refusal = isA<JmRecombineLimit>()
        .having((e) => e.reason, 'reason', 'jm-recombine-budget')
        .having((e) => e.limitStage, 'limitStage', 'input');
    await expectLater(
        JmRecombine.recombine(bytes,
            epsId: '100',
            scrambleId: kJmScrambleId,
            pictureName: 'input-limit'),
        throwsA(refusal));
    final staging = File('${root.path}/oversize.part');
    await expectLater(
        JmRecombine.recombineToFile(bytes,
            epsId: '100',
            scrambleId: kJmScrambleId,
            pictureName: 'input-limit',
            stagingPath: staging.path),
        throwsA(refusal));
    expect(await staging.exists(), isFalse);
  });

  test('真实 PNG 即使后缀为 GIF 也继续重排', () async {
    final image = img.Image(width: 2, height: 21, numChannels: 3);
    for (var y = 0; y < image.height; y++) {
      for (var x = 0; x < image.width; x++) {
        image.setPixelRgb(x, y, y * 10, 0, 0);
      }
    }
    final result = await JmRecombine.recombine(img.encodePng(image),
        epsId: '220981',
        scrambleId: kJmScrambleId,
        pictureName: 'not-a-gif',
        originalExtension: '.gif');
    expect(result.extension, '.png');
    expect(img.decodePng(result.bytes)!.getPixel(0, 0).r, 180);
  });

  test('短头和错误 GIF 版本不能触发原样保存', () async {
    for (final header in ['GIF', 'GIF89', 'GIF88a', 'GIF89b']) {
      await expectLater(
          JmRecombine.recombine(Uint8List.fromList(header.codeUnits),
              epsId: '220981',
              scrambleId: kJmScrambleId,
              pictureName: 'invalid-header',
              originalExtension: '.gif'),
          throwsA(anything));
    }
  });

  test('已取消 GIF 不返回结果、不写文件，写入前取消也清理 staging', () async {
    final bytes = _gif();
    final aborted = StreamImageAbortSignal()..abort();
    await expectLater(
        JmRecombine.recombine(bytes,
            epsId: '220981',
            scrambleId: kJmScrambleId,
            pictureName: 'cancelled',
            abortSignal: aborted),
        throwsA(isA<ImageWorkCancelled>()));
    final staging = File('${root.path}/nested/cancelled.part');
    await expectLater(
        JmRecombine.recombineToFile(bytes,
            epsId: '220981',
            scrambleId: kJmScrambleId,
            pictureName: 'cancelled',
            stagingPath: staging.path,
            abortSignal: aborted),
        throwsA(isA<ImageWorkCancelled>()));
    expect(await staging.exists(), isFalse);
    final pending = StreamImageAbortSignal();
    final write = JmRecombine.recombineToFile(bytes,
        epsId: '220981',
        scrambleId: kJmScrambleId,
        pictureName: 'cancelled-during-create',
        stagingPath: staging.path,
        abortSignal: pending);
    scheduleMicrotask(pending.abort);
    await expectLater(write, throwsA(isA<ImageWorkCancelled>()));
    expect(await staging.exists(), isFalse);
  });
}
