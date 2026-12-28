/// A rate-based counter for migration progress values that can move in either
/// direction.
///
/// The displayed value follows the rate observed from real target updates. It
/// never crosses the current target, and it settles immediately when the target
/// reverses direction.
library;

import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

String _formatDecimalCount(int value) => value.toString();

/// Deterministic model behind [SmoothMigrationCountText].
///
/// Call [setTarget] with monotonic timestamps, then [advance] on each frame.
/// `shown` is fractional; [displayed] converts it to an integer without
/// crossing the target in the current direction.
class SmoothMigrationCountModel {
  SmoothMigrationCountModel({
    required int initial,
    Duration initialTime = Duration.zero,
  })  : _target = initial,
        _shown = initial.toDouble(),
        _lastTargetAt = initialTime,
        _lastAdvanceAt = initialTime;

  /// Recent target changes used to estimate the real update rate.
  static const int windowMs = 300;

  /// Maximum time used to catch up to the latest observed target after updates
  /// stop.
  static const int catchUpMs = 300;

  static const double _smoothing = 0.5;
  static const double _decayHalfLifeMs = 80;
  static const double _maxFrameMs = 50;

  final List<double> _sampleTimes = <double>[];
  final List<int> _sampleTargets = <int>[];

  int _target;
  double _shown;
  double _rate = 0;
  int _direction = 0;
  Duration _lastTargetAt;
  Duration _lastAdvanceAt;

  int get target => _target;

  double get shown => _shown;

  bool get isAnimating => _direction > 0
      ? _shown < _target
      : _direction < 0
          ? _shown > _target
          : false;

  /// Integer value suitable for display. Flooring an increasing value and
  /// ceiling a decreasing value keeps it on the safe side of the target.
  int get displayed {
    if (!isAnimating) return _target;
    if (_direction > 0) return math.min(_shown.floor(), _target);
    return math.max(_shown.ceil(), _target);
  }

  /// Changes the target and returns whether frames are still needed.
  ///
  /// Initial state is supplied to the constructor. Explicit immediate updates
  /// and direction reversals align to the new truth in one step.
  bool setTarget(
    int value,
    Duration at, {
    bool immediate = false,
  }) {
    if (immediate) {
      settle(value, at);
      return false;
    }
    if (value == _target) return isAnimating;

    final nextDirection = value > _target ? 1 : -1;
    if (_direction != 0 && nextDirection != _direction) {
      settle(value, at);
      return false;
    }

    final intervalMs = _msSince(_lastTargetAt, at);
    final previousTarget = _target;
    _target = value;
    _direction = nextDirection;
    _lastTargetAt = at;
    _sampleTimes.add(_ms(at));
    _sampleTargets.add(value);
    _pruneSamples(at);

    final measured = _windowRate() ??
        (intervalMs > 0 ? (value - previousTarget).abs() / intervalMs : null);
    if (measured != null && measured.isFinite) {
      final cold = intervalMs > windowMs;
      _rate = cold || _rate <= 0 || _sampleTimes.length < 3
          ? measured
          : _rate + (measured - _rate) * _smoothing;
    }
    return isAnimating;
  }

  /// Advances by the observed rate and returns whether another frame is needed.
  bool advance(Duration at) {
    if (!isAnimating) {
      _shown = _target.toDouble();
      _direction = 0;
      return false;
    }

    final elapsedMs = _msSince(_lastAdvanceAt, at);
    _lastAdvanceAt = at;
    if (elapsedMs <= 0) return true;

    final stalledMs = _msSince(_lastTargetAt, at);
    if (stalledMs >= windowMs + catchUpMs) {
      settle(_target, at);
      return false;
    }
    if (stalledMs > windowMs) {
      _rate *= math
          .pow(0.5, math.min(elapsedMs, _maxFrameMs) / _decayHalfLifeMs)
          .toDouble();
    }

    final gap = (_target - _shown).abs();
    final dtMs = math.min(elapsedMs, _maxFrameMs);
    final remainingMs = windowMs + catchUpMs - stalledMs;
    final catchUpStep = gap * dtMs / math.max(remainingMs, dtMs);
    final step = math.max(_rate * dtMs, catchUpStep);
    if (step >= gap) {
      settle(_target, at);
      return false;
    }

    _shown += _direction * step;
    return true;
  }

  /// Aligns to an exact value and clears all rate history.
  void settle(int value, Duration at) {
    _target = value;
    _shown = value.toDouble();
    _rate = 0;
    _direction = 0;
    _lastTargetAt = at;
    _lastAdvanceAt = at;
    _sampleTimes.clear();
    _sampleTargets.clear();
  }

  void _pruneSamples(Duration at) {
    final cutoff = _ms(at) - windowMs;
    while (_sampleTimes.length > 1 && _sampleTimes.first < cutoff) {
      _sampleTimes.removeAt(0);
      _sampleTargets.removeAt(0);
    }
  }

  double? _windowRate() {
    if (_sampleTimes.length < 2) return null;
    final span = _sampleTimes.last - _sampleTimes.first;
    if (span <= 0) return null;
    return (_sampleTargets.last - _sampleTargets.first).abs() / span;
  }

  static double _ms(Duration value) => value.inMicroseconds / 1000.0;

  static double _msSince(Duration from, Duration to) => _ms(to - from);
}

/// Text that smoothly follows increasing or decreasing integer progress.
class SmoothMigrationCountText extends StatefulWidget {
  const SmoothMigrationCountText({
    super.key,
    required this.value,
    this.formatter = _formatDecimalCount,
    this.style,
    this.immediate = false,
  });

  final int value;
  final String Function(int value) formatter;
  final TextStyle? style;

  /// Aligns to [value] immediately instead of animating toward it.
  final bool immediate;

  @override
  State<SmoothMigrationCountText> createState() =>
      _SmoothMigrationCountTextState();
}

class _SmoothMigrationCountTextState extends State<SmoothMigrationCountText>
    with SingleTickerProviderStateMixin {
  late final SmoothMigrationCountModel _count;
  Ticker? _ticker;

  Duration get _now => SchedulerBinding.instance.currentFrameTimeStamp;

  Ticker get _tickerHandle => _ticker ??= createTicker(_onTick);

  @override
  void initState() {
    super.initState();
    _count =
        SmoothMigrationCountModel(initial: widget.value, initialTime: _now);
  }

  @override
  void didUpdateWidget(covariant SmoothMigrationCountText oldWidget) {
    super.didUpdateWidget(oldWidget);
    final animating = _count.setTarget(
      widget.value,
      _now,
      immediate: widget.immediate,
    );
    if (animating) {
      _startTicker();
    } else {
      _stopTicker();
    }
  }

  @override
  void dispose() {
    _stopTicker();
    _ticker?.dispose();
    super.dispose();
  }

  void _startTicker() {
    final ticker = _tickerHandle;
    if (!ticker.isActive) ticker.start();
  }

  void _stopTicker() {
    final ticker = _ticker;
    if (ticker != null && ticker.isActive) ticker.stop();
  }

  void _onTick(Duration _) {
    if (!_count.advance(_now)) _stopTicker();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => Text(
        widget.formatter(_count.displayed),
        style: widget.style,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        softWrap: false,
      );
}
