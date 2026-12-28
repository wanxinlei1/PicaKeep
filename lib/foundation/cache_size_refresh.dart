/// 缓存占用统计的**并发闸门**与结果状态。
///
/// 为什么单独抽出来：工具页「缓存管理」的三个入口（展开面板、改完缓存上限、
/// 清完缓存）都要触发一次全盘 `stat` 扫描（`scanCacheFiles` 走 `Isolate.run`，
/// 有可感知耗时）。原先的闸门是 `if (_loadingCacheSize) return;`——**静默丢弃**。
/// "改完上限立刻点清除缓存"这类顺序里，后者会被吞掉，用户看到的是清完了数字
/// 还是旧的。
///
/// 本类把语义从"丢弃"改成"**排队一次补跑**"：闸门命中时置位补跑标记，当前轮
/// 结束后**再跑一轮**，且这次补跑同样会通知等待者。多次请求合并成一次补跑
/// （不是排 N 次队），所以快速连点不会排出一长串全盘扫描。
library;

import 'dart:async';

/// 一次扫描的结果。两个字段必须在**同一次扫描**里取值——这正是原 bug 的根因：
/// 总占用被乐观归零、七项小计没动，两者来自不同的时刻。
class CacheSizeSnapshot {
  const CacheSizeSnapshot(this.totalBytes, this.purposeBytes);

  final int totalBytes;
  final Map<String, int> purposeBytes;
}

/// 只负责"闸门 + 结果"，不碰 Flutter、不碰磁盘。
///
/// 扫描动作由调用方通过 `scanner` 注入（真实实现是 `scanCacheFiles`），
/// 因此可以在测试里用假扫描器精确控制并发时序。
class CacheSizeRefreshController {
  CacheSizeRefreshController({
    required Future<CacheSizeSnapshot> Function() scanner,
  }) : _scanner = scanner;

  final Future<CacheSizeSnapshot> Function() _scanner;

  CacheSizeSnapshot? _value;
  bool _scanning = false;
  bool _pending = false;
  final List<Completer<void>> _followUpWaiters = [];

  /// 最近一次完成扫描的结果；从未扫过、或被 [reset] 作废时为 null。
  CacheSizeSnapshot? get value => _value;

  /// 是否有扫描正在进行（含补跑），用于 UI 的"计算中"呈现。
  bool get isScanning => _scanning;

  /// 作废已有结果。渲染层据此退回"计算中"，而不是继续画清空前的旧数字。
  ///
  /// 与 [refresh] 分开的原因：作废必须**立刻**反映到 UI（先 [reset] 再
  /// `await refresh()`），否则全盘扫描的这段可感知耗时里页面还挂着旧值。
  void reset() {
    _value = null;
  }

  /// 请求一次刷新。
  ///
  /// * 空闲时：立刻起一轮扫描，等它跑完（含被登记的补跑）后返回。
  /// * 正在扫描时：**不丢弃**，登记一次补跑并返回一个 Future——它会在这轮扫描
  ///   **以及紧随其后的补跑**都完成后才完成。语义是"我这次请求的后果一定会被
  ///   算出来"，而不是"我这次请求被悄悄吞掉"。
  ///
  /// 连续多次请求合并成**一次**补跑（[_pending] 是布尔而非队列），所以快速连点
  /// 只多出一轮全盘扫描。
  Future<void> refresh() {
    final waiter = Completer<void>();
    if (_scanning) {
      _pending = true;
      _followUpWaiters.add(waiter);
      return waiter.future;
    }
    return _run([waiter]);
  }

  Future<void> _run(List<Completer<void>> firstPassWaiters) async {
    _scanning = true;
    var waiters = firstPassWaiters;
    try {
      while (true) {
        _pending = false;
        try {
          final snapshot = await _scanner();
          _value = snapshot;
        } finally {
          for (final waiter in waiters) {
            if (!waiter.isCompleted) waiter.complete();
          }
        }
        if (!_pending) break;
        // 闸门命中时登记的补跑：这些请求者要等**补跑**结束才算数。
        waiters = List<Completer<void>>.of(_followUpWaiters);
        _followUpWaiters.clear();
      }
    } finally {
      _scanning = false;
      // 兜底：任何原因导致等待者没被通知（例如扫描器抛异常），也不能让调用方
      // 的 await 永远挂住。
      for (final waiter in _followUpWaiters) {
        if (!waiter.isCompleted) waiter.complete();
      }
      _followUpWaiters.clear();
    }
  }
}
