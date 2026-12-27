/// 124 §124.10 真机反馈修正的**页面级**回归（真实 SQLite + 真实 MainFavoritesPage）。
///
/// 守三件事：
/// 1. **F1 滚动暂停**：夹内列表开始滚动 → 自动更新队列暂停、不再开始下一条；
///    滚停（`ScrollEnd`）后防抖 ~300ms 才恢复。滚动中成功的自动更新**不得立刻
///    刷新列表**（真机「卡手」的根因），只挂 pending，滚停后一次性补刷。
/// 2. **F2 搜索按钮**：夹内顶栏不再有 `favorite-folder-search-button`（排序按钮
///    仍在）；顶栏放大镜的收藏夹范围由 `MainFavoritesPage.currentSearchFolder`
///    + `favoritesTopBarSearchFolder` 按「当前 tab 是否收藏页 + 是否进夹」决定。
/// 3. **F3 开关位置**：「更新卡片信息」弹窗的自动更新开关在**标题行右侧**（一行：
///    `自动更新信息 [Switch] ⓘ`），ⓘ 打开说明浮窗，切换即持久化，360dp 不溢出。
///
/// 环境照抄 `local_favorite_groups_ui_test.dart`：`App.init` + 受管临时根 + 组
/// 服务/legacy manager 同根。⚠️ fake-async 里真实 IO 必须用 `runAsync` + `pump`
/// 交替推进（`flush` / `until`），不能直接 `await` 真实 IO Future；也不要
/// `pumpAndSettle`（页面的无限转圈动画会一直等）。
library;

import 'dart:async';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorites_auto_update.dart';
import 'package:picakeep/foundation/local_favorites_update.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/venera_import_marker.dart'
    show kVeneraStagingRootPrefsKey;
import 'package:picakeep/foundation/venera_match_store.dart'
    show
        VeneraFavoriteWriteState,
        VeneraMatchEntry,
        VeneraMatchState,
        VeneraMatchVia,
        VeneraMatchStore;
import 'package:picakeep/pages/favorites/favorite_group_folder_tile.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
import 'package:picakeep/pages/main_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 自动更新 runner 的「成功」结果（updated=1：与真实链路里成功写回同口径）。
LocalFavoriteUpdateReport _okReport() => const LocalFavoriteUpdateReport(
      total: 1,
      updated: 1,
      unsupported: 0,
      failed: 0,
      cancelled: false,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final service = LocalFavoriteGroupService.instance;
  final manager = LocalFavoritesManager();
  final originalPaths = PathProviderPlatform.instance;
  final originalSettings = List<String>.of(appdata.settings);
  final originalMode = managedDataSourceMode;
  late Directory workspace;
  late String folderA;
  const folderItemCount = 36;
  const searchButtonKey = ValueKey('favorite-folder-search-button');
  const sortButtonKey = ValueKey('favorite-folder-sort-button');
  const switchKey = ValueKey<String>('local-favorite-auto-update-switch');
  const infoButtonKey =
      ValueKey<String>('local-favorite-auto-update-info-button');
  const infoDialogKey =
      ValueKey<String>('local-favorite-auto-update-info-dialog');
  const infoCloseKey =
      ValueKey<String>('local-favorite-auto-update-info-close');
  const breadcrumbKey = ValueKey<String>('favorite-group-folder-breadcrumb');

  FavoriteItem item(String id) => FavoriteItem(
        target: id,
        name: '条目 $id',
        author: '',
        coverPath: '',
        type: FavoriteType.jm,
        tags: const <String>[],
      );

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = await Directory.systemTemp.createTemp('favorites-auto-scroll-');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });

  tearDownAll(() async {
    await service.dispose();
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(originalMode);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // App 单例仍持有句柄时不强删。
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    MainFavoritesPage.debugResetSession();
    MainFavoritesPage.debugAutoUpdateRunner = null;
    final root = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    appdata.settings[22] = p.join(root.path, 'downloads');
    appdata.settings[44] = '0,1.0';
    appdata.settings[50] = 'zh_CN';
    appdata.settings[52] = '0';
    appdata.settings[androidRootModeSettingIndex] = '0';
    appdata.settings[androidShizukuModeSettingIndex] = '0';
    appdata.settings[favoritesLibraryViewSettingIndex] = 'local';
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await manager.init(dataRoots: [root.path]);
    await service.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await service.ensureReady();
    folderA = 'A 夹 ${DateTime.now().microsecondsSinceEpoch}';
    await service.createFolder(folderA);
    for (var i = 0; i < folderItemCount; i++) {
      await service.addComicAsync(folderA, item('A-$i'));
    }
  });

  tearDown(() async {
    MainFavoritesPage.debugAutoUpdateRunner = null;
    // 先关服务再关 manager（服务持有 sidecar 句柄与待完成协调）。
    await service.dispose();
    manager.dispose();
    await closeCoverLifecycleFixture();
    // 单例跨用例共用：dispose 后必须 debugReset 才能下一条再 init。
    await service.debugReset();
    MainFavoritesPage.debugResetSession();
  });

  Future<void> flush(WidgetTester tester, [int count = 1]) async {
    for (var i = 0; i < count; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> until(WidgetTester tester, bool Function() ready,
      {String? reason, int attempts = 300}) async {
    for (var i = 0; i < attempts && !ready(); i++) {
      await flush(tester);
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    expect(tester.takeException(), isNull);
  }

  Finder grid() => find.descendant(
      of: find.byType(ComicsPageView), matching: find.byType(GridView));

  int contentVersion(WidgetTester tester) => tester
      .widget<ComicsPageView>(find.byType(ComicsPageView))
      .refreshVersion;

  Future<void> launch(WidgetTester tester,
      {Size size = const Size(420, 780)}) async {
    tester.view.physicalSize = size * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.indigo, useMaterial3: true),
      home: const Scaffold(body: MainFavoritesPage()),
    ));
    await until(
        tester, () => find.byType(FavoriteGroupFolderTile).evaluate().isNotEmpty,
        reason: '组页应渲染夹卡片（真实快照驱动）');
  }

  Future<void> openFolder(WidgetTester tester, String folder) async {
    final tile = find.ancestor(
        of: find.text(folder), matching: find.byType(FavoriteGroupFolderTile));
    await tester.ensureVisible(tile);
    await tester.pump();
    await tester.tap(tile);
    await until(
      tester,
      () =>
          find.byType(ComicsPageView).evaluate().isNotEmpty &&
          tester.widget<ComicsPageView>(find.byType(ComicsPageView)).folder ==
              folder &&
          grid().evaluate().isNotEmpty,
      reason: '打开夹后应显示 ComicsPageView + GridView',
    );
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// 收尾：先卸载页面（dispose 清队列 + 取消防抖计时），再把挂起的 gate 放行，
  /// 并多推进几拍让「runner → 写自动更新记录」跑完。
  ///
  /// 写记录是异步的（prefs 读写）：只 pump 一帧可能还没写完，会把未完成的异步
  /// 留给下一个用例（实测下一用例的队列迟迟不开始下一条）。
  /// 卸载后 `mounted == false`，放行后的成功分支不会 setState；队列已 dispose，
  /// 也不会再开始新条目。
  Future<void> teardownPage(
      WidgetTester tester, List<Completer<LocalFavoriteUpdateReport>> gates) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    for (final gate in gates) {
      if (!gate.isCompleted) gate.complete(_okReport());
    }
    await flush(tester, 10);
  }

  group('F1 滚动暂停自动更新 / 滚中不刷新', () {
    testWidgets('滚动中成功不立刻刷新；滚停防抖后补刷新并恢复队列', (tester) async {
      final gates = <Completer<LocalFavoriteUpdateReport>>[];
      final calls = <String>[];
      MainFavoritesPage.debugAutoUpdateRunner = (folder, comic) {
        calls.add(comic.target);
        final gate = Completer<LocalFavoriteUpdateReport>();
        gates.add(gate);
        return gate.future;
      };
      addTearDown(() {
        MainFavoritesPage.debugAutoUpdateRunner = null;
        for (final gate in gates) {
          if (!gate.isCompleted) gate.complete(_okReport());
        }
      });

      await launch(tester);
      await openFolder(tester, folderA);
      await until(tester, () => calls.isNotEmpty,
          reason: '滚到可见条目应自动入队并开始第一条');
      // 进夹后的 folders / 组快照异步尾部可能还会走一次 `_applyFolders`
      // （`_contentVersion++`）：先让它稳定，再取版本基线，避免把无关刷新算到
      // 自动更新头上。
      await flush(tester, 15);
      final scroll = tester.widget<GridView>(grid()).controller!;
      final before = contentVersion(tester);

      // jumpTo 同步发 ScrollStart + ScrollEnd：pause 队列 + 启动 300ms 防抖。
      scroll.jumpTo(240);
      await tester.pump();
      expect(scroll.offset, greaterThan(0));

      // 滚动中第一条成功 → 只挂 pending，不得立刻 setState 重刷列表。
      gates.first.complete(_okReport());
      await flush(tester, 3); // fake 时间 +60ms（仍在 300ms 防抖内）
      expect(contentVersion(tester), before,
          reason: '滚动中成功不得立刻刷新列表（会卡手）');
      expect(calls.length, 1, reason: '暂停期间不得开始下一条');

      await tester.pump(const Duration(milliseconds: 120)); // 累计 ~180ms
      await flush(tester, 2); // +40ms → ~220ms，仍 < 300ms
      expect(contentVersion(tester), before);
      expect(calls.length, 1, reason: '300ms 防抖未到，不得恢复队列');

      // 过 300ms 防抖 → resume + 把挂起的刷新补上（一次）。
      await tester.pump(const Duration(milliseconds: 150)); // 累计 ~370ms
      await tester.pump();
      expect(contentVersion(tester), before + 1,
          reason: '滚停后应把挂起的刷新补上');
      await flush(tester, 2);
      expect(contentVersion(tester), before + 1,
          reason: 'pending 只补一次，不重复刷新');

      // 恢复后经条目间隔（默认 200ms）开始第二条。
      await tester.pump(const Duration(milliseconds: 250));
      await flush(tester, 3);
      expect(calls.length, 2, reason: 'resume 后队列应继续下一条');

      await teardownPage(tester, gates);
      expect(MainFavoritesPage.debugAutoUpdateRunner, isNotNull);
    });

    testWidgets('持续拖动未松手时超过防抖时长仍暂停；松手滚停后才恢复并刷新',
        (tester) async {
      final gates = <Completer<LocalFavoriteUpdateReport>>[];
      final calls = <String>[];
      MainFavoritesPage.debugAutoUpdateRunner = (folder, comic) {
        calls.add(comic.target);
        final gate = Completer<LocalFavoriteUpdateReport>();
        gates.add(gate);
        return gate.future;
      };
      addTearDown(() {
        MainFavoritesPage.debugAutoUpdateRunner = null;
        for (final gate in gates) {
          if (!gate.isCompleted) gate.complete(_okReport());
        }
      });

      await launch(tester);
      await openFolder(tester, folderA);
      await until(tester, () => calls.isNotEmpty,
          reason: '滚到可见条目应开始第一条');
      // 让进夹后的 folders / 组快照异步尾部走完再取版本基线（同用例 1）。
      await flush(tester, 15);
      final before = contentVersion(tester);

      // 按住拖动但不松手：只发 ScrollStart，没有 ScrollEnd → 应一直暂停。
      final gesture =
          await tester.startGesture(tester.getCenter(grid()));
      await gesture.moveBy(const Offset(0, -160));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 滚动中成功 → 挂 pending，不刷新。
      gates.first.complete(_okReport());
      await flush(tester, 3);
      expect(contentVersion(tester), before, reason: '滚动中成功不得立刻刷新');

      // 手指仍按着，等超过 300ms 防抖时长：不得恢复、不得开始下一条。
      await tester.pump(const Duration(milliseconds: 500));
      await flush(tester, 2);
      expect(calls.length, 1, reason: '没有 ScrollEnd（未松手）不得恢复队列');
      expect(contentVersion(tester), before, reason: '未滚停不得刷新列表');

      // 松手 → ScrollEnd（可能带惯性）→ 多推几拍直到滚停 + 防抖结束。
      await gesture.up();
      await tester.pump();
      for (var i = 0; i < 12 && contentVersion(tester) == before; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(contentVersion(tester), before + 1,
          reason: '松手滚停并过 300ms 防抖后应补刷新');

      // 队列恢复 → 第二条。条目间隔 200ms 由「Stopwatch 真实时间 + Timer fake
      // 时间」共同凑满：封面改为异步解析后，第一条结束到滚停恢复的真实间隔
      // 可能不足 200ms，恢复后第一拍只够触发第一次间隔（剩余仍要走 Timer），
      // 因此按「直到开始第二条」多推几拍，不再假设一次 pump 就够。
      for (var i = 0; i < 30 && calls.length < 2; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        await flush(tester, 1);
      }
      expect(calls.length, 2, reason: '松手滚停后队列应恢复');

      await teardownPage(tester, gates);
    });
  });

  group('F2 搜索按钮已删 + 顶栏搜索按是否进夹切范围', () {
    testWidgets('夹内无额外搜索按钮；顶栏放大镜只在收藏页+进夹时收窄', (tester) async {
      await launch(tester);

      // 未进夹：收藏页不在任何夹内 → 顶栏放大镜搜全部。
      expect(MainFavoritesPage.currentSearchFolder, isNull);
      expect(
        favoritesTopBarSearchFolder(
            activeTab: MainTabId.favorites, favoritesCurrentFolder: null),
        isNull,
      );

      await openFolder(tester, folderA);
      expect(find.byKey(searchButtonKey), findsNothing,
          reason: 'F2：夹内顶栏不再有搜索按钮（用户反馈：不该在排序旁多一个）');
      expect(find.byKey(sortButtonKey), findsOneWidget,
          reason: '排序按钮必须保留');
      expect(find.byIcon(Icons.search), findsOneWidget,
          reason: '搜索图标只应剩操作区「搜索」那一个（进夹后不可点），不再有夹内按钮');

      expect(MainFavoritesPage.currentSearchFolder, folderA,
          reason: '进夹后镜像当前夹，供顶栏放大镜读取');
      expect(
        favoritesTopBarSearchFolder(
            activeTab: MainTabId.favorites, favoritesCurrentFolder: folderA),
        folderA,
        reason: '当前在收藏页且已进夹 → 顶栏放大镜只搜当前夹',
      );
      for (final tab in <MainTabId>[
        MainTabId.me,
        MainTabId.ai,
        MainTabId.explore,
        MainTabId.serviceInfo,
      ]) {
        expect(
          favoritesTopBarSearchFolder(
              activeTab: tab, favoritesCurrentFolder: folderA),
          isNull,
          reason: '其它 tab 的顶栏搜索不收窄（$tab）',
        );
      }

      // 点顶栏返回夹列表 → 当前夹清空 → 顶栏搜索回全局。
      await tester.tap(find.byKey(breadcrumbKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(ComicsPageView), findsNothing);
      expect(MainFavoritesPage.currentSearchFolder, isNull);
      expect(
        favoritesTopBarSearchFolder(
            activeTab: MainTabId.favorites, favoritesCurrentFolder: null),
        isNull,
      );

      // 再进夹后卸载页面（离开收藏 tab / State 销毁）→ 镜像必须清 null。
      await openFolder(tester, folderA);
      expect(MainFavoritesPage.currentSearchFolder, folderA);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(MainFavoritesPage.currentSearchFolder, isNull,
          reason: '收藏页 dispose 后顶栏搜索必须回全局，不能残留旧夹');
    });
  });

  group('F3 开关在标题行右侧 + ⓘ 浮窗', () {
    testWidgets('360dp：一行 `自动更新信息 [开关] ⓘ`，ⓘ 打开说明，切换即持久化',
        (tester) async {
      await launch(tester, size: const Size(360, 800));
      await until(tester, () => find.byTooltip('更新卡片信息').evaluate().isNotEmpty,
          reason: '操作区「更新信息」入口应出现');
      await tester.tap(find.byTooltip('更新卡片信息'));
      await until(
          tester, () => find.byKey(switchKey).evaluate().isNotEmpty,
          reason: '点「更新卡片信息」应弹出选择面板并带自动更新开关');
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull, reason: '360dp 下标题行不得溢出');

      final switchFinder = find.byKey(switchKey);
      expect(switchFinder, findsOneWidget);
      expect(tester.widget<Switch>(switchFinder).value, isTrue,
          reason: '自动更新默认开');
      expect(find.text('自动更新信息'), findsOneWidget);
      expect(find.byKey(infoButtonKey), findsOneWidget);

      // 几何：标题、说明、开关、ⓘ 同处标题行；开关组在标题右侧。
      final titleRect = tester.getRect(find.text('更新卡片信息'));
      final labelRect = tester.getRect(find.text('自动更新信息'));
      final switchRect = tester.getRect(switchFinder);
      final infoRect = tester.getRect(find.byKey(infoButtonKey));
      expect(titleRect.center.dy, closeTo(labelRect.center.dy, 14),
          reason: '「自动更新信息」与标题同一行');
      expect(titleRect.center.dy, closeTo(switchRect.center.dy, 16),
          reason: '开关在标题行内（不是弹窗底部）');
      expect(titleRect.center.dy, closeTo(infoRect.center.dy, 16),
          reason: 'ⓘ 在标题行内');
      expect(labelRect.left, greaterThan(titleRect.right - 1),
          reason: '开关组在标题右侧');
      expect(switchRect.left, greaterThan(labelRect.right - 1));
      expect(infoRect.left, greaterThan(switchRect.right - 1));
      expect(infoRect.right, lessThanOrEqualTo(360));
      // 面板是 DraggableScrollableSheet（初始 62% 高）：标题行应在**面板顶部**
      // （而非弹窗底栏），且明显高于面板中线。
      final sheetRect = tester.getRect(find.byType(BottomSheet));
      expect(titleRect.top - sheetRect.top, lessThan(64),
          reason: '标题行在面板顶部（不是底部 footer）');
      expect(titleRect.center.dy, lessThan(sheetRect.center.dy),
          reason: '标题行位于面板上半部');

      // 描述不再占版面（收进 ⓘ 浮窗）。
      expect(find.text('滚动 / 点击时自动更新信息'), findsNothing);
      expect(find.textContaining('失败 12 小时后重试'), findsNothing);

      // ⓘ → 浮窗显示说明。
      await tester.tap(find.byKey(infoButtonKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(infoDialogKey), findsOneWidget,
          reason: '点 ⓘ 应弹出信息浮窗');
      expect(find.textContaining('只更新缺封面或还没更新过的收藏'), findsOneWidget);
      expect(find.textContaining('失败 12 小时后重试'), findsOneWidget);
      await tester.tap(find.byKey(infoCloseKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(infoDialogKey), findsNothing, reason: '点「知道了」关闭浮窗');

      // 切换 → 即时写入全局 prefs。
      await tester.tap(switchFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.widget<Switch>(switchFinder).value, isFalse);
      var prefs = await tester.runAsync(SharedPreferences.getInstance);
      expect(prefs!.getBool(localFavoriteAutoUpdateEnabledPrefKey), isFalse,
          reason: '切换后必须立刻持久化（不依赖弹窗关闭）');

      // 再点一次切回开（默认开；保持 mock prefs 干净）。
      await tester.tap(switchFinder);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.widget<Switch>(switchFinder).value, isTrue);
      prefs = await tester.runAsync(SharedPreferences.getInstance);
      expect(prefs!.getBool(localFavoriteAutoUpdateEnabledPrefKey), isTrue);
      expect(tester.takeException(), isNull);
    });
  });

  group('124.16 自动更新成功 → 匹配队列同步已匹配', () {
    const stagingRoot = r'D:\venera_auto_update_root';

    Future<void> seedPending(
      WidgetTester tester, {
      required String entryId,
      required String favoriteTarget,
      required String favoriteFolder,
    }) async {
      await tester.runAsync(
        () => VeneraMatchStore.instance.insertBaselineEntry(
          rootPath: stagingRoot,
          entryId: entryId,
          directoryName: '目录-$entryId',
          covered: true,
          sourceKey: 'jm',
          comicId: favoriteTarget,
          title: '条目 $favoriteTarget',
          favoriteFolder: favoriteFolder,
          favoriteTarget: favoriteTarget,
          favoriteType: FavoriteType.jm.key,
        ),
      );
    }

    Future<VeneraMatchEntry?> readEntry(
      WidgetTester tester,
      String entryId,
    ) async {
      return tester.runAsync<VeneraMatchEntry?>(
        () => VeneraMatchStore.instance.entry(
          rootPath: stagingRoot,
          entryId: entryId,
        ),
      );
    }

    testWidgets('滚动触发的自动更新成功 → 同收藏的待匹配行变 matched（via=favoriteUpdate）',
        (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: stagingRoot,
        localFavoriteAutoUpdateEnabledPrefKey: true,
      });
      await seedPending(
        tester,
        entryId: 'auto-sync-ok',
        favoriteTarget: 'A-0',
        favoriteFolder: folderA,
      );
      final calls = <String>[];
      MainFavoritesPage.debugAutoUpdateRunner = (folder, comic) async {
        calls.add('${comic.target}@$folder');
        return _okReport();
      };
      addTearDown(() => MainFavoritesPage.debugAutoUpdateRunner = null);

      await launch(tester);
      await openFolder(tester, folderA);
      await until(tester, () => calls.isNotEmpty,
          reason: '滚到可见条目应触发自动更新');

      // 成功分支：真实链路在 updateLocalFavoritesCardInfo 内已标过；注入 runner
      // 时由页面成功分支补调（幂等）。等同步落库（SharedPreferences + sqlite）。
      VeneraMatchEntry? entry;
      for (var i = 0; i < 80 && entry?.state != VeneraMatchState.matched; i++) {
        await flush(tester, 2);
        entry = await readEntry(tester, 'auto-sync-ok');
      }
      expect(entry, isNotNull);
      expect(entry!.state, VeneraMatchState.matched,
          reason: '自动更新成功 → 匹配队列同步已匹配');
      expect(entry.matchVia, VeneraMatchVia.favoriteUpdate);
      expect(entry.matchedSourceKey, 'jm');
      expect(entry.matchedComicId, 'A-0');
      expect(entry.matchedTarget, 'A-0');
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.updated);
      expect(entry.matchedMeta?.title, '条目 A-0');
      expect(entry.attemptCount, 0, reason: '同步不是匹配尝试');
      expect(tester.takeException(), isNull);
    });

    testWidgets('自动更新失败（failed>0）→ 不标 matched，仍是待匹配', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        kVeneraStagingRootPrefsKey: stagingRoot,
        localFavoriteAutoUpdateEnabledPrefKey: true,
      });
      await seedPending(
        tester,
        entryId: 'auto-sync-fail',
        favoriteTarget: 'A-1',
        favoriteFolder: folderA,
      );
      final calls = <String>[];
      MainFavoritesPage.debugAutoUpdateRunner = (folder, comic) async {
        calls.add(comic.target);
        return const LocalFavoriteUpdateReport(
          total: 1,
          updated: 0,
          unsupported: 0,
          failed: 1,
          cancelled: false,
        );
      };
      addTearDown(() => MainFavoritesPage.debugAutoUpdateRunner = null);

      await launch(tester);
      await openFolder(tester, folderA);
      await until(tester, () => calls.isNotEmpty,
          reason: '滚到可见条目应触发自动更新');
      await flush(tester, 20);
      final entry = await readEntry(tester, 'auto-sync-fail');
      expect(entry, isNotNull);
      expect(entry!.state, VeneraMatchState.covered,
          reason: '自动更新失败不得标已匹配');
      expect(entry.matchVia, isNull);
      expect(tester.takeException(), isNull);
    });
  });
}
