part of 'download_return_cover_continuity_06_test.dart';

void _registerDownloadReturnMeHost11Cases() {
  group('11 JM 阅读返回：MePage 延迟刷新', () {
    _testDownloadFixture('无宿主冷详情直接返回', (tester) async {
      final (probe, _, _) = await _openJmPair11(tester, withHost: false);
      final library = LocalLibraryManager();
      await _openJmSheet11(probe);
      expect(library.isLoaded, isFalse, reason: '进入详情前推荐目录必须为冷');
      final detail = await _enterJmDetail11(probe);
      await _returnJm11(probe, detail, '冷详情直接返回');
      expect(ModalRoute.of(_page11.evaluate().single)!.isCurrent, isTrue);
    });

    _testDownloadFixture('真实 MePage 宿主，历史更新且关闭原弹层保持暖图', (tester) async {
      final (probe, host, historyLabel) =
          await _openJmPair11(tester, withHost: true);
      final history = HistoryManager();
      expect(history.getRecent(), isEmpty);
      final sheet = await _openJmSheet11(probe);
      await tester.tap(find
          .descendant(of: _sheet11, matching: find.text('阅读'))
          .hitTestable());
      final reader = find.byType(ComicReadingPage, skipOffstage: false);
      await _wait11(
          tester,
          () =>
              _routeReady11(reader) &&
              _in11(reader, RawImage)
                  .evaluate()
                  .any((e) => (e.renderObject as RenderImage).image != null),
          () => '未进入出图的本地 JM reader');
      final reading = tester.widget<ComicReadingPage>(reader);
      expect(reading.readingData.title, 'Alpha');
      expect(reading.readingData.sourceKey, 'jm');
      final target = reading.history?.target;
      expect(target, isNotNull);
      await _returnJm11(probe, reader, 'reader 返回原弹层');
      expect(App.isReadingActive.value, isFalse);
      expect(ModalRoute.of(_sheet11.evaluate().single), same(sheet));
      expect(sheet.isCurrent, isTrue);
      expect(host, findsOneWidget);

      // 在原弹层上逐帧跨过旧的 1.5 秒刷新窗口，不用大步跳过中间画面。
      final window = _Window11('原弹层内等待历史更新', probe.ids);
      for (var i = 0; i < 100; i++) {
        await probe.frame(window, 'reader 退出后 $i');
      }
      probe.finish(window);
      final recent = history.getRecent().single;
      // 首屏的续读页按 0 存储；maxPage 来自已加载的 reader。
      expect((recent.target, recent.title, recent.page, recent.maxPage),
          (target, 'Alpha', 0, 1));
      expect(historyLabel(1), findsOneWidget, reason: '后台挂载的 MePage 应刷新历史预览');
      await _returnJm11(probe, _sheet11, '跨过延迟点后关闭原弹层');
      expect(ModalRoute.of(_page11.evaluate().single)!.isCurrent, isTrue);
    });

    _testDownloadFixture('旧 MePage 退出后新实例仍收到历史通知', (tester) async {
      const oldKey = ValueKey('old-me');
      const newKey = ValueKey('new-me');
      final history = HistoryManager();
      final count = history.getRecentWithTotal().total;
      Finder countIn(Key key, int total) => find.descendant(
          of: find.byKey(key), matching: find.text('历史记录($total)'));
      Future<void> mount({required bool old, required bool current}) =>
          tester.pumpWidget(MaterialApp(
            home: Scaffold(
              body: Stack(children: [
                if (old) const MePage(key: oldKey),
                if (current) const MePage(key: newKey),
              ]),
            ),
          ));
      await mount(old: true, current: false);
      await _wait11(tester, () => countIn(oldKey, count).evaluate().isNotEmpty,
          () => '旧实例未加载历史');
      await mount(old: true, current: true);
      expect(find.byKey(oldKey), findsOneWidget);
      final newState = tester.state(find.byKey(newKey));
      await mount(old: false, current: true);
      expect(find.byKey(oldKey), findsNothing);
      expect(tester.state(find.byKey(newKey)), same(newState));
      expect(countIn(newKey, count), findsOneWidget);

      final item = History(HistoryType.jmComic, DateTime.now(), 'Beta', '', '',
          1, 1, 'local_download::current_download::jm1002', const {1}, 2);
      await history.addHistory(item);
      expect(countIn(newKey, count), findsOneWidget);
      await history.saveReadHistory(item);
      await _wait11(
          tester,
          () => countIn(newKey, count + 1).evaluate().isNotEmpty,
          () => '销毁旧实例后，新实例未收到阅读历史通知');
    });
  });
}

bool _routeReady11(Finder finder) {
  final element = finder.evaluate().singleOrNull;
  return element != null &&
      ModalRoute.of(element)?.animation?.status == AnimationStatus.completed;
}

Future<(_Probe11, Finder, Finder Function(int))> _openJmPair11(
    WidgetTester tester,
    {required bool withHost}) async {
  appdata.settings[44] = '0,1.0';
  appdata.settings[26] = '11';
  final boundary = GlobalKey();
  await _mountDownloadFixture(tester, boundary, withMeHost: withHost);
  final host = find.byType(MePage, skipOffstage: false);
  Finder historyLabel(int total) => find.descendant(
      of: host,
      matching: find.text('历史记录($total)', skipOffstage: false),
      skipOffstage: false);
  if (withHost) {
    // 区分宿主初次目录计数与 reader 写历史后原本安排的延迟刷新。
    await tester.pump(const Duration(milliseconds: 1800));
    await _wait11(
        tester,
        () =>
            LocalLibraryManager().isLoaded &&
            historyLabel(0).evaluate().isNotEmpty,
        () => 'MePage 初始状态未完成');
    await tester.tap(find.text('已下载').hitTestable());
  }
  expect(host, withHost ? findsOneWidget : findsNothing);
  final probe = await _warmJmPair11(tester, boundary, 'host=$withHost');
  return (probe, host, historyLabel);
}

Future<_Probe11> _warmJmPair11(
    WidgetTester tester, GlobalKey boundary, String label) async {
  final slots = <_Slot11>[];
  await _wait11(tester, () {
    if (!_routeReady11(_page11) || _viewport11.evaluate().length != 1) {
      return false;
    }
    final items = StateController.find<DownloadPageLogic>().baseComics;
    slots.clear();
    for (final title in ['Alpha', 'Beta']) {
      final item = items.where((item) => item.name == title).singleOrNull;
      if (item is! LocalLibraryComicItem ||
          !item.isManagedDownloadItem ||
          !item.originalId.startsWith('jm')) {
        return false;
      }
      final rect = _Probe11.freezeSlot(_viewport11, item.id);
      if (rect == null) return false;
      slots.add(_Slot11(item.id, rect, _colors[title]!));
    }
    return true;
  }, () => '两张真实 JM 卡未同时出帧');
  expect(_offset11(), 0);
  expect(slots.first.inner.left, closeTo(slots.last.inner.left, 1));
  expect(slots.first.inner.bottom, lessThan(slots.last.inner.top));
  final probe = _Probe11(tester, boundary, _viewport11, slots,
      occluders: _downloadOccluders11,
      barriers: _masks11,
      listPosition: _offset11,
      contextLabel: '400×800 DPR1 单列详细 初始滚动位置 $label');
  await tester.pumpAndSettle(_step11);
  final warm = await probe.capture('动作前');
  expect(warm, hasLength(2));
  expect(warm.every((sample) => sample.verified), isTrue,
      reason: probe._report());
  return probe;
}

Future<ModalRoute<dynamic>> _openJmSheet11(_Probe11 probe) async {
  final tester = probe.tester;
  await tester.tap(_card11(probe.slots.first.id).hitTestable());
  await _wait11(tester, () => _routeReady11(_sheet11), () => 'JM 弹层未打开');
  final route = ModalRoute.of(_sheet11.evaluate().single)!;
  expect(route.isCurrent, isTrue);
  return route;
}

Future<Finder> _enterJmDetail11(_Probe11 probe) async {
  final tester = probe.tester;
  await tester.tap(find.text('查看详情').hitTestable());
  final detail = find.byType(LocalComicDetailPage, skipOffstage: false);
  await _wait11(
      tester,
      () => _routeReady11(detail) && LocalLibraryManager().isLoaded,
      () => '详情或推荐目录未就绪');
  expect(_sheet11, findsNothing);
  expect(find.byType(ComicReadingPage), findsNothing);
  return detail;
}

Future<_Window11> _returnJm11(
    _Probe11 probe, Finder leaving, String label) async {
  final window = _Window11(label, probe.ids);
  CoverObservation.beginAction(label);
  await _frameworkBack11(probe.tester);
  await _finishRoute11(probe, window, leaving, '返回后');
  return window;
}
