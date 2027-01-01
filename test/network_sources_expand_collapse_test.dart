/// 81、130 号计划：收藏页网络源列表的展开收起、拖动排序与闪烁指引。
///
/// 真页面同时验证列表状态复用、操作区与分组页签的位置、手势范围、
/// 排序写入 pageOrder['favorites'] 和桌面按钮落点。
///
/// ## 为什么不复用 `local_favorite_groups_ui_test.dart` 的 harness
///
/// 那个文件用**真实 SQLite 组库**起 IO（且「取消时序」用例整文件跑会卡 10 分钟，
/// 见任务说明）。这里只关心**布局与配置写入**，不碰组库：注入假的
/// `ComicSource.sources`，组快照未就绪时 `_buildGroupFlow` 走"组数据未就绪"
/// 那一支。这不影响本文件的断言：需要在场/不在场的只有"网络源区"、"操作区"
/// 与"网络源列表"。
///
/// ⚠️ 页签条本身的点击（收起 + 切组）由 `local_favorite_groups_ui_test.dart` 里
/// 的 `分组 chip 点击收起网络源展开态并同时切组` 用例覆盖（那里有真实组库）。
library;

import 'dart:ui' show GestureSettings, PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/favorite_group_tab_strip.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
import 'package:picakeep/pages/favorites/network_sources_reorder_list.dart';
import 'package:picakeep/pages/favorites/network_sources_toggle_fab.dart';

/// 假源：只带 `favoriteData`，没有任何网络能力。
///
/// 收藏页的「网络」区只要求 `favoriteData != null`（读它的 `title`），所以这里
/// 用最小的可渲染配置。
ComicSource _fakeSource(String key, String title) => ComicSource.named(
      key: key,
      name: title,
      favoriteData: FavoriteData(
        key: '${key}_fav',
        title: title,
        loadComic: (page, [folder]) async => const Res([]),
      ),
      requiresLogin: false,
    );

/// 固定屏幕尺寸（逻辑 dp）。
void _size(WidgetTester tester, Size size, {double dpr = 2}) {
  tester.view.physicalSize = size * dpr;
  tester.view.devicePixelRatio = dpr;
  addTearDown(tester.view.reset);
}

/// 界面里所有网络源 Key（`NetworkSourceRow.keyOf` 的集中写法）。
List<String> _keys([int count = 6]) =>
    [for (var i = 0; i < count; i++) 'custom_test_$i'];

void main() {
  // 每个用例都重置「全局源注册表 + 设置」：收藏页读的是全局单例。
  late List<ComicSource> originalSources;
  late List<String> originalSettings;

  /// 每次 [MainFavoritesPage.debugNetworkSourceOrderSaver] 被调用时记录下来的
  /// `pageOrder['favorites']` 快照（即"拖动后写进配置的顺序"）。
  late List<List<String>> savedOrders;

  setUp(() {
    // 展开态如今也会写进跨页面实例的会话（`_FavoritesPageSession`）：上一条用例
    // 停在展开态时若不清，下一条一挂载就会先还原成展开。与组/夹会话状态同一
    // 口径，每条用例都从确定的根状态开始。
    MainFavoritesPage.debugResetSession();
    originalSources = List<ComicSource>.of(ComicSource.sources);
    originalSettings = List<String>.of(appdata.settings);
    savedOrders = <List<String>>[];
    // 页面级拖动用例要验"新顺序交给了保存入口"，而生产入口
    // `ComicSourcePreferences.saveConfig` 依赖 `path_provider` 插件（测试环境
    // 没有）。替身只记录配置对象，不落盘，也不改生产路径。
    MainFavoritesPage.debugNetworkSourceOrderSaver = (config) async {
      savedOrders.add(List<String>.of(config.pageOrder['favorites'] ?? const []));
    };
  });

  tearDown(() {
    MainFavoritesPage.debugResetSession();
    MainFavoritesPage.debugNetworkSourceOrderSaver = null;
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
  });

  /// 装 6 个网络源（超过可视高度，用来验展开态可滚动）。
  ///
  /// 用 `custom_` 前缀：声明式自定义源不受 R18 可见性开关影响
  /// （`ComicSourceSettings.isSourceListed`），测试不依赖那个开关的默认值。
  void installSources([int count = 6]) {
    ComicSource.sources
      ..clear()
      ..addAll([for (var i = 0; i < count; i++)
        _fakeSource('custom_test_$i', '测试源$i')]);
    appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
      r18SourcesVisible: false,
    ).encode();
  }

  final fab = find.byKey(networkSourcesToggleFabKey);
  final sourceList = find.byType(NetworkSourcesReorderList);
  final section = find.byKey(const ValueKey('network-sources-section'));
  final expandedList = find.byWidgetPredicate(
    (widget) => widget is NetworkSourcesReorderList && widget.expanded,
  );
  final actions = find.byType(FavoritesActionRow);
  Finder action(String label) =>
      find.descendant(of: actions, matching: find.text(label));

  double sectionHeight(WidgetTester tester) => tester.getSize(section).height;

  // 页面有常驻加载指示器，不能 pumpAndSettle。
  Future<void> settlePanel(WidgetTester tester) async {
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 渲染真页面。
  Future<void> pumpPage(WidgetTester tester,
      {Size size = const Size(420, 780), bool withAppBar = false}) async {
    _size(tester, size);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: Scaffold(
        appBar: withAppBar ? AppBar() : null,
        body: const MainFavoritesPage(),
      ),
    ));
    await settlePanel(tester);
  }

  /// 点悬浮按钮并等抽屉开合动画（220 ms）、`AnimatedSlide` 落位与栅格条目
  /// 的 fade-in（500 ms）全部走完。
  ///
  /// ⚠️ **不能用 `pumpAndSettle`**：收藏页里有常驻的加载指示器（组快照未就绪
  /// 时 `_buildGroupFlow` 那一段），`pumpAndSettle` 会一直等它稳定 → 超时。
  /// 所以按固定时长推进。
  ///
  /// 为什么要等这么久：`ReorderableBuilder` 的首帧 offset 登记挂在
  /// `postFrameCallback` 上，抽屉的 `AnimatedSlide`/`AnimatedOpacity` 每帧都在
  /// 重建子树，把这次登记往后推了几帧。没等够就长按 → 条目实体还停在
  /// `originalOrderId = -1`，松手时包里 `reorderList` 抛
  /// `RangeError: -1`（实测 200 ms 不够，推进 1.2 s 稳定；真机上 1.2 秒早就
  /// 过了，用户感觉不到）。
  Future<void> toggle(WidgetTester tester) async {
    await tester.tap(fab);
    await settlePanel(tester);
  }

  testWidgets('收起态与展开态：网络区变高把下面推走，再点回来', (tester) async {
    installSources();
    await pumpPage(tester);

    final initialState = tester.state(sourceList);
    final grid = find.descendant(of: sourceList, matching: find.byType(GridView));
    final gridElement = tester.element(grid);
    expect(fab, findsOneWidget, reason: '折叠态必须有一颗悬浮按钮');
    expect(expandedList, findsNothing, reason: '折叠态不该有铺满的网络源列表');
    expect(find.byType(FavoritesActionRow), findsOneWidget,
        reason: '折叠态操作区必须在树里');
    expect(find.text('测试源0'), findsOneWidget,
        reason: '折叠态仍能看见第一个网络源');
    final collapsedHeight = tester
        .getSize(find.byKey(const ValueKey('network-sources-section')))
        .height;

    // ── 点按钮 → 展开态 ───────────────────────────────────────────────────
    await toggle(tester);
    expect(expandedList, findsOneWidget, reason: '点按钮后必须出现铺满的网络源列表');
    expect(tester.state(sourceList), same(initialState));
    expect(tester.element(grid), same(gridElement));

    // **用户 2026-12-08 定稿**：展开是"网络区变高、把收藏夹网格推到视口外"，
    // 但**操作区和分组 chip 行必须仍然留在屏幕里可见可点** ——
    // "除排序和下面的分组不会置灰"说明这两块必须能被点到。
    // 第一版按"把下面全删掉"实现，用户看到的是"点了下面直接没了"。
    final expandedHeight = tester
        .getSize(find.byKey(const ValueKey('network-sources-section')))
        .height;
    expect(expandedHeight, greaterThan(collapsedHeight),
        reason: '展开态网络区必须比收起态高（把下面推走，而不是删掉）');
    expect(find.byType(FavoritesActionRow), findsOneWidget,
        reason: '展开态操作区必须仍然可见（「排序」要能点来闪网络源）');

    // 操作区必须真的落在视口内，否则"可见"只是"在树里但被裁掉"。
    // 测试环境没有收藏夹数据 ⇒ `_buildGroupFlow` 走空态、分组 chip 行不渲染，
    // 所以这里不断言 chip 存在，而是断言**操作区下面还留得下 chip 行的高度**：
    // chip 行紧跟操作区（间距 0），留下 42 dp 就等价于它必然完整可见。
    final screenHeight = tester.getSize(find.byType(MainFavoritesPage)).height;
    final actionRowRect = tester.getRect(find.byType(FavoritesActionRow));
    expect(actionRowRect.bottom + FavoriteGroupTabStrip.tabHeight,
        lessThanOrEqualTo(screenHeight),
        reason: '操作区底边 + 分组 chip 行高度必须放得进屏幕'
            '（否则 chip 行会被推出视口，用户点不到分组）');

    // 列表里的每一项都在（源没被隐藏，只是换了形态）。
    for (final key in _keys()) {
      expect(find.byKey(NetworkSourceRow.keyOf(key)), findsOneWidget,
          reason: '展开态必须显示源 $key');
    }

    // ── 再点一次 → 回到收起态 ─────────────────────────────────────────────
    await toggle(tester);
    expect(expandedList, findsNothing, reason: '再点一次必须回到收起态');
    expect(tester.state(sourceList), same(initialState));
    expect(tester.element(grid), same(gridElement));
    expect(find.byType(FavoritesActionRow), findsOneWidget,
        reason: '收起后操作区必须回来');
    final restoredHeight = tester
        .getSize(find.byKey(const ValueKey('network-sources-section')))
        .height;
    expect(restoredHeight, closeTo(collapsedHeight, 1),
        reason: '收起后网络区高度必须回到原值');
    expect(tester.takeException(), isNull);
  });

  testWidgets('悬浮按钮落点实测：56×56、右边距 16 dp、底边距屏底 20 dp', (tester) async {
    installSources();
    const screen = Size(420, 780);
    await pumpPage(tester, size: screen);

    final rect = tester.getRect(fab);
    expect(rect.width, networkSourcesToggleFabSize);
    expect(rect.height, networkSourcesToggleFabSize);
    expect(rect.right, screen.width - networkSourcesToggleFabEdgeInset,
        reason: '按钮右边距应等于 16 dp（与已下载页 EdgeInset 同值）');
    // 测试环境 `SafeArea.bottom` = 0，所以底边距直接等于常量。
    // 真机（有手势条/导航栏）时 = `SafeArea.bottom + 20`，由控件内部 `SafeArea` 负责。
    expect(rect.bottom, screen.height - networkSourcesToggleFabBottomInset,
        reason: '底边距 = SafeArea.bottom(测试为 0) + 20 dp');
    expect(rect.top, greaterThan(48.0), reason: '不得盖住 48 dp 顶栏');
  });

  testWidgets('展开态两列栅格：与折叠态同值（不是改成一列）', (tester) async {
    installSources();
    await pumpPage(tester);
    await toggle(tester);

    final rects = [
      for (var i = 0; i < 4; i++)
        tester.getRect(find.byKey(NetworkSourceRow.keyOf('custom_test_$i'))),
    ];
    // 420 - 12×2 = 396 dp 可用；`maxCrossAxisExtent: 320` ⇒ 2 列。
    expect(rects[0].left, closeTo(kNetworkSourcesListHorizontalPadding, .5));
    expect(rects[1].left, greaterThan(rects[0].right),
        reason: '第 2 个应排在同一行右侧（两列）');
    expect(rects[1].top, closeTo(rects[0].top, .5),
        reason: '第 1、2 个必须在同一行 —— 用户要求"现在什么样就什么样"');
    expect(rects[2].top, greaterThan(rects[0].bottom),
        reason: '第 3 个应换到第二行');
    expect(rects[0].height, kNetworkSourcesGridMainAxisExtent,
        reason: '格子高度与折叠态 48 dp 一致');
    expect(tester.takeException(), isNull);
  });

  testWidgets('长按拖动网络源 → 顺序写回 pageOrder 的 favorites 段（与设置页同源）',
      (tester) async {
    installSources();
    await pumpPage(tester);
    await toggle(tester);

    List<String> ordered() => ComicSourceSettings.fromSettings(appdata.settings)
        .orderPages('favorites', ComicSource.sources, (s) => s.key)
        .map((s) => s.key)
        .toList();
    expect(ordered(), _keys(), reason: '拖动前顺序就是注册顺序');

    // ── 页面把新顺序交给了保存入口 ───────────────────────────────────────
    //
    // 生产入口是 `ComicSourcePreferences.saveConfig`（依赖 `path_provider`
    // 插件，测试环境没有），所以这里换成 `debugNetworkSourceOrderSaver` 的
    // 记录替身。要守住的是**接线**：拖动松手后页面确实调了保存、且带过去的
    // 正是新顺序（漏接 = 拖完顺序丢了，重启就回去）。
    final from = tester.getCenter(
        find.byKey(NetworkSourceRow.keyOf('custom_test_0')));
    final to = tester.getCenter(
        find.byKey(NetworkSourceRow.keyOf('custom_test_1')));
    final gesture = await tester.startGesture(from);
    await tester.pump(const Duration(milliseconds: 200)); // 越过 150 ms 长按阈值
    await gesture.moveTo(to);
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));

    expect(savedOrders, hasLength(1),
        reason: '拖动松手必须调用一次保存入口，实际：$savedOrders');
    expect(savedOrders.single.first, 'custom_test_1',
        reason: '保存入口拿到的顺序应把被拖的源排到第 1 位：${savedOrders.single}');
    expect(savedOrders.single.toSet(), _keys().toSet(),
        reason: '保存入口拿到的必须是全部源、不丢项：${savedOrders.single}');
    expect(tester.takeException(), isNull);
  });

  /// 列表组件的回调契约：拖动松手后给的是**新的 key 顺序**（全部源、不丢项）。
  ///
  /// 页面的 `_saveNetworkSourceOrder` 就是拿这个顺序去写
  /// `pageOrder['favorites']`；这里守住"回调给的顺序对"，页面那条就有意义。
  testWidgets('列表拖动回调 = 全部源的新顺序（供页面写 pageOrder）', (tester) async {
    installSources();
    _size(tester, const Size(420, 780));
    final got = <List<String>>[];
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: Scaffold(
        body: NetworkSourcesReorderList(
          sources: ComicSource.sources,
          onReorder: got.add,
          onOpenSource: (_) {},
          flashToken: 0,
        ),
      ),
    ));
    await tester.pump();
    // 等 fade-in 结束（见上一条用例的说明）。
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 300));

    final from = tester.getCenter(
        find.byKey(NetworkSourceRow.keyOf('custom_test_0')));
    final to = tester.getCenter(
        find.byKey(NetworkSourceRow.keyOf('custom_test_1')));
    final gesture = await tester.startGesture(from);
    await tester.pump(const Duration(milliseconds: 200));
    await gesture.moveTo(to);
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));

    expect(got, hasLength(1), reason: '拖动松手必须回调一次，实际：$got');
    expect(got.single.first, 'custom_test_1',
        reason: '被拖到前面的源应排第 1 位，实际：${got.single}');
    expect(got.single.toSet(), _keys().toSet(),
        reason: '回调必须是全部源、不丢项：${got.single}');
    expect(tester.takeException(), isNull);
  });

  /// 写回的那一槽就是设置页读的那一槽（同一份数据，不是两份真相）。
  ///
  /// 纯逻辑、不碰 UI 也不碰 IO：只证明"收藏页写 `pageOrder['favorites']`
  /// 之后，设置页用的 `orderPages('favorites', ...)` 看到的就是新顺序"。
  /// 设置页自己的写法是
  /// `config.pageOrder[_section] = ...` + `ComicSourcePreferences.saveConfig`，
  /// 与页面里 `_saveNetworkSourceOrder` 逐句对应。
  test('pageOrder 的 favorites 段是全项目唯一一份网络源顺序', () {
    installSources();
    ComicSourceSettings config =
        ComicSourceSettings.fromSettings(appdata.settings);
    // 收藏页拖动后的写法（与 `_saveNetworkSourceOrder` 一致）。
    config.pageOrder['favorites'] = [
      'custom_test_1',
      'custom_test_0',
      'custom_test_2',
      'custom_test_3',
      'custom_test_4',
      'custom_test_5',
    ];
    appdata.settings[comicSourceSettingsIndex] = config.encode();

    // 设置页的读法（`comic_sources_settings.dart` 的 `_pages`/排序）：
    // `ComicSourceSettings.fromSettings(appdata.settings)` 的 `pageOrder`。
    final fromSettings =
        ComicSourceSettings.fromSettings(appdata.settings).pageOrder['favorites'];
    expect(fromSettings, config.pageOrder['favorites'],
        reason: '收藏页写进去的顺序，设置页从同一槽读出必须是同一份');
    // `orderPages` 是这个槽的唯一消费者（收藏页折叠态与设置页都走它）。
    expect(
      ComicSourceSettings.fromSettings(appdata.settings)
          .orderPages('favorites', ComicSource.sources, (s) => s.key)
          .map((s) => s.key)
          .first,
      'custom_test_1',
      reason: 'orderPages 必须按 pageOrder 排序',
    );
    // 跨段互不影响：探索段的顺序不该被这次写入改动。
    expect(
      ComicSourceSettings.fromSettings(appdata.settings).pageOrder['explore'],
      isNull,
    );
  });

  group('130：收藏页网络源交互', () {
    final header = find.byKey(const ValueKey('network-sources-pull-header'));
    final hint = find.text('长按网络源可拖动排序');

    // 触摸阈值是物理像素，DPR 3 的 24px 对应 Android 上的 8dp。
    // 无组库时下方只有加载占位，父级限高保证外层真的可以滚动，
    // 让真实 Scrollable 与网络区竞争手势（长收藏夹列表走同一条路径）。
    //
    // 高度 410 而不是更矮的 390：1:1 跟手后行程 = 展开 − 收起的高度差，
    // 390 时它只剩 32dp、短于 40dp 展开阈值（必须拖满/封顶才展开，测不出
    // 「过半」语义）；410 时行程 52dp（high=216），且外层仍可滚
    // （maxScrollExtent=26dp > 16）。
    Future<ScrollableState> pumpAndroid(WidgetTester tester) async {
      installSources(30);
      _size(tester, const Size(360, 720), dpr: 3);
      tester.view.gestureSettings =
          const GestureSettings(physicalTouchSlop: 24);
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(
          // 顶栏中心距屏幕顶边 80dp，可完整上滑 64dp。
          appBar: AppBar(),
          body: const SizedBox(height: 410, child: MainFavoritesPage()),
        ),
      ));
      await settlePanel(tester);
      expect(
          MediaQuery.gestureSettingsOf(tester.element(section)).touchSlop, 8);
      final outer = tester.state<ScrollableState>(
          find.ancestor(of: section, matching: find.byType(Scrollable)).first);
      expect(outer.position.maxScrollExtent, greaterThan(16));
      return outer;
    }

    // tester.drag 的首步可能同时越过 8dp 和 Flutter 默认的 18dp，
    // 无法暴露外层先认领触摸。逐帧移动 4dp，12dp 时应已跟手。
    // 拖动跟手从 accept 时刻起算（DragStartBehavior.start）：accept 那一帧不
    // 补发位移，下一帧才第一次看到高度变化。阈值前的位移不计入进度，展开阈值
    // 40dp 是「accept 之后」的生效距离。设备阈值有两套：pumpAndroid 设了
    // 8dp，pumpPage 是默认 18dp——按实测 slop 推算 accept 的帧。
    Future<double> slide(WidgetTester tester, Offset start, int dy,
        {bool movesPanel = true,
        PointerDeviceKind kind = PointerDeviceKind.touch}) async {
      expect(start.dy + dy, greaterThan(0), reason: '整段触摸要留在屏幕内');
      final touch =
          await tester.startGesture(start, kind: kind);
      const frame = Duration(milliseconds: 10);
      final frames = dy.abs() ~/ 4;
      final before = sectionHeight(tester);
      // 设备没设 touchSlop 时用 Flutter 的默认值 18dp（kTouchSlop）。
      final slop =
          MediaQuery.gestureSettingsOf(tester.element(section)).touchSlop ??
              18.0;
      final acceptAt = slop ~/ 4 + 1;
      var firstMove = -1;
      for (var i = 1; i <= frames; i++) {
        await touch.moveBy(Offset(0, dy.sign * 4.0), timeStamp: frame * i);
        await tester.pump(frame);
        final height = sectionHeight(tester);
        if (movesPanel) {
          if (firstMove < 0 && height != before) firstMove = i;
        } else {
          expect(height, before, reason: '整段手势都不应带动面板高度');
        }
      }
      if (movesPanel) {
        expect(firstMove, acceptAt + 1,
            reason: '每帧 4dp、设备阈值 $slop dp：第 $acceptAt 帧 accept 且不补发'
                '位移，第 ${acceptAt + 1} 帧才应开始跟手；实测首动帧 $firstMove');
      }
      final moving = sectionHeight(tester);
      await touch.up(timeStamp: frame * (frames + 1));
      await settlePanel(tester);
      return moving;
    }

    for (final origin in [
      '顶栏',
      '网络',
      '标题留白',
      '列间隙',
      for (var i = 0; i < 6; i++) '测试源$i',
    ]) {
      testWidgets('Android 8dp：从「$origin」逐帧上滑，松手展开再从操作行上滑收起', (tester) async {
        final outer = await pumpAndroid(tester);
        final low = sectionHeight(tester);
        if (origin.startsWith('测试源')) {
          outer.position.jumpTo(16);
          await tester.pump();
        }
        final start = switch (origin) {
          '顶栏' => tester.getCenter(header),
          '标题留白' => Offset(300, tester.getCenter(find.text('网络')).dy),
          '列间隙' => tester.getCenter(section),
          _ => tester.getCenter(find.text(origin).hitTestable()),
        };
        // 普通短滑 56dp / 140ms，低于快速甩动速度。1:1 行程 52dp：56dp 里
        // accept 前 12dp 被吃掉 → 生效 44dp（0.846），未顶到 1.0，松手前能验到
        // 「已在中间、未到顶」。
        final opening = await slide(tester, start, -56);
        final high = sectionHeight(tester);
        expect(opening, inExclusiveRange(low, high));
        expect(expandedList, findsOneWidget);
        expect(outer.position.pixels, outer.position.minScrollExtent);
        expect(find.text('测试源6').hitTestable(), findsOneWidget);
        // 上滑 56dp：accept 前 12dp 不算，生效 44dp → 进度 1−44/52=0.154 < 0.5。
        final closing =
            await slide(tester, tester.getCenter(action('排序')), -56);
        expect(closing, inExclusiveRange(low, high));
        expect(sectionHeight(tester), low);
        expect(expandedList, findsNothing);
        expect(action('新建'), findsOneWidget);
        expect(hint, findsNothing);
        expect(savedOrders, isEmpty);
      });
    }

    testWidgets('Android 8dp：收起态操作区上滑滚动外层，网络源下滑回顶均不展开',
        (tester) async {
      final outer = await pumpAndroid(tester);
      final low = sectionHeight(tester);
      final up = await slide(tester, tester.getCenter(action('新建')), -64,
          movesPanel: false);
      expect(up, low);
      expect(expandedList, findsNothing);
      expect(outer.position.pixels, greaterThan(0));

      outer.position.jumpTo(16);
      await tester.pump();
      final down = await slide(tester, tester.getCenter(find.text('测试源4')), 96,
          movesPanel: false);
      expect(down, low);
      expect(sectionHeight(tester), low);
      expect(expandedList, findsNothing);
      expect(outer.position.pixels, outer.position.minScrollExtent);
    });

    testWidgets('Android 8dp：外层在顶部时，从顶栏 / 网络标题 / 网络源下拉都跟手展开',
        (tester) async {
      await pumpAndroid(tester);
      final low = sectionHeight(tester);
      for (final origin in [header, find.text('网络'), find.text('测试源4')]) {
        // 下拉 56dp：accept 前 12dp 不算，生效 44dp → 0.846 > 40/52≈0.769。
        final opening = await slide(tester, tester.getCenter(origin), 56);
        final high = sectionHeight(tester);
        expect(opening, inExclusiveRange(low, high),
            reason: '顶部下拉越过阈值就应跟手变高，松手前检查');
        expect(expandedList, findsOneWidget, reason: '顶部下拉 56dp 应展开');
        expect(find.text('测试源6').hitTestable(), findsOneWidget);
        // 用操作行上滑收起来复位，再测下一个起点。
        await slide(tester, tester.getCenter(action('排序')), -56);
        expect(expandedList, findsNothing);
        expect(sectionHeight(tester), low);
      }
    });

    testWidgets('Android 8dp：外层滚到中间时，从网络源下拉只滚回顶部、不展开',
        (tester) async {
      final outer = await pumpAndroid(tester);
      final low = sectionHeight(tester);
      // 先滚到中间（不是顶部）：此时下拉应归外层滚动，网络区不抢手势。
      outer.position.jumpTo(outer.position.maxScrollExtent);
      await tester.pump();
      expect(outer.position.pixels, greaterThan(0));
      final down = await slide(tester, tester.getCenter(find.text('测试源4')), 96,
          movesPanel: false);
      expect(down, low, reason: '下拉滚动期间面板高度不得变化');
      expect(sectionHeight(tester), low);
      expect(expandedList, findsNothing, reason: '滚到中间时下拉只滚动，不展开');
      expect(outer.position.pixels, outer.position.minScrollExtent,
          reason: '下拉应先正常滚回顶部');
    });

    testWidgets('无网络源时没有展开入口，保留新建收藏夹', (tester) async {
      installSources(0);
      await pumpPage(tester, withAppBar: true);
      expect(sourceList, findsNothing);
      expect(fab, findsNothing);
      await tester.drag(header, const Offset(0, -64));
      await settlePanel(tester);
      expect(action('新建'), findsOneWidget);
      expect(action('收起'), findsNothing);
    });

    testWidgets('顶栏、标题、各行源都能上滑展开，操作行整排均可上滑收起', (tester) async {
      installSources(8);
      await pumpPage(tester, withAppBar: true);
      final starts = [
        header,
        find.text('网络'),
        find.text('测试源0'),
        find.text('测试源3'),
        find.text('测试源5'),
      ];
      const labels = ['收起', '搜索', '排序', '更新信息', '档位'];
      for (var i = 0; i < starts.length; i++) {
        // 逐帧 4dp 上滑 72dp：默认 18dp 阈值下 accept 前 20dp 不计进度
        // （DragStartBehavior.start），生效 52dp 越过 40dp 展开阈值。
        // 单次大位移的 tester.drag 在 accept 后没有下一帧 move，进度不会变——
        // 真机触摸是逐帧的，这里用 slide 模拟。
        await slide(tester, tester.getCenter(starts[i]), -72);
        await settlePanel(tester);
        expect(expandedList, findsOneWidget, reason: '从起点 $i 上滑应展开');
        expect(find.text('测试源7').hitTestable(), findsOneWidget);
        final row = tester.widget<FavoritesActionRow>(actions);
        expect(row.actions.map((a) => a.label), labels);
        expect(row.actions.map((a) => a.enabled), [true, false, true, false, false]);
        expect(row.actions.first.icon, Icons.keyboard_arrow_up);
        // 上滑 230dp：accept 前 20dp 不算，生效 210dp → 1−210/366=0.426 < 0.5。
        await slide(tester, tester.getCenter(action(labels[i])), -230);
        await settlePanel(tester);
        expect(action('新建'), findsOneWidget, reason: '从「${labels[i]}」上滑应收起');
        expect(tester.widget<NetworkSourcesReorderList>(sourceList).flashToken, 0,
            reason: '排序按钮上滑不能触发点击');
        expect(hint, findsNothing);
      }
      expect(savedOrders, isEmpty);
    });

    testWidgets('收起态操作行上滑不展开，展开后按钮间的空隙也能上滑收起', (tester) async {
      installSources();
      await pumpPage(tester);
      await tester.drag(action('新建'), const Offset(0, -140));
      await settlePanel(tester);
      expect(expandedList, findsNothing);
      await toggle(tester);
      await tester.tap(header);
      await tester.pump();
      expect(expandedList, findsOneWidget, reason: '顶栏点击不应收起网络区');
      final gap = Offset.lerp(tester.getCenter(action('搜索')),
          tester.getCenter(action('排序')), 0.5)!;
      // 1:1 下要过半才算收起：上滑 240dp → 生效 220dp → 1−220/422=0.479 < 0.5。
      await slide(tester, gap, -240);
      await settlePanel(tester);
      expect(action('新建'), findsOneWidget);
    });

    testWidgets('网络源上滑 1:1 跟手，停在中间保持不动，下拉回起点不切换', (tester) async {
      installSources(8);
      await pumpPage(tester);
      final low = sectionHeight(tester);
      await toggle(tester);
      final high = sectionHeight(tester);
      expect(high - low, 422,
          reason: '1:1 的行程 = 展开 − 收起的高度差（420×780 无 AppBar：586−164=422dp）');
      await toggle(tester);
      final drag = await tester.startGesture(tester.getCenter(find.text('测试源4')));
      // 逐帧 4dp 上滑 19 步（76dp）：默认 18dp 阈值下第 5 步（20dp）accept，
      // 之后 56dp 生效。1:1：手指走 56dp，高度就涨 56dp（不再乘行程比）。
      for (var i = 1; i <= 19; i++) {
        await drag.moveBy(const Offset(0, -4),
            timeStamp: Duration(milliseconds: 10 * i));
        await tester.pump(const Duration(milliseconds: 10));
      }
      final mid = sectionHeight(tester);
      expect(mid, closeTo(low + 56, 0.5),
          reason: '1:1：生效 56dp 应让高度从 $low 涨到 ${low + 56}，实测 $mid');
      await tester.pump(const Duration(milliseconds: 600));
      expect(sectionHeight(tester), mid);
      await drag.moveBy(const Offset(0, -70));
      await tester.pump();
      // 累计生效 126dp（76 + 70 − 20 阈值）：高度 = low + 126。
      expect(sectionHeight(tester), closeTo(low + 126, 1));
      // 往下拖过起手点 4dp：进度 clamp 回 0（跟手期间不越界到过冲区）。
      await drag.moveBy(const Offset(0, 150));
      await tester.pump();
      expect(sectionHeight(tester), closeTo(low, 1));
      await drag.up();
      await settlePanel(tester);
      expect(action('新建'), findsOneWidget);
      expect(sectionHeight(tester), low);
      expect(savedOrders, isEmpty);
    });

    testWidgets('展开态操作行逐帧上滑：accept 帧不跳段，之后每 4dp 跟 4dp（1:1）',
        (tester) async {
      installSources();
      await pumpPage(tester, withAppBar: true);
      await toggle(tester);
      final high = sectionHeight(tester);
      await toggle(tester);
      final low = sectionHeight(tester);
      await toggle(tester);
      expect(sectionHeight(tester), high, reason: '从展开态开始逐帧上滑');

      // 每步 4dp：默认触摸阈值 18dp，第 5 步（20dp）才 accept。旧实现
      // dragStartBehavior=down 会在 accept 那一帧补发一次 onUpdate，把 accept
      // 前攒的 20dp 一次算进进度 ⇒ 高度一帧掉约 45dp，观感就是「先不动、再
      // 啪地掉一大段」。start 行为不补发，accept 后手指每走 4dp、高度降 4dp
      // （1:1，行程 = 366dp = 展开 − 收起）。
      const step = 4.0;
      const expectedStep = step; // 1:1：4dp 手指 = 4dp 高度
      final touch = await tester.startGesture(tester.getCenter(action('搜索')),
          kind: PointerDeviceKind.touch);
      final heights = <double>[sectionHeight(tester)];
      for (var i = 1; i <= 12; i++) {
        await touch.moveBy(const Offset(0, -step),
            timeStamp: Duration(milliseconds: 10 * i));
        await tester.pump(const Duration(milliseconds: 10));
        heights.add(sectionHeight(tester));
      }
      final drops = <double>[
        for (var i = 1; i < heights.length; i++) heights[i - 1] - heights[i],
      ];
      final shown = drops.map((d) => d.toStringAsFixed(1)).toList();
      expect(drops.every((d) => d <= expectedStep * 1.5), isTrue,
          reason: '每 4dp 应只降约 ${expectedStep.toStringAsFixed(1)}dp，'
              '不得一帧掉一大段；实测逐帧下降 $shown（high=$high, low=$low）');

      // accept 之后必须「每帧都按 1:1 走」：第一帧有位移后，后续每帧都应接近
      // expectedStep，不能某帧大、某帧 0（感观上就是忽快忽慢）。
      final firstMove = drops.indexWhere((d) => d > 1);
      expect(firstMove, isNonNegative, reason: '上滑过阈值后必须开始跟手：$shown');
      for (var i = firstMove; i < drops.length; i++) {
        expect(drops[i], closeTo(expectedStep, 1.5),
            reason: '第 ${i + 1} 帧下降 ${drops[i].toStringAsFixed(1)}dp，'
                '应约 ${expectedStep.toStringAsFixed(1)}dp；逐帧 $shown');
      }

      // 12 步 = 48dp：accept 后生效 32dp，远没到半程 183dp、速度也不足
      // （400dp/s < 700）→ 松手弹回展开。
      await touch.up(timeStamp: const Duration(milliseconds: 130));
      await settlePanel(tester);
      expect(sectionHeight(tester), high, reason: '未过半且无甩速应回弹到展开态');
      expect(expandedList, findsOneWidget);

      // 再逐帧拖过一半：56 步 = 224dp，accept 后走了 204dp > 183dp（0.5×366）
      // → 松手收起。
      final close = await tester.startGesture(tester.getCenter(action('搜索')),
          kind: PointerDeviceKind.touch);
      for (var i = 1; i <= 56; i++) {
        await close.moveBy(const Offset(0, -step),
            timeStamp: Duration(milliseconds: 10 * i));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(sectionHeight(tester), lessThan((high + low) / 2),
          reason: '慢慢拖过一半时高度应已低于中位');
      await close.up(timeStamp: const Duration(milliseconds: 290));
      await settlePanel(tester);
      expect(sectionHeight(tester), low, reason: '拖过一半松手应吸附到收起');
      expect(expandedList, findsNothing);
      expect(action('新建'), findsOneWidget);
      expect(savedOrders, isEmpty);
    });

    testWidgets('同样上滑 48dp：慢拖回弹、快速上甩展开，操作行上滑也跟手', (tester) async {
      installSources();
      await pumpPage(tester, withAppBar: true);
      final low = sectionHeight(tester);
      await tester.drag(header, const Offset(0, -48));
      await settlePanel(tester);
      expect(sectionHeight(tester), low);
      await tester.fling(header, const Offset(0, -48), 1400);
      await settlePanel(tester);
      expect(expandedList, findsOneWidget);
      final high = sectionHeight(tester);
      final drag = await tester.startGesture(tester.getCenter(action('搜索')));
      // 逐帧 10×5dp = 50dp：accept 20dp，生效 30dp → 半程以下、速度 500dp/s 也不足。
      for (var i = 1; i <= 10; i++) {
        await drag.moveBy(const Offset(0, -5),
            timeStamp: Duration(milliseconds: 10 * i));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(sectionHeight(tester), inExclusiveRange(low, high));
      await drag.up(timeStamp: const Duration(milliseconds: 110));
      await settlePanel(tester);
      expect(sectionHeight(tester), high, reason: '上滑未到一半也没有速度，应弹回');
      await tester.fling(action('排序'), const Offset(0, -48), 1400);
      await settlePanel(tester);
      expect(sectionHeight(tester), low);
      expect(hint, findsNothing);
    });

    testWidgets('滑动松手后的收尾有弹性：320ms easeOutBack 过冲后回落',
        (tester) async {
      installSources();
      await pumpPage(tester, withAppBar: true);
      await toggle(tester);
      final high = sectionHeight(tester);
      await toggle(tester);
      final low = sectionHeight(tester);
      await toggle(tester);

      // 慢慢上滑越过半程：56 步 = 224dp，默认 18dp 阈值下 accept 20dp 后生效
      // 204dp → 进度 1−204/366=0.443，松手 → 吸附收起；收尾 320ms easeOutBack
      // 会压到 low 以下（过冲）再回落。
      final close = await tester.startGesture(tester.getCenter(action('搜索')));
      for (var i = 1; i <= 56; i++) {
        await close.moveBy(const Offset(0, -4),
            timeStamp: Duration(milliseconds: 10 * i));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(sectionHeight(tester), lessThan((high + low) / 2),
          reason: '拖过一半后高度应低于中位');
      await close.up(timeStamp: const Duration(milliseconds: 570));
      final closing = <double>[];
      for (var i = 0; i < 24; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        closing.add(sectionHeight(tester));
      }
      final lowest = closing.reduce((a, b) => a < b ? a : b);
      expect(lowest, lessThan(low - 4),
          reason: '收起收尾应过冲（低于 low=$low）再回落，实测最低 $lowest：'
              '${closing.map((h) => h.toStringAsFixed(1)).toList()}');
      expect(sectionHeight(tester), low, reason: '320ms 后落回收起高度');
      expect(expandedList, findsNothing);

      // 收起后操作行退出拖拽区（收起态操作行不接管），点悬浮按钮重新展开，
      // 再测回弹方向。
      await toggle(tester);
      expect(sectionHeight(tester), high);

      // 展开态回弹方向同理：40 步 = 160dp，accept 20dp 后生效 140dp → 进度
      // 1−140/366=0.617 ≥ 0.5（没拖过一半），慢拖 400dp/s 也无甩速 → 按半程
      // 判定弹回展开（高度 530−140=390，高于中位 347）；easeOutBack 会越过
      // high 再回落。
      final bounce = await tester.startGesture(tester.getCenter(action('搜索')));
      for (var i = 1; i <= 40; i++) {
        await bounce.moveBy(const Offset(0, -4),
            timeStamp: Duration(milliseconds: 10 * i));
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(sectionHeight(tester), greaterThan((high + low) / 2),
          reason: '未拖过一半：进度 0.617 ≥ 0.5，高度 164+0.617×366=390 > 中位 347');
      await bounce.up(timeStamp: const Duration(milliseconds: 410));
      final bouncing = <double>[];
      for (var i = 0; i < 24; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        bouncing.add(sectionHeight(tester));
      }
      final highest = bouncing.reduce((a, b) => a > b ? a : b);
      expect(highest, greaterThan(high + 4),
          reason: '回弹收尾应过冲（高于 high=$high）再回落，实测最高 $highest：'
              '${bouncing.map((h) => h.toStringAsFixed(1)).toList()}');
      expect(sectionHeight(tester), high, reason: '320ms 后落回展开高度');
      expect(expandedList, findsOneWidget);
      expect(tester.takeException(), isNull, reason: '过冲不得溢出布局报错');
    });

    testWidgets('只有三个源时，桌面鼠标仍可上滑展开、从操作行上滑收起', (tester) async {
      installSources(3);
      await pumpPage(tester);
      final low = sectionHeight(tester);
      await tester.drag(find.text('测试源2'), const Offset(0, -104),
          kind: PointerDeviceKind.mouse);
      await settlePanel(tester);
      expect(sectionHeight(tester), greaterThan(low));
      expect(expandedList, findsOneWidget);
      // 鼠标 drag 的 20dp 预备位移被 accept 吃掉：-260 → 生效 240dp →
      // 1−240/422=0.431 < 0.5，过半才收起（1:1 下要比原 -130 拖得更远）。
      await tester.drag(action('排序'), const Offset(0, -260),
          kind: PointerDeviceKind.mouse);
      await settlePanel(tester);
      expect(sectionHeight(tester), low);
      expect(action('新建'), findsOneWidget);
    });

    testWidgets('展开区内滚动不收起，点收起带缓动，再展开从顶部开始', (tester) async {
      installSources(48);
      await pumpPage(tester);
      final low = sectionHeight(tester);
      await toggle(tester);
      final high = sectionHeight(tester);
      final top = find.text('测试源0').hitTestable();
      expect(top, findsOneWidget);
      await tester.drag(section, const Offset(0, -250));
      await settlePanel(tester);
      expect(top, findsNothing, reason: '列表应当滚动到中间位置');
      expect(expandedList, findsOneWidget);
      await tester.tap(action('收起'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      expect(sectionHeight(tester), inExclusiveRange(low, high));
      await settlePanel(tester);
      expect(sectionHeight(tester), low);
      expect(top, findsOneWidget);
      await toggle(tester);
      expect(top, findsOneWidget);
    });

    testWidgets('点排序同步闪烁并显示提示，收起再展开不重播', (tester) async {
      installSources();
      await pumpPage(tester);
      await toggle(tester);
      final list = tester.widget<NetworkSourcesReorderList>(expandedList);
      expect(list.flashToken, 0);
      expect(list.onReorder, isNotNull);
      await tester.tap(action('排序'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widget<NetworkSourcesReorderList>(expandedList).flashToken, 1);
      expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsWidgets);
      expect(hint, findsOneWidget);
      await toggle(tester);
      await toggle(tester);
      expect(hint, findsNothing);
      expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing);
    });

    testWidgets('第一次系统返回收起，第二次才退出收藏页', (tester) async {
      installSources(3);
      _size(tester, const Size(420, 780));
      await tester.pumpWidget(MaterialApp(
        initialRoute: '/favorites',
        routes: {
          '/': (_) => const Scaffold(body: Text('返回目标')),
          '/favorites': (_) => const Scaffold(body: MainFavoritesPage()),
        },
      ));
      await settlePanel(tester);
      await toggle(tester);
      expect(expandedList, findsOneWidget);
      await tester.binding.handlePopRoute();
      await settlePanel(tester);
      expect(action('新建'), findsOneWidget);
      expect(expandedList, findsNothing);
      await tester.binding.handlePopRoute();
      await settlePanel(tester);
      expect(find.byType(MainFavoritesPage), findsNothing);
      expect(find.text('返回目标'), findsOneWidget);
    });
  });

  testWidgets('闪烁指引：token +1 → 2400 ms 两个波峰，2.4s 后自动消失，且不改布局',
      (tester) async {
    installSources();
    var token = 0;
    late StateSetter setOuter;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) {
            setOuter = setState;
            return NetworkSourcesReorderList(
              sources: ComicSource.sources,
              onReorder: (_) {},
              onOpenSource: (_) {},
              flashToken: token,
            );
          },
        ),
      ),
    ));
    await tester.pump();

    final before = {
      for (final key in _keys())
        key: tester.getRect(find.byKey(NetworkSourceRow.keyOf(key))),
    };
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing,
        reason: 'token 还是 0，不该有闪烁叠层');

    setOuter(() => token = 1);
    await tester.pump();

    /// 读出叠层当前填充透明度（叠层本身的 `color.a` 由 `pulse` 驱动）。
    double? surfaceAlpha() {
      final finder = find.byKey(kNetworkSourcesFlashSurfaceKey);
      if (finder.evaluate().isEmpty) return null;
      final box = tester.widget<Container>(finder.first);
      return (box.decoration as BoxDecoration?)?.color?.a;
    }

    // 呼吸函数 sin²(2πp)（与 `OperationQueueItemHighlight` 同一函数）：
    // 峰值在 p = 0.25 → 600 ms 与 p = 0.75 → 1800 ms，p = 0.5 → 1200 ms 归零。
    // 这就是"缓慢闪几下"的"两下"：2.4 s 内起伏两次。
    //
    // ⚠️ 断言不写"p=0.5 时叠层消失"：`AnimatedBuilder` 每帧取 `_flash.value`，
    // 帧时间不一定精确落在 0.5 上，波谷可能停在 1e-3 而不是 0（叠层仍在树里、
    // 只是几乎透明）。所以按**透明度**判断波峰/波谷，与"看起来闪了几次"一致。
    await tester.pump(const Duration(milliseconds: 600));
    final firstPeak = surfaceAlpha();
    expect(firstPeak, isNotNull, reason: '第一个波峰处所有源都要同时闪');
    expect(firstPeak!, greaterThan(.1),
        reason: '波峰的填充透明度应明显可见，实测 $firstPeak');

    await tester.pump(const Duration(milliseconds: 600));
    final trough = surfaceAlpha() ?? 0;
    expect(trough, lessThan(.05),
        reason: '两峰之间（p≈0.5）呼吸值应接近 0，实测 $trough');

    await tester.pump(const Duration(milliseconds: 600));
    final secondPeak = surfaceAlpha();
    expect(secondPeak, isNotNull, reason: '第二个波峰必须出现（"闪几下"的"几下"）');
    expect(secondPeak!, greaterThan(.1),
        reason: '第二个波峰的透明度也应明显可见，实测 $secondPeak');

    // 几何铁律：闪烁期间条目 Rect 一个都没动。
    final during = {
      for (final key in _keys())
        key: tester.getRect(find.byKey(NetworkSourceRow.keyOf(key))),
    };
    expect(during, before, reason: '闪烁层不得改变任何条目的位置/尺寸');

    // 播完（累计 1800 + 900 = 2700 > 2400 ms）自动回到常态。
    //
    // ⚠️ 这里断言的是**叠层彻底消失**，不是"透明度很低"。
    // 曾经的真实 bug（用户 2026-12-08「点过之后就一直这样」）：`p == 1` 时
    // `sin(2π)` 的浮点残差约 6e-32，旧写法 `if (pulse > 0)` 仍成立，而边框
    // 透明度写死 `.75` 不随 pulse 衰减 ⇒ 闪完留下一圈实线蓝框永不消失。
    // 现在底色与边框都乘 `pulse` 且有 `> 0.01` 阈值，所以必须完全找不到叠层。
    await tester.pump(const Duration(milliseconds: 900));
    expect(surfaceAlpha(), isNull,
        reason: '2400 ms 播完必须彻底移除闪烁叠层（不只是变淡）');
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing,
        reason: '闪完不得残留描边（旧 bug：p=1 时浮点残差让边框一直画着）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('收起再展开（列表重建）不会补播上一轮的闪烁，再点排序仍会闪',
      (tester) async {
    installSources();
    var token = 0;
    var generation = 0;
    late StateSetter setOuter;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) {
            setOuter = setState;
            return NetworkSourcesReorderList(
              // 换 key ⇒ 销毁重建 State，等价于「收起态静态栅格 ↔ 展开列表」
              // 两态切换时列表被真删掉再建出来。
              key: ValueKey('generation-$generation'),
              sources: ComicSource.sources,
              onReorder: (_) {},
              onOpenSource: (_) {},
              flashToken: token,
            );
          },
        ),
      ),
    ));
    await tester.pump();

    // 点一次「排序」→ 必须闪。推进到 600 ms（`p = 0.25`，第一个波峰）再断言：
    // 刚起播那一帧 `p = 0`、`pulse = 0`，按设计不画任何东西。
    setOuter(() => token = 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsWidgets,
        reason: 'token 变化后必须起播闪烁');

    // 播完。
    await tester.pump(const Duration(milliseconds: 2600));
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing);

    // 重建（= 收起再展开）。旧 bug：`initState` 只看 `flashToken > 0` 就起播，
    // 于是每次展开都重闪一遍（用户 2026-12-08「展开一次就又重新闪一下」）。
    setOuter(() => generation++);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing,
        reason: '重建后不得补播上一轮已经消费过的闪烁');

    // 但真的再点一次「排序」（token 再次变化）必须照常闪。
    setOuter(() => token = 2);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsWidgets,
        reason: 'token 再次变化仍必须起播');
  });

  testWidgets('系统「减弱动画」开启时不闪（无障碍降级）', (tester) async {
    installSources();
    var token = 0;
    late StateSetter setOuter;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: true),
        child: child!,
      ),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) {
            setOuter = setState;
            return NetworkSourcesReorderList(
              sources: ComicSource.sources,
              onReorder: (_) {},
              onOpenSource: (_) {},
              flashToken: token,
            );
          },
        ),
      ),
    ));
    await tester.pump();

    setOuter(() => token = 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing,
        reason: '减弱动画时不应强行播放闪烁');
    expect(tester.takeException(), isNull);
  });

  group('操作区置灰（FavoritesActionItem.enabled）', () {
    testWidgets('四个按钮置灰不可点，颜色从 colorScheme 派生，「排序」仍可点',
        (tester) async {
      var deadTap = 0;
      var reorderTap = 0;
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: FavoritesActionRow(
              actions: [
                FavoritesActionItem(
                  icon: Icons.create_new_folder_outlined,
                  label: '新建',
                  enabled: false,
                  onTap: () => deadTap++,
                ),
                FavoritesActionItem(
                  icon: Icons.search,
                  label: '搜索',
                  enabled: false,
                  onTap: () => deadTap++,
                ),
                // 展开态的「排序」：只是闪烁指引，不跳页。
                FavoritesActionItem.flashOnly(
                  icon: Icons.reorder,
                  label: '排序',
                  tooltip: '网络源排序',
                  onTap: () => reorderTap++,
                ),
                FavoritesActionItem(
                  icon: Icons.cloud_sync_outlined,
                  label: '更新信息',
                  enabled: false,
                  onTap: () => deadTap++,
                ),
                FavoritesActionItem(
                  icon: Icons.folder_outlined,
                  label: '档位',
                  enabled: false,
                  onTap: () => deadTap++,
                ),
              ],
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      for (final label in ['新建', '搜索', '更新信息', '档位']) {
        await tester.tap(find.text(label));
        await tester.pump();
      }
      expect(deadTap, 0, reason: '置灰按钮必须不响应点击');

      final scheme =
          Theme.of(tester.element(find.byType(FavoritesActionRow))).colorScheme;
      final disabled = scheme.onSurface.withValues(alpha: 0.38);
      for (final label in ['新建', '搜索', '更新信息', '档位']) {
        expect(tester.widget<Text>(find.text(label)).style?.color, disabled,
            reason: '「$label」文字必须是派生出的禁用色');
        final icon = tester.widget<Icon>(find.descendant(
          of: find.ancestor(
              of: find.text(label), matching: find.byType(FavoritesActionItem)),
          matching: find.byType(Icon),
        ));
        expect(icon.color, disabled, reason: '「$label」图标必须是禁用色');
      }
      // 未置灰的那一项仍是 primary（没有被一并染灰）。
      final reorderIcon = tester.widget<Icon>(find.descendant(
        of: find.ancestor(
            of: find.text('排序'), matching: find.byType(FavoritesActionItem)),
        matching: find.byType(Icon),
      ));
      expect(reorderIcon.color, scheme.primary,
          reason: '「排序」在闪烁指引态下仍要醒目');

      await tester.tap(find.text('排序'));
      await tester.pump();
      expect(reorderTap, 1, reason: '「排序」必须可点（它是闪烁指引入口）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('置灰不改变操作区高度（五按钮仍单行，高度 = itemHeight）',
        (tester) async {
      _size(tester, const Size(360, 640));
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: FavoritesActionRow(
              actions: [
                for (final label in ['新建', '搜索', '排序', '更新信息', '档位'])
                  FavoritesActionItem(
                    icon: Icons.abc,
                    label: label,
                    enabled: false,
                    onTap: () {},
                  ),
              ],
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byType(FavoritesActionRow)).height,
        closeTo(FavoritesActionRow.itemHeight, 1),
        reason: '置灰不能把操作区撑成两行',
      );
    });
  });

  // ══════════════════════════════════════════════════════════════════════════
  // 收起态「只显示 3 行」（用户 2026-12-11）
  //
  // 用户原话："平时就显示前三行就行了，因为我们做了切换，等按切换就会全部都能
  // 显示，所以说平时是折叠的状态"。
  //
  // ⚠️ 是 **3 行不是 3 个源**：手机两列 ⇒ 6 个，平板四列 ⇒ 12 个。
  // 这一组既是"行为"用例也是"口径"用例：高度与可见条数 一旦各算一份，
  // 表现就是最后一行被裁掉一半 —— 只在某些屏宽下出现，最难靠肉眼发现。
  // ══════════════════════════════════════════════════════════════════════════
  group('收起态只显示 3 行', () {
    /// 收起态高度公式（与实现同一套常量，写在用例里是为了"独立复算"）。
    ///
    /// 48 行高 / 6 行间距 / 8 底留白；行数按 `min(ceil(源数 / 列数), 3)`。
    double expectedCollapsedHeight(int rows) =>
        rows == 0 ? 8 : rows * 48 + (rows - 1) * 6 + 8;

    ScrollPhysics gridPhysics(WidgetTester tester) {
      final grid = tester.widget<GridView>(find.descendant(
        of: section,
        matching: find.byType(GridView),
      ));
      return grid.physics!;
    }

    // 同一列表可预构建视口外的行。实际命中测试必须严格限于前三行，
    // 否则会从操作区误点到本应藏在裁剪区外的源。
    int visibleCount() => find.byType(NetworkSourceRow).hitTestable().evaluate().length;

    testWidgets('源数 4、两列（420 dp）：全部 4 个都显示，高度按 2 行算、无裁切',
        (tester) async {
      installSources(4);
      await pumpPage(tester);

      // 420 - 12×2 = 396 dp 可用；`maxCrossAxisExtent: 320` ⇒ 2 列。
      // 4 个源 / 2 列 = 2 行，够 3 行的余量 ⇒ 不截断。
      expect(visibleCount(), 4, reason: '源不足 3 行时必须全显示');
      expect(sectionHeight(tester), expectedCollapsedHeight(2),
          reason: '不足 3 行时高度按实际行数算，不能按 3 行留空');
      for (var i = 0; i < 4; i++) {
        expect(find.text('测试源$i'), findsOneWidget, reason: '第 $i 个源必须可见');
      }
      // 无裁切：最后一个源在区域矩形内完整可见。
      final section = tester
          .getRect(find.byKey(const ValueKey('network-sources-section')));
      final last = tester.getRect(find.text('测试源3'));
      expect(last.bottom, lessThanOrEqualTo(section.bottom),
          reason: '最后一项必须完整落在网络区内（不被 ClipRect 切掉）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('源数 18、两列：折叠只显示 6 个（3 行 × 2 列），高度 = 3×48+2×6+8',
        (tester) async {
      installSources(18);
      await pumpPage(tester);

      expect(visibleCount(), 6, reason: '18 个源两列时收起态只显示前 6 个');
      expect(sectionHeight(tester), expectedCollapsedHeight(3),
          reason: '高度必须是 3 行 = 3×48 + 2×6 + 8 = 164');
      expect(sectionHeight(tester), 164);

      // 前三行内每个源都能点，第四行起一个也点不到。
      for (var i = 0; i < 6; i++) {
        expect(find.text('测试源$i').hitTestable(), findsOneWidget, reason: '前 3 行内的第 $i 个必须可见');
      }
      for (var i = 6; i < 18; i++) {
        expect(find.text('测试源$i').hitTestable(), findsNothing,
            reason: '第 $i 个（第 4 行起）收起态不该出现，要等展开');
      }

      // 第 3 行的两项也完整在区域内 —— 这就是"高度与可见条数 同口径"的验收。
      final section = tester
          .getRect(find.byKey(const ValueKey('network-sources-section')));
      for (final title in ['测试源4', '测试源5']) {
        final rect = tester.getRect(find.text(title));
        expect(rect.bottom, lessThanOrEqualTo(section.bottom),
            reason: '$title 在最后一行，底边必须不被裁切');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('源数 18、两列：展开后显示全部 18 个', (tester) async {
      installSources(18);
      await pumpPage(tester);
      expect(visibleCount(), 6, reason: '收起态先确认只有 6 个');

      await toggle(tester);

      // 展开态是 `NetworkSourcesReorderList`（自己可滚），全部源都在树里。
      final list = tester.widget<NetworkSourcesReorderList>(expandedList);
      expect(list.sources, hasLength(18), reason: '展开态必须拿到全部 18 个源');
      for (var i = 0; i < 18; i++) {
        expect(find.byKey(NetworkSourceRow.keyOf('custom_test_$i')),
            findsOneWidget,
            reason: '展开态第 $i 个源必须在树里（超出视口的靠列表自己滚）');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('收起态栅格不可滚动（physics 为 NeverScrollableScrollPhysics）',
        (tester) async {
      installSources(18);
      await pumpPage(tester);

      // 用户 2026-12-11："折叠时的那三行不用滚动嗷"。
      expect(gridPhysics(tester), isA<NeverScrollableScrollPhysics>(),
          reason: '收起态三行不许滚（只有展开态才滚）');

      // 轻微上滑会带动面板，但不应滚动内部网格，松手后面板回弹。
      final before = tester.getRect(find.text('测试源0'));
      await tester.drag(section, const Offset(0, -32));
      await settlePanel(tester);
      expect(expandedList, findsNothing);
      expect(sectionHeight(tester), expectedCollapsedHeight(3));
      final grid = tester.widget<GridView>(
          find.descendant(of: section, matching: find.byType(GridView)));
      expect(grid.controller!.offset, 0);
      expect(tester.getRect(find.text('测试源0')), before,
          reason: '收起态拖动不得滚动内容');
      expect(tester.takeException(), isNull);
    });

    testWidgets('宽屏（1400 dp）五列：折叠显示 15 个（3 行 × 5 列）', (tester) async {
      installSources(18);
      await pumpPage(tester, size: const Size(1400, 900));

      // 1400 - 12×2 = 1376 dp；`ceil(1376 / (320 + 12))` = ceil(4.14) = **5 列**。
      // ⚠️ 这条钉住"不给列数设人为上限"：曾有 `clamp(1, 4)` 把这里算成 4 列，
      // 而栅格真排 5 列 ⇒ 高度与排布又不同口径。
      expect(visibleCount(), 15, reason: '5 列 × 3 行 = 15 个');
      expect(sectionHeight(tester), expectedCollapsedHeight(3));

      // 第 1..5 个同一行，第 6 个换行回到第 1 列。
      final row1 = [
        for (var i = 0; i < 5; i++) tester.getRect(find.text('测试源$i')),
      ];
      for (var i = 1; i < 5; i++) {
        expect(row1[i].top, closeTo(row1[0].top, .5),
            reason: '第 ${i + 1} 个应与第 1 个同一行');
        expect(row1[i].left, greaterThan(row1[i - 1].left),
            reason: '第 ${i + 1} 个应在第 $i 个右侧');
      }
      final r5 = tester.getRect(find.text('测试源5'));
      expect(r5.top, greaterThan(row1[0].top), reason: '第 6 个应在下一行');
      expect(r5.left, closeTo(row1[0].left, .5), reason: '第 6 个应回到第 1 列');
      expect(tester.takeException(), isNull);
    });

    testWidgets('宽屏（1000 dp）三列：折叠显示 9 个（3 行 × 3 列），第 10 个不出现',
        (tester) async {
      installSources(18);
      await pumpPage(tester, size: const Size(1000, 900));

      // ⚠️ 这条是上面那个口径 bug 的回归护栏：`ceil(976 / 332)` = 3 列
      // （分母含 12 的列间距）。旧写法 `ceil(976 / 320)` = 4 列 ⇒ 会显示 12 个、
      // 但栅格实际只排 3 列 ⇒ 高度少算一行、第 4 行被裁一半。
      expect(visibleCount(), 9, reason: '3 列 × 3 行 = 9 个');
      expect(sectionHeight(tester), expectedCollapsedHeight(3),
          reason: '高度 3 行；若按 4 列算会错成"3 行 = 12 个但只排得下 9 个"');
      expect(find.text('测试源8'), findsOneWidget, reason: '最后一个可见的是第 3 行第 3 列');
      expect(find.text('测试源9').hitTestable(), findsNothing, reason: '第 10 个属于第 4 行，收起态不可见');

      // 真机量出的列 x（58 / 387.3 / 716.7）证明是 3 列。
      final r0 = tester.getRect(find.text('测试源0'));
      final r3 = tester.getRect(find.text('测试源3'));
      expect(r3.top, greaterThan(r0.top), reason: '第 4 个换行 ⇒ 不是 4 列');
      expect(tester.takeException(), isNull);
    });

    // ── 口径用例：直接验算法，不依赖渲染 ────────────────────────────────────
    //
    // 上面几条靠 420/1000 两个宽度覆盖；列数在 320 边界附近还有一组"扣不扣
    // 内边距会改变结果"的宽度（见下面第一条），那种宽度在整页 UI 用例里很难
    // 造出来（还要避开顶栏/抽屉的约束），所以单独钉算法。
    group('列数 / 行数口径', () {
      final layout = MainFavoritesPage.debugNetworkSourcesCollapsedLayout;

      test('3 行是行不是源：同一源数下，列数越多收起态显示的源越多', () {
        // 18 个源：两列 6 个、三列 9 个、五列 15 个 —— 都是 3 行。
        expect(layout.visibleCount(420, 18), 6, reason: '两列 × 3 行');
        expect(layout.visibleCount(1000, 18), 9, reason: '三列 × 3 行');
        expect(layout.visibleCount(1400, 18), 15, reason: '五列 × 3 行');
        expect(layout.rows(420, 18), 3);
        expect(layout.rows(1000, 18), 3);
        expect(layout.rows(1400, 18), 3);
        expect(MainFavoritesPage.debugNetworkSourcesCollapsedMaxRows, 3);
      });

      test('列数按**扣内边距后**的宽度算，且分母含列间距（与栅格逐字一致）', () {
        // `SliverGridDelegateWithMaxCrossAxisExtent` 的真实公式是
        //   ceil(crossAxisExtent / (maxCrossAxisExtent + crossAxisSpacing))
        // 即分母 320 + 12 = 332，**不是** 320。
        //
        // 历史 bug（本轮实测抓到）：分母漏掉间距、且用未扣内边距的宽度，
        // 在 1000 dp 宽屏上算出 4 列，栅格实际只排 3 列（真机量出 x =
        // 58 / 387.3 / 716.7）⇒ 高度按 4 列算成 3 行、栅格要 4 行 ⇒ 第 4 行被裁。

        // ① 扣内边距且分母含间距：356 - 24 = 332，整除 332 ⇒ 1 列；357 才 2 列。
        expect(layout.columns(356), 1,
            reason: '356 - 24 = 332，ceil(332/332) = 1');
        expect(layout.columns(357), 2, reason: '333 / 332 向上取整 = 2 列');
        // ② 连续区间：恰好整除时仍是较小列数，多 1 dp 才进下一档。
        expect(layout.columns(687), 2, reason: '663 / 332 = 1.99 ⇒ 2 列');
        expect(layout.columns(688), 2, reason: '664 / 332 = 2.0 整除 ⇒ 仍 2 列');
        expect(layout.columns(689), 3, reason: '665 / 332 = 2.003 ⇒ 3 列');
        // ③ 三个真实宽度的对账（与真机量出的条目 x 坐标一致）。
        expect(layout.columns(420), 2, reason: '手机竖屏 396 / 332 = 2 列');
        expect(layout.columns(1000), 3, reason: '1000 dp 宽屏 976 / 332 = 3 列');
        expect(layout.columns(1400), 5, reason: '1376 / 332 = 4.14 ⇒ 5 列');

        // 1 列时 5 个源 = 5 行，但收起态封顶 3 行 ⇒ 只显示 3 个。
        expect(layout.visibleCount(356, 5), 3, reason: '1 列时"3 行"就是 3 个源');
        // 反向对照：若误算成 2 列，会以为 5 个源只需 3 行、全部显示。
        // 两个口径在 356 上给出不同答案，这正是要钉住的分歧点。
        expect(layout.visibleCount(420, 5), 5,
            reason: '2 列时 5 个源 = 3 行，封顶后仍全显示（总数 5 才是上限）');
      });

      test('源数不足 3 行时不补空：行数按实际算', () {
        expect(layout.rows(420, 0), 0, reason: '无源不占行');
        expect(layout.rows(420, 1), 1);
        expect(layout.rows(420, 2), 1, reason: '两列时 2 个源正好 1 行');
        expect(layout.rows(420, 3), 2);
        expect(layout.rows(420, 4), 2, reason: '两列时 4 个源 = 2 行');
        expect(layout.rows(420, 6), 3);
        expect(layout.rows(420, 7), 3, reason: '7 个源也是 4 行，但封顶 3');
        expect(layout.visibleCount(420, 7), 6, reason: '封顶后只显示 6 个');
      });

      test('极端宽度不会算出病态列数，也不会除零', () {
        expect(layout.columns(0), 1, reason: '宽度为 0 时不能崩，回落到 1 列');
        expect(layout.columns(10), 1, reason: '比内边距还窄时也回落到 1 列');
        expect(layout.columns(-500), 1, reason: '负宽度（约束异常）也不能崩');
        expect(layout.columns(double.infinity), 1, reason: '非有限宽度回落到 1 列');
        // 超宽屏不设人为上限，只跟公式走：7976 / 332 = 24.02 ⇒ 25 列。
        // （栅格自己就是这个列数，跟着它走才不会错位。）
        expect(layout.columns(8000), 25);
      });
    });
  });
}
