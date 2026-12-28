/// 088 步骤 4：整目录 rename 的库优先级。
///
/// 语义：第 3 步 rename 把**源库本体**带进 `to`，它是最新、最权威的库；
/// `backup/download.db` 只是迁移前 seed 的副本，只能在目标库不存在/0 行时
/// 兜底上位。旧实现无条件用副本覆盖源库，方向正好反了。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _FakeDownloadLifecycle implements DownloadManagerLifecycle {
  _FakeDownloadLifecycle(this.path);

  @override
  String? path;

  int disposeCount = 0;
  int initCount = 0;

  @override
  void dispose() => disposeCount++;

  @override
  Future<void> init() async => initCount++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  late Directory workspace;
  late String fromPath;
  late String toPath;
  late _FakeDownloadLifecycle lifecycle;
  late List<String> writtenSettings;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogManager.clear();
    workspace = await Directory.systemTemp.createTemp('pk088_priority_');
    fromPath = p.join(workspace.path, 'old');
    toPath = p.join(workspace.path, 'new');
    await Directory(fromPath).create(recursive: true);
    // 活动库指向**源**根：迁移期间 settings[22] 仍是 from（「搬完才切」），
    // 快路径要求关掉的正是待搬的那个库。
    lifecycle = _FakeDownloadLifecycle(fromPath);
    downloadManagerLifecycle = lifecycle;
    writtenSettings = <String>[];
    debugDownloadMigrationWriteDownloadRoot = (String path) async {
      writtenSettings.add(path);
    };
  });

  tearDown(() async {
    downloadManagerLifecycle = null;
    debugDownloadMigrationWriteDownloadRoot = null;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄，留在临时目录即可。
    }
  });

  Future<void> writeFile(String root, String relative, String content) async {
    final file = File(p.join(root, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  /// 造一个真实 `download.db`，[rows] 条记录。
  Future<void> createDownloadDb(String root, int rows) async {
    await Directory(root).create(recursive: true);
    final dbPath = p.join(root, kDownloadDatabaseFileName);
    final existing = File(dbPath);
    if (await existing.exists()) {
      await existing.delete();
    }
    final db = sqlite3.open(dbPath);
    try {
      db.execute('create table if not exists download (id text primary key);');
      for (var i = 0; i < rows; i++) {
        db.execute("insert into download (id) values ('id$i');");
      }
    } finally {
      db.dispose();
    }
  }

  int? rowCount(String path) {
    Database? db;
    try {
      db = sqlite3.open(path, mode: OpenMode.readOnly);
      final rows = db.select('select count(*) as c from download;');
      final value = rows.isEmpty ? 0 : rows.first['c'];
      return value is num ? value.toInt() : 0;
    } catch (_) {
      return null;
    } finally {
      db?.dispose();
    }
  }

  List<File> dbBackupsIn(String root) => Directory(root)
      .listSync()
      .whereType<File>()
      .where((file) =>
          p.basename(file.path).startsWith('$kDownloadDatabaseFileName.bak-'))
      .toList();

  Future<void> writeMarker(int step) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      kDownloadMigrationWholeRenamePrefsKey,
      jsonEncode(<String, Object?>{
        'from': fromPath,
        'to': toPath,
        'backup': wholeRenameBackupPath(toPath),
        'step': step,
      }),
    );
  }

  test('目标库 3 行（rename 携带）、seed 副本 1 行 ⇒ 正式库 3 行，副本留档', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await writeFile(fromPath, 'comic-1/1.jpg', 'IMG1');
    await createDownloadDb(fromPath, 3);
    await writeFile(toPath, kNoMediaFileName, '');
    await createDownloadDb(toPath, 1);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.movedEntries, 2);
    expect(result.failures, isEmpty, reason: result.failures.join('\n'));
    expect(result.databaseStatus, DownloadDatabaseStatus.ok);
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 3,
        reason: 'rename 携带的源库必须是正式库');
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1), reason: 'seed 副本必须留档');
    expect(rowCount(backups.single.path), 1);
    expect(await File(p.join(toPath, kNoMediaFileName)).exists(), isTrue);
    // 快路径复核通过后自己把 settings 写到 to（迁移期间它还是 from）。
    expect(writtenSettings, <String>[toPath.replaceAll('\\', '/')]);
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
  });

  test('目标库 0 行、seed 副本 3 行 ⇒ 正式库 3 行（副本上位）', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await writeFile(fromPath, 'comic-1/1.jpg', 'IMG1');
    await createDownloadDb(fromPath, 0);
    await writeFile(toPath, kNoMediaFileName, '');
    await createDownloadDb(toPath, 3);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.movedEntries, 2);
    expect(result.failures, isEmpty, reason: result.failures.join('\n'));
    // 源库 0 行：没有记录要保护，gate 不承担库的搬运。
    expect(result.databaseStatus, DownloadDatabaseStatus.notApplicable);
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 3,
        reason: '目标 0 行时 seed 副本才允许上位');
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1));
    expect(rowCount(backups.single.path), 0, reason: '被替换的 0 行目标库留档，不丢');
  });

  test('P0-1 主路径：源 3 行 / seed 5 行 ⇒ 正式库 5 行，3 行留档', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(fromPath, 3);
    await writeFile(toPath, kNoMediaFileName, '');
    await createDownloadDb(toPath, 5);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.failures, isEmpty, reason: result.failures.join('\n'));
    expect(result.databaseStatus, DownloadDatabaseStatus.ok);
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 5,
        reason: 'seed 副本更大时必须上位，不能把大库降级');
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1));
    expect(rowCount(backups.single.path), 3, reason: '较小的目标库留档，不丢');
  });

  test('P0-1 主路径：源 5 行 / seed 3 行 ⇒ 正式库 5 行，3 行留档', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(fromPath, 5);
    await writeFile(toPath, kNoMediaFileName, '');
    await createDownloadDb(toPath, 3);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.failures, isEmpty, reason: result.failures.join('\n'));
    expect(result.databaseStatus, DownloadDatabaseStatus.ok);
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 5,
        reason: '源库更大时保留源库');
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1));
    expect(rowCount(backups.single.path), 3);
  });

  test('P0-1 自愈：目标 3 行 / 备份 5 行 ⇒ 备份上位，正式库 5 行、3 行留档', () async {
    await writeFile(toPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(toPath, 3);
    final backupPath = wholeRenameBackupPath(toPath);
    await writeFile(backupPath, kNoMediaFileName, '');
    await createDownloadDb(backupPath, 5);
    await writeMarker(4);

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'finished');
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 5);
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1));
    expect(rowCount(backups.single.path), 3);
  });

  test('P0-1 自愈：目标 5 行 / 备份 3 行 ⇒ 保留目标，正式库 5 行、3 行留档', () async {
    await writeFile(toPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(toPath, 5);
    final backupPath = wholeRenameBackupPath(toPath);
    await writeFile(backupPath, kNoMediaFileName, '');
    await createDownloadDb(backupPath, 3);
    await writeMarker(4);

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'finished');
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 5);
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1));
    expect(rowCount(backups.single.path), 3);
  });

  test('P2-2：gate 失败不写 failedNames；续跑仍能走整目录快路径', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await writeFile(fromPath, 'comic-1/1.jpg', 'IMG1');
    await createDownloadDb(fromPath, 5);
    // 目标多一个任意条目 ⇒ 第一次只能逐条目；shouldStop 立刻停，源保持原样。
    await writeFile(toPath, 'extra.txt', 'EXTRA');

    final first = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
      shouldStop: () => true,
    );
    expect(first.databaseStatus, DownloadDatabaseStatus.missing);
    expect(first.failedNames, isEmpty,
        reason: 'download.db 只能走 databaseStatus/databasePending');

    // 清掉挡路条目后重试：若 failedNames 带了 download.db，这里会被
    // retryEntries 挡住并 abort('retry_pending')，永远退回逐条目慢路径。
    await File(p.join(toPath, 'extra.txt')).delete();
    final retry = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
      retryEntries: first.failedNames.toSet(),
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isTrue);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason, 'ok');
    expect(retry.databaseStatus, DownloadDatabaseStatus.ok);
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 5);
  });

  test('崩溃自愈 step=4：目标库 3 行、备份库 1 行 ⇒ 保留目标库', () async {
    await writeFile(toPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(toPath, 3);
    final backupPath = wholeRenameBackupPath(toPath);
    await writeFile(backupPath, kNoMediaFileName, '');
    await createDownloadDb(backupPath, 1);
    await writeMarker(4);

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'finished');
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 3);
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1));
    expect(rowCount(backups.single.path), 1);
    expect(await Directory(backupPath).exists(), isFalse);
  });

  test('崩溃自愈 step=4：目标库 0 行、备份库 3 行 ⇒ 备份上位', () async {
    await writeFile(toPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(toPath, 0);
    final backupPath = wholeRenameBackupPath(toPath);
    await writeFile(backupPath, kNoMediaFileName, '');
    await createDownloadDb(backupPath, 3);
    await writeMarker(4);

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'finished');
    expect(rowCount(p.join(toPath, kDownloadDatabaseFileName)), 3);
    final backups = dbBackupsIn(toPath);
    expect(backups, hasLength(1));
    expect(rowCount(backups.single.path), 0);
  });
}
