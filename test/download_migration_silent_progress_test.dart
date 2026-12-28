/// 098 · 迁移进度回调开销实验开关的单测。
///
/// 开关：`--dart-define=PICA_MIGRATION_SILENT_PROGRESS=1`
/// （单测用 [debugMigrationSilentProgressOverride] 覆盖，因为
/// `String.fromEnvironment` 是编译期常量）。
///
/// 三条契约：
/// 1. 关闭时 `onProgress` 正常回调（与改动前一致）；
/// 2. 打开时回调次数为 **0**，但迁移结果（条目/文件数/字节/库行）完全不变；
/// 3. 打开时**仍然走分块复制**（`copyFileWithProgress` 被调用），否则 A/B
///    会混入 `File.copy` 这个第二变量，实验数据不可用。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/file_copy_progress.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  late Directory workspace;
  late String sourcePath;
  late String targetPath;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_silent_');
    sourcePath = p.join(workspace.path, 'old');
    targetPath = p.join(workspace.path, 'new');
    await Directory(sourcePath).create(recursive: true);
    debugMigrationSilentProgressOverride = -1;
    debugCopyFileWithProgressCalls = 0;
    // 本文件测的是条目级 copy 适配器的静默进度 A/B；P12 文件级快路径
    // 不经过该适配器，显式关闭以保证 A/B 变量仍然唯一。
    debugFastCopyEnabled = false;
  });

  tearDown(() async {
    debugMigrationSilentProgressOverride = -1;
    debugCopyFileWithProgressCalls = 0;
    debugMigrationConcurrencyOverride = 0;
    debugFastCopyEnabled = true;
    if (await workspace.exists()) {
      await workspace.delete(recursive: true);
    }
  });

  Future<void> writeFile(String root, String relative, String content) async {
    final file = File(p.join(root, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  Future<List<String>> relativeFiles(String root) async {
    final result = <String>[];
    await for (final entity
        in Directory(root).list(recursive: true, followLinks: false)) {
      if (entity is File) {
        result.add(p.relative(entity.path, from: root).replaceAll('\\', '/'));
      }
    }
    result.sort();
    return result;
  }

  /// `download` 表带 `directory` / `size`：与 095 的真实 schema 同形，
  /// 这样 `_entityBytes` 会走库 `size` 而不是递归 stat（更接近真机路径）。
  Future<void> createDownloadDb(String root, int rows) async {
    await Directory(root).create(recursive: true);
    final dbPath = p.join(root, kDownloadDatabaseFileName);
    final db = sqlite3.open(dbPath);
    try {
      db.execute(
        'create table if not exists download '
        '(id text primary key, directory text, size real);',
      );
      for (var i = 0; i < rows; i++) {
        db.execute(
          "insert into download (id, directory, size) "
          "values ('id$i', 'comic-$i', 1.0);",
        );
      }
    } finally {
      db.dispose();
    }
  }

  Future<void> seedLibrary() async {
    for (var i = 0; i < 3; i++) {
      await writeFile(sourcePath, 'comic-$i/1.jpg', 'IMG$i-A');
      await writeFile(sourcePath, 'comic-$i/2.jpg', 'IMG$i-BB');
    }
    await createDownloadDb(sourcePath, 3);
    // controller 的 seed 步骤：迁移前目标根已有同一份库。
    await Directory(targetPath).create(recursive: true);
    await File(p.join(sourcePath, kDownloadDatabaseFileName))
        .copy(p.join(targetPath, kDownloadDatabaseFileName));
  }

  Future<({int files, int bytes})> measure(String root) async {
    final files = (await relativeFiles(root))
        .where((relative) => relative != kDownloadDatabaseFileName)
        .toList();
    var bytes = 0;
    for (final relative in files) {
      bytes += await File(p.join(root, relative)).length();
    }
    return (files: files.length, bytes: bytes);
  }

  test('开关关闭：onProgress 正常回调，结果正确', () async {
    await seedLibrary();
    debugMigrationSilentProgressOverride = 0;
    final progress = <DownloadMigrationProgress>[];

    final result = await migrateDownloadEntries(
      from: sourcePath,
      to: targetPath,
      onProgress: progress.add,
    );

    expect(progress, isNotEmpty, reason: '关闭开关时必须照旧回调');
    expect(
      progress.any((e) => e.phase == DownloadMigrationPhase.copying),
      isTrue,
      reason: '至少要有复制阶段的进度帧',
    );
    // 进度单位是**文件数**（3 本 × 2 个文件 = 6），不是条目数；
    // `movedEntries` 仍是条目口径（= 3，见下一行）。
    expect(progress.last.completed, 6);
    expect(progress.last.completed, progress.last.total);
    expect(result.movedEntries, 3);
    expect(result.failures, isEmpty);
    final dst = await measure(targetPath);
    expect(dst.files, 6);
    expect(dst.bytes, 6 + 7 + 6 + 7 + 6 + 7);
    expect(await downloadDatabaseRowCount(targetPath), 3);
    expect(migrationSilentProgressExperimentSuffix, isEmpty);
  });

  test('开关打开：onProgress 回调 0 次，结果与关闭时逐项一致', () async {
    await seedLibrary();
    debugMigrationSilentProgressOverride = 1;
    final progress = <DownloadMigrationProgress>[];

    final result = await migrateDownloadEntries(
      from: sourcePath,
      to: targetPath,
      onProgress: progress.add,
    );

    expect(progress, isEmpty, reason: '静默组不得调用任何一次 onProgress');
    expect(result.movedEntries, 3);
    expect(result.skippedEntries, 0);
    expect(result.failures, isEmpty);
    expect(result.failedNames, isEmpty);
    final dst = await measure(targetPath);
    expect(dst.files, 6);
    expect(dst.bytes, 6 + 7 + 6 + 7 + 6 + 7);
    expect(await downloadDatabaseRowCount(targetPath), 3);
    expect(migrationSilentProgressExperimentSuffix, ' silentProgress=1');
    expect(
      downloadRenameDiagnostics.summary,
      contains('silentProgress=1'),
      reason: '结束行必须能自证装的是哪一组',
    );
  });

  test('开关打开仍走分块复制（不得偷偷换成 File.copy）', () async {
    await seedLibrary();
    debugMigrationSilentProgressOverride = 1;

    await migrateDownloadEntries(
      from: sourcePath,
      to: targetPath,
      onProgress: (_) {},
    );

    expect(
      debugCopyFileWithProgressCalls,
      greaterThan(0),
      reason: 'B 组必须保留 onBytes 管线，否则 A/B 混入了 sendfile 变量',
    );
  });

  test('开关关闭且 onProgress 为 null：保持 File.copy 快路径（bench 口径）', () async {
    await seedLibrary();
    debugMigrationSilentProgressOverride = 0;

    final result = await migrateDownloadEntries(
      from: sourcePath,
      to: targetPath,
    );

    expect(result.movedEntries, 3);
    expect(result.failures, isEmpty);
    expect(
      debugCopyFileWithProgressCalls,
      0,
      reason: '097 bench 的 onProgress==null 必须继续走 entity.copy()',
    );
  });
}
