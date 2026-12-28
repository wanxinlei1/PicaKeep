/// 111 · controller 层「进度单调钳制」的契约测试。
///
/// ## 锁的是什么
///
/// 用户观察：进度条走到一半时，**推进的头会一前一后地抖**。
///
/// 根因：`fraction = (processedBytes + currentEntryBytes) / totalBytes`，
/// 而 4 个 worker 各自把自己「正在写的文件」的字节写进**同一个** `currentEntryBytes`
/// 字段 ⇒ 该值在「worker A 的 3 MB」和「worker B 的 0.1 MB」之间来回跳。
/// 条目完成瞬间更明显：`processedBytes` 整条加上、`currentEntryBytes` 归零，
/// 但别的 worker 还在报自己的值 ⇒ 先跳高再跳低。
///
/// 修法：controller 记住历史最大 `fraction`，任何回退都钳到该值。
/// 进度条**只能涨、不能退**。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final controller = DownloadMigrationController.instance;

  DownloadMigrationProgress frame({
    required int processedMb,
    int inFlightMb = 0,
    int completed = 20,
    DownloadMigrationPhase phase = DownloadMigrationPhase.copying,
  }) =>
      DownloadMigrationProgress(
        completed: completed,
        total: 52,
        currentEntry: 'comic',
        phase: phase,
        processedBytes: processedMb * 1024 * 1024,
        totalBytes: 632 * 1024 * 1024,
        currentEntryBytes: inFlightMb * 1024 * 1024,
        currentEntryTotalBytes: 69 * 1024 * 1024,
      );

  setUp(() {
    controller.debugResetMonotonicFraction();
  });

  test('模拟 4 worker 交替上报：fraction 永不回退', () async {
    final seq = <DownloadMigrationProgress>[
      frame(processedMb: 400, inFlightMb: 3), // A 报 3 MB
      frame(processedMb: 400, inFlightMb: 0), // B 报 0.1 MB（这里用 0 近似）
      frame(processedMb: 400, inFlightMb: 9), // C 报 9 MB
      frame(processedMb: 400, inFlightMb: 1), // D 报 1 MB
      frame(processedMb: 469, inFlightMb: 0), // A 条目完成：整条计入、在飞归零
      frame(processedMb: 469, inFlightMb: 2),
    ];

    final seen = <double>[];
    for (final p in seq) {
      controller.debugApplyProgressForTest(p);
      seen.add(controller.progress!.fraction);
    }

    for (var i = 1; i < seen.length; i++) {
      expect(seen[i], greaterThanOrEqualTo(seen[i - 1]),
          reason: '第 $i 帧回退了：${seen[i - 1]} -> ${seen[i]}（这就是用户看到的抖动）');
    }
  });

  test('钳制后的值不超过 0.9（复制段上限）', () async {
    controller.debugApplyProgressForTest(frame(processedMb: 600, inFlightMb: 62));
    expect(controller.progress!.fraction, lessThanOrEqualTo(0.8));
  });

  test('阶段切换重置钳制（否则清理阶段会一上来就 100%）', () async {
    controller.debugApplyProgressForTest(frame(processedMb: 632, inFlightMb: 0));
    final copyPeak = controller.progress!.fraction;
    expect(copyPeak, greaterThan(0.75));

    // 进入清理：completed=0，字节仍满 ⇒ 应回到 0.9，不是沿用 copyPeak
    controller.debugApplyProgressForTest(
      frame(processedMb: 632, completed: 0, phase: DownloadMigrationPhase.cleaningUp),
    );
    expect(controller.progress!.fraction, closeTo(0.8, 0.001),
        reason: '换阶段必须重置钳制，清理段要从 0.8 起算（112 权重）');
  });

  test('debugResetMonotonicFraction 真的清空状态', () {
    controller.debugApplyProgressForTest(frame(processedMb: 500, inFlightMb: 0));
    expect(controller.debugMonotonicFraction, isNotNull);
    controller.debugResetMonotonicFraction();
    expect(controller.debugMonotonicFraction, isNull);
  });
  test('生产入口（start 的 onProgress）也走钳制 —— 改坏 start 必须变红', () async {
    // 这条锁「真实入口」：如果谁把 start() 里的 `_keepMonotonic(progress)`
    // 改回 `progress`，其它三条走 seam 的用例仍会绿，只有这条会红。
    //
    // 用注入 runner 直接驱动 controller.start 的 onProgress 回调。
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      onProgress?.call(frame(processedMb: 400, inFlightMb: 9));
      onProgress?.call(frame(processedMb: 400, inFlightMb: 0)); // 回退帧
      return const DownloadMigrationResult(
        movedEntries: 0,
        skippedEntries: 0,
        failures: <String>[],
        stopped: false,
        failedNames: <String>[],
        cleanupPendingNames: <String>[],
        allowCopyFallback: true,
      );
    };
    addTearDown(() => debugDownloadMigrationRunner = null);

    // 迁移在临时目录上跑（不需要真实文件：runner 是注入的）。
    final dir = await Directory.systemTemp.createTemp('mono_');
    addTearDown(() => dir.delete(recursive: true));

    await controller.start(from: dir.path, to: dir.path);
    // runner 跑完后 finally 会把 _progress 置 null，所以在 runner 内部抓不到；
    // 这里改为断言「钳制状态被记录过」：有回退帧就说明经过钳制。
    expect(controller.debugMonotonicFraction, isNotNull,
        reason: 'start() 的 onProgress 必须经过 _keepMonotonic');
  });
}

