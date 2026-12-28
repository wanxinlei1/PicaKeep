/// 077 P2/P3：迁移任务面板（当前任务 + 冷启动未完成入口 + listener 生命周期）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/migration_task_panel.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/foundation/migration_checkpoints.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';

class _FakeCheckpoint implements MigrationCheckpoint {
  _FakeCheckpoint(this.kind);

  @override
  final String kind;

  bool pending = true;
  int resumeCalls = 0;
  int hasPendingCalls = 0;

  @override
  Future<bool> hasPending() async {
    hasPendingCalls++;
    return pending;
  }

  @override
  Future<void> resume() async {
    resumeCalls++;
    pending = false;
  }
}

void main() {
  final controller = MigrationTaskController.instance;
  late _FakeCheckpoint m1;
  late _FakeCheckpoint m2;
  late _FakeCheckpoint m3;

  setUp(() {
    final current = controller.current;
    if (current != null) controller.finish(current.id);
    m1 = _FakeCheckpoint(kPixivLegacyMigrationTaskKind);
    m2 = _FakeCheckpoint(kPixivRootMoveTaskKind);
    m3 = _FakeCheckpoint(kPixivBatchMigrationTaskKind);
    controller
      ..registerCheckpoint(m1)
      ..registerCheckpoint(m2)
      ..registerCheckpoint(m3);
  });

  tearDown(() {
    final current = controller.current;
    if (current != null) controller.finish(current.id);
    // 注册表没有删除接口：按 §4.1 重新注册**真实** checkpoint，避免 fake
    // 覆盖后污染后续用例（不能只把 fake 置 pending:false 留在表里）。
    registerMigrationCheckpoints();
  });

  Widget host() => const MaterialApp(
        home: Scaffold(body: MigrationTaskPanel()),
      );

  testWidgets('冷启动显示未完成迁移；点继续只调用对应 kind', (tester) async {
    await tester.pumpWidget(host());
    await tester.pump();

    expect(find.text('有未完成的迁移'), findsOneWidget);
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(find.text('Pixiv 旧内容归位'), findsOneWidget);
    expect(find.text('Pixiv 下载根搬迁'), findsOneWidget);
    expect(find.text('Pixiv 文件操作'), findsOneWidget);

    await tester.tap(find.text('继续').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(m1.resumeCalls + m2.resumeCalls + m3.resumeCalls, 1);
    expect(m3.resumeCalls, 1, reason: '点第三行只续跑 M3');
  });

  testWidgets('运行中显示当前任务进度，完成后 current==null 时隐藏', (tester) async {
    m1.pending = false;
    m2.pending = false;
    m3.pending = false;
    await tester.pumpWidget(host());
    await tester.pump();
    expect(find.text('有未完成的迁移'), findsNothing);

    final handle = controller.begin(
      kind: kPixivLegacyMigrationTaskKind,
      total: 3,
    );
    handle.report(
      stage: 'moving',
      completed: 1,
      total: 3,
      currentEntry: '作品A',
      processedBytes: 10,
      totalBytes: 20,
    );
    await tester.pump();

    expect(find.text('Pixiv 旧内容归位'), findsOneWidget);
    expect(find.text('查看'), findsOneWidget);
    expect(find.text('作品A'), findsNothing); // 125：条目名行已移除
    expect(find.text('1 / 3'), findsNothing); // 122：不再显示条目计数
    expect(find.byType(PkProgressBar), findsOneWidget);

    handle.finish();
    await tester.pump();
    expect(find.byType(PkProgressBar), findsNothing,
        reason: '完成后 current==null，panel 隐藏（不承诺最后进度）');
    expect(find.text('查看'), findsNothing);
  });

  testWidgets('M4 当前任务走「剩余文件 + 速度」两行，其它 kind 仍是旧字节行',
      (tester) async {
    m1.pending = false;
    m2.pending = false;
    m3.pending = false;
    await tester.pumpWidget(host());
    await tester.pump();

    final m4 = controller.begin(kind: kDownloadMigrationTaskKind, total: 10);
    m4.report(
      stage: 'copying',
      completed: 2,
      total: 10,
      processedBytes: 100,
      totalBytes: 1000,
    );
    await tester.pump();

    expect(find.text('下载目录迁移'), findsOneWidget);
    expect(find.textContaining('剩余文件: 8'), findsOneWidget);
    expect(find.textContaining('速度:'), findsOneWidget);
    expect(find.text('100 B / 1000 B'), findsNothing);
    m4.finish();
    await tester.pump();

    // 其它 kind 行为不变：M1 仍渲染「已处理 / 总量」这一行。
    final m1Task = controller.begin(
      kind: kPixivLegacyMigrationTaskKind,
      total: 3,
    );
    m1Task.report(
      stage: 'moving',
      completed: 1,
      total: 3,
      processedBytes: 10,
      totalBytes: 20,
    );
    await tester.pump();
    expect(find.text('10 B / 20 B'), findsOneWidget);
    expect(find.textContaining('剩余文件'), findsNothing);
    m1Task.finish();
    await tester.pump();
  });

  testWidgets('running→idle 只刷新一次 pending', (tester) async {
    m1.pending = false;
    m2.pending = false;
    m3.pending = false;
    await tester.pumpWidget(host());
    await tester.pump();
    final before = m1.hasPendingCalls;
    expect(before, 1);

    final handle = controller.begin(
      kind: kPixivLegacyMigrationTaskKind,
      total: 1,
    );
    await tester.pump();
    expect(m1.hasPendingCalls, before, reason: '运行中不刷新 pending');
    handle.finish();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    expect(m1.hasPendingCalls, before + 1, reason: 'running→idle 只刷新一次');
  });

  testWidgets('dispose 后移除 listener，不再 setState', (tester) async {
    await tester.pumpWidget(host());
    await tester.pump();
    expect(MigrationTaskPanel.debugActiveInstances, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(MigrationTaskPanel.debugActiveInstances, 0);

    final handle = controller.begin(
      kind: kPixivLegacyMigrationTaskKind,
      total: 1,
    );
    handle.report(stage: 'moving', completed: 1, total: 1);
    handle.finish();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
