// 收藏分组（组 → 夹 → 漫画 中的“组”）的独立元数据模型。
//
// 本文件只放纯数据与纯函数：不打开数据库、不读取全局设置、不访问环境根。
// 存储与事务见 `local_favorite_groups_store.dart`。
//
// 术语：
// - **组（group）**：本文件新增的层级，归属信息存在独立 sidecar
//   `local_favorite_groups.db` 中，绝不复用 legacy 库里的“夹”表 `FavGroup`。
// - **夹（folder）**：legacy 收藏库里的**表名**（`local_favorite.db` 一表一夹）。
//   夹本身没有稳定 ID，因此 binding 以“规范化物理根 + 夹名”为身份。
// - **binding**：某个物理受管根里某个夹属于哪个组。没有 binding 的夹按默认组解释。

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// sidecar 文件名；由服务层放到当前受管根下，本包不拼接环境路径。
const String localFavoriteGroupsDatabaseFileName = 'local_favorite_groups.db';

/// sidecar 的 schema 版本，写入 SQLite 的 `PRAGMA user_version`。
const int localFavoriteGroupsSchemaVersion = 1;

/// 便携元数据（`local_favorite_groups.json`）的格式版本，由导出方写入包内。
const int localFavoriteGroupsFormatVersion = 1;

/// 默认组的固定 ID：业务上不可删除，允许改名与手动排序。
const String localFavoriteDefaultGroupId = 'default';

/// 默认组的初始显示名；可被用户改写，也可在全新导入时采用包内名称。
const String localFavoriteDefaultGroupName = '默认';

/// 组 ID 前缀，便于日志与人工排查时区分“组 ID”和“夹名”。
const String localFavoriteGroupIdPrefix = 'grp_';

/// legacy 库里的元数据表名。它们不是收藏夹，禁止登记 binding。
const Set<String> localFavoriteReservedFolderNames = <String>{
  'folder_sync',
  'folder_order',
  'folder_meta',
};

/// journal 的操作类型常量。仅作为约定，存储层接受任意非空 kind，
/// 以便 F2 追加新协议而不改本文件。
const String localFavoriteGroupJournalKindCreateGroup = 'create_group';
const String localFavoriteGroupJournalKindRenameGroup = 'rename_group';
const String localFavoriteGroupJournalKindReorderGroups = 'reorder_groups';
const String localFavoriteGroupJournalKindDeleteGroup = 'delete_group';
const String localFavoriteGroupJournalKindMoveFolder = 'move_folder';
const String localFavoriteGroupJournalKindCopyFolder = 'copy_folder';
const String localFavoriteGroupJournalKindRenameFolder = 'rename_folder';
const String localFavoriteGroupJournalKindDeleteFolder = 'delete_folder';
const String localFavoriteGroupJournalKindImportPackage = 'import_package';

/// 把物理受管根规范成比较用的绝对路径。
///
/// 只做与语义无关的归一：转义为绝对路径、折叠 `.`/`..` 与重复分隔符、去掉末尾
/// 分隔符；Windows 上路径大小写不敏感，故统一小写。**不**解析符号链接，也**不**
/// 假设路径存在。
String normalizeFavoriteGroupStorageRootPath(String rootPath) {
  final raw = rootPath.trim();
  if (raw.isEmpty) {
    throw ArgumentError.value(rootPath, 'rootPath', '受管根路径不能为空');
  }
  var normalized = p.normalize(p.absolute(raw));
  if (Platform.isWindows) {
    normalized = normalized.replaceAll('/', r'\');
    while (normalized.length > 1 && normalized.endsWith(r'\')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized.toLowerCase();
  }
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

/// binding 的根身份：规范化物理根的 sha256（十六进制）。
///
/// 用摘要而非原始路径，原因有三：
/// 1. 同一个物理根在 `currentOnly` / `currentAndOriginal` / `originalOnly`
///    三种模式下必须得到同一个 key，不能靠“current/original”标签区分；
/// 2. 便携元数据可以携带本根归属而不泄露用户绝对路径；
/// 3. 根搬迁（同一目录换盘符/换挂载点）与“换了一个根”能明确区分开。
String favoriteGroupStorageRootKey(String rootPath) {
  final normalized = normalizeFavoriteGroupStorageRootPath(rootPath);
  return sha256.convert(utf8.encode(normalized)).toString();
}

/// 组显示名归一：去首尾空白。空串返回 null，由调用方决定抛哪种领域异常。
String? normalizeFavoriteGroupName(String? raw) {
  final value = raw?.trim() ?? '';
  return value.isEmpty ? null : value;
}

/// 与 SQLite `NOCASE` **等价**的折叠：只折叠 ASCII `A-Z`。
///
/// 为什么不直接用 `toLowerCase()`：Dart 的 `toLowerCase` 会折叠非 ASCII 字符
/// （例如 `İ`→`i̇`），而 SQLite 内置 `NOCASE` 只处理 ASCII。两者混用会出现
/// “库内唯一索引允许、Dart 侧却判定重名”的分裂。需要与唯一索引一致的地方
/// （快照里的按名查组）必须用本函数。
String asciiLowerFavoriteGroupName(String value) {
  final buffer = StringBuffer();
  for (final unit in value.codeUnits) {
    if (unit >= 0x41 && unit <= 0x5A) {
      buffer.writeCharCode(unit + 0x20);
    } else {
      buffer.writeCharCode(unit);
    }
  }
  return buffer.toString();
}

/// 夹名归一：**不去空白**。
///
/// 夹的身份就是 legacy 库里的表名，任何字符改动都会指向另一张表；这里只拒绝
/// 空名、SQLite 内部保留前缀与 legacy 元数据表名，其余原样返回。
String? normalizeFavoriteFolderName(String? raw) {
  final value = raw ?? '';
  if (value.trim().isEmpty) {
    return null;
  }
  final lower = asciiLowerFavoriteGroupName(value);
  if (lower.startsWith('sqlite_')) {
    return null;
  }
  if (localFavoriteReservedFolderNames.contains(lower)) {
    return null;
  }
  return value;
}

/// 稳定摘要：对规范化 JSON 取 sha256。
///
/// journal 用它比对“prepare 时的输入”与“恢复时现场输入”是否同一份操作，
/// 因此编码必须与 Map 的插入顺序无关。
String favoriteGroupDigest(Object? value) =>
    sha256.convert(utf8.encode(canonicalFavoriteGroupJson(value))).toString();

/// 与插入顺序无关的 JSON 编码：对象键按字符串升序递归排序。
///
/// 只接受可 JSON 编码的值；不可编码时按 `jsonEncode` 的规则抛异常。
String canonicalFavoriteGroupJson(Object? value) =>
    jsonEncode(_canonicalizeFavoriteGroupValue(value));

Object? _canonicalizeFavoriteGroupValue(Object? value) {
  if (value is Map) {
    final entries = <MapEntry<String, Object?>>[
      for (final entry in value.entries)
        MapEntry(entry.key.toString(), entry.value),
    ]..sort((a, b) => a.key.compareTo(b.key));
    return <String, Object?>{
      for (final entry in entries)
        entry.key: _canonicalizeFavoriteGroupValue(entry.value),
    };
  }
  if (value is Iterable) {
    return <Object?>[
      for (final item in value) _canonicalizeFavoriteGroupValue(item),
    ];
  }
  return value;
}

/// 一个组。`groupId` 稳定，`displayName` 只是可改的展示文本，绝不作为身份。
class LocalFavoriteGroup {
  const LocalFavoriteGroup({
    required this.groupId,
    required this.displayName,
    required this.groupOrder,
    required this.isDefault,
    required this.createdAtMillis,
    required this.updatedAtMillis,
  });

  final String groupId;
  final String displayName;
  final int groupOrder;
  final bool isDefault;
  final int createdAtMillis;
  final int updatedAtMillis;

  LocalFavoriteGroup copyWith({
    String? displayName,
    int? groupOrder,
    int? updatedAtMillis,
  }) {
    return LocalFavoriteGroup(
      groupId: groupId,
      displayName: displayName ?? this.displayName,
      groupOrder: groupOrder ?? this.groupOrder,
      isDefault: isDefault,
      createdAtMillis: createdAtMillis,
      updatedAtMillis: updatedAtMillis ?? this.updatedAtMillis,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LocalFavoriteGroup &&
      other.groupId == groupId &&
      other.displayName == displayName &&
      other.groupOrder == groupOrder &&
      other.isDefault == isDefault &&
      other.createdAtMillis == createdAtMillis &&
      other.updatedAtMillis == updatedAtMillis;

  @override
  int get hashCode => Object.hash(groupId, displayName, groupOrder, isDefault,
      createdAtMillis, updatedAtMillis);

  @override
  String toString() =>
      'LocalFavoriteGroup($groupId, $displayName, order=$groupOrder, default=$isDefault)';
}

/// 一条“某根里的某夹属于某组”的绑定。
///
/// 同一夹名在不同根上是**不同** binding；跨根的显示归属由服务层按主库优先决定，
/// 存储层只保证同名夹在各根上的绑定互不串改。
class LocalFavoriteGroupBinding {
  const LocalFavoriteGroupBinding({
    required this.storageRootKey,
    required this.folderName,
    required this.groupId,
    required this.folderOrder,
    required this.updatedAtMillis,
    this.incarnation = '',
    this.evidence = '',
  });

  final String storageRootKey;
  final String folderName;
  final String groupId;

  /// 组内夹序，作用域是 `(storageRootKey, groupId)`，与组序相互独立。
  final int folderOrder;

  /// 本应用创建该夹时写入的实例标记；legacy 无稳定夹 ID，空串表示“只见其名”。
  final String incarnation;

  /// 归属证据，例如 `observed` / `created` / `imported`；仅用于排查，不参与判定。
  final String evidence;
  final int updatedAtMillis;

  LocalFavoriteGroupBinding copyWith({
    String? groupId,
    int? folderOrder,
    String? incarnation,
    String? evidence,
    int? updatedAtMillis,
  }) {
    return LocalFavoriteGroupBinding(
      storageRootKey: storageRootKey,
      folderName: folderName,
      groupId: groupId ?? this.groupId,
      folderOrder: folderOrder ?? this.folderOrder,
      incarnation: incarnation ?? this.incarnation,
      evidence: evidence ?? this.evidence,
      updatedAtMillis: updatedAtMillis ?? this.updatedAtMillis,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LocalFavoriteGroupBinding &&
      other.storageRootKey == storageRootKey &&
      other.folderName == folderName &&
      other.groupId == groupId &&
      other.folderOrder == folderOrder &&
      other.incarnation == incarnation &&
      other.evidence == evidence &&
      other.updatedAtMillis == updatedAtMillis;

  @override
  int get hashCode => Object.hash(storageRootKey, folderName, groupId,
      folderOrder, incarnation, evidence, updatedAtMillis);

  @override
  String toString() =>
      'LocalFavoriteGroupBinding($storageRootKey, $folderName -> $groupId @$folderOrder)';
}

/// 便携导入映射：`(包来源 origin_id, 包内组 ID)` → 本机组 ID。
///
/// 键不含组名，因此“同 ID 改名”与“不同 ID 同名”不会互相污染身份；
/// 删组时本表随组库事务一起改指默认组，避免恢复后复活已删组。
class LocalFavoriteImportGroupMapping {
  const LocalFavoriteImportGroupMapping({
    required this.originId,
    required this.sourceGroupId,
    required this.targetGroupId,
    required this.createdAtMillis,
    required this.updatedAtMillis,
  });

  final String originId;
  final String sourceGroupId;
  final String targetGroupId;
  final int createdAtMillis;
  final int updatedAtMillis;

  @override
  bool operator ==(Object other) =>
      other is LocalFavoriteImportGroupMapping &&
      other.originId == originId &&
      other.sourceGroupId == sourceGroupId &&
      other.targetGroupId == targetGroupId &&
      other.createdAtMillis == createdAtMillis &&
      other.updatedAtMillis == updatedAtMillis;

  @override
  int get hashCode => Object.hash(
      originId, sourceGroupId, targetGroupId, createdAtMillis, updatedAtMillis);

  @override
  String toString() =>
      'LocalFavoriteImportGroupMapping($originId/$sourceGroupId -> $targetGroupId)';
}

/// journal 阶段。顺序单调前进，不允许回退：
///
/// `prepared` → （逐物理库提交）→ `legacyApplied` →（组库提交 binding/顺序）
/// → `metadataCommitted` →（收据确立）→ `committed`。
///
/// 只有 `committed` 允许清理大快照与删除记录；早于它的记录必须在重启后按
/// 输入摘要继续完成或明确报冲突，不能静默丢弃。
enum LocalFavoriteGroupJournalPhase {
  prepared,
  legacyApplied,
  metadataCommitted,
  committed;

  /// 阶段序号，用于拒绝回退。
  int get rank => index;

  /// 是否已确立提交决定；为 true 时不得再补做旧输入。
  bool get isTerminal => this == LocalFavoriteGroupJournalPhase.committed;

  static LocalFavoriteGroupJournalPhase parse(String raw) {
    for (final phase in LocalFavoriteGroupJournalPhase.values) {
      if (phase.name == raw) {
        return phase;
      }
    }
    throw FormatException('未知的收藏组 journal 阶段：$raw');
  }
}

/// 一条持久化 journal 记录（跨 legacy 库 + 组库的操作协调单元）。
///
/// 本记录归组库 sidecar 所有，但它**不是**跨库原子性的证明：legacy 库与 sidecar
/// 是两个连接、两次提交，进程在中间崩溃时只能靠本记录恢复。
class LocalFavoriteGroupJournalEntry {
  const LocalFavoriteGroupJournalEntry({
    required this.opId,
    required this.kind,
    required this.phase,
    required this.inputJson,
    required this.inputDigest,
    required this.createdAtMillis,
    required this.updatedAtMillis,
    this.receiptJson,
    this.legacySnapshotJson,
  });

  final String opId;
  final String kind;
  final LocalFavoriteGroupJournalPhase phase;

  /// prepare 时的不可变输入（JSON）；terminal 清理后为 `{}`。
  final String inputJson;

  /// 输入摘要；清理大快照后仍保留，供幂等判断。
  final String inputDigest;

  /// legacy 侧行快照 / schema 摘要（由 F2 写入并自行编码）；terminal 清理后为 null。
  final String? legacySnapshotJson;

  /// 提交收据（JSON）。为空表示尚未确立提交决定。
  final String? receiptJson;
  final int createdAtMillis;
  final int updatedAtMillis;

  bool get isPending => !phase.isTerminal;

  Map<String, Object?> get input =>
      (jsonDecode(inputJson) as Map).cast<String, Object?>();

  Map<String, Object?>? get receipt {
    final raw = receiptJson;
    if (raw == null) return null;
    return (jsonDecode(raw) as Map).cast<String, Object?>();
  }

  @override
  bool operator ==(Object other) =>
      other is LocalFavoriteGroupJournalEntry &&
      other.opId == opId &&
      other.kind == kind &&
      other.phase == phase &&
      other.inputJson == inputJson &&
      other.inputDigest == inputDigest &&
      other.legacySnapshotJson == legacySnapshotJson &&
      other.receiptJson == receiptJson &&
      other.createdAtMillis == createdAtMillis &&
      other.updatedAtMillis == updatedAtMillis;

  @override
  int get hashCode => Object.hash(opId, kind, phase, inputJson, inputDigest,
      legacySnapshotJson, receiptJson, createdAtMillis, updatedAtMillis);

  @override
  String toString() =>
      'LocalFavoriteGroupJournalEntry($opId, $kind, ${phase.name})';
}

/// 批量写入用的组规格（导入 / 重建时由 F2 组装）。
///
/// `isDefault` 只允许出现在默认组上：本机默认组 ID 固定，导入方不得把包内的
/// 普通组提升成本机默认组。
class LocalFavoriteGroupSpec {
  const LocalFavoriteGroupSpec({
    required this.groupId,
    required this.displayName,
    required this.groupOrder,
    this.isDefault = false,
  });

  final String groupId;
  final String displayName;
  final int groupOrder;
  final bool isDefault;
}

/// 批量写入用的 binding 规格。
class LocalFavoriteGroupBindingSpec {
  const LocalFavoriteGroupBindingSpec({
    required this.storageRootKey,
    required this.folderName,
    required this.groupId,
    required this.folderOrder,
    this.incarnation = '',
    this.evidence = '',
  });

  final String storageRootKey;
  final String folderName;
  final String groupId;
  final int folderOrder;
  final String incarnation;
  final String evidence;
}

/// 批量写入用的导入映射规格。
class LocalFavoriteImportMappingSpec {
  const LocalFavoriteImportMappingSpec({
    required this.originId,
    required this.sourceGroupId,
    required this.targetGroupId,
  });

  final String originId;
  final String sourceGroupId;
  final String targetGroupId;
}

/// 组结构操作请求的 journal 完成参数。
///
/// 传入后，该操作在**同一个 sidecar 事务**里既落 binding/组变更、又推进 journal
/// 阶段并写入 receipt；不传则只做组库变更。跨库协议的“先 prepare、逐库提交、
/// 再决定”由 F2 组织，本类不代替它。
///
/// [phase] 默认 [LocalFavoriteGroupJournalPhase.metadataCommitted]（组库已落盘、
/// 但尚未确立最终提交决定）；当 F2 把“组库提交”作为最后一步时，可显式传
/// [LocalFavoriteGroupJournalPhase.committed] 让同一事务直接确立提交。
class LocalFavoriteGroupJournalCommit {
  const LocalFavoriteGroupJournalCommit({
    required this.opId,
    this.phase = LocalFavoriteGroupJournalPhase.metadataCommitted,
    this.receipt,
  });

  final String opId;
  final LocalFavoriteGroupJournalPhase phase;
  final Map<String, Object?>? receipt;
}

/// 删组结果：迁移到默认组的规模，供服务层决定通知与日志。
class LocalFavoriteGroupDeletion {
  const LocalFavoriteGroupDeletion({
    required this.groupId,
    required this.migratedBindingCount,
    required this.migratedMappingCount,
    required this.affectedRootKeys,
  });

  final String groupId;
  final int migratedBindingCount;
  final int migratedMappingCount;

  /// 涉及到的根；包含本次不可见的休眠根。
  final List<String> affectedRootKeys;
}

/// 一次批量写入后的已提交状态。
class LocalFavoriteGroupWriteOutcome {
  const LocalFavoriteGroupWriteOutcome({
    required this.groups,
    required this.bindings,
    required this.mappings,
  });

  final List<LocalFavoriteGroup> groups;
  final List<LocalFavoriteGroupBinding> bindings;
  final List<LocalFavoriteImportGroupMapping> mappings;
}

/// 收藏组错误的公共基类。
///
/// [code] 稳定、可被 UI/日志/测试直接比对；[message] 是中文人读文本；
/// [retryable] 只表示**按真实恢复能力**重试同一操作是否可能成功（例如存储被占用、
/// 恢复未完成）；不要把“业务上不允许”当成可重试。[opId] 指向 durable 操作，
/// 让调用方可以用同一 `op_id` 重试或查询 journal 状态。
///
/// 子类必须保持 const 构造，便于上层用 `const` 构造与测试直接比对。
sealed class LocalFavoriteGroupException implements Exception {
  const LocalFavoriteGroupException(
    this.code,
    this.message, {
    this.retryable = false,
    this.opId,
  });

  final String code;
  final String message;

  /// 该操作是否可能通过重试成功。默认 false：业务规则类失败重试也不会变好。
  final bool retryable;

  /// 关联的 durable 操作 ID；与 journal 的 `op_id` 相同，非持久操作时为 null。
  final String? opId;

  @override
  String toString() => 'LocalFavoriteGroupException($code): $message'
      '${opId == null ? '' : ' [op=$opId]'}'
      '${retryable ? ' (retryable)' : ''}';
}

/// sidecar 打不开、版本不支持、文件被占用等存储层问题。
///
/// 只有“暂时性”的存储问题（文件被占用、事务忙、恢复未完成）才应传
/// `retryable: true`；路径非法、版本不支持等属于永久失败。
class LocalFavoriteGroupStorageException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupStorageException(
    super.code,
    super.message, {
    super.retryable,
    super.opId,
  });
}

/// 组不存在（可能已被并发删除）。
class LocalFavoriteGroupNotFoundException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupNotFoundException(String message, {String? opId})
      : super('group_not_found', message, opId: opId);
}

/// 默认组受保护：删除入口与业务 API 都必须拒绝。
class LocalFavoriteGroupProtectedException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupProtectedException(String message, {String? opId})
      : super('group_protected', message, opId: opId);
}

/// 组名非法（空、仅空白）。
class LocalFavoriteGroupNameInvalidException
    extends LocalFavoriteGroupException {
  const LocalFavoriteGroupNameInvalidException(String message, {String? opId})
      : super('group_name_invalid', message, opId: opId);
}

/// 组名与已有组按 SQLite NOCASE 语义重名。
class LocalFavoriteGroupNameConflictException
    extends LocalFavoriteGroupException {
  const LocalFavoriteGroupNameConflictException(String message, {String? opId})
      : super('group_name_conflict', message, opId: opId);
}

/// 排序输入非法（缺 ID、含未知 ID、重复 ID）。
class LocalFavoriteGroupOrderException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupOrderException(String message, {String? opId})
      : super('group_order_invalid', message, opId: opId);
}

/// binding 非法（空夹名、保留表名）。
class LocalFavoriteGroupBindingException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupBindingException(String message, {String? opId})
      : super('group_binding_invalid', message, opId: opId);
}

/// journal 阶段回退、op_id 复用、未提交就清理等协议冲突。
///
/// 默认**不可重试**：协议冲突需要人或上层显式裁决（例如换 op_id、先恢复）。
/// 若具体场景确认“重放同一 op 能自愈”，调用方应显式传 `retryable: true`。
class LocalFavoriteGroupJournalException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupJournalException(
    String message, {
    String? opId,
    bool retryable = false,
  }) : super('group_journal_conflict', message,
            opId: opId, retryable: retryable);
}

/// 组上下文正忙（另一操作在飞、根切换中、关闭中）；稍后重试同一操作可能成功。
class LocalFavoriteGroupBusyException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupBusyException(String message, {String? opId})
      : super('group_busy', message, retryable: true, opId: opId);
}

/// 组上下文不可用（sidecar 未打开、根不可达、已关闭）；需要上层重新解析根后重试。
class LocalFavoriteGroupUnavailableException
    extends LocalFavoriteGroupException {
  const LocalFavoriteGroupUnavailableException(String message, {String? opId})
      : super('group_unavailable', message, retryable: true, opId: opId);
}

/// 操作在 durable prepare 之前被取消；prepare 之后不允许再用本异常。
class LocalFavoriteGroupCancelledException extends LocalFavoriteGroupException {
  const LocalFavoriteGroupCancelledException(String message, {String? opId})
      : super('group_cancelled', message, retryable: true, opId: opId);
}
