// 收藏分组（“组”）的独立 sidecar 存储。
//
// 职责边界（重要）：
// - **只读写本文件自己的 SQLite 库**；不拼接环境根、不读取 `roots.first`、
//   不访问 `App.dataPath`。调用方必须显式给出 sidecar 绝对路径与持久化上下文。
// - **不打开 legacy `local_favorite.db`**。跨库协议（legacy 夹改名/删除/复制、
//   durable journal 的 prepare 与逐库提交）由服务层 F2 组织；本类提供原语：
//   组/绑定/映射/组序，以及 journal 的持久 phase、输入摘要、receipt 与 terminal
//   清理。
// - 一个公开方法 = 一个 sidecar 事务。跨库操作**不是**跨库原子：本类从不声称
//   “组库提交 + legacy 提交”是一个事务。
//
// 已提交快照（`snapshot`）用于同步读取；所有结构操作返回的 Future 在**持久提交
// 之后**才完成，调用方（UI / AI / REST）必须 await 后才对外报成功。

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:sqlite3/sqlite3.dart';

import 'local_favorite_group_models.dart';

/// SQLITE_BUSY / SQLITE_LOCKED / SQLITE_CONSTRAINT 的 result code，用于把
/// “暂时被占用”“并发冲突”“永久失败”分开。取自 sqlite3 C API，不依赖包内常量导出。
const int _sqliteBusy = 5;
const int _sqliteLocked = 6;
const int _sqliteConstraint = 19;

/// 组库的已提交只读快照。
///
/// 它是**不可变**的值对象：每次结构操作提交后由 store 重新发布，读取方可以把它
/// 当作一个稳定版本使用（例如同一帧内多次查询），不必担心读到半提交状态。
class LocalFavoriteGroupsSnapshot {
  LocalFavoriteGroupsSnapshot({
    required this.originId,
    required this.groups,
    required this.bindings,
    required this.mappings,
    required this.revision,
    required this.loadedAtMillis,
  })  : _groupsById = {for (final group in groups) group.groupId: group},
        _groupsByName = {
          for (final group in groups)
            asciiLowerFavoriteGroupName(group.displayName): group,
        },
        _bindingsByRoot = _groupBindingsByRoot(bindings),
        _bindingsByRootAndFolder = _indexBindingsByRootAndFolder(bindings),
        _bindingsByGroup = _indexBindingsByGroup(bindings);

  /// 组库的稳定身份（便携元数据里的 `origin_id`）。
  final String originId;

  /// 按 `groupOrder`、`groupId` 升序排列的组。
  final List<LocalFavoriteGroup> groups;

  /// 全部 binding，包含本次不可见的休眠根。
  final List<LocalFavoriteGroupBinding> bindings;

  /// 全部导入映射，按 `(originId, sourceGroupId)` 升序。
  final List<LocalFavoriteImportGroupMapping> mappings;

  /// 结构变更提交后自增；仅写 journal 不改变它，用于界面判断是否需要重建。
  final int revision;
  final int loadedAtMillis;

  final Map<String, LocalFavoriteGroup> _groupsById;
  final Map<String, LocalFavoriteGroup> _groupsByName;
  final Map<String, List<LocalFavoriteGroupBinding>> _bindingsByRoot;
  final Map<String, Map<String, LocalFavoriteGroupBinding>>
      _bindingsByRootAndFolder;
  final Map<String, List<LocalFavoriteGroupBinding>> _bindingsByGroup;

  static Map<String, List<LocalFavoriteGroupBinding>> _groupBindingsByRoot(
      List<LocalFavoriteGroupBinding> bindings) {
    final result = <String, List<LocalFavoriteGroupBinding>>{};
    for (final binding in bindings) {
      result.putIfAbsent(binding.storageRootKey, () => []).add(binding);
    }
    for (final list in result.values) {
      list.sort(_compareBindings);
    }
    return result;
  }

  static Map<String, Map<String, LocalFavoriteGroupBinding>>
      _indexBindingsByRootAndFolder(List<LocalFavoriteGroupBinding> bindings) {
    final result = <String, Map<String, LocalFavoriteGroupBinding>>{};
    for (final binding in bindings) {
      result.putIfAbsent(binding.storageRootKey, () => {})[binding.folderName] =
          binding;
    }
    return result;
  }

  static Map<String, List<LocalFavoriteGroupBinding>> _indexBindingsByGroup(
      List<LocalFavoriteGroupBinding> bindings) {
    final result = <String, List<LocalFavoriteGroupBinding>>{};
    for (final binding in bindings) {
      result.putIfAbsent(binding.groupId, () => []).add(binding);
    }
    for (final list in result.values) {
      list.sort(_compareBindings);
    }
    return result;
  }

  static int _compareBindings(
      LocalFavoriteGroupBinding a, LocalFavoriteGroupBinding b) {
    final byOrder = a.folderOrder.compareTo(b.folderOrder);
    if (byOrder != 0) return byOrder;
    final byFolder = asciiLowerFavoriteGroupName(a.folderName)
        .compareTo(asciiLowerFavoriteGroupName(b.folderName));
    if (byFolder != 0) return byFolder;
    final byRoot = a.storageRootKey.compareTo(b.storageRootKey);
    if (byRoot != 0) return byRoot;
    return a.folderName.compareTo(b.folderName);
  }

  LocalFavoriteGroup? groupById(String groupId) => _groupsById[groupId];

  /// 按 NOCASE 语义（ASCII 折叠，与 SQLite 唯一索引一致）查组，供服务层做重名提示。
  LocalFavoriteGroup? groupByName(String displayName) =>
      _groupsByName[asciiLowerFavoriteGroupName(displayName.trim())];

  /// 本快照里该夹名属于哪个组（无 binding 视为默认组）。
  ///
  /// 只查**本根**；跨根合并（主库优先）是服务层职责，不在快照里猜。
  String groupIdForFolder(String storageRootKey, String folderName) =>
      bindingForFolder(storageRootKey, folderName)?.groupId ??
      localFavoriteDefaultGroupId;

  bool hasGroup(String groupId) => _groupsById.containsKey(groupId);

  /// 某个根上的全部 binding，按夹序排列。休眠根同样可读。
  List<LocalFavoriteGroupBinding> bindingsForRoot(String storageRootKey) =>
      List.unmodifiable(_bindingsByRoot[storageRootKey] ?? const []);

  /// 某个根上某个夹的 binding；没有绑定返回 null（= 默认组）。
  LocalFavoriteGroupBinding? bindingForFolder(
          String storageRootKey, String folderName) =>
      _bindingsByRootAndFolder[storageRootKey]?[folderName];

  /// 某组（跨全部根）的 binding；服务层用它做“组内夹列表”。
  List<LocalFavoriteGroupBinding> bindingsForGroup(String groupId) =>
      List.unmodifiable(_bindingsByGroup[groupId] ?? const []);

  /// 导出 `folders` 列表时使用的夹名（去重后按夹序排序）。
  List<String> folderNamesInGroup(String groupId) {
    final seen = <String>{};
    final result = <String>[];
    for (final binding in bindingsForGroup(groupId)) {
      if (seen.add(binding.folderName)) {
        result.add(binding.folderName);
      }
    }
    return List.unmodifiable(result);
  }

  LocalFavoriteImportGroupMapping? mappingFor(
      String originId, String sourceGroupId) {
    for (final mapping in mappings) {
      if (mapping.originId == originId &&
          mapping.sourceGroupId == sourceGroupId) {
        return mapping;
      }
    }
    return null;
  }
}

/// 组库 sidecar：版本化 schema、组/绑定/映射、journal 原语。
///
/// 线程/隔离模型：所有公开方法都在内部串行队列上执行，同一个 store 实例上的
/// 调用不会并发触碰同一个 `Database`。队列本身不在调用方 Zone 里排队，
/// 页面销毁不会取消已提交的持久操作。
class LocalFavoriteGroupsStore {
  LocalFavoriteGroupsStore._(this._db, this.databasePath);

  /// 打开（或创建）sidecar。
  ///
  /// [databasePath] 必须是**最终**绝对路径（服务层用 managed resolver 解析，
  /// 测试用临时目录）。本类不推导父目录以外的位置，也不会在上层不知情时改根。
  ///
  /// 打开顺序固定为：建立/校验 schema（含 `user_version` 迁移与默认组收敛）
  /// → 读取或生成稳定 `origin_id` → 发布首个快照。**不**在此阶段读取 legacy
  /// 库；pending journal 的 legacy 收敛由 F2 用本类原语完成。
  static Future<LocalFavoriteGroupsStore> open({
    required String databasePath,
    String? originId,
  }) async {
    final path = databasePath.trim();
    if (path.isEmpty) {
      throw const LocalFavoriteGroupStorageException(
          'store_path_empty', '收藏组库路径不能为空');
    }
    final file = File(path);
    Database? db;
    try {
      // 非空既有库先用只读句柄验版本，避免拒绝高版本前改变 journal_mode。
      // 不存在或零字节文件仍按新库创建；正式句柄再校验一次，防止两次打开间换库。
      if (await file.exists() && await file.length() > 0) {
        db = sqlite3.open(path, mode: OpenMode.readOnly);
        db.execute('PRAGMA busy_timeout = 5000');
        _checkSchemaVersion(db.userVersion);
        db.dispose();
        db = null;
      }
      if (file.parent.path != path) {
        await file.parent.create(recursive: true);
      }
      db = sqlite3.open(path);
      db.execute('PRAGMA busy_timeout = 5000');
      final version = db.userVersion;
      _checkSchemaVersion(version);
      db.execute('PRAGMA journal_mode = WAL');
      db.execute('PRAGMA synchronous = FULL');
      db.execute('PRAGMA foreign_keys = ON');
      final store = LocalFavoriteGroupsStore._(db, path);
      store._createSchema(version, originId);
      return store.._publishSnapshotSync();
    } catch (error, stack) {
      try {
        db?.dispose();
      } catch (_) {
        // 释放句柄的失败不能覆盖开库、版本或初始化的真实错误。
      }
      final translated = error is SqliteException
          ? _translateSqliteError(error, '收藏组库打开失败')
          : error is LocalFavoriteGroupException
              ? error
              : LocalFavoriteGroupStorageException(
                  'store_open_failed', '收藏组库打开失败：$error');
      Error.throwWithStackTrace(translated, stack);
    }
  }

  static void _checkSchemaVersion(int version) {
    if (version < 0 || version > localFavoriteGroupsSchemaVersion) {
      throw LocalFavoriteGroupStorageException(
          'store_schema_unsupported', '不支持的收藏组库版本：$version');
    }
  }

  /// 计算/校验组库的稳定 origin_id：显式传入优先，否则读库内既有值。
  ///
  /// 新建库（或旧库缺 origin）时生成一次并持久化，之后永不改变——便携元数据
  /// 的导入映射以它为键，换名/换根都不能让它漂移。
  static String _resolveOriginId(Database db, String? requested) {
    final existing = db
        .select("SELECT value FROM meta WHERE key = 'origin_id' LIMIT 1")
        .firstOrNull?['value'] as String?;
    final requestedValue = requested?.trim() ?? '';
    if (existing != null && existing.trim().isNotEmpty) {
      if (requestedValue.isNotEmpty && requestedValue != existing) {
        throw const LocalFavoriteGroupStorageException(
            'store_origin_mismatch', '收藏组库已属于另一个 origin_id，拒绝覆盖');
      }
      return existing.trim();
    }
    final value =
        requestedValue.isNotEmpty ? requestedValue : _generateGroupOriginId();
    db.execute(
      "INSERT INTO meta(key, value) VALUES('origin_id', ?) "
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
      [value],
    );
    return value;
  }

  static final Random _random = Random.secure();

  static String _generateGroupOriginId() {
    final buffer = StringBuffer('fgo_');
    for (var i = 0; i < 24; i++) {
      buffer.write(_random.nextInt(16).toRadixString(16));
    }
    return buffer.toString();
  }

  final Database _db;

  /// 实际打开的 sidecar 绝对路径（由调用方给出，本类不再解析环境根）。
  final String databasePath;

  /// 组库稳定身份；关闭后仍可用于诊断，不访问数据库。
  String get originId => _originId;
  String _originId = '';

  LocalFavoriteGroupsSnapshot? _snapshot;
  Future<void> _tail = Zone.root.run(() => Future<void>.value());
  Future<void>? _closeFuture;
  bool _closing = false;
  bool _closed = false;
  bool _snapshotDirty = false;
  int _revision = 0;

  /// 最近一次已提交快照；关闭开始后为 null，已取得的不可变快照仍可使用。
  LocalFavoriteGroupsSnapshot? get snapshot => isClosed ? null : _snapshot;

  /// 已开始关闭或已释放句柄；关闭前入队的操作仍会完成。
  bool get isClosed => _closing || _closed;

  /// 已提交快照的只读视图；尚未发布快照或正在关闭时抛
  /// [LocalFavoriteGroupUnavailableException]。
  LocalFavoriteGroupsSnapshot get committedSnapshot {
    _ensureOpen();
    final value = _snapshot;
    if (value == null) {
      throw const LocalFavoriteGroupUnavailableException('收藏组库尚未发布快照');
    }
    return value;
  }

  // ---------------------------------------------------------------------------
  // 读取（同步，读已提交快照或直接查本库，不触碰 legacy 库）
  // ---------------------------------------------------------------------------

  /// 按 `groupOrder`、`groupId` 升序的组列表。
  List<LocalFavoriteGroup> listGroups() {
    _ensureOpen();
    return List.unmodifiable(_readGroups());
  }

  /// 某根上的 binding；[storageRootKey] 由 [favoriteGroupStorageRootKey] 生成。
  List<LocalFavoriteGroupBinding> listBindingsForRoot(String storageRootKey) {
    _ensureOpen();
    return List.unmodifiable(_readBindings(rootKey: storageRootKey));
  }

  /// 某组跨全部根的 binding（含休眠根）。
  List<LocalFavoriteGroupBinding> listBindingsForGroup(String groupId) {
    _ensureOpen();
    return List.unmodifiable(_readBindings(groupId: groupId));
  }

  /// 全部 binding，按根与夹序排列。
  List<LocalFavoriteGroupBinding> listBindings() {
    _ensureOpen();
    return List.unmodifiable(_readBindings());
  }

  /// 全部导入映射。
  List<LocalFavoriteImportGroupMapping> listImportMappings() {
    _ensureOpen();
    return List.unmodifiable(_readMappings());
  }

  /// 查单个组的显示名等元数据；不存在返回 null。
  LocalFavoriteGroup? findGroup(String groupId) {
    _ensureOpen();
    return _findGroup(groupId);
  }

  LocalFavoriteGroup? _findGroup(String groupId) {
    final rows = _db.select(
      'SELECT * FROM groups WHERE group_id = ? LIMIT 1',
      [groupId],
    );
    if (rows.isEmpty) return null;
    return _readGroup(rows.first);
  }

  /// 夹的组归属；没有 binding 时返回默认组 ID。**不创建** binding。
  String resolveGroupIdForFolder(String storageRootKey, String folderName) {
    _ensureOpen();
    final rows = _db.select(
      'SELECT group_id FROM bindings WHERE storage_root_key = ? AND folder_name = ?',
      [storageRootKey, folderName],
    );
    if (rows.isEmpty) return localFavoriteDefaultGroupId;
    final value = (rows.first['group_id'] as String?)?.trim() ?? '';
    return value.isEmpty ? localFavoriteDefaultGroupId : value;
  }

  /// 本根可见夹的组归属表（只读，供服务层合并主/次库）。
  Map<String, String> resolveGroupIdsForRoot(
      String storageRootKey, Iterable<String> folderNames) {
    _ensureOpen();
    final result = <String, String>{};
    for (final folderName in folderNames) {
      result[folderName] = resolveGroupIdForFolder(storageRootKey, folderName);
    }
    return result;
  }

  // ---------------------------------------------------------------------------
  // 组结构操作（每个方法 = 一个 sidecar 事务；Future 在持久提交后完成）
  // ---------------------------------------------------------------------------

  /// 新建组。名称 trim 后非空，且在本组列表内按 NOCASE 唯一（默认组同样参与校验）。
  ///
  /// [groupOrder] 为空时追加到末尾；显式给出时会插入到该序号并把后续组后移。
  Future<LocalFavoriteGroup> createGroup(
    String displayName, {
    int? groupOrder,
    String? groupId,
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final group =
          tx.createGroup(displayName, groupId: groupId, groupOrder: groupOrder);
      _appendJournalTransition(tx, journal);
      return group;
    });
  }

  /// 重命名组；默认组同样可改名。
  Future<LocalFavoriteGroup> renameGroup(
    String groupId,
    String displayName, {
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final group = tx.renameGroup(groupId, displayName);
      _appendJournalTransition(tx, journal);
      return group;
    });
  }

  /// 按给定 ID 顺序重排全部组（必须完整覆盖现有组，不接受部分列表）。
  Future<List<LocalFavoriteGroup>> reorderGroups(
    List<String> orderedGroupIds, {
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final groups = tx.reorderGroups(orderedGroupIds);
      _appendJournalTransition(tx, journal);
      return groups;
    });
  }

  /// 删组：组内**全部** binding（含本次不可见的休眠根）按相对顺序迁入默认组，
  /// 导入映射改指默认组，随后删除组行。全部在同一个 sidecar 事务里完成。
  ///
  /// 不删除 legacy 夹、不删除漫画、不触碰 legacy 库；这些由服务层按语义决定。
  /// 默认组拒绝删除。
  Future<LocalFavoriteGroupDeletion> deleteGroup(
    String groupId, {
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final deletion = tx.deleteGroup(groupId);
      _appendJournalTransition(tx, journal);
      return deletion;
    });
  }

  // ---------------------------------------------------------------------------
  // 绑定（binding）操作
  // ---------------------------------------------------------------------------

  /// 把某根上的夹绑定到某组；不存在则新建，存在则更新。**move 只改归属与夹序，
  /// 不改变物理写入位置**（物理位置仍由 legacy 库决定）。
  /// [folderOrder] 是最终槽位并夹到有效范围；缺省时同组保原位，新建/跨组追加。
  Future<LocalFavoriteGroupBinding> bindFolder({
    required String storageRootKey,
    required String folderName,
    required String groupId,
    int? folderOrder,
    String incarnation = '',
    String evidence = '',
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final binding = tx.bindFolder(
        storageRootKey: storageRootKey,
        folderName: folderName,
        groupId: groupId,
        folderOrder: folderOrder,
        incarnation: incarnation,
        evidence: evidence,
      );
      _appendJournalTransition(tx, journal);
      return binding;
    });
  }

  /// 批量绑定（同一事务）。多用于导入与“同步当前可见同名物理 binding”。
  /// 序号按整批目标排序值一次归一，完整恢复目标序不会被逐条插槽互相挤动。
  Future<List<LocalFavoriteGroupBinding>> bindFolders(
    Iterable<LocalFavoriteGroupBindingSpec> specs, {
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final bindings = tx.bindFolders(specs);
      _appendJournalTransition(tx, journal);
      return bindings;
    });
  }

  /// 组内夹排序：必须完整覆盖该 `(根, 组)` 下的 binding。
  Future<List<LocalFavoriteGroupBinding>> reorderFolders({
    required String storageRootKey,
    required String groupId,
    required List<String> orderedFolderNames,
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final bindings = tx.reorderFolders(
        storageRootKey: storageRootKey,
        groupId: groupId,
        orderedFolderNames: orderedFolderNames,
      );
      _appendJournalTransition(tx, journal);
      return bindings;
    });
  }

  /// 迁移单个夹的绑定（跨组移动/复制后的归属写入；复制的新夹由 F2 先建表再用
  /// 本方法登记）。
  Future<LocalFavoriteGroupBinding> moveFolder({
    required String storageRootKey,
    required String folderName,
    required String targetGroupId,
    int? folderOrder,
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return bindFolder(
      storageRootKey: storageRootKey,
      folderName: folderName,
      groupId: targetGroupId,
      folderOrder: folderOrder,
      journal: journal,
    );
  }

  /// 删除单条 binding；绑定消失即回到默认组解释。不删除 legacy 夹。
  Future<bool> unbindFolder({
    required String storageRootKey,
    required String folderName,
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final removed = tx.unbindFolder(
        storageRootKey: storageRootKey,
        folderName: folderName,
      );
      _appendJournalTransition(tx, journal);
      return removed;
    });
  }

  /// 只对**本次成功打开**的根做缺失夹清理：删掉该根上夹名已不存在的 binding。
  ///
  /// 未被传入的根（休眠/不可见根）完全不动——它们不是孤儿。调用方必须保证
  /// [existingFolderNames] 是该根**实际枚举成功**的夹名集合，而不是空集合兜底。
  Future<List<LocalFavoriteGroupBinding>> pruneMissingBindings({
    required String storageRootKey,
    required Iterable<String> existingFolderNames,
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final removed = tx.pruneMissingBindings(
        storageRootKey: storageRootKey,
        existingFolderNames: existingFolderNames,
      );
      _appendJournalTransition(tx, journal);
      return removed;
    });
  }

  // ---------------------------------------------------------------------------
  // 导入映射
  // ---------------------------------------------------------------------------

  /// 登记/复用导入映射 `(originId, sourceGroupId) → targetGroupId`。
  ///
  /// 已存在同一键时**复用**（更新目标组），不新建第二条；这保证重复导入、
  /// 失败重试不会把同一包内组认成多个本机组。
  Future<LocalFavoriteImportGroupMapping> upsertImportMapping({
    required String originId,
    required String sourceGroupId,
    required String targetGroupId,
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final mapping = tx.upsertImportMapping(
        originId: originId,
        sourceGroupId: sourceGroupId,
        targetGroupId: targetGroupId,
      );
      _appendJournalTransition(tx, journal);
      return mapping;
    });
  }

  /// 批量登记映射（同一事务）；同一键出现两次直接拒绝，避免静默覆盖输入。
  Future<List<LocalFavoriteImportGroupMapping>> upsertImportMappings(
    Iterable<LocalFavoriteImportMappingSpec> specs, {
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    return runInTransaction((tx) {
      final mappings = tx.upsertImportMappings(specs);
      _appendJournalTransition(tx, journal);
      return mappings;
    });
  }

  // ---------------------------------------------------------------------------
  // 批量应用（导入 / 内部重建）
  // ---------------------------------------------------------------------------

  /// 在一个事务里应用组、binding 与映射的批量变更。
  ///
  /// 只做**声明式 upsert**：不隐式删组、不隐式删 binding。缺省字段交给调用方
  /// 显式表达（例如删组先调 [deleteGroup]），以免导入路径意外清空本机数据。
  ///
  /// 若 [specs] 只带 `isDefault: true` 的默认组，则覆盖本机默认组的显示名
  /// （用于“全新 roundtrip 采用包内默认名/序”，已有自定义默认名由调用方先判断）。
  Future<LocalFavoriteGroupWriteOutcome> applyBatch({
    Iterable<LocalFavoriteGroupSpec> groups = const [],
    Iterable<LocalFavoriteGroupBindingSpec> bindings = const [],
    Iterable<LocalFavoriteImportMappingSpec> mappings = const [],
    LocalFavoriteGroupJournalCommit? journal,
  }) {
    // 先把输入冻结成列表：调用方之后修改原集合不会影响本次事务。
    final groupSpecs = groups.toList(growable: false);
    final bindingSpecs = bindings.toList(growable: false);
    final mappingSpecs = mappings.toList(growable: false);
    return runInTransaction((tx) {
      final seenGroupIds = <String>{};
      for (final spec in groupSpecs) {
        if (!seenGroupIds.add(spec.groupId.trim())) {
          throw const LocalFavoriteGroupNameConflictException('同一批组中出现重复组 ID');
        }
      }
      for (final spec in groupSpecs) {
        tx.upsertGroup(spec);
      }
      if (bindingSpecs.isNotEmpty) {
        tx.bindFolders(bindingSpecs);
      }
      if (mappingSpecs.isNotEmpty) {
        tx.upsertImportMappings(mappingSpecs);
      }
      _appendJournalTransition(tx, journal);
      return LocalFavoriteGroupWriteOutcome(
        groups: _readGroups(),
        bindings: _readBindings(),
        mappings: _readMappings(),
      );
    });
  }

  // ---------------------------------------------------------------------------
  // 同事务组合写入（F2 的跨库协议用；仍是**单** sidecar 事务）
  // ---------------------------------------------------------------------------

  /// 在一个 sidecar 事务里执行 F2 给出的组合写入，例如“同一次提交里写 bindings
  /// + 组内顺序 + 导入映射 + journal 推进到 committed”。
  ///
  /// [action] **必须是同步的**（不要在其中 `await`）：一旦让出事件循环，
  /// “同一个事务”就不再成立。需要先做的异步工作（读 legacy、算快照）请在调用
  /// 本方法之前完成。
  ///
  /// 契约：
  /// - 抛异常 → 整体回滚（含 journal 推进），已提交快照不变；
  /// - 正常返回 → 单事务 COMMIT 之后才发布新快照、方法 Future 才完成；
  /// - 回调结束后 tx 的所有操作失效；返回 Future 会回滚并报 StateError；
  /// - prepare/advance 命中既有 committed journal 时，事务不能同时修改结构；
  ///   本事务首次提交该 op 后再次 prepare/advance 相同输入不受此限制；
  /// - store 只提供组库原语；F2 应读取并复用终态收据，不能重放结构来报成功。
  ///   legacy 库的修改、阶段语义与 emit 由 F2 负责。
  Future<T> runInTransaction<T>(
      T Function(LocalFavoriteGroupsTransaction tx) action) {
    return _serial(() {
      return _transaction(() {
        final tx = LocalFavoriteGroupsTransaction._(this, _nowMillis());
        try {
          final result = action(tx);
          // async 回调在首次 await 前的修改必须回滚；其后续错误也必须被消费，
          // 避免失效 tx 的异常变成第二个未处理错误，污染调用方或下一笔事务。
          if (result is Future) {
            unawaited(result.then<void>((_) {},
                onError: (Object error, StackTrace stack) {}));
            throw StateError('runInTransaction 的回调必须是同步的；请在调用前完成异步准备');
          }
          if (tx.changed) {
            final replayedOpId = tx._replayedTerminalOpId;
            if (replayedOpId != null) {
              throw LocalFavoriteGroupJournalException(
                  '已提交的 journal 只能读取或清理，不能重放组变更',
                  opId: replayedOpId);
            }
            _markSnapshotDirty();
          }
          return result;
        } finally {
          // 在 COMMIT/ROLLBACK 前先撤销能力；成功、抛错和非法 Future 均覆盖。
          tx._active = false;
        }
      });
    });
  }

  // ---------------------------------------------------------------------------
  // journal 原语（跨库协议由 F2 组织；本类只保证单库持久化语义）
  // ---------------------------------------------------------------------------

  /// prepare：持久化操作输入与摘要。**必须在任何 legacy 修改前调用**。
  ///
  /// 重复 prepare 同一个 [opId]：输入摘要一致则幂等返回既有记录；不一致则抛
  /// [LocalFavoriteGroupJournalException]，绝不能把第二个输入塞进同一个 op。
  /// 纯 prepare 命中 terminal 仍可幂等读取；组合事务不得借它再次提交结构变更。
  Future<LocalFavoriteGroupJournalEntry> prepareJournal({
    required String opId,
    required String kind,
    required Map<String, Object?> input,
    String? legacySnapshotJson,
  }) {
    return runInTransaction((tx) => tx.prepareJournal(
          opId: opId,
          kind: kind,
          input: input,
          legacySnapshotJson: legacySnapshotJson,
        ));
  }

  /// 推进 journal 阶段并（可选）写入 receipt。
  ///
  /// 只允许单向前进；同阶段相同输入不写库，已有 receipt/恢复快照冲突时拒绝。
  /// 非终态允许首次补齐缺失值，阶段前进可更新 receipt 与恢复快照；
  /// `committed` 只允许首次补缺失 receipt，不得回退或修改大快照。
  Future<LocalFavoriteGroupJournalEntry> advanceJournal(
    String opId,
    LocalFavoriteGroupJournalPhase phase, {
    Map<String, Object?>? receipt,
    String? legacySnapshotJson,
  }) {
    return runInTransaction((tx) => tx.advanceJournal(
          opId,
          phase,
          receipt: receipt,
          legacySnapshotJson: legacySnapshotJson,
        ));
  }

  /// terminal 清理：把已 `committed` 的记录收缩成幂等收据。
  ///
  /// - 大输入/大快照被清空，只保留 `op_id`、`kind`、`input_digest` 与 receipt；
  /// - 未到 `committed` 的记录**拒绝**清理（pending 的恢复数据不能提前删）。
  ///
  /// 重复调用幂等。
  Future<LocalFavoriteGroupJournalEntry> finalizeJournal(
    String opId, {
    Map<String, Object?>? receipt,
  }) {
    return runInTransaction((tx) => tx.finalizeJournal(opId, receipt: receipt));
  }

  /// 读取单条 journal；不存在返回 null。
  Future<LocalFavoriteGroupJournalEntry?> findJournal(String opId) =>
      _serial(() => _readJournal(_requireOpId(opId)));

  /// 全部 pending（未 `committed`）journal，按创建时间升序；恢复时先处理它们。
  Future<List<LocalFavoriteGroupJournalEntry>> listPendingJournals() =>
      _serial(() => _db
          .select(
              "SELECT * FROM group_ops WHERE phase != ? ORDER BY created_at, op_id",
              [LocalFavoriteGroupJournalPhase.committed.name])
          .map(_readJournalRow)
          .toList(growable: false));

  /// 全部 journal（含已提交收据），用于诊断与测试断言。
  Future<List<LocalFavoriteGroupJournalEntry>> listJournals() =>
      _serial(() => _db
          .select('SELECT * FROM group_ops ORDER BY created_at, op_id')
          .map(_readJournalRow)
          .toList(growable: false));

  // ---------------------------------------------------------------------------
  // 生命周期
  // ---------------------------------------------------------------------------

  /// 关闭 sidecar。入口立即拒绝新操作，已排队操作先完成；重复调用共享结果。
  Future<void> close() {
    final pending = _closeFuture;
    if (pending != null) return pending;
    final result = Completer<void>();
    _closeFuture = result.future;
    _closing = true;
    Zone.root.run(() {
      // _serial 的失败只交付给各自调用方，_tail 本身始终正常完成。
      _tail = _tail.then((_) {
        _closed = true;
        _snapshot = null;
        try {
          _db.dispose();
          result.complete();
        } catch (error, stack) {
          result.completeError(
              error is SqliteException
                  ? _translateSqliteError(error, '关闭收藏组库失败')
                  : error,
              stack);
        }
      });
    });
    return result.future;
  }

  // ---------------------------------------------------------------------------
  // 内部实现
  // ---------------------------------------------------------------------------

  void _createSchema(int version, String? requestedOriginId) {
    _transaction(() {
      _db.execute('''
        CREATE TABLE IF NOT EXISTS meta (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS groups (
          group_id TEXT PRIMARY KEY,
          display_name TEXT NOT NULL,
          group_order INTEGER NOT NULL,
          is_default INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        );
        CREATE UNIQUE INDEX IF NOT EXISTS groups_display_name_nocase
          ON groups(display_name COLLATE NOCASE);
        CREATE UNIQUE INDEX IF NOT EXISTS groups_single_default
          ON groups(is_default) WHERE is_default = 1;
        CREATE TABLE IF NOT EXISTS bindings (
          storage_root_key TEXT NOT NULL,
          folder_name TEXT NOT NULL,
          group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE RESTRICT,
          folder_order INTEGER NOT NULL,
          incarnation TEXT NOT NULL DEFAULT '',
          evidence TEXT NOT NULL DEFAULT '',
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (storage_root_key, folder_name)
        );
        CREATE INDEX IF NOT EXISTS bindings_group
          ON bindings(group_id, folder_order);
        CREATE TABLE IF NOT EXISTS import_mappings (
          origin_id TEXT NOT NULL,
          source_group_id TEXT NOT NULL,
          target_group_id TEXT NOT NULL REFERENCES groups(group_id) ON DELETE RESTRICT,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          PRIMARY KEY (origin_id, source_group_id)
        );
        CREATE INDEX IF NOT EXISTS import_mappings_target
          ON import_mappings(target_group_id);
        CREATE TABLE IF NOT EXISTS group_ops (
          op_id TEXT PRIMARY KEY,
          kind TEXT NOT NULL,
          phase TEXT NOT NULL,
          input_json TEXT NOT NULL,
          input_digest TEXT NOT NULL,
          legacy_snapshot_json TEXT,
          receipt_json TEXT,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS group_ops_phase ON group_ops(phase, created_at);
      ''');
      // 默认组恒存在：固定 ID，允许改名/排序，不可删除。
      final now = _nowMillis();
      _db.execute('''
        INSERT INTO groups(group_id, display_name, group_order, is_default,
          created_at, updated_at)
        SELECT ?, ?, 0, 1, ?, ?
        WHERE NOT EXISTS (SELECT 1 FROM groups WHERE group_id = ?)
      ''', [
        localFavoriteDefaultGroupId,
        localFavoriteDefaultGroupName,
        now,
        now,
        localFavoriteDefaultGroupId,
      ]);
      // 历史/异常数据自愈：只允许一个默认组，且它的 ID 必须是固定值。
      _db.execute(
        'UPDATE groups SET is_default = 0 WHERE is_default = 1 AND group_id != ?',
        [localFavoriteDefaultGroupId],
      );
      _db.execute(
        'UPDATE groups SET is_default = 1 WHERE group_id = ?',
        [localFavoriteDefaultGroupId],
      );
      _normalizeGroupOrders();
      _normalizeAllFolderOrders();
      if (version < localFavoriteGroupsSchemaVersion) {
        _db.userVersion = localFavoriteGroupsSchemaVersion;
      }
      _originId = _resolveOriginId(_db, requestedOriginId);
    }, publish: false);
  }

  /// 单个 sidecar 事务。
  ///
  /// 事务内的结构变更只调用 [_markSnapshotDirty]，**提交成功后**才发布新快照。
  /// 这样契约是“`snapshot` 只反映已提交状态”，回滚不会让读取方看到半提交数据，
  /// 也不会白白抬高 revision。
  ///
  /// [publish] 为 false 用于建库/迁移阶段：此时 `originId` 尚未解析完成，不能对外
  /// 发布快照；调用方在完成初始化后自行发布一次。
  T _transaction<T>(T Function() action, {bool publish = true}) {
    final dirtyBefore = _snapshotDirty;
    late final T result;
    try {
      _db.execute('BEGIN IMMEDIATE');
    } on SqliteException catch (error, stack) {
      Error.throwWithStackTrace(
          _translateSqliteError(error, '开始收藏组事务失败'), stack);
    }
    try {
      result = action();
      _db.execute('COMMIT');
    } catch (error, stack) {
      _snapshotDirty = dirtyBefore;
      try {
        _db.execute('ROLLBACK');
      } catch (_) {
        // 事务可能已因错误自动结束；保留原异常。
      }
      // SQLite 层的可见失败也统一成领域错误，避免把裸 SqliteException 漏给上层。
      final translated = error is SqliteException
          ? _translateSqliteError(error, '收藏组事务执行失败')
          : error;
      Error.throwWithStackTrace(translated, stack);
    }
    if (publish && _snapshotDirty) {
      _publishSnapshotSync();
    }
    return result;
  }

  /// 把 SQLite 层的失败翻译成领域错误。
  ///
  /// - BUSY/LOCKED 是**真实可恢复**的暂时状态（WAL 下另一连接写事务未结束）→ 可重试；
  /// - 唯一/外键约束冲突通常意味着并发改名或引用失效，需要重新读一次再决策，
  ///   因此**不可**盲目重试同一输入；
  /// - 其它 SQLite 失败（磁盘、损坏、语法）属永久失败，原样归入存储错误。
  static Object _translateSqliteError(SqliteException error, String action) {
    final code = error.resultCode;
    if (code == _sqliteBusy || code == _sqliteLocked) {
      return LocalFavoriteGroupBusyException('$action：收藏组库正被占用，请稍后重试');
    }
    if (code == _sqliteConstraint) {
      return LocalFavoriteGroupStorageException(
          'store_constraint_violation', '$action：与库内既有数据冲突（可能刚被并发修改），请刷新后重试');
    }
    return LocalFavoriteGroupStorageException(
        'store_sqlite_error', '$action（${error.resultCode}）');
  }

  /// 事务成功提交后执行一次“已提交快照重读”；回滚时该标记被丢弃。
  void _markSnapshotDirty() {
    _snapshotDirty = true;
  }

  void _ensureOpen() {
    if (isClosed) {
      throw const LocalFavoriteGroupUnavailableException('收藏组库正在关闭或已关闭');
    }
  }

  Future<T> _serial<T>(T Function() action) {
    if (isClosed) {
      return Future.error(
          const LocalFavoriteGroupUnavailableException('收藏组库正在关闭或已关闭'));
    }
    final result = Completer<T>();
    // 队列不随页面 Zone 停止：结果与异常仍交回调用方 Zone。
    Zone.root.run(() {
      _tail = _tail.then((_) {
        try {
          result.complete(action());
        } catch (error, stack) {
          result.completeError(error, stack);
        }
      });
    });
    return result.future;
  }

  void _publishSnapshotSync() {
    _snapshotDirty = false;
    _revision++;
    final now = _nowMillis();
    _snapshot = LocalFavoriteGroupsSnapshot(
      originId: originId,
      groups: _readGroups(),
      bindings: _readBindings(),
      mappings: _readMappings(),
      revision: _revision,
      loadedAtMillis: now,
    );
  }

  List<LocalFavoriteGroup> _readGroups() {
    final rows =
        _db.select('SELECT * FROM groups ORDER BY group_order, group_id');
    return [for (final row in rows) _readGroup(row)];
  }

  LocalFavoriteGroup _readGroup(Row row) {
    return LocalFavoriteGroup(
      groupId: row['group_id'] as String,
      displayName: row['display_name'] as String,
      groupOrder: row['group_order'] as int,
      isDefault: (row['is_default'] as int? ?? 0) != 0,
      createdAtMillis: row['created_at'] as int? ?? 0,
      updatedAtMillis: row['updated_at'] as int? ?? 0,
    );
  }

  LocalFavoriteGroup _readGroupById(String groupId) {
    final rows = _db
        .select('SELECT * FROM groups WHERE group_id = ? LIMIT 1', [groupId]);
    if (rows.isEmpty) {
      throw LocalFavoriteGroupNotFoundException('组不存在：$groupId');
    }
    return _readGroup(rows.first);
  }

  List<LocalFavoriteGroupBinding> _readBindings({
    String? rootKey,
    String? groupId,
  }) {
    final clauses = <String>[];
    final arguments = <Object?>[];
    if (rootKey != null) {
      clauses.add('storage_root_key = ?');
      arguments.add(rootKey);
    }
    if (groupId != null) {
      clauses.add('group_id = ?');
      arguments.add(groupId);
    }
    final where = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')} ';
    final rows = _db.select(
      'SELECT * FROM bindings ${where}ORDER BY folder_order, folder_name COLLATE NOCASE, '
      'storage_root_key',
      arguments,
    );
    return [for (final row in rows) _readBindingRow(row)];
  }

  LocalFavoriteGroupBinding _readBindingRow(Row row) {
    return LocalFavoriteGroupBinding(
      storageRootKey: row['storage_root_key'] as String,
      folderName: row['folder_name'] as String,
      groupId: row['group_id'] as String,
      folderOrder: row['folder_order'] as int? ?? 0,
      incarnation: row['incarnation'] as String? ?? '',
      evidence: row['evidence'] as String? ?? '',
      updatedAtMillis: row['updated_at'] as int? ?? 0,
    );
  }

  LocalFavoriteGroupBinding? _readBinding(String rootKey, String folderName) {
    final rows = _db.select(
      'SELECT * FROM bindings WHERE storage_root_key = ? AND folder_name = ? LIMIT 1',
      [rootKey, folderName],
    );
    return rows.isEmpty ? null : _readBindingRow(rows.first);
  }

  List<LocalFavoriteImportGroupMapping> _readMappings() {
    final rows = _db.select('SELECT * FROM import_mappings '
        'ORDER BY origin_id, source_group_id');
    return [for (final row in rows) _readMappingRow(row)];
  }

  LocalFavoriteImportGroupMapping _readMappingRow(Row row) {
    return LocalFavoriteImportGroupMapping(
      originId: row['origin_id'] as String,
      sourceGroupId: row['source_group_id'] as String,
      targetGroupId: row['target_group_id'] as String,
      createdAtMillis: row['created_at'] as int? ?? 0,
      updatedAtMillis: row['updated_at'] as int? ?? 0,
    );
  }

  LocalFavoriteImportGroupMapping? _readMapping(
      String origin, String sourceGroupId) {
    final rows = _db.select(
      'SELECT * FROM import_mappings WHERE origin_id = ? AND source_group_id = ? LIMIT 1',
      [origin, sourceGroupId],
    );
    return rows.isEmpty ? null : _readMappingRow(rows.first);
  }

  LocalFavoriteGroupJournalEntry? _readJournal(String opId) {
    final rows =
        _db.select('SELECT * FROM group_ops WHERE op_id = ? LIMIT 1', [opId]);
    return rows.isEmpty ? null : _readJournalRow(rows.first);
  }

  LocalFavoriteGroupJournalEntry _readJournalRow(Row row) {
    return LocalFavoriteGroupJournalEntry(
      opId: row['op_id'] as String,
      kind: row['kind'] as String,
      phase: LocalFavoriteGroupJournalPhase.parse(row['phase'] as String),
      inputJson: row['input_json'] as String? ?? '{}',
      inputDigest: row['input_digest'] as String? ?? '',
      legacySnapshotJson: row['legacy_snapshot_json'] as String?,
      receiptJson: row['receipt_json'] as String?,
      createdAtMillis: row['created_at'] as int? ?? 0,
      updatedAtMillis: row['updated_at'] as int? ?? 0,
    );
  }

  /// 结构操作若携带 journal 提交参数，就在**同一事务**里推进 journal 阶段。
  void _appendJournalTransition(LocalFavoriteGroupsTransaction tx,
      LocalFavoriteGroupJournalCommit? commit) {
    if (commit == null) return;
    final id = _requireOpId(commit.opId);
    final existing = _readJournal(id);
    if (existing == null) {
      throw LocalFavoriteGroupJournalException('journal 记录不存在：$id', opId: id);
    }
    if (existing.phase.isTerminal || existing.phase.rank > commit.phase.rank) {
      throw LocalFavoriteGroupJournalException(
          'journal 已确立提交或推进到更后阶段，不能重复应用组变更：${existing.phase.name}',
          opId: id);
    }
    tx.advanceJournal(id, commit.phase, receipt: commit.receipt);
  }

  /// receipt 可随阶段前进更新；同阶段一旦有值就固定，重放只能复用或首次补值。
  String? _resolveJournalReceipt(LocalFavoriteGroupJournalEntry existing,
      LocalFavoriteGroupJournalPhase phase, Map<String, Object?>? receipt) {
    if (receipt == null) return existing.receiptJson;
    final value = canonicalFavoriteGroupJson(receipt);
    if (phase == existing.phase &&
        existing.receiptJson != null &&
        value != existing.receiptJson) {
      throw LocalFavoriteGroupJournalException('同一 journal 阶段的 receipt 不可覆盖',
          opId: existing.opId);
    }
    return value;
  }

  int _nextFolderOrder({String? rootKey, required String groupId}) {
    final rows = _db.select(
      'SELECT COALESCE(MAX(folder_order), -1) AS max_order FROM bindings '
      'WHERE group_id = ?${rootKey == null ? '' : ' AND storage_root_key = ?'}',
      [groupId, if (rootKey != null) rootKey],
    );
    return ((rows.first['max_order'] as int?) ?? -1) + 1;
  }

  /// 组序归一为 0..n-1，保持既有相对顺序（同序时按组 ID 稳定）。
  void _normalizeGroupOrders() {
    final rows = _db
        .select('SELECT group_id FROM groups ORDER BY group_order, group_id');
    for (var index = 0; index < rows.length; index++) {
      _db.execute('UPDATE groups SET group_order = ? WHERE group_id = ?',
          [index, rows[index]['group_id'] as String]);
    }
  }

  /// 组内夹序按 `(storage_root_key, group_id)` 归一为 0..n-1。
  void _normalizeFolderOrdersInGroup(String groupId) {
    final roots = _db
        .select(
            'SELECT DISTINCT storage_root_key FROM bindings WHERE group_id = ?',
            [groupId])
        .map((row) => row['storage_root_key'] as String)
        .toList();
    for (final root in roots) {
      final rows = _db.select(
        'SELECT folder_name FROM bindings WHERE group_id = ? AND storage_root_key = ? '
        'ORDER BY folder_order, folder_name COLLATE NOCASE',
        [groupId, root],
      );
      for (var index = 0; index < rows.length; index++) {
        _db.execute(
          'UPDATE bindings SET folder_order = ? '
          'WHERE group_id = ? AND storage_root_key = ? AND folder_name = ?',
          [index, groupId, root, rows[index]['folder_name'] as String],
        );
      }
    }
  }

  void _normalizeAllFolderOrders() {
    final keys = _db.select('SELECT DISTINCT group_id FROM bindings');
    for (final row in keys) {
      _normalizeFolderOrdersInGroup(row['group_id'] as String);
    }
  }

  LocalFavoriteGroup _requireGroup(String groupId) {
    final id = groupId.trim();
    if (id.isEmpty) {
      throw const LocalFavoriteGroupNotFoundException('组 ID 不能为空');
    }
    return _readGroupById(id);
  }

  String _requireGroupName(String raw) {
    final name = normalizeFavoriteGroupName(raw);
    if (name == null) {
      throw const LocalFavoriteGroupNameInvalidException('组名不能为空');
    }
    return name;
  }

  String _requireFolderName(String raw) {
    final name = normalizeFavoriteFolderName(raw);
    if (name == null) {
      throw const LocalFavoriteGroupBindingException('夹名非法或占用了保留表名');
    }
    return name;
  }

  String _requireRootKey(String raw) {
    final key = raw.trim();
    if (key.isEmpty) {
      throw const LocalFavoriteGroupBindingException('storageRootKey 不能为空');
    }
    return key;
  }

  String _requireOriginId(String raw) {
    final value = raw.trim();
    if (value.isEmpty) {
      throw const LocalFavoriteGroupBindingException('originId 不能为空');
    }
    return value;
  }

  String _requireSourceGroupId(String raw) {
    final value = raw.trim();
    if (value.isEmpty) {
      throw const LocalFavoriteGroupBindingException('sourceGroupId 不能为空');
    }
    return value;
  }

  String _requireOpId(String raw) {
    final value = raw.trim();
    if (value.isEmpty) {
      throw const LocalFavoriteGroupJournalException('op_id 不能为空');
    }
    return value;
  }

  /// NOCASE 唯一性校验；默认组同样参与，重名一律拒绝。
  void _ensureNameAvailable(String displayName, {String? exceptGroupId}) {
    final rows = _db.select(
      'SELECT group_id FROM groups WHERE display_name = ? COLLATE NOCASE LIMIT 1',
      [displayName],
    );
    if (rows.isEmpty) return;
    final existing = rows.first['group_id'] as String;
    if (exceptGroupId != null && existing == exceptGroupId) return;
    throw LocalFavoriteGroupNameConflictException('组名已存在：$displayName');
  }

  static int _nowMillis() => DateTime.now().millisecondsSinceEpoch;

  static String _generateGroupId() =>
      '$localFavoriteGroupIdPrefix${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
      '${_random.nextInt(1 << 20).toRadixString(36)}';
}

/// 一个“组库事务内”的组合写入面，仅由 [LocalFavoriteGroupsStore.runInTransaction]
/// 构造。
///
/// 它刻意只暴露**组库内**的写原语：不做 legacy 读写、不决定 journal 的阶段语义、
/// 不发通知。这样 F2 可以在自己组织的跨库流程里复用同一批校验与归一化逻辑，
/// 而不必再实现一套（也不会出现两套默认组保护规则）。
///
/// 所有方法都是同步的，且只能在回调内使用；回调结束后该对象即失效。
class LocalFavoriteGroupsTransaction {
  LocalFavoriteGroupsTransaction._(this._store, this._now);

  final LocalFavoriteGroupsStore _store;
  final int _now;
  bool _active = true;
  final Set<String> _newlyCommittedJournals = {};
  String? _replayedTerminalOpId;

  void _ensureActive() {
    if (!_active || _store._closed) {
      throw const LocalFavoriteGroupUnavailableException('收藏组事务已结束，不能在回调外使用');
    }
  }

  /// 本事务内是否发生过结构变更（仅在同步回调内可读）。
  bool get changed {
    _ensureActive();
    return _changed;
  }

  bool _changed = false;

  Database get _db {
    _ensureActive();
    return _store._db;
  }

  /// 新建组（同事务内）。校验与 [LocalFavoriteGroupsStore.createGroup] 一致。
  LocalFavoriteGroup createGroup(String displayName,
      {String? groupId, int? groupOrder}) {
    _ensureActive();
    final name = _store._requireGroupName(displayName);
    final id = (groupId ?? LocalFavoriteGroupsStore._generateGroupId()).trim();
    if (id.isEmpty || id == localFavoriteDefaultGroupId) {
      throw const LocalFavoriteGroupNameInvalidException('组 ID 非法或与默认组冲突');
    }
    _store._ensureNameAvailable(name);
    final groups = _store._readGroups();
    if (groups.any((group) => group.groupId == id)) {
      throw const LocalFavoriteGroupNameConflictException('组 ID 已存在');
    }
    final order = (groupOrder ?? groups.length).clamp(0, groups.length);
    _db.execute(
      'UPDATE groups SET group_order = group_order + 1 WHERE group_order >= ?',
      [order],
    );
    _db.execute(
      'INSERT INTO groups(group_id, display_name, group_order, is_default, '
      'created_at, updated_at) VALUES(?, ?, ?, 0, ?, ?)',
      [id, name, order, _now, _now],
    );
    _store._normalizeGroupOrders();
    _changed = true;
    return _store._readGroupById(id);
  }

  /// 重命名组（默认组允许）。
  LocalFavoriteGroup renameGroup(String groupId, String displayName) {
    _ensureActive();
    final name = _store._requireGroupName(displayName);
    final existing = _store._requireGroup(groupId);
    _store._ensureNameAvailable(name, exceptGroupId: existing.groupId);
    _db.execute(
      'UPDATE groups SET display_name = ?, updated_at = ? WHERE group_id = ?',
      [name, _now, existing.groupId],
    );
    _changed = true;
    return _store._readGroupById(existing.groupId);
  }

  /// 完整重排组序。
  List<LocalFavoriteGroup> reorderGroups(List<String> orderedGroupIds) {
    _ensureActive();
    final current = _store._readGroups();
    final ids = orderedGroupIds.map((e) => e.trim()).toList();
    final currentIds = current.map((group) => group.groupId).toSet();
    if (ids.length != currentIds.length ||
        ids.toSet().length != ids.length ||
        !ids.toSet().containsAll(currentIds)) {
      throw const LocalFavoriteGroupOrderException('组排序必须完整且不重复地覆盖现有组');
    }
    for (var index = 0; index < ids.length; index++) {
      _db.execute(
        'UPDATE groups SET group_order = ?, updated_at = ? WHERE group_id = ?',
        [index, _now, ids[index]],
      );
    }
    _changed = true;
    return _store._readGroups();
  }

  /// 删组：全部 binding（含休眠根）按相对顺序迁默认组，映射改指默认组。
  LocalFavoriteGroupDeletion deleteGroup(String groupId) {
    _ensureActive();
    final existing = _store._requireGroup(groupId);
    if (existing.isDefault || existing.groupId == localFavoriteDefaultGroupId) {
      throw const LocalFavoriteGroupProtectedException('默认组不可删除');
    }
    final moved = _store._readBindings(groupId: existing.groupId);
    var nextOrder = _store._nextFolderOrder(
        rootKey: null, groupId: localFavoriteDefaultGroupId);
    final affectedRoots = <String>[];
    for (final binding in moved) {
      if (!affectedRoots.contains(binding.storageRootKey)) {
        affectedRoots.add(binding.storageRootKey);
      }
      _db.execute(
        'UPDATE bindings SET group_id = ?, folder_order = ?, updated_at = ? '
        'WHERE storage_root_key = ? AND folder_name = ?',
        [
          localFavoriteDefaultGroupId,
          nextOrder++,
          _now,
          binding.storageRootKey,
          binding.folderName
        ],
      );
    }
    final migratedMappings = _db.select(
      'SELECT origin_id FROM import_mappings WHERE target_group_id = ?',
      [existing.groupId],
    ).length;
    _db.execute(
      'UPDATE import_mappings SET target_group_id = ?, updated_at = ? '
      'WHERE target_group_id = ?',
      [localFavoriteDefaultGroupId, _now, existing.groupId],
    );
    _db.execute('DELETE FROM groups WHERE group_id = ?', [existing.groupId]);
    _store._normalizeFolderOrdersInGroup(localFavoriteDefaultGroupId);
    _store._normalizeGroupOrders();
    _changed = true;
    return LocalFavoriteGroupDeletion(
      groupId: existing.groupId,
      migratedBindingCount: moved.length,
      migratedMappingCount: migratedMappings,
      affectedRootKeys: List.unmodifiable(affectedRoots),
    );
  }

  /// upsert 单条 binding；显式序号是最终槽位，缺省时同组保原位、新建/跨组追加。
  LocalFavoriteGroupBinding bindFolder({
    required String storageRootKey,
    required String folderName,
    required String groupId,
    int? folderOrder,
    String incarnation = '',
    String evidence = '',
  }) {
    _ensureActive();
    final root = _store._requireRootKey(storageRootKey);
    final folder = _store._requireFolderName(folderName);
    final group = _store._requireGroup(groupId);
    final existing = _db.select(
      'SELECT * FROM bindings WHERE storage_root_key = ? AND folder_name = ?',
      [root, folder],
    );
    final previousGroupId =
        existing.isNotEmpty ? existing.first['group_id'] as String : null;
    final previousOrder =
        existing.isNotEmpty ? existing.first['folder_order'] as int : null;

    final int order;
    if (folderOrder != null) {
      final sameGroup = previousGroupId == group.groupId;
      final count = _db.select(
        'SELECT COUNT(*) AS count FROM bindings '
        'WHERE storage_root_key = ? AND group_id = ?',
        [root, group.groupId],
      ).first['count'] as int;
      final slot = folderOrder.clamp(0, count - (sameGroup ? 1 : 0));
      if (sameGroup) {
        // 同组移动的槽位是移除自身后的最终索引；只移动旧位与新位之间的项。
        // A0/B1/C2 中 A→2 应让 B、C 前移，不能再次把 C 往后挤。
        final oldOrder = previousOrder!;
        if (slot < oldOrder) {
          _db.execute(
            'UPDATE bindings SET folder_order = folder_order + 1 '
            'WHERE storage_root_key = ? AND group_id = ? '
            'AND folder_order >= ? AND folder_order < ?',
            [root, group.groupId, slot, oldOrder],
          );
        } else if (slot > oldOrder) {
          _db.execute(
            'UPDATE bindings SET folder_order = folder_order - 1 '
            'WHERE storage_root_key = ? AND group_id = ? '
            'AND folder_order > ? AND folder_order <= ?',
            [root, group.groupId, oldOrder, slot],
          );
        }
      } else {
        // 新增或跨组插入：目标组从槽位开始腾出一个位置。
        _db.execute(
          'UPDATE bindings SET folder_order = folder_order + 1 '
          'WHERE storage_root_key = ? AND group_id = ? AND folder_order >= ?',
          [root, group.groupId, slot],
        );
      }
      order = slot;
    } else if (previousOrder != null && previousGroupId == group.groupId) {
      // 同组内只更新元数据：保持原位置，不把用户排好的夹挤到末尾。
      order = previousOrder;
    } else {
      order = _store._nextFolderOrder(rootKey: root, groupId: group.groupId);
    }

    final incarnationValue = incarnation.isNotEmpty
        ? incarnation
        : (existing.isNotEmpty
            ? (existing.first['incarnation'] as String? ?? '')
            : '');
    final evidenceValue = evidence.isNotEmpty
        ? evidence
        : (existing.isNotEmpty
            ? (existing.first['evidence'] as String? ?? '')
            : '');
    _db.execute(
      'INSERT INTO bindings(storage_root_key, folder_name, group_id, '
      'folder_order, incarnation, evidence, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(storage_root_key, folder_name) DO UPDATE SET '
      'group_id = excluded.group_id, folder_order = excluded.folder_order, '
      'incarnation = excluded.incarnation, evidence = excluded.evidence, '
      'updated_at = excluded.updated_at',
      [
        root,
        folder,
        group.groupId,
        order,
        incarnationValue,
        evidenceValue,
        _now,
        _now
      ],
    );
    _store._normalizeFolderOrdersInGroup(group.groupId);
    // 跨组移动后源组会留下空档；不归一就违反“组内夹序连续”的不变量。
    if (previousGroupId != null && previousGroupId != group.groupId) {
      _store._normalizeFolderOrdersInGroup(previousGroupId);
    }
    _changed = true;
    return _store._readBinding(root, folder)!;
  }

  /// 批量声明式 upsert；序号是整批落库后统一归一的目标排序值，
  /// 不是逐条调用 [bindFolder] 插入槽位。同批重复 `(root, folder)` 拒绝。
  List<LocalFavoriteGroupBinding> bindFolders(
      Iterable<LocalFavoriteGroupBindingSpec> specs) {
    _ensureActive();
    final affectedGroups = <String>{};
    final prepared = <({
      String root,
      String folder,
      String groupId,
      int order,
      String incarnation,
      String evidence
    })>[];
    final seen = <String>{};
    for (final spec in specs) {
      final root = _store._requireRootKey(spec.storageRootKey);
      final folder = _store._requireFolderName(spec.folderName);
      final group = _store._requireGroup(spec.groupId);
      if (!seen.add('$root\u0000$folder')) {
        throw const LocalFavoriteGroupBindingException('同一批 binding 中出现重复的根+夹');
      }
      affectedGroups.add(group.groupId);
      final previous = _store._readBinding(root, folder);
      if (previous != null) affectedGroups.add(previous.groupId);
      prepared.add((
        root: root,
        folder: folder,
        groupId: group.groupId,
        order: spec.folderOrder,
        incarnation: spec.incarnation,
        evidence: spec.evidence,
      ));
    }
    for (final entry in prepared) {
      _db.execute(
        'INSERT INTO bindings(storage_root_key, folder_name, group_id, '
        'folder_order, incarnation, evidence, created_at, updated_at) '
        'VALUES(?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(storage_root_key, folder_name) DO UPDATE SET '
        'group_id = excluded.group_id, folder_order = excluded.folder_order, '
        'incarnation = excluded.incarnation, evidence = excluded.evidence, '
        'updated_at = excluded.updated_at',
        [
          entry.root,
          entry.folder,
          entry.groupId,
          entry.order,
          entry.incarnation,
          entry.evidence,
          _now,
          _now
        ],
      );
    }
    for (final groupId in affectedGroups) {
      _store._normalizeFolderOrdersInGroup(groupId);
    }
    if (prepared.isNotEmpty) _changed = true;
    return [
      for (final entry in prepared)
        _store._readBinding(entry.root, entry.folder)!,
    ];
  }

  /// 组内夹排序；必须完整覆盖该 `(根, 组)`。
  List<LocalFavoriteGroupBinding> reorderFolders({
    required String storageRootKey,
    required String groupId,
    required List<String> orderedFolderNames,
  }) {
    _ensureActive();
    final root = _store._requireRootKey(storageRootKey);
    final group = _store._requireGroup(groupId);
    final current = _store._readBindings(rootKey: root, groupId: group.groupId);
    final names = orderedFolderNames.map((e) => e.trim()).toList();
    final currentNames = current.map((binding) => binding.folderName).toSet();
    if (names.length != currentNames.length ||
        names.toSet().length != names.length ||
        !names.toSet().containsAll(currentNames)) {
      throw const LocalFavoriteGroupOrderException('夹排序必须完整且不重复地覆盖该根该组的夹');
    }
    for (var index = 0; index < names.length; index++) {
      _db.execute(
        'UPDATE bindings SET folder_order = ?, updated_at = ? '
        'WHERE storage_root_key = ? AND folder_name = ?',
        [index, _now, root, names[index]],
      );
    }
    _changed = true;
    return _store._readBindings(rootKey: root, groupId: group.groupId);
  }

  /// 删除单条 binding；返回是否真的删掉。
  bool unbindFolder({
    required String storageRootKey,
    required String folderName,
  }) {
    _ensureActive();
    final root = _store._requireRootKey(storageRootKey);
    final folder = _store._requireFolderName(folderName);
    final removed = _db.select(
      'SELECT group_id FROM bindings WHERE storage_root_key = ? AND folder_name = ?',
      [root, folder],
    );
    if (removed.isEmpty) return false;
    _db.execute(
      'DELETE FROM bindings WHERE storage_root_key = ? AND folder_name = ?',
      [root, folder],
    );
    _store._normalizeFolderOrdersInGroup(
        (removed.first['group_id'] as String?) ?? localFavoriteDefaultGroupId);
    _changed = true;
    return true;
  }

  /// 只清某一根上确实缺失的 binding；未传入的根一律不动。
  List<LocalFavoriteGroupBinding> pruneMissingBindings({
    required String storageRootKey,
    required Iterable<String> existingFolderNames,
  }) {
    _ensureActive();
    final root = _store._requireRootKey(storageRootKey);
    final existing = <String>{
      for (final name in existingFolderNames)
        if (normalizeFavoriteFolderName(name) != null)
          normalizeFavoriteFolderName(name)!,
    };
    final removed = <LocalFavoriteGroupBinding>[];
    for (final binding in _store._readBindings(rootKey: root)) {
      if (existing.contains(binding.folderName)) continue;
      _db.execute(
        'DELETE FROM bindings WHERE storage_root_key = ? AND folder_name = ?',
        [root, binding.folderName],
      );
      removed.add(binding);
    }
    if (removed.isEmpty) return const <LocalFavoriteGroupBinding>[];
    for (final groupId in removed.map((e) => e.groupId).toSet()) {
      _store._normalizeFolderOrdersInGroup(groupId);
    }
    _changed = true;
    return removed;
  }

  /// upsert 导入映射 `(originId, sourceGroupId) → targetGroupId`；键已存在则复用。
  LocalFavoriteImportGroupMapping upsertImportMapping({
    required String originId,
    required String sourceGroupId,
    required String targetGroupId,
  }) {
    _ensureActive();
    final origin = _store._requireOriginId(originId);
    final source = _store._requireSourceGroupId(sourceGroupId);
    final target = _store._requireGroup(targetGroupId);
    _db.execute(
      'INSERT INTO import_mappings(origin_id, source_group_id, '
      'target_group_id, created_at, updated_at) VALUES(?, ?, ?, ?, ?) '
      'ON CONFLICT(origin_id, source_group_id) DO UPDATE SET '
      'target_group_id = excluded.target_group_id, '
      'updated_at = excluded.updated_at',
      [origin, source, target.groupId, _now, _now],
    );
    _changed = true;
    return _store._readMapping(origin, source)!;
  }

  /// 批量 upsert 映射；同批重复键直接拒绝。
  List<LocalFavoriteImportGroupMapping> upsertImportMappings(
      Iterable<LocalFavoriteImportMappingSpec> specs) {
    _ensureActive();
    final prepared = <({String origin, String source, String target})>[];
    final seen = <String>{};
    for (final spec in specs) {
      final origin = _store._requireOriginId(spec.originId);
      final source = _store._requireSourceGroupId(spec.sourceGroupId);
      final target = _store._requireGroup(spec.targetGroupId);
      if (!seen.add('$origin\u0000$source')) {
        throw const LocalFavoriteGroupBindingException('同一批映射中出现重复的来源组键');
      }
      prepared.add((origin: origin, source: source, target: target.groupId));
    }
    for (final entry in prepared) {
      _db.execute(
        'INSERT INTO import_mappings(origin_id, source_group_id, '
        'target_group_id, created_at, updated_at) VALUES(?, ?, ?, ?, ?) '
        'ON CONFLICT(origin_id, source_group_id) DO UPDATE SET '
        'target_group_id = excluded.target_group_id, '
        'updated_at = excluded.updated_at',
        [entry.origin, entry.source, entry.target, _now, _now],
      );
    }
    if (prepared.isNotEmpty) _changed = true;
    return [
      for (final entry in prepared)
        _store._readMapping(entry.origin, entry.source)!,
    ];
  }

  /// 导入/重建用：按 spec upsert 一个组（存在则改名称与序，不存在则插入）。
  ///
  /// 与 [createGroup] 的差别：**允许**命中既有 `groupId`。默认组只允许改名称/序，
  /// 不允许把别的 ID 提升成默认组。
  LocalFavoriteGroup upsertGroup(LocalFavoriteGroupSpec spec) {
    _ensureActive();
    final name = _store._requireGroupName(spec.displayName);
    final id = spec.groupId.trim();
    if (id.isEmpty) {
      throw const LocalFavoriteGroupNameInvalidException('组 ID 不能为空');
    }
    if (spec.isDefault && id != localFavoriteDefaultGroupId) {
      throw const LocalFavoriteGroupProtectedException('只有固定默认组 ID 可以标记为默认组');
    }
    final existing = _store._findGroup(id);
    if (existing == null) {
      if (id == localFavoriteDefaultGroupId) {
        throw const LocalFavoriteGroupProtectedException('默认组必须由 schema 建立');
      }
      _store._ensureNameAvailable(name);
      _db.execute(
        'INSERT INTO groups(group_id, display_name, group_order, is_default, '
        'created_at, updated_at) VALUES(?, ?, ?, 0, ?, ?)',
        [id, name, spec.groupOrder, _now, _now],
      );
    } else {
      // 默认组改名同样参与 NOCASE 唯一校验；先校验再写，避免裸 SQLite 异常。
      _store._ensureNameAvailable(name, exceptGroupId: id);
      _db.execute(
        'UPDATE groups SET display_name = ?, group_order = ?, updated_at = ? '
        'WHERE group_id = ?',
        [name, spec.groupOrder, _now, id],
      );
    }
    _store._normalizeGroupOrders();
    _changed = true;
    return _store._readGroupById(id);
  }

  /// 建 journal 记录（prepare 语义），同一 `op_id` 不同输入会被拒绝。
  LocalFavoriteGroupJournalEntry prepareJournal({
    required String opId,
    required String kind,
    required Map<String, Object?> input,
    String? legacySnapshotJson,
  }) {
    _ensureActive();
    final id = _store._requireOpId(opId);
    final operationKind = kind.trim();
    if (operationKind.isEmpty) {
      throw const LocalFavoriteGroupJournalException('journal kind 不能为空');
    }
    final digest = favoriteGroupDigest(input);
    final existing = _store._readJournal(id);
    if (existing != null) {
      if (existing.kind != operationKind || existing.inputDigest != digest) {
        throw LocalFavoriteGroupJournalException('同一 op_id 已存在不同输入，拒绝复用：$id',
            opId: id);
      }
      if (existing.phase.isTerminal && !_newlyCommittedJournals.contains(id)) {
        // 纯 prepare 仍幂等；同事务若前后另有结构写入，由提交入口整体拒绝。
        _replayedTerminalOpId ??= id;
      }
      return existing;
    }
    _db.execute(
      'INSERT INTO group_ops(op_id, kind, phase, input_json, input_digest, '
      'legacy_snapshot_json, receipt_json, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, NULL, ?, ?)',
      [
        id,
        operationKind,
        LocalFavoriteGroupJournalPhase.prepared.name,
        canonicalFavoriteGroupJson(input),
        digest,
        legacySnapshotJson,
        _now,
        _now
      ],
    );
    return _store._readJournal(id)!;
  }

  /// 推进 journal 阶段（只前进，不回退），可同时写 receipt 与大快照。
  LocalFavoriteGroupJournalEntry advanceJournal(
    String opId,
    LocalFavoriteGroupJournalPhase phase, {
    Map<String, Object?>? receipt,
    String? legacySnapshotJson,
  }) {
    _ensureActive();
    final id = _store._requireOpId(opId);
    final existing = _store._readJournal(id);
    if (existing == null) {
      throw LocalFavoriteGroupJournalException('journal 记录不存在：$id', opId: id);
    }
    if (phase.rank < existing.phase.rank) {
      throw LocalFavoriteGroupJournalException(
          'journal 阶段不能回退：${existing.phase.name} → ${phase.name}',
          opId: id);
    }
    if (existing.phase.isTerminal && phase != existing.phase) {
      throw LocalFavoriteGroupJournalException('已提交的 journal 不可再推进', opId: id);
    }
    final receiptJson = _store._resolveJournalReceipt(existing, phase, receipt);
    final snapshotJson = legacySnapshotJson ?? existing.legacySnapshotJson;
    if (existing.phase.isTerminal &&
        snapshotJson != existing.legacySnapshotJson) {
      throw LocalFavoriteGroupJournalException('已提交的 journal 不可修改大快照',
          opId: id);
    }
    if (phase == existing.phase &&
        existing.legacySnapshotJson != null &&
        snapshotJson != existing.legacySnapshotJson) {
      throw LocalFavoriteGroupJournalException('同一 journal 阶段的恢复快照不可覆盖',
          opId: id);
    }
    if (existing.phase.isTerminal) {
      if (!_newlyCommittedJournals.contains(id)) {
        _replayedTerminalOpId ??= id;
      }
    } else if (phase.isTerminal) {
      _newlyCommittedJournals.add(id);
    }
    if (phase == existing.phase &&
        receiptJson == existing.receiptJson &&
        snapshotJson == existing.legacySnapshotJson) {
      return existing;
    }
    _db.execute(
      'UPDATE group_ops SET phase = ?, receipt_json = ?, '
      'legacy_snapshot_json = ?, updated_at = ? WHERE op_id = ?',
      [phase.name, receiptJson, snapshotJson, _now, id],
    );
    return _store._readJournal(id)!;
  }

  /// terminal 清理：只允许对已 `committed` 的记录做，重复调用幂等。
  LocalFavoriteGroupJournalEntry finalizeJournal(
    String opId, {
    Map<String, Object?>? receipt,
  }) {
    _ensureActive();
    final id = _store._requireOpId(opId);
    final existing = _store._readJournal(id);
    if (existing == null) {
      throw LocalFavoriteGroupJournalException('journal 记录不存在：$id', opId: id);
    }
    if (!existing.phase.isTerminal) {
      throw LocalFavoriteGroupJournalException(
          'journal 尚未提交，不能清理：${existing.phase.name}',
          opId: id);
    }
    final receiptJson =
        _store._resolveJournalReceipt(existing, existing.phase, receipt) ??
            canonicalFavoriteGroupJson(<String, Object?>{
              'op_id': existing.opId,
              'kind': existing.kind,
              'result': 'committed',
              'input_digest': existing.inputDigest,
            });
    if (existing.inputJson == '{}' &&
        existing.legacySnapshotJson == null &&
        existing.receiptJson == receiptJson) {
      return existing;
    }
    _db.execute(
      'UPDATE group_ops SET input_json = ?, legacy_snapshot_json = NULL, '
      'receipt_json = ?, updated_at = ? WHERE op_id = ?',
      ['{}', receiptJson, _now, id],
    );
    return _store._readJournal(id)!;
  }

  /// 读取单条 journal；与写入方法使用相同的事务生命周期门禁。
  LocalFavoriteGroupJournalEntry? findJournal(String opId) {
    _ensureActive();
    return _store._readJournal(_store._requireOpId(opId));
  }

  /// 全部 pending journal（未 committed），按创建时间升序。
  List<LocalFavoriteGroupJournalEntry> listPendingJournals() {
    _ensureActive();
    return _db
        .select(
            'SELECT * FROM group_ops WHERE phase != ? ORDER BY created_at, op_id',
            [LocalFavoriteGroupJournalPhase.committed.name])
        .map(_store._readJournalRow)
        .toList(growable: false);
  }
}
