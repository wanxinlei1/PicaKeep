/// P12：文件级快路径的单测与迁移接线验证。
///
/// 这里跑真实临时目录上的 `runFastCopy`（不 mock IO），并额外用
/// `migrateDownloadEntries` 验证两件事：
/// 1. 目标根只有 `.nomedia` / `download.db*` 时真的走快路径；
/// 2. 任一文件失败或取消时，源一个都不删。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/copy_kernel.dart';
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_fastcopy_');
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
  });

  tearDown(() async {
    debugFastCopyEnabled = true;
    debugFastCopyFileFails = null;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上可能还有句柄；留在临时目录即可。
    }
  });

  Future<void> write(String root, String rel, List<int> bytes) async {
    final file = File(p.join(root, rel));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
  }

  Future<List<String>> relativeFiles(String root) async {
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

  Future<List<String>> relativeDirs(String root) async {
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

  test('PICA_FAST_WORKERS 只接受 1..8，其余回落默认 4', () {
    expect(debugParseFastCopyWorkersDefine('1'), 1);
    expect(debugParseFastCopyWorkersDefine(' 6 '), 6);
    expect(debugParseFastCopyWorkersDefine('8'), 8);
    for (final raw in <String?>['', '0', '9', '99', 'abc', '0x4', '-1']) {
      expect(debugParseFastCopyWorkersDefine(raw), 0, reason: '非法值：$raw');
    }
    expect(effectiveFastCopyWorkers(), kFastCopyWorkerCount);
  });

  test('PICA_FAST_WRITE_CHUNK 只接受 4K..512K，其余回落 128K', () {
    expect(debugParseFastCopyWriteChunkDefine('131072'), 128 * 1024);
    expect(debugParseFastCopyWriteChunkDefine('524288'), 512 * 1024);
    for (final raw in <String?>['', '0', '1024', '524289', 'abc', '0x20000']) {
      expect(debugParseFastCopyWriteChunkDefine(raw), 0, reason: '非法值：$raw');
    }
    expect(effectiveFastCopyWriteChunkBytes(), kCopyKernelWriteChunkBytes);
  });

  test('50 ms 时间片：小文件不再每文件上报，最终帧仍是精确总数', () async {
    final source = p.join(workspace.path, 'src_progress_fast');
    final target = p.join(workspace.path, 'dst_progress_fast');
    for (var i = 0; i < 60; i++) {
      await write(source, p.join('p', 'f$i.bin'), const <int>[1]);
    }
    final events = <FastCopyProgress>[];

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      workerCount: 4,
      progressIntervalMs: 50,
      onProgress: events.add,
    );

    expect(result.isSuccess, isTrue);
    expect(events.length, lessThan(60), reason: '60 个 1 字节文件不应各报一帧');
    expect(events.last.doneFiles, 60);
    expect(events.last.doneBytes, 60);
  });

  test('progressIntervalMs=0 保留旧行为：每文件完成一帧', () async {
    final source = p.join(workspace.path, 'src_progress_old');
    final target = p.join(workspace.path, 'dst_progress_old');
    for (var i = 0; i < 20; i++) {
      await write(source, p.join('p', 'f$i.bin'), const <int>[1]);
    }
    final events = <FastCopyProgress>[];

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      workerCount: 1,
      progressIntervalMs: 0,
      executionMode: FastCopyExecutionMode.currentIsolate,
      onProgress: events.add,
    );

    expect(result.isSuccess, isTrue);
    expect(events.length, greaterThanOrEqualTo(20));
    expect(events.last.doneFiles, 20);
  });

  test('3 层嵌套 + 10 个文件：内容、目录结构、files/bytes 全一致', () async {
    final source = p.join(workspace.path, 'src1');
    final target = p.join(workspace.path, 'dst1');
    final dirs = <String>[
      'a',
      'a/b',
      'a/b/c',
      'a/b/c/d',
      'empty',
    ];
    for (final dir in dirs) {
      await Directory(p.join(source, dir)).create(recursive: true);
    }
    final contents = <String, List<int>>{};
    var total = 0;
    for (var i = 0; i < 10; i++) {
      final rel = p.join('a', 'b', 'c', 'f$i.bin');
      final bytes = Uint8List(i * 9 + 1);
      for (var j = 0; j < bytes.length; j++) {
        bytes[j] = (i * 31 + j * 7) % 251;
      }
      contents[rel] = bytes;
      total += bytes.length;
      await write(source, rel, bytes);
    }

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
    );

    expect(result.isSuccess, isTrue, reason: result.failures.join('\n'));
    expect(result.files, 10);
    expect(result.bytes, total);
    expect(result.totalFiles, 10);
    expect(result.totalBytes, total);
    expect(result.cancelled, isFalse);
    expect(result.failures, isEmpty);
    expect(await relativeFiles(target), await relativeFiles(source));
    expect(await relativeDirs(target), await relativeDirs(source));
    for (final entry in contents.entries) {
      expect(
        await File(p.join(target, entry.key)).readAsBytes(),
        entry.value,
        reason: '逐字节内容必须一致：${entry.key}',
      );
    }
  });

  test('单文件失败：其余文件继续复制，源一个不删', () async {
    final source = p.join(workspace.path, 'src2');
    final target = p.join(workspace.path, 'dst2');
    await write(source, p.join('a', 'ok.bin'), const <int>[1, 2, 3]);
    await write(source, p.join('b', 'bad.bin'), const <int>[4, 5]);
    await write(source, p.join('b', 'other.bin'), const <int>[6]);
    debugFastCopyFileFails = (rel) => rel == p.join('b', 'bad.bin');

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      workerCount: 1,
    );

    expect(result.isSuccess, isFalse);
    expect(result.failures, hasLength(1));
    expect(result.failures.single, contains('bad.bin'));
    expect(result.files, 2);
    expect(result.completedEntries, contains('a'));
    expect(result.failedEntries, contains('b'));
    expect(
      await File(p.join(target, 'a', 'ok.bin')).readAsBytes(),
      <int>[1, 2, 3],
    );
    expect(await File(p.join(target, 'b', 'other.bin')).exists(), isTrue);
    expect(await File(p.join(target, 'b', 'bad.bin')).exists(), isFalse);
    // runFastCopy 本身不删源；下面的迁移接线用例再验证 cleanup 也不删。
    expect(await relativeFiles(source), hasLength(3));
  });

  test('取消：cancelled=true，已写文件保留，源一个不删', () async {
    final source = p.join(workspace.path, 'src3');
    final target = p.join(workspace.path, 'dst3');
    for (var i = 0; i < 5; i++) {
      await write(source, p.join('c$i', 'page.bin'), <int>[i, i + 1]);
    }
    var checks = 0;

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      shouldStop: () => ++checks > 1,
    );

    expect(result.cancelled, isTrue);
    expect(result.isSuccess, isFalse);
    expect(result.files, lessThan(5));
    expect(await relativeFiles(source), hasLength(5));
  });

  test('download.db / WAL / SHM / journal / .nomedia 不进入目标', () async {
    final source = p.join(workspace.path, 'src4');
    final target = p.join(workspace.path, 'dst4');
    await write(source, 'download.db', const <int>[1]);
    await write(source, 'download.db-wal', const <int>[2]);
    await write(source, 'download.db-shm', const <int>[3]);
    await write(source, 'download.db-journal', const <int>[4]);
    await write(source, '.nomedia', const <int>[5]);
    await write(source, p.join('comic', '1.jpg'), const <int>[9, 8, 7]);

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
    );

    expect(result.isSuccess, isTrue, reason: result.failures.join('\n'));
    expect(result.files, 1);
    expect(await relativeFiles(target), <String>['comic/1.jpg']);
    for (final name in <String>[
      'download.db',
      'download.db-wal',
      'download.db-shm',
      'download.db-journal',
      '.nomedia',
    ]) {
      expect(await File(p.join(target, name)).exists(), isFalse,
          reason: '$name 不能出现');
    }
  });

  test('符号链接：抛错，不静默跳过', () async {
    final source = p.join(workspace.path, 'src5');
    final target = p.join(workspace.path, 'dst5');
    await write(source, 'real.bin', const <int>[1, 2]);
    try {
      await Link(p.join(source, 'link.bin')).create(p.join(source, 'real.bin'));
    } on FileSystemException catch (e) {
      markTestSkipped('当前环境无法创建符号链接：$e');
      return;
    }

    await expectLater(
      runFastCopy(sourceRoot: source, targetRoot: target),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('进度单调，最终 doneFiles/doneBytes 等于扫描总数', () async {
    final source = p.join(workspace.path, 'src6');
    final target = p.join(workspace.path, 'dst6');
    var total = 0;
    for (var i = 0; i < 12; i++) {
      final bytes = Uint8List(
        i == 0 ? 5 * 1024 * 1024 : i * 13 + 1,
      );
      for (var j = 0; j < bytes.length; j++) {
        bytes[j] = (i * 17 + j * 5) % 251;
      }
      total += bytes.length;
      await write(source, p.join('mix', 'f$i.bin'), bytes);
    }
    final events = <FastCopyProgress>[];

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      onProgress: events.add,
    );

    expect(result.isSuccess, isTrue, reason: result.failures.join('\n'));
    expect(events, isNotEmpty);
    for (var i = 1; i < events.length; i++) {
      expect(
          events[i].doneFiles, greaterThanOrEqualTo(events[i - 1].doneFiles));
      expect(
          events[i].doneBytes, greaterThanOrEqualTo(events[i - 1].doneBytes));
    }
    expect(events.last.doneFiles, 12);
    expect(events.last.doneBytes, total);
    expect(events.last.totalBytes, total);
  });

  test('迁移接线：目标只有 .nomedia 也走快路径并清理源', () async {
    final source = p.join(workspace.path, 'src7');
    final target = p.join(workspace.path, 'dst7');
    await write(source, p.join('a', '1.bin'), const <int>[1, 2]);
    await write(source, p.join('b', '2.bin'), const <int>[3, 4, 5]);
    await Directory(target).create(recursive: true);
    await File(p.join(target, '.nomedia')).writeAsBytes(const <int>[0]);

    final result = await migrateDownloadEntries(
      from: source,
      to: target,
    );

    expect(result.failures, isEmpty, reason: result.failures.join('\n'));
    expect(result.movedEntries, 2);
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(await relativeFiles(target),
        <String>['.nomedia', 'a/1.bin', 'b/2.bin']);
    expect(await relativeFiles(source), isEmpty);
  });

  test('迁移接线：快路径单文件失败 ⇒ 源一个都不删', () async {
    final source = p.join(workspace.path, 'src8');
    final target = p.join(workspace.path, 'dst8');
    await write(source, p.join('A', 'ok.bin'), const <int>[1, 2, 3]);
    await write(source, p.join('B', 'bad.bin'), const <int>[4, 5]);
    await write(source, p.join('B', 'other.bin'), const <int>[6]);
    await Directory(target).create(recursive: true);
    await File(p.join(target, '.nomedia')).writeAsBytes(const <int>[0]);
    debugFastCopyFileFails = (rel) => rel == p.join('B', 'bad.bin');

    final result = await migrateDownloadEntries(
      from: source,
      to: target,
    );

    expect(result.failures, isNotEmpty);
    expect(result.failedNames, contains('B'));
    expect(downloadRenameDiagnostics.fastCopyUsed, isTrue);
    expect(await relativeFiles(source), hasLength(3));
    expect(result.cleanupPendingNames, contains('A'));
    expect(await File(p.join(target, 'A', 'ok.bin')).exists(), isTrue);
    expect(await File(p.join(target, 'B', 'other.bin')).exists(), isTrue);
  });
}
