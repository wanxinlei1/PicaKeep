/// 收藏页「网络」区的**展开态在进源返回后恢复**（81 号计划 §14，2026-12-19）。
///
/// ## 用户反馈（2026-12-19 14:03）
///
/// 在展开的网络源区点进某个源 → 进入该源 → 返回后，网络区变回折叠的 3 行（6 格），
/// 而不是进入前那种展开铺满的样子。期望：**从哪一态点进去，返回或收起该源后
/// 就回到哪一态**；从折叠态进去的返回后仍是折叠。
///
/// ## 根因
///
/// 进源时 `onTapSource` 只写了 `_networkSourcesExpanded = false`（81 号计划 §4 P0
/// 的「进源自动收起」），没有记住进入前是不是展开；返回主列表的路径也没有把它
/// 恢复，于是返回后永远停在折叠。
///
/// ## 本文件守什么
///
/// 只渲染真 `MainFavoritesPage`，用最小假源（不碰组库/网络）：挂载 → 展开 → 点源
/// → 看到 `NetworkFavoriteWidget` → 返回 → 断言展开态/折叠态是否恢复。
/// 用例覆盖：
/// 1. 展开 → 点源（进入时先自动收起）→ 顶栏点回 → 仍展开；
/// 2. 展开 → 点源 → 系统返回（`NetworkFavoriteWidget` 的 `onExitSource` → 父级
///    `_exitNetworkSource`）→ 仍展开；
/// 3. 折叠 → 点源 → 返回 → 仍折叠（不能被误恢复成展开）；
/// 4. 展开态手动点收起 → 折叠（回归）；
/// 5. 展开 → 进源 → 返回 → 再手动收起 → 折叠；再展开正常（用户操作优先）；
/// 6. 进源后源被停用/不再列出 → `_handleSourceAvailability` 回退主列表 → 仍按
///    进入前状态恢复（不被默认成折叠）；
/// 7. 页面重建（State 销毁重建）后仍还原展开态（`_FavoritesPageSession` 内存态）；
/// 8. `debugResetSession` 后回默认折叠。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:picakeep/pages/favorites/network_sources_reorder_list.dart';
import 'package:picakeep/pages/favorites/network_sources_toggle_fab.dart';

/// 假源：只带 `favoriteData`，无真实网络能力（与
/// `network_sources_expand_collapse_test.dart` 同款最小配置）。
///
/// `multiFolder: true` + `allFavoritesId: 'all'`：点进源后先显示文件夹列表
/// （`NetworkFavoriteWidget._buildFolderList` 的 ListTile），这是用户截图里的
/// 「点进源」形态；`loadFolders` 返回一个离线文件夹。
ComicSource _fakeSource(String key, String title) => ComicSource.named(
      key: key,
      name: title,
      data: const {'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: '${key}_fav',
        title: title,
        multiFolder: true,
        allFavoritesId: 'all',
        loadFolders: () async => const Res({'folder-1': '离线文件夹甲'}),
        loadComic: (page, [folder]) async =>
            const Res<List<BaseComic>>(<BaseComic>[]),
      ),
      requiresLogin: false,
    );

void _size(WidgetTester tester) {
  const size = Size(420, 780);
  tester.view.physicalSize = size * 2;
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
}

void main() {
  late List<ComicSource> originalSources;
  late List<String> originalSettings;

  setUp(() {
    // 展开态如今也写进跨页面实例的会话：每条用例从确定的根状态开始，
    // 否则上一条停在展开态时会污染下一条的初始态（与组/夹会话同一口径）。
    MainFavoritesPage.debugResetSession();
    originalSources = List<ComicSource>.of(ComicSource.sources);
    originalSettings = List<String>.of(appdata.settings);
  });

  tearDown(() {
    MainFavoritesPage.debugResetSession();
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
  });

  /// 装 8 个网络源：两列 4 行，超过折叠态 3 行（6 个），展开态才看得到全部。
  void installSources([int count = 8]) {
    ComicSource.sources
      ..clear()
      ..addAll([
        for (var i = 0; i < count; i++)
          _fakeSource('custom_test_$i', '测试源$i'),
      ]);
    appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
      r18SourcesVisible: false,
    ).encode();
  }

  final fab = find.byKey(networkSourcesToggleFabKey);
  // 130：折叠时同一列表仍在，进源期间也按 expanded 判定。
  final expandedList = find.byWidgetPredicate(
    (widget) => widget is NetworkSourcesReorderList && widget.expanded,
  );

  /// 渲染真页面（结构同 `network_sources_expand_collapse_test.dart`）。
  Future<void> pumpPage(WidgetTester tester) async {
    _size(tester);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: const Scaffold(body: MainFavoritesPage()),
    ));
    await tester.pump();
  }

  /// 等页面里的网络源出现并对齐首帧。
  Future<void> waitFor(WidgetTester tester, Finder finder,
      {int attempts = 100}) async {
    for (var i = 0; i < attempts; i++) {
      if (finder.hitTestable().evaluate().isNotEmpty) return;
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(finder.hitTestable(), findsOneWidget);
  }

  /// 点悬浮按钮并等网络区高度动画（320 ms）走完（按固定时长推进，原因见
  /// `network_sources_expand_collapse_test.dart`：页面上有常驻加载指示器，
  /// `pumpAndSettle` 会超时）。
  Future<void> toggle(WidgetTester tester) async {
    await tester.tap(fab);
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 在**展开态**点进指定源；返回后调用方按需再做断言。
  Future<void> enterSourceExpanded(WidgetTester tester, String key) async {
    final row = find.byKey(NetworkSourceRow.keyOf(key));
    expect(row, findsOneWidget, reason: '展开态应显示源 $key');
    await tester.tap(row.hitTestable());
    await tester.pump();
    // 进源：内容区换成 NetworkFavoriteWidget，等它加载出文件夹/或至少挂载。
    await waitFor(tester, find.byType(NetworkFavoriteWidget));
    expect(find.byType(NetworkFavoriteWidget), findsOneWidget);
    expect(expandedList, findsNothing,
        reason: '进入源期间网络区必须仍按 §4 P0 自动收起（不让展开区占满屏）');
  }

  /// 在折叠态直接按文案点源，验证同一列表的点击路径。
  /// 返回后调用方按需再做断言。
  Future<void> enterSourceCollapsed(WidgetTester tester, String title) async {
    final tile = find.text(title);
    expect(tile, findsOneWidget, reason: '折叠态应显示源「$title」');
    await tester.tap(tile.hitTestable());
    await tester.pump();
    await waitFor(tester, find.byType(NetworkFavoriteWidget));
    expect(find.byType(NetworkFavoriteWidget), findsOneWidget);
    expect(expandedList, findsNothing, reason: '进入源期间仍保持自动收起');
  }

  /// 点顶栏（`_buildTopBar`）返回网络源列表：网络源模式下它是 `InkWell(onTap:
  /// _exitNetworkSource)`，文案是该源标题。
  Future<void> tapTopBarBack(WidgetTester tester, String title) async {
    // 顶栏与源内容里可能都有标题文案：顶栏是页面最上面那条 48 高 Material。
    // 用 `Icons.cloud`（网络源模式下顶栏图标，且只在顶栏出现）往上找 InkWell。
    final cloud = find.byIcon(Icons.cloud);
    expect(cloud, findsOneWidget, reason: '网络源模式下顶栏应显示网络源图标');
    final topBar = find.ancestor(of: cloud, matching: find.byType(InkWell));
    expect(topBar, findsWidgets);
    await tester.tap(topBar.first);
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 断言回到网络收藏主列表：抽屉滑入并回到进入时的形态。
  void expectExpanded() {
    expect(expandedList, findsOneWidget,
        reason: '返回主列表后网络区应恢复进入前的展开态（显示全部源的铺满列表）');
    expect(find.byKey(networkSourcesToggleFabKey), findsOneWidget);
    // 全部 8 个源在展开态里都应存在（两列 4 行，超过折叠态 3 行）。
    for (var i = 0; i < 8; i++) {
      expect(find.byKey(NetworkSourceRow.keyOf('custom_test_$i')),
          findsOneWidget, reason: '展开态应显示全部源（含折叠态被隐藏的 custom_test_6/7）');
    }
  }

  void expectCollapsed() {
    expect(expandedList, findsNothing,
        reason: '折叠态进入源后返回仍应保持折叠（不能误恢复成展开）');
    expect(find.byType(FavoritesActionRow), findsOneWidget,
        reason: '折叠态下操作区必须回来');
  }

  testWidgets('展开 → 点源（进入时自动收起）→ 顶栏点回 → 仍恢复展开', (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));

    expect(expandedList, findsNothing, reason: '初始默认折叠');
    await toggle(tester);
    expect(expandedList, findsOneWidget, reason: '点悬浮按钮后展开');
    // 折叠态只显示 6 个；展开态 8 个全在（证明展开真的生效，是两态差异）。
    expect(find.byKey(NetworkSourceRow.keyOf('custom_test_7')), findsOneWidget);

    await enterSourceExpanded(tester, 'custom_test_0');

    await tapTopBarBack(tester, '测试源0');
    expect(find.byType(NetworkFavoriteWidget), findsNothing,
        reason: '顶栏点回应退出网络源、回到源列表');
    expectExpanded();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('展开 → 点源 → 系统返回（onExitSource → _exitNetworkSource）→ 仍恢复展开',
      (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));
    await toggle(tester);
    await enterSourceExpanded(tester, 'custom_test_1');

    // 系统返回键：本页 PopScope(canPop: false) 由 NetworkFavoriteWidget 消费，
    // 其回调最终 `widget.onExitSource()` → 父级 `_exitNetworkSource`。
    await tester.binding.handlePopRoute();
    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(NetworkFavoriteWidget), findsNothing,
        reason: '系统返回应退出网络源（不退出整个收藏页）');
    expectExpanded();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('折叠 → 点源 → 返回 → 仍保持折叠（不能被误恢复成展开）', (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));

    expect(expandedList, findsNothing, reason: '初始就是折叠态');
    await enterSourceCollapsed(tester, '测试源0');

    await tapTopBarBack(tester, '测试源0');
    expect(find.byType(NetworkFavoriteWidget), findsNothing);
    expectCollapsed();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('展开态手动点「收起」→ 折叠（正常交互回归）', (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));

    await toggle(tester);
    expect(expandedList, findsOneWidget);
    await toggle(tester);
    expect(expandedList, findsNothing, reason: '再点悬浮按钮（收起）应回到折叠态');
    expect(find.byType(FavoritesActionRow), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('展开 → 进源 → 返回仍展开 → 再手动收起 → 折叠；再展开正常（用户操作优先）',
      (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));

    await toggle(tester);
    await enterSourceExpanded(tester, 'custom_test_0');
    await tapTopBarBack(tester, '测试源0');
    expectExpanded();

    // 返回后用户手动收起：这是新的「用户意图」，必须生效而不是被旧记录弹回展开。
    await toggle(tester);
    expect(expandedList, findsNothing, reason: '返回后手动点收起应折叠');
    expect(find.byType(FavoritesActionRow), findsOneWidget);

    // 再手动展开：同样正常。
    await toggle(tester);
    expect(expandedList, findsOneWidget, reason: '再点一次应重新展开');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('进源后源被停用 → _handleSourceAvailability 回退主列表 → 仍恢复进入前的展开态',
      (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));

    await toggle(tester);
    expect(expandedList, findsOneWidget);
    await enterSourceExpanded(tester, 'custom_test_0');

    // 把当前源置为停用（isEnabled=false），再通知可用性变化：页面把
    // `_selectedNetworkSource` 清回 null 并回退网络源列表。
    final settings = ComicSourceSettings.fromSettings(appdata.settings);
    settings.enabled['custom_test_0'] = false;
    appdata.settings[comicSourceSettingsIndex] = settings.encode();
    ComicSource.notifyAvailabilityChanged('custom_test_0');

    await tester.pump();
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(NetworkFavoriteWidget), findsNothing,
        reason: '源不可用后应回退到网络源列表');
    // 剩余 7 个源仍有 4 行（两列），被停用的源从列表消失，所以只数剩余项。
    expect(expandedList, findsOneWidget,
        reason: '源不可用退出也要恢复进入前的展开态，不能默认成折叠');
    for (var i = 1; i < 8; i++) {
      expect(find.byKey(NetworkSourceRow.keyOf('custom_test_$i')),
          findsOneWidget, reason: '展开态应显示其余仍可用的源');
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('页面重建（State 销毁重建）后仍还原展开态（会话内存态，不落盘）', (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));
    await toggle(tester);
    expect(expandedList, findsOneWidget);

    // 卸载整棵树：State 被 dispose。会话 `_FavoritesPageSession` 仍在内存里。
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(NetworkSourcesReorderList), findsNothing,
        reason: '卸载后页面不在树里');

    // 重新挂载新页面（等价于页面被重建/切 tab 回来）：第一帧就应还原展开态，
    // 不能悄悄退回默认折叠。
    await pumpPage(tester);
    await tester.pump();
    expect(expandedList, findsOneWidget,
        reason: '页面重建后应从会话还原展开态（用户离开时是展开）');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('debugResetSession 后页面回默认折叠（测试隔离口径）', (tester) async {
    installSources();
    await pumpPage(tester);
    await waitFor(tester, find.text('测试源0'));
    await toggle(tester);
    expect(expandedList, findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    MainFavoritesPage.debugResetSession();

    await pumpPage(tester);
    await tester.pump();
    expect(expandedList, findsNothing,
        reason: '显式重置会话后应回到默认折叠（各用例从根状态开始）');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
