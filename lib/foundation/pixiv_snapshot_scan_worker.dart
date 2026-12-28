import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

typedef PixivSnapshotScanProgress = void Function(
  int scannedFiles,
  String currentFile,
);

Future<Map<String, Object?>> scanPixivSnapshotInBackground(
  String path, {
  PixivSnapshotScanProgress? onProgress,
  bool includeDigest = true,
}) async {
  if (IOOverrides.current != null) {
    return _scanPixivSnapshot(
      path,
      onProgress: onProgress,
      includeDigest: includeDigest,
    );
  }
  final replies = ReceivePort();
  final finished = Completer<Map<String, Object?>>();
  Object? callbackError;
  StackTrace? callbackStack;
  late final StreamSubscription<dynamic> subscription;
  subscription = replies.listen((message) {
    if (finished.isCompleted) return;
    if (message is List && message.length == 3 && message[0] == 'progress') {
      if (callbackError == null) {
        try {
          onProgress?.call(message[1] as int, message[2] as String);
        } catch (error, stack) {
          callbackError = error;
          callbackStack = stack;
        }
      }
    } else if (message is List && message.length == 2 && message[0] == 'done') {
      finished.complete(Map<String, Object?>.from(message[1] as Map));
    } else if (message is List &&
        message.length == 3 &&
        message[0] == 'error') {
      finished.completeError(
        RemoteError(message[1] as String, message[2] as String),
      );
    } else if (message == null) {
      finished.completeError(StateError('Pixiv 快照扫描 worker 意外退出'));
    }
  });
  try {
    await Isolate.spawn<(SendPort, String, bool)>(
      _pixivSnapshotScanMain,
      (replies.sendPort, path, includeDigest),
      debugName: 'picakeep-pixiv-snapshot-scan',
      onError: replies.sendPort,
      onExit: replies.sendPort,
      errorsAreFatal: true,
    );
    final result = await finished.future;
    if (callbackError != null) {
      Error.throwWithStackTrace(callbackError!, callbackStack!);
    }
    return result;
  } finally {
    await subscription.cancel();
    replies.close();
  }
}

Future<void> _pixivSnapshotScanMain((SendPort, String, bool) request) async {
  final (reply, path, includeDigest) = request;
  try {
    final clock = Stopwatch()..start();
    var lastReportUs = -50000;
    var lastCount = 0;
    var lastCurrent = '';
    final result = await _scanPixivSnapshot(
      path,
      includeDigest: includeDigest,
      onProgress: (count, current) {
        lastCount = count;
        lastCurrent = current;
        final now = clock.elapsedMicroseconds;
        if (now - lastReportUs >= 50000) {
          lastReportUs = now;
          reply.send(<Object>['progress', count, current]);
        }
      },
    );
    if (lastCount > 0) {
      reply.send(<Object>['progress', lastCount, lastCurrent]);
    }
    reply.send(<Object>['done', result]);
  } catch (error, stack) {
    reply.send(<Object>['error', error.toString(), stack.toString()]);
  }
}

Future<Map<String, Object?>> _scanPixivSnapshot(
  String path, {
  PixivSnapshotScanProgress? onProgress,
  required bool includeDigest,
}) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.link ||
      type == FileSystemEntityType.notFound) {
    throw StateError('源文件不存在或为链接');
  }
  final files = <String, Object?>{};
  final directories = <String>[];
  var scanned = 0;

  Future<void> add(String name, File file) async {
    final stat = await file.stat();
    final metadata = <String, Object?>{'size': stat.size};
    if (includeDigest) {
      metadata['sha256'] =
          (await sha256.bind(file.openRead()).first).toString();
    }
    files[name] = metadata;
    onProgress?.call(++scanned, name);
  }

  if (type == FileSystemEntityType.file) {
    await add('', File(path));
  } else {
    await for (final entity
        in Directory(path).list(recursive: true, followLinks: false)) {
      if (entity is Link) {
        throw StateError('作品内包含链接，不能安全复制');
      }
      if (entity is File) {
        await add(p.relative(entity.path, from: path), entity);
      } else if (entity is Directory) {
        directories.add(p.relative(entity.path, from: path));
      }
    }
  }
  if (files.isEmpty) throw StateError('作品内容为空');
  return <String, Object?>{
    'directory': type == FileSystemEntityType.directory,
    'files': files,
    'directories': directories..sort(),
  };
}
