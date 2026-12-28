/// copy 模式的两条正确性：**空间预检**（不许搬一半）与**源库留存提示**。
///
/// 现场依据：`picakeep` 待搬 16 GB，设备只剩 2.8 GB。
/// - copy 模式峰值要双份 → 必然中途 ENOSPC，"搬了一半留下半个现场"比一开始
///   就拒绝更糟（任务 1）；
/// - copy 模式全程不删也不搬源 `download.db`（T9），三态判定又忽略它，
///   于是 UI 报"完成"而旧库记录只留在旧目录里（任务 2）。
///
/// MF-1~MF-4 的红→绿补在这里（见 `docs/执行-修四条must-fix.md`）：
/// - MF-1：闸门必须在**任何写目标**之前（seed / 建目录 / `.nomedia` / 清残留）；
/// - MF-2：退化路径必须按真实字节，不许退回一个与磁盘无关的常数；
/// - MF-4：「复制到本应用」这条入口也要过同一道闸。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/tools/migration_notification_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 生产代码用 `package:sqlite3` 读 `download.db`；Windows 测试机必须先把原生
  // 库指到仓库自带的 `windows/sqlite3.dll`（与既有迁移测试同一套做法）。
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  const mib = 1024 * 1024;
  late Directory workspace;
  final controller = DownloadMigrationController.instance;
  late String previousDownloadRoot;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace = await Directory.systemTemp.createTemp('picakeep_copy_space_');
    previousDownloadRoot = appdata.settings[22];
    debugResetRenameDiagnostics();
    debugMigrationRenameFails = null;
    debugMigrationEntryFails = null;
    debugMigrationAfterCopyPublish = null;
    debugMigrationDirectorySummaryProbe = null;
    debugMigrationFileSizeProbe = null;
    debugMigrationSpaceProbe = null;
    debugLastSpaceCheck = null;
    debugLastCopySpaceCheck = null;
    debugMigrationSpaceFactor = 1.05;
    debugMigrationSpaceMarginBytes = 256 * mib;
    debugMigrationConcurrencyOverride = 1;
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    LogManager.clear();
    // 单例 controller：跨用例把 pending 与"上一轮终态"都清掉，否则
    // MF-1 的断言会读到上一条用例留下的 lastAbort。
    await controller.loadPending();
    await controller.setLowStorageMode(false);
    await controller.retainPendingRootSwitchDone();
  });

  tearDown(() async {
    debugMigrationRenameFails = null;
    debugMigrationEntryFails = null;
    debugMigrationAfterCopyPublish = null;
    debugMigrationDirectorySummaryProbe = null;
    debugMigrationFileSizeProbe = null;
    debugMigrationSpaceProbe = null;
    debugLastSpaceCheck = null;
    debugLastCopySpaceCheck = null;
    debugMigrationSpaceFactor = 1.05;
    debugMigrationSpaceMarginBytes = 256 * mib;
    debugMigrationConcurrencyOverride = 0;
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    debugResetRenameDiagnostics();
    appdata.settings[22] = previousDownloadRoot;
    // 壳是单例：别把上一条用例的任务留给下一条（会污染 stage/terminalDetail）。
    final current = MigrationTaskController.instance.current;
    if (current != null) {
      MigrationTaskController.instance.finish(current.id);
    }
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });

  String logsText() =>
      LogManager.logs.map((log) => '${log.title} ${log.content}').join('\n');

  /// 目录下所有文件（相对路径，已排序）；目录不存在 ⇒ 空。
  List<String> filesUnder(String path) {
    final directory = Directory(path);
    if (!directory.existsSync()) {
      return const <String>[];
    }
    return directory
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .map((file) => p.relative(file.path, from: path).replaceAll('\\', '/'))
        .toList()
      ..sort();
  }

  /// **全量**快照：相对路径 + 类型（+ 文件大小）。
  ///
  /// 与 [filesUnder] 的区别是**目录也算**：MF-1 要证明的是"拒绝时目标里连
  /// 目录都没被建出来"（`.nomedia`、`download.db`、空目录都算新建内容），
  /// 只数 `File` 抓不到"建出来又删空"的目录。
  List<String> snapshotOf(String path) {
    final directory = Directory(path);
    if (!directory.existsSync()) {
      return const <String>[];
    }
    final entries = <String>[];
    for (final entity
        in directory.listSync(recursive: true, followLinks: false)) {
      final relative = p.relative(entity.path, from: path).replaceAll('\\', '/');
      if (entity is Directory) {
        entries.add('$relative|dir');
      } else if (entity is File) {
        entries.add('$relative|file|${entity.lengthSync()}');
      } else {
        entries.add('$relative|link');
      }
    }
    entries.sort();
    return entries;
  }

  /// 造一个真实 schema 的 `download.db`（`size` 列单位是 MiB）。
  void createDownloadDb(String root, List<String> directories) {
    final db = sqlite3.open(p.join(root, kDownloadDatabaseFileName));
    try {
      db.execute('''
        create table if not exists download (
          id text primary key,
          title text,
          subtitle text,
          time int,
          directory text,
          size int,
          json text
        )
      ''');
      var index = 0;
      for (final directory in directories) {
        db.execute(
          'insert or replace into download '
          '(id, title, subtitle, time, directory, size, json) '
          'values (?,?,?,?,?,?,?)',
          <Object?>['id$index', 'title$index', 'subtitle', 0, directory, 1,
            '{}'],
        );
        index++;
      }
    } finally {
      db.dispose();
    }
  }

  /// 写一个填满 [bytes] 字节的文件（内容无意义，只为占用真实空间）。
  Future<void> writeFilled(String path, int bytes) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(bytes, 0x41));
  }

  group('任务 1 · copy 模式空间预检', () {
    test('源 10 MiB / 目标只剩 5 MiB ⇒ 中止，目标里一个文件都没创建', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      final sourceFile = p.join(from.path, 'download', 'big.bin');
      await writeFilled(sourceFile, 10 * mib);
      // 目标卷只剩 5 MiB —— 现场口径（16 GB 待搬 / 2.8 GB 可用）的缩小版。
      debugMigrationSpaceProbe = (_) async => 5 * mib;

      final to = p.join(workspace.path, 'to');
      await expectLater(
        migrateDownloadEntries(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()
            // 错误信息必须**同时**说清"要多少"和"剩多少"。
            .having((e) => e.message, 'message',
                allOf(contains('10.5 MiB'), contains('5.0 MiB')))),
        reason: '空间不够必须一开始就拒绝，而不是搬一半再 ENOSPC',
      );

      expect(filesUnder(to), isEmpty, reason: '中止时目标目录不能有任何文件');
      expect(File(sourceFile).existsSync(), isTrue, reason: '源一个都不能动');
      // 逐条对账：要 10 MiB × 1.05 = 10.5 MiB，剩 5 MiB。
      expect(debugLastCopySpaceCheck?.allowed, isFalse);
      expect(debugLastCopySpaceCheck?.reason, 'insufficient');
      expect(debugLastCopySpaceCheck?.requiredBytes, 11010048);
      expect(debugLastCopySpaceCheck?.availableBytes, 5 * mib);
      // 隔离闸门：copy 模式的预检**不写** move 模式那条 seam。
      expect(debugLastSpaceCheck, isNull);
      expect(logsText(), contains('copy 模式 需要 10.5 MiB；可用 5.0 MiB；允许复制=no'));
    });

    test('源 5 MiB / 目标可用 10 MiB ⇒ 正常搬完', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      final sourceFile = p.join(from.path, 'download', 'small.bin');
      await writeFilled(sourceFile, 5 * mib);
      debugMigrationSpaceProbe = (_) async => 10 * mib;

      final to = p.join(workspace.path, 'to');
      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      expect(filesUnder(to), <String>['download/small.bin']);
      expect(File(sourceFile).existsSync(), isFalse, reason: 'copy 模式成功后删源');
      expect(debugLastCopySpaceCheck?.allowed, isTrue);
      expect(debugLastCopySpaceCheck?.reason, 'ok');
    });

    test('源里一个字节都没有 ⇒ 不因 0 可用空间误拦（没有东西要写）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await Directory(p.join(from.path, 'empty_item')).create();
      debugMigrationSpaceProbe = (_) async => 0;

      final result = await migrateDownloadEntries(
          from: from.path, to: p.join(workspace.path, 'to'));

      expect(result.movedEntries, 1, reason: '空目录也要搬，但不需要额外空间');
      expect(result.failures, isEmpty);
      expect(debugLastCopySpaceCheck?.reason, 'ok');
      expect(debugLastCopySpaceCheck?.requiredBytes, 0);
    });

    test('预扫未知（超预算）+ 空间不足 ⇒ 仍然拦住（失败关闭）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFilled(p.join(from.path, 'download', 'big.bin'), 10 * mib);
      // 预算 0 ⇒ 预扫拿不到字节（真机 3 万文件常撞 8 s 预算）。
      debugDownloadMigrationScanBudget = Duration.zero;
      debugMigrationSpaceProbe = (_) async => 5 * mib;

      final to = p.join(workspace.path, 'to');
      await expectLater(
        migrateDownloadEntries(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()
            .having((e) => e.message, 'message', contains('5.0 MiB'))),
        reason: '拿不到预扫字节时必须自己重扫源树；重扫也放不下就必须拒绝',
      );
      expect(filesUnder(to), isEmpty);
      expect(debugLastCopySpaceCheck?.allowed, isFalse);
      // MF-2：口径改为**真实字节 × 1.05**（10 MiB → 10.5 MiB）。
      //
      // 旧断言是 `(10 MiB × 1.05).ceil() + 256 MiB` —— 那条公式里的 256 MiB
      // 是"库 size 估算"的兜底余量，而这个用例的源根**没有** download.db，
      // 走的是"读不到库 ⇒ 递归统计"分支；对精确字节再叠 256 MiB 只会把
      // 放得下的迁移误拦。断言变严（从 279,445,504 收到 11,010,048），
      // 不是放宽。
      expect(debugLastCopySpaceCheck?.requiredBytes, 11010048);
      expect(debugLastCopySpaceCheck?.rescannedSource, isTrue,
          reason: '预扫未知时闸门必须自己重扫，并在结果里标出来');
      expect(logsText(), contains('预扫未知，已重扫源树'));
    });

    test('move 模式 + 空间不足 ⇒ 仍然成功（整根 rename 不吃额外空间）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      final sourceFile = p.join(from.path, 'download', 'big.bin');
      await writeFilled(sourceFile, 10 * mib);
      // 可用空间 0：copy 模式必拒，但 move 模式靠同盘 rename 完成。
      debugMigrationSpaceProbe = (_) async => 0;

      final to = p.join(workspace.path, 'to');
      final result = await migrateDownloadEntries(
        from: from.path,
        to: to,
        deleteSourceAsWeGo: true,
      );

      expect(result.movedEntries, 1, reason: 'move 模式不能被空间预检误拦');
      expect(result.failures, isEmpty);
      expect(filesUnder(to), <String>['download/big.bin']);
      expect(File(sourceFile).existsSync(), isFalse);
      // 新闸门**只**服务 copy 模式：move 模式一次都不该跑它。
      expect(debugLastCopySpaceCheck, isNull);
    });
  });

  group('任务 2 · copy 模式源库留存不能报无条件完成', () {
    test('copy 模式成功迁移后源 download.db 仍在 ⇒ 收尾必须带留存提示', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      createDownloadDb(from.path, <String>['comic', 'comic2', 'comic3']);
      await writeFilled(p.join(from.path, 'comic', '1.jpg'), 1024);
      await writeFilled(p.join(from.path, 'comic2', '1.jpg'), 1024);
      await writeFilled(p.join(from.path, 'comic3', '1.jpg'), 1024);

      final to = p.join(workspace.path, 'to');
      await Directory(to).create(recursive: true);
      // 生产链路由 controller 先 seed 目标库；这里直接走同一个公开入口。
      await seedDownloadDatabase(from: from.path, to: to);
      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 3);
      expect(result.failures, isEmpty);
      expect(result.databaseSettled, isTrue);
      expect(filesUnder(to), <String>[
        'comic/1.jpg',
        'comic2/1.jpg',
        'comic3/1.jpg',
        kDownloadDatabaseFileName,
      ]);
      // 这就是 bug 的形态：内容全搬完，但源库按设计留在旧目录里。
      expect(File(p.join(from.path, kDownloadDatabaseFileName)).existsSync(),
          isTrue,
          reason: 'copy 模式不搬也不删源库（T9）');
      // 三态判定本身仍然报 empty —— 它是"条目搬完了"，不是"旧目录可以删"。
      expect(await downloadEntriesState(from.path, to: to),
          DownloadEntriesState.empty);
      // 第二个维度把它补上：旧目录里确实还留着一份有记录的库。
      final retention = await downloadSourceDatabaseRetention(from.path);
      expect(retention.retained, isTrue);
      expect(retention.hasRecords, isTrue);
      expect(retention.rows, 3);
      // 收尾结果不再是无条件"完成"。
      expect(result.sourceDatabaseRetained, isTrue);
      expect(result.sourceDatabaseRows, 3);
      expect(result.completionCaveat, isNotNull);
      expect(result.completionCaveat, contains('download.db'));
      expect(result.completionCaveat, contains('3 行'));
      // 且绝不静默：日志里留得下一条可被看见的提示。
      expect(logsText(), contains('旧目录仍保留 download.db'));
    });

    test('源根没有 download.db ⇒ 不产生留存提示（别把提示变成噪音）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFilled(p.join(from.path, 'comic', '1.jpg'), 1024);

      final to = p.join(workspace.path, 'to');
      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 1);
      expect(result.sourceDatabaseRetained, isFalse);
      expect(result.completionCaveat, isNull);
      expect(logsText(), isNot(contains('旧目录仍保留 download.db')));
      final retention = await downloadSourceDatabaseRetention(from.path);
      expect(retention.retained, isFalse);
      expect(retention.hasRecords, isFalse);
    });
  });

  // ---------------------------------------------------------------------------
  // MF-1：闸门必须跑在**任何写目标**之前
  // ---------------------------------------------------------------------------
  //
  // 旧顺序（controller）：seed `to/download.db` → `ensureRoot(to)` 建目录 →
  // `applyRoot(to)` 落 `.nomedia` → 才进引擎 → 引擎先 `target.create` +
  // `_cleanupPartialArtifacts` → 最后才判空间。于是"拒绝"时目标里已经有
  // `download.db`（可能还有 `.bak-*`）、`.nomedia`、空目录，而错误文案写着
  // "源与目标都保持原样"。
  //
  // 这里刻意**走生产链路**（`DownloadMigrationController.start`，不注入
  // runner），因为被审查的那两处写动作（seed / `.nomedia`）只在这条链路上。
  group('MF-1 · copy 预检先于一切写目标', () {
    test('源 10 MiB + 库 + 目标剩 5 MiB ⇒ 拒绝，且目标目录零新建内容', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      // **源根必须带 download.db**：没有它就绕开了 seed（生产链路上最主要
      // 的那次"先写目标"），红色用例也就抓不到 MF-1。
      createDownloadDb(from.path, <String>['comic']);
      await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);

      final to = p.join(workspace.path, 'to');
      appdata.settings[22] = to;
      debugMigrationSpaceProbe = (_) async => 5 * mib;

      final sourceBefore = snapshotOf(from.path);
      // 拒绝前后对目标做**全量**快照：目录、`.nomedia`、`download.db`、
      // `.bak-*` 全在里面。目录不存在 ⇒ 空列表。
      final targetBefore = snapshotOf(to);

      await expectLater(
        controller.start(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()
            .having((e) => e.message, 'message',
                allOf(contains('10.5 MiB'), contains('5.0 MiB')))),
        reason: '写目标之前就该拒绝，而不是 seed/建目录/写 .nomedia 之后再拒',
      );

      expect(snapshotOf(to), targetBefore,
          reason: '拒绝时目标里不能多出任何东西（目录也算）');
      expect(Directory(to).existsSync(), isFalse,
          reason: '目标目录本身都不该被创建');
      expect(snapshotOf(from.path), sourceBefore,
          reason: '预检是只读的：源目录也必须逐字节原样');
      // 前置预检把结论写进了 controller 的终态，任务壳据此改通知文案。
      expect(controller.lastAbort?.precheckRejected, isTrue);
      expect(controller.lastAbort?.noticeDetail, contains('空间不足已中止'));
      expect(controller.lastCompletionNote, isNull);
      expect(logsText(), contains('迁移前空间预检（写目标之前）'));
    });

    test('引擎内：目标里的暂存残留不得在闸门之前被清掉', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFilled(p.join(from.path, 'download', 'big.bin'), 10 * mib);

      final to = Directory(p.join(workspace.path, 'to'))
        ..createSync(recursive: true);
      // 上一次中断留下的 staging 残留：旧实现在闸门之前就删掉它。
      final partial = Directory(p.join(to.path, 'comic$kDownloadMigrationPartialSuffix'))
        ..createSync(recursive: true);
      await File(p.join(partial.path, 'half.bin')).writeAsBytes(<int>[1, 2, 3]);
      debugMigrationSpaceProbe = (_) async => 5 * mib;

      final targetBefore = snapshotOf(to.path);
      await expectLater(
        migrateDownloadEntries(from: from.path, to: to.path),
        throwsA(isA<DownloadMigrationException>()),
        reason: '空间不足必须拒绝',
      );
      expect(snapshotOf(to.path), targetBefore,
          reason: '清残留（delete recursive）也是写动作，必须在闸门之后');
      expect(partial.existsSync(), isTrue, reason: '残留没被删');
    });
  });

  // ---------------------------------------------------------------------------
  // MF-2：退化路径必须倾向高估，不许用一个常数混过去
  // ---------------------------------------------------------------------------
  //
  // 旧口径：`_readDownloadDirectorySizes` 空表返回 `{}` ⇒ `required` 恒为
  // `0 × 1.05 + 256 MiB`，与磁盘内容完全无关；而且只统计 `directory` 列里
  // 出现过的目录，根级文件与孤儿目录一个字节都不计 ⇒ 估少 ⇒ 放行 ⇒ ENOSPC。
  //
  // 这些用例把 `debugMigrationSpaceMarginBytes` 调到 0：那 256 MiB 是给
  // "库 size 估算"兜底的余量，留在断言里会把"常数与磁盘无关"这个 bug 盖住
  // （10 MiB 源永远小于 256 MiB ⇒ 改前也会拒绝）。调到 0 之后，改前的
  // `required` 就是 **0**，bug 才可观测。断言本身没有放宽。
  group('MF-2 · 预扫未知时的口径不许估少', () {
    test('空表 + 源 10 MiB + 可用 5 MiB ⇒ 必须拒绝（改前 required=0）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      // 库在、表在、**0 行**：旧口径算出 `required = 256 MiB 常数`，
      // 把 margin 调 0 后就是 0。
      createDownloadDb(from.path, const <String>[]);
      await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);

      debugDownloadMigrationScanBudget = Duration.zero; // 预扫拿不到字节
      debugMigrationSpaceMarginBytes = 0;
      debugMigrationSpaceProbe = (_) async => 5 * mib;

      final to = p.join(workspace.path, 'to');
      await expectLater(
        migrateDownloadEntries(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()
            .having((e) => e.message, 'message', contains('5.0 MiB'))),
        reason: '空表不是"没有内容要搬"：必须按真实字节拒绝',
      );
      expect(debugLastCopySpaceCheck?.requiredBytes, 11010048,
          reason: 'required 必须跟着磁盘字节走（10 MiB × 1.05）');
      expect(debugLastCopySpaceCheck?.rescannedSource, isTrue);
      expect(filesUnder(to), isEmpty);
    });

    test('空表 + 源 10 MiB + 可用 20 MiB ⇒ 不误拦（放得下就得搬）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      createDownloadDb(from.path, const <String>[]);
      await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);

      debugDownloadMigrationScanBudget = Duration.zero;
      debugMigrationSpaceMarginBytes = 0;
      debugMigrationSpaceProbe = (_) async => 20 * mib;

      final to = p.join(workspace.path, 'to');
      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      expect(debugLastCopySpaceCheck?.allowed, isTrue);
      expect(debugLastCopySpaceCheck?.requiredBytes, 11010048);
      expect(filesUnder(to), <String>['comic/big.bin']);
    });

    test('目标在源内部（真机配置）⇒ 目标子树不计入 required，不自己判自己放不下',
        () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      // 真机实证配置：源 `/…/pica`、目标 `…/pica/picakeep/download`。
      final to = p.join(from.path, 'picakeep', 'download');
      await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);
      // 目标里已经有上一次迁移留下的 10 MiB：它是"已经写过的"，不是"还要再写"。
      await writeFilled(p.join(to, 'old', '1.jpg'), 10 * mib);

      debugDownloadMigrationScanBudget = Duration.zero;
      debugMigrationSpaceMarginBytes = 0;
      debugMigrationSpaceProbe = (_) async => 12 * mib;

      final result =
          await migrateDownloadEntries(from: from.path, to: to);

      expect(debugLastCopySpaceCheck?.requiredBytes, 11010048,
          reason: '只算源里的 10 MiB（目标子树被排除），不是 21 MiB');
      expect(debugLastCopySpaceCheck?.allowed, isTrue,
          reason: '12 MiB 可用 > 10.5 MiB 需要 ⇒ 不能误拦');
      expect(result.failures, isEmpty);
    });

    test('库里有行但磁盘上是孤儿目录/空壳 ⇒ 仍按真实字节拒绝', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      // 库记录指向 `ghost`（磁盘上不存在）与 `shell`（空壳），真实字节全在
      // 库外的孤儿目录 `orphan/` 里 —— 旧口径两个都漏，required = 0。
      createDownloadDb(from.path, <String>['ghost']);
      await Directory(p.join(from.path, 'shell')).create(recursive: true);
      await writeFilled(p.join(from.path, 'orphan', 'big.bin'), 10 * mib);

      debugDownloadMigrationScanBudget = Duration.zero;
      debugMigrationSpaceMarginBytes = 0;
      debugMigrationSpaceProbe = (_) async => 5 * mib;

      final to = p.join(workspace.path, 'to');
      await expectLater(
        migrateDownloadEntries(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()),
        reason: '库外内容（孤儿目录、根级文件）必须计入',
      );
      expect(debugLastCopySpaceCheck?.rescannedSource, isTrue);
      expect(debugLastCopySpaceCheck!.requiredBytes, greaterThanOrEqualTo(11010048),
          reason: '孤儿目录里的 10 MiB 必须计入（× 1.05 = 10.5 MiB）');
    });
  });

  // ---------------------------------------------------------------------------
  // MF-4：第三条 copy 入口（设置页「复制到本应用」）也要过同一道闸
  // ---------------------------------------------------------------------------
  group('MF-4 · copyDirectoryContents 同样过闸', () {
    test('源 10 MiB / 可用 5 MiB ⇒ 拒绝，目标零新建内容、源不动', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      createDownloadDb(from.path, <String>['comic']);
      await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);

      final to = p.join(workspace.path, 'to');
      debugMigrationSpaceProbe = (_) async => 5 * mib;

      final sourceBefore = snapshotOf(from.path);
      await expectLater(
        copyDirectoryContents(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()
            .having((e) => e.message, 'message',
                allOf(contains('10.5 MiB'), contains('5.0 MiB')))),
        reason: '这条入口搬的是原应用目录（16 GB 现场同阶），同样会写半份副本',
      );
      expect(snapshotOf(to), isEmpty, reason: '目标目录都不该被建出来');
      expect(snapshotOf(from.path), sourceBefore, reason: '只复制、不删源');
      expect(debugLastCopySpaceCheck?.reason, 'insufficient');
      expect(logsText(), contains('复制前空间预检（复制到本应用）'));
    });

    test('源 5 MiB / 可用 10 MiB ⇒ 照常复制（闸门不误拦）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFilled(p.join(from.path, 'comic', 'small.bin'), 5 * mib);
      debugMigrationSpaceProbe = (_) async => 10 * mib;

      final to = p.join(workspace.path, 'to');
      final result = await copyDirectoryContents(from: from.path, to: to);

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      expect(filesUnder(to), <String>['comic/small.bin']);
      // 只复制的入口**绝不删源**。
      expect(File(p.join(from.path, 'comic', 'small.bin')).existsSync(), isTrue);
    });
  });

  // ---------------------------------------------------------------------------
  // MF-3：所有"告诉用户完成了"的出口都要能说真话
  // ---------------------------------------------------------------------------
  group('MF-3 · 完成/中止的出口覆盖', () {
    test('引擎内第二次判定拒绝（两次探测之间空间变少）⇒ 通知不说完成', () async {
      final shell = MigrationTaskController.instance;
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      createDownloadDb(from.path, <String>['comic']);
      await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);

      final to = p.join(workspace.path, 'to');
      appdata.settings[22] = to;
      // 第一次是 controller 写目标之前的预检（放得下）；第二次是引擎在预扫
      // 之后的判定（模拟"这两步之间别的进程把空间吃掉了"）。引擎那道闸不能
      // 因为"前面已经查过"就消失 —— 它防的正是这个窗口。
      var probes = 0;
      debugMigrationSpaceProbe =
          (_) async => probes++ == 0 ? 100 * mib : 5 * mib;

      await expectLater(
        controller.start(from: from.path, to: to),
        throwsA(isA<DownloadMigrationException>()),
      );

      // 任务壳在 controller 停止时 finish —— 这里必须是 failed，不是 done。
      expect(shell.progress!.stage, 'failed',
          reason: '拒绝不是完成：stage 不能落成 done');
      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: shell.progress,
        running: false,
        terminalDetail: shell.terminalDetail,
      );
      expect(notice.state, MigrationNoticeState.failed);
      expect(notice.detail, contains('空间不足已中止'));
      expect(notice.detail, isNot(contains('迁移完成')));

      // 残余风险（已写进报告）：第二次判定发生在 seed/.nomedia 之后，所以
      // 目标里允许剩下 seed 出来的控制文件；但**绝不能有内容副本**。
      final content = snapshotOf(to)
          .where((entry) =>
              !entry.startsWith('download.db|') &&
              !entry.startsWith('.nomedia|'))
          .toList();
      expect(content, isEmpty,
          reason: '拒绝时目标里不允许出现任何作品目录/文件：$content');
    });

    test('任务面板续跑完成 ⇒ 日志里必须能读到留存意见（无 UI 出口）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      createDownloadDb(from.path, <String>['comic', 'comic2', 'comic3']);
      await writeFilled(p.join(from.path, 'comic', '1.jpg'), 1024);
      await writeFilled(p.join(from.path, 'comic2', '1.jpg'), 1024);
      await writeFilled(p.join(from.path, 'comic3', '1.jpg'), 1024);

      final to = p.join(workspace.path, 'to');
      appdata.settings[22] = to;
      debugMigrationSpaceProbe = (_) async => 100 * mib;
      await controller.retainPendingRootSwitch(from: from.path, to: to);

      // 任务面板续跑的真正入口（它拿不到 BuildContext，只能写日志）。
      await DownloadMigrationCheckpoint().resume();

      expect(logsText(),
          contains('任务面板续跑完成：旧目录仍保留 download.db（3 行）'));
      expect(controller.lastCompletionNote, contains('旧目录仍保留 download.db'));
      expect(controller.lastAbort, isNull);
      // 同一个 caveat 也要顺到任务壳／通知那条链上（出口 3）。
      final shell = MigrationTaskController.instance;
      expect(shell.progress?.stage, 'done');
      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: shell.progress,
        running: false,
        terminalDetail: shell.terminalDetail,
      );
      expect(notice.state, MigrationNoticeState.finished);
      expect(notice.detail, contains('旧目录仍保留 download.db（3 行）'));
      // 入口自己已经切过根，这里不该再写设置；caveat 仍要落到日志。
      expect(File(p.join(from.path, kDownloadDatabaseFileName)).existsSync(),
          isTrue,
          reason: 'copy 模式不搬也不删源库');
    });

    test('任务面板续跑 + 源根没有库 ⇒ 三个出口都不出现留存提示（不产生噪音）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFilled(p.join(from.path, 'comic', '1.jpg'), 1024);

      final to = p.join(workspace.path, 'to');
      appdata.settings[22] = to;
      debugMigrationSpaceProbe = (_) async => 100 * mib;
      await controller.retainPendingRootSwitch(from: from.path, to: to);

      await DownloadMigrationCheckpoint().resume();

      expect(controller.lastCompletionNote, isNull);
      expect(logsText(), isNot(contains('旧目录仍保留 download.db')));
      final shell = MigrationTaskController.instance;
      final notice = buildMigrationNotice(
        kind: kDownloadMigrationTaskKind,
        progress: shell.progress,
        running: false,
        terminalDetail: shell.terminalDetail,
      );
      expect(notice.detail, '迁移完成，点按查看结果');
      expect(notice.detail, isNot(contains('download.db')));
    });
  });
}
