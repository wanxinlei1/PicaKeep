import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// Reuses one isolate for a lane of verified source-tree deletions.
///
/// The caller authorizes one top-level tree at a time after its independent
/// copy verification. Progress counts only successful file unlinks. A tree is
/// always finished (or fails) before the next request starts.
final class MigrationFileCleanupWorker {
  MigrationFileCleanupWorker._(this._replies, this._progressIntervalUs) {
    _subscription = _replies.listen(_onMessage);
    _ready.future.ignore();
    _closed.future.ignore();
  }

  final ReceivePort _replies;
  final int _progressIntervalUs;
  late final StreamSubscription<dynamic> _subscription;
  final Completer<SendPort> _ready = Completer<SendPort>();
  final Completer<void> _closed = Completer<void>();
  Isolate? _isolate;
  SendPort? _commands;
  Completer<int>? _pending;
  void Function(int)? _onProgress;
  Object? _callbackError;
  StackTrace? _callbackStack;
  int _lastProgress = -1;
  int _requestId = 0;
  Future<void>? _closing;
  Object? _terminalError;

  static Future<MigrationFileCleanupWorker> start({
    Duration progressInterval = const Duration(milliseconds: 50),
  }) async {
    if (progressInterval.isNegative) {
      throw ArgumentError.value(progressInterval, 'progressInterval');
    }
    final worker = MigrationFileCleanupWorker._(
      ReceivePort(),
      progressInterval.inMicroseconds,
    );
    try {
      worker._isolate = await Isolate.spawn<SendPort>(
        _cleanupIsolateMain,
        worker._replies.sendPort,
        debugName: 'picakeep-file-cleanup',
        onError: worker._replies.sendPort,
        onExit: worker._replies.sendPort,
        errorsAreFatal: true,
      );
      worker._commands = await worker._ready.future;
      return worker;
    } catch (_) {
      worker._isolate?.kill(priority: Isolate.immediate);
      await worker._subscription.cancel();
      worker._replies.close();
      rethrow;
    }
  }

  Future<int> delete({
    required String path,
    required bool isDirectory,
    required int expectedFileCount,
    required void Function(int deletedFiles) onProgress,
    bool countMissingAsCompleted = false,

    /// Optional Pixiv snapshot. When supplied, cleanup keeps the same
    /// source-side guard as `PixivLibrary.removeSnapshot`: unexpected files,
    /// directories, links, and size changes stop cleanup. Legacy snapshots
    /// that contain `sha256` also retain digest validation. Missing files are
    /// allowed so an interrupted cleanup can resume.
    Map<String, dynamic>? expectedSnapshot,
  }) async {
    if (_closing != null) throw StateError('清理 worker 已关闭');
    if (_terminalError != null) throw _terminalError!;
    if (_pending != null) throw StateError('清理 worker 已有任务');
    if (expectedFileCount < 0) {
      throw ArgumentError.value(expectedFileCount, 'expectedFileCount');
    }
    final pending = Completer<int>();
    _pending = pending;
    _onProgress = onProgress;
    _callbackError = null;
    _callbackStack = null;
    _lastProgress = -1;
    _commands!.send(<Object?>[
      ++_requestId,
      path,
      isDirectory,
      expectedFileCount,
      _progressIntervalUs,
      expectedSnapshot,
      countMissingAsCompleted,
    ]);
    return pending.future;
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    final pending = _pending;
    if (pending != null) {
      try {
        await pending.future;
      } catch (_) {
        // The caller receives the original deletion error.
      }
    }
    try {
      if (_terminalError == null) {
        _commands?.send(const <String>['close']);
      }
      await _closed.future;
    } finally {
      _isolate?.kill(priority: Isolate.immediate);
      await _subscription.cancel();
      _replies.close();
    }
  }

  void _onMessage(dynamic message) {
    if (message is SendPort) {
      if (!_ready.isCompleted) _ready.complete(message);
      return;
    }
    if (message == null) {
      _failWorker(StateError('清理 worker 意外退出'));
      return;
    }
    if (message is! List || message.isEmpty) {
      _failWorker(StateError('清理 worker 返回无效消息'));
      return;
    }
    if (message[0] == 'closed') {
      if (!_closed.isCompleted) _closed.complete();
      return;
    }
    if (message[0] is! int || message.length < 3) {
      _failWorker(StateError('清理 worker 报错：$message'));
      return;
    }
    if (message[0] != _requestId || _pending == null) return;
    final kind = message[1];
    final validCount = message[2] is int && (message[2] as int) >= 0;
    final validReply = validCount &&
        ((kind == 'progress' && message.length == 3) ||
            (kind == 'done' && message.length == 3) ||
            (kind == 'error' &&
                message.length == 5 &&
                message[3] is String &&
                message[4] is String));
    if (!validReply) {
      _failWorker(StateError('清理 worker 返回无效消息：$message'));
      return;
    }
    if (kind == 'progress') {
      _report(message[2] as int);
    } else if (kind == 'done') {
      _report(message[2] as int);
      final pending = _pending!;
      _clearRequest();
      if (_callbackError != null) {
        pending.completeError(_callbackError!, _callbackStack);
      } else {
        pending.complete(message[2] as int);
      }
    } else if (kind == 'error') {
      _report(message[2] as int);
      final pending = _pending!;
      _clearRequest();
      pending.completeError(FileSystemException(
        message[3] as String,
        message[4] as String,
      ));
    }
  }

  void _report(int deleted) {
    if (deleted <= _lastProgress) return;
    _lastProgress = deleted;
    try {
      _onProgress?.call(deleted);
    } catch (error, stack) {
      _callbackError ??= error;
      _callbackStack ??= stack;
    }
  }

  void _clearRequest() {
    _pending = null;
    _onProgress = null;
  }

  void _failWorker(Object error) {
    if (_closed.isCompleted) return;
    _terminalError = error;
    _commands = null;
    if (!_ready.isCompleted) _ready.completeError(error);
    final pending = _pending;
    _clearRequest();
    if (pending != null && !pending.isCompleted) pending.completeError(error);
    _closed.complete();
  }

  @visibleForTesting
  Future<void> debugTerminateForTest() async {
    _isolate?.kill(priority: Isolate.immediate);
    await _closed.future;
  }

  @visibleForTesting
  void debugInjectMalformedErrorForTest() =>
      _onMessage(<Object>[_requestId, 'error', 0]);
}

void _cleanupIsolateMain(SendPort replies) {
  final commands = ReceivePort();
  replies.send(commands.sendPort);
  commands.listen((dynamic message) async {
    if (message is! List || message.isEmpty) return;
    if (message[0] == 'close') {
      replies.send(const <String>['closed']);
      commands.close();
      return;
    }
    final requestId = message[0] as int;
    final path = message[1] as String;
    final isDirectory = message[2] as bool;
    final expectedFileCount = message[3] as int;
    final progressIntervalUs = message[4] as int;
    final expectedSnapshot = message.length > 5 && message[5] is Map
        ? Map<String, dynamic>.from(message[5] as Map)
        : null;
    final countMissingAsCompleted = message.length > 6 && message[6] == true;
    var deleted = 0;
    final clock = Stopwatch()..start();
    var lastSentUs = -progressIntervalUs;
    void report({bool force = false}) {
      final now = clock.elapsedMicroseconds;
      if (force ||
          progressIntervalUs == 0 ||
          now - lastSentUs >= progressIntervalUs) {
        lastSentUs = now;
        replies.send(<Object>[requestId, 'progress', deleted]);
      }
    }

    try {
      if (expectedSnapshot == null) {
        _deleteTreeHere(path, isDirectory, expectedFileCount, () {
          deleted++;
          report();
        });
      } else {
        await _deleteSnapshotHere(
            path, isDirectory, expectedSnapshot, countMissingAsCompleted,
            (completed) {
          deleted = completed;
          report();
        });
      }
      report(force: true);
      replies.send(<Object>[requestId, 'done', deleted]);
    } catch (error) {
      report(force: true);
      final failure = error is FileSystemException
          ? error
          : FileSystemException(error.toString(), path);
      replies.send(<Object>[
        requestId,
        'error',
        deleted,
        failure.message,
        failure.path ?? path,
      ]);
    }
  });
}

Future<void> _deleteSnapshotHere(
  String path,
  bool isDirectory,
  Map<String, dynamic> snapshot,
  bool countMissingAsCompleted,
  void Function(int completedFiles) onProgress,
) async {
  final rootType = await FileSystemEntity.type(path, followLinks: false);
  final expectedDirectory = snapshot['directory'] == true;
  final files = Map<String, dynamic>.from(snapshot['files'] as Map);
  if (rootType == FileSystemEntityType.notFound) {
    if (countMissingAsCompleted) onProgress(files.length);
    return;
  }
  if ((rootType == FileSystemEntityType.directory) != expectedDirectory ||
      rootType == FileSystemEntityType.link) {
    throw FileSystemException('源快照根类型发生变化，停止清理', path);
  }
  if (!isDirectory && rootType != FileSystemEntityType.file) {
    throw FileSystemException('源文件类型发生变化，停止清理', path);
  }

  final expectedDirs = (snapshot['directories'] as List? ?? const [])
      .map((value) => value.toString())
      .toSet();
  for (final relative in files.keys) {
    _snapshotCleanupPath(path, relative);
  }
  for (final relative in expectedDirs) {
    _snapshotCleanupPath(path, relative);
  }

  if (rootType == FileSystemEntityType.directory) {
    await for (final entity
        in Directory(path).list(recursive: true, followLinks: false)) {
      final relative = p.relative(entity.path, from: path);
      if (entity is Link ||
          (entity is File && !files.containsKey(relative)) ||
          (entity is Directory && !expectedDirs.contains(relative))) {
        throw FileSystemException('源目录新增内容，停止清理', entity.path);
      }
    }
  }

  Future<void> deleteFile(String relative, File file) async {
    final expected = Map<String, dynamic>.from(files[relative] as Map);
    final size = expected['size'];
    if (size is! num || await file.length() != size.toInt()) {
      throw FileSystemException('源文件变化，已停止删除', file.path);
    }
    final expectedDigest = expected['sha256'];
    if (expectedDigest is String && expectedDigest.isNotEmpty) {
      final digest = (await sha256.bind(file.openRead()).first).toString();
      if (digest != expectedDigest) {
        throw FileSystemException('源文件变化，已停止删除', file.path);
      }
    }
    await file.delete();
  }

  if (rootType == FileSystemEntityType.file) {
    await deleteFile('', File(path));
    onProgress(1);
    return;
  }

  var completed = 0;
  if (countMissingAsCompleted) {
    for (final relative in files.keys) {
      if (!await File(_snapshotCleanupPath(path, relative)).exists()) {
        completed++;
      }
    }
    if (completed > 0) onProgress(completed);
  }
  for (final relative in files.keys) {
    final file = File(_snapshotCleanupPath(path, relative));
    if (await file.exists()) {
      await deleteFile(relative, file);
      onProgress(++completed);
    }
  }
  final directories = <Directory>[];
  await for (final entity
      in Directory(path).list(recursive: true, followLinks: false)) {
    if (entity is Directory) directories.add(entity);
  }
  directories.sort((a, b) => b.path.length.compareTo(a.path.length));
  for (final directory in directories) {
    if (await directory.list().isEmpty) await directory.delete();
  }
  if (await Directory(path).list().isEmpty) await Directory(path).delete();
}

String _snapshotCleanupPath(String root, String relative) {
  if (relative.contains('\x00') || p.isAbsolute(relative)) {
    throw FileSystemException('源快照包含越界路径，停止清理', relative);
  }
  final normalizedRoot = p.normalize(p.absolute(root));
  final candidate = p.normalize(p.join(normalizedRoot, relative));
  if (!p.equals(candidate, normalizedRoot) &&
      !p.isWithin(normalizedRoot, candidate)) {
    throw FileSystemException('源快照包含越界路径，停止清理', relative);
  }
  return candidate;
}

void _deleteTreeHere(
  String path,
  bool isDirectory,
  int expectedFileCount,
  void Function() onFileDeleted,
) {
  final rootType = FileSystemEntity.typeSync(path, followLinks: false);
  if (!isDirectory) {
    if (rootType != FileSystemEntityType.file || expectedFileCount != 1) {
      throw FileSystemException('源文件类型或数量在复制校验后发生变化', path);
    }
    File(path).deleteSync();
    onFileDeleted();
    return;
  }
  if (rootType != FileSystemEntityType.directory) {
    throw FileSystemException('源目录类型在复制校验后发生变化', path);
  }

  final files = <File>[];
  final directories = <Directory>[Directory(path)];
  for (final descendant
      in Directory(path).listSync(recursive: true, followLinks: false)) {
    if (descendant is File) {
      files.add(descendant);
    } else if (descendant is Directory) {
      directories.add(descendant);
    } else {
      throw FileSystemException('源目录包含无法安全清理的条目', descendant.path);
    }
  }
  if (files.length != expectedFileCount) {
    throw FileSystemException(
      '源文件数在复制校验后发生变化：预期 $expectedFileCount 个，当前 ${files.length} 个',
      path,
    );
  }

  for (final file in files) {
    file.deleteSync();
    onFileDeleted();
  }
  directories.sort((a, b) => b.path.length.compareTo(a.path.length));
  for (final directory in directories) {
    directory.deleteSync();
  }
}
