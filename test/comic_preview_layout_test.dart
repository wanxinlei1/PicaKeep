// venera 风格网格：手机固定 3 列（宽屏按单元最大 130 自然增列）、比例 0.68、
// 圆角 8 + outline 实色描边、图 contain 居中、图下默认正文页码；
// 单元内边距照 venera：可用宽 < 600 时 4dp，否则 8dp。
//
// 形态是横向 `PageView` 手动翻页（一页 = 一屏，手机 9 个单元；不是写死的批大小）；
// **停在最后一页**时自动预取下一批（替代旧的「连续滚动滚到底」触发）。
//
// 缩略图不碰网络：`loadThumbnail` 注入真实的 200x280 PNG，并走真实
// [StreamImageProvider]「取字节 → 解码 → 画」链路。
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';

ComicPreviewDocument _document({int count = 6, Uri? next}) =>
    ComicPreviewDocument([
      for (var page = 1; page <= count; page++)
        ComicPreviewEntry(
            pageNumber: page,
            target: Uri.parse('https://example.org/s/a/$page'))
    ], next: next);

final _png = img.encodePng(
    img.Image(width: 200, height: 280)..clear(img.ColorRgb8(120, 90, 60)));

class _Harness {
  _Harness(this.tester, {this.count = 6, this.next});
  final WidgetTester tester;
  final int count;
  final Uri? next;
  final pages = <int>[];
  final requests = <Uri>[];
  int failures = 0;
  StreamImageAbortSignal? documentAbort;
  var scope = 'account-a';
  late ScrollController controller;
  Finder get preview => find.byType(BoundedComicPreview);

  Future<void> pump() async {
    controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                controller: controller,
                child: BoundedComicPreview(
                  document: _document(count: count, next: next),
                  scope: scope,
                  currentScope: () => scope,
                  headers: (_) => const {},
                  onRead: (page) async => pages.add(page),
                  loadThumbnail: (uri, abort) async {
                    requests.add(uri);
                    return StreamImageLoadResult(
                        stream: Stream.value(_png),
                        expectedTotalBytes: _png.length);
                  },
                  loadDocumentWithAbort: (uri, abort) async {
                    documentAbort = abort;
                    if (failures > 0) {
                      failures--;
                      throw StateError('synthetic page failure');
                    }
                    return _document(count: 4, next: null);
                  },
                )))));
    await settle();
  }

  /// 解码是真异步（`runAsync`），所以有限次等待而不是 pumpAndSettle。
  Future<void> settle([int rounds = 12]) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

}

void main() {
  testWidgets(
      'grid geometry: fixed columns from layout, 0.68 ratio, radius 8 outline border and default page labels',
      (tester) async {
    final harness = _Harness(tester, count: 6);
    await harness.pump();
    expect(tester.takeException(), isNull);

    final grid = tester.widget<SliverGrid>(find.descendant(
        of: harness.preview, matching: find.byType(SliverGrid)));
    expect(grid.gridDelegate,
        isA<SliverGridDelegateWithFixedCrossAxisCount>());
    final delegate =
        grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount;
    expect(delegate.crossAxisCount, ComicPreviewLayout.of(800).columns);
    expect(delegate.crossAxisCount, 7, reason: '800 宽按 130 上限自然排 7 列');
    expect(delegate.childAspectRatio, 0.68);

    // 单元矩形 = 网格项矩形（cell 由 SliverGrid 的 delegate 直接给出）。
    // 本文件不钉视口（默认 800x600）：可用宽 800 ≥ changePoint 600，所以单元
    // 内边距是 venera 的宽屏值 8dp。
    final cells = find
        .descendant(of: harness.preview, matching: find.byType(Padding))
        .evaluate()
        .where((element) =>
            element.widget is Padding &&
            (element.widget as Padding).padding == const EdgeInsets.all(8))
        .toList();
    expect(cells, hasLength(6));
    final rects = cells
        .map((element) =>
            (element.renderObject as RenderBox).localToGlobal(Offset.zero) &
            (element.renderObject as RenderBox).size)
        .toList();
    for (final rect in rects) {
      expect(rect.width, lessThanOrEqualTo(130.0), reason: '宽屏单元最大宽 130');
      expect(rect.width / rect.height, closeTo(0.68, 0.01), reason: '单元比例 0.68');
    }

    // 圆角 8 + `outline` 实色描边（与 venera 一致）：每个单元一个。
    final scheme = Theme.of(tester.element(harness.preview)).colorScheme;
    final outlined = find.descendant(
        of: harness.preview,
        matching: find.byWidgetPredicate((widget) {
          if (widget is! DecoratedBox) return false;
          final decoration = widget.decoration;
          if (decoration is! BoxDecoration) return false;
          final border = decoration.border;
          return decoration.borderRadius == BorderRadius.circular(8) &&
              border is Border &&
              border.top.width > 0;
        }));
    expect(outlined, findsNWidgets(6));
    for (final element in outlined.evaluate()) {
      final decoration =
          (element.widget as DecoratedBox).decoration as BoxDecoration;
      final color = (decoration.border as Border).top.color;
      expect(color, scheme.outline, reason: 'outline 实色描边');
      expect(color, isNot(scheme.outlineVariant),
          reason: '不是降 alpha 的 outlineVariant');
    }

    // 图下只写页码（venera `Text((index + 1).toString())`，不加 style）。
    for (var page = 1; page <= 6; page++) {
      expect(find.descendant(of: harness.preview, matching: find.text('$page')),
          findsOneWidget,
          reason: '第 $page 格页码');
    }
    // PageView 形态下页码指示是「第 x / y 页」，单元里只有数字；这里断言没有「第 N 页」
    // 这类**单元**文案（翻页条的「第 1 / 1 页」不算）。
    expect(find.text('第 1 页，点击阅读'), findsNothing);

    // 缩略图在点击(InkWell)层，页码文本在热区外——点单元热区的中心。
    // 按 widget 属性找单元（Semantics.label），不依赖语义树是否已建立。
    final tile3 = find.byWidgetPredicate((widget) =>
        widget is Semantics && widget.properties.label == '第 3 页，点击阅读');
    await tester.tapAt(tester.getCenter(tile3));
    expect(harness.pages, [3], reason: '点单元跳到阅读器对应页');
  });

  // 旧用例「连续滚动到底自动加载」换成翻页形态下的对应行为：**停在最后一页**
  // 时自动预取下一批。这里首屏 3 条 = 1 页（首页即末页），挂载后就会预取。
  testWidgets('last page prefetches the next document page',
      (tester) async {
    final harness = _Harness(
        tester, count: 3, next: Uri.parse('https://example.org/g/42/?p=1'));
    await harness.pump();
    expect(harness.documentAbort, isNotNull, reason: '末页（首页即末页）触发预取');
    await harness.settle();

    // 预取到第 2 批（_document(count: 4) 取的是页码 1..4，与首批去重后
    // 只剩第 4 页是新的）：总页数变成 1，页码指示仍停在首页。
    expect(find.text('4', skipOffstage: false), findsOneWidget);
    expect(find.text('1', skipOffstage: false), findsOneWidget,
        reason: '追加而不是替换');
    expect(tester.takeException(), isNull);
  });

  testWidgets('paging has no batch buttons', (tester) async {
    final harness = _Harness(
        tester, count: 3, next: Uri.parse('https://example.org/g/42/?p=1'));
    await harness.pump();
    expect(find.text('下一批'), findsNothing);
    expect(find.text('上一批'), findsNothing);
    expect(find.text('已到最后一批'), findsNothing);
  });

  testWidgets('普通缩略图按 contain 居中放进格子：不裁切、不变形、上下留白', (tester) async {
    // 200x100 横图，左侧 25% 绿色、其余棕色。手机（390）格子的图区约 116.7x151.3
    //（竖长）：contain 按**宽度**贴满、等比缩放到 116.7x58.3 居中，上下留白。
    // 这一张图能同时排除三种错误实现：
    // - cover：上下会被画满、左侧绿色会被裁掉；
    // - fill（拉伸进整个图区）：上下也会被画满，且图像比例被拉成图区比例；
    // - 直接画整张雪碧图 / 不缩放：画出的高度不会是「图区宽 × 100/200」。
    final source = img.Image(width: 200, height: 100)
      ..clear(img.ColorRgb8(120, 90, 60));
    img.fillRect(source,
        x1: 0, y1: 0, x2: 49, y2: 99, color: img.ColorRgb8(0, 255, 0));
    final bytes = img.encodePng(source);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final boundary = GlobalKey();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: RepaintBoundary(
                    key: boundary,
                    child: BoundedComicPreview(
                      // 必须带 `thumbnail`，否则单元画的是「预览不可用」占位、
                      // 根本不会创建 `_PreviewPainter`（本文件其它用例只断言
                      // 页码/几何，所以不需要缩略图）。
                      document: ComicPreviewDocument([
                        ComicPreviewEntry(
                            pageNumber: 1,
                            target: Uri.parse('https://example.org/s/a/1'),
                            thumbnail:
                                Uri.parse('https://example.org/t/1.png')),
                      ]),
                      scope: 'account-a',
                      currentScope: () => 'account-a',
                      headers: (_) => const {},
                      onRead: (_) async {},
                      loadThumbnail: (uri, abort) async =>
                          StreamImageLoadResult(
                              stream: Stream.value(bytes),
                              expectedTotalBytes: bytes.length),
                    ))))));
    final painter = find.byWidgetPredicate((widget) =>
        widget is CustomPaint &&
        widget.painter.runtimeType.toString() == '_PreviewPainter');
    for (var i = 0; i < 40 && painter.evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    expect(painter, findsOneWidget);
    expect(tester.takeException(), isNull);

    // 手机单元内边距是 venera 的 4dp（不是宽屏的 8dp）。
    final tilePadding = tester.widget<Padding>(find
        .descendant(
            of: find.byWidgetPredicate((widget) =>
                widget is Semantics &&
                widget.properties.label == '第 1 页，点击阅读'),
            matching: find.byType(Padding))
        .first);
    expect(tilePadding.padding, const EdgeInsets.all(4),
        reason: '手机（宽 < 600）单元内边距 4dp');

    final box =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final captured = (await tester.runAsync(() => box.toImage(pixelRatio: 1)))!;
    final raw = (await tester.runAsync(
        () => captured.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    final origin = box.localToGlobal(Offset.zero);
    ({int r, int g, int b, int a}) at(double x, double y) {
      final px = (x - origin.dx).floor();
      final py = (y - origin.dy).floor();
      final offset = (py * captured.width + px) * 4;
      return (
        r: raw.getUint8(offset),
        g: raw.getUint8(offset + 1),
        b: raw.getUint8(offset + 2),
        a: raw.getUint8(offset + 3),
      );
    }

    final area = tester.getRect(painter);
    // contain：左右贴满（左边缘是原图左端 → 绿色），上下留白（透明）。
    expect(at(area.left + 2, area.center.dy).g, 255,
        reason: '左边缘是原图左端（contain 不裁切）');
    expect(at(area.center.dx, area.top + 2).a, 0,
        reason: '顶部留白（cover / fill 会画满）');
    expect(at(area.center.dx, area.bottom - 2).a, 0, reason: '底部留白');
    expect(at(area.center.dx, area.center.dy),
        (r: 120, g: 90, b: 60, a: 255),
        reason: '中心是图像');

    // 垂直方向画出的高度 = 图区宽 × (原图高/原图宽)：等比缩放，不拉伸。
    int? top, bottom;
    final px = (area.center.dx - origin.dx).floor();
    for (var y = (area.top + 3 - origin.dy).floor();
        y <= (area.bottom - 3 - origin.dy).floor();
        y++) {
      final offset = (y * captured.width + px) * 4;
      if (raw.getUint8(offset + 3) > 200) {
        top ??= y;
        bottom = y;
      }
    }
    expect(top, isNotNull, reason: '图区中间应有画出的图');
    expect((bottom! - top! + 1).toDouble(), closeTo(area.width / 2, 2),
        reason: '200x100 横图等比缩放后高度是图区宽的一半');
    captured.dispose();
  });

}