import 'dart:math' as math;

/// 直译自 TwinTrack 的滑窗速度采样器
/// （`TwinTrack/lib/features/transfer/domain/speed_sampler.dart`）。
///
/// 设计要点（与上游逐条一致）：
/// - 时钟可注入，纯 Dart 单测不需要 sleep；
/// - **50 ms 内的写入合并**，避免每 8 KiB 生成一个样本；
/// - **500 ms 才重算一次**，窗口 **2 s**；
/// - **只对下降做 0.8/0.2 平滑，上升立即体现**；
/// - 展示速度加 `min(v/12, 5 MiB)` 的估算，避免 UI 数字跳变。
///
/// 与上游的**唯一**差异是 [markStart]：上游在写入侧直接 `add(delta)`，第一个
/// 字节写入的时刻天然就是窗口起点；迁移壳拿到的是"已写累积值"，只能在首个
/// 带字节的上报帧补一个 0 字节基准点，否则首个增量样本的跨度恒为 0。
///
/// 为什么整体照搬而不是"参考思路自己写"：
/// 本项目的壳层之前用的是"累积值 + 回退检测"的方案，而累积值在多 worker
/// 并发下会被轮流覆盖 ⇒ 一旦回退就清空窗口 ⇒ 面板反复在「速度计算中」和
/// 数字之间跳。上游的方案吃的是**增量**（`add(delta)`），从结构上就不存在
/// 这个问题。
class SpeedSampler {
  SpeedSampler({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  /// 50 ms 内的写入合并到同一个样本。
  static const int speedSampleMergeMs = 50;

  /// 重算节流：500 ms 一次。
  static const int speedRecomputeMs = 500;

  /// 滑窗长度 2 s。
  static const int speedWindowMs = 2000;

  /// 冷启动至少要有 200 ms 的跨度才给速度（否则分母太小、数字爆炸）。
  static const int speedColdStartMs = 200;

  /// 展示放大：v/12，上限 5 MiB。
  static const int speedBoostDivisor = 12;
  static const int speedBoostCap = 5 * 1024 * 1024;

  static const double speedSmoothNew = 0.8;
  static const double speedSmoothOld = 0.2;

  final DateTime Function() _clock;
  final List<_Sample> _samples = <_Sample>[];

  DateTime? _lastRecompute;
  double _speed = 0;
  double _rawSpeed = 0;
  bool _coldStart = true;

  /// 供测试和诊断观察合并结果；生产代码不应依赖样本数。
  int get sampleCount => _samples.length;

  /// 记录一次实际写盘**增量**字节数。非正数不产生采样点。
  void add(int deltaBytes) {
    if (deltaBytes <= 0) return;
    final now = _clock();
    final last = _samples.isEmpty ? null : _samples.last;
    if (last != null &&
        now.difference(last.time).inMilliseconds < speedSampleMergeMs) {
      last.bytes += deltaBytes;
    } else {
      _samples.add(_Sample(now, deltaBytes));
    }
    _recompute(now);
  }

  /// 记录一个**零字节**的时间基准，供首个增量样本计算跨度。
  ///
  /// 上游是在写入侧逐块 `add`，第一块写入就自然成为窗口起点；迁移壳拿不到
  /// "开始写第一个字节"的时刻，只能在首个带字节的上报帧补一个基准点。
  /// 不加这个点，首个增量样本的跨度恒为 0（冷启动直接判 0），速度要等第三个
  /// 上报帧才可能出现 —— M4 按条目完成才上报时就是好几秒的「速度: —」。
  ///
  /// 只建基准、不加字节、不触发重算；已有样本时是 no-op。
  void markStart() {
    if (_samples.isNotEmpty) return;
    _samples.add(_Sample(_clock(), 0));
  }

  /// 平滑后的字节/秒。
  double get bytesPerSecond => _speed;

  /// 最近一次重算得到的未平滑值（诊断用）。
  double get rawBytesPerSecond => _rawSpeed;

  /// 面板展示速度：平滑值 + MT 的放大估算，仅影响显示。
  double get displayBytesPerSecond {
    final boosted =
        _speed + math.min(_speed / speedBoostDivisor, speedBoostCap.toDouble());
    return boosted < 0 ? 0 : boosted;
  }

  /// 清空窗口。新任务或重试时调用。
  void reset() {
    _samples.clear();
    _lastRecompute = null;
    _speed = 0;
    _rawSpeed = 0;
    _coldStart = true;
  }

  void _recompute(DateTime now) {
    final last = _lastRecompute;
    if (last != null &&
        now.difference(last).inMilliseconds < speedRecomputeMs) {
      return;
    }
    _lastRecompute = now;

    if (_samples.isEmpty) {
      _speed = 0;
      _rawSpeed = 0;
      return;
    }

    final cutoff = now.subtract(const Duration(milliseconds: speedWindowMs));
    while (_samples.isNotEmpty && _samples.first.time.isBefore(cutoff)) {
      _samples.removeAt(0);
    }
    if (_samples.isEmpty) {
      _speed = 0;
      _rawSpeed = 0;
      return;
    }

    final spanMs = now.difference(_samples.first.time).inMicroseconds / 1000.0;
    if (_coldStart) {
      if (spanMs < speedColdStartMs) {
        _speed = 0;
        _rawSpeed = 0;
        // 提前 400 ms 允许下一次 add 立即重算，避免冷启动拖到 500 ms。
        _lastRecompute = now.subtract(
          const Duration(milliseconds: speedRecomputeMs - 100),
        );
        return;
      }
      _coldStart = false;
    }
    if (spanMs <= 0) {
      _speed = 0;
      _rawSpeed = 0;
      return;
    }

    var sum = 0;
    for (final sample in _samples) {
      sum += sample.bytes;
    }
    var next = sum * 1000 / spanMs;
    _rawSpeed = next;
    if (_speed > 0 && next <= _speed) {
      next = (speedSmoothNew * next + speedSmoothOld * _speed).roundToDouble();
    }
    _speed = next < 0 ? 0 : next;
  }
}

class _Sample {
  _Sample(this.time, this.bytes);

  final DateTime time;
  int bytes;
}
