/// Background, snapshot-aware Pixiv library copier.
///
/// This is deliberately a small filesystem primitive.  It does not know about
/// Pixiv journals, database rows, or publishing a staging directory.  The
/// caller keeps those concerns in [PixivLibrary] and uses this worker for the
/// expensive copy part only.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'copy_kernel.dart';

/// Progress from one snapshot copy.
///
/// [processed] and [total] are the byte counters for the complete snapshot.
/// [current] and [currentTotal] are the counters for [file].  The file
/// counters are actual bytes written, not a precomputed item count.
typedef PixivSnapshotCopyProgress = void Function(
  int processed,
  int total,
  String file,
  int current,
  int currentTotal,
  int completedFiles,
  int totalFiles,
);

/// Copies [snapshot] from [from] to [to] in a dedicated isolate.
///
/// The returned map has the same shape as a Pixiv snapshot. Size-only
/// snapshots use the shared TwinTrack copy kernel and do not hash file data.
/// Legacy snapshots containing digests retain digest verification so an
/// interrupted migration can resume with its original safety contract.
///
/// [workerCount] controls file-level concurrency in the background isolate.
Future<Map<String, Object?>> copyPixivSnapshotInBackground(
  String from,
  String to,
  Map<String, dynamic> snapshot, {
  PixivSnapshotCopyProgress? onProgress,
  int workerCount = 4,
  bool reportEveryFileCompletion = true,
}) async {
  if (workerCount < 1) throw ArgumentError.value(workerCount, 'workerCount');
  // IOOverrides are used by the existing filesystem tests.  An override often
  // contains non-sendable closures, so keep those runs in the current isolate.
  if (IOOverrides.current != null) {
    return _copySnapshotHere(
      from,
      to,
      snapshot,
      workerCount: workerCount,
      reportEveryFileCompletion: reportEveryFileCompletion,
      onProgress: onProgress,
    );
  }
  final replies = ReceivePort();
  final result = Completer<Map<String, Object?>>();
  result.future.ignore();
  Isolate? isolate;

  void completeError(Object error, [StackTrace? stack]) {
    if (result.isCompleted) return;
    result.completeError(error, stack ?? StackTrace.current);
  }

  final subscription = replies.listen((dynamic message) {
    if (message == null) {
      completeError(StateError('Pixiv 快照复制 worker 意外退出'));
      return;
    }
    if (message is! List || message.isEmpty) return;
    if (message.length == 2 && message[0] is String && message[1] is String) {
      completeError(RemoteError('${message[0]}', '${message[1]}'));
      return;
    }
    switch (message[0]) {
      case 'progress':
        if (message.length != 8 || onProgress == null) return;
        try {
          onProgress(
            message[1] as int,
            message[2] as int,
            message[3] as String,
            message[4] as int,
            message[5] as int,
            message[6] as int,
            message[7] as int,
          );
        } catch (error, stack) {
          // A UI callback must not take down the copy isolate.  The caller
          // still receives the callback exception after the isolate exits.
          completeError(error, stack);
        }
      case 'done':
        if (!result.isCompleted && message.length == 2 && message[1] is Map) {
          result.complete(Map<String, Object?>.from(message[1] as Map));
        }
      case 'error':
        if (message.length == 3) {
          completeError(
            StateError(message[1].toString()),
            StackTrace.fromString(message[2].toString()),
          );
        }
      case 'exit':
        if (!result.isCompleted) {
          completeError(StateError('Pixiv 快照复制 worker 意外退出'));
        }
    }
  });

  try {
    isolate = await Isolate.spawn<_PixivCopyRequest>(
      _pixivCopyIsolateMain,
      _PixivCopyRequest(
        reply: replies.sendPort,
        source: from,
        to: to,
        snapshot: snapshot,
        workerCount: workerCount,
        reportEveryFileCompletion: reportEveryFileCompletion,
        reportProgress: onProgress != null,
      ),
      debugName: 'picakeep-pixiv-snapshot-copy',
      onError: replies.sendPort,
      onExit: replies.sendPort,
      errorsAreFatal: true,
    );
    return await result.future;
  } finally {
    isolate?.kill(priority: Isolate.immediate);
    await subscription.cancel();
    replies.close();
  }
}

class _PixivCopyRequest {
  const _PixivCopyRequest({
    required this.reply,
    required this.source,
    required this.to,
    required this.snapshot,
    required this.workerCount,
    required this.reportEveryFileCompletion,
    required this.reportProgress,
  });

  final SendPort reply;
  final String source;
  final String to;
  final Map<String, dynamic> snapshot;
  final int workerCount;
  final bool reportEveryFileCompletion;
  final bool reportProgress;
}

Future<void> _pixivCopyIsolateMain(_PixivCopyRequest request) async {
  try {
    final written = await _copySnapshotHere(
      request.source,
      request.to,
      request.snapshot,
      workerCount: request.workerCount,
      reportEveryFileCompletion: request.reportEveryFileCompletion,
      onProgress: request.reportProgress
          ? (processed, total, file, current, currentTotal, completed, files) {
              request.reply.send(<Object?>[
                'progress',
                processed,
                total,
                file,
                current,
                currentTotal,
                completed,
                files,
              ]);
            }
          : null,
    );
    request.reply.send(<Object?>['done', written]);
  } catch (error, stack) {
    request.reply.send(<Object?>['error', error.toString(), stack.toString()]);
  }
}

typedef _LocalPixivCopyProgress = void Function(
  int processed,
  int total,
  String file,
  int current,
  int currentTotal,
  int completedFiles,
  int totalFiles,
);

Future<Map<String, Object?>> _copySnapshotHere(
  String sourceRoot,
  String targetRoot,
  Map<String, dynamic> snapshot, {
  required int workerCount,
  required bool reportEveryFileCompletion,
  _LocalPixivCopyProgress? onProgress,
}) async {
  final source = _absoluteRoot(sourceRoot);
  final target = _absoluteRoot(targetRoot);
  final directory = snapshot['directory'] == true;
  final filesValue = snapshot['files'];
  if (filesValue is! Map) throw StateError('Pixiv 快照文件清单无效');
  final files = <_PixivSnapshotFile>[];
  var total = 0;
  for (final entry in filesValue.entries) {
    if (entry.key is! String || entry.value is! Map) {
      throw StateError('Pixiv 快照文件清单无效');
    }
    final expected = Map<String, dynamic>.from(entry.value as Map);
    final size = (expected['size'] as num?)?.toInt();
    final digestValue = expected['sha256'];
    final digest =
        digestValue is String && digestValue.isNotEmpty ? digestValue : null;
    if (size == null || size < 0) {
      throw StateError('Pixiv 快照文件校验信息无效：${entry.key}');
    }
    _snapshotPath(source, entry.key as String);
    _snapshotPath(target, entry.key as String);
    files.add(_PixivSnapshotFile(entry.key as String, size, digest));
    total += size;
  }
  if (files.isEmpty) throw StateError('Pixiv 快照内容为空');

  final directories = <String>[];
  if (directory) await Directory(target).create(recursive: true);
  final directoryValue = snapshot['directories'];
  if (directoryValue is List) {
    for (final value in directoryValue) {
      if (value is! String) throw StateError('Pixiv 快照目录清单无效');
      final path = _snapshotPath(target, value);
      await Directory(path).create(recursive: true);
      directories.add(value);
    }
  }
  directories.sort();

  var next = 0;
  var processed = 0;
  var completed = 0;
  final written = <String, Object?>{};
  final totalFiles = files.length;
  final stopwatch = Stopwatch()..start();
  var lastReportUs = -50000;

  void report(
    String file,
    int current,
    int currentTotal, {
    bool force = false,
  }) {
    if (onProgress == null) return;
    final now = stopwatch.elapsedMicroseconds;
    if (!force && now - lastReportUs < 50000) return;
    lastReportUs = now;
    onProgress(
      processed,
      total,
      file,
      current,
      currentTotal,
      completed,
      totalFiles,
    );
  }

  Future<void> runWorker() async {
    while (true) {
      if (next >= files.length) return;
      final item = files[next++];
      var current = 0;
      final sourcePath = _snapshotPath(source, item.name);
      final targetPath = _snapshotPath(target, item.name);
      await File(targetPath).parent.create(recursive: true);
      final actual = item.sha256 == null
          ? await _copyOneWithKernel(
              sourcePath,
              targetPath,
              expectedSize: item.size,
              onChunk: (count) {
                current += count;
                processed += count;
                report(item.name, current, item.size);
              },
            )
          : await _copyOneWithDigest(
              sourcePath,
              targetPath,
              onChunk: (count) {
                current += count;
                processed += count;
                report(item.name, current, item.size);
              },
            );
      if (actual.size != item.size ||
          (item.sha256 != null && actual.sha256 != item.sha256)) {
        throw StateError('源内容变化，停止复制：${item.name}');
      }
      completed++;
      written[item.name] = <String, Object?>{
        'size': actual.size,
        if (actual.sha256 != null) 'sha256': actual.sha256,
      };
      report(
        item.name,
        current,
        item.size,
        force: reportEveryFileCompletion,
      );
    }
  }

  final count = workerCount.clamp(1, files.length).toInt();
  await Future.wait(List<Future<void>>.generate(count, (_) => runWorker()));
  final lastFile = files.last;
  report(lastFile.name, lastFile.size, lastFile.size, force: true);
  return <String, Object?>{
    'directory': directory,
    'files': written,
    'directories': directories,
  };
}

class _PixivSnapshotFile {
  const _PixivSnapshotFile(this.name, this.size, this.sha256);
  final String name;
  final int size;
  final String? sha256;
}

Future<({int size, String? sha256})> _copyOneWithKernel(
  String source,
  String target, {
  required int expectedSize,
  void Function(int count)? onChunk,
}) async {
  final outcome = await copyFileTo(
    File(source),
    target,
    knownSize: expectedSize,
    readToEof: true,
    onBytes: onChunk,
  );
  final failure = outcome.failureReason;
  if (failure != null) {
    throw FileSystemException(failure, target);
  }
  return (size: outcome.writtenBytes, sha256: null);
}

Future<({int size, String? sha256})> _copyOneWithDigest(
  String source,
  String target, {
  void Function(int count)? onChunk,
}) async {
  final input = await File(source).open();
  final output = await File(target).open(mode: FileMode.write);
  final buffer = Uint8List(512 * 1024);
  final sink = _DigestSink();
  final hasher = sha256.startChunkedConversion(sink);
  var size = 0;
  Object? failure;
  StackTrace? failureStack;
  try {
    while (true) {
      final count = await input.readInto(buffer);
      if (count == 0) break;
      await output.writeFrom(buffer, 0, count);
      final chunk = Uint8List.sublistView(buffer, 0, count);
      hasher.add(chunk);
      size += count;
      onChunk?.call(count);
    }
    await output.flush();
  } catch (error, stack) {
    failure = error;
    failureStack = stack;
  } finally {
    try {
      await input.close();
    } catch (error, stack) {
      failure ??= error;
      failureStack ??= stack;
    }
    try {
      await output.close();
    } catch (error, stack) {
      failure ??= error;
      failureStack ??= stack;
    }
    try {
      hasher.close();
    } catch (error, stack) {
      failure ??= error;
      failureStack ??= stack;
    }
  }
  final error = failure;
  if (error != null) Error.throwWithStackTrace(error, failureStack!);
  final digest = sink._value;
  if (digest == null) throw StateError('复制后未生成文件摘要');
  return (size: size, sha256: digest.toString());
}

String _absoluteRoot(String value) => p.normalize(p.absolute(value));

String _snapshotPath(String root, String relative) {
  if (p.isAbsolute(relative) || relative.contains('\x00')) {
    throw StateError('文件快照包含越界路径，停止操作');
  }
  final normalizedRoot = _absoluteRoot(root);
  final path = p.normalize(p.join(normalizedRoot, relative));
  if (!p.equals(path, normalizedRoot) && !p.isWithin(normalizedRoot, path)) {
    throw StateError('文件快照包含越界路径，停止操作');
  }
  return path;
}

class _DigestSink implements Sink<Digest> {
  Digest? _value;

  Digest get value => _value!;

  @override
  void add(Digest data) => _value = data;

  @override
  void close() {}
}
