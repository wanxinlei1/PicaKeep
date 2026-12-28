import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app.dart' show App;
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart'
    show OnlineBatchDownloadEntryBuilder;
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/online_recommendation_card.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  067 P0：Pixiv 搜索结果瀑布流
//
//  只测"Pixiv 分支"的正向行为 + "非 Pixiv 不变"的负向行为；瀑布流长按多选
//  也在这里覆盖，避免把推荐卡的手势路由只留在普通列表测试中。
// ─────────────────────────────────────────────────────────────────────────────

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

/// 1x1 透明 PNG：让封面走完整解码链路，而不是依赖网络失败。
final Uint8List _transparentPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

class _FakeHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _FakeHttpClient();
}

class _FakeHttpClient implements HttpClient {
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _FakeHttpRequest(url);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClient.${invocation.memberName}');
}

class _FakeHttpRequest implements HttpClientRequest {
  _FakeHttpRequest(this.uri);

  @override
  final Uri uri;

  @override
  final HttpHeaders headers = _FakeHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _FakeHttpResponse();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClientRequest.${invocation.memberName}');
}

class _FakeHttpHeaders implements HttpHeaders {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpResponse implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => _transparentPng.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.value(_transparentPng).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClientResponse.${invocation.memberName}');
}

/// 假搜索句柄：每次 `loadPage` 记一条请求，并返回一个可手动完成的 Future。
class _Handle {
  _Handle(this.key);

  final String key;
  final requests = <({String keyword, int page, String option})>[];
  final List<Completer<Res<List<BaseComic>>>> pending = [];
  Future<Res<List<BaseComic>>> load(String keyword, int page, String option) {
    requests.add((keyword: keyword, page: page, option: option));
    final completer = Completer<Res<List<BaseComic>>>();
    pending.add(completer);
    return completer.future;
  }

  void complete(int index, Res<List<BaseComic>> res) {
    pending[index].complete(res);
  }
}

PixivComicBrief _pixiv(String id, {int? width, int? height}) => PixivComicBrief(
      id: id,
      title: '作品$id',
      author: '作者$id',
      cover: 'https://i.pximg.net/c/250x250_80_a2/img-master/img/2026/01/01/'
          '00/00/00/${id}_p1_square1200.jpg',
      tags: const [],
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: width,
      height: height,
      bookmarkStateKnown: true,
    );

ComicSource _pixivSource(_Handle handle) => ComicSource.named(
      key: 'pixiv',
      name: 'Pixiv',
      data: <String, dynamic>{'token': 'offline-account'},
      searchPageData: SearchPageData(
        defaultOption: 'date_d',
        loadPage: (keyword, page, option) => handle.load(keyword, page, option),
      ),
      comicPageBuilder: (comic) => Scaffold(body: Text('detail-${comic.id}')),
      imageHeadersBuilder: (_) => const {
        'Referer': 'https://www.pixiv.net/',
        'User-Agent': 'test',
      },
    );

ComicSource _otherSource(_Handle handle) => ComicSource.named(
      key: 'alpha',
      name: 'Alpha',
      data: <String, dynamic>{'token': 'offline-account'},
      searchPageData: SearchPageData(
        defaultOption: 'a1',
        loadPage: (keyword, page, option) => handle.load(keyword, page, option),
      ),
      comicPageBuilder: (comic) => Scaffold(body: Text('detail-${comic.id}')),
    );

class _FakeComic extends BaseComic {
  const _FakeComic(this.id);

  @override
  final String id;

  @override
  String get title => 'comic-$id';

  @override
  String get subTitle => '';

  @override
  String get cover => '';

  @override
  String get description => '';

  @override
  List<String> get tags => const [];

  @override
  Map<String, dynamic> toJson() => const {};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late List<ComicSource> originalSources;
  late List<String> originalSettings;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;
  final HttpOverrides? originalHttpOverrides = HttpOverrides.current;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_067_search_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    HttpOverrides.global = _FakeHttpOverrides();
  });

  tearDownAll(() async {
    HttpOverrides.global = originalHttpOverrides;
    PathProviderPlatform.instance = originalPaths;
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setTagTranslationsForTesting(<String, Map<String, String>>{}, ready: true);
    originalSources = List<ComicSource>.of(ComicSource.sources);
    originalSettings = List<String>.of(appdata.settings);
    appdata.searchHistory.clear();
    appdata.blockingKeyword.clear();
    appdata.settings[25] = '0'; // 连续模式
    appdata.settings[64] = '0'; // 页控件在底部
    appdata.settings[83] = '1'; // 默认遮蔽被屏蔽条目（不占位）
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    appdata.searchHistory.clear();
    resetTagTranslationsForTesting();
  });

  void useSources(List<ComicSource> sources) {
    ComicSource.sources
      ..clear()
      ..addAll(sources);
  }

  Future<void> pumpPage(
    WidgetTester tester,
    ComicSource source, {
    Size size = const Size(390, 844),
    OnlineBatchDownloadEntryBuilder? batchDownloadEntryBuilder,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: OnlineSearchResultPage(
        source: source,
        keyword: 'kw',
        option: '',
        batchDownloadEntryBuilder: batchDownloadEntryBuilder,
      ),
    ));
    await tester.pump();
  }

  SliverMasonryGrid masonry(WidgetTester tester) =>
      tester.widget<SliverMasonryGrid>(find.byType(SliverMasonryGrid));

  int columns(WidgetTester tester) => (masonry(tester).gridDelegate
          as SliverSimpleGridDelegateWithFixedCrossAxisCount)
      .crossAxisCount;

  /// 取某张卡的可视矩形（按 id 定位里层 `ValueKey`）。
  Rect cardRect(WidgetTester tester, String id) =>
      tester.getRect(find.byKey(ValueKey('pixiv-search-item-$id')));

  group('P0 · 搜索瀑布流列数', () {
    testWidgets('390dp 下 2 列/3 列真实生效', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);

      appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
      await pumpPage(tester, ComicSource.sources.single);
      handle.complete(
          0,
          Res<List<BaseComic>>([for (var i = 0; i < 6; i++) _pixiv('$i')],
              subData: 3));
      await tester.pumpAndSettle();

      expect(columns(tester), 2);
      expect(find.byType(ListView), findsNothing);

      // 改设置 → 只重排现有条目，**不重新搜索**。
      appdata.settings[illustWaterfallColumnsSettingIndex] = '3';
      App.notifyDisplaySettingsChanged();
      await tester.pumpAndSettle();

      expect(columns(tester), 3);
      expect(handle.requests, hasLength(1),
          reason: '改列数只允许重读设置并 setState，禁止触发重搜');
    });
  });

  group('P0 · 不同比例不错位', () {
    testWidgets('0.5 / 1.0 / 2.0 混排时卡片比例真实、同列紧接其上', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
      await pumpPage(tester, ComicSource.sources.single);

      handle.complete(
          0,
          Res<List<BaseComic>>(
            [
              _pixiv('a', width: 500, height: 1000), // 0.5 竖长
              _pixiv('b', width: 1000, height: 1000), // 1.0 方
              _pixiv('c', width: 2000, height: 1000), // 2.0 横长
              _pixiv('d', width: 500, height: 1000),
              _pixiv('e', width: 2000, height: 1000),
            ],
            subData: 3,
          ));
      await tester.pumpAndSettle();

      final cards = tester
          .widgetList<OnlineWaterfallCard>(find.byType(OnlineWaterfallCard))
          .toList();
      expect(cards.map((c) => c.aspectRatio).toSet(), {0.5, 1.0, 2.0},
          reason: '三种比例都必须按真实宽高算，不能全部落到 3:4 占位');

      // 两列：按 left 分组；同列相邻卡的 top 差 = 前一张高度（间距 0，±1dp）。
      final ids = ['a', 'b', 'c', 'd', 'e'];
      final rects = {for (final id in ids) id: cardRect(tester, id)};
      final byLeft = <double, List<({String id, Rect rect})>>{};
      for (final entry in rects.entries) {
        byLeft
            .putIfAbsent(entry.value.left, () => [])
            .add((id: entry.key, rect: entry.value));
      }
      expect(byLeft, hasLength(2), reason: '2 列 = 两个 left 边界');

      for (final column in byLeft.values) {
        column.sort((a, b) => a.rect.top.compareTo(b.rect.top));
        for (var i = 1; i < column.length; i++) {
          final previous = column[i - 1];
          final current = column[i];
          expect(current.rect.top,
              closeTo(previous.rect.top + previous.rect.height, 1.0),
              reason: '${previous.id} 下方不得留空白带');
          expect(current.rect.top,
              greaterThanOrEqualTo(previous.rect.bottom - 1.0),
              reason: '同列卡片不得重叠');
        }
      }

      // 不越出可视宽度。
      final pageWidth = tester.getSize(find.byType(Scaffold)).width;
      for (final rect in rects.values) {
        expect(rect.left, greaterThanOrEqualTo(-0.5));
        expect(rect.right, lessThanOrEqualTo(pageWidth + 0.5));
      }
    });
  });

  group('P0 · 分页与空态', () {
    testWidgets('触底只发一次续页请求', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
      await pumpPage(tester, ComicSource.sources.single);

      handle.complete(
          0,
          Res<List<BaseComic>>([for (var i = 0; i < 12; i++) _pixiv('$i')],
              subData: 3));
      await tester.pumpAndSettle();
      expect(handle.requests, hasLength(1));

      await tester.drag(find.byType(CustomScrollView), const Offset(0, -4000));
      // 续页请求会挂起（loading 态一直转圈），不能用 pumpAndSettle。
      await tester.pump();
      await tester.pump();

      expect(handle.requests, hasLength(2));
      expect(handle.requests.last.page, 2);
    });

    testWidgets('空结果显示无结果，不是空白瀑布流', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      await pumpPage(tester, ComicSource.sources.single);
      handle.complete(0, const Res<List<BaseComic>>(<BaseComic>[]));
      await tester.pumpAndSettle();

      expect(find.text('无结果'), findsOneWidget);
      expect(find.byType(SliverMasonryGrid), findsNothing);
    });

    testWidgets('错误显示错误条并可重试', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      await pumpPage(tester, ComicSource.sources.single);
      handle.complete(0, const Res<List<BaseComic>>.error('离线搜索失败'));
      await tester.pumpAndSettle();

      expect(find.text('离线搜索失败'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(handle.requests, hasLength(2));
      expect(handle.requests.last.page, 1);
    });

    testWidgets('瀑布流长按开启多选，点选与统一下载不提前入队', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      final resolved = <String>[];
      final enqueued = <String>[];
      await pumpPage(
        tester,
        ComicSource.sources.single,
        batchDownloadEntryBuilder: (context, source, comic, key) async {
          resolved.add(comic.id);
          return BatchDownloadEntry(
            key: key,
            title: comic.title,
            enqueue: () async {
              enqueued.add(comic.id);
              return const Res<bool>(true);
            },
          );
        },
      );
      handle.complete(
          0, Res<List<BaseComic>>([_pixiv('x'), _pixiv('y')], subData: 1));
      await tester.pumpAndSettle();

      await tester.longPress(find.byKey(const ValueKey('pixiv-search-item-x')));
      await tester.pumpAndSettle();
      expect(find.text('已选 1 项'), findsOneWidget);
      expect(find.text('屏蔽'), findsNothing, reason: '搜索瀑布流长按优先进入多选');

      await tester.tap(find.byKey(const ValueKey('pixiv-search-item-y')));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 项'), findsOneWidget);
      expect(resolved, ['x', 'y']);
      expect(enqueued, isEmpty, reason: '选择作品阶段不得直接提交下载');

      await tester.tap(find.widgetWithText(FilledButton, '下载'));
      await tester.pumpAndSettle();
      expect(enqueued, ['x', 'y'], reason: '按选择顺序统一加入队列');
      expect(find.text('已选 2 项'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    // ── M1 回归（067 复查）────────────────────────────────────────────────    // 连续模式 `_rebuildItems` 跨页 `addAll` 不去重，Pixiv 搜索翻页返回同一作品
    // 时同一帧会渲染两条同 id 条目。修复前两者共用 `_illustAnchor.keyFor(id)`
    // 这一个 GlobalKey → `Multiple widgets used the same GlobalKey` 整页崩。
    testWidgets('同 id 重复条目同帧渲染不崩（GlobalKey 唯一性）', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
      await pumpPage(tester, ComicSource.sources.single);

      // 第 1 页含两条**相邻**的同 id 条目：masonry 会同时 build 它们，
      // 才真正触发"同帧两条同 GlobalKey"的崩溃路径（分散在首尾时屏外那条
      // 不会被 build，测试会假绿）。
      handle.complete(
          0,
          Res<List<BaseComic>>(
            [
              _pixiv('dup'),
              _pixiv('dup'), // 同帧第二份同 id
              for (var i = 0; i < 10; i++) _pixiv('a$i'),
            ],
            subData: 3,
          ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(SliverMasonryGrid), findsOneWidget);

      // 再走一次续页，让第二页也带同 id，验证跨页 addAll 后仍不崩。
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -3000));
      await tester.pump();
      await tester.pump();
      expect(handle.requests, hasLength(2));
      handle.complete(
          1, Res<List<BaseComic>>([_pixiv('dup'), _pixiv('p2')], subData: 3));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull,
          reason: '同 id 条目必须各有唯一 key，且锚点 GlobalKey 只挂首次出现');
      // delegate 的 childCount 不去重，说明重复条目确实都进了列表。
      expect(masonry(tester).delegate.estimatedChildCount, 14);
    });

    // ── M3 缺口（067 复查）：`settings[83]='0'` 的"显示但变暗"分支 ──────
    // `_visibleItems` 在 `83='1'` 时直接隐藏被屏蔽条目（不占位），
    // 只有 `83='0'` 才会把 `blockedBy` 传给卡片、由卡片渲染**带比例的占位卡**。
    // 这条路径此前没有任何测试覆盖，属于验收项"不重叠、不越界"的空白。
    testWidgets('settings[83]=0 时被屏蔽作品显示带比例占位卡，不重叠不越界', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
      appdata.settings[83] = '0'; // 显示但变暗
      appdata.blockingKeyword
        ..clear()
        ..add('作品blocked'); // `_blocking` 按标题/副标题/描述 contains 匹配
      addTearDown(appdata.blockingKeyword.clear);
      await pumpPage(tester, ComicSource.sources.single);

      handle.complete(
          0,
          Res<List<BaseComic>>(
            [
              _pixiv('blocked', width: 500, height: 1000),
              _pixiv('clean', width: 500, height: 1000),
              for (var i = 0; i < 8; i++) _pixiv('n$i'),
            ],
            subData: 2,
          ));
      await tester.pumpAndSettle();

      // 屏蔽卡仍在列表里（占位），不是被隐藏。
      expect(find.text('已屏蔽'), findsWidgets);
      expect(find.byType(SliverMasonryGrid), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 不重叠、不越界：所有卡片（含占位卡）的矩形两两不交叠，且都在视口宽度内。
      final pageWidth = tester.getSize(find.byType(Scaffold)).width;
      final rects = <Rect>[
        for (final element in find
            .descendant(
              of: find.byKey(const ValueKey('pixiv-search-masonry')),
              matching: find.byType(OnlineRecommendationCard),
            )
            .evaluate())
          tester.getRect(find.byWidget(element.widget)),
      ];
      expect(rects, isNotEmpty);
      for (var i = 0; i < rects.length; i++) {
        expect(rects[i].left, greaterThanOrEqualTo(-0.5));
        expect(rects[i].right, lessThanOrEqualTo(pageWidth + 0.5));
        for (var j = i + 1; j < rects.length; j++) {
          expect(rects[i].overlaps(rects[j]), isFalse, reason: '占位卡与普通卡不得重叠');
        }
      }
    });
  });

  group('P0 · 负向：非 Pixiv 源逐字保留', () {
    testWidgets('alpha 源仍是 ListView，没有 masonry/推荐卡', (tester) async {
      final handle = _Handle('alpha');
      useSources(<ComicSource>[_otherSource(handle)]);
      await pumpPage(tester, ComicSource.sources.single);
      handle.complete(
          0,
          Res<List<BaseComic>>([for (var i = 0; i < 8; i++) _FakeComic('a$i')],
              subData: 2));
      await tester.pumpAndSettle();

      expect(find.byType(ListView), findsOneWidget);
      expect(find.byType(SliverMasonryGrid), findsNothing);
      expect(find.byType(OnlineRecommendationCard), findsNothing);
      expect(find.byType(OnlineComicListItem), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });

  group('P0 · 与卡片/锚点契约一致', () {
    testWidgets('卡片参数：只用 recommendTags（与搜索档真正区分），且带 onAccountsChanged',
        (tester) async {
      // 让两套配置**故意相反**：搜索页-pixiv 显示标签、瀑布流推荐档隐藏标签。
      // 旧实现读 `readSearchComicTileDisplayConfig('pixiv')` → showTags=true；
      // 新实现必须读 `readComicTileDisplaySettings().recommendTags` → false。
      // 只有两边不同，这条断言才能真正区分"读了哪一套"（否则两边同值恒真）。
      appdata.settings[comicTileDisplayConfigSettingIndex] = jsonEncode({
        'idColor': '',
        'local': {'tagRows': 2, 'showTags': true, 'showId': true},
        'online': {'tagRows': 2, 'showTags': true, 'showId': true},
        'search': {
          'pixiv': {'tagRows': 2, 'showTags': true, 'showId': true},
        },
        'waterfall': {
          'recommend': {'tagRows': 1, 'showTags': false},
        },
      });
      // 前置断言：两套配置确实相反，避免夹具写错导致假绿。
      expect(readSearchComicTileDisplayConfig('pixiv').showTags, isTrue);
      expect(readComicTileDisplaySettings().recommendTags.showTags, isFalse);

      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      await pumpPage(tester, ComicSource.sources.single);
      handle.complete(0, Res<List<BaseComic>>([_pixiv('y')], subData: 1));
      await tester.pumpAndSettle();

      final card = tester.widget<OnlineRecommendationCard>(
          find.byKey(const ValueKey('pixiv-search-item-y')));
      expect(card.source.key, 'pixiv');
      expect(card.bookmarks, isNotNull);
      expect(card.actionsEnabled, isTrue);
      final waterfall = tester.widget<OnlineWaterfallCard>(find.descendant(
          of: find.byKey(const ValueKey('pixiv-search-item-y')),
          matching: find.byType(OnlineWaterfallCard)));
      // 关键：必须是 recommendTags（false），不是 search 档（true）。
      expect(waterfall.tagConfig.showTags, isFalse,
          reason: '搜索页换卡后应读 recommendTags，旧 search 档不再生效');
      expect(waterfall.tagConfig.maxTagRows, 1);
    });

    testWidgets('页面退出时释放收藏控制器（不抛已释放监听异常）', (tester) async {
      final handle = _Handle('pixiv');
      useSources(<ComicSource>[_pixivSource(handle)]);
      await pumpPage(tester, ComicSource.sources.single);
      handle.complete(0, Res<List<BaseComic>>([_pixiv('z')], subData: 1));
      await tester.pumpAndSettle();

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });
  });
}
