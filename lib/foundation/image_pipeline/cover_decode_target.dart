import 'dart:math' as math;
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'cover_target_provider.dart';
import '../image_loader/stream_image_provider.dart';

/// Decode density follows both physical frame axes and the encoded aspect.
class CoverDecodeTarget extends ImageProvider<CoverDecodeKey> {
  const CoverDecodeTarget(this.imageProvider,
      {required this.frameWidth,
      required this.frameHeight,
      required this.fit,
      this.maximumEdge = 4096,
      this.maximumPixels = 4 * 1024 * 1024});
  final ImageProvider imageProvider;
  final int frameWidth, frameHeight, maximumEdge, maximumPixels;
  final BoxFit fit;

  // 父级同参数重建时保留 Image 的现有 stream，避免异步取 key 期间闪回占位。
  // 直接比较底层 provider 的完整身份，保留它已有的源版本和缓存失效语义。
  @override
  bool operator ==(Object other) =>
      other.runtimeType == runtimeType &&
      other is CoverDecodeTarget &&
      imageProvider == other.imageProvider &&
      frameWidth == other.frameWidth &&
      frameHeight == other.frameHeight &&
      fit == other.fit &&
      maximumEdge == other.maximumEdge &&
      maximumPixels == other.maximumPixels;

  @override
  int get hashCode => Object.hash(runtimeType, imageProvider, frameWidth,
      frameHeight, fit, maximumEdge, maximumPixels);

  static const _boundedMaximumEdge = 4096;
  static const _boundedMaximumPixels = 4 * 1024 * 1024;

  /// Mirrors [obtainKey] for a self-keyed, validated thumbnail provider.
  static CoverDecodeKey cacheKeyForBoundedProvider(ImageProvider provider,
      {int maximumEdge = _boundedMaximumEdge,
      int maximumPixels = _boundedMaximumPixels}) {
    if (provider is! BoundedCoverProvider ||
        maximumEdge < _boundedMaximumEdge ||
        maximumPixels < _boundedMaximumPixels) {
      throw ArgumentError('Provider must satisfy the bounded cover contract');
    }
    return CoverDecodeKey(
        provider, 0, 0, BoxFit.contain, maximumEdge, maximumPixels, provider);
  }

  bool _usesBoundedPixels(ImageProvider provider) =>
      provider is BoundedCoverProvider &&
      maximumEdge >= _boundedMaximumEdge &&
      maximumPixels >= _boundedMaximumPixels;

  /// Returns this provider's exact cache key only when the underlying provider
  /// has a known synchronous key. This is a read-only cache probe; it never
  /// resolves or loads the image.
  Object? synchronousCacheKeyForStatus(ImageConfiguration configuration) {
    if (imageProvider is CoverTargetProvider) return null;
    final provider = imageProvider;
    if (_usesBoundedPixels(provider)) {
      return cacheKeyForBoundedProvider(provider,
          maximumEdge: maximumEdge, maximumPixels: maximumPixels);
    }
    if (provider is! StreamImageProvider) return null;
    final future = provider.obtainKey(configuration);
    if (future is! SynchronousFuture) return null;
    Object? providerKey;
    future.then<void>((key) => providerKey = key);
    if (providerKey == null) return null;
    return CoverDecodeKey(providerKey, frameWidth, frameHeight, fit,
        maximumEdge, maximumPixels, provider);
  }

  @override
  Future<CoverDecodeKey> obtainKey(ImageConfiguration configuration) async {
    final provider = imageProvider is CoverTargetProvider
        ? (imageProvider as CoverTargetProvider).forCoverTarget(
            frameWidth: frameWidth, frameHeight: frameHeight, fit: fit)
        : imageProvider;
    if (_usesBoundedPixels(provider)) {
      return cacheKeyForBoundedProvider(provider,
          maximumEdge: maximumEdge, maximumPixels: maximumPixels);
    }
    return CoverDecodeKey(await provider.obtainKey(configuration), frameWidth,
        frameHeight, fit, maximumEdge, maximumPixels, provider);
  }

  @override
  ImageStreamCompleter loadImage(
      CoverDecodeKey key, ImageDecoderCallback decode) {
    final completer = _usesBoundedPixels(key.decoderProvider)
        ? key.decoderProvider.loadImage(key.providerKey, decode)
        : key.decoderProvider.loadImage(
            key.providerKey,
            (ui.ImmutableBuffer buffer,
                    {ui.TargetImageSizeCallback? getTargetSize}) =>
                decode(buffer,
                    getTargetSize: (intrinsicWidth, intrinsicHeight) {
                  final size = dimensions(intrinsicWidth, intrinsicHeight,
                      frameWidth, frameHeight, fit,
                      maximumEdge: maximumEdge, maximumPixels: maximumPixels);
                  return ui.TargetImageSize(width: size.$1, height: size.$2);
                }));
    completer.addEphemeralErrorListener((Object error, StackTrace? stack) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
    });
    return completer;
  }

  static (int, int) dimensions(
      int width, int height, int frameWidth, int frameHeight, BoxFit fit,
      {int maximumEdge = 4096, int maximumPixels = 4 * 1024 * 1024}) {
    final sx = frameWidth / width;
    final sy = frameHeight / height;
    final fittingScale =
        fit == BoxFit.cover ? math.max(sx, sy) : math.min(sx, sy);
    final scale = math.min(
        1.0,
        math.min(
            fittingScale,
            math.min(maximumEdge / math.max(width, height),
                math.sqrt(maximumPixels / (width * height)))));
    return (
      math.max(1, (width * scale).ceil()),
      math.max(1, (height * scale).ceil())
    );
  }
}

class CoverDecodeKey {
  const CoverDecodeKey(this.providerKey, this.width, this.height, this.fit,
      this.maximumEdge, this.maximumPixels, this.decoderProvider);
  final dynamic providerKey;
  final ImageProvider decoderProvider;
  final int width, height, maximumEdge, maximumPixels;
  final BoxFit fit;
  @override
  bool operator ==(Object other) =>
      other is CoverDecodeKey &&
      providerKey == other.providerKey &&
      width == other.width &&
      height == other.height &&
      fit == other.fit &&
      maximumEdge == other.maximumEdge &&
      maximumPixels == other.maximumPixels;
  @override
  int get hashCode =>
      Object.hash(providerKey, width, height, fit, maximumEdge, maximumPixels);
}
