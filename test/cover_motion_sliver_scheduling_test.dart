import 'package:flutter/material.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';

const _scrollKey = ValueKey<String>('motion-masonry-scroll');

Widget _page({
  int count = 48,
  int listRevision = 0,
  bool reduceMotion = false,
  Object itemScopeKey = 'pixiv-account-folder',
}) =>
    MediaQuery(
      data: MediaQueryData(disableAnimations: reduceMotion),
      child: MaterialApp(
        home: Scaffold(
          appBar: AppBar(title: const Text('网络收藏')),
          body: CoverMotionPageHost(
            settings: CoverMotionSettings.defaults,
            itemScopeKey: itemScopeKey,
            child: CustomScrollView(
              key: _scrollKey,
              physics: const ClampingScrollPhysics(),
              cacheExtent: 260,
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(2, 4, 2, 80),
                  sliver: KeyedSubtree(
                    key: ValueKey<int>(listRevision),
                    child: SliverMasonryGrid.count(
                      crossAxisCount: 2,
                      childCount: count,
                      itemBuilder: (context, index) => CoverMotionEntrance(
                        itemId: 'pixiv-work-$index',
                        isList: false,
                        entranceMotionOnly: true,
                        child: SizedBox(
                          key: ValueKey<String>('motion-card-$index'),
                          height: _cardHeight(index),
                          width: double.infinity,
                          child: ColoredBox(
                            color: Colors
                                .primaries[index % Colors.primaries.length],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

Widget _prefetchedPage() => MediaQuery(
      data: const MediaQueryData(),
      child: MaterialApp(
        home: Scaffold(
          appBar: AppBar(title: const Text('网络收藏')),
          body: const CoverMotionPageHost(
            settings: CoverMotionSettings.defaults,
            itemScopeKey: 'pixiv-account-folder',
            child: SingleChildScrollView(
              key: _scrollKey,
              physics: ClampingScrollPhysics(),
              child: Column(
                children: [
                  SizedBox(height: 720),
                  CoverMotionEntrance(
                    itemId: 'pixiv-prefetched-work',
                    isList: false,
                    entranceMotionOnly: true,
                    child: SizedBox(
                      key: ValueKey<String>('motion-prefetched-card'),
                      height: 230,
                      width: double.infinity,
                      child: ColoredBox(color: Colors.indigo),
                    ),
                  ),
                  SizedBox(height: 800),
                ],
              ),
            ),
          ),
        ),
      ),
    );

double _cardHeight(int index) => switch (index % 6) {
      0 => 230,
      1 => 92,
      2 => 156,
      3 => 280,
      4 => 112,
      _ => 188,
    };

Finder _card(int index) => find.byKey(ValueKey<String>('motion-card-$index'));

double _translationY(WidgetTester tester, Finder card) {
  for (final transform in tester.widgetList<Transform>(
      find.ancestor(of: card, matching: find.byType(Transform)))) {
    final offset = transform.transform.storage[13];
    if (offset.abs() > 0.001) return offset;
  }
  return 0;
}

double _opacity(WidgetTester tester, Finder card) {
  final opacity = find.ancestor(of: card, matching: find.byType(Opacity));
  return opacity.evaluate().isEmpty
      ? 1
      : tester.widget<Opacity>(opacity.first).opacity;
}

Rect _layoutRect(WidgetTester tester, Finder card) {
  final entrance = find
      .ancestor(
        of: card,
        matching: find.byType(CoverMotionEntrance),
      )
      .first;
  final box = tester.renderObject<RenderBox>(entrance);
  return box.localToGlobal(Offset.zero) & box.size;
}

bool _isInViewport(WidgetTester tester, Finder card) {
  if (card.evaluate().isEmpty) return false;
  return _layoutRect(tester, card)
      .overlaps(tester.getRect(find.byKey(_scrollKey)));
}

bool _hasMotionViewportOverlap(WidgetTester tester, Finder card) {
  if (card.evaluate().isEmpty) return false;
  final overlap = _layoutRect(tester, card)
      .intersect(tester.getRect(find.byKey(_scrollKey)));
  return overlap.height > 2 && overlap.width > 2;
}

Rect _paintedRect(WidgetTester tester, Finder card) => tester.getRect(card);

List<int> _visibleIndices(WidgetTester tester, int count) => [
      for (var index = 0; index < count; index++)
        if (_isInViewport(tester, _card(index))) index,
    ];

void main() {
  setUp(CoverMotionPageHost.debugClearPlayedMemory);
  testWidgets('真实 Masonry：首屏 V4 错峰完成，滚动新卡不再入场', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_page());
    await tester.pump();
    final initiallyVisibleIndices = _visibleIndices(tester, 48).toSet();
    expect(initiallyVisibleIndices.intersection({0, 1, 2, 3}), isNotEmpty);
    final initialScope =
        tester.widget<CoverMotionScope>(find.byType(CoverMotionScope));
    expect(initialScope.playedIds, contains('pixiv-work-0'));
    expect(_translationY(tester, _card(0)), greaterThan(0),
        reason: '首屏瀑布流卡片加入初始 V4 错峰波');
    await tester.pumpAndSettle();
    expect(_translationY(tester, _card(0)), 0,
        reason: '首屏 V4 错峰完成后卡片保持终态');

    await tester.drag(find.byKey(_scrollKey), const Offset(0, -250));
    await tester.pump();
    final firstBurst = _visibleIndices(tester, 48)
        .where((index) =>
            index >= 4 && !initiallyVisibleIndices.contains(index))
        .toList(growable: false);
    expect(firstBurst.length, greaterThanOrEqualTo(2));
    expect(firstBurst.map((index) => _opacity(tester, _card(index))),
        everyElement(1));

    await tester.pump(const Duration(milliseconds: 560));
    final scope =
        tester.widget<CoverMotionScope>(find.byType(CoverMotionScope));
    for (final index in firstBurst) {
      expect(
        _translationY(tester, _card(index)),
        closeTo(0, 0.01),
        reason: 'index=$index layout=${_layoutRect(tester, _card(index))} '
            'painted=${_paintedRect(tester, _card(index))} '
            'hostPlayed=${scope.playedIds.contains('pixiv-work-$index')} '
            'coordinatorPlayed=${scope.entranceCoordinator?.isPlayed('pixiv-work-$index')} '
            'wave=${scope.entranceCoordinator?.wave?.value} '
            'duration=${scope.entranceCoordinator?.waveDuration.inMilliseconds} '
            'active=${scope.entranceCoordinator?.isWaveAnimating}',
      );
      expect(_opacity(tester, _card(index)), 1);
    }

    final returnedIndex = firstBurst.first;
    await tester.drag(find.byKey(_scrollKey), const Offset(0, -1500));
    await tester.pumpAndSettle();
    await tester.drag(find.byKey(_scrollKey), const Offset(0, 1450));
    await tester.pumpAndSettle();
    expect(_isInViewport(tester, _card(returnedIndex)), isTrue);
    expect(_translationY(tester, _card(returnedIndex)), 0,
        reason: '同一 host 生命周期内滚出再回来不应重复入场; '
            'hostPlayed=${scope.playedIds.contains('pixiv-work-$returnedIndex')} '
            'coordinatorPlayed=${scope.entranceCoordinator?.isPlayed('pixiv-work-$returnedIndex')}');

    await tester.pumpWidget(_page(listRevision: 1));
    await tester.pumpAndSettle();
    final refreshedScope =
        tester.widget<CoverMotionScope>(find.byType(CoverMotionScope));
    expect(refreshedScope.playedIds, contains('pixiv-work-$returnedIndex'),
        reason: '刷新或无关 provider 更新重建列表时沿用同一宿主记录');
    expect(_translationY(tester, _card(returnedIndex)), 0,
        reason: '列表子树重建后已入场作品保持终态');
    expect(tester.takeException(), isNull);
  });

  testWidgets('错峰等待中销毁的已可见卡片滚回后不重播', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_page());
    await tester.pump();
    await tester.drag(find.byKey(_scrollKey), const Offset(0, -250));
    await tester.pump();

    final scope =
        tester.widget<CoverMotionScope>(find.byType(CoverMotionScope));
    final waitingIndices = _visibleIndices(tester, 48)
        .where((index) =>
            index >= 4 &&
            _hasMotionViewportOverlap(tester, _card(index)) &&
            _translationY(tester, _card(index)) >= 39.99)
        .toList(growable: false);
    expect(waitingIndices, isNotEmpty,
        reason: '先确认目标卡已进入 viewport 且仍在共享 V4 错峰等待');
    final targetIndex = waitingIndices.last;
    final targetId = 'pixiv-work-$targetIndex';
    expect(scope.playedIds, contains(targetId), reason: '可见卡取得共享错峰资格时即记入已播集合');

    await tester.drag(find.byKey(_scrollKey), const Offset(0, -1400));
    await tester.pump();
    expect(_card(targetIndex), findsNothing, reason: '目标需离开 sliver/cache 并销毁');
    await tester.pump(const Duration(milliseconds: 800));

    await tester.drag(find.byKey(_scrollKey), const Offset(0, 1400));
    await tester.pump();
    expect(_isInViewport(tester, _card(targetIndex)), isTrue);
    await tester.pump(const Duration(milliseconds: 16));
    expect(_translationY(tester, _card(targetIndex)), 0,
        reason: '首次可见并已取得入场资格后即使延迟期间销毁，回挂也应终态；'
            'id=$targetId played=${scope.playedIds.contains(targetId)}');
    expect(tester.takeException(), isNull);
  });

  testWidgets('仅预布局但未进入 viewport 的卡片首次可见仍播放入场', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_prefetchedPage());
    await tester.pump();
    // 首屏入场窗口约 300ms；等窗口关闭后再让预布局卡首次进入视口，验证不再入场。
    await tester.pump(const Duration(milliseconds: 400));

    final scope =
        tester.widget<CoverMotionScope>(find.byType(CoverMotionScope));
    final prefetchedCard =
        find.byKey(const ValueKey<String>('motion-prefetched-card'));
    const prefetchedId = 'pixiv-prefetched-work';
    expect(prefetchedCard, findsOneWidget);
    expect(_hasMotionViewportOverlap(tester, prefetchedCard), isFalse);
    expect(scope.playedIds, isNot(contains(prefetchedId)));

    final initialRect = _layoutRect(tester, prefetchedCard);
    final viewport = tester.getRect(find.byKey(_scrollKey));
    final distance = (initialRect.top - viewport.bottom + 4).clamp(1, 1000);
    await tester.drag(
      find.byKey(_scrollKey),
      Offset(0, -distance.toDouble()),
    );
    await tester.pump();
    expect(_hasMotionViewportOverlap(tester, prefetchedCard), isTrue);
    expect(scope.playedIds, contains(prefetchedId));
    await tester.pump(const Duration(milliseconds: 120));
    expect(_translationY(tester, prefetchedCard), closeTo(0, 0.01),
        reason: '首屏入场窗口关闭后，未入屏的预布局卡首次进入视口也不再播整卡入场');
    expect(tester.takeException(), isNull);
  });

  testWidgets('分页追加后旧卡保持终态且新卡不再播整卡入场', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_page(count: 8));
    await tester.pumpAndSettle();
    final oldCard = _card(0);
    expect(_isInViewport(tester, oldCard), isTrue);
    expect(_translationY(tester, oldCard), 0);

    // 真实分页由滚动触发；先产生一次用户滚动关闭入场窗口。
    await tester.drag(find.byKey(_scrollKey), const Offset(0, -10));
    await tester.pump();

    await tester.pumpWidget(_page(count: 24));
    await tester.pump();
    expect(_translationY(tester, oldCard), 0,
        reason: '分页追加维持原有 host 与已播身份');

    final newCard = _card(8);
    final initialRect = _layoutRect(tester, newCard);
    final viewport = tester.getRect(find.byKey(_scrollKey));
    final distance = (initialRect.top - viewport.bottom + 4).clamp(1, 1000);
    await tester.drag(
      find.byKey(_scrollKey),
      Offset(0, -distance.toDouble()),
    );
    await tester.pump();

    expect(_hasMotionViewportOverlap(tester, newCard), isTrue);
    await tester.pump(const Duration(milliseconds: 120));
    expect(_translationY(tester, newCard), 0,
        reason: '首屏入场窗口关闭后，分页新卡不再播整卡入场');
    expect(_opacity(tester, newCard), 1);
    expect(_translationY(tester, oldCard), 0,
        reason: '新旧卡同屏时已显示旧卡仍保持终态');
    expect(tester.takeException(), isNull);
  });

  testWidgets('快速滚动停止后新可见卡不再播整卡入场，减弱动画保持终态', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(_page());
    await tester.pump();
    await tester.drag(find.byKey(_scrollKey), const Offset(0, -1150));
    await tester.pump();
    final duringScroll = _visibleIndices(tester, 48);
    expect(duringScroll, isNotEmpty);
    expect(duringScroll.map((index) => _opacity(tester, _card(index))),
        everyElement(1));
    await tester.pumpAndSettle();
    final stoppedVisible = _visibleIndices(tester, 48);
    expect(stoppedVisible, isNotEmpty);
    final scope =
        tester.widget<CoverMotionScope>(find.byType(CoverMotionScope));
    for (final index in stoppedVisible) {
      expect(
        _translationY(tester, _card(index)),
        closeTo(0, 0.01),
        reason: 'index=$index wave=${scope.entranceCoordinator?.wave?.value} '
            'duration=${scope.entranceCoordinator?.waveDuration.inMilliseconds} '
            'active=${scope.entranceCoordinator?.isWaveAnimating}',
      );
    }

    await tester.pumpWidget(_page(reduceMotion: true));
    await tester.pump();
    await tester.drag(find.byKey(_scrollKey), const Offset(0, -500));
    await tester.pump();
    final reducedVisible = _visibleIndices(tester, 48);
    expect(reducedVisible, isNotEmpty);
    for (final index in reducedVisible) {
      expect(_translationY(tester, _card(index)), 0);
      expect(_opacity(tester, _card(index)), 1);
    }
    expect(tester.takeException(), isNull);
  });
}
