import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../network/managed_image_retry.dart';
import '../image_pipeline/reader_page_source.dart';
import 'stream_image_provider.dart';

/// The original reader's file-to-SDK decode path. Encoded bytes stay out of
/// Dart's raw-image cache and the display/preview admission pipeline.
class OriginalReaderImageProvider
    extends ImageProvider<OriginalReaderImageProvider> {
  // Only codecs still doing native work own entries here. Completed SDK images
  // keep their ordinary cache key and can be reused across reader routes.
  static final _owners = <String, _OriginalReaderLoadOwner>{};
  OriginalReaderImageProvider({
    required this.imageKey,
    required Future<File> Function(StreamImageAbortSignal abort) resolveFile,
    this.abortSignal,
    this.verify,
  }) : _resolveFile = ((abort) async =>
            _OriginalReaderImageFile(await resolveFile(abort)));

  /// Preserve the source adapter's account, cache and temporary-file ownership
  /// while decoding its authoritative file with the same SDK path.
  OriginalReaderImageProvider.fromSource({
    required this.imageKey,
    required Future<ReaderPageSource> Function(StreamImageAbortSignal abort)
        resolveSource,
    this.abortSignal,
    this.verify,
  }) : _resolveFile = ((abort) async {
          ReaderPageSource? source;
          final cancellation = ReaderPageCancellation();
          final binding =
              _OriginalReaderAbortBinding(abort, cancellation.cancel);
          try {
            cancellation.throwIfCancelled();
            source = await resolveSource(abort);
            cancellation.throwIfCancelled();
            final file =
                await source.openOriginalFile(cancellation: cancellation);
            cancellation.throwIfCancelled();
            final resolvedSource = source;
            return _OriginalReaderImageFile(
              file,
              verifyCurrent: () async {
                cancellation.throwIfCancelled();
                await resolvedSource.openOriginalFile();
                cancellation.throwIfCancelled();
              },
              release: () async {
                binding.detach();
                await resolvedSource.dispose();
              },
            );
          } catch (_) {
            binding.detach();
            await source?.dispose();
            rethrow;
          }
        });

  final String imageKey;
  final StreamImageAbortSignal? abortSignal;
  final VoidCallback? verify;
  final Future<_OriginalReaderImageFile> Function(StreamImageAbortSignal abort)
      _resolveFile;

  @override
  Future<OriginalReaderImageProvider> obtainKey(
      ImageConfiguration configuration) {
    verify?.call();
    if (abortSignal?.isAborted == true) {
      throw StateError('Original reader image cancelled');
    }
    final previous = _owners[imageKey];
    if (previous?.isCancelled == true) previous!.evictIfCurrent();
    return SynchronousFuture<OriginalReaderImageProvider>(this);
  }

  @override
  Future<bool> evict({
    ImageCache? cache,
    ImageConfiguration configuration = ImageConfiguration.empty,
  }) async =>
      (cache ?? PaintingBinding.instance.imageCache).evict(this);

  @override
  ImageStreamCompleter loadImage(
      OriginalReaderImageProvider key, ImageDecoderCallback decode) {
    verify?.call();
    if (abortSignal?.isAborted == true) {
      throw StateError('Original reader image cancelled');
    }
    final owner = _OriginalReaderLoadOwner(key, abortSignal);
    _owners[imageKey] = owner;
    // The original reader owns the retry budget for its own pages. The transfer
    // adapter deliberately stands aside inside the managed domain, so the
    // classified 2/4/8 backoff is not multiplied by a second transport retry.
    // Entering the domain here (not inside the page-source opener) keeps a
    // direct resolvePageSource consumer on the ordinary cache identity, which
    // the source-retry contract relies on.
    return MultiFrameImageStreamCompleter(
      codec: runWithManagedImageRetry(() => _loadAsync(decode, owner)),
      scale: 1.0,
      debugLabel: imageKey,
    );
  }

  Future<ui.Codec> _loadAsync(
      ImageDecoderCallback decode, _OriginalReaderLoadOwner owner) async {
    final abort = owner.abort;
    final externalBinding = abortSignal == null
        ? null
        : _OriginalReaderAbortBinding(abortSignal!, () {
            abort.abort();
            owner.evictIfCurrent();
          });
    void check() {
      if (abort.isAborted) throw StateError('Original reader image cancelled');
      verify?.call();
    }

    _OriginalReaderImageFile? resolved;
    VoidCallback? releaseLease;
    ui.Codec? codec;
    try {
      check();
      resolved = await _resolveFile(abort);
      check();
      final file = resolved.file;
      releaseLease = ReaderPageFileLease.acquire(file);
      final lengthInBytes = await file.length();
      check();
      if (lengthInBytes == 0) {
        throw StateError('$file is empty and cannot be loaded as an image.');
      }
      final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      try {
        check();
      } catch (_) {
        buffer.dispose();
        rethrow;
      }
      // The SDK decoder owns the buffer after this call. Omitting target size
      // preserves intrinsic dimensions and animated-image codec behavior.
      codec = await decode(buffer);
      check();
      await resolved.verifyCurrent?.call();
      check();
      final loaded = resolved;
      final releaseFileLease = releaseLease;
      final result = _OriginalReaderFileCodec(
        codec,
        check: check,
        verifyCurrent: loaded.verifyCurrent,
        onFailure: owner.evictIfCurrent,
        release: () async {
          externalBinding?.detach();
          owner.retire();
          releaseFileLease();
          await loaded.release?.call();
        },
      );
      result.bindAbort(abort);
      codec = null;
      resolved = null;
      releaseLease = null;
      return result;
    } catch (_) {
      codec?.dispose();
      releaseLease?.call();
      externalBinding?.detach();
      owner.evictIfCurrent();
      owner.retire();
      await resolved?.release?.call();
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is OriginalReaderImageProvider && other.imageKey == imageKey;

  @override
  int get hashCode => Object.hash(OriginalReaderImageProvider, imageKey);

  @override
  String toString() => 'OriginalReaderImageProvider($imageKey)';
}

class _OriginalReaderImageFile {
  const _OriginalReaderImageFile(this.file, {this.verifyCurrent, this.release});

  final File file;
  final Future<void> Function()? verifyCurrent;
  final Future<void> Function()? release;
}

class _OriginalReaderLoadOwner {
  _OriginalReaderLoadOwner(this.key, this.externalAbort);

  final OriginalReaderImageProvider key;
  final StreamImageAbortSignal? externalAbort;
  final abort = StreamImageAbortSignal();

  // obtainKey runs before a pending abort future's callbacks. Inspecting the
  // external signal synchronously lets an immediate reopen start a fresh load.
  bool get isCancelled => abort.isAborted || externalAbort?.isAborted == true;

  void evictIfCurrent() {
    if (identical(OriginalReaderImageProvider._owners[key.imageKey], this)) {
      PaintingBinding.instance.imageCache.evict(key);
    }
  }

  void retire() {
    if (identical(OriginalReaderImageProvider._owners[key.imageKey], this)) {
      OriginalReaderImageProvider._owners.remove(key.imageKey);
    }
  }
}

/// A pending abort future may outlive the reader. Detaching leaves that future
/// holding only this empty binding, never a source, codec or decoded pixels.
class _OriginalReaderAbortBinding {
  _OriginalReaderAbortBinding(StreamImageAbortSignal signal, this._callback) {
    if (signal.isAborted) {
      _abort(null);
    } else {
      unawaited(signal.aborted.then(_abort));
    }
  }

  VoidCallback? _callback;

  void _abort(void _) {
    final callback = _callback;
    _callback = null;
    callback?.call();
  }

  void detach() => _callback = null;
}

/// The SDK still owns frame scheduling and image caching. This small codec
/// wrapper only keeps its original file alive through native frame operations.
class _OriginalReaderFileCodec implements ui.Codec {
  _OriginalReaderFileCodec(
    ui.Codec codec, {
    required VoidCallback check,
    Future<void> Function()? verifyCurrent,
    required VoidCallback onFailure,
    required Future<void> Function() release,
  })  : _codec = codec,
        frameCount = codec.frameCount,
        repetitionCount = codec.repetitionCount,
        _check = check,
        _verifyCurrent = verifyCurrent,
        _onFailure = onFailure,
        _release = release;

  ui.Codec? _codec;
  VoidCallback? _check;
  Future<void> Function()? _verifyCurrent;
  VoidCallback? _onFailure;
  Future<void> Function()? _release;
  _OriginalReaderAbortBinding? _abortBinding;
  int _pendingFrames = 0;
  bool _disposeRequested = false;

  @override
  final int frameCount;

  @override
  final int repetitionCount;

  void bindAbort(StreamImageAbortSignal signal) {
    _abortBinding = _OriginalReaderAbortBinding(signal, () {
      _onFailure?.call();
      dispose();
    });
  }

  void _checkActive() {
    if (_disposeRequested) {
      throw StateError('Original reader codec has been disposed');
    }
    _check?.call();
  }

  @override
  Future<ui.FrameInfo> getNextFrame() async {
    _pendingFrames++;
    ui.FrameInfo? frame;
    try {
      _checkActive();
      final codec = _codec!;
      await _verifyCurrent?.call();
      _checkActive();
      frame = await codec.getNextFrame();
      _checkActive();
      await _verifyCurrent?.call();
      _checkActive();
      final result = frame;
      frame = null;
      return result;
    } catch (_) {
      frame?.image.dispose();
      _onFailure?.call();
      dispose();
      rethrow;
    } finally {
      _pendingFrames--;
      _finishDispose();
    }
  }

  @override
  void dispose() {
    if (_disposeRequested) return;
    _disposeRequested = true;
    _abortBinding?.detach();
    _abortBinding = null;
    _check = null;
    _verifyCurrent = null;
    _onFailure = null;
    _finishDispose();
  }

  void _finishDispose() {
    if (!_disposeRequested || _pendingFrames != 0 || _codec == null) return;
    final codec = _codec!;
    _codec = null;
    final release = _release;
    _release = null;
    try {
      codec.dispose();
    } finally {
      // ui.Codec.dispose is synchronous. Source cleanup still awaits other
      // readers/repairs, and cannot escape as an unhandled widget exception.
      if (release != null) {
        unawaited(release().catchError((Object _) {}));
      }
    }
  }
}
