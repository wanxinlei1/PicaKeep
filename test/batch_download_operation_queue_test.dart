import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/batch_download_operation_queue.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/network/res.dart';

BatchDownloadEntry _entry(
  String key,
  String title,
  Future<Res<bool>> Function() enqueue,
) {
  return BatchDownloadEntry(key: key, title: title, enqueue: enqueue);
}

BatchDownloadPlan _plan(
  String key,
  String title, {
  required Future<BatchDownloadEntry?> Function() select,
}) {
  return BatchDownloadPlan(
    key: key,
    title: title,
    selectForEnqueue: (_, __) => select(),
  );
}

class _BridgeFixture {
  _BridgeFixture(this.session);

  final BatchDownloadSession session;
  final queue = OperationQueueController();
  final toast = OperationQueueToastController();

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: BatchDownloadOperationQueueBinding(
          session: session,
          queue: queue,
          child: const SizedBox.expand(),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump();
  }

  Future<void> drain(WidgetTester tester) async {
    queue.dismissAll();
    await tester.pump(const Duration(milliseconds: 240));
    await tester.pump();
  }

  void dispose() {
    queue.dispose();
    toast.dispose();
  }
}

void main() {
  testWidgets('准备阶段：select → 等待，准备成功 → 完成 → 2s 后消失', (tester) async {
    final session = BatchDownloadSession();
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);

    final preparation = Completer<BatchDownloadPlan?>();
    session.select(
      key: 'work-a',
      title: '作品 A',
      prepare: (_) => preparation.future,
    );
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks, hasLength(1));
    expect(fixture.queue.tasks.single.status, OperationQueueStatus.waiting);
    expect(fixture.queue.tasks.single.text, '作品 A');
    expect(fixture.queue.tasks.single.targetKey, 'work-a');

    preparation.complete(_plan('work-a', '作品 A', select: () async => null));
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks.single.status, OperationQueueStatus.completed);

    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 240));
    expect(fixture.queue.isEmpty, isTrue);
  });

  testWidgets('准备失败 → 常驻且 detail 带原因，30s 不消失', (tester) async {
    final session = BatchDownloadSession();
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);

    final preparation = Completer<BatchDownloadPlan?>();
    session.select(
      key: 'work-fail',
      title: '失败作品',
      prepare: (_) => preparation.future,
    );
    await tester.pump();
    await tester.pump();
    preparation.completeError(StateError('网络超时'));
    await tester.pump();
    await tester.pump();

    final task = fixture.queue.tasks.single;
    expect(task.status, OperationQueueStatus.failed);
    expect(task.detail, contains('读取作品信息失败'));
    expect(task.detail, contains('网络超时'));

    await tester.pump(const Duration(seconds: 30));
    expect(fixture.queue.tasks.single.status, OperationQueueStatus.failed);
    await fixture.drain(tester);
  });

  testWidgets('首次同步时已 ready / failed 仍全量投影', (tester) async {
    final session = BatchDownloadSession()..begin();
    session.stage(_entry('ready', '已就绪', () async => const Res(true)));
    session.select(
      key: 'failed',
      title: '已失败',
      prepare: (_) async => throw StateError('拒绝连接'),
    );
    await tester.pump(const Duration(milliseconds: 10));
    expect(
        session.preparationState('ready'), BatchDownloadPreparationState.ready);
    expect(session.preparationState('failed'),
        BatchDownloadPreparationState.failed);

    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);

    final byKey = {
      for (final task in fixture.queue.tasks) task.targetKey: task,
    };
    expect(byKey['ready']!.status, OperationQueueStatus.completed);
    expect(byKey['failed']!.status, OperationQueueStatus.failed);
    expect(byKey['failed']!.detail, contains('读取作品信息失败'));
    await fixture.drain(tester);
  });

  testWidgets('取消选中 → 任务退场；重新选中 → 新等待任务（重试语义）', (tester) async {
    final session = BatchDownloadSession();
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);

    final first = Completer<BatchDownloadPlan?>();
    session.select(
      key: 'work-a',
      title: '作品 A',
      prepare: (_) => first.future,
    );
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks.single.status, OperationQueueStatus.waiting);

    session.remove('work-a');
    await tester.pump();
    expect(fixture.queue.tasks.single.exiting, isTrue);
    await tester.pump(const Duration(milliseconds: 240));
    expect(fixture.queue.isEmpty, isTrue);

    final second = Completer<BatchDownloadPlan?>();
    session.select(
      key: 'work-a',
      title: '作品 A',
      prepare: (_) => second.future,
    );
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks.single.status, OperationQueueStatus.waiting);
    expect(fixture.queue.tasks.single.targetKey, 'work-a');
    await fixture.drain(tester);
  });

  testWidgets('cancel() 清空全部任务', (tester) async {
    final session = BatchDownloadSession();
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);
    session.select(
        key: 'a',
        title: 'A',
        prepare: (_) => Completer<BatchDownloadPlan?>().future);
    session.select(
        key: 'b',
        title: 'B',
        prepare: (_) => Completer<BatchDownloadPlan?>().future);
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks, hasLength(2));

    session.cancel();
    await tester.pump();
    expect(fixture.queue.tasks.every((task) => task.exiting), isTrue);
    await tester.pump(const Duration(milliseconds: 240));
    expect(fixture.queue.isEmpty, isTrue);
  });

  testWidgets('同一 key 同阶段不重复投影', (tester) async {
    final session = BatchDownloadSession();
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);
    final preparation = Completer<BatchDownloadPlan?>();
    session.select(key: 'a', title: 'A', prepare: (_) => preparation.future);
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks, hasLength(1));

    preparation.complete(_plan('a', 'A', select: () async => null));
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks, hasLength(1));
    expect(fixture.queue.tasks.single.status, OperationQueueStatus.completed);
    await fixture.drain(tester);
  });

  testWidgets('提交阶段：准备任务收起、逐条等待，成功完成、失败常驻', (tester) async {
    final session = BatchDownloadSession()..begin();
    final aEnqueue = Completer<Res<bool>>();
    final bEnqueue = Completer<Res<bool>>();
    session.stage(_entry('a', '作品 A', () => aEnqueue.future));
    session.stage(_entry('b', '作品 B', () => bEnqueue.future));
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);

    final submission = session.enqueueAll();
    await tester.pump();
    final submissionTasks = {
      for (final task in fixture.queue.tasks) task.targetKey: task,
    };
    expect(submissionTasks['a']!.status, OperationQueueStatus.waiting);
    expect(submissionTasks['b']!.status, OperationQueueStatus.waiting);

    aEnqueue.complete(const Res(true));
    await tester.pump();
    await tester.pump();
    expect(
      fixture.queue.tasks
          .firstWhere((task) => task.targetKey == 'a' && !task.exiting)
          .status,
      OperationQueueStatus.completed,
    );

    bEnqueue.complete(const Res<bool>.error('源不可用'));
    await tester.pump();
    await tester.pump();
    final failed = fixture.queue.tasks
        .firstWhere((task) => task.targetKey == 'b' && !task.exiting);
    expect(failed.status, OperationQueueStatus.failed);
    expect(failed.detail, contains('源不可用'));

    await submission;
    await tester.pump();
    await tester.pump(const Duration(seconds: 30));
    expect(
      fixture.queue.tasks.any((task) =>
          task.targetKey == 'b' && task.status == OperationQueueStatus.failed),
      isTrue,
    );
    await fixture.drain(tester);
  });

  testWidgets('提交中 cancel() 逐条退场，不按成功结算', (tester) async {
    final session = BatchDownloadSession()..begin();
    final enqueue = Completer<Res<bool>>();
    session.stage(_entry('a', '作品 A', () => enqueue.future));
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);
    final submission = session.enqueueAll();
    await tester.pump();
    expect(
      fixture.queue.tasks
          .any((task) => task.status == OperationQueueStatus.waiting),
      isTrue,
    );

    session.cancel();
    await tester.pump();
    expect(fixture.queue.tasks.every((task) => task.exiting), isTrue);
    await tester.pump(const Duration(milliseconds: 240));
    expect(fixture.queue.isEmpty, isTrue);

    enqueue.complete(const Res(true));
    await submission;
    await tester.pump();
  });

  testWidgets('章节选择取消 → 提交等待项 dismiss，不伪造失败', (tester) async {
    final session = BatchDownloadSession();
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);

    final preparation = Completer<BatchDownloadPlan?>();
    session.select(
      key: 'picker',
      title: '章节选择',
      prepare: (_) => preparation.future,
    );
    await tester.pump();
    await tester.pump();
    final picker = Completer<BatchDownloadEntry?>();
    preparation.complete(
      BatchDownloadPlan(
        key: 'picker',
        title: '章节选择',
        selectForEnqueue: (_, __) => picker.future,
      ),
    );
    await tester.pump();
    await tester.pump();

    final submission = session.enqueueAll();
    await tester.pump();
    expect(
      fixture.queue.tasks.any((task) =>
          task.targetKey == 'picker' &&
          task.status == OperationQueueStatus.waiting),
      isTrue,
    );
    picker.complete(null);
    await submission;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 240));
    expect(fixture.queue.tasks, isEmpty);
  });

  testWidgets('换 session 时旧任务退场', (tester) async {
    final firstSession = BatchDownloadSession();
    final secondSession = BatchDownloadSession();
    final fixture = _BridgeFixture(firstSession);
    addTearDown(() {
      fixture.dispose();
      firstSession.dispose();
      secondSession.dispose();
    });
    await fixture.pump(tester);
    firstSession.select(
        key: 'old',
        title: '旧作品',
        prepare: (_) => Completer<BatchDownloadPlan?>().future);
    await tester.pump();
    await tester.pump();
    expect(fixture.queue.tasks.single.targetKey, 'old');

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: BatchDownloadOperationQueueBinding(
          session: secondSession,
          queue: fixture.queue,
          child: const SizedBox.expand(),
        ),
      ),
    ));
    await tester.pump();
    expect(fixture.queue.tasks.single.exiting, isTrue);
    await tester.pump(const Duration(milliseconds: 240));
    expect(fixture.queue.isEmpty, isTrue);
  });
  testWidgets('124.25 准备阶段跳过（已下载）→ ✓ 完成态，正文「已下载，跳过」', (tester) async {
    final session = BatchDownloadSession();
    final fixture = _BridgeFixture(session);
    addTearDown(() {
      fixture.dispose();
      session.dispose();
    });
    await fixture.pump(tester);

    session.select(
      key: 'work-skip',
      title: '已下载作品',
      prepare: (_) async {
        throw const BatchDownloadPreparationSkip('已下载，跳过');
      },
    );
    await tester.pump();
    await tester.pump();

    final task = fixture.queue.tasks.single;
    expect(task.status, OperationQueueStatus.completed);
    expect(task.text, '已下载，跳过');
    expect(task.text, isNot('已下载作品'));
    expect(task.targetKey, 'work-skip');

    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(milliseconds: 240));
    expect(fixture.queue.isEmpty, isTrue);
  });
}
