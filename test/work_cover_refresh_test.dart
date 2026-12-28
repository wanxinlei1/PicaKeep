import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/work_cover.dart';
import 'package:picakeep/components/work_cover_image.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';

const _placeholder = ValueKey('首次加载或真实失败');

Uint8List _png(int width) => Uint8List.fromList(
    img.encodePng(img.Image(width: width, height: width + 1)));

Widget _page(
        Object identity, Future<ImageProvider<Object>?> Function() resolve) =>
    MaterialApp(
      home: WorkCoverBuilder(
        identity: identity,
        resolve: resolve,
        builder: (context, provider) => provider == null
            ? const SizedBox(key: _placeholder)
            : WorkCoverImage(
                provider: provider,
                width: 64,
                height: 96,
                placeholderBuilder: (_) => const SizedBox(key: _placeholder),
              ),
      ),
    );

int? _width(WidgetTester tester) {
  final raw = find.byType(RawImage);
  return raw.evaluate().isEmpty
      ? null
      : tester.widget<RawImage>(raw).image?.width;
}

void _expectVisible(WidgetTester tester) {
  expect(find.byKey(_placeholder), findsNothing);
  expect(_width(tester), isNotNull, reason: '逐帧检查，不能以最终加载成功掩盖中间空白');
}

Future<void> _waitForWidth(WidgetTester tester, int width,
    {bool preserve = false}) async {
  for (var i = 0; i < 100; i++) {
    if (preserve) _expectVisible(tester);
    if (_width(tester) == width) return;
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(_width(tester), width);
}

void main() {
  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  testWidgets('同作品刷新贯穿解析与解码延迟保留旧帧，首次加载仍占位', (tester) async {
    final resolution = Completer<ImageProvider<Object>?>();
    final decoding = Completer<void>();
    var reads = 0;
    final initial = MemoryImage(_png(2));
    final next = StreamImageProvider(() async {
      await decoding.future;
      return Stream.value(_png(6));
    }, 'refresh-delayed-decode');
    Future<ImageProvider<Object>?> resolve() =>
        ++reads == 1 ? Future.value(initial) : resolution.future;

    await tester.pumpWidget(_page('one', resolve));
    expect(find.byKey(_placeholder), findsOneWidget);
    await _waitForWidth(tester, 2);
    App.localDataVersion.value++;
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      _expectVisible(tester);
      expect(_width(tester), 2);
    }
    resolution.complete(next);
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      _expectVisible(tester);
      expect(_width(tester), 2);
    }
    decoding.complete();
    await _waitForWidth(tester, 6, preserve: true);
    expect(reads, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('连续资料刷新中旧解析晚到不能覆盖最新图片', (tester) async {
    final older = Completer<ImageProvider<Object>?>();
    final newer = Completer<ImageProvider<Object>?>();
    var reads = 0;
    Future<ImageProvider<Object>?> resolve() => switch (++reads) {
          1 => Future.value(MemoryImage(_png(2))),
          2 => older.future,
          _ => newer.future,
        };
    await tester.pumpWidget(_page('one', resolve));
    await _waitForWidth(tester, 2);
    App.localDataVersion.value++;
    await tester.pump();
    _expectVisible(tester);
    App.localDataVersion.value++;
    await tester.pump();
    _expectVisible(tester);
    newer.complete(MemoryImage(_png(6)));
    await _waitForWidth(tester, 6, preserve: true);
    older.complete(MemoryImage(_png(4)));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      _expectVisible(tester);
      expect(_width(tester), 6);
    }
  });

  for (final boundary in ['作品', '服务配置', '服务运行', '账号来源', '清理']) {
    testWidgets('$boundary 变化清除旧帧，之前本地刷新的晚到结果无效', (tester) async {
      final oldRefresh = Completer<ImageProvider<Object>?>();
      final current = Completer<ImageProvider<Object>?>();
      var reads = 0;
      Future<ImageProvider<Object>?> resolve() => switch (++reads) {
            1 => Future.value(MemoryImage(_png(2))),
            2 => oldRefresh.future,
            _ => current.future,
          };
      await tester.pumpWidget(_page('one', resolve));
      await _waitForWidth(tester, 2);
      App.localDataVersion.value++;
      await tester.pump();
      _expectVisible(tester);
      switch (boundary) {
        case '作品':
          await tester.pumpWidget(_page('two', resolve));
        case '服务配置':
          App.serviceConfigVersion.value++;
        case '服务运行':
          App.serviceRuntimeVersion.value++;
        case '账号来源':
          ComicSource.availabilityChanges.value++;
        case '清理':
          CoverCache.instance.invalidateViewIdentity();
          await tester.pumpWidget(_page('one', resolve));
      }
      await tester.pump();
      expect(find.byKey(_placeholder), findsOneWidget);
      expect(_width(tester), isNull);
      oldRefresh.complete(MemoryImage(_png(4)));
      await tester.pump();
      expect(find.byKey(_placeholder), findsOneWidget);
      current.complete(MemoryImage(_png(6)));
      await _waitForWidth(tester, 6);
      expect(reads, 3);
      expect(tester.takeException(), isNull);
    });
  }

  for (final failure in ['空结果', '解析异常', '坏图片']) {
    testWidgets('$failure 不永久保留旧画面，之后刷新可以恢复', (tester) async {
      var reads = 0;
      Future<ImageProvider<Object>?> resolve() async {
        if (++reads == 1) return MemoryImage(_png(2));
        if (reads > 2) return MemoryImage(_png(6));
        return switch (failure) {
          '空结果' => null,
          '解析异常' => throw StateError('封面不可用'),
          _ => MemoryImage(Uint8List.fromList([1, 2, 3])),
        };
      }

      await tester.pumpWidget(_page('one', resolve));
      await _waitForWidth(tester, 2);
      App.localDataVersion.value++;
      for (var i = 0; i < 100; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)));
        await tester.pump();
        if (find.byKey(_placeholder).evaluate().isNotEmpty) break;
      }
      expect(find.byKey(_placeholder), findsOneWidget);
      expect(_width(tester), isNull);
      expect(tester.takeException(), isNull);
      App.localDataVersion.value++;
      await _waitForWidth(tester, 6);
      expect(tester.takeException(), isNull);
    });
  }
}
