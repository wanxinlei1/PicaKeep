import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../cover_motion_settings.dart';
import 'cover_motion_activity.dart';
import 'cover_motion_spec.dart';
import 'cover_motion_stagger.dart';
export 'cover_motion_activity.dart';
export 'cover_ready_overlay.dart';

/// 页面级动效上下文。
class CoverMotionScope extends InheritedWidget {
  const CoverMotionScope({
    super.key,
    required this.enabled,
    required this.initialFrame,
    required this.playedIds,
    this.settings,
    this.scrollTick,
    this.entranceCoordinator,
    this.itemScopeKey,
    this.presentationScopeKey,
    this.presentationEpoch = 0,
    this.lateEntranceClosed = false,
    this.playOnce = true,
    required super.child,
  });

  final bool enabled;
  final bool initialFrame;
  final Set<String> playedIds;
  final CoverMotionSettings? settings;
  final ValueListenable<int>? scrollTick;
  final CoverMotionEntranceCoordinator? entranceCoordinator;
  final Object? itemScopeKey;
  final Object? presentationScopeKey;

  /// 页面展示周期序号：宿主每切换一次 [presentationScopeKey] 递增。
  final int presentationEpoch;

  /// 首屏入场窗口是否已关闭（首帧后约 300ms）。true 后滚动/分页新出现的
  /// 瀑布流卡片不再播整卡入场；首屏窗口内构建完成的卡片仍可播一次。
  final bool lateEntranceClosed;
  final bool playOnce;

  static CoverMotionScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CoverMotionScope>();

  static CoverMotionScope of(BuildContext context) {
    final scope = maybeOf(context);
    assert(scope != null, 'CoverMotionScope is required above this widget.');
    return scope!;
  }

  @override
  bool updateShouldNotify(CoverMotionScope oldWidget) =>
      enabled != oldWidget.enabled ||
      initialFrame != oldWidget.initialFrame ||
      !identical(playedIds, oldWidget.playedIds) ||
      settings != oldWidget.settings ||
      scrollTick != oldWidget.scrollTick ||
      entranceCoordinator != oldWidget.entranceCoordinator ||
      itemScopeKey != oldWidget.itemScopeKey ||
      presentationScopeKey != oldWidget.presentationScopeKey ||
      presentationEpoch != oldWidget.presentationEpoch ||
      lateEntranceClosed != oldWidget.lateEntranceClosed ||
      playOnce != oldWidget.playOnce;
}

/// 页面宿主：持有跨滚动销毁/重建的已播集合和错峰协调器。
class CoverMotionPageHost extends StatefulWidget {
  const CoverMotionPageHost({
    super.key,
    required this.child,
    this.settings,
    this.itemScopeKey,
    this.presentationScopeKey,
    this.playedMemoryOwner,
    this.suppressInitialEntrance = true,
    this.playOnce = true,
  });

  final Widget child;
  final CoverMotionSettings? settings;
  final Object? itemScopeKey;
  final Object? presentationScopeKey;
  final bool suppressInitialEntrance;
  final bool playOnce;

  /// 页面实例身份：传入后已播集合按它跨宿主重建保留。
  ///
  /// 宿主 `State` 会因整页刷新（例如本地数据变更触发的 app 级 `updater`）被
  /// 销毁重建；不传时已播集合只活在 State 内，重建后已显示卡会重播入场（列表
  /// 卡没有瀑布流的首屏窗口门控，表现最明显）。传入页面生命周期对象（如页面
  /// 的 `StateController`）即可在重建间共享：同一页面实例的重建沿用记录，而
  /// 页面真正重新进入（新对象）时自然从空集合开始，首屏入场照常只播一次。
  /// 用 [Expando] 关联，不持有该对象，也不阻止其回收。
  final Object? playedMemoryOwner;

  /// 按页面实例保存已播 itemId。
  static Expando<Set<String>> _playedMemory = Expando<Set<String>>();

  /// 兼容既有测试的清理入口：重置进程内全部页面实例的已播记忆。
  @visibleForTesting
  static void debugClearPlayedMemory() {
    _playedMemory = Expando<Set<String>>();
  }

  @override
  State<CoverMotionPageHost> createState() => _CoverMotionPageHostState();
}

class _CoverMotionPageHostState extends State<CoverMotionPageHost>
    with SingleTickerProviderStateMixin {
  late CoverMotionSettings _settings;
  late CoverMotionEntranceCoordinator _coordinator;
  Set<String> _playedIds = <String>{};
  Object? _itemScopeKey;
  Object? _presentationScopeKey;
  int _presentationEpoch = 0;
  bool _initialFrame = true;
  bool _lateEntranceClosed = false;
  Timer? _lateEntranceTimer;

  /// 绑定页面实例的已播集合；不传 owner 时用本 State 私有集合。
  Set<String> _bindPlayedIds(Object? owner) {
    if (owner == null) return <String>{};
    return CoverMotionPageHost._playedMemory[owner] ??= <String>{};
  }

  @override
  void initState() {
    super.initState();
    _settings = widget.settings ?? readCoverMotionSettings();
    _playedIds = _bindPlayedIds(widget.playedMemoryOwner);
    _itemScopeKey = widget.itemScopeKey;
    _presentationScopeKey = widget.presentationScopeKey;
    _coordinator = CoverMotionEntranceCoordinator(
      vsync: this,
      playedIds: _playedIds,
      waveDuration: _waveDurationFor(_settings),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_initialFrame) return;
      setState(() => _initialFrame = false);
      // 首屏入场窗口在「用户第一次滚动」时关闭（见 build 的 ScrollNotification
      // 监听），另加 10s 兜底，避免长期停留后新挂载的卡仍播入场。
      _lateEntranceTimer = Timer(const Duration(seconds: 10), () {
        if (!mounted || _lateEntranceClosed) return;
        setState(() => _lateEntranceClosed = true);
      });
    });
  }

  @override
  void didUpdateWidget(covariant CoverMotionPageHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldSettings = _settings;
    if (widget.settings != null) {
      if (widget.settings != oldWidget.settings) {
        _settings = widget.settings!;
      }
    } else {
      // 无显式覆盖时，父树刷新（例如从动效设置页返回）要读取最新持久化值。
      final persisted = readCoverMotionSettings();
      if (persisted != _settings) _settings = persisted;
    }
    if (_settings != oldSettings) {
      _coordinator.updateWaveDuration(_waveDurationFor(_settings));
    }
    if (widget.itemScopeKey != _itemScopeKey) {
      _itemScopeKey = widget.itemScopeKey;
      _coordinator.resetPlayed();
      _initialFrame = false;
    }
    if (widget.playedMemoryOwner != oldWidget.playedMemoryOwner) {
      // 页面实例身份变化（极少见）：换到新实例的已播集合，并重建协调器。
      // 这是「另一个页面」，允许它播自己的首屏入场。
      _coordinator.dispose();
      _playedIds = _bindPlayedIds(widget.playedMemoryOwner);
      _coordinator = CoverMotionEntranceCoordinator(
        vsync: this,
        playedIds: _playedIds,
        waveDuration: _waveDurationFor(_settings),
      );
      _initialFrame = true;
      _lateEntranceClosed = false;
      _lateEntranceTimer?.cancel();
    }
    if (widget.presentationScopeKey != _presentationScopeKey) {
      _presentationEpoch++;
    }
    _presentationScopeKey = widget.presentationScopeKey;
  }

  Duration _waveDurationFor(CoverMotionSettings settings) {
    var longest = CoverMotionEntranceCoordinator.defaultWaveDuration;
    void include(CoverMotionStyleSettings style, {required bool isList}) {
      final variant = style.entrance.variant;
      if (variant == null) return;
      if (variant != CoverMotionVariant.v4Stagger &&
          variant != CoverMotionVariant.v6Stagger) {
        return;
      }
      final lastIndex = variant == CoverMotionVariant.v4Stagger
          ? CoverMotionSpec.v4MaxStaggerSteps
          : CoverMotionSpec.v6MaxStaggerSteps;
      final motion = CoverMotionSpec.itemDurationFor(
        variant,
        isList: isList,
        v4: style.v4Tuning,
      );
      final delay = CoverMotionSpec.staggerDelayFor(
        variant,
        lastIndex,
        v4: style.v4Tuning,
      );
      final window = motion + delay;
      if (window > longest) longest = window;
    }

    include(settings.list, isList: true);
    include(settings.waterfall, isList: false);
    return longest;
  }

  @override
  void dispose() {
    _lateEntranceTimer?.cancel();
    _coordinator.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CoverMotionScope(
        enabled: _settings.enabled,
        initialFrame: widget.suppressInitialEntrance && _initialFrame,
        playedIds: _playedIds,
        settings: _settings,
        entranceCoordinator: _coordinator,
        itemScopeKey: _itemScopeKey,
        presentationScopeKey: _presentationScopeKey,
        presentationEpoch: _presentationEpoch,
        lateEntranceClosed: _lateEntranceClosed,
        playOnce: widget.playOnce,
        child: NotificationListener<ScrollNotification>(
          // 用户第一次滚动后关闭整卡入场窗口：首屏（滚动前）出现的卡仍正常播一次，
          // 滚动/分页后新出现的卡直接终态。程序化恢复位置也按滚动处理。
          onNotification: (notification) {
            // 只有用户拖拽/用户滚动才关闭窗口；程序化 jumpTo/恢复位置不算，
            // 否则「慢图首帧晚到」这类首次展示会被误判成滚动后的卡。
            if (!_lateEntranceClosed &&
                ((notification is ScrollStartNotification &&
                        notification.dragDetails != null) ||
                    notification is UserScrollNotification)) {
              _lateEntranceTimer?.cancel();
              setState(() => _lateEntranceClosed = true);
            }
            return false;
          },
          child: widget.child,
        ),
      );
}

/// 负责一张卡片的首次可见入场。图片加载过渡由卡片自己的图片层处理。
class CoverMotionEntrance extends StatefulWidget {
  const CoverMotionEntrance({
    super.key,
    required this.child,
    required this.itemId,
    this.variant,
    this.isList = true,
    this.brief = false,
    this.v4Tuning,
    this.entranceEnabled,
    this.playOnce,
    this.entranceMotionOnly = false,
  });

  final Widget child;
  final String itemId;
  final CoverMotionVariant? variant;
  final bool isList;
  final bool brief;
  final CoverMotionV4Tuning? v4Tuning;
  final bool? entranceEnabled;
  final bool? playOnce;
  final bool entranceMotionOnly;

  @override
  State<CoverMotionEntrance> createState() => _CoverMotionEntranceState();
}

class _CoverMotionEntranceState extends State<CoverMotionEntrance>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  final ValueNotifier<bool> _readyAllowed = ValueNotifier<bool>(false);
  Timer? _delayTimer;
  ScrollPosition? _scrollPosition;
  bool _visibilityCheckScheduled = false;
  CoverMotionStaggeredWaveProgress? _waveProgress;
  bool _started = false;
  bool _visible = false;
  bool _wasPlayedAtInit = false;
  bool _capturedInitialState = false;
  Object? _capturedItemScopeKey;
  bool _reduceMotion = false;
  bool _jumpScheduled = false;
  CoverMotionEntranceCoordinator? _registeredCoordinator;
  String? _registeredItemId;

  CoverMotionScope? get _scope =>
      context.getInheritedWidgetOfExactType<CoverMotionScope>();

  CoverMotionSettings? get _settings => _scope?.settings;

  CoverMotionStyleSettings get _style => widget.isList
      ? (_settings?.list ?? CoverMotionStyleSettings.listDefaults)
      : (_settings?.waterfall ?? CoverMotionStyleSettings.waterfallDefaults);

  CoverMotionVariant get _variant =>
      widget.variant ??
      _style.entrance.variant ??
      CoverMotionVariant.v3ScaleFade;

  CoverMotionV4Tuning get _v4Tuning => widget.v4Tuning ?? _style.v4Tuning;

  bool get _enabled =>
      widget.entranceEnabled ??
      ((_scope?.enabled ?? true) &&
          (widget.variant != null || _style.entranceEnabled));

  bool get _playOnce => widget.playOnce ?? (_scope?.playOnce ?? true);

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, value: 0);
    _controller.addStatusListener(_onControllerStatus);
    WidgetsBinding.instance.addPostFrameCallback((_) => _attachAfterBuild());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = CoverMotionScope.maybeOf(context);
    if (_registeredCoordinator != scope?.entranceCoordinator) {
      _unregisterMember();
    }
    if (!_capturedInitialState) {
      _capturedInitialState = true;
      _capturedItemScopeKey = scope?.itemScopeKey;
      _wasPlayedAtInit = scope?.playedIds.contains(widget.itemId) ?? false;
    } else if (_capturedItemScopeKey != scope?.itemScopeKey) {
      _capturedItemScopeKey = scope?.itemScopeKey;
      _wasPlayedAtInit = scope?.playedIds.contains(widget.itemId) ?? false;
      _cancelDelay();
      _waveProgress
        ?..removeListener(_onWaveProgressChanged)
        ..removeStatusListener(_onWaveStatus);
      _waveProgress = null;
      _started = false;
      _visible = false;
      _readyAllowed.value = false;
      _controller.value = 0;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => _attachAfterBuild());
  }

  @override
  void didUpdateWidget(covariant CoverMotionEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.itemId != widget.itemId ||
        oldWidget.variant != widget.variant ||
        oldWidget.isList != widget.isList ||
        oldWidget.v4Tuning != widget.v4Tuning ||
        oldWidget.entranceEnabled != widget.entranceEnabled ||
        oldWidget.playOnce != widget.playOnce) {
      if (oldWidget.itemId != widget.itemId) {
        _unregisterMember();
        _wasPlayedAtInit = _scope?.playedIds.contains(widget.itemId) ?? false;
      }
      _cancelDelay();
      _waveProgress
        ?..removeListener(_onWaveProgressChanged)
        ..removeStatusListener(_onWaveStatus);
      _waveProgress = null;
      _started = false;
      _readyAllowed.value = false;
      _controller.value = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) => _attachAfterBuild());
    }
  }

  void _attachAfterBuild() {
    if (!mounted) return;
    if (_started || !_enabled) {
      _stopVisibilityTracking();
      return;
    }
    if (_reduceMotion || (_playOnce && _wasPlayedAtInit)) {
      _jumpToEnd();
      return;
    }
    final position = Scrollable.maybeOf(context)?.position;
    if (_scrollPosition != position) {
      _stopVisibilityTracking();
      _scrollPosition = position;
      _scrollPosition?.addListener(_scheduleVisibilityCheck);
    }
    _checkVisibility();
  }

  void _stopVisibilityTracking() {
    final position = _scrollPosition;
    _scrollPosition = null;
    position?.removeListener(_scheduleVisibilityCheck);
  }

  void _scheduleVisibilityCheck() {
    if (!mounted) return;
    if (_started || !_enabled) {
      _stopVisibilityTracking();
      return;
    }
    if (_visibilityCheckScheduled) return;
    _visibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityCheckScheduled = false;
      if (!mounted) return;
      if (_started || !_enabled) {
        _stopVisibilityTracking();
        return;
      }
      _checkVisibility();
    });
  }

  void _checkVisibility() {
    if (!mounted) return;
    if (_started || !_enabled) {
      _stopVisibilityTracking();
      return;
    }
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.hasSize) return;
    final topLeft = renderObject.localToGlobal(Offset.zero);
    final bottomRight = renderObject.localToGlobal(
      renderObject.size.bottomRight(Offset.zero),
    );
    final RenderObject? viewportRaw =
        RenderAbstractViewport.maybeOf(renderObject);
    if (viewportRaw is RenderBox &&
        viewportRaw.attached &&
        viewportRaw.hasSize) {
      final viewport = viewportRaw;
      final itemRect =
          renderObject.localToGlobal(Offset.zero) & renderObject.size;
      final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
      final overlap = itemRect.intersect(viewportRect);
      _visible = overlap.height > 2 && overlap.width > 2;
    } else {
      // Standalone cards (for example the settings preview) have no
      // RenderAbstractViewport. Keep their historical screen-bounds fallback.
      final screen = MediaQuery.sizeOf(context);
      _visible = bottomRight.dy > 0 &&
          topLeft.dy < screen.height &&
          bottomRight.dx > 0 &&
          topLeft.dx < screen.width;
    }
    if (!_visible) return;
    // Lists keep initial-frame suppression; waterfall cards join the first V4 wave.
    if (_scope?.initialFrame == true && widget.isList) {
      _jumpToEnd();
    } else {
      _start();
    }
  }

  void _start() {
    if (_started || !_enabled || !_visible) return;
    if (!widget.isList &&
        !_wasPlayedAtInit &&
        (_scope?.lateEntranceClosed ?? false)) {
      // 首屏入场窗口已关闭：滚动/分页后才可见的瀑布流卡直接终态。
      _jumpToEnd();
      return;
    }
    if (_playOnce && _wasPlayedAtInit) {
      _jumpToEnd();
      return;
    }
    final scope = _scope;
    final coordinator = scope?.entranceCoordinator;
    final index = coordinator?.registerMember(widget.itemId) ?? 0;
    if (index < 0) {
      _jumpToEnd();
      return;
    }
    if (coordinator != null) {
      _registeredCoordinator = coordinator;
      _registeredItemId = widget.itemId;
    }
    if (!widget.isList) {
      // Visible waterfall cards consume their entrance even if their stagger
      // delay outlives the sliver element.
      _markEntranceStarted();
    }
    final duration = CoverMotionSpec.itemDurationFor(
      _variant,
      isList: widget.isList,
      v4: _v4Tuning,
    );
    final delay = CoverMotionSpec.staggerDelayFor(
      _variant,
      index,
      v4: _v4Tuning,
    );
    _started = true;
    _stopVisibilityTracking();
    if (!widget.isList || widget.entranceMotionOnly) {
      _readyAllowed.value = true;
    }
    final wave = coordinator?.wave;
    if (wave != null &&
        (_variant == CoverMotionVariant.v4Stagger ||
            _variant == CoverMotionVariant.v6Stagger)) {
      final maxDelay = CoverMotionSpec.staggerDelayFor(
        _variant,
        _variant == CoverMotionVariant.v4Stagger
            ? CoverMotionSpec.v4MaxStaggerSteps
            : CoverMotionSpec.v6MaxStaggerSteps,
        v4: _v4Tuning,
      );
      _waveProgress = CoverMotionStaggeredWaveProgress(
        wave: wave,
        delay: delay,
        motion: duration,
        maxDelay: maxDelay,
      )
        ..addListener(_onWaveProgressChanged)
        ..addStatusListener(_onWaveStatus);
      setState(() {});
      return;
    }
    _controller.duration = duration;
    if (delay <= Duration.zero) {
      _markEntranceStarted();
      unawaited(_controller.forward(from: 0));
      return;
    }
    _delayTimer = Timer(delay, () {
      if (!mounted) return;
      _markEntranceStarted();
      unawaited(_controller.forward(from: 0));
    });
  }

  void _onControllerStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _readyAllowed.value = true;
      _scope?.entranceCoordinator?.markPlayed(widget.itemId);
    }
  }

  void _onWaveProgressChanged() {
    final waveProgress = _waveProgress;
    if (waveProgress == null) return;
    final progress = waveProgress.value;
    if (progress > 0) _markEntranceStarted();
    if (progress == 1) _markEntranceCompleted();
  }

  void _onWaveStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _onWaveProgressChanged();
  }

  void _markEntranceStarted() {
    _scope?.playedIds.add(widget.itemId);
  }

  void _markEntranceCompleted() {
    // 后续新卡会重开共享 wave；已完成卡片必须固定在终态。
    _waveProgress
      ?..removeListener(_onWaveProgressChanged)
      ..removeStatusListener(_onWaveStatus);
    _waveProgress = null;
    _controller.value = 1;
    if (!_readyAllowed.value) _readyAllowed.value = true;
    _markEntranceStarted();
    _scope?.entranceCoordinator?.markPlayed(widget.itemId);
  }

  void _scheduleJumpToEnd() {
    if (_jumpScheduled || !mounted) return;
    _jumpScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _jumpScheduled = false;
      if (mounted) _jumpToEnd();
    });
  }

  void _jumpToEnd() {
    // 直接进入终态的卡片同样记入已播集合：否则「首屏被抑制/首屏窗口关闭后
    // 直接切终态」的卡片在页面重建或回挂时会重新播放入场（2026-11-30 实机：
    // 已下载页刷新时整片卡片重播）。
    _scope?.playedIds.add(widget.itemId);
    _cancelDelay();
    _waveProgress
      ?..removeListener(_onWaveProgressChanged)
      ..removeStatusListener(_onWaveStatus);
    _waveProgress = null;
    _started = true;
    _stopVisibilityTracking();
    _controller.value = 1;
    _readyAllowed.value = true;
    _scope?.playedIds.add(widget.itemId);
    _scope?.entranceCoordinator?.markPlayed(widget.itemId);
    if (mounted) setState(() {});
  }

  void _cancelDelay() {
    _delayTimer?.cancel();
    _delayTimer = null;
  }

  /// Keep the coordinator captured while the element is mounted. Looking up an
  /// inherited scope from [dispose] is unsafe because the element may already
  /// have been detached from its ancestor chain.
  void _unregisterMember() {
    final coordinator = _registeredCoordinator;
    final itemId = _registeredItemId;
    _registeredCoordinator = null;
    _registeredItemId = null;
    if (coordinator != null && itemId != null) {
      coordinator.unregisterMember(itemId);
    }
  }

  @override
  void dispose() {
    _cancelDelay();
    _unregisterMember();
    _stopVisibilityTracking();
    _waveProgress
      ?..removeListener(_onWaveProgressChanged)
      ..removeStatusListener(_onWaveStatus);
    _controller.removeStatusListener(_onControllerStatus);
    _controller.dispose();
    _readyAllowed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shouldReduceMotion =
        MediaQuery.maybeDisableAnimationsOf(context) == true;
    if (_reduceMotion != shouldReduceMotion) {
      _reduceMotion = shouldReduceMotion;
      if (shouldReduceMotion && _enabled) _scheduleJumpToEnd();
    }
    if (!_enabled || shouldReduceMotion) {
      if (_enabled && shouldReduceMotion) _scheduleJumpToEnd();
      if (!_readyAllowed.value) _readyAllowed.value = true;
      return CoverMotionCardActivity(
        readyAllowed: _readyAllowed,
        previouslySeen: _wasPlayedAtInit,
        presentationScopeKey: _scope?.presentationScopeKey,
        presentationEpoch: _scope?.presentationEpoch ?? 0,
        child: widget.child,
      );
    }
    final animation = _waveProgress ?? _controller;
    final variant = _variant;
    final curve = CoverMotionSpec.curveFor(variant);
    final rise = CoverMotionSpec.riseFor(
      variant,
      isList: widget.isList,
      v4: _v4Tuning,
    );
    final scaleFrom = CoverMotionSpec.scaleFromFor(
      variant,
      isList: widget.isList,
    );
    return CoverMotionCardActivity(
      readyAllowed: _readyAllowed,
      previouslySeen: _wasPlayedAtInit,
      presentationScopeKey: _scope?.presentationScopeKey,
      presentationEpoch: _scope?.presentationEpoch ?? 0,
      child: AnimatedBuilder(
        animation: animation,
        child: widget.child,
        builder: (context, child) {
          final progress = curve.transform(animation.value.clamp(0.0, 1.0));
          final scale = scaleFrom + (1 - scaleFrom) * progress;
          final translateY = rise * (1 - progress);
          final opacity = widget.entranceMotionOnly ? 1.0 : progress;
          return Opacity(
            opacity: opacity,
            child: Transform(
              alignment: Alignment.center,
              // 居中缩放后再位移，使位移量不受缩放影响。
              transform: Matrix4.diagonal3Values(scale, scale, 1.0)
                ..setTranslationRaw(0.0, translateY, 0.0),
              child: child,
            ),
          );
        },
      ),
    );
  }
}
