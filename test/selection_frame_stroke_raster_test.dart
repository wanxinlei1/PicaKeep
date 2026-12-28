/// 065 · 下载管理器选中框的**逐像素**证据（取代 007 的「3px 内缩」栅格对照）。
///
/// ## 为什么要改成 pump 真实页面
///
/// 007 的旧版把一段**合成**的 `DecoratedBox` 栅格化来比较「`Positioned.fill` vs
/// 内缩 3px」，那只证明了合成结构的绘制，证明不了**真实卡片的层叠顺序**：
/// 框是否真的贴在卡片外沿、框与卡片之间有没有再生出白环、卡片内容有没有把
/// 描边盖住。065 把框移到了卡片外面（`ComicSelectionFrame` 的 `DecoratedBox`
/// 是 `ClipRRect` 的**祖先**），这些只有 pump 真实 `DownloadingPage` 才能验。
///
/// ## 立论换成「层叠顺序 / 贴卡边」，不再说「描边被裁」
///
/// `BorderSide` 默认 `strokeAlignInside`（Flutter SDK `borders.dart`），描边整条
/// 都在装饰层矩形**内侧**，根本不存在"外侧半线被 `ClipRRect` 裁掉"这回事。
/// 007 的"被裁掉一半"是错误立论，本文件不再引用。
///
/// ## 三条可测事实（pixelRatio 3）
///
/// 1. **框贴卡边**：卡片左边缘中线处，从图像里卡片左边界起，第一个非卡片底色
///    的像素是描边色（primary@75% 与卡片底色混合后的颜色），gap = 0 —— 没有
///    007 那样的 3 逻辑像素白环；
/// 2. **框外无描边**：卡片左边界再往左 4 个**栅格**像素内不存在描边像素
///    （框不会画到 `margin` 区域里）；
/// 3. **框内无白环**：卡片左边界往右 3 个逻辑像素内先出现的是描边/填充，而不是
///    "先露出卡片底色再出现描边"的旧形态。
///
/// 参数与 `test/downloading_page_test.dart` 共用同一套 fake 队列。
library;

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/pages/downloading/downloading_page.dart';

/// 与 `downloading_page_test.dart` 同构的 fake 队列（只提供固定任务列表）。
class _RasterQueue extends OnlineDownloadManager {
  _RasterQueue(this.items) : super.forTesting(downloadRoot: '');

  final List<OnlineDownloadTask> items;

  @override
  List<OnlineDownloadTask> get tasks => List.of(items);
}

OnlineDownloadTask _task(String id, String title) {
  return OnlineDownloadTask.picacg(
    comic: PicacgComicItem.fromApi(
      json: {'_id': id, 'title': title},
      eps: List.generate(44, (index) => '${index + 1}'),
      recommendation: const [],
    ),
  )
    ..totalEps = 44
    ..chapterIndexes = List.generate(12, (index) => index)
    ..currentEp = 2
    ..currentEpName = '02'
    ..totalPages = 10
    ..currentPage = 3;
}

/// 描边判定：`primary@75%` 叠在卡片白底上后是明显的紫色调。
///
/// 判据不写死具体通道值，而是"蓝/红显著高于绿"（紫），且饱和度足够 ——
/// `ColorScheme.fromSeed(purple)` 的 primary 是 `#65558F` 一族。
bool _isStroke(int r, int g, int b) {
  final maxRB = r > b ? r : b;
  return maxRB - g > 12 && b > 60 && maxRB > 80;
}

void main() {
  const double ratio = 3;

  testWidgets('管理器选中框贴卡片外沿：边缘像素出描边、框外无描边、框内无白环',
      (tester) async {
    tester.view.physicalSize = const Size(390 * ratio, 400 * ratio);
    tester.view.devicePixelRatio = ratio;
    addTearDown(tester.view.reset);

    final manager = _RasterQueue([
      _task('raster-first', 'Raster queue item'),
    ]);
    addTearDown(manager.version.dispose);

    final boundaryKey = GlobalKey();

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: true,
          colorSchemeSeed: const Color(0xFF6750A4),
        ),
        home: RepaintBoundary(
          key: boundaryKey,
          child: ColoredBox(
            color: const Color(0xFFFFFFFF),
            child: DownloadingPage(manager: manager),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 真实长按进入多选并选中这张卡（走用户路径，不手工拼装饰）。
    await tester.longPress(find.text('Raster queue item'));
    await tester.pumpAndSettle();
    // `ComicSelectionFrame` 的 160ms 过渡必须走完，否则描边还是透明的中间态。
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选择 1 个项目'), findsOneWidget);

    final cardFinder = find.byKey(const ValueKey('download-card-raster-first'));
    expect(cardFinder, findsOneWidget);
    final cardRect = tester.getRect(cardFinder);
    final frameRect =
        tester.getRect(find.byKey(const ValueKey('download-selection-raster-first')));
    expect(frameRect, cardRect,
        reason: '框必须与卡片矩形完全一致（贴卡边、零内缝）');

    // `RepaintBoundary` 的局部坐标 → 整图坐标：取卡片左边缘中线。
    final boundary =
        boundaryKey.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final cardTopLeftInBoundary = cardRect.topLeft;
    expect(boundary.size.width, moreOrLessEquals(390, epsilon: 0.5));

    final ui.Image image =
        (await tester.runAsync(() => boundary.toImage(pixelRatio: ratio)))!;
    addTearDown(image.dispose);
    final data = (await tester.runAsync<ByteData?>(
        () => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    final bytes = data.buffer.asUint8List();
    final width = image.width;
    final height = image.height;

    // 卡片左边缘中线一行（整图坐标）。
    final y = ((cardRect.top + cardRect.height / 2) * ratio).round();
    final cardLeftPx = (cardTopLeftInBoundary.dx * ratio).round();
    expect(cardLeftPx, greaterThan(0));
    expect(y, greaterThan(0));
    expect(y, lessThan(height));

    int rAt(int x) => bytes[(y * width + x) * 4];
    int gAt(int x) => bytes[(y * width + x) * 4 + 1];
    int bAt(int x) => bytes[(y * width + x) * 4 + 2];

    var strokeAt = -1;
    for (var x = cardLeftPx; x < width; x++) {
      if (_isStroke(rAt(x), gAt(x), bAt(x))) {
        strokeAt = x;
        break;
      }
    }
    // ignore: avoid_print
    print('[065] raster=${width}x$height cardLeftPx=$cardLeftPx y=$y '
        'strokeAt=$strokeAt gapPx=${strokeAt - cardLeftPx}');

    // ── 事实 1：框贴卡边（gap = 0，容 1 个抗锯齿像素）──
    expect(strokeAt, isNot(-1), reason: '卡片左边缘中线必须扫到描边像素');
    expect(strokeAt - cardLeftPx, lessThanOrEqualTo(1),
        reason: '描边必须紧贴卡片外沿（007 的 3 逻辑像素 = 9 栅格像素白环已废弃）');

    // ── 事实 2：框外（margin 区）没有描边 ──
    for (var x = cardLeftPx - 4; x < cardLeftPx; x++) {
      expect(_isStroke(rAt(x), gAt(x), bAt(x)), isFalse,
          reason: '框外 4 栅格像素内不得出现描边（框不能画进 margin）');
    }

    // ── 事实 3：框内（卡片最左 3 逻辑像素）先出现描边而不是"白环 + 描边"──
    // 旧形态是：卡片底色露出 3px → 才轮到描边。新形态里描边就在边界上。
    const threeLogicalPx = 3 * ratio;
    expect(strokeAt - cardLeftPx, lessThan(threeLogicalPx),
        reason: '卡片边界起 3 逻辑像素内必须已经出现描边，不存在 007 的内缩白环');

    // ── 事实 4：描边不与卡片底色同色（证明真的画出来了）──
    final strokeR = rAt(strokeAt);
    final strokeG = gAt(strokeAt);
    final strokeB = bAt(strokeAt);
    expect(strokeR != 255 || strokeG != 255 || strokeB != 255, isTrue,
        reason: '描边像素不能是纯白（否则只是卡片底色，等于没画）');

    expect(tester.takeException(), isNull);
  });
}
