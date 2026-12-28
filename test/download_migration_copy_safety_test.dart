/// 082 P0/P1/P2/P3：迁移 copy 回退路径的数据安全闸门。
///
/// 覆盖四条防线：
/// - **P0**：空间不足 / 未知 ⇒ `allowCopyFallback = false`，但迁移仍然执行；
/// - **P1**：复制后核对「文件数 + 总字节」，不通过**绝不删源**；
/// - **P2**：`copyFallbacks` / `copyFallbackBlocked` / `copyVerifyFailures` /
///   `emptyTargets` 四个计数真的自增；
/// - **P3**：空壳（源非空 / 目标 0 文件）⇒ 中止整轮，后续条目源仍在。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 生产代码用 `package:sqlite3` 直接读 `download.db`；Windows 测试机必须先把
  // 原生库指到仓库自带的 `windows/sqlite3.dll`（与既有测试同一套做法）。
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll')),
    );
  }

  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_082_');
    debugResetRenameDiagnostics();
    debugMigrationRenameFails = null;
    debugMigrationEntryFails = null;
    debugMigrationAfterCopyPublish = null;
    debugMigrationDirectorySummaryProbe = null;
    debugMigrationFileSizeProbe = null;
    debugMigrationSpaceProbe = null;
    debugLastSpaceCheck = null;
    debugMigrationSpaceFactor = 1.05;
    debugMigrationSpaceMarginBytes = 256 * 1024 * 1024;
    debugMigrationConcurrencyOverride = 0;
    LogManager.clear();
  });

  tearDown(() async {
    debugMigrationRenameFails = null;
    debugMigrationEntryFails = null;
    debugMigrationAfterCopyPublish = null;
    debugMigrationDirectorySummaryProbe = null;
    debugMigrationFileSizeProbe = null;
    debugMigrationSpaceProbe = null;
    debugLastSpaceCheck = null;
    debugMigrationSpaceFactor = 1.05;
    debugMigrationSpaceMarginBytes = 256 * 1024 * 1024;
    debugMigrationConcurrencyOverride = 0;
    debugResetRenameDiagnostics();
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });

  Future<void> writeFile(String path, String content) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  /// 造一个真实 schema 的 `download.db`（`size` 列单位是 MiB）。
  Future<void> createDownloadDb(
    String root,
    List<({String dir, double size})> rows,
  ) async {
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
      for (final row in rows) {
        db.execute(
          'insert or replace into download '
          '(id, title, subtitle, time, directory, size, json) '
          'values (?,?,?,?,?,?,?)',
          <Object?>[
            'id$index',
            'title$index',
            'subtitle',
            0,
            row.dir,
            row.size,
            '{}',
          ],
        );
        index++;
      }
    } finally {
      db.dispose();
    }
  }

  String logsText() =>
      LogManager.logs.map((log) => '${log.title} ${log.content}').join('\n');

  group('082 P0：df 解析（纯字符串）', () {
    test('6 列样本：parts[3] 是 Available，KiB × 1024', () {
      const output =
          'Filesystem     1K-blocks      Used Available Use% Mounted on\n'
          '/dev/fuse      484878060 472205138  12511864  98% /storage/emulated\n';
      expect(debugParseDfAvailableBytes(output), 12511864 * 1024);
    });

    test('3 列 / 空 / 非整数 ⇒ -1（未知）', () {
      expect(
        debugParseDfAvailableBytes(
            'Filesystem 1K-blocks Used\n/dev/fuse 100 200'),
        -1,
      );
      expect(debugParseDfAvailableBytes(''), -1);
      expect(
        debugParseDfAvailableBytes(
            'Filesystem 1K-blocks Used Available Use% Mounted on\n'
            '/dev/fuse 1 2 abc 3% /'),
        -1,
      );
    });
  });

  group('082 P0：requiredBytes 口径', () {
    test('按 directory 去重取 max；空壳与不存在的目录按 0 计', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'with_files', '1.jpg'), 'A');
      await writeFile(p.join(from.path, 'with_files', '2.jpg'), 'BB');
      // 空壳：有 size 记录、目录里只有一个空的 `1/`，递归文件数 0。
      await Directory(p.join(from.path, 'empty_shell', '1'))
          .create(recursive: true);
      await createDownloadDb(from.path, <({String dir, double size})>[
        (dir: 'with_files', size: 1),
        (dir: 'with_files', size: 2), // 同目录两行 → 取 max 2 MiB
        (dir: 'empty_shell', size: 500),
        (dir: 'missing_dir', size: 400),
      ]);
      debugMigrationSpaceProbe = (_) async => 1 << 40;

      final check = await checkDownloadMigrationSpace(
        from: from.path,
        to: p.join(workspace.path, 'to'),
      );

      final expected = (2 * 1024 * 1024 * 1.05).ceil() +
          256 * 1024 * 1024; // 只算 with_files 的 2 MiB + 系数 + 余量
      expect(check.requiredBytes, expected);
      expect(check.allowCopyFallback, isTrue);
      expect(check.reason, 'ok');
      expect(debugLastSpaceCheck?.requiredBytes, expected);
      // 空壳的 500 MiB / 不存在的 400 MiB 都不能算进去。
      expect(check.requiredBytes, lessThan(300 * 1024 * 1024));
    });
  });

  group('082 P0：空间不足 / 未知只禁回退，不拒绝迁移', () {
    test('空间不足 ⇒ allowCopyFallback=false，但迁移仍然执行', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'with_files', '1.jpg'), 'A');
      await writeFile(p.join(from.path, 'with_files', '2.jpg'), 'BB');
      await createDownloadDb(from.path, <({String dir, double size})>[
        (dir: 'with_files', size: 1),
      ]);
      debugMigrationSpaceProbe = (_) async => 0; // 0 可用 < required

      final to = p.join(workspace.path, 'to');
      // 088 库闸门：生产迁移前由 seed/prelude 把目标库放到位。本用例只验证
      // 「空间不足只禁 copy 回退、不拒绝迁移」，所以先造一份同库，避免被
      // `databaseStatus == missing` 的终局失败污染断言。
      await Directory(to).create(recursive: true);
      await createDownloadDb(to, <({String dir, double size})>[
        (dir: 'with_files', size: 1),
      ]);
      // 082 复查：copy 模式全程不调 rename，空间预检没有消费方；这条契约只在
      // move 模式（rename 失败 → 复制回退）成立，所以用 deleteSourceAsWeGo。
      final result = await migrateDownloadEntries(
        from: from.path,
        to: to,
        deleteSourceAsWeGo: true,
      );

      expect(result.allowCopyFallback, isFalse);
      expect(result.spaceReason, 'insufficient_for_fallback');
      expect(result.movedEntries, 1, reason: '禁的只是 copy 回退，迁移本身要照跑');
      expect(result.failures, isEmpty);
      expect(File(p.join(to, 'with_files', '1.jpg')).existsSync(), isTrue);
      expect(
          File(p.join(from.path, 'with_files', '1.jpg')).existsSync(), isFalse);
      expect(logsText(), contains('copyFallback=blocked'));
    });

    test('空间未知（probe 返回 -1）⇒ allowCopyFallback=false，迁移仍然执行', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'IMG');
      debugMigrationSpaceProbe = (_) async => -1;

      final result = await migrateDownloadEntries(
        from: from.path,
        to: p.join(workspace.path, 'to'),
        // 同上：空间闸门只服务 move 模式的复制回退。
        deleteSourceAsWeGo: true,
      );

      expect(result.allowCopyFallback, isFalse);
      expect(result.spaceReason, 'unknown');
      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
    });
  });

  group('082 P1：copy 后校验', () {
    test('禁回退时 rename 失败 ⇒ 不调 _copyEntity、源保留', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'IMG');
      debugMigrationSpaceProbe = (_) async => 0;
      debugMigrationRenameFails = (_) => const OSError('Cross-device link', 18);
      // `_copyEntity` 发布正式名后才会调这个 hook：调用数就是"复制了几次"。
      var copyPublishes = 0;
      debugMigrationAfterCopyPublish = (_) async => copyPublishes++;

      final result = await migrateDownloadEntries(
        from: from.path,
        to: p.join(workspace.path, 'to'),
        deleteSourceAsWeGo: true,
      );

      expect(result.movedEntries, 0);
      expect(copyPublishes, 0, reason: '禁回退时绝不能开始复制');
      expect(result.failures.join('\n'), contains('源已保留'));
      expect(File(p.join(from.path, 'item0', '1.jpg')).existsSync(), isTrue,
          reason: '禁止回退后源必须原封不动');
      expect(Directory(p.join(workspace.path, 'to', 'item0')).existsSync(),
          isFalse,
          reason: '根本不该开始复制');
      expect(downloadRenameDiagnostics.copyFallbackBlocked, 1);
      expect(downloadRenameDiagnostics.copyFallbacks, 0);
      expect(downloadRenameDiagnostics.copyVerifyFailures, 0);
    });

    test('源为空目录 ⇒ _verifyCopied 判 ok，不误报、不留源', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      // 空目录（递归文件数 0）是合法条目：搬过去还是空目录，不能每轮都判
      // "复制后校验失败"（`.picakeep_trash` 这类目录会永久卡住）。
      await Directory(p.join(from.path, 'empty_item')).create();
      debugMigrationSpaceProbe = (_) async => 1 << 40;
      debugMigrationRenameFails = (_) => const OSError('Cross-device link', 18);

      final to = p.join(workspace.path, 'to');
      final result = await migrateDownloadEntries(
        from: from.path,
        to: to,
        deleteSourceAsWeGo: true,
      );

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty,
          reason: '空目录的 _verifyCopied 必须 ok，不能报校验失败');
      expect(result.emptyShellDetected, isFalse);
      expect(downloadRenameDiagnostics.copyFallbacks, 1);
      expect(downloadRenameDiagnostics.copyVerifyFailures, 0);
      expect(downloadRenameDiagnostics.emptyTargets, 0);
      expect(Directory(p.join(to, 'empty_item')).existsSync(), isTrue);
      expect(Directory(p.join(from.path, 'empty_item')).existsSync(), isFalse,
          reason: '校验通过才允许删源');
    });

    test('复制成功但目标为空 ⇒ 源保留、verifyFail=1、empty=1、中止', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'IMG');
      debugMigrationSpaceProbe = (_) async => 1 << 40;
      debugMigrationRenameFails = (_) => const OSError('Cross-device link', 18);
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'item0') {
          // 模拟 scoped storage 的"复制返回成功、文件根本没落盘"。
          await Directory(destinationPath).delete(recursive: true);
        }
      };

      final result = await migrateDownloadEntries(
        from: from.path,
        to: p.join(workspace.path, 'to'),
        deleteSourceAsWeGo: true,
      );

      expect(result.movedEntries, 0);
      expect(result.emptyShellDetected, isTrue);
      expect(result.failures.join('\n'), contains('目标为空'));
      expect(File(p.join(from.path, 'item0', '1.jpg')).existsSync(), isTrue,
          reason: '校验失败绝不删源');
      expect(downloadRenameDiagnostics.copyFallbacks, 1);
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
      expect(downloadRenameDiagnostics.emptyTargets, 1);
    });

    test('_copyThenCleanUp 清理阶段目标被改 ⇒ 源保留、stillPending 不含该条', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'A');
      await writeFile(p.join(from.path, 'item0', '2.jpg'), 'BB');
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'item0') {
          // 发布后少一个文件：文件数不匹配，但目标仍存在（不是空壳）。
          await File(p.join(destinationPath, '2.jpg')).delete();
        }
      };

      final to = p.join(workspace.path, 'to');
      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 1);
      expect(result.failedNames, contains('item0'));
      expect(result.cleanupPendingNames, isNot(contains('item0')),
          reason: '本次新复制失败不得写 stillPending，否则下一轮永久卡住');
      // 082 复查：默认 copy 模式不调 rename，预检没有消费方，不该白付递归扫描。
      expect(result.spaceReason, 'not_applicable');
      expect(debugLastSpaceCheck, isNull,
          reason: 'copy 模式不应执行 checkDownloadMigrationSpace');
      expect(File(p.join(from.path, 'item0', '1.jpg')).existsSync(), isTrue);
      expect(File(p.join(from.path, 'item0', '2.jpg')).existsSync(), isTrue);
      expect(Directory(p.join(to, 'item0')).existsSync(), isFalse,
          reason: '本次新复制的坏目标应被丢弃，避免下轮隔离出多份残次副本');
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
      expect(downloadRenameDiagnostics.emptyTargets, 0);
    });

    test('目录复制后 verify 必须重走源树（不接受复制期账本当源侧）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'comic', 'a.jpg'), 'AAAA');
      await writeFile(p.join(from.path, 'comic', 'nested', 'b.jpg'), 'BB');
      final to = p.join(workspace.path, 'to');
      final summarized = <String>[];
      debugMigrationDirectorySummaryProbe = summarized.add;

      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.failures, isEmpty);
      // 129 复查：源侧不再信任 `copySummary` —— 复制完成后源可能被外部改动，
      // 只有此刻重走源树才能发现。目标侧同样独立遍历。
      expect(summarized, hasLength(2));
      expect(
          summarized.where((path) =>
              p.normalize(path) == p.normalize(p.join(from.path, 'comic'))),
          hasLength(1),
          reason: 'verify 必须独立统计源树，不能用复制期账本');
      expect(
          summarized.where((path) => p.normalize(path) == p.normalize(
              p.join(to, 'comic'))),
          hasLength(1),
          reason: '目标侧照旧独立遍历');
      expect(File(p.join(from.path, 'comic', 'a.jpg')).existsSync(), isFalse,
          reason: '校验通过后才允许删源');
      expect(File(p.join(to, 'comic', 'nested', 'b.jpg')).existsSync(), isTrue);
    });

    test('cleanupEntries 回退路径仍完整 summarize 源与目标', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      final to = p.join(workspace.path, 'to');
      await writeFile(p.join(from.path, 'comic', '1.jpg'), 'AAAA');
      await writeFile(p.join(to, 'comic', '1.jpg'), 'AAAA');
      final sourceEntry = p.join(from.path, 'comic');
      final targetEntry = p.join(to, 'comic');
      final summarized = <String>[];
      debugMigrationDirectorySummaryProbe = summarized.add;

      final result = await migrateDownloadEntries(
        from: from.path,
        to: to,
        cleanupEntries: const <String>{'comic'},
      );

      expect(result.movedEntries, 0);
      expect(result.skippedEntries, 1);
      expect(result.failures, isEmpty);
      expect(
          summarized
              .where((path) => p.normalize(path) == p.normalize(sourceEntry))
              .length,
          2,
          reason: '_entityMatches 一次 + _verifyCopied 一次，均不得跳过源树');
      expect(
          summarized
              .where((path) => p.normalize(path) == p.normalize(targetEntry))
              .length,
          2);
      expect(File(p.join(sourceEntry, '1.jpg')).existsSync(), isFalse);
    });

    test('目标文件被改短 ⇒ verify 仍失败、源保留、原因带两侧统计', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'AAAA');
      await writeFile(p.join(from.path, 'item0', '2.jpg'), 'BB');
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'item0') {
          // 文件数不变、总字节变少：只有独立复核目标树才能发现。
          await File(p.join(destinationPath, '1.jpg')).writeAsString('A');
        }
      };
      final to = p.join(workspace.path, 'to');

      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.failedNames, contains('item0'));
      expect(result.failures.join('\n'), contains('源 2 文件/6 字节'));
      expect(result.failures.join('\n'), contains('目标 2 文件/3 字节'));
      expect(File(p.join(from.path, 'item0', '1.jpg')).existsSync(), isTrue);
      expect(File(p.join(from.path, 'item0', '2.jpg')).existsSync(), isTrue);
      expect(Directory(p.join(to, 'item0')).existsSync(), isFalse);
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
    });

    test('目标多出文件 ⇒ verify 仍失败、源保留', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'AAAA');
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'item0') {
          await File(p.join(destinationPath, 'extra.bin')).writeAsString('ZZ');
        }
      };
      final to = p.join(workspace.path, 'to');

      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.failedNames, contains('item0'));
      expect(result.failures.join('\n'), contains('目标 2 文件/6 字节'));
      expect(File(p.join(from.path, 'item0', '1.jpg')).existsSync(), isTrue);
      expect(Directory(p.join(to, 'item0')).existsSync(), isFalse);
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
    });
  });

  group('P2 · _copyEntity 统计', () {
    test('空目录 ⇒ 0 文件 / 0 字节', () async {
      final source = Directory(p.join(workspace.path, 'empty_src', 'comic'));
      await source.create(recursive: true);
      final destination = p.join(workspace.path, 'empty_dst', 'comic');
      await Directory(p.dirname(destination)).create(recursive: true);

      final summary = await debugCopyEntitySummary(source, destination);

      expect(summary.files, 0);
      expect(summary.bytes, 0);
      expect(Directory(destination).existsSync(), isTrue);
    });

    test('单文件 ⇒ 1 文件 / 原始字节数', () async {
      final source = File(p.join(workspace.path, 'single_src', 'one.bin'));
      await writeFile(source.path, '1234567');
      final destination = p.join(workspace.path, 'single_dst', 'one.bin');
      await Directory(p.dirname(destination)).create(recursive: true);

      final summary =
          await debugCopyEntitySummary(source, destination, chunked: true);

      expect(summary.files, 1);
      expect(summary.bytes, 7);
      expect(await File(destination).length(), 7);
    });

    test('大文件 ⇒ 1 文件 / 完整字节数（分块路径）', () async {
      const size = 4 * 1024 * 1024 + 7;
      final source = File(p.join(workspace.path, 'large_src', 'big.bin'));
      await source.create(recursive: true);
      await source.writeAsBytes(List<int>.generate(size, (i) => i & 0xff));
      final destination = p.join(workspace.path, 'large_dst', 'big.bin');
      await Directory(p.dirname(destination)).create(recursive: true);

      final summary =
          await debugCopyEntitySummary(source, destination, chunked: true);

      expect(summary.files, 1);
      expect(summary.bytes, size);
      expect(await File(destination).length(), size);
    });
  });

  group('129 · 逐文件判等（must-fix：源侧不信复制期账本）', () {
    test('复制后源文件变大 ⇒ verify 失败、源保留', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'AAAA');
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'item0') {
          // 复制已发布、清理还没开始：此刻源被外部追加内容。目标仍是 4 字节。
          await File(p.join(from.path, 'item0', '1.jpg'))
              .writeAsString('AAAAAAAA');
        }
      };

      final result = await migrateDownloadEntries(
          from: from.path, to: p.join(workspace.path, 'to'));

      expect(result.failedNames, contains('item0'));
      expect(result.failures.join('\n'), contains('源 1 文件/8 字节'));
      expect(result.failures.join('\n'), contains('目标 1 文件/4 字节'));
      expect(await File(p.join(from.path, 'item0', '1.jpg')).length(), 8,
          reason: '复制后源变大了，新增的 4 字节绝不能随删源消失');
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
    });

    test('复制后源新增文件 ⇒ verify 失败、源保留', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'AAAA');
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'item0') {
          await writeFile(p.join(from.path, 'item0', '2.jpg'), 'BB');
        }
      };

      final result = await migrateDownloadEntries(
          from: from.path, to: p.join(workspace.path, 'to'));

      expect(result.failedNames, contains('item0'));
      expect(result.failures.join('\n'), contains('源 2 文件/6 字节'));
      expect(result.failures.join('\n'), contains('目标 1 文件/4 字节'));
      expect(File(p.join(from.path, 'item0', '2.jpg')).existsSync(), isTrue,
          reason: '复制后新增的源文件必须保留');
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
    });

    test('目标两个文件一长一短但总量相等 ⇒ verify 失败（逐文件比）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'AAAA');
      await writeFile(p.join(from.path, 'item0', '2.jpg'), 'BB');
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'item0') {
          // 文件数 2、总字节 6 都与源相同，只有逐文件比才能发现。
          await File(p.join(destinationPath, '1.jpg')).writeAsString('A');
          await File(p.join(destinationPath, '2.jpg')).writeAsString('BBBBB');
        }
      };

      final result = await migrateDownloadEntries(
          from: from.path, to: p.join(workspace.path, 'to'));

      expect(result.failedNames, contains('item0'));
      // 日志口径仍是「两侧总量都相等」——正是旧判据会放行的形态。
      expect(result.failures.join('\n'), contains('源 2 文件/6 字节'));
      expect(result.failures.join('\n'), contains('目标 2 文件/6 字节'));
      expect(File(p.join(from.path, 'item0', '1.jpg')).existsSync(), isTrue);
      expect(File(p.join(from.path, 'item0', '2.jpg')).existsSync(), isTrue);
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
    });

    test('stat 抛错 ⇒ verify fail closed（ok=false），不删源', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'AAAA');
      debugMigrationFileSizeProbe = (path) {
        if (p.normalize(path).endsWith(p.join('item0', '1.jpg'))) {
          throw const FileSystemException('模拟 stat 失败');
        }
        return File(path).statSync().size;
      };

      final result = await migrateDownloadEntries(
          from: from.path, to: p.join(workspace.path, 'to'));

      expect(result.failedNames, contains('item0'));
      expect(result.failures.join('\n'), contains('源或目标读取失败'));
      expect(File(p.join(from.path, 'item0', '1.jpg')).existsSync(), isTrue,
          reason: '读不到必须当作不一致，绝不能删源');
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
    });

    test('正常一致 ⇒ verify 通过、cleanup 删源', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      await writeFile(p.join(from.path, 'item0', '1.jpg'), 'AAAA');
      await writeFile(p.join(from.path, 'item0', 'nested', '2.jpg'), 'BB');
      final to = p.join(workspace.path, 'to');

      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 1);
      expect(result.failures, isEmpty);
      expect(result.cleanupPendingNames, isEmpty);
      expect(Directory(p.join(from.path, 'item0')).existsSync(), isFalse,
          reason: '一致时 cleanup 必须真的删源，不能修成永远失败');
      expect(await File(p.join(to, 'item0', '1.jpg')).readAsString(), 'AAAA');
      expect(await File(p.join(to, 'item0', 'nested', '2.jpg')).readAsString(),
          'BB');
      expect(downloadRenameDiagnostics.copyVerifyFailures, 0);
    });

    test('_entityMatches 也逐文件比：总量相等但一长一短 ⇒ 不匹配', () async {
      final source = Directory(p.join(workspace.path, 'match_src'))
        ..createSync(recursive: true);
      await writeFile(p.join(source.path, '1.jpg'), 'AAAA');
      await writeFile(p.join(source.path, '2.jpg'), 'BB');
      final target = Directory(p.join(workspace.path, 'match_dst'))
        ..createSync(recursive: true);
      await writeFile(p.join(target.path, '1.jpg'), 'A');
      await writeFile(p.join(target.path, '2.jpg'), 'BBBBB');

      expect(await debugDownloadEntityMatches(source.path, target.path), isFalse,
          reason: '文件数 2、总字节 6 都相等，只有逐文件比才能挡住残次副本');

      // 反证：逐文件完全一致时仍判匹配（不能修成永远 false）。
      await File(p.join(target.path, '1.jpg')).writeAsString('AAAA');
      await File(p.join(target.path, '2.jpg')).writeAsString('BB');
      expect(
          await debugDownloadEntityMatches(source.path, target.path), isTrue);
    });
  });

  group('082 P3：空壳中止整轮', () {
    test('空壳 ⇒ aborted、后续条目源仍在（并发 1）', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      for (final name in <String>['a_bad', 'b_ok', 'c_ok']) {
        await writeFile(p.join(from.path, name, '1.jpg'), 'IMG');
      }
      debugMigrationConcurrencyOverride = 1;
      debugMigrationSpaceProbe = (_) async => 1 << 40;
      debugMigrationRenameFails = (_) => const OSError('Cross-device link', 18);
      debugMigrationAfterCopyPublish = (destinationPath) async {
        if (p.basename(destinationPath) == 'a_bad') {
          await Directory(destinationPath).delete(recursive: true);
        }
      };

      final to = p.join(workspace.path, 'to');
      final result = await migrateDownloadEntries(
        from: from.path,
        to: to,
        deleteSourceAsWeGo: true,
        retryEntries: <String>{'a_bad'},
      );

      expect(result.emptyShellDetected, isTrue);
      expect(result.movedEntries, 0);
      expect(result.failedNames, <String>['a_bad']);
      expect(File(p.join(from.path, 'a_bad', '1.jpg')).existsSync(), isTrue);
      expect(File(p.join(from.path, 'b_ok', '1.jpg')).existsSync(), isTrue,
          reason: '中止后后续条目一个都不该被搬');
      expect(File(p.join(from.path, 'c_ok', '1.jpg')).existsSync(), isTrue);
      expect(Directory(p.join(to, 'b_ok')).existsSync(), isFalse);
      expect(Directory(p.join(to, 'c_ok')).existsSync(), isFalse);
      expect(downloadRenameDiagnostics.emptyTargets, 1);
      expect(downloadRenameDiagnostics.copyVerifyFailures, 1);
      expect(logsText(), contains('检测到空壳，已中止后续搬移：a_bad'));
    });

    test('并发 2 时另一个 worker 也会在循环顶部退出', () async {
      final from = Directory(p.join(workspace.path, 'from'))
        ..createSync(recursive: true);
      for (final name in <String>['a_bad', 'b_ok', 'c_ok', 'd_ok']) {
        await writeFile(p.join(from.path, name, '1.jpg'), 'IMG');
      }
      debugMigrationConcurrencyOverride = 2;
      debugMigrationSpaceProbe = (_) async => 1 << 40;
      debugMigrationRenameFails = (_) => const OSError('Cross-device link', 18);
      debugMigrationAfterCopyPublish = (destinationPath) async {
        final name = p.basename(destinationPath);
        if (name == 'a_bad') {
          // 先让 a_bad 的空壳尽快暴露（worker1），
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await Directory(destinationPath).delete(recursive: true);
        } else if (name == 'b_ok') {
          // 同时把 worker2 卡在 b_ok 上，确保它来不及吃 c_ok / d_ok。
          await Future<void>.delayed(const Duration(milliseconds: 1500));
        }
      };

      final result = await migrateDownloadEntries(
        from: from.path,
        to: p.join(workspace.path, 'to'),
        deleteSourceAsWeGo: true,
        retryEntries: <String>{'a_bad'},
      );

      expect(result.emptyShellDetected, isTrue);
      // 第二个 worker 可能在飞（当前批，b_ok 允许被搬完），但**不能**把
      // c_ok / d_ok 也吃掉 —— 那说明它没有在 while 顶部看 aborted。
      expect(File(p.join(from.path, 'c_ok', '1.jpg')).existsSync(), isTrue);
      expect(File(p.join(from.path, 'd_ok', '1.jpg')).existsSync(), isTrue);
    });
  });
}
