/// 迁移引擎零件的契约测试（`download_migration_engine.dart`）。
///
/// 这些函数的价值全在**边界**上：`null` 与 `0` 的区别、"读不到"要抛而不是
/// 返回 0、损坏的库不能冒充空库。所以用例刻意围着"坏情况"写，正常路径只
/// 用来确认没有误报。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_migration_engine.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 生产代码用 `package:sqlite3` 直接开库；Windows 测试机必须先把原生库指到
  // 仓库自带的 DLL，否则 `sqlite3.open` 直接抛 "DynamicLibrary not found"。
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_engine_');
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄，留给系统临时目录清理即可。
    }
  });

  Future<void> writeFile(String root, String relative, String content) async {
    final file = File(p.join(root, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  /// 造一个真实可读的 `download.db`，带 `directory`/`size` 两列。
  Future<void> createDownloadDb(
    String root, {
    required List<(String directory, double size)> rows,
  }) async {
    await Directory(root).create(recursive: true);
    final db = sqlite3.open(p.join(root, kMigrationDatabaseFileName));
    try {
      db.execute(
        'create table if not exists download '
        '(id text primary key, directory text, size real);',
      );
      for (var i = 0; i < rows.length; i++) {
        db.execute(
          "insert into download (id, directory, size) values ('id$i', ?, ?);",
          [rows[i].$1, rows[i].$2],
        );
      }
    } finally {
      db.dispose();
    }
  }

  group('measureDirectory', () {
    test('空目录 → (0, 0)', () async {
      final empty = p.join(workspace.path, 'empty');
      await Directory(empty).create(recursive: true);

      final summary = await measureDirectory(empty);
      expect(summary.files, 0);
      expect(summary.bytes, 0);
    });

    test('嵌套目录 → 递归计数与字节', () async {
      final root = p.join(workspace.path, 'nested');
      await writeFile(root, 'a.jpg', '12345');
      await writeFile(root, p.join('book', 'b.jpg'), '123');
      await writeFile(root, p.join('book', 'sub', 'c.jpg'), '1234567');

      final summary = await measureDirectory(root);
      expect(summary.files, 3);
      expect(summary.bytes, 5 + 3 + 7);
    });

    test('路径不存在 → 抛异常而不是返回 0', () async {
      // 返回 0 会让上层把"读失败"当成"这里什么都没有"，进而覆盖或删除。
      expect(
        measureDirectory(p.join(workspace.path, 'missing')),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('路径是文件而非目录 → 抛异常', () async {
      await writeFile(workspace.path, 'single.jpg', 'x');
      expect(
        measureDirectory(p.join(workspace.path, 'single.jpg')),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  group('readDownloadDirectorySizes', () {
    test('按 directory 去重取 max，忽略空目录名', () async {
      final root = p.join(workspace.path, 'sizes');
      await createDownloadDb(root, rows: const [
        ('comic-a', 1.5),
        ('comic-a', 2.5),
        ('comic-b', 0.5),
        ('', 9.0),
      ]);

      final sizes = await readDownloadDirectorySizes(
        p.join(root, kMigrationDatabaseFileName),
      );
      expect(sizes, isNotNull);
      expect(sizes!['comic-a'], 2.5);
      expect(sizes['comic-b'], 0.5);
      expect(sizes.containsKey(''), isFalse);
      expect(sizes.length, 2);
    });

    test('库不存在 → null（不是空 map）', () async {
      expect(
        await readDownloadDirectorySizes(
          p.join(workspace.path, 'nope', kMigrationDatabaseFileName),
        ),
        isNull,
      );
    });

    test('库损坏 → null，不抛', () async {
      final root = p.join(workspace.path, 'broken');
      await writeFile(root, kMigrationDatabaseFileName, 'not a sqlite db');
      expect(
        await readDownloadDirectorySizes(
          p.join(root, kMigrationDatabaseFileName),
        ),
        isNull,
      );
    });
  });

  group('downloadDatabaseRowCount', () {
    test('库不存在 → null；空库 → 0；有记录 → 行数', () async {
      final root = p.join(workspace.path, 'rows');
      expect(await downloadDatabaseRowCount(root), isNull);

      await createDownloadDb(root, rows: const []);
      expect(await downloadDatabaseRowCount(root), 0);

      await File(p.join(root, kMigrationDatabaseFileName)).delete();
      await createDownloadDb(
        root,
        rows: const [('a', 1), ('b', 1), ('c', 1)],
      );
      expect(await downloadDatabaseRowCount(root), 3);
    });

    test('损坏的库 → null（不抛）', () async {
      final root = p.join(workspace.path, 'corrupt');
      await writeFile(root, kMigrationDatabaseFileName, 'not a sqlite db');
      expect(await downloadDatabaseRowCount(root), isNull);
    });
  });

  group('probeTargetDatabase', () {
    test('expectedRows <= 0 → ok（没有可比对的源）', () async {
      expect(
        await probeTargetDatabase(
          rootPath: p.join(workspace.path, 'nothing-here'),
          expectedRows: 0,
        ),
        DatabaseProbe.ok,
      );
    });

    test('没有库 → missing', () async {
      expect(
        await probeTargetDatabase(
          rootPath: p.join(workspace.path, 'no-db'),
          expectedRows: 3,
        ),
        DatabaseProbe.missing,
      );
    });

    test('行数少于期望 → behind；达到期望 → ok', () async {
      final root = p.join(workspace.path, 'target');
      await createDownloadDb(root, rows: const [('a', 1), ('b', 1)]);

      expect(
        await probeTargetDatabase(rootPath: root, expectedRows: 5),
        DatabaseProbe.behind,
      );
      expect(
        await probeTargetDatabase(rootPath: root, expectedRows: 2),
        DatabaseProbe.ok,
      );
      // 目标比源还多不算错：源库可能被外部删过几本。
      expect(
        await probeTargetDatabase(rootPath: root, expectedRows: 1),
        DatabaseProbe.ok,
      );
    });

    test('库损坏 → unreadable（不是 missing、也不是 behind）', () async {
      final root = p.join(workspace.path, 'bad-target');
      await writeFile(root, kMigrationDatabaseFileName, 'not a sqlite db');

      expect(
        await probeTargetDatabase(rootPath: root, expectedRows: 1),
        DatabaseProbe.unreadable,
      );
    });
  });

  group('verifyDatabaseIntegrity', () {
    test('正常库 → true', () async {
      final root = p.join(workspace.path, 'healthy');
      await createDownloadDb(root, rows: const [('a', 1)]);
      expect(
        await verifyDatabaseIntegrity(
          p.join(root, kMigrationDatabaseFileName),
        ),
        isTrue,
      );
    });

    test('损坏文件 → false', () async {
      final root = p.join(workspace.path, 'damaged');
      await writeFile(root, kMigrationDatabaseFileName, 'not a sqlite db');
      expect(
        await verifyDatabaseIntegrity(
          p.join(root, kMigrationDatabaseFileName),
        ),
        isFalse,
      );
    });

    test('文件不存在 → false', () async {
      expect(
        await verifyDatabaseIntegrity(
          p.join(workspace.path, 'gone', kMigrationDatabaseFileName),
        ),
        isFalse,
      );
    });
  });

  group('publishFromStaging', () {
    test('目录转正：目标残骸被清掉，staging 消失', () async {
      final staging = p.join(workspace.path, 'staging');
      final target = p.join(workspace.path, 'target');
      await writeFile(staging, '1.jpg', 'NEW');
      await writeFile(target, 'stale.jpg', 'OLD');

      await publishFromStaging(stagingPath: staging, targetPath: target);

      expect(await Directory(staging).exists(), isFalse);
      expect(
        await File(p.join(target, '1.jpg')).readAsString(),
        'NEW',
      );
      expect(await File(p.join(target, 'stale.jpg')).exists(), isFalse);
    });

    test('文件转正：覆盖同名文件', () async {
      final staging = p.join(workspace.path, 'db.staging');
      final target = p.join(workspace.path, kMigrationDatabaseFileName);
      await writeFile(workspace.path, 'db.staging', 'NEW');
      await writeFile(workspace.path, kMigrationDatabaseFileName, 'OLD');

      await publishFromStaging(stagingPath: staging, targetPath: target);

      expect(await File(target).readAsString(), 'NEW');
      expect(await File(staging).exists(), isFalse);
    });

    test('staging 不存在 → 抛异常，目标保持原样', () async {
      final target = p.join(workspace.path, 'keep');
      await writeFile(target, '1.jpg', 'KEEP');

      await expectLater(
        publishFromStaging(
          stagingPath: p.join(workspace.path, 'absent'),
          targetPath: target,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File(p.join(target, '1.jpg')).readAsString(), 'KEEP');
    });
  });
}
