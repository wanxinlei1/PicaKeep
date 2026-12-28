/// 079 P0-7：M4（漫画换下载目录）的**任务级字节进度**。
///
/// 只测数据源与映射，不测搬移语义（那在 `download_directory_migration_test.dart`
/// 里）。重点四件事：
/// 1. `scanning` 阶段的比例必须是 0，且 0.9/0.1 的既有结果**逐字不变**；
/// 2. 预扫拿到 `totalBytes`；超预算 → 0（"未知"，不伪造）；
/// 3. 复制期 `processedBytes` 单调不减，skipped 计入、failed 不计入；
/// 4. 壳的 M4 adapter 把两个字段透传出去，速度/ETA 因此非空。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/migration_task.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late String sourcePath;
  late String targetPath;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_bytes_');
    sourcePath = p.join(workspace.path, 'old');
    targetPath = p.join(workspace.path, 'new');
    await Directory(sourcePath).create(recursive: true);
  });

  tearDown(() async {
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    debugMigrationEntryFails = null;
    debugMigrationConcurrencyOverride = 0;
    debugDownloadMigrationRunner = null;
    final controller = MigrationTaskController.instance;
    final current = controller.current;
    if (current != null) controller.finish(current.id);
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  Future<void> writeFile(String relative, String content) async {
    final file = File(p.join(sourcePath, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  group('进度模型', () {
    test('scanning 的 fraction 是 0.0；0.9/0.1 的结果与改前逐字相等', () {
      DownloadMigrationProgress progress(
        DownloadMigrationPhase phase, {
        int completed = 3,
        int total = 10,
      }) =>
          DownloadMigrationProgress(
            completed: completed,
            total: total,
            currentEntry: 'x',
            phase: phase,
          );

      expect(progress(DownloadMigrationPhase.scanning).fraction, 0.0);
      // 改前公式：copying → local*0.9、cleaningUp → 0.9+local*0.1、
      // moving → local。三行必须逐字不动。
      expect(progress(DownloadMigrationPhase.copying).fraction, closeTo(0.24, 1e-12));
      expect(progress(DownloadMigrationPhase.cleaningUp).fraction,
          closeTo(0.86, 1e-12));
      expect(progress(DownloadMigrationPhase.moving).fraction, closeTo(0.3, 1e-12));
      // 边界：total<=0 仍是 1（旧行为），scanning 也走同一个守卫。
      expect(progress(DownloadMigrationPhase.scanning, total: 0).fraction, 1);
    });

    test('新字段默认 0，且可显式给值', () {
      const bare = DownloadMigrationProgress(
        completed: 0,
        total: 0,
        currentEntry: '',
      );
      expect(bare.processedBytes, 0);
      expect(bare.totalBytes, 0);
      const withBytes = DownloadMigrationProgress(
        completed: 1,
        total: 2,
        currentEntry: 'a',
        processedBytes: 10,
        totalBytes: 20,
      );
      expect(withBytes.processedBytes, 10);
      expect(withBytes.totalBytes, 20);
    });
  });

  group('预扫', () {
    test('3 个文件（1/2/3 字节）→ totalBytes == 6，且首帧是 scanning', () async {
      await writeFile('a.jpg', 'A');
      await writeFile('b.jpg', 'BB');
      await writeFile('c.jpg', 'CCC');

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(result.movedEntries, 3);
      expect(events.first.phase, DownloadMigrationPhase.scanning);
      expect(events.first.processedBytes, 0, reason: '扫描字节不得当已写字节');
      expect(events.first.totalBytes, 0, reason: '扫完才赋值');
      expect(events.first.currentEntry, startsWith('正在统计大小…'));
      expect(events.first.currentEntry, contains('/3'));
      // 复制阶段拿到真实总量。
      final copying = events.where((e) => e.phase == DownloadMigrationPhase.copying);
      expect(copying, isNotEmpty);
      expect(copying.last.totalBytes, 6);
      expect(copying.last.processedBytes, 6);
    });

    test('3 个已知大小文件：totalBytes 与磁盘总量偏差 <1%', () async {
      // 三个文件分别 101 / 257 / 1021 字节；总量必须是 1379，而不是任何
      // `download.db.size` 的 MiB 估算值。0 字节偏差才满足 <1% 的验收线。
      await writeFile('a.bin', 'A' * 101);
      await writeFile('b.bin', 'B' * 257);
      await writeFile('c.bin', 'C' * 1021);

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(result.movedEntries, 3);
      final copying =
          events.where((e) => e.phase == DownloadMigrationPhase.copying);
      expect(copying, isNotEmpty);
      final total = copying.last.totalBytes;
      expect(total, 101 + 257 + 1021);
      expect((total - 1379).abs() / 1379, lessThan(0.01),
          reason: '偏差必须 <1%（实际 $total / 期望 1379）');
      expect(copying.last.processedBytes, total,
          reason: 'processedBytes 与 totalBytes 必须同源，结束时严格相等');
    });

    test('超预算 → totalBytes == 0，迁移照常完成（不阻断）', () async {
      await writeFile('a.jpg', 'A');
      await writeFile('b.jpg', 'BB');
      debugDownloadMigrationScanBudget = Duration.zero;

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(result.movedEntries, 2);
      expect(result.failures, isEmpty);
      expect(
        events.every((e) => e.totalBytes == 0),
        isTrue,
        reason: '超预算不得伪造总量',
      );
    });

    // 079 复查 should 1：预算检查不能只在"顶层条目之间"。一个巨型目录递归
    // 几万个文件时，只在条目边界检查会让 8 秒预算形同虚设。
    test('预算在**目录内部**也生效：单个巨型目录不会把预扫拖成无界', () async {
      for (var i = 0; i < 60; i++) {
        await writeFile('huge/$i.jpg', 'PAGE$i');
      }
      debugDownloadMigrationScanBudget = Duration.zero;

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty, reason: '预算中断不得变成迁移失败');
      expect(
        events.every((e) => e.totalBytes == 0),
        isTrue,
        reason: '目录内部超预算同样按“未知”处理',
      );
    });
  });

  group('复制期累计字节', () {
    test('processedBytes 单调不减，结束时等于总字节', () async {
      await writeFile('a/1.jpg', 'AAAA');
      await writeFile('b/1.jpg', 'BBBBBB');

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      final processed =
          events.map((e) => e.processedBytes).toList(growable: false);
      for (var i = 1; i < processed.length; i++) {
        expect(processed[i], greaterThanOrEqualTo(processed[i - 1]),
            reason: 'processedBytes 必须单调不减：$processed');
      }
      expect(processed.last, 10);
    });

    test('并发 4 下 processedBytes 仍单调不减', () async {
      debugMigrationConcurrencyOverride = 4;
      for (var i = 0; i < 20; i++) {
        await writeFile('comic-$i/1.jpg', 'PAGE$i');
      }

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      final processed =
          events.map((e) => e.processedBytes).toList(growable: false);
      for (var i = 1; i < processed.length; i++) {
        expect(processed[i], greaterThanOrEqualTo(processed[i - 1]));
      }
      expect(processed.last, greaterThan(0));
    });

    // 079 复查 must-fix 2：**大文件 + 多个小文件的混合尺寸**才暴露"在飞帧报
    // 大值、下一个落地帧回落"的回退。纯小文件尺寸接近，回退不可见。
    test('并发 4 + 1 大 N 小混合尺寸：逐帧单调不减（不得 1MB → 10B 回退）',
        () async {
      debugMigrationConcurrencyOverride = 4;
      // 1 个大文件（256 KiB）+ 12 个小文件（各 4 字节）。
      await writeFile('big.bin', 'X' * (256 * 1024));
      for (var i = 0; i < 12; i++) {
        await writeFile('small-$i.jpg', 'ABCD');
      }

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      final processed =
          events.map((e) => e.processedBytes).toList(growable: false);
      for (var i = 1; i < processed.length; i++) {
        expect(
          processed[i],
          greaterThanOrEqualTo(processed[i - 1]),
          reason: '第 $i 帧回退了（壳会清空速度样本）：$processed',
        );
      }
      expect(processed.last, 256 * 1024 + 12 * 4);
    });

    test('在飞帧不得把未落地的字节算进 processedBytes', () async {
      // 单条目（并发 1）也必须有同样的口径：在飞只体现在
      // `currentEntryBytes`，`processedBytes` 只在条目落地后才跳。
      await writeFile('big.bin', 'X' * (2 * 1024 * 1024));

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      for (final event in events) {
        if (event.phase == DownloadMigrationPhase.scanning) continue;
        expect(event.processedBytes, anyOf(0, 2 * 1024 * 1024),
            reason: 'processedBytes 只能是"条目落地前/后"两个值，'
                '在飞字节必须留在 currentEntryBytes 里');
      }
      expect(events.last.processedBytes, 2 * 1024 * 1024);
    });

    test('跳过口径：目标已存在且匹配 → 计入 processed', () async {
      await writeFile('a.jpg', 'AAAA');
      // 先跑一次把目标建好。
      await migrateDownloadEntries(from: sourcePath, to: targetPath);
      // 源里再放一份同样的（模拟上次复制成功但源没删干净）。
      await writeFile('a.jpg', 'AAAA');

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(result.skippedEntries, 1);
      expect(result.movedEntries, 0);
      final copying =
          events.where((e) => e.phase == DownloadMigrationPhase.copying);
      expect(copying.last.processedBytes, 4, reason: 'skipped 也要计入');
    });

    test('失败口径：注入失败 → processed 不增加', () async {
      await writeFile('ok.jpg', 'AAAA');
      await writeFile('bad.jpg', 'BBBB');
      debugMigrationEntryFails = (name) => name == 'bad.jpg';

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(result.failures, isNotEmpty);
      final copying =
          events.where((e) => e.phase == DownloadMigrationPhase.copying);
      expect(copying.last.processedBytes, 4,
          reason: '失败条目不计入（下次还要重试）');
    });

    test('低存储模式同样累计字节，清理阶段保留已搬字节', () async {
      await writeFile('a.jpg', 'AAAA');
      await writeFile('b.jpg', 'BBBB');

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
        onProgress: events.add,
      );

      expect(events.last.phase, DownloadMigrationPhase.moving);
      expect(events.last.processedBytes, 8);
      expect(events.last.totalBytes, 8);
    });

    test('默认模式清理阶段带上 processedBytes/totalBytes（视图才能冻结速度/显示剩余量）',
        () async {
      await writeFile('a.jpg', 'AAAA');

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      final cleaning =
          events.where((e) => e.phase == DownloadMigrationPhase.cleaningUp);
      expect(cleaning, isNotEmpty);
      expect(cleaning.last.totalBytes, 4);
      expect(cleaning.last.processedBytes, cleaning.last.totalBytes);
    });

    test('copyDirectoryContents 不预扫（既有断言必须保持绿）', () async {
      await writeFile('a.jpg', 'A');
      await writeFile('b.jpg', 'BB');

      final phases = <DownloadMigrationPhase>[];
      await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) => phases.add(progress.phase),
      );

      expect(phases, everyElement(DownloadMigrationPhase.copying));
      expect(phases.any((phase) => phase == DownloadMigrationPhase.scanning),
          isFalse);
    });
  });

  group('壳的 M4 adapter 透传', () {
    test('processedBytes/totalBytes 与注入值一致，且速度/ETA 非空', () async {
      final controller = MigrationTaskController.instance;
      // 壳的 2 秒滑窗需要两次间隔 ≥500ms、且都在 2 秒内的样本：用可变假
      // 时钟推进，不能用"先真时间、后假时间"（时间倒退会被当成同一采样点）。
      var now = DateTime(2026, 10, 22, 12, 0, 0);
      MigrationTaskController.debugClock = () => now;
      addTearDown(() => MigrationTaskController.debugClock = DateTime.now);

      debugDownloadMigrationRunner = ({
        required String from,
        required String to,
        required bool deleteSourceAsWeGo,
        void Function(DownloadMigrationProgress)? onProgress,
        bool Function()? shouldStop,
        Set<String>? retryEntries,
        Set<String>? cleanupEntries,
      }) async {
        void report(int done, int bytes, {String name = 'x'}) =>
            onProgress?.call(DownloadMigrationProgress(
              completed: done,
              total: 3,
              currentEntry: name,
              phase: DownloadMigrationPhase.copying,
              processedBytes: bytes,
              totalBytes: 30,
            ));
        report(1, 10);
        // 2 秒窗口：间隔必须 < 2s，否则首个样本会被剪掉只剩一个样本，
        // 速度恒为 null（旧用例推进 5 秒，是 5 秒窗口时代的写法）。
        now = now.add(const Duration(seconds: 1));
        report(2, 20);
        return const DownloadMigrationResult(
          movedEntries: 3,
          skippedEntries: 0,
          failures: <String>[],
          stopped: false,
        );
      };

      final seen = <MigrationProgress>[];
      void listener() {
        final progress = controller.progress;
        if (progress != null) seen.add(progress);
      }

      controller.addListener(listener);
      addTearDown(() => controller.removeListener(listener));

      await DownloadMigrationController.instance.start(
        from: '/from',
        to: '/to',
      );

      // `finish()` 会按 077 契约清空 rates（`stage` 变 `done`），所以只能看
      // 运行态那一帧。
      final withBytes = seen
          .where((e) => e.totalBytes == 30 && e.stage == 'copying')
          .toList();
      expect(withBytes, isNotEmpty, reason: 'adapter 必须透传两个字节字段');
      expect(withBytes.last.processedBytes, 20);
      // 壳的 2 秒滑窗要求两次样本间隔 ≥500ms、落在同一窗口内且 delta>0；
      // 上面已用假时钟推进 1 秒，所以第二帧必须已经算得出速度与 ETA。
      expect(withBytes.last.bytesPerSecond, isNotNull,
          reason: '两次 ≥500ms 的字节样本之后必须算得出速度');
      expect(withBytes.last.eta, isNotNull);
    });
  });
}
