// 搜索源管理页 · 拖动排序 + 勾选互不影响的端到端 widget 测试。
//
// ## 覆盖范围
//
//   1. 每一行都有拖拽手柄、都长按可拖（排序与勾选无关）；
//   2. **取消勾选不改变位置**：手柄仍在、行序不变，只翻
//      `pageVisibility['search/<key>']`，`pageOrder` 不被改写；
//   3. **重新勾上回到原位**（不是被追加到末尾）；
//   4. 长按第一行拖到末位 → 顺序写进 `pageOrder['search']`，列表 UI 同步；
//   5. 拖动只改顺序、不改变勾选集合；
//   6. **未勾选的源也能拖**（顺序与勾选是两件独立的事）；
//   7. `OnlineSearchLogic().searchableSources` 的顺序跟随拖动后的
//      `pageOrder['search']`（管理页排序 → 搜索页目标列表顺序）。
//
// ## 为什么「顺序」与「勾选」分开存
//
// 早期实现把 `pageOrder['search']` 当白名单（在列表里 = 勾选），取消勾选只能
// 靠删 key 表达——用户看到的是「一取消，这一项就跳到下半区去了」，重新勾上
// 还会被追加到末尾。用户的心智是「只是不显示，位置还在那儿」，所以勾选独立成
// `pageVisibility['search/<key>']`（缺省 true），位置由 `pageOrder` 单独记。
//
// ## 为什么必须用「手势」而不是调 `_reorder`
//
// 页面把 `_reorder` 私有化，测试能触达的只有真实手势路径。实现里
// `ReorderableDelayedDragStartListener` 用 `DelayedMultiDragGestureRecognizer`，
// 长按满 `kLongPressTimeout` 才起拖，所以不能直接用 `tester.drag`；写法沿用
// `pixiv_dir_name_template_editor_test.dart` / `illust_card_info_editor_test.dart`
// 的先例：`startGesture` → `pump()` 让 `PointerDownEvent` 送达 →
// `pump(kLongPressTimeout)` 起拖 → 分步 `moveBy` + `pump`（落点索引靠中间帧计算）
// → `up()` → 等 250ms 落位动画结束（此时才回调 `onReorder`）。
//
// ## 为什么不能用 `pumpAndSettle`
//
// 保存期间 `_saving` 会挂出 `LinearProgressIndicator`（无限动画），
// `pumpAndSettle` 永不返回。异步落盘走 `ComicSourcePreferences.saveConfig`
// （真实文件 IO，fake clock 推不动），所以用轮询 `pump` + `runAsync` 的
// `_waitForConfig` 等待，做法照抄
// `online_search_option_list_pipeline_test.dart` 的 `_waitForConfig`。

import 'dart:io';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_search/online_search_logic.dart';
import 'package:picakeep/pages/online_search/search_sources_settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  final originalPaths = PathProviderPlatform.instance;
  late List<ComicSource> originalSources;
  late List<String> originalSettings;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('search_sources_sort_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await App.init(dataPathOverride: '${workspace.path}/data');
  });
  tearDownAll(() async {
    await LogFileService.instance.dispose();
    PathProviderPlatform.instance = originalPaths;
    for (var attempt = 0; attempt < 4 && await workspace.exists(); attempt++) {
      try {
        await workspace.delete(recursive: true);
      } on FileSystemException {
        if (attempt == 3) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });
  setUp(() async {
    // 与 `online_search_option_list_pipeline_test.dart` 同一套复位：把
    // shared_preferences / 协调器路径状态 / settings 文件都清干净，
    // 避免上一个用例写下的顺序或可见性串到下一个。
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SettingsCommitCoordinator.debugResetAllPathState();
    final settingsFile = File('${App.dataPath}/settings');
    if (await settingsFile.exists()) await settingsFile.delete();
    appdata = Appdata();
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    appdata.settings[comicSourceSettingsIndex] =
        '{"version":1,"r18SourcesVisible":true}';
    originalSources = List.of(ComicSource.sources);
    originalSettings = List.of(appdata.settings);
  });
  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings = originalSettings;
  });

  group('搜索源管理：拖动排序', () {
    /// 造 3 个可搜索源，避免依赖真实内置源。
    ComicSource fakeSource(String key, String name) => ComicSource.named(
          key: key,
          name: name,
          requiresLogin: false,
          searchPageData: SearchPageData(
            loadPage: (_, __, ___) async => const Res(<BaseComic>[]),
          ),
        );

    setUp(() {
      ComicSource.sources
        ..clear()
        ..addAll([
          fakeSource('alpha', 'Alpha'),
          fakeSource('beta', 'Beta'),
          fakeSource('gamma', 'Gamma'),
        ]);
    });

    Finder row(String key) => find.byKey(ValueKey('search-source-$key'));

    Future<void> pumpPage(WidgetTester tester) async {
      await tester.pumpWidget(
          const MaterialApp(home: SearchSourcesSettingsPage()));
      // 初始没有保存动画，pumpAndSettle 安全。
      await tester.pumpAndSettle();
    }

    ReorderableDelayedDragStartListener listenerOf(
            WidgetTester tester, String key) =>
        tester.widget<ReorderableDelayedDragStartListener>(row(key));

    /// 列表当前的行序（按渲染顺序）。
    List<String> rowKeys(WidgetTester tester) => tester
        .widgetList<ReorderableDelayedDragStartListener>(
            find.byType(ReorderableDelayedDragStartListener))
        .map((w) => (w.key! as ValueKey<String>).value.replaceFirst(
            'search-source-', ''))
        .toList();

    testWidgets('1. 每一行都有拖拽手柄、都长按可拖', (tester) async {
      await pumpPage(tester);

      expect(rowKeys(tester), ['alpha', 'beta', 'gamma']);
      expect(find.byIcon(Icons.drag_handle), findsNWidgets(3));
      for (final key in <String>['alpha', 'beta', 'gamma']) {
        expect(
          find.descendant(
            of: row(key),
            matching: find.byIcon(Icons.drag_handle),
          ),
          findsOneWidget,
          reason: '$key 应显示拖拽手柄（手柄是视觉提示，起拖热区是整行）',
        );
        expect(listenerOf(tester, key).enabled, isTrue, reason: '$key 应可拖');
      }
      expect(listenerOf(tester, 'alpha').index, 0);
      expect(listenerOf(tester, 'beta').index, 1);
      expect(listenerOf(tester, 'gamma').index, 2);
    });

    testWidgets('2. 取消勾选：手柄仍在、位置不变、pageOrder 不被改写',
        (tester) async {
      await pumpPage(tester);
      final before = rowKeys(tester);

      await tester.tap(row('beta'));
      await tester.pump();
      await _waitForConfig(
        tester,
        (config) =>
            !config.isPageVisible(comicSourceSearchSection, 'beta'),
      );

      final saved = ComicSourceSettings.fromSettings(appdata.settings);
      expect(saved.isPageVisible(comicSourceSearchSection, 'beta'), isFalse,
          reason: '取消勾选只翻可见性');
      expect(saved.pageOrder[comicSourceSearchSection] ?? const <String>[],
          isEmpty,
          reason: '取消勾选不该写 pageOrder（早期白名单实现会删 key）');

      // 关键：行序完全不变，beta 仍在第 2 位（用户要的「位置还在那儿」）。
      expect(rowKeys(tester), before,
          reason: '取消勾选只改勾选态，列表行序完全不变');
      // 手柄也仍在（排序与勾选无关，未勾选的也能拖）。
      expect(find.byIcon(Icons.drag_handle), findsNWidgets(3));
      expect(
        find.descendant(
            of: row('beta'), matching: find.byIcon(Icons.drag_handle)),
        findsOneWidget,
        reason: '未勾选的行也有手柄（它仍可拖动调整位置）',
      );
      // 搜索页侧：beta 不再出现，其余顺序不变。
      expect(
        OnlineSearchLogic().searchableSources.map((s) => s.key),
        const <String>['alpha', 'gamma'],
      );
    });

    testWidgets('3. 重新勾上回到原位（不是追加到末尾）', (tester) async {
      await pumpPage(tester);

      await tester.tap(row('beta'));
      await tester.pump();
      await _waitForConfig(
        tester,
        (config) =>
            !config.isPageVisible(comicSourceSearchSection, 'beta'),
      );
      expect(
        OnlineSearchLogic().searchableSources.map((s) => s.key),
        const <String>['alpha', 'gamma'],
      );

      await tester.tap(row('beta'));
      await tester.pump();
      await _waitForConfig(
        tester,
        (config) => config.isPageVisible(comicSourceSearchSection, 'beta'),
      );

      expect(rowKeys(tester), ['alpha', 'beta', 'gamma']);
      expect(
        OnlineSearchLogic().searchableSources.map((s) => s.key),
        const <String>['alpha', 'beta', 'gamma'],
        reason: 'beta 回到原来第 2 位，而不是被追加到末尾',
      );
    });

    testWidgets('4. 长按把第一行拖到末位：顺序落盘为 [beta, gamma, alpha]',
        (tester) async {
      await pumpPage(tester);

      await _longPressDragDown(tester, 'alpha', rows: 3);

      await _waitForPageOrder(
        tester,
        (keys) => listEquals(keys, const <String>['beta', 'gamma', 'alpha']),
      );

      final saved = ComicSourceSettings.fromSettings(appdata.settings)
          .pageOrder[comicSourceSearchSection];
      expect(saved, const <String>['beta', 'gamma', 'alpha']);

      // 列表 UI 也按新顺序排列。
      expect(rowKeys(tester), ['beta', 'gamma', 'alpha']);
      final betaTop = tester.getTopLeft(row('beta')).dy;
      final gammaTop = tester.getTopLeft(row('gamma')).dy;
      final alphaTop = tester.getTopLeft(row('alpha')).dy;
      expect(betaTop, lessThan(gammaTop));
      expect(gammaTop, lessThan(alphaTop));
    });

    testWidgets('5. 拖动不改变勾选集合', (tester) async {
      await pumpPage(tester);

      await _longPressDragDown(tester, 'alpha', rows: 3);
      await _waitForPageOrder(
        tester,
        (keys) => listEquals(keys, const <String>['beta', 'gamma', 'alpha']),
      );

      final saved = ComicSourceSettings.fromSettings(appdata.settings)
              .pageOrder[comicSourceSearchSection] ??
          const <String>[];
      expect(saved, hasLength(3));
      expect(saved.toSet(), <String>{'alpha', 'beta', 'gamma'});

      final checkboxes = tester.widgetList<Checkbox>(find.byType(Checkbox));
      expect(checkboxes, hasLength(3));
      expect(checkboxes.every((c) => c.value == true), isTrue,
          reason: '拖动只调顺序，不应取消任何勾选');
    });

    testWidgets('6. 未勾选的源也能拖（顺序与勾选独立）', (tester) async {
      await pumpPage(tester);

      // 先取消 beta：它仍留在第 2 位，只是不勾选。
      await tester.tap(row('beta'));
      await tester.pump();
      await _waitForConfig(
        tester,
        (config) =>
            !config.isPageVisible(comicSourceSearchSection, 'beta'),
      );

      // 把未勾选的 beta 从第 2 位拖到末位。
      await _longPressDragDown(tester, 'beta', rows: 2);
      await _waitForPageOrder(
        tester,
        (keys) => listEquals(keys, const <String>['alpha', 'gamma', 'beta']),
      );

      final saved = ComicSourceSettings.fromSettings(appdata.settings);
      expect(saved.pageOrder[comicSourceSearchSection],
          const <String>['alpha', 'gamma', 'beta']);
      expect(saved.isPageVisible(comicSourceSearchSection, 'beta'), isFalse,
          reason: '拖动只改顺序，不应把未勾选的源勾上');
      expect(
        OnlineSearchLogic().searchableSources.map((s) => s.key),
        const <String>['alpha', 'gamma'],
        reason: '搜索页仍不显示 beta，但 alpha/gamma 的相对顺序跟着走',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('7. 搜索页顺序跟随管理页拖动后的顺序', (tester) async {
      await pumpPage(tester);

      await _longPressDragDown(tester, 'alpha', rows: 3);
      await _waitForPageOrder(
        tester,
        (keys) => listEquals(keys, const <String>['beta', 'gamma', 'alpha']),
      );

      // 本功能的最终目的：搜索页目标列表顺序 = 管理页排出的顺序。
      expect(
        OnlineSearchLogic().searchableSources.map((s) => s.key).toList(),
        const <String>['beta', 'gamma', 'alpha'],
      );
      expect(
        OnlineSearchLogic().searchableSources.map((s) => s.key).toList(),
        ComicSourceSettings.fromSettings(appdata.settings)
            .pageOrder[comicSourceSearchSection],
      );
    });
  });
}

/// 长按 [key] 对应的行，向下拖过 [rows] 行后松手。
///
/// `ReorderableDelayedDragStartListener` 要长按满 [kLongPressTimeout] 才起拖；
/// 起拖后必须分步移动 + `pump`：`ReorderableListView` 的插入位索引靠中间帧的
/// 目标几何计算，一次性跳到终点会被当成没经过中间位置。
///
/// 注意拖到**末位**需要比「行数 × 行高」更远：插入位算法要求被拖项顶端越过
/// 最后一个条目的底边，才会把 newIndex 落到 itemCount（拖到列表末尾）。
Future<void> _longPressDragDown(
  WidgetTester tester,
  String key, {
  required int rows,
}) async {
  final finder = find.byKey(ValueKey('search-source-$key'));
  final start = tester.getCenter(finder);
  final rowHeight = tester.getRect(finder).height;
  final totalDy = rowHeight * rows + rowHeight * 0.5;

  final gesture = await tester.startGesture(start);
  // 先 pump 一次让 PointerDownEvent 真正送达（同一帧内发 down/up 会被合并）。
  await tester.pump();
  // 超过长按阈值后才进入拖动（DelayedMultiDragGestureRecognizer）。
  await tester.pump(kLongPressTimeout);
  await tester.pump(const Duration(milliseconds: 100));

  const steps = 12;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(Offset(0, totalDy / steps));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await gesture.up();
  // 松手后落位动画 250ms，动画结束才回调 onReorder → _reorder → _save。
  // 保存期间有无限进度条，不能 pumpAndSettle。
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 25));
  }
}

List<String> _pageOrder() =>
    ComicSourceSettings.fromSettings(appdata.settings)
        .pageOrder[comicSourceSearchSection] ??
    const <String>[];

/// 等异步 `ComicSourcePreferences.saveConfig` 把 live settings 发布出来。
///
/// settings 提交走真实文件 IO（fake clock 推不动 dart:io 的 Future），所以用
/// `runAsync` 给 IO 真实时间窗口；最多等 5 秒（与
/// `online_search_option_list_pipeline_test.dart` 同一做法）。
Future<void> _waitForConfig(
  WidgetTester tester,
  bool Function(ComicSourceSettings config) settled,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    if (settled(ComicSourceSettings.fromSettings(appdata.settings))) {
      // 发布 settings 之后 `_save` 的 finally 还要再 setState 一次关掉 _saving
      // （进度条）。再给一次真实 IO 窗口 + 一帧，避免下一条断言看到保存中间态。
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
      return;
    }
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }
  fail('等待配置落盘超时：pageOrder=${_pageOrder()} '
      'pageVisibility=${ComicSourceSettings.fromSettings(appdata.settings).pageVisibility}');
}

/// 等 `pageOrder['search']` 落到 [settled] 认可的值。
Future<void> _waitForPageOrder(
  WidgetTester tester,
  bool Function(List<String> keys) settled,
) async {
  await _waitForConfig(tester, (config) {
    final keys = config.pageOrder[comicSourceSearchSection] ?? const <String>[];
    return settled(keys);
  });
}
