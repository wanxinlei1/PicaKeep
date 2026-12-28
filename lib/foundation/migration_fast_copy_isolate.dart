part of 'migration_fast_copy.dart';

/// 单包传递清单，避免每个文件一次跨 isolate 消息。这里绝不捕获 UI 回调、
/// 控制器、RandomAccessFile 或 CopyBufferLease。
class _FastCopyRequest {
  const _FastCopyRequest({
    required this.reply,
    required this.source,
    required this.target,
    required this.knownTree,
    required this.workers,
    required this.writeChunkBytes,
    required this.readIntoBuffer,
    required this.spreadDirectories,
    required this.progressIntervalMs,
    required this.reportProgress,
    required this.initiallyCancelled,
  });

  final SendPort reply;
  final String source;
  final String target;
  final FastCopyKnownTree? knownTree;
  final int workers;
  final int writeChunkBytes;
  final bool readIntoBuffer;
  final bool spreadDirectories;
  final int progressIntervalMs;
  final bool reportProgress;
  final bool initiallyCancelled;
}

class _FastCopyCompleted {
  const _FastCopyCompleted(this.result, this.probe);
  final FastCopyResult result;
  final FastCopyProbe? probe;
}

class _FastCopyFailed {
  const _FastCopyFailed(this.error, this.stack);
  final Object error;
  final String stack;
}

Future<void> _fastCopyIsolateMain(_FastCopyRequest request) async {
  final control = ReceivePort();
  var cancelled = request.initiallyCancelled;
  final subscription = control.listen((_) => cancelled = true);
  request.reply.send(control.sendPort);
  try {
    // 先给启动后立即取消的控制消息一次事件循环机会。
    await Future<void>.delayed(Duration.zero);
    final result = await _runFastCopyLocal(
      sourceRoot: request.source,
      targetRoot: request.target,
      knownTree: request.knownTree,
      workerCount: request.workers,
      writeChunkBytes: request.writeChunkBytes,
      readIntoBuffer: request.readIntoBuffer,
      spreadDirectories: request.spreadDirectories,
      progressIntervalMs: request.progressIntervalMs,
      executionMode: FastCopyExecutionMode.backgroundIsolate,
      shouldStop: () => cancelled,
      onProgress: request.reportProgress
          ? (progress) => request.reply.send(progress)
          : null,
    );
    request.reply.send(_FastCopyCompleted(
      result,
      kFastProbeEnabled ? fastCopyProbe : null,
    ));
  } catch (error, stack) {
    request.reply.send(_FastCopyFailed(error, stack.toString()));
  } finally {
    await subscription.cancel();
    control.close();
  }
}

Future<FastCopyResult> _runFastCopyInBackground({
  required String sourceRoot,
  required String targetRoot,
  required int workerCount,
  required int writeChunkBytes,
  required bool readIntoBuffer,
  required bool spreadDirectories,
  required int progressIntervalMs,
  FastCopyKnownTree? knownTree,
  void Function(FastCopyProgress progress)? onProgress,
  bool Function()? shouldStop,
}) async {
  final inbox = ReceivePort();
  final finished = Completer<FastCopyResult>();
  // 启动 Future 完成前 worker 就可能报错；立刻注册错误处理，避免暂时无人监听。
  finished.future.ignore();
  SendPort? control;
  var cancelRequested = false;
  Object? callbackError;
  StackTrace? callbackStack;
  var callerReportUs = 0;

  void requestCancellation() {
    if (cancelRequested) return;
    cancelRequested = true;
    control?.send(true);
  }

  void pollCancellation() {
    if (cancelRequested || shouldStop == null) return;
    try {
      if (shouldStop()) requestCancellation();
    } catch (error, stack) {
      callbackError ??= error;
      callbackStack ??= stack;
      requestCancellation();
    }
  }

  final subscription = inbox.listen((message) {
    if (finished.isCompleted) return;
    if (message is SendPort) {
      control = message;
      if (cancelRequested) message.send(true);
      pollCancellation();
    } else if (message is FastCopyProgress) {
      if (callbackError == null) {
        final watch = kFastProbeEnabled ? (Stopwatch()..start()) : null;
        try {
          onProgress?.call(message);
        } catch (error, stack) {
          callbackError = error;
          callbackStack = stack;
          requestCancellation();
        } finally {
          if (watch != null) callerReportUs += watch.elapsedMicroseconds;
        }
      }
      // UI 回调里取消无需再等下一个轮询周期。
      pollCancellation();
    } else if (message is _FastCopyCompleted) {
      if (message.probe != null) {
        fastCopyProbe._copyFrom(message.probe!);
        fastCopyProbe.reportUs += callerReportUs;
      }
      finished.complete(message.result);
    } else if (message is _FastCopyFailed) {
      finished.completeError(
          message.error, StackTrace.fromString(message.stack));
    } else if (message is List && message.length == 2) {
      // VM 未捕获异常的兜底；正常 IO 错误走上面的结构化消息。
      finished.completeError(RemoteError('${message[0]}', '${message[1]}'));
    } else if (message == null) {
      finished.completeError(StateError('后台复制意外退出，未返回结果'));
    }
  });

  pollCancellation();
  final timer = shouldStop == null
      ? null
      : Timer.periodic(
          const Duration(milliseconds: kFastCopyProgressIntervalMs),
          (_) => pollCancellation(),
        );
  try {
    await Isolate.spawn<_FastCopyRequest>(
      _fastCopyIsolateMain,
      _FastCopyRequest(
        reply: inbox.sendPort,
        source: sourceRoot,
        target: targetRoot,
        knownTree: knownTree,
        workers: workerCount,
        writeChunkBytes: writeChunkBytes,
        readIntoBuffer: readIntoBuffer,
        spreadDirectories: spreadDirectories,
        // 后台生产接口始终保护主 isolate；无节流诊断请显式走本地模式。
        progressIntervalMs: progressIntervalMs < kFastCopyProgressIntervalMs
            ? kFastCopyProgressIntervalMs
            : progressIntervalMs,
        reportProgress: onProgress != null,
        initiallyCancelled: cancelRequested,
      ),
      debugName: 'picakeep-fast-copy',
      onError: inbox.sendPort,
      onExit: inbox.sendPort,
      errorsAreFatal: true,
    );
    final result = await finished.future;
    if (callbackError != null) {
      Error.throwWithStackTrace(callbackError!, callbackStack!);
    }
    return result;
  } finally {
    timer?.cancel();
    await subscription.cancel();
    inbox.close();
  }
}
