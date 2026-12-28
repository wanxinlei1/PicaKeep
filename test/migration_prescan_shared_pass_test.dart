/// 复制的两处重复 IO：**同一棵源树被 stat 两遍** + **EOF 探测读**。
///
/// 依据 `docs/分析-计数口径与额外读取.md`：
/// - 空间闸门自己量一遍源树（`_measureSourceBytesForCopy`），引擎入口再预扫一遍，
///   前一趟不在 `scan=` 里；现在改成一趟只读预扫喂两处（`scanDownloadMigrationSource`）。
/// - 快路径 `readToEof: true` 每文件都多读一次到 EOF；现在读到 `knownSize` 就停，
///   安全阀换成源句柄 fstat（`detectSourceGrowth`）。
///
/// 计数口径：
/// - stat：`IOOverrides` 拦 `FileStat.statSync`（`File.statSync()` 必经这里），
///   只数**源根之下**的路径；
/// - read：`IOOverrides` 拦不到 `RandomAccessFile.readInto`，改走
///   `debugFastCopyReadProbe`（真读外面套一层计数），数出来的就是生产那串 syscall；
/// - 两者都不是估算，是跑出来的。
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/copy_kernel.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart' show sqlite3;

/// 数 `File.statSync()`，并按"是否在源根之下"分组。
///
/// `File.statSync()` → `FileSystemEntity.statSync()` → `FileStat.statSync(path)`
/// → `IOOverrides.current.statSync(path)`，所以任何调用点都跑不掉。
final class _StatCounter extends IOOverrides {
  _StatCounter(this.sourceRoot);

  final String sourceRoot;
  int total = 0;
  final List<String> underSource = <String>[];

  @override
  FileStat statSync(String path) {
    total++;
    final root = p.normalize(p.absolute(sourceRoot));
    final candidate = p.normalize(p.absolute(path));
    if (candidate == root || p.isWithin(root, candidate)) {
      underSource.add(path);
    }
    return super.statSync(path);
  }

  /// Dart 3.11 / Windows：`IOOverrides` 生效时**异步**的 `FileSystemEntity.type`
  /// 恒返回 notFound（同步版正常）。迁移链的 `_nearestExistingPath` 用它探路径，
  /// 不补这一刀空间闸门会以 "unknown" 拒绝、全链路根本跑不到复制。
  /// 用 `typeSync` 还原真实语义；它不经过 `statSync`，不影响本文件的计数口径。
  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) async =>
      FileSystemEntity.typeSync(path, followLinks: followLinks);
}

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

  const kib = 1024;
  const mib = 1024 * 1024;
  final controller = DownloadMigrationController.instance;
  late Directory workspace;
  late String previousDownloadRoot;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    workspace = await Directory.systemTemp.createTemp('pk_shared_prescan_');
    previousDownloadRoot = appdata.settings[22];
    debugResetRenameDiagnostics();
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugFastCopyIgnoreKnownTree = false;
    debugFastCopyReadProbe = null;
    debugMigrationSpaceProbe = null;
    debugLastCopySpaceCheck = null;
    debugMigrationSpaceFactor = 1.05;
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    debugMigrationScanStatCalls = 0;
    LogManager.clear();
    // 单例 controller：跨用例把 pending 与"上一轮终态"都清掉。
    await controller.loadPending();
    await controller.setLowStorageMode(false);
    await controller.retainPendingRootSwitchDone();
  });

  tearDown(() async {
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugFastCopyIgnoreKnownTree = false;
    debugFastCopyReadProbe = null;
    debugMigrationSpaceProbe = null;
    debugLastCopySpaceCheck = null;
    debugMigrationSpaceFactor = 1.05;
    debugDownloadMigrationScanBudget = const Duration(seconds: 8);
    debugResetRenameDiagnostics();
    appdata.settings[22] = previousDownloadRoot;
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

  void createDownloadDb(String root, List<String> directories) {
    final db = sqlite3.open(p.join(root, kDownloadDatabaseFileName));
    try {
      db.execute('''
        create table if not exists download (
          id text primary key, title text, subtitle text, time int,
          directory text, size int, json text
        )
      ''');
      var index = 0;
      for (final directory in directories) {
        db.execute(
          'insert or replace into download '
          '(id, title, subtitle, time, directory, size, json) '
          'values (?,?,?,?,?,?,?)',
          <Object?>['id$index', 't$index', 's', 0, directory, 1, '{}'],
        );
        index++;
      }
    } finally {
      db.dispose();
    }
  }

  Future<void> writeFilled(String path, int bytes) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(bytes, 0x41), flush: true);
  }

  /// 目标/源的**文件**相对路径（正斜杠，已排序）。
  List<String> filesUnder(String root) {
    final directory = Directory(root);
    if (!directory.existsSync()) return const <String>[];
    return directory
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .map((file) => p.relative(file.path, from: root).replaceAll('\\', '/'))
        .toList()
      ..sort();
  }

  /// 全量快照：相对路径 + 类型（+ 文件大小），**目录也算**。
  List<String> snapshotOf(String path) {
    final directory = Directory(path);
    if (!directory.existsSync()) return const <String>[];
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

  /// 目标/源的**内容文件**（排除 `.nomedia` / `download.db*` 这些控制文件）。
  ///
  /// 目标根一定会多出 `.nomedia`（T12，复制前写）与 `download.db`（seed），
  /// 它们不是"复制出来的内容"，不能进等价性断言。
  List<String> contentFilesUnder(String root) => filesUnder(root)
      .where((rel) => !isFastCopyMetaName(p.basename(rel)))
      .toList();

  /// 逐文件大小（相对路径 -> 字节），用于"目标 == 源"的等价断言。
  Map<String, int> sizesUnder(String root, {bool contentOnly = false}) {
    final files = contentOnly ? contentFilesUnder(root) : filesUnder(root);
    return <String, int>{
      for (final rel in files) rel: File(p.join(root, rel)).lengthSync(),
    };
  }

  /// 6 个文件 + 1 个空目录 + 源库：覆盖 0 字节 / 嵌套 / 两个顶层条目。
  Future<Map<String, int>> buildStandardTree(String root) async {
    final sizes = <String, int>{
      p.join('comic', 'a.bin'): 10,
      p.join('comic', 'sub', 'b.bin'): 2 * kib,
      p.join('comic', 'sub', 'c.bin'): 512 * kib,
      p.join('other', 'd.bin'): 512 * kib + 1,
      p.join('other', 'e.bin'): 1 * mib,
      p.join('other', 'f.bin'): 0,
    };
    for (final entry in sizes.entries) {
      await writeFilled(p.join(root, entry.key), entry.value);
    }
    await Directory(p.join(root, 'comic', 'empty')).create(recursive: true);
    createDownloadDb(root, <String>['comic', 'other']);
    return sizes;
  }

  /// `controller.start` 在 IOOverrides 里跑一遍，返回源树 stat 次数。
  Future<({int stats, DownloadMigrationResult? result})> startCountingStats(
    String from,
    String to, {
    Future<void> Function()? before,
  }) async {
    final counter = _StatCounter(from);
    DownloadMigrationResult? result;
    await IOOverrides.runWithIOOverrides(() async {
      await before?.call();
      result = await controller.start(from: from, to: to);
    }, counter);
    return (stats: counter.underSource.length, result: result);
  }

  // ---------------------------------------------------------------------------
  // 1 · stat 次数
  // ---------------------------------------------------------------------------
  test('stat 次数：预扫提到闸门之前 ⇒ 整条链路只 stat 源树一遍（旧顺序 2N → N）',
      () async {
    const files = 6;

    // 新顺序：controller 先只读预扫，闸门与引擎共用同一份结果。
    final fromNew = Directory(p.join(workspace.path, 'from_new'))
      ..createSync(recursive: true);
    await buildStandardTree(fromNew.path);
    final sourceSizes = sizesUnder(fromNew.path, contentOnly: true);
    expect(sourceSizes, hasLength(files));
    final toNew = p.join(workspace.path, 'to_new');
    appdata.settings[22] = toNew;
    debugMigrationSpaceProbe = (_) async => 100 * mib;

    final after = await startCountingStats(fromNew.path, toNew);
    expect(after.result?.failures, isEmpty,
        reason: after.result?.failures.join('\n'));
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(downloadRenameDiagnostics.fastCopyPlanReused, isTrue,
        reason: '复制阶段必须复用预扫清单，不能自己再扫一遍');

    // 旧顺序的等价重建：闸门自己量一遍（`scannedBytes: null`）+ 引擎预扫一遍。
    final fromOld = Directory(p.join(workspace.path, 'from_old'))
      ..createSync(recursive: true);
    await buildStandardTree(fromOld.path);
    final toOld = p.join(workspace.path, 'to_old');
    appdata.settings[22] = toOld;

    final before = await startCountingStats(
      fromOld.path,
      toOld,
      before: () => checkCopyMigrationSpace(
        from: fromOld.path,
        to: toOld,
        scannedBytes: null, // 旧写法：闸门拿不到预扫字节 ⇒ 自己量整棵源树
      ),
    );
    expect(before.result?.failures, isEmpty,
        reason: before.result?.failures.join('\n'));
    expect(before.stats, 3 * files,
        reason: '旧顺序是闸门+引擎各一趟，删源前还必须独立复核源树');

    // ignore: avoid_print
    print('[STAT] files=$files 旧顺序=${before.stats} 新顺序=${after.stats}');

    expect(after.stats, 2 * files,
        reason: '复制前只读预扫一趟，删源复核另算，不能为零stat省掉安全门');
    expect(before.stats - after.stats, files,
        reason: '复用清单省去的是复制前重复预扫，不是删源前的独立复核');

    // 行为等价：两臂的目标结构与字节完全一致，且都等于源。
    expect(contentFilesUnder(toNew), contentFilesUnder(toOld));
    expect(sizesUnder(toNew, contentOnly: true), sourceSizes);
    expect(sizesUnder(toOld, contentOnly: true), sourceSizes);
  });

  // ---------------------------------------------------------------------------
  // 2 · read 次数
  // ---------------------------------------------------------------------------
  test('read 次数：每文件 ceil(size/512KiB)，不再多读一次到 EOF', () async {
    final from = Directory(p.join(workspace.path, 'from_read'))
      ..createSync(recursive: true);
    final sizes = <String, int>{
      p.join('comic', 'zero.bin'): 0,
      p.join('comic', 'tiny.bin'): 10,
      p.join('comic', 'exact.bin'): 512 * kib,
      p.join('comic', 'over.bin'): 512 * kib + 1,
      p.join('comic', 'two.bin'): 1 * mib,
    };
    for (final entry in sizes.entries) {
      await writeFilled(p.join(from.path, entry.key), entry.value);
    }
    final to = p.join(workspace.path, 'to_read');
    appdata.settings[22] = to;
    debugMigrationSpaceProbe = (_) async => 100 * mib;

    var reads = 0;
    debugFastCopyReadProbe = (input, buffer, maxBytes) {
      reads++;
      return input.readInto(buffer, 0, maxBytes);
    };

    final result = await controller.start(from: from.path, to: to);
    expect(result?.failures, isEmpty, reason: result?.failures.join('\n'));
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(downloadRenameDiagnostics.fastCopyPlanReused, isTrue);

    int ceilOf(int size) => (size / kCopyKernelReadBlockBytes).ceil();
    final expected = sizes.values.fold<int>(0, (sum, s) => sum + ceilOf(s));
    final legacy = sizes.values
        .fold<int>(0, (sum, s) => sum + ceilOf(s) + 1); // 旧 readToEof：+1

    // ignore: avoid_print
    print('[READ] files=${sizes.length} 旧 readToEof=$legacy 新 bounded=$reads '
        '理论 ceil 合计=$expected');
    expect(reads, expected,
        reason: '每文件读 ceil(size/512KiB)：0 字节文件一次都不读');

    // 每文件的对照表：同一条内核、同一份源，只差读取上界模式。
    final perFile = <String, String>{};
    var index = 0;
    for (final entry in sizes.entries) {
      final source = File(p.join(from.path, 'probe_$index.bin'));
      await source.writeAsBytes(List<int>.filled(entry.value, 7), flush: true);
      final eofMetrics = CopyKernelMetrics();
      final eof = await copyFileTo(
        source,
        p.join(workspace.path, 'probe_eof_$index.bin'),
        knownSize: entry.value,
        readToEof: true, // 改动前：读到真实 EOF
        readBuffer: Uint8List(kCopyKernelReadBlockBytes),
        metrics: eofMetrics,
      );
      final boundedMetrics = CopyKernelMetrics();
      final bounded = await copyFileTo(
        source,
        p.join(workspace.path, 'probe_bounded_$index.bin'),
        knownSize: entry.value,
        readToEof: false,
        detectSourceGrowth: true, // 改动后：已知大小 + 源句柄 fstat
        readBuffer: Uint8List(kCopyKernelReadBlockBytes),
        metrics: boundedMetrics,
      );
      perFile['${entry.value}B'] =
          'eof=${eofMetrics.readCalls} bounded=${boundedMetrics.readCalls}';
      expect(eofMetrics.readCalls, ceilOf(entry.value) + 1,
          reason: '旧模式固定多一次 EOF 读（${entry.value} 字节）');
      expect(boundedMetrics.readCalls, ceilOf(entry.value),
          reason: '新模式读到 knownSize 就停（${entry.value} 字节）');
      expect(boundedMetrics.sourceFstatCalls, 1,
          reason: '安全阀换成 1 次源句柄 fstat');
      expect(eof.isSuccess, isTrue);
      expect(bounded.isSuccess, isTrue,
          reason: bounded.failureReason ?? '');
      expect(
        await File(p.join(workspace.path, 'probe_eof_$index.bin')).readAsBytes(),
        await File(p.join(workspace.path, 'probe_bounded_$index.bin'))
            .readAsBytes(),
        reason: '两种读取上界的输出必须逐字节一致（${entry.value} 字节）',
      );
      index++;
    }
    // ignore: avoid_print
    print('[READ-PER-FILE] $perFile');
  });

  // ---------------------------------------------------------------------------
  // 3 · 行为等价（目标 == 源）
  // ---------------------------------------------------------------------------
  test('行为等价：目标文件集合/总字节/逐文件大小/内容与源完全一致', () async {
    final from = Directory(p.join(workspace.path, 'from_eq'))
      ..createSync(recursive: true);
    final sizes = await buildStandardTree(from.path);
    // 源根也有 `download.db`：按 T9 它不是待搬内容，两侧都必须排除。
    final sourceFiles = contentFilesUnder(from.path);
    final sourceSizes = sizesUnder(from.path, contentOnly: true);
    final sourceContent = <String, List<int>>{
      for (final rel in sourceFiles)
        rel: File(p.join(from.path, rel)).readAsBytesSync(),
    };
    final to = p.join(workspace.path, 'to_eq');
    appdata.settings[22] = to;
    debugMigrationSpaceProbe = (_) async => 100 * mib;

    final result = await controller.start(from: from.path, to: to);

    expect(result?.failures, isEmpty, reason: result?.failures.join('\n'));
    final targetFiles = contentFilesUnder(to);
    final targetSizes = sizesUnder(to, contentOnly: true);
    expect(targetFiles, sourceFiles, reason: '内容文件集合必须一致');
    expect(targetSizes, sourceSizes, reason: '逐文件大小必须一致');
    expect(
      targetSizes.values.fold<int>(0, (a, b) => a + b),
      sourceSizes.values.fold<int>(0, (a, b) => a + b),
      reason: '总字节必须一致',
    );
    for (final rel in sourceFiles) {
      expect(
        File(p.join(to, rel)).readAsBytesSync(),
        sourceContent[rel],
        reason: '逐字节一致：$rel',
      );
    }
    // 源的内容被清掉（copy 模式成功后删源，与改动前同语义）；
    // `download.db` 按 T9 刻意留在旧根，不算内容。
    expect(contentFilesUnder(from.path), isEmpty);
    expect(sizes.length, 6);
  });

  // ---------------------------------------------------------------------------
  // 4 · 安全阀：源比 knownSize 大
  // ---------------------------------------------------------------------------
  test('源比 knownSize 大：能被发现、按失败隔离，源一个字节都不丢', () async {
    final from = Directory(p.join(workspace.path, 'from_grow'))
      ..createSync(recursive: true);
    final big = File(p.join(from.path, 'comic', 'big.bin'));
    await big.parent.create(recursive: true);
    await big.writeAsBytes(List<int>.filled(200 * kib, 1), flush: true);
    await writeFilled(p.join(from.path, 'comic', 'other.bin'), kib);

    final to = p.join(workspace.path, 'to_grow');
    appdata.settings[22] = to;
    // 空间探针在**预扫之后、复制之前**被调用（controller 那道闸），正好用来
    // 模拟"扫描完、还没开始复制，源被写大了"。
    var grown = false;
    debugMigrationSpaceProbe = (_) async {
      if (!grown) {
        grown = true;
        await big.writeAsBytes(List<int>.filled(300 * kib, 2), flush: true);
      }
      return 100 * mib;
    };

    final result = await controller.start(from: from.path, to: to);

    expect(grown, isTrue, reason: '撑大必须发生在预扫之后');
    expect(result, isNotNull);
    expect(result!.failures, hasLength(1),
        reason: '只有变大的那一项失败：${result.failures.join(' | ')}');
    expect(result.failures.single, contains('变大了'));
    expect(result.failedNames, contains('comic'));
    // 源保留：变大的字节不许随清理消失。
    expect(big.existsSync(), isTrue);
    expect(big.lengthSync(), 300 * kib);
    expect(File(p.join(from.path, 'comic', 'other.bin')).existsSync(), isTrue);
  });

  // ---------------------------------------------------------------------------
  // 5 · T11：预扫只读
  // ---------------------------------------------------------------------------
  test('预检零副作用：预扫只 list + stat，目标目录连目录都不建', () async {
    final from = Directory(p.join(workspace.path, 'from_pure'))
      ..createSync(recursive: true);
    await writeFilled(p.join(from.path, 'comic', 'a.bin'), 4 * kib);
    createDownloadDb(from.path, <String>['comic']);
    final to = p.join(workspace.path, 'to_pure');

    final sourceBefore = snapshotOf(from.path);
    final plan = await scanDownloadMigrationSource(from: from.path, to: to);

    expect(plan, isNotNull);
    expect(plan!.totalBytesKnown, isTrue);
    expect(plan.totalBytes, 4 * kib);
    expect(plan.orderedEntries, hasLength(1));
    expect(Directory(to).existsSync(), isFalse,
        reason: '预扫不许建目标目录');
    expect(snapshotOf(to), isEmpty);
    expect(snapshotOf(from.path), sourceBefore,
        reason: '预扫是只读的：源目录逐字节原样');
  });

  // ---------------------------------------------------------------------------
  // 6 · 8 s 预算被打断时的退化路径
  // ---------------------------------------------------------------------------
  test('预扫超预算 ⇒ 闸门自己重扫并拒绝，目标零新建内容（不估少）', () async {
    final from = Directory(p.join(workspace.path, 'from_budget'))
      ..createSync(recursive: true);
    await writeFilled(p.join(from.path, 'comic', 'big.bin'), 10 * mib);
    createDownloadDb(from.path, <String>['comic']);
    final to = p.join(workspace.path, 'to_budget');
    appdata.settings[22] = to;
    // 预算 0 ⇒ 预扫拿不到字节（真机 3 万文件常撞 8 s 预算）。
    debugDownloadMigrationScanBudget = Duration.zero;
    debugMigrationSpaceProbe = (_) async => 5 * mib;

    // 预扫本身仍然返回计划（清单列得出来），只是字节不可信。
    final plan = await scanDownloadMigrationSource(from: from.path, to: to);
    expect(plan, isNotNull);
    expect(plan!.totalBytesKnown, isFalse, reason: '超预算 ⇒ 字节未知');
    expect(plan.totalBytes, 0);
    expect(Directory(to).existsSync(), isFalse, reason: '预扫不写目标');

    await expectLater(
      controller.start(from: from.path, to: to),
      throwsA(isA<DownloadMigrationException>()),
    );
    expect(debugLastCopySpaceCheck?.allowed, isFalse);
    expect(debugLastCopySpaceCheck?.rescannedSource, isTrue,
        reason: '预扫未知时闸门必须自己重扫源树');
    expect(debugLastCopySpaceCheck?.requiredBytes, 11010048,
        reason: '10 MiB × 1.05：退化路径也必须按真实字节');
    expect(Directory(to).existsSync(), isFalse, reason: '拒绝时目标零新建');
    expect(snapshotOf(to), isEmpty);
    expect(File(p.join(from.path, 'comic', 'big.bin')).existsSync(), isTrue);
  });

  // ---------------------------------------------------------------------------
  // 7 · 预扫清单 + retryEntries 的排序等价
  // ---------------------------------------------------------------------------
  test('排序等价：预扫清单 + retryEntries 与引擎自己预扫排出同一个顺序', () async {
    // 预扫清单只按字节降序排（它不知道上次谁失败过），「失败项优先」由引擎
    // 消费时叠加。这里把两条路径的实际复制顺序录下来逐项比。
    Future<String> build(String name) async {
      final root = p.join(workspace.path, name);
      await writeFilled(p.join(root, 'A', 'small.bin'), 1 * kib);
      await writeFilled(p.join(root, 'B', 'mid.bin'), 4 * kib);
      await writeFilled(p.join(root, 'C', 'large.bin'), 16 * kib);
      return root;
    }

    Future<List<String>> orderOf(String from, String to,
        {required bool withPrescan}) async {
      final order = <String>[];
      debugMigrationEntryFails = (name) {
        order.add(name);
        return false;
      };
      final plan =
          withPrescan ? await scanDownloadMigrationSource(from: from, to: to) : null;
      final result = await migrateDownloadEntries(
        from: from,
        to: to,
        retryEntries: <String>{'A'}, // 上次失败的条目：必须排到最前
        prescan: plan,
      );
      expect(result.failures, isEmpty, reason: result.failures.join('\n'));
      return order;
    }

    // 单 worker ⇒ 观测到的顺序就是 `orderedLpt` 的顺序。
    debugMigrationConcurrencyOverride = 1;
    addTearDown(() {
      debugMigrationConcurrencyOverride = 0;
      debugMigrationEntryFails = null;
    });

    final selfScan = await orderOf(await build('order_self'),
        p.join(workspace.path, 'order_self_dst'),
        withPrescan: false);
    final prescan = await orderOf(await build('order_plan'),
        p.join(workspace.path, 'order_plan_dst'),
        withPrescan: true);

    expect(selfScan, <String>['A', 'C', 'B'],
        reason: '失败项优先，其余按字节降序');
    expect(prescan, selfScan,
        reason: '预扫清单 + 稳定分区必须与引擎的一次排序逐项相同');
  });

  // ---------------------------------------------------------------------------
  // 8 · move 模式：不预扫、不跑 copy 闸
  // ---------------------------------------------------------------------------
  test('move 模式：仍然不跑 copy 空间闸，也不受预扫影响', () async {
    final from = Directory(p.join(workspace.path, 'from_move'))
      ..createSync(recursive: true);
    await writeFilled(p.join(from.path, 'comic', 'a.bin'), 1 * mib);
    final to = p.join(workspace.path, 'to_move');
    appdata.settings[22] = to;
    await controller.setLowStorageMode(true);
    // 可用空间 0：copy 模式必拒；move 模式（同盘 rename）不该被拦。
    debugMigrationSpaceProbe = (_) async => 0;

    final result = await controller.start(from: from.path, to: to);

    expect(result, isNotNull);
    expect(result!.failures, isEmpty, reason: result.failures.join('\n'));
    expect(filesUnder(to), contains('comic/a.bin'));
    expect(File(p.join(from.path, 'comic', 'a.bin')).existsSync(), isFalse,
        reason: 'move 模式搬完即删源');
    expect(debugLastCopySpaceCheck, isNull,
        reason: 'copy 模式的空间闸一次都不该跑');
  });
}
