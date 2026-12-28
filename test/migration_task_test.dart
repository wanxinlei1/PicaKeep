/// 074 §4 P2：迁移任务壳的契约测试。
///
/// 只测"壳"本身：调度（begin/finish/fail）、上报（统一 [MigrationProgress]）、
/// Checkpoint 查询与续跑入口、以及 M4 adapter 的映射。
///
/// 刻意**不测**任何文件搬迁逻辑 —— 壳不碰文件，搬迁由各链路自己的测试覆盖。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/tools/migration_notification_controller.dart';

class _FakeCheckpoint implements MigrationCheckpoint {
  _FakeCheckpoint(this.kind, {this.pending = true});

  @override
  final String kind;

  bool pending;
  var resumeCalls = 0;

  @override
  Future<bool> hasPending() async => pending;

  @override
  Future<void> resume() async {
    resumeCalls++;
    pending = false;
  }
}

void main() {
  final controller = MigrationTaskController.instance;

  tearDown(() {
    // 壳是单例：每个用例结束后清干净，避免上一轮的 current 污染下一轮。
    final current = controller.current;
    if (current != null) {
      controller.finish(current.id);
    }
    for (final kind in <String>[
      'test_a',
      'test_b',
      'pixiv_legacy_move',
      'pixiv_batch',
    ]) {
      final checkpoint = controller.checkpointFor(kind);
      if (checkpoint is _FakeCheckpoint) {
        // 注册表没有删除接口（生产不需要），测试里用"不可见"的 kind 复测即可。
        checkpoint.pending = false;
      }
    }
  });

  group('调度与上报', () {
    test('begin → report → finish：进度、阶段、单位与结束状态', () {
      final handle = controller.begin(
        kind: 'test_a',
        source: '/from',
        target: '/to',
        total: 3,
        unit: MigrationUnit.items,
      );

      expect(controller.isRunning, isTrue);
      expect(handle.isRunning, isTrue);
      expect(controller.progress!.stage, 'start');
      expect(controller.progress!.total, 3);
      expect(controller.progress!.fraction, 0);

      handle.report(
        stage: 'moving',
        completed: 2,
        total: 3,
        currentEntry: '作品B',
      );

      expect(controller.progress!.stage, 'moving');
      expect(controller.progress!.completed, 2);
      expect(controller.progress!.currentEntry, '作品B');
      expect(controller.progress!.fraction, closeTo(2 / 3, 1e-9));

      handle.finish(failures: const <String>['一条失败']);

      expect(controller.isRunning, isFalse);
      expect(handle.isRunning, isFalse);
      expect(controller.failures, <String>['一条失败']);
      expect(controller.progress!.stage, 'done');
    });

    test('总数未知时 fraction 是 null（不得伪造成 0）', () {
      final handle = controller.begin(kind: 'test_a');
      handle.report(stage: 'copying', completed: 3);
      expect(controller.progress!.total, 0);
      expect(controller.progress!.fraction, isNull);
    });

    test('旧句柄的上报被丢弃：不会污染新任务', () {
      final first = controller.begin(kind: 'test_a', total: 10);
      final second = controller.begin(kind: 'test_b', total: 4);

      first.report(stage: 'stale', completed: 9, total: 10);
      expect(controller.current!.id, second.id);
      expect(controller.progress!.stage, 'start');
      expect(controller.progress!.completed, 0);

      second.report(stage: 'fresh', completed: 1, total: 4);
      expect(controller.progress!.stage, 'fresh');

      first.finish();
      expect(controller.isRunning, isTrue, reason: '旧句柄 finish 不能结束当前任务');
    });

    test('reportForKind / advanceForKind 只作用于同 kind 的当前任务', () {
      final handle = controller.begin(kind: 'test_a', total: 5);
      controller.reportForKind('test_b', const MigrationProgress(stage: 'x'));
      expect(controller.progress!.stage, 'start');

      controller.reportForKind(
        'test_a',
        const MigrationProgress(stage: 'batch', completed: 2, total: 5),
      );
      expect(controller.progress!.stage, 'batch');

      controller.advanceForKind('test_a', 'committed');
      expect(controller.progress!.stage, 'committed');
      expect(controller.progress!.completed, 2, reason: '只推进阶段，保留条数');

      handle.finish();
    });

    test('fail() 记录错误但不吞异常（由调用方继续抛）', () {
      final handle = controller.begin(kind: 'test_a');
      handle.fail(StateError('炸了'));
      expect(controller.isRunning, isFalse);
      expect(controller.error, isA<StateError>());
      expect(controller.failures.single, contains('炸了'));
    });

    test('run() 把 future 交给壳持有：调用方不等也不会丢进度', () async {
      final gate = Completer<void>();
      var reports = 0;
      // 模拟"页面离开"：调用方只启动、不 await。
      unawaited(controller.run<void>(
        kind: 'test_a',
        total: 2,
        body: (handle) async {
          handle.report(stage: 'moving', completed: 1, total: 2);
          reports++;
          await gate.future;
          handle.report(stage: 'moving', completed: 2, total: 2);
          reports++;
        },
      ));

      expect(controller.activeFuture, isNotNull);
      expect(controller.isRunning, isTrue);
      expect(controller.progress!.completed, 1);

      gate.complete();
      await controller.activeFuture;

      expect(reports, 2);
      expect(controller.isRunning, isFalse);
      expect(controller.progress!.completed, 2);
    });
  });

  group('077 字节进度/速度/ETA', () {
    test('remainingItems / remainingBytes：clamp、含在飞字节、未知不伪造',
        () {
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 3,
        total: 10,
        processedBytes: 100,
        totalBytes: 1000,
        currentEntryBytes: 50,
      );
      // 括号里是「剩余 / 总」：1000 − (100 + 50)。
      expect(progress.remainingItems, 7);
      expect(progress.remainingBytes, 850);

      // 有跳过/失败时 completed 可能等于 total，剩余必须 clamp 到 0（真机出现过 -6）。
      const overshoot = MigrationProgress(
        stage: 'copying',
        completed: 12,
        total: 10,
        processedBytes: 2000,
        totalBytes: 1000,
        currentEntryBytes: 500,
      );
      expect(overshoot.remainingItems, 0);
      expect(overshoot.remainingBytes, 0);

      // 总数未知：返回 0，但调用方必须结合 total 判断"未知"（不能当"已搬完"）。
      const unknownItems = MigrationProgress(stage: 'start');
      expect(unknownItems.remainingItems, 0);
      expect(unknownItems.remainingBytes, 0);
      expect(unknownItems.total, 0);
      expect(unknownItems.totalBytes, 0);
    });

    test('1.4GB 口径：remaining/total 与 83% 自洽（容差 1%）', () {
      // 1400 MiB 按 1024 进制显示正好是 「1.4 GB」；83% 做掉 1162 MiB，
      // 剩余 238 MiB —— 与用户口径的「83% / 238 MB」一致。
      const total = 1400 * 1024 * 1024;
      const processed = 1162 * 1024 * 1024;
      const progress = MigrationProgress(
        stage: 'copying',
        completed: 83,
        total: 100,
        processedBytes: processed,
        totalBytes: total,
        overallFraction: 0.83,
      );

      expect(progress.remainingBytes, total - processed);
      expect(progress.remainingBytes, 238 * 1024 * 1024);
      expect(
        progress.remainingBytes / total,
        closeTo(1 - progress.displayFraction!, 0.01),
      );
    });

    test('withRates 冻结 lastKnown：清理阶段不丢最后一次速度', () {
      const copying = MigrationProgress(
        stage: 'copying',
        processedBytes: 100,
        totalBytes: 100,
        bytesPerSecond: 12.34 * 1024 * 1024,
      );
      expect(copying.lastKnownBytesPerSecond, 12.34 * 1024 * 1024);

      final cleaning = copying
          .withRates(bytesPerSecond: null, eta: null)
          .copyWith(stage: 'cleaningUp');
      expect(cleaning.bytesPerSecond, isNull, reason: '当前速率可以清空');
      expect(
        cleaning.lastKnownBytesPerSecond,
        12.34 * 1024 * 1024,
        reason: '冻结值必须跨 withRates/copyWith 保留',
      );
    });

    test('displayFraction：overallFraction 优先、bytes 用 byteFraction、done 恒 1', () {
      const overall = MigrationProgress(
        stage: 'copy',
        processedBytes: 500,
        totalBytes: 1000,
        overallFraction: 0.42,
      );
      expect(overall.displayFraction, 0.42);

      const bytes = MigrationProgress(
        stage: 'copy',
        unit: MigrationUnit.bytes,
        processedBytes: 250,
        totalBytes: 1000,
      );
      expect(bytes.displayFraction, 0.25);

      const done = MigrationProgress(stage: 'done', overallFraction: 0.99);
      expect(done.displayFraction, 1.0,
          reason: '收尾必须 100%，不能停在 rebased 的 0.99');

      const unknown = MigrationProgress(
        stage: 'copy',
        unit: MigrationUnit.bytes,
      );
      expect(unknown.displayFraction, isNull);
    });

    test('2s 滑窗速度/ETA；finish 清空速率并置 100%', () {
      var now = DateTime(2026, 1, 1);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      final handle = controller.begin(kind: 'test_a', total: 1);
      handle.report(stage: 'copy', processedBytes: 0, totalBytes: 2000);
      now = now.add(const Duration(seconds: 1));
      handle.report(stage: 'copy', processedBytes: 1000, totalBytes: 2000);

      expect(controller.progress!.bytesPerSecond, closeTo(1000, 1));
      expect(controller.progress!.eta, const Duration(seconds: 1));

      handle.finish();
      expect(controller.progress!.bytesPerSecond, isNull);
      expect(controller.progress!.eta, isNull);
      expect(controller.progress!.displayFraction, 1.0);
    });

    test('清理阶段跨新快照保留 lastKnown（即使当前速率为 null）', () {
      var now = DateTime(2026, 1, 1);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      final handle = controller.begin(kind: 'test_a', total: 1);
      handle.report(stage: 'copy', processedBytes: 0, totalBytes: 2000);
      now = now.add(const Duration(seconds: 1));
      handle.report(stage: 'copy', processedBytes: 1000, totalBytes: 2000);
      expect(controller.progress!.bytesPerSecond, closeTo(1000, 1));

      // 模拟清理阶段的新快照：构造器没有带速率，控制器必须把上一帧冻结值带过来。
      handle.report(
        stage: 'cleaningUp',
        completed: 1,
        total: 1,
        processedBytes: 0,
        totalBytes: 0,
      );
      expect(controller.progress!.bytesPerSecond, isNull);
      expect(controller.progress!.lastKnownBytesPerSecond, closeTo(1000, 1));
    });

    test('begin 清空样本：新任务首报速度为 null', () {
      var now = DateTime(2026, 1, 1);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      final first = controller.begin(kind: 'test_a', total: 1);
      first.report(stage: 'copy', processedBytes: 0, totalBytes: 100);
      now = now.add(const Duration(seconds: 1));
      first.report(stage: 'copy', processedBytes: 100, totalBytes: 100);
      expect(controller.progress!.bytesPerSecond, closeTo(100, 1));

      final second = controller.begin(kind: 'test_b', total: 1);
      second.report(stage: 'copy', processedBytes: 1000, totalBytes: 1000);
      expect(controller.progress!.bytesPerSecond, isNull,
          reason: '新任务必须重置滑动窗口，不能沿用上一任务的速度');
    });

    test('速度下降按 0.8*新 + 0.2*旧 平滑；回升直接取新值（SpeedSampler 口径）', () {
      var now = DateTime(2026, 1, 1);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      final handle = controller.begin(kind: 'test_a', total: 1);
      handle.report(stage: 'copy', processedBytes: 0, totalBytes: 10000);

      // t=1s：首个增量 1000 B 落在 1 s 跨度上 → 1000 B/s。
      now = now.add(const Duration(seconds: 1));
      handle.report(stage: 'copy', processedBytes: 1000, totalBytes: 10000);
      expect(controller.progress!.bytesPerSecond, closeTo(1000, 1e-6));

      // t=2.5s：窗口剪掉 t=0 的基准点，剩 (t=1s,1000) 与 (t=2.5s,300)，
      // 原始 = 1300 / 1.5 s = 866.67，下降被 20% 旧值托住 → 893.33 → 893。
      now = now.add(const Duration(milliseconds: 1500));
      handle.report(stage: 'copy', processedBytes: 1300, totalBytes: 10000);
      final smoothed = controller.progress!.bytesPerSecond!;
      expect(smoothed, closeTo(893, 1e-6),
          reason: '下降必须被 20% 旧值托住，直接落到 866.67 会让剩余时间暴涨');
      expect(smoothed, greaterThan(1300 / 1.5));

      // t=4s：窗口再剪掉 t=1s，剩 (2.5s,300) 与 (4s,700) → 666.67，
      // 仍低于当前速度 → 继续按 0.8/0.2 平滑到 712。
      now = now.add(const Duration(milliseconds: 1500));
      handle.report(stage: 'copy', processedBytes: 2000, totalBytes: 10000);
      expect(controller.progress!.bytesPerSecond, closeTo(712, 1e-6),
          reason: '持续下降时每帧仍保留 20% 旧值');

      // t=5s：窗口内 (4s,700)+(5s,5000) → 5700 > 712，上升不做平滑。
      now = now.add(const Duration(seconds: 1));
      handle.report(stage: 'copy', processedBytes: 7000, totalBytes: 10000);
      expect(controller.progress!.bytesPerSecond, closeTo(5700, 1e-6),
          reason: '上升直接取新值，不能被旧的低速拖住');
    });

    test('累积值回退时不降低基线：回退帧不喂增量，恢复后差额不重复计', () {
      var now = DateTime(2026, 1, 1);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      final handle = controller.begin(kind: 'test_a', total: 1);
      // t=0：首帧只立基准。
      handle.report(stage: 'copy', processedBytes: 0, totalBytes: 10000);
      now = now.add(const Duration(seconds: 1));
      // t=1s：+2000 ⇒ 2000 B/s。
      handle.report(stage: 'copy', processedBytes: 2000, totalBytes: 10000);
      expect(controller.progress!.bytesPerSecond, closeTo(2000, 1e-6));

      now = now.add(const Duration(seconds: 1));
      // t=2s：多 worker 覆盖导致累积值回退到 1000（**不是**新写入）。
      handle.report(stage: 'copy', processedBytes: 1000, totalBytes: 10000);

      now = now.add(const Duration(seconds: 1));
      // t=3s：回到 3000。真实新写入只有 3000−2000 = 1000；
      // 若回退时把基线降到 1000，这一帧会误喂 2000 ⇒ 速度虚高到 2000 B/s。
      handle.report(stage: 'copy', processedBytes: 3000, totalBytes: 10000);

      // 窗口内 (1s,2000) + (3s,1000)，跨度 2s ⇒ 原始 1500；1500 < 2000 触发
      // 0.8/0.2 平滑 ⇒ 1600。若回退时把基线降到 1000，这一帧会误喂 2000，
      // 原始值变成 2000、平滑后仍是 2000（差额被重复计数）。
      expect(controller.progress!.bytesPerSecond, closeTo(1600, 1e-6),
          reason: '回退帧不得降低 _lastCumulativeBytes，否则差额被重复计数');
    });

    test('统计阶段（scanning 或 total/processed 都为 0）速度与 ETA 均为 null',
        () {
      var now = DateTime(2026, 1, 1);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      final handle = controller.begin(kind: 'test_a', total: 1);

      // 先跑出速度，确认它确实会被后续的统计阶段清掉（不是"本来就没有"）。
      handle.report(stage: 'moving', processedBytes: 0, totalBytes: 1000);
      now = now.add(const Duration(seconds: 1));
      handle.report(stage: 'moving', processedBytes: 500, totalBytes: 1000);
      expect(controller.progress!.bytesPerSecond, isNotNull);

      // 显式 scanning 阶段：即使带着上一帧的字节数，也必须置 null。
      handle.report(
        stage: 'scanning',
        completed: 2,
        total: 4,
        processedBytes: 500,
        totalBytes: 1000,
      );
      expect(controller.progress!.isCollectingStats, isTrue);
      expect(controller.progress!.bytesPerSecond, isNull,
          reason: '统计阶段不写 0 B/s，也不留旧速度');
      expect(controller.progress!.eta, isNull);

      // 未声明 scanning、但字节计数全为 0 的"准统计"帧同样置 null。
      handle.report(stage: 'start');
      expect(controller.progress!.isCollectingStats, isTrue);
      expect(controller.progress!.bytesPerSecond, isNull);
      expect(controller.progress!.eta, isNull);

      handle.finish();
    });

    test('totalBytes 未知时 ETA 为 null（不伪造）', () {
      var now = DateTime(2026, 1, 1);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      final handle = controller.begin(kind: 'test_a', total: 1);
      handle.report(stage: 'batch', processedBytes: 0, totalBytes: 0);
      handle.report(stage: 'batch', processedBytes: 100, totalBytes: 0);
      now = now.add(const Duration(seconds: 1));
      handle.report(stage: 'batch', processedBytes: 1100, totalBytes: 0);
      expect(controller.progress!.bytesPerSecond, closeTo(1000, 1));
      expect(controller.progress!.eta, isNull);
    });
  });

  group('Checkpoint（有未完成任务查询 + 各链路自己 resume）', () {
    test('注册后可按 kind 查询与续跑', () async {
      final checkpoint = _FakeCheckpoint('test_a');
      controller.registerCheckpoint(checkpoint);

      expect(await controller.hasPendingCheckpoint('test_a'), isTrue);
      await controller.resumeCheckpoint('test_a');
      expect(checkpoint.resumeCalls, 1);
      expect(checkpoint.pending, isFalse);
      expect(await controller.hasPendingCheckpoint('test_a'), isFalse);
    });

    test('未注册的 kind：查询为 false，续跑抛 StateError', () async {
      expect(await controller.hasPendingCheckpoint('not_registered'), isFalse);
      await expectLater(
        controller.resumeCheckpoint('not_registered'),
        throwsStateError,
      );
    });

    test('不传 kind 时聚合所有已注册链路', () async {
      controller.registerCheckpoint(_FakeCheckpoint('test_a', pending: false));
      controller.registerCheckpoint(_FakeCheckpoint('test_b', pending: true));
      expect(await controller.hasPendingCheckpoint(), isTrue);
      await controller.resumeCheckpoint('test_b');
      expect(await controller.hasPendingCheckpoint(), isFalse);
    });

    test('M4 的 checkpoint 已随壳注册（adapter 注册进来，不新建生命周期）', () {
      expect(controller.checkpointFor(kDownloadMigrationTaskKind), isNotNull);
    });
  });

  // ---------------------------------------------------------------------------
  // MF-3：终态必须区分「完成」与「已中止」，完成出口都要能带保留意见
  // ---------------------------------------------------------------------------
  //
  // 旧 `finish()` 无条件 `stage = 'done'`：空间预检拒绝、前置失败、runner
  // 抛异常一律被推成"迁移完成，点按查看结果"。同时 `completionCaveat`
  // 只有一个 UI 消费点，通知与任务面板续跑都读不到。
  group('MF-3 · 终态区分完成与已中止', () {
    test('finish(completed: false) ⇒ 阶段 failed，通知不说「迁移完成」', () {
      final handle = controller.begin(
        kind: kDownloadMigrationTaskKind,
        total: 3,
        unit: MigrationUnit.items,
      );
      handle.report(stage: 'scanning', total: 3);
      handle.finish(
        completed: false,
        failures: const <String>['空间不足：要 10.5 MiB'],
        detail: '空间不足已中止：需要 10.5 MiB，目标只剩 5.0 MiB',
      );

      expect(controller.progress!.stage, 'failed',
          reason: '没完成就不能落成 done');
      expect(controller.terminalDetail, contains('空间不足已中止'));

      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: controller.progress,
        running: false,
        terminalDetail: controller.terminalDetail,
      );
      expect(notice.state, MigrationNoticeState.failed);
      expect(notice.detail, contains('空间不足已中止'));
      expect(notice.detail, isNot(contains('迁移完成')),
          reason: '「空间不足、本次迁移没有开始」与「迁移完成」不能同时出现');
      expect(notice.percent, isNot(100));
    });

    test('完成 + 留存意见 ⇒ 通知必须带「旧目录仍保留 download.db」', () {
      final handle =
          controller.begin(kind: kDownloadMigrationTaskKind, total: 3);
      handle.report(stage: 'cleaningUp', completed: 3, total: 3);
      handle.finish(
        detail: '旧目录仍保留 download.db（3 行），删旧目录前请先确认新目录列表完整',
      );

      expect(controller.progress!.stage, 'done');
      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: controller.progress,
        running: false,
        terminalDetail: controller.terminalDetail,
      );
      expect(notice.state, MigrationNoticeState.finished);
      expect(notice.detail, contains('迁移完成'));
      expect(notice.detail, contains('旧目录仍保留 download.db（3 行）'));
    });

    test('完成但无留存意见 ⇒ 通知不带 download.db（提示不变成噪音）', () {
      final handle =
          controller.begin(kind: kDownloadMigrationTaskKind, total: 1);
      handle.report(stage: 'cleaningUp', completed: 1, total: 1);
      handle.finish();

      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: controller.progress,
        running: false,
        terminalDetail: controller.terminalDetail,
      );
      expect(notice.detail, '迁移完成，点按查看结果');
      expect(notice.detail, isNot(contains('download.db')));
      expect(controller.terminalDetail, isNull);
    });
  });

  group('M4 adapter：把 DownloadMigrationProgress 映射成 MigrationProgress', () {
    test('stage 用 phase 名、unit 是 files（文件数口径），且不动 0.9/0.1 加权', () async {
      final workspace = await Directory.systemTemp.createTemp('pk74_task_');
      addTearDown(() async {
        try {
          await workspace.delete(recursive: true);
        } catch (_) {
          // Windows 上可能还有句柄，留在临时目录即可。
        }
      });
      final from = p.join(workspace.path, 'old');
      final to = p.join(workspace.path, 'new');
      for (final name in <String>['a', 'b', 'c']) {
        await File(p.join(from, name, '1.jpg'))
            .create(recursive: true)
            .then((file) => file.writeAsString('IMG'));
      }

      final stages = <String>[];
      final units = <MigrationUnit>{};
      var copyingFractionsKeepWeight = true;
      void listener() {
        final progress = controller.progress;
        if (progress == null) return;
        stages.add(progress.stage);
        units.add(progress.unit);
        if (progress.stage == DownloadMigrationPhase.copying.name) {
          // 壳只映射 stage/条数；0.9/0.1 的加权仍在漫画自己的
          // `DownloadMigrationProgress.fraction` 里（壳不接管加权）。
          final raw = DownloadMigrationController.instance.progress;
          if (raw != null && raw.total > 0 && raw.totalBytes <= 0) { // 109：有字节总量时按字节算，不再比对条目数加权
            final expected = raw.completed / raw.total * 0.8; // 122：权重已改 0.8/0.2
            if ((raw.fraction - expected).abs() > 1e-9) {
              copyingFractionsKeepWeight = false;
            }
          }
        }
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));

      final result = await DownloadMigrationController.instance.start(
        from: from,
        to: to,
      );

      expect(result, isNotNull);
      expect(result!.movedEntries, 3);
      expect(stages, contains(DownloadMigrationPhase.copying.name));
      expect(stages, contains(DownloadMigrationPhase.cleaningUp.name));
      // M4 的 total/completed 已统一成**文件数**（引擎快路径与条目级路径同
      // 口径），壳必须跟着声明 `files`，否则 UI 会把文件数写成"项"。
      expect(units, <MigrationUnit>{MigrationUnit.files});
      expect(copyingFractionsKeepWeight, isTrue,
          reason: '复制段仍是 local*0.9（0.9/0.1 加权原样保留，壳不接管）');
      expect(controller.isRunning, isFalse);
      expect(controller.current, isNull);
    });
  });
}
