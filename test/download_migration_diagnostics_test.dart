/// 080 P1：下载目录迁移的 rename 诊断（mode / errno 计数 / seam）。
///
/// 关键前提（080 §0.2）：默认模式走 `_copyThenCleanUp`，**一次 rename 都不调**，
/// 所以"同盘仍复制"是设计；只有低存储模式（`deleteSourceAsWeGo: true`）才会走
/// `_moveEntity` 的 rename，才有 EXDEV/EPERM/EACCES 可诊断。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk80_diag_');
    debugResetRenameDiagnostics();
    debugMigrationRenameFails = null;
    LogManager.clear();
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() async {
    debugMigrationRenameFails = null;
    debugResetRenameDiagnostics();
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄，留在临时目录即可。
    }
  });

  /// 造 `count` 个目录条目，每个条目里一张图。
  Future<Directory> seed(String name, {int count = 1}) async {
    final dir = Directory(p.join(workspace.path, name));
    for (var i = 0; i < count; i++) {
      final file = File(p.join(dir.path, 'item$i', '1.jpg'));
      await file.create(recursive: true);
      await file.writeAsString('IMG');
    }
    return dir;
  }

  String logsText() =>
      LogManager.logs.map((log) => '${log.title} ${log.content}').join('\n');

  test('默认模式：mode=copy、零 rename、汇总里没有“rename 失败”', () async {
    final from = await seed('from');
    final to = p.join(workspace.path, 'to');

    final result = await migrateDownloadEntries(from: from.path, to: to);

    expect(result.movedEntries, 1);
    expect(result.failures, isEmpty);
    expect(downloadRenameDiagnostics.mode, 'copy');
    expect(downloadRenameDiagnostics.renameSucceeded, 0);
    expect(downloadRenameDiagnostics.renameFailed, 0);
    expect(debugLastRenameFailure, isNull);
    expect(downloadRenameDiagnostics.summary, contains('mode=copy'));
    expect(downloadRenameDiagnostics.summary.contains('rename 失败'), isFalse);
    // 回退/清理语义不变：源条目被清掉、目标完整。
    expect(from.listSync(), isEmpty);
    expect(File(p.join(to, 'item0', '1.jpg')).existsSync(), isTrue);
  });

  test('move 模式：EXDEV(18) 注入 → 计数、seam、回退语义不变', () async {
    final from = await seed('from');
    final to = p.join(workspace.path, 'to');
    debugMigrationRenameFails =
        (String name) => const OSError('Cross-device link', 18);

    final result = await migrateDownloadEntries(
      from: from.path,
      to: to,
      deleteSourceAsWeGo: true,
    );

    expect(result.movedEntries, 1, reason: 'rename 失败必须回退成复制，不能丢条目');
    expect(result.failures, isEmpty);
    expect(downloadRenameDiagnostics.mode, 'move');
    expect(downloadRenameDiagnostics.exdev, 1);
    expect(downloadRenameDiagnostics.renameSucceeded, 0);
    expect(downloadRenameDiagnostics.renameFailed, 1);

    final failure = debugLastRenameFailure;
    expect(failure, isNotNull);
    expect(failure!.errorCode, 18);
    expect(failure.label, 'EXDEV');
    expect(failure.message, 'Cross-device link');
    expect(failure.from, endsWith(p.join('from', 'item0')));
    expect(failure.to, endsWith(p.join('to', 'item0')));
    expect(failure.entityType, 'directory');

    // 回退语义不变：复制 + 删源。
    expect(File(p.join(to, 'item0', '1.jpg')).existsSync(), isTrue);
    expect(from.listSync(), isEmpty);

    // 080 R6：日志只出 basename，不出完整用户路径。
    final summary = downloadRenameDiagnostics.summary;
    expect(summary, contains('from=item0'));
    expect(summary.contains(workspace.path), isFalse);
  });

  test('move 模式：EPERM(1)/EACCES(13)/其他(5) 分别计数', () async {
    final from = await seed('from', count: 3);
    final to = p.join(workspace.path, 'to');
    debugMigrationRenameFails = (String name) => switch (name) {
          'item0' => const OSError('Operation not permitted', 1),
          'item1' => const OSError('Permission denied', 13),
          _ => const OSError('unknown rename failure', 5),
        };

    final result = await migrateDownloadEntries(
      from: from.path,
      to: to,
      deleteSourceAsWeGo: true,
    );

    expect(result.movedEntries, 3);
    expect(downloadRenameDiagnostics.eperm, 1);
    expect(downloadRenameDiagnostics.eacces, 1);
    expect(downloadRenameDiagnostics.other, 1);
    expect(downloadRenameDiagnostics.exdev, 0);
    expect(downloadRenameDiagnostics.renameFailed, 3);
  });

  test('move 模式：同盘 rename 成功 → renameSucceeded 计数、无失败记录', () async {
    final from = await seed('from');
    final to = p.join(workspace.path, 'to');

    final result = await migrateDownloadEntries(
      from: from.path,
      to: to,
      deleteSourceAsWeGo: true,
    );

    expect(result.movedEntries, 1);
    expect(downloadRenameDiagnostics.renameSucceeded, 1);
    expect(downloadRenameDiagnostics.renameFailed, 0);
    expect(debugLastRenameFailure, isNull);
    expect(downloadRenameDiagnostics.summary, contains('rename 成功 1'));
  });

  test('controller 默认模式日志：mode=copy，且不写“rename 失败”', () async {
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async =>
        const DownloadMigrationResult(
          movedEntries: 0,
          skippedEntries: 0,
          failures: <String>[],
          stopped: false,
        );
    addTearDown(() => debugDownloadMigrationRunner = null);

    final controller = DownloadMigrationController.instance;
    await controller.setLowStorageMode(false);
    await controller.start(from: '/old', to: '/new');

    final text = logsText();
    expect(text, contains('mode=copy'));
    expect(text.contains('rename 失败'), isFalse);
  });

  test('失败日志最多列 5 项，且每项保留「名字: 原因」', () async {
    final failures = <String>[
      for (var i = 0; i < 7; i++) '条目$i: 原因$i',
    ];
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async =>
        DownloadMigrationResult(
          movedEntries: 0,
          skippedEntries: 0,
          failures: failures,
          stopped: false,
          failedNames: <String>[for (var i = 0; i < 7; i++) '条目$i'],
          databaseStatus: DownloadDatabaseStatus.ok,
        );
    addTearDown(() => debugDownloadMigrationRunner = null);

    await DownloadMigrationController.instance.start(from: '/old', to: '/new');

    final completion = LogManager.logs
        .map((log) => log.content)
        .singleWhere((line) => line.startsWith('下载目录迁移结束'));
    expect(completion, contains('失败 7 项：'));
    for (var i = 0; i < 5; i++) {
      expect(completion, contains('条目$i: 原因$i'),
          reason: '前 5 项必须同时带文件名与原因');
    }
    for (var i = 5; i < 7; i++) {
      expect(completion, isNot(contains('条目$i: 原因$i')),
          reason: '第 6 项起不应再展开');
    }
    expect(completion, contains('…'), reason: '截断要有明确提示');
  });

  test('controller 低存储模式日志：mode=move + rename 汇总', () async {
    debugDownloadMigrationRunner = ({
      required String from,
      required String to,
      required bool deleteSourceAsWeGo,
      void Function(DownloadMigrationProgress)? onProgress,
      bool Function()? shouldStop,
      Set<String>? retryEntries,
      Set<String>? cleanupEntries,
    }) async {
      // 模拟 `migrateDownloadEntries` 内部写入的诊断（注入 runner 时不走真实搬移）。
      downloadRenameDiagnostics
        ..mode = 'move'
        ..recordSuccess();
      return const DownloadMigrationResult(
        movedEntries: 1,
        skippedEntries: 0,
        failures: <String>[],
        stopped: false,
      );
    };
    addTearDown(() => debugDownloadMigrationRunner = null);

    final controller = DownloadMigrationController.instance;
    await controller.setLowStorageMode(true);
    addTearDown(() => controller.setLowStorageMode(false));
    await controller.start(from: '/old', to: '/new');

    final text = logsText();
    expect(text, contains('mode=move'));
    expect(text, contains('rename 成功 1'));
  });

  group('080 P2-5：.nomedia 不算待迁移内容', () {
    test('只有 .nomedia → empty，且 hasMigratableDownloadContent 为 false', () async {
      final root = Directory(p.join(workspace.path, 'root'))
        ..createSync(recursive: true);
      File(p.join(root.path, kNoMediaFileName)).writeAsStringSync('');

      expect(await downloadEntriesState(root.path), DownloadEntriesState.empty);
      expect(await hasMigratableDownloadContent(root.path), isFalse);
    });

    test('download.db 仍算内容；真实条目 → pending', () async {
      final root = Directory(p.join(workspace.path, 'root'))
        ..createSync(recursive: true);
      File(p.join(root.path, kNoMediaFileName)).writeAsStringSync('');
      File(p.join(root.path, kDownloadDatabaseFileName)).writeAsStringSync('');

      expect(await downloadEntriesState(root.path), DownloadEntriesState.empty);
      expect(await hasMigratableDownloadContent(root.path), isTrue);

      Directory(p.join(root.path, 'work')).createSync();
      expect(await downloadEntriesState(root.path), DownloadEntriesState.pending);
    });
  });

  group('080 复查 must-fix 4：.nomedia 不是迁移条目', () {
    test('只有 .nomedia → movedEntries 0、源保留标记', () async {
      final from = Directory(p.join(workspace.path, 'only_marker'))
        ..createSync(recursive: true);
      File(p.join(from.path, kNoMediaFileName)).writeAsStringSync('');
      final to = p.join(workspace.path, 'only_marker_to');

      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 0);
      expect(result.failures, isEmpty);
      expect(File(p.join(from.path, kNoMediaFileName)).existsSync(), isTrue,
          reason: '标记不参与搬移，必须留在源根');
    });

    test('.nomedia + 一个作品 → 只搬作品，事件里不出现 .nomedia', () async {
      final from = await seed('mixed');
      File(p.join(from.path, kNoMediaFileName)).writeAsStringSync('');
      final to = p.join(workspace.path, 'mixed_to');
      final events = <DownloadMigrationProgress>[];

      final result = await migrateDownloadEntries(
        from: from.path,
        to: to,
        onProgress: events.add,
      );

      expect(result.movedEntries, 1);
      expect(events, isNotEmpty);
      expect(events.every((event) => event.currentEntry != kNoMediaFileName),
          isTrue, reason: '进度里不能出现一个名叫 .nomedia 的"作品"');
      expect(
          events
              .where((event) => event.phase != DownloadMigrationPhase.scanning)
              .map((event) => event.total)
              .toSet(),
          <int>{1},
          reason: '条目总数不能把 .nomedia 算进去');
      expect(File(p.join(from.path, kNoMediaFileName)).existsSync(), isTrue);
    });
  });

  test('080 复查 should 1：copyDirectoryContents 也不把 .nomedia 当条目', () async {
    final from = await seed('copy_src');
    File(p.join(from.path, kNoMediaFileName)).writeAsStringSync('');
    final to = p.join(workspace.path, 'copy_dst');

    final result = await copyDirectoryContents(from: from.path, to: to);

    expect(result.movedEntries, 1);
    expect(File(p.join(to, 'item0', '1.jpg')).existsSync(), isTrue);
    expect(File(p.join(to, kNoMediaFileName)).existsSync(), isFalse,
        reason: '标记不参与复制；目标根的标记由可见性控制器单独写');
    expect(File(p.join(from.path, kNoMediaFileName)).existsSync(), isTrue,
        reason: '只复制的语义：源一个都不删');
  });

  test('controller 真实迁移日志：mode=copy + 结束汇总（不是 fake runner）', () async {
    final from = await seed('real');
    final to = p.join(workspace.path, 'real_to');

    await DownloadMigrationController.instance.start(from: from.path, to: to);

    final text = logsText();
    expect(text, contains('开始下载目录迁移：mode=copy'));
    expect(text, contains('下载目录迁移结束：mode=copy'));
    expect(text.contains('rename 失败'), isFalse);
  });

  // 082 P2 追加（既有 12 条不动）：copy 回退维度必须在 **copy 与 move 两个
  // 分支**都出现，否则默认模式（用户最常跑的路径）永远看不到这些计数。
  test('082 P2：move 模式 summary 末尾带 copy=/blocked=/verifyFail=/empty=',
      () async {
    final from = await seed('p2_move');
    final to = p.join(workspace.path, 'p2_move_to');
    debugMigrationRenameFails = (_) => const OSError('Cross-device link', 18);

    final result = await migrateDownloadEntries(
      from: from.path,
      to: to,
      deleteSourceAsWeGo: true,
    );

    expect(result.movedEntries, 1);
    final summary = downloadRenameDiagnostics.summary;
    expect(summary, contains('mode=move'));
    expect(summary, contains('copy=1'), reason: '真的进了一次 copy 回退');
    expect(summary, contains('blocked=0'));
    expect(summary, contains('verifyFail=0'));
    expect(summary, contains('empty=0'));
    // 080 的既有字段与顺序不受影响。
    expect(summary, contains('rename 成功 0'));
  });

  test('082 P2：默认 copy 模式 summary 也带这四个字段', () async {
    final from = await seed('p2_copy');
    final to = p.join(workspace.path, 'p2_copy_to');

    final result = await migrateDownloadEntries(from: from.path, to: to);

    expect(result.movedEntries, 1);
    final summary = downloadRenameDiagnostics.summary;
    expect(summary, contains('mode=copy'));
    expect(summary, contains('copy=0'));
    expect(summary, contains('blocked=0'));
    expect(summary, contains('verifyFail=0'));
    expect(summary, contains('empty=0'));
  });

  group('092 步骤 2：分段耗时探针', () {
    setUp(() {
      debugResetMigrationTimingProbe();
      debugMigrationAfterCopyPublish = null;
    });

    tearDown(() {
      debugMigrationAfterCopyPublish = null;
      debugResetMigrationTimingProbe();
    });

    test('真实迁移记录 copy 段耗时与 verify 的调用次数', () async {
      final from = await seed('timing_src', count: 2);
      final to = p.join(workspace.path, 'timing_dst');
      // 小文件复制在 NVMe 上可能是 0 ms，`copyMicros > 0` 会随机失败。
      // 用既有的复制后 seam 每条目插 5 ms 固定延迟 —— 不改判定、不改分支，
      // 只是让"这一段确实被计时"可断言。
      debugMigrationAfterCopyPublish = (_) =>
          Future<void>.delayed(const Duration(milliseconds: 5));

      final result = await migrateDownloadEntries(from: from.path, to: to);

      expect(result.movedEntries, 2);
      expect(result.failures, isEmpty);
      final probe = downloadMigrationTimingProbe;
      expect(probe.copyMicros, greaterThanOrEqualTo(10),
          reason: '两条目各 5 ms 延迟，copy 段必须覆盖到 worker 池的整段');
      // 默认 copy 模式每条目两次核对：开头的 `_entityMatches` + 删源前的
      // `_verifyCopied`。数字写死是为了抓住"某条调用被漏埋/重复埋"的漂移。
      expect(probe.verifyCalls, 4,
          reason: '2 条目 × (matches + verifyCopied) 各一次');
      expect(probe.verifyMicros, greaterThan(0));
      // 默认模式没有 rename、没有 seed → db 段为 0（引擎内的闸门也计在这里，
      // 这里只区分更小的粒度）。
      expect(probe.scanMicros, greaterThanOrEqualTo(0));
    });

    test('探针累加语义与日志格式（毫秒取整 + verify 带 n）', () {
      final probe = DownloadMigrationTimingProbe()
        ..recordScan(const Duration(milliseconds: 1234))
        ..recordCopy(const Duration(milliseconds: 45678))
        ..recordVerify(const Duration(microseconds: 1500))
        ..recordVerify(const Duration(microseconds: 845))
        ..recordCleanup(const Duration(milliseconds: 345))
        ..recordDb(const Duration(milliseconds: 89));

      expect(
        probe.suffix,
        '；耗时 scan=1234ms copy=45678ms verify=2ms(n=2) '
        'cleanup=345ms db=89ms',
      );

      probe.reset();
      expect(
        probe.suffix,
        '；耗时 scan=0ms copy=0ms verify=0ms(n=0) cleanup=0ms db=0ms',
        reason: '清零后五项仍全出现，只是数值归零',
      );
    });

    test('controller 结束日志末尾带分段汇总', () async {
      final from = await seed('timing_log');
      final to = p.join(workspace.path, 'timing_log_to');

      await DownloadMigrationController.instance.start(from: from.path, to: to);

      final text = logsText();
      // 既有断言（只认前缀）保持不变：分段位在 `mode=copy…` 之后、失败项之前。
      expect(text, contains('下载目录迁移结束：mode=copy'));
      expect(
        text,
        contains(RegExp(r'；耗时 scan=\d+ms copy=\d+ms verify=\d+ms\(n=\d+\) '
            r'cleanup=\d+ms db=\d+ms')),
      );
    });
  });

  // 081 P1 追加（085 D4）：整目录维度必须和 082 的 copy 维度拼在**同一行**，
  // 且 `wholeDir=…` 在 `copy=…` 之前。
  test('081 P1：summary 带 wholeDir= / wholeDirReason=，且在 copy= 之前', () async {
    final from = await seed('whole_suffix');
    final to = p.join(workspace.path, 'whole_suffix_to');

    final result = await migrateDownloadEntries(
      from: from.path,
      to: to,
      deleteSourceAsWeGo: true,
    );

    expect(result.movedEntries, 1);
    final summary = downloadRenameDiagnostics.summary;
    expect(summary, contains('wholeDir=no'));
    expect(summary, contains('wholeDirReason='));
    expect(downloadRenameDiagnostics.wholeDirectoryRenamed, isFalse);
    expect(downloadRenameDiagnostics.wholeDirectoryRenameAttempts, 0);
    final wholeIndex = summary.indexOf('wholeDir=');
    final copyIndex = summary.indexOf('copy=');
    expect(wholeIndex, greaterThanOrEqualTo(0));
    expect(copyIndex, greaterThan(wholeIndex));
  });
}
