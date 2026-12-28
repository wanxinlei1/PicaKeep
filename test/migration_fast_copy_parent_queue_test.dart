import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late String source;
  late String target;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_parent_queue_');
    source = p.join(workspace.path, 'source');
    target = p.join(workspace.path, 'target');
    debugFastCopyFileFails = null;
    debugFastCopyReadProbe = null;
  });

  tearDown(() async {
    debugFastCopyFileFails = null;
    debugFastCopyReadProbe = null;
    await workspace.delete(recursive: true);
  });

  Future<void> seed(String parent, int files) async {
    for (var i = 0; i < files; i++) {
      final file = File(p.join(source, parent, '$i.bin'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes([i, 20, 30], flush: true);
    }
  }

  Future<List<String>> files(String root) async {
    final result = <String>[];
    await for (final entry
        in Directory(root).list(recursive: true, followLinks: false)) {
      if (entry is File) result.add(p.relative(entry.path, from: root));
    }
    return result..sort();
  }

  test('四个 worker 优先开始四个不同父目录，复制结构和字节保持一致', () async {
    for (final parent in ['a', 'b', 'c', 'd']) {
      await seed(parent, 5);
    }
    final started = <String>[];
    final fourStarted = Completer<void>();
    final release = Completer<void>();
    debugFastCopyFileFails = (rel) {
      started.add(rel);
      if (started.length == 4) fourStarted.complete();
      return false;
    };
    debugFastCopyReadProbe = (input, buffer, maxBytes) async {
      await release.future;
      return input.readInto(buffer, 0, maxBytes);
    };
    final running = runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        workerCount: 4,
        spreadDirectories: true);
    try {
      await fourStarted.future.timeout(const Duration(seconds: 5));
      expect(started.take(4).map(p.dirname).toSet(), {'a', 'b', 'c', 'd'});
    } finally {
      release.complete();
    }
    final result = await running;
    expect(result.isSuccess, isTrue, reason: result.failures.join('\n'));
    expect(result.files, 20);
    expect(result.bytes, 60);
    expect(await files(target), await files(source));
    for (final relative in await files(source)) {
      expect(await File(p.join(target, relative)).readAsBytes(),
          await File(p.join(source, relative)).readAsBytes());
    }
  });

  test('只剩单个父目录时仍能四个文件在飞，空闲 worker 不等待父目录释放', () async {
    await seed('a', 12);
    for (final parent in ['b', 'c', 'd']) {
      await seed(parent, 1);
    }
    var active = 0;
    var peak = 0;
    final fourActive = Completer<void>();
    final release = Completer<void>();
    debugFastCopyReadProbe = (input, buffer, maxBytes) async {
      if (p.basename(p.dirname(input.path)) != 'a') {
        return input.readInto(buffer, 0, maxBytes);
      }
      active++;
      if (active > peak) peak = active;
      if (active == 4 && !fourActive.isCompleted) fourActive.complete();
      try {
        await release.future;
        return await input.readInto(buffer, 0, maxBytes);
      } finally {
        active--;
      }
    };
    final running = runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        workerCount: 4,
        spreadDirectories: true);
    try {
      await fourActive.future.timeout(const Duration(seconds: 5));
      expect(peak, 4);
    } finally {
      release.complete();
    }
    expect((await running).isSuccess, isTrue);
  });

  test('失败文件归还父目录活跃计数，其余文件继续且不删除源', () async {
    await seed('a', 2);
    await seed('b', 2);
    for (final parent in ['c', 'd', 'e']) {
      await seed(parent, 1);
    }
    final started = <String>[];
    final firstWave = Completer<void>();
    final nextClaim = Completer<void>();
    final releaseB = Completer<void>();
    final releaseAll = Completer<void>();
    debugFastCopyFileFails = (rel) {
      started.add(rel);
      if (started.length == 5) firstWave.complete();
      if (started.length == 6) nextClaim.complete();
      return rel == p.join('a', '0.bin');
    };
    debugFastCopyReadProbe = (input, buffer, maxBytes) async {
      if (p.equals(input.path, p.join(source, 'b', '0.bin'))) {
        await releaseB.future;
      } else {
        await releaseAll.future;
      }
      return input.readInto(buffer, 0, maxBytes);
    };
    final running = runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        workerCount: 4,
        spreadDirectories: true);
    try {
      await firstWave.future.timeout(const Duration(seconds: 5));
      releaseB.complete();
      await nextClaim.future.timeout(const Duration(seconds: 5));
      expect(started[5], p.join('a', '1.bin'),
          reason: '失败的 a/0.bin 不能让 a 继续占着活跃计数');
    } finally {
      if (!releaseB.isCompleted) releaseB.complete();
      releaseAll.complete();
    }
    final result = await running;
    expect(result.isSuccess, isFalse);
    expect(result.failures, hasLength(1));
    expect(result.failedEntries, {'a'});
    expect(result.completedEntries, {'b', 'c', 'd', 'e'});
    expect(result.files, 6);
    expect(await files(source), hasLength(7));
    expect(await files(target), hasLength(6));
  });

  test('取消只等待在飞文件完成，不领取新文件且源全部保留', () async {
    for (final parent in ['a', 'b', 'c', 'd']) {
      await seed(parent, 4);
    }
    var stop = false;
    var started = 0;
    final fourStarted = Completer<void>();
    final release = Completer<void>();
    debugFastCopyFileFails = (_) {
      if (++started == 4) fourStarted.complete();
      return false;
    };
    debugFastCopyReadProbe = (input, buffer, maxBytes) async {
      await release.future;
      return input.readInto(buffer, 0, maxBytes);
    };
    final running = runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        workerCount: 4,
        spreadDirectories: true,
        shouldStop: () => stop);
    try {
      await fourStarted.future.timeout(const Duration(seconds: 5));
      stop = true;
    } finally {
      release.complete();
    }
    final result = await running;
    expect(result.cancelled, isTrue);
    expect(result.isSuccess, isFalse);
    expect(result.files, 4);
    expect(started, 4);
    expect(await files(source), hasLength(16));
    expect(await files(target), hasLength(4));
  });

  test('单 worker 开启分散开关仍维持原文件顺序', () async {
    await seed('a', 3);
    await seed('b', 3);
    final started = <String>[];
    debugFastCopyFileFails = (rel) {
      started.add(rel);
      return false;
    };
    final result = await runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        workerCount: 1,
        spreadDirectories: true);
    expect(result.isSuccess, isTrue);
    expect(result.directoriesSpread, isFalse,
        reason: '单 worker 实际队列保持 flat，不按请求开关猜测日志');
    expect(started, await files(source));
  });

  test('后台 isolate 接受分散开关并保持文件、空目录与最终进度', () async {
    await seed('a', 3);
    await seed('b', 3);
    await Directory(p.join(source, 'empty', 'nested')).create(recursive: true);
    final events = <FastCopyProgress>[];
    final result = await runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        workerCount: 4,
        onProgress: events.add);
    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(result.isSuccess, isTrue);
    expect(result.directoriesSpread, isTrue, reason: '后台生产默认必须采用 parent 队列');
    expect(await files(target), await files(source));
    expect(await Directory(p.join(target, 'empty', 'nested')).exists(), isTrue);
    expect(events.last.doneFiles, 6);
    expect(events.last.doneBytes, 18);
    for (var i = 1; i < events.length; i++) {
      expect(
          events[i].doneFiles, greaterThanOrEqualTo(events[i - 1].doneFiles));
      expect(
          events[i].doneBytes, greaterThanOrEqualTo(events[i - 1].doneBytes));
    }
  });

  test('诊断记录实际队列模式并在重置后清除', () async {
    await seed('a', 2);
    await seed('b', 2);
    final result = await runFastCopy(
        sourceRoot: source, targetRoot: target, spreadDirectories: false);
    expect(result.directoriesSpread, isFalse);
    final diagnostics = DownloadRenameDiagnostics()
      ..fastCopyUsed = true
      ..fastCopyDirectorySpread = result.directoriesSpread;
    expect(diagnostics.fastCopySuffix, contains('queue=flat'));
    diagnostics.fastCopyDirectorySpread = true;
    expect(diagnostics.fastCopySuffix, contains('queue=parent'));
    diagnostics.reset();
    expect(diagnostics.fastCopyDirectorySpread, isFalse);
    expect(diagnostics.fastCopySuffix, isEmpty);
  });
}
