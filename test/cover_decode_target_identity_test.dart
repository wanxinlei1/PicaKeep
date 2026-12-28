import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';

const _placeholderKey = ValueKey('cover-placeholder');

Uint8List _png({int red = 47, int green = 191, int blue = 113}) {
  final image = img.Image(width: 240, height: 120);
  img.fill(image, color: img.ColorRgba8(red, green, blue, 255));
  return Uint8List.fromList(img.encodePng(image));
}

CoverDecodeTarget _target(ImageProvider provider,
        {int width = 40,
        int height = 60,
        BoxFit fit = BoxFit.cover,
        int maximumEdge = 4096,
        int maximumPixels = 4 * 1024 * 1024}) =>
    CoverDecodeTarget(provider,
        frameWidth: width,
        frameHeight: height,
        fit: fit,
        maximumEdge: maximumEdge,
        maximumPixels: maximumPixels);

Future<void> _waitForPixels(WidgetTester tester, (int, int) size) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    final raw = find.byType(RawImage);
    if (raw.evaluate().length == 1) {
      final image = tester.widget<RawImage>(raw).image;
      if ((image?.width, image?.height) == size) return;
    }
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  final image = tester.widget<RawImage>(find.byType(RawImage)).image;
  expect((image?.width, image?.height), size);
}

void _clearCache() {
  PaintingBinding.instance.imageCache.clear();
  PaintingBinding.instance.imageCache.clearLiveImages();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('同一源与解码参数使用相同的值身份', () async {
    final bytes = _png();
    final first = _target(MemoryImage(bytes));
    final next = _target(MemoryImage(bytes));
    expect(identical(first, next), isFalse);
    expect(identical(first.imageProvider, next.imageProvider), isFalse);
    expect(first, next);
    expect(first.hashCode, next.hashCode);
    expect({first, next}, hasLength(1));
    expect(await first.obtainKey(ImageConfiguration.empty),
        await next.obtainKey(ImageConfiguration.empty));
  });

  test('底层图像源身份与各项解码参数变化均使目标失效', () async {
    final bytes = _png();
    final provider = MemoryImage(bytes);
    final first = _target(provider);
    final firstKey = await first.obtainKey(ImageConfiguration.empty);
    final changed = <String, CoverDecodeTarget>{
      '图像源': _target(MemoryImage(Uint8List.fromList(bytes))),
      '画框宽度': _target(provider, width: 160),
      '画框高度': _target(provider, height: 90),
      '适配方式': _target(provider, fit: BoxFit.contain),
      '边长预算': _target(provider, maximumEdge: 48),
      '像素预算': _target(provider, maximumPixels: 1800),
    };
    for (final entry in changed.entries) {
      expect(entry.value, isNot(first), reason: entry.key);
      expect(await entry.value.obtainKey(ImageConfiguration.empty),
          isNot(firstKey),
          reason: entry.key);
    }
  });

  test('带版本的源地址保留完整的底层图像源身份', () async {
    const v1 = NetworkImage('https://example.invalid/cover.png?v=1');
    const v1Again = NetworkImage('https://example.invalid/cover.png?v=1');
    const v2 = NetworkImage('https://example.invalid/cover.png?v=2');
    final first = _target(v1);
    final sameVersion = _target(v1Again);
    final nextVersion = _target(v2);
    expect(first, sameVersion);
    expect(first.hashCode, sameVersion.hashCode);
    expect(first, isNot(nextVersion));
    expect(await first.obtainKey(ImageConfiguration.empty),
        isNot(await nextVersion.obtainKey(ImageConfiguration.empty)));
  });

  testWidgets('父级同参数重建始终保留像素且不再显示占位', (tester) async {
    final bytes = _png();
    final rebuild = ValueNotifier(0);
    var builds = 0;
    var loaded = false;
    var placeholdersAfterLoad = 0;
    try {
      await tester.pumpWidget(MaterialApp(
          home: ValueListenableBuilder<int>(
              valueListenable: rebuild,
              builder: (context, value, child) {
                builds++;
                return Center(
                    child: SizedBox(
                        width: 40,
                        height: 60,
                        child: Image(
                            image: _target(MemoryImage(bytes)),
                            fit: BoxFit.cover,
                            frameBuilder: (context, child, frame, synchronous) {
                              if (frame != null) return child;
                              if (loaded) placeholdersAfterLoad++;
                              return Stack(children: [
                                child,
                                const SizedBox(key: _placeholderKey),
                              ]);
                            })));
              })));
      await _waitForPixels(tester, (120, 60));
      expect(find.byKey(_placeholderKey), findsNothing);
      loaded = true;
      final loadedPixels = tester.widget<RawImage>(find.byType(RawImage)).image;

      for (var rebuildIndex = 0; rebuildIndex < 6; rebuildIndex++) {
        rebuild.value++;
        for (var frame = 0; frame < 3; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
          expect(find.byType(RawImage), findsOneWidget);
          expect(tester.widget<RawImage>(find.byType(RawImage)).image,
              same(loadedPixels),
              reason: '同参数父级重建后的每一帧都应保留已有像素');
          expect(find.byKey(_placeholderKey), findsNothing);
        }
      }
      expect(builds, 7);
      expect(placeholdersAfterLoad, 0);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      rebuild.dispose();
      _clearCache();
    }
  });

  testWidgets('图像源与解码参数变化会更新实际像素', (tester) async {
    final provider = MemoryImage(_png());
    final replacement = MemoryImage(_png(red: 11, green: 37, blue: 223));
    final baseline = _target(provider);
    var target = baseline;
    final rebuild = ValueNotifier(0);
    try {
      await tester.pumpWidget(MaterialApp(
          home: ValueListenableBuilder<int>(
              valueListenable: rebuild,
              builder: (context, value, child) =>
                  Center(child: Image(image: target)))));
      await _waitForPixels(tester, (120, 60));
      final changed = <(String, CoverDecodeTarget, (int, int))>[
        ('图像源', _target(replacement), (120, 60)),
        ('画框宽度', _target(provider, width: 160), (160, 80)),
        ('画框高度', _target(provider, height: 90), (180, 90)),
        ('适配方式', _target(provider, fit: BoxFit.contain), (40, 20)),
        ('边长预算', _target(provider, maximumEdge: 48), (48, 24)),
        ('像素预算', _target(provider, maximumPixels: 1800), (60, 30)),
      ];
      for (final entry in changed) {
        target = baseline;
        rebuild.value++;
        await tester.pump();
        await _waitForPixels(tester, (120, 60));

        target = entry.$2;
        rebuild.value++;
        await tester.pump();
        await _waitForPixels(tester, entry.$3);
        final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
        final pixels = (await tester.runAsync(
            () => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
        expect(pixels.buffer.asUint8List().take(4),
            entry.$1 == '图像源' ? [11, 37, 223, 255] : [47, 191, 113, 255],
            reason: '${entry.$1} 变化应显示对应源和解码参数的像素');
      }
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      rebuild.dispose();
      _clearCache();
    }
  });
}
