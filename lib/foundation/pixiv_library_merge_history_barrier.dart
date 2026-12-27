/// Pixiv 库合并的历史写屏障与进程内旧→新 target 别名（计划 126 §10.5）。
///
/// 职责边界：
/// * 本文件不改 `history.dart`；E 在历史写入口调用这里的 API。
/// * `HistoryWriteBarrier` 只做**准入与顺序**：普通异步写排队不丢，merge
///   owner 通过专用 SQL 连接写库，不调用会再次进入屏障的公共写方法。
/// * `HistoryTargetAliasRegistry` 是进程内表，切根提交时登记，保留到进程结束
///   （绝不从 journal 恢复旧页面可写）；解析沿链传递并带环/深度保护。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'pixiv_library_merge_gate.dart';

/// 历史写入/删除因合并被拒（或屏障重入）时抛出的可读异常。
class HistoryWriteBlocked implements Exception {
  const HistoryWriteBlocked(
    this.message, {
    this.target,
    this.operation,
  });

  final String message;
  final String? target;
  final String? operation;

  @override
  String toString() =>
      'HistoryWriteBlocked${operation == null ? '' : '($operation)'}: $message';
}

/// alias 解析发现环、超过最大深度或登记冲突时抛出（可读、可捕获）。
class HistoryAliasResolutionException extends HistoryWriteBlocked {
  const HistoryAliasResolutionException(
    super.message, {
    super.target,
    this.hops,
    this.cycle = false,
  }) : super(operation: 'alias-resolve');

  final int? hops;
  final bool cycle;
}

/// 普通异步写被 arm 后 FIFO 排队；`run` 完成调用方 completer，失败由 drain
/// 调用 `fail`。解析 alias 发生在其被放行时（而不是入队时）。
class _PendingHistoryWrite {
  _PendingHistoryWrite({
    required this.target,
    required this.run,
    required this.fail,
  });

  final String target;
  final Future<void> Function(String resolvedTarget) run;
  final void Function(Object error, StackTrace stackTrace) fail;
}

enum HistoryWriteBarrierState { idle, armed, writerHeld, draining }

/// 进程内旧 target → 新 target 表（计划 126 §9.1/§10.5）。
///
/// 单跳解析不够：连续合并 A→B、B→C 后，旧页面写 A 必须落到 C；旧 A→B 不回写
/// 或重绑。表在任何 merge journal 被删除/归档后仍保留到进程结束。
class HistoryTargetAliasRegistry {
  HistoryTargetAliasRegistry();

  static final HistoryTargetAliasRegistry instance =
      HistoryTargetAliasRegistry();

  /// 最多允许 16 跳 alias；第 17 跳（含）之前拒绝。
  static const int maxChainDepth = 16;

  final Map<String, String> _aliases = <String, String>{};

  /// 登记单条 old→new（幂等：相同 old→new 重复登记无副作用）。
  /// old 已指向不同 new 时抛 [HistoryAliasResolutionException]。
  void register(String oldTarget, String newTarget) {
    registerAll(<String, String>{oldTarget: newTarget});
  }

  /// 原子校验并登记一批映射。先检查全部输入与既有表的冲突，全部通过后才
  /// 写入，避免半登记；相同 old→new 视为幂等成功。
  void registerAll(Map<String, String> mappings) {
    final staged = <String, String>{};
    for (final entry in mappings.entries) {
      final oldTarget = entry.key;
      final newTarget = entry.value;
      if (oldTarget.isEmpty || newTarget.isEmpty) {
        throw HistoryAliasResolutionException(
          '历史 target 别名不能为空',
          target: oldTarget,
        );
      }
      final existing = _aliases[oldTarget] ?? staged[oldTarget];
      if (existing != null && existing != newTarget) {
        throw HistoryAliasResolutionException(
          '历史 target 别名冲突：$oldTarget 已指向 $existing，不能再指向 $newTarget',
          target: oldTarget,
        );
      }
      staged[oldTarget] = newTarget;
    }
    _aliases.addAll(staged);
  }

  /// 沿 alias 链解析到最终 target。A→B→C 返回 C；遇环或超过 16 跳拒绝，
  /// 绝不返回半途 target。
  String resolve(String target) {
    var current = target;
    var hops = 0;
    final visited = <String>{current};
    while (true) {
      final next = _aliases[current];
      if (next == null) return current;
      if (!visited.add(next)) {
        throw HistoryAliasResolutionException(
          '历史 target 别名存在环，拒绝写入：$target（在 $next 处成环）',
          target: target,
          hops: hops + 1,
          cycle: true,
        );
      }
      if (hops >= maxChainDepth) {
        throw HistoryAliasResolutionException(
          '历史 target 别名链超过最大深度 $maxChainDepth，拒绝写入：$target',
          target: target,
          hops: hops + 1,
        );
      }
      hops++;
      current = next;
    }
  }

  /// 直接登记值（不展开链）；仅用于屏障核对本次切根登记的完整性。
  String? directTargetOf(String oldTarget) => _aliases[oldTarget];

  bool containsKey(String oldTarget) => _aliases.containsKey(oldTarget);

  Map<String, String> get snapshot =>
      Map<String, String>.unmodifiable(_aliases);

  int get length => _aliases.length;

  /// 仅供测试重置进程内表。
  @visibleForTesting
  void resetForTest() => _aliases.clear();
}

final Object _historyWriteBarrierZoneKey = Object();

/// 历史写屏障单例（也可构造独立实例供测试、注入自己的 alias 表）。
///
/// 生命周期：`idle → arm → acquireMergeWriter → writerHeld →
/// releaseAfterCutoverAndDrain → draining → idle`。
/// 失败/停止后 writer 仍由 D/E 显式恢复流程持有；本类不会自动释放。
class HistoryWriteBarrier {
  HistoryWriteBarrier({
    HistoryTargetAliasRegistry? aliasRegistry,
    bool Function()? mergePending,
    bool Function()? mergeActiveOrPending,
  })  : _aliases = aliasRegistry ?? HistoryTargetAliasRegistry.instance,
        _mergePending =
            mergePending ?? _defaultPendingJournalWithoutActiveLease,
        _mergeActiveOrPending = mergeActiveOrPending ??
            (mergePending ?? _defaultMergeActiveOrPending);

  static final HistoryWriteBarrier instance = HistoryWriteBarrier();

  /// 需要压制普通历史写的“残留 pending”：journal 存在但本进程没有本次合并
  /// 的 active lease（冷启动/停止/失败/崩溃重启）。active lease 且 barrier
  /// idle（尚未 arm）的条目阶段不属于此条件，普通写允许并计入 in-flight。
  static bool _defaultPendingJournalWithoutActiveLease() {
    final gate = PixivLibraryMergeGate.instance;
    if (gate.hasActiveLease) return false;
    return gate.hasBlockingJournal;
  }

  /// active lease 或未完成的持久 journal（含损坏/不支持版本）都算“仍在合并”，
  /// 用于删除类入口；普通历史写是否放行另由 `_mergePending` 判断。
  static bool _defaultMergeActiveOrPending() {
    final gate = PixivLibraryMergeGate.instance;
    if (gate.hasActiveLease) return true;
    return gate.hasBlockingJournal;
  }

  final HistoryTargetAliasRegistry _aliases;
  final bool Function() _mergePending;
  final bool Function() _mergeActiveOrPending;

  HistoryWriteBarrierState _state = HistoryWriteBarrierState.idle;
  String? _writerMergeId;
  int _inFlight = 0;
  Completer<void>? _inFlightZero;
  final List<_PendingHistoryWrite> _pending = <_PendingHistoryWrite>[];
  final Set<String> _blockedOldTargets = <String>{};
  Map<String, String> _expectedMappings = const <String, String>{};

  HistoryWriteBarrierState get state => _state;
  bool get isIdle => _state == HistoryWriteBarrierState.idle;
  bool get isArmed => _state == HistoryWriteBarrierState.armed;
  bool get isWriterHeld => _state == HistoryWriteBarrierState.writerHeld;
  bool get isDraining => _state == HistoryWriteBarrierState.draining;
  bool get isBusy => _state != HistoryWriteBarrierState.idle;

  /// “无 active lease 的残留 journal pending”才为 true（冷启动/停止/失败）。
  /// active lease + barrier idle 的条目阶段为 false，普通历史写可继续；
  /// armed/writerHeld/draining 由 [isBusy] 表示。E 的 import/direct-write
  /// 同步准入也会因此允许本次 active lease 的 pre-arm 普通写。
  bool get isMergePending => _mergePending();
  String? get writerMergeId => _writerMergeId;
  int get inFlightCount => _inFlight;
  Set<String> get blockedOldTargets =>
      Set<String>.unmodifiable(_blockedOldTargets);
  HistoryTargetAliasRegistry get aliases => _aliases;

  bool get _inGuardedZone =>
      identical(Zone.current[_historyWriteBarrierZoneKey], this);

  T _runInBarrierZone<T>(T Function() body) => runZoned(
        body,
        zoneValues: <Object?, Object?>{_historyWriteBarrierZoneKey: this},
      );

  /// 普通异步写入口（E 的 addHistory/saveReadHistory/ensure*/导入等调用）：
  /// 先在屏障准入（armed 后 FIFO 等待不丢），放行后再解析 alias 到最终
  /// target 并交给 `body`；body 抛错只影响该写，不阻断后续排队写。
  Future<T> runAsyncWrite<T>(
    String target,
    Future<T> Function(String resolvedTarget) body,
  ) async {
    if (_inGuardedZone) {
      throw const HistoryWriteBlocked(
        '历史写屏障不可重入：守卫内不得再次调用公共历史写入口',
        operation: 'runAsyncWrite',
      );
    }
    if (_state == HistoryWriteBarrierState.idle) {
      // active lease 且 barrier 尚未 arm（D 的条目阶段）：普通写照常放行并
      // 计入 in-flight，D arm 后的 acquireMergeWriter 会等待这些写完成。
      // journal 存在但没有 active lease（冷启动/停止/失败）才继续拒绝。
      _ensureOrdinaryHistoryWriteAllowed();
      _beginInFlight();
      try {
        final resolved = resolveWriteTarget(target);
        return await _runInBarrierZone<Future<T>>(() => body(resolved));
      } finally {
        _endInFlight();
      }
    }
    final completer = Completer<T>();
    _pending.add(_PendingHistoryWrite(
      target: target,
      run: (resolvedTarget) async {
        final value = await _runInBarrierZone<Future<T>>(
          () => body(resolvedTarget),
        );
        if (!completer.isCompleted) completer.complete(value);
      },
      fail: (error, stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
      },
    ));
    return completer.future;
  }

  /// 不基于 target 的在飞普通操作（典型：E 的普通 `HistoryManager.init()`
  /// 分支）计入 `acquireMergeWriter` 等待的 in-flight。仅 idle 可进入，
  /// active lease 尚未 arm 时也可进入；冷启动/停止后的残留 pending 仍拒绝。
  Future<T> runPreArmOperation<T>(Future<T> Function() body) async {
    if (_inGuardedZone) {
      throw const HistoryWriteBlocked(
        '历史写屏障不可重入：守卫内不得再次调用普通历史初始化入口',
        operation: 'runPreArmOperation',
      );
    }
    if (_state != HistoryWriteBarrierState.idle) {
      throw const HistoryWriteBlocked(
        '合并进行中，不能新开始普通历史初始化/写入；请复用既有初始化状态或走冷启动只读路径',
        operation: 'runPreArmOperation',
      );
    }
    _ensureOrdinaryHistoryWriteAllowed();
    _beginInFlight();
    try {
      return await _runInBarrierZone<Future<T>>(body);
    } finally {
      _endInFlight();
    }
  }

  /// 等已进入屏障的普通写在飞完成；此时不阻止新写（arm 后才排队）。
  Future<void> waitForInFlight() {
    if (_inFlight == 0) return Future<void>.value();
    return (_inFlightZero ??= Completer<void>()).future;
  }

  void _beginInFlight() {
    _inFlight++;
  }

  void _endInFlight() {
    if (_inFlight > 0) _inFlight--;
    if (_inFlight == 0) {
      final zero = _inFlightZero;
      _inFlightZero = null;
      if (zero != null && !zero.isCompleted) zero.complete();
    }
  }

  /// 进入历史阶段前 arm：记录本次 merge 的预期映射（仅校验，不登记 alias；
  /// alias 必须在切根提交成功后由 D 用 `registerAll` 登记），并记录本次
  /// 不应被映射的冲突/未处理旧 target，写入时拒绝。
  void arm(
    String mergeId, {
    Map<String, String> oldToNewMappings = const <String, String>{},
    Set<String> blockedOldTargets = const <String>{},
  }) {
    if (mergeId.isEmpty) {
      throw ArgumentError.value(mergeId, 'mergeId', '不能为空');
    }
    if (_state != HistoryWriteBarrierState.idle) {
      throw StateError('历史写屏障已处于 $_state，不能重复 arm');
    }
    if (_inGuardedZone) {
      throw StateError('不可在历史写守卫内 arm 合并写屏障');
    }
    _writerMergeId = mergeId;
    _expectedMappings = Map<String, String>.unmodifiable({
      ...oldToNewMappings,
    });
    _blockedOldTargets.addAll(
      blockedOldTargets.where((target) => target.isNotEmpty),
    );
    _state = HistoryWriteBarrierState.armed;
  }

  /// 取得唯一 writer：等待 arm 前已入队的普通写完成；arm 后到达的普通写
  /// 留在 FIFO 队列。返回后 merge 只用自己的连接/原语写历史。
  Future<void> acquireMergeWriter() async {
    if (_state != HistoryWriteBarrierState.armed) {
      throw StateError('历史写屏障不在 armed 状态，不能取得 merge writer');
    }
    await waitForInFlight();
    if (_state != HistoryWriteBarrierState.armed) {
      throw StateError('历史写屏障状态已变化，未能取得 merge writer');
    }
    _state = HistoryWriteBarrierState.writerHeld;
  }

  /// merge 内部历史阶段使用：不取公共 await 锁、不解析 alias；仅当前
  /// merge writer 且对应 mergeId 可进入。不可在内部再调用公共历史写方法。
  Future<T> runAsMergeOwner<T>(
    String mergeId,
    Future<T> Function() body,
  ) async {
    if (_state != HistoryWriteBarrierState.writerHeld ||
        _writerMergeId != mergeId) {
      throw StateError('不是当前合并历史阶段的 writer，拒绝内部历史写入');
    }
    if (_inGuardedZone) {
      throw StateError('merge-owner 历史写入不可重入公共屏障');
    }
    return _runInBarrierZone<Future<T>>(body);
  }

  /// 删除/清空/批量删除前同步检查：合并进行中（admission/hold/journal/
  /// armed/writer/draining）一律拒绝，不删任何历史行。
  void ensureDeletesAllowed() {
    if (_state != HistoryWriteBarrierState.idle) {
      throw const HistoryWriteBlocked(
        '合并进行中，阅读历史的删除/清空暂不可用，请完成或恢复合并',
        operation: 'delete',
      );
    }
    if (_mergeActiveOrPending()) {
      throw const HistoryWriteBlocked(
        '合并进行中，阅读历史的删除/清空暂不可用，请完成或恢复合并',
        operation: 'delete',
      );
    }
  }

  void _ensureOrdinaryHistoryWriteAllowed() {
    if (!_mergePending()) return;
    throw const HistoryWriteBlocked(
      '合并尚未完成，阅读历史写入不可用；请完成或显式恢复合并后再试',
      operation: 'write',
    );
  }

  /// 解析写 target 到最终 target；命中本次/历史合并的冲突旧 target 则拒绝。
  /// E 的删除入口应先 `ensureDeletesAllowed()`，再用本方法解析 alias。
  String resolveWriteTarget(String target) {
    final resolved = _aliases.resolve(target);
    if (_blockedOldTargets.contains(target) ||
        _blockedOldTargets.contains(resolved)) {
      throw HistoryWriteBlocked(
        '该旧本地阅读记录属于合并中未映射/冲突的项，已拒绝写入旧 target',
        target: target,
        operation: 'resolve-alias',
      );
    }
    return resolved;
  }

  /// 切根提交后调用：核对本次预期 alias 一个不缺，再按 FIFO 排空排队写。
  /// 每次排队写都在放行时解析最终 alias（A→B→C）；删/改在放行后同样经
  /// 解析。完成排空后回到 idle；遇停/失败由调用方不调用本方法，屏障保留。
  Future<void> releaseAfterCutoverAndDrain() async {
    if (_state != HistoryWriteBarrierState.writerHeld) {
      throw StateError('历史写屏障不在 writerHeld 状态，不能释放');
    }
    for (final entry in _expectedMappings.entries) {
      final direct = _aliases.directTargetOf(entry.key);
      if (direct == null) {
        throw StateError('切根别名登记缺项，不能释放历史写屏障：${entry.key}');
      }
      if (direct != entry.value) {
        throw StateError(
          '切根别名登记不一致，不能释放历史写屏障：${entry.key} -> $direct（预期 ${entry.value}）',
        );
      }
    }
    _state = HistoryWriteBarrierState.draining;
    try {
      await _drainPending();
    } finally {
      if (_pending.isEmpty) {
        _state = HistoryWriteBarrierState.idle;
        _writerMergeId = null;
        _expectedMappings = const <String, String>{};
      }
    }
  }

  Future<void> _drainPending() async {
    while (_pending.isNotEmpty) {
      final entry = _pending.removeAt(0);
      try {
        final resolved = resolveWriteTarget(entry.target);
        await entry.run(resolved);
      } catch (error, stackTrace) {
        entry.fail(error, stackTrace);
      }
    }
  }

  /// 仅测试重置；未完成等待者以 `HistoryWriteBlocked` 结束，避免遗留挂起
  /// future。alias 表另有 `HistoryTargetAliasRegistry.resetForTest()`。
  @visibleForTesting
  void resetForTest() {
    final pending = List<_PendingHistoryWrite>.of(_pending);
    _pending.clear();
    for (final entry in pending) {
      entry.fail(
        const HistoryWriteBlocked(
          '历史写屏障测试重置，等待中的写入已取消',
          operation: 'reset',
        ),
        StackTrace.current,
      );
    }
    _inFlight = 0;
    final zero = _inFlightZero;
    _inFlightZero = null;
    if (zero != null && !zero.isCompleted) zero.complete();
    _state = HistoryWriteBarrierState.idle;
    _writerMergeId = null;
    _expectedMappings = const <String, String>{};
    _blockedOldTargets.clear();
  }
}
