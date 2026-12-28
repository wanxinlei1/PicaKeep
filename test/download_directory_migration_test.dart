/// 下载目录迁移的纯 Dart 测试。
///
/// 只依赖 `package:test` + `dart:io`：在真实临时目录上跑真实的文件搬移，
/// 不 import Flutter，可以用 `dart test` 直接运行。
///
/// 迁移语义是「先复制数据库、切到新目录，再一本本搬漫画」，且有两种搬法：
/// - 默认：先全部复制、**一个源都不删**，确认无失败后才清理旧目录；
/// - 存储紧张：搬一本删一本。
///
/// 因此测试重点是三件事：**默认模式中断时源必须完整**、进度可观察、
/// 以及中断留下的半成品不会被误判成"已搬好"。
library;

import 'dart:ffi';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  // 126 · 复制前的一次扫描：总字节 + 每个文件相对路径的大小
  //
  // 这份 map 是「复制阶段零 stat」的前提：`_copyDirectory` 直接按相对路径
  // 查大小传给 `copyFileWithProgress(knownTotal:)`，不再逐文件 `length()`。
  // 键一旦算错，复制出来的 knownTotal 会全为 null → 退化成每文件 stat
  // （性能回退但不报错），所以必须锁住键的形状。
  group('126 · scanEntryForCopy', () {
    test('返回总字节与「相对条目根」的文件大小', () async {
      final root = await Directory.systemTemp.createTemp('scan126_');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final entry = Directory(p.join(root.path, 'comic'));
      await Directory(p.join(entry.path, 'sub')).create(recursive: true);
      await File(p.join(entry.path, 'a.jpg'))
          .writeAsBytes(List<int>.filled(10, 1));
      await File(p.join(entry.path, 'sub', 'b.jpg'))
          .writeAsBytes(List<int>.filled(25, 2));

      final scan = await scanEntryForCopy(entry);

      expect(scan.bytes, 35);
      expect(scan.sizes.length, 2);
      expect(scan.sizes[p.join('a.jpg')], 10);
      expect(scan.sizes[p.join('sub', 'b.jpg')], 25, reason: '嵌套文件必须用相对路径做键');
    });

    test('条目本身是文件时，键是空串', () async {
      final root = await Directory.systemTemp.createTemp('scan126f_');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final f = File(p.join(root.path, 'one.bin'));
      await f.writeAsBytes(List<int>.filled(7, 3));

      final scan = await scanEntryForCopy(f);
      expect(scan.bytes, 7);
      expect(scan.sizes, <String, int>{'': 7});
    });

    test('空目录返回 0 与空 map', () async {
      final root = await Directory.systemTemp.createTemp('scan126e_');
      addTearDown(() async {
        try {
          await root.delete(recursive: true);
        } catch (_) {}
      });
      final empty = Directory(p.join(root.path, 'empty'));
      await empty.create();

      final scan = await scanEntryForCopy(empty);
      expect(scan.bytes, 0);
      expect(scan.sizes, isEmpty);
    });
  });

  // 121 · 长名字条目的 staging 路径（真机 bug 回归）
  //
  // 实测失败样本：名字 240 字节 + `.__picakeep_partial__`(21) = 261 字节
  // ⇒ `mkdir: File name too long` ⇒ 整个条目迁移失败。
  group('121 · stagingPathFor 不会超过文件名长度上限', () {
    test('普通名字仍用带后缀的完整路径（可读性优先）', () {
      final p1 = stagingPathFor('/a/b/normal-name');
      expect(p1, '/a/b/normal-name.__picakeep_partial__');
    });

    test('240 字节的长名字改用短名，且同父目录', () {
      final longName = '关' * 80; // 每个汉字 3 字节 = 240 字节
      expect(utf8.encode(longName).length, 240);
      final p1 = stagingPathFor('/a/b/$longName');
      final base = p.basename(p1);
      expect(utf8.encode(base).length, lessThanOrEqualTo(255),
          reason: 'staging 名字必须能真正建出来');
      expect(base.startsWith(kDownloadMigrationShortPartialPrefix), isTrue);
      expect(p.dirname(p1), p.dirname('/a/b/$longName'),
          reason: '必须留在同一父目录，否则 rename 不再是同卷原子操作');
    });

    test('短名是稳定的（崩溃重跑能找到并清掉残留）', () {
      final longName = '关' * 80;
      expect(stagingPathFor('/a/$longName'), stagingPathFor('/a/$longName'));
    });

    test('isMigrationPartialName 两种形态都认', () {
      expect(isMigrationPartialName('x.__picakeep_partial__'), isTrue);
      expect(isMigrationPartialName('.pk_partial_deadbeef'), isTrue);
      expect(isMigrationPartialName('normal'), isFalse);
    });
  });

  if (Platform.isWindows) {
    // 088：seed 幂等测试要读真实 sqlite 行数，指向仓库自带的 DLL。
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
    workspace = await Directory.systemTemp.createTemp('picakeep_migrate_');
    sourcePath = p.join(workspace.path, 'old');
    targetPath = p.join(workspace.path, 'new');
    await Directory(sourcePath).create(recursive: true);
  });

  tearDown(() async {
    debugMigrationConcurrencyOverride = 0;
    debugMigrationScanStatCalls = 0;
    debugMigrationEntityBytesCalls = 0;
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    debugMigrationCleanupProgressInterval = const Duration(milliseconds: 50);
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
    final directory = Directory(root);
    if (!await directory.exists()) {
      return const <String>[];
    }
    final result = <String>[];
    await for (final entity
        in directory.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        result.add(p.relative(entity.path, from: root).replaceAll('\\', '/'));
      }
    }
    result.sort();
    return result;
  }

  Future<String> readFile(String root, String relative) =>
      File(p.join(root, relative)).readAsString();

  /// [root] 里所有 `download.db.bak-*` 备份文件（43 号护栏用）。
  List<File> backupsIn(String root) => Directory(root)
      .listSync()
      .whereType<File>()
      .where(
        (file) => p.basename(file.path).startsWith('download.db.bak-'),
      )
      .toList();

  Future<void> seedComics(int count) async {
    for (var i = 0; i < count; i++) {
      await writeFile(sourcePath, 'comic-$i/1.jpg', 'IMG$i');
    }
  }

  /// 直接读某个**库文件**的 `download` 行数（备份文件没有"根"，不能用
  /// [downloadDatabaseRowCount]，它按目录拼 `download.db`）。坏库返回 null。
  int? rowsInDbFile(String dbPath) {
    Database? db;
    try {
      db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      final rows = db.select('select count(*) as c from download;');
      final value = rows.isEmpty ? 0 : rows.first['c'];
      return value is num ? value.toInt() : 0;
    } catch (_) {
      return null;
    } finally {
      db?.dispose();
    }
  }

  /// 造一个真实 `download.db`，[rows] 条记录（088 seed 幂等测试用）。
  Future<void> createDownloadDb(String root, int rows) async {
    await Directory(root).create(recursive: true);
    final dbPath = p.join(root, 'download.db');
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

  group('seedDownloadDatabase', () {
    test('把数据库复制到新目录，且源库保留', () async {
      // 088 收尾：seed 变成"原子发布"，会校验 integrity_check + 行数，
      // 所以夹具必须是**真库**，文本文件一律判失败（这正是要防的半截库）。
      await createDownloadDb(sourcePath, 3);

      final seeded = await seedDownloadDatabase(
        from: sourcePath,
        to: targetPath,
      );

      expect(seeded, isTrue);
      expect(await downloadDatabaseRowCount(targetPath), 3);
      // 关键：源库必须还在，这是"搬失败也不丢记录"的兜底。
      expect(await downloadDatabaseRowCount(sourcePath), 3);
      // 原子发布不留中间产物。
      expect(
        await File(p.join(targetPath, 'download.db.part')).exists(),
        isFalse,
      );
    });

    test('源目录没有数据库时返回 false 且不建目标库', () async {
      final seeded = await seedDownloadDatabase(
        from: sourcePath,
        to: targetPath,
      );
      expect(seeded, isFalse);
      expect(await File(p.join(targetPath, 'download.db')).exists(), isFalse);
    });

    test('源与目标相同时不做任何事', () async {
      await createDownloadDb(sourcePath, 2);
      final seeded = await seedDownloadDatabase(
        from: sourcePath,
        to: sourcePath,
      );
      expect(seeded, isFalse);
      expect(await downloadDatabaseRowCount(sourcePath), 2);
    });

    test('目标目录不存在时会被创建', () async {
      await createDownloadDb(sourcePath, 1);
      await seedDownloadDatabase(from: sourcePath, to: targetPath);
      expect(await Directory(targetPath).exists(), isTrue);
      expect(await downloadDatabaseRowCount(targetPath), 1);
    });

    test('目标已有 download.db → 覆盖前先改名备份（43 号护栏）', () async {
      // 此前 `File.copy` 是无条件覆盖：目标原有的记录会被**整个抹掉**，
      // 而它的漫画目录还在 ⇒ 内容变孤儿（41 号那个"读不了"故障的镜像版本），
      // 且事前事后都没有任何提示。
      //
      // 088 收尾：夹具换成真库 —— 原子发布只发布校验通过的 .part，文本
      // 夹具会让 seed 直接返回 false，测不到"改名备份"这一步。
      await createDownloadDb(sourcePath, 3);
      await createDownloadDb(targetPath, 1);
      await writeFile(targetPath, '目标自己的漫画/1.jpg', 'KEEP');

      final seeded = await seedDownloadDatabase(
        from: sourcePath,
        to: targetPath,
      );

      expect(seeded, isTrue);
      // 新库 = 源内容（覆盖照旧发生，但已经留了后路）。
      expect(await downloadDatabaseRowCount(targetPath), 3);
      // 关键：目标原有 db 必须被**改名保留**，而不是丢掉。
      final backups = backupsIn(targetPath);
      expect(backups, hasLength(1), reason: '目标原有 db 必须被改名备份');
      expect(rowsInDbFile(backups.single.path), 1);
      expect(
        p.basename(backups.single.path).startsWith('download.db.bak-'),
        isTrue,
        reason: '备份名只能是 .bak-* 后缀',
      );
      // 它的漫画目录一个都没动（本轮只护栏 db，不碰内容）。
      expect(
        await File(p.join(targetPath, '目标自己的漫画', '1.jpg')).exists(),
        isTrue,
      );
    });

    test('目标没有 db 时不产生备份文件', () async {
      await createDownloadDb(sourcePath, 2);
      await seedDownloadDatabase(from: sourcePath, to: targetPath);
      expect(backupsIn(targetPath), isEmpty);
      expect(await downloadDatabaseRowCount(targetPath), 2);
    });

    test('重复执行不会覆盖已有备份（后缀递增）', () async {
      await createDownloadDb(sourcePath, 3);
      await createDownloadDb(targetPath, 1);
      await seedDownloadDatabase(from: sourcePath, to: targetPath);
      // 再放一份更旧的目标 db（模拟用户又往目标目录放了个库），再跑一次。
      // 第二次的目标库必须**比源更旧**，否则幂等分支会直接返回、不产生备份。
      await createDownloadDb(targetPath, 2);
      await seedDownloadDatabase(from: sourcePath, to: targetPath);

      final backups = backupsIn(targetPath);
      expect(
        backups.length,
        greaterThanOrEqualTo(2),
        reason: '两次备份都要留住 —— 备份的唯一价值就是"还能找回来"',
      );
      final counts = backups.map((file) => rowsInDbFile(file.path)).toSet();
      expect(counts, containsAll(<int>[1, 2]));
    });

    test('目标行数 ≥ 源行数时不覆盖（088 步骤 5：seed 幂等）', () async {
      // 续跑场景：目标库可能已经比源库更新（用户在目标目录继续下载过）。
      // 此时 seed 不得把目标降级成 `.bak-*`、换上旧库。
      await createDownloadDb(sourcePath, 3);
      await createDownloadDb(targetPath, 5);
      final targetDb = File(p.join(targetPath, 'download.db'));
      final before = targetDb.readAsBytesSync();

      final seeded = await seedDownloadDatabase(
        from: sourcePath,
        to: targetPath,
      );

      expect(seeded, isTrue);
      expect(await downloadDatabaseRowCount(targetPath), 5);
      expect(targetDb.readAsBytesSync(), before, reason: '目标库不得被改写');
      expect(backupsIn(targetPath), isEmpty, reason: '不覆盖就不该产生 .bak');
    });

    test('坏源库 ⇒ 返回 false、目标旧库未被改名、.part 被删', () async {
      // 088 收尾的原子发布：先写 .part → integrity_check + 行数 → 才动旧库。
      // 顺序反了（先改名旧库）的话，这里校验失败时目标已经空了一半。
      await writeFile(sourcePath, 'download.db', 'NOT_A_SQLITE_DB');
      await createDownloadDb(targetPath, 2);

      final seeded = await seedDownloadDatabase(
        from: sourcePath,
        to: targetPath,
      );

      expect(seeded, isFalse);
      // 旧库原地不动、不产生备份。
      expect(backupsIn(targetPath), isEmpty, reason: '校验没过就不许动旧库');
      expect(await downloadDatabaseRowCount(targetPath), 2);
      // 中间产物必须清掉，否则下次 seed 会先删它（多做一次无谓 IO），
      // 更糟的是有人把它当成"目标已有库"。
      expect(
        await File(p.join(targetPath, 'download.db.part')).exists(),
        isFalse,
      );
      // 源库一个字都没动。
      expect(await readFile(sourcePath, 'download.db'), 'NOT_A_SQLITE_DB');
    });

    test('目标行数 < 源行数时仍按旧语义备份后升级', () async {
      await createDownloadDb(sourcePath, 5);
      await createDownloadDb(targetPath, 2);

      final seeded = await seedDownloadDatabase(
        from: sourcePath,
        to: targetPath,
      );

      expect(seeded, isTrue);
      expect(await downloadDatabaseRowCount(targetPath), 5);
      final backups = backupsIn(targetPath);
      expect(backups, hasLength(1), reason: '被替换的旧目标库必须留档');
      final backupDb =
          sqlite3.open(backups.single.path, mode: OpenMode.readOnly);
      try {
        final rows = backupDb.select('select count(*) as c from download;');
        expect(rows.first['c'], 2, reason: '留档的是被替换的 2 行旧库');
      } finally {
        backupDb.dispose();
      }
    });
  });

  group('总字节来自首次真实扫描（库 size 列不再参与进度）', () {
    /// 造一个带 `directory` / `size` 的真库。`size` 列单位是 **MiB**。
    Future<void> createSizedDb(String root, Map<String, double> sizes) async {
      await Directory(root).create(recursive: true);
      final dbPath = p.join(root, 'download.db');
      final db = sqlite3.open(dbPath);
      try {
        db.execute(
            'create table download (id text primary key, directory text, size real);');
        var i = 0;
        sizes.forEach((directory, size) {
          db.execute(
            'insert into download (id, directory, size) values (?,?,?)',
            ['id${i++}', directory, size],
          );
        });
      } finally {
        db.dispose();
      }
    }

    int totalBytesReported(List<DownloadMigrationProgress> events) {
      final values = events
          .map((event) => event.totalBytes)
          .where((value) => value > 0)
          .toList();
      return values.isEmpty ? 0 : values.reduce((a, b) => a > b ? a : b);
    }

    test('库 size 偏大也不参与总量：2 个 4 字节条目 → 8 字节', () async {
      await seedComics(2); // comic-0 / comic-1 各 4 字节（"IMG0"）
      // 库把 comic-0 记成 1 MiB（旧实现会得到 1 MiB + 4 B）。
      await createSizedDb(sourcePath, <String, double>{'comic-0': 1});
      debugMigrationScanStatCalls = 0;
      final events = <DownloadMigrationProgress>[];

      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      // 两条都真实扫描；总量只认磁盘 stat，和复制阶段写出的字节同源。
      expect(debugMigrationScanStatCalls, 2);
      expect(totalBytesReported(events), 8);
    });

    test('没有库时同样按真实扫描汇总：3 个 4 字节条目 → 12 字节', () async {
      await seedComics(3);
      debugMigrationScanStatCalls = 0;
      final events = <DownloadMigrationProgress>[];

      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(debugMigrationScanStatCalls, 3);
      expect(totalBytesReported(events), 12);
    });

    test('跳过超预算语义不变：预算为 0 时总量报 0（未知），不伪造', () async {
      await seedComics(2);
      await createSizedDb(sourcePath, <String, double>{'comic-0': 1});
      debugDownloadMigrationScanBudget = Duration.zero;
      final events = <DownloadMigrationProgress>[];

      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(totalBytesReported(events), 0);
    });
  });

  group('migrateDownloadEntries 搬运', () {
    test('漫画目录被递归搬走，内容保持不变', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'IMG1');
      await writeFile(sourcePath, 'comic-2/chapter/1.jpg', 'IMG2');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.movedEntries, 2, reason: result.failures.join('\n'));
      expect(result.skippedEntries, 0);
      expect(result.failures, isEmpty);
      expect(result.stopped, isFalse);
      expect(await relativeFiles(targetPath), [
        'comic-1/1.jpg',
        'comic-2/chapter/1.jpg',
      ]);
      expect(await readFile(targetPath, 'comic-2/chapter/1.jpg'), 'IMG2');
    });

    test('不搬 download.db（它由 seedDownloadDatabase 单独负责）', () async {
      // 088 收尾：这里必须用**真实 sqlite 夹具**。旧用例写的是文本 `DB`，
      // 新 gate 会把它判成 `unreadable` 并追加 failure，而用例只断言
      // movedEntries ⇒ 假绿。真实库 + 目标无库才是本条要覆盖的契约：
      // 条目照搬、库不动，但迁移**不能**报成功。
      await createDownloadDb(sourcePath, 2);
      await writeFile(sourcePath, 'comic-1/1.jpg', 'IMG1');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.movedEntries, 1);
      expect(await File(p.join(targetPath, 'download.db')).exists(), isFalse);
      // 数据库留在原处，行数一条不少。
      expect(await downloadDatabaseRowCount(sourcePath), 2);
      // 088 终局 gate：目标没有库 ⇒ missing + failures 含「库未到位」。
      expect(result.databaseStatus, DownloadDatabaseStatus.missing);
      expect(result.databaseSettled, isFalse);
      expect(result.failures.join('\n'), contains('库未到位'));
      // 库状态只走 databaseStatus，不得混进 failedNames（否则续跑时
      // retryEntries 非空会让整目录快路径永久失效）。
      expect(result.failedNames, isNot(contains(kDownloadDatabaseFileName)));
    });

    test('源目录不存在且目标无库 ⇒ 返回 missing（088 P0-2，不静默成功）', () async {
      await Directory(sourcePath).delete(recursive: true);
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );
      expect(result.movedEntries, 0);
      // 旧断言是"failures 为空"；088 复查后源目录不存在不等于迁移完成：
      // 目标根必须已有可用库，否则 controller 会误清 pending。
      expect(result.databaseStatus, DownloadDatabaseStatus.missing);
      expect(result.databaseSettled, isFalse);
      expect(result.failures.join('\n'), contains('库未到位'));
    });
  });

  group('默认模式：全部复制成功后才清理旧目录', () {
    test('扫描进度按实际 stat 完成的文件数递增', () async {
      await writeFile(sourcePath, 'comic-a/1.jpg', 'A');
      await writeFile(sourcePath, 'comic-a/extra/2.jpg', 'BB');
      await writeFile(sourcePath, 'comic-b/1.jpg', 'CCC');

      final frames = <DownloadMigrationProgress>[];
      final plan = await scanDownloadMigrationSource(
        from: sourcePath,
        to: targetPath,
        onProgress: frames.add,
      );

      expect(plan, isNotNull);
      expect(plan!.scannedFiles, 3);
      expect(frames, isNotEmpty);
      expect(
          frames
              .every((frame) => frame.phase == DownloadMigrationPhase.scanning),
          isTrue);
      expect(frames.every((frame) => frame.total == 0), isTrue,
          reason: '预扫期间不把顶层条目数伪装成文件总数');
      expect(frames.first.completed, 0);
      expect(frames.last.completed, 3);
      for (var i = 1; i < frames.length; i++) {
        expect(
            frames[i].completed, greaterThanOrEqualTo(frames[i - 1].completed));
      }
    });

    test('清理逐个文件递减；失败删除不计作已清理', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'A');
      await writeFile(sourcePath, 'comic/sub/2.jpg', 'BB');
      await writeFile(sourcePath, 'comic/sub/3.jpg', 'CCC');
      debugMigrationCleanupProgressInterval = Duration.zero;

      final frames = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: frames.add,
      );

      expect(result.failures, isEmpty);
      final cleanup = frames
          .where((frame) => frame.phase == DownloadMigrationPhase.cleaningUp)
          .toList(growable: false);
      expect(cleanup.map((frame) => frame.completed).toList(), [0, 1, 2, 3]);
      expect(cleanup.every((frame) => frame.total == 3), isTrue);
      expect(await relativeFiles(sourcePath), isEmpty);
    });

    test('空子目录也必须在目标复核后才清理源目录', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'A');
      await Directory(p.join(sourcePath, 'comic', 'empty', 'nested'))
          .create(recursive: true);

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.failures, isEmpty);
      expect(
        await Directory(p.join(targetPath, 'comic', 'empty', 'nested'))
            .exists(),
        isTrue,
      );
      expect(await Directory(p.join(sourcePath, 'comic')).exists(), isFalse);
    });

    test('搬完一本不删一本，全部成功后才清理', () async {
      await seedComics(3);

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      expect(result.movedEntries, 3);
      expect(result.failures, isEmpty);
      expect(events.first.phase, DownloadMigrationPhase.scanning,
          reason: '预扫必须是第一个阶段');

      // 079 P0-7 的 `scanning` 先过滤掉。
      //
      // **不再断言复制段的帧数**：文件级快路径按 50 ms 时间片合并上报
      // （`migration_fast_copy.dart` 的 `kFastCopyProgressIntervalMs`），
      // 3 个小文件的复制段实测 2 帧而不是 3 帧 —— 帧数是时序相关的，
      // 不是契约（若复制恰好横跨 50 ms，旧断言还会"碰巧变绿"）。
      final moved = events
          .where((e) => e.phase != DownloadMigrationPhase.scanning)
          .toList(growable: false);

      // ★ 组名要守的不变量：**进入清理前，复制段必须已经把全部文件搬完**。
      // 少一个合并帧可以接受；"没搬完就开始删源"不可接受。
      final firstClean =
          moved.indexWhere((e) => e.phase == DownloadMigrationPhase.cleaningUp);
      expect(firstClean, greaterThan(0), reason: '清理必须发生在复制之后');
      final copyFrames = moved.sublist(0, firstClean);
      expect(
        copyFrames.every((e) => e.phase == DownloadMigrationPhase.copying),
        isTrue,
        reason: '所有 copying 帧必须排在 cleaningUp 之前：$moved',
      );
      expect(copyFrames.last.completed, copyFrames.last.total,
          reason: '清理开始时复制段的 done 必须等于 total');
      expect(copyFrames.last.total, 3, reason: 'total 是**文件数**（3 本 × 1 个文件）');

      // 清理按真实已删除文件数报告；50 ms 合并使中间帧数量不固定。
      final cleanFrames = moved.sublist(firstClean);
      expect(cleanFrames, isNotEmpty);
      expect(
        cleanFrames.every((e) => e.phase == DownloadMigrationPhase.cleaningUp),
        isTrue,
      );
      expect(cleanFrames.first.completed, 0);
      expect(cleanFrames.last.completed, 3);
      for (var i = 1; i < cleanFrames.length; i++) {
        expect(cleanFrames[i].completed,
            greaterThan(cleanFrames[i - 1].completed));
      }
      expect(cleanFrames.every((e) => e.total == 3), isTrue);
      expect(events.last.fraction, 1.0);

      expect(await relativeFiles(sourcePath), isEmpty);
      expect((await relativeFiles(targetPath)).length, 3);
    });

    test('复制阶段被中断时，旧目录一个条目都不删', () async {
      await seedComics(4);

      // This contract tests the legacy entry boundary. Its single worker emits
      // a completion frame before taking the next entry; callback call counts
      // cannot identify that boundary after cancellation polling is added.
      debugMigrationConcurrencyOverride = 1;
      var stop = false;
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) {
          if (progress.phase == DownloadMigrationPhase.copying &&
              progress.completed == 1) {
            stop = true;
          }
        },
        shouldStop: () => stop,
      );

      expect(result.stopped, isTrue);
      expect(result.movedEntries, 1);
      // 这是默认模式存在的意义：源目录必须保持完整。
      expect((await relativeFiles(sourcePath)).length, 4);
      expect((await relativeFiles(targetPath)).length, 1);
      expect(await hasPendingDownloadEntries(sourcePath), isTrue);
    });

    test('中断后再跑一次能接着搬完，且不重复计数', () async {
      await seedComics(4);

      debugMigrationConcurrencyOverride = 1;
      var stop = false;
      final first = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) {
          if (progress.phase == DownloadMigrationPhase.copying &&
              progress.completed == 1) {
            stop = true;
          }
        },
        shouldStop: () => stop,
      );
      expect(first.stopped, isTrue);
      expect(first.movedEntries, 1);
      expect((await relativeFiles(sourcePath)).length, 4);
      expect((await relativeFiles(targetPath)).length, 1);

      final second = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(second.stopped, isFalse);
      expect(second.movedEntries, 3);
      expect(second.failures, isEmpty);
      expect(await hasPendingDownloadEntries(sourcePath), isFalse);
      expect((await relativeFiles(targetPath)).length, 4);
      expect(await relativeFiles(sourcePath), isEmpty);
    });
  });

  group('存储紧张模式：搬一本删一本', () {
    test('被中断时，已经搬走的那几本已从旧目录消失', () async {
      await seedComics(4);

      var checks = 0;
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
        shouldStop: () => ++checks > 1,
      );

      expect(result.stopped, isTrue);
      expect(result.movedEntries, 1);
      // 与默认模式相反：搬走的立刻从源里消失，峰值占用最小。
      expect((await relativeFiles(sourcePath)).length, 3);
      expect((await relativeFiles(targetPath)).length, 1);
    });

    test('进度阶段始终是 moving，进度条跑满', () async {
      await seedComics(2);

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
        onProgress: events.add,
      );

      // 079 P0-7：低存储模式同样先预扫（`scanning`），搬移阶段仍是 `moving`。
      expect(
        events
            .where((e) => e.phase != DownloadMigrationPhase.scanning)
            .every((e) => e.phase == DownloadMigrationPhase.moving),
        isTrue,
      );
      expect(events.last.fraction, 1.0);
      expect(await relativeFiles(sourcePath), isEmpty);
    });

    test('中断后继续也能搬完', () async {
      await seedComics(3);

      var checks = 0;
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
        shouldStop: () => ++checks > 1,
      );
      final second = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
      );

      expect(second.failures, isEmpty);
      expect((await relativeFiles(targetPath)).length, 3);
      expect(await hasPendingDownloadEntries(sourcePath), isFalse);
    });
  });

  group('中断残留的暂存条目不会被误判成已搬好', () {
    test('目标只有半成品时不跳过，而是重新复制一份完整的', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'PAGE1');
      await writeFile(sourcePath, 'comic-1/2.jpg', 'PAGE2');
      // 模拟上次复制到一半被杀：暂存目录里只有一页。
      await writeFile(
        targetPath,
        'comic-1$kDownloadMigrationPartialSuffix/1.jpg',
        'PAGE1',
      );

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      // 目标拿到的是完整副本，而不是那份半成品。
      expect(await relativeFiles(targetPath), [
        'comic-1/1.jpg',
        'comic-1/2.jpg',
      ]);
      // 半成品被清掉，不留垃圾。
      expect(
        (await relativeFiles(targetPath))
            .any((f) => f.contains(kDownloadMigrationPartialSuffix)),
        isFalse,
      );
      // 完整副本就位后源才被清理。
      expect(await relativeFiles(sourcePath), isEmpty);
    });

    test('复制走的是暂存名再改正式名', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'PAGE1');

      await migrateDownloadEntries(from: sourcePath, to: targetPath);

      final names = (await Directory(targetPath)
              .list()
              .map((e) => p.basename(e.path))
              .toList())
          .toList();
      expect(names, ['comic-1']);
    });
  });

  group('进度模型', () {
    test('按时间片合并上报，最后一个回调必须到 100%', () async {
      await seedComics(3);
      const fileCount = 3;

      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      // 契约 1：最后一个回调必须完成 —— done == total 且比例 100%。
      // 这一条取代了旧的「按条目回调、恰好 6 帧」：50 ms 合并后帧数不再是契约，
      // 但"最后一帧必须到顶"是。
      expect(events.last.fraction, 1.0);
      expect(events.last.completed, events.last.total);
      expect(events.last.total, fileCount, reason: 'total 是文件数（3 本 × 1 个文件）');

      // 契约 2：不能只发一帧（否则进度条全程不动）。
      expect(events.length, greaterThanOrEqualTo(2));

      // 契约 3：合并必须有效 —— **复制段**的帧数不得超过文件数。
      // （清理段按条目一帧、不参与 50 ms 合并，所以不套用这个上界。）
      final copyingFrames = events
          .where((e) => e.phase == DownloadMigrationPhase.copying)
          .toList(growable: false);
      expect(copyingFrames, isNotEmpty);
      expect(copyingFrames.length, lessThanOrEqualTo(fileCount),
          reason: '50 ms 合并后复制段不应每个文件一帧：$copyingFrames');
      // 帧数不写死：只要求单调不减、最后一帧到顶。
      for (var i = 1; i < copyingFrames.length; i++) {
        expect(copyingFrames[i].completed,
            greaterThanOrEqualTo(copyingFrames[i - 1].completed));
      }
      expect(copyingFrames.last.completed, fileCount);
      expect(copyingFrames.last.total, fileCount);

      // 清理段按真实删除文件数递增，消息可按时间合并。
      final cleaningFrames = events
          .where((e) => e.phase == DownloadMigrationPhase.cleaningUp)
          .toList(growable: false);
      expect(cleaningFrames, isNotEmpty);
      expect(cleaningFrames.first.completed, 0);
      expect(cleaningFrames.last.completed, 3);
      for (var i = 1; i < cleaningFrames.length; i++) {
        expect(cleaningFrames[i].completed,
            greaterThan(cleaningFrames[i - 1].completed));
      }
      expect(cleaningFrames.every((e) => e.total == fileCount), isTrue);

      expect(events.every((e) => e.currentEntry.isNotEmpty), isTrue);
    });

    test('total 是文件数，不是条目数（2 本 × 2 个文件 ⇒ total 4）', () async {
      // 10-28 那次口径漂移的回归闸：旧条目级路径报 `entries.length`（= 2），
      // 快路径报文件数（= 4），UI 却统一写「项」。这里把两边都钉到 4。
      for (var i = 0; i < 2; i++) {
        await writeFile(sourcePath, 'comic-$i/1.jpg', 'IMG$i-A');
        await writeFile(sourcePath, 'comic-$i/2.jpg', 'IMG$i-B');
      }

      final events = <DownloadMigrationProgress>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );

      // `movedEntries` 仍是**条目**口径（2 本），不要顺手改成文件数。
      expect(result.movedEntries, 2);
      expect(result.failures, isEmpty);

      final moved = events
          .where((e) => e.phase != DownloadMigrationPhase.scanning)
          .toList(growable: false);
      expect(moved.map((e) => e.total).toSet(), <int>{4},
          reason: 'total 必须是 4 个文件，而不是 2 个条目');
      expect(events.last.completed, 4);
      expect(events.last.fraction, 1.0);

      // 清理段按实际删除的文件递增；时间合并会让中间帧数量随设备而变。
      final cleanFrames = events
          .where((e) => e.phase == DownloadMigrationPhase.cleaningUp)
          .toList(growable: false);
      expect(cleanFrames, isNotEmpty);
      for (var i = 1; i < cleanFrames.length; i++) {
        expect(cleanFrames[i].completed,
            greaterThan(cleanFrames[i - 1].completed));
      }
      expect(cleanFrames.last.completed, 4);
      expect(cleanFrames.every((e) => e.total == 4), isTrue);
      expect(await relativeFiles(sourcePath), isEmpty);
    });

    test('整体进度单调不减，不会在阶段切换时倒退', () async {
      await seedComics(3);

      final fractions = <double>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) => fractions.add(progress.fraction),
      );

      for (var i = 1; i < fractions.length; i++) {
        expect(
          fractions[i],
          greaterThanOrEqualTo(fractions[i - 1]),
          reason: '进度在第 $i 步倒退了：$fractions',
        );
      }
      expect(fractions.last, 1.0);
    });

    test('阶段到比例的映射：复制占前 80%，清理占后 20%（112 按实测占比调整）', () {
      const copying = DownloadMigrationProgress(
        completed: 1,
        total: 2,
        currentEntry: 'a',
        phase: DownloadMigrationPhase.copying,
      );
      const cleaning = DownloadMigrationProgress(
        completed: 1,
        total: 2,
        currentEntry: 'a',
        phase: DownloadMigrationPhase.cleaningUp,
      );
      const moving = DownloadMigrationProgress(
        completed: 1,
        total: 4,
        currentEntry: 'a',
      );

      expect(copying.fraction, closeTo(0.40, 1e-9));
      expect(cleaning.fraction, closeTo(0.90, 1e-9));
      expect(moving.fraction, closeTo(0.25, 1e-9));
      expect(moving.phase, DownloadMigrationPhase.moving);
    });

    test('没有条目时视为已完成', () {
      const empty = DownloadMigrationProgress(
        completed: 0,
        total: 0,
        currentEntry: '',
      );
      expect(empty.fraction, 1.0);
    });

    test('没有条目时不回调进度', () async {
      final events = <DownloadMigrationProgress>[];
      await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: events.add,
      );
      expect(events, isEmpty);
    });
  });

  group('目标已存在同名条目', () {
    // 078 §P0-2 改写（原 479/496）：源 `'SOURCE'` 6 字节 vs 目标 `'EXISTING'`
    // 8 字节 —— 长度不同就是**不匹配**，不能再判成"已搬好"。旧断言
    // `skipped=1 / moved=0 / 目标仍是 EXISTING` 会掩盖"历史半写目标"的数据风险。
    test('默认模式：内容不匹配 → 隔离旧目标后重搬，不覆盖也不 merge', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'SOURCE');
      await writeFile(targetPath, 'comic-1/1.jpg', 'EXISTING');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      // 正式名来自源（6 字节），旧内容进了 conflict_* 隔离副本。
      expect(await readFile(targetPath, 'comic-1/1.jpg'), 'SOURCE');
      final conflicts = Directory(targetPath)
          .listSync()
          .where((entry) => p.basename(entry.path).contains('.conflict_'))
          .toList();
      expect(conflicts, hasLength(1), reason: '旧目标必须被隔离，不能静默覆盖');
      expect(
        await File(p.join(conflicts.single.path, '1.jpg')).readAsString(),
        'EXISTING',
      );
      // 源里那份已经被清理（内容已安全落到正式名）。
      expect(await relativeFiles(sourcePath), isEmpty);
    });

    test('存储紧张模式：同样隔离旧目标再搬，清掉源里多余的副本', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'SOURCE');
      await writeFile(targetPath, 'comic-1/1.jpg', 'EXISTING');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      expect(await readFile(targetPath, 'comic-1/1.jpg'), 'SOURCE');
      expect(await relativeFiles(sourcePath), isEmpty);
    });

    // 078 §P0-2：**同大小即跳过，不是内容校验**（与 M1 一致的已知取舍）。
    test('同大小不同内容 → 跳过（不做内容校验），目标原样保留', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'AAAAAA');
      await writeFile(targetPath, 'comic-1/1.jpg', 'BBBBBB');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      // 判据只有类型 + 文件数 + 总字节：同大小视为"已完整"，跳过并清源。
      expect(result.skippedEntries, 1);
      expect(result.movedEntries, 0);
      expect(result.failures, isEmpty);
      expect(await readFile(targetPath, 'comic-1/1.jpg'), 'BBBBBB');
      expect(await relativeFiles(sourcePath), isEmpty);
    });
  });

  group('拒绝危险目标', () {
    test('目标位于源目录内部 → **允许**，且不会把目标自己搬进去（真机配置）', () async {
      // 真机实证的配置（用户实际踩到的）：
      //   源   `/storage/emulated/0/1/pica`
      //   目标 `/storage/emulated/0/1/pica/picakeep/download`
      //
      // 此前这里直接抛「目标目录不能位于源目录内部」，于是"继续转移下载数据"
      // 每次必失败、续传状态**永远清不掉**（用户在真机上卡了好几天）。
      // 正确做法是允许，但遍历时跳过"通往目标的那条路径"。
      await seedComics(2);
      final nested = p.join(sourcePath, 'picakeep', 'download');
      await Directory(nested).create(recursive: true);
      await writeFile(nested, 'new-comic/1.jpg', 'NEW');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: nested,
        deleteSourceAsWeGo: true,
      );

      expect(result.movedEntries, 2);
      expect(result.failures, isEmpty);
      // 旧内容确实搬进来了。
      expect(Directory(p.join(nested, 'comic-0')).existsSync(), isTrue);
      expect(Directory(p.join(nested, 'comic-1')).existsSync(), isTrue);
      // 目标里原有的内容一个没动。
      expect(File(p.join(nested, 'new-comic', '1.jpg')).existsSync(), isTrue);
      // **关键回归**：目标里不能出现自嵌套的一份 `picakeep/`
      // （少了那条路径过滤就会把 `picakeep/` 整个搬进 `picakeep/download/`）。
      expect(
        Directory(p.join(nested, 'picakeep')).existsSync(),
        isFalse,
        reason: '把目标目录自己当成待搬条目 = 自嵌套',
      );
      // 源目录本身也不能被删掉（目标还在它里面）。
      expect(Directory(sourcePath).existsSync(), isTrue);
      expect(Directory(nested).existsSync(), isTrue);
    });

    test('默认复制模式同样跳过目标路径（否则会自我递归复制）', () async {
      await seedComics(1);
      final nested = p.join(sourcePath, 'picakeep', 'download');
      await Directory(nested).create(recursive: true);

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: nested,
      );

      expect(result.failures, isEmpty);
      expect(Directory(p.join(nested, 'comic-0')).existsSync(), isTrue);
      expect(Directory(p.join(nested, 'picakeep')).existsSync(), isFalse);
      // 默认模式是"全部复制成功后再清理旧目录"，所以收尾阶段**同样会删源**；
      // 但源目录本身必须还在（目标在它里面，不能连它一起删）。
      expect(Directory(p.join(sourcePath, 'comic-0')).existsSync(), isFalse);
      expect(Directory(sourcePath).existsSync(), isTrue);
    });

    test('源目录位于目标内部时抛异常', () async {
      await seedComics(1);

      await expectLater(
        migrateDownloadEntries(from: sourcePath, to: workspace.path),
        throwsA(isA<DownloadMigrationException>()),
      );
      expect(await relativeFiles(sourcePath), ['comic-0/1.jpg']);
    });

    test('源或目标为空串时抛异常', () async {
      await expectLater(
        migrateDownloadEntries(from: '', to: targetPath),
        throwsA(isA<DownloadMigrationException>()),
      );
      await expectLater(
        migrateDownloadEntries(from: sourcePath, to: '  '),
        throwsA(isA<DownloadMigrationException>()),
      );
    });
  });

  group('copyDirectoryContents：只复制、绝不删源', () {
    test('复制完成后源目录必须一个条目都不少', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'IMG1');
      await writeFile(sourcePath, 'comic-2/1.jpg', 'IMG2');
      await writeFile(sourcePath, 'download.db', 'DB');

      final result = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.movedEntries, 3);
      expect(result.failures, isEmpty);
      // 关键断言：这是原应用的数据，绝不能动。
      expect(await relativeFiles(sourcePath), [
        'comic-1/1.jpg',
        'comic-2/1.jpg',
        'download.db',
      ]);
      expect(await relativeFiles(targetPath), [
        'comic-1/1.jpg',
        'comic-2/1.jpg',
        'download.db',
      ]);
    });

    test('与迁移不同：download.db 也要复制过来', () async {
      // migrateDownloadEntries 会刻意跳过 download.db（它由 seed 单独处理），
      // 但复制场景下这份库必须一起过来 —— 少了它，本应用不认识这些目录。
      await writeFile(sourcePath, 'download.db', 'DB');
      await writeFile(sourcePath, 'comic-1/1.jpg', 'IMG');

      await copyDirectoryContents(from: sourcePath, to: targetPath);

      expect(await readFile(targetPath, 'download.db'), 'DB');
    });

    test('重复执行会跳过已存在的，不重复占用空间', () async {
      await seedComics(2);

      final first = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );
      final second = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );

      expect(first.movedEntries, 2);
      expect(second.movedEntries, 0);
      expect(second.skippedEntries, 2);
      expect((await relativeFiles(targetPath)).length, 2);
      expect((await relativeFiles(sourcePath)).length, 2);
    });

    test('中断后源目录仍然完整，重跑可接着复制', () async {
      await seedComics(4);

      debugMigrationConcurrencyOverride = 1;
      var stop = false;
      final stopped = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) {
          if (progress.completed == 1) stop = true;
        },
        shouldStop: () => stop,
      );
      expect(stopped.stopped, isTrue);
      expect(stopped.movedEntries, 1);
      expect((await relativeFiles(sourcePath)).length, 4, reason: '源必须完整');
      expect((await relativeFiles(targetPath)).length, 1);

      final again = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );
      expect(again.movedEntries, 3);
      expect((await relativeFiles(targetPath)).length, 4);
    });

    test('进度阶段是 copying', () async {
      await seedComics(2);

      final phases = <DownloadMigrationPhase>[];
      await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
        onProgress: (p) => phases.add(p.phase),
      );

      expect(phases, everyElement(DownloadMigrationPhase.copying));
    });

    test('源目录不存在时安静返回 0', () async {
      await Directory(sourcePath).delete(recursive: true);
      final result = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );
      expect(result.movedEntries, 0);
      expect(result.failures, isEmpty);
    });

    test('源与目标相同则不做任何事', () async {
      await seedComics(1);
      final result = await copyDirectoryContents(
        from: sourcePath,
        to: sourcePath,
      );
      expect(result.movedEntries, 0);
      expect((await relativeFiles(sourcePath)).length, 1);
    });
  });

  group('hasPendingDownloadEntries', () {
    test('只有 download.db 时返回 false（记录不算没搬完）', () async {
      await writeFile(sourcePath, 'download.db', 'DB');
      expect(await hasPendingDownloadEntries(sourcePath), isFalse);
    });

    test('还有漫画目录时返回 true', () async {
      await writeFile(sourcePath, 'comic-1/1.jpg', 'IMG');
      expect(await hasPendingDownloadEntries(sourcePath), isTrue);
    });

    test('空目录返回 false', () async {
      expect(await hasPendingDownloadEntries(sourcePath), isFalse);
    });

    test('目录不存在返回 false', () async {
      await Directory(sourcePath).delete(recursive: true);
      expect(await hasPendingDownloadEntries(sourcePath), isFalse);
    });

    test('目标在源目录内部：「只剩通往目标的路径」也算搬完（真机实证）', () async {
      // 真机现场：旧目录 `/storage/emulated/0/1/pica` 里只剩
      // `download.db` 与 `picakeep/`（= 目标的父目录链），
      // 3.7 G 内容其实**已经全部搬进**新目录 —— 完成判定却永远为真，
      // 用户反复看到「转移未完成」，续传记录也永远销不掉。
      final nested = p.join(sourcePath, 'picakeep', 'download');
      await Directory(nested).create(recursive: true);
      await writeFile(sourcePath, 'download.db', 'DB');

      // 不传 `to`：保持既有语义，`picakeep/` 被当成"还有内容"。
      expect(await hasPendingDownloadEntries(sourcePath), isTrue);
      // 传了 `to`：正确判定为"已搬完"。
      expect(
        await hasPendingDownloadEntries(sourcePath, to: nested),
        isFalse,
        reason: '通往目标的路径不该被算成未搬完的内容',
      );
    });

    test('目标在源目录内部：还有真正的漫画目录时仍算未搬完', () async {
      final nested = p.join(sourcePath, 'picakeep', 'download');
      await Directory(nested).create(recursive: true);
      await writeFile(sourcePath, 'comic-0/1.jpg', 'IMG');

      expect(
        await hasPendingDownloadEntries(sourcePath, to: nested),
        isTrue,
        reason: '跳过目标路径不等于把一切都当搬完',
      );
    });
  });

  group('hasMigratableDownloadContent', () {
    test('目录不存在返回 false', () async {
      await Directory(sourcePath).delete(recursive: true);
      expect(await hasMigratableDownloadContent(sourcePath), isFalse);
    });

    test('空路径返回 false', () async {
      expect(await hasMigratableDownloadContent(''), isFalse);
      expect(await hasMigratableDownloadContent('   '), isFalse);
    });

    test('空目录返回 false', () async {
      expect(await hasMigratableDownloadContent(sourcePath), isFalse);
    });

    test('只有 download.db 也算有内容', () async {
      await writeFile(sourcePath, 'download.db', 'DB');
      expect(await hasMigratableDownloadContent(sourcePath), isTrue);
    });

    test('只有子目录时返回 true', () async {
      await Directory(p.join(sourcePath, 'comic-1')).create();
      expect(await hasMigratableDownloadContent(sourcePath), isTrue);
    });
  });

  group('端到端：先切目录再搬的完整序列', () {
    test('复制库 -> 搬漫画 -> 旧目录只剩库', () async {
      // 088 复查 P1-1：gate 会真读行数，文本夹具会被判 unreadable。
      await createDownloadDb(sourcePath, 3);
      await seedComics(3);

      // 1. 数据库先行，新目录立刻可用。
      expect(
        await seedDownloadDatabase(from: sourcePath, to: targetPath),
        isTrue,
      );
      expect(await downloadDatabaseRowCount(targetPath), 3);

      // 2. 逐个搬漫画（默认模式：全部复制成功后才清理）。
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.movedEntries, 3);
      expect(result.failures, isEmpty);
      expect(await hasPendingDownloadEntries(sourcePath), isFalse);
      // 旧目录只剩一份数据库备份，供用户确认后再自行删除。
      expect(await relativeFiles(sourcePath), ['download.db']);
      expect(await relativeFiles(targetPath), [
        'comic-0/1.jpg',
        'comic-1/1.jpg',
        'comic-2/1.jpg',
        'download.db',
      ]);
    });

    test('存储紧张模式的完整序列同样收尾干净', () async {
      await createDownloadDb(sourcePath, 3);
      await seedComics(3);

      await seedDownloadDatabase(from: sourcePath, to: targetPath);
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
      );

      expect(result.movedEntries, 3);
      expect(result.failures, isEmpty);
      expect(await relativeFiles(sourcePath), ['download.db']);
      expect(await relativeFiles(targetPath), [
        'comic-0/1.jpg',
        'comic-1/1.jpg',
        'comic-2/1.jpg',
        'download.db',
      ]);
    });
  });

  // 074 §4 P1-3：M4 条目级并发 1–4（`<50` 用 1、`50–500` 用 2、`>500` 用 4；
  // Android/机械盘可强制 1）。这里用测试注入把并发压到 3，只验证并发下的语义。
  group('074 P1-3：条目级并发', () {
    test('并发数按条目数自适应：<50 → 1，50–500 → 2，>500 → 4', () {
      // Windows/桌面默认；Android 在 `_migrationConcurrency` 里被强制成 1
      //（内部常量，不加设置项）。
      if (Platform.isAndroid) {
        expect(debugMigrationConcurrencyFor(10), 1);
        expect(debugMigrationConcurrencyFor(100), 1);
        expect(debugMigrationConcurrencyFor(1000), 1);
        return;
      }
      expect(debugMigrationConcurrencyFor(0), 1);
      expect(debugMigrationConcurrencyFor(49), 1);
      expect(debugMigrationConcurrencyFor(50), 2);
      expect(debugMigrationConcurrencyFor(500), 2);
      expect(debugMigrationConcurrencyFor(501), 4);
      expect(debugMigrationConcurrencyFor(100000), 4);
    });

    test('并发 3 时 completed 单调递增、无重复计数、最终 100%', () async {
      debugMigrationConcurrencyOverride = 3;
      await seedComics(10);
      final completed = <int>[];
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) {
          if (progress.phase == DownloadMigrationPhase.copying) {
            completed.add(progress.completed);
          }
        },
      );

      expect(result.movedEntries, 10);
      expect(result.failures, isEmpty);
      expect(completed, hasLength(10), reason: '每条只回调一次，不得重复计数');
      expect(completed.toSet(), hasLength(10));
      for (var i = 1; i < completed.length; i++) {
        expect(completed[i], greaterThan(completed[i - 1]),
            reason: 'completed 必须单调递增（单 isolate 自增，不需要锁）');
      }
      expect(completed.last, 10);
    });

    test('早退时在飞任务全部落地后才判定：一个源都不删，且无半写 staging', () async {
      debugMigrationConcurrencyOverride = 3;
      await seedComics(10);
      var stopped = false;
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        shouldStop: () {
          if (stopped) return true;
          stopped = true;
          return false;
        },
      );

      expect(result.stopped, isTrue);
      // 默认模式：复制阶段被中断 → 源目录一条都不删（在飞的也都落地了）。
      expect((await relativeFiles(sourcePath)).length, 10);
      final names = (await relativeFiles(targetPath))
          .map((path) => path.split('/').first)
          .toSet();
      for (final name in names) {
        expect(name.endsWith(kDownloadMigrationPartialSuffix), isFalse,
            reason: '早退不得把半写 staging 留在目标里');
      }
      expect(await hasPendingDownloadEntries(sourcePath), isTrue);
    });

    test('搬一本删一本模式下早退：不丢条目、不留半写 staging', () async {
      debugMigrationConcurrencyOverride = 3;
      await seedComics(10);
      var stopped = false;
      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
        shouldStop: () {
          if (stopped) return true;
          stopped = true;
          return false;
        },
      );

      expect(result.stopped, isTrue);
      expect(result.failures, isEmpty);
      // 每个条目要么还在源里、要么已经完整落到目标，不能两头都缺。
      final sourceNames = (await relativeFiles(sourcePath))
          .map((path) => path.split('/').first)
          .toSet();
      final targetNames = (await relativeFiles(targetPath))
          .map((path) => path.split('/').first)
          .toSet();
      expect(sourceNames.intersection(targetNames), isEmpty,
          reason: '搬走的条目必须已从源删除；没搬的必须仍在源里');
      expect(sourceNames.union(targetNames).length, 10);
      for (final name in targetNames) {
        expect(name.endsWith(kDownloadMigrationPartialSuffix), isFalse,
            reason: '早退不得把半写 staging 留在目标里');
      }
    });
  });

  // 077 P1：M4 条目字节进度（整体比例仍是 0.9/0.1，不重算）。
  test('077：当前条目字节上报，最终等于条目总大小', () async {
    await writeFile(sourcePath, 'a.txt', '12345');
    await writeFile(sourcePath, 'b/c.txt', '1234567');
    final reports = <DownloadMigrationProgress>[];
    await migrateDownloadEntries(
      from: sourcePath,
      to: targetPath,
      onProgress: reports.add,
    );

    expect(reports, isNotEmpty);
    expect(reports.any((p) => p.currentEntryTotalBytes > 0), isTrue);
    expect(
      reports.any((p) =>
          p.currentEntryTotalBytes > 0 &&
          p.currentEntryBytes == p.currentEntryTotalBytes),
      isTrue,
      reason: '条目完成时必须上报 currentEntryBytes == currentEntryTotalBytes',
    );
    for (final progress in reports) {
      expect(progress.fraction, lessThanOrEqualTo(1.0));
    }
  });

  // 078 §P0-1：失败项持久化 + 只重试失败项（不重新复制已成功条目）。
  group('078 P0-1：失败项与待清理项', () {
    /// 让 [name] 的**复制**必然失败。
    ///
    /// 用 `debugMigrationEntryFails` seam 而不是"占住 staging 名字"：后者会被
    /// 入口的 `_cleanupPartialArtifacts` 先删掉，测出来的失败其实是另一种原因。
    /// 这个 seam 只在测试里写，生产代码为 null 时行为与改动前一致。
    void makeCopyFail(String name) {
      final previous = debugMigrationEntryFails;
      debugMigrationEntryFails =
          (value) => value == name || (previous?.call(value) ?? false);
    }

    tearDown(() => debugMigrationEntryFails = null);

    test('默认模式：失败项进 failedNames，已复制项进 cleanupPendingNames', () async {
      await writeFile(sourcePath, 'A/1.jpg', 'AAAA');
      await writeFile(sourcePath, 'B/nested/1.jpg', 'X');
      makeCopyFail('B');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.failedNames, contains('B'));
      expect(result.cleanupPendingNames, contains('A'));
      expect(result.failures, hasLength(1));
      expect(result.failures.single, startsWith('B: '),
          reason: '失败文案必须以条目名开头，持久化日志才可读');
      expect(result.failures.single, contains('测试注入：复制失败'));
      // 默认模式有失败 → 源一个都不删（含已复制成功的 A）。
      expect(await relativeFiles(sourcePath), contains('A/1.jpg'));
      expect(await relativeFiles(sourcePath), contains('B/nested/1.jpg'));
    });

    test('重跑只重试失败项：A 不再复制，但会被清理；B 修好后搬完', () async {
      await writeFile(sourcePath, 'A/1.jpg', 'AAAA');
      await writeFile(sourcePath, 'B/nested/1.jpg', 'X');
      makeCopyFail('B');

      final first = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );
      expect(first.failedNames, contains('B'));

      // 模拟用户修好 B 的阻塞。
      debugMigrationEntryFails = null;

      final second = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        retryEntries: first.failedNames.toSet(),
        cleanupEntries: first.cleanupPendingNames.toSet(),
      );

      expect(second.failures, isEmpty);
      // A 上次已经复制过：这次是 skipped（不重新复制），但仍被清理。
      expect(second.skippedEntries, greaterThanOrEqualTo(1));
      expect(second.movedEntries, 1);
      expect(await readFile(targetPath, 'A/1.jpg'), 'AAAA');
      expect(await readFile(targetPath, 'B/nested/1.jpg'), 'X');
      expect(await relativeFiles(sourcePath), isEmpty, reason: '源应清空');
    });

    test('cleanupEntries 安全复核：目标被外部改坏 → 不删源、记失败、不复制', () async {
      await writeFile(sourcePath, 'A/1.jpg', 'AAAA');
      await writeFile(targetPath, 'A/1.jpg', 'AAAA');

      // 上次遗留的"已复制未清理"条目 A，目标这次被改坏（内容变了）。
      await writeFile(targetPath, 'A/1.jpg', 'CHANGED!');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        cleanupEntries: <String>{'A'},
      );

      expect(result.failedNames, contains('A'));
      expect(result.movedEntries, 0, reason: 'needsRecheck 条目不得重新复制');
      expect(await relativeFiles(sourcePath), contains('A/1.jpg'));
      // 不隔离、不覆盖：目标仍是用户改过的那份。
      expect(await readFile(targetPath, 'A/1.jpg'), 'CHANGED!');
      expect(
        Directory(targetPath)
            .listSync()
            .where((e) => p.basename(e.path).contains('.conflict_')),
        isEmpty,
        reason: 'needsRecheck 条目不得隔离目标',
      );
    });

    test('部分删源后的续跑保留完整目标，不把它隔离重搬', () async {
      await writeFile(sourcePath, 'A/2.jpg', 'SECOND');
      await writeFile(targetPath, 'A/1.jpg', 'FIRST');
      await writeFile(targetPath, 'A/2.jpg', 'SECOND');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        retryEntries: <String>{'A'},
        cleanupEntries: <String>{'A'},
      );

      expect(result.failedNames, contains('A'));
      expect(result.cleanupPendingNames, contains('A'));
      expect(await readFile(targetPath, 'A/1.jpg'), 'FIRST');
      expect(await readFile(targetPath, 'A/2.jpg'), 'SECOND');
      expect(await readFile(sourcePath, 'A/2.jpg'), 'SECOND');
      expect(
        Directory(targetPath)
            .listSync()
            .where((entry) => p.basename(entry.path).contains('.conflict_')),
        isEmpty,
      );
    });

    test('needsRecheck 失败后仍留在 cleanupPendingNames（复查 S2）', () async {
      await writeFile(sourcePath, 'A/1.jpg', 'AAAA');
      await writeFile(targetPath, 'A/1.jpg', 'CHANGED!');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        cleanupEntries: <String>{'A'},
      );

      // 关键：只进 failedNames 的话，第三次运行会把它当"本次新条目"→ 隔离改名。
      expect(result.failedNames, contains('A'));
      expect(result.cleanupPendingNames, contains('A'),
          reason: '必须保留待清理，下一次才不会走隔离重搬');

      // 模拟第三次运行：仍带 cleanupEntries → 依旧不隔离、不覆盖。
      final third = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        retryEntries: result.failedNames.toSet(),
        cleanupEntries: result.cleanupPendingNames.toSet(),
      );
      expect(third.movedEntries, 0);
      expect(await readFile(targetPath, 'A/1.jpg'), 'CHANGED!');
      expect(
        Directory(targetPath)
            .listSync()
            .where((e) => p.basename(e.path).contains('.conflict_')),
        isEmpty,
        reason: '第三次运行也不得把用户改过的目标隔离改名',
      );
      expect(await relativeFiles(sourcePath), contains('A/1.jpg'));
    });

    test('低存储模式：不产出 cleanupPendingNames（该集合只属默认模式）', () async {
      // 复查 S5：低存储模式按"搬一本删一本"整体重试，controller 固定传
      // `cleanupEntries: null`，所以这里**不再**反推待清理清单（旧实现是死数据）。
      await writeFile(sourcePath, 'A/1.jpg', 'AAAA');
      await writeFile(targetPath, 'A/1.jpg', 'AAAA');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
      );

      expect(result.cleanupPendingNames, isEmpty,
          reason: '低存储模式不保留 cleanupPending，避免与 controller 的 null 冲突');
      // 目标匹配 → skipped（并尝试删源；删不掉也只是 failedNames，不影响本断言）。
      expect(result.skippedEntries, 1);
      expect(result.movedEntries, 0);
    });

    test('低存储模式：删源失败被强制注入时进 failedNames（不靠条件跳过）', () async {
      // 复查 S4：旧用例是 `if (源还在)` 的条件断言，跨平台不可复现。
      // 这里用 `debugMigrationEntryFails` 让**搬移**失败，得到确定性的失败路径：
      // 条目进 failedNames、源完整、目标不产生半写。
      await writeFile(sourcePath, 'B/1.jpg', 'BBBB');
      debugMigrationEntryFails = (name) => name == 'B';

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
        deleteSourceAsWeGo: true,
      );

      expect(result.failedNames, contains('B'));
      expect(result.failures, isNotEmpty);
      expect(await relativeFiles(sourcePath), contains('B/1.jpg'),
          reason: '搬移失败必须保留源');
      expect(result.cleanupPendingNames, isEmpty, reason: '低存储模式不产出待清理集合');
    });
  });

  // 复查 S1：`copyDirectoryContents` 每条条目只发一次完成回调。
  group('078 复查 S1：copyDirectoryContents 进度回调不重复', () {
    test('每条成功条目只发一次完成回调，completed 严格递增', () async {
      // This is the entry-level duplicate-completion regression. The production
      // file worker intentionally coalesces progress and has separate coverage.
      debugMigrationConcurrencyOverride = 1;
      await writeFile(sourcePath, 'a/1.jpg', 'A');
      await writeFile(sourcePath, 'b/1.jpg', 'BB');
      await writeFile(sourcePath, 'c/1.jpg', 'CCC');

      final completed = <int>[];
      final result = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) => completed.add(progress.completed),
      );

      expect(result.movedEntries, 3);
      // 旧实现每条成功条目发两次（`i` 然后 `i+1`）→ 这里会是 6 条且重复。
      expect(completed, hasLength(3), reason: '每条条目只允许一次完成回调');
      expect(completed, [1, 2, 3], reason: 'completed 必须严格递增且不重复');
    });

    test('失败条目也只发一次回调（走统一的条目结束上报）', () async {
      await writeFile(sourcePath, 'ok/1.jpg', 'A');
      await writeFile(sourcePath, 'bad/1.jpg', 'B');
      debugMigrationEntryFails = (name) => name == 'bad';
      addTearDown(() => debugMigrationEntryFails = null);

      final completed = <int>[];
      final result = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
        onProgress: (progress) => completed.add(progress.completed),
      );

      expect(result.failedNames, contains('bad'));
      expect(completed, hasLength(2), reason: '成功与失败条目各一次');
      expect(completed, [1, 2]);
    });
  });

  // 078 §P0-2：目标裁决（类型 / 文件数 / 总字节 / staging 守卫 / 隔离命名）。
  group('078 P0-2：目标已存在时的裁决', () {
    test('目标文件比源短 → 隔离后重搬，旧内容保留在 conflict_*', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'LONGER-CONTENT');
      await writeFile(targetPath, 'comic/1.jpg', 'SHORT');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.failures, isEmpty);
      expect(await readFile(targetPath, 'comic/1.jpg'), 'LONGER-CONTENT');
      final conflicts = Directory(targetPath)
          .listSync()
          .where((e) => p.basename(e.path).startsWith('comic.conflict_'))
          .toList();
      expect(conflicts, hasLength(1));
      expect(
        await File(p.join(conflicts.single.path, '1.jpg')).readAsString(),
        'SHORT',
      );
    });

    test('目标目录少一个文件 → 隔离后重搬，目标不残留源里没有的旧文件', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'A');
      await writeFile(sourcePath, 'comic/2.jpg', 'B');
      await writeFile(targetPath, 'comic/1.jpg', 'A');
      await writeFile(targetPath, 'comic/old.jpg', 'OLD');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.failures, isEmpty);
      expect(
          await relativeFiles(p.join(targetPath, 'comic')), ['1.jpg', '2.jpg'],
          reason: '正式名必须来自源，不能 merge 进旧文件');
      final conflict = Directory(targetPath)
          .listSync()
          .whereType<Directory>()
          .firstWhere((e) => p.basename(e.path).contains('.conflict_'));
      expect(await relativeFiles(conflict.path), ['1.jpg', 'old.jpg']);
    });

    test('目标类型不匹配（源目录 / 目标文件）→ 隔离、不抛、failures 为空', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'A');
      await writeFile(targetPath, 'comic', 'I-AM-A-FILE');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.failures, isEmpty);
      expect(await readFile(targetPath, 'comic/1.jpg'), 'A');
      final conflicts = Directory(targetPath)
          .listSync()
          .where((e) => p.basename(e.path).contains('.conflict_'))
          .toList();
      expect(conflicts, hasLength(1));
      expect(await File(conflicts.single.path).readAsString(), 'I-AM-A-FILE');
    });

    test('staging 后缀目标不算完整副本：入口清理后重搬', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'A');
      // 预置一份"看起来像目标"的 staging 残留（内容还更完整）。
      await writeFile(
          targetPath, 'comic$kDownloadMigrationPartialSuffix/1.jpg', 'A');
      await writeFile(
          targetPath, 'comic$kDownloadMigrationPartialSuffix/2.jpg', 'B');

      final result = await migrateDownloadEntries(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.skippedEntries, 0);
      expect(result.movedEntries, 1);
      expect(await relativeFiles(p.join(targetPath, 'comic')), ['1.jpg']);
      // 入口的 `_cleanupPartialArtifacts` 已经把 staging 清掉。
      expect(
        Directory(targetPath).listSync().where((e) =>
            p.basename(e.path).endsWith(kDownloadMigrationPartialSuffix)),
        isEmpty,
      );
    });

    test('copyDirectoryContents：目标不匹配 → 记失败、目标原样、源完整', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'AAAA');
      await writeFile(targetPath, 'comic/1.jpg', 'BB');

      final result = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );

      expect(result.failedNames, contains('comic'));
      expect(result.movedEntries, 0);
      expect(result.skippedEntries, 0);
      expect(await readFile(targetPath, 'comic/1.jpg'), 'BB');
      expect(await relativeFiles(sourcePath), ['comic/1.jpg']);
      expect(
        Directory(targetPath)
            .listSync()
            .where((e) => p.basename(e.path).contains('.conflict_')),
        isEmpty,
        reason: '只复制场景不隔离（会产生用户不理解的副本）',
      );
    });

    test('copyDirectoryContents：第二次运行 download.db 大小不同 → skipped 不阻断',
        () async {
      await writeFile(sourcePath, 'download.db', 'DB-V1');
      await writeFile(sourcePath, 'comic/1.jpg', 'A');

      final first = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );
      expect(first.failures, isEmpty);

      // 模拟应用又写过源库：字节数变了。
      await writeFile(sourcePath, 'download.db', 'DB-V2-WITH-MORE-BYTES');

      final second = await copyDirectoryContents(
        from: sourcePath,
        to: targetPath,
      );

      expect(second.failures, isEmpty, reason: 'download.db 不参与 size 裁决');
      expect(second.skippedEntries, greaterThanOrEqualTo(2));
      expect(await readFile(targetPath, 'download.db'), 'DB-V1');
    });

    test('隔离命名：同毫秒两次冲突 → _2 后缀，不覆盖第一份', () async {
      debugMigrationConflictClock =
          () => DateTime.fromMillisecondsSinceEpoch(1);
      addTearDown(() => debugMigrationConflictClock = DateTime.now);

      // 注意两边长度必须**不同**：同大小会被判"已完整"而跳过（见上一组用例）。
      await writeFile(sourcePath, 'comic/1.jpg', 'NEW-ONE');
      await writeFile(targetPath, 'comic/1.jpg', 'OLD1');
      await migrateDownloadEntries(from: sourcePath, to: targetPath);

      await writeFile(sourcePath, 'comic/1.jpg', 'NEW-TWO');
      await writeFile(targetPath, 'comic/1.jpg', 'OLD2');
      await migrateDownloadEntries(from: sourcePath, to: targetPath);

      final conflicts = Directory(targetPath)
          .listSync()
          .map((e) => p.basename(e.path))
          .where((name) => name.contains('.conflict_'))
          .toList()
        ..sort();
      expect(conflicts, ['comic.conflict_1', 'comic.conflict_1_2']);
      expect(await readFile(targetPath, 'comic.conflict_1/1.jpg'), 'OLD1');
      expect(await readFile(targetPath, 'comic.conflict_1_2/1.jpg'), 'OLD2');
    });
  });

  // 078 §P0-1：三态判定（`unknown` 不能当成"已搬完"）。
  group('078 P0-1：downloadEntriesState 三态', () {
    test('只剩 download.db → empty', () async {
      await writeFile(sourcePath, 'download.db', 'DB');
      expect(
          await downloadEntriesState(sourcePath), DownloadEntriesState.empty);
    });

    test('还有条目 → pending', () async {
      await writeFile(sourcePath, 'comic/1.jpg', 'A');
      expect(
          await downloadEntriesState(sourcePath), DownloadEntriesState.pending);
    });

    test('源不存在但父目录在 → empty（目录被删干净=完成）', () async {
      await Directory(sourcePath).delete(recursive: true);
      expect(
          await downloadEntriesState(sourcePath), DownloadEntriesState.empty);
    });

    test('源与父目录都不存在 → unknown（SD 卡拔出，不得当空）', () async {
      final gone = p.join(workspace.path, 'unmounted', 'download');
      expect(await downloadEntriesState(gone), DownloadEntriesState.unknown);
      // 保守 bool 包装必须把 unknown 也算成"还有活"。
      expect(await hasPendingDownloadEntries(gone), isTrue);
    });

    test('空路径 → unknown（复查 S3：读不到不等于确认空）', () async {
      expect(await downloadEntriesState(''), DownloadEntriesState.unknown);
      expect(await downloadEntriesState('   '), DownloadEntriesState.unknown);
      expect(await hasPendingDownloadEntries(''), isTrue,
          reason: '空路径不得让调用方以为"已搬完"');
    });
  });
}
