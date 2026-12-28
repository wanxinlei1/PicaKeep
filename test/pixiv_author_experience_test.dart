import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/pixiv_author_link.dart';
import 'package:picakeep/pages/online_comic/pixiv_author_page_v2.dart';
import 'package:picakeep/pages/online_comic/pixiv_comic_page_v2.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';
import 'package:shared_preferences/shared_preferences.dart';

PixivComicInfo _detail({String uid = '42'}) => PixivComicInfo(
      id: '123',
      title: '作品',
      author: '画师',
      authorId: uid,
      coverUrl: '',
      tags: const [],
      description: '',
      pageCount: 2,
      illustType: 0,
      likeCount: 0,
      viewCount: 0,
      width: 100,
      height: 200,
      isOriginal: true,
      createDate: '',
      uploadDate: '',
      userId: uid,
    );

PixivAuthor _author(String name) => PixivAuthor(
      id: '42',
      name: name,
      avatar: '',
      following: 3,
      comment: '画师简介\n第二行\n第三行\n第四行',
    );

PixivComicBrief _work(String id) => PixivComicBrief(
      id: id,
      title: '作品$id',
      cover: '',
      author: '画师',
      tags: const [],
      illustType: 0,
      pageCount: 2,
      width: 100,
      height: 160,
    );

CustomDownloadedItem _download({String? uid, String source = 'pixiv'}) =>
    CustomDownloadedItem(
      downloadedEps: const [0],
      id: 'pixiv123',
      name: '作品',
      subTitle: '画师',
      tags: const [],
      sourceKey: source,
      sourceName: 'Pixiv',
      cover: '',
      comicId: '123',
      authorId: uid,
    );

void main() {
  setUp(CoverMotionPageHost.debugClearPlayedMemory);
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<ComicSource> sources;
  late List<String> settings;
  setUp(() {
    sources = List.of(ComicSource.sources);
    settings = List.of(appdata.settings);
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(key: 'pixiv', name: 'Pixiv'));
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(sources);
    appdata.settings
      ..clear()
      ..addAll(settings);
  });

  test('persisted local UID avoids the network, including managed wrappers',
      () async {
    final record = _download(uid: '42');
    final item = LocalLibraryComicItem(
      itemId: 'local::pixiv123',
      originalId: 'pixiv123',
      type: DownloadType.other,
      name: '作品',
      subTitle: '画师',
      tags: const [],
      sourceDisplayName: 'Pixiv',
      fileSystemPath: '',
      episodeFiles: const {},
      downloadedEps: const [0],
      eps: const ['EP 1'],
      localCoverPath: null,
      localStorageExists: true,
      canDelete: false,
      aliases: const [],
      sourceRowJson: jsonEncode(record.toJson()),
    );
    for (final value in [record, item]) {
      final target = PixivAuthorDestination.fromDownloadedItem(value)!;
      final result =
          await target.resolve(loadDetail: (_) => throw StateError('no HTTP'));
      expect(result.data, '42');
    }
    expect(
        PixivAuthorDestination.fromDownloadedItem(_download(source: 'komiic')),
        isNull);
  });

  test('legacy records query only their exact work, no author-name guess',
      () async {
    final queried = <String>[];
    final destination = PixivAuthorDestination.fromDownloadedItem(_download())!;
    final result = await destination.resolve(loadDetail: (id) async {
      queried.add(id);
      return Res(_detail());
    });
    expect(result.data, '42');
    expect(queried, ['123']);
    final missing =
        await const PixivAuthorDestination(authorId: '画师', comicId: 'folder')
            .resolve(
      loadDetail: (_) => throw StateError('invalid ID must not request'),
    );
    expect(missing.errorMessage, contains('有效作品 ID'));
  });

  test('offline, missing UID and source errors are actionable', () async {
    const destination = PixivAuthorDestination(comicId: '123');
    expect(
        (await destination.resolve(
                loadDetail: (_) async => throw StateError('offline')))
            .errorMessage,
        contains('检查网络'));
    expect(
        (await destination.resolve(
                loadDetail: (_) async => Res(_detail(uid: ''))))
            .errorMessage,
        contains('有效作者 ID'));
    expect(
        (await destination.resolve(
                loadDetail: (_) async => const Res.error('作品已不可用')))
            .errorMessage,
        contains('作品已不可用'));
  });

  testWidgets('online detail exposes author entry with known UID',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
      builder: (context) =>
          const PixivComicPageV2('123').buildCustomSection(context, _detail()),
    ))));
    final link = tester.widget<PixivAuthorLink>(find.byType(PixivAuthorLink));
    expect(link.destination.authorId, '42');
    expect(find.text('打开作者页 · 浏览全部作品'), findsOneWidget);
  });

  testWidgets(
      'local entry prevents duplicate lookups and navigates to resolved UID',
      (tester) async {
    final lookup = Completer<Res<PixivComicInfo>>();
    var requests = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: PixivAuthorLink(
      destination: const PixivAuthorDestination(comicId: '123'),
      compact: true,
      loadDetail: (_) {
        requests++;
        return lookup.future;
      },
      pageBuilder: (uid) =>
          Scaffold(appBar: AppBar(), body: Text('author:$uid')),
    ))));
    await tester.tap(find.text('作者页'));
    await tester.pump();
    await tester.tap(find.text('正在打开'));
    expect(requests, 1);
    lookup.complete(Res(_detail()));
    await tester.pumpAndSettle();
    expect(find.text('author:42'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('作者页'), findsOneWidget);
  });

  testWidgets('failed author lookup stays on detail and allows retry',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: PixivAuthorLink(
      destination: const PixivAuthorDestination(comicId: '123'),
      compact: true,
      loadDetail: (_) async => const Res.error('网络不可用'),
    ))));
    await tester.tap(find.text('作者页'));
    await tester.pumpAndSettle();
    expect(find.text('无法获取作者信息：网络不可用'), findsOneWidget);
    expect(find.text('作者页'), findsOneWidget);
  });

  testWidgets('refresh replaces outstanding first-page and profile requests',
      (tester) async {
    final authors = <Completer<Res<PixivAuthor>>>[];
    final works = <Completer<Res<List<PixivComicBrief>>>>[];
    await tester.pumpWidget(MaterialApp(
        home: PixivAuthorPageV2(
      '42',
      loadAuthor: (_) {
        final c = Completer<Res<PixivAuthor>>();
        authors.add(c);
        return c.future;
      },
      loadWorks: (_, page) {
        expect(page, 1);
        final c = Completer<Res<List<PixivComicBrief>>>();
        works.add(c);
        return c.future;
      },
    )));
    await tester.tap(find.byTooltip('刷新作者页'));
    await tester.pump();
    expect(works, hasLength(2));
    authors[1].complete(Res(_author('新资料')));
    works[1].complete(Res([_work('2')], subData: 1));
    await tester.pumpAndSettle();
    authors[0].complete(Res(_author('旧资料')));
    works[0].complete(Res([_work('1')], subData: 1));
    await tester.pumpAndSettle();
    expect(find.text('新资料'), findsNWidgets(2));
    expect(find.text('旧资料'), findsNothing);
    expect(find.text('作品2'), findsOneWidget);
    expect(find.text('作品1'), findsNothing);
    expect(find.byType(SliverMasonryGrid), findsOneWidget);
  });

  testWidgets('stale next page cannot contaminate refreshed wall',
      (tester) async {
    final stalePage = Completer<Res<List<PixivComicBrief>>>();
    var firstPages = 0;
    var nextPages = 0;
    await tester.pumpWidget(MaterialApp(
        home: PixivAuthorPageV2(
      '42',
      loadAuthor: (_) async => Res(_author('画师')),
      loadWorks: (_, page) async {
        if (page == 2) {
          nextPages++;
          return stalePage.future;
        }
        firstPages++;
        return Res([_work(firstPages == 1 ? '1' : '3')],
            subData: firstPages == 1 ? 2 : 1);
      },
    )));
    await tester.pumpAndSettle();
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -400));
    await tester.pump();
    expect(nextPages, 1);
    await tester.tap(find.byTooltip('刷新作者页'));
    await tester.pumpAndSettle();
    stalePage.complete(Res([_work('2')], subData: 2));
    await tester.pumpAndSettle();
    expect(find.text('作品3'), findsOneWidget);
    expect(find.text('作品2'), findsNothing);
  });

  testWidgets('同作者刷新时旧作品保持终态，新作品入场', (tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    appdata.settings[coverMotionEnabledSettingIndex] = '1';
    appdata.settings[coverMotionWaterfallSettingIndex] = '{}';

    final initialPage = Completer<Res<List<PixivComicBrief>>>();
    var firstPageLoads = 0;
    await tester.pumpWidget(MaterialApp(
      home: PixivAuthorPageV2(
        '42',
        loadAuthor: (_) async => Res(_author('画师')),
        loadWorks: (_, page) async {
          expect(page, 1);
          firstPageLoads++;
          if (firstPageLoads == 1) return initialPage.future;
          return Res([_work('1'), _work('3')], subData: 1);
        },
      ),
    ));
    await tester.pump();
    final hostFinder = find.byType(CoverMotionPageHost);
    final emptyScopeKey =
        tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey;
    initialPage.complete(Res([_work('1'), _work('2')], subData: 1));
    await tester.pumpAndSettle();

    expect(tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey,
        emptyScopeKey,
        reason: '首次空列表变成数据只新增卡片，不应更换播放范围');
    final firstHostState = tester.state<State<CoverMotionPageHost>>(hostFinder);
    final firstEntranceFinder = find.ancestor(
        of: find.text('作品1'), matching: find.byType(CoverMotionEntrance));
    final firstEntranceState =
        tester.state<State<CoverMotionEntrance>>(firstEntranceFinder);
    final firstScopeKey =
        tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey;
    final firstCardEntrance =
        tester.widget<CoverMotionEntrance>(firstEntranceFinder);
    final firstCardScope =
        CoverMotionScope.maybeOf(tester.element(find.text('作品1')))!;
    expect(firstCardScope.playedIds, contains(firstCardEntrance.itemId),
        reason: '首屏完成后应由作品身份写入宿主已播集合');
    double translationFor(String title) {
      final cardText = find.text(title);
      final entrance = find.ancestor(
          of: cardText, matching: find.byType(CoverMotionEntrance));
      if (entrance.evaluate().isEmpty) return 0;
      final transforms = tester.widgetList<Transform>(find.descendant(
          of: entrance.first, matching: find.byType(Transform)));
      for (final transform in transforms) {
        final dy = transform.transform.storage[13];
        if (dy.abs() > .001) return dy;
      }
      return 0;
    }

    expect(find.text('作品1'), findsOneWidget);
    expect(translationFor('作品1'), 0);

    await tester.tap(find.byTooltip('刷新作者页'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(find.text('作品3'), findsOneWidget);
    expect(tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey,
        firstScopeKey,
        reason: '同作者同账号的刷新不应重置作品播放历史');
    expect(tester.state<State<CoverMotionPageHost>>(hostFinder),
        same(firstHostState),
        reason: '刷新期间宿主必须保持挂载');
    final refreshedEntranceFinder = find.ancestor(
        of: find.text('作品1'), matching: find.byType(CoverMotionEntrance));
    expect(tester.state<State<CoverMotionEntrance>>(refreshedEntranceFinder),
        same(firstEntranceState),
        reason: '同一作品卡片状态应由稳定 key 保留');
    final refreshedEntrance =
        tester.widget<CoverMotionEntrance>(refreshedEntranceFinder);
    final refreshedScope =
        CoverMotionScope.maybeOf(tester.element(find.text('作品1')))!;
    expect(refreshedEntrance.itemId, firstCardEntrance.itemId,
        reason: '刷新后的相同作品必须继续使用同一作品 ID');
    expect(refreshedEntrance.variant, firstCardEntrance.variant);
    expect(refreshedEntrance.isList, firstCardEntrance.isList);
    expect(refreshedEntrance.v4Tuning, firstCardEntrance.v4Tuning);
    expect(
        refreshedEntrance.entranceEnabled, firstCardEntrance.entranceEnabled);
    expect(refreshedEntrance.playOnce, firstCardEntrance.playOnce);
    expect(refreshedScope.playedIds, contains(firstCardEntrance.itemId),
        reason: '刷新重建卡片时宿主仍须持有旧作品的已播记录');
    expect(translationFor('作品1'), 0, reason: '已入场且刷新后仍存在的作品不得重播');
    expect(translationFor('作品3'), greaterThan(0),
        reason: '刷新（未滚动，首屏入场窗口仍开）新出现的作品播放入场');
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('作者墙触底续页新增作品不再播整卡入场', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    appdata.settings[coverMotionEnabledSettingIndex] = '1';
    appdata.settings[coverMotionWaterfallSettingIndex] = '{}';

    final nextPage = Completer<Res<List<PixivComicBrief>>>();
    var nextPageRequested = false;
    await tester.pumpWidget(MaterialApp(
      home: PixivAuthorPageV2(
        '42',
        loadAuthor: (_) async => Res(_author('画师')),
        loadWorks: (_, page) async {
          if (page == 1) {
            return Res(List.generate(12, (index) => _work('${index + 1}')),
                subData: 2);
          }
          expect(page, 2);
          nextPageRequested = true;
          return nextPage.future;
        },
      ),
    ));
    await tester.pumpAndSettle();

    final hostFinder = find.byType(CoverMotionPageHost);
    final scopeKey =
        tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey;
    final firstEntrance = tester.widget<CoverMotionEntrance>(find.ancestor(
        of: find.text('作品1'), matching: find.byType(CoverMotionEntrance)));
    final firstItemId = firstEntrance.itemId;
    final scroll = tester
        .widget<CustomScrollView>(find.byType(CustomScrollView))
        .controller!;
    expect(scroll.position.maxScrollExtent, greaterThan(0));

    // 真实触底由用户拖拽触发；先产生一次用户滚动关闭入场窗口，
    // 续页新增作品才会按「滚动后」语义直接终态。
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -20));
    await tester.pump();

    final scrollToEnd = scroll.animateTo(
      scroll.position.maxScrollExtent,
      duration: const Duration(milliseconds: 120),
      curve: Curves.linear,
    );
    for (var frame = 0; frame < 8; frame++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    await scrollToEnd;
    expect(nextPageRequested, isTrue, reason: '真实触底滚动应启动作品续页');

    nextPage.complete(Res([_work('13')], subData: 2));
    await tester.pump();
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    expect(find.text('作品13'), findsOneWidget);
    expect(
        tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey, scopeKey);
    expect(
      CoverMotionScope.maybeOf(tester.element(find.text('作品13')))?.playedIds,
      contains(firstItemId),
      reason: '续页新增作品时宿主必须保留旧卡播放记录',
    );
    double translationFor(String title) {
      final text = find.text(title);
      final entrance =
          find.ancestor(of: text, matching: find.byType(CoverMotionEntrance));
      if (entrance.evaluate().isEmpty) return 0;
      final transforms =
          find.descendant(of: entrance.first, matching: find.byType(Transform));
      for (final transform in tester.widgetList<Transform>(transforms)) {
        final dy = transform.transform.storage[13];
        if (dy.abs() > .001) return dy;
      }
      return 0;
    }

    expect(translationFor('作品13'), closeTo(0, 0.01),
        reason: '首屏入场窗口关闭后，续页新作品不再播整卡入场');
    scroll.jumpTo(0);
    await tester.pump();
    await tester.pump();
    final returnedContext = tester.element(find.text('作品1'));
    final returnedScope = CoverMotionScope.maybeOf(returnedContext)!;
    expect(returnedScope.playedIds, contains(firstItemId));
    expect(
      CoverMotionCardActivity.maybeOf(returnedContext)?.previouslySeen,
      isTrue,
      reason: '离屏后重建的旧卡必须读到自己的已播身份',
    );
    expect(translationFor('作品1'), 0, reason: '返回首屏时旧作品必须保持终态');
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'profile failure does not hide works and layout survives large text',
      (tester) async {
    tester.view.physicalSize = const Size(360, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.8)),
          child: child!),
      home: PixivAuthorPageV2(
        '42',
        loadAuthor: (_) async => const Res.error('暂时离线'),
        loadWorks: (_, page) async => Res([_work('1')], subData: 1),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('作者资料加载失败'), findsOneWidget);
    expect(find.byType(OnlineWaterfallCard), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('column control persists shared density and introduction expands',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData.dark(),
      home: PixivAuthorPageV2(
        '42',
        loadAuthor: (_) async => Res(_author('画师')),
        loadWorks: (_, page) async => Res([_work('1')], subData: 1),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('展开简介'));
    await tester.pumpAndSettle();
    expect(find.text('收起简介'), findsOneWidget);
    final intro = tester.widget<Text>(find.text(_author('画师').comment));
    expect(intro.maxLines, isNull);
    await tester.tap(find.byTooltip('作品列数'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '3 列'));
    await tester.pumpAndSettle();
    expect(appdata.settings[illustWaterfallColumnsSettingIndex], '3');
    expect(find.text('3 列'), findsOneWidget);
    expect(
        tester
            .widget<OnlineWaterfallCard>(find.byType(OnlineWaterfallCard))
            .author,
        isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('changing author ignores the previous author in-flight result',
      (tester) async {
    final old = Completer<Res<List<PixivComicBrief>>>();
    Widget page(String uid) => MaterialApp(
            home: PixivAuthorPageV2(
          uid,
          loadAuthor: (id) async => Res(_author('画师$id')),
          loadWorks: (id, _) async =>
              id == '42' ? await old.future : Res([_work('99')], subData: 1),
        ));
    await tester.pumpWidget(page('42'));
    await tester.pump();
    await tester.pumpWidget(page('99'));
    await tester.pumpAndSettle();
    old.complete(Res([_work('42')], subData: 1));
    await tester.pumpAndSettle();
    expect(find.text('画师99'), findsNWidgets(2));
    expect(find.text('作品99'), findsOneWidget);
    expect(find.text('作品42'), findsNothing);
  });
}
