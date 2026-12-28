/// 065 · 已下载页多选选中框的**几何回归网**（取代 007 的 3px 内缩口径）。
///
/// ## 为什么改写
///
/// 007 的结论是"装饰层内缩 3px + 圆角 13"，用来解决"框贴卡边被裁、没包住"。
/// 真机观感证明那套反而制造了问题：3px 内缩在卡片外沿与描边之间留出一圈
/// **白环**，1.6 全色描边 + 未裁剪的方形渐变在 13 圆角四角**溢色**（用户读成
/// "多余阴影"）。055 的"不要外置 / 加 `Clip.none` / 保留 3px"一并被 065 取代。
///
/// 065 口径（与收藏夹/下载管理器同一套）：`ComicSelectionFrame` 把装饰层**放在
/// 卡片外面**、**贴卡边**，`margin` 在框外（竖 2 / 横 4），描边
/// `1.2 @ primary 75%`、填充 `primary 14%`、无渐变、无阴影。`BorderSide` 默认
/// `strokeAlignInside`，所以"外侧半线被 `ClipRRect` 裁掉"这个 007 的立论前提
/// 本身不成立 —— 框根本不在裁切容器里。
///
/// 本文件守的数值契约：
/// 1. `download-selection-*`（`frameKey` 的 `DecoratedBox`）Rect ==
///    `download-card-*`（卡片那一层 `ClipRRect`）Rect —— 贴卡边、零内缝；
/// 2. 装饰参数 1.2 / .75 / .14、radius 16、无渐变无阴影；
/// 3. 间距：单列时左右屏边 8（`SliverPadding` 4 + margin 4）、两卡纵向 4；
/// 4. **不存在** 3px 白环（框与卡片之间没有额外留白）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/state_controller.dart';
import 'package:picakeep/pages/download_page.dart';

void main() {
  testWidgets('已下载页选中框贴卡片外沿：Rect 相等、radius 16、1.2@75%、fill .14、无渐变无阴影',
      (tester) async {
    // 给每件作品一个**真实存在**的封面文件：否则 `coverFor` 会一路落到
    // `DownloadManager().getCover()`，而测试环境里下载根目录未初始化，
    // `_comicPath` 会因 `path == null` 抛 null check 异常 —— 那是测试环境缺件，
    // 不是我们要测的几何。`CustomDownloadedItem.localCoverPath` 要求文件存在。
    final cover = File(
        '${Directory.systemTemp.path}/pk065_cover_${DateTime.now().microsecondsSinceEpoch}.png')
      ..writeAsBytesSync(const <int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
      ]);
    addTearDown(() {
      if (cover.existsSync()) cover.deleteSync();
    });

    CustomDownloadedItem item(String id) => CustomDownloadedItem(
          downloadedEps: const <int>[1],
          id: id,
          name: '作品 $id',
          subTitle: '作者',
          tags: const <String>[],
          sourceKey: 'jm',
          sourceName: 'JM',
          cover: cover.path,
          comicId: id,
        );

    await tester.pumpWidget(const MaterialApp(home: DownloadPage()));
    await tester.pump();

    final logic = StateController.find<DownloadPageLogic>();

    // 直接塞两件作品并进多选态：本文件只关心几何，不关心真实扫描/加载链路
    // （真实链路由 download_favorite_refresh_test.dart 等既有测试覆盖）。
    logic.comics = <DownloadedItem>[item('jm777'), item('jm778')];
    logic.baseComics = List<DownloadedItem>.of(logic.comics);
    logic.selected = <bool>[true, false];
    logic.selectedNum = 1;
    logic.selecting = true;
    logic.update();
    await tester.pump();
    await tester.pump();
    // 装饰用 `TweenAnimationBuilder` 从"未选中"过渡到"选中"（160ms）；
    // 断言终态前必须把这段动画走完，否则读到的是中间透明度。
    await tester.pump(const Duration(milliseconds: 200));

    final frameKey = find.byKey(const ValueKey('download-selection-jm777'));
    final cardKey = find.byKey(const ValueKey('download-card-jm777'));
    final cardKey2 = find.byKey(const ValueKey('download-card-jm778'));

    // R13：frameKey 常驻，未选中的第二张卡也在树里（只把颜色置透明）。
    expect(frameKey, findsOneWidget);
    expect(cardKey, findsOneWidget);
    expect(cardKey2, findsOneWidget,
        reason: '未选中的卡片也必须带 download-card-* 锚点（框常驻语义）');
    expect(
      find.byKey(const ValueKey('download-selection-jm778')),
      findsOneWidget,
      reason: 'frameKey 常驻：未选中也在树里，不能用 findsNothing 判断"没选中"',
    );

    // 装饰层是卡片的**祖先**（065 把框移到了卡片外面）。
    expect(
      find.descendant(of: frameKey, matching: cardKey),
      findsOneWidget,
      reason: 'download-selection-*（DecoratedBox）必须是 download-card-* 的祖先',
    );
    final frameRect = tester.getRect(frameKey);
    final cardRect = tester.getRect(cardKey);
    expect(frameRect, cardRect,
        reason: '框必须贴卡片外沿：装饰层 Rect 与卡片 Rect 完全相等，'
            '不允许再出现 007 的 3px 内缩白环');

    // 1.2 / .75 / .14 / radius 16 / 无渐变无阴影
    final decoration =
        tester.widget<DecoratedBox>(frameKey).decoration as BoxDecoration;
    expect(decoration.borderRadius, BorderRadius.circular(16),
        reason: '框圆角必须与卡片 ClipRRect 的 16 同心');
    final border = decoration.border! as Border;
    expect(border.top.width, 1.2, reason: '描边宽度 1.2（007 的 1.6 已废弃）');
    expect(border.top.color.a, moreOrLessEquals(0.75, epsilon: 0.001),
        reason: '描边 primary@75%（007 的全色已废弃）');
    expect(decoration.color!.a, moreOrLessEquals(0.14, epsilon: 0.001),
        reason: '填充 primary@14%（007 的 .22 已废弃）');
    expect(decoration.gradient, isNull, reason: '无渐变：旧的 .14→.28 竖向渐变是四角溢色的来源');
    expect(decoration.boxShadow, isNull,
        reason: '无阴影：用户读成"多余阴影"的是 3px 白环 + 渐变，不是真阴影，也不许补一个');

    // 未选中那张：装饰层常在但颜色透明，几何与选中态一致。
    final idle = tester
        .widget<DecoratedBox>(
            find.byKey(const ValueKey('download-selection-jm778')))
        .decoration as BoxDecoration;
    expect(idle.color!.a, 0);
    expect((idle.border! as Border).top.color.a, 0);
    expect((idle.border! as Border).top.width, 1.2,
        reason: '描边宽度必须常驻 —— border: null → 非 null 会让 tween 失败并跳布局');

    // 间距：单列（800 宽下 maxCrossAxisExtent=650 → crossItems=2；这里用窄屏
    // 保证单列）改用 390 宽重新布局后断言左右屏边 8。
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    logic.update();
    await tester.pump();
    await tester.pump();

    final narrowCard = tester.getRect(cardKey);
    final narrowCard2 = tester.getRect(cardKey2);
    expect(narrowCard.left, moreOrLessEquals(8, epsilon: 0.01),
        reason: '屏边 = SliverPadding 4 + margin 4 = 8');
    expect(narrowCard.right, moreOrLessEquals(390 - 8, epsilon: 0.01),
        reason: '右侧同理 8');
    expect(
        narrowCard2.top - narrowCard.bottom, moreOrLessEquals(4, epsilon: 0.01),
        reason: '两卡纵向间距 = 上下 margin 2+2 = 4');

    // 卡片高度仍是 160（item 164 - 2*margin 2），`layout.dart` 零改动。
    expect(narrowCard.height, moreOrLessEquals(160, epsilon: 0.01),
        reason: '已下载卡片仍 160 高（item 164 未改）');

    expect(tester.takeException(), isNull);
  });

  // 计划 §7 第 10 条：390×844 / 800×400 横屏 / 1.3 倍字号三档都不能溢出。
  // P0a 只验了 390 宽，另外两档按回写承诺随 P0b 补齐。
  for (final spec in <({String name, Size size, double textScale})>[
    (name: '390×844', size: const Size(390, 844), textScale: 1),
    (name: '800×400 横屏', size: const Size(800, 400), textScale: 1),
    (name: '390×844 + 1.3 倍字号', size: const Size(390, 844), textScale: 1.3),
  ]) {
    testWidgets('已下载页无 overflow：${spec.name}', (tester) async {
      final cover = File(
          '${Directory.systemTemp.path}/pk065_ovf_${DateTime.now().microsecondsSinceEpoch}.png')
        ..writeAsBytesSync(const <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ]);
      addTearDown(() {
        if (cover.existsSync()) cover.deleteSync();
      });

      CustomDownloadedItem item(int index) => CustomDownloadedItem(
            downloadedEps: const <int>[1],
            id: 'jm${900 + index}',
            name: '深海图书馆的午后借阅记录与那些未曾归还的书页 $index',
            subTitle: '作者 $index',
            tags: const <String>['标签一', '标签二'],
            sourceKey: 'jm',
            sourceName: 'JM',
            cover: cover.path,
            comicId: 'jm${900 + index}',
          );

      tester.view.physicalSize = spec.size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(colorSchemeSeed: Colors.purple),
        home: MediaQuery(
          data: MediaQueryData(
            textScaler: TextScaler.linear(spec.textScale),
          ),
          child: const DownloadPage(),
        ),
      ));
      await tester.pump();

      final logic = StateController.find<DownloadPageLogic>();
      logic.comics = <DownloadedItem>[for (var i = 0; i < 6; i++) item(i)];
      logic.baseComics = List<DownloadedItem>.of(logic.comics);
      logic.selected = List<bool>.filled(6, false);
      logic.selectedNum = 0;
      logic.selecting = false;
      logic.update();
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull, reason: '${spec.name} 下不得溢出');

      // 选中第一张（160ms 过渡走完）后再验一次：选中不改变任何布局量。
      logic.selected[0] = true;
      logic.selectedNum = 1;
      logic.selecting = true;
      logic.update();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull,
          reason: '${spec.name} 下选中态不得溢出');

      // 滚动到列表末尾：长列表在窄高视口里必须能滚到底且不抛异常。
      //
      // 分多次小幅 drag 而不是一次 -2000：一次性大位移在 800×400 下会触发
      // ballistic 回弹，末尾项可能在回弹过程中又被移出视口，断言会假红。
      final view = find.byType(CustomScrollView);
      for (var attempt = 0; attempt < 8; attempt++) {
        if (find.textContaining('书页 5').evaluate().isNotEmpty) break;
        await tester.drag(view, const Offset(0, -400));
        await tester.pump();
        // 140ms 的滚动空闲计时器（`setScrollInteracting`）必须走完，
        // 否则测试结束时会报 "A Timer is still pending"。
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(find.textContaining('书页 5'), findsOneWidget,
          reason: '${spec.name} 下滚到末尾最后一项可见');
      expect(tester.takeException(), isNull);
    });
  }
}
