// 收藏分组的唯一写者：组库、legacy 收藏库、待恢复索引与根/句柄生命周期在这里汇合。
//
// ## 为什么需要一个“服务”而不是让界面直接调 store
//
// 结构操作要同时改两个 SQLite 库（legacy 夹表 + 组库 bindings），而两个连接无法
// 组成一个事务。因此必须有一个地方：
// 1. 用 durable journal 先把“要做什么”落盘（prepare）；
// 2. 每个物理库各自用一个事务提交，**全部**成功后才把阶段推进到 `legacyApplied`；
// 3. 组库在一个事务里写 bindings/映射并推进到 `committed`；
// 4. 之后统一 emit、**等**封面属主同步完成、写收据、删大快照，最后才报成功；
// 5. 崩溃/重启时按 journal 幂等恢复，冲突显式抛出而不是“补默认”。
//
// ## 不变量（违反任一条都会产生静默数据错位）
//
// - **sidecar 位置**：`getCurrentManagedDataRoot()`（含 service override），绝不
//   `roots.first`、绝不写原应用根。
// - **prepare 前零 legacy 修改**；prepare 后不再接受取消，只做完成或恢复。
// - **单一串行队列**：所有结构/条目写入都排在 `LocalFavoritesManager` 的同一条
//   队列上；读仍直接读已提交快照。
// - **不猜身份**：legacy 夹没有稳定 ID，binding 以“规范化物理根 + 夹名”为身份；
//   两名同存、目标被占、源被外部改动都属于冲突。
// - **pending 不可见**：未恢复完的新夹不出现在快照里，相关操作抛 Busy。
//
// ## 与 F1 store 的分工
//
// `LocalFavoriteGroupsStore` 负责组库 schema、组/绑定/映射与 journal 原语；本服务
// 负责跨库协议、根/模式切换、恢复与对外 API。服务**不**重定义组库结构。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'app.dart';
import 'local_data_source.dart';
import 'local_favorite_group_context.dart';
import 'local_favorite_group_models.dart';
import 'local_favorite_group_worker.dart';
import 'local_favorite_groups_store.dart';
import 'local_favorite_groups_transfer.dart';
import 'local_favorites.dart';
import 'log.dart';
import 'user_data_transfer_sqlite.dart';

/// 收藏分组 UI 消费的**聚合**快照（组 + 逻辑夹 + 预计算计数）。
///
/// 与 store 的 `LocalFavoriteGroupsSnapshot` 刻意区分：那一个是组库自身的已提交
/// 状态（含全部根、导入映射），这里是“当前用户能看到的”合并视图。二者同名会让
/// 调用方在两者间静默选错，因此类型名分开。
class LocalFavoriteGroupSnapshot {
  const LocalFavoriteGroupSnapshot({
    required this.revision,
    required this.defaultGroupId,
    required this.originId,
    required this.groups,
    required this.folders,
    required this.folderCounts,
    required this.restricted,
  });

  final int revision;
  final String defaultGroupId;
  final String originId;
  final List<LocalFavoriteGroupView> groups;
  final List<LocalFavoriteFolderView> folders;

  /// 夹 → 条目数；预计算，避免界面逐格全表 count。
  final Map<String, int> folderCounts;

  /// 上下文受限（pending 未恢复 / sidecar 打不开 / 根切换中）：结构操作一律拒绝，
  /// 但读与其它页面不受影响。
  final bool restricted;

  LocalFavoriteGroupView? groupById(String groupId) {
    for (final group in groups) {
      if (group.groupId == groupId) return group;
    }
    return null;
  }

  /// 某组内的夹，按**组内顺序**（`binding.folderOrder`）排列。
  ///
  /// 组序与组内夹序是两套独立序号（06 §5.3.2）：数据层必须给出组内序，视觉层
  /// （`favorite_group_bridge`）可以再叠加自己的呈现规则，但不能反过来要求数据层
  /// 复用物理夹序。同序时按传入顺序稳定排列，避免未绑定夹/多根同名夹在刷新后抖动。
  List<LocalFavoriteFolderView> foldersOf(String groupId) {
    final indexed = <(int, LocalFavoriteFolderView)>[
      for (var index = 0; index < folders.length; index++)
        if (folders[index].groupId == groupId) (index, folders[index]),
    ];
    indexed.sort((a, b) {
      final byOrder = a.$2.folderOrder.compareTo(b.$2.folderOrder);
      if (byOrder != 0) return byOrder;
      return a.$1.compareTo(b.$1);
    });
    return [for (final entry in indexed) entry.$2];
  }

  int countOf(String folderName) => folderCounts[folderName] ?? 0;

  String groupIdOfFolder(String folderName) {
    for (final folder in folders) {
      if (folder.folderName == folderName) return folder.groupId;
    }
    return defaultGroupId;
  }

  static const empty = LocalFavoriteGroupSnapshot(
    revision: 0,
    defaultGroupId: localFavoriteDefaultGroupId,
    originId: '',
    groups: <LocalFavoriteGroupView>[],
    folders: <LocalFavoriteFolderView>[],
    folderCounts: <String, int>{},
    restricted: true,
  );
}

/// 一个组在 UI 快照里的形态。
class LocalFavoriteGroupView {
  const LocalFavoriteGroupView({
    required this.groupId,
    required this.displayName,
    required this.groupOrder,
    required this.isDefault,
    required this.folderCount,
  });

  final String groupId;
  final String displayName;
  final int groupOrder;
  final bool isDefault;
  final int folderCount;
}

/// 一个逻辑夹在 UI 快照里的形态（跨根同名已合并）。
class LocalFavoriteFolderView {
  const LocalFavoriteFolderView({
    required this.folderName,
    required this.groupId,
    required this.folderOrder,
    required this.isPrimaryRoot,
    required this.count,
  });

  final String folderName;
  final String groupId;
  final int folderOrder;

  /// 该夹是否出现在主根（主库优先合并时以它为准）。
  final bool isPrimaryRoot;
  final int count;
}

/// 复制收藏夹的结果。
class LocalFavoriteCopyResult {
  const LocalFavoriteCopyResult({
    required this.opId,
    required this.folderName,
    required this.reusedExisting,
    required this.insertedRows,
  });

  final String opId;
  final String folderName;
  final bool reusedExisting;
  final int insertedRows;
}

enum LocalFavoriteCommitWindow {
  preparePersisted,
  physicalCommitted,
  legacyApplied,
  metadataCommitted,
  ownerSynced,
  terminalCleaned,
}

/// 可取消操作的令牌：**只在 durable prepare 之前**生效。
///
/// prepare 之后 [cancel] 不再生效（[canCancel] 变 false），操作继续完成或恢复；
/// UI 此时应改成“可离开，操作继续”。先报已取消、重启后又出现副本，比不取消更糟。
class LocalFavoriteOperationToken {
  bool _cancelled = false;
  bool _prepared = false;

  /// prepare 之前为 true；之后取消不再生效。
  bool get canCancel => !_prepared && !_cancelled;

  bool get isCancelled => _cancelled;

  /// 请求取消。仅在 [canCancel] 时生效；返回是否真的取消了。
  bool cancel() {
    if (!canCancel) return false;
    _cancelled = true;
    return true;
  }

  void _markPrepared() => _prepared = true;
}

/// 导出的备份包（一致快照 + 匹配该物理根的组元数据）。
class LocalFavoriteExportBundle {
  const LocalFavoriteExportBundle({
    required this.opId,
    required this.sourceRoot,
    required this.databasePath,
    required this.hasContext,
    required this.originId,
    required this.defaultGroupId,
    required this.groups,
    required this.bindingCount,
    required this.groupsJson,
    required this.warnings,
  });

  final String opId;
  final String sourceRoot;

  /// 一致快照文件；调用方负责用完后删除。
  final String databasePath;
  final bool hasContext;
  final String? originId;
  final String? defaultGroupId;
  final List<String> groups;
  final int bindingCount;

  /// 有匹配 sidecar 时的便携元数据字节；无上下文时为 null（按旧格式导出）。
  final Uint8List? groupsJson;
  final List<String> warnings;
}

/// 导入结果。
class LocalFavoriteImportResult {
  const LocalFavoriteImportResult({
    required this.opId,
    required this.targetRoot,
    required this.groupMapping,
    required this.createdGroups,
    required this.reusedExisting,
    required this.adoptedDefaultName,
  });

  final String opId;
  final String targetRoot;
  final Map<String, String> groupMapping;
  final List<String> createdGroups;
  final bool reusedExisting;
  final bool adoptedDefaultName;
}

/// 根/模式切换的两阶段租约。
class LocalFavoriteRootSwitchLease {
  LocalFavoriteRootSwitchLease._(
    this._service,
    this.mode,
    this.overridePath,
    this.updateOverride,
  );

  final LocalFavoriteGroupService _service;
  final String? mode;
  final String? overridePath;
  final bool updateOverride;
  bool _settled = false;

  /// 提交：先让调用方持久化配置，再应用新根并重开 sidecar。
  Future<void> commit(Future<void> Function() persistConfiguration) async {
    if (_settled) {
      throw const LocalFavoriteGroupBusyException('该切换租约已结束');
    }
    _settled = true;
    await _service._finishRootSwitch(
      mode: mode,
      overridePath: overridePath,
      updateOverride: updateOverride,
      persistConfiguration: persistConfiguration,
    );
  }

  /// 放弃切换：只解冻，不改任何配置与句柄。
  void abort() {
    if (_settled) return;
    _settled = true;
    _service._frozen = false;
    final completer = _service._unfreezeCompleter;
    _service._unfreezeCompleter = null;
    if (completer != null && !completer.isCompleted) completer.complete();
  }
}

/// 收藏分组的唯一写者。
class LocalFavoriteGroupService {
  LocalFavoriteGroupService._() {
    // 同步 setter 的忙保护：租约冻结期间直接写 runtime 指针会被拒绝，调用方必须
    // 改走 `requestManagedDataRootSwitch`。未创建本服务时（冷启动 bootstrap）
    // 不安装守卫，`Appdata.readSettings` 仍可把盘上值同步到 runtime。
    setManagedDataSourceWriteGuard(_writeGuardReason);
  }

  static final LocalFavoriteGroupService instance =
      LocalFavoriteGroupService._();

  LocalFavoriteGroupsStore? _store;
  LocalFavoriteGroupContext? _context;
  LocalFavoriteGroupSnapshot _snapshot = LocalFavoriteGroupSnapshot.empty;
  final _snapshotController =
      StreamController<LocalFavoriteGroupSnapshot>.broadcast();

  String _contextDirectory = '';
  LocalFavoritePendingContextIndex? _pendingIndex;
  bool _openedFromPendingContext = false;

  Future<void>? _initializing;
  bool _disposed = false;
  bool _frozen = false;
  bool _suspendRootSwitchPublication = false;
  Completer<void>? _unfreezeCompleter;

  /// 临时目标 store（导出/导入）切换深度：期间不得发布聚合快照、不得让
  /// `onManagerRootsChanged` 把临时上下文当成 ambient 上下文收敛。
  int _temporaryTargetDepth = 0;

  /// 服务自己的冻结窗口深度。
  ///
  /// 窗口内部**必须**能重开 manager 句柄——否则“先 settle 再换根”会在自己的冻结上
  /// 自锁。指针写的授权另有一套：只有租约提交/回滚那一小段允许写 runtime 指针
  /// （见 `_authorizedWriteDepth` 的用法），冻结期间其它入口写指针一律被拒。
  int _lifecycleAuthDepth = 0;

  /// 指针写授权深度：仅 `_finishRootSwitch` 的“应用/回滚”两段进入。
  int _pointerWriteAuthDepth = 0;

  bool get shouldDeferManagerPublication =>
      _suspendRootSwitchPublication || _temporaryTargetDepth > 0;

  /// 根切换是否已冻结新操作。
  ///
  /// 冻结期间直接写 `managedDataSourceMode` / override 会被
  /// [ManagedDataSourceWriteBusyException] 拒绝；生命周期重开（manager init/dispose）
  /// 必须排队等租约结束，只有租约自己能用 [_withLifecycleAuthorization] 进入。
  bool get isRootSwitchFrozen => _frozen;

  /// 当前调用是否在服务已授权的冻结窗口内（租约提交、恢复重试、导入导出、重置）。
  bool get isLifecycleAuthorized => _lifecycleAuthDepth > 0;

  /// 在服务自己的冻结窗口内执行 [action]：期间授权**生命周期重开**。
  ///
  /// 必须包住**整段**窗口（含 finally 的解冻），否则窗口内的 `manager.init()`
  /// 会等自己刚设的冻结，形成自锁。
  Future<T> _withLifecycleAuthorization<T>(Future<T> Function() action) async {
    _lifecycleAuthDepth++;
    try {
      return await action();
    } finally {
      if (_lifecycleAuthDepth > 0) _lifecycleAuthDepth--;
    }
  }

  /// 在租约的“应用新指针 / 回滚旧指针”处执行一次授权写。
  T _withPointerWriteAuthorization<T>(T Function() action) {
    _pointerWriteAuthDepth++;
    try {
      return action();
    } finally {
      if (_pointerWriteAuthDepth > 0) _pointerWriteAuthDepth--;
    }
  }

  /// 异步版：给窗口内的回调（例如应用重置里的冷读）用。
  ///
  /// 只有“此刻不存在任何会被新指针误导的在飞操作”的窗口才允许：租约提交/回滚，
  /// 以及应用重置在 settle + 拒绝 pending 之后对同一份盘上配置的冷读。
  Future<T> _withPointerWriteAuthorizationAsync<T>(
      Future<T> Function() action) async {
    _pointerWriteAuthDepth++;
    try {
      return await action();
    } finally {
      if (_pointerWriteAuthDepth > 0) _pointerWriteAuthDepth--;
    }
  }

  String? _writeGuardReason(String field) {
    if (_pointerWriteAuthDepth > 0) return null;
    if (_frozen) {
      return '正在切换收藏数据源，不能直接写 $field；请使用 requestManagedDataRootSwitch';
    }
    return null;
  }

  /// pending 恢复失败或 sidecar 不可用时的受限原因；null 表示正常。
  String? _restrictionReason;

  /// [onManagerDisposed] 写入的“已关闭”标记。
  ///
  /// 它是**临时**受限原因：manager 下一次真正打开句柄后就不再成立，必须被清掉，
  /// 否则 `canRepairLegacySchema` 会永久为 false，把重启后的首次打开卡在
  /// “保留未修表句柄”的状态里（B 的另一半：判据与标记要一起对齐生命周期）。
  static const String _restrictedBecauseManagerClosed = '收藏数据源已关闭';

  /// 待恢复的 op（本进程内登记，索引里也有一份）。
  final Map<String, LocalFavoritePendingContext> _pendingOps = {};

  /// 已提交但尚未完成终态清理的op；不阻塞新的结构写。
  final Map<String, LocalFavoritePendingContext> _terminalCleanupOps = {};

  /// 已 prepare 但尚未提交的**新夹名**：恢复完成前不出现在快照里。
  final Set<String> _pendingFolderNames = <String>{};

  /// 测试专用：在阶段落盘之后、下一阶段提交之前插入钩子。
  static Future<void> Function(
      String opId, LocalFavoriteGroupJournalPhase phase)? _operationGate;

  static Future<void> Function(String opId, LocalFavoriteCommitWindow window,
      {String? rootKey})? _commitWindowHook;

  static void debugSetCommitWindowHook(
      Future<void> Function(String opId, LocalFavoriteCommitWindow window,
              {String? rootKey})?
          hook) {
    _commitWindowHook = hook;
  }

  /// 当前聚合快照（同步、只读已提交状态）。
  LocalFavoriteGroupSnapshot get snapshot => _snapshot;

  /// 结构提交事件；每次成功提交后推一次新快照。
  Stream<LocalFavoriteGroupSnapshot> get snapshots =>
      _snapshotController.stream;

  String get defaultGroupId => localFavoriteDefaultGroupId;

  List<LocalFavoriteGroupView> get groups => _snapshot.groups;

  List<LocalFavoriteFolderView> get allFolders => _snapshot.folders;

  List<LocalFavoriteFolderView> foldersOf(String groupId) =>
      _snapshot.foldersOf(groupId);

  List<LocalFavoriteFolderView> foldersInGroup(String groupId) =>
      _snapshot.foldersOf(groupId);

  Map<String, int> get folderCounts => _snapshot.folderCounts;

  String? groupIdOfFolder(String folderName) {
    for (final folder in _snapshot.folders) {
      if (folder.folderName == folderName) return folder.groupId;
    }
    return null;
  }

  /// 逻辑夹是否存在于当前上下文（跨主/次库）。
  bool hasFolder(String folderName) {
    for (final folder in _snapshot.folders) {
      if (folder.folderName == folderName) return true;
    }
    return false;
  }

  /// 上下文是否受限（pending 未恢复 / sidecar 不可用 / 正在切根）。
  bool get isRestricted => _snapshot.restricted;

  /// manager 仅在索引有效且无未恢复 journal 时才可执行 schema repair。
  bool get canRepairLegacySchema =>
      _store != null && _restrictionReason == null && _pendingOps.isEmpty;

  String? get restrictionReason => _restrictionReason;

  /// 待恢复操作 ID，供 restricted UI 展示可重试原因。
  String? get restrictionOperationId =>
      _pendingOps.isEmpty ? null : _pendingOps.keys.first;

  /// 组库当前是否已打开。
  bool get isReady => _store != null && !_disposed;

  /// 本次冻结的上下文（sidecar 路径 + 根清单）。
  LocalFavoriteGroupContext? get context => _context;

  /// 待恢复的操作（诊断与测试用）。
  List<String> get pendingOperationIds => List.unmodifiable(_pendingOps.keys);

  /// 物理已提交、但组库 metadata 尚未提交的新夹名。
  ///
  /// 这些夹在恢复完成前**不得出现在任何公开列表/搜索/计数**里；过滤点收敛在
  /// `LocalFavoritesManager._getFolderNameStrings`，其它读路径（`count`、
  /// `getAllComics`、收藏 badge 缓存）都经它或按同一集合判断。
  Set<String> get pendingFolderNames => Set.unmodifiable(_pendingFolderNames);

  /// 供内部/测试使用：不抛异常的 store 读取。
  LocalFavoriteGroupsStore? get storeOrNull => _store;

  // ---------------------------------------------------------------------------
  // 生命周期
  // ---------------------------------------------------------------------------

  Future<void> waitForContextLease() async {
    while (_frozen) {
      final pending = _unfreezeCompleter;
      if (pending == null) return;
      await pending.future;
    }
  }

  /// 打开上下文。幂等：已就绪时直接返回，不会重开 legacy 两库或换 generation。
  ///
  /// - [dataRoots]：测试或后台实例显式指定物理根（主库在前）；
  /// - [groupRootPath]：sidecar 所在根（默认 `getCurrentManagedDataRoot()`）；
  /// - [contextIndexDirectory]：pending 索引目录（默认 `App.dataPath`）。
  Future<void> init({
    List<String>? dataRoots,
    String? groupRootPath,
    String? contextIndexDirectory,
  }) {
    if (_disposed) {
      return Future.error(
          const LocalFavoriteGroupUnavailableException('收藏分组服务已关闭'));
    }
    if (isReady) return Future<void>.value();
    final active = _initializing;
    if (active != null) return active;
    late final Future<void> task;
    task = _open(
      dataRoots: dataRoots,
      groupRootPath: groupRootPath,
      contextIndexDirectory: contextIndexDirectory,
    ).whenComplete(() {
      if (identical(_initializing, task)) _initializing = null;
    });
    return _initializing = task;
  }

  /// 幂等就绪：已就绪直接返回；未就绪时按 ambient 受管根打开一次。
  Future<void> ensureReady() => init();

  /// 取**绑定到指定目录**的恢复索引对象；目录变了就重建。
  ///
  /// 只用 `??=` 会沿用上一个目录的 index（`debugReset`、换上下文目录、或测试隔离
  /// 目录轮换都会触发）：恢复会读到别的上下文的旧 op，把“本目录没有 pending”误判
  /// 成“有旧 op 要重放”，再用当前上下文去解释别的上下文的 journal。
  /// 生产 init 始终收敛到 `App.dataPath`，因此这条只在换目录时才可见；实现上仍要求
  /// **所有**取索引的地方都经这里，不能只改一两个入口。
  LocalFavoritePendingContextIndex _pendingIndexFor(String directory) {
    final normalized = Directory(directory).absolute.path;
    final existing = _pendingIndex;
    if (existing != null &&
        p.normalize(p.absolute(existing.directoryPath)) ==
            p.normalize(p.absolute(normalized))) {
      return existing;
    }
    return _pendingIndex = LocalFavoritePendingContextIndex(normalized);
  }

  /// manager 打开 legacy 句柄前调用；索引中的旧根优先于 ambient 根。
  Future<List<String>?> indexedRecoveryRootsForManagerInitialization() async {
    final directory =
        _contextDirectory.isNotEmpty ? _contextDirectory : App.dataPath;
    final index = _pendingIndexFor(directory);
    final entries = await index.read();
    if (entries.isEmpty) return null;
    final roots = entries.first.rootPaths;
    for (final root in roots) {
      if (!await Directory(root).exists()) {
        _restrictionReason = '待恢复操作所需旧数据根不可用：$root';
        _publishRestricted();
        return null;
      }
    }
    return roots;
  }

  /// 显式重试当前上下文的恢复；不把已受限状态伪装成 init 成功。
  Future<void> retryRecovery() async {
    if (_frozen) {
      throw const LocalFavoriteGroupBusyException('收藏数据源正在切换，请稍后重试');
    }
    _frozen = true;
    final unfreeze = Completer<void>();
    _unfreezeCompleter = unfreeze;
    return _withLifecycleAuthorization(() async {
      try {
        if (!isReady) await ensureReady();
        final manager = LocalFavoritesManager();
        if (!manager.hasOpenHandles || !manager.isStorageReady) {
          await manager.init();
        }
        final generation = manager.contextGeneration;
        final context = _context;
        final store = _store;
        if (context == null || store == null) {
          throw LocalFavoriteGroupUnavailableException(
            _restrictionReason ?? '收藏分组上下文尚未就绪',
            opId: _pendingOps.isEmpty ? null : _pendingOps.keys.first,
          );
        }
        await manager.settleQueue();
        await manager.runExclusive(() async {
          if (!_frozen ||
              !manager.hasOpenHandles ||
              manager.contextGeneration != generation ||
              !identical(_context, context) ||
              !identical(_store, store) ||
              p.normalize(p.absolute(store.databasePath)) !=
                  p.normalize(p.absolute(context.sidecarPath))) {
            throw const LocalFavoriteGroupBusyException('收藏数据源已变化，恢复重试已取消');
          }
          final index = _pendingIndexFor(_contextDirectory);
          final indexed = await index.read();
          for (final entry in indexed) {
            if (p.normalize(p.absolute(entry.sidecarPath)) ==
                    p.normalize(p.absolute(context.sidecarPath)) &&
                !_sameRootsAs(entry.rootPaths, context.rootPaths)) {
              throw LocalFavoriteGroupUnavailableException(
                '恢复索引中的旧物理根与当前句柄不匹配',
                opId: entry.opId,
              );
            }
          }
          await _loadPending();
          _capturePendingEvidence(manager);
          // 已提交但终态未清理的操作**不在** `_pendingOps` 里（`_loadPending` 把它们
          // 收进 `_terminalCleanupOps`），只看 `_pendingOps` 会让这类残留永远不被
          // drain。恢复准入必须两者都空。
          if (_pendingOps.isNotEmpty || _terminalCleanupOps.isNotEmpty) {
            await _recoverPendingOperations(store, phase: 'manual-retry');
          }
          if (_pendingOps.isNotEmpty) {
            final opId = _pendingOps.keys.first;
            throw LocalFavoriteGroupBusyException(
              _restrictionReason ?? '恢复仍未完成，请检查操作 $opId',
              opId: opId,
            );
          }
          _restrictionReason = null;
          await _reconcileWithManager(openRoots: manager.rootPaths);
          _publishSnapshot();
        });
      } catch (error) {
        final opId = _pendingOps.isEmpty ? null : _pendingOps.keys.first;
        _restrictionReason = error is LocalFavoriteGroupException
            ? error.message
            : '收藏恢复重试失败：${error.runtimeType}';
        LogManager.addLog(
            LogLevel.warning,
            'FavoriteGroup',
            '显式恢复重试未完成${opId == null ? '' : '（op=$opId）'}：'
                '${error.runtimeType}');
        _publishRestricted();
        rethrow;
      } finally {
        _frozen = false;
        if (identical(_unfreezeCompleter, unfreeze)) _unfreezeCompleter = null;
        if (!unfreeze.isCompleted) unfreeze.complete();
      }
    });
  }

  Future<void> _open({
    List<String>? dataRoots,
    String? groupRootPath,
    String? contextIndexDirectory,
  }) async {
    _restrictionReason = null;
    final indexDirectory = (contextIndexDirectory?.trim().isNotEmpty ?? false)
        ? Directory(contextIndexDirectory!).absolute.path
        : App.dataPath;
    _contextDirectory = indexDirectory;
    // 索引对象必须跟着**本次目录**：`debugReset`、换根或换隔离目录后沿用旧对象，
    // 会把上一个上下文的旧 op 当成本次现场（06 §5.3.9 的唯一恢复入口）。
    final index = _pendingIndexFor(indexDirectory);

    // ① 索引是唯一恢复入口；格式损坏或未知版本时不得改用 ambient 空上下文。
    final List<LocalFavoritePendingContext> pendingEntries;
    try {
      pendingEntries = await index.read();
    } catch (error) {
      _store = null;
      _restrictionReason = '待恢复上下文索引不可用，收藏恢复已受限';
      _publishRestricted();
      throw LocalFavoriteGroupStorageException(
        'pending_context_index_invalid',
        '$_restrictionReason：${error.runtimeType}',
        retryable: true,
      );
    }
    final indexedContext = pendingEntries.isEmpty ? null : pendingEntries.first;
    final roots =
        indexedContext?.rootPaths ?? dataRoots ?? await getManagedDataRoots();
    if (roots.isEmpty) {
      _restrictionReason = '没有可用的收藏数据源根目录';
      _publishRestricted();
      throw LocalFavoriteGroupUnavailableException(_restrictionReason!);
    }
    final resolvedGroupRoot = (groupRootPath?.trim().isNotEmpty ?? false)
        ? Directory(groupRootPath!).absolute.path
        : await getCurrentManagedDataRoot();
    final mainSidecar =
        p.join(resolvedGroupRoot, localFavoriteGroupsDatabaseFileName);
    final candidateSidecars = indexedContext == null
        ? <String>[mainSidecar]
        : <String>[indexedContext.sidecarPath];

    LocalFavoriteGroupsStore? store;
    Object? lastError;
    for (final path in candidateSidecars) {
      try {
        store = await LocalFavoriteGroupsStore.open(databasePath: path);
        break;
      } catch (error) {
        lastError = error;
      }
    }
    if (store == null) {
      _store = null;
      _restrictionReason = '收藏分组暂不可用，请重试';
      _publishRestricted();
      throw LocalFavoriteGroupStorageException(
        'store_open_failed',
        '$_restrictionReason：$lastError',
        retryable: true,
      );
    }

    _store = store;
    _openedFromPendingContext = indexedContext != null;
    _context = LocalFavoriteGroupContext(
      sidecarPath: store.databasePath,
      rootPaths: [
        for (final root in roots) Directory(root).absolute.path,
      ],
      generation: (_context?.generation ?? 0) + 1,
      originId: store.originId,
    );

    // ② 只登记 pending（此时 legacy 句柄可能还不存在，真正的重放在
    //    `prepareForManagerInitialization` / `completeManagerInitialization`）。
    await _loadPending();
    _publishSnapshot();
  }

  /// 由 `LocalFavoritesManager.init` 在**打开句柄、schema 修补之前**调用。
  ///
  /// 顺序是硬约束（06 §5.3.4）：先打开**不改表**的句柄 → **恢复 pending journal** →
  /// 才轮到 `_checkAndCreate` 这类会迁移表的 schema 修补与默认归属收敛。否则恢复
  /// 看到的是被修补改写过的现场，`prepared` 的证据已经不可信。
  Future<void> prepareForManagerInitialization(
      LocalFavoritesManager manager) async {
    if (_disposed) return;
    if (!isReady) {
      await init(
        dataRoots: manager.rootPaths,
        contextIndexDirectory:
            _contextDirectory.isEmpty ? null : _contextDirectory,
      );
    }
    // 句柄已经重新打开：上一次 manager.dispose() 留下的“已关闭”不再成立。
    // 只清这一个标记，其它受限原因（恢复冲突、sidecar 打开失败）继续保留。
    if (_restrictionReason == _restrictedBecauseManagerClosed) {
      _restrictionReason = null;
    }
    final indexed = await _pendingIndexFor(_contextDirectory).read();
    if (indexed.isNotEmpty) {
      await _reopenForPendingContext(indexed.first);
    } else {
      final context = _context;
      if (context != null &&
          !_sameRootsAs(context.rootPaths, manager.rootPaths)) {
        await _reopenForRoots(manager.rootPaths);
      }
    }
    final store = _store;
    if (store == null) return;
    await _loadPending();
    _capturePendingEvidence(manager);
    // committed-only 的终态清理必须和未完成操作走同一个准入条件，否则启动时
    // 这一段会被跳过（见 `_loadPending` 对 committed journal 的分流）。
    if (_pendingOps.isNotEmpty || _terminalCleanupOps.isNotEmpty) {
      await _recoverPendingOperations(store, phase: 'pre-schema');
    }
    _publishSnapshot();
  }

  /// 由 `LocalFavoritesManager.init` 在 schema 修补完成、读取数据之后调用。
  Future<void> completeManagerInitialization(
      LocalFavoritesManager manager) async {
    if (_disposed || !isReady) return;
    final store = _store;
    // schema 修补之后同样要把 committed-only 的终态清理算进准入条件；否则
    // prepare 阶段没 drain 干净的残留会一直留到下次启动。
    if (store != null &&
        (_pendingOps.isNotEmpty || _terminalCleanupOps.isNotEmpty)) {
      await _recoverPendingOperations(store, phase: 'post-schema');
    }
    final index = _pendingIndexFor(_contextDirectory);
    if (_openedFromPendingContext &&
        _pendingOps.isEmpty &&
        p.normalize(p.absolute(_contextDirectory)) ==
            p.normalize(p.absolute(App.dataPath)) &&
        (await index.read()).isEmpty) {
      await _reopenForRoots(manager.rootPaths);
    }
    await _reconcileWithManager(openRoots: manager.rootPaths);
    _publishSnapshot();
  }

  /// prepare 时的现场证据：用于恢复时判定“这个物理库到底提交了没有”。
  ///
  /// 必须在 schema 修补**之前**抓，否则 `_checkAndCreate` 会重写表结构，恢复会
  /// 把“修补过的表”误判成“操作已提交”。
  final Map<String, Map<String, Object?>> _pendingEvidence = {};

  void _capturePendingEvidence(LocalFavoritesManager manager) {
    _pendingEvidence.clear();
    for (final entry in _pendingOps.values) {
      final input = _journalInputOf(entry.opId);
      final evidence = <String, Object?>{};
      final kind = entry.kind;
      if (kind == localFavoriteGroupJournalKindRenameFolder && input != null) {
        final from = input['from']?.toString() ?? '';
        final to = input['to']?.toString() ?? '';
        for (final rootKey in _stringListOf(input['roots'])) {
          final index = _rootIndexForKey(manager, rootKey);
          if (index == null) continue;
          evidence['$rootKey|from'] = manager.legacyHasFolderAt(index, from);
          evidence['$rootKey|to'] = manager.legacyHasFolderAt(index, to);
        }
      } else if ((kind == localFavoriteGroupJournalKindCopyFolder ||
              kind == localFavoriteGroupJournalKindCreateGroup) &&
          input != null) {
        final folder = kind == localFavoriteGroupJournalKindCopyFolder
            ? input['target_folder']?.toString() ?? ''
            : input['folder']?.toString() ?? '';
        final rootKey = input['root_key']?.toString() ?? '';
        final index = _rootIndexForKey(manager, rootKey);
        if (index != null && folder.isNotEmpty) {
          final exists = manager.legacyHasFolderAt(index, folder);
          evidence['$rootKey|exists'] = exists;
          evidence['$rootKey|rows'] =
              exists ? manager.legacyRowsAt(index, folder).length : 0;
        }
      } else if (kind == localFavoriteGroupJournalKindDeleteFolder &&
          input != null) {
        final folder = input['folder']?.toString() ?? '';
        for (final rootKey in _stringListOf(input['roots'])) {
          final index = _rootIndexForKey(manager, rootKey);
          if (index == null || folder.isEmpty) continue;
          final exists = manager.legacyHasFolderAt(index, folder);
          evidence['$rootKey|exists'] = exists;
          evidence['$rootKey|rows'] =
              exists ? manager.legacyRowsAt(index, folder).length : 0;
        }
      }
      _pendingEvidence[entry.opId] = evidence;
    }
  }

  /// 已登记的 pending 的 journal 输入（同步读已加载证据的来源）。
  Map<String, Object?>? _journalInputOf(String opId) => _journalInputs[opId];

  final Map<String, Map<String, Object?>> _journalInputs = {};

  /// manager 重开成功且根清单变化时被调用（由 manager 在 init 末尾触发）。
  void onManagerRootsChanged(LocalFavoritesManager manager) {
    // 临时目标 store 期间 `_context` 是导出/导入目标的根，不能把 manager 的 ambient
    // 根收敛进去，也不能发快照。
    if (!isReady ||
        _suspendRootSwitchPublication ||
        _temporaryTargetDepth > 0) {
      return;
    }
    final context = _context;
    if (context == null) return;
    if (_sameRootsAs(context.rootPaths, manager.rootPaths)) return;
    unawaited(_reconcileWithManager(openRoots: manager.rootPaths).then((_) {
      if (isReady) _publishSnapshot();
    }, onError: (Object error) {
      _restrictionReason = '收藏分组需要重新同步，请重试';
      _publishRestricted();
    }));
  }

  /// manager 关闭时被调用；服务保持“未就绪”，下次 ensureReady 会重新打开。
  Future<void> onManagerDisposed(LocalFavoritesManager manager) async {
    _snapshot = LocalFavoriteGroupSnapshot.empty;
    _restrictionReason = _restrictedBecauseManagerClosed;
    _snapshotController.add(_snapshot);
  }

  /// 关闭服务。先等已 prepare 的操作 settle；不可恢复的保留 journal 供下次启动。
  Future<void> dispose() async {
    if (_disposed) return;
    await _settlePendingForClose();
    _disposed = true;
    _frozen = false;
    final store = _store;
    _store = null;
    _context = null;
    _pendingOps.clear();
    _pendingFolderNames.clear();
    _snapshot = LocalFavoriteGroupSnapshot.empty;
    _restrictionReason = '收藏分组服务已关闭';
    _snapshotController.add(_snapshot);
    if (store != null) {
      await store.close();
    }
  }

  /// 测试专用重置：关闭并清空，供同一进程内多次隔离用例使用。
  @visibleForTesting
  Future<void> debugReset() async {
    _disposed = false;
    final store = _store;
    _store = null;
    _context = null;
    _pendingOps.clear();
    _pendingFolderNames.clear();
    _snapshot = LocalFavoriteGroupSnapshot.empty;
    _restrictionReason = null;
    _frozen = false;
    _unfreezeCompleter = null;
    _initializing = null;
    _temporaryTargetDepth = 0;
    _lifecycleAuthDepth = 0;
    _pointerWriteAuthDepth = 0;
    _suspendRootSwitchPublication = false;
    // 索引对象与目录必须一起清：留着上一个用例的 index，下一次 init 到新目录时
    // 会先读旧目录的 pending，把别的用例的 op 当成本次现场（也是 A 的根因）。
    _pendingIndex = null;
    _contextDirectory = '';
    _terminalCleanupOps.clear();
    _journalInputs.clear();
    _pendingEvidence.clear();
    _openedFromPendingContext = false;
    if (store != null) {
      try {
        await store.close();
      } catch (_) {}
    }
  }

  /// 测试专用：在 journal 阶段落盘后、下一阶段提交前插入钩子。
  ///
  /// 用于真实 REST/AI 用例断言“commit 前不得返回成功”，以及故障注入。默认 null。
  @visibleForTesting
  static void debugSetOperationGate(
    Future<void> Function(String opId, LocalFavoriteGroupJournalPhase phase)?
        gate,
  ) {
    _operationGate = gate;
  }

  // ---------------------------------------------------------------------------
  // 组结构操作（组库单事务，无 legacy 参与）
  // ---------------------------------------------------------------------------

  Future<String> createGroup(String displayName) {
    return _runStructural((manager) async {
      final store = _requireStore();
      final group = await store.createGroup(displayName);
      await _emitAndSync(manager);
      return group.groupId;
    });
  }

  Future<void> renameGroup(String groupId, String displayName) {
    return _runStructural((manager) async {
      final store = _requireStore();
      await store.renameGroup(groupId, displayName);
      await _emitAndSync(manager);
    });
  }

  /// 删除组：全部 binding（含休眠根）按相对顺序迁默认组，导入映射改指默认组。
  ///
  /// 不删 legacy 夹、不删漫画；默认组拒绝删除。
  Future<void> deleteGroup(String groupId) {
    return _runStructural((manager) async {
      final store = _requireStore();
      await store.deleteGroup(groupId);
      await _emitAndSync(manager);
    });
  }

  Future<void> reorderGroups(List<String> orderedGroupIds) {
    return _runStructural((manager) async {
      final store = _requireStore();
      await store.reorderGroups(orderedGroupIds);
      await _emitAndSync(manager);
    });
  }

  /// 组内夹排序（只改归属顺序，不搬物理库、不重建表、不动漫画）。
  Future<void> reorderFolders(String groupId, List<String> folderNames) {
    return _runStructural((manager) async {
      final store = _requireStore();
      final group = _requireGroup(store, groupId);
      final names = [for (final name in folderNames) name.trim()];
      final current =
          _snapshot.foldersOf(group.groupId).map((e) => e.folderName).toSet();
      if (names.length != current.length ||
          names.toSet().length != names.length ||
          !names.toSet().containsAll(current)) {
        throw const LocalFavoriteGroupOrderException('夹排序必须完整且不重复地覆盖该组的夹');
      }
      final bindings = store.listBindings();
      final roots = <String>{
        for (final binding in bindings)
          if (binding.groupId == group.groupId) binding.storageRootKey,
      };
      final perRoot = <String, List<String>>{};
      for (final rootKey in roots) {
        final present = <String>[];
        for (final name in names) {
          final exists = bindings.any((binding) =>
              binding.storageRootKey == rootKey && binding.folderName == name);
          if (exists) present.add(name);
        }
        perRoot[rootKey] = present;
      }
      await store.runInTransaction((tx) {
        for (final entry in perRoot.entries) {
          if (entry.value.isEmpty) continue;
          tx.reorderFolders(
            storageRootKey: entry.key,
            groupId: group.groupId,
            orderedFolderNames: entry.value,
          );
        }
        return null;
      });
      await _emitAndSync(manager);
    });
  }

  /// 跨组移动收藏夹：只改归属，不搬物理库、不复制漫画。
  Future<void> moveFolders({
    required Iterable<String> folders,
    required String targetGroupId,
  }) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      final store = _requireStore();
      final target = _requireGroup(store, targetGroupId);
      final names = <String>[];
      for (final raw in folders) {
        final name = raw.trim();
        if (name.isEmpty) continue;
        if (!manager.visibleFolderNames.contains(name)) {
          throw LocalFavoriteGroupNotFoundException('收藏夹不存在：$name');
        }
        if (!names.contains(name)) names.add(name);
      }
      if (names.isEmpty) return;
      final rootsByFolder = <String, List<LocalFavoriteLegacyRoot>>{
        for (final name in names) name: _rootsContaining(manager, name),
      };
      await store.runInTransaction((tx) {
        for (final name in names) {
          for (final root in rootsByFolder[name]!) {
            tx.bindFolder(
              storageRootKey: root.storageRootKey,
              folderName: name,
              groupId: target.groupId,
              evidence: 'moved',
            );
          }
        }
        return null;
      });
      await _emitAndSync(manager);
    });
  }

  // ---------------------------------------------------------------------------
  // 夹结构操作（跨库 durable journal）
  // ---------------------------------------------------------------------------

  /// 新建收藏夹。
  ///
  /// 物理写入位置沿用既有 [FavoriteFolderCreateTarget] 语义（默认当前库；
  /// `originalOnly` 时即原库）。归属由 [groupId] 决定；不传则进入默认组。
  Future<String> createFolder(
    String name, {
    FavoriteFolderCreateTarget target = FavoriteFolderCreateTarget.current,
    String? groupId,
    String? opId,
  }) {
    final id = opId ?? _newOpId('create');
    return _runStructural((manager) async {
      _requireReadyForWrite(resumeOpId: id);
      final folderName = _validateFolderName(name);
      final store = _requireStore();
      final targetGroup = _resolveGroupOrDefault(store, groupId);
      final existingJournal = await store.findJournal(id);
      if (existingJournal != null) {
        if (existingJournal.kind != localFavoriteGroupJournalKindCreateGroup) {
          throw LocalFavoriteGroupJournalException(
            'op_id 已被另一种收藏操作使用：$id',
            opId: id,
          );
        }
        if (existingJournal.phase == LocalFavoriteGroupJournalPhase.committed) {
          final receipt = existingJournal.receipt ?? const <String, Object?>{};
          if (receipt['folder'] != folderName ||
              receipt['group_id'] != targetGroup) {
            throw LocalFavoriteGroupJournalException(
              '新建夹 op_id 与已提交收据不匹配：$id',
              opId: id,
            );
          }
          await _afterCommitted(manager, id, folderName: folderName);
          return folderName;
        }
        final input = existingJournal.input;
        final rootKey = input['root_key']?.toString() ?? '';
        if (input['op'] != 'create_folder' ||
            input['folder'] != folderName ||
            input['group_id'] != targetGroup ||
            _rootIndexForKey(manager, rootKey) == null) {
          throw LocalFavoriteGroupJournalException(
            '同一 op_id 的新建夹请求与已保存输入不一致：$id',
            opId: id,
          );
        }
        await _recoverFolderStructure(store, existingJournal, manager);
        return folderName;
      }
      if (_pendingOps.containsKey(id)) {
        throw LocalFavoriteGroupJournalException(
          '新建夹 pending 索引存在但 journal 缺失：$id',
          opId: id,
          retryable: true,
        );
      }
      _requireReadyForWrite();
      if (manager.visibleFolderNames.contains(folderName)) {
        throw const LocalFavoriteGroupNameConflictException('收藏夹已存在');
      }
      final rootIndex = _creationRootIndex(manager, target);
      if (manager.legacyTableNameTakenAt(rootIndex, folderName)) {
        throw const LocalFavoriteGroupNameConflictException('收藏夹已存在');
      }
      final rootKey = manager.legacyRoots[rootIndex].storageRootKey;
      await _prepare(
        store,
        id,
        localFavoriteGroupJournalKindCreateGroup,
        {
          'op': 'create_folder',
          'folder': folderName,
          'group_id': targetGroup,
          'root_key': rootKey,
        },
        hideFolderName: folderName,
      );
      await _runGate(id, LocalFavoriteGroupJournalPhase.prepared);

      manager.legacyCreateFolderAt(rootIndex, folderName);
      await _hitCommitWindow(
        id,
        LocalFavoriteCommitWindow.physicalCommitted,
        rootKey: rootKey,
      );
      await store.advanceJournal(
        id,
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {'root_key': rootKey},
      );
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.legacyApplied,
          rootKey: rootKey);
      await _runGate(id, LocalFavoriteGroupJournalPhase.legacyApplied);

      await store.runInTransaction((tx) {
        tx.bindFolder(
          storageRootKey: rootKey,
          folderName: folderName,
          groupId: targetGroup,
          evidence: 'created',
        );
        tx.advanceJournal(
          id,
          LocalFavoriteGroupJournalPhase.metadataCommitted,
          receipt: {'folder': folderName, 'group_id': targetGroup},
        );
        tx.advanceJournal(id, LocalFavoriteGroupJournalPhase.committed,
            receipt: {'folder': folderName, 'group_id': targetGroup});
        return null;
      });
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.metadataCommitted);
      await _afterCommitted(manager, id, folderName: folderName);
      return folderName;
    }, resumeOpId: id, resumeKind: localFavoriteGroupJournalKindCreateGroup);
  }

  Future<void> renameFolder(String oldName, String newName) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      final folderName = _validateFolderName(newName);
      final existing = manager.visibleFolderNames;
      if (!existing.contains(oldName)) {
        throw const LocalFavoriteGroupNotFoundException('收藏夹不存在');
      }
      if (oldName == folderName) return;
      if (existing.contains(folderName)) {
        throw const LocalFavoriteGroupNameConflictException('目标收藏夹名已存在');
      }
      final store = _requireStore();
      final roots = _rootsContaining(manager, oldName);
      if (roots.isEmpty) {
        throw const LocalFavoriteGroupNotFoundException('收藏夹不存在');
      }
      if (roots.any((root) =>
          manager.legacyTableNameTakenAt(root.index, folderName))) {
        throw const LocalFavoriteGroupNameConflictException('目标收藏夹名已存在');
      }
      final id = _newOpId('rename');
      final rootKeys = [for (final root in roots) root.storageRootKey];
      await _prepare(
          store,
          id,
          localFavoriteGroupJournalKindRenameFolder,
          {
            'op': 'rename_folder',
            'from': oldName,
            'to': folderName,
            'roots': rootKeys,
          },
          hideFolderName: folderName);
      await _runGate(id, LocalFavoriteGroupJournalPhase.prepared);

      // 每个物理库一个事务；全部成功后才推进 legacyApplied。
      for (final root in roots) {
        if (!manager.legacyHasFolderAt(root.index, oldName)) continue;
        if (manager.legacyHasFolderAt(root.index, folderName)) {
          throw LocalFavoriteGroupNameConflictException(
              '目标收藏夹名在 ${p.basename(root.path)} 已存在');
        }
        manager.legacyRenameFolderAt(root.index, oldName, folderName);
        await _hitCommitWindow(
          id,
          LocalFavoriteCommitWindow.physicalCommitted,
          rootKey: root.storageRootKey,
        );
      }
      await store.advanceJournal(
        id,
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {'roots': rootKeys},
      );
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.legacyApplied);
      await _runGate(id, LocalFavoriteGroupJournalPhase.legacyApplied);

      final bindings = store.listBindings();
      await store.runInTransaction((tx) {
        for (final rootKey in rootKeys) {
          final binding = bindings
              .where((item) =>
                  item.storageRootKey == rootKey && item.folderName == oldName)
              .toList();
          if (binding.isEmpty) continue;
          final previous = binding.first;
          tx.unbindFolder(storageRootKey: rootKey, folderName: oldName);
          tx.bindFolder(
            storageRootKey: rootKey,
            folderName: folderName,
            groupId: previous.groupId,
            folderOrder: previous.folderOrder,
            incarnation: previous.incarnation,
            evidence: 'renamed',
          );
        }
        tx.advanceJournal(
          id,
          LocalFavoriteGroupJournalPhase.metadataCommitted,
          receipt: {'from': oldName, 'to': folderName},
        );
        tx.advanceJournal(id, LocalFavoriteGroupJournalPhase.committed);
        return null;
      });
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.metadataCommitted);
      await _afterCommitted(manager, id, folderName: folderName);
    });
  }

  /// 删除收藏夹：先语义删除 legacy 表（各根一个事务），再清组归属。
  Future<void> deleteFolder(String folder) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      if (!manager.visibleFolderNames.contains(folder)) {
        throw const LocalFavoriteGroupNotFoundException('收藏夹不存在');
      }
      final store = _requireStore();
      final roots = _rootsContaining(manager, folder);
      final rootKeys = [for (final root in roots) root.storageRootKey];
      final id = _newOpId('delete');
      await _prepare(
          store,
          id,
          localFavoriteGroupJournalKindDeleteFolder,
          {
            'op': 'delete_folder',
            'folder': folder,
            'roots': rootKeys,
          },
          hideFolderName: folder);
      await _runGate(id, LocalFavoriteGroupJournalPhase.prepared);

      for (final root in roots) {
        if (!manager.legacyHasFolderAt(root.index, folder)) continue;
        manager.legacyDropFolderAt(root.index, folder);
        await _hitCommitWindow(
          id,
          LocalFavoriteCommitWindow.physicalCommitted,
          rootKey: root.storageRootKey,
        );
      }
      await store.advanceJournal(
        id,
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {'roots': rootKeys},
      );
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.legacyApplied);
      await _runGate(id, LocalFavoriteGroupJournalPhase.legacyApplied);

      await store.runInTransaction((tx) {
        for (final rootKey in rootKeys) {
          tx.unbindFolder(storageRootKey: rootKey, folderName: folder);
        }
        tx.advanceJournal(
          id,
          LocalFavoriteGroupJournalPhase.metadataCommitted,
          receipt: {'folder': folder},
        );
        tx.advanceJournal(id, LocalFavoriteGroupJournalPhase.committed);
        return null;
      });
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.metadataCommitted);
      await _afterCommitted(manager, id, folderName: folder);
    });
  }

  /// 复制收藏夹到目标组。
  ///
  /// 输入是源**逻辑夹**的合并快照（主库优先），副本保作品身份、元数据、time 与源内
  /// 顺序，生成连续 display_order 并追加到目标组末尾。不复制 `folder_sync`、不复制
  /// 实体文件、不新造阅读历史。
  ///
  /// [opId] 固定后重试复用同一 op：已 `committed` 的直接返回既有结果，已 prepare 的
  /// 按 journal 续跑，**绝不**产生第二个副本。
  Future<LocalFavoriteCopyResult> copyFolder(
    String sourceFolder, {
    required String targetGroupId,
    String? opId,
    LocalFavoriteOperationToken? token,
    void Function(int completed, int total)? onProgress,
  }) {
    final id = opId ?? _newOpId('copy');
    return _runStructural((manager) async {
      _requireReadyForWrite(resumeOpId: id);
      final store = _requireStore();
      final existingJournal = await store.findJournal(id);
      if (existingJournal != null) {
        if (existingJournal.kind != localFavoriteGroupJournalKindCopyFolder) {
          throw LocalFavoriteGroupJournalException(
            'op_id 已被另一种收藏操作使用：$id',
            opId: id,
          );
        }
        if (existingJournal.phase == LocalFavoriteGroupJournalPhase.committed) {
          return _committedCopyResult(
            existingJournal,
            sourceFolder: sourceFolder,
            targetGroupId: targetGroupId,
          );
        }
        final input = existingJournal.input;
        if (input['op'] != 'copy_folder' ||
            input['source_folder'] != sourceFolder ||
            input['target_group_id'] != targetGroupId) {
          throw LocalFavoriteGroupJournalException(
            '同一 op_id 的复制请求与已保存输入不一致：$id',
            opId: id,
          );
        }
        final spillPath = input['spill_path']?.toString() ?? '';
        if (p.normalize(p.absolute(spillPath)) !=
            p.normalize(p.absolute(_spillPath(id)))) {
          throw LocalFavoriteGroupJournalException(
            '复制恢复spill路径与op不一致：$id',
            opId: id,
          );
        }
        token?._markPrepared();
        await _recoverCopy(store, existingJournal, manager);
        final committed = await store.findJournal(id);
        if (committed == null) {
          throw LocalFavoriteGroupJournalException(
            '复制恢复后缺少journal：$id',
            opId: id,
            retryable: true,
          );
        }
        return _committedCopyResult(
          committed,
          sourceFolder: sourceFolder,
          targetGroupId: targetGroupId,
        );
      }
      if (_pendingOps.containsKey(id)) {
        throw LocalFavoriteGroupJournalException(
          '复制 pending 索引存在但 journal 缺失：$id',
          opId: id,
          retryable: true,
        );
      }

      _requireReadyForWrite();
      final target = _requireGroup(store, targetGroupId);
      if (!manager.visibleFolderNames.contains(sourceFolder)) {
        throw const LocalFavoriteGroupNotFoundException('源收藏夹不存在');
      }
      if (token != null && token.isCancelled) {
        throw const LocalFavoriteGroupCancelledException('已取消复制');
      }

      final newName =
          _uniqueCopyName(manager.visibleFolderNames.toSet(), sourceFolder);
      final sources = <LocalFavoriteRowSource>[
        for (final root in _rootsContaining(manager, sourceFolder))
          LocalFavoriteRowSource(
            databasePath: p.join(root.path, 'local_favorite.db'),
            tableName: sourceFolder,
            storageRootKey: root.storageRootKey,
            isPrimaryRoot: root.index == 0,
          ),
      ];
      final spillPath = _spillPath(id);
      final spill = await spillLocalFavoriteFolderRows(
        sources: sources,
        outputPath: spillPath,
      );
      if (spill.isEmpty) {
        await _deleteQuietly(spillPath);
        throw const LocalFavoriteGroupBindingException('源收藏夹没有可复制的内容');
      }
      if (token != null && token.isCancelled) {
        await _deleteQuietly(spillPath);
        throw const LocalFavoriteGroupCancelledException('已取消复制');
      }

      final rootIndex =
          _creationRootIndex(manager, FavoriteFolderCreateTarget.current);
      final rootKey = manager.legacyRoots[rootIndex].storageRootKey;
      try {
        await _prepare(
          store,
          id,
          localFavoriteGroupJournalKindCopyFolder,
          {
            'op': 'copy_folder',
            'source_folder': sourceFolder,
            'target_folder': newName,
            'target_group_id': target.groupId,
            'root_key': rootKey,
            'rows': spill.uniqueRowCount,
            'digest': spill.digest,
            'spill_path': spillPath,
          },
          legacySnapshotJson: jsonEncode({'spill_digest': spill.digest}),
          hideFolderName: newName,
          beforeDurablePrepare: () {
            if (token != null && token.isCancelled) {
              throw const LocalFavoriteGroupCancelledException('已取消复制');
            }
            token?._markPrepared();
          },
        );
      } catch (_) {
        if (await store.findJournal(id) == null) {
          await _deleteQuietly(spillPath);
        }
        rethrow;
      }
      await _runGate(id, LocalFavoriteGroupJournalPhase.prepared);

      final applied = await applyLocalFavoriteRows(
        databasePath:
            p.join(manager.legacyRoots[rootIndex].path, 'local_favorite.db'),
        folderName: newName,
        spillPath: spillPath,
        replaceExisting: true,
        onProgress: (completed) =>
            onProgress?.call(completed, spill.uniqueRowCount),
      );
      if (applied.insertedRows != spill.uniqueRowCount ||
          applied.digest != spill.digest) {
        throw LocalFavoriteGroupJournalException(
          '复制写入行数或摘要不符（${applied.insertedRows}/${spill.uniqueRowCount}），已停止',
          retryable: true,
          opId: id,
        );
      }
      await _hitCommitWindow(
        id,
        LocalFavoriteCommitWindow.physicalCommitted,
        rootKey: rootKey,
      );
      await store.advanceJournal(
        id,
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {
          'target_folder': newName,
          'rows': applied.insertedRows,
          'group_id': target.groupId,
          'source_folder': sourceFolder,
          'root_key': rootKey,
        },
      );
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.legacyApplied);
      await _runGate(id, LocalFavoriteGroupJournalPhase.legacyApplied);

      await store.runInTransaction((tx) {
        tx.bindFolder(
          storageRootKey: rootKey,
          folderName: newName,
          groupId: target.groupId,
          evidence: 'copied',
        );
        tx.advanceJournal(
          id,
          LocalFavoriteGroupJournalPhase.metadataCommitted,
          receipt: {'target_folder': newName, 'rows': applied.insertedRows},
        );
        tx.advanceJournal(
          id,
          LocalFavoriteGroupJournalPhase.committed,
          receipt: {
            'target_folder': newName,
            'rows': applied.insertedRows,
            'group_id': target.groupId,
            'source_folder': sourceFolder,
            'root_key': rootKey,
          },
        );
        return null;
      });
      await _hitCommitWindow(id, LocalFavoriteCommitWindow.metadataCommitted);
      await _afterCommitted(manager, id, folderName: newName);
      return LocalFavoriteCopyResult(
        opId: id,
        folderName: newName,
        reusedExisting: false,
        insertedRows: applied.insertedRows,
      );
    }, resumeOpId: id, resumeKind: localFavoriteGroupJournalKindCopyFolder);
  }

  LocalFavoriteCopyResult _committedCopyResult(
    LocalFavoriteGroupJournalEntry journal, {
    required String sourceFolder,
    required String targetGroupId,
  }) {
    if (journal.phase != LocalFavoriteGroupJournalPhase.committed) {
      throw LocalFavoriteGroupJournalException(
        '复制操作尚未提交：${journal.opId}',
        opId: journal.opId,
        retryable: true,
      );
    }
    final receipt = journal.receipt ?? const <String, Object?>{};
    final folderName = receipt['target_folder']?.toString() ?? '';
    if (folderName.isEmpty ||
        receipt['source_folder'] != sourceFolder ||
        receipt['group_id'] != targetGroupId) {
      throw LocalFavoriteGroupJournalException(
        '复制 op_id 与已提交收据不匹配：${journal.opId}',
        opId: journal.opId,
      );
    }
    return LocalFavoriteCopyResult(
      opId: journal.opId,
      folderName: folderName,
      reusedExisting: true,
      insertedRows: _asInt(receipt['rows']),
    );
  }

  // ---------------------------------------------------------------------------
  // 条目写入 / 清空
  // ---------------------------------------------------------------------------

  /// 某夹的全部条目（主库优先合并）。
  List<FavoriteItem> getAllComics(String folder) =>
      LocalFavoritesManager().getAllComics(folder);

  Future<LocalFavoriteAddStatus> addComicAsync(
    String folder,
    FavoriteItem comic, [
    int? order,
  ]) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      final status = manager.addComicWithoutNotification(folder, comic, order);
      // 成功写入必须同时发布新快照：folderCounts/count 都取自 `_snapshot`，
      // 只 notify 列表会让计数、徽标与磁盘真实行数脱节。
      if (status == LocalFavoriteAddStatus.added) {
        await _emitAndSync(manager);
      }
      return status;
    });
  }

  Future<LocalFavoriteAddStatus> addComic(
    String folder,
    FavoriteItem comic, [
    int? order,
  ]) =>
      addComicAsync(folder, comic, order);

  Future<LocalFavoriteAddStatus> addComicWithResult(
    String folder,
    FavoriteItem comic, [
    int? order,
  ]) =>
      addComicAsync(folder, comic, order);

  Future<bool> updateComicInfoAsync(
    String folder,
    String target,
    int type, {
    String? name,
    String? author,
    List<String>? tags,
    String? coverPath,
  }) async =>
      (await updateComicInfoOutcomeAsync(
        folder,
        target,
        type,
        name: name,
        author: author,
        tags: tags,
        coverPath: coverPath,
      )) ==
      LocalFavoriteComicInfoUpdateOutcome.updated;

  /// 同 [updateComicInfoAsync]，但返回三态（89 §15 T8）。
  ///
  /// `unchanged`（记录存在、字段未变化）是幂等成功，不触发 `_emitAndSync`；
  /// `notFound` 与旧 false 一样不 emit；只有 `updated` 才写库并同步快照/通知。
  Future<LocalFavoriteComicInfoUpdateOutcome> updateComicInfoOutcomeAsync(
    String folder,
    String target,
    int type, {
    String? name,
    String? author,
    List<String>? tags,
    String? coverPath,
  }) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      final outcome = manager.updateComicInfoDetailedWithoutNotification(
        folder,
        target,
        type,
        name: name,
        author: author,
        tags: tags,
        coverPath: coverPath,
      );
      if (outcome == LocalFavoriteComicInfoUpdateOutcome.updated) {
        // 同上：更新条目也会改 count 之外的字段，快照必须同步。
        await _emitAndSync(manager);
      }
      return outcome;
    });
  }

  /// 按 `(target, type)` 删除条目；[type] 是 [FavoriteType]，与旧签名一致。
  Future<void> deleteComicWithTarget(
    String folder,
    String target,
    FavoriteType type,
  ) =>
      deleteComicWithTargetAsync(folder, target, type.key);

  /// C 需要的 int 版本（避免自己构造 [FavoriteType]）。
  Future<void> deleteComicWithTargetAsync(
    String folder,
    String target,
    int type,
  ) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      if (!manager.visibleFolderNames.contains(folder)) {
        throw const LocalFavoriteGroupNotFoundException('收藏夹不存在');
      }
      if (manager.deleteComicWithTargetWithoutNotification(
          folder, target, type)) {
        await _emitAndSync(manager);
      }
    });
  }

  Future<void> deleteComicAsync(String folder, FavoriteItem comic) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      if (manager.deleteComicWithoutNotification(folder, comic)) {
        await _emitAndSync(manager);
      }
    });
  }

  /// 按 target 批量改标签（跨主/次库）。
  ///
  /// 注意与 [updateComicInfoAsync] 的区别：本方法**只按 target 过滤**，同一 id 在
  /// 多个源都有记录时会串改。按来源更新请用 [updateComicInfoAsync]。
  Future<void> editTagsAsync(String folder, String target, List<String> tags) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      final updated = manager.editTagsWithoutNotification(target, folder, tags);
      if (updated) {
        // 改标签**不动封面**（`editTagsWithoutNotification` 只写 tags，也不置
        // `_coverOwnersDirty`），因此这里只发布快照 + 保留既有列表通知，
        // 不做逐次全表封面属主扫描。
        _publishSnapshot();
        manager.notifyFoldersChanged();
      }
    });
  }

  Future<void> editTags(String target, String folder, List<String> tags) =>
      editTagsAsync(folder, target, tags);

  Future<void> deleteComic(String folder, FavoriteItem comic) =>
      deleteComicAsync(folder, comic);

  /// 收藏夹顺序（`folder_order`）。属于 legacy 元数据，同样入队。
  Future<void> updateOrder(Map<String, int> order) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      manager.updateOrderWithoutNotification(order);
      await _emitAndSync(manager);
    });
  }

  /// 夹内漫画排序：**不是语义删除**，不得清组归属（06 §5.3.8）。
  Future<void> reorder(List<FavoriteItem> newFolder, String folder) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      manager.reorderWithoutNotification(newFolder, folder);
      await _emitAndSync(manager);
    });
  }

  Future<LocalFavoriteBatchResult> addComicsToFoldersAsync(
    Iterable<String> folders,
    Iterable<FavoriteItem> comics, {
    Iterable<String> createdFolders = const [],
    Map<String, String> folderCreationFailures = const {},
    void Function(int completed, int total)? onProgress,
  }) {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      final result = await manager.addComicsToFoldersWithoutNotification(
        folders,
        comics,
        createdFolders: createdFolders,
        folderCreationFailures: folderCreationFailures,
        onProgress: onProgress,
      );
      if (result.addedRelations > 0 || result.createdFolders.isNotEmpty) {
        // 与单条 add/delete 同口径：批量收藏同样会新增行与封面路径，
        // 必须发布快照（folderCounts/count 取自 `_snapshot`）并等属主同步。
        await _emitAndSync(manager);
      }
      return result;
    });
  }

  /// 后台补全：批量只写 tags（120 §13.6.6）。
  ///
  /// 一次 `_runStructural`（整批一个队列项）内逐条
  /// `updateComicInfoWithoutNotification(..., tags: tags)`；**仅当 changed > 0**
  /// 时做一次 `_emitAndSync`（一次快照 + 一次 folders 通知 + 一次封面属主同步），
  /// 避免 N 条成功 → N 次全库属主扫描 / N 次 folders 流事件。
  ///
  /// 语义：
  /// - `updateComicInfoWithoutNotification` 返回 false = 无变化 / 记录不存在 /
  ///   夹不存在（`_dbForFolderWrite` 回退 primary 后 `_folderTableNameInDb` 为 null
  ///   → false，不抛）→ 计 `unchanged`，**不是失败**；
  /// - 空 tags 的 update 不写库，计 `unchanged`；
  /// - 单条异常隔离：计 `failed` 并继续其它条，不中断整批、不抛出；
  /// - 空列表直接返回全 0（不排队、不 emit）。
  Future<LocalFavoriteTagUpdateReport> backfillComicTagsAsync(
    List<LocalFavoriteTagUpdate> updates,
  ) {
    if (updates.isEmpty) {
      return Future.value(
        const LocalFavoriteTagUpdateReport(changed: 0, unchanged: 0, failed: 0),
      );
    }
    return _runStructural((manager) async {
      _requireReadyForWrite();
      var changed = 0;
      var unchanged = 0;
      var failed = 0;
      for (final update in updates) {
        if (update.tags.isEmpty) {
          unchanged++;
          continue;
        }
        try {
          final ok = manager.updateComicInfoWithoutNotification(
            update.folder,
            update.target,
            update.typeKey,
            tags: update.tags,
          );
          if (ok) {
            changed++;
          } else {
            unchanged++;
          }
        } catch (e) {
          failed++;
          LogManager.addLog(
            LogLevel.warning,
            'FavoriteGroup',
            '后台补全 tags 写库失败：${update.folder}/${update.target}：$e',
          );
        }
      }
      if (changed > 0) {
        // 只在确实改了库时通知：一次快照 + 一次 folders 通知 + 一次封面属主同步。
        await _emitAndSync(manager);
      }
      return LocalFavoriteTagUpdateReport(
        changed: changed,
        unchanged: unchanged,
        failed: failed,
      );
    });
  }

  /// 用户语义的“清空收藏”：只清本次可见根，组结构保留为空组。
  Future<void> clearAll() {
    return _runStructural((manager) async {
      _requireReadyForWrite();
      await _settlePendingBeforeDestructive('清空收藏');
      final store = _requireStore();
      final clearedRoots = manager.openedLegacyRoots;
      for (final root in clearedRoots) {
        manager.legacyClearAllFoldersAt(root.index);
      }
      final rootKeys = [for (final root in clearedRoots) root.storageRootKey];
      await store.runInTransaction((tx) {
        for (final rootKey in rootKeys) {
          tx.pruneMissingBindings(
            storageRootKey: rootKey,
            existingFolderNames: const <String>[],
          );
        }
        return null;
      });
      await manager.reopenAfterClearAll();
      await _emitAndSync(manager);
    });
  }

  /// 应用重置的单一耐久入口。freeze同步生效；队列内重新检查pending后才触碰实体，
  /// 释放manager队列项后在同一freeze窗口执行settings/prefs回调。
  Future<void> runAppdataReset({
    required Future<void> Function() persistResetCallback,
  }) async {
    if (_frozen) {
      throw const LocalFavoriteGroupBusyException('正在切换数据源，请稍后重试');
    }
    _frozen = true;
    final unfreeze = Completer<void>();
    _unfreezeCompleter = unfreeze;
    return _withLifecycleAuthorization(() async {
      try {
        if (!isReady) await ensureReady();
        final manager = LocalFavoritesManager();
        if (!manager.isStorageReady) await manager.init();
        final generation = manager.contextGeneration;
        await manager.settleQueue();
        await manager.runExclusive(() async {
          if (!_frozen ||
              !manager.isStorageReady ||
              manager.contextGeneration != generation) {
            throw const LocalFavoriteGroupBusyException('收藏数据源已变化，应用重置已取消');
          }
          final store = _requireStore();
          await _loadPending();
          if (_pendingOps.isNotEmpty) {
            await _recoverPendingOperations(store, phase: 'appdata-reset');
            await _loadPending();
          }
          final durablePending = await store.listPendingJournals();
          if (_pendingOps.isNotEmpty || durablePending.isNotEmpty) {
            final opId = _pendingOps.isNotEmpty
                ? _pendingOps.keys.first
                : durablePending.first.opId;
            throw LocalFavoriteGroupBusyException(
              '存在未完成的收藏夹操作，应用重置已取消',
              opId: opId,
            );
          }

          for (final root in manager.openedLegacyRoots) {
            manager.legacyClearAllFoldersAt(root.index);
          }
          final groups = store.listGroups();
          final bindings = store.listBindings();
          await store.runInTransaction((tx) {
            for (final group in groups) {
              if (group.groupId != localFavoriteDefaultGroupId) {
                tx.deleteGroup(group.groupId);
              }
            }
            for (final binding in bindings) {
              tx.unbindFolder(
                storageRootKey: binding.storageRootKey,
                folderName: binding.folderName,
              );
            }
            return null;
          });
          await manager.reopenAfterClearAll();
          await _emitAndSync(manager);
        });
        // 设置/首选项重置仍在同一冻结窗口内：它内部的冷读会把**盘上**档位重新
        // 应用到 runtime。此时 pending 已 settle 且被拒绝即中止，没有操作会被
        // 新指针误导，因此这一段是授权写。
        await _withPointerWriteAuthorizationAsync(persistResetCallback);
      } finally {
        _frozen = false;
        if (identical(_unfreezeCompleter, unfreeze)) {
          _unfreezeCompleter = null;
        }
        if (!unfreeze.isCompleted) unfreeze.complete();
      }
    });
  }

  /// 应用重置（兼容旧调用者）的组上下文语义：pending先settle，冲突不清理。
  Future<void> clearAppdataContexts() async {
    if (!isReady) await ensureReady();
    await _settlePendingBeforeDestructive('应用重置');
    final store = _store;
    if (store == null) return;
    final groups = store.listGroups();
    final bindings = store.listBindings();
    await store.runInTransaction((tx) {
      for (final group in groups) {
        if (group.groupId == localFavoriteDefaultGroupId) continue;
        tx.deleteGroup(group.groupId);
      }
      for (final binding in bindings) {
        tx.unbindFolder(
          storageRootKey: binding.storageRootKey,
          folderName: binding.folderName,
        );
      }
      return null;
    });
    _publishSnapshot();
  }

  // ---------------------------------------------------------------------------
  // 根 / 模式切换
  // ---------------------------------------------------------------------------

  /// 请求切换受管数据源（mode 与/或 override）。
  ///
  /// 顺序是硬约束：**先冻结新结构操作 → 等已 prepare 的操作 settle/恢复 → 冲突则
  /// 直接抛（此时尚未写任何配置）→ 持久化配置 → 应用新根并重开 sidecar → 解冻**。
  /// 不允许“先写新 mode 再发现旧操作没结束”。
  Future<void> requestManagedDataRootSwitch({
    required String? nextMode,
    required String? nextOverridePath,
    bool updateOverride = true,
    required Future<void> Function() persistConfiguration,
  }) async {
    final lease = await beginManagedDataRootSwitch(
      nextMode: nextMode,
      nextOverridePath: nextOverridePath,
      updateOverride: updateOverride,
    );
    await lease.commit(persistConfiguration);
  }

  /// 两阶段版：先拿租约（已冻结、已 settle），再决定何时写配置。
  Future<LocalFavoriteRootSwitchLease> beginManagedDataRootSwitch({
    required String? nextMode,
    required String? nextOverridePath,
    bool updateOverride = true,
  }) async {
    if (_frozen) {
      throw const LocalFavoriteGroupBusyException('正在切换数据源，请稍后重试');
    }
    _frozen = true;
    final unfreeze = Completer<void>();
    _unfreezeCompleter = unfreeze;
    return _withLifecycleAuthorization(() async {
      try {
        if (!isReady) await ensureReady();
        final manager = LocalFavoritesManager();
        if (!manager.isStorageReady) await manager.init();
        final generation = manager.contextGeneration;
        await manager.settleQueue();
        await manager.runExclusive(() async {
          if (!_frozen ||
              !manager.isStorageReady ||
              manager.contextGeneration != generation) {
            throw const LocalFavoriteGroupBusyException('收藏数据源已变化，根切换已取消');
          }
          await _settlePendingForSwitch();
        });
        return LocalFavoriteRootSwitchLease._(
          this,
          nextMode,
          nextOverridePath,
          updateOverride,
        );
      } catch (_) {
        _frozen = false;
        if (identical(_unfreezeCompleter, unfreeze)) _unfreezeCompleter = null;
        if (!unfreeze.isCompleted) unfreeze.complete();
        rethrow;
      }
    });
  }

  Future<void> _finishRootSwitch({
    required String? mode,
    required String? overridePath,
    required bool updateOverride,
    required Future<void> Function() persistConfiguration,
  }) async {
    final manager = LocalFavoritesManager();
    final previousMode = managedDataSourceMode;
    final previousOverride = getManagedDataRootOverride();
    final previousRoots = manager.rootPaths;
    var runtimeChanged = false;
    _suspendRootSwitchPublication = true;
    try {
      await _withLifecycleAuthorization(() async {
        // 租约内部是**唯一**允许在冻结窗口里写 runtime 指针的地方：这里已经 settle
        // 完旧操作，顺序是“应用 → 重开 → 持久化”，失败再整体回滚。
        _withPointerWriteAuthorization(() {
          setManagedDataSourceMode(mode ?? previousMode);
          setManagedDataRootOverride(
              updateOverride ? overridePath : previousOverride);
        });
        runtimeChanged = true;
        await manager.init();
        if (!manager.isStorageReady) {
          throw LocalFavoriteGroupUnavailableException(
            _restrictionReason ?? '候选收藏数据源尚未完成恢复',
            opId: restrictionOperationId,
          );
        }
        await _reopenForRoots(manager.rootPaths);
        await persistConfiguration();
      });
    } catch (error, stack) {
      await _withLifecycleAuthorization(() async {
        _withPointerWriteAuthorization(() {
          setManagedDataSourceMode(previousMode);
          setManagedDataRootOverride(previousOverride);
        });
        if (runtimeChanged) {
          try {
            await manager.init(dataRoots: previousRoots);
            await _reopenForRoots(previousRoots);
          } catch (rollbackError) {
            _restrictionReason = '收藏数据源切换失败且旧上下文未能完全恢复：'
                '${rollbackError.runtimeType}';
            _publishRestricted();
          }
        }
      });
      Error.throwWithStackTrace(error, stack);
    } finally {
      _suspendRootSwitchPublication = false;
      if (_restrictionReason == null) {
        _publishSnapshot();
        if (manager.isStorageReady) {
          manager.notifyFoldersChanged();
          try {
            await manager.synchronizeCoverOwnersNow();
          } catch (error) {
            LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
                '根切换后的封面属主同步失败：${error.runtimeType}');
          }
        }
      }
      _frozen = false;
      final completer = _unfreezeCompleter;
      _unfreezeCompleter = null;
      if (completer != null && !completer.isCompleted) completer.complete();
    }
  }

  Future<void> _reopenForPendingContext(
      LocalFavoritePendingContext pending) async {
    final previousStore = _store;
    final previousContext = _context;
    final normalizedRoots = [
      for (final root in pending.rootPaths) Directory(root).absolute.path,
    ];
    final nextPath = p.normalize(p.absolute(pending.sidecarPath));
    if (previousStore != null &&
        p.normalize(p.absolute(previousStore.databasePath)) == nextPath) {
      _context = LocalFavoriteGroupContext(
        sidecarPath: previousStore.databasePath,
        rootPaths: normalizedRoots,
        generation: (previousContext?.generation ?? 0) + 1,
        originId: previousStore.originId,
      );
      _openedFromPendingContext = true;
      await _loadPending();
      return;
    }

    final nextStore = await LocalFavoriteGroupsStore.open(
      databasePath: pending.sidecarPath,
    );
    try {
      _store = nextStore;
      _context = LocalFavoriteGroupContext(
        sidecarPath: nextStore.databasePath,
        rootPaths: normalizedRoots,
        generation: (previousContext?.generation ?? 0) + 1,
        originId: nextStore.originId,
      );
      _openedFromPendingContext = true;
      await _loadPending();
    } catch (_) {
      _store = previousStore;
      _context = previousContext;
      try {
        await nextStore.close();
      } catch (_) {}
      rethrow;
    }
    if (previousStore != null) {
      try {
        await previousStore.close();
      } catch (_) {}
    }
  }

  Future<void> _reopenForRoots(List<String> roots) async {
    final previousStore = _store;
    final previousContext = _context;
    final normalizedRoots = [
      for (final root in roots) Directory(root).absolute.path,
    ];
    final currentRoot = await getCurrentManagedDataRoot();
    final nextPath = p.join(currentRoot, localFavoriteGroupsDatabaseFileName);
    if (previousStore != null &&
        p.normalize(p.absolute(previousStore.databasePath)) ==
            p.normalize(p.absolute(nextPath))) {
      _context = LocalFavoriteGroupContext(
        sidecarPath: previousStore.databasePath,
        rootPaths: normalizedRoots,
        generation: (previousContext?.generation ?? 0) + 1,
        originId: previousStore.originId,
      );
      _openedFromPendingContext = false;
      await _loadPending();
      if (!_suspendRootSwitchPublication) _publishSnapshot();
      return;
    }

    final nextStore =
        await LocalFavoriteGroupsStore.open(databasePath: nextPath);
    try {
      _store = nextStore;
      _context = LocalFavoriteGroupContext(
        sidecarPath: nextStore.databasePath,
        rootPaths: normalizedRoots,
        generation: (previousContext?.generation ?? 0) + 1,
        originId: nextStore.originId,
      );
      _openedFromPendingContext = false;
      await _loadPending();
    } catch (_) {
      _store = previousStore;
      _context = previousContext;
      try {
        await nextStore.close();
      } catch (_) {}
      rethrow;
    }
    if (previousStore != null) {
      try {
        await previousStore.close();
      } catch (_) {}
    }
    if (!_suspendRootSwitchPublication) _publishSnapshot();
  }

  // ---------------------------------------------------------------------------
  // 备份 / 导入
  // ---------------------------------------------------------------------------

  /// 在**固定的目标根**上临时换用该根的 sidecar 执行一段动作（导出/导入）。
  ///
  /// 边界（06 §5.4.4、§5.4.6）：
  /// - 目标路径与当前活动 sidecar 相同 → 直接复用活动 store，不做任何 swap；
  /// - 需要 swap 时整段进入临时窗口：**不发布**聚合快照（否则 UI 会看到目标根的
  ///   夹/组数瞬间替换掉本机上下文），不让 `onManagerRootsChanged` 把临时上下文
  ///   当成 ambient 收敛；
  /// - 退出时把内存状态**整体还原**（store/context/pending/journal 输入/pending 夹名/
  ///   restriction），再按活动 store 重读一次 pending，最后关闭临时 store；
  ///   **绝不**关闭活动 store；
  /// - 还原与关闭都是幂等的：重复调用只会看到同一个活动上下文，不会累积 swap。
  Future<T> _withTargetFavoriteStore<T>({
    required String root,
    required bool createIfMissing,
    required Future<T> Function(LocalFavoriteGroupsStore? store) action,
  }) async {
    final targetPath = p.join(root, localFavoriteGroupsDatabaseFileName);
    final activeStore = _store;
    final activeContext = _context;
    if (activeStore != null &&
        p.normalize(p.absolute(activeStore.databasePath)) ==
            p.normalize(p.absolute(targetPath))) {
      return action(activeStore);
    }
    if (!createIfMissing && !await File(targetPath).exists()) {
      return action(null);
    }

    final targetStore = await LocalFavoriteGroupsStore.open(
      databasePath: targetPath,
    );
    final previousOpenedFromIndex = _openedFromPendingContext;
    final previousRestriction = _restrictionReason;
    final previousPendingOps =
        Map<String, LocalFavoritePendingContext>.of(_pendingOps);
    final previousTerminalOps =
        Map<String, LocalFavoritePendingContext>.of(_terminalCleanupOps);
    final previousJournalInputs =
        Map<String, Map<String, Object?>>.of(_journalInputs);
    final previousPendingFolderNames = Set<String>.of(_pendingFolderNames);
    final previousEvidence =
        Map<String, Map<String, Object?>>.of(_pendingEvidence);
    _temporaryTargetDepth++;
    try {
      _store = targetStore;
      _context = LocalFavoriteGroupContext(
        sidecarPath: targetStore.databasePath,
        rootPaths: [root],
        generation: (activeContext?.generation ?? 0) + 1,
        originId: targetStore.originId,
      );
      _openedFromPendingContext = false;
      await _loadPending();
      return await action(targetStore);
    } finally {
      // 先读目标 store 仍未提交的 journal：这些新夹在恢复前必须继续隐藏，
      // 即使它们的 sidecar 马上要被关掉（恢复靠 pending 索引在下次启动完成）。
      final carriedPendingFolders = <String>{};
      try {
        for (final journal in await targetStore.listPendingJournals()) {
          carriedPendingFolders.addAll(_folderNamesOfJournal(journal));
        }
      } catch (error) {
        LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
            '临时目标store的pending读取失败：${error.runtimeType}');
      }
      // 先还原内存上下文，再关临时 store：顺序颠倒会让“关掉之后才切回”之间出现
      // 一个 _store 指向已关闭库的窗口。
      _store = activeStore;
      _context = activeContext;
      _openedFromPendingContext = previousOpenedFromIndex;
      _restrictionReason = previousRestriction;
      _pendingOps
        ..clear()
        ..addAll(previousPendingOps);
      _terminalCleanupOps
        ..clear()
        ..addAll(previousTerminalOps);
      _journalInputs
        ..clear()
        ..addAll(previousJournalInputs);
      _pendingEvidence
        ..clear()
        ..addAll(previousEvidence);
      _pendingFolderNames
        ..clear()
        ..addAll(previousPendingFolderNames);
      try {
        await targetStore.close();
      } catch (_) {}
      _temporaryTargetDepth--;
      if (activeStore != null) {
        try {
          await _loadPending();
        } catch (error) {
          _restrictionReason = '恢复当前收藏分组上下文失败';
          LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
              '切回当前sidecar失败：${error.runtimeType}');
        }
        // 目标根**就是**活动上下文里的某个根时，它遗留的 pending 新夹在恢复完成
        // 前必须继续隐藏（它们的物理表真的会出现在当前可见夹里）。目标根与活动
        // 上下文无关时不带过去：否则会把活动根里的同名夹误藏起来。
        final targetKey = favoriteGroupStorageRootKey(root);
        final activeContextAfter = _context;
        if (activeContextAfter != null &&
            activeContextAfter.rootKeys.contains(targetKey)) {
          _pendingFolderNames.addAll(carriedPendingFolders);
        }
      }
      try {
        _publishSnapshot();
      } catch (error) {
        LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
            '临时目标store退出后发布快照失败：${error.runtimeType}');
      }
    }
  }

  /// 生成导出包：固定 App.dataPath 下的一致快照与该物理根自己的组元数据。
  Future<LocalFavoriteExportBundle> exportCommittedBackup({
    String? dataRoot,
    String? opId,
  }) async {
    final root = Directory(App.dataPath).absolute.path;
    if ((dataRoot?.trim().isNotEmpty ?? false) &&
        favoriteGroupStorageRootKey(dataRoot!) !=
            favoriteGroupStorageRootKey(root)) {
      throw const LocalFavoriteGroupBindingException(
          '备份只能导出App.dataPath中的本机收藏库');
    }
    final manager = LocalFavoritesManager();
    if (!manager.isStorageReady) await manager.ensureReady();
    if (_frozen) {
      throw const LocalFavoriteGroupBusyException('收藏数据源正忙，暂不能导出');
    }
    _frozen = true;
    final unfreeze = Completer<void>();
    _unfreezeCompleter = unfreeze;
    final id = opId ?? _newOpId('export');
    return _withLifecycleAuthorization(() async {
      try {
        final generation = manager.contextGeneration;
        await manager.settleQueue();
        return await manager.runExclusive(() async {
          if (!_frozen ||
              !manager.isStorageReady ||
              manager.contextGeneration != generation) {
            throw const LocalFavoriteGroupBusyException('收藏数据源已变化，导出已取消');
          }
          final sourcePath = p.join(root, 'local_favorite.db');
          if (!await File(sourcePath).exists()) {
            throw const LocalFavoriteGroupNotFoundException('该收藏库不存在，无法导出');
          }
          return _withTargetFavoriteStore(
            root: root,
            createIfMissing: false,
            action: (store) async {
              if (store != null) {
                await _loadPending();
                if (_pendingOps.isNotEmpty) {
                  await _recoverPendingOperations(store, phase: 'export');
                }
                if (_pendingOps.isNotEmpty ||
                    (await store.listPendingJournals()).isNotEmpty) {
                  throw LocalFavoriteGroupBusyException(
                    '存在未恢复的收藏操作，导出已取消',
                    opId: restrictionOperationId,
                  );
                }
              }

              final snapshotPath = p.join(
                App.dataPath,
                'favorite_group_export',
                '$id.local_favorite.db',
              );
              try {
                await createSqliteConsistentSnapshot(
                  sourcePath: sourcePath,
                  destinationPath: snapshotPath,
                );
              } on UserDataSqliteException catch (error) {
                throw LocalFavoriteGroupStorageException(
                  'export_snapshot_failed',
                  '无法生成收藏库的一致快照：${error.message}',
                  retryable: true,
                  opId: id,
                );
              }

              final folderNames = _readFavoriteFolderTableNames(snapshotPath);
              final warnings = <String>[];
              var hasContext = false;
              var bindingCount = 0;
              String? originId;
              String? defaultGroupId;
              final groupNames = <String>[];
              Uint8List? groupsJson;
              final storeSnapshot = store?.snapshot;
              if (store != null && storeSnapshot != null) {
                hasContext = true;
                originId = storeSnapshot.originId;
                defaultGroupId = localFavoriteDefaultGroupId;
                groupNames.addAll(
                    storeSnapshot.groups.map((group) => group.displayName));
                final exportedNames = folderNames.toSet();
                final bindings = [
                  for (final binding in storeSnapshot
                      .bindingsForRoot(favoriteGroupStorageRootKey(root)))
                    if (exportedNames.contains(binding.folderName)) binding,
                ];
                bindingCount = bindings.length;
                groupsJson = _encodePortableGroups(
                  originId: storeSnapshot.originId,
                  groups: storeSnapshot.groups,
                  bindings: bindings,
                  folderNames: folderNames,
                );
              } else {
                warnings.add('该收藏库没有匹配的分组sidecar，已按旧格式导出');
              }
              return LocalFavoriteExportBundle(
                opId: id,
                sourceRoot: root,
                databasePath: snapshotPath,
                hasContext: hasContext,
                originId: originId,
                defaultGroupId: defaultGroupId,
                groups: List.unmodifiable(groupNames),
                bindingCount: bindingCount,
                groupsJson: groupsJson,
                warnings: List.unmodifiable(warnings),
              );
            },
          );
        });
      } finally {
        _frozen = false;
        if (identical(_unfreezeCompleter, unfreeze)) _unfreezeCompleter = null;
        if (!unfreeze.isCompleted) unfreeze.complete();
      }
    });
  }

  /// 以单一 op 执行 durable 导入。
  ///
  /// 阶段固定为 `prepared → legacyApplied → metadataCommitted → committed`；任何
  /// commit 窗口中断后重调同一 [opId] 即续跑（读取已保存的不可变输入），**绝不**
  /// “补默认”吞掉中断的原分组。
  Future<LocalFavoriteImportResult> runImportOperation({
    required String opId,
    String? targetRoot,
    required Uint8List sourceDatabase,
    Uint8List? groupsJson,
    void Function(LocalFavoriteGroupJournalPhase phase)? onStage,
    void Function()? onDurableOwnership,
    String? transferredInputDirectoryPath,
  }) async {
    final root = Directory(App.dataPath).absolute.path;
    if ((targetRoot?.trim().isNotEmpty ?? false) &&
        favoriteGroupStorageRootKey(targetRoot!) !=
            favoriteGroupStorageRootKey(root)) {
      throw LocalFavoriteGroupBindingException(
        '导入目标必须是App.dataPath的本机收藏库',
        opId: opId,
      );
    }
    if (groupsJson == null) {
      throw LocalFavoriteGroupBindingException(
        '缺少分组元数据，无法按新格式导入',
        opId: opId,
      );
    }
    final callerDatabase = Uint8List.fromList(sourceDatabase);
    final callerGroups = Uint8List.fromList(groupsJson);
    final callerSnapshot = FavoriteGroupsPortableSnapshot.decode(callerGroups);
    final databaseDigest = await compute(_digestImportBytes, callerDatabase);
    final groupsDigest = await compute(_digestImportBytes, callerGroups);
    final legacyPath = p.join(root, 'local_favorite.db');
    final manager = LocalFavoritesManager();
    await manager.ensureReady();
    if (_frozen) {
      throw const LocalFavoriteGroupBusyException('收藏数据源正忙，暂不能导入');
    }
    _frozen = true;
    final unfreeze = Completer<void>();
    _unfreezeCompleter = unfreeze;
    return _withLifecycleAuthorization(() async {
      try {
        final generation = manager.contextGeneration;
        await manager.settleQueue();
        return await manager.runExclusive(() async {
          if (!_frozen ||
              !manager.isStorageReady ||
              manager.contextGeneration != generation) {
            throw const LocalFavoriteGroupBusyException('收藏数据源已变化，导入已取消');
          }
          return _withTargetFavoriteStore(
            root: root,
            createIfMissing: true,
            action: (targetStore) async {
              final store = targetStore!;
              await _loadPending();
              if (_pendingOps.keys.any((pendingId) => pendingId != opId)) {
                throw LocalFavoriteGroupBusyException(
                  '存在其它未恢复的收藏操作，导入已取消',
                  opId: _pendingOps.keys.first,
                );
              }
              final existing = await store.findJournal(opId);
              if (existing != null &&
                  existing.kind != localFavoriteGroupJournalKindImportPackage) {
                throw LocalFavoriteGroupJournalException(
                  'op_id 已被其它收藏操作占用',
                  opId: opId,
                );
              }
              if (existing != null &&
                  existing.phase == LocalFavoriteGroupJournalPhase.committed) {
                final result = _importResultFromReceipt(
                  existing,
                  root: root,
                  legacyPath: legacyPath,
                  databaseDigest: databaseDigest,
                  groupsDigest: groupsDigest,
                  reusedExisting: true,
                );
                onDurableOwnership?.call();
                await _afterCommitted(
                  manager,
                  opId,
                  publishSnapshot: false,
                  synchronizeManager: false,
                );
                return result;
              }

              final inputStore = FavoriteGroupsImportInputStore(
                  p.join(_contextDirectory, 'favorite_group_imports'));
              var inputs = await inputStore.read(
                opId,
                expectedTargetRootPath: root,
                expectedTargetLegacyDatabasePath: legacyPath,
              );
              final previouslyPrepared = inputs != null;
              if (inputs != null &&
                  (inputs.legacyDatabaseSha256 != databaseDigest ||
                      inputs.groupsSnapshotSha256 != groupsDigest ||
                      !_sameAbsolutePath(
                          inputs.groupDatabasePath, store.databasePath))) {
                throw LocalFavoriteGroupJournalException(
                  '同一op_id的调用字节或目标与已保存输入不一致',
                  opId: opId,
                );
              }
              if (inputs == null) {
                if (existing != null) {
                  throw LocalFavoriteGroupJournalException(
                    '导入journal缺少已保存的不可变输入',
                    opId: opId,
                  );
                }
                inputs = await inputStore.prepare(
                  FavoriteGroupsImportInputs(
                    opId: opId,
                    targetRootPath: root,
                    targetLegacyDatabasePath: legacyPath,
                    snapshot: callerSnapshot,
                    portableGroupsBytes: callerGroups,
                    createdAtIso: DateTime.now().toIso8601String(),
                    groupDatabasePath: store.databasePath,
                  ),
                  legacyDatabaseBytes: callerDatabase,
                  portableGroupsBytes: callerGroups,
                );
              }
              final preparedInputs = inputs;
              final sourceFolders = _readFavoriteFolderTableNames(
                  inputStore.legacyCopyPath(opId));
              FavoriteGroupsPortableSnapshot.decode(
                preparedInputs.portableGroupsBytes!,
                knownLegacyFolderNames: sourceFolders.toSet(),
              );
              final transferDirectory =
                  await _validatedTransferredInputDirectory(
                transferredInputDirectoryPath,
                opId: opId,
                root: root,
                legacyPath: legacyPath,
                databaseDigest: databaseDigest,
                groupsDigest: groupsDigest,
              );

              LocalFavoriteGroupJournalEntry journal;
              if (existing == null) {
                final existingFolders =
                    _readFavoriteFolderTableNames(legacyPath);
                final existingNameKeys = {
                  for (final name in existingFolders)
                    asciiLowerFavoriteGroupName(name),
                };
                final newFolders = [
                  for (final name in sourceFolders)
                    if (!existingNameKeys
                        .contains(asciiLowerFavoriteGroupName(name)))
                      name,
                ];
                final plan = preparedInputs.plan ??
                    _decideMapping(
                      store,
                      preparedInputs.snapshot,
                      targetHasNoFolders: existingFolders.isEmpty,
                    );
                if (preparedInputs.plan == null) {
                  await inputStore.writePlan(opId, plan);
                }
                await _prepare(
                  store,
                  opId,
                  localFavoriteGroupJournalKindImportPackage,
                  {
                    'op': 'import_package',
                    'target_root': root,
                    'target_legacy_db': legacyPath,
                    'group_db': store.databasePath,
                    'origin_id': preparedInputs.snapshot.originId,
                    'mapping': plan.toJson(),
                    'format_version': preparedInputs.snapshot.formatVersion,
                    'legacy_sha256': databaseDigest,
                    'groups_sha256': groupsDigest,
                    'existing_folders': existingFolders,
                    'new_folders': newFolders,
                    if (transferDirectory != null)
                      'transferred_input_directory': transferDirectory,
                    if (transferDirectory != null)
                      'transferred_input_validated': true,
                  },
                  hideFolderNames: newFolders,
                  onDurableOwnership: onDurableOwnership,
                );
                journal = (await store.findJournal(opId))!;
                onStage?.call(LocalFavoriteGroupJournalPhase.prepared);
                await _runGate(opId, LocalFavoriteGroupJournalPhase.prepared);
              } else {
                _validateImportJournalInputs(
                  existing,
                  preparedInputs,
                  store,
                  databaseDigest: databaseDigest,
                  groupsDigest: groupsDigest,
                  transferredDirectory: transferDirectory,
                );
                journal = existing;
                _pendingFolderNames.addAll(_folderNamesOfJournal(journal));
                onDurableOwnership?.call();
              }
              try {
                await _continueImport(
                  store,
                  journal,
                  preparedInputs.copyWith(
                    plan: preparedInputs.plan ??
                        FavoriteGroupsMappingPlan.fromJson(
                          (journal.input['mapping'] as Map)
                              .map((key, value) => MapEntry('$key', value)),
                        ),
                  ),
                  manager,
                  onStage: onStage,
                );
              } catch (_) {
                // durable journal一旦存在，输入归F2持有；绝不清掉恢复所需证据。
                rethrow;
              }
              final committed = (await store.findJournal(opId))!;
              return _importResultFromReceipt(
                committed,
                root: root,
                legacyPath: legacyPath,
                databaseDigest: databaseDigest,
                groupsDigest: groupsDigest,
                reusedExisting: previouslyPrepared,
              );
            },
          );
        });
      } catch (_) {
        // 导入的 prepare/gate/物理提交失败同样要暴露“受限 + 待恢复”：此时临时
        // 目标 store 已退出、深度归零，发布不会被自己的临时窗口吞掉。
        _publishDurableFailureRestriction();
        rethrow;
      } finally {
        _frozen = false;
        if (identical(_unfreezeCompleter, unfreeze)) _unfreezeCompleter = null;
        if (!unfreeze.isCompleted) unfreeze.complete();
      }
    });
  }

  static String _digestImportBytes(Uint8List bytes) =>
      sha256.convert(bytes).toString();

  bool _sameAbsolutePath(String? first, String second) =>
      first != null &&
      p.normalize(p.absolute(first)) == p.normalize(p.absolute(second));

  LocalFavoriteImportResult _importResultFromReceipt(
    LocalFavoriteGroupJournalEntry journal, {
    required String root,
    required String legacyPath,
    required String databaseDigest,
    required String groupsDigest,
    required bool reusedExisting,
  }) {
    final receipt = journal.receipt ?? const <String, Object?>{};
    if (journal.kind != localFavoriteGroupJournalKindImportPackage ||
        journal.phase != LocalFavoriteGroupJournalPhase.committed ||
        !_sameAbsolutePath(receipt['target_root']?.toString(), root) ||
        !_sameAbsolutePath(
            receipt['target_legacy_db']?.toString(), legacyPath) ||
        receipt['legacy_sha256'] != databaseDigest ||
        receipt['groups_sha256'] != groupsDigest) {
      throw LocalFavoriteGroupJournalException(
        '导入请求字节或目标与已提交收据不一致',
        opId: journal.opId,
      );
    }
    return LocalFavoriteImportResult(
      opId: journal.opId,
      targetRoot: root,
      groupMapping: _stringMapOf(receipt['mapping']),
      createdGroups: _stringListOf(receipt['created']),
      reusedExisting: reusedExisting,
      adoptedDefaultName: receipt['adopted_default_name'] == true,
    );
  }

  void _validateImportJournalInputs(
    LocalFavoriteGroupJournalEntry journal,
    FavoriteGroupsImportInputs inputs,
    LocalFavoriteGroupsStore store, {
    required String databaseDigest,
    required String groupsDigest,
    String? transferredDirectory,
  }) {
    final input = journal.input;
    if (journal.opId != inputs.opId ||
        journal.kind != localFavoriteGroupJournalKindImportPackage ||
        input['op'] != 'import_package' ||
        !_sameAbsolutePath(
            input['target_root']?.toString(), inputs.targetRootPath) ||
        !_sameAbsolutePath(input['target_legacy_db']?.toString(),
            inputs.targetLegacyDatabasePath) ||
        !_sameAbsolutePath(input['group_db']?.toString(), store.databasePath) ||
        input['legacy_sha256'] != databaseDigest ||
        input['groups_sha256'] != groupsDigest ||
        inputs.legacyDatabaseSha256 != databaseDigest ||
        inputs.groupsSnapshotSha256 != groupsDigest ||
        inputs.plan == null ||
        favoriteGroupDigest(input['mapping']) !=
            favoriteGroupDigest(inputs.plan!.toJson()) ||
        (transferredDirectory != null &&
            input['transferred_input_directory'] != transferredDirectory)) {
      throw LocalFavoriteGroupJournalException(
        '导入journal与不可变输入、目标或映射不匹配',
        opId: journal.opId,
      );
    }
  }

  Future<void> _continueImport(
    LocalFavoriteGroupsStore store,
    LocalFavoriteGroupJournalEntry journal,
    FavoriteGroupsImportInputs inputs,
    LocalFavoritesManager manager, {
    void Function(LocalFavoriteGroupJournalPhase phase)? onStage,
  }) async {
    final input = journal.input;
    final targetPath = inputs.targetLegacyDatabasePath;
    final root = inputs.targetRootPath;
    final rootKey = favoriteGroupStorageRootKey(root);
    final plan = inputs.plan;
    if (plan == null || inputs.packageLegacyBytes == null) {
      throw LocalFavoriteGroupJournalException(
        '导入缺少已验证的不可变输入或映射',
        opId: journal.opId,
      );
    }
    _validateImportJournalInputs(
      journal,
      inputs,
      store,
      databaseDigest: inputs.legacyDatabaseSha256!,
      groupsDigest: inputs.groupsSnapshotSha256!,
    );
    if (journal.phase == LocalFavoriteGroupJournalPhase.prepared) {
      // 合并只读**已校验的不可变输入副本**：它由 prepare 原子写入并带
      // legacy_sha256，重复合并幂等，且不会在目标库旁留下固定临时文件。
      final inputStore = FavoriteGroupsImportInputStore(
          p.join(_contextDirectory, 'favorite_group_imports'));
      await _mergeIntoLegacy(
        targetPath: targetPath,
        sourcePath: inputStore.legacyCopyPath(journal.opId),
        expectedSha256: inputs.legacyDatabaseSha256!,
        verifiedBytes: inputs.packageLegacyBytes!,
      );
      await _hitCommitWindow(
        journal.opId,
        LocalFavoriteCommitWindow.physicalCommitted,
        rootKey: rootKey,
      );
      await store.advanceJournal(
        journal.opId,
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {'target_legacy_db': targetPath},
      );
      await _hitCommitWindow(
        journal.opId,
        LocalFavoriteCommitWindow.legacyApplied,
        rootKey: rootKey,
      );
      onStage?.call(LocalFavoriteGroupJournalPhase.legacyApplied);
      await _runGate(
          journal.opId, LocalFavoriteGroupJournalPhase.legacyApplied);
    }

    final receipt = <String, Object?>{
      'target_root': root,
      'target_legacy_db': targetPath,
      'group_db': store.databasePath,
      'legacy_sha256': inputs.legacyDatabaseSha256,
      'groups_sha256': inputs.groupsSnapshotSha256,
      'mapping': {
        for (final mapping in plan.mappings)
          mapping.sourceGroupId: mapping.targetGroupId,
      },
      'created': plan.createdGroupIds.toList(growable: false),
      'adopted_default_name': plan.adoptPackageDefaultNameOrder,
      if (input['transferred_input_directory'] != null)
        'transferred_input_directory': input['transferred_input_directory'],
      if (input['transferred_input_validated'] == true)
        'transferred_input_validated': true,
    };
    if (journal.phase.rank <
        LocalFavoriteGroupJournalPhase.metadataCommitted.rank) {
      final actualFolders = _readFavoriteFolderTableNames(targetPath);
      final actualByName = {
        for (final name in actualFolders)
          asciiLowerFavoriteGroupName(name): name,
      };
      final existedBeforeMerge = {
        for (final name in _stringListOf(input['existing_folders']))
          asciiLowerFavoriteGroupName(name),
      };
      await store.runInTransaction((tx) {
        for (final group in plan.groups) {
          tx.upsertGroup(LocalFavoriteGroupSpec(
            groupId: group.groupId,
            displayName: group.displayName,
            groupOrder: group.groupOrder,
            isDefault: group.groupId == localFavoriteDefaultGroupId,
          ));
        }
        for (final mapping in plan.mappings) {
          tx.upsertImportMapping(
            originId: inputs.snapshot.originId,
            sourceGroupId: mapping.sourceGroupId,
            targetGroupId: mapping.targetGroupId,
          );
        }
        for (final folder in inputs.snapshot.folders) {
          final nameKey = asciiLowerFavoriteGroupName(folder.folderName);
          final actualName = actualByName[nameKey];
          if (actualName == null) {
            throw LocalFavoriteGroupJournalException(
              '导入后缺少package声明的真实收藏夹：${folder.folderName}',
              opId: journal.opId,
            );
          }
          // 是否已存在取merge前的真实物理表集合；无binding的旧夹仍保本机默认组。
          if (existedBeforeMerge.contains(nameKey)) continue;
          tx.bindFolder(
            storageRootKey: rootKey,
            folderName: actualName,
            groupId: plan.groupIdForFolder(folder.folderName) ??
                localFavoriteDefaultGroupId,
            folderOrder: folder.folderOrder,
            evidence: 'imported',
          );
        }
        tx.advanceJournal(
          journal.opId,
          LocalFavoriteGroupJournalPhase.metadataCommitted,
          receipt: receipt,
        );
        tx.advanceJournal(
          journal.opId,
          LocalFavoriteGroupJournalPhase.committed,
          receipt: receipt,
        );
        return null;
      });
      await _hitCommitWindow(
          journal.opId, LocalFavoriteCommitWindow.metadataCommitted);
    } else if (journal.phase ==
        LocalFavoriteGroupJournalPhase.metadataCommitted) {
      // 兼容旧版本已提交metadata但未确立terminal的journal，不重放任何结构写。
      for (final mapping in plan.mappings) {
        if (store.findGroup(mapping.targetGroupId) == null) {
          throw LocalFavoriteGroupJournalException(
            'metadataCommitted导入的目标组缺失',
            opId: journal.opId,
          );
        }
      }
      await store.advanceJournal(
        journal.opId,
        LocalFavoriteGroupJournalPhase.committed,
        receipt: receipt,
      );
    }
    try {
      onStage?.call(LocalFavoriteGroupJournalPhase.metadataCommitted);
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
          '导入已提交，阶段观察回调失败：${journal.opId} ${error.runtimeType}');
    }
    _pendingFolderNames.removeAll(_folderNamesOfJournal(journal));
    final targetIsOpen = manager.openedLegacyRoots
        .any((candidate) => candidate.storageRootKey == rootKey);
    await _afterCommitted(
      manager,
      journal.opId,
      // 目标是**已打开**的活动根时必须在这里发快照：同根情况下
      // `_withTargetFavoriteStore` 在 `targetPath == activeStore.databasePath`
      // 处早退，根本不会走到它 finally 里那次 `_publishSnapshot()`，于是
      // `notifyFoldersChanged()` 通知了夹、组快照却停在旧的——`service.groups` /
      // `groupIdOfFolder` 要重启才更新。跨根时目标不是活动上下文，那次发布已由
      // `_withTargetFavoriteStore` 的 finally 完成，这里不重复发。
      // 临时目标窗口内即使为 true 也是 no-op：`_publishSnapshot()` 自身对
      // `_temporaryTargetDepth > 0` 早退。
      publishSnapshot: targetIsOpen,
      synchronizeManager: targetIsOpen,
    );
    try {
      onStage?.call(LocalFavoriteGroupJournalPhase.committed);
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
          '导入已提交，完成观察回调失败：${journal.opId} ${error.runtimeType}');
    }
  }

  static String? _transferredInputDirectoryForTesting;

  @visibleForTesting
  static void debugSetTransferredImportDirectoryForTesting(String? directory) {
    _transferredInputDirectoryForTesting =
        directory == null ? null : p.normalize(p.absolute(directory));
  }

  String _allowedTransferredInputDirectory(String directory) {
    final normalized = p.normalize(p.absolute(directory));
    final production = p.normalize(p.absolute(
      p.join(App.dataPath, 'user_data_import'),
    ));
    if (normalized != production &&
        normalized != _transferredInputDirectoryForTesting) {
      throw const LocalFavoriteGroupBindingException('导入清理引用不属于本应用专用输入目录');
    }
    return normalized;
  }

  Future<String?> _validatedTransferredInputDirectory(
    String? directory, {
    required String opId,
    required String root,
    required String legacyPath,
    required String databaseDigest,
    required String groupsDigest,
  }) async {
    if (directory == null) return null;
    final normalized = _allowedTransferredInputDirectory(directory);
    final store = FavoriteGroupsImportInputStore(normalized);
    final inputs = await store.read(
      opId,
      expectedTargetRootPath: root,
      expectedTargetLegacyDatabasePath: legacyPath,
    );
    if (inputs == null ||
        inputs.legacyDatabaseSha256 != databaseDigest ||
        inputs.groupsSnapshotSha256 != groupsDigest) {
      throw LocalFavoriteGroupJournalException(
        '移交的输入目录不含同op、同目标与同摘要的完整副本',
        opId: opId,
      );
    }
    return normalized;
  }

  // ---------------------------------------------------------------------------
  // 内部：队列 / 就绪 / 恢复
  // ---------------------------------------------------------------------------

  LocalFavoriteGroupsStore _requireStore() {
    final store = _store;
    if (store == null) {
      throw LocalFavoriteGroupUnavailableException(
          _restrictionReason ?? '收藏分组暂不可用，请重试');
    }
    return store;
  }

  void _requireReadyForWrite({String? resumeOpId}) {
    if (!isReady) {
      throw const LocalFavoriteGroupUnavailableException('收藏数据源尚未就绪');
    }
    if (_disposed) {
      throw const LocalFavoriteGroupUnavailableException('收藏分组服务已关闭');
    }
    if (_frozen) {
      throw const LocalFavoriteGroupBusyException('正在切换数据源，请稍后重试');
    }
    if (_pendingOps.isNotEmpty &&
        !(resumeOpId != null &&
            _pendingOps.length == 1 &&
            _pendingOps.containsKey(resumeOpId))) {
      throw const LocalFavoriteGroupBusyException('有未完成的收藏夹操作正在恢复，请稍后重试');
    }
  }

  /// 所有结构写都经这条：冻结等待后，在manager队列内再次验证租约与上下文。
  Future<T> _runStructural<T>(
    Future<T> Function(LocalFavoritesManager) action, {
    String? resumeOpId,
    String? resumeKind,
  }) async {
    if (!isReady) await ensureReady();
    final manager = LocalFavoritesManager();
    if (!manager.isStorageReady) {
      await manager.init();
    }
    final unfreeze = _unfreezeCompleter;
    if (unfreeze != null) await unfreeze.future;
    final managerGeneration = manager.contextGeneration;
    try {
      return await manager.runExclusive(() async {
        if (_frozen) {
          throw const LocalFavoriteGroupBusyException('正在切换数据源，请稍后重试');
        }
        if (!manager.isStorageReady ||
            manager.contextGeneration != managerGeneration) {
          throw const LocalFavoriteGroupUnavailableException('收藏数据源已变化，请重试');
        }
        if (_pendingOps.isNotEmpty) {
          final ownPending = resumeOpId != null &&
              _pendingOps.length == 1 &&
              _pendingOps.containsKey(resumeOpId);
          final pending = ownPending ? _pendingOps[resumeOpId] : null;
          final context = _context;
          final store = _store;
          if (!ownPending ||
              (resumeKind != null && pending!.kind != resumeKind) ||
              context == null ||
              store == null ||
              p.normalize(p.absolute(pending!.sidecarPath)) !=
                  p.normalize(p.absolute(store.databasePath)) ||
              !_sameRootsAs(pending.rootPaths, context.rootPaths)) {
            throw const LocalFavoriteGroupBusyException('有未完成的收藏夹操作正在恢复，请稍后重试');
          }
        }
        return action(manager);
      });
    } catch (_) {
      // durable prepare 之后的失败（gate 抛错、物理提交失败）必须让 UI 看到
      // “受限 + 有新夹待恢复”，否则 `isRestricted` 会停在操作前的 false，
      // 界面既不知道要挡住结构写，也不知道重启会继续完成。发布在队列**之外**
      // （runExclusive 已结算），只读快照、不重排队列、不触发恢复、不吞原错误。
      _publishDurableFailureRestriction();
      rethrow;
    }
  }

  /// durable committed 后的固定尾部；observer/cleanup 失败不得撤销提交成功。
  Future<void> _afterCommitted(
    LocalFavoritesManager manager,
    String opId, {
    String? folderName,
    bool publishSnapshot = true,
    bool synchronizeManager = true,
  }) async {
    if (folderName != null) _pendingFolderNames.remove(folderName);
    final storeForNames = _store;
    if (storeForNames != null) {
      try {
        final journalForNames = await storeForNames.findJournal(opId);
        if (journalForNames != null) {
          _pendingFolderNames.removeAll(_folderNamesOfJournal(journalForNames));
        }
      } catch (_) {}
    }
    if (publishSnapshot) _publishSnapshot();
    if (synchronizeManager) {
      try {
        manager.notifyFoldersChanged();
        await manager.synchronizeCoverOwnersNow();
      } catch (error) {
        LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
            '已提交操作的收藏通知/属主同步待重试：$opId ${error.runtimeType}');
      }
      try {
        await _hitCommitWindow(opId, LocalFavoriteCommitWindow.ownerSynced);
      } catch (error) {
        LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
            'ownerSynced观察钩子失败，不影响已提交操作：$opId ${error.runtimeType}');
      }
    }

    final store = _store;
    if (store == null) return;
    try {
      final journal = await store.findJournal(opId);
      if (journal == null ||
          journal.phase != LocalFavoriteGroupJournalPhase.committed) {
        throw LocalFavoriteGroupJournalException(
          '终态清理要求已提交journal：$opId',
          opId: opId,
          retryable: true,
        );
      }
      final previousPending = _pendingOps.remove(opId);
      if (previousPending != null) {
        _terminalCleanupOps[opId] = previousPending;
      }
      await store.finalizeJournal(opId);
      await _cleanupCommittedArtifacts(journal);
      await _removePendingIndexEntry(opId);
      if (publishSnapshot) _publishSnapshot();
      try {
        await _hitCommitWindow(opId, LocalFavoriteCommitWindow.terminalCleaned);
      } catch (error) {
        LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
            'terminalCleaned观察钩子失败，不影响已提交操作：$opId ${error.runtimeType}');
      }
    } catch (error) {
      final existing = _pendingOps[opId] ?? _terminalCleanupOps[opId];
      _terminalCleanupOps[opId] = existing ??
          LocalFavoritePendingContext(
            opId: opId,
            kind: '',
            sidecarPath: store.databasePath,
            rootPaths: _context?.rootPaths ?? const [],
            recordedAtMillis: DateTime.now().millisecondsSinceEpoch,
          );
      LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
          '已提交操作的终态清理待重试：$opId ${error.runtimeType}');
    }
  }

  Future<void> _cleanupCommittedArtifacts(
      LocalFavoriteGroupJournalEntry journal) async {
    if (journal.kind == localFavoriteGroupJournalKindCopyFolder) {
      final spillPath = _spillPath(journal.opId);
      if (await File(spillPath).exists()) await File(spillPath).delete();
      if (await File(spillPath).exists()) {
        throw FileSystemException('复制spill清理未完成', spillPath);
      }
    }
    if (journal.kind == localFavoriteGroupJournalKindImportPackage) {
      final evidence = journal.input.isNotEmpty
          ? journal.input
          : journal.receipt ?? const <String, Object?>{};
      final transferred = evidence['transferred_input_directory']?.toString();
      if (transferred != null) {
        if (evidence['transferred_input_validated'] != true) {
          throw LocalFavoriteGroupJournalException(
            '移交输入清理缺少已验证的durable身份引用',
            opId: journal.opId,
          );
        }
        final directory = _allowedTransferredInputDirectory(transferred);
        final transferStore = FavoriteGroupsImportInputStore(directory);
        final paths = [
          transferStore.inputPath(journal.opId),
          transferStore.legacyCopyPath(journal.opId),
          transferStore.groupsCopyPath(journal.opId),
        ];
        for (final path in paths) {
          final type = await FileSystemEntity.type(path, followLinks: false);
          if (type != FileSystemEntityType.notFound &&
              type != FileSystemEntityType.file) {
            throw FileSystemException('移交输入清理对象不是普通文件', path);
          }
        }
        // 完整副本再次核验；部分已删时使用prepare已持久化的清理所有权。
        if (await File(paths[0]).exists() &&
            await File(paths[1]).exists() &&
            await File(paths[2]).exists()) {
          await _validatedTransferredInputDirectory(
            directory,
            opId: journal.opId,
            root: evidence['target_root']!.toString(),
            legacyPath: evidence['target_legacy_db']!.toString(),
            databaseDigest: evidence['legacy_sha256']!.toString(),
            groupsDigest: evidence['groups_sha256']!.toString(),
          );
        }
        await transferStore.discard(journal.opId);
      }
      final inputs = FavoriteGroupsImportInputStore(
          p.join(_contextDirectory, 'favorite_group_imports'));
      await inputs.discard(journal.opId);
      for (final path in [
        inputs.inputPath(journal.opId),
        inputs.legacyCopyPath(journal.opId),
        inputs.groupsCopyPath(journal.opId),
      ]) {
        if (await File(path).exists()) {
          throw FileSystemException('导入输入副本清理未完成', path);
        }
      }
    }
  }

  Future<void> _emitAndSync(LocalFavoritesManager manager) async {
    _publishSnapshot();
    manager.notifyFoldersChanged();
    await manager.synchronizeCoverOwnersNow();
  }

  Future<void> _prepare(
    LocalFavoriteGroupsStore store,
    String opId,
    String kind,
    Map<String, Object?> input, {
    String? legacySnapshotJson,
    String? hideFolderName,
    Iterable<String> hideFolderNames = const [],
    void Function()? beforeDurablePrepare,
    void Function()? onDurableOwnership,
  }) async {
    await _recordPendingIndex(opId, kind);
    try {
      beforeDurablePrepare?.call();
      await store.prepareJournal(
        opId: opId,
        kind: kind,
        input: input,
        legacySnapshotJson: legacySnapshotJson,
      );
    } catch (_) {
      try {
        if (await store.findJournal(opId) == null) {
          await _removePendingIndexEntry(opId);
        }
      } catch (_) {
        // Keep the durable index when absence of the journal cannot be confirmed.
      }
      rethrow;
    }
    _journalInputs[opId] = Map<String, Object?>.unmodifiable(input);
    if (hideFolderName != null) _pendingFolderNames.add(hideFolderName);
    _pendingFolderNames.addAll(hideFolderNames);
    onDurableOwnership?.call();
    await _hitCommitWindow(opId, LocalFavoriteCommitWindow.preparePersisted);
  }

  Future<void> _runGate(
      String opId, LocalFavoriteGroupJournalPhase phase) async {
    final gate = _operationGate;
    if (gate == null) return;
    await gate(opId, phase);
  }

  Future<void> _hitCommitWindow(
    String opId,
    LocalFavoriteCommitWindow window, {
    String? rootKey,
  }) async {
    final hook = _commitWindowHook;
    if (hook == null) return;
    await hook(opId, window, rootKey: rootKey);
  }

  Future<void> _markLegacyAppliedIfNeeded(
    LocalFavoriteGroupsStore store,
    LocalFavoriteGroupJournalEntry entry, {
    required Map<String, Object?> receipt,
    String? rootKey,
  }) async {
    if (entry.phase.rank >= LocalFavoriteGroupJournalPhase.legacyApplied.rank) {
      return;
    }
    await store.advanceJournal(
      entry.opId,
      LocalFavoriteGroupJournalPhase.legacyApplied,
      receipt: receipt,
    );
    await _hitCommitWindow(
      entry.opId,
      LocalFavoriteCommitWindow.legacyApplied,
      rootKey: rootKey,
    );
  }

  Future<void> _recordPendingIndex(String opId, String kind) async {
    final store = _store;
    final context = _context;
    if (store == null || context == null) {
      throw const LocalFavoriteGroupUnavailableException(
          '收藏分组上下文尚未就绪，无法记录恢复索引');
    }
    final entry = LocalFavoritePendingContext(
      opId: opId,
      kind: kind,
      sidecarPath: store.databasePath,
      rootPaths: context.rootPaths,
      recordedAtMillis: DateTime.now().millisecondsSinceEpoch,
    );
    final index = _pendingIndexFor(_contextDirectory);
    await index.upsert(entry);
    _pendingOps[opId] = entry;
  }

  Future<void> _removePendingIndexEntry(String opId) async {
    final index = _pendingIndexFor(_contextDirectory);
    await index.remove(opId);
    _pendingOps.remove(opId);
    _terminalCleanupOps.remove(opId);
    _journalInputs.remove(opId);
  }

  /// 按 durable index 和所有 journal 重建恢复/终态清理队列。
  Future<void> _loadPending() async {
    final store = _store;
    if (store == null) return;
    final index = _pendingIndexFor(_contextDirectory);
    final indexedEntries = await index.read();
    final storePath = p.normalize(p.absolute(store.databasePath));
    final indexedById = <String, LocalFavoritePendingContext>{
      for (final entry in indexedEntries)
        if (p.normalize(p.absolute(entry.sidecarPath)) == storePath)
          entry.opId: entry,
    };
    final journals = await store.listJournals();
    final journalIds = <String>{for (final entry in journals) entry.opId};
    _pendingOps.clear();
    _terminalCleanupOps.clear();
    _journalInputs.clear();
    _pendingFolderNames.clear();

    for (final journal in journals) {
      final indexed = indexedById[journal.opId];
      if (journal.phase == LocalFavoriteGroupJournalPhase.committed) {
        final artifactsRemain = await _hasTerminalArtifacts(journal);
        if (indexed != null ||
            journal.legacySnapshotJson != null ||
            journal.inputJson != '{}' ||
            artifactsRemain) {
          _terminalCleanupOps[journal.opId] = indexed ??
              LocalFavoritePendingContext(
                opId: journal.opId,
                kind: journal.kind,
                sidecarPath: store.databasePath,
                rootPaths: _context?.rootPaths ?? const [],
                recordedAtMillis: journal.updatedAtMillis,
              );
        }
        continue;
      }

      final pendingContext = indexed ??
          LocalFavoritePendingContext(
            opId: journal.opId,
            kind: journal.kind,
            sidecarPath: store.databasePath,
            rootPaths: const [],
            recordedAtMillis: journal.createdAtMillis,
          );
      _pendingOps[journal.opId] = pendingContext;
      _journalInputs[journal.opId] = journal.input;
      _pendingFolderNames.addAll(_folderNamesOfJournal(journal));
      if (indexed == null) {
        _restrictionReason = 'journal ${journal.opId} 缺少匹配的待恢复上下文索引';
      }
    }

    for (final entry in indexedById.values) {
      if (!journalIds.contains(entry.opId)) {
        await index.remove(entry.opId);
      }
    }
  }

  Future<bool> _hasTerminalArtifacts(
      LocalFavoriteGroupJournalEntry journal) async {
    if (journal.kind == localFavoriteGroupJournalKindCopyFolder &&
        await File(_spillPath(journal.opId)).exists()) {
      return true;
    }
    if (journal.kind == localFavoriteGroupJournalKindImportPackage) {
      final inputs = FavoriteGroupsImportInputStore(
          p.join(_contextDirectory, 'favorite_group_imports'));
      if (await File(inputs.inputPath(journal.opId)).exists() ||
          await File(inputs.legacyCopyPath(journal.opId)).exists() ||
          await File(inputs.groupsCopyPath(journal.opId)).exists()) {
        return true;
      }
    }
    return false;
  }

  List<String> _folderNamesOfJournal(LocalFavoriteGroupJournalEntry entry) {
    final input = entry.input;
    final singleFolder = switch (entry.kind) {
      localFavoriteGroupJournalKindCreateGroup => input['folder']?.toString(),
      localFavoriteGroupJournalKindCopyFolder =>
        input['target_folder']?.toString(),
      localFavoriteGroupJournalKindRenameFolder => input['to']?.toString(),
      localFavoriteGroupJournalKindDeleteFolder => input['folder']?.toString(),
      _ => null,
    };
    if (singleFolder != null && singleFolder.isNotEmpty) return [singleFolder];
    if (entry.kind == localFavoriteGroupJournalKindImportPackage) {
      return _stringListOf(input['new_folders']);
    }
    return const [];
  }

  Future<void> _recoverPendingOperations(
    LocalFavoriteGroupsStore store, {
    required String phase,
  }) async {
    await _loadPending();
    final manager = LocalFavoritesManager();
    for (final opId in List<String>.of(_terminalCleanupOps.keys)) {
      try {
        final journal = await store.findJournal(opId);
        if (journal == null) {
          await _removePendingIndexEntry(opId);
          continue;
        }
        if (journal.phase == LocalFavoriteGroupJournalPhase.committed) {
          await _afterCommitted(manager, opId);
        }
      } catch (error) {
        LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
            '已提交journal终态清理仍待重试（$phase）：$opId ${error.runtimeType}');
      }
    }
    if (_pendingOps.isEmpty) {
      if (_restrictionReason == '收藏分组暂不可用，请重试') {
        _restrictionReason = null;
      }
      return;
    }
    final pending = await store.listPendingJournals();
    for (final entry in pending) {
      try {
        final pendingContext = _pendingOps[entry.opId];
        final context = _context;
        if (pendingContext == null ||
            pendingContext.rootPaths.isEmpty ||
            context == null ||
            p.normalize(p.absolute(pendingContext.sidecarPath)) !=
                p.normalize(p.absolute(store.databasePath)) ||
            !_sameRootsAs(pendingContext.rootPaths, context.rootPaths)) {
          throw LocalFavoriteGroupUnavailableException(
            '恢复journal缺少匹配的sidecar/root上下文',
            opId: entry.opId,
          );
        }
        await _recoverOne(store, entry, manager);
      } catch (error) {
        _restrictionReason = error is LocalFavoriteGroupException
            ? error.message
            : '收藏夹操作恢复失败，请重试';
        LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
            '恢复 ${entry.opId} 未完成（$phase），保持受限：${error.runtimeType}');
      }
    }
    if (_pendingOps.isEmpty) {
      _restrictionReason = null;
    }
    _publishSnapshot();
  }

  Future<void> _recoverOne(
    LocalFavoriteGroupsStore store,
    LocalFavoriteGroupJournalEntry entry,
    LocalFavoritesManager manager,
  ) async {
    // 恢复只要求**句柄已打开**：pre-schema 阶段表结构还是 prepare 时的样子，正是
    // 我们想看的证据；`isStorageReady` 为 false 不代表句柄不可用。
    if (!manager.hasOpenHandles) {
      throw const LocalFavoriteGroupUnavailableException('收藏数据源尚未打开，暂不能恢复');
    }
    final kind = entry.kind;
    if (kind == localFavoriteGroupJournalKindCopyFolder) {
      await _recoverCopy(store, entry, manager);
      return;
    }
    if (kind == localFavoriteGroupJournalKindImportPackage) {
      await _recoverImport(store, entry, manager);
      return;
    }
    await _recoverFolderStructure(store, entry, manager);
  }

  Future<void> _recoverFolderStructure(
    LocalFavoriteGroupsStore store,
    LocalFavoriteGroupJournalEntry entry,
    LocalFavoritesManager manager,
  ) async {
    final input = entry.input;
    final op = input['op']?.toString() ?? '';
    switch (op) {
      case 'create_folder':
        final folder = input['folder']?.toString() ?? '';
        final rootKey = input['root_key']?.toString() ?? '';
        final groupId =
            input['group_id']?.toString() ?? localFavoriteDefaultGroupId;
        final rootIndex = _rootIndexForKey(manager, rootKey);
        if (folder.isEmpty || rootIndex == null) {
          throw LocalFavoriteGroupJournalException('恢复信息不完整', opId: entry.opId);
        }
        final exists = manager.legacyHasFolderAt(rootIndex, folder);
        if (!exists) {
          if (entry.phase != LocalFavoriteGroupJournalPhase.prepared) {
            throw LocalFavoriteGroupJournalException(
              '新建夹已记录物理提交但目标表缺失：$folder',
              opId: entry.opId,
              retryable: true,
            );
          }
          // 旧版本（<= v1.16.0）在写 prepared 之后才被 SQLite 的 NOCASE 名称
          // 冲突拒绝，留下永远重放不成功的记录。此时放弃该条创建：不建表、
          // 不改绑定、保留已有的同名对象；收尾 journal 以解除写受限。
          if (manager.legacyTableNameTakenAt(rootIndex, folder)) {
            await _abandonConflictingStructureOp(
              store,
              entry,
              manager,
              reason: '新建夹目标名已被占用：$folder',
            );
            return;
          }
          manager.legacyCreateFolderAt(rootIndex, folder);
          await _hitCommitWindow(
            entry.opId,
            LocalFavoriteCommitWindow.physicalCommitted,
            rootKey: rootKey,
          );
        }
        await _markLegacyAppliedIfNeeded(
          store,
          entry,
          receipt: {'root_key': rootKey},
          rootKey: rootKey,
        );
        await store.runInTransaction((tx) {
          tx.bindFolder(
            storageRootKey: rootKey,
            folderName: folder,
            groupId: groupId,
            evidence: 'recovered',
          );
          tx.advanceJournal(
              entry.opId, LocalFavoriteGroupJournalPhase.metadataCommitted);
          tx.advanceJournal(
              entry.opId, LocalFavoriteGroupJournalPhase.committed,
              receipt: {'folder': folder, 'result': 'recovered'});
          return null;
        });
        await _hitCommitWindow(
            entry.opId, LocalFavoriteCommitWindow.metadataCommitted);
        await _afterCommitted(manager, entry.opId, folderName: folder);
        return;

      case 'rename_folder':
        final from = input['from']?.toString() ?? '';
        final to = input['to']?.toString() ?? '';
        final rootKeys = _stringListOf(input['roots']);
        if (from.isEmpty || to.isEmpty || rootKeys.isEmpty) {
          throw LocalFavoriteGroupJournalException('恢复信息不完整', opId: entry.opId);
        }
        final evidence = _pendingEvidence[entry.opId] ?? const {};
        // 旧版本（<= v1.16.0）在写 prepared 之后才被 SQLite 的 NOCASE 名称冲突
        // 拒绝；同一 op 再恢复会再次撞名并永久受限。若冲突仍在、且还没有任何
        // root 真正改过名，放弃该条旧记录：保留现有的两张表，不猜归属、不把
        // 目标名 bind 给任何组，只收尾 journal 并解除受限。
        if (entry.phase == LocalFavoriteGroupJournalPhase.prepared) {
          var hasCompletedRename = false;
          var targetTaken = false;
          for (final rootKey in rootKeys) {
            final index = _rootIndexForKey(manager, rootKey);
            if (index == null) continue;
            final hasFrom = evidence['$rootKey|from'] as bool? ??
                manager.legacyHasFolderAt(index, from);
            final hasTo = evidence['$rootKey|to'] as bool? ??
                manager.legacyHasFolderAt(index, to);
            if (!hasFrom && hasTo) hasCompletedRename = true;
            if (hasFrom &&
                !hasTo &&
                manager.legacyTableNameTakenAt(index, to)) {
              targetTaken = true;
            }
          }
          if (targetTaken && !hasCompletedRename) {
            await _abandonConflictingStructureOp(
              store,
              entry,
              manager,
              reason: '重命名目标名已被占用：$from → $to',
            );
            return;
          }
        }
        for (final rootKey in rootKeys) {
          final index = _rootIndexForKey(manager, rootKey);
          if (index == null) {
            throw LocalFavoriteGroupUnavailableException(
              '重命名恢复所需物理根不可用：$rootKey',
              opId: entry.opId,
            );
          }
          final hasFrom = evidence['$rootKey|from'] as bool? ??
              manager.legacyHasFolderAt(index, from);
          final hasTo = evidence['$rootKey|to'] as bool? ??
              manager.legacyHasFolderAt(index, to);
          if (hasFrom == hasTo) {
            throw LocalFavoriteGroupJournalException(
              hasFrom
                  ? '收藏夹重命名中断，且新旧两名同时存在，请手动确认后再重试'
                  : '收藏夹重命名中断，且新旧两名均不存在，请手动确认后再重试',
              opId: entry.opId,
              retryable: true,
            );
          }
          if (hasFrom) {
            manager.legacyRenameFolderAt(index, from, to);
            await _hitCommitWindow(
              entry.opId,
              LocalFavoriteCommitWindow.physicalCommitted,
              rootKey: rootKey,
            );
          }
        }
        await _markLegacyAppliedIfNeeded(
          store,
          entry,
          receipt: {'roots': rootKeys},
        );
        final bindings = store.listBindings();
        await store.runInTransaction((tx) {
          for (final rootKey in rootKeys) {
            final binding = bindings
                .where((item) =>
                    item.storageRootKey == rootKey && item.folderName == from)
                .toList();
            if (binding.isEmpty) continue;
            final previous = binding.first;
            tx.unbindFolder(storageRootKey: rootKey, folderName: from);
            tx.bindFolder(
              storageRootKey: rootKey,
              folderName: to,
              groupId: previous.groupId,
              folderOrder: previous.folderOrder,
              incarnation: previous.incarnation,
              evidence: previous.evidence,
            );
          }
          tx.advanceJournal(
              entry.opId, LocalFavoriteGroupJournalPhase.metadataCommitted);
          tx.advanceJournal(
              entry.opId, LocalFavoriteGroupJournalPhase.committed,
              receipt: {'from': from, 'to': to, 'result': 'recovered'});
          return null;
        });
        await _hitCommitWindow(
            entry.opId, LocalFavoriteCommitWindow.metadataCommitted);
        await _afterCommitted(manager, entry.opId, folderName: to);
        return;

      case 'delete_folder':
        final folder = input['folder']?.toString() ?? '';
        final rootKeys = _stringListOf(input['roots']);
        final evidence = _pendingEvidence[entry.opId] ?? const {};
        if (folder.isEmpty || rootKeys.isEmpty) {
          throw LocalFavoriteGroupJournalException('恢复信息不完整', opId: entry.opId);
        }
        for (final rootKey in rootKeys) {
          final index = _rootIndexForKey(manager, rootKey);
          if (index == null) {
            throw LocalFavoriteGroupUnavailableException(
              '删除恢复所需物理根不可用：$rootKey',
              opId: entry.opId,
            );
          }
          final existed = evidence['$rootKey|exists'] as bool? ??
              manager.legacyHasFolderAt(index, folder);
          if (existed && manager.legacyHasFolderAt(index, folder)) {
            manager.legacyDropFolderAt(index, folder);
            await _hitCommitWindow(
              entry.opId,
              LocalFavoriteCommitWindow.physicalCommitted,
              rootKey: rootKey,
            );
          }
        }
        await _markLegacyAppliedIfNeeded(
          store,
          entry,
          receipt: {'roots': rootKeys},
        );
        await store.runInTransaction((tx) {
          for (final rootKey in rootKeys) {
            tx.unbindFolder(storageRootKey: rootKey, folderName: folder);
          }
          tx.advanceJournal(
              entry.opId, LocalFavoriteGroupJournalPhase.metadataCommitted);
          tx.advanceJournal(
              entry.opId, LocalFavoriteGroupJournalPhase.committed,
              receipt: {'folder': folder, 'result': 'recovered'});
          return null;
        });
        await _hitCommitWindow(
            entry.opId, LocalFavoriteCommitWindow.metadataCommitted);
        await _afterCommitted(manager, entry.opId, folderName: folder);
        return;

      default:
        throw LocalFavoriteGroupJournalException(
          '未知的收藏夹操作类型，无法自动恢复：${entry.kind}',
          opId: entry.opId,
        );
    }
  }

  /// 旧版本遗留的名称冲突恢复：该 op 在 SQLite 拒绝时已写入 prepared，之后每次
  /// 恢复都会在同一冲突上失败，导致结构写永久受限。确认冲突且没有任何物理
  /// 改写后放弃该 op：保留既有表/条目/绑定，不创建或绑定新名；只把 journal
  /// 推到 committed 并走正常终态清理，使服务解除受限。
  Future<void> _abandonConflictingStructureOp(
    LocalFavoriteGroupsStore store,
    LocalFavoriteGroupJournalEntry entry,
    LocalFavoritesManager manager, {
    required String reason,
  }) async {
    await store.runInTransaction((tx) {
      tx.advanceJournal(
        entry.opId,
        LocalFavoriteGroupJournalPhase.metadataCommitted,
        receipt: {'result': 'abandoned', 'reason': reason},
      );
      tx.advanceJournal(
        entry.opId,
        LocalFavoriteGroupJournalPhase.committed,
        receipt: {'result': 'abandoned', 'reason': reason},
      );
      return null;
    });
    LogManager.addLog(
      LogLevel.warning,
      'FavoriteGroup',
      '放弃旧版遗留的冲突结构操作并解除写锁（保留既有数据）：'
          '${entry.opId} $reason',
    );
    await _afterCommitted(manager, entry.opId);
  }

  Future<void> _recoverCopy(
    LocalFavoriteGroupsStore store,
    LocalFavoriteGroupJournalEntry entry,
    LocalFavoritesManager manager,
  ) async {
    final input = entry.input;
    final targetFolder = input['target_folder']?.toString() ?? '';
    final sourceFolder = input['source_folder']?.toString() ?? '';
    final rootKey = input['root_key']?.toString() ?? '';
    final groupId = input['target_group_id']?.toString() ?? '';
    final rowCount = _asInt(input['rows']);
    final digest = input['digest']?.toString() ?? '';
    final spillPath = input['spill_path']?.toString() ?? '';
    final expectedSpillPath = _spillPath(entry.opId);
    final rootIndex = _rootIndexForKey(manager, rootKey);
    if (entry.kind != localFavoriteGroupJournalKindCopyFolder ||
        input['op'] != 'copy_folder' ||
        targetFolder.isEmpty ||
        sourceFolder.isEmpty ||
        groupId.isEmpty ||
        rowCount <= 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest) ||
        p.normalize(p.absolute(spillPath)) !=
            p.normalize(p.absolute(expectedSpillPath))) {
      throw LocalFavoriteGroupJournalException(
        '复制恢复输入不完整或与op不匹配',
        opId: entry.opId,
      );
    }
    if (rootIndex == null) {
      throw LocalFavoriteGroupUnavailableException(
        '复制恢复所需物理根不可用：$rootKey',
        opId: entry.opId,
      );
    }
    final targetDatabase =
        p.join(manager.legacyRoots[rootIndex].path, 'local_favorite.db');
    final targetExists = manager.legacyHasFolderAt(rootIndex, targetFolder);
    if (targetExists) {
      final actual = await spillLocalFavoriteFolderRows(
        sources: [
          LocalFavoriteRowSource(
            databasePath: targetDatabase,
            tableName: targetFolder,
            storageRootKey: rootKey,
            isPrimaryRoot: true,
          ),
        ],
        outputPath: null,
      );
      if (actual.uniqueRowCount != rowCount || actual.digest != digest) {
        throw LocalFavoriteGroupJournalException(
          '复制目标SQLite内容摘要与prepare输入不一致，请手动确认',
          opId: entry.opId,
          retryable: true,
        );
      }
    } else {
      if (entry.phase.rank >=
          LocalFavoriteGroupJournalPhase.legacyApplied.rank) {
        throw LocalFavoriteGroupJournalException(
          '复制已记录物理提交但目标夹缺失：$targetFolder',
          opId: entry.opId,
          retryable: true,
        );
      }
      final spill = await validateLocalFavoriteSpill(spillPath);
      if (spill.rows != rowCount || spill.digest != digest) {
        throw LocalFavoriteGroupJournalException(
          '复制spill与prepare摘要不一致，请手动确认',
          opId: entry.opId,
          retryable: true,
        );
      }
      final applied = await applyLocalFavoriteRows(
        databasePath: targetDatabase,
        folderName: targetFolder,
        spillPath: spillPath,
        replaceExisting: true,
        keepSpill: true,
      );
      if (applied.insertedRows != rowCount || applied.digest != digest) {
        throw LocalFavoriteGroupJournalException(
          '恢复复制后的SQLite内容与prepare摘要不一致',
          opId: entry.opId,
          retryable: true,
        );
      }
      await _hitCommitWindow(
        entry.opId,
        LocalFavoriteCommitWindow.physicalCommitted,
        rootKey: rootKey,
      );
    }
    await _markLegacyAppliedIfNeeded(
      store,
      entry,
      receipt: {
        'target_folder': targetFolder,
        'rows': rowCount,
        'group_id': groupId,
        'source_folder': sourceFolder,
        'root_key': rootKey,
      },
      rootKey: rootKey,
    );

    final finalReceipt = <String, Object?>{
      'target_folder': targetFolder,
      'rows': rowCount,
      'group_id': groupId,
      'source_folder': sourceFolder,
      'root_key': rootKey,
      'result': 'recovered',
    };
    if (entry.phase.rank <
        LocalFavoriteGroupJournalPhase.metadataCommitted.rank) {
      await store.runInTransaction((tx) {
        tx.bindFolder(
          storageRootKey: rootKey,
          folderName: targetFolder,
          groupId: groupId,
          evidence: 'copied',
        );
        tx.advanceJournal(
          entry.opId,
          LocalFavoriteGroupJournalPhase.metadataCommitted,
          receipt: finalReceipt,
        );
        tx.advanceJournal(
          entry.opId,
          LocalFavoriteGroupJournalPhase.committed,
          receipt: finalReceipt,
        );
        return null;
      });
      await _hitCommitWindow(
          entry.opId, LocalFavoriteCommitWindow.metadataCommitted);
    } else {
      final binding = store.listBindings().where((item) =>
          item.storageRootKey == rootKey && item.folderName == targetFolder);
      if (binding.isEmpty || binding.first.groupId != groupId) {
        throw LocalFavoriteGroupJournalException(
          'metadataCommitted复制的binding与receipt不一致',
          opId: entry.opId,
        );
      }
      await store.advanceJournal(
        entry.opId,
        LocalFavoriteGroupJournalPhase.committed,
        receipt: finalReceipt,
      );
    }
    await _afterCommitted(manager, entry.opId, folderName: targetFolder);
  }

  Future<void> _recoverImport(
    LocalFavoriteGroupsStore store,
    LocalFavoriteGroupJournalEntry entry,
    LocalFavoritesManager manager,
  ) async {
    final root = Directory(App.dataPath).absolute.path;
    final legacyPath = p.join(root, 'local_favorite.db');
    final inputs = await FavoriteGroupsImportInputStore(
            p.join(_contextDirectory, 'favorite_group_imports'))
        .read(
      entry.opId,
      expectedTargetRootPath: root,
      expectedTargetLegacyDatabasePath: legacyPath,
    );
    if (inputs == null ||
        inputs.packageLegacyBytes == null ||
        inputs.legacyDatabaseSha256 == null ||
        inputs.groupsSnapshotSha256 == null) {
      throw LocalFavoriteGroupJournalException(
        '导入操作缺少已保存且可验证的输入，无法安全恢复',
        opId: entry.opId,
      );
    }
    _validateImportJournalInputs(
      entry,
      inputs,
      store,
      databaseDigest: inputs.legacyDatabaseSha256!,
      groupsDigest: inputs.groupsSnapshotSha256!,
    );
    _pendingFolderNames.addAll(_folderNamesOfJournal(entry));
    await _continueImport(store, entry, inputs, manager);
  }

  /// 与 manager 的可见夹/根清单收敛：只对本次成功打开的根清理缺失 binding，
  /// 休眠根不动；无 binding 的夹按默认组解释（不写库）。
  Future<void> _reconcileWithManager({required List<String> openRoots}) async {
    final store = _store;
    final context = _context;
    if (store == null || context == null) return;
    final manager = LocalFavoritesManager();
    if (manager.isStorageReady) {
      final perRoot = <String, List<String>>{};
      for (final root in manager.openedLegacyRoots) {
        perRoot[root.storageRootKey] = manager.legacyFolderNamesAt(root.index);
      }
      await store.runInTransaction((tx) {
        for (final entry in perRoot.entries) {
          tx.pruneMissingBindings(
            storageRootKey: entry.key,
            existingFolderNames: entry.value,
          );
        }
        return null;
      });
    }
    _context = LocalFavoriteGroupContext(
      sidecarPath: context.sidecarPath,
      rootPaths: [
        for (final root in openRoots) Directory(root).absolute.path,
      ],
      generation: context.generation,
      originId: context.originId,
    );
  }

  void _publishSnapshot() {
    // 切根窗口与“临时目标 store”窗口都不发布聚合快照：后者期间 `_store/_context`
    // 指向的是导出/导入目标的 sidecar，发出去会让 UI 把目标根当成当前上下文。
    if (_suspendRootSwitchPublication || _temporaryTargetDepth > 0) return;
    final store = _store;
    final context = _context;
    if (store == null || context == null) {
      _snapshot = LocalFavoriteGroupSnapshot.empty;
      _snapshotController.add(_snapshot);
      return;
    }
    final storeSnapshot = store.snapshot;
    if (storeSnapshot == null) {
      _publishRestricted();
      return;
    }
    final manager = LocalFavoritesManager();
    final ready = manager.isStorageReady;
    final visible = ready ? manager.visibleFolderNames : const <String>[];
    final primaryKey = context.rootKey(0);
    final primaryNames =
        ready ? manager.legacyFolderNamesAt(0) : const <String>[];

    final folders = <LocalFavoriteFolderView>[];
    final counts = <String, int>{};
    final groupFolderCounts = <String, int>{};

    for (final folder in visible) {
      // pending 新夹在恢复完成前不可见。
      if (_pendingFolderNames.contains(folder)) continue;
      final binding = storeSnapshot.bindingForFolder(primaryKey, folder) ??
          _firstSecondaryBinding(storeSnapshot, context, folder);
      final groupId = binding?.groupId ?? localFavoriteDefaultGroupId;
      final count = ready ? manager.count(folder) : 0;
      counts[folder] = count;
      groupFolderCounts[groupId] = (groupFolderCounts[groupId] ?? 0) + 1;
      folders.add(LocalFavoriteFolderView(
        folderName: folder,
        groupId: groupId,
        folderOrder: binding?.folderOrder ?? folders.length,
        isPrimaryRoot: primaryNames.contains(folder),
        count: count,
      ));
    }

    final groups = <LocalFavoriteGroupView>[
      for (final group in storeSnapshot.groups)
        LocalFavoriteGroupView(
          groupId: group.groupId,
          displayName: group.displayName,
          groupOrder: group.groupOrder,
          isDefault: group.isDefault,
          folderCount: groupFolderCounts[group.groupId] ?? 0,
        ),
    ];

    _snapshot = LocalFavoriteGroupSnapshot(
      revision: storeSnapshot.revision,
      defaultGroupId: localFavoriteDefaultGroupId,
      originId: storeSnapshot.originId,
      groups: List.unmodifiable(groups),
      folders: List.unmodifiable(folders),
      folderCounts: Map.unmodifiable(counts),
      restricted: _restrictionReason != null || _pendingOps.isNotEmpty,
    );
    _snapshotController.add(_snapshot);
  }

  LocalFavoriteGroupBinding? _firstSecondaryBinding(
    LocalFavoriteGroupsSnapshot storeSnapshot,
    LocalFavoriteGroupContext context,
    String folderName,
  ) {
    for (var index = 1; index < context.rootPaths.length; index++) {
      final binding =
          storeSnapshot.bindingForFolder(context.rootKey(index), folderName);
      if (binding != null) return binding;
    }
    return null;
  }

  void _publishRestricted() {
    _snapshot = LocalFavoriteGroupSnapshot(
      revision: _snapshot.revision,
      defaultGroupId: localFavoriteDefaultGroupId,
      originId: _context?.originId ?? '',
      groups: _snapshot.groups,
      folders: _snapshot.folders,
      folderCounts: _snapshot.folderCounts,
      restricted: true,
    );
    _snapshotController.add(_snapshot);
  }

  /// durable prepare 已落盘之后的失败出口：同步“受限”标志并发布一次快照。
  ///
  /// 为什么必须在 rethrow 前发：`isRestricted` 的真相是“pending 非空或已有明确
  /// restriction”，而 pending 是在 prepare 里登记的；如果不发快照，UI 看到的还是
  /// 操作前那份 `restricted=false` 的旧快照，于是既不挡结构写、也不知道重启后会
  /// 继续完成。这里只做只读发布：不重排队列、不自动恢复、不吞原始错误。
  void _publishDurableFailureRestriction() {
    if (_pendingOps.isEmpty && _restrictionReason == null) return;
    try {
      // 首选完整快照：它同时按 pending 过滤新夹并重算 restricted。
      _publishSnapshot();
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'FavoriteGroup',
          'durable失败后发布受限快照失败：${error.runtimeType}');
    }
    // `_publishSnapshot` 在 store/context 缺失或发布被挂起时会退化成“非受限”
    // 的空快照；这里兜底一次，保证受限状态**只会被抬起、不会被这条失败路径降级**。
    if (!_snapshot.restricted) {
      try {
        _publishRestricted();
      } catch (_) {
        // 发布通道自身失败不能覆盖原始失败。
      }
    }
  }

  // ---------------------------------------------------------------------------
  // 内部：小工具
  // ---------------------------------------------------------------------------

  String _validateFolderName(String raw) {
    final normalized = normalizeFavoriteFolderName(raw);
    if (normalized == null) {
      throw const LocalFavoriteGroupNameInvalidException('收藏夹名称非法或为空');
    }
    if (normalized.contains('"')) {
      throw const LocalFavoriteGroupNameInvalidException('收藏夹名称不能包含双引号');
    }
    return normalized;
  }

  LocalFavoriteGroup _requireGroup(
      LocalFavoriteGroupsStore store, String groupId) {
    final group = store.findGroup(groupId);
    if (group == null) {
      throw LocalFavoriteGroupNotFoundException('分组不存在：$groupId');
    }
    return group;
  }

  String _resolveGroupOrDefault(
      LocalFavoriteGroupsStore store, String? groupId) {
    final requested = groupId?.trim() ?? '';
    if (requested.isEmpty) return localFavoriteDefaultGroupId;
    return _requireGroup(store, requested).groupId;
  }

  int _creationRootIndex(
      LocalFavoritesManager manager, FavoriteFolderCreateTarget target) {
    if (target != FavoriteFolderCreateTarget.original ||
        manager.rootPaths.length < 2) {
      return 0;
    }
    if (manager.openedLegacyRoots.any((root) => root.index == 1)) return 1;
    throw const LocalFavoriteGroupUnavailableException(
        '原始收藏库尚未打开，无法在该数据源中新建收藏夹');
  }

  List<LocalFavoriteLegacyRoot> _rootsContaining(
      LocalFavoritesManager manager, String folderName) {
    final roots = <LocalFavoriteLegacyRoot>[];
    for (final root in manager.openedLegacyRoots) {
      if (manager.legacyHasFolderAt(root.index, folderName)) roots.add(root);
    }
    return roots;
  }

  int? _rootIndexForKey(LocalFavoritesManager manager, String rootKey) {
    for (final root in manager.openedLegacyRoots) {
      if (root.storageRootKey == rootKey) return root.index;
    }
    return null;
  }

  String _uniqueCopyName(Set<String> existing, String sourceFolder) {
    final occupied = {
      for (final name in existing) asciiLowerFavoriteGroupName(name),
    };
    final base = '$sourceFolder（副本）';
    if (!occupied.contains(asciiLowerFavoriteGroupName(base))) return base;
    for (var index = 2; index < 10000; index++) {
      final candidate = '$sourceFolder（副本$index）';
      if (!occupied.contains(asciiLowerFavoriteGroupName(candidate))) {
        return candidate;
      }
    }
    throw const LocalFavoriteGroupBindingException('无法生成唯一的副本名称');
  }

  String _spillPath(String opId) => p.join(
        _contextDirectory,
        'favorite_group_spill',
        '$opId.rows.jsonl',
      );

  /// 系统时钟精度不足以单独充当操作身份：Windows 上分辨率低于微秒，同一 tick 内
  /// 连发的两个请求（例如先占队列再取消）会拿到相同 id，后者会被当成前者的重试、
  /// 直接返回既有回执而绕过自己的取消检查。所以时间前缀只用于可读性，唯一性由
  /// 96 bit `Random.secure()` 后缀提供（与 `local_favorite_groups_store.dart` 的
  /// `_generateGroupOriginId` 同风格），跨重启也不会 alias。
  static final Random _opIdRandom = Random.secure();

  String _newOpId(String prefix) {
    final buffer = StringBuffer(
      'fgo_${prefix}_${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}_',
    );
    for (var i = 0; i < 24; i++) {
      buffer.write(_opIdRandom.nextInt(16).toRadixString(16));
    }
    return buffer.toString();
  }

  static bool _sameRootsAs(List<String>? a, List<String> b) {
    if (a == null || a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (favoriteGroupStorageRootKey(a[index]) !=
          favoriteGroupStorageRootKey(b[index])) {
        return false;
      }
    }
    return true;
  }

  Future<void> _settlePendingForSwitch() async {
    final store = _store;
    if (store == null) return;
    // `listPendingJournals` **不含** committed 记录，而 committed-only 的终态清理
    // 只存在于 `_terminalCleanupOps`。内存队列又可能来自更早的上下文，所以这里
    // 先从 journal 重建队列，再以"两个队列都空 且 store 无 pending"为唯一早退条件。
    await _loadPending();
    if (_pendingOps.isEmpty && _terminalCleanupOps.isEmpty) {
      final pending = await store.listPendingJournals();
      if (pending.isEmpty) return;
    }
    await _recoverPendingOperations(store, phase: 'switch');
    if (_pendingOps.isNotEmpty) {
      throw LocalFavoriteGroupBusyException(
        '仍有未完成的收藏夹操作（${_pendingOps.keys.join(', ')}），请稍后重试',
        opId: _pendingOps.keys.first,
      );
    }
  }

  Future<void> _settlePendingForClose() async {
    await LocalFavoritesManager().settleQueue();
    final store = _store;
    if (store == null) return;
    try {
      // committed-only 的终态清理同样要在关闭前 drain：它们不影响未完成语义，
      // 但不清就会把已提交记录的 artifacts 留到下次启动。关闭路径不抛错，失败
      // 只保留 journal。
      await _loadPending();
      if (_pendingOps.isEmpty && _terminalCleanupOps.isEmpty) return;
      await _recoverPendingOperations(store, phase: 'close');
    } catch (_) {
      // 关闭时恢复失败：保留 journal，下次启动继续；不在这里抛断关闭流程。
    }
  }

  Future<void> _settlePendingBeforeDestructive(String label) async {
    final store = _store;
    if (store == null) return;
    // 与 `_settlePendingForSwitch` 同理：`listPendingJournals` 排除 committed，
    // 先重建队列才能看见 committed-only 的终态清理。
    await _loadPending();
    if (_pendingOps.isEmpty && _terminalCleanupOps.isEmpty) {
      final pending = await store.listPendingJournals();
      if (pending.isEmpty) return;
    }
    await _recoverPendingOperations(store, phase: label);
    if (_pendingOps.isNotEmpty) {
      throw LocalFavoriteGroupBusyException(
        '存在未完成的收藏夹操作，$label 已取消',
        opId: _pendingOps.keys.first,
      );
    }
  }

  /// 把已验证的**不可变输入副本**在单事务里合并进目标 legacy 库。
  ///
  /// 为什么不用 `mergeSqliteDatabases(sourceBytes:)`：那版便捷包装会先往
  /// `$targetPath.__picakeep_import__` 这个**固定**临时路径写一份字节副本，再在
  /// finally 里删掉它。一旦清理失败（Windows 上句柄/杀毒/权限都可能），下一次重试
  /// 会因为“临时 SQLite 输入已存在，拒绝覆盖”而永远失败——而 §5.4.6 要求任何
  /// commit 窗口都可重试且幂等。durable import 在 prepare 阶段已经保存并逐字节
  /// 校验过 `legacy_sha256` 的输入副本，这里直接以它作为 `ATTACH` 源：
  ///
  /// - 不再产生目标库旁边的固定临时文件；
  /// - 输入只读，不随合并被改写；
  /// - 合并本身仍是单事务 + `INSERT OR REPLACE`，重复合并不产生副本。
  Future<void> _mergeIntoLegacy({
    required String targetPath,
    required String sourcePath,
    required String expectedSha256,
    required Uint8List verifiedBytes,
  }) async {
    final digest = sha256.convert(verifiedBytes).toString();
    if (digest != expectedSha256) {
      throw const LocalFavoriteGroupJournalException(
        '导入输入副本摘要与prepare记录不一致，拒绝合并',
      );
    }
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw LocalFavoriteGroupStorageException(
        'import_input_missing',
        '导入不可变输入副本缺失，无法合并：$sourcePath',
        retryable: true,
      );
    }
    try {
      await mergeSqliteDatabase(
        targetPath: targetPath,
        sourcePath: sourcePath,
      );
    } on UserDataSqliteException catch (error) {
      throw LocalFavoriteGroupStorageException(
        'import_merge_failed',
        '导入合并失败：${error.message}',
        retryable: true,
      );
    }
  }

  /// 决策“包内组 → 本机组”。
  ///
  /// **默认组名序只有一个判定点**：`targetIsFreshEmpty` 传给 T 的纯函数，由它统一
  /// 决定是否采用包内默认名/序。本服务不再另做一套判断（否则两套规则会互相覆盖）。
  FavoriteGroupsMappingPlan _decideMapping(
    LocalFavoriteGroupsStore store,
    FavoriteGroupsPortableSnapshot snapshot, {
    required bool targetHasNoFolders,
  }) {
    final storeSnapshot = store.snapshot;
    final existingMappings = <String, String>{
      for (final mapping in storeSnapshot?.mappings ?? const [])
        if (mapping.originId == snapshot.originId)
          mapping.sourceGroupId: mapping.targetGroupId,
    };
    final localGroups = <FavoriteGroupLocalEntry>[
      for (final group in storeSnapshot?.groups ?? const [])
        FavoriteGroupLocalEntry(
          groupId: group.groupId,
          displayName: group.displayName,
          groupOrder: group.groupOrder,
          isDefault: group.isDefault,
        ),
    ];
    return planFavoriteGroupMappings(
      snapshot: snapshot,
      localGroups: localGroups,
      localDefaultGroupId: localFavoriteDefaultGroupId,
      existingMappings: existingMappings,
      targetIsFreshEmpty:
          targetHasNoFolders && _isFreshEmptyTarget(storeSnapshot),
    );
  }

  /// “全新空目标”的**真实事实**：组库只有未被改过的默认组、无既有导入、无任何
  /// binding。只要有一项不成立就不是 fresh-empty，默认组名序保持本机。
  bool _isFreshEmptyTarget(LocalFavoriteGroupsSnapshot? storeSnapshot) {
    if (storeSnapshot == null) return false;
    if (storeSnapshot.mappings.isNotEmpty) return false;
    if (storeSnapshot.bindings.isNotEmpty) return false;
    final groups = storeSnapshot.groups;
    if (groups.length != 1) return false;
    final defaultGroup = groups.first;
    return defaultGroup.isDefault &&
        defaultGroup.groupId == localFavoriteDefaultGroupId &&
        defaultGroup.groupOrder == 0 &&
        defaultGroup.displayName == localFavoriteDefaultGroupName;
  }

  List<String> _readFavoriteFolderTableNames(String databasePath) {
    final file = File(databasePath);
    if (!file.existsSync()) return const [];
    final database = sqlite3.open(databasePath, mode: OpenMode.readOnly);
    try {
      return [
        for (final row in database.select(
          "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY rowid",
        ))
          if (row['name'] is String &&
              normalizeFavoriteFolderName(row['name'] as String) != null)
            row['name'] as String,
      ];
    } finally {
      database.dispose();
    }
  }

  Uint8List _encodePortableGroups({
    required String originId,
    required List<LocalFavoriteGroup> groups,
    required List<LocalFavoriteGroupBinding> bindings,
    required List<String> folderNames,
  }) {
    final snapshot = FavoriteGroupsPortableSnapshot(
      originId: originId,
      groups: [
        for (final group in groups)
          FavoriteGroupPortableEntry(
            groupId: group.groupId,
            displayName: group.displayName,
            groupOrder: group.groupOrder,
            isDefault: group.isDefault,
          ),
      ],
      folders: [
        for (final folder in folderNames)
          FavoriteFolderPortableEntry(
            folderName: folder,
            entryToken: folder,
            groupId: _groupIdForFolder(bindings, folder),
            folderOrder: _folderOrderOf(bindings, folder),
          ),
      ],
    );
    return snapshot.encode();
  }

  String _groupIdForFolder(
      List<LocalFavoriteGroupBinding> bindings, String folderName) {
    for (final binding in bindings) {
      if (binding.folderName == folderName) return binding.groupId;
    }
    return localFavoriteDefaultGroupId;
  }

  int _folderOrderOf(
      List<LocalFavoriteGroupBinding> bindings, String folderName) {
    for (final binding in bindings) {
      if (binding.folderName == folderName) return binding.folderOrder;
    }
    return 0;
  }

  Map<String, String> _stringMapOf(Object? raw) {
    if (raw is! Map) return const {};
    return {
      for (final entry in raw.entries)
        entry.key.toString(): entry.value?.toString() ?? '',
    };
  }

  List<String> _stringListOf(Object? raw) {
    if (raw is! List) return const [];
    return [for (final item in raw) item?.toString() ?? ''];
  }

  int _asInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw?.toString() ?? '') ?? 0;
  }

  Future<void> _deleteQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}
