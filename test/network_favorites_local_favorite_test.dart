/// 118 号计划 §7 步骤 6 C：网络收藏页多选「收藏到本地」+ 单条「转存本地」
/// 端到端（真实本地收藏库 + 真实「复制到收藏夹」底部面板 + 真实页面）。
///
/// 2026-12-19 真机反馈后：多选收藏到本地的选择器改为复用 `showLocalFolderCopySheet`
/// （与本地收藏「复制到收藏夹」同一面板：BottomSheet + 分组栏 + Checkbox + 底栏
/// 主按钮 + 新建收藏夹）；断言从旧 `AlertDialog` /「添加到所选收藏夹」改为新面板。
///
/// 覆盖：jm 多选写库并退出选择态；JS 写 `js:` 包装 + 原始 key 哈希；多夹；
/// 对话框取消不写库且不改选择态；混选不支持的条目（空 id）跳过并在弹框关闭后
/// 提示；全部已存在退出；部分失败保留选择态、修复后重试成功；快照不依赖
/// `_items`（取消网络收藏后仍可把已选条目收藏到本地）；不支持源（声明式）
/// 提示不弹框不写库；单条转存 JS / pixiv / 不支持源；Pixiv 瀑布流分支底栏。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart'
    show synchronizeNetworkFavoriteCoverOwners;
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';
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

class _BatchFixture {
  _BatchFixture({
    required this.items,
    this.sourceKey = 'jm',
    this.secondPageItems = const <BaseComic>[],
  }) {
    source = ComicSource.named(
      key: sourceKey,
      name: '收藏测试源',
      data: const <String, dynamic>{'token': 'offline-account', 'userId': '99'},
      favoriteData: FavoriteData(
        key: sourceKey,
        title: '平台收藏',
        loadComic: (page, [folder]) async {
          loadPages.add(page);
          if (page <= 1) {
            return Res<List<BaseComic>>(
              List<BaseComic>.of(items),
              subData: secondPageItems.isEmpty ? 1 : 2,
            );
          }
          return Res<List<BaseComic>>(
            List<BaseComic>.of(secondPageItems),
            subData: 2,
          );
        },
      ),
    );
  }

  final List<BaseComic> items;
  final List<BaseComic> secondPageItems;
  final String sourceKey;
  late final ComicSource source;
  final enqueued = <String>[];
  final loadPages = <int>[];

  BatchDownloadEntry _entry(BaseComic comic, String key) => BatchDownloadEntry(
        key: key,
        title: comic.title,
        enqueue: () async {
          enqueued.add(comic.id);
          return const Res<bool>(true);
        },
      );

  Future<BatchDownloadEntry?> _buildEntry(
    BuildContext context,
    ComicSource source,
    BaseComic comic,
    String? folderId,
    String key,
  ) async =>
      _entry(comic, key);
}

JmComicBrief _jm(String id) => JmComicBrief(
      id: id,
      title: '批量作品$id',
      author: '作者$id',
      coverUrl: 'https://offline.invalid/$id.png',
      tags: const ['tag-a'],
    );

CustomComic _js(String id, {String sourceKey = 'custom_js_demo'}) =>
    CustomComic(
      'JS 作品 $id',
      '上传者$id',
      'https://offline.invalid/js-$id.png',
      id,
      const ['js-tag'],
      '',
      sourceKey,
    );

PixivComicBrief _pixiv(String id) => PixivComicBrief(
      id: id,
      title: '瀑布作品$id',
      cover: 'https://offline.invalid/$id.jpg',
      author: '作者$id',
      tags: const ['pixiv-tag'],
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: 800,
      height: 1200,
    );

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
    temp = await Directory.systemTemp.createTemp('pk-network-local-fav-');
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
    savedSettings = List<String>.of(appdata.settings);
    if (appdata.settings.length <= comicTileDisplayConfigSettingIndex) {
      appdata.settings.addAll(List<String>.filled(32, ''));
    }
    savedSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    appdata.settings[44] = '0,1.0';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    appdata.settings[25] = '0';
    appdata.settings[64] = '0';
    appdata.settings[83] = '1';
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
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });

  /// 驱动真实异步 IO（提交链路在 `Zone.root` 的串行队列里）：借 `runAsync`
  /// 让真实事件循环跑一轮，再有界 pump；上限只防挂死。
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

  Future<void> pumpPage(WidgetTester tester, _BatchFixture fixture) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NetworkFavoriteWidget(
          source: fixture.source,
          onExitSource: () {},
          batchEntryBuilder: fixture._buildEntry,
          // 120 号计划：本文件只回归 118 的收藏流程（列表 tags 原样）；详情 tags
          // 的覆盖/回退由 `online_detail_tags_test.dart` 与
          // `online_favorite_tags_enrich_page_test.dart` 专项覆盖。这里注入
          // fake 返回 null → 回退列表 tags（与原有断言一致），也避免真联网
          // 初始化内置源 cookie 库、把临时目录里的 sqlite 文件占住导致
          // tearDownAll 删不掉。
          onlineDetailTagsFetcher: (_, __) async => null,
        ),
      ),
    ));
    await tester.pumpAndSettle();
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
    final fixture = _BatchFixture(items: [_jm('1'), _jm('2')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byTooltip('收藏到本地'), findsOneWidget,
        reason: '网络收藏多选底栏必须有「收藏到本地」入口');

    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await openCollectDialog(tester);
    expect(find.text('把选中的 2 本添加到选中的收藏夹'), findsOneWidget,
        reason: '面板说明文案的计数 = 可写条目数');
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 2);
    final first = saved.firstWhere((item) => item.target == '1');
    expect(first.type.key, 2, reason: 'jm → FavoriteType.jm(2)');
    expect(first.name, '批量作品1');
    expect(first.author, '作者1');
    expect(first.coverPath, 'https://offline.invalid/1.png');
    expect(first.tags, ['tag-a']);
    expect(saved.map((item) => item.target).toSet(), {'1', '2'});
    expect(find.text('已选 2 项'), findsNothing, reason: '全部成功应退出多选态');
    expect(find.text('已添加 2 本到「A」'), findsOneWidget);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('JS 源多选写 js: 包装 + 原始 key 哈希（不是 picacg 0）',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(
      sourceKey: 'custom_js_demo',
      items: [_js('abc'), _js('def')],
    );
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 2);
    final abc = saved.firstWhere((item) => item.target == 'js:custom_js_demo:abc');
    expect(abc.type.key, 'custom_js_demo'.hashCode);
    expect(abc.type.key, isNot(0), reason: 'JS 收藏绝不能回落写成 picacg');
    expect(abc.name, 'JS 作品 abc');
    expect(abc.author, '上传者abc');
    expect(abc.tags, ['js-tag']);
    expect(
      saved.map((item) => item.target).toSet(),
      {'js:custom_js_demo:abc', 'js:custom_js_demo:def'},
    );
    expect(find.text('已选 1 项'), findsNothing);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('多选 2 条勾选 2 个收藏夹：每夹 2 条', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.createFolder('B');
    });
    final fixture = _BatchFixture(items: [_jm('1'), _jm('2')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pumpAndSettle();
    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await checkFolder(tester, 'B');
    await submitDialog(tester, folders: 2);

    expect(manager.getAllComics('A').length, 2);
    expect(manager.getAllComics('B').length, 2);
    expect(find.text('已选 2 项'), findsNothing);
    expect(find.text('已添加 4 本到 2 个收藏夹'), findsOneWidget,
        reason: '2 个收藏夹 × 2 本 = 4 条关系，按新面板的汇总口径报入');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('对话框取消：不写库、选择态保留、可再次打开', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(items: [_jm('1')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    await openCollectDialog(tester);
    await cancelDialog(tester);

    expect(manager.getAllComics('A'), isEmpty,
        reason: '取消对话框不得写库');
    expect(find.text('已选 1 项'), findsOneWidget,
        reason: '取消不改选择态，用户可继续操作');
    expect(find.textContaining('已取消收藏'), findsNothing,
        reason: '无跳过条目时取消保持静默');
    expect(find.textContaining('未收藏'), findsNothing);

    // 快照仍在：再次点收藏仍能打开对话框并提交成功。
    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await submitDialog(tester);
    expect(manager.getAllComics('A').length, 1);
    expect(find.text('已选 1 项'), findsNothing);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('混选空 id 条目：弹框只计可写条目；取消后弹框关闭才提示跳过原因',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(
      sourceKey: 'custom_js_demo',
      items: [_js(''), _js('abc')],
    );
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await openCollectDialog(tester);
    expect(find.text('把选中的 1 本添加到选中的收藏夹'), findsOneWidget,
        reason: '空 id 条目不可写，只把可写的 1 条交给面板');
    expect(find.textContaining('未收藏'), findsNothing,
        reason: '弹框打开期间不能先提示（会被 barrierDismissible:false 的对话框遮住）');

    await cancelDialog(tester);
    expect(manager.getAllComics('A'), isEmpty);
    expect(find.text('已选 2 项'), findsOneWidget, reason: '取消不改选择态');
    expect(find.textContaining('已取消收藏'), findsOneWidget);
    expect(find.textContaining('未收藏 1 条'), findsOneWidget);
    expect(find.textContaining('作品缺少可用的收藏标识'), findsOneWidget);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('全部不支持（声明式源）：提示原因、可切换草稿、不写库、保留选择态',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(sourceKey: 'custom_decl', items: [_js('1')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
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

  testWidgets('全部已存在：提示已在目标收藏夹中并退出选择态', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.addComic(
        'A',
        FavoriteItem(
          target: '1',
          name: '批量作品1',
          coverPath: '',
          author: '作者1',
          type: FavoriteType.jm,
          tags: const ['tag-a'],
        ),
      );
    });
    final fixture = _BatchFixture(items: [_jm('1')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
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

  testWidgets('部分失败：保留选择态；修复后重试成功并退出', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('A');
      await manager.createFolder('B');
    });
    final db = sqlite3.open('${root.path}/local_favorite.db');
    addTearDown(db.dispose);
    db.execute(
        'CREATE TRIGGER reject BEFORE INSERT ON "B" WHEN NEW.target = \'2\' BEGIN SELECT RAISE(ABORT, \'fixture failure\'); END;');
    final fixture = _BatchFixture(items: [_jm('1'), _jm('2')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pumpAndSettle();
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

  testWidgets('快照独立于 _items：加载第 2 页后仍能把已选条目收藏到本地',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(
      items: [for (var i = 1; i <= 30; i++) _jm('$i')],
      secondPageItems: [_jm('31')],
    );
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    // 滚动触底 → `_load()` 加载第 2 页 → `_items` 追加 31 并重建列表。
    for (var i = 0; i < 30 && !fixture.loadPages.contains(2); i++) {
      await tester.drag(find.byType(GridView), const Offset(0, -600));
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pumpAndSettle();
    expect(fixture.loadPages, contains(2), reason: '必须真的触底加载第 2 页');
    expect(find.text('已选 1 项'), findsOneWidget,
        reason: '加载第 2 页后已选仍保留');

    await openCollectDialog(tester);
    expect(find.text('把选中的 1 本添加到选中的收藏夹'), findsOneWidget,
        reason: '快照取自选中时的条目，不因 _items 追加/列表重建而丢失');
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

  testWidgets('单条转存 JS：写 js: 包装 + 哈希；再次确认报已存在', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(
      sourceKey: 'custom_js_demo',
      items: [_js('abc')],
    );
    await pumpPage(tester, fixture);

    Future<void> openSingleCopyDialog() async {
      await tester.tap(find.byType(DownloadedComicTile).at(0),
          buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('转存本地'));
      await tester.pumpAndSettle();
      await until(
        tester,
        () => find.byType(AlertDialog).evaluate().isNotEmpty,
        reason: '转存本地必须打开既有下拉单选夹对话框',
      );
    }

    await openSingleCopyDialog();
    await tester.tap(find.text('确认'));
    await until(
      tester,
      () =>
          find.byType(AlertDialog).evaluate().isEmpty &&
          manager.getAllComics('A').isNotEmpty,
      reason: '确认后写库完成并关闭对话框',
    );
    final saved = manager.getAllComics('A').single;
    expect(saved.target, 'js:custom_js_demo:abc');
    expect(saved.type.key, 'custom_js_demo'.hashCode);
    expect(saved.name, 'JS 作品 abc');
    expect(saved.author, '上传者abc');
    expect(find.text('已转存本地'), findsOneWidget);
    await drainFeedback(tester);

    // 再次转存同一作品 → alreadyPresent 提示。
    await openSingleCopyDialog();
    await tester.tap(find.text('确认'));
    await tester.pump();
    await until(
      tester,
      () => find.text('已在本地收藏夹中').evaluate().isNotEmpty,
      reason: '再次转存已存在作品应提示已在本地收藏夹中',
    );
    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('单条转存 pixiv：type 9 + target 作品 id（不是 picacg 0）',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(sourceKey: 'pixiv', items: [_pixiv('1')]);
    await pumpPage(tester, fixture);

    await tester.tap(find.byType(OnlineWaterfallCard).first,
        buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('转存本地'));
    await tester.pumpAndSettle();
    await until(
      tester,
      () => find.byType(AlertDialog).evaluate().isNotEmpty,
      reason: '转存本地必须打开既有下拉单选夹对话框',
    );
    await tester.tap(find.text('确认'));
    await until(
      tester,
      () =>
          find.byType(AlertDialog).evaluate().isEmpty &&
          manager.getAllComics('A').isNotEmpty,
      reason: '确认后写库完成并关闭对话框',
    );

    final saved = manager.getAllComics('A').single;
    expect(saved.type.key, 9, reason: 'pixiv → FavoriteType.pixiv(9)');
    expect(saved.target, '1');
    expect(saved.name, '瀑布作品1');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('单条转存不支持源（声明式）：提示原因、不弹框、不写库',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(sourceKey: 'custom_decl', items: [_js('1')]);
    await pumpPage(tester, fixture);

    await tester.tap(find.byType(DownloadedComicTile).at(0),
        buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('转存本地'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(AlertDialog), findsNothing,
        reason: '不支持来源不应进入对话框');
    expect(find.textContaining('该来源暂不支持收藏到本地'), findsOneWidget);
    expect(manager.getAllComics('A'), isEmpty,
        reason: '声明式源不再错写成 picacg 落库');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Pixiv 瀑布流分支底栏：多选收藏到本地写库并退出', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(
      sourceKey: 'pixiv',
      items: [_pixiv('1'), _pixiv('2')],
    );
    await pumpPage(tester, fixture);
    expect(find.byType(OnlineWaterfallCard), findsNWidgets(2));

    await tester.longPress(find.byType(OnlineWaterfallCard).first);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.byTooltip('收藏到本地'), findsOneWidget,
        reason: 'Pixiv 瀑布流分支底栏同样要出现收藏入口');

    await tester.tap(find.byType(OnlineWaterfallCard).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await openCollectDialog(tester);
    await checkFolder(tester, 'A');
    await submitDialog(tester);

    final saved = manager.getAllComics('A');
    expect(saved.length, 2);
    expect(saved.map((item) => item.type.key).toSet(), {9});
    expect(saved.map((item) => item.target).toSet(), {'1', '2'});
    expect(find.text('已选 2 项'), findsNothing);

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('底栏顺序：收藏到本地在导出清单左边（2026-12-19 真机反馈）',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(items: [_jm('1')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    final collectRect = tester.getRect(find.byTooltip('收藏到本地'));
    final exportRect = tester.getRect(find.byTooltip('导出清单'));
    final cancelRect = tester.getRect(find.widgetWithText(TextButton, '取消'));
    final downloadRect =
        tester.getRect(find.widgetWithText(FilledButton, '下载'));

    expect(collectRect.right, lessThanOrEqualTo(exportRect.left),
        reason: '收藏到本地必须在导出清单左边（用户 2026-12-19 反馈指定的位置）');
    expect(exportRect.right, lessThanOrEqualTo(cancelRect.left));
    expect(cancelRect.right, lessThanOrEqualTo(downloadRect.left));
    expect(
      (collectRect.center.dy - exportRect.center.dy).abs(),
      lessThanOrEqualTo(8),
      reason: '收藏与导出必须在同一行',
    );

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('复用面板样式 + 新建收藏夹：空名校验、取消不建夹、新建并选中写库',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    final fixture = _BatchFixture(items: [_jm('1'), _jm('2')]);
    await pumpPage(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await openCollectDialog(tester);
    // 样式：底部面板 + 标题 + 说明 + 分组栏 + Checkbox 行 + 底栏主按钮；无旧对话框。
    expect(find.text('把选中的 2 本添加到选中的收藏夹'), findsOneWidget);
    expect(find.byType(Checkbox), findsWidgets);
    expect(find.text('添加到 0 个收藏夹'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
              find.widgetWithText(FilledButton, '添加到 0 个收藏夹'))
          .onPressed,
      isNull,
      reason: '未选目标夹时底栏主按钮禁用',
    );
    expect(find.text('添加到所选收藏夹'), findsNothing,
        reason: '旧对话框的按钮文案不再出现');
    expect(find.text('新收藏夹名称'), findsOneWidget);
    expect(find.text('新建并选中'), findsOneWidget);

    // 空名：就地报错、不建夹、不加目标。
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('请输入收藏夹名称'), findsOneWidget);
    expect(find.text('添加到 0 个收藏夹'), findsOneWidget);
    expect(manager.folderNames, isNot(contains('新夹')));

    // 新建并选中：新夹出现在列表（待新建）且自动勾选；提交前不落库。
    await tester.enterText(find.byType(TextField), '新夹');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('copy-target-新夹')), findsOneWidget);
    expect(find.text('待新建'), findsOneWidget);
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    expect(manager.folderNames, isNot(contains('新夹')),
        reason: '新建只暂存，提交前不建夹');
    expect(find.text('请输入收藏夹名称'), findsNothing);

    // 取消：点遮罩取消不建夹、不改选择态。
    await cancelDialog(tester);
    expect(manager.folderNames, isNot(contains('新夹')),
        reason: '取消面板不建空夹');
    expect(find.text('已选 2 项'), findsOneWidget);

    // 重新打开：上次的待新建草稿不残留；已有同名夹输入直接选中、不重复建。
    await openCollectDialog(tester);
    expect(find.text('待新建'), findsNothing);
    expect(find.text('新夹'), findsNothing);
    await tester.enterText(find.byType(TextField), 'A');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('待新建'), findsNothing, reason: '已有同名夹不新建');
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue,
        reason: '重名输入直接选中已有夹');

    // 再新建并选中「新夹」，提交 → 真正建夹并写入 2 本到 2 个夹。
    await tester.enterText(find.byType(TextField), '新夹');
    await tester.tap(find.text('新建并选中'));
    await tester.pumpAndSettle();
    expect(find.text('添加到 2 个收藏夹'), findsOneWidget);
    await submitDialog(tester, folders: 2);

    expect(manager.getAllComics('A').length, 2);
    final created = manager.getAllComics('新夹');
    expect(created.length, 2, reason: '提交时才 createFolder 并写入 2 本');
    expect(created.map((item) => item.target).toSet(), {'1', '2'});
    expect(manager.folderNames, contains('新夹'));
    expect(find.text('已添加 4 本到 2 个收藏夹'), findsOneWidget);
    expect(find.text('已选 2 项'), findsNothing, reason: '全部成功退出多选态');

    await drainFeedback(tester);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
