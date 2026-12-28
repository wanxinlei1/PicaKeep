import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:picakeep/foundation/image_loader/reader_image_observation.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/network/app_dio.dart';
import 'package:picakeep/network/http_image_body.dart';
import 'package:picakeep/network/managed_image_retry.dart';
import 'package:picakeep/network/online_image/online_image_cache.dart';

class OnlineImageLoadResult {
  const OnlineImageLoadResult({required this.stream, this.expectedTotalBytes});
  final Stream<List<int>> stream;
  final int? expectedTotalBytes;
}

class _ImageTransfer {
  final cancelToken = CancelToken();
  final headers = Completer<int?>();
  final file = Completer<File>();
  final consumers = <Object>{};

  /// 本传输的排队优先级（0=可见，1=窗口内预载，2=滚出）。越小越先拿槽位。
  int priority = 0;

  /// 与本页相对当前焦点页的距离（页数差）。淘汰按距离最大者先走。
  int distance = 0;

  /// 发起方声明的页号（**0-based**）与章节纪元键，供焦点重算与切章清理。
  int? page;
  String? epochKey;

  /// 排队中的槽位凭据；一旦 `_dio.get` 开始（或已 release）就置回 null。
  ReaderImageGateTicket? gateTicket;

  /// 本页被淘汰时，由 `ReaderOriginalPageImage` 注册的回调（`_pageAbort.abort`）。
  VoidCallback? onEvicted;

  /// Shared by every consumer of this transfer, including one that joins after
  /// a different (or absent) first observer. Bounded, operation-scoped relay.
  final observation = ReaderImageObservation();
}

/// One slot ticket from [ReaderImageRequestGate].
///
/// A ticket is valid from the moment it is queued until [ReaderImageRequestGate.release]
/// gives its slot back. Only the ticket owns the "was I already granted?" fact,
/// so a cancelled waiter can never be mistaken for a released slot.
@visibleForTesting
class ReaderImageGateTicket {
  ReaderImageGateTicket._(this._gate, this._priority, this._distance)
      : _entry = _GateEntry(_nextEntrySerial++);

  final ReaderImageRequestGate _gate;
  final _GateEntry _entry;
  int _priority;
  int _distance;
  bool _granted = false;
  bool _evicted = false;
  bool _finished = false;
  Completer<void>? _waiter;

  static int _nextEntrySerial = 0;

  /// 0=可见 / 1=窗口内预载 / 2=滚出。越小越先拿槽位。
  int get priority => _priority;

  /// 与当前焦点页的距离；淘汰挑最大者。焦点随滚动更新后这里也会变。
  int get distance => _distance;

  /// 是否已拿到槽位（之后的 [update] 只改字段，不再影响排序）。
  bool get granted => _granted;

  /// 本队列项被淘汰时调用（在等待方以 [ReaderImageEvicted] 结束**之前**）。
  ///
  /// 用于"淘汰 → 取消传输 → 该页静默回落到占位"这条链；调用方负责保证它
  /// 不抛异常（门的 drain 在同步栈里执行）。
  VoidCallback? onEvicted;

  /// 是否被 [evict] 淘汰；被淘汰的等待方以 [ReaderImageEvicted] 结束。
  bool get evicted => _evicted;

  /// 排队期间就拿到槽位时完成的 Future。
  ///
  /// 授予可能在**首次访问本 getter 之前**就已发生（`enqueue` 同步入队、
  /// drain 在微任务里跑完）。因此必须先看 `_granted` 再新建 Completer，
  /// 否则迟到的访问者会拿到一个永远不会完成的 Future。
  Future<void> get grantedFuture {
    if (_granted) return Future<void>.value();
    if (_evicted) {
      return Future<void>.error(const ReaderImageEvicted(), StackTrace.current);
    }
    final waiter = _waiter ??= Completer<void>();
    return waiter.future;
  }

  /// 排队中的提权/降级：改排序键并**立即 drain 一次**。
  ///
  /// 只改字段而不 drain 是最容易犯的错：队列只在 acquire/release 时才被看，
  /// 于是"滚回时提回队头"要等到下一次别的请求释放才生效，形同虚设。
  ///
  /// 该方法返回时新排序键**已经生效**，不依赖等待方的 microtask 何时恢复。
  void update({int? priority, int? distance}) {
    // `_finished` 只表示"已离开队列"，**已授予**的 ticket 仍然是活凭据：
    // 对它的 update 必须照样改字段（降级就是这里发生的），只是没有调度
    // 副作用。只有已淘汰的项才真的不再关心。
    if (_evicted) return;
    if (priority != null) _priority = priority;
    if (distance != null) _distance = distance;
    // 已在传中的项不在队列里：`_granted` 时改字段没有调度副作用。
    if (!_granted) {
      _gate._sortQueue();
      _gate._drain();
    }
  }

  /// 归还本 ticket 占用的槽位。
  ///
  /// 等价于 `gate.release()`，但绑定到本 ticket：调用方不需要把门和 ticket
  /// 一起传递，也不会出现"归还了别人的槽位"。重复调用安全（只减到 0）。
  void release() {
    if (!_granted) return;
    _granted = false;
    _gate.release();
  }

  /// 淘汰本队列项：等待方以 [ReaderImageEvicted] 结束，并回调 [onEvicted]。
  ///
  /// 只处理**排队中**的项；已拿槽位的返回 false（在途请求按契约不淘汰）。
  bool evict() {
    if (_finished || _granted || _evicted) return false;
    _evicted = true;
    _finish();
    final callback = onEvicted;
    if (callback != null) {
      try {
        callback();
      } catch (_) {
        // 淘汰链不因回调异常中断：传输侧取消与等待方收敛必须继续。
      }
    }
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(const ReaderImageEvicted(), StackTrace.current);
    }
    return true;
  }

  void _finish() {
    if (_finished) return;
    _finished = true;
    _gate._forget(this);
  }
}

/// 排队项被按距离淘汰：不是失败，调用方必须静默处理（不显示重试）。
class ReaderImageEvicted implements Exception {
  const ReaderImageEvicted();
  @override
  String toString() => 'Reader image request evicted';
}

class _GateEntry {
  _GateEntry(this.serial);

  /// 入队序号：同优先级、同距离时先来先得，避免饿死。
  final int serial;
}

/// Reader-only request gate: bounds concurrent page transfers and orders the
/// queue by (visibility, distance to the current page, arrival).
///
/// Why这里而不是 socket: `maxConnectionsPerHost` 是连接复用参数，把它当并发
/// 上限会把"排队"变成"FIFO 且不可提权"。门按页语义排序，所以滚回一页可以
/// 立即提到队头，而不用等别人结束。门只覆盖**传输层**（挂在 `_download`
/// 的 `_dio.get` 之前）；正在解码、缓存命中和共享消费者的请求都不占槽。
@visibleForTesting
class ReaderImageRequestGate {
  ReaderImageRequestGate({this.maxConcurrent = 16, this.maxQueued = 21})
      : assert(maxConcurrent > 0),
        assert(maxQueued > 0);

  /// 同时在途的上限。可放宽，但**不要**在运行期缩到小于当前在途数：
  /// 缩容不会取消已在传的请求，只会让队列等待更久。
  int maxConcurrent;

  /// 允许排队的上限；超过时淘汰距离最大的排队项。
  ///
  /// 公式：可见页上限 8 + max(预载窗口 5, settings[28]) + 滚动余量 8 = 21。
  final int maxQueued;

  final _queue = <ReaderImageGateTicket>[];
  int _active = 0;
  int _peakActive = 0;
  int _evictions = 0;
  bool _drainScheduled = false;

  /// 当前持有槽位的传输数。
  int get activeCount => _active;

  /// 当前排队等待槽位的传输数（不含已拿到槽位的）。
  int get queuedCount => _queue.length;

  /// 观察值：本轮内同时拿到槽位的最大值，用于日志与真机验收。
  int get peakActiveCount => _peakActive;

  /// 观察值：本轮按距离淘汰的累计次数。
  int get evictionCount => _evictions;

  /// Join the queue. The returned Future completes once a slot is held.
  ///
  /// The ticket is granted synchronously when a slot is free; otherwise the
  /// caller waits. Throws [ReaderImageEvicted] when this entry is the one
  /// evicted for distance, and `StateError` when it is aborted by cleanup.
  ///
  /// [onEvicted] must be passed here rather than assigned afterwards: an
  /// `async` function starts synchronously up to its first `await`, so an
  /// immediate eviction happens *before* `acquire` returns and a late
  /// assignment would never fire.
  Future<ReaderImageGateTicket> acquire(int priority, int distance,
      {VoidCallback? onEvicted}) async {
    final ticket = ReaderImageGateTicket._(this, priority, distance);
    ticket.onEvicted = onEvicted;
    _queue.add(ticket);
    _sortQueue();
    _enforceQueueLimit();
    // **同步 drain 会让"先入队者"直接拿槽位**：槽位空着时首个 acquire 立刻
    // 被授予，随后入队的可见页只能排在它后面——"可见优先"就永远不成立。
    // 因此同一批（同一个同步事件轮内）入队的请求先攒着，轮末统一按排序键
    // 授予；`release` 与 `update` 仍然立即 drain。
    _scheduleDrain();
    if (ticket._finished) throw const ReaderImageEvicted();
    await ticket.grantedFuture;
    return ticket;
  }

  /// 入队并**同步返回 ticket**，不等授予。
  ///
  /// 生产路径用 [acquire]（它等到拿到槽位才返回，调用方随即发请求）；这个
  /// 入口给[已经持有 ticket 才能做的事]用——最典型的是"排队项提权"：调用方
  /// 必须在项还**排着**的时候对它 `update`，否则永远只能改已授予项。
  /// 拿到 ticket 后用 [ReaderImageGateTicket.grantedFuture] 等授予，
  /// 被淘汰时该 Future 以 [ReaderImageEvicted] 结束。
  ReaderImageGateTicket enqueue(int priority, int distance,
      {VoidCallback? onEvicted}) {
    final ticket = ReaderImageGateTicket._(this, priority, distance);
    ticket.onEvicted = onEvicted;
    _queue.add(ticket);
    _sortQueue();
    _enforceQueueLimit();
    _scheduleDrain();
    return ticket;
  }

  void _scheduleDrain() {
    if (_drainScheduled) return;
    _drainScheduled = true;
    scheduleMicrotask(() {
      _drainScheduled = false;
      _drain();
    });
  }

  /// 测试专用：把「还没跑的批量 drain」标记清掉。
  ///
  /// 用来构造"槽位空着、队列里还排着项"的状态——这个状态在生产里只会在
  /// 两个微任务之间短暂出现，但正是"排队项提权"唯一能救回的情形。
  /// 清掉标记后，只有 `update` 内部的 `_drain()` 能把该项授予出去。
  @visibleForTesting
  void clearScheduledDrainForTesting() => _drainScheduled = false;

  /// Give the slot back. Safe to call once per granted ticket.
  void release() {
    if (_active > 0) _active--;
    _drain();
  }

  /// 取消一个排队项（切章清理用），等待方以 `StateError` 结束。
  bool abortTicket(ReaderImageGateTicket ticket) {
    if (ticket._finished || ticket._granted || ticket._evicted) return false;
    ticket._finish();
    final waiter = ticket._waiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(StateError('Reader image request dropped'),
          StackTrace.current);
    }
    return true;
  }

  @visibleForTesting
  List<({int priority, int distance, int serial})> get queueSnapshot => [
        for (final ticket in _queue)
          (
            priority: ticket._priority,
            distance: ticket._distance,
            serial: ticket._entry.serial
          )
      ];

  /// 当前排队项的距离（升序），便于断言"离焦点最近者在前"。
  @visibleForTesting
  List<int> get queuedDistances =>
      [for (final ticket in _queue) ticket._distance];

  /// 队列里是否存在某个距离的项（测试用来确认 `update` 真的写进了排序键）。
  @visibleForTesting
  bool queuedSnapshotHasDistance(int distance) =>
      _queue.any((ticket) => ticket._distance == distance);

  void _forget(ReaderImageGateTicket ticket) => _queue.remove(ticket);

  void _sortQueue() {
    _queue.sort((a, b) {
      final byPriority = a._priority.compareTo(b._priority);
      if (byPriority != 0) return byPriority;
      final byDistance = a._distance.compareTo(b._distance);
      if (byDistance != 0) return byDistance;
      return a._entry.serial.compareTo(b._entry.serial);
    });
  }

  void _enforceQueueLimit() {
    // 排队项超过上限时**淘汰距离最大者**（距离相同则后来者先走），
    // 而不是最早入队者：用户滚回来时最想看到的那页不能因为"排得早"被踢掉。
    while (_queue.length > maxQueued) {
      ReaderImageGateTicket? victim;
      for (final ticket in _queue) {
        final current = victim;
        if (current == null ||
            ticket._distance > current._distance ||
            (ticket._distance == current._distance &&
                ticket._entry.serial > current._entry.serial)) {
          victim = ticket;
        }
      }
      if (victim == null || !victim.evict()) return;
      _evictions++;
    }
  }

  void _drain() {
    while (_active < maxConcurrent && _queue.isNotEmpty) {
      _sortQueue();
      final next = _queue.removeAt(0);
      if (next._finished && !next._granted) continue;
      // 先置位再完成：等待方可能在 `complete()` 回调里立刻同步观察门状态。
      next._granted = true;
      _active++;
      if (_active > _peakActive) _peakActive = _active;
      next._finish();
      final waiter = next._waiter;
      if (waiter != null && !waiter.isCompleted) waiter.complete();
    }
  }
}

class OnlineImageManager {
  OnlineImageManager._() : _dio = logDio();
  @visibleForTesting
  OnlineImageManager.forTesting(this._dio);
  static final OnlineImageManager instance = OnlineImageManager._();

  /// Read-only diagnostic mapping for preview logs. Never changes retry paths.
  static int? httpStatusOf(Object error) =>
      error is DioException ? error.response?.statusCode : null;

  final Dio _dio;
  final _inFlight = <String, _ImageTransfer>{};
  final _revisions = <String, int>{};
  int _nextRevision = 0;

  /// 封面生命周期使用同一磁盘身份接管现有字节，避免另存一份图片。
  String cacheIdentityFor(String url, {Map<String, String>? headers,
      bool followRedirects = true, int maximumBytes = OnlineImageCache.maxInputBytes}) =>
      _key(url, headers, null, maximumBytes,
          followRedirects: followRedirects);

  String _baseKey(String url, Map<String, String>? headers, String? identity,
      int maximumBytes,
      {bool followRedirects = true}) {
    final entries = (headers?.entries.toList() ?? [])
      ..sort((a, b) => a.key.toLowerCase().compareTo(b.key.toLowerCase()));
    final scope = sha256
        .convert(utf8.encode(jsonEncode(
            entries.map((e) => [e.key.toLowerCase(), e.value]).toList())))
        .toString();
    // Different resource policies must not share either a transfer or a .part.
    // Keep the historical default identity, including account/header isolation.
    return jsonEncode([
      'online-image-v2',
      identity ?? url,
      scope,
      if (maximumBytes != OnlineImageCache.maxInputBytes) maximumBytes,
      if (!followRedirects) 'no-redirects-v1',
    ]);
  }

  String _key(String url, Map<String, String>? headers, String? identity,
      int maximumBytes,
      {bool? managed, bool followRedirects = true}) {
    final base = _baseKey(url, headers, identity, maximumBytes,
        followRedirects: followRedirects);
    final revision = _revisions[base];
    if (revision == null && !(managed ?? isManagedImageRetry)) return base;
    return jsonEncode([
      base,
      if (revision != null) ['page-revision', revision],
      if (managed ?? isManagedImageRetry) 'reader-managed-retry-v1',
    ]);
  }

  /// New readers use a fresh path; existing consumers retain their transfer
  /// and file leases. Invalidation never touches another account or download.
  Future<void> invalidateImage(
    String url, {
    Map<String, String>? headers,
    String? cacheIdentity,
    int maximumBytes = OnlineImageCache.maxInputBytes,
    bool followRedirects = true,
  }) async {
    final previous = [
      _key(url, headers, cacheIdentity, maximumBytes,
          managed: false, followRedirects: followRedirects),
      _key(url, headers, cacheIdentity, maximumBytes,
          managed: true, followRedirects: followRedirects),
    ];
    final base = _baseKey(url, headers, cacheIdentity, maximumBytes,
        followRedirects: followRedirects);
    _revisions.remove(base);
    _revisions[base] = ++_nextRevision;
    // Keep this small index of manually invalidated pages for this manager's
    // lifetime: falling back to revision zero could revive a late publication
    // or collide with its still-leased body. No bytes or futures are retained.
    for (final identity in previous) {
      final transfer = _inFlight[identity];
      if (transfer != null) {
        // An existing consumer is entitled to finish, but that retired writer
        // must not recreate a completed record after the initial invalidation.
        unawaited(transfer.file.future
            .then<void>((_) {}, onError: (Object _, StackTrace __) {})
            .then((_) => OnlineImageCache.instance.invalidate(identity))
            .catchError((Object error) {
          debugPrint(
              'Retired image metadata cleanup failed: ${error.runtimeType}');
        }));
      }
      await OnlineImageCache.instance.invalidate(identity);
    }
  }

  /// 阅读器传输门。所有走 [getImageFile] 的阅读器页共用同一个门；封面、
  /// 预览等不传优先级参数的调用方传默认值（0/0），行为与改造前一致。
  final readerGate = ReaderImageRequestGate();

  /// 每个阅读纪元（`sourceKey|downloadId|id|ep|orderEpoch`）当前的焦点页
  /// （**0-based**）。只用于距离重算，不参与缓存键。
  final _readerFocus = <String, int>{};

  /// 预载窗口页数上限的兜底值：`settings[28]` 是用户设置，但门不知道
  /// 阅读器实际窗口大小，这里只按"窗口内"这一档粗分。
  static const int _readerPreloadWindowFloor = 5;

  /// 更新某纪元当前的焦点页，并把该纪元所有在途/排队传输的距离重算一遍。
  ///
  /// 三档优先级：0=可见页（distance 0）/ 1=窗口内预载 / 2=滚出视口。
  ///
  /// **硬约束：这里只改字段并 `gateTicket.update()`，绝不 `cancelToken.cancel`。**
  /// 滚出视口只是降级，不是取消：用户滚回来时这一页大概率已下好一半，
  /// 取消会让它从头重下。真正的取消只发生在按距离淘汰（[ReaderImageRequestGate]
  /// 的 `_enforceQueueLimit`）与切章清理（[dropReaderEpoch]）。
  void setReaderFocus(String? epochKey, int? currentPage) {
    if (epochKey == null || currentPage == null) return;
    if (currentPage < 0) return;
    final previous = _readerFocus[epochKey];
    _readerFocus[epochKey] = currentPage;
    if (previous == currentPage) return;
    const window = _readerPreloadWindowFloor;
    for (final transfer in _inFlight.values) {
      if (transfer.epochKey != epochKey) continue;
      final page = transfer.page;
      if (page == null) continue;
      final distance = (page - currentPage).abs();
      transfer.distance = distance;
      transfer.priority = distance == 0
          ? 0
          : (distance <= window ? 1 : 2);
      transfer.gateTicket
          ?.update(priority: transfer.priority, distance: distance);
    }
  }

  /// 丢弃某个阅读纪元的全部传输（切章 / 刷新阅读模式时调用）。
  ///
  /// - 排队中的：交给门 `evict()`，等待方以 [ReaderImageEvicted] 结束；
  /// - 在传中的：`cancelToken.cancel` + 该页 `onEvicted`（页控件静默回落占位）；
  /// - **不在这里 `_inFlight.remove`**：统一交 `_download` 的 `finally`
  ///   （带 `identical` 守卫）。自行移除会让随后 `_acquire` 的「已取消则等旧
  ///   future 收敛再递归重入」新开一个传输，与未收敛的旧写者并发写同一个
  ///   `.part` → `cacheLeaseConflict` → 页面报「加载失败」。
  void dropReaderEpoch(String? epochKey) {
    if (epochKey == null) return;
    _readerFocus.remove(epochKey);
    for (final transfer in _inFlight.values.toList()) {
      if (transfer.epochKey != epochKey) continue;
      if (transfer.file.isCompleted) continue;
      final ticket = transfer.gateTicket;
      if (ticket != null && ticket.evict()) {
        // 淘汰回调已负责取消传输与通知页控件。
        continue;
      }
      transfer.onEvicted?.call();
      transfer.cancelToken.cancel('reader epoch dropped');
    }
  }

  @visibleForTesting
  int inFlightCountForEpoch(String epochKey) =>
      _inFlight.values.where((t) => t.epochKey == epochKey).length;

  Future<File> getImageFile(
    String url, {
    Map<String, String>? headers,
    StreamImageAbortSignal? abortSignal,
    String? cacheIdentity,
    int maximumBytes = OnlineImageCache.maxInputBytes,
    bool followRedirects = true,
    int priority = 0,
    int distance = 0,
    int? page,
    String? epochKey,
    VoidCallback? onEvicted,
  }) async {
    final acquired = await _acquire(url,
        headers: headers,
        abortSignal: abortSignal,
        cacheIdentity: cacheIdentity,
        maximumBytes: maximumBytes,
        followRedirects: followRedirects,
        priority: priority,
        distance: distance,
        page: page,
        epochKey: epochKey,
        onEvicted: onEvicted);
    try {
      return await acquired.file;
    } finally {
      acquired.release();
    }
  }

  Future<StreamImageLoadResult> getImage(
    String url, {
    Map<String, String>? headers,
    StreamImageAbortSignal? abortSignal,
    String? cacheIdentity,
    int maximumBytes = OnlineImageCache.maxInputBytes,
    bool followRedirects = true,
  }) async {
    final acquired = await _acquire(url,
        headers: headers,
        abortSignal: abortSignal,
        cacheIdentity: cacheIdentity,
        maximumBytes: maximumBytes,
        followRedirects: followRedirects);
    var discarded = false;
    Stream<List<int>> stream() async* {
      try {
        if (discarded) throw StateError('Image load aborted');
        final file = await acquired.file;
        if (discarded || abortSignal?.isAborted == true) {
          throw StateError('Image load aborted');
        }
        final releaseFile = OnlineImageCache.instance.lease(file);
        try {
          await for (final chunk in file.openRead()) {
            if (discarded || abortSignal?.isAborted == true) {
              throw StateError('Image load aborted');
            }
            yield chunk;
          }
        } catch (error, stack) {
          if (!discarded && abortSignal?.isAborted != true) {
            // A known completed cache file read is a cache boundary.
            observeReaderImageFailure(ReaderImageStage.cache, error, stack);
          }
          rethrow;
        } finally {
          releaseFile();
        }
      } finally {
        acquired.release();
      }
    }

    return StreamImageLoadResult(
        stream: stream(),
        expectedTotalBytes: acquired.length,
        cancel: () async {
          discarded = true;
          acquired.release();
        });
  }

  Future<({Future<File> file, int? length, void Function() release})> _acquire(
    String url, {
    Map<String, String>? headers,
    StreamImageAbortSignal? abortSignal,
    String? cacheIdentity,
    required int maximumBytes,
    bool followRedirects = true,
    int priority = 0,
    int distance = 0,
    int? page,
    String? epochKey,
    VoidCallback? onEvicted,
  }) async {
    if (maximumBytes <= 0 || maximumBytes > OnlineImageCache.maxInputBytes) {
      throw ArgumentError.value(maximumBytes, 'maximumBytes');
    }
    if (abortSignal?.isAborted == true) throw StateError('Image load aborted');
    final key = _key(url, headers, cacheIdentity, maximumBytes,
        followRedirects: followRedirects);
    final cached = await OnlineImageCache.instance.get(key);
    observeReaderImageFacts(onlineCacheHit: cached != null);
    if (abortSignal?.isAborted == true) throw StateError('Image load aborted');
    if (cached != null) {
      final release = OnlineImageCache.instance.lease(cached.file);
      try {
        // A known completed cache file read is a cache boundary.
        final length = await observeReaderImageStage(
            ReaderImageStage.cache, () => cached.file.length());
        if (abortSignal?.isAborted == true) {
          throw StateError('Image load aborted');
        }
        if (length == 0 || length > maximumBytes) {
          throw observeReaderImageReason(
              StateError('Cached image exceeds input limit or is empty'),
              length == 0
                  ? ReaderImageReason.emptyInput
                  : ReaderImageReason.inputLimit);
        }
        if (abortSignal != null) {
          unawaited(abortSignal.aborted.then((_) => release()));
        }
        return (
          file: Future.value(cached.file),
          length: length,
          release: release
        );
      } catch (error, stack) {
        if (abortSignal?.isAborted != true) {
          observeReaderImageFailure(ReaderImageStage.cache, error, stack);
        }
        release();
        rethrow;
      }
    }
    var transfer = _inFlight[key];
    // The last consumer can cancel just before a new one arrives. Let the
    // retired writer unwind before reusing its cache destination on retry.
    if (transfer?.cancelToken.isCancelled == true) {
      try {
        await transfer!.file.future;
      } catch (_) {}
      return _acquire(url,
          headers: headers,
          abortSignal: abortSignal,
          cacheIdentity: cacheIdentity,
          maximumBytes: maximumBytes,
          followRedirects: followRedirects,
          priority: priority,
          distance: distance,
          page: page,
          epochKey: epochKey,
          onEvicted: onEvicted);
    }
    final ownsStream = transfer == null;
    if (ownsStream) {
      transfer = _ImageTransfer()
        ..priority = priority
        ..distance = distance
        ..page = page
        ..epochKey = epochKey
        ..onEvicted = onEvicted;
    } else {
      // 同一 URL 的后来者复用既有传输，但**必须参与排队**：它带来的
      // 优先级/距离是"用户此刻更想看这页"的最新证据，只改字段等于保留旧排序，
      // 滚回一页时仍排在队尾。_acquire 命中时一律提权并立即重排序。
      final reuse = transfer;
      if (priority < reuse.priority) reuse.priority = priority;
      if (distance < reuse.distance) reuse.distance = distance;
      if (page != null) reuse.page ??= page;
      if (epochKey != null) reuse.epochKey = epochKey;
      if (onEvicted != null) reuse.onEvicted = onEvicted;
      reuse.gateTicket
          ?.update(priority: reuse.priority, distance: reuse.distance);
    }
    final active = transfer;
    final consumer = Object();
    active.consumers.add(consumer);
    bool released = false;
    void release() {
      if (released) return;
      released = true;
      active.consumers.remove(consumer);
      if (active.consumers.isEmpty && !active.file.isCompleted) {
        active.cancelToken.cancel('Image consumers left');
      }
    }

    if (abortSignal != null) {
      unawaited(abortSignal.aborted.then((_) => release()));
    }
    if (ownsStream) {
      active.observation
          .mergeFacts(const ReaderImageFacts(onlineCacheHit: false));
      // Header failures can precede the first body subscription.
      unawaited(active.file.future
          .then<void>((_) {}, onError: (Object _, StackTrace __) {}));
      _inFlight[key] = active;
      unawaited(
          _download(url, key, headers, active, maximumBytes, followRedirects));
    }
    try {
      final length = await (abortSignal == null
          ? active.headers.future
          : Future.any<int?>([
              active.headers.future,
              abortSignal.aborted
                  .then<int?>((_) => throw StateError('Image load aborted')),
            ]));
      if (abortSignal?.isAborted == true) {
        release();
        throw StateError('Image load aborted');
      }
      Future<File> relayFile(Future<File> pending) async {
        try {
          final file = await pending;
          if (abortSignal?.isAborted != true) {
            forwardReaderImageFacts(active.observation);
          }
          return file;
        } catch (error, stack) {
          // Body/publication errors arrive AFTER _acquire returned its headers.
          // Relay in this consumer's Zone, not the first downloader's Zone.
          if (abortSignal?.isAborted != true) {
            forwardReaderImageStage(active.observation, error, stack);
          }
          rethrow;
        }
      }

      final file = relayFile(abortSignal == null
          ? active.file.future
          : Future.any<File>([
              active.file.future,
              abortSignal.aborted
                  .then<File>((_) => throw StateError('Image load aborted')),
            ]));
      // The stream may be subscribed only after cancellation/body failure.
      unawaited(file.then<void>((_) {}, onError: (Object _, StackTrace __) {}));
      return (file: file, length: length, release: release);
    } catch (error, stack) {
      // Surface the shared transfer's real innermost stage to this consumer,
      // whose first consumer may have had no observer at all.
      forwardReaderImageStage(active.observation, error, stack);
      release();
      // 淘汰/切章清理产生的"排队项已丢弃"是取消，不是失败：折成既有取消
      // 哨兵，让页控件静默回落占位。**真实失败仍原样抛出**（只有
      // `ReaderImageEvicted` 这一种会被折）。
      if (error is ReaderImageEvicted) {
        throw StateError('Image load aborted');
      }
      rethrow;
    }
  }

  Stream<List<int>> getImageBytes(
    String url, {
    Map<String, String>? headers,
    StreamImageAbortSignal? abortSignal,
    String? cacheIdentity,
    int maximumBytes = OnlineImageCache.maxInputBytes,
    bool followRedirects = true,
  }) async* {
    final result = await getImage(url,
        headers: headers,
        abortSignal: abortSignal,
        cacheIdentity: cacheIdentity,
        maximumBytes: maximumBytes,
        followRedirects: followRedirects);
    yield* result.stream;
  }

  Future<void> _download(String url, String key, Map<String, String>? headers,
          _ImageTransfer transfer, int maximumBytes, bool followRedirects) =>
      ReaderImageObservation.run(transfer.observation, () async {
        // Cancellation is set by cleanup for EVERY failure, so the real cause
        // must be captured at the boundary BEFORE that call.
        void recordFetch(Object error, StackTrace stack) {
          if (transfer.cancelToken.isCancelled) return;
          observeReaderImageFailure(ReaderImageStage.fetch, error, stack);
        }

        try {
          late final ResponseBody body;
          late final HttpImageBodyContract contract;
          late final String contentType;
          ReaderImageGateTicket? ticket;
          try {
            // 门只挂在真正的传输上（`ownsStream` 才进这里，复用者与缓存命中
            // 都不排队、不占槽）。槽位在 `finally` 里归还，且与 `_dio.get`
            // 同一个 try：否则超时/取消时槽位会永久泄漏。
            ticket = await readerGate.acquire(
              transfer.priority,
              transfer.distance,
              onEvicted: () {
                transfer.onEvicted?.call();
                transfer.cancelToken.cancel('evicted by distance');
              },
            );
            transfer.gateTicket = ticket;
            // 排队期间消费者可能已全部离场（或本传输已被切章清理取消）：
            // 不要发起注定被丢弃的请求。
            if (transfer.cancelToken.isCancelled) {
              throw StateError('Image load aborted');
            }
            final response = await _dio.get<ResponseBody>(url,
                options: Options(
                    headers: headers,
                    responseType: ResponseType.stream,
                    followRedirects: followRedirects),
                cancelToken: transfer.cancelToken);
            observeReaderImageFacts(
                httpStatusClass: readerHttpStatusClass(response.statusCode));
            final received = response.data;
            if (received == null) {
              throw const HttpImageBodyException('empty-body');
            }
            body = received;
            contract = HttpImageBodyContract.fromHeaders(response.headers.map,
                maximumBytes: maximumBytes);
            contentType = response.headers.value('content-type') ?? '';
          } catch (error, stack) {
            // Only a typed actual response supplies a status; no text parsing.
            if (error is DioException && error.response?.statusCode != null) {
              observeReaderImageFacts(
                  httpStatusClass:
                      readerHttpStatusClass(error.response!.statusCode));
            }
            // Request/header/transport failure = fetch.
            recordFetch(error, stack);
            rethrow;
          } finally {
            // 槽位覆盖「等头 + 读体」，与 `_dio.get` 同生命周期。
            if (ticket != null) {
              transfer.gateTicket = null;
              ticket.onEvicted = null;
              readerGate.release();
            }
          }
          transfer.headers.complete(contract.expectedBytes);
          Stream<List<int>> chunks() async* {
            try {
              await for (final chunk in contract
                  .validate(body.stream.timeout(const Duration(seconds: 30)))) {
                if (transfer.cancelToken.isCancelled) {
                  throw StateError('Image load aborted');
                }
                yield chunk;
              }
              if (transfer.cancelToken.isCancelled) {
                throw StateError('Image load aborted');
              }
            } catch (error, stack) {
              // HTTP body validation/transport while consumed = fetch.
              recordFetch(error, stack);
              rethrow;
            }
          }

          final file = await OnlineImageCache.instance.putStream(key, chunks(),
              contentType: contentType,
              expectedBytes: contract.expectedBytes,
              maximumBytes: maximumBytes,
              isCancelled: () => transfer.cancelToken.isCancelled);
          transfer.file.complete(file);
        } catch (error, stack) {
          transfer.cancelToken.cancel('Image body rejected');
          if (!transfer.headers.isCompleted) {
            transfer.headers.completeError(error, stack);
          }
          if (!transfer.file.isCompleted) {
            transfer.file.completeError(error, stack);
          }
        } finally {
          if (identical(_inFlight[key], transfer)) _inFlight.remove(key);
        }
      });
}
