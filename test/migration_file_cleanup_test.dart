import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/migration_file_cleanup.dart';

final class _RejectCallerCleanupIo extends IOOverrides {
  _RejectCallerCleanupIo(this.root);

  final String root;
  var attempts = 0;

  void _check(String path) {
    if (p.isWithin(root, path) || p.equals(root, path)) {
      attempts++;
      throw StateError('清理 IO 落在调用 isolate: $path');
    }
  }

  @override
  Directory createDirectory(String path) {
    _check(path);
    return super.createDirectory(path);
  }

  @override
  File createFile(String path) {
    _check(path);
    return super.createFile(path);
  }
}

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_cleanup_worker_');
  });

  tearDown(() async {
    await workspace.delete(recursive: true);
  });

  test('删除实际文件并保留单调的最终累计数；同一 worker 连续复用', () async {
    final firstRoot = Directory(p.join(workspace.path, 'first'));
    await Directory(p.join(firstRoot.path, 'empty', 'nested'))
        .create(recursive: true);
    for (var i = 0; i < 20; i++) {
      final file = File(p.join(firstRoot.path, 'pages', '$i.bin'));
      await file.parent.create(recursive: true);
      await file.writeAsBytes(<int>[i]);
    }
    final second = File(p.join(workspace.path, 'second.bin'));
    await second.writeAsBytes(<int>[42]);
    final worker = await MigrationFileCleanupWorker.start();
    try {
      final frames = <int>[];
      expect(
        await worker.delete(
          path: firstRoot.path,
          isDirectory: true,
          expectedFileCount: 20,
          onProgress: frames.add,
        ),
        20,
      );
      expect(frames.last, 20);
      expect(frames, orderedEquals(frames.toList()..sort()));
      expect(frames.length, lessThan(20));
      expect(await firstRoot.exists(), isFalse);

      final nextFrames = <int>[];
      expect(
        await worker.delete(
          path: second.path,
          isDirectory: false,
          expectedFileCount: 1,
          onProgress: nextFrames.add,
        ),
        1,
      );
      expect(nextFrames.last, 1);
      expect(await second.exists(), isFalse);
    } finally {
      await worker.close();
    }
  });

  test('文件数不匹配时不执行任何 unlink', () async {
    final root = Directory(p.join(workspace.path, 'source'));
    final first = File(p.join(root.path, 'one'));
    final extra = File(p.join(root.path, 'extra'));
    await root.create();
    await first.writeAsBytes(<int>[1]);
    await extra.writeAsBytes(<int>[2]);
    final frames = <int>[];
    final worker = await MigrationFileCleanupWorker.start();
    try {
      await expectLater(
        worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 1,
          onProgress: frames.add,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(frames.last, 0);
      expect(await first.exists(), isTrue);
      expect(await extra.exists(), isTrue);
    } finally {
      await worker.close();
    }
  });

  test('目录包含链接时拒绝清理，原文件保持不变', () async {
    final root = Directory(p.join(workspace.path, 'linked'));
    await root.create();
    final source = File(p.join(root.path, 'source.bin'));
    await source.writeAsBytes(<int>[1]);
    final link = Link(p.join(root.path, 'alias.bin'));
    try {
      await link.create(source.path);
    } on FileSystemException {
      // Windows installations without symlink privileges cannot create this fixture.
      return;
    }
    final worker = await MigrationFileCleanupWorker.start();
    try {
      await expectLater(
        worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 1,
          onProgress: (_) {},
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await source.exists(), isTrue);
      expect(await link.exists(), isTrue);
    } finally {
      await worker.close();
    }
  });

  test('后台遍历及删除不经过调用 isolate 的 IOOverrides', () async {
    final root = Directory(p.join(workspace.path, 'source'));
    await root.create();
    for (var i = 0; i < 200; i++) {
      await File(p.join(root.path, '$i.bin')).writeAsBytes(<int>[i % 256]);
    }
    final worker = await MigrationFileCleanupWorker.start();
    final override = _RejectCallerCleanupIo(root.path);
    var ticks = 0;
    final timer =
        Timer.periodic(const Duration(milliseconds: 1), (_) => ticks++);
    final frames = <int>[];
    try {
      final result = await IOOverrides.runWithIOOverrides(
        () => worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 200,
          onProgress: frames.add,
        ),
        override,
      );
      expect(result, 200);
      expect(frames.last, 200);
      expect(override.attempts, 0);
      expect(ticks, greaterThan(0));
    } finally {
      timer.cancel();
      await worker.close();
    }
    expect(await root.exists(), isFalse);
  });

  test('空目录清理的最终计数是零', () async {
    final root = Directory(p.join(workspace.path, 'empty'));
    await Directory(p.join(root.path, 'nested')).create(recursive: true);
    final worker = await MigrationFileCleanupWorker.start();
    final frames = <int>[];
    try {
      expect(
        await worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 0,
          onProgress: frames.add,
        ),
        0,
      );
      expect(frames, <int>[0]);
      expect(await root.exists(), isFalse);
    } finally {
      await worker.close();
    }
  });

  test('零间隔测试模式每次成功 unlink 都回报真实计数', () async {
    final root = Directory(p.join(workspace.path, 'each-file'));
    await root.create();
    for (var i = 0; i < 3; i++) {
      await File(p.join(root.path, '$i.bin')).writeAsBytes(<int>[i]);
    }
    final worker = await MigrationFileCleanupWorker.start(
      progressInterval: Duration.zero,
    );
    final frames = <int>[];
    try {
      expect(
        await worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 3,
          onProgress: frames.add,
        ),
        3,
      );
      expect(frames, <int>[1, 2, 3]);
    } finally {
      await worker.close();
    }
  });

  test('Pixiv 快照清理发现新增内容时在删除前停止', () async {
    final root = Directory(p.join(workspace.path, 'pixiv-guard'));
    await root.create();
    final expected = File(p.join(root.path, 'expected.bin'));
    final extra = File(p.join(root.path, 'extra.bin'));
    await expected.writeAsBytes(<int>[1, 2, 3]);
    await extra.writeAsBytes(<int>[9]);
    final snapshot = <String, dynamic>{
      'directory': true,
      'directories': <String>[],
      'files': <String, dynamic>{
        'expected.bin': <String, Object?>{
          'size': 3,
          'sha256': sha256.convert(<int>[1, 2, 3]).toString(),
        },
      },
    };
    final frames = <int>[];
    final worker = await MigrationFileCleanupWorker.start(
      progressInterval: Duration.zero,
    );
    try {
      await expectLater(
        worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 1,
          expectedSnapshot: snapshot,
          onProgress: frames.add,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(frames, <int>[0], reason: '快照预检失败前不得删除任何文件');
      expect(await expected.exists(), isTrue);
      expect(await extra.exists(), isTrue);
    } finally {
      await worker.close();
    }
  });

  test('Pixiv 快照清理续跑允许旧文件已缺失，进度只统计本轮实际删除', () async {
    final root = Directory(p.join(workspace.path, 'pixiv-resume'));
    await root.create();
    final second = File(p.join(root.path, 'second.bin'));
    final third = File(p.join(root.path, 'third.bin'));
    await second.writeAsBytes(<int>[2]);
    await third.writeAsBytes(<int>[3]);
    String digest(int value) => sha256.convert(<int>[value]).toString();
    final snapshot = <String, dynamic>{
      'directory': true,
      'directories': <String>[],
      'files': <String, dynamic>{
        'already-gone.bin': <String, Object?>{
          'size': 1,
          'sha256': digest(1),
        },
        'second.bin': <String, Object?>{'size': 1, 'sha256': digest(2)},
        'third.bin': <String, Object?>{'size': 1, 'sha256': digest(3)},
      },
    };
    final frames = <int>[];
    final worker = await MigrationFileCleanupWorker.start(
      progressInterval: Duration.zero,
    );
    try {
      expect(
        await worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 3,
          expectedSnapshot: snapshot,
          onProgress: frames.add,
        ),
        2,
      );
      expect(frames, <int>[1, 2], reason: '断点前已缺失的文件不能冒充本轮 unlink 进度');
      expect(await root.exists(), isFalse);
    } finally {
      await worker.close();
    }
  });

  test('Pixiv 快照清理拒绝越出源根的损坏路径', () async {
    final root = Directory(p.join(workspace.path, 'pixiv-boundary'));
    await root.create();
    final outside = File(p.join(workspace.path, 'outside.bin'));
    await outside.writeAsBytes(<int>[7]);
    final snapshot = <String, dynamic>{
      'directory': true,
      'directories': <String>[],
      'files': <String, dynamic>{
        '..${p.separator}outside.bin': <String, Object?>{
          'size': 1,
          'sha256': sha256.convert(<int>[7]).toString(),
        },
      },
    };
    final worker = await MigrationFileCleanupWorker.start();
    try {
      await expectLater(
        worker.delete(
          path: root.path,
          isDirectory: true,
          expectedFileCount: 1,
          expectedSnapshot: snapshot,
          onProgress: (_) {},
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(await outside.readAsBytes(), <int>[7]);
    } finally {
      await worker.close();
    }
  });

  test('worker 意外退出后拒绝新任务，close 可重复调用且不挂起', () async {
    final worker = await MigrationFileCleanupWorker.start();
    await worker.debugTerminateForTest().timeout(const Duration(seconds: 2));
    await expectLater(
      worker
          .delete(
            path: p.join(workspace.path, 'unused'),
            isDirectory: false,
            expectedFileCount: 1,
            onProgress: (_) {},
          )
          .timeout(const Duration(seconds: 2)),
      throwsA(isA<StateError>()),
    );
    await worker.close().timeout(const Duration(seconds: 2));
    await worker.close().timeout(const Duration(seconds: 2));
  });

  test('格式损坏的 error 回复会结束在飞请求并允许回收 worker', () async {
    final worker = await MigrationFileCleanupWorker.start();
    final result = worker.delete(
      path: p.join(workspace.path, 'unused'),
      isDirectory: false,
      expectedFileCount: 1,
      onProgress: (_) {},
    );
    worker.debugInjectMalformedErrorForTest();
    await expectLater(
      result.timeout(const Duration(seconds: 2)),
      throwsA(isA<StateError>()),
    );
    await worker.close().timeout(const Duration(seconds: 2));
  });
}
