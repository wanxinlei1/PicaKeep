/// Pixiv 库合并的**写闸门、启动屏障与根级租约**（计划 126 §10）。
///
/// 本文件提供三类互相配合的能力：
/// 1. 持久屏障：启动时只读 `App.dataPath/pixiv_library_merge/journal.json`。
///    journal 缺失也安装 provider；valid 时按源/目标根阻断；损坏/不支持版本
///    时对已知 Pixiv 根保守阻断，绝不删除或改写 journal。
/// 2. 运行态租约：`acquirePixivLibraryMergeLease` 在第一个 await 前设置
///    admission，随后调用注册的两阶段在线队列 fence，成功后进入 hold。
///    admission 只阻止新合并/新相关队列操作；hold 才让根写入与扫描门生效。
/// 3. 与 `PixivLibrary` 的组合：provider 未安装一律拒绝写入；
///    `allowRootMigration` 只绕过 M2 根搬迁屏障，不能绕过本闸门。
///
/// **不在本文件读写 settings / roots / journal 内容**：启动安装只读状态，
/// 恢复由合并核心显式调用已注册的 handler。测试全部可注入临时 `dataPath`，
/// 不访问真实 `App.dataPath`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import 'app.dart';
import '../base.dart' show appdata;
import 'migration_checkpoints.dart';
import 'migration_task.dart';
import 'pixiv_download_naming.dart' show pixivDownloadDirSettingIndex;
import 'pixiv_library.dart';
import 'pixiv_library_merge_models.dart' show kPixivLibraryMergeTaskKind;
import 'pixiv_library_merge_store.dart';

/// 根/文件写入被合并屏障拒绝时抛出的可识别异常。
///
/// 与 provider 未安装时 `PixivLibrary` 抛出的 `StateError` 区分：本异常表示
/// 屏障已安装，但当前确有合并或不可读的合并日志阻止写入。
class PixivLibraryMergeBlocked implements Exception {
  const PixivLibraryMergeBlocked(
    this.message, {
    this.path,
    this.operation,
    this.reason = 'merge-pending',
    this.mergeId,
    this.journalPath,
  });

  final String message;
  final String? path;
  final String? operation;
  final String reason;
  final String? mergeId;
  final String? journalPath;

  @override
  String toString() => 'PixivLibraryMergeBlocked($reason): $message';
}

/// 在线下载队列的两阶段 fence 契约（由 `OnlineDownloadManager` 实现/适配后
/// 用 `PixivLibraryMergeGate.registerQueueFence` 注册）。
///
/// 要求（计划 126 §10.1）：
/// * `acquirePixivLibraryMergeFence` 必须在第一个 await 前同步设置 admission，
///   只阻断与源/目标根、libraryId/folder、根内临时输出相关的**新**入队/控制/
///   调度；不阻断既有已准入写者的写盘/保存队列，也不阻断无关普通任务；
/// * 同步发现相关 `activeRun` 或相关未完成任务（含 paused/error/cancelled）
///   时立即回滚 admission 并抛出，不改任务状态、不等待其完成；
/// * 只有已在途队列加载/队列尾写/普通保存才等待正常收尾（tail 期间不得启用
///   hold 写拒绝）；tail 结束后在**不含 await 的同步临界段**重检，无相关任务
///   才升级 hold；否则回滚 admission；
/// * 不调用 pauseAll、不调用 saveQueue、不写队列文件、不改 task/target；
/// * `releasePixivLibraryMergeFence` 只清本次 fence 自有 admission/hold 状态。
abstract interface class PixivLibraryMergeQueueFence {
  Future<void> acquirePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request);

  Future<void> releasePixivLibraryMergeFence(
      PixivLibraryMergeFenceRequest request);
}

/// 传给队列 fence 的只读请求（路径为规范绝对路径）。
class PixivLibraryMergeFenceRequest {
  const PixivLibraryMergeFenceRequest({
    required this.from,
    required this.to,
    required this.resuming,
  });

  final String from;
  final String to;
  final bool resuming;
}

/// 根级写租约。只能由 [PixivLibraryMergeGate.acquirePixivLibraryMergeLease]
/// 创建；持有者用 [ownerCapabilityFor] 取得仅供本次 source/target 使用的
/// 不可伪造 merge-owner 能力。
class PixivLibraryMergeLease {
  PixivLibraryMergeLease._(
    this.from,
    this.to,
    this.resuming,
    this.leaseId,
  );

  final String from;
  final String to;
  final bool resuming;
  final String leaseId;

  bool _holdActive = false;
  bool _released = false;
  PixivLibraryMergeQueueFence? _fence;
  PixivLibraryMergeFenceRequest? _request;
  bool _fenceAcquired = false;

  bool get isActive =>
      !_released && identical(PixivLibraryMergeGate.instance._lease, this);

  /// admission 阶段为 false；队列 fence 成功后为 true（直到释放）。
  bool get isHoldActive => isActive && _holdActive;
  bool get isAdmissionActive => isActive && !_holdActive;

  /// 仅本次租约的源根或目标根可取得能力，且必须已进入 hold。
  PixivLibraryMergeOwnerCapability ownerCapabilityFor(String root) {
    final normalized = _normalizeMergeGuardPath(root);
    if (!isHoldActive ||
        !(p.equals(normalized, from) || p.equals(normalized, to))) {
      throw StateError('没有本次 Pixiv 库合并源/目标根的有效独占权限');
    }
    return PixivLibraryMergeOwnerCapability._(this, normalized);
  }

  /// 幂等释放：只清 gate 与本次队列 fence 的自有状态，不写队列、不改任务。
  Future<void> release() => PixivLibraryMergeGate._releaseLease(this);
}

/// 不可伪造的 merge-owner 根写能力；构造器私有，校验同时比对当前租约身份、
/// source/target 范围与 hold 状态，释放后立即失效。
class PixivLibraryMergeOwnerCapability {
  PixivLibraryMergeOwnerCapability._(this._lease, this._root);

  final PixivLibraryMergeLease _lease;
  final String _root;
}

final Object _pixivMergeBarrierWriterZoneKey = Object();

/// 扫描/封面同步的读写屏障（计划 126 §10.1 第 4 步）。
///
/// * `runExclusive` 只接受当前 gate lease（hold）的 merge 核心：它先预留
///   writer（新 reader 从此等待），等进行中的 reader 全部结束，再允许整个
///   merge 操作独占执行；finally 释放 writer。
/// * `runShared` 给扫描/封面同步等 reader：正常时计数执行；writer pending/
///   active 时等待，writer 结束后重新判定。没有活跃 writer 但 merge
///   lease 或 journal 仍存在（停止/失败/重启）时返回 `null` 并**不执行**
///   action，调用方不得发布部分结果；journal 删除后再次调用才会执行。
///
/// writer 内不可重入 `runShared`（会自等）；merge 内部读/封面登记走
/// gate 的 owner 路径，不调用公共 reader。
class PixivLibraryMergeBarrier {
  PixivLibraryMergeBarrier._();

  static final PixivLibraryMergeBarrier instance = PixivLibraryMergeBarrier._();

  int _readers = 0;
  bool _writerPending = false;
  bool _writerActive = false;
  PixivLibraryMergeLease? _writerLease;
  Completer<void>? _readersZero;
  Completer<void>? _writerDone;

  bool get hasActiveWriter => _writerActive;
  bool get hasPendingWriter => _writerPending;
  bool get hasActiveReader => _readers > 0;
  int get activeReaders => _readers;
  PixivLibraryMergeLease? get writerLease => _writerLease;

  bool get _inWriterZone =>
      identical(Zone.current[_pixivMergeBarrierWriterZoneKey], this);

  bool _mergeReadsShouldSkip() {
    final gate = PixivLibraryMergeGate.instance;
    if (!gate.isGuardInstalled) return true;
    return gate.hasActiveLease || gate.hasBlockingJournal;
  }

  /// 扫描/封面同步 reader。返回 null 表示因未完成合并（无活跃 writer）而
  /// 主动跳过：不要发布任何部分结果。writer 活跃时等待其释放后再判定。
  Future<T?> runShared<T>(
    Future<T> Function() action, {
    bool skipIfMergePending = true,
  }) async {
    if (_inWriterZone) {
      throw StateError('Pixiv 库合并 writer 内不可重入共享扫描/封面读取');
    }
    while (true) {
      if (_writerPending || _writerActive) {
        await (_writerDone ??= Completer<void>()).future;
        continue;
      }
      if (skipIfMergePending && _mergeReadsShouldSkip()) return null;
      _readers++;
      try {
        return await action();
      } finally {
        if (_readers > 0) _readers--;
        if (_readers == 0) {
          final zero = _readersZero;
          _readersZero = null;
          if (zero != null && !zero.isCompleted) zero.complete();
        }
      }
    }
  }

  /// merge 核心取得 writer 并执行 action；调用方必须持有本次 gate hold
  /// lease。等待 reader 期间 lease 失效或 action 抛错时 finally 仍释放 writer。
  Future<T> runExclusive<T>(
    PixivLibraryMergeLease lease,
    Future<T> Function() action,
  ) async {
    if (_inWriterZone) {
      throw StateError('Pixiv 库合并扫描/封面 writer 不可重入');
    }
    final gate = PixivLibraryMergeGate.instance;
    if (!gate.isGuardInstalled ||
        !lease.isHoldActive ||
        !identical(gate.activeLease, lease)) {
      throw const PixivLibraryMergeBlocked(
        '没有本次 Pixiv 库合并的有效 gate lease（hold），拒绝取得扫描/封面 writer',
        reason: 'merge-barrier-lease-required',
      );
    }
    if (_writerPending || _writerActive) {
      throw StateError('Pixiv 库合并扫描/封面 writer 已存在或正在等待');
    }
    _writerPending = true;
    _writerLease = lease;
    _writerDone = Completer<void>();
    try {
      if (_readers > 0) {
        await (_readersZero ??= Completer<void>()).future;
      }
      if (!lease.isHoldActive || !identical(gate.activeLease, lease)) {
        throw const PixivLibraryMergeBlocked(
          'Pixiv 库合并 lease 在等待扫描/封面 reader 期间失效，拒绝取得 writer',
          reason: 'merge-barrier-lease-required',
        );
      }
      _writerActive = true;
      return await runZoned(
        action,
        zoneValues: <Object?, Object?>{
          _pixivMergeBarrierWriterZoneKey: this,
        },
      );
    } finally {
      _writerActive = false;
      _writerPending = false;
      _writerLease = null;
      final done = _writerDone;
      _writerDone = null;
      if (done != null && !done.isCompleted) done.complete();
    }
  }

  /// 仅测试清理：取消等待者（让它们重新判定状态），不删除文件/不改变 gate。
  @visibleForTesting
  void resetForTest() {
    _writerPending = false;
    _writerActive = false;
    _writerLease = null;
    _readers = 0;
    final readersZero = _readersZero;
    _readersZero = null;
    if (readersZero != null && !readersZero.isCompleted) {
      readersZero.complete();
    }
    final writerDone = _writerDone;
    _writerDone = null;
    if (writerDone != null && !writerDone.isCompleted) {
      writerDone.complete();
    }
  }
}

/// Pixiv 库合并写闸门单例（计划 126 §10.1/§10.4）。
class PixivLibraryMergeGate {
  PixivLibraryMergeGate._();

  static final PixivLibraryMergeGate instance = PixivLibraryMergeGate._();

  bool _guardInstalled = false;
  bool _testAllowGuard = false;
  bool _usesAppDataPath = false;
  String? _dataPath;
  MergeJournalStore? _store;
  MergeJournalStatus? _status;
  MergeJournalStatus? _startupStatus;
  PixivLibraryMergeLease? _lease;
  PixivLibraryMergeQueueFence? _queueFence;
  bool Function(String path)? _m2Blocked;

  /// 由 D 的合并核心在启动时注册；未注册时 checkpoint resume 明确失败。
  static Future<void> Function()? _resumeHandler;

  // -------------------------------------------------------------------------
  // 启动 / 测试 guard 安装
  // -------------------------------------------------------------------------

  /// GUI 与 headless 两个生产入口共用。**必须在 `await App.init(...)` 后、
  /// 任何 settings/roots/cover/queue 读写前调用**。
  ///
  /// 只读 journal，不创建目录/文件、不写 settings/roots、不删 journal，
  /// 不自动 resume；但无条件注册合并 checkpoint 与 fail-closed root provider。
  static Future<void> installAtStartup({String? dataPath}) async {
    final gate = instance;
    if (gate._lease != null) {
      throw StateError('Pixiv 库合并租约仍持有，不能重新安装启动屏障');
    }
    final path = p.normalize(p.absolute(dataPath ?? App.dataPath));
    final store = MergeJournalStore.forDataPath(path);
    gate
      .._dataPath = path
      .._usesAppDataPath = dataPath == null
      .._store = store
      .._guardInstalled = true
      .._testAllowGuard = false
      .._status = null
      .._startupStatus = null;
    gate._refreshJournalStatusSync();
    gate._startupStatus = gate._status;
    gate._installLibraryHooks();
    gate._publishRootWriteBarrier();
    MigrationTaskController.instance
        .registerCheckpoint(const PixivLibraryMergeCheckpoint());
  }

  /// 仅供测试：安装显式 allow guard（provider 仍做 merge/journal 判断）。
  /// 不读取、不创建任何 `App.dataPath` 文件；不在生产调用。
  @visibleForTesting
  static void installTestAllowGuard() {
    final gate = instance;
    gate._resetInMemoryForTest();
    gate
      .._guardInstalled = true
      .._testAllowGuard = true;
    gate._installLibraryHooks();
    gate._publishRootWriteBarrier();
  }

  /// 仅供测试：清空内存态并把 root provider 置空（之后写入应被 fail-closed
  /// 拒绝，直到重新安装 allow guard）。`restoreAllowGuard:true` 可直接恢复
  /// 集中测试 guard（不是 null）。
  @visibleForTesting
  static void resetForTest({bool restoreAllowGuard = false}) {
    instance._resetInMemoryForTest();
    if (restoreAllowGuard) installTestAllowGuard();
  }

  void _resetInMemoryForTest() {
    final lease = _lease;
    if (lease != null) {
      lease._released = true;
      lease._holdActive = false;
      lease._fenceAcquired = false;
    }
    _lease = null;
    _guardInstalled = false;
    _testAllowGuard = false;
    _usesAppDataPath = false;
    _dataPath = null;
    _store = null;
    _status = null;
    _startupStatus = null;
    _queueFence = null;
    _m2Blocked = null;
    _resumeHandler = null;
    PixivLibrary.rootWriteBlocked = null;
    PixivLibrary.pixivLibraryMergeWriteGuard = null;
    PixivLibrary.pixivLibraryMergeOwnerValidator = null;
    PixivLibraryMergeBarrier.instance.resetForTest();
  }

  /// `pixiv_library_locations.dart` 更新 M2 判断时调用：把 M2 provider 存进
  /// gate 并重新发布 **M2 ∨ merge** 的组合 provider。未安装启动 guard 时
  /// 坚持 fail-closed（provider 保持 null），不能用一次 locations 读取把
  /// merge 屏障覆盖成放宽。
  static void composeRootWriteBarrier(bool Function(String path) m2Blocked) {
    final gate = instance;
    gate._m2Blocked = m2Blocked;
    gate._publishRootWriteBarrier();
  }

  void _installLibraryHooks() {
    // 新开始的 PixivLibrary 独占/写租约按根判定：仅命中本次 merge 的
    // guardedRoots（含子路径/路径祖先）从 admission 起拒绝；无关 Pixiv 根
    // 继续工作。状态不明/损坏时该 helper 保守返回“相关”。
    PixivLibrary.pixivLibraryMergeWriteGuard =
        (root) => ensurePixivLibraryControlAllowed(
              root,
              operation: 'PixivLibrary.exclusive',
            );
    PixivLibrary.pixivLibraryMergeOwnerValidator =
        (capability, root) => _validateOwnerCapability(capability, root);
  }

  void _publishRootWriteBarrier() {
    if (!_guardInstalled) {
      PixivLibrary.rootWriteBlocked = null;
      return;
    }
    final m2Blocked = _m2Blocked;
    PixivLibrary.rootWriteBlocked = (path) {
      if (!_guardInstalled) return true; // 被清空 provider 前一刻也不放行。
      if (m2Blocked?.call(path) == true) return true;
      return _isBlockedByGate(path);
    };
  }

  // -------------------------------------------------------------------------
  // 可观察状态（UI / 队列 / 测试）
  // -------------------------------------------------------------------------

  /// 生产启动安装或集中测试 allow guard 已安装（不等于当前未合并）。
  bool get isGuardInstalled => _guardInstalled;
  bool get isTestAllowGuard => _testAllowGuard;

  /// 启动安装时拍下的 journal 只读快照（供启动提示）；后续变化用
  /// [journalStatus] / [hasBlockingJournal] 查询。
  MergeJournalStatus? get startupJournalStatus => _startupStatus;
  bool get startupPending => _startupStatus?.isValid ?? false;
  bool get startupCorrupt =>
      _startupStatus != null &&
      _startupStatus!.exists &&
      !_startupStatus!.isValid;
  String? get startupError => _startupStatus?.error;
  String? get startupJournalPath => _startupStatus?.path;

  /// 当前 journal 状态（同步只读重读；没有配置 store 时为 null）。
  MergeJournalStatus? get journalStatus {
    _refreshJournalStatusSync();
    return _status;
  }

  /// journal 存在（valid / corrupt / unsupportedVersion）即为 true。
  bool get hasBlockingJournal {
    _refreshJournalStatusSync();
    return _status?.exists ?? false;
  }

  bool get hasValidJournal {
    _refreshJournalStatusSync();
    return _status?.isValid ?? false;
  }

  bool get hasActiveLease => _lease != null;
  bool get isAdmissionActive => _lease?.isAdmissionActive ?? false;
  bool get isHoldActive => _lease?.isHoldActive ?? false;
  PixivLibraryMergeLease? get activeLease => _lease;

  /// 给队列相关性判断的路径集合：当前租约（含 admission）的源/目标 +
  /// 可解析 journal 的源/目标；损坏日志见 [hasCorruptJournal]。
  Set<String> get guardedRoots {
    _refreshJournalStatusSync();
    final roots = <String>{};
    final lease = _lease;
    if (lease != null) {
      roots
        ..add(lease.from)
        ..add(lease.to);
    }
    final status = _status;
    if (status != null && status.isValid) {
      if (status.sourceRoot != null) {
        roots.add(_normalizeMergeGuardPath(status.sourceRoot!));
      }
      if (status.targetRoot != null) {
        roots.add(_normalizeMergeGuardPath(status.targetRoot!));
      }
    }
    return roots;
  }

  bool get hasCorruptJournal {
    _refreshJournalStatusSync();
    return _status != null && _status!.exists && !_status!.isValid;
  }

  /// 合并 active（含 admission、hold）或持久 journal 存在。
  bool get isMergeActive => hasActiveLease || hasBlockingJournal;

  /// 计划要求的静态同义入口。
  static bool isPixivLibraryMergeActive() => instance.isMergeActive;

  /// 当前保护范围内的路径是否被 merge hold/journal/未安装 guard 阻断。
  /// admission 阶段的普通写入不在此处被拦（由队列 fence 处理 in-flight），
  /// 相关根的新 PixivLibrary 控制由 `ensurePixivLibraryControlAllowed` 拦截。
  bool isBlocked(String path) {
    if (!_guardInstalled) return true;
    return _isBlockedByGate(path);
  }

  static bool isPixivLibraryMergeBlocked(String path) =>
      instance.isBlocked(path);

  /// 根/路径是否与当前 merge 相关（含 admission 与 hold）：
  /// * 等于或位于当前租约/journal 的 sourceRoot、targetRoot 内，或是其祖先
  ///   （可能影响 guarded root 的路径）→ true；
  /// * 无关 Pixiv 根 → false；
  /// * journal 损坏/不支持/不可读、guard 未安装、或路径不可判定 → true
  ///   （保守拒绝，不能把“不知道”当无关）。
  ///
  /// 没有活跃 lease 且无 journal 时返回 false；这是给新控制入口做相关性
  /// 判断的 helper，已有写入口仍用 `ensureWritersAllowed(path)`（hold 语义）。
  bool isPathInActiveMergeScope(String path) {
    if (!_guardInstalled) return true;
    _refreshJournalStatusSync();
    final lease = _lease;
    final status = _status;
    final hasPending = lease != null || (status?.exists ?? false);
    if (!hasPending) return false;
    if (status != null && status.exists && !status.isValid) return true;
    if (path.trim().isEmpty) return true;
    late String normalized;
    try {
      normalized = _normalizeMergeGuardPath(path);
    } catch (_) {
      return true;
    }
    if (lease != null && _leaseCoversPathForControl(lease, normalized)) {
      return true;
    }
    if (status != null &&
        status.isValid &&
        _journalRootsCoverPathForControl(status, normalized)) {
      return true;
    }
    return false;
  }

  /// 静态同义入口，供 OnlineDownloadManager 等判断路径/任务是否相关。
  static bool isPixivLibraryMergeRelatedPath(String path) =>
      instance.isPathInActiveMergeScope(path);

  // -------------------------------------------------------------------------
  // 写入查询 / 等待
  // -------------------------------------------------------------------------

  /// 同步检查写入；被拒抛 [PixivLibraryMergeBlocked]；provider 未安装抛
  /// `StateError`（fail-closed）。所有写入口在副作用前调用本方法。
  static void ensureWritersAllowed(
    String path, {
    String operation = 'write',
  }) {
    final gate = instance;
    if (!gate._guardInstalled) {
      throw StateError('Pixiv 库写屏障未安装，拒绝写入：$operation');
    }
    final blocked = gate._blockedExceptionFor(path, operation: operation);
    if (blocked != null) throw blocked;
  }

  /// PixivLibrary 新控制（exclusive/acquireLease/createBatch 等）的根相关性
  /// 守卫：只拒绝命中本次 merge 保护范围的根；无关 Pixiv 根放行，因此 merge
  /// 期间另一套独立 Pixiv 库可正常 initialize/操作。guard 未安装仍 fail-closed。
  /// M2/M1/M4 等仍走各自的全局 `ensureNoMergeInProgress`，不在此放宽。
  static void ensurePixivLibraryControlAllowed(
    String root, {
    String operation = 'PixivLibrary.exclusive',
  }) {
    final gate = instance;
    if (!gate._guardInstalled) {
      throw StateError('Pixiv 库写屏障未安装，拒绝操作：$operation');
    }
    if (!gate.isPathInActiveMergeScope(root)) return;
    throw gate._controlBlockedException(root, operation: operation);
  }

  /// 等待路径可写（轮询读取最新 journal 状态；只等待，不修改任何状态）。
  static Future<void> waitUntilWritersAllowed(
    String path, {
    String operation = 'write',
    Duration retryDelay = const Duration(milliseconds: 20),
  }) async {
    while (true) {
      try {
        ensureWritersAllowed(path, operation: operation);
        return;
      } on PixivLibraryMergeBlocked {
        await Future<void>.delayed(retryDelay);
      }
    }
  }

  /// 控制类入口（M1/M2、remember/根列表修改、新合并）：无论路径是否相关，
  /// 只要存在 admission/hold/journal 就拒绝；未安装 guard 也拒绝。
  static void ensureNoMergeInProgress({String operation = 'operation'}) {
    final gate = instance;
    if (!gate._guardInstalled) {
      throw StateError('Pixiv 库写屏障未安装，拒绝操作：$operation');
    }
    gate._refreshJournalStatusSync();
    final lease = gate._lease;
    if (lease != null) {
      throw PixivLibraryMergeBlocked(
        'Pixiv 库正在合并/准备合并，暂不能执行 $operation；请先完成或停止合并',
        operation: operation,
        reason: lease.isHoldActive ? 'merge-lease' : 'merge-admission',
        mergeId: gate._status?.mergeId,
        journalPath: gate._status?.path,
      );
    }
    final status = gate._status;
    if (status?.exists == true) {
      throw gate._journalBlockedException(
        path: null,
        operation: operation,
        corrupt: !status!.isValid,
      );
    }
  }

  bool _isBlockedByGate(String path) {
    if (!_guardInstalled) return true;
    _refreshJournalStatusSync();
    final normalized = _normalizeMergeGuardPath(path);
    final lease = _lease;
    if (lease != null &&
        lease._holdActive &&
        _leaseCoversPath(lease, normalized)) {
      return true;
    }
    final status = _status;
    if (status == null || !status.exists) return false;
    if (!status.isValid) return _corruptGuardCoversPath(normalized);
    return _journalRootsCoverPath(status, normalized);
  }

  PixivLibraryMergeBlocked? _blockedExceptionFor(
    String path, {
    required String operation,
  }) {
    _refreshJournalStatusSync();
    final normalized = _normalizeMergeGuardPath(path);
    final lease = _lease;
    if (lease != null &&
        lease._holdActive &&
        _leaseCoversPath(lease, normalized)) {
      return PixivLibraryMergeBlocked(
        'Pixiv 库合并正在写入/移动中，暂不能执行 $operation：$path；请先完成或停止合并',
        path: path,
        operation: operation,
        reason: 'merge-hold',
        mergeId: _status?.mergeId,
        journalPath: _status?.path,
      );
    }
    final status = _status;
    if (status == null || !status.exists) return null;
    if (!status.isValid) {
      if (!_corruptGuardCoversPath(normalized)) return null;
      return _journalBlockedException(
        path: path,
        operation: operation,
        corrupt: true,
      );
    }
    if (!_journalRootsCoverPath(status, normalized)) return null;
    return _journalBlockedException(
      path: path,
      operation: operation,
      corrupt: false,
    );
  }

  PixivLibraryMergeBlocked _journalBlockedException({
    required String? path,
    required String operation,
    required bool corrupt,
  }) {
    final status = _status;
    final where = path == null ? '' : '：$path';
    final message = corrupt
        ? 'Pixiv 库合并日志损坏、版本不支持或不可读，已保守阻止所有已知或无法判定的 Pixiv 根写入'
            '$where；请保留日志与现场，不要删除 journal'
        : 'Pixiv 库合并尚未完成（journal 仍在），已阻止写入$where；请从合并入口显式恢复或处理后完成';
    return PixivLibraryMergeBlocked(
      message,
      path: path,
      operation: operation,
      reason: corrupt ? 'merge-journal-corrupt' : 'merge-journal-pending',
      mergeId: status?.mergeId,
      journalPath: status?.path,
    );
  }

  void _refreshJournalStatusSync() {
    final store = _store;
    if (store == null) {
      _status = null;
      return;
    }
    try {
      _status = store.readJournalStatusOnly();
    } catch (error) {
      _status = MergeJournalStatus(
        state: MergeJournalReadState.corrupt,
        path: store.journalPath,
        error: '读取 journal 状态失败：$error',
      );
    }
  }

  bool _leaseCoversPath(PixivLibraryMergeLease lease, String path) =>
      _pathEqualsOrWithin(lease.from, path) ||
      _pathEqualsOrWithin(lease.to, path);

  bool _journalRootsCoverPath(MergeJournalStatus status, String path) {
    final source = status.sourceRoot;
    final target = status.targetRoot;
    return (source != null && _pathEqualsOrWithin(source, path)) ||
        (target != null && _pathEqualsOrWithin(target, path));
  }

  bool _leaseCoversPathForControl(PixivLibraryMergeLease lease, String path) =>
      _pathTouchesGuardedRoot(lease.from, path) ||
      _pathTouchesGuardedRoot(lease.to, path);

  bool _journalRootsCoverPathForControl(
    MergeJournalStatus status,
    String path,
  ) {
    final source = status.sourceRoot;
    final target = status.targetRoot;
    return (source != null && _pathTouchesGuardedRoot(source, path)) ||
        (target != null && _pathTouchesGuardedRoot(target, path));
  }

  bool _pathTouchesGuardedRoot(String guardedRoot, String path) =>
      _pathEqualsOrWithin(guardedRoot, path) ||
      _pathEqualsOrWithin(path, guardedRoot);

  PixivLibraryMergeBlocked _controlBlockedException(
    String path, {
    required String operation,
  }) {
    _refreshJournalStatusSync();
    final status = _status;
    if (status != null && status.exists && !status.isValid) {
      return _journalBlockedException(
        path: path,
        operation: operation,
        corrupt: true,
      );
    }
    final lease = _lease;
    if (lease != null) {
      return PixivLibraryMergeBlocked(
        lease.isHoldActive
            ? 'Pixiv 库合并正在写入/移动中，暂不能执行 $operation：$path；请先完成或停止合并'
            : 'Pixiv 库正在合并准备中，暂不能执行 $operation：$path；请稍后重试',
        path: path,
        operation: operation,
        reason: lease.isHoldActive ? 'merge-hold' : 'merge-admission',
        mergeId: status?.mergeId,
        journalPath: status?.path,
      );
    }
    if (status != null && status.exists) {
      return _journalBlockedException(
        path: path,
        operation: operation,
        corrupt: false,
      );
    }
    return PixivLibraryMergeBlocked(
      'Pixiv 库合并状态不可判定，暂不能执行 $operation：$path',
      path: path,
      operation: operation,
      reason: 'merge-scope-unknown',
    );
  }

  /// 损坏 journal 无法告诉我们源/目标；保守覆盖应用数据目录、默认/旧
  /// Pixiv 根、当前设置的 Pixiv 根与 locations 中登记的全部根（含 redirect
  /// 端点）。不借机扫描其他磁盘路径，也不删除未知文件。
  bool _corruptGuardCoversPath(String path) {
    for (final root in _knownGuardRootsForCorruptJournal()) {
      if (_pathEqualsOrWithin(root, path)) return true;
    }
    return false;
  }

  Iterable<String> _knownGuardRootsForCorruptJournal() sync* {
    final dataPath = _dataPath;
    if (dataPath == null) return;
    // App.dataPath（或测试注入的 dataPath）本身：默认/旧根及合并状态都在其内。
    yield dataPath;
    yield p.join(dataPath, 'download_pixiv');
    yield p.join(dataPath, 'download');
    if (_usesAppDataPath) {
      try {
        final settings = appdata.settings;
        if (pixivDownloadDirSettingIndex < settings.length) {
          final configured = settings[pixivDownloadDirSettingIndex].trim();
          if (configured.isNotEmpty) yield configured;
        }
      } catch (_) {
        // settings 尚未加载时上面的 dataPath 覆盖默认根；后续检查会重读。
      }
    }
    try {
      final file = File(p.join(dataPath, 'pixiv_library_locations.json'));
      if (!file.existsSync()) return;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final roots = decoded['roots'];
      if (roots is List) {
        for (final value in roots) {
          if (value is String && value.trim().isNotEmpty) yield value;
        }
      }
      final redirects = decoded['redirects'];
      if (redirects is Map) {
        for (final entry in redirects.entries) {
          if (entry.key is String && (entry.key as String).isNotEmpty) {
            yield entry.key as String;
          }
          if (entry.value is String && (entry.value as String).isNotEmpty) {
            yield entry.value as String;
          }
        }
      }
    } catch (_) {
      // locations 损坏不应掩盖 journal 损坏；仍由 dataPath/default 根挡住。
    }
  }

  // -------------------------------------------------------------------------
  // 合并租约 / 队列 fence
  // -------------------------------------------------------------------------

  /// 注册在线队列 fence（G 在 `OnlineDownloadManager` 单例初始化时调用）。
  /// `null` 用于测试清理；未注册时 acquire 直接拒绝（fail-closed）。
  static void registerQueueFence(PixivLibraryMergeQueueFence? fence) {
    instance._queueFence = fence;
  }

  static PixivLibraryMergeQueueFence? get registeredQueueFence =>
      instance._queueFence;

  /// 注册 D 的恢复入口（`() => resumePixivLibraryMerge()`）。**不自动调用**；
  /// 只有 checkpoint 的显式 resume 才会调用。`null` 清除。
  static void registerResumeHandler(Future<void> Function()? handler) {
    _resumeHandler = handler;
  }

  static Future<void> Function()? get registeredResumeHandler => _resumeHandler;

  /// 获取合并租约：第一个 await 前设置 admission；调用注册的在线队列 fence
  /// （其内部负责 admission→tail 等待→同步升级 hold）。成功后租约才进入
  /// hold，root 写闸门才按本次 source/target 阻断。失败自动回滚 admission。
  ///
  /// 拒绝条件：guard 未安装/store 未配置、已有租约、别的迁移任务在跑、
  /// M2 `pixiv_root_move.json` 存在、未注册队列 fence、journal 与新建/恢复
  /// 状态不符。
  ///
  /// 本方法不写 journal/settings/roots、不 pause 队列、不改任务状态。
  static Future<PixivLibraryMergeLease> acquirePixivLibraryMergeLease({
    required String from,
    required String to,
    bool resuming = false,
  }) async {
    final gate = instance;
    if (!gate._guardInstalled) {
      throw StateError('Pixiv 库启动屏障未安装，拒绝开始合并');
    }
    if (gate._store == null || gate._dataPath == null) {
      throw StateError('Pixiv 库启动安装尚未读取合并日志，拒绝开始合并');
    }
    final source = _normalizeMergeGuardPath(from);
    final target = _normalizeMergeGuardPath(to);
    if (source.isEmpty || target.isEmpty) {
      throw ArgumentError('Pixiv 库合并的源/目标根不能为空');
    }
    if (p.equals(source, target)) {
      throw StateError('Pixiv 库合并的源根与目标根不能相同');
    }
    gate._refreshJournalStatusSync();
    final status = gate._status;
    if (gate._lease != null) {
      throw const PixivLibraryMergeBlocked(
        '已有 Pixiv 库合并租约，不能并发开始另一轮合并',
        reason: 'merge-lease-active',
      );
    }
    final taskController = MigrationTaskController.instance;
    if (taskController.isRunning &&
        taskController.current?.kind != kPixivLibraryMergeTaskKind) {
      throw StateError('有其它迁移任务正在运行，请稍后重试');
    }
    if (File(p.join(gate._dataPath!, 'pixiv_root_move.json')).existsSync()) {
      throw StateError('有未完成的 Pixiv 根搬迁，请先完成后再合并');
    }
    final fence = gate._queueFence;
    if (fence == null) {
      throw StateError('Pixiv 下载队列合并栅栏尚未注册，拒绝开始合并（fail-closed）');
    }
    if (resuming) {
      if (status == null || !status.isValid) {
        throw StateError('没有可恢复的 Pixiv 库合并日志（缺失、损坏或版本不支持时不能恢复）');
      }
      if (status.sourceRoot == null ||
          status.targetRoot == null ||
          !p.equals(_normalizeMergeGuardPath(status.sourceRoot!), source) ||
          !p.equals(_normalizeMergeGuardPath(status.targetRoot!), target)) {
        throw StateError('恢复参数与合并 journal 记录的源/目标根不一致，拒绝恢复');
      }
    } else if (status != null && status.exists) {
      throw PixivLibraryMergeBlocked(
        '已有 Pixiv 库合并日志，不能新建第二条合并；请使用恢复入口',
        reason:
            status.isValid ? 'merge-journal-exists' : 'merge-journal-corrupt',
        mergeId: status.mergeId,
        journalPath: status.path,
      );
    }

    final lease = PixivLibraryMergeLease._(
      source,
      target,
      resuming,
      'merge-lease-${++_nextLeaseSequence}',
    );
    final request = PixivLibraryMergeFenceRequest(
      from: source,
      to: target,
      resuming: resuming,
    );
    lease
      .._fence = fence
      .._request = request;
    // 同步设置 admission：在第一个 await 前，任何并发 acquire 都会被拒绝。
    gate._lease = lease;
    var acquired = false;
    try {
      await fence.acquirePixivLibraryMergeFence(request);
      acquired = true;
      if (!identical(gate._lease, lease)) {
        throw StateError('Pixiv 库合并租约在队列栅栏等待期间被释放/替换');
      }
      lease
        .._fenceAcquired = true
        .._holdActive = true;
      return lease;
    } catch (_) {
      if (acquired) {
        try {
          await fence.releasePixivLibraryMergeFence(request);
        } catch (_) {
          // 失败路径尽力清 queue fence 自有状态；gate admission 仍必须清掉。
        }
      }
      if (identical(gate._lease, lease)) gate._lease = null;
      lease
        .._released = true
        .._holdActive = false
        .._fenceAcquired = false;
      rethrow;
    }
  }

  static int _nextLeaseSequence = 0;

  static Future<void> _releaseLease(PixivLibraryMergeLease lease) async {
    final gate = instance;
    if (!identical(gate._lease, lease)) return;
    final fence = lease._fence;
    final request = lease._request;
    final acquired = lease._fenceAcquired;
    gate._lease = null;
    lease
      .._released = true
      .._holdActive = false
      .._fenceAcquired = false;
    if (acquired && fence != null && request != null) {
      await fence.releasePixivLibraryMergeFence(request);
    }
  }

  /// 防误用：只有当前 gate 租约持有者可以取 cutover 的 owner 权限。
  /// locations 的 `applyPixivMergeRootCutover` 会调用它。
  static void validateCutoverLease(
    PixivLibraryMergeLease lease, {
    required String sourceRoot,
    required String targetRoot,
  }) {
    final normalizedSource = _normalizeMergeGuardPath(sourceRoot);
    final normalizedTarget = _normalizeMergeGuardPath(targetRoot);
    if (!identical(lease, instance._lease) ||
        !lease.isHoldActive ||
        !p.equals(lease.from, normalizedSource) ||
        !p.equals(lease.to, normalizedTarget)) {
      throw const PixivLibraryMergeBlocked(
        '没有本次合并的有效源/目标 root 租约，拒绝切根',
        reason: 'merge-lease-required',
      );
    }
  }

  bool _validateOwnerCapability(Object? capability, String root) {
    if (capability is! PixivLibraryMergeOwnerCapability) return false;
    final lease = capability._lease;
    final active = _lease;
    if (active == null || !identical(active, lease) || !lease.isHoldActive) {
      return false;
    }
    final normalized = _normalizeMergeGuardPath(root);
    return p.equals(capability._root, normalized) &&
        (p.equals(normalized, lease.from) || p.equals(normalized, lease.to));
  }
}

String _normalizeMergeGuardPath(String path) => p.normalize(p.absolute(path));

String _resolveGuardIdentity(String path) {
  final normalized = _normalizeMergeGuardPath(path);
  try {
    return p.normalize(File(normalized).resolveSymbolicLinksSync());
  } catch (_) {
    return normalized;
  }
}

bool _pathEqualsOrWithin(String root, String path) {
  final normalizedRoot = _normalizeMergeGuardPath(root);
  final normalizedPath = _normalizeMergeGuardPath(path);
  if (p.equals(normalizedRoot, normalizedPath) ||
      p.isWithin(normalizedRoot, normalizedPath)) {
    return true;
  }
  final realRoot = _resolveGuardIdentity(normalizedRoot);
  final realPath = _resolveGuardIdentity(normalizedPath);
  return p.equals(realRoot, realPath) || p.isWithin(realRoot, realPath);
}
