import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'cover_motion_activity.dart';
import 'cover_motion_spec.dart';
import 'cover_ready_transition.dart';
import '../image_pipeline/cover_decode_target.dart';

typedef CoverMotionReadyImageBuilder = Widget Function(
    BuildContext context, VoidCallback onFirstFrame);
typedef CoverMotionReadyImageBuilderWithSyncInfo = Widget Function(
    BuildContext context, ValueChanged<bool> onFirstFrame);

/// 图片已经到达后的局部过渡。
///
/// 真实卡片应通过 [imageBuilder] 把实际出图的那一张 Image 交给本组件，
/// 由该 Image 自己的 frameBuilder 通知首帧；覆盖层只负责占位和动画，避免
/// 同一个 provider 被底层 Image 与过渡 Image 同时绘制。
class CoverMotionReadyOverlay extends StatefulWidget {
  const CoverMotionReadyOverlay({
    super.key,
    required this.placeholder,
    required this.imageProvider,
    this.imageBuilder,
    this.imageBuilderWithSyncInfo,
    this.previouslySeen,
    this.itemScopeKey,
    this.presentationEpoch = 0,
    this.contentIdentity,
    this.variant = LoadTransitionVariant.r5RiseUp,
    this.tuning = CoverReadyTuning.defaults,
    this.radius = 8,
    this.fit = BoxFit.cover,
    this.filterQuality = FilterQuality.medium,
    this.onFirstFrame,
    this.replayOnProviderChange = true,
    this.animateSynchronousFrame = true,
    this.playTransition = true,
  });

  /// 是否播放加载完成过渡（R1/R5）。滚动后新出现的卡片可传 false 直接终态，
  /// 避免滚动期间每张卡都在做透明度动画（每卡一个 OpacityLayer，合成开销大）。
  final bool playTransition;

  final Widget placeholder;
  final ImageProvider<Object> imageProvider;

  /// 真实卡片的单一实际出图节点。为空时使用预览兼容的内部 Image。
  final CoverMotionReadyImageBuilder? imageBuilder;
  final CoverMotionReadyImageBuilderWithSyncInfo? imageBuilderWithSyncInfo;
  final bool? previouslySeen;
  final Object? itemScopeKey;

  /// 页面展示周期序号：宿主每次显式刷新（下拉刷新等成功）递增。
  /// 直接由卡片把宿主序号传给图片层，避免只依赖 InheritedWidget 传递。
  final int presentationEpoch;

  /// 仅允许同一作品在 provider 换源时保留 gapless 旧帧。
  final Object? contentIdentity;
  final LoadTransitionVariant variant;
  final CoverReadyTuning tuning;
  final double radius;
  final BoxFit fit;
  final FilterQuality filterQuality;
  final VoidCallback? onFirstFrame;

  /// 同一显示身份已有首帧后更换 provider 时，是否重新播放 ready 动效。
  /// 关闭时仍保留首次加载的首帧和可见性闸门。
  final bool replayOnProviderChange;

  /// 同步命中解码缓存的首帧是否播放 ready 动效。
  /// 瀑布流回挂热图时直接显示终态，不用卡片入场历史推断图片是否显示。
  final bool animateSynchronousFrame;

  @override
  State<CoverMotionReadyOverlay> createState() =>
      _CoverMotionReadyOverlayState();
}

class _CoverMotionReadyOverlayState extends State<CoverMotionReadyOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  ValueListenable<bool>? _readyAllowed;
  bool _reportedFrame = false;
  bool _imageFrameAvailable = false;
  bool _startScheduled = false;
  bool _terminalStateScheduled = false;
  bool _reduceMotion = false;
  bool _previouslySeen = false;
  bool _imageFailed = false;
  bool _holdPreviousFrame = false;
  bool _hasDisplayedFrame = false;
  bool _replayAfterHeldFrame = true;
  bool _activityStateInitialized = false;
  Object? _presentationScopeKey;
  bool _presentationReplayPending = false;
  bool _frameCacheStatusCaptured = true;
  bool _frameWasReadyAtAttach = false;
  bool _pendingFrameWasSynchronous = false;
  ImageProvider<Object>? _frameCacheProbeProvider;
  int _frameCacheProbeGeneration = 0;
  int _frameGeneration = 0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
    _reset();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncCardActivity();
    _syncReduceMotion(MediaQuery.maybeDisableAnimationsOf(context) == true);
  }

  @override
  void didUpdateWidget(covariant CoverMotionReadyOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    final providerChanged = oldWidget.imageProvider != widget.imageProvider;
    final identityChanged = oldWidget.contentIdentity != widget.contentIdentity;
    final scopeChanged = oldWidget.itemScopeKey != widget.itemScopeKey;
    final styleChanged = oldWidget.variant != widget.variant ||
        oldWidget.tuning != widget.tuning;
    if (providerChanged || identityChanged || styleChanged) {
      final preserveGaplessFrame = providerChanged &&
          !identityChanged &&
          !styleChanged &&
          _hasDisplayedFrame;
      if (identityChanged || styleChanged) _hasDisplayedFrame = false;
      _reset(
        preserveVisibleFrame: preserveGaplessFrame,
        replayAfterHeldFrame: widget.replayOnProviderChange,
      );
      _startIfAllowed();
    }
    if (identityChanged || scopeChanged) {
      _previouslySeen = _seenAtCurrentScope();
      _frameCacheProbeGeneration++;
      _frameCacheProbeProvider = null;
      _frameCacheStatusCaptured = true;
      _frameWasReadyAtAttach = false;
      if (_previouslySeen && (providerChanged || identityChanged)) {
        _captureExistingFrameStatus();
      }
    } else if (providerChanged && _previouslySeen) {
      _frameCacheProbeProvider = null;
      _captureExistingFrameStatus();
    }
    if (oldWidget.presentationEpoch != widget.presentationEpoch) {
      // 宿主显式刷新（成功）后，已显示的图片层也要重播 R1；不依赖
      // InheritedWidget 的传递顺序，直接比较本轮传入的周期序号。
      _presentationReplayPending = true;
      _controller.stop();
      _controller.value = 0;
      if (_imageFrameAvailable) _startIfAllowed();
    }
  }

  void _syncCardActivity() {
    final activity = CoverMotionCardActivity.maybeOf(context);
    final nextReadyAllowed = activity?.readyAllowed;
    if (!identical(_readyAllowed, nextReadyAllowed)) {
      _readyAllowed?.removeListener(_onReadyAllowedChanged);
      _readyAllowed = nextReadyAllowed;
      _readyAllowed?.addListener(_onReadyAllowedChanged);
    }
    if (!_activityStateInitialized) {
      _activityStateInitialized = true;
      _presentationScopeKey = activity?.presentationScopeKey;
      _previouslySeen = _seenAtCurrentScope();
      if (_previouslySeen) _captureExistingFrameStatus();
      // 下拉刷新等显式展示周期会让卡片图片层随 displayScope 重建；重建后的
      // 新 state 首次挂载时无法通过「presentationScopeKey 是否变化」识别周期，
      // 这里用宿主的周期序号补上：首次进入为 0，刷新过一次后 >0。
      if ((activity?.presentationEpoch ?? 0) > 0) {
        _presentationReplayPending = true;
      }
    } else if (_presentationScopeKey != activity?.presentationScopeKey) {
      _presentationScopeKey = activity?.presentationScopeKey;
      _presentationReplayPending = true;
      _previouslySeen = _seenAtCurrentScope();
      _controller.stop();
      _controller.value = 0;
      if (_imageFrameAvailable) _startIfAllowed();
    }
    _startIfAllowed();
  }

  bool _seenAtCurrentScope() =>
      widget.previouslySeen ??
      (CoverMotionCardActivity.maybeOf(context)?.previouslySeen ?? false);

  void _syncReduceMotion(bool next) {
    if (_reduceMotion == next) return;
    _reduceMotion = next;
    if (next) _scheduleTerminalState();
  }

  void _captureExistingFrameStatus() {
    if (!_previouslySeen ||
        _frameCacheProbeProvider == widget.imageProvider) {
      return;
    }
    final provider = widget.imageProvider;
    _frameCacheProbeProvider = provider;
    _frameCacheStatusCaptured = false;
    _frameWasReadyAtAttach = false;
    final generation = ++_frameCacheProbeGeneration;
    final configuration = createLocalImageConfiguration(context);
    if (provider is CoverDecodeTarget) {
      final key = provider.synchronousCacheKeyForStatus(configuration);
      if (key != null) {
        _completeFrameCacheProbe(
          provider,
          generation,
          PaintingBinding.instance.imageCache.statusForKey(key),
        );
        return;
      }
    }
    unawaited(provider
        .obtainCacheStatus(
          configuration: configuration,
          handleError: (Object _, StackTrace? __) {},
        )
        .then<void>((status) =>
            _completeFrameCacheProbe(provider, generation, status),
            onError: (Object _, StackTrace __) =>
                _completeFrameCacheProbe(provider, generation, null)));
  }

  void _completeFrameCacheProbe(
    ImageProvider<Object> provider,
    int generation,
    ImageCacheStatus? status,
  ) {
    if (!mounted ||
        generation != _frameCacheProbeGeneration ||
        provider != widget.imageProvider) {
      return;
    }
    _frameWasReadyAtAttach = status != null &&
        !status.pending &&
        (status.keepAlive || status.live);
    _frameCacheStatusCaptured = true;
    if (_reportedFrame) {
      _continueAfterFirstFrame(_pendingFrameWasSynchronous);
    }
  }

  void _reset({
    bool preserveVisibleFrame = false,
    bool replayAfterHeldFrame = true,
  }) {
    _frameGeneration++;
    _controller.stop();
    _reportedFrame = false;
    _imageFrameAvailable = false;
    _pendingFrameWasSynchronous = false;
    _holdPreviousFrame = preserveVisibleFrame;
    _replayAfterHeldFrame = replayAfterHeldFrame;
    _startScheduled = false;
    _terminalStateScheduled = false;
    _imageFailed = false;
    final duration = CoverReadySpec.durationFor(
      widget.variant,
      tuning: widget.tuning,
    );
    _controller.duration = duration;
    _controller.value =
        preserveVisibleFrame || duration == Duration.zero ? 1 : 0;
  }

  void _onFrame({bool synchronouslyLoaded = false}) {
    if (_reportedFrame) return;
    _reportedFrame = true;
    _imageFrameAvailable = true;
    _hasDisplayedFrame = true;
    _pendingFrameWasSynchronous = synchronouslyLoaded;
    // 占位层以「是否已拿到首帧」为存在条件，而首帧回调发生在图片的 build
    // 阶段：这里安排帧后重建，保证无动画路径（R4 硬切、减少动态、同步缓存
    // 终态）也能在下一次绘制前移除占位层，静态卡不会残留。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
    widget.onFirstFrame?.call();
    if (_previouslySeen && !synchronouslyLoaded && !_frameCacheStatusCaptured) {
      return;
    }
    _continueAfterFirstFrame(synchronouslyLoaded);
  }

  void _continueAfterFirstFrame(bool synchronouslyLoaded) {
    final presentationReplay = _presentationReplayPending;
    // 异步帧探测会再次回调到这里；若动画已启动，不得再调度终态打断它。
    if (_controller.isAnimating) return;
    // 滚动/分页后新出现的卡片不播异步过渡（刷新周期重播除外）：直接终态，
    // 避免滚动期间每张卡各持一个 OpacityLayer。同步缓存帧仍按
    // animateSynchronousFrame 判断（回挂不重播）。
    if (!widget.playTransition && !presentationReplay && !synchronouslyLoaded) {
      _scheduleTerminalState();
      return;
    }
    if (synchronouslyLoaded &&
        !widget.animateSynchronousFrame &&
        !presentationReplay) {
      _scheduleTerminalState();
      return;
    }
    if (_previouslySeen &&
        (synchronouslyLoaded || _frameWasReadyAtAttach) &&
        !presentationReplay) {
      _scheduleTerminalState();
      return;
    }
    if (_holdPreviousFrame) {
      _holdPreviousFrame = false;
      if (_replayAfterHeldFrame) {
        final generation = _frameGeneration;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || generation != _frameGeneration) return;
          _controller.stop();
          final duration = CoverReadySpec.durationFor(
            widget.variant,
            tuning: widget.tuning,
          );
          _controller.value = duration == Duration.zero ? 1 : 0;
          _startIfAllowed();
        });
        return;
      }
    }
    _startIfAllowed();
  }

  void _onReadyAllowedChanged() => _startIfAllowed();

  bool get _readyMayStart => _readyAllowed?.value ?? true;

  void _startIfAllowed() {
    if (!mounted || !_imageFrameAvailable) return;
    if (_reduceMotion || widget.variant == LoadTransitionVariant.r4HardCut) {
      _scheduleTerminalState();
      return;
    }
    // 显式展示周期（下拉刷新等）的重播 pending 必须先被消费：此时 controller
    // 可能已被本重建中的 `_reset` 抬回 1，不能按「已到终态」早退，否则 pending
    // 永远清不掉、同身份封面不会再播 R1。普通热缓存回挂没有 pending，仍走既有
    // value>=1 早退，维持同步热帧直接终态的设计。
    if (!_readyMayStart ||
        _controller.isAnimating ||
        (_controller.value >= 1 && !_presentationReplayPending)) {
      return;
    }
    if (_startScheduled) return;
    _startScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _startScheduled = false;
      if (!mounted || !_imageFrameAvailable) return;
      if (_reduceMotion || widget.variant == LoadTransitionVariant.r4HardCut) {
        _scheduleTerminalState();
        return;
      }
      if (!_readyMayStart ||
          _controller.isAnimating ||
          (_controller.value >= 1 && !_presentationReplayPending)) {
        return;
      }
      _presentationReplayPending = false;
      _controller.stop();
      _controller.value = 0;
      unawaited(_controller.forward(from: 0));
    });
  }

  void _scheduleTerminalState() {
    if (!mounted || _controller.value == 1 || _terminalStateScheduled) return;
    _presentationReplayPending = false;
    _terminalStateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _terminalStateScheduled = false;
      if (!mounted) return;
      _controller.stop();
      _controller.value = 1;
    });
  }

  @override
  void dispose() {
    _readyAllowed?.removeListener(_onReadyAllowedChanged);
    _controller.dispose();
    super.dispose();
  }

  Widget _buildImage(BuildContext context) {
    final syncAwareBuilder = widget.imageBuilderWithSyncInfo;
    if (syncAwareBuilder != null) {
      return syncAwareBuilder(
          context,
          (synchronouslyLoaded) =>
              _onFrame(synchronouslyLoaded: synchronouslyLoaded));
    }
    final builder = widget.imageBuilder;
    if (builder != null) return builder(context, () => _onFrame());
    return Image(
      image: widget.imageProvider,
      fit: widget.fit,
      width: double.infinity,
      height: double.infinity,
      filterQuality: widget.filterQuality,
      gaplessPlayback: true,
      frameBuilder: (context, child, frame, synchronous) {
        if (frame != null || synchronous) {
          _onFrame(synchronouslyLoaded: synchronous);
        }
        return child;
      },
      errorBuilder: (_, error, stackTrace) {
        if (!_imageFailed) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || _imageFailed) return;
            setState(() => _imageFailed = true);
          });
        }
        return const SizedBox.expand();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_imageFailed) return const SizedBox.expand();
    final image = _buildImage(context);
    final variant = widget.variant;
    final curve = CoverReadySpec.curveFor(variant);
    final scaleFrom =
        CoverReadySpec.scaleFromFor(variant, tuning: widget.tuning);
    final rise = CoverReadySpec.translateYFor(variant);
    final placeholderColor = Theme.of(context).colorScheme.secondaryContainer;
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: AnimatedBuilder(
        animation: _controller,
        child: image,
        builder: (context, child) {
          final progress = curve.transform(_controller.value.clamp(0.0, 1.0));
          final scale = scaleFrom + (1 - scaleFrom) * progress;
          final translateY = rise * (1 - progress);
          return Stack(
            fit: StackFit.expand,
            children: [
              // 占位底只在两种情况下存在：还没拿到首帧（加载态），或过渡动画
              // 尚未完成（R1 要从占位色淡入）。过渡完成后立即移除，静止/滚动的
              // 终态卡零占位层；卡片空间由外层比例预留，不会跳变。
              if (!_imageFrameAvailable || _controller.value < 1)
                ColoredBox(
                  color: placeholderColor,
                  child: widget.placeholder,
                ),
              Opacity(
                opacity:
                    variant == LoadTransitionVariant.r4HardCut ? 1 : progress,
                child: Transform(
                  alignment: Alignment.center,
                  transform: Matrix4.diagonal3Values(scale, scale, 1.0)
                    ..setTranslationRaw(0.0, translateY, 0.0),
                  child: child,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
