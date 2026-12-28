/// 081 P0：整目录 rename 快路径（含回滚与崩溃自愈）。
///
/// 全部在真实临时目录上跑真实 rename；活动库用 [DownloadManagerLifecycle]
/// 假实现（085 B4），因此不需要 path_provider / sqlite 插件。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

/// 活动库生命周期的假实现：只记录关/开次数，可注入「关库时删掉目标库」。
class _FakeDownloadLifecycle implements DownloadManagerLifecycle {
  _FakeDownloadLifecycle(this.path);

  @override
  String? path;

  int disposeCount = 0;
  int initCount = 0;
  void Function()? onDispose;
  void Function()? onInit;

  @override
  void dispose() {
    disposeCount++;
    onDispose?.call();
  }

  @override
  Future<void> init() async {
    initCount++;
    onInit?.call();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 生产代码用 `package:sqlite3` 直接读 `download.db`；Windows 测试机必须先把
  // 原生库指到仓库自带的 `windows/sqlite3.dll`（与既有迁移测试同一套做法）。
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  /// 迁移入口会把路径归一化成 `/`（磁盘上 Android 也长这样）。
  String norm(String path) => path.replaceAll('\\', '/');

  late Directory workspace;
  late String fromPath;
  late String toPath;
  late _FakeDownloadLifecycle lifecycle;
  late List<String> writtenSettings;
  late String previousDownloadRoot;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    debugResetRenameDiagnostics();
    debugWholeRenameStepFails = null;
    debugWholeRenameStepPause = null;
    debugWholeRenameAfterCoreRename = null;
    debugLastSpaceCheck = null;
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    LogManager.clear();

    workspace = await Directory.systemTemp.createTemp('pk81_whole_');
    fromPath = p.join(workspace.path, 'old');
    toPath = p.join(workspace.path, 'new');
    await Directory(fromPath).create(recursive: true);

    previousDownloadRoot = appdata.settings[22];
    // 活动库指向**源**根，不是目标根。
    //
    // 088 收官后设置页/任务壳都改成「迁移跑完且库到位之后」才写 settings[22]，
    // 所以迁移期间 settings[22] 仍等于 from、`DownloadManager.path` 也是 from。
    // 整目录快路径的前置条件因此要求"活动库开在源根"（关掉的必须是待搬的那个
    // 库），目标根由快路径自己复核通过后再写进 settings 并 init()。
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
    debugWholeRenameStepFails = null;
    debugWholeRenameStepPause = null;
    debugWholeRenameAfterCoreRename = null;
    debugMigrationRenameFails = null;
    debugLastSpaceCheck = null;
    debugResetRenameDiagnostics();
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    appdata.settings[22] = previousDownloadRoot;
    downloadManager.dispose();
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

  /// 造一个真实可读的 `download.db`（088 第 4 步优先级测试需要真实行数）。
  Future<void> createRealDownloadDb(String root, int rows) async {
    await Directory(root).create(recursive: true);
    final dbPath = p.join(root, kDownloadDatabaseFileName);
    // seedSource/seedTarget 先写了文本夹具；sqlite 不会覆盖非库文件。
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

  /// 只读数一份库的行数；不是 sqlite 库（如文本夹具）返回 null。
  int? dbRowsAt(String path) {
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

  /// 源：一个源旧库 + `comics` 个漫画目录（每本一张页图）。
  Future<void> seedSource({int comics = 3}) async {
    await writeFile(fromPath, kDownloadDatabaseFileName, 'SOURCE_DB');
    for (var i = 0; i < comics; i++) {
      await writeFile(fromPath, 'comic-$i/1.jpg', 'IMG$i');
    }
  }

  /// 目标：模拟「seedDownloadDatabase + applyRoot 之后」的样子。
  Future<void> seedTarget({
    List<String> extra = const <String>[],
    String dbContent = 'TARGET_DB',
  }) async {
    await writeFile(toPath, kDownloadDatabaseFileName, dbContent);
    await writeFile(toPath, kNoMediaFileName, '');
    for (final name in extra) {
      await writeFile(toPath, name, 'EXTRA');
    }
  }

  Future<void> writeMarker(int step, {String? backup}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      kDownloadMigrationWholeRenamePrefsKey,
      jsonEncode(<String, Object?>{
        'from': fromPath,
        'to': toPath,
        'backup': backup ?? wholeRenameBackupPath(toPath),
        'step': step,
      }),
    );
  }

  Future<String?> readMarker() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(kDownloadMigrationWholeRenamePrefsKey);
  }

  List<File> dbBackupsIn(String root) => Directory(root)
      .listSync()
      .whereType<File>()
      .where((file) =>
          p.basename(file.path).startsWith('$kDownloadDatabaseFileName.bak-'))
      .toList();

  String logsText() =>
      LogManager.logs.map((log) => '${log.title} ${log.content}').join('\n');

  test('活动库指向源根（搬完才切）⇒ 快路径命中，并自己把 settings 写到 to', () async {
    // 这条用例钉的就是"缺口 1"：设置页与任务壳都改成「迁移跑完且库到位之后」
    // 才写 settings[22]，所以迁移期间 `lifecycle.path == from`。旧前置条件
    // 要求它等于 to，于是每次首次迁移都 abort('path_not_switched')、退回
    // 逐条目（470 目录实测 322 s）。
    await seedSource(comics: 4);
    await createRealDownloadDb(fromPath, 2);
    await seedTarget();
    await createRealDownloadDb(toPath, 1);
    debugResetRenameDiagnostics();

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason, 'ok');
    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isTrue);
    expect(result.movedEntries, 4);
    expect(result.databaseStatus, DownloadDatabaseStatus.ok);
    // 设置由快路径自己写，且恰好一次；调用方看到已是 to 会幂等跳过。
    expect(writtenSettings, <String>[norm(toPath)]);
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    expect(await Directory(fromPath).exists(), isFalse);
  });

  test('整目录 rename 后字节不符 ⇒ 回滚、源保留、不写 settings、不建库', () async {
    await seedSource(comics: 3);
    await createRealDownloadDb(fromPath, 2);
    await seedTarget();
    await createRealDownloadDb(toPath, 1);
    // rename 返回成功之后往目标塞一个字节 → 目标"多"了内容，判据必须发现。
    debugWholeRenameAfterCoreRename = (String step) async {
      if (step != 'after_core_rename') return;
      await writeFile(toPath, 'ghost.bin', 'EXTRA');
    };

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenameFailures, 1);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'byte_mismatch');
    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isFalse);
    // 内容退回源、目标恢复原样：回滚完成之后才可能进逐条目，所以这里
    // 只看"有没有丢东西"—— 漫画最终都在 to，源库也从未被删。
    expect(
      File(p.join(toPath, kDownloadDatabaseFileName)).existsSync(), isTrue,
      reason: '目标库（迁移前那份）必须在回滚后回到编号位置',
    );
    expect(
        File(p.join(fromPath, kDownloadDatabaseFileName)).existsSync(), isTrue,
        reason: '源库是唯一恢复依据，绝不能被删');
    for (var i = 0; i < 3; i++) {
      expect(File(p.join(toPath, 'comic-$i', '1.jpg')).existsSync(), isTrue);
    }
    // 设置从未被写：配置与活动库都还指向源。
    expect(writtenSettings, isEmpty);
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    expect(await readMarker(), isNull);
    // 退回逐条目后内容仍然搬完（慢路径兜底）。
    // 库闸门在慢路径上会另报 `behind`（entry-by-entry 的既有语义，单测没有
    // 调用方 seed），不在本条要测的范围内 —— 这里只看搬运本身没丢东西。
    expect(result.movedEntries, greaterThan(0));
  });

  test('rename 前量不到源 ⇒ 不关库、不搬、直接回退逐条目', () async {
    await seedSource(comics: 2);
    await seedTarget();
    // 源目录里有链接：`_summarizeDirectory` 拒绝判等（抛异常），快路径放弃。
    final linkPath = p.join(fromPath, 'link-to-somewhere');
    try {
      await Link(linkPath).create(p.join(workspace.path, 'nowhere'));
    } on FileSystemException {
      return; // 无建链接权限（Windows 非管理员）时跳过本用例
    }

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'source_measure_failed');
    expect(lifecycle.disposeCount, 0, reason: '零副作用，不得关库');
    expect(lifecycle.initCount, 0);
    expect(writtenSettings, isEmpty);
    // 逐条目照常搬（链接也被当成一个条目搬走，所以这里只断言底限）。
    expect(result.movedEntries, greaterThanOrEqualTo(2));
  });

  test('整目录路径成功：一次 rename、跳过预扫、源整体消失、目标内容一致', () async {
    await seedSource(comics: 30);
    // B7：目标里已有 .bak-* 也必须放行，否则 P0 会永久失效。
    await seedTarget(extra: <String>['download.db.bak-20260101-000000']);
    // 088 步骤 4：用真实库行数验证优先级。源库 3 行（rename 携带、权威），
    // 目标库 1 行（seed 副本、只能兜底）。
    await createRealDownloadDb(fromPath, 3);
    await createRealDownloadDb(toPath, 1);
    final events = <DownloadMigrationProgress>[];

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
      onProgress: events.add,
    );

    expect(result.movedEntries, 30);
    expect(result.failures, isEmpty);
    expect(result.stopped, isFalse);
    // 085 B5 复查：整目录路径没有 spaceCheck，结果与日志都必须是 not_applicable，
    // 不能取默认值 ok 与入口日志的 copyFallback 结论互相矛盾。
    expect(result.allowCopyFallback, isTrue);
    expect(result.spaceReason, 'not_applicable');
    expect(logsText(), contains('not_applicable'));

    // 081 P0 / 082 复查：整目录成功时**不得**先做空间预检（Android 上 6.4 s）。
    expect(debugLastSpaceCheck, isNull, reason: '整目录 rename 不需要空间，不该付递归预扫');

    // P1 诊断：走了整目录且成功（reset 也被覆盖到）。
    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isTrue);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAttempts, 1);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameFailures, 0);
    expect(downloadRenameDiagnostics.summary, contains('wholeDir=yes'));
    expect(downloadRenameDiagnostics.summary, contains('wholeDirReason=ok'));
    expect(downloadRenameDiagnostics.mode, 'move');

    // 源整体消失，目标内容逐条一致。
    expect(await Directory(fromPath).exists(), isFalse);
    for (var i = 0; i < 30; i++) {
      expect(
        File(p.join(toPath, 'comic-$i', '1.jpg')).readAsStringSync(),
        'IMG$i',
      );
    }
    // 088 步骤 4（**刻意语义反转**）：rename 携带过来的源库（3 行）才是正式库；
    // seed 副本（1 行）只能留档为 `.bak-*`。旧断言写的是「seed 出来的目标库
    // 成为正式库、源旧库留档」—— 那正是把迁移窗口内新写入整体降级的错误方向，
    // 必须反转，不能按旧断言"修回去"。
    expect(result.databaseStatus, DownloadDatabaseStatus.ok);
    expect(dbRowsAt(p.join(toPath, kDownloadDatabaseFileName)), 3,
        reason: 'rename 携带的源库必须是正式库');
    final backups = dbBackupsIn(toPath);
    expect(backups.length, 2, reason: '预置的 .bak + seed 副本留档');
    expect(backups.map((file) => file.readAsStringSync()), contains('EXTRA'));
    expect(
      backups.where((file) => dbRowsAt(file.path) == 1),
      hasLength(1),
      reason: 'seed 副本（1 行）留档，不丢',
    );
    expect(
      backups.where((file) => dbRowsAt(file.path) == 3),
      isEmpty,
      reason: '源库（3 行）不得被降级成 .bak-*',
    );
    // .nomedia 从备份归位到新根。
    expect(File(p.join(toPath, kNoMediaFileName)).existsSync(), isTrue);

    // 活动库：关一次、开一次。
    //
    // 088 收官：settings 由**快路径自己**写（复核通过 → 写 settings → init）。
    // 迁移期间 settings 还是 from，如果这里不写就直接 init()，生产代码会在
    // 已经被搬走的 from 上重建空目录 + 空库。调用方看到 settings 已是 to 会
    // 幂等跳过，所以这里恰好一行、且必须是 to。
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    expect(writtenSettings, <String>[norm(toPath)]);
    expect(await readMarker(), isNull);
    expect(
      await Directory(wholeRenameBackupPath(toPath)).exists(),
      isFalse,
      reason: '成功后备份必须清掉',
    );

    // 085 B6：整目录成功时**不得**再付费做 6.4 s 预扫。
    expect(
      events.any((event) => event.phase == DownloadMigrationPhase.scanning),
      isFalse,
    );
    expect(events.first.phase, DownloadMigrationPhase.moving);
    expect(events.first.completed, 0);
    expect(events.last.completed, 30);
  });

  test('空目标 ⇒ 简化路径：一次 rename 完成，不写 marker、不走 backup', () async {
    await seedSource(comics: 30);
    // 088 复查 P1-1：这里用真实库，否则会被 gate 正确判 unreadable。
    await createRealDownloadDb(fromPath, 3);
    // 真机「来回切目录」现场：上次迁移已把内容搬走，目标只剩一个空目录。
    // 目录必须**已存在**：入口会先 create，但真机上通常是上次 init() 建的。
    await Directory(toPath).create(recursive: true);
    final events = <DownloadMigrationProgress>[];

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
      onProgress: events.add,
    );

    expect(result.movedEntries, 30);
    expect(result.skippedEntries, 0);
    expect(result.failures, isEmpty);
    expect(result.stopped, isFalse);
    expect(result.allowCopyFallback, isTrue);
    expect(result.spaceReason, 'not_applicable');

    // P1 诊断：简化路径同样是一次成功的整目录 rename。诊断契约把成功的
    // reason 归一成 `ok`（不是 target_empty，也不是任何失败原因）。
    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isTrue);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAttempts, 1);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameFailures, 0);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason, 'ok');
    expect(downloadRenameDiagnostics.summary, contains('wholeDir=yes'));
    expect(downloadRenameDiagnostics.summary, contains('wholeDirReason=ok'));
    // 整目录 rename 不需要空间：不得先付递归预扫。
    expect(debugLastSpaceCheck, isNull);

    // 源整体消失；目标里 30 个目录内容逐条一致，源库也随 rename 落到 to。
    expect(await Directory(fromPath).exists(), isFalse);
    for (var i = 0; i < 30; i++) {
      expect(
        File(p.join(toPath, 'comic-$i', '1.jpg')).readAsStringSync(),
        'IMG$i',
      );
    }
    expect(result.databaseStatus, DownloadDatabaseStatus.ok);
    expect(dbRowsAt(p.join(toPath, kDownloadDatabaseFileName)), 3);

    // 简化路径没有 backup 旁路，也不产生库备份残留，更没有崩溃 marker。
    expect(await Directory(wholeRenameBackupPath(toPath)).exists(), isFalse);
    expect(dbBackupsIn(toPath), isEmpty);
    expect(await readMarker(), isNull);

    // 活动库：关一次、开一次；settings 由快路径写（迁移期间仍是 from）。
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    expect(writtenSettings, <String>[norm(toPath)]);

    // 不逐条目：只有整目录开始/完成两帧，且没有 scanning。
    expect(
      events.any((event) => event.phase == DownloadMigrationPhase.scanning),
      isFalse,
    );
    expect(events.first.phase, DownloadMigrationPhase.moving);
    expect(events.first.completed, 0);
    expect(events.last.completed, 30);
  });

  test('空目标 + rename 失败（注入）⇒ 重开库、源保留、返回 null 回退逐条目', () async {
    await seedSource(comics: 2);
    await Directory(toPath).create(recursive: true);
    debugWholeRenameStepFails =
        (String step) => step == 'source_to_target' ? 'injected' : null;

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isFalse);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAttempts, 1);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameFailures, 0);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'rename_failed_empty_target');

    // 关库后失败必须把库开回来，否则后面的迁移/下载全程没有活动库。
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    expect(writtenSettings, isEmpty);
    expect(await readMarker(), isNull);
    expect(await Directory(wholeRenameBackupPath(toPath)).exists(), isFalse);

    // rename 失败不丢源：源根与源库都还在，逐条目把两个目录搬过去。
    expect(await Directory(fromPath).exists(), isTrue);
    expect(
        File(p.join(fromPath, kDownloadDatabaseFileName)).existsSync(), isTrue);
    expect(result.movedEntries, 2);
    expect(File(p.join(toPath, 'comic-0', '1.jpg')).existsSync(), isTrue);
    expect(File(p.join(toPath, 'comic-1', '1.jpg')).existsSync(), isTrue);
  });

  test('目标多一个任意条目 ⇒ 不走整目录，回退逐条目', () async {
    await seedSource(comics: 1);
    await seedTarget(extra: <String>['extra.txt']);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isFalse);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'target_not_empty');
    expect(downloadRenameDiagnostics.wholeDirectorySuffix,
        contains('wholeDir=no'));
    expect(lifecycle.disposeCount, 0, reason: '前置条件不过不得关库');
    expect(lifecycle.initCount, 0);
    expect(writtenSettings, isEmpty);
    // 逐条目仍然把内容搬完。
    expect(result.movedEntries, 1);
    expect(File(p.join(toPath, 'extra.txt')).readAsStringSync(), 'EXTRA');
    expect(File(p.join(toPath, 'comic-0', '1.jpg')).existsSync(), isTrue);
  });

  test('目标里有 download.db-journal ⇒ 不走整目录（journal_present）', () async {
    await seedSource(comics: 1);
    await seedTarget(extra: <String>['download.db-journal']);

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isFalse);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'journal_present');
    expect(lifecycle.disposeCount, 0);
    expect(result.movedEntries, 1);
  });

  test('源与目标嵌套 ⇒ 不走整目录', () async {
    await seedSource(comics: 1);
    toPath = p.join(fromPath, 'nested', 'new');
    await seedTarget();

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isFalse);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'target_inside_source');
    expect(lifecycle.disposeCount, 0);
    expect(result.movedEntries, 1);
    expect(File(p.join(toPath, 'comic-0', '1.jpg')).existsSync(), isTrue);
  });

  test('第 3 步 rename 失败 ⇒ backup 还原、库重开、回退逐条目且不丢内容', () async {
    await seedSource(comics: 2);
    await seedTarget();
    debugWholeRenameStepFails =
        (String step) => step == 'source_to_target' ? 'injected' : null;

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isFalse);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAttempts, 1);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameFailures, 1);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'rename_failed');
    // 活动库：关一次 + 失败后重开一次。
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    expect(writtenSettings, isEmpty);
    expect(await readMarker(), isNull);

    // backup 已改回目标：没有残留的迁移旁路目录。
    expect(await Directory(wholeRenameBackupPath(toPath)).exists(), isFalse);
    // 逐条目把内容搬完，源库留在源目录。
    expect(result.movedEntries, 2);
    expect(File(p.join(toPath, 'comic-0', '1.jpg')).existsSync(), isTrue);
    expect(File(p.join(toPath, 'comic-1', '1.jpg')).existsSync(), isTrue);
    expect(File(p.join(toPath, kDownloadDatabaseFileName)).readAsStringSync(),
        'TARGET_DB');
    expect(
        File(p.join(fromPath, kDownloadDatabaseFileName)).existsSync(), isTrue);
  });

  test('第 3 步 rename 失败且目标无法还原 ⇒ 写回 from、开旧库、抛异常、备份+marker 保留', () async {
    await seedSource(comics: 2);
    await seedTarget();
    // 核心 rename 失败前把 to 重新建出来：backup → to 的还原必失败
    //（`_restoreWholeRenameTarget` 见到 `to` 已存在就返回 false）。
    debugWholeRenameStepFails = (String step) {
      if (step != 'source_to_target') return null;
      Directory(toPath).createSync();
      return 'injected';
    };
    final initPaths = <String>[];
    lifecycle.onInit = () {
      final currentPath = lifecycle.path!;
      initPaths.add(currentPath);
      // 模拟生产 `_initDb()`：当前根没有库就建一个空库。如果 settings 没先写回
      // from，这里就会在 to 上建库 —— 正是第 1 条要防的事故。
      final dbFile = File(p.join(currentPath, kDownloadDatabaseFileName));
      if (!dbFile.existsSync()) {
        dbFile.writeAsStringSync('EMPTY_DB');
      }
    };
    debugDownloadMigrationWriteDownloadRoot = (String path) async {
      writtenSettings.add(path);
      lifecycle.path = norm(path);
    };

    Object? failure;
    try {
      await migrateDownloadEntries(
        from: fromPath,
        to: toPath,
        deleteSourceAsWeGo: true,
      );
    } catch (e) {
      failure = e;
    }

    expect(failure, isA<DownloadMigrationException>());
    final message = (failure! as DownloadMigrationException).message;
    expect(message, contains(norm(fromPath)));
    expect(message, contains('备份'));
    // 顺序契约：settings 写回 from 之后才 init 打开源库。
    expect(writtenSettings, <String>[norm(fromPath)]);
    expect(initPaths, <String>[norm(fromPath)]);
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    // 绝不能在 to 上新建空库（470 条记录孤儿化的直接原因）。
    expect(
        File(p.join(toPath, kDownloadDatabaseFileName)).existsSync(), isFalse,
        reason: '不能在空 to 上建库');
    // 源内容原样保留。
    expect(File(p.join(fromPath, 'comic-0', '1.jpg')).existsSync(), isTrue);
    expect(File(p.join(fromPath, 'comic-1', '1.jpg')).existsSync(), isTrue);
    // 备份与 marker 都保留，留给下次冷启动自愈 / 人工恢复。
    expect(await Directory(wholeRenameBackupPath(toPath)).exists(), isTrue,
        reason: '不允许清掉备份里的真库');
    expect(await readMarker(), isNotNull, reason: '回滚失败不得清 marker');
    // 抛异常路径也必须收口窗口标志。
    expect(debugWholeRenameInFlight, isFalse);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameFailures, 1);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAbortReason,
        'rollback_failed');
  });

  test('整目录窗口内 init ⇒ 不触发恢复、marker 保留、不还原目标', () async {
    await seedSource(comics: 3);
    await seedTarget();
    final entered = Completer<void>();
    final release = Completer<void>();
    debugWholeRenameStepPause = (String step) async {
      if (step != 'marker_written') return;
      entered.complete();
      await release.future;
    };

    final migration = migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );
    await entered.future.timeout(const Duration(seconds: 5));

    expect(debugWholeRenameInFlight, isTrue);
    // 窗口内别的页面 init 会走到这个读点。没有进程内标志时，step=2 的恢复会
    // 把 to 改名回 backup / 或直接把 marker 清掉，第 3 步必 ENOTEMPTY。
    final action = await recoverDownloadMigrationWholeRenameMarker();
    expect(action, 'in_progress');

    // 再走一次真实 `DownloadManager.init()`（窗口内可达的 6 个页面都走它）；
    // 设置指向无关探针目录，避免测试自己往 to 里建库。
    final previousRoot = appdata.settings[22];
    appdata.settings[22] = p.join(workspace.path, 'window_probe');
    await downloadManager.init();
    appdata.settings[22] = previousRoot;
    downloadManager.dispose();

    expect(await readMarker(), isNotNull, reason: '进行中的 marker 不得被清');
    expect(await Directory(toPath).exists(), isTrue,
        reason: '不得把进行中的目标改名回 backup');
    expect(await Directory(wholeRenameBackupPath(toPath)).exists(), isFalse);
    expect(lifecycle.initCount, 0, reason: '窗口内不得重开活动库');

    release.complete();
    final result = await migration;
    expect(result.movedEntries, 3);
    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isTrue);
    expect(debugWholeRenameInFlight, isFalse);
    expect(await readMarker(), isNull);
  });

  test('第 4 步两边都无可用库 ⇒ 不回滚，保留目标并交给 gate 报 unreadable', () async {
    await seedSource(comics: 3);
    await seedTarget();
    // 第 2 步之前把目标库删掉：备份里没有库；源库是文本夹具（不可读）。
    // 088 复查 P0-1 的规则是"两边都不可用 ⇒ 保留 target"，不再整体 rename
    // 回 from —— 合法 0 行库/损坏库由终局 gate 判定，不能让目录白搬一趟。
    //
    // 注入点在 dispose：它发生在源侧测量**之后**、第 2 步之前，所以既不影响
    // 复核用的预期值，也能让备份里确实没有库。
    lifecycle.onDispose = () {
      File(p.join(toPath, kDownloadDatabaseFileName)).deleteSync();
    };

    final result = await migrateDownloadEntries(
      from: fromPath,
      to: toPath,
      deleteSourceAsWeGo: true,
    );

    expect(result.databaseStatus, DownloadDatabaseStatus.unreadable);
    expect(result.databaseSettled, isFalse);
    expect(result.failures.join('\n'), contains('源库无法读取'));
    // 内容与设置都已经在 to（快路径复核通过后自己写的），gate 只决定
    // `databaseSettled`，不再回滚目录 —— 这里断言的就是那个值。
    expect(writtenSettings, <String>[norm(toPath)]);
    expect(lifecycle.disposeCount, 1);
    expect(lifecycle.initCount, 1);
    expect(await readMarker(), isNull);
    expect(await Directory(fromPath).exists(), isFalse);
    expect(await Directory(toPath).exists(), isTrue);
    expect(File(p.join(toPath, kDownloadDatabaseFileName)).readAsStringSync(),
        'SOURCE_DB', reason: '目标里的源库必须保留，不能被回滚');
    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isTrue);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameFailures, 0);
  });

  test('崩溃自愈 step=2：目标已被挪走 ⇒ 从备份还原目标', () async {
    await seedSource(comics: 1);
    final backupPath = wholeRenameBackupPath(toPath);
    await writeFile(backupPath, kDownloadDatabaseFileName, 'TARGET_DB');
    await writeFile(backupPath, kNoMediaFileName, '');
    await writeMarker(2);

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'restored_target');
    expect(await Directory(toPath).exists(), isTrue);
    expect(File(p.join(toPath, kDownloadDatabaseFileName)).readAsStringSync(),
        'TARGET_DB');
    expect(await Directory(backupPath).exists(), isFalse);
    expect(await readMarker(), isNull);
    // 源原样保留，用户下次还能正常重试迁移。
    expect(File(p.join(fromPath, 'comic-0', '1.jpg')).existsSync(), isTrue);
    expect(writtenSettings, isEmpty);
  });

  test('崩溃自愈 step=4：核心 rename 已完成 ⇒ 活动库归位、备份清理', () async {
    // 现场：to 里是源内容（带源库 3 行），backup 里是 seed 出来的 1 行库。
    await writeFile(toPath, 'comic-0/1.jpg', 'IMG0');
    await createRealDownloadDb(toPath, 3);
    final backupPath = wholeRenameBackupPath(toPath);
    await createRealDownloadDb(backupPath, 1);
    await writeFile(backupPath, kNoMediaFileName, '');
    await writeMarker(4);

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'finished');
    expect(dbRowsAt(p.join(toPath, kDownloadDatabaseFileName)), 3,
        reason: '目标（源库本体）更大，必须保留');
    // seed 副本按 .bak-* 留档，不覆盖也不删除。
    expect(dbBackupsIn(toPath).map((file) => dbRowsAt(file.path)), contains(1));
    expect(File(p.join(toPath, kNoMediaFileName)).existsSync(), isTrue);
    expect(await Directory(backupPath).exists(), isFalse);
    expect(await readMarker(), isNull);
    expect(writtenSettings, isEmpty);
  });

  test('崩溃自愈 step=4 的回滚现场：to 不存在而 from 还在 ⇒ 写回 settings', () async {
    await seedSource(comics: 1);
    final backupPath = wholeRenameBackupPath(toPath);
    await writeFile(backupPath, kNoMediaFileName, '');
    await writeMarker(4);

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'rolled_back');
    expect(writtenSettings, <String>[norm(fromPath)]);
    expect(await readMarker(), isNull);
    // 回滚路径不得删除备份。
    expect(await Directory(backupPath).exists(), isTrue);
  });

  test('marker 坏数据 ⇒ 清掉并返回 invalid（不阻断 init）', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(kDownloadMigrationWholeRenamePrefsKey, 'not-json');

    final action = await recoverDownloadMigrationWholeRenameMarker();

    expect(action, 'invalid');
    expect(await readMarker(), isNull);
  });

  group('081 §5.5：源库记录判定', () {
    test('库不存在 / 空表 ⇒ false；有记录 ⇒ true', () async {
      expect(await sourceDownloadDatabaseHasRecords(fromPath), isFalse);

      final dbPath = p.join(fromPath, kDownloadDatabaseFileName);
      var db = sqlite3.open(dbPath);
      db.execute(
          'create table download (id text primary key, directory text, size real);');
      db.dispose();
      expect(await sourceDownloadDatabaseHasRecords(fromPath), isFalse);

      db = sqlite3.open(dbPath);
      db.execute(
          "insert into download (id, directory, size) values ('jm-1', 'comic-0', 12.5);");
      db.dispose();
      expect(await sourceDownloadDatabaseHasRecords(fromPath), isTrue);
    });

    test('读不动（坏库 / 无 download 表）⇒ null，调用方不得据此走短路', () async {
      final dbPath = p.join(fromPath, kDownloadDatabaseFileName);
      await writeFile(fromPath, kDownloadDatabaseFileName, 'not a sqlite db');
      expect(await sourceDownloadDatabaseHasRecords(fromPath), isNull);

      File(dbPath).deleteSync();
      final emptyDb = sqlite3.open(dbPath);
      emptyDb.execute('create table unrelated (id text);');
      emptyDb.dispose();
      expect(await sourceDownloadDatabaseHasRecords(fromPath), isNull);
    });
  });

  test('生命周期幂等：dispose 两次 / init→dispose→init 都不炸', () async {
    final root = p.join(workspace.path, 'lifecycle');
    appdata.settings[22] = root;

    // 全新实例上 dispose 可重入。
    downloadManager.dispose();
    downloadManager.dispose();

    await downloadManager.init();
    expect(downloadManager.path, root);
    expect(
        File('${downloadManager.path}/$kDownloadDatabaseFileName').existsSync(),
        isTrue);
    expect(downloadManager.dbFilePath,
        '${downloadManager.path}/$kDownloadDatabaseFileName');

    // init → dispose（两次）→ init：第二次 init 必须重新打开同一个库。
    downloadManager.dispose();
    downloadManager.dispose();
    await downloadManager.init();
    expect(downloadManager.path, root);
    expect(downloadManager.dbFilePath,
        '${downloadManager.path}/$kDownloadDatabaseFileName');
    expect(
        File('${downloadManager.path}/$kDownloadDatabaseFileName').existsSync(),
        isTrue);

    downloadManager.dispose();
  });
}
