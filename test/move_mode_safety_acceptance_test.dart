/// 113 验收：move（存储紧张）模式的数据安全。
///
/// 真机上无法从外部注入 `debugMigrationRenameFails`（构建期 define 只能改并发，
/// 改不了 rename 行为），也无法造出真正的跨卷（K30i 只有一块 sdcardfs 共享卷）。
/// 所以 M2（强制 EXDEV 回退）与 M3（中途取消）在这里用注入 seam 覆盖，
/// 并逐条目断言硬规则：**严禁「源已删 + 目标不完整」**。
///
/// M1（同卷 rename）与 M4（空间不足禁回退）在别处：
/// - M1 走真机（profile 包 + 真实 1070 文件库）；
/// - M4 已由 `download_migration_copy_safety_test.dart` 的
///   「禁回退时 rename 失败 ⇒ 不调 _copyEntity、源保留」覆盖（含
///   `copyFallbackBlocked == 1`），本文件不重复写。
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:test/test.dart';

/// 与真机一致的条目数：真库 52 个作品目录（另加 download.db / .nomedia）。
const int kEntryCount = 52;

void main() {
  late Directory workspace;
  late String sourcePath;
  late String targetPath;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_113_');
    sourcePath = p.join(workspace.path, 'src');
    targetPath = p.join(workspace.path, 'dst');
    await Directory(sourcePath).create(recursive: true);
    debugResetRenameDiagnostics();
    debugMigrationRenameFails = null;
    debugMigrationEntryFails = null;
    debugMigrationAfterCopyPublish = null;
    debugMigrationSpaceProbe = null;
    debugLastSpaceCheck = null;
    debugMigrationConcurrencyOverride = 0;
  });

  tearDown(() async {
    debugResetRenameDiagnostics();
    debugMigrationRenameFails = null;
    debugMigrationEntryFails = null;
    debugMigrationAfterCopyPublish = null;
    debugMigrationSpaceProbe = null;
    debugLastSpaceCheck = null;
    debugMigrationConcurrencyOverride = 0;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });

  Future<void> writeFile(String root, String relative, String content) async {
    final file = File(p.join(root, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  /// 每条目 3 个文件、含一层子目录，尽量贴近真库「作品目录/卷/页」的形状。
  Future<void> seedEntries() async {
    for (var i = 0; i < kEntryCount; i++) {
      final name = 'entry-${i.toString().padLeft(2, '0')}';
      await writeFile(sourcePath, '$name/1/1.png', 'IMG$i-A');
      await writeFile(sourcePath, '$name/1/2.png', 'IMG$i-BB');
      await writeFile(sourcePath, '$name/cover.jpg', 'COVER$i');
    }
  }

  /// 某个顶层条目的「文件数 + 总字节」；目录不存在 ⇒ (0, 0)。
  ({int files, int bytes}) measure(String root, String entry) {
    final dir = Directory(p.join(root, entry));
    if (!dir.existsSync()) {
      return (files: 0, bytes: 0);
    }
    var files = 0;
    var bytes = 0;
    for (final entity in dir.listSync(recursive: true, followLinks: false)) {
      if (entity is File) {
        files++;
        bytes += entity.lengthSync();
      }
    }
    return (files: files, bytes: bytes);
  }

  /// master 侧快照（测试开始前量一次，之后不再依赖源目录）。
  Map<String, ({int files, int bytes})> snapshot() {
    final map = <String, ({int files, int bytes})>{};
    for (var i = 0; i < kEntryCount; i++) {
      final name = 'entry-${i.toString().padLeft(2, '0')}';
      map[name] = measure(sourcePath, name);
    }
    return map;
  }

  group('M2 强制 EXDEV 回退（4 并发，52 条目）', () {
    test('全部 rename 失败 ⇒ 走 copy+delete，dst 完整、源不残留、无「源删了目标不全」',
        () async {
      await seedEntries();
      final master = snapshot();
      final totalBytes = master.values.fold<int>(0, (a, b) => a + b.bytes);
      debugMigrationConcurrencyOverride = 4; // 与真机 conc=4 一致
      // 真机上无法注入；这里用既有 seam 让每个条目 rename 都抛 EXDEV(18)。
      debugMigrationRenameFails =
          (_) => const OSError('Cross-device link', 18);

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
      );

      // 1) 计数：52 条目全部 rename 失败、全部进入 copy 回退、无一被拦。
      final diag = downloadRenameDiagnostics;
      expect(diag.mode, 'move');
      expect(diag.renameSucceeded, 0);
      expect(diag.exdev, kEntryCount, reason: '52 条目各一次 EXDEV');
      expect(diag.renameFailed, kEntryCount);
      expect(diag.copyFallbacks, kEntryCount);
      expect(diag.copyFallbackBlocked, 0);
      expect(diag.copyVerifyFailures, 0);
      expect(diag.emptyTargets, 0);
      expect(result.movedEntries, kEntryCount);
      expect(result.failures, isEmpty);
      expect(result.stopped, isFalse);

      // 2) 逐条目：源不存在 ⇒ 目标完整；严禁「源没了 + 目标不全」。
      var forbidden = 0;
      var doubleCopy = 0;
      for (final entry in master.keys) {
        final src = measure(sourcePath, entry);
        final dst = measure(targetPath, entry);
        final dstComplete = dst.files == master[entry]!.files &&
            dst.bytes == master[entry]!.bytes &&
            dst.files > 0;
        final srcGone = src.files == 0;
        if (srcGone && !dstComplete) {
          forbidden++;
        }
        if (!srcGone && dstComplete) {
          doubleCopy++;
        }
      }
      expect(forbidden, 0,
          reason: '硬规则：任何条目都不允许「源已删 + 目标不完整」');
      expect(doubleCopy, 0, reason: 'copy+delete 完成后源必须消失');

      // 3) 汇总：目标总字节 == 源快照总字节；源目录里只剩空壳（没有文件）。
      final dstFiles = Directory(targetPath)
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .length;
      final dstBytes = Directory(targetPath)
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .fold<int>(0, (a, f) => a + f.lengthSync());
      expect(dstFiles, kEntryCount * 3);
      expect(dstBytes, totalBytes);
      final leftover = Directory(sourcePath)
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .toList();
      expect(leftover, isEmpty, reason: 'move 模式删源后源里不该再有文件');
    });
  });

  group('M3 中途取消（第 20 个条目后停止）', () {
    test('停止后逐条目满足「源存在 XOR 目标完整」，且不出现半搬状态', () async {
      await seedEntries();
      final master = snapshot();
      // 并发 1：停止点可精确断言到"第 20 个"。
      debugMigrationConcurrencyOverride = 1;
      // 进度单位是**文件数**（`seedEntries` 每条目 3 个文件），所以"第 20 个
      // 条目"对应 `completed == 20 × 3 == 60`；`movedEntries` 仍是条目数。
      final filesPerEntry = master.values.first.files;
      var stop = false;
      var movedAtStop = -1;

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
        // 等价于 UI 的「停止」：controller.requestStop() 置位后，
        // shouldStop 在下一个条目边界返回 true（已在飞的条目先落地）。
        shouldStop: () => stop,
        onProgress: (progress) {
          if (progress.phase == DownloadMigrationPhase.moving &&
              progress.completed >= 20 * filesPerEntry &&
              !stop) {
            stop = true;
            movedAtStop = progress.completed;
          }
        },
      );

      expect(result.stopped, isTrue);
      expect(movedAtStop, 20 * filesPerEntry);
      expect(result.movedEntries, 20, reason: '停止后不再开始新条目');
      expect(result.movedEntries, lessThan(kEntryCount));
      expect(result.failures, isEmpty);

      // 硬规则逐条目核对。
      var forbidden = 0;
      var srcOnly = 0;
      var dstOnly = 0;
      for (final entry in master.keys) {
        final src = measure(sourcePath, entry);
        final dst = measure(targetPath, entry);
        final dstComplete = dst.files == master[entry]!.files &&
            dst.bytes == master[entry]!.bytes &&
            dst.files > 0;
        final srcExists = src.files == master[entry]!.files &&
            src.bytes == master[entry]!.bytes;
        if (!srcExists && !dstComplete) {
          forbidden++;
        }
        if (srcExists && !dstComplete) {
          srcOnly++;
        }
        if (!srcExists && dstComplete) {
          dstOnly++;
        }
        // 源与目标同时"完整"就是双份，move 模式不该出现。
        expect(srcExists && dstComplete, isFalse,
            reason: '$entry 同时存在完整源与完整目标（双份）');
      }
      expect(forbidden, 0,
          reason: '硬规则：任何条目都不允许「源没了 + 目标不完整」');
      expect(dstOnly, 20, reason: '已搬条目：源消失、目标完整');
      expect(srcOnly, kEntryCount - 20, reason: '未搬条目：源完整、目标不存在');
    });
  });
}
