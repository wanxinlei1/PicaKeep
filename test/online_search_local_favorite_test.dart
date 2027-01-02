/// 118 号计划 §7 步骤 6 D：在线搜索结果页多选「收藏到本地」端到端
/// （真实本地收藏库 + 真实「复制到收藏夹」底部面板 + 真实页面）。
///
/// 2026-12-19 真机反馈后：多选收藏到本地的选择器改为复用 `showLocalFolderCopySheet`
/// （与本地收藏「复制到收藏夹」同一面板：BottomSheet + 分组栏 + Checkbox + 底栏
/// 主按钮 + 新建收藏夹）；断言从旧 `AlertDialog` /「添加到所选收藏夹」改为新面板。
///
/// 覆盖：jm 多选写库并退出选择态；JS 写 `js:` 包装 + 原始 key 哈希；对话框
/// 取消不改选择态；部分失败保留选择态、修复后重试成功；全部已存在退出；
/// 重搜 / 切源清空选择与快照不串旧源；`_rebuildItems` 重建 `_items` 后快照
/// 仍可收藏；不支持源提示不弹框不写库；收藏与下载并存。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart'
    show synchronizeNetworkFavoriteCoverOwners;
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/foundation/pixiv_bookmark_state.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/pages/share_plaza/plaza_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

class _OfflineClient implements HttpClient {
  @override
  set autoUncompress(bool value) {}
  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      throw const SocketException('Offline cover fixture');
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network call: ${invocation.memberName}');
}

class _Comic extends BaseComic {
  const _Comic(
    this.id, {
    this.subTitle = '',
    this.tags = const <String>[],
  });

  @override
  final String id;
  @override
  final String subTitle;
  @override
  final List<String> tags;

  @override
  String get title => '作品 $id';
  @override
  String get cover => '';
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'kind': 'fake', 'id': id};
}

/// 可搜索的假源：`loadPage` 立即返回固定条目，并记录每次请求。
class _SourceFixture {
  _SourceFixture({
    required this.key,
    required this.name,
    this.items = const <BaseComic>[],
  });

  final String key;
  final String name;
  List<BaseComic> items;
  final List<({String keyword, int page, String option})> requests =
      <({String keyword, int page, String option})>[];
  final enqueued = <String>[];

  late final ComicSource source = ComicSource.named(
    key: key,
    name: name,
    data: const <String, dynamic>{'token': 'fixture'},
    searchPageData: SearchPageData(
      defaultOption: '',
      loadPage: (keyword, page, option) async {
        requests.add((keyword: keyword, page: page, option: option));
        return Res<List<BaseComic>>(
          List<BaseComic>.of(items),
          subData: 1,
        );
      },
    ),
    comicPageBuilder: (comic) => Scaffold(body: Text('detail-${comic.id}')),
  );

  BatchDownloadEntry entryFor(BaseComic comic, String key) =>
      BatchDownloadEntry(
        key: key,
        title: comic.title,
        enqueue: () async {
          enqueued.add(comic.id);
          return const Res<bool>(true);
        },
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late Directory root;
  var serial = 0;
  final manager = LocalFavoritesManager();
  final originalPaths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;
  late List<String> savedSettings;
  late List<ComicSource> savedSources;
  late String savedMode;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    open.overrideFor(
        OperatingSystem.windows,
        () =>
            DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
    temp = await Directory.systemTemp.createTemp('pk-online-search-localfav-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
    savedMode = managedDataSourceMode;
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  tearDownAll(() async {
    PlazaStore.instance.dispose();
    HistoryManager().dispose();
    await LocalFavoritesManager().dispose();
    await synchronizeNetworkFavoriteCoverOwners(dataRoot: App.dataPath);
    final ledger = File('${App.dataPath}/cover_lifecycle/ledger.db');
    if (await ledger.exists()) await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = originalPaths;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setTagTranslationsForTesting(<String, Map<String, String>>{}, ready: true);
    PixivBookmarkStateStore.shared.clear();
    savedSettings = List<String>.of(appdata.settings);
    if (appdata.settings.length <= comicTileDisplayConfigSettingIndex) {
      appdata.settings.addAll(List<String>.filled(32, ''));
    }
    savedSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    appdata.settings[25] = '0';
    appdata.settings[64] = '0';
    appdata.settings[83] = '1';
    appdata.settings[44] = '0,1.0';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    appdata.searchHistory.clear();
    appdata.blockingKeyword.clear();
    HttpOverrides.global = _OfflineHttp();

    root = await Directory('${temp.path}/${serial++}').create();
    setManagedDataRootOverride(root.path);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
  });

  tearDown(() async {
    HttpOverrides.global = savedHttp;
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    appdata.searchHistory.clear();
    resetTagTranslationsForTesting();
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });

  Future<void> until(WidgetTester tester, bool Function() ready,
      {int maxRounds = 300, String? reason}) async {
    for (var i = 0; i < maxRounds && !ready(); i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    await tester.pump();
  }

  Future<void> pumpPage(WidgetTester tester, _SourceFixture fixture) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: OnlineSearchResultPage(
        source: fixture.source,
        keyword: 'kw',
        option: '',
        batchDownloadEntryBuilder: (context, source, comic, key) async =>
            fixture.entryFor(comic, key),
        // 120 号计划：本文件只回归 118 的收藏流程（列表 tags 原样）；详情 tags
        // 的覆盖/回退由 `online_detail_tags_test.dart` 与
        // `online_favorite_tags_enrich_page_test.dart` 专项覆盖。这里注入 fake
        // 返回 null → 回退列表 tags（与原有断言一致），也避免真联网初始化内置源
        // cookie 库、把临时目录里的 sqlite 文件占住导致 tearDownAll 删不掉。
        onlineDetailTagsFetcher: (_, __) async => null,
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> openCollectDialog(WidgetTester tester) async {
    await tester.tap(find.byTooltip('收藏到本地'));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsOneWidget,
        reason: '点「收藏到本地」必须打开与本地收藏「复制到收藏夹」同一底部面板');
    expect(find.byType(AlertDialog), findsNothing, reason: '旧单选圆圈对话框不再使用');
    expect(find.text('收藏到本地'), findsOneWidget);
    expect(find.text('分享到广场'), findsOneWidget);
    expect(find.byType(Checkbox), findsWidgets,
        reason: '文件夹行尾出 Checkbox（多选目标），不是旧对话框里的圆圈列表');
  }

  Future<void> checkFolder(WidgetTester tester, String name) async {
    await tester.tap(find.byKey(ValueKey<String>('copy-target-$name')));
    await tester.pumpAndSettle();
  }

  Future<void> submitDialog(WidgetTester tester, {int folders = 1}) async {
    await tester.tap(find.text('添加到 $folders 个收藏夹'));
    await until(
      tester,
      () => find.byType(BottomSheet).evaluate().isEmpty,
      reason: '提交必须真正落盘并关闭面板',
    );
    await tester.pumpAndSettle();
  }

  Future<void> cancelDialog(WidgetTester tester) async {
    // 新面板没有「取消」按钮：点遮罩关闭（与本地收藏复制面板同一交互）。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(find.byType(AlertDialog), findsNothing);
  }

  Future<void> drainFeedback(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }

  testWidgets('jm 多选收藏到本地：写库正确并退出选择态', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _SourceFixture(
      key: 'jm',
      name: 'Jm 搜索源',
      items: [
        const _Comic('1', subTitle: '作者1', tags: ['tag-a']),
        const _Comic('2', subTitle: '作者2', tags: ['tag-b']),
      ],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byTooltip('收藏到本地'), findsOneWidget,
        reason: '在线搜索结果页多选底栏必须有「收藏到本地」入口');
    expect(find.byTooltip('导出清单'), findsNothing,
        reason: '在线搜索结果页没有导出按钮');

    await tester.tap(find.text('作品 2'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 2 项'), findsOneWidget);

    await openCollectDialog(tester);
    expect(find.text('把选中的 2 本添加到选中的收藏夹'), findsOneWidget);
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 2);
    final first = saved.firstWhere((item) => item.target == '1');
    expect(first.type.key, 2, reason: 'jm → FavoriteType.jm(2)');
    expect(first.name, '作品 1');
    expect(first.author, '作者1');
    expect(first.tags, ['tag-a']);
    expect(saved.map((item) => item.target).toSet(), {'1', '2'});
    expect(find.text('已选 2 项'), findsNothing, reason: '全部成功退出多选态');
    expect(find.text('已添加 2 本到「A」'), findsOneWidget);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('JS 源多选写 js: 包装 + 原始 key 哈希（不是 picacg 0）',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _SourceFixture(
      key: 'custom_js_demo',
      name: 'JS 搜索源',
      items: const [
        _Comic('abc', subTitle: '上传者abc', tags: ['js-tag']),
        _Comic('def', subTitle: '上传者def'),
      ],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 abc'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('作品 def'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 2 项'), findsOneWidget);

    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 2);
    final abc = saved.firstWhere((item) => item.target == 'js:custom_js_demo:abc');
    expect(abc.type.key, 'custom_js_demo'.hashCode);
    expect(abc.type.key, isNot(0), reason: 'JS 收藏绝不能回落写成 picacg');
    expect(abc.name, '作品 abc');
    expect(abc.author, '上传者abc');
    expect(abc.tags, ['js-tag']);
    expect(
      saved.map((item) => item.target).toSet(),
      {'js:custom_js_demo:abc', 'js:custom_js_demo:def'},
    );
    expect(find.text('已选 2 项'), findsNothing);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('对话框取消：不写库、选择态保留、可再次打开', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _SourceFixture(
      key: 'jm',
      name: 'Jm 搜索源',
      items: const [_Comic('1', subTitle: '作者1')],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await openCollectDialog(tester);
    await cancelDialog(tester);

    expect(manager.getAllComics('A'), isEmpty, reason: '取消对话框不得写库');
    expect(find.text('已选 1 项'), findsOneWidget, reason: '取消不改选择态');
    expect(find.textContaining('已取消收藏'), findsNothing,
        reason: '无跳过条目时取消保持静默');
    expect(find.textContaining('未收藏'), findsNothing);

    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await submitDialog(tester);
    expect(manager.getAllComics('A').length, 1);
    expect(find.text('已选 1 项'), findsNothing);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('部分失败：保留选择态；修复后重试成功并退出', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.createFolder('B');
    });
    final db = sqlite3.open('${root.path}/local_favorite.db');
    addTearDown(db.dispose);
    db.execute(
        'CREATE TRIGGER reject BEFORE INSERT ON "B" WHEN NEW.target = \'2\' BEGIN SELECT RAISE(ABORT, \'fixture failure\'); END;');
    final fixture = _SourceFixture(
      key: 'jm',
      name: 'Jm 搜索源',
      items: const [_Comic('1', subTitle: '作者1'), _Comic('2', subTitle: '作者2')],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('作品 2'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await checkFolder(tester, 'B');
    await submitDialog(tester, folders: 2);

    expect(find.textContaining('失败 1 本'), findsOneWidget,
        reason: '结果提示必须含失败项');
    expect(find.text('已选 2 项'), findsOneWidget,
        reason: '部分失败（allCompleted=false）必须保留选择态与快照');
    expect(manager.getAllComics('A').length, 2);
    expect(manager.getAllComics('B').length, 1);

    db.execute('DROP TRIGGER reject');
    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await checkFolder(tester, 'B');
    await submitDialog(tester, folders: 2);

    expect(manager.getAllComics('A').length, 2);
    expect(manager.getAllComics('B').length, 2, reason: '重试补齐失败项');
    expect(find.text('已选 2 项'), findsNothing,
        reason: '重试 allCompleted=true 后退出选择态');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('全部已存在：提示已在目标收藏夹中并退出选择态', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.addComic(
        'A',
        FavoriteItem(
          target: '1',
          name: '作品 1',
          coverPath: '',
          author: '作者1',
          type: FavoriteType.jm,
          tags: const [],
        ),
      );
    });
    final fixture = _SourceFixture(
      key: 'jm',
      name: 'Jm 搜索源',
      items: const [_Comic('1', subTitle: '作者1')],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    expect(find.text('「A」中已有这 1 本'), findsOneWidget);
    expect(find.text('已选 1 项'), findsNothing,
        reason: 'allCompleted（全部已存在为 true）应退出选择态');
    expect(manager.getAllComics('A').length, 1, reason: '幂等，不重复写入');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('重搜清空选择与快照：旧快照不串进新结果', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _SourceFixture(
      key: 'jm',
      name: 'Jm 搜索源',
      items: const [_Comic('1', subTitle: '作者1')],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 1 项'), findsOneWidget);

    // 新关键词返回新结果（兼容旧快照若残留会把旧 id 带进来）。
    fixture.items = const [_Comic('9', subTitle: '作者9')];
    await tester.enterText(find.byType(TextField).first, 'new keyword');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(fixture.requests.last.keyword, 'new keyword');
    expect(find.text('已选 1 项'), findsNothing,
        reason: '重搜走 `_clearBatchSelection`，必须清空选择与快照');
    expect(find.text('作品 1'), findsNothing, reason: '旧结果已被新结果替换');
    expect(find.text('作品 9'), findsOneWidget);

    await tester.longPress(find.text('作品 9'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 1 项'), findsOneWidget);

    await openCollectDialog(tester);
    expect(find.text('把选中的 1 本添加到选中的收藏夹'), findsOneWidget,
        reason: '新结果只选中 1 条，旧快照不得串入');
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 1);
    expect(saved.single.target, '9', reason: '写库 target 只属新源新结果条目');
    expect(saved.single.name, '作品 9');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('切源清空选择与快照：新源收藏不串旧源条目', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final alpha = _SourceFixture(
      key: 'jm',
      name: 'Alpha',
      items: const [_Comic('1', subTitle: '作者1')],
    );
    final beta = _SourceFixture(
      key: 'nhentai',
      name: 'Beta',
      items: const [_Comic('b9', subTitle: '作者b9')],
    );
    ComicSource.sources
      ..clear()
      ..addAll([alpha.source, beta.source]);
    await pumpPage(tester, alpha);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.tap(find.byTooltip('切换源'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Beta'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(beta.requests, isNotEmpty, reason: '切源后应使用新源重新搜索');
    expect(find.text('已选 1 项'), findsNothing,
        reason: '切源走 `_clearBatchSelection`，必须清空选择与快照');

    await tester.longPress(find.text('作品 b9'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 1 项'), findsOneWidget);

    await openCollectDialog(tester);
    expect(find.text('把选中的 1 本添加到选中的收藏夹'), findsOneWidget,
        reason: '新源只选中 1 条，旧源快照不得串入');
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 1);
    expect(saved.single.target, 'b9', reason: '新源条目的 target');
    expect(saved.single.type.key, 6, reason: 'nhentai → FavoriteType.nhentai(6)');
    expect(saved.single.name, '作品 b9');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('快照不随 _rebuildItems 丢失：重建 _items 后仍能收藏', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _SourceFixture(
      key: 'jm',
      name: 'Jm 搜索源',
      items: const [_Comic('1', subTitle: '作者1'), _Comic('2', subTitle: '作者2')],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 1 项'), findsOneWidget);

    // 触发 `_displayChanged` → `_rebuildItems`：清空并按 `_rawPages` 重建 `_items`。
    tagTranslationChanges.value++;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    // 列表卡片与操作队列胶囊都显示作品名，故用 findsWidgets。
    expect(find.text('作品 1'), findsWidgets);
    expect(find.text('已选 1 项'), findsOneWidget,
        reason: '`_rebuildItems` 不清选择');

    await openCollectDialog(tester);
    expect(find.text('把选中的 1 本添加到选中的收藏夹'), findsOneWidget,
        reason: '快照取自选中时的条目，不因 _items 重建而丢失');
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 1);
    expect(saved.single.target, '1');
    expect(saved.single.type.key, 2);
    expect(find.text('已选 1 项'), findsNothing);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('不支持源（声明式）：提示原因、可切换草稿、不写库、保留选择态',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _SourceFixture(
      key: 'custom_decl',
      name: '声明式搜索源',
      items: const [_Comic('1')],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.widgetWithIcon(
        IconButton, Icons.bookmark_add_outlined));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(AlertDialog), findsNothing,
        reason: '全部不可写时不弹空对话框');
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(find.text('分享到广场'), findsOneWidget);
    expect(find.text('新建并选中'), findsNothing,
        reason: '声明式源只允许分享，不显示可写收藏夹');
    expect(find.textContaining('无法收藏到本地'), findsOneWidget);
    expect(find.textContaining('该来源暂不支持收藏到本地'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('destination-plaza')));
    await tester.pumpAndSettle();
    expect(find.text('本地分享清单草稿'), findsOneWidget);
    expect(find.byKey(const ValueKey('plaza-new-draft-button')), findsOneWidget);
    expect(find.byKey(const ValueKey('plaza-draft-save-button')), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget, reason: '不退出选择态');
    expect(manager.getAllComics('A'), isEmpty, reason: '声明式/未知源不写库');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('收藏与下载并存：收藏退出后重新选择仍可走既有下载入队',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _SourceFixture(
      key: 'jm',
      name: 'Jm 搜索源',
      items: const [_Comic('1', subTitle: '作者1'), _Comic('2', subTitle: '作者2')],
    );
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await pumpPage(tester, fixture);

    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await submitDialog(tester);
    expect(find.text('已选 1 项'), findsNothing);
    expect(manager.getAllComics('A').length, 1);

    // 再选另一条并点下载：既有 batchEntryBuilder + 入队路径不受收藏影响。
    await tester.longPress(find.text('作品 2'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('已选 1 项'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '下载'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(fixture.enqueued, ['2'], reason: '下载入队仍走既有 batchEntryBuilder');
    expect(manager.getAllComics('A').length, 1,
        reason: '下载不应改动本地收藏');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });
}
