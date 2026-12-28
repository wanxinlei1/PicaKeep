/// Keeps the home download count on one source snapshot at a time.
///
/// A path switch can finish while an older database read is still running. Its
/// result must not replace the count for the new path, and a refresh request
/// during that read must not be lost.
class MePageDownloadCountLoader {
  MePageDownloadCountLoader({
    required Object Function() sourceVersion,
    required Future<int> Function({required bool forceRefresh}) resolve,
    required void Function(int value) onValue,
    required void Function(Object error, StackTrace stack) onError,
  })  : _sourceVersion = sourceVersion,
        _resolve = resolve,
        _onValue = onValue,
        _onError = onError;

  final Object Function() _sourceVersion;
  final Future<int> Function({required bool forceRefresh}) _resolve;
  final void Function(int value) _onValue;
  final void Function(Object error, StackTrace stack) _onError;
  Future<void>? _running;
  bool _disposed = false;

  Future<void> load({bool forceRefresh = false}) {
    if (_disposed) return Future<void>.value();
    final running = _running;
    if (running != null) return running;

    late final Future<void> task;
    task = _loadLatest(forceRefresh: forceRefresh).whenComplete(() {
      if (identical(_running, task)) _running = null;
    });
    _running = task;
    return task;
  }

  Future<void> _loadLatest({required bool forceRefresh}) async {
    while (!_disposed) {
      final version = _sourceVersion();
      try {
        final count = await _resolve(forceRefresh: forceRefresh);
        if (_disposed) return;
        if (version == _sourceVersion()) {
          _onValue(count);
          return;
        }
      } catch (error, stack) {
        if (_disposed) return;
        if (version == _sourceVersion()) {
          _onError(error, stack);
          return;
        }
      }
      // Intermediate roots need no count. Read only the latest source after the
      // active read finishes, even if its refresh timer has not fired yet.
      forceRefresh = true;
    }
  }

  void dispose() => _disposed = true;
}
