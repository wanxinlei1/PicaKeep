/// G1 性能整改：「复制到本应用」接进文件级快路径的红→绿证据。
///
/// 这条入口（`startCopy` → `copyDirectoryContents`）在整改前是**逐条目串行
/// `for` 循环**（~109 个条目排队），从未调用 `runFastCopy`，实测吞吐
/// 28.9 / 30.2 文件/s；同机迁移段（4 worker 快路径）是 143.7 文件/s。
///
/// 本文件钉住六件事：
/// 1. **分派真的发生**：`startCopy` 路径下 `runFastCopy` 被调用 1 次（改前 0）；
/// 2. **并发度**：条目级串行路径最大在飞文件数恒为 1，快路径 > 1；
/// 3. **行为等价**：同一份源，旧路径 vs 快路径的目标文件集合 / 总字节 /
///    逐文件大小 / 逐字节内容全等，源一个都不少；
/// 4. **目标非空时仍然不碰快路径**（冲突语义只能由逐条目路径裁决）；
/// 5. **失败隔离 / 取消 / 源变大**：单文件失败只撤掉该顶层条目；取消不留
///    半搬状态且重跑可补齐；源在预扫后变大被 `detectSourceGrowth` 抓住；
/// 6. **进度口径**：`total` / `completed` 仍是文件数，最后一帧 100%。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_media_visibility.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late String sourcePath;
  late String targetPath;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    // 单例：`visible` 会跨用例泄漏（true 会让 applyRoot 删标记而不是写）。
    debugResetDownloadMediaVisibility();
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugFastCopyIgnoreKnownTree = false;
    debugFastCopyInvocationCount = 0;
    debugTrackFileCopyInFlight = false;
    debugResetFileCopyInFlight();
    debugMigrationSpaceProbe = null;
    downloadRenameDiagnostics.reset();
    LogManager.clear();
    workspace = await Directory.systemTemp.createTemp('picakeep_copy_fast_');
    sourcePath = p.join(workspace.path, 'from');
    targetPath = p.join(workspace.path, 'to');
    await Directory(sourcePath).create(recursive: true);
  });

  tearDown(() async {
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugFastCopyIgnoreKnownTree = false;
    debugFastCopyInvocationCount = 0;
    debugTrackFileCopyInFlight = false;
    debugResetFileCopyInFlight();
    debugMigrationSpaceProbe = null;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });

  Future<void> writeFile(String root, String relative, List<int> bytes) async {
    final file = File(p.join(root, relative));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  List<int> textBytes(String text) => utf8.encode(text);

  /// 目录下所有文件：相对路径（`/` 分隔）-> 字节内容。
  ///
  /// [includeMarker] 为 false 时排除 `.nomedia`（复制期间由控制器单独写，
  /// 不属于"复制了几个文件"的口径）。
  Future<Map<String, List<int>>> snapshot(
    String root, {
    bool includeMarker = false,
  }) async {
    final directory = Directory(root);
    if (!await directory.exists()) return <String, List<int>>{};
    final result = <String, List<int>>{};
    await for (final entity
        in directory.list(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative =
          p.relative(entity.path, from: root).replaceAll('\\', '/');
      if (!includeMarker && relative == kNoMediaFileName) continue;
      result[relative] = await entity.readAsBytes();
    }
    return result;
  }

  test('快路径被调用次数：startCopy 改前 0 次 → 改后 1 次', () async {
    await writeFile(sourcePath, 'comicA/001.jpg', textBytes('A'));
    await writeFile(sourcePath, 'comicB/001.jpg', textBytes('BB'));

    // 改前（等价重建）：同一条 `startCopy` 入口 + 关掉快路径分派。
    // 旧 `copyDirectoryContents` 本来就从不调用 `runFastCopy`，所以这条臂
    // 逐字复刻了 HEAD 的复制实现；差别只在"分派开关"。
    debugFastCopyEnabled = false;
    debugFastCopyInvocationCount = 0;
    final oldTo = p.join(workspace.path, 'to-old');
    final before = await DownloadMigrationController.instance.startCopy(
      from: sourcePath,
      to: oldTo,
    );
    final beforeCalls = debugFastCopyInvocationCount;
    expect(before, isNotNull);
    expect(before!.failures, isEmpty);
    expect(
      LogManager.logs.where((log) => log.content.contains('快速复制完成（复制到本应用）')),
      isEmpty,
      reason: '改前两条日志里都不该有「快速复制完成」行',
    );

    // 改后：分派打开，同一条入口必须真的走进 `runFastCopy`。
    debugFastCopyEnabled = true;
    debugFastCopyInvocationCount = 0;
    final newTo = p.join(workspace.path, 'to-new');
    final markerSeen = <String>[];
    void sampleMarker() {
      final controller = DownloadMigrationController.instance;
      final progress = controller.progress;
      if (!controller.isRunning || progress == null) return;
      if (progress.phase != DownloadMigrationPhase.copying) return;
      if (progress.completed <= 0) return;
      markerSeen.add('completed=${progress.completed}/${progress.total} '
          'marker=${File(p.join(newTo, kNoMediaFileName)).existsSync()}');
    }

    DownloadMigrationController.instance.addListener(sampleMarker);
    addTearDown(() =>
        DownloadMigrationController.instance.removeListener(sampleMarker));

    final after = await DownloadMigrationController.instance.startCopy(
      from: sourcePath,
      to: newTo,
    );
    final afterCalls = debugFastCopyInvocationCount;
    expect(after, isNotNull);
    expect(after!.failures, isEmpty);

    final fastLogs = LogManager.logs
        .where((log) => log.content.contains('快速复制完成（复制到本应用）'))
        .map((log) => log.content)
        .toList();
    // ignore: avoid_print
    print('[FAST-CALL] startCopy 改前=$beforeCalls 改后=$afterCalls '
        'log=${fastLogs.isEmpty ? '<无>' : fastLogs.single}');
    expect(beforeCalls, 0, reason: '改前根本不会调用 runFastCopy');
    expect(afterCalls, 1, reason: '同一条 startCopy 入口必须恰好走进快路径一次');
    expect(fastLogs, hasLength(1), reason: '改后必须留下一条「快速复制完成」日志');

    // 内容等价（`.nomedia` 由控制器单独写，不比）。
    expect(await snapshot(newTo), await snapshot(oldTo));

    // T12：快路径下 `.nomedia` 仍然先于任何内容文件就位。
    expect(markerSeen, isNotEmpty, reason: '必须在复制中间态取到样');
    for (final sample in markerSeen) {
      expect(sample, contains('marker=true'), reason: '复制中间态目标根裸奔：$sample');
    }
    expect(File(p.join(newTo, kNoMediaFileName)).existsSync(), isTrue);
  });

  test('并发度：条目级串行恒为 1，快路径 > 1', () async {
    // 2 MiB 起步，保证 4 个 worker 的复制窗口真的重叠（而不是毫秒级跑完）。
    for (var i = 0; i < 6; i++) {
      await writeFile(
        sourcePath,
        'comic-$i/big.bin',
        List<int>.filled(2 * 1024 * 1024 + i, i),
      );
    }
    debugTrackFileCopyInFlight = true;

    debugFastCopyEnabled = false;
    debugResetFileCopyInFlight();
    final serial = await copyDirectoryContents(
      from: sourcePath,
      to: p.join(workspace.path, 'to-serial'),
    );
    final serialMax = debugFileCopyMaxInFlight;
    expect(serial.failures, isEmpty);

    debugFastCopyEnabled = true;
    debugResetFileCopyInFlight();
    final fast = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
    );
    final fastMax = debugFileCopyMaxInFlight;
    expect(fast.failures, isEmpty);

    // ignore: avoid_print
    print('[CONCURRENCY] 串行 maxInFlightFiles=$serialMax '
        '快路径 maxInFlightFiles=$fastMax');
    expect(serialMax, 1, reason: '旧路径一次只 await 一个文件');
    expect(fastMax, greaterThan(1), reason: '快路径应有多于 1 个文件同时在飞');
  });

  test('行为等价：旧串行 vs 新快路径，目标文件集合/总字节/逐文件大小/逐字节全等', () async {
    await writeFile(sourcePath, 'comicA/001.jpg', textBytes('A' * 1000));
    await writeFile(sourcePath, 'comicA/002.jpg', const <int>[]); // 0 字节
    await writeFile(sourcePath, 'comicB/nested/deep.bin',
        List<int>.generate(4096, (i) => i % 251));
    await writeFile(sourcePath, '单行本/封面.png', textBytes('COVER'));
    await writeFile(sourcePath, 'cover.jpg', textBytes('ROOT-FILE'));
    await writeFile(sourcePath, 'download.db', textBytes('DB-V1'));
    await Directory(p.join(sourcePath, 'empty-dir')).create(recursive: true);

    final sourceSnapshot = await snapshot(sourcePath);

    debugFastCopyEnabled = false;
    debugFastCopyInvocationCount = 0;
    final oldTo = p.join(workspace.path, 'to-old');
    final oldResult = await copyDirectoryContents(
      from: sourcePath,
      to: oldTo,
    );
    final oldCalls = debugFastCopyInvocationCount;

    debugFastCopyEnabled = true;
    debugFastCopyInvocationCount = 0;
    final fastResult = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
    );
    final fastCalls = debugFastCopyInvocationCount;

    expect(oldResult.failures, isEmpty);
    expect(fastResult.failures, isEmpty);
    expect(oldCalls, 0);
    expect(fastCalls, 1);

    final oldSnapshot = await snapshot(oldTo);
    final fastSnapshot = await snapshot(targetPath);
    final expectedKeys = sourceSnapshot.keys.toList()..sort();
    expect(fastSnapshot.keys.toList()..sort(), expectedKeys,
        reason: '目标文件集合必须与源完全一致');
    expect(fastSnapshot, oldSnapshot, reason: '逐字节内容 + 逐文件大小必须与旧路径全等');
    expect(fastResult.movedEntries, oldResult.movedEntries);
    expect(fastResult.skippedEntries, oldResult.skippedEntries);

    // 空目录也要保留（预扫清单复用不能把空目录整个丢掉）。
    expect(Directory(p.join(targetPath, 'empty-dir')).existsSync(), isTrue);
    // 源一个都不少、内容不变。
    expect(await snapshot(sourcePath), sourceSnapshot);
  });

  test('目标非空（冲突）：快路径 0 次，逐条目语义原样（记失败/不覆盖/不隔离）', () async {
    await writeFile(sourcePath, 'comic/001.jpg', textBytes('FROM-SOURCE'));
    await writeFile(targetPath, 'comic/001.jpg', textBytes('TARGET-OLD'));

    debugFastCopyInvocationCount = 0;
    final result = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
    );

    expect(debugFastCopyInvocationCount, 0, reason: '目标不新鲜时不允许走快路径');
    expect(result.failedNames, contains('comic'));
    expect(result.movedEntries, 0);
    expect(result.skippedEntries, 0);
    expect(await File(p.join(targetPath, 'comic', '001.jpg')).readAsString(),
        'TARGET-OLD');
    expect(
      Directory(targetPath)
          .listSync()
          .where((e) => p.basename(e.path).contains('.conflict_')),
      isEmpty,
      reason: '只复制场景不隔离（会产生用户不理解的副本）',
    );
    expect(await snapshot(sourcePath), {
      'comic/001.jpg': textBytes('FROM-SOURCE'),
    });
  });

  test('目标在源内部：快路径不自嵌套，目标分支不参与复制', () async {
    await writeFile(sourcePath, 'comic/001.jpg', textBytes('A'));
    final nestedTarget = p.join(sourcePath, 'picakeep', 'download');

    debugFastCopyInvocationCount = 0;
    final result = await copyDirectoryContents(
      from: sourcePath,
      to: nestedTarget,
    );

    expect(debugFastCopyInvocationCount, 1, reason: '这条用例必须跑在快路径上');
    expect(result.failures, isEmpty);
    // 目标里只有内容，没有把 `picakeep/download` 自己再复制一份。
    expect(await snapshot(nestedTarget), {
      'comic/001.jpg': textBytes('A'),
    });
    expect(Directory(p.join(nestedTarget, 'picakeep')).existsSync(), isFalse,
        reason: '自嵌套：目标分支被当成内容复制进去了');
  });

  test('单文件失败：只撤掉该条目，其它条目完整，源不动', () async {
    await writeFile(sourcePath, 'A/001.jpg', textBytes('A'));
    await writeFile(sourcePath, 'B/001.jpg', textBytes('B-good'));
    await writeFile(sourcePath, 'B/002.jpg', textBytes('B-bad'));

    debugFastCopyFileFails = (rel) => rel == p.join('B', '002.jpg');
    debugFastCopyInvocationCount = 0;
    final result = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
    );

    expect(debugFastCopyInvocationCount, 1, reason: '这条用例必须跑在快路径上');
    expect(result.failures, hasLength(1));
    expect(result.failedNames, contains('B'));
    expect(result.movedEntries, 1);
    // B 是"半份副本"：整条撤掉；A 完整保留。
    expect(await snapshot(targetPath), {
      'A/001.jpg': textBytes('A'),
    });
    expect(Directory(p.join(targetPath, 'B')).existsSync(), isFalse);
    // 源一个字节都不动。
    expect((await snapshot(sourcePath)).length, 3);
    expect(
        await File(p.join(sourcePath, 'B', '002.jpg')).readAsString(), 'B-bad');
  });

  test('取消：不留半搬状态，重跑能补齐且无冲突失败', () async {
    for (var i = 0; i < 4; i++) {
      await writeFile(sourcePath, 'comic-$i/001.jpg', textBytes('IMG$i'));
      await writeFile(sourcePath, 'comic-$i/002.jpg', textBytes('IMG$i-2'));
    }

    var stop = false;
    // This fixture exercises per-entry cancellation cleanup. The independent
    // isolate tests cover the production transport and its 50ms progress gate.
    debugFastCopyExecutionModeOverride = FastCopyExecutionMode.currentIsolate;
    addTearDown(() => debugFastCopyExecutionModeOverride = null);
    debugFastCopyInvocationCount = 0;
    final stopped = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
      onProgress: (_) {
        final first = File(p.join(targetPath, 'comic-0', '001.jpg'));
        final second = File(p.join(targetPath, 'comic-0', '002.jpg'));
        if (first.existsSync() &&
            second.existsSync() &&
            first.lengthSync() == textBytes('IMG0').length &&
            second.lengthSync() == textBytes('IMG0-2').length) {
          stop = true;
        }
      },
      shouldStop: () => stop,
    );

    expect(debugFastCopyInvocationCount, 1, reason: '这条用例必须跑在快路径上');
    expect(stopped.stopped, isTrue);
    expect((await snapshot(sourcePath)).length, 8, reason: '源必须完整');

    // 目标里只允许"完整的顶层条目"：每个已存在的条目都必须有 2 个文件。
    final partial = await snapshot(targetPath);
    expect(partial, isNotEmpty, reason: '已落地的文件属于"已复制的保留"');
    final perEntry = <String, int>{};
    for (final relative in partial.keys) {
      final top = relative.split('/').first;
      perEntry[top] = (perEntry[top] ?? 0) + 1;
    }
    for (final entry in perEntry.entries) {
      expect(entry.value, 2,
          reason: '顶层条目 ${entry.key} 是半份副本（${entry.value}/2）');
    }

    // 重跑：不会因为半份副本记冲突失败（目标非新鲜 ⇒ 走逐条目路径）。
    debugFastCopyInvocationCount = 0;
    final again = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
    );
    expect(again.failures, isEmpty, reason: '重跑必须能补齐，不能卡在冲突上');
    expect(again.stopped, isFalse);
    expect(debugFastCopyInvocationCount, 0, reason: '目标已有内容 ⇒ 重跑走逐条目路径');
    final finalSnapshot = await snapshot(targetPath);
    final sourceKeys = (await snapshot(sourcePath)).keys.toList()..sort();
    expect(finalSnapshot.keys.toList()..sort(), sourceKeys);
    expect(
      Directory(targetPath)
          .listSync()
          .where((e) => p.basename(e.path).contains('.conflict_')),
      isEmpty,
    );
  });

  test('源比 knownSize 大：安全阀抓住并判失败，源一个字节都不丢', () async {
    await writeFile(
        sourcePath, 'comic/big.bin', List<int>.filled(200 * 1024, 7));
    await writeFile(sourcePath, 'comic/other.bin', List<int>.filled(1000, 8));

    var mutated = false;
    // 预扫（knownSize=200 KiB）之后、复制之前把源撑到 300 KiB：空间探针
    // 正好落在这个窗口里，与 `migration_prescan_shared_pass_test.dart` 同款。
    debugMigrationSpaceProbe = (_) async {
      if (!mutated) {
        mutated = true;
        await File(p.join(sourcePath, 'comic', 'big.bin'))
            .writeAsBytes(List<int>.filled(300 * 1024, 9));
      }
      return 10 * 1024 * 1024 * 1024;
    };

    debugFastCopyInvocationCount = 0;
    final result = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
    );

    expect(debugFastCopyInvocationCount, 1, reason: '这条用例必须跑在快路径上');
    expect(result.failures, hasLength(1));
    expect(result.failures.single, contains('变大'));
    expect(result.failedNames, contains('comic'));
    expect(result.movedEntries, 0);
    expect(await File(p.join(sourcePath, 'comic', 'big.bin')).length(),
        300 * 1024);
    expect(Directory(p.join(targetPath, 'comic')).existsSync(), isFalse,
        reason: '失败条目是半份副本，必须整条撤掉');
  });

  test('进度：total/completed 仍是文件数，失败时最后一帧仍 100%', () async {
    await writeFile(sourcePath, 'A/001.jpg', textBytes('a'));
    await writeFile(sourcePath, 'B/001.jpg', textBytes('b'));
    await writeFile(sourcePath, 'B/002.jpg', textBytes('c'));
    // 控制文件在快路径之后复制：这一帧的 completed 必须接上快路径的账本，
    // 不能从 0/1 重新开始（否则 completed 会从 2 掉回 1）。
    await writeFile(sourcePath, 'download.db', textBytes('DB'));

    debugFastCopyFileFails = (rel) => rel == p.join('B', '002.jpg');
    debugFastCopyInvocationCount = 0;
    final frames = <DownloadMigrationProgress>[];
    final result = await copyDirectoryContents(
      from: sourcePath,
      to: targetPath,
      onProgress: frames.add,
    );

    expect(debugFastCopyInvocationCount, 1, reason: '这条用例必须跑在快路径上');
    expect(result.failures, hasLength(1));
    expect(frames, isNotEmpty);
    final last = frames.last;
    // ignore: avoid_print
    print('[PROGRESS] frames=${frames.length} '
        'last=${last.completed}/${last.total}');
    expect(last.total, 4, reason: 'total 是文件数（含 download.db），不是条目数');
    expect(last.completed, last.total, reason: '最后一帧必须 100%');
    for (var i = 1; i < frames.length; i++) {
      expect(frames[i].completed, greaterThanOrEqualTo(frames[i - 1].completed),
          reason: 'completed 必须单调不减');
    }
  });
}
