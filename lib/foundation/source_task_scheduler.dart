import 'dart:async';
import 'dart:collection';

/// 排队中的任务在真正开始执行前被取消时抛出。
///
/// 为什么单独定义：调用方通常要把「整批中止时根本没轮到执行」与「任务真的
/// 执行失败」分开统计；复用 `ImageWorkCancelled` 会牵扯图像管线模块，而本
/// 调度器是独立的轻量组件，不应为了让调用方能 catch 一个取消类型就去依赖
/// 那条链路的语义。
class SourceTaskCancelled implements Exception {
  const SourceTaskCancelled();

  @override
  String toString() => 'source task cancelled before it started';
}

/// 按源隔离的并发调度器。
///
/// 用途：批量任务（例如补全收藏条目的元数据）需要同时向多个站点发请求，
/// 但同一个站点必须串行——同源并发会撞站点限速（429），严重时直接封号。
///
/// 语义：
/// - 不同 [sourceKey] 之间可并行，同时活跃的源数不超过 [maxConcurrentSources]；
/// - 同一 [sourceKey] 内严格串行（并发 1），保证请求顺序与限速；
/// - 失败最多重试 [retryLimit] 次，第 n 次重试前等待 `retryBaseDelay × (n + 1)`。
///
/// 不复用 `ImageWorkScheduler`：那个类是按内存预算准入的图像调度器，准入条件
/// 是 `estimatedBytes`、lane 与优先级；本调度器只需要「按 key 分 lane 的计数
/// 信号量」，硬套会引入对本任务毫无意义的「每个任务占多少内存」语义，也会让
/// 图像管线的内存不变量被无关的批量任务感知到。
class SourceTaskScheduler {
  SourceTaskScheduler({
    this.maxConcurrentSources = 3,
    this.retryLimit = 2,
    this.retryBaseDelay = const Duration(milliseconds: 200),
  })  : assert(maxConcurrentSources > 0, '并发源上限至少为 1'),
        assert(retryLimit >= 0, '重试次数不能为负'),
        assert(!retryBaseDelay.isNegative, '重试退避不能为负数');

  /// 同时活跃的源数量上限。
  ///
  /// 为什么默认 3：批量补全时同时打 3 个站点已能显著压缩总时长，再高会让
  /// 单个弱站点被更多并发挤占、本地网络队列也更难排查；这是吞吐与「不要
  /// 同时向太多站点施压」之间的折中。超过上限的源不会失败，只是排队等待。
  final int maxConcurrentSources;

  /// 单任务失败后的最大重试次数（不含首次调用）。
  ///
  /// 为什么默认 2：站点抖动多是暂时的，两次重试能覆盖绝大多数 429 / 超时；
  /// 再多会在一个源上长时间打转，拖慢其他源的排队进度。重试在任务内部循环，
  /// 不重新排进源队列——否则重试会与同源后续任务交错，破坏「同源串行」。
  final int retryLimit;

  /// 重试退避基数；第 n 次重试（n 从 0 开始）等待 `retryBaseDelay × (n + 1)`。
  ///
  /// 为什么用线性退避而非指数：批量补全的主要成本是总时长，站点限速窗口
  /// 通常很短，指数退避在这两三次重试里几乎没有收益，却让最坏等待明显变长。
  final Duration retryBaseDelay;

  /// 每个源一条 lane，保存该源的串行链尾、队列深度与槽位占用状态。
  final Map<String, _SourceLane> _lanes = <String, _SourceLane>{};

  /// 尚未开始执行的任务集合；[cancelPending] / [dispose] 靠它一次取消所有排队任务。
  final Set<_QueuedEntry> _pending = <_QueuedEntry>{};

  /// 等待进入活跃区的源（每项代表一个尚未开始的链头任务）。
  final Queue<_SlotWaiter> _slotWaiters = Queue<_SlotWaiter>();

  int _activeSources = 0;
  int _pendingTasks = 0;
  bool _disposed = false;

  /// 当前持有活跃槽位的源数量。
  ///
  /// 为什么按「源」而不是「任务」计数：本调度器保证同源串行，所以一个活跃
  /// 源最多只有一个任务在跑；按源计数直接对应站点压力，也避免同源多个排队
  /// 任务重复占用并发额度。等待槽位的源不计入这里。
  int get activeSourceCount => _activeSources;

  /// 已提交但尚未开始执行的任务数（含等待槽位与等待同源前序任务的）。
  ///
  /// 为什么排除执行中的任务：这个数字的用途是观察「还有多少活没轮到」，
  /// 重试中的任务仍算执行中，混进来会让调用方误以为队列还在变长。
  int get pendingTaskCount => _pendingTasks;

  /// 在 [sourceKey] 的串行队列里执行 [task]，不同源之间并行。
  ///
  /// 为什么把 `sourceKey` 作为第一个参数：调用方在批量补全时天然按站点分组，
  /// 一个字符串 key 就足够表达隔离域，不需要引入额外的 lane 枚举或注册表。
  ///
  /// [shouldRetry] 返回 false 的异常不重试，直接上抛；默认对所有异常都重试。
  /// 调用方用它排除「取消、鉴权失败、参数错误」这类重试也没用的异常。
  ///
  /// 注意：不要在 [task] 内部 `await` 同一个 [sourceKey] 的 [run]，那会等待
  /// 自己的链尾而自我死锁；需要嵌套调用时换一个 key，或直接调用底层函数。
  Future<T> run<T>(
    String sourceKey,
    Future<T> Function() task, {
    bool Function(Object error)? shouldRetry,
  }) {
    if (_disposed) {
      throw StateError('SourceTaskScheduler 已释放，不能再提交任务');
    }
    final completer = Completer<T>();
    final entry = _QueuedEntry(() {
      if (!completer.isCompleted) {
        completer.completeError(const SourceTaskCancelled());
      }
    });
    final lane = _lanes.putIfAbsent(sourceKey, () => _SourceLane(sourceKey));
    final previous = lane.tail;
    final gate = Completer<void>();
    lane.tail = gate.future;
    lane.queued++;
    entry.countedAsPending = true;
    _pending.add(entry);
    _pendingTasks++;

    Future<void> execute() async {
      // 同源串行：等前一个任务的让位信号，保证同一时刻只有自己在跑。
      // 前序无论成功、失败还是被取消都会完成自己的 gate，所以这里不会卡死。
      if (previous != null) await previous;
      if (entry.cancelled) {
        _finish(lane, gate);
        return;
      }
      if (!lane.holdsSlot) {
        // 该源当前没有槽位（链头，或前序被取消过），需要先进入活跃区。
        if (!_tryAcquireSlot()) {
          final granted = await _waitForSlot(entry);
          if (!granted) {
            // 等槽位期间被取消或调度器已释放，不执行任务函数，只收尾让位。
            _finish(lane, gate);
            return;
          }
        }
        lane.holdsSlot = true;
        if (entry.cancelled) {
          _finish(lane, gate);
          return;
        }
      }
      _markStarted(entry);
      try {
        final value = await _invokeWithRetry<T>(task, shouldRetry);
        if (!completer.isCompleted) completer.complete(value);
      } catch (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      } finally {
        _finish(lane, gate);
      }
    }

    unawaited(execute());
    return completer.future;
  }

  /// 取消所有排队中的任务（进行中的任务不中断）。
  ///
  /// 为什么需要它：批量补全被用户中止时要立刻清空尾巴，避免继续向站点发
  /// 新请求；已经发出的请求让调用方自己处理 abort——调度器不知道底层网络
  /// 客户端如何取消，硬做只会把取消责任藏进调度层。
  ///
  /// 被取消任务的 Future 抛 [SourceTaskCancelled]，之后提交的新任务正常调度。
  void cancelPending() {
    if (_disposed) return;
    for (final entry in _pending.toList()) {
      _cancelEntry(entry);
    }
  }

  /// 释放调度器资源（清空排队任务、槽位与源状态）。
  ///
  /// 为什么需要它：批量任务结束后，排队任务的 Future 仍挂在调用方手里，
  /// 不清理会长期持有闭包与结果 Completer；dispose 把它们统一取消并唤醒
  /// 所有槽位等待者。进行中的任务仍会跑完（可能有人在等结果），dispose
  /// 之后 [run] 同步抛 [StateError]。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final entry in _pending.toList()) {
      _cancelEntry(entry);
    }
    _pending.clear();
    _pendingTasks = 0;
    while (_slotWaiters.isNotEmpty) {
      final waiter = _slotWaiters.removeFirst();
      waiter.abandoned = true;
      if (!waiter.completer.isCompleted) waiter.completer.complete();
    }
    _activeSources = 0;
    _lanes.clear();
  }

  /// 在单个任务内部完成「失败 → 退避 → 重试」，不重新排进源队列。
  ///
  /// 为什么不重新排队：若把重试当成新任务追加到链尾，同源后续任务会插到
  /// 重试前面，任务顺序与限速节奏都会被打乱；在任务内循环才能保持一次失败
  /// 只占用一次源内执行权。
  Future<T> _invokeWithRetry<T>(
    Future<T> Function() task,
    bool Function(Object error)? shouldRetry,
  ) async {
    for (var attempt = 0;; attempt++) {
      try {
        return await task();
      } catch (error) {
        if (attempt >= retryLimit) rethrow;
        if (shouldRetry != null && !shouldRetry(error)) rethrow;
        await Future<void>.delayed(retryBaseDelay * (attempt + 1));
      }
    }
  }

  /// 同步尝试占一个活跃槽位；只有没有等待者且未到上限时才成功。
  ///
  /// 为什么先做同步尝试：链头任务若有空槽位就应当立刻进入执行阶段，而不是
  /// 先让出一个微任务。否则 [run] 刚返回、任务函数还没被标记为执行中，此时
  /// [cancelPending] 会误杀「马上就要跑」的任务，[pendingTaskCount] 也会短暂
  /// 多算一个，调用方按这两个计数做的进度判断就会失真。
  bool _tryAcquireSlot() {
    if (_disposed) return false;
    if (_slotWaiters.isNotEmpty) return false;
    if (_activeSources >= maxConcurrentSources) return false;
    _activeSources++;
    return true;
  }

  /// 排队等待槽位转让；返回 false 表示等待期间任务被取消或调度器被释放。
  ///
  /// 释放时名额直接转让给队首等待者而不是先减后加，保证活跃源数不会在
  /// 「释放 + 重新申请」的间隙越过上限。
  Future<bool> _waitForSlot(_QueuedEntry entry) async {
    if (_disposed) return false;
    final waiter = _SlotWaiter();
    entry.slotWaiter = waiter;
    _slotWaiters.add(waiter);
    await waiter.completer.future;
    entry.slotWaiter = null;
    return waiter.granted && !waiter.abandoned;
  }

  /// 归还一个活跃槽位：优先原样转让给队首等待者，没有等待者才减计数。
  void _releaseSlot() {
    if (_disposed) return;
    if (_slotWaiters.isNotEmpty) {
      final waiter = _slotWaiters.removeFirst();
      waiter.granted = true;
      if (!waiter.completer.isCompleted) waiter.completer.complete();
      return;
    }
    if (_activeSources > 0) _activeSources--;
  }

  /// 任务被取消时放弃它正在等待的槽位，既不留悬挂 Future 也不占名额。
  void _abandonSlotWaiter(_QueuedEntry entry) {
    final waiter = entry.slotWaiter;
    if (waiter == null || waiter.abandoned) return;
    entry.slotWaiter = null;
    waiter.abandoned = true;
    if (waiter.granted) {
      // 名额已经转让给它、但它的执行协程还没醒来，立刻交出去。
      _releaseSlot();
      return;
    }
    _slotWaiters.remove(waiter);
    if (!waiter.completer.isCompleted) waiter.completer.complete();
  }

  /// 取消一个还没开始执行的任务（幂等）。
  ///
  /// 为什么不在这里完成它的链尾 gate：gate 必须等该任务真正轮到时才让位，
  /// 否则后面的同源任务会跳过正在执行的前序任务，直接与它并发。
  void _cancelEntry(_QueuedEntry entry) {
    if (entry.cancelled || entry.started) return;
    entry.cancelled = true;
    if (entry.countedAsPending) {
      entry.countedAsPending = false;
      _pending.remove(entry);
      _pendingTasks--;
    }
    _abandonSlotWaiter(entry);
    entry.onCancelled();
  }

  /// 任务进入执行阶段后把它从排队统计里摘掉。
  void _markStarted(_QueuedEntry entry) {
    entry.started = true;
    if (!entry.countedAsPending) return;
    entry.countedAsPending = false;
    _pending.remove(entry);
    _pendingTasks--;
  }

  /// 任务收尾：让出串行链、归还该源的槽位。
  ///
  /// 顺序上先完成 gate 再清理 lane：后续任务在微任务里醒来时，必须看到
  /// `queued` 已扣掉自己那一份、槽位归属已确定的状态。
  void _finish(_SourceLane lane, Completer<void> gate) {
    if (!gate.isCompleted) gate.complete();
    if (_disposed) return;
    lane.queued--;
    if (!identical(_lanes[lane.key], lane)) return;
    if (lane.queued > 0) return;
    _lanes.remove(lane.key);
    if (lane.holdsSlot) {
      lane.holdsSlot = false;
      _releaseSlot();
    }
  }
}

/// 单个源的调度状态。
///
/// 为什么用「尾巴链」而不是「每源队列 + 泵」：同源任务只要 await 前一个任务
/// 的 gate 就能保证串行，无需显式泵与状态机；异常 / 取消路径都只要在收尾时
/// 无条件完成自己的 gate，链就不会断。
class _SourceLane {
  _SourceLane(this.key);

  final String key;

  /// 该源当前串行链的尾巴；下一个任务 await 它之后才开始执行。
  Future<void>? tail;

  /// 该源已登记、尚未收尾的任务数；归零时释放槽位并移除记录。
  int queued = 0;

  /// 该源是否持有活跃槽位；同源串行保证它最多对应一个执行中的任务。
  bool holdsSlot = false;
}

/// 等待槽位的占位对象。
///
/// [granted] 表示名额已直接转让给它（活跃源数不变）；[abandoned] 表示任务
/// 在拿到名额前后被取消。两个标志分开记录，才能在「已转让但协程未醒」的
/// 窗口里正确归还名额。
class _SlotWaiter {
  final Completer<void> completer = Completer<void>();
  bool granted = false;
  bool abandoned = false;
}

/// 排队任务的调度状态；不持有泛型结果，取消结果通过回调回传。
///
/// 这样调度结构本身与任务的返回类型无关，[SourceTaskScheduler.run] 的泛型结果
/// 只留在它自己的 Completer 里，调度器的集合字段不必为了容纳异构任务而退化
/// 成动态类型，也就不用做强制转换。
class _QueuedEntry {
  _QueuedEntry(this.onCancelled);

  /// 取消时用来完成调用方 Future 的回调。
  final void Function() onCancelled;

  bool cancelled = false;
  bool started = false;
  bool countedAsPending = false;
  _SlotWaiter? slotWaiter;
}