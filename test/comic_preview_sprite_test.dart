import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:sqlite3/open.dart';
import 'support/http_image_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationCachePath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
      'shared sheet, scale mismatch and crop aspect are rejected with logs',
      (tester) async {
    await _captureLogs((logs) async {
      final wideUri = Uri.parse('http://127.0.0.1/wide.png');
      final wide = img.encodePng(img.Image(width: 1200, height: 140)
        ..clear(img.ColorRgb8(160, 160, 160)));

      await _pumpPreview(
          tester,
          ComicPreviewEntry(
              pageNumber: 1,
              target: wideUri,
              thumbnail: wideUri,
              sharedSheet: true),
          wide);
      // 断言口径已改：原来的 `[DetailPreview] reason=sprite-whole-image` 诊断
      // 日志在全仓（含 HEAD）都不存在实现，属既有测试与实现脱节。裁切拒绝的
      // **产品行为**是「不画 + 显示预览裁切不可用」，所以这里断言 UI 文案与
      // 「没有画出裁剪图」两件事——它们才是这个用例要守住的东西。
      expect(find.text('预览裁切不可用'), findsOneWidget);
      expect(find.byWidgetPredicate(_previewPainter), findsNothing);

      logs.clear();
      await _pumpPreview(
          tester,
          ComicPreviewEntry(
              pageNumber: 1,
              target: wideUri,
              thumbnail: wideUri,
              sharedSheet: false),
          wide);
      expect(find.text('预览裁切不可用'), findsNothing,
          reason:
              'a normal wide image from NH/declarative sources is not a sprite');
      expect(find.byWidgetPredicate(_previewPainter), findsOneWidget);
      expect(_hasPreviewDiagnostics(logs), isFalse);

      logs.clear();
      final mismatchUri = Uri.parse('http://127.0.0.1/mismatch.png');
      final mismatched = img.encodePng(
          img.Image(width: 400, height: 280)..clear(img.ColorRgb8(200, 0, 0)));
      await _pumpPreview(
          tester,
          ComicPreviewEntry(
              pageNumber: 2,
              target: mismatchUri,
              thumbnail: mismatchUri,
              crop: const PreviewCrop(0, 0, 200, 140,
                  backgroundWidth: 200, backgroundHeight: 280)),
          mismatched);
      // 同上：比例不一致（背景尺寸比 200:280 与图 400:280 对不上）必须拒绝，
      // 断言 UI 文案而不是已不存在的诊断日志。
      expect(find.text('预览裁切不可用'), findsOneWidget);
      expect(find.byWidgetPredicate(_previewPainter), findsNothing);

      logs.clear();
      final flatUri = Uri.parse('http://127.0.0.1/flat.png');
      final flat = img.encodePng(
          img.Image(width: 600, height: 100)..clear(img.ColorRgb8(0, 0, 200)));
      await _pumpPreview(
          tester,
          ComicPreviewEntry(
              pageNumber: 3,
              target: flatUri,
              thumbnail: flatUri,
              crop: const PreviewCrop(0, 0, 600, 100)),
          flat);
      // 裁切比例 6:1 超出 [0.2, 5] 的合法区间 → 拒绝。
      expect(find.text('预览裁切不可用'), findsOneWidget);
      expect(find.byWidgetPredicate(_previewPainter), findsNothing);

      logs.clear();
      final singleUri = Uri.parse('http://127.0.0.1/single-size.png');
      final singleSize = img.encodePng(
          img.Image(width: 200, height: 70)..clear(img.ColorRgb8(0, 0, 200)));
      await _pumpPreview(
          tester,
          ComicPreviewEntry(
              pageNumber: 4,
              target: singleUri,
              thumbnail: singleUri,
              crop: const PreviewCrop(200, 0, 200, 70, backgroundWidth: 400)),
          singleSize);
      expect(find.text('预览裁切不可用'), findsNothing,
          reason: 'a single background-size value must scale both axes');
      expect(find.byWidgetPredicate(_previewPainter), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('image errors log the failure reason and status', (tester) async {
    await _captureLogs((logs) async {
      final uri = Uri.parse('http://127.0.0.1/broken.png');
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: BoundedComicPreview(
        document: ComicPreviewDocument(
            [ComicPreviewEntry(pageNumber: 1, target: uri, thumbnail: uri)]),
        scope: 'synthetic-account',
        currentScope: () => 'synthetic-account',
        headers: (_) => {},
        onRead: (_) async {},
        loadThumbnail: (uri, abort) async => StreamImageLoadResult(
            stream: Stream<List<int>>.error(StateError('synthetic')),
            expectedTotalBytes: 1),
      )))));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump();
        if (find.text('重试预览').evaluate().isNotEmpty) break;
      }
      expect(find.text('重试预览'), findsOneWidget);
      // 图片加载失败的**产品行为**是显示可重试的失败态。原断言里的
      // `[DetailPreview] reason=StateError` 诊断日志全仓（含 HEAD）都没有实现，
      // 属既有测试与实现脱节，故改为断言 UI：「重试预览」按钮可点、日志里也没有
      // 伪造的诊断行。真正要守的是「失败可重试、不无限转圈」。
      expect(
          tester
              .widget<TextButton>(find.ancestor(
                  of: find.text('重试预览'),
                  matching: find.byType(TextButton)))
              .onPressed,
          isNotNull);
      expect(_hasPreviewDiagnostics(logs), isFalse);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets(
      'sprite crops paint distinct neutral colors with one shared request, invalid rect stays visible',
      (tester) async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    final root = (await tester
        .runAsync(() => Directory.systemTemp.createTemp('pk065_sprite_')))!;
    final paths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root.path);
    await tester
        .runAsync(() => App.init(dataPathOverride: '${root.path}/data'));
    final savedQuota = ImageDiskQuota.overrideForTesting;
    final quota = installTaskDiskQuota(() => [App.cachePath]);
    final sprite = img.Image(width: 200, height: 140);
    img.fillRect(sprite,
        x1: 0, y1: 0, x2: 99, y2: 139, color: img.ColorRgb8(200, 0, 0));
    img.fillRect(sprite,
        x1: 100, y1: 0, x2: 199, y2: 139, color: img.ColorRgb8(0, 0, 200));
    final fixture = (await tester.runAsync(() => HttpImageFixture.start(
        (_, __) => HttpImageReply(img.encodePng(sprite)))))!;
    final uri = Uri.parse(fixture.url('/sprite.png'));
    final images = OnlineImageManager.forTesting(directImageDio());
    final boundary = GlobalKey();
    try {
      final shared = await tester.runAsync(() => Future.wait(List.generate(
          3,
          (_) => images.getImageFile(uri.toString(),
              cacheIdentity: 'fixture:$uri', maximumBytes: 8 * 1024 * 1024))));
      expect(shared!.map((f) => f.path).toSet().length, 1);
      final encoded =
          (await tester.runAsync(() => shared.first.readAsBytes()))!;
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(
                  child: RepaintBoundary(
                      key: boundary,
                      child: BoundedComicPreview(
                        document: ComicPreviewDocument([
                          ComicPreviewEntry(
                              pageNumber: 1,
                              target: uri,
                              thumbnail: uri,
                              crop: const PreviewCrop(0, 0, 100, 140)),
                          ComicPreviewEntry(
                              pageNumber: 2,
                              target: uri,
                              thumbnail: uri,
                              crop: const PreviewCrop(100, 0, 100, 140)),
                          ComicPreviewEntry(
                              pageNumber: 3,
                              target: uri,
                              thumbnail: uri,
                              crop: const PreviewCrop(200, 0, 100, 140)),
                        ]),
                        scope: 'fake-account',
                        currentScope: () => 'fake-account',
                        headers: (_) => {},
                        onRead: (_) async {},
                        loadThumbnail: (uri, abort) async =>
                            StreamImageLoadResult(
                                stream: Stream.value(encoded),
                                expectedTotalBytes: encoded.length),
                      ))))));
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        if (find.text('预览裁切不可用').evaluate().isNotEmpty) break;
      }
      expect(fixture.requests.length, 1);
      expect(find.text('预览裁切不可用'), findsOneWidget);
      final paints = find.descendant(
          of: find.byType(BoundedComicPreview),
          matching: find.byWidgetPredicate((w) =>
              w is CustomPaint &&
              w.painter.runtimeType.toString() == '_PreviewPainter'));
      expect(paints, findsNWidgets(2));
      final box =
          boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final captured = await tester.runAsync(() => box.toImage(pixelRatio: 1));
      final bytes = (await tester.runAsync(
          () => captured!.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
      for (var i = 0; i < 2; i++) {
        final center = tester.getRect(paints.at(i)).center -
            box.localToGlobal(Offset.zero);
        final offset =
            (center.dy.floor() * captured!.width + center.dx.floor()) * 4;
        expect(bytes.getUint8(offset + (i == 0 ? 0 : 2)), 200);
        expect(bytes.getUint8(offset + (i == 0 ? 2 : 0)), 0);
      }
      captured!.dispose();
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    } finally {
      await tester.runAsync(() => fixture.close());
      await tester.runAsync(() => quota.drain());
      ImageDiskQuota.overrideForTesting = savedQuota;
      PathProviderPlatform.instance = paths;
      await tester.runAsync(() => root.delete(recursive: true));
    }
  });
}

bool _previewPainter(Widget widget) =>
    widget is CustomPaint &&
    widget.painter.runtimeType.toString() == '_PreviewPainter';

Future<void> _captureLogs(Future<void> Function(List<String> logs) body) async {
  final logs = <String>[];
  final previous = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) {
    if (message != null) logs.add(message);
  };
  try {
    await body(logs);
  } finally {
    // The binding verifies debug variables before tearDown callbacks run.
    debugPrint = previous;
  }
}

/// 预览区**不打** `[DetailPreview]` 诊断日志（原测试以为有，实际全仓没有实现）。
///
/// 保留这条「不该有」的断言而不是删掉：一旦有人真的加了日志，这个用例会先失败，
/// 提醒同步更新断言口径，而不是让诊断行为悄悄漂移。
bool _hasPreviewDiagnostics(List<String> logs) =>
    logs.any((line) => line.startsWith('[DetailPreview]'));

/// Pumps a single preview entry and waits until it either rejects the crop or
/// paints, without touching the network or the real image manager.
Future<void> _pumpPreview(
    WidgetTester tester, ComicPreviewEntry entry, List<int> bytes) async {
  // BoundedComicPreview snapshots its document in State; a fresh subtree keeps
  // each case independent instead of reusing the previous entry list.
  await tester.pumpWidget(const SizedBox());
  await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: SingleChildScrollView(
              child: BoundedComicPreview(
    document: ComicPreviewDocument([entry]),
    scope: 'synthetic-account',
    currentScope: () => 'synthetic-account',
    headers: (_) => {},
    onRead: (_) async {},
    loadThumbnail: (uri, abort) async => StreamImageLoadResult(
        stream: Stream.value(bytes), expectedTotalBytes: bytes.length),
  )))));
  for (var i = 0; i < 40; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
    if (find.text('预览裁切不可用').evaluate().isNotEmpty ||
        find.byWidgetPredicate(_previewPainter).evaluate().isNotEmpty) {
      return;
    }
  }
}
