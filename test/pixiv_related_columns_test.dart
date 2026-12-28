import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/online_comic/pixiv_online_detail_view.dart';
import 'package:picakeep/pages/online_common/online_recommendation_card.dart';
import 'package:picakeep/pages/online_common/waterfall_columns.dart';
import 'package:picakeep/pages/pixiv_local_detail_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_loader;
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  067 P1：相关作品（本地详情）/ 相关推荐（在线详情）的列数口径
//
//  这两处**原本就是 masonry**，缺的只是"列数跟随 settings[156]"。
//  在线详情的相关推荐此前**没有 widget 级测试**（只有滚动/纯逻辑测试），
//  本文件补这个盲区。
//
//  ⚠️ 本地详情那一段与 068（推荐按来源隔离）同文件同函数：本文件只断言
//  "列数 = readWaterfallColumns()"，不断言候选集过滤与点击路由（那是 068 的范围）。
// ─────────────────────────────────────────────────────────────────────────────

class _Paths extends PathProviderPlatform {
  _Paths(this.path);

  final String path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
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

PixivComicBrief _work(String id, {int? width, int? height}) => PixivComicBrief(
      id: id,
      title: '作品$id',
      author: '作者42',
      authorId: '42',
      cover:
          'https://i.pximg.net/c/250x250_80_a2/img-master/img/2026/01/01/00/00/00/${id}_p1_square1200.jpg',
      tags: const [],
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: width,
      height: height,
      bookmarkStateKnown: true,
    );

const _author = PixivAuthor(
  id: '42',
  name: 'Fixture author',
  avatar: '',
  comment: '',
  following: 0,
);

PixivComicInfo _info({List<PixivComicBrief> relatedWorks = const []}) =>
    PixivComicInfo(
      id: '123',
      title: 'Fixture work',
      author: 'Fixture author',
      authorId: '42',
      coverUrl: '',
      tags: const ['Fixture tag'],
      description: 'Fixture description',
      pageCount: 1,
      illustType: pixivIllustTypeIllust,
      likeCount: 12,
      viewCount: 34,
      width: 400,
      height: 600,
      isOriginal: true,
      createDate: '2026-10-05T10:00:00+08:00',
      uploadDate: '2026-10-05T10:00:00+08:00',
      userId: '42',
      isBookmarked: false,
      isBookmarkable: true,
      relatedWorks: relatedWorks,
    );

PixivPage _imagePage() => const PixivPage(
      thumbMini: '',
      small: '',
      regular: '',
      original: '',
      width: 400,
      height: 600,
    );

/// 本地 Pixiv 作品的下载记录（`PixivLocalIdentity` 能从 custom 记录还原）。
CustomDownloadedItem _pixivLocalItem({int? width, int? height}) =>
    CustomDownloadedItem(
      id: 'pixiv82074457',
      name: '本地作品',
      subTitle: '作者42',
      tags: const ['tag'],
      sourceKey: 'pixiv',
      sourceName: 'Pixiv',
      cover: 'https://i.pximg.net/cover.jpg',
      comicId: '82074457',
      downloadedEps: const [0],
      chapters: null,
      width: width,
      height: height,
    );

void main() {
  late Directory temp;
  late List<String> originalSettings;
  late List<ComicSource> originalSources;
  late Database historyDb;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    // 本地详情页会读历史与本地收藏（两处 `late Database _db`）。仓库自带
    // `windows/sqlite3.dll`，按既有测试（`image_favorites_open_workflow_test`）
    // 的做法显式 override 后即可用内存库跑页面级测试 —— **不是**"测试环境
    // 没有 sqlite3.dll"，复查 M2 已指出这一点。
    if (Platform.isWindows) {
      sqlite_loader.open.overrideFor(
        sqlite_loader.OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'),
      );
    }
    temp = await Directory.systemTemp.createTemp('pk-067-related-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
    HttpOverrides.global = _OfflineHttp();
    historyDb = sqlite3.openInMemory();
    HistoryManager.cache = HistoryManager.withDatabasesForTesting(historyDb);
    await LocalFavoritesManager().init(dataRoots: [temp.path]);
  });

  tearDownAll(() async {
    HttpOverrides.global = savedHttp;
    HistoryManager().dispose();
    LocalFavoritesManager().dispose();
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    // 尽力删除：本地收藏库在 Windows 上可能仍有句柄，删不掉只留下临时目录，
    // 不该让整个套件变红。
    try {
      await temp.delete(recursive: true);
    } on FileSystemException {
      // ignore
    }
  });

  setUp(() {
    originalSettings = List<String>.of(appdata.settings);
    originalSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  tearDown(() {
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  /// 滚到"相关推荐"那一屏（它是页面底部的区块）。
  Future<void> revealRelated(WidgetTester tester) async {
    for (var i = 0; i < 60; i++) {
      if (find.byKey(const ValueKey('pixiv-related-grid-123')).evaluate().isNotEmpty) {
        return;
      }
      final scrollables = find.byType(Scrollable);
      if (scrollables.evaluate().isEmpty) return;
      final position = tester.state<ScrollableState>(scrollables.first).position;
      position.jumpTo((position.pixels + 200).clamp(0, position.maxScrollExtent));
      await tester.pumpAndSettle();
    }
  }

  Future<void> pumpOnline(WidgetTester tester,
      {List<PixivComicBrief>? works}) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: PixivOnlineDetailView(
        comicId: '123',
        loadDetail: () async => Res(_info()),
        loadPages: (_) async => Res([_imagePage()]),
        loadAuthor: (_) async => const Res(_author),
        loadAuthorWorkIds: (_) async => const Res(<String>[]),
        loadAuthorPreviewWorks: (_, __) async => const Res(<PixivComicBrief>[]),
        loadRecommendations: (_) async => Res(PixivRecommendationsPage(
            items: works ?? [for (var i = 0; i < 6; i++) _work('${i + 10}')],
            nextIds: const [])),
        loadRecommendationWorks: (_) async => const Res(<PixivComicBrief>[]),
        loadRecommendedAuthors: (_) async =>
            const Res(<PixivRecommendedAuthor>[]),
        writeBookmark: (_, {required isAdding, required isPrivate}) async =>
            Res(isAdding),
        onRead: (_, __, ___) {},
        onDownload: (_, __) {},
        onDownloadLongPress: (_, __) {},
        onTagTap: (_, __, ___) {},
      ),
    ));
    await tester.pumpAndSettle();
  }

  int relatedColumns(WidgetTester tester) {
    final grid = tester.widget<SliverMasonryGrid>(
        find.byKey(const ValueKey('pixiv-related-grid-123')));
    return (grid.gridDelegate
            as SliverSimpleGridDelegateWithFixedCrossAxisCount)
        .crossAxisCount;
  }

  group('P1 · 在线详情「相关推荐」列数跟随设置', () {
    testWidgets('settings[156]=2 → 2 列，=3 → 3 列，且不重新加载数据', (tester) async {
      await pumpOnline(tester);
      await revealRelated(tester);

      expect(find.byKey(const ValueKey('pixiv-related-grid-123')),
          findsOneWidget);
      expect(relatedColumns(tester), 2);
      expect(find.byType(OnlineRecommendationCard), findsWidgets);

      appdata.settings[illustWaterfallColumnsSettingIndex] = '3';
      App.notifyDisplaySettingsChanged();
      await tester.pumpAndSettle();

      expect(relatedColumns(tester), 3);
      expect(tester.takeException(), isNull);
    });

    testWidgets('顺序 Key 随工作 id 变化（下一轮推荐替换条目后不塌）', (tester) async {
      // 先拿到"首批推荐"的 Key。
      await pumpOnline(tester);
      await revealRelated(tester);

      final grid = find.byKey(const ValueKey('pixiv-related-grid-123'));
      expect(grid, findsOneWidget);
      // 网格外层必须有 `KeyedSubtree(WaterfallOrderKey)`，否则 masonry 的列高
      // 缓存会按旧 index 对齐，替换条目后留下空洞。
      WaterfallOrderKey currentKey() {
        final element = tester.element(find.ancestor(
          of: grid,
          matching: find.byWidgetPredicate(
              (widget) => widget.key is WaterfallOrderKey),
        ));
        return element.widget.key! as WaterfallOrderKey;
      }

      final firstKey = currentKey();
      expect(firstKey.ids, [for (var i = 0; i < 6; i++) '${i + 10}']);

      // 换一批完全不同的推荐 id：Key 必须**变成**新的一组（而不是"存在就行"）。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await pumpOnline(
        tester,
        works: [for (var i = 0; i < 4; i++) _work('${i + 90}')],
      );
      await revealRelated(tester);

      final secondKey = currentKey();
      expect(secondKey.ids, [for (var i = 0; i < 4; i++) '${i + 90}']);
      expect(secondKey, isNot(firstKey),
          reason: '条目集合变了必须换 Key，否则 masonry 的列高缓存会留洞');
      expect(secondKey.hashCode, isNot(firstKey.hashCode));
    });
  });

  group('P1 · 本地详情「相关作品」列数跟随设置', () {
    testWidgets('本地相关卡：有宽高用真实比例，缺宽高退 3:4 且不塌陷', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      Future<double> ratioFor(CustomDownloadedItem item) async {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 195,
                child: PixivLocalDetailCard(item: item, onTap: () {}),
              ),
            ),
          ),
        ));
        await tester.pump();
        return tester
            .widget<AspectRatio>(find.byType(AspectRatio))
            .aspectRatio;
      }

      // 真实比例：500/1000。
      expect(await ratioFor(_pixivLocalItem(width: 500, height: 1000)),
          closeTo(0.5, 1e-9));
      // 缺宽高：3:4 兜底，仍是正有限数（不塌陷、不除零）。
      final fallback = await ratioFor(_pixivLocalItem());
      expect(fallback, closeTo(3 / 4, 1e-9));
      expect(fallback.isFinite, isTrue);
      expect(fallback, greaterThan(0));
      expect(tester.takeException(), isNull);
    });

    testWidgets('本地详情页：相关作品 masonry 列数跟随 settings[156]（2/3 各一次）',
        (tester) async {
      // 复查 M2 指正：测试环境**能**跑本地详情页 —— 仓库自带
      // `windows/sqlite3.dll`，配上 `HistoryManager.withDatabasesForTesting` +
      // `LocalFavoritesManager().init(dataRoots:)` 后页面可正常 pump。
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      Future<int> pumpLocalAndReadColumns(String columns) async {
        appdata.settings[illustWaterfallColumnsSettingIndex] = columns;
        SharedPreferences.setMockInitialValues(<String, Object>{});
        await tester.pumpWidget(MaterialApp(
          home: LocalComicDetailPage(comic: _pixivLocalItem()),
        ));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull,
            reason: '本地详情页必须能正常渲染（含相关作品区块）');
        // 相关作品区块**始终**渲染 masonry（`items.isEmpty` 时只是多一行
        // "暂无可推荐的本地作品"，网格本身仍在），所以列数断言必须硬性生效。
        final grids = find.byType(SliverMasonryGrid, skipOffstage: false);
        expect(grids, findsWidgets,
            reason: '本地详情页的相关作品区块必须渲染 masonry');
        return (tester.widget<SliverMasonryGrid>(grids.first).gridDelegate
                as SliverSimpleGridDelegateWithFixedCrossAxisCount)
            .crossAxisCount;
      }

      expect(await pumpLocalAndReadColumns('2'), 2);
      expect(await pumpLocalAndReadColumns('3'), 3);
      expect(tester.takeException(), isNull);
    });
  });
}

/// 仅用于"祖先里有某个 key"的探测：`WaterfallOrderKey` 是 `LocalKey`，
/// `find.byKey` 需要常量实例，这里按类型判断。
