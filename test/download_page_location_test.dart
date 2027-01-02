import 'package:picakeep/tools/tags_translation.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:picakeep/base.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_highlight.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/pages/download_page.dart';
import 'package:picakeep/pages/search_location.dart';

void main() {
  late Directory temp;
  late List<DownloadedItem> books;
  late String originalLayout;

  setUp(() {
    originalLayout = appdata.settings[44];
    temp = Directory.systemTemp.createTempSync('pk129_');
    final cover = File('${temp.path}/cover.png')
      ..writeAsBytesSync(image.encodePng(image.Image(width: 3, height: 2)));
    books = List.generate(
        140,
        (i) => CustomDownloadedItem(
              downloadedEps: const [1],
              id: 'jm$i',
              name: '作品 $i',
              subTitle: '作者',
              tags: const [],
              sourceKey: 'jm',
              sourceName: 'JM',
              cover: cover.path,
              comicId: '$i',
            ));
  });

  tearDown(() {
    appdata.settings[44] = originalLayout;
    temp.deleteSync(recursive: true);
  });

  DownloadPageLogic seed() {
    final logic = StateController.find<DownloadPageLogic>();
    logic
      ..baseComics = books
      ..comics = books.toList()
      ..loading = false
      ..selected = List.filled(books.length, false)
      ..update();
    return logic;
  }

  Future<void> settleScroll(WidgetTester tester) async {
    for (var i = 0; i < 14; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  for (final setting in ['0,1.0', '1,1.2']) {
    testWidgets('已下载 $setting 按稳定 id 滚到未构建的网格卡片，跳过失效项，不因重建重复定位',
        (tester) async {
      appdata.settings[44] = setting;
      final session = SearchLocationSession(const [
        SearchLocationTarget.download('jm128'),
        SearchLocationTarget.download('deleted'),
        SearchLocationTarget.download('jm2'),
      ]);
      final missing = <int>[];
      session.onMissing = () => missing.add(session.length);
      await tester.pumpWidget(MaterialApp(
          home: ListenableBuilder(
        listenable: session,
        builder: (context, _) => DownloadPage(location: session),
      )));
      await tester.pump();
      final logic = seed();
      await tester.pump();
      Finder card(int i) => find.byKey(ValueKey('download-card-jm$i'));
      expect(card(128), findsNothing);
      session.step(1);
      await settleScroll(tester);
      expect(session.busy, isFalse);
      expect(card(128).hitTestable(), findsOneWidget);
      final highlights = tester.widget<OperationQueueItemHighlight>(
          find.ancestor(
              of: card(128),
              matching: find.byType(OperationQueueItemHighlight)));
      expect(highlights.controller.activeKey, 'jm128');
      final token = highlights.controller.token;
      logic.update();
      await settleScroll(tester);
      expect(highlights.controller.token, token);
      session.step(1);
      await settleScroll(tester);
      expect(missing, [2]);
      expect(session.current.downloadId, 'jm2');
      expect(highlights.controller.activeKey, 'jm2');
      expect(card(2).hitTestable(), findsOneWidget);
      expect(find.byType(SearchLocationNavigation), findsOneWidget);
      logic
        ..selecting = true
        ..selectedNum = 1;
      logic.selected[2] = true;
      logic.update();
      await tester.pump();
      expect(find.byType(SearchLocationLauncher), findsNothing);
      expect(find.byType(SearchLocationNavigation), findsNothing);
      expect(
          find.byKey(const ValueKey('download-favorite-fab')), findsOneWidget);
      logic.exitSelection();
      await tester.pump();
      expect(find.byType(SearchLocationNavigation), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      session.dispose();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('内嵌搜索仅在有搜索词时可定位，按结果顺序打开独立页面并原样返回', (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: DownloadPage(forceLocal: true)));
    await tester.pump();
    final original = seed();
    original
      ..selecting = true
      ..selectedNum = 2;
    original.selected[5] = true;
    original.selected[2] = true;
    original.update();
    await tester.pump();
    expect(find.byType(SearchLocationLauncher), findsNothing);
    original
      ..searchMode = true
      ..keyword = '作品'
      ..update();
    await tester.pump();
    final launcher = tester
        .widget<SearchLocationLauncher>(find.byType(SearchLocationLauncher));
    expect(launcher.downloadIds, ['jm2', 'jm5']);
    expect(find.byKey(const ValueKey('download-favorite-fab')), findsOneWidget);
    final scroll =
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    scroll.jumpTo(480);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pump();
    final target = seed();
    expect(target, isNot(same(original)));
    expect(target.searchMode, isFalse);
    tagTranslationChanges.value++;
    await tester.pump();
    await settleScroll(tester);
    expect(find.byType(SearchLocationNavigation), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settleScroll(tester);
    expect(StateController.find<DownloadPageLogic>(), same(original));
    expect(original.keyword, '作品');
    expect(original.selectedNum, 2);
    expect(original.selected[5], isTrue);
    expect(original.selected[2], isTrue);
    expect(scroll.pixels, 480);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：减弱动画下滚动到位不闪烁，且远程根页隐藏定位按钮', (tester) async {
    final session = SearchLocationSession(const [
      SearchLocationTarget.download('jm120'),
    ]);
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: ListenableBuilder(
          listenable: session,
          builder: (context, _) => DownloadPage(location: session),
        ),
      ),
    ));
    await tester.pump();
    seed();
    await tester.pump();
    session.step(1);
    await settleScroll(tester);
    final card = find.byKey(const ValueKey('download-card-jm120'));
    expect(card.hitTestable(), findsOneWidget);
    final highlight = tester.widget<OperationQueueItemHighlight>(
      find.ancestor(
        of: card,
        matching: find.byType(OperationQueueItemHighlight),
      ),
    );
    expect(highlight.controller.activeKey, isNull);
    session.dispose();

    await tester.pumpWidget(
        const MaterialApp(home: DownloadPage(remoteRootId: 'r1')));
    await tester.pump();
    final remote = seed();
    remote
      ..searchMode = true
      ..keyword = '作品'
      ..selecting = true
      ..selectedNum = 1;
    remote.selected[0] = true;
    remote.update();
    await tester.pump();
    expect(find.byType(SearchLocationLauncher), findsNothing);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：单条定位到位后延迟 250ms 闪烁，问号按钮可重新滚动并重闪',
      (tester) async {
    final session = SearchLocationSession(const [
      SearchLocationTarget.download('jm120'),
    ]);
    await tester.pumpWidget(MaterialApp(
      home: DownloadPage(location: session),
    ));
    await tester.pump();
    final logic = seed();
    await tester.pump();
    session.step(1);
    final card = find.byKey(const ValueKey('download-card-jm120'));
    // 等到卡片滚入可视区，但立即在缓冲期内断言尚未开始闪烁。
    for (var i = 0; i < 20 && card.hitTestable().evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(card.hitTestable(), findsOneWidget);
    final highlight = tester.widget<OperationQueueItemHighlight>(
      find.ancestor(
        of: card,
        matching: find.byType(OperationQueueItemHighlight),
      ),
    );
    expect(highlight.controller.activeKey, isNull);
    expect(session.busy, isTrue);

    // 再推进过 250ms 延迟，开始闪烁。
    await tester.pump(const Duration(milliseconds: 260));
    expect(session.busy, isFalse);
    expect(highlight.controller.activeKey, 'jm120');
    final firstToken = highlight.controller.token;

    // 问号小按钮仅在单条且非多选态显示；滑走后点击可重新定位并重闪。
    final relocateFab =
        find.byKey(const ValueKey('search-location-relocate-fab'));
    expect(relocateFab, findsOneWidget);
    final scroll =
        tester.state<ScrollableState>(find.byType(Scrollable).first).position;
    scroll.jumpTo(0);
    await tester.pump();
    expect(card, findsNothing);

    await tester.tap(relocateFab);
    await settleScroll(tester);
    expect(session.busy, isFalse);
    expect(card.hitTestable(), findsOneWidget);
    expect(highlight.controller.token, greaterThan(firstToken));

    // 多选态隐藏问号按钮，内嵌搜索态也隐藏。
    logic
      ..selecting = true
      ..selectedNum = 1;
    logic.selected[0] = true;
    logic.update();
    await tester.pump();
    expect(relocateFab, findsNothing);

    // 在 250ms 延迟中途销毁页面不应留下挂起定时器。
    logic.exitSelection();
    await tester.pump();
    await tester.tap(relocateFab);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpWidget(const SizedBox());
    session.dispose();
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：搜索多选期间本地数据广播不清空选择，嵌套定位返回栈隔离外层 n/N',
      (tester) async {
    await tester
        .pumpWidget(const MaterialApp(home: DownloadPage(forceLocal: true)));
    await tester.pump();
    final logicA = seed();
    logicA
      ..searchMode = true
      ..keyword = '作品'
      ..selecting = true
      ..selectedNum = 2;
    logicA.selected[2] = true;
    logicA.selected[5] = true;
    logicA.update();
    await tester.pump();
    App.localDataVersion.value++;
    await tester.pump();
    expect(logicA.selectedNum, 2);
    expect(logicA.selected[2], isTrue);
    expect(logicA.selected[5], isTrue);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pump();
    final logicB = seed();
    expect(logicB, isNot(same(logicA)));
    await settleScroll(tester);
    expect(find.text('1/2'), findsOneWidget);

    logicB
      ..searchMode = true
      ..keyword = '作品'
      ..selecting = true
      ..selectedNum = 2;
    logicB.selected[10] = true;
    logicB.selected[12] = true;
    logicB.update();
    await tester.pump();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down).last);
    await tester.pump();
    final logicC = seed();
    expect(logicC, isNot(same(logicB)));
    await settleScroll(tester);
    expect(find.text('1/2'), findsOneWidget);
    expect(
        tester.widget<DownloadPage>(find.byType(DownloadPage)).location!.current.downloadId,
        'jm10');

    // C → B（B 保留搜索与多选）
    await tester.binding.handlePopRoute();
    await settleScroll(tester);
    expect(StateController.find<DownloadPageLogic>(), same(logicB));
    expect(logicB.keyword, '作品');
    expect(logicB.selectedNum, 2);

    // 退出 B 的多选与搜索后再返回 A（A 保留搜索、多选与 1/2）。
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(logicB.selecting, isFalse);
    await tester.binding.handlePopRoute();
    await settleScroll(tester);
    expect(StateController.find<DownloadPageLogic>(), same(logicA));
    expect(logicA.keyword, '作品');
    expect(logicA.selectedNum, 2);
    expect(find.text('1/2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });
}
