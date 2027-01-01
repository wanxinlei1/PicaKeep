/// 120 §13.14.9：收藏到本地面板与在飞下载准备的竞态回归。
///
/// 修复前：多选后 prepare 尚未完成时点「收藏到本地」→ 模态面板令
/// `ModalRoute.isCurrent` 变 false → 详情晚到被 `_isBatchRequestCurrent` 判过期 →
/// `discardIfStale()` 移除已选（多选退出）。修复：面板 / 单条转存对话框期间以
/// `_localFavoriteOverlayOpen` 豁免该路由判据，其余判据不变（真正离页仍取消）。
///
/// 覆盖：
/// - 网络收藏多选：prepare 挂起 → 开面板 → detail 返回 → 关面板后已选仍在、可再弹；
/// - 对照：prepare 先完成 → 开/关面板 → 已选保留；
/// - 单条转存对话框期间迟到 prepare 不清选择（同一豁免）；
/// - 旧语义：页面被其它路由遮挡（不是本页收藏面板）时，迟到 prepare 仍过期并清选择；
/// - 在线搜索多选同构。
library;

import 'dart:async';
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
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/foundation/pixiv_bookmark_state.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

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
      throw const SocketException('Offline fixture');
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network call: ${invocation.memberName}');
}

/// 在线搜索条目（只用来跑真实列表/多选/构造路径）。
class _SearchComic extends BaseComic {
  const _SearchComic(this.id);

  @override
  final String id;
  @override
  String get title => '作品 $id';
  @override
  String get cover => '';
  @override
  String get description => '';
  @override
  String get subTitle => '';
  @override
  List<String> get tags => const <String>[];
  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'kind': 'fake', 'id': id};
}

JmComicBrief _jm(String id) => JmComicBrief(
      id: id,
      title: '批量作品$id',
      author: '作者$id',
      coverUrl: 'https://offline.invalid/$id.png',
      tags: const ['tag-a'],
    );

/// 两个页面的行内 fixture 共用同一套「挂起 prepare → 放行」能力：
/// 每个 pending 的 comic.id 各自一个 [Completer]，由测试在开面板后放行。
class _PendingEntrySupport {
  final calls = <String>[];
  final keys = <String, String>{};
  final contexts = <String, BuildContext>{};
  final gates = <String, Completer<BatchDownloadEntry?>>{};
  final pendingIds = <String>{};

  Future<BatchDownloadEntry?> gateIfPending(
    BaseComic comic,
    String key,
    String title,
  ) {
    calls.add(comic.id);
    keys[comic.id] = key;
    if (pendingIds.contains(comic.id)) {
      final gate =
          gates.putIfAbsent(comic.id, () => Completer<BatchDownloadEntry?>());
      return gate.future;
    }
    return Future<BatchDownloadEntry?>.value(entryFor(comic.id, key, title));
  }

  BatchDownloadEntry entryFor(String id, String key, String title) =>
      BatchDownloadEntry(
        key: key,
        title: title,
        enqueue: () async => const Res<bool>(true),
      );
}

class _FavFixture {
  _FavFixture({required this.items}) {
    source = ComicSource.named(
      key: 'jm',
      name: '收藏测试源',
      data: const <String, dynamic>{'token': 'offline-account', 'userId': '99'},
      favoriteData: FavoriteData(
        key: 'jm',
        title: '平台收藏',
        loadComic: (page, [folder]) async =>
            Res<List<BaseComic>>(List<BaseComic>.of(items), subData: 1),
      ),
    );
  }

  final List<BaseComic> items;
  late final ComicSource source;
  final pending = _PendingEntrySupport();

  Future<BatchDownloadEntry?> buildEntry(
    BuildContext context,
    ComicSource source,
    BaseComic comic,
    String? folderId,
    String key,
  ) {
    pending.contexts[comic.id] = context;
    return pending.gateIfPending(comic, key, comic.title);
  }
}

class _SearchFixture {
  _SearchFixture({required this.items}) {
    source = ComicSource.named(
      key: 'jm',
      name: 'Jm 搜索源',
      data: const <String, dynamic>{'token': 'fixture'},
      searchPageData: SearchPageData(
        defaultOption: '',
        loadPage: (keyword, page, option) async =>
            Res<List<BaseComic>>(List<BaseComic>.of(items), subData: 1),
      ),
      comicPageBuilder: (comic) => Scaffold(body: Text('detail-${comic.id}')),
    );
  }

  final List<BaseComic> items;
  late final ComicSource source;
  final pending = _PendingEntrySupport();

  Future<BatchDownloadEntry?> buildEntry(
    BuildContext context,
    ComicSource source,
    BaseComic comic,
    String key,
  ) {
    pending.contexts[comic.id] = context;
    return pending.gateIfPending(comic, key, comic.title);
  }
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

  setUp(clearOnlineDetailInfoCache);

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
    temp = await Directory.systemTemp.createTemp('pk-prepare-modal-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
    savedMode = managedDataSourceMode;
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  tearDownAll(() async {
    HistoryManager().dispose();
    await LocalFavoritesManager().dispose();
    await synchronizeNetworkFavoriteCoverOwners(dataRoot: App.dataPath);
    final ledger = File('${App.dataPath}/cover_lifecycle/ledger.db');
    if (await ledger.exists()) await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = originalPaths;
    try {
      if (await temp.exists()) await temp.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响测试断言。
    }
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

  Future<void> pumpFavPage(WidgetTester tester, _FavFixture fixture) async {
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
          batchEntryBuilder: fixture.buildEntry,
          onlineDetailTagsFetcher: (_, __) async => null,
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> pumpSearchPage(WidgetTester tester, _SearchFixture fixture) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await tester.pumpWidget(MaterialApp(
      home: OnlineSearchResultPage(
        source: fixture.source,
        keyword: 'kw',
        option: '',
        batchDownloadEntryBuilder: fixture.buildEntry,
        onlineDetailTagsFetcher: (_, __) async => null,
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 选中前两项。prepare 挂起时底栏等待动画是循环的，全程只用固定 pump
  /// （不用 `pumpAndSettle`，否则超时）。
  Future<void> selectTwoFav(WidgetTester tester) async {
    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  Future<void> selectTwoSearch(WidgetTester tester) async {
    await tester.longPress(find.text('作品 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('作品 2'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  /// 放行所有挂起的 prepare gate（模拟 detail 返回成功），再固定 pump 数帧。
  Future<void> releaseGates(WidgetTester tester, _PendingEntrySupport pending) async {
    for (final id in pending.pendingIds) {
      final gate = pending.gates[id];
      expect(gate, isNotNull, reason: 'comic $id 的 prepare 应已启动并挂起');
      if (!gate!.isCompleted) {
        gate.complete(
            pending.entryFor(id, pending.keys[id]!, '批量作品$id'));
      }
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// 点遮罩空白关闭收藏面板（面板没有取消按钮）。
  Future<void> closeSheet(WidgetTester tester) async {
    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(BottomSheet), findsNothing);
  }

  // ───────────────────────────────────────────────────────────────────────────
  group('网络收藏多选：prepare 与收藏面板竞态', () {
    testWidgets(
        'prepare 挂起时点「收藏到本地」：面板立即出现；detail 晚到不清已选、可再次弹面板',
        (tester) async {
      final fixture = _FavFixture(items: [_jm('1'), _jm('2')]);
      fixture.pending.pendingIds.addAll(['1', '2']);
      await pumpFavPage(tester, fixture);
      await selectTwoFav(tester);
      expect(find.text('已选 2 项'), findsOneWidget);
      expect(fixture.pending.calls.toSet(), {'1', '2'},
          reason: '两项 prepare 都已启动并挂起');

      final probe = fixture.pending.contexts['1']!;
      await tester.tap(find.byTooltip('收藏到本地'));
      await tester.pump();
      expect(find.byType(BottomSheet), findsOneWidget,
          reason: '一帧内必须弹出面板（不等待 prepare）');
      expect(find.text('收藏到本地'), findsOneWidget);
      expect(find.text('分享到广场'), findsOneWidget);
      // 竞态触发条件：模态面板期间本 route 不再 current（TickerMode 仍 enabled）。
      expect(ModalRoute.of(probe)?.isCurrent, isFalse);
      expect(TickerMode.valuesOf(probe).enabled, isTrue);

      await releaseGates(tester, fixture.pending);

      expect(find.byType(BottomSheet), findsOneWidget,
          reason: 'panel 仍开着（detail 返回不得影响面板）');
      await closeSheet(tester);
      expect(find.text('已选 2 项'), findsOneWidget,
          reason: '面板期间在飞 prepare 返回后不得丢已选（120 §13.14.9）');
      expect(find.byTooltip('收藏到本地'), findsOneWidget);

      // 行为验证：选择还在，可以再次打开面板。
      await tester.tap(find.byTooltip('收藏到本地'));
      await tester.pump();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('收藏到本地'), findsOneWidget);
      expect(find.text('分享到广场'), findsOneWidget);
      await closeSheet(tester);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('对照：prepare 先完成后开/关收藏面板，已选 2 项仍保留', (tester) async {
      final fixture = _FavFixture(items: [_jm('1'), _jm('2')]);
      await pumpFavPage(tester, fixture);
      await selectTwoFav(tester);
      await releaseGates(tester, fixture.pending);
      expect(find.text('已选 2 项'), findsOneWidget);

      await tester.tap(find.byTooltip('收藏到本地'));
      await tester.pump();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('收藏到本地'), findsOneWidget);
      expect(find.text('分享到广场'), findsOneWidget);
      await closeSheet(tester);
      expect(find.text('已选 2 项'), findsOneWidget,
          reason: '对照：prepare 已完成后开关面板不得丢选择');
      expect(find.byTooltip('收藏到本地'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '单条「转存本地」对话框期间迟到的 prepare 不清已选（同一豁免；右键菜单本身仍不豁免）',
        (tester) async {
      final fixture = _FavFixture(items: [_jm('1'), _jm('2')]);
      fixture.pending.pendingIds.addAll(['1', '2']);
      await pumpFavPage(tester, fixture);
      await selectTwoFav(tester);
      expect(find.text('已选 2 项'), findsOneWidget);

      // 右键卡片 → 菜单（showModalBottomSheet，不豁免）→ 点「转存本地」→ 对话框。
      await tester.tap(find.byType(DownloadedComicTile).at(0),
          buttons: kSecondaryMouseButton);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('转存本地'), findsOneWidget);
      await tester.tap(find.text('转存本地'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('转存本地'), findsWidgets);

      // 对话框打开期间放行 prepare：应豁免（_localFavoriteOverlayOpen=true）。
      await releaseGates(tester, fixture.pending);
      expect(find.byType(AlertDialog), findsOneWidget);

      await tester.tap(find.descendant(
          of: find.byType(AlertDialog), matching: find.text('取消')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('已选 2 项'), findsOneWidget,
          reason: '单条转存对话框期间迟到的 prepare 不得丢已选（120 §13.14.9）');
      expect(find.byTooltip('收藏到本地'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '旧语义：页面被其它路由遮挡（非本页收藏面板）时，迟到 prepare 仍判过期并清选择',
        (tester) async {
      final fixture = _FavFixture(items: [_jm('1'), _jm('2')]);
      fixture.pending.pendingIds.addAll(['1', '2']);
      await pumpFavPage(tester, fixture);
      await selectTwoFav(tester);
      expect(find.text('已选 2 项'), findsOneWidget);

      // 覆盖一个新 route（不是本页收藏面板）：页面仍 mounted，但 route 不再 current。
      final nav = Navigator.of(tester.element(find.byType(NetworkFavoriteWidget)));
      unawaited(nav.push<void>(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: Text('覆盖页'))),
      )));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('覆盖页'), findsOneWidget);
      final probe = fixture.pending.contexts['1']!;
      expect(ModalRoute.of(probe)?.isCurrent, isFalse);

      await releaseGates(tester, fixture.pending);
      // 在飞 prepare 已判过期并移除（session 退出多选），等待动画停止后
      // 可安全 pumpAndSettle 等覆盖路由 pop 转场结束。
      nav.pop();
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('覆盖页'), findsNothing);
      expect(find.text('已选 2 项'), findsNothing,
          reason: '被其它路由遮挡期间迟到的 prepare 仍应判过期并清选择（118 旧语义）');
      expect(find.byTooltip('收藏到本地'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('在线搜索多选：prepare 与收藏面板竞态（同构）', () {
    testWidgets(
        'prepare 挂起时点「收藏到本地」：面板立即出现；detail 晚到不清已选、可再次弹面板',
        (tester) async {
      final fixture = _SearchFixture(items: const [_SearchComic('1'), _SearchComic('2')]);
      fixture.pending.pendingIds.addAll(['1', '2']);
      await pumpSearchPage(tester, fixture);
      await selectTwoSearch(tester);
      expect(find.text('已选 2 项'), findsOneWidget);
      expect(fixture.pending.calls.toSet(), {'1', '2'},
          reason: '两项 prepare 都已启动并挂起');

      await tester.tap(find.byTooltip('收藏到本地'));
      await tester.pump();
      expect(find.byType(BottomSheet), findsOneWidget,
          reason: '一帧内必须弹出面板（不等待 prepare）');
      expect(find.text('收藏到本地'), findsOneWidget);
      expect(find.text('分享到广场'), findsOneWidget);

      await releaseGates(tester, fixture.pending);
      expect(find.byType(BottomSheet), findsOneWidget);
      await closeSheet(tester);
      expect(find.text('已选 2 项'), findsOneWidget,
          reason: '面板期间在飞 prepare 返回后不得丢已选（120 §13.14.9，在线搜索同构）');
      expect(find.byTooltip('收藏到本地'), findsOneWidget);

      // 行为验证：选择还在，可以再次打开面板。
      await tester.tap(find.byTooltip('收藏到本地'));
      await tester.pump();
      expect(find.byType(BottomSheet), findsOneWidget);
      await closeSheet(tester);

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });
}
