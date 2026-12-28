import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/components/pixiv_bookmark_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart'
    show CoverMotionPageHost, CoverMotionScope;
import 'package:picakeep/foundation/cover_network_favorite_owners.dart'
    show synchronizeNetworkFavoriteCoverOwners;
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';

import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex;
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';
import 'support/cover_lifecycle_fixture.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  067 P2：Pixiv 网络收藏瀑布流
//
//  重点不只是"Pixiv 变了瀑布流"，更是"**其它源没变**"：
//  `_buildComicList` 是六源共用的，早退分支写错会让 JM/EH/NH/Picacg/Komiic
//  一起静默改版（019 轮 012 的同型错误）。
// ─────────────────────────────────────────────────────────────────────────────

class _Paths extends PathProviderPlatform {
  _Paths(this.path);

  final String path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

// 封面即使加载失败也不能逃逸到真实网络（分支 B 的探测同样会静默失败）。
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

class _Favorites {
  _Favorites({
    this.key = 'pixiv',
    this.items = const [],
    this.pages = const {},
    this.loader,
    this.comicPageBuilder,
  });

  final String key;
  final List<BaseComic> items;
  final Map<int, List<BaseComic>> pages;

  /// 覆盖默认 loader（用于错误态/其它源）。
  final Future<Res<List<BaseComic>>> Function(int page)? loader;
  final OnlineComicPageBuilder? comicPageBuilder;

  final loads = <(int, String?)>[];
  final writes = <(String, bool)>[];
  Res<bool> result = const Res(true);
  Completer<Res<bool>>? pending;
  late final ComicSource source;

  void build() {
    source = ComicSource.named(
      key: key,
      name: '测试$key',
      data: {'token': 'offline-account', 'userId': '99'},
      comicPageBuilder: comicPageBuilder,
      favoriteData: FavoriteData(
        key: key,
        title: '平台收藏',
        loadComic: (page, [folder]) async {
          loads.add((page, folder));
          final custom = loader;
          if (custom != null) return custom(page);
          final pageItems = pages[page] ?? (page == 1 ? items : const []);
          final more = pages.keys.fold<int>(0, (a, b) => a > b ? a : b);
          return Res<List<BaseComic>>(List<BaseComic>.of(pageItems),
              subData: more == 0 ? 1 : more);
        },
        addOrDelFavorite: (comic, isAdding) {
          writes.add((comic.id, isAdding));
          return pending?.future ?? Future.value(result);
        },
      ),
    );
  }
}

PixivComicBrief _pixiv(
  String id, {
  int? width,
  int? height,
  String? title,
}) =>
    PixivComicBrief(
      id: id,
      title: title ?? '收藏$id',
      author: '作者$id',
      cover:
          'https://i.pximg.net/c/250x250_80_a2/img-master/img/2026/01/01/00/00/00/${id}_p1_square1200.jpg',
      tags: const [],
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: width,
      height: height,
      bookmarkStateKnown: true,
      isBookmarked: true,
    );

const _jmComic = JmComicBrief(
  id: '422000',
  title: '离线 JM 作品',
  author: '作者甲',
  coverUrl: 'https://offline.invalid/jm.png',
  tags: [],
);

void main() {
  late Directory temp;
  late List<String> originalSettings;
  late List<ComicSource> originalSources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('pk-067-favorites-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
  });

  tearDownAll(() async {
    HistoryManager().dispose();
    await LocalFavoritesManager().dispose();
    await synchronizeNetworkFavoriteCoverOwners(dataRoot: App.dataPath);
    final ledger = File('${App.dataPath}/cover_lifecycle/ledger.db');
    if (await ledger.exists()) await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    await temp.delete(recursive: true);
  });

  setUp(() {
    originalSettings = List<String>.of(appdata.settings);
    originalSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings[44] = '1';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    HttpOverrides.global = _OfflineHttp();
  });

  tearDown(() {
    HttpOverrides.global = savedHttp;
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  Future<void> pump(WidgetTester tester, _Favorites fixture) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [NaviObserver()],
      home: Scaffold(
        body: NetworkFavoriteWidget(
          source: fixture.source,
          onExitSource: () {},
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  SliverMasonryGrid masonry(WidgetTester tester) =>
      tester.widget<SliverMasonryGrid>(find.byType(SliverMasonryGrid));

  int columns(WidgetTester tester) => (masonry(tester).gridDelegate
          as SliverSimpleGridDelegateWithFixedCrossAxisCount)
      .crossAxisCount;

  Finder card(String id) => find.byKey(ValueKey('pixiv-favorite-item-$id'));

  group('P2 · Pixiv 收藏瀑布流', () {
    testWidgets('390dp 下 2/3 列真实生效，且改列数不重新联网', (tester) async {
      final fixture =
          _Favorites(items: [for (var i = 0; i < 6; i++) _pixiv('$i')])
            ..build();
      await pump(tester, fixture);

      expect(columns(tester), 2);
      expect(find.byType(OnlineWaterfallCard), findsNWidgets(6));
      expect(find.byType(DownloadedComicTile), findsNothing);
      expect(fixture.loads, hasLength(1));

      appdata.settings[illustWaterfallColumnsSettingIndex] = '3';
      App.notifyDisplaySettingsChanged();
      await tester.pumpAndSettle();

      expect(columns(tester), 3);
      expect(fixture.loads, hasLength(1),
          reason: '032 §R8：监听回调里只允许重读列数并 setState，禁止 _load');
    });

    for (final sourceKey in ['pixiv', 'jm']) {
      testWidgets('$sourceKey 下拉刷新成功后推进展示周期', (tester) async {
        final comic = sourceKey == 'pixiv' ? _pixiv('cycle') : _jmComic;
        var loads = 0;
        final fixture = _Favorites(
          key: sourceKey,
          items: [comic],
          loader: (_) async {
            loads++;
            return Res<List<BaseComic>>([comic], subData: 1);
          },
        )..build();
        await pump(tester, fixture);

        final hostFinder = find.byType(CoverMotionPageHost);
        final revisionBefore =
            tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey;
        await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
        await tester.pumpAndSettle();

        expect(loads, 2);
        expect(
          tester.widget<CoverMotionPageHost>(hostFinder).presentationScopeKey,
          isNot(revisionBefore),
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('失败刷新和错误重试都不推进展示周期', (tester) async {
      final comic = _pixiv('failed-refresh');
      var loads = 0;
      final fixture = _Favorites(
        items: [comic],
        loader: (_) async {
          loads++;
          if (loads == 2) {
            return const Res<List<BaseComic>>.error('刷新失败');
          }
          return Res<List<BaseComic>>([comic], subData: 1);
        },
      )..build();
      await pump(tester, fixture);
      final revisionBefore = tester
          .widget<CoverMotionPageHost>(find.byType(CoverMotionPageHost))
          .presentationScopeKey;

      await tester.drag(find.byType(RefreshIndicator), const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(find.text('刷新失败'), findsOneWidget);
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(loads, 3);
      expect(
        tester
            .widget<CoverMotionPageHost>(find.byType(CoverMotionPageHost))
            .presentationScopeKey,
        revisionBefore,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('不同比例不错位，同一列紧接其上', (tester) async {
      final fixture = _Favorites(items: [
        _pixiv('a', width: 500, height: 1000),
        _pixiv('b', width: 1000, height: 1000),
        _pixiv('c', width: 2000, height: 1000),
        _pixiv('d', width: 500, height: 1000),
      ])
        ..build();
      await pump(tester, fixture);

      final cards = tester
          .widgetList<OnlineWaterfallCard>(find.byType(OnlineWaterfallCard))
          .toList();
      expect(cards.map((c) => c.aspectRatio).toSet(), {0.5, 1.0, 2.0});

      final rects = {
        for (final id in ['a', 'b', 'c', 'd']) id: tester.getRect(card(id))
      };
      final byLeft = <double, List<({String id, Rect rect})>>{};
      for (final entry in rects.entries) {
        byLeft
            .putIfAbsent(entry.value.left, () => [])
            .add((id: entry.key, rect: entry.value));
      }
      expect(byLeft, hasLength(2));
      for (final column in byLeft.values) {
        column.sort((a, b) => a.rect.top.compareTo(b.rect.top));
        for (var i = 1; i < column.length; i++) {
          expect(column[i].rect.top,
              closeTo(column[i - 1].rect.top + column[i - 1].rect.height, 1.0));
        }
      }
    });

    testWidgets('缺宽高时先按 3:4 渲染，探测失败也不塌陷（失败静默）', (tester) async {
      final fixture = _Favorites(items: [_pixiv('nosize')])..build();
      await pump(tester, fixture);

      final card =
          tester.widget<OnlineWaterfallCard>(find.byType(OnlineWaterfallCard));
      expect(card.width, isNull);
      expect(card.height, isNull);
      // 3:4 兜底，不是 0、不是 NaN。
      expect(card.aspectRatio, closeTo(3 / 4, 1e-9));
      // 探测在离线环境失败：不得冒泡成异常，也不得让卡片消失。
      await tester.pump(const Duration(seconds: 2));
      expect(find.byType(OnlineWaterfallCard), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('触底 200dp 续页一次，追加到同一瀑布流', (tester) async {
      final fixture = _Favorites(
        items: [for (var i = 0; i < 12; i++) _pixiv('p$i')],
        pages: {
          2: [_pixiv('q0'), _pixiv('q1')]
        },
      )..build();
      await pump(tester, fixture);
      expect(fixture.loads, hasLength(1));

      await tester.drag(
          find.byKey(const ValueKey('pixiv-network-favorites-waterfall')),
          const Offset(0, -4000));
      await tester.pumpAndSettle();

      expect(fixture.loads, hasLength(2));
      expect(fixture.loads.last.$1, 2);
      // 离屏卡片不会被 build，所以断言 delegate 的 childCount（12 + 2）而不是
      // 找某个具体的 key。
      expect(masonry(tester).delegate.estimatedChildCount, 14);
    });

    testWidgets('深处续页保留网格、滚动偏移和原可见卡片的位置', (tester) async {
      final nextPage = Completer<Res<List<BaseComic>>>();
      final firstPage = [
        for (var i = 0; i < 24; i++)
          _pixiv('page-$i', width: 800, height: 1200),
      ];
      final fixture = _Favorites(
        loader: (page) async {
          if (page == 1) return Res<List<BaseComic>>(firstPage, subData: 2);
          return nextPage.future;
        },
      )..build();
      await pump(tester, fixture);
      final waterfall =
          find.byKey(const ValueKey('pixiv-network-favorites-waterfall'));
      final scroll = tester.widget<CustomScrollView>(waterfall).controller!;
      final layout = tester.renderObject(find.byType(SliverMasonryGrid));

      // 用真实滚动通知触发页面的续页路径，并在请求未完成时记录锚点。
      scroll.jumpTo(scroll.position.maxScrollExtent - 100);
      await tester.pump();
      expect(fixture.loads, [(1, null), (2, null)]);
      expect(scroll.offset, greaterThan(1000));
      final offset = scroll.offset;
      final anchor = card('page-22');
      expect(anchor, findsOneWidget);
      final anchorTop = tester.getTopLeft(anchor).dy;
      expect(anchorTop, inInclusiveRange(0, 844));
      expect(tester.renderObject(find.byType(SliverMasonryGrid)), same(layout));

      nextPage.complete(Res<List<BaseComic>>([
        // 服务端重复边界条目时仍只追加真正的新作品。
        firstPage.last,
        for (var i = 0; i < 6; i++)
          _pixiv('next-$i', width: i.isEven ? 1200 : 600, height: 900),
      ], subData: 2));
      await tester.pumpAndSettle();

      expect(fixture.loads, [(1, null), (2, null)]);
      expect(masonry(tester).delegate.estimatedChildCount, 30);
      expect(
          tester.widget<CustomScrollView>(waterfall).controller, same(scroll));
      expect(tester.renderObject(find.byType(SliverMasonryGrid)), same(layout));
      expect(scroll.offset, closeTo(offset, .01));
      expect(tester.getTopLeft(anchor).dy, closeTo(anchorTop, .01));
      expect(tester.takeException(), isNull);
    });

    testWidgets('续页后滚回已播旧卡不重播整卡入场', (tester) async {
      final nextPage = Completer<Res<List<BaseComic>>>();
      final fixture = _Favorites(
        loader: (page) async {
          if (page == 1) {
            return Res<List<BaseComic>>([
              for (var i = 0; i < 24; i++)
                _pixiv('replay-$i', width: 800, height: 1200),
            ], subData: 2);
          }
          return nextPage.future;
        },
      )..build();
      await pump(tester, fixture);

      final waterfall =
          find.byKey(const ValueKey('pixiv-network-favorites-waterfall'));
      final scroll = tester.widget<CustomScrollView>(waterfall).controller!;
      final oldCard = card('replay-0');
      expect(oldCard, findsOneWidget);
      await tester.pumpAndSettle();
      final oldCardTop = tester.getTopLeft(oldCard).dy;
      final coverCard = tester.widget<OnlineWaterfallCard>(find.descendant(
        of: oldCard,
        matching: find.byType(OnlineWaterfallCard),
      ));
      final motionId = coverCard.coverIdentity?.key ??
          'waterfall|${coverCard.title}|${coverCard.author}';
      final initialScope = CoverMotionScope.of(tester.element(oldCard));
      expect(initialScope.playedIds, contains(motionId));

      scroll.jumpTo(scroll.position.maxScrollExtent - 100);
      await tester.pump();
      expect(oldCard, findsNothing, reason: '首屏旧卡应已被真实 sliver 销毁');
      expect(fixture.loads, [(1, null), (2, null)]);

      nextPage.complete(Res<List<BaseComic>>([
        for (var i = 0; i < 6; i++)
          _pixiv('replay-next-$i', width: 800, height: 1200),
      ], subData: 2));
      await tester.pumpAndSettle();
      expect(masonry(tester).delegate.estimatedChildCount, 30);

      scroll.jumpTo(0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      expect(oldCard, findsOneWidget);
      final restoredScope = CoverMotionScope.of(tester.element(oldCard));
      expect(restoredScope.itemScopeKey, initialScope.itemScopeKey);
      expect(restoredScope.playedIds, contains(motionId));
      expect(tester.getTopLeft(oldCard).dy, closeTo(oldCardTop, .5));
      expect(tester.takeException(), isNull);
    });

    testWidgets('进入详情返回不重载收藏，也不丢失瀑布流滚动位置', (tester) async {
      final fixture = _Favorites(
        items: [for (var i = 0; i < 40; i++) _pixiv('return-$i')],
        comicPageBuilder: (_) =>
            const Scaffold(body: Center(child: Text('收藏详情'))),
      )..build();
      await pump(tester, fixture);

      final scroll = tester
          .widget<CustomScrollView>(
              find.byKey(const ValueKey('pixiv-network-favorites-waterfall')))
          .controller!;
      scroll.jumpTo(1400);
      await tester.pumpAndSettle();
      final offset = scroll.offset;
      final target = find.byKey(const ValueKey('pixiv-favorite-item-return-8'));
      expect(target, findsOneWidget);

      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(find.text('收藏详情'), findsOneWidget);
      Navigator.of(tester.element(find.text('收藏详情'))).pop();
      await tester.pumpAndSettle();

      expect(fixture.loads, hasLength(1));
      expect(scroll.offset, closeTo(offset, .01));
      expect(target, findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('空态仍是「加载收藏」按钮，不是空白瀑布流', (tester) async {
      final fixture = _Favorites()..build();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: NetworkFavoriteWidget(
            source: fixture.source,
            onExitSource: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('加载收藏'), findsOneWidget);
      expect(find.byType(SliverMasonryGrid), findsNothing);
    });

    testWidgets('错误态显示原因并可重试', (tester) async {
      final fixture = _Favorites(
        key: 'pixiv',
        loader: (_) async => const Res<List<BaseComic>>.error('离线收藏失败'),
      )..build();
      await pump(tester, fixture);

      expect(find.text('离线收藏失败'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.byType(SliverMasonryGrid), findsNothing);
    });

    testWidgets('桌面右键更多操作 → 取消收藏 → 确认后该条消失且不留空洞', (tester) async {
      final fixture = _Favorites(items: [
        _pixiv('keep', width: 800, height: 1200),
        _pixiv('drop', width: 800, height: 1200),
      ])
        ..build();
      await pump(tester, fixture);
      expect(find.byType(OnlineWaterfallCard), findsNWidgets(2));
      final layout = tester.renderObject(find.byType(SliverMasonryGrid));

      expect(
        find.byKey(const ValueKey('network-favorite-more:pixiv::drop')),
        findsNothing,
        reason: '卡片上不再覆盖圆形更多按钮',
      );
      await tester.tap(
        find.byType(OnlineWaterfallCard).last,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '取消收藏'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(fixture.writes, [('drop', false)]);
      expect(card('drop'), findsNothing);
      expect(card('keep'), findsOneWidget);
      expect(find.byType(OnlineWaterfallCard), findsOneWidget);
      expect(tester.renderObject(find.byType(SliverMasonryGrid)),
          isNot(same(layout)),
          reason: '删除改变已有 index，仍须重建列高缓存');
      // 顺序 Key 换了 → masonry 整组重建，滚动范围随条目缩短。
      final scroll = tester
          .widget<CustomScrollView>(
              find.byKey(const ValueKey('pixiv-network-favorites-waterfall')))
          .controller!;
      expect(scroll.position.maxScrollExtent, lessThanOrEqualTo(0));
      expect(tester.takeException(), isNull);
    });

    testWidgets('瀑布流没有单击爱心或圆形更多按钮', (tester) async {
      final fixture =
          _Favorites(items: [_pixiv('noh', width: 800, height: 1200)])..build();
      await pump(tester, fixture);

      expect(find.byKey(const ValueKey('waterfall-favorite')), findsNothing);
      expect(
        find.byKey(const ValueKey('network-favorite-more:pixiv::noh')),
        findsNothing,
      );
      final card =
          tester.widget<OnlineWaterfallCard>(find.byType(OnlineWaterfallCard));
      expect(card.onToggleFavorite, isNull);
    });
  });

  group('P2 · 门禁：其它源仍是网格（早退分支）', () {
    testWidgets('jm 仍是 GridView + DownloadedComicTile，没有 masonry',
        (tester) async {
      final fixture = _Favorites(
        key: 'jm',
        loader: (_) async => const Res<List<BaseComic>>([_jmComic], subData: 1),
      )..build();
      await pump(tester, fixture);

      expect(find.byType(GridView), findsOneWidget);
      expect(find.byType(DownloadedComicTile), findsOneWidget);
      expect(find.byType(SliverMasonryGrid), findsNothing);
      expect(find.byType(OnlineWaterfallCard), findsNothing);
      expect(find.byType(PixivBookmarkFeedbackHost), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('改列数设置不会让 jm 变瀑布流', (tester) async {
      final fixture = _Favorites(
        key: 'jm',
        loader: (_) async => const Res<List<BaseComic>>([_jmComic], subData: 1),
      )..build();
      await pump(tester, fixture);
      appdata.settings[illustWaterfallColumnsSettingIndex] = '3';
      App.notifyDisplaySettingsChanged();
      await tester.pumpAndSettle();

      expect(find.byType(GridView), findsOneWidget);
      expect(find.byType(SliverMasonryGrid), findsNothing);
    });
  });
}
