import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/components/scrollable_list/scrollable_positioned_list.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/image_disk_quota_fixture.dart';

Future<void> _pumpFrames(WidgetTester tester, [int count = 16]) async {
  for (var i = 0; i < count; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(tester.takeException(), isNull);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final previous = appdata;
  final previousQuota = ImageDiskQuota.overrideForTesting;
  late Directory directory;
  late ImageDiskQuota quota;
  var caseSequence = 0;

  Future<void> clearCaseFiles() async {
    final root = p.normalize(directory.absolute.path);
    await for (final entry in directory.list(followLinks: false)) {
      final target = p.normalize(entry.absolute.path);
      if (!p.isWithin(root, target)) {
        throw StateError('Anchor fixture cleanup escaped its owned directory');
      }
      await entry.delete(recursive: entry is Directory);
    }
  }

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('ai_073_anchor_');
    // App.dataPath is late final. Keep one authoritative temporary root for
    // this suite; per-case conversations and quota state are cleared below.
    App.dataPath = directory.path;
  });
  setUp(() async {
    await clearCaseFiles();
    final cache = Directory(p.join(directory.path, 'case_${caseSequence++}'));
    await cache.create();
    quota = installTaskDiskQuota(() => [cache.path]);
    SharedPreferences.setMockInitialValues({});
    appdata = Appdata();
  });
  tearDown(() async {
    await quota.drain();
    expect(quota.pendingOperations, 0);
    expect(quota.pendingCount, 0);
    ImageDiskQuota.overrideForTesting = previousQuota;
    appdata = previous;
    await clearCaseFiles();
  });
  tearDownAll(() async {
    ImageDiskQuota.overrideForTesting = previousQuota;
    appdata = previous;
    final root = p.normalize(directory.absolute.path);
    if (!p.isWithin(p.normalize(Directory.systemTemp.absolute.path), root)) {
      throw StateError(
          'Anchor fixture root is outside the temporary directory');
    }
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  for (final count in [20, 200, 2000]) {
    testWidgets(
        'actual NaviPane $count history starts at latest without mounting prefix',
        (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final id = '073-anchor-$count';
      final ctrl = AiConversationController.restoreForTesting({
        'id': id,
        'title': id,
        'version': 2,
        'displayMessages': List.generate(
            count,
            (i) => (i.isEven
                    ? AiChatMessage.user('问题 $i 原有消息不能删去')
                    : AiChatMessage.assistant(
                        '回答 $i ${List.filled(i == count - 1 ? 100 : 8, '完整正文与长末条布局').join(' ')}'))
                .toJson()),
        'history': [],
      });
      AiConversationRegistry.instance.cacheForTesting(ctrl);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        var settled = false;
        Object? error;
        unawaited(AiConversationRegistry.instance
            .removeAndSettle(id)
            .then((_) => settled = true, onError: (Object e) {
          error = e;
          settled = true;
        }));
        for (var i = 0; i < 120 && !settled; i++) {
          await _pumpFrames(tester, 1);
        }
        expect(error, isNull);
        expect(settled, isTrue);
        await tester.runAsync(() => quota.drain());
      });
      await tester.runAsync(() => AiConversationStore.saveLastActiveId(id));
      final built = <int>{};
      final observer = NaviObserver();
      await tester.pumpWidget(MaterialApp(
        navigatorObservers: [observer],
        home: NaviPane(
          initialPage: 1,
          observer: observer,
          paneActions: const [],
          paneItems: [
            PaneItemEntry(
                label: '我',
                icon: Icons.person_outline,
                activeIcon: Icons.person),
            PaneItemEntry(
                label: 'AI',
                icon: Icons.smart_toy_outlined,
                activeIcon: Icons.smart_toy),
            PaneItemEntry(
                label: '收藏', icon: Icons.star_outline, activeIcon: Icons.star),
            PaneItemEntry(
                label: '探索',
                icon: Icons.explore_outlined,
                activeIcon: Icons.explore),
          ],
          pageBuilder: (index) => index == 1
              ? AiChatPage(onMessageItemBuiltForTesting: built.add)
              : const ColoredBox(color: Colors.grey),
        ),
      ));
      Future<void> verifyFirstVisibleTick() async {
        for (var frame = 0; frame < 120; frame++) {
          await _pumpFrames(tester, 1);
          final listFinder = find.byType(ScrollablePositionedList);
          if (listFinder.evaluate().isEmpty) continue;
          final opacity = tester.widget<Opacity>(find
              .ancestor(of: listFinder, matching: find.byType(Opacity))
              .first);
          if (opacity.opacity == 0) continue;
          final ticks = find.descendant(
              of: find.byWidgetPredicate(
                  (widget) => widget.runtimeType.toString() == '_MiniIndexBar'),
              matching: find.byType(AnimatedContainer));
          expect(ticks.evaluate().length, greaterThan(1));
          expect(tester.getSize(ticks.last).width,
              greaterThan(tester.getSize(ticks.first).width),
              reason:
                  'the first visible frame must already highlight the latest tick');
          debugPrint('073 first visible history=$count frame=$frame '
              'firstWidth=${tester.getSize(ticks.first).width} '
              'lastWidth=${tester.getSize(ticks.last).width}');
          return;
        }
        fail(
            'message list did not become visible in its bounded restore budget');
      }

      await verifyFirstVisibleTick();
      await _pumpFrames(tester);

      void verifyLatest() {
        final list = tester.widget<ScrollablePositionedList>(
            find.byType(ScrollablePositionedList));
        expect(list.initialScrollIndex, count - 1);
        expect(list.scrollController.offset,
            closeTo(list.scrollController.position.maxScrollExtent, 2));
        final opacity = tester.widget<Opacity>(find
            .ancestor(
                of: find.byType(ScrollablePositionedList),
                matching: find.byType(Opacity))
            .first);
        expect(opacity.opacity, 1);
        expect(built, contains(count - 1));
        expect(built.length, lessThanOrEqualTo(24),
            reason:
                'actual builder must stay near viewport, regardless of history length');
        expect(built.where((i) => i < count - 24), isEmpty);
        debugPrint(
            '073 restore history=$count builtIndices=${built.toList()..sort()}');
      }

      verifyLatest();
      for (final otherTab in [0, 2, 3]) {
        await tester.tap(find
            .descendant(
                of: find.byType(NaviPane),
                matching: find.byKey(ValueKey(otherTab)))
            .hitTestable());
        await _pumpFrames(tester, 4);
        expect(find.byType(AiChatPage), findsNothing);
        built.clear();
        await tester.tap(find
            .descendant(
                of: find.byType(NaviPane),
                matching: find.byKey(const ValueKey(1)))
            .hitTestable());
        await verifyFirstVisibleTick();
        await _pumpFrames(tester);
        verifyLatest();
      }

      // Also preserve a real historical position through destruction/recreation.
      await tester.drag(
          find.byType(ScrollablePositionedList), const Offset(0, 1300));
      await _pumpFrames(tester);
      final before = tester.widget<ScrollablePositionedList>(
          find.byType(ScrollablePositionedList));
      final saved = before.itemPositionsNotifier!.itemPositions.value
          .map((p) => p.index)
          .reduce((a, b) => a < b ? a : b);
      expect(
          before.scrollController.position.maxScrollExtent -
              before.scrollController.offset,
          greaterThan(200));
      await tester.tap(find
          .descendant(
              of: find.byType(NaviPane),
              matching: find.byKey(const ValueKey(0)))
          .hitTestable());
      await _pumpFrames(tester, 4);
      await tester.tap(find
          .descendant(
              of: find.byType(NaviPane),
              matching: find.byKey(const ValueKey(1)))
          .hitTestable());
      await _pumpFrames(tester);
      final restored = tester.widget<ScrollablePositionedList>(
          find.byType(ScrollablePositionedList));
      expect(restored.initialScrollIndex, saved);
      expect(
          restored.itemPositionsNotifier!.itemPositions.value
              .map((p) => p.index)
              .reduce((a, b) => a < b ? a : b),
          saved);
    });
  }
}
