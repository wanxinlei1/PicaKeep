import 'package:flutter/animation.dart';
import 'package:flutter/foundation.dart';

import 'cover_motion_spec.dart';

/// 一个场景内供 V4/V6 共用的批序号。
class CoverMotionBatchClock extends ChangeNotifier {
  int _serial = 0;

  int get serial => _serial;

  int next() {
    _serial++;
    notifyListeners();
    return _serial;
  }

  void reset() {
    _serial = 0;
    notifyListeners();
  }
}

/// 管理瀑布流入场顺序、共享波和有限长度的已播集合。
///
/// `vsync` 由页面宿主提供。没有宿主时协调器仍可用于分配错峰位，卡片
/// 会退化为各自的控制器，不会因为缺少页面上下文而阻塞构建。
class CoverMotionEntranceCoordinator extends ChangeNotifier {
  static const Duration defaultWaveDuration = Duration(milliseconds: 680);

  CoverMotionEntranceCoordinator({
    TickerProvider? vsync,
    required Set<String> playedIds,
    Duration waveDuration = defaultWaveDuration,
  })  : _played = playedIds,
        _waveController = vsync == null
            ? null
            : AnimationController(
                vsync: vsync,
                duration: waveDuration,
              ),
        _waveDuration = waveDuration;

  final Set<String> _played;
  final AnimationController? _waveController;
  Duration _waveDuration;
  final Map<String, int> _members = <String, int>{};
  final ValueNotifier<int> _batchTick = ValueNotifier<int>(0);
  int _nextIndex = 0;

  Set<String> get playedIds => Set<String>.unmodifiable(_played);

  ValueListenable<int> get batchTick => _batchTick;

  Animation<double>? get wave => _waveController;

  Duration get waveDuration => _waveDuration;

  bool get isWaveAnimating => _waveController?.isAnimating ?? false;

  bool isPlayed(String id) => _played.contains(id);

  /// Apply settings to the next shared wave without changing an active wave.
  void updateWaveDuration(Duration duration) {
    if (duration <= Duration.zero || duration == _waveDuration) return;
    _waveDuration = duration;
    if (!isWaveAnimating) _waveController?.duration = duration;
  }

  int registerMember(String id) {
    if (_played.contains(id)) return -1;
    final wave = _waveController;
    final startsNewWave = wave != null && !wave.isAnimating;
    if (startsNewWave) {
      _nextIndex = 0;
      _members.clear();
      wave.duration = _waveDuration;
    }
    final index = _members.putIfAbsent(id, () => _nextIndex++);
    if (startsNewWave) {
      _batchTick.value++;
      wave.forward(from: 0);
    }
    return index;
  }

  void markPlayed(String id) {
    _members.remove(id);
    if (_played.add(id)) {
      notifyListeners();
    }
  }

  void unregisterMember(String id) => _members.remove(id);

  void resetPlayed() {
    _played.clear();
    _members.clear();
    _nextIndex = 0;
    _waveController?.stop();
    _batchTick.value++;
    notifyListeners();
  }

  @override
  void dispose() {
    _played.clear();
    _members.clear();
    _batchTick.dispose();
    _waveController?.dispose();
    super.dispose();
  }
}

/// 把共享波进度换算成本卡的延迟进度。
class CoverMotionStaggeredWaveProgress extends Animation<double> {
  CoverMotionStaggeredWaveProgress({
    required this.wave,
    required this.delay,
    required this.motion,
    required this.maxDelay,
    this.pending = false,
  });

  final Animation<double> wave;
  final Duration delay;
  final Duration motion;
  final Duration maxDelay;
  bool pending;

  double _progressOf(double waveValue) {
    final motionUs = motion.inMicroseconds;
    if (motionUs <= 0) return 1;
    final windowUs = motionUs + maxDelay.inMicroseconds;
    final elapsedUs = (waveValue.clamp(0.0, 1.0) * windowUs).round();
    final localUs = elapsedUs - delay.inMicroseconds;
    if (localUs <= 0) return 0;
    return (localUs / motionUs).clamp(0.0, 1.0);
  }

  @override
  double get value => pending ? 0 : _progressOf(wave.value);

  @override
  AnimationStatus get status => wave.status;

  @override
  void addListener(VoidCallback listener) => wave.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => wave.removeListener(listener);

  @override
  void addStatusListener(AnimationStatusListener listener) =>
      wave.addStatusListener(listener);

  @override
  void removeStatusListener(AnimationStatusListener listener) =>
      wave.removeStatusListener(listener);
}

Duration coverMotionStaggerDelay(
  CoverMotionVariant variant,
  int index, {
  CoverMotionV4Tuning tuning = CoverMotionV4Tuning.defaults,
}) =>
    CoverMotionSpec.staggerDelayFor(variant, index, v4: tuning);
