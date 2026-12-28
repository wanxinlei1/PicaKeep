import 'dart:async';
import 'dart:io';

/// Only a fully received page becomes a resumable download. A killed process
/// can leave `.part` behind, but it is replaced on retry and never counts as done.
Future<void> writeDownloadStreamFile({
  required File target,
  required Stream<List<int>> stream,
  required void Function() checkCancelled,
  void Function(int length)? onChunk,
  int? expectedLength,
}) async {
  final partial = File('${target.path}.part');
  await partial.parent.create(recursive: true);
  final sink = partial.openWrite();
  // IOSink errors may arrive while the network stream is still awaiting data.
  // Register immediately; flush/close below still propagates the same failure.
  unawaited(sink.done.catchError((Object _) {}));
  var closed = false;
  var received = 0;
  try {
    await for (final chunk in stream) {
      checkCancelled();
      sink.add(chunk);
      received += chunk.length;
      onChunk?.call(chunk.length);
    }
    checkCancelled();
    if (received == 0) {
      throw const FormatException('下载内容不完整，请重试');
    }
    await sink.flush();
    await sink.close();
    closed = true;
    checkCancelled();
    await commitDownloadStreamFile(
      staging: partial,
      target: target,
      expectedLength: expectedLength ?? received,
      checkCancelled: checkCancelled,
    );
  } catch (_) {
    if (!closed) {
      try {
        await sink.close();
      } catch (_) {}
    }
    if (await partial.exists()) await partial.delete();
    rethrow;
  }
}

/// Commits an already fully written staging file as the page.
///
/// The staging path is explicit, not derived from [target], because a worker
/// may be the one writing it. The existing contract is preserved: a zero-length
/// or length-mismatched staging file is deleted and never renamed, cancellation
/// is checked before the rename, and the caller must have flushed first.
Future<void> commitDownloadStreamFile({
  required File staging,
  required File target,
  required int expectedLength,
  required void Function() checkCancelled,
}) async {
  try {
    checkCancelled();
    if (expectedLength <= 0 || !await staging.exists()) {
      throw const FormatException('下载内容不完整，请重试');
    }
    final length = await staging.length();
    if (length == 0 || length != expectedLength) {
      throw const FormatException('下载内容不完整，请重试');
    }
    checkCancelled();
    await staging.rename(target.path);
  } catch (_) {
    if (await staging.exists()) {
      try {
        await staging.delete();
      } catch (_) {}
    }
    rethrow;
  }
}
