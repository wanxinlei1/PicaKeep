/// 120 §13 P0-4：三个「收藏到本地」调用点的**新时序**（免等待 + 写后后台补全）
/// 端到端测试（重写原 18 条 enrich 阻塞/进度用例）。
///
/// 覆盖面（§13.8.3 T1）：
/// - 在线搜索多选：点「收藏到本地」**一帧内**立即弹面板（fetcher 挂起亦然）且全程
///   无「正在获取作品信息」；提交先写列表 tags，放行后后台补全改库为详情全量；
///   失败/取消；写库成功后页面卸载仍完成补全。
/// - 网络收藏多选：立即弹面板；多夹（两个夹都补、同 target 只 fetch 一次）；
///   `alreadyPresent` 也补；失败保持列表 tags 不提示；预置下载准备缓存 → 0 网络。
/// - 网络收藏单条「转存本地」：立即弹对话框；确认后写库/提示不变、后台补全；
///   `alreadyPresent` 提示保持且旧条目也补；`addComic` 失败不补；写库前卸载不写；
///   确认写库成功后卸载仍补；取消不补；详情失败不提示。
/// - 守卫清理回归：`isSubmitting` 入口检查保留；收藏面板不再占用/阻塞下载；
///   全程无进度/等待提示、结果提示仍出现。
///
/// 详情取数一律 fake（页面 `onlineDetailTagsFetcher`；缓存命中用例预置 `put` 且
/// 不注入 fetcher，靠统一缓存 0 网络）——不真联网、不初始化真实内置源网络。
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
import 'package:picakeep/components/batch_download_controls.dart';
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

class _SearchFixture {
  _SearchFixture({
    required this.key,
    required this.name,
    required this.items,
  });

  final String key;
  final String name;
  final List<BaseComic> items;

  /// 底栏「下载」真正进入 `enqueueAll` 并调用入队回调的次数。
  int enqueueCalls = 0;

  /// 非 null 时「下载」入队挂起在此 gate 上（用于制造 `isSubmitting=true`）。
  Completer<Res<bool>>? enqueueGate;

  late final ComicSource source = ComicSource.named(
    key: key,
    name: name,
    data: const <String, dynamic>{'token': 'fixture'},
    searchPageData: SearchPageData(
      defaultOption: '',
      loadPage: (keyword, page, option) async =>
          Res<List<BaseComic>>(List<BaseComic>.of(items), subData: 1),
    ),
    comicPageBuilder: (comic) => Scaffold(body: Text('detail-${comic.id}')),
  );

  BatchDownloadEntry entryFor(BaseComic comic, String key) => BatchDownloadEntry(
        key: key,
        title: comic.title,
        enqueue: () async {
          enqueueCalls++;
          final gate = enqueueGate;
          if (gate != null) return gate.future;
          return const Res<bool>(true);
        },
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

  /// 底栏「下载」真正进入 `enqueueAll` 并调用入队回调的次数。
  int enqueueCalls = 0;

  /// 非 null 时「下载」入队挂起在此 gate 上（用于制造 `isSubmitting=true`）。
  Completer<Res<bool>>? enqueueGate;

  Future<BatchDownloadEntry?> buildEntry(
    BuildContext context,
    ComicSource source,
    BaseComic comic,
    String? folderId,
    String key,
  ) async =>
      BatchDownloadEntry(
        key: key,
        title: comic.title,
        enqueue: () async {
          enqueueCalls++;
          final gate = enqueueGate;
          if (gate != null) return gate.future;
          return const Res<bool>(true);
        },
      );
}

JmComicBrief _jm(String id) => JmComicBrief(
      id: id,
      title: '批量作品$id',
      author: '作者$id',
      coverUrl: 'https://offline.invalid/$id.png',
      tags: const ['tag-a'],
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

  // 120 §13：统一详情缓存是进程内全局状态（预置缓存 / 后台补全命中）→ 每个用例前清空。
  setUp(clearOnlineDetailInfoCache);

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
    temp = await Directory.systemTemp.createTemp('pk-online-fav-tags-');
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

  Future<void> pumpSearchPage(
    WidgetTester tester,
    _SearchFixture fixture,
    OnlineDetailTagsFetcher? fetcher,
  ) async {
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
        batchDownloadEntryBuilder: (context, source, comic, key) async =>
            fixture.entryFor(comic, key),
        onlineDetailTagsFetcher: fetcher,
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> pumpFavPage(
    WidgetTester tester,
    _FavFixture fixture,
    OnlineDetailTagsFetcher? fetcher,
  ) async {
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
          onlineDetailTagsFetcher: fetcher,
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  /// 点「收藏到本地」→ **只 pump 一帧** → 面板必须已出现，且全程无等待提示。
  Future<void> tapCollectExpectImmediateSheet(WidgetTester tester) async {
    await tester.tap(find.byTooltip('收藏到本地'));
    await tester.pump();
    expect(find.byType(BottomSheet), findsOneWidget,
        reason: '点「收藏到本地」一帧内必须弹出面板（不得等详情取数）');
    expect(find.text('收藏到本地'), findsOneWidget);
    expect(find.text('分享到广场'), findsOneWidget);
    expect(find.textContaining('正在获取作品信息'), findsNothing,
        reason: '全程不得出现任何等待/进度提示');
    expect(find.byIcon(Icons.more_horiz), findsNothing,
        reason: '不得残留等待态（waiting）的 OperationFeedback 进度胶囊');
    // 断言「一帧内已出现」之后再等面板入场动画结束，供后续点击目录。
    await tester.pumpAndSettle();
  }

  Future<void> checkFolder(WidgetTester tester, String name) async {
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey<String>('copy-target-$name')));
    await tester.pumpAndSettle();
  }

  Future<void> submitSheet(WidgetTester tester, {int folders = 1}) async {
    await tester.tap(find.text('添加到 $folders 个收藏夹'));
    await until(
      tester,
      () => find.byType(BottomSheet).evaluate().isEmpty,
      reason: '提交必须真正落盘并关闭面板',
    );
    await tester.pumpAndSettle();
  }

  Future<void> cancelSheet(WidgetTester tester) async {
    // 面板没有「取消」按钮：点遮罩关闭。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
  }

  /// 右键卡片 → 点「转存本地」→ **只 pump 一帧** → 对话框必须已出现。
  Future<void> openSingleCopyDialogImmediate(WidgetTester tester) async {
    await tester.tap(find.byType(DownloadedComicTile).at(0),
        buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('转存本地'));
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget,
        reason: '点「转存本地」一帧内必须弹出选夹对话框（不得等详情取数）');
    expect(find.textContaining('正在获取作品信息'), findsNothing,
        reason: '全程不得出现任何等待/进度提示');
    await tester.pumpAndSettle();
  }

  Future<void> drainFeedback(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }

  bool tagsAre(String folder, String target, List<String> expected) {
    for (final item in manager.getAllComics(folder)) {
      if (item.target == target) {
        return item.tags.join('\u0001') == expected.join('\u0001');
      }
    }
    return false;
  }

  // ───────────────────────────────────────────────────────────────────────────
  group('在线搜索多选：免等待新时序', () {
    testWidgets('点「收藏到本地」一帧内弹面板（fetcher 挂起亦然）；无等待提示、未取数',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [_Comic('1', subTitle: '作者1', tags: ['列表1'])],
      );
      final gate = Completer<List<String>?>();
      var calls = 0;
      await pumpSearchPage(tester, fixture, (_, __) {
        calls++;
        return gate.future;
      });

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选 1 项'), findsOneWidget);

      await tapCollectExpectImmediateSheet(tester);
      expect(calls, 0, reason: '弹面板不依赖详情取数（fetcher 尚未被调用）');

      // fetcher 一直挂起、面板仍开着 → 直接卸载：不写库、不补全、不抛。
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(manager.getAllComics('A'), isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('提交先写列表 tags → 放行后后台补全为详情全量；name/author 不变、退出选择态',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [
          _Comic('1', subTitle: '作者1', tags: ['列表1']),
          _Comic('2', subTitle: '作者2', tags: ['列表2']),
        ],
      );
      final gate1 = Completer<List<String>?>();
      final gate2 = Completer<List<String>?>();
      final calls = <String>[];
      await pumpSearchPage(tester, fixture, (_, target) {
        calls.add(target);
        return target == '1' ? gate1.future : gate2.future;
      });

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('作品 2'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选 2 项'), findsOneWidget);

      await tapCollectExpectImmediateSheet(tester);
      expect(calls, isEmpty);
      await checkFolder(tester, 'A');
      await submitSheet(tester);

      // 写库完成、面板关闭：先落的是**列表 tags**；后台补全已启动但被 gate 挂住。
      expect(find.text('已添加 2 本到「A」'), findsOneWidget,
          reason: '结果提示仍出现');
      expect(tagsAre('A', '1', ['列表1']), isTrue);
      expect(tagsAre('A', '2', ['列表2']), isTrue);
      expect(calls, ['1'], reason: '后台补全串行：第一条详情未回前不请求第二条');
      expect(find.textContaining('正在获取作品信息'), findsNothing);

      gate1.complete(['详情A', '详情B']);
      await until(tester, () => calls.length == 2,
          reason: '第一条详情完成后继续下一条');
      // 批量回写只在全部 target 取完后发生一次（§13.6.6）：第二条未回前库仍是列表 tags。
      expect(tagsAre('A', '1', ['列表1']), isTrue,
          reason: '一次批量回写在全部 target 取完后才执行');
      expect(tagsAre('A', '2', ['列表2']), isTrue);

      gate2.complete(['全彩']);
      await until(
        tester,
        () => tagsAre('A', '1', ['详情A', '详情B']) && tagsAre('A', '2', ['全彩']),
        reason: '后台补全应把两条都改为详情全量',
      );
      final saved = manager.getAllComics('A');
      final one = saved.firstWhere((item) => item.target == '1');
      final two = saved.firstWhere((item) => item.target == '2');
      expect(one.author, '作者1', reason: '后台补全只写 tags，author 沿用列表快照');
      expect(one.name, '作品 1');
      expect(two.name, '作品 2');
      expect(find.text('已选 2 项'), findsNothing, reason: '全部成功退出选择态');

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('详情失败（null）：仍写列表 tags；后台不写、不弹失败提示、无等待残留',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [_Comic('1', subTitle: '作者1', tags: ['列表1'])],
      );
      await pumpSearchPage(tester, fixture, (_, __) async => null);

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tapCollectExpectImmediateSheet(tester);
      await checkFolder(tester, 'A');
      await submitSheet(tester);

      expect(find.text('已添加 1 本到「A」'), findsOneWidget);
      expect(tagsAre('A', '1', ['列表1']), isTrue);
      // 让后台补全跑完：失败静默，库保持列表 tags，无任何失败/等待提示。
      await tester.pump(const Duration(milliseconds: 300));
      await until(tester, () => manager.getAllComics('A').length == 1);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tagsAre('A', '1', ['列表1']), isTrue);
      expect(find.textContaining('正在获取作品信息'), findsNothing);
      expect(find.textContaining('失败'), findsNothing,
          reason: '后台补全失败静默（不弹失败提示）');
      expect(find.text('已选 1 项'), findsNothing);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('取消面板（点遮罩）：不写库、不补全（fetcher 0 调用）、选择态保留',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [_Comic('1', subTitle: '作者1', tags: ['列表1'])],
      );
      var calls = 0;
      final gate = Completer<List<String>?>();
      await pumpSearchPage(tester, fixture, (_, __) {
        calls++;
        return gate.future;
      });

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tapCollectExpectImmediateSheet(tester);
      await cancelSheet(tester);
      await tester.pump(const Duration(milliseconds: 200));

      expect(calls, 0, reason: '取消（未写库）不得启动后台补全');
      expect(manager.getAllComics('A'), isEmpty);
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(find.textContaining('正在获取作品信息'), findsNothing);
      expect(find.textContaining('已取消收藏'), findsNothing,
          reason: '无跳过条目时取消保持静默');

      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('提交写库后页面立即卸载：后台补全仍把库 tags 改为详情全量',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [_Comic('1', subTitle: '作者1', tags: ['列表1'])],
      );
      final gate = Completer<List<String>?>();
      var calls = 0;
      await pumpSearchPage(tester, fixture, (_, __) {
        calls++;
        return gate.future;
      });

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tapCollectExpectImmediateSheet(tester);
      await checkFolder(tester, 'A');
      await submitSheet(tester);
      expect(tagsAre('A', '1', ['列表1']), isTrue);
      await until(tester, () => calls == 1, reason: '后台补全应已启动并挂起等待详情');

      // 页面卸载（补全已在 `if (!mounted) return;` 之前启动）。
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(find.byType(OnlineSearchResultPage), findsNothing);

      gate.complete(['卸载后详情']);
      await until(tester, () => tagsAre('A', '1', ['卸载后详情']),
          reason: '页面卸载后后台补全仍应完成');
      expect(tester.takeException(), isNull);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('网络收藏多选：免等待新时序', () {
    testWidgets('点「收藏到本地」一帧内弹面板（fetcher 挂起亦然）；无等待提示、未取数',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      final gate = Completer<List<String>?>();
      var calls = 0;
      await pumpFavPage(tester, fixture, (_, __) {
        calls++;
        return gate.future;
      });

      await tester.longPress(find.byType(DownloadedComicTile).at(0));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);

      await tapCollectExpectImmediateSheet(tester);
      expect(calls, 0, reason: '弹面板不依赖详情取数');

      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(manager.getAllComics('A'), isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('多夹：两个夹都补成详情全量；2 个作品只 fetch 2 次（不是 4 次）',
        (tester) async {
      await tester.runAsync(() async {
        await manager.createFolder('A');
        await manager.createFolder('B');
      });
      final fixture = _FavFixture(items: [_jm('1'), _jm('2')]);
      final calls = <String>[];
      await pumpFavPage(tester, fixture, (_, target) async {
        calls.add(target);
        return ['详情-$target'];
      });

      await tester.longPress(find.byType(DownloadedComicTile).at(0));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DownloadedComicTile).at(1));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);

      await tapCollectExpectImmediateSheet(tester);
      await checkFolder(tester, 'A');
      await checkFolder(tester, 'B');
      await submitSheet(tester, folders: 2);

      await until(
        tester,
        () =>
            tagsAre('A', '1', ['详情-1']) &&
            tagsAre('A', '2', ['详情-2']) &&
            tagsAre('B', '1', ['详情-1']) &&
            tagsAre('B', '2', ['详情-2']),
        reason: '多夹：每个夹的库条目 tags 都应改为详情全量',
      );
      expect(calls.length, 2, reason: '同 target 只取一次详情（2 个作品 → 2 次）');
      expect(calls.toSet(), {'1', '2'});
      expect(find.text('已添加 4 本到 2 个收藏夹'), findsOneWidget,
          reason: '多夹反馈按关系数计（2 本 × 2 夹 = 4）');
      expect(find.text('已选 2 项'), findsNothing);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('已存在旧条目（alreadyPresent）：提示保持；后台仍把旧条目补成详情全量',
        (tester) async {
      await tester.runAsync(() async {
        await manager.createFolder('A');
        await manager.addComic(
          'A',
          FavoriteItem(
            target: '1',
            name: '旧名',
            author: '旧作者',
            coverPath: '',
            type: FavoriteType.jm,
            tags: const ['旧标签'],
          ),
        );
      });
      final fixture = _FavFixture(items: [_jm('1')]);
      await pumpFavPage(tester, fixture, (_, __) async => ['详情全量']);

      await tester.longPress(find.byType(DownloadedComicTile).at(0));
      await tester.pumpAndSettle();
      await tapCollectExpectImmediateSheet(tester);
      await checkFolder(tester, 'A');
      await submitSheet(tester);

      expect(find.text('「A」中已有这 1 本'), findsOneWidget,
          reason: 'alreadyPresent 的既有提示保持不变');
      await until(tester, () => tagsAre('A', '1', ['详情全量']),
          reason: 'alreadyPresent 的旧条目也要补全 tags（D3）');
      final saved = manager.getAllComics('A').single;
      expect(saved.name, '旧名', reason: '后台补全只写 tags，不动其它字段');
      expect(saved.author, '旧作者');
      expect(saved.tags, ['详情全量']);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('详情失败（null）：库保持列表 tags，不提示；无等待文本残留',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      await pumpFavPage(tester, fixture, (_, __) async => null);

      await tester.longPress(find.byType(DownloadedComicTile).at(0));
      await tester.pumpAndSettle();
      await tapCollectExpectImmediateSheet(tester);
      await checkFolder(tester, 'A');
      await submitSheet(tester);

      expect(find.text('已添加 1 本到「A」'), findsOneWidget);
      expect(tagsAre('A', '1', ['tag-a']), isTrue, reason: '详情失败 → 保留列表 tags');
      await tester.pump(const Duration(milliseconds: 300));
      expect(tagsAre('A', '1', ['tag-a']), isTrue);
      expect(find.textContaining('正在获取作品信息'), findsNothing);
      expect(find.textContaining('失败'), findsNothing);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('下载准备写缓存 → 收藏后台补全命中缓存（0 额外请求、0 真网络）',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      // 模拟「勾选准备下载」已把详情写入统一缓存（下载准备写缓存见 T5）。
      final cached = OnlineDetailInfo(
        sourceKey: 'jm',
        target: '1',
        title: '缓存标题',
        author: '缓存作者',
        coverPath: 'https://offline.invalid/cache.png',
        tags: const ['缓存详情'],
        fetchedAt: DateTime(2026, 12, 20),
      );
      expect(putOnlineDetailInfo(cached), isTrue);
      expect(onlineDetailInfoCacheSize, 1);

      final fixture = _FavFixture(items: [_jm('1')]);
      // 不注入 fetcher：只能命中预置缓存（未命中会真联网/超时，本用例即失败）。
      await pumpFavPage(tester, fixture, null);

      await tester.longPress(find.byType(DownloadedComicTile).at(0));
      await tester.pumpAndSettle();
      await tapCollectExpectImmediateSheet(tester);
      await checkFolder(tester, 'A');
      await submitSheet(tester);

      await until(tester, () => tagsAre('A', '1', ['缓存详情']),
          reason: '后台补全应命中统一缓存（0 网络）并把 tags 写为缓存详情');
      final saved = manager.getAllComics('A').single;
      expect(saved.tags, ['缓存详情']);
      expect(saved.name, '批量作品1', reason: '后台补全只写 tags');
      expect(saved.author, '作者1');
      expect(onlineDetailInfoCacheSize, 1, reason: '命中缓存不新增条目');

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('网络收藏单条「转存本地」：免等待新时序', () {
    testWidgets('点转存一帧内弹对话框；确认先写列表 tags、提示不变；放行后后台补全详情全量',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      final gate = Completer<List<String>?>();
      var calls = 0;
      await pumpFavPage(tester, fixture, (_, __) {
        calls++;
        return gate.future;
      });

      await openSingleCopyDialogImmediate(tester);
      expect(calls, 0, reason: '弹对话框不依赖详情取数');

      await tester.tap(find.text('确认'));
      await until(
        tester,
        () =>
            find.byType(AlertDialog).evaluate().isEmpty &&
            manager.getAllComics('A').isNotEmpty,
        reason: '确认后写库完成并关闭对话框',
      );
      await tester.pumpAndSettle();
      await until(tester, () => calls == 1, reason: '后台补全应已启动并挂起等待详情');
      expect(find.text('已转存本地'), findsOneWidget, reason: '结果提示不变');
      expect(tagsAre('A', '1', ['tag-a']), isTrue, reason: '写库先落列表 tags');

      gate.complete(['单条详情A', '单条详情B']);
      await until(tester, () => tagsAre('A', '1', ['单条详情A', '单条详情B']),
          reason: '后台补全后库 tags 变详情全量（added）');
      final saved = manager.getAllComics('A').single;
      expect(saved.target, '1');
      expect(saved.type.key, 2);
      expect(saved.name, '批量作品1', reason: '后台补全只写 tags，name 保持列表快照');
      expect(saved.author, '作者1');
      expect(calls, 1);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('已存在（alreadyPresent）：「已在本地收藏夹中」提示保持；后台仍补全旧条目',
        (tester) async {
      await tester.runAsync(() async {
        await manager.createFolder('A');
        await manager.addComic(
          'A',
          FavoriteItem(
            target: '1',
            name: '旧名',
            author: '旧作者',
            coverPath: '',
            type: FavoriteType.jm,
            tags: const ['旧标签'],
          ),
        );
      });
      final fixture = _FavFixture(items: [_jm('1')]);
      await pumpFavPage(tester, fixture, (_, __) async => ['详情新']);

      await openSingleCopyDialogImmediate(tester);
      await tester.tap(find.text('确认'));
      await until(
        tester,
        () => find.byType(AlertDialog).evaluate().isEmpty,
        reason: '确认后应关闭对话框',
      );
      await tester.pumpAndSettle();
      expect(find.text('已在本地收藏夹中'), findsOneWidget,
          reason: 'alreadyPresent 提示不变');
      await until(tester, () => tagsAre('A', '1', ['详情新']),
          reason: '已存在旧条目也应被后台补全为详情 tags');
      final saved = manager.getAllComics('A').single;
      expect(saved.name, '旧名');
      expect(saved.tags, ['详情新']);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('详情失败（null）：仍写库列表 tags、不弹失败提示；后台不写、无等待文本',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      await pumpFavPage(tester, fixture, (_, __) async => null);

      await openSingleCopyDialogImmediate(tester);
      await tester.tap(find.text('确认'));
      await until(
        tester,
        () =>
            find.byType(AlertDialog).evaluate().isEmpty &&
            manager.getAllComics('A').isNotEmpty,
        reason: '详情失败也要能转存本地并写库',
      );
      await tester.pumpAndSettle();
      expect(find.text('已转存本地'), findsOneWidget);
      expect(tagsAre('A', '1', ['tag-a']), isTrue, reason: '详情失败 → 保留列表 tags');
      await tester.pump(const Duration(milliseconds: 300));
      expect(tagsAre('A', '1', ['tag-a']), isTrue);
      expect(find.textContaining('正在获取作品信息'), findsNothing);
      expect(find.textContaining('转存失败'), findsNothing);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('addComic 失败（夹被删）：提示「转存失败，请重试」、不补全（fetcher 0 次）',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      var calls = 0;
      await pumpFavPage(tester, fixture, (_, __) async {
        calls++;
        return ['不该取'];
      });

      await openSingleCopyDialogImmediate(tester);
      // 对话框已打开（夹列表是打开时快照），此刻删掉夹 → 确认时 addComic 抛错 → failed。
      await tester.runAsync(() => manager.deleteFolder('A'));
      await tester.pump();

      await tester.tap(find.text('确认'));
      await until(
        tester,
        () => find.byType(AlertDialog).evaluate().isEmpty,
        reason: 'addComic 失败后对话框仍应关闭并提示失败',
      );
      await tester.pumpAndSettle();
      expect(find.text('转存失败，请重试'), findsOneWidget);
      expect(calls, 0, reason: '写库失败（failed）不得启动后台补全');
      expect(manager.getAllComics('A'), isEmpty);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('写库前页面卸载：对话框关闭、不写库、不补全（fetcher 0 次）',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      var calls = 0;
      await pumpFavPage(tester, fixture, (_, __) async {
        calls++;
        return ['不该取'];
      });

      await openSingleCopyDialogImmediate(tester);
      // 页面卸载（如返回上一页）→ parentCtx 不 mounted，确认按钮不再可达。
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(manager.getAllComics('A'), isEmpty, reason: '未确认写库，不得写库');
      expect(calls, 0, reason: '未写库不得启动后台补全');
      expect(tester.takeException(), isNull);
    });

    testWidgets('确认写库成功后页面卸载：后台补全仍完成（D10：unawaited 在 mounted 判断之前）',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      final gate = Completer<List<String>?>();
      var calls = 0;
      await pumpFavPage(tester, fixture, (_, __) {
        calls++;
        return gate.future;
      });

      await openSingleCopyDialogImmediate(tester);
      await tester.tap(find.text('确认'));
      await until(
        tester,
        () =>
            find.byType(AlertDialog).evaluate().isEmpty &&
            manager.getAllComics('A').isNotEmpty,
        reason: '确认后写库完成并关闭对话框',
      );
      await tester.pumpAndSettle();
      await until(tester, () => calls == 1, reason: '后台补全已启动（挂起等待详情）');
      expect(tagsAre('A', '1', ['tag-a']), isTrue);

      // 写库已成功；页面立即卸载（后台补全已启动）。
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(find.byType(NetworkFavoriteWidget), findsNothing);

      gate.complete(['卸载后补全的详情']);
      await until(tester, () => tagsAre('A', '1', ['卸载后补全的详情']),
          reason: '确认写库成功后页面卸载，后台补全仍应完成（在 mounted 判断之前启动）');
      expect(tester.takeException(), isNull);
    });

    testWidgets('取消对话框：不写库、不补全（fetcher 0 调用）', (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _FavFixture(items: [_jm('1')]);
      var calls = 0;
      await pumpFavPage(tester, fixture, (_, __) async {
        calls++;
        return ['不该取'];
      });

      await openSingleCopyDialogImmediate(tester);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(manager.getAllComics('A'), isEmpty);
      expect(calls, 0);
      expect(find.textContaining('正在获取作品信息'), findsNothing);

      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('守卫清理回归：isSubmitting 入口 / 不阻塞下载 / 无等待提示', () {
    testWidgets('isSubmitting 时收藏入口直接 return 不弹面板；下载完成后可正常弹面板',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [_Comic('1', subTitle: '作者1', tags: ['列表1'])],
      );
      final enqueueGate = Completer<Res<bool>>();
      fixture.enqueueGate = enqueueGate;
      var detailCalls = 0;
      await pumpSearchPage(tester, fixture, (_, __) async {
        detailCalls++;
        return ['详情-1'];
      });

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选 1 项'), findsOneWidget);

      // 点「下载」→ 入队挂起 → session.isSubmitting == true。
      await tester.tap(find.widgetWithText(FilledButton, '下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(fixture.enqueueCalls, 1);

      // 直接触发底栏的收藏回调（此时按钮置灰；模拟「按钮禁用前一刻已入队」的竞态）：
      // 页面保留的 `if (_batchDownloadSession.isSubmitting) return;` 必须拦住。
      final bar = tester
          .widget<BatchDownloadActionBar>(find.byType(BatchDownloadActionBar));
      expect(bar.onAddToLocalFavorite, isNotNull);
      bar.onAddToLocalFavorite!.call();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(BottomSheet), findsNothing,
          reason: 'isSubmitting 时入口守卫直接 return，不弹面板');
      expect(detailCalls, 0, reason: '被入口守卫拦截，不启动任何详情取数');
      expect(find.textContaining('正在获取作品信息'), findsNothing);

      enqueueGate.complete(const Res<bool>(true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await until(tester, () => find.text('已选 1 项').evaluate().isEmpty,
          reason: '下载提交完成后退出选择态');

      // 重新选择 → 收藏入口可用（不再有任何 `_enriching` 拦截）→ 立即弹面板。
      await tester.longPress(find.text('作品 1').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tapCollectExpectImmediateSheet(tester);
      await cancelSheet(tester);

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('收藏面板不再占用下载提交：面板打开时 isSubmitting 为 false，取消后下载照常入队',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [_Comic('1', subTitle: '作者1', tags: ['列表1'])],
      );
      await pumpSearchPage(tester, fixture, (_, __) async => ['详情-1']);

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tapCollectExpectImmediateSheet(tester);

      final bar = tester
          .widget<BatchDownloadActionBar>(find.byType(BatchDownloadActionBar));
      expect(bar.session.isSubmitting, isFalse,
          reason: '收藏面板（已无 enrich 前置）不占用下载提交态');
      expect(fixture.enqueueCalls, 0);

      await cancelSheet(tester);
      // 旧实现会因 `_enriching` 拦截下载；新时序下取消收藏后下载立即可用。
      await tester.tap(find.widgetWithText(FilledButton, '下载'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(fixture.enqueueCalls, 1, reason: '收藏面板关闭后下载正常入队');
      expect(manager.getAllComics('A'), isEmpty, reason: '取消收藏不写库');

      await drainFeedback(tester);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });

    testWidgets('全程无等待/进度提示、无 SnackBar；结果提示仍出现并按原保留期消失',
        (tester) async {
      await tester.runAsync(() => manager.createFolder('A'));
      final fixture = _SearchFixture(
        key: 'jm',
        name: 'Jm 搜索源',
        items: const [_Comic('1', subTitle: '作者1', tags: ['列表1'])],
      );
      await pumpSearchPage(tester, fixture, (_, __) async => ['详情-1']);

      await tester.longPress(find.text('作品 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tapCollectExpectImmediateSheet(tester);
      expect(find.textContaining('正在获取作品信息'), findsNothing);
      expect(find.byIcon(Icons.more_horiz), findsNothing,
          reason: '无等待态（waiting）OperationFeedback 残留');
      expect(find.byType(SnackBar), findsNothing);

      await checkFolder(tester, 'A');
      await submitSheet(tester);
      expect(find.text('已添加 1 本到「A」'), findsOneWidget,
          reason: '结果提示仍出现（后台补全不取代结果反馈）');
      expect(find.textContaining('正在获取作品信息'), findsNothing,
          reason: '全程无进度/等待提示');
      expect(find.byIcon(Icons.more_horiz), findsNothing,
          reason: '结果提示出现时不应有等待态胶囊残留');
      expect(find.byType(SnackBar), findsNothing);

      await until(tester, () => tagsAre('A', '1', ['详情-1']),
          reason: '后台补全静默完成');
      expect(find.textContaining('正在获取作品信息'), findsNothing);
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      expect(find.text('已添加 1 本到「A」'), findsOneWidget,
          reason: '后台补全完成不弹额外提示，结果提示仍按原保留期');

      await drainFeedback(tester);
      expect(find.text('已添加 1 本到「A」'), findsNothing,
          reason: '结果提示按原保留期消失（不残留等待票）');
      expect(find.textContaining('正在获取作品信息'), findsNothing);
      expect(find.byIcon(Icons.more_horiz), findsNothing);
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    });
  });
}
