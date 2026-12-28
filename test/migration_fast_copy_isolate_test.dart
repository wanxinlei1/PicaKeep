import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/migration_fast_copy.dart';

/// 只拦调用 isolate。后台扫描、mkdir 和 File.open 不得落回这里。
final class _RejectCallerCopyIo extends IOOverrides {
  _RejectCallerCopyIo(this.workspace);

  final String workspace;
  var attempts = 0;

  void _check(String path) {
    if (p.isWithin(workspace, path)) {
      attempts++;
      throw StateError('复制 IO 落在调用 isolate: $path');
    }
  }

  @override
  File createFile(String path) {
    _check(path);
    return super.createFile(path);
  }

  @override
  Directory createDirectory(String path) {
    _check(path);
    return super.createDirectory(path);
  }
}

void main() {
  late Directory workspace;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_copy_isolate_');
    debugFastCopyExecutionModeOverride = null;
    debugFastCopyLastExecutionMode = null;
    debugFastCopyFileFails = null;
    debugFastCopyReadProbe = null;
    debugTrackFileCopyInFlight = false;
  });

  tearDown(() async {
    debugFastCopyExecutionModeOverride = null;
    debugFastCopyFileFails = null;
    debugFastCopyReadProbe = null;
    debugTrackFileCopyInFlight = false;
    await workspace.delete(recursive: true);
  });

  Future<File> write(String root, String relative, List<int> bytes) async {
    final file = File(p.join(root, relative));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    return file;
  }

  test('默认生产路径使用后台 isolate，并保留结构与内容', () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    await write(source, p.join('comic', 'one.bin'), <int>[1, 2, 3]);
    await write(source, 'zero.bin', <int>[]);
    await Directory(p.join(source, 'empty', 'nested')).create(recursive: true);
    final frames = <FastCopyProgress>[];

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      onProgress: frames.add,
    );

    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(debugFastCopyLastExecutionMode, result.executionMode);
    expect(result.isSuccess, isTrue);
    expect(result.files, 2);
    expect(result.bytes, 3);
    expect(result.completedEntries, <String>{'comic', 'zero.bin', 'empty'});
    expect(await File(p.join(target, 'comic', 'one.bin')).readAsBytes(),
        <int>[1, 2, 3]);
    expect(await Directory(p.join(target, 'empty', 'nested')).exists(), isTrue);
    expect(frames.last.doneFiles, result.totalFiles);
    expect(frames.last.doneBytes, result.totalBytes);
  });

  test('扫描、建目录和读写均不使用调用 isolate 的 IOOverrides', () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    await write(
        source, p.join('nested', 'one.bin'), Uint8List(2 * 1024 * 1024));
    final override = _RejectCallerCopyIo(workspace.path);
    var uiTicks = 0;
    final timer = Timer.periodic(const Duration(milliseconds: 1), (_) {
      uiTicks++;
    });
    final FastCopyResult result;
    try {
      result = await IOOverrides.runWithIOOverrides(
        () => runFastCopy(
          sourceRoot: source,
          targetRoot: target,
          executionMode: FastCopyExecutionMode.backgroundIsolate,
        ),
        override,
      );
    } finally {
      timer.cancel();
    }

    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(result.isSuccess, isTrue);
    expect(override.attempts, 0);
    expect(uiTicks, greaterThan(0), reason: '调用 isolate 的事件循环仍应推进');
    expect(await File(p.join(target, 'nested', 'one.bin')).length(),
        2 * 1024 * 1024);
  });

  test('knownTree 单包复用；文件失败仍返回准确顶层条目结果', () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    final good = await write(source, p.join('A', 'good.bin'), <int>[7, 8]);
    await write(source, p.join('unlisted', 'skip.bin'), <int>[9]);
    final empty = p.join(source, 'empty');
    await Directory(empty).create();

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      knownTree: FastCopyKnownTree(
        fileSizes: <String, int>{
          good.path: 2,
          p.join(source, 'B', 'missing.bin'): 4,
        },
        directories: <String>[p.join(source, 'A'), p.join(source, 'B'), empty],
      ),
    );

    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(result.planReused, isTrue);
    expect(result.isSuccess, isFalse);
    expect(result.files, 1);
    expect(result.totalFiles, 2);
    expect(result.bytes, 2);
    expect(result.totalBytes, 6);
    expect(result.completedEntries, <String>{'A', 'empty'});
    expect(result.failedEntries, <String>{'B'});
    expect(result.failures.single, contains('missing.bin'));
    expect(await Directory(p.join(target, 'unlisted')).exists(), isFalse);
    expect(await good.exists(), isTrue);
  });

  test('控制消息取消：等待在飞文件关闭后返回，保留源且停止取新文件', () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    const largeBytes = 16 * 1024 * 1024;
    await write(source, p.join('comic', '000.bin'), Uint8List(largeBytes));
    for (var i = 1; i <= 12; i++) {
      await write(source, p.join('comic', '$i.bin'), <int>[i]);
    }
    var stop = false;
    var receivedInFlightFrame = false;
    final frames = <FastCopyProgress>[];

    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      workerCount: 1,
      shouldStop: () => stop,
      onProgress: (frame) {
        frames.add(frame);
        if (!frame.isFileComplete && frame.currentFileBytes > 0) {
          receivedInFlightFrame = true;
          stop = true;
        }
      },
    );

    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(receivedInFlightFrame, isTrue);
    expect(result.cancelled, isTrue);
    expect(result.isSuccess, isFalse);
    expect(result.files, 1, reason: '当前文件完成并关闭，后续文件不能再出队');
    expect(result.completedEntries, isEmpty);
    expect(result.failures, isEmpty);
    expect(frames.last.doneBytes, largeBytes);
    final copied = File(p.join(target, 'comic', '000.bin'));
    expect(await copied.length(), largeBytes);
    // Windows 下立即重命名/删除能同时验证返回前读写句柄均已关闭。
    await copied.rename('${copied.path}.closed');
    await File('${copied.path}.closed').delete();
    expect(await File(p.join(source, 'comic', '000.bin')).length(), largeBytes);
    expect(await File(p.join(source, 'comic', '12.bin')).exists(), isTrue);
    expect(await File(p.join(target, 'comic', '12.bin')).exists(), isFalse);
  });

  test('默认 50ms 合并消息，终帧包含全部小文件和空树的精确值', () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    for (var i = 0; i < 80; i++) {
      await write(source, p.join('comic', '$i.bin'), <int>[i]);
    }
    final frames = <FastCopyProgress>[];
    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: target,
      onProgress: frames.add,
    );
    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(result.isSuccess, isTrue);
    expect(frames.length, lessThan(80));
    expect(frames.last.doneFiles, 80);
    expect(frames.last.doneBytes, 80);
    expect(frames.last.isFileComplete, isTrue);
    for (var i = 1; i < frames.length; i++) {
      expect(
          frames[i].doneFiles, greaterThanOrEqualTo(frames[i - 1].doneFiles));
      expect(
          frames[i].doneBytes, greaterThanOrEqualTo(frames[i - 1].doneBytes));
    }

    final empty = p.join(workspace.path, 'empty');
    await Directory(empty).create();
    final emptyFrames = <FastCopyProgress>[];
    final emptyResult = await runFastCopy(
      sourceRoot: empty,
      targetRoot: p.join(workspace.path, 'emptyTarget'),
      onProgress: emptyFrames.add,
    );
    expect(emptyResult.isSuccess, isTrue);
    expect(emptyFrames.single.doneFiles, 0);
    expect(emptyFrames.single.totalBytes, 0);
  });

  test('后台扫描错误保留 FileSystemException 类型并正常回收端口', () async {
    await expectLater(
      runFastCopy(
        sourceRoot: p.join(workspace.path, 'missing'),
        targetRoot: p.join(workspace.path, 'target'),
      ),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('启动前已取消不扫描、不建目标，仍返回终帧', () async {
    final target = p.join(workspace.path, 'target');
    final frames = <FastCopyProgress>[];
    final result = await runFastCopy(
      // 如果误入扫描会抛异常；已取消时不能访问源树。
      sourceRoot: p.join(workspace.path, 'missingSource'),
      targetRoot: target,
      shouldStop: () => true,
      onProgress: frames.add,
    );

    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(result.cancelled, isTrue);
    expect(result.files, 0);
    expect(result.completedEntries, isEmpty);
    expect(await Directory(target).exists(), isFalse);
    expect(frames.single.doneFiles, 0);
  });

  test('调用侧进度抛错也先等待后台 IO 收口，再传播原错误', () async {
    final source = p.join(workspace.path, 'source');
    final target = p.join(workspace.path, 'target');
    const size = 8 * 1024 * 1024;
    await write(source, '000.bin', Uint8List(size));
    await write(source, '999.bin', <int>[1]);
    var called = false;

    await expectLater(
      runFastCopy(
        sourceRoot: source,
        targetRoot: target,
        workerCount: 1,
        onProgress: (_) {
          called = true;
          throw StateError('caller callback failed');
        },
      ),
      throwsA(isA<StateError>().having(
        (error) => error.message,
        'message',
        'caller callback failed',
      )),
    );

    expect(called, isTrue);
    final copied = File(p.join(target, '000.bin'));
    expect(await copied.length(), size);
    await copied.rename('${copied.path}.closed');
    expect(await File(p.join(target, '999.bin')).exists(), isFalse);
    expect(await File(p.join(source, '000.bin')).length(), size);
  });

  test('旧入口传 interval=0 也保持后台执行及至少 50ms 合并', () async {
    final source = p.join(workspace.path, 'source');
    for (var i = 0; i < 40; i++) {
      await write(source, p.join('comic', '$i.bin'), <int>[i]);
    }
    final frames = <FastCopyProgress>[];
    final result = await runFastCopy(
      sourceRoot: source,
      targetRoot: p.join(workspace.path, 'target'),
      progressIntervalMs: 0,
      onProgress: frames.add,
    );

    expect(result.executionMode, FastCopyExecutionMode.backgroundIsolate);
    expect(result.isSuccess, isTrue);
    expect(frames.length, lessThan(40));
    expect(frames.last.doneFiles, 40);
  });

  test('本地闭包 seam 明确报告本地模式，不能假装覆盖后台模式', () async {
    final source = p.join(workspace.path, 'source');
    await write(source, 'one.bin', <int>[1]);
    var reads = 0;
    debugFastCopyReadProbe = (input, buffer, maxBytes) {
      reads++;
      return input.readInto(buffer, 0, maxBytes);
    };

    final local = await runFastCopy(
      sourceRoot: source,
      targetRoot: p.join(workspace.path, 'local'),
      executionMode: FastCopyExecutionMode.currentIsolate,
    );
    expect(local.isSuccess, isTrue);
    expect(local.executionMode, FastCopyExecutionMode.currentIsolate);
    expect(reads, 1);

    await expectLater(
      runFastCopy(
        sourceRoot: source,
        targetRoot: p.join(workspace.path, 'invalidBackground'),
        executionMode: FastCopyExecutionMode.backgroundIsolate,
      ),
      throwsStateError,
    );
  });
}
