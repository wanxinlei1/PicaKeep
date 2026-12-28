/// 快路径复用入口预扫：stat 次数、行为等价、校验与失败语义。
///
/// 背景：迁移入口在任何删除之前本来就要扫一遍源树（`_scanAndOrderBySizeDescending`
/// → `scanEntryForCopy`，逐文件 `statSync`），而文件级快路径默认**又**扫一遍
/// （`migration_fast_copy.dart` 的 `_scan`）。同一棵树因此被 stat 两遍。
///
/// 本文件的中心用例用 `IOOverrides` 数真实的 `File.statSync()` 调用次数：
/// 改前是 2N（入口预扫 N + 快路径自扫 N），改后是 N。不是估的，是数出来的。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';

/// 统计 `File.statSync()`。
///
/// `File.statSync()` → `FileSystemEntity.statSync()` → `FileStat.statSync(path)`
/// → `IOOverrides.current.statSync(path)`（Dart 3.11 `file_system_entity.dart:121-127`），
/// 所以这里能拿到**所有**调用点，不依赖被测代码把 stat 写在哪一行。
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
    // `super` 走 `FileStat._statSyncInternal`，即真正的系统调用，不会递归回本类。
    return super.statSync(path);
  }

  @override
  Future<FileSystemEntityType> fseGetType(
          String path, bool followLinks) async =>
      FileSystemEntity.typeSync(path, followLinks: followLinks);
}

/// 一个「既不是 File、也不是 Directory、也不是 Link」的实体。
///
/// 为什么要注入：`scanEntryForCopy` 的目录循环对非这三类的实体必须**抛错**
/// （fail-closed），但 Dart 的 `Directory.list` 只产出 File/Directory/Link
/// —— 本机实测符号链接落在 `Link` 分支（走已有的「目录内含链接」抛错），
/// Windows 也造不出 socket/fifo，所以这条分支在磁盘上没有形态可造。
/// `dart:io` 的实体类带私有抽象成员，只能靠 `implements` + `noSuchMethod`
/// 转发来伪造一个「类型不认识」的实体。
final class _BogusEntity implements FileSystemEntity {
  _BogusEntity(this.path);

  @override
  final String path;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.toString();
}

/// 只实现 `path` 与 `list` 的目录：把真实子实体与注入实体一起交出去。
final class _FakeDirectory implements Directory {
  _FakeDirectory(this.path, this.children);

  @override
  final String path;

  final List<FileSystemEntity> children;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) =>
      Stream<FileSystemEntity>.fromIterable(children);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.toString();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_plan_reuse_');
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugFastCopyIgnoreKnownTree = false;
  });

  tearDown(() async {
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    debugFastCopyIgnoreKnownTree = false;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });

  Future<void> write(String root, String rel, int size) async {
    final file = File(p.join(root, rel));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List<int>.filled(size, 7), flush: true);
  }

  /// 目标/源的**文件**相对路径（正斜杠，已排序）。
  Future<List<String>> filesOf(String root) async {
    final result = <String>[];
    await for (final entity
        in Directory(root).list(recursive: true, followLinks: false)) {
      if (entity is File) {
        result.add(p.relative(entity.path, from: root).replaceAll('\\', '/'));
      }
    }
    result.sort();
    return result;
  }

  /// 目标/源的**目录**相对路径（含空目录）。
  Future<List<String>> dirsOf(String root) async {
    final result = <String>[];
    await for (final entity
        in Directory(root).list(recursive: true, followLinks: false)) {
      if (entity is Directory) {
        result.add(p.relative(entity.path, from: root).replaceAll('\\', '/'));
      }
    }
    result.sort();
    return result;
  }

  Future<int> totalBytesOf(String root) async {
    var total = 0;
    for (final rel in await filesOf(root)) {
      total += await File(p.join(root, rel)).length();
    }
    return total;
  }

  test('stat 次数：预扫清单复用，删源复核仍独立统计', () async {
    final source = p.join(workspace.path, 'src_stat');
    final target = p.join(workspace.path, 'dst_stat');
    // 5 个文件（含一个 0 字节文件）+ 1 个空目录，覆盖「文件 / 嵌套 / 空目录」
    // 三种条目形态；空目录在预扫里没有文件，最容易被「复用清单」漏掉。
    final sizes = <String, int>{
      p.join('download', 'comicA', 'p1.bin'): 10,
      p.join('download', 'comicA', 'sub', 'p2.bin'): 20,
      p.join('download', 'comicA', 'sub', 'p3.bin'): 0,
      p.join('magadownload', 'comicB', 'p4.bin'): 30,
      'history.db': 5,
    };
    for (final entry in sizes.entries) {
      await write(source, entry.key, entry.value);
    }
    await Directory(p.join(source, 'download', 'empty'))
        .create(recursive: true);

    late DownloadMigrationResult result;
    final counter = _StatCounter(source);
    await IOOverrides.runWithIOOverrides(() async {
      result = await migrateDownloadEntries(from: source, to: target);
    }, counter);

    expect(result.failures, isEmpty, reason: result.failures.join('\n'));
    // ignore: avoid_print
    print('[stat] files=${sizes.length} statSync.underSource='
        '${counter.underSource.length} statSync.total=${counter.total} '
        'fastCopyUsed=${downloadRenameDiagnostics.fastCopyUsed} '
        'planReused=${downloadRenameDiagnostics.fastCopyPlanReused}');
    expect(
      counter.underSource.length,
      sizes.length + sizes.keys.where((path) => p.dirname(path) != '.').length,
      reason: '入口预扫一次，删源复核重新stat目录内文件；顶层单文件用异步length。',
    );
  });

  test('行为等价：目标文件集合/字节/目录结构与源完全一致（含空目录）', () async {
    final source = p.join(workspace.path, 'src_eq');
    final target = p.join(workspace.path, 'dst_eq');
    await write(source, p.join('download', 'comicA', 'p1.bin'), 10);
    await write(source, p.join('download', 'comicA', 'sub', 'p2.bin'), 20);
    await write(source, p.join('magadownload', 'comicB', 'p4.bin'), 30);
    await Directory(p.join(source, 'download', 'empty'))
        .create(recursive: true);
    await Directory(p.join(source, 'magadownload', 'emptyToooo'))
        .create(recursive: true);

    final sourceFiles = await filesOf(source);
    final sourceDirs = await dirsOf(source);
    final sourceBytes = await totalBytesOf(source);
    // 迁移成功后源会被清理，字节必须在迁移前取。
    final sourceContent = <String, List<int>>{
      for (final rel in sourceFiles)
        rel: await File(p.join(source, rel)).readAsBytes(),
    };
    expect(sourceBytes, 60);

    final result = await migrateDownloadEntries(from: source, to: target);

    expect(result.failures, isEmpty, reason: result.failures.join('\n'));
    expect(downloadRenameDiagnostics.fastCopyPlanReused, isTrue,
        reason: '默认路径必须复用入口预扫，而不是回退到自己扫');
    expect(await filesOf(target), sourceFiles);
    expect(await dirsOf(target), sourceDirs, reason: '空目录也必须建出来');
    expect(await totalBytesOf(target), sourceBytes);
    for (final rel in sourceFiles) {
      expect(
        await File(p.join(target, rel)).readAsBytes(),
        sourceContent[rel],
        reason: '逐字节一致：$rel',
      );
    }
  });

  test('行为等价：复用预扫 vs 自扫（旧行为）逐项相同', () async {
    // 两棵**逐字节相同**的源树，只有走的路径不同：A 复用入口预扫，
    // B 走 `debugFastCopyIgnoreKnownTree`（= 改动前那条自己 `_scan` 的路）。
    Future<String> buildSource(String name) async {
      final root = p.join(workspace.path, name);
      await write(root, p.join('download', 'comicA', 'p1.bin'), 10);
      await write(root, p.join('download', 'comicA', 'sub', 'p2.bin'), 20);
      await write(root, p.join('download', 'comicA', 'sub', 'p3.bin'), 0);
      await write(root, p.join('magadownload', 'comicB', 'p4.bin'), 30);
      await write(root, 'history.db', 5);
      await Directory(p.join(root, 'download', 'empty'))
          .create(recursive: true);
      return root;
    }

    addTearDown(() => debugFastCopyIgnoreKnownTree = false);
    final srcA = await buildSource('ab_a');
    final srcB = await buildSource('ab_b');
    final dstA = p.join(workspace.path, 'ab_dst_a');
    final dstB = p.join(workspace.path, 'ab_dst_b');

    debugFastCopyIgnoreKnownTree = false;
    final resultA = await migrateDownloadEntries(from: srcA, to: dstA);
    final reusedA = downloadRenameDiagnostics.fastCopyPlanReused;
    final filesA = downloadRenameDiagnostics.fastCopyFiles;
    final bytesA = downloadRenameDiagnostics.fastCopyBytes;

    debugFastCopyIgnoreKnownTree = true;
    final resultB = await migrateDownloadEntries(from: srcB, to: dstB);
    final reusedB = downloadRenameDiagnostics.fastCopyPlanReused;
    final filesB = downloadRenameDiagnostics.fastCopyFiles;
    final bytesB = downloadRenameDiagnostics.fastCopyBytes;
    debugFastCopyIgnoreKnownTree = false;

    expect(reusedA, isTrue, reason: 'A 臂必须复用预扫');
    expect(reusedB, isFalse, reason: 'B 臂必须自己扫（旧行为）');
    expect(resultA.failures, isEmpty, reason: resultA.failures.join('\n'));
    expect(resultB.failures, isEmpty, reason: resultB.failures.join('\n'));

    // 结果对象逐项相同。
    expect(resultA.movedEntries, resultB.movedEntries);
    expect(resultA.skippedEntries, resultB.skippedEntries);
    expect(resultA.databaseStatus, resultB.databaseStatus);
    // 快路径自证计数也相同：同一批文件、同一批字节。
    expect(filesA, filesB);
    expect(bytesA, bytesB);
    expect(filesA, 5);

    // 目标树逐项相同：文件集合、目录集合（含空目录）、逐文件字节。
    expect(await filesOf(dstA), await filesOf(dstB));
    expect(await dirsOf(dstA), await dirsOf(dstB));
    expect(await totalBytesOf(dstA), await totalBytesOf(dstB));
    for (final rel in await filesOf(dstA)) {
      expect(
        await File(p.join(dstA, rel)).readAsBytes(),
        await File(p.join(dstB, rel)).readAsBytes(),
        reason: '两臂逐字节一致：$rel',
      );
    }
    expect(await filesOf(dstA), hasLength(5));
  });

  test('过滤口径等价：根级控制文件与「通往目标的分支」两臂一致', () async {
    // 两棵相同的源树，各自把目标放在**源内部**的同一个相对位置（`out/dst`），
    // 这样两臂的 targetBranch 都是 `out`。清单臂把整棵树（含根级控制文件、
    // 含 out/）都交给快路径，由 `_planFromKnownTree` 自己过滤。
    Future<String> build(String name) async {
      final root = p.join(workspace.path, name);
      await write(root, p.join('download', '1.bin'), 4);
      await write(root, p.join('download', 'sub', '2.bin'), 6);
      await write(root, 'download.db-wal', 9);
      await write(root, 'download.db-shm', 9);
      await write(root, '.nomedia', 1);
      await Directory(p.join(root, 'download', 'empty'))
          .create(recursive: true);
      await Directory(p.join(root, 'out')).create(recursive: true);
      return root;
    }

    /// 模拟入口预扫（`scanEntryForCopy`）会给出的清单：整棵树，一个不漏。
    Future<FastCopyKnownTree> walkTree(String root) async {
      final fileSizes = <String, int>{};
      final directories = <String>[];
      await for (final entity
          in Directory(root).list(recursive: true, followLinks: false)) {
        if (entity is Directory) directories.add(entity.path);
        if (entity is File) fileSizes[entity.path] = entity.statSync().size;
      }
      return FastCopyKnownTree(
        fileSizes: fileSizes,
        directories: directories,
      );
    }

    final srcA = await build('filter_a');
    final srcB = await build('filter_b');
    final dstA = p.join(srcA, 'out', 'dst');
    final dstB = p.join(srcB, 'out', 'dst');

    final planResult = await runFastCopy(
      sourceRoot: srcA,
      targetRoot: dstA,
      knownTree: await walkTree(srcA),
    );
    final scanResult = await runFastCopy(sourceRoot: srcB, targetRoot: dstB);

    expect(planResult.planReused, isTrue);
    expect(scanResult.planReused, isFalse);
    for (final result in <FastCopyResult>[planResult, scanResult]) {
      expect(result.isSuccess, isTrue, reason: result.failures.join('\n'));
      expect(result.totalFiles, 2, reason: '根级控制文件不算内容');
      expect(result.totalBytes, 10);
      expect(result.completedEntries, <String>{'download'});
    }
    expect(await filesOf(dstA), await filesOf(dstB));
    expect(
        await filesOf(dstA), <String>['download/1.bin', 'download/sub/2.bin']);
    expect(await dirsOf(dstA), await dirsOf(dstB));
    expect(await dirsOf(dstA), contains('download/empty'));
  });

  test('清单里出现源根之外的路径：抛错，不静默丢文件', () async {
    final source = p.join(workspace.path, 'src_guard');
    final target = p.join(workspace.path, 'dst_guard');
    await write(source, p.join('a', '1.bin'), 3);

    await expectLater(
      runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        knownTree: FastCopyKnownTree(
          fileSizes: <String, int>{p.join(workspace.path, 'outside.bin'): 3},
          directories: const <String>[],
        ),
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(await Directory(target).exists(), isFalse,
        reason: '越界清单必须在建目录之前就被拒绝');
  });

  // M2：预扫清单的**完整性闸门**。
  //
  // 改动前 `scanEntryForCopy` 的目录循环只有 Link / Directory / File 三个分支，
  // 没有 else：非这三类的实体被**静默跳过** ⇒ 清单缺项，而 `complete` 仍为 true
  // ⇒ 收尾按这份清单算完成项并对源目录 `delete(recursive: true)` ⇒ 目标缺项、
  // 源也没了。同文件的 `_copyDirectory` 与快路径 `_scan` 对同样形态都是抛错的
  // （`不支持的条目类型，无法迁移`），所以旧路径 fail-closed、复用路径 fail-open。
  test('M2：目录内出现非 File/Directory/Link 实体 ⇒ 抛错，不返回缺项清单', () async {
    final source = p.join(workspace.path, 'src_m2');
    await write(source, p.join('comic', 'p1.bin'), 3);
    final bogus = _BogusEntity(p.join(source, 'comic', 'bogus.sock'));
    final entry = _FakeDirectory(source, <FileSystemEntity>[
      File(p.join(source, 'comic', 'p1.bin')),
      bogus,
    ]);

    ({int bytes, Map<String, int> sizes})? scan;
    Object? error;
    try {
      scan = await scanEntryForCopy(entry);
    } catch (e) {
      error = e;
    }
    // ignore: avoid_print
    print('[m2] scan=${scan?.sizes} error=$error');

    expect(
      scan,
      isNull,
      reason: '清单不完整时必须抛错：静默跳过会让 complete 保持 true，'
          '收尾按清单删源就把这一项连源目录一起删了',
    );
    expect(
      error,
      isA<FileSystemException>()
          .having((e) => e.message, 'message', '不支持的条目类型，无法迁移')
          .having((e) => e.path, 'path', bogus.path),
      reason: '口径必须与 _copyDirectory / 快路径 _scan 逐字一致',
    );
  });

  test('目录内含链接：仍然抛同样的异常，且不静默跳过', () async {
    final source = p.join(workspace.path, 'src_link');
    final target = p.join(workspace.path, 'dst_link');
    await write(source, p.join('download', 'comic', 'real.bin'), 4);
    try {
      await Link(p.join(source, 'download', 'comic', 'link.bin'))
          .create(p.join(source, 'download', 'comic', 'real.bin'));
    } on FileSystemException catch (e) {
      markTestSkipped('当前环境无法创建符号链接：$e');
      return;
    }

    final result = await migrateDownloadEntries(from: source, to: target);

    expect(
      result.failures.any((f) => f.contains('目录内含链接，不能迁移')),
      isTrue,
      reason: '失败项：${result.failures.join(' | ')}',
    );
    expect(downloadRenameDiagnostics.fastCopyUsed, isFalse,
        reason: '预扫完整性被破坏时必须回退，不能拿残缺清单复制');
    // 源一个都不删，目标也不该出现半份 comic。
    //
    // 这条同时是 M2 的**链路护栏**：`scanEntryForCopy` 抛出的
    // `FileSystemException` 经 `complete=false` → 不传清单 → 快路径自己扫再抛
    // → `_copyThenCleanUp` 回退条目级 → 条目失败 ⇒ 一个源条目都不清理。
    // 新增的「不支持类型」分支与链接共用**同一处抛错点**，下游后果逐字相同。
    expect(await Directory(source).exists(), isTrue,
        reason: '源目录必须整体保留（fail-closed）');
    expect(await File(p.join(source, 'download', 'comic', 'real.bin')).exists(),
        isTrue);
    expect(await File(p.join(target, 'download', 'comic', 'real.bin')).exists(),
        isFalse);
  });

  test('单文件失败隔离：其余文件照常复制，源一个都不删', () async {
    final source = p.join(workspace.path, 'src_fail');
    final target = p.join(workspace.path, 'dst_fail');
    await write(source, p.join('A', 'ok.bin'), 3);
    await write(source, p.join('B', 'bad.bin'), 2);
    await write(source, p.join('B', 'other.bin'), 1);
    debugFastCopyFileFails = (rel) => rel == p.join('B', 'bad.bin');

    final result = await migrateDownloadEntries(from: source, to: target);

    expect(result.failures, hasLength(1));
    expect(result.failures.single, contains('bad.bin'));
    expect(result.failedNames, contains('B'));
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(await filesOf(source), hasLength(3), reason: '源必须完整保留');
    expect(await File(p.join(target, 'A', 'ok.bin')).exists(), isTrue);
    expect(await File(p.join(target, 'B', 'other.bin')).exists(), isTrue);
    expect(await File(p.join(target, 'B', 'bad.bin')).exists(), isFalse);
  });

  test('取消：stopped=true，已写文件保留，源一个都不删', () async {
    final source = p.join(workspace.path, 'src_stop');
    final target = p.join(workspace.path, 'dst_stop');
    for (var i = 0; i < 6; i++) {
      await write(source, p.join('C$i', 'page.bin'), 2);
    }

    final result = await migrateDownloadEntries(
      from: source,
      to: target,
      shouldStop: () => true,
    );

    expect(result.stopped, isTrue);
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(await filesOf(source), hasLength(6), reason: '取消不删源');
  });
}
