import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/network/res.dart';

BatchDownloadEntry entry(
  String key,
  String title,
  Future<Res<bool>> Function() enqueue,
) =>
    BatchDownloadEntry(key: key, title: title, enqueue: enqueue);

BatchDownloadPlan plan(
  String key,
  String title,
  Future<BatchDownloadEntry?> Function(
          BuildContext context, bool Function() isCurrent)
      select,
) =>
    BatchDownloadPlan(
      key: key,
      title: title,
      selectForEnqueue: select,
    );

void main() {
  test('keys deduplicate entries, and cancel clears the page session', () {
    final session = BatchDownloadSession();
    session.begin();
    session.stage(entry('comic-1', 'old', () async => const Res(true)));
    session.stage(entry('comic-1', 'replacement', () async => const Res(true)));
    session.stage(entry('comic-2', 'second', () async => const Res(true)));
    expect(session.selectedCount, 2);
    expect(session.contains('comic-1'), isTrue);
    expect(session.entries.first.title, 'replacement');
    expect(session.remove('comic-1'), isTrue);
    expect(session.selectedCount, 1);
    expect(session.cancel(), isTrue);
    expect(session.isActive, isFalse);
    expect(session.selectedCount, 0);
    session.dispose();
  });

  test('late chapter selection cannot enter a canceled session', () async {
    final session = BatchDownloadSession();
    session.begin();
    final pending = Completer<BatchDownloadEntry?>();
    final result = session.stageAfterSelection(
      key: 'comic-1',
      select: () => pending.future,
    );
    expect(session.cancel(), isTrue);
    pending.complete(entry('comic-1', 'late', () async => const Res(true)));
    expect(await result, isFalse);
    expect(session.selectedCount, 0);
    session.dispose();
  });

  test('canceling one chapter picker removes only that pending comic',
      () async {
    final session = BatchDownloadSession();
    session.begin();
    session.stage(entry('comic-1', 'first', () async => const Res(true)));
    session.stage(entry('comic-2', 'second', () async => const Res(true)));
    final pending = Completer<BatchDownloadEntry?>();
    final result = session.stageAfterSelection(
      key: 'comic-1',
      select: () => pending.future,
    );

    pending.complete(null);

    expect(await result, isFalse);
    expect(session.contains('comic-1'), isFalse);
    expect(session.contains('comic-2'), isTrue);
    expect(session.selectedCount, 1);
    session.dispose();
  });

  test('enqueue is sequential, removes success and retains failures', () async {
    final session = BatchDownloadSession();
    final order = <String>[];
    session.begin();
    session.stage(entry('first', 'first', () async {
      order.add('first-start');
      await Future<void>.delayed(Duration.zero);
      order.add('first-end');
      return const Res(true);
    }));
    session.stage(entry('second', 'second', () async {
      order.add('second');
      return const Res<bool>.error('source unavailable');
    }));
    session.stage(entry('third', 'third', () async {
      order.add('third');
      throw StateError('unexpected');
    }));
    final results = await session.enqueueAll();
    expect(order, ['first-start', 'first-end', 'second', 'third']);
    expect(results.map((result) => result.succeeded), [true, false, false]);
    expect(session.selectedCount, 2);
    expect(session.contains('first'), isFalse);
    expect(session.contains('second'), isTrue);
    expect(session.contains('third'), isTrue);
    expect(session.isActive, isTrue);
    session.dispose();
  });

  test('cancel during submission stops later entries after current enqueue',
      () async {
    final session = BatchDownloadSession()..begin();
    final firstEnqueue = Completer<Res<bool>>();
    var secondCalled = false;
    session.stage(entry('first', 'first', () => firstEnqueue.future));
    session.stage(entry('second', 'second', () async {
      secondCalled = true;
      return const Res(true);
    }));

    final submission = session.enqueueAll();
    expect(session.isSubmitting, isTrue);
    expect(session.cancel(), isTrue);
    firstEnqueue.complete(const Res(true));

    final results = await submission;
    expect(results, hasLength(1));
    expect(results.single.succeeded, isTrue);
    expect(secondCalled, isFalse);
    expect(session.selectedCount, 0);
    session.dispose();
  });

  test(
      'enqueue results distinguish new, supplemented, existing and failed work',
      () async {
    final session = BatchDownloadSession()..begin();
    session.stage(entry(
      'added',
      'added',
      () async => const Res<bool>(
        true,
        subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.added),
      ),
    ));
    session.stage(entry(
      'supplemented',
      'supplemented',
      () async => const Res<bool>(
        true,
        subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.supplemented),
      ),
    ));
    session.stage(entry(
      'existing',
      'existing',
      () async => const Res<bool>(
        true,
        subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing),
      ),
    ));
    session.stage(entry(
      'failed',
      'failed',
      () async => const Res<bool>.error('queue unavailable'),
    ));

    final results = await session.enqueueAll();

    expect(results.map((result) => result.wasEnqueued),
        [true, true, false, false]);
    expect(results.map((result) => result.alreadyPresent),
        [false, false, true, false]);
    session.dispose();
  });

  test('page disposal during enqueue does not notify a disposed session',
      () async {
    final session = BatchDownloadSession();
    final pendingEnqueue = Completer<Res<bool>>();
    var notifications = 0;
    session.addListener(() => notifications++);
    session.begin();
    session.stage(entry('comic-1', '作品', () => pendingEnqueue.future));
    final submission = session.enqueueAll();
    final notificationsBeforeDispose = notifications;

    session.dispose();
    pendingEnqueue.complete(const Res(true));

    expect(await submission, hasLength(1));
    expect(notifications, notificationsBeforeDispose);
    expect(session.isActive, isFalse);
  });

  test(
      'selection starts immediately and preparations run with small concurrency',
      () async {
    final session = BatchDownloadSession();
    final first = Completer<BatchDownloadPlan?>();
    final second = Completer<BatchDownloadPlan?>();
    var started = 0;

    expect(
        session.select(
          key: 'first',
          title: 'first',
          prepare: (_) {
            started++;
            return first.future;
          },
        ),
        isTrue);
    expect(
        session.select(
          key: 'second',
          title: 'second',
          prepare: (_) {
            started++;
            return second.future;
          },
        ),
        isTrue);
    var thirdStarted = false;
    session.select(
      key: 'third',
      title: 'third',
      prepare: (_) async {
        thirdStarted = true;
        return plan('third', 'third', (_, __) async => null);
      },
    );

    expect(session.selectedCount, 3);
    expect(session.contains('third'), isTrue);
    expect(started, 2);
    expect(thirdStarted, isFalse);

    second.complete(plan('second', 'second', (_, __) async => null));
    await Future<void>.delayed(Duration.zero);
    expect(thirdStarted, isTrue);
    expect(session.preparationState('second'),
        BatchDownloadPreparationState.ready);

    first.complete(plan('first', 'first', (_, __) async => null));
    await Future<void>.delayed(Duration.zero);
    expect(
        session.preparationState('first'), BatchDownloadPreparationState.ready);
    expect(
        session.preparationState('third'), BatchDownloadPreparationState.ready);
    session.dispose();
  });

  test('reselecting a canceled key ignores the old preparation result',
      () async {
    final session = BatchDownloadSession();
    final stale = Completer<BatchDownloadPlan?>();
    session.select(key: 'comic', title: 'old', prepare: (_) => stale.future);
    expect(session.remove('comic'), isTrue);
    expect(
        session.select(
          key: 'comic',
          title: 'new',
          prepare: (_) async => plan('comic', 'new', (_, __) async => null),
        ),
        isTrue);

    stale.complete(plan('comic', 'stale', (_, __) async => null));
    await Future<void>.delayed(Duration.zero);

    expect(session.selectedCount, 1);
    expect(session.selections.single.title, 'new');
    expect(
        session.preparationState('comic'), BatchDownloadPreparationState.ready);
    session.dispose();
  });

  testWidgets(
      'chapter picker cancellation keeps its plan and later works continue in order',
      (tester) async {
    final session = BatchDownloadSession();
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (value) {
        context = value;
        return const Scaffold();
      }),
    ));
    final order = <String>[];
    var firstSelection = 0;
    session.select(
      key: 'first',
      title: 'first',
      prepare: (_) async => plan('first', 'first', (_, __) async {
        order.add('select-first');
        if (firstSelection++ == 0) return null;
        return entry('first', 'first', () async {
          order.add('enqueue-first');
          return const Res(true);
        });
      }),
    );
    session.select(
      key: 'second',
      title: 'second',
      prepare: (_) async => plan('second', 'second', (_, __) async {
        order.add('select-second');
        return entry('second', 'second', () async {
          order.add('enqueue-second');
          return const Res(true);
        });
      }),
    );
    await tester.runAsync(() async {
      while (session.isPreparing) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    });

    final firstResults =
        await tester.runAsync(() => session.enqueueAll(context: context));

    expect(order, ['select-first', 'select-second', 'enqueue-second']);
    expect(firstResults!.map((result) => result.entry.key), ['second']);
    expect(session.contains('first'), isTrue);
    expect(
        session.preparationState('first'), BatchDownloadPreparationState.ready);

    order.clear();
    final retryResults =
        await tester.runAsync(() => session.enqueueAll(context: context));
    expect(order, ['select-first', 'enqueue-first']);
    expect(retryResults!.single.entry.key, 'first');
    expect(session.isActive, isFalse);
    session.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'preparation failure does not block later work and can be retried',
      (tester) async {
    final session = BatchDownloadSession();
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (value) {
        context = value;
        return const Scaffold();
      }),
    ));
    var firstAttempts = 0;
    final order = <String>[];
    session.select(
      key: 'first',
      title: 'first',
      prepare: (_) async {
        firstAttempts++;
        if (firstAttempts == 1) throw StateError('temporary detail failure');
        return plan('first', 'first', (_, __) async {
          order.add('select-first');
          return entry('first', 'first', () async {
            order.add('enqueue-first');
            return const Res(true);
          });
        });
      },
    );
    session.select(
      key: 'second',
      title: 'second',
      prepare: (_) async => plan('second', 'second', (_, __) async {
        order.add('select-second');
        return entry('second', 'second', () async {
          order.add('enqueue-second');
          return const Res(true);
        });
      }),
    );
    await tester.runAsync(() async {
      while (session.isPreparing) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    });
    expect(session.preparationState('first'),
        BatchDownloadPreparationState.failed);

    final results =
        await tester.runAsync(() => session.enqueueAll(context: context));

    expect(order, ['select-second', 'enqueue-second']);
    expect(results!.map((result) => result.entry.key), ['first', 'second']);
    expect(results.first.succeeded, isFalse);
    expect(results.last.succeeded, isTrue);
    expect(session.contains('first'), isTrue);
    expect(session.contains('second'), isFalse);
    expect(session.retryPreparation('first'), isTrue);
    await tester.runAsync(() async {
      while (session.isPreparing) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    });
    expect(
        session.preparationState('first'), BatchDownloadPreparationState.ready);

    final retried =
        await tester.runAsync(() => session.enqueueAll(context: context));
    expect(order,
        ['select-second', 'enqueue-second', 'select-first', 'enqueue-first']);
    expect(retried!.single.succeeded, isTrue);
    expect(session.isActive, isFalse);
    session.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('download remains available during preparation; cancel clears it',
      (tester) async {
    final session = BatchDownloadSession();
    final pending = Completer<BatchDownloadPlan?>();
    session.select(
        key: 'comic', title: 'comic', prepare: (_) => pending.future);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        bottomNavigationBar: BatchDownloadActionBar(
          session: session,
          onCancel: session.cancel,
          onDownload: () {},
        ),
      ),
    ));
    await tester.pump();
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '下载'))
            .onPressed,
        isNotNull);
    expect(find.text('正在准备下载…'), findsOneWidget);

    session.cancel();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在准备下载…'), findsNothing);
    expect(session.selectedCount, 0);
    pending.complete(null);
    await tester.pump();
    session.dispose();
  });

  testWidgets('submission hint replaces preparation hint while waiting',
      (tester) async {
    final session = BatchDownloadSession();
    final pending = Completer<BatchDownloadPlan?>();
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(builder: (value) {
          context = value;
          return const SizedBox();
        }),
        bottomNavigationBar: BatchDownloadActionBar(
          session: session,
          onCancel: session.cancel,
          onDownload: () {},
        ),
      ),
    ));
    session.select(
        key: 'comic', title: 'comic', prepare: (_) => pending.future);
    await tester.pump();
    expect(find.text('正在准备下载…'), findsOneWidget);

    final submission = session.enqueueAll(context: context);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在准备下载…'), findsNothing);
    expect(find.text('正在提交下载…'), findsOneWidget);

    session.cancel();
    expect(await submission, isEmpty);
    pending.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('正在提交下载…'), findsNothing);
    session.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('操作栏跟随 session 显示，卡片标记不改变尺寸', (tester) async {
    final session = BatchDownloadSession();
    var selected = false;
    late StateSetter setSelectionState;
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(
        builder: (context, setState) {
          setSelectionState = setState;
          return Scaffold(
            body: Center(
              child: BatchDownloadSelectionMarker(
                selected: selected,
                child: const SizedBox(width: 120, height: 160),
              ),
            ),
            bottomNavigationBar: BatchDownloadActionBar(
              session: session,
              onCancel: session.cancel,
              onDownload: () {},
            ),
          );
        },
      ),
    ));
    final marker = find.byType(BatchDownloadSelectionMarker);
    final initialSize = tester.getSize(marker);
    expect(find.text('已选 0 项'), findsNothing);

    session.begin();
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsOneWidget);
    expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '下载'))
            .onPressed,
        isNull);
    session.stage(entry('comic-1', '作品', () async => const Res(true)));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    setSelectionState(() => selected = true);
    await tester.pumpAndSettle();
    expect(tester.getSize(marker), initialSize);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('已选 0 项'), findsNothing);
    session.dispose();
  });

  testWidgets('解析中的选章会禁用提交并阻止并行选章', (tester) async {
    final session = BatchDownloadSession();
    final selection = Completer<BatchDownloadEntry?>();
    var submitted = false;
    var overlappingSelectorOpened = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        bottomNavigationBar: BatchDownloadActionBar(
          session: session,
          disableDownloadWhileResolving: true,
          onCancel: session.cancel,
          onDownload: () {
            submitted = true;
          },
        ),
      ),
    ));

    session.begin();
    session.stage(entry('ready', '已解析', () async => const Res(true)));
    final pending = session.stageAfterSelection(
      key: 'chaptered',
      select: () => selection.future,
    );
    await tester.pump();
    final downloadButton =
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, '下载'));
    expect(downloadButton.onPressed, isNull);
    expect(await session.enqueueAll(), isEmpty);

    final overlapping = await session.stageAfterSelection(
      key: 'another',
      select: () async {
        overlappingSelectorOpened = true;
        return entry('another', '另一个', () async => const Res(true));
      },
    );
    expect(overlapping, isFalse);
    expect(overlappingSelectorOpened, isFalse);

    selection.complete(entry('chaptered', '已选章节', () async => const Res(true)));
    expect(await pending, isTrue);
    await tester.pump();
    final readyButton =
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, '下载'));
    expect(readyButton.onPressed, isNotNull);
    expect(submitted, isFalse);
    session.dispose();
  });

  test('124.25：准备阶段跳过（已下载）算成功、不记失败', () async {
    final session = BatchDownloadSession();
    session.begin();
    session.select(
      key: '6:694211',
      title: '已下载的 NH',
      prepare: (isCurrent) async {
        throw const BatchDownloadPreparationSkip('已下载，跳过');
      },
    );
    // 准备在微任务里串行执行；等两轮让它落状态。
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    final selection = session.selections.single;
    expect(selection.state, BatchDownloadPreparationState.skipped);
    expect(selection.error, isNull);
    expect(selection.skipMessage, '已下载，跳过');
    expect(selection.failureSummary, isNull);

    final results = await session.enqueueAll();
    expect(results.single.succeeded, isTrue);
    expect(results.single.alreadyPresent, isTrue);
    expect(session.selectedCount, 0);
    expect(session.isActive, isFalse);
    session.dispose();
  });
}
