/// 按源隔离调度器的串行 / 并行、源上限、重试与取消语义回归测试。
///
/// 为什么用真实的小延迟（1–30ms）而不是 fakeAsync：调度器本身靠微任务顺序
/// 推进串行链，真实计时器更贴近线上行为，也让「是否真的重叠」由实际时间
/// 决定；整批用例总耗时不到 1 秒，不值得为它引入 fake async 的 pump 编排。
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/source_task_scheduler.dart';

/// 让已排队的微任务与零延迟计时器走完，用于断言「异步结算之后」的状态。
Future<void> _settle() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

void main() {
  test('同一个 sourceKey 内的任务严格串行，不重叠', () async {
    final scheduler = SourceTaskScheduler();
    final log = <String>[];

    Future<String> job(String name, Duration hold) async {
      log.add('enter:$name');
      await Future<void>.delayed(hold);
      log.add('exit:$name');
      return name;
    }

    final first = scheduler.run(
      'a',
      () => job('a1', const Duration(milliseconds: 30)),
    );
    final second = scheduler.run(
      'a',
      () => job('a2', const Duration(milliseconds: 5)),
    );

    expect(await first, 'a1');
    expect(await second, 'a2');
    expect(log, <String>['enter:a1', 'exit:a1', 'enter:a2', 'exit:a2']);
    await _settle();
    expect(scheduler.activeSourceCount, 0);
    expect(scheduler.pendingTaskCount, 0);
  });

  test('不同 sourceKey 之间可以并行执行', () async {
    final scheduler = SourceTaskScheduler();
    var active = 0;
    var peak = 0;

    Future<void> job() async {
      active++;
      if (active > peak) peak = active;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      active--;
    }

    final futures = <Future<void>>[
      scheduler.run('a', job),
      scheduler.run('b', job),
    ];
    expect(scheduler.activeSourceCount, 2);

    await Future.wait(futures);
    expect(peak, 2);
    await _settle();
    expect(scheduler.activeSourceCount, 0);
  });

  test('同时活跃的源数不超过 maxConcurrentSources', () async {
    final scheduler = SourceTaskScheduler(maxConcurrentSources: 2);
    final gates = <Completer<void>>[
      Completer<void>(),
      Completer<void>(),
      Completer<void>(),
    ];
    final started = <String>[];
    final futures = <Future<void>>[];

    for (var i = 0; i < 3; i++) {
      final key = 'source-$i';
      final gate = gates[i];
      futures.add(scheduler.run<void>(key, () async {
        started.add(key);
        await gate.future;
      }));
    }

    // 前两个源立刻拿到槽位，第三个源在队首等待，任务函数还没被调用。
    expect(started, <String>['source-0', 'source-1']);
    expect(scheduler.activeSourceCount, 2);
    expect(scheduler.pendingTaskCount, 1);

    gates[0].complete();
    await _settle();
    // 槽位转让给第三个源，活跃源数保持 2，没有越界也没有掉到 1。
    expect(started, <String>['source-0', 'source-1', 'source-2']);
    expect(scheduler.activeSourceCount, 2);
    expect(scheduler.pendingTaskCount, 0);

    gates[1].complete();
    gates[2].complete();
    await Future.wait(futures);
    await _settle();
    expect(scheduler.activeSourceCount, 0);
    expect(scheduler.pendingTaskCount, 0);
  });

  test('任务抛错不会卡死同源后续任务', () async {
    final scheduler = SourceTaskScheduler(retryLimit: 0);
    final failure = scheduler.run<int>('a', () async {
      throw StateError('boom');
    });
    final next = scheduler.run<int>('a', () async => 7);

    await expectLater(failure, throwsStateError);
    expect(await next, 7);
    await _settle();
    expect(scheduler.activeSourceCount, 0);
    expect(scheduler.pendingTaskCount, 0);
  });

  test('重试成功：前两次失败、第三次返回结果', () async {
    final scheduler = SourceTaskScheduler(
      retryLimit: 2,
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    var attempts = 0;

    final value = await scheduler.run<int>('a', () async {
      attempts++;
      if (attempts < 3) throw StateError('flaky');
      return 42;
    });

    expect(value, 42);
    expect(attempts, 3);
  });

  test('重试耗尽：调用次数为 retryLimit + 1 并抛最后一次异常', () async {
    final scheduler = SourceTaskScheduler(
      retryLimit: 2,
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    var attempts = 0;

    await expectLater(
      scheduler.run<int>('a', () async {
        attempts++;
        throw StateError('always');
      }),
      throwsA(isA<StateError>()),
    );

    expect(attempts, 3);
  });

  test('shouldRetry 返回 false 的异常立即上抛，不消耗重试次数', () async {
    final scheduler = SourceTaskScheduler(
      retryLimit: 3,
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    var attempts = 0;

    await expectLater(
      scheduler.run<int>(
        'a',
        () async {
          attempts++;
          throw StateError('fatal');
        },
        shouldRetry: (_) => false,
      ),
      throwsStateError,
    );

    expect(attempts, 1);
  });

  test('重试在任务内部完成，不会给同源后续任务插队的机会', () async {
    final scheduler = SourceTaskScheduler(
      retryLimit: 2,
      retryBaseDelay: const Duration(milliseconds: 5),
    );
    final log = <String>[];
    var attempts = 0;

    final flaky = scheduler.run<int>('a', () async {
      attempts++;
      log.add('flaky#$attempts');
      if (attempts < 3) throw StateError('flaky');
      return 1;
    });
    final next = scheduler.run<int>('a', () async {
      log.add('next');
      return 2;
    });

    expect(await flaky, 1);
    expect(await next, 2);
    expect(log, <String>['flaky#1', 'flaky#2', 'flaky#3', 'next']);
  });

  test('activeSourceCount / pendingTaskCount 反映实时状态', () async {
    final scheduler = SourceTaskScheduler();
    final gate = Completer<int>();

    final running = scheduler.run<int>('a', () => gate.future);
    final queued = scheduler.run<int>('a', () async => 1);

    expect(scheduler.activeSourceCount, 1);
    expect(scheduler.pendingTaskCount, 1);

    gate.complete(5);
    expect(await running, 5);
    expect(await queued, 1);

    await _settle();
    expect(scheduler.activeSourceCount, 0);
    expect(scheduler.pendingTaskCount, 0);
  });

  test('cancelPending 只取消排队任务，进行中任务继续完成', () async {
    final scheduler = SourceTaskScheduler();
    final gate = Completer<int>();

    final running = scheduler.run<int>('a', () => gate.future);
    final queued = scheduler.run<int>('a', () async => 1);
    expect(scheduler.pendingTaskCount, 1);

    final queuedFailure = expectLater(
      queued,
      throwsA(isA<SourceTaskCancelled>()),
    );
    scheduler.cancelPending();
    await queuedFailure;
    expect(scheduler.pendingTaskCount, 0);

    gate.complete(9);
    expect(await running, 9);
    await _settle();
    expect(scheduler.activeSourceCount, 0);
    expect(scheduler.pendingTaskCount, 0);
  });

  test('取消正在等待槽位的链头任务会释放等待位，不占名额', () async {
    final scheduler = SourceTaskScheduler(maxConcurrentSources: 1);
    final gate = Completer<int>();

    final active = scheduler.run<int>('a', () => gate.future);
    final waiting = scheduler.run<int>('b', () async => 2);
    expect(scheduler.activeSourceCount, 1);
    expect(scheduler.pendingTaskCount, 1);

    final waitingFailure = expectLater(
      waiting,
      throwsA(isA<SourceTaskCancelled>()),
    );
    scheduler.cancelPending();
    await waitingFailure;
    // 源 b 还没拿到槽位，取消后不占名额，源 a 仍在跑。
    expect(scheduler.pendingTaskCount, 0);
    expect(scheduler.activeSourceCount, 1);

    gate.complete(1);
    expect(await active, 1);
    await _settle();
    expect(scheduler.activeSourceCount, 0);
  });

  test('被取消的排队任务不执行函数，也不阻塞之后提交的同源任务', () async {
    final scheduler = SourceTaskScheduler();
    final gate = Completer<int>();
    var cancelledTaskRan = false;

    final running = scheduler.run<int>('a', () => gate.future);
    final cancelled = scheduler.run<int>('a', () async {
      cancelledTaskRan = true;
      return 1;
    });

    final cancelledFailure = expectLater(
      cancelled,
      throwsA(isA<SourceTaskCancelled>()),
    );
    scheduler.cancelPending();
    await cancelledFailure;

    // 取消后新提交的同源任务要能接在链上正常执行。
    final later = scheduler.run<int>('a', () async => 2);
    gate.complete(3);

    expect(await running, 3);
    expect(await later, 2);
    expect(cancelledTaskRan, isFalse);
    await _settle();
    expect(scheduler.activeSourceCount, 0);
    expect(scheduler.pendingTaskCount, 0);
  });

  test('dispose 取消排队任务、拒绝新任务，进行中任务仍完成', () async {
    final scheduler = SourceTaskScheduler();
    final gate = Completer<int>();

    final running = scheduler.run<int>('a', () => gate.future);
    final queued = scheduler.run<int>('a', () async => 1);

    final queuedFailure = expectLater(
      queued,
      throwsA(isA<SourceTaskCancelled>()),
    );
    scheduler.dispose();
    await queuedFailure;

    expect(scheduler.activeSourceCount, 0);
    expect(scheduler.pendingTaskCount, 0);
    expect(() => scheduler.run<int>('b', () async => 1), throwsStateError);

    // dispose 不中断已经执行中的任务，调用方可能还在等它的结果。
    gate.complete(7);
    expect(await running, 7);

    // 释放操作必须幂等。
    expect(() => scheduler.cancelPending(), returnsNormally);
    expect(() => scheduler.dispose(), returnsNormally);
  });
}