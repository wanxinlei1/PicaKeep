/// 088 步骤 3/8：迁移终局库闸门。
///
/// 覆盖 `DownloadDatabaseStatus` 的五态：`missing` / `behind` / `ok` /
/// `notApplicable` / `unreadable`。全部在真实临时目录 + 真实 sqlite 库上跑。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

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

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogManager.clear();
    debugMigrationSpaceProbe = (_) async => 1 << 40;
    debugMigrationConcurrencyOverride = 1;
    workspace = await Directory.systemTemp.createTemp('pk088_gate_');
    fromPath = p.join(workspace.path, 'old');
    toPath = p.join(workspace.path, 'new');
    await Directory(fromPath).create(recursive: true);
  });

  tearDown(() async {
    debugMigrationSpaceProbe = null;
    debugMigrationConcurrencyOverride = 0;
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

  String logsText() =>
      LogManager.logs.map((log) => '${log.title} ${log.content}').join('\n');

  group('downloadDatabaseRowCount（步骤 1）', () {
    test('库不存在 → null；空库 → 0；有记录 → 行数', () async {
      expect(await downloadDatabaseRowCount(fromPath), isNull);

      await createDownloadDb(fromPath, 0);
      expect(await downloadDatabaseRowCount(fromPath), 0);

      File(p.join(fromPath, kDownloadDatabaseFileName)).deleteSync();
      await createDownloadDb(fromPath, 5);
      expect(await downloadDatabaseRowCount(fromPath), 5);
    });

    test('损坏的库 → null（不抛异常）', () async {
      await writeFile(fromPath, kDownloadDatabaseFileName, 'not a sqlite db');
      expect(await downloadDatabaseRowCount(fromPath), isNull);
    });
  });

  test('库未到位的日志用两段标签：同名根可区分（日志盲点回归）', () async {
    // `_logRootLabel` 一旦被改回 basename，两个都叫 `p` 的根在这里会打成
    // "fromRoot=p toRoot=p" —— 和事故日志一样的盲点。纯函数用例锁不住这一点，
    // 必须断言 gate 真正写出来的那行日志。
    final from = p.join(workspace.path, 'test', 'p');
    final to = p.join(workspace.path, '_migtest', 'p');
    await writeFile(from, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(from, 5);
    // 目标根不存在：库判 missing，走打日志的那条分支。
    final result = await migrateDownloadEntries(
      from: from,
      to: to,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.missing);
    final gateLine = LogManager.logs
        .map((log) => log.content)
        .where((content) => content.contains('databaseStatus=missing'))
        .toList();
    expect(gateLine, hasLength(1), reason: '库未到位必须留一行日志');
    expect(gateLine.single, contains('fromRoot=test/p'),
        reason: '父目录必须进标签，否则同名根判不出方向');
    expect(gateLine.single, contains('toRoot=_migtest/p'));
    expect(gateLine.single, isNot(contains('fromRoot=p ')),
        reason: '只剩 basename 等于事故日志里的盲点，回归了');
  });

  test('源 5 行、目标无库 ⇒ missing，failures 非空，源库仍在', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await writeFile(fromPath, 'comic-1/1.jpg', 'IMG1');
    await createDownloadDb(fromPath, 5);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.missing);
    expect(result.databaseSettled, isFalse);
    expect(result.failures, isNotEmpty);
    expect(result.failures.join('\n'), contains('库未到位'));
    // 088 复查 P2-2：库状态由 databaseStatus 承载，不能混进 failedNames，
    // 否则低存储续跑会被 retryEntries 挡掉整目录快路径。
    expect(result.failedNames, isNot(contains(kDownloadDatabaseFileName)));
    // 绝不删除源库：它是唯一的恢复依据。
    expect(
      await File(p.join(fromPath, kDownloadDatabaseFileName)).exists(),
      isTrue,
    );
    expect(logsText(), contains('databaseStatus=missing'));
    expect(logsText(), contains('sourceRows=5'));
    expect(logsText(), contains('targetRows=null'));
  });

  test('源 5 行、目标 3 行 ⇒ behind', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(fromPath, 5);
    await Directory(toPath).create(recursive: true);
    await createDownloadDb(toPath, 3);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.behind);
    expect(result.databaseSettled, isFalse);
    expect(result.failures.join('\n'), contains('目标 3 行 / 源 5 行'));
    expect(logsText(), contains('databaseStatus=behind'));
  });

  test('源 5 行、目标 5 行 ⇒ ok', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(fromPath, 5);
    await Directory(toPath).create(recursive: true);
    await createDownloadDb(toPath, 5);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.ok);
    expect(result.databaseSettled, isTrue);
    expect(result.failures, isEmpty);
  });

  test('源库不存在 ⇒ notApplicable', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.notApplicable);
    expect(result.databaseSettled, isTrue);
    expect(result.failures, isEmpty);
  });

  test('目标库损坏 ⇒ unreadable，不抛异常', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await createDownloadDb(fromPath, 5);
    await Directory(toPath).create(recursive: true);
    await writeFile(toPath, kDownloadDatabaseFileName, 'not a sqlite db');

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.unreadable);
    expect(result.databaseSettled, isFalse);
    expect(result.failures.join('\n'), contains('库未到位'));
    expect(logsText(), contains('databaseStatus=unreadable'));
    // 源库仍在。
    expect(
      await File(p.join(fromPath, kDownloadDatabaseFileName)).exists(),
      isTrue,
    );
  });

  test('源库损坏 ⇒ unreadable（不是 notApplicable），failures 非空，源库仍在', () async {
    await writeFile(fromPath, 'comic-0/1.jpg', 'IMG0');
    await writeFile(fromPath, kDownloadDatabaseFileName, 'not a sqlite db');

    // copy 模式：逐条目搬，源库不会被 rename 带走。
    final result = await migrateDownloadEntries(from: fromPath, to: toPath);

    expect(result.databaseStatus, DownloadDatabaseStatus.unreadable);
    expect(result.databaseStatus, isNot(DownloadDatabaseStatus.notApplicable));
    expect(result.databaseSettled, isFalse);
    expect(result.failures.join('\n'), contains('源库无法读取'));
    expect(logsText(), contains('databaseStatus=unreadable'));
    expect(
      await File(p.join(fromPath, kDownloadDatabaseFileName)).exists(),
      isTrue,
      reason: '读不了源库时绝不能删除它',
    );
  });

  test('源目录不存在 + 目标无库 ⇒ missing，追加 failure（不判 notApplicable）', () async {
    // 源目录被删干净（上次迁移已搬走），但目标根还没有库 —— 不能销账。
    await Directory(fromPath).delete(recursive: true);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.missing);
    expect(result.databaseSettled, isFalse);
    expect(result.failures.join('\n'), contains('库未到位'));
    expect(result.failedNames, isEmpty);
    expect(logsText(), contains('databaseStatus=missing'));
  });

  test('源目录不存在 + 目标库可用 ⇒ notApplicable（允许销账）', () async {
    await Directory(fromPath).delete(recursive: true);
    await createDownloadDb(toPath, 3);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.notApplicable);
    expect(result.databaseSettled, isTrue);
    expect(result.failures, isEmpty);
  });
}
