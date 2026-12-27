/// Pixiv 下载根合并（合并到已有 Pixiv 库）的纯数据模型与常量。
///
/// 本文件只定义数据/常量/纯函数，不做 IO、不访问数据库、不持有运行时状态：
/// 预检（只读计划）、journal、报告、测试夹具都围绕这些模型序列化/比较。
/// 所有 `toJson` 返回可 `jsonEncode` 的普通 `Map`/`List`，`fromJson` 只做
/// 结构解析（未知/缺省的可选字段给保守默认值，不静默“修复”必填语义）。
/// 时间字段统一为 UTC epoch 毫秒（`int?`）。
///
/// 内容 manifest 的类型（[PixivForm]、[PixivEntityManifest]、[PixivManifestSummary]）
/// 定义在 `pixiv_library_merge_content.dart` 并由本文件 re-export，避免循环依赖：
/// content 是纯 dart:io 内核，models 才带 `isPixivDownloadedItem` 复用 import。
library;

import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/pixiv_library_merge_content.dart';

export 'package:picakeep/foundation/pixiv_library_merge_content.dart';

/// `MigrationTaskController` 的任务 kind（唯一来源，D/F 都引用这个常量）。
const String kPixivLibraryMergeTaskKind = 'pixiv_library_merge';

/// 活动 journal 的 schemaVersion（计划 §11.1）。
const int kPixivLibraryMergeJournalSchemaVersion = 1;

/// 持久报告的 schemaVersion（计划 §11.5）。
const int kPixivLibraryMergeReportSchemaVersion = 2;

/// 空间估算安全余量下限：64 MiB（计划 §4.2/§15）。
const int kPixivLibraryMergeMinSafetyMarginBytes = 64 * 1024 * 1024;

/// 空间估算安全余量百分比：5%。
const int kPixivLibraryMergeSafetyMarginPercent = 5;

/// `failedReason='publishIncomplete'` 时报告/页面固定给出的人工处置步骤。
///
/// 这里只描述操作边界，不自动执行任何动作：final 是已独占创建但写入/读回
/// 失败的文件，既不能当成功，也不能被应用自动删除、覆盖或重写。
const String kPixivLibraryMergePublishIncompleteHandlingSteps =
    '已保留源、staging 与 final 现场。请勿手工删除 journal；'
    '不要手工覆盖、清空或让应用重写该 final。'
    '可由用户或维护方人工保留/移走该 final 半成品（staging 同样保留）后，'
    '再次显式「继续合并」。恢复时只有 final 的内容完整等于源期望 manifest'
    '（zip/单图还需整文件 sha256 与字节数相等）才会认作已发布并继续登记；'
    '否则会继续停止，绝不自动删除、覆盖或重写 final。';

/// 与 `pixiv_download_migration.dart::_rowIsPixiv` 同口径的“是否 Pixiv 行”。
///
/// 优先使用可解析 `json` 的 [isPixivDownloadedItem]；`json` 缺失/不可解析
/// 的老式行才按 [isPixivDownloadId] 前缀兜底。这里不重复实现判据本体。
bool isPixivMergeDownloadRow({required String id, String? rawJson}) {
  final json = rawJson ?? '';
  if (json.isNotEmpty) {
    final parsed = parseDownloadedItemRecordJson(id, json);
    if (parsed != null && isPixivDownloadedItem(parsed)) return true;
  }
  return isPixivDownloadId(id);
}

final RegExp _workIdPattern = RegExp(r'^pixiv[0-9]+$');

/// 工作 ID 是否满足 `pixiv<illustId>`（illustId 为非空十进制数字）。
bool isPixivMergeWorkId(String id) => _workIdPattern.hasMatch(id);

/// 预检分类 / 执行结果 / 报告状态共用的状态枚举。
///
/// 预检：`move`（待迁移）、`duplicate`、`conflict`、`unprocessed`；
/// 执行后：`move` 收敛为 `success` 或 `failed`，其余保持不变。
/// 报告里的 `status` 使用同一枚举的 wire 名（`success/duplicate/conflict/...`）。
enum MergeItemState {
  move,
  success,
  duplicate,
  conflict,
  failed,
  unprocessed;

  String get wire => name;

  /// 仍在源根保留、不能删除源项的状态。
  bool get isRetained =>
      this == duplicate ||
      this == conflict ||
      this == failed ||
      this == unprocessed;

  /// 预检 `move` 或执行后 `success`（报告的可迁移/已迁移计数合并统计这两态）。
  bool get isMoveLike => this == move || this == success;

  static MergeItemState? tryParse(Object? value) {
    final wire = value?.toString();
    for (final state in MergeItemState.values) {
      if (state.wire == wire) return state;
    }
    return null;
  }
}

/// journal 里的细粒度执行阶段（计划 §8.1 状态机）。
///
/// [MergeItemPlan.state] 是用户可见分类/终态；`stage` 用来恢复时定位进行到
/// 哪一步。未开始的非 move 项 `stage` 为 null。
enum MergeItemStage {
  planned,
  stagingCopying,
  stagingCopied,
  stagingVerified,
  publishIntended,
  publishClaimed,
  published,
  targetRegisterIntended,
  targetRegistered,
  coverRegisterIntended,
  coverRegistered,
  sourceQuarantineIntended,
  sourceQuarantined,
  sourceRowDeleteIntended,
  sourceRowDeleted,
  sourceCleanupIntended,
  sourceCleaned,
  failed,
  blocked;

  String get wire => name;

  static MergeItemStage? tryParse(Object? value) {
    final wire = value?.toString();
    for (final stage in MergeItemStage.values) {
      if (stage.wire == wire) return stage;
    }
    return null;
  }
}

/// 源文件夹 → 目标文件夹映射的创建状态。
enum MergeFolderState {
  planned,
  created,
  failed;

  String get wire => name;

  static MergeFolderState fromWire(Object? value,
      {MergeFolderState fallback = MergeFolderState.planned}) {
    final wire = value?.toString();
    for (final state in MergeFolderState.values) {
      if (state.wire == wire) return state;
    }
    return fallback;
  }
}

/// 目标封面 owner 登记/读回状态（成功项必须为 [registered]）。
enum MergeCoverStatus {
  pending,
  failed,
  registered;

  String get wire => name;

  static MergeCoverStatus? tryParse(Object? value) {
    final wire = value?.toString();
    for (final status in MergeCoverStatus.values) {
      if (status.wire == wire) return status;
    }
    return null;
  }
}

/// 单项历史进度映射状态。
enum MergeHistoryMapStatus {
  mapped,
  skipped,
  notApplicable,
  failed;

  String get wire => name;

  static MergeHistoryMapStatus? tryParse(Object? value) {
    final wire = value?.toString();
    for (final status in MergeHistoryMapStatus.values) {
      if (status.wire == wire) return status;
    }
    return null;
  }
}

/// 合并 journal / 报告的大阶段名。
enum MergePhase {
  prepared,
  probing,
  folders,
  items,
  history,
  cutover,
  reporting,
  stopped,
  completed,
  failed,
  unknown;

  String get wire => name;

  static MergePhase fromWire(Object? value,
      {MergePhase fallback = MergePhase.unknown}) {
    final wire = value?.toString();
    for (final phase in MergePhase.values) {
      if (phase.wire == wire) return phase;
    }
    return fallback;
  }
}

/// 保留项所属的一侧（源根 / 目标根）。
enum MergeSide {
  source,
  target;

  String get wire => name;

  static MergeSide fromWire(Object? value,
      {MergeSide fallback = MergeSide.source}) {
    final wire = value?.toString();
    for (final side in MergeSide.values) {
      if (side.wire == wire) return side;
    }
    return fallback;
  }
}

/// `retainedItems[].kind`：统一保留索引的分类。
enum MergeRetainedKind {
  duplicate,
  conflict,
  failed,
  unprocessed,
  nonPixivRow,
  unknownEntry;

  String get wire => name;

  static MergeRetainedKind fromWire(
    Object? value, {
    MergeRetainedKind fallback = MergeRetainedKind.unknownEntry,
  }) {
    final wire = value?.toString();
    for (final kind in MergeRetainedKind.values) {
      if (kind.wire == wire) return kind;
    }
    return fallback;
  }
}

/// 稳定的原因码（wire 名不得随意改；新增码需按计划 §11.5 回写复审）。
///
/// 报告/保留项 JSON 里的 `reason` 是字符串 wire；本枚举只提供规范名称与
/// 中文说明。`moved` 是成功项的占位原因；其余均为保守失败/保留原因。
enum MergeReasonCode {
  moved('moved', '已迁移到目标库'),
  duplicateInTarget('duplicateInTarget', '目标库已有同 ID 且内容相同的作品，源项保留'),
  sourceIdVarianceConflict(
      'sourceIdVarianceConflict', '源库同 ID 存在内容或形态不同的多份，整组不导入'),
  targetSameIdDifferentContent(
      'targetSameIdDifferentContent', '目标库同 ID 的内容与源不同，不覆盖'),
  targetSameIdMultipleVersions(
      'targetSameIdMultipleVersions', '目标库同 ID 有多个不同版本，不自动选择'),
  targetRowBroken('targetRowBroken', '目标库同 ID 的行或实体损坏或缺失'),
  formMismatch('formMismatch', '源与目标形态不同，不能判重'),
  formUnsupported('formUnsupported', '不支持的实体形态或扩展名'),
  entityMissing('entityMissing', '实体不存在或无法解析'),
  entityUnreadable('entityUnreadable', '实体不可读（权限或 IO 错误）'),
  containsLink('containsLink', '实体或目录内含链接，不跟随也不导入'),
  emptyDirectory('emptyDirectory', '目录不含任何普通文件，不是完整作品'),
  pathInvalid('pathInvalid', '行路径越界或不符合直属子项规则'),
  idInvalid('idInvalid', '行 ID 不是 pixiv<illustId> 形式'),
  zipEncrypted('zipEncrypted', 'ZIP 已加密（传统加密或 AES），不解密、不导入'),
  zipCorrupt('zipCorrupt', 'ZIP 损坏、CRC 不符、截断或声明大小不符'),
  zipUnsafeEntry('zipUnsafeEntry', 'ZIP 条目路径不安全（zip-slip、控制字符等）'),
  zipDuplicateEntry('zipDuplicateEntry', 'ZIP 条目路径重复（含大小写不敏感重复）'),
  zipTooLarge('zipTooLarge', 'ZIP 单条或解压总量超过合并限额'),
  zipTooManyEntries('zipTooManyEntries', 'ZIP 条目数超过合并限额'),
  zipEmpty('zipEmpty', 'ZIP 为空或没有文件条目'),
  zipUnsupportedEntry('zipUnsupportedEntry', 'ZIP 含符号链接、特殊条目、多卷或不受支持的方法'),
  zipReadFailed('zipReadFailed', '读取 ZIP 失败'),
  targetNameOccupied('targetNameOccupied', '目标路径已被其它实体占用，不覆盖'),
  targetSameNameDifferentId('targetSameNameDifferentId', '目标同名但 ID 不同，不覆盖'),
  sameNameDifferentIdInPlan('sameNameDifferentIdInPlan', '同批多个不同 ID 候选占用同一目标名'),
  targetNameOccupiedAtPublish('targetNameOccupiedAtPublish', '发布前目标路径出现占用'),
  targetCoverRegistrationFailed('targetCoverRegistrationFailed', '目标封面登记或读回失败'),
  publishIncomplete('publishIncomplete', '已独占创建目标文件后写入或读回失败，需人工处置半成品'),
  sourceChanged('sourceChanged', '源实体或源行在合并过程中发生变化'),
  cleanupPending('cleanupPending', '源隔离实体删除未完成，可续跑清理'),
  stagingVerifyFailed('stagingVerifyFailed', 'staging 副本与源 manifest 不一致'),
  copyFailed('copyFailed', '复制实体失败'),
  targetExists('targetExists', 'worker 目标路径已存在，拒绝覆盖'),
  targetRowRegisterFailed('targetRowRegisterFailed', '目标 download 行登记失败'),
  stoppedByUser('stoppedByUser', '用户停止合并，未开始项保留'),
  sourceNonPixivRowRetained('sourceNonPixivRowRetained', '源库非 Pixiv 行原样保留'),
  sourceUnknownEntryRetained('sourceUnknownEntryRetained', '源根未引用项原样保留'),
  targetNonPixivRowRetained('targetNonPixivRowRetained', '目标库非 Pixiv 行原样保留'),
  targetUnknownEntryRetained('targetUnknownEntryRetained', '目标根未引用项原样保留'),
  unprocessed('unprocessed', '本轮未处理，保留在源根'),
  unknown('unknown', '未知原因');

  const MergeReasonCode(this.wire, this.message);

  final String wire;
  final String message;

  static MergeReasonCode? tryParse(Object? value) {
    final wire = value?.toString();
    for (final code in MergeReasonCode.values) {
      if (code.wire == wire) return code;
    }
    return null;
  }

  /// 把 wire 码翻译成中文说明；未知码原样返回（不伪造解释）。
  static String describe(Object? wire, {String? fallback}) {
    final code = tryParse(wire);
    if (code != null) return code.message;
    if (fallback != null && fallback.isNotEmpty) return fallback;
    if (wire == null || wire.toString().isEmpty) return '未知原因';
    return wire.toString();
  }
}

/// 源 `download` 行完整快照（id/title/subtitle/time/directory/size/json）。
///
/// 目标登记与源清理都按这份快照核对，不从可能被外部改写的当前行重读猜测。
class MergeSourceRowSnapshot {
  const MergeSourceRowSnapshot({
    required this.id,
    this.title = '',
    this.subtitle = '',
    this.time,
    required this.directory,
    this.size,
    this.json = '',
  });

  final String id;
  final String title;
  final String subtitle;
  final int? time;

  /// 原 `directory` 列值（相对名或位于所在 folder 的绝对路径）。
  final String directory;
  final num? size;
  final String json;

  factory MergeSourceRowSnapshot.fromRow(Map<String, Object?> row) {
    final rawTime = row['time'];
    final rawSize = row['size'];
    return MergeSourceRowSnapshot(
      id: row['id']?.toString() ?? '',
      title: row['title']?.toString() ?? '',
      subtitle: row['subtitle']?.toString() ?? '',
      time: rawTime is num
          ? rawTime.toInt()
          : int.tryParse(rawTime?.toString() ?? ''),
      directory: row['directory']?.toString() ?? '',
      size: rawSize is num ? rawSize : num.tryParse(rawSize?.toString() ?? ''),
      json: row['json']?.toString() ?? '',
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'title': title,
        'subtitle': subtitle,
        'time': time,
        'directory': directory,
        'size': size,
        'json': json,
      };

  factory MergeSourceRowSnapshot.fromJson(Map<String, Object?> json) {
    final rawTime = json['time'];
    final rawSize = json['size'];
    return MergeSourceRowSnapshot(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      subtitle: json['subtitle']?.toString() ?? '',
      time: rawTime is num
          ? rawTime.toInt()
          : int.tryParse(rawTime?.toString() ?? ''),
      directory: json['directory']?.toString() ?? '',
      size: rawSize is num ? rawSize : num.tryParse(rawSize?.toString() ?? ''),
      json: json['json']?.toString() ?? '',
    );
  }
}

/// 根级阻塞项（预检发现即拒绝整次合并，不是仅跳过某项）。
class MergeBlocker {
  const MergeBlocker({
    required this.code,
    required this.message,
    this.paths = const <String>[],
    this.detail,
  });

  final String code;
  final String message;

  /// 需要用户处理的路径（可为空）。
  final List<String> paths;

  /// 额外诊断/处理指引文本。
  final String? detail;

  Map<String, Object?> toJson() => <String, Object?>{
        'code': code,
        'message': message,
        'paths': paths,
        'detail': detail,
      };

  factory MergeBlocker.fromJson(Map<String, Object?> json) {
    return MergeBlocker(
      code: json['code']?.toString() ?? '',
      message: json['message']?.toString() ?? '',
      paths: _stringList(json['paths']),
      detail: json['detail']?.toString(),
    );
  }
}

/// 源 active folder → 目标 folder 的映射（root→root；新夹带新 UUID/名称/排序）。
class MergeFolderPlan {
  const MergeFolderPlan({
    required this.sourceFolderId,
    this.sourceName = '',
    required this.targetFolderId,
    this.targetName = '',
    this.targetPath = '',
    this.targetPosition,
    this.isNew = false,
    this.state = MergeFolderState.planned,
    this.createdByMerge = false,
    this.moveItemCount = 0,
    this.error,
  });

  final String sourceFolderId;
  final String sourceName;
  final String targetFolderId;
  final String targetName;

  /// 目标 root 内的相对路径（新夹的 name/path 同值；root 映射为 `.`）。
  final String targetPath;
  final int? targetPosition;

  /// 是否在目标库新建 folder（源 root→目标 root 为 false）。
  final bool isNew;
  final MergeFolderState state;

  /// 是否由本次 merge 创建/拥有（恢复时只清自己创建的空目录）。
  final bool createdByMerge;

  /// 该源 folder 中最终分类为 move 的项数（仅统计用）。
  final int moveItemCount;
  final String? error;

  Map<String, Object?> toJson() => <String, Object?>{
        'sourceFolderId': sourceFolderId,
        'sourceName': sourceName,
        'targetFolderId': targetFolderId,
        'targetName': targetName,
        'targetPath': targetPath,
        'targetPosition': targetPosition,
        'isNew': isNew,
        'state': state.wire,
        'createdByMerge': createdByMerge,
        'moveItemCount': moveItemCount,
        'error': error,
      };

  factory MergeFolderPlan.fromJson(Map<String, Object?> json) {
    return MergeFolderPlan(
      sourceFolderId: json['sourceFolderId']?.toString() ?? '',
      sourceName: json['sourceName']?.toString() ?? '',
      targetFolderId: json['targetFolderId']?.toString() ?? '',
      targetName: json['targetName']?.toString() ?? '',
      targetPath: json['targetPath']?.toString() ?? '',
      targetPosition: _readInt(json['targetPosition']),
      isNew: json['isNew'] == true,
      state: MergeFolderState.fromWire(json['state']),
      createdByMerge: json['createdByMerge'] == true,
      moveItemCount: _readInt(json['moveItemCount']) ?? 0,
      error: json['error']?.toString(),
    );
  }
}

/// 精确的旧/新本地复合历史 target 映射对（一份旧 source folder 行对应一个 newTarget）。
class MergeHistoryMapping {
  const MergeHistoryMapping({
    required this.oldTarget,
    required this.newTarget,
    this.itemKey,
    this.workId,
    this.sourceFolderId,
    this.targetFolderId,
    this.isDuplicate = false,
  });

  final String oldTarget;
  final String newTarget;
  final String? itemKey;
  final String? workId;
  final String? sourceFolderId;
  final String? targetFolderId;

  /// 是否 duplicate 项（映射到目标既有规范条目）。
  final bool isDuplicate;

  Map<String, Object?> toJson() => <String, Object?>{
        'oldTarget': oldTarget,
        'newTarget': newTarget,
        'itemKey': itemKey,
        'workId': workId,
        'sourceFolderId': sourceFolderId,
        'targetFolderId': targetFolderId,
        'isDuplicate': isDuplicate,
      };

  factory MergeHistoryMapping.fromJson(Map<String, Object?> json) {
    return MergeHistoryMapping(
      oldTarget: json['oldTarget']?.toString() ?? '',
      newTarget: json['newTarget']?.toString() ?? '',
      itemKey: json['itemKey']?.toString(),
      workId: json['workId']?.toString(),
      sourceFolderId: json['sourceFolderId']?.toString(),
      targetFolderId: json['targetFolderId']?.toString(),
      isDuplicate: json['isDuplicate'] == true,
    );
  }
}

/// 一条源作品 → 目标位置的映射快照（move 的新路径或 duplicate 的既有条目）。
class MergeTargetMap {
  const MergeTargetMap({
    required this.itemKey,
    required this.workId,
    required this.sourceFolderId,
    required this.targetFolderId,
    this.targetName,
    this.targetPath,
    this.targetRowId,
    this.oldTarget,
    this.newTarget,
    this.state = MergeItemState.move,
  });

  final String itemKey;
  final String workId;
  final String sourceFolderId;
  final String targetFolderId;
  final String? targetName;
  final String? targetPath;
  final String? targetRowId;
  final String? oldTarget;
  final String? newTarget;
  final MergeItemState state;

  Map<String, Object?> toJson() => <String, Object?>{
        'itemKey': itemKey,
        'workId': workId,
        'sourceFolderId': sourceFolderId,
        'targetFolderId': targetFolderId,
        'targetName': targetName,
        'targetPath': targetPath,
        'targetRowId': targetRowId,
        'oldTarget': oldTarget,
        'newTarget': newTarget,
        'state': state.wire,
      };

  factory MergeTargetMap.fromJson(Map<String, Object?> json) {
    return MergeTargetMap(
      itemKey: json['itemKey']?.toString() ?? '',
      workId: json['workId']?.toString() ?? '',
      sourceFolderId: json['sourceFolderId']?.toString() ?? '',
      targetFolderId: json['targetFolderId']?.toString() ?? '',
      targetName: json['targetName']?.toString(),
      targetPath: json['targetPath']?.toString(),
      targetRowId: json['targetRowId']?.toString(),
      oldTarget: json['oldTarget']?.toString(),
      newTarget: json['newTarget']?.toString(),
      state: MergeItemState.tryParse(json['state']) ?? MergeItemState.move,
    );
  }
}

/// 报告/保留索引中的逐项保留项（计划 §11.5，P-M4）。
///
/// `status` 固定为 `retained`；`exportable` 仅源侧可读实体为 true。JSON 字段
/// 名与计划逐字一致（side/kind/status/reason/rowId/workId/title/folderId/
/// folder/sourcePath/targetPath/sourceExists/targetExists/sourceAccessible/
/// targetAccessible/isDirectory/bytes/exportable/retainedKey/itemKey）。
class MergeRetainedItem {
  const MergeRetainedItem({
    required this.retainedKey,
    required this.side,
    required this.kind,
    this.status = 'retained',
    required this.reason,
    this.itemKey,
    this.rowId,
    this.workId,
    this.title,
    this.folderId,
    this.folder,
    this.sourcePath,
    this.targetPath,
    this.sourceExists,
    this.targetExists,
    this.sourceAccessible,
    this.targetAccessible,
    this.isDirectory,
    this.bytes,
    this.exportable = false,
  });

  final String retainedKey;
  final MergeSide side;
  final MergeRetainedKind kind;
  final String status;
  final String reason;

  /// 与 `items[].itemKey` 的关联键（非条目类可为 null）。
  final String? itemKey;
  final String? rowId;
  final String? workId;
  final String? title;
  final String? folderId;
  final String? folder;
  final String? sourcePath;
  final String? targetPath;
  final bool? sourceExists;
  final bool? targetExists;
  final bool? sourceAccessible;
  final bool? targetAccessible;
  final bool? isDirectory;
  final int? bytes;
  final bool exportable;

  Map<String, Object?> toJson() => <String, Object?>{
        'retainedKey': retainedKey,
        'side': side.wire,
        'kind': kind.wire,
        'status': status,
        'reason': reason,
        'itemKey': itemKey,
        'rowId': rowId,
        'workId': workId,
        'title': title,
        'folderId': folderId,
        'folder': folder,
        'sourcePath': sourcePath,
        'targetPath': targetPath,
        'sourceExists': sourceExists,
        'targetExists': targetExists,
        'sourceAccessible': sourceAccessible,
        'targetAccessible': targetAccessible,
        'isDirectory': isDirectory,
        'bytes': bytes,
        'exportable': exportable,
      };

  factory MergeRetainedItem.fromJson(Map<String, Object?> json) {
    return MergeRetainedItem(
      retainedKey: json['retainedKey']?.toString() ?? '',
      side: MergeSide.fromWire(json['side']),
      kind: MergeRetainedKind.fromWire(json['kind']),
      status: json['status']?.toString() ?? 'retained',
      reason: json['reason']?.toString() ?? '',
      itemKey: json['itemKey']?.toString(),
      rowId: json['rowId']?.toString(),
      workId: json['workId']?.toString(),
      title: json['title']?.toString(),
      folderId: json['folderId']?.toString(),
      folder: json['folder']?.toString(),
      sourcePath: json['sourcePath']?.toString(),
      targetPath: json['targetPath']?.toString(),
      sourceExists: _readBool(json['sourceExists']),
      targetExists: _readBool(json['targetExists']),
      sourceAccessible: _readBool(json['sourceAccessible']),
      targetAccessible: _readBool(json['targetAccessible']),
      isDirectory: _readBool(json['isDirectory']),
      bytes: _readInt(json['bytes']),
      exportable: json['exportable'] == true,
    );
  }
}

/// `retainedCounts`：按 side×kind 计数（wire 名做 key）与按 retainedKey 去重总数。
class MergeRetainedCounts {
  const MergeRetainedCounts({
    this.source = const <String, int>{},
    this.target = const <String, int>{},
    this.sourceTotal = 0,
    this.targetTotal = 0,
    this.retainedTotal = 0,
  });

  final Map<String, int> source;
  final Map<String, int> target;
  final int sourceTotal;
  final int targetTotal;
  final int retainedTotal;

  factory MergeRetainedCounts.fromItems(Iterable<MergeRetainedItem> items) {
    final seen = <String>{};
    final sourceCounts = <String, int>{};
    final targetCounts = <String, int>{};
    var sourceTotal = 0;
    var targetTotal = 0;
    for (final item in items) {
      if (item.retainedKey.isEmpty || !seen.add(item.retainedKey)) continue;
      if (item.side == MergeSide.source) {
        sourceTotal++;
        sourceCounts[item.kind.wire] = (sourceCounts[item.kind.wire] ?? 0) + 1;
      } else {
        targetTotal++;
        targetCounts[item.kind.wire] = (targetCounts[item.kind.wire] ?? 0) + 1;
      }
    }
    return MergeRetainedCounts(
      source: sourceCounts,
      target: targetCounts,
      sourceTotal: sourceTotal,
      targetTotal: targetTotal,
      retainedTotal: sourceTotal + targetTotal,
    );
  }

  int countFor(MergeSide side, MergeRetainedKind kind) {
    return (side == MergeSide.source ? source : target)[kind.wire] ?? 0;
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'source': source,
        'target': target,
        'sourceTotal': sourceTotal,
        'targetTotal': targetTotal,
        'retainedTotal': retainedTotal,
      };

  factory MergeRetainedCounts.fromJson(Map<String, Object?> json) {
    return MergeRetainedCounts(
      source: _intMap(json['source']),
      target: _intMap(json['target']),
      sourceTotal: _readInt(json['sourceTotal']) ?? 0,
      targetTotal: _readInt(json['targetTotal']) ?? 0,
      retainedTotal: _readInt(json['retainedTotal']) ?? 0,
    );
  }
}

/// 预检/报告共用计数与字节摘要（各分类计数彼此独立，合计 = 项数）。
class MergeSummary {
  const MergeSummary({
    this.movedCount = 0,
    this.duplicateCount = 0,
    this.conflictCount = 0,
    this.failedCount = 0,
    this.unprocessedCount = 0,
    this.totalCount = 0,
    this.moveBytes = 0,
    this.safetyMargin = 0,
    this.estimatedRequired = 0,
    this.copiedBytes = 0,
    this.elapsedMs,
  });

  /// `move`（预检）或 `success`（执行后）的合计，报告字段仍叫 success/move。
  final int movedCount;

  /// 与 [movedCount] 同义，便于报告口径。
  int get successCount => movedCount;

  final int duplicateCount;
  final int conflictCount;
  final int failedCount;
  final int unprocessedCount;
  final int totalCount;

  /// move 项源实体实际需复制的字节（zip/单图整文件长度、目录内容合计）。
  final int moveBytes;
  final int safetyMargin;
  final int estimatedRequired;
  final int copiedBytes;
  final int? elapsedMs;

  factory MergeSummary.fromItems(
    Iterable<MergeItemPlan> items, {
    int moveBytes = 0,
    int? safetyMargin,
    int? estimatedRequired,
    int copiedBytes = 0,
    int? elapsedMs,
  }) {
    var moved = 0;
    var duplicate = 0;
    var conflict = 0;
    var failed = 0;
    var unprocessed = 0;
    var total = 0;
    for (final item in items) {
      total++;
      switch (item.state) {
        case MergeItemState.move:
        case MergeItemState.success:
          moved++;
        case MergeItemState.duplicate:
          duplicate++;
        case MergeItemState.conflict:
          conflict++;
        case MergeItemState.failed:
          failed++;
        case MergeItemState.unprocessed:
          unprocessed++;
      }
    }
    final margin = safetyMargin ?? pixivMergeSafetyMarginBytes(moveBytes);
    return MergeSummary(
      movedCount: moved,
      duplicateCount: duplicate,
      conflictCount: conflict,
      failedCount: failed,
      unprocessedCount: unprocessed,
      totalCount: total,
      moveBytes: moveBytes,
      safetyMargin: margin,
      estimatedRequired: estimatedRequired ?? moveBytes + margin,
      copiedBytes: copiedBytes,
      elapsedMs: elapsedMs,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'movedCount': movedCount,
        'duplicateCount': duplicateCount,
        'conflictCount': conflictCount,
        'failedCount': failedCount,
        'unprocessedCount': unprocessedCount,
        'totalCount': totalCount,
        'moveBytes': moveBytes,
        'safetyMargin': safetyMargin,
        'estimatedRequired': estimatedRequired,
        'copiedBytes': copiedBytes,
        'elapsedMs': elapsedMs,
      };

  factory MergeSummary.fromJson(Map<String, Object?> json) {
    return MergeSummary(
      movedCount:
          _readInt(json['movedCount']) ?? _readInt(json['successCount']) ?? 0,
      duplicateCount: _readInt(json['duplicateCount']) ?? 0,
      conflictCount: _readInt(json['conflictCount']) ?? 0,
      failedCount: _readInt(json['failedCount']) ?? 0,
      unprocessedCount: _readInt(json['unprocessedCount']) ?? 0,
      totalCount: _readInt(json['totalCount']) ?? 0,
      moveBytes: _readInt(json['moveBytes']) ?? 0,
      safetyMargin: _readInt(json['safetyMargin']) ?? 0,
      estimatedRequired: _readInt(json['estimatedRequired']) ?? 0,
      copiedBytes: _readInt(json['copiedBytes']) ?? 0,
      elapsedMs: _readInt(json['elapsedMs']),
    );
  }
}

/// 历史备份记录（`VACUUM INTO` 的每个 attempt 一份，不复用同名）。
class MergeHistoryBackup {
  const MergeHistoryBackup({
    required this.dbKey,
    required this.attempt,
    this.fileName = '',
    this.sourceDbPath,
    this.size,
    this.sha256,
    this.backupComplete = false,
    this.reusedBackupFile = false,
    this.createdAt,
    this.validatedAt,
    this.error,
  });

  final String dbKey;
  final int attempt;
  final String fileName;
  final String? sourceDbPath;
  final int? size;
  final String? sha256;
  final bool backupComplete;

  /// 恢复时直接复用既有有效备份（未重新 VACUUM）。
  final bool reusedBackupFile;
  final int? createdAt;
  final int? validatedAt;
  final String? error;

  Map<String, Object?> toJson() => <String, Object?>{
        'dbKey': dbKey,
        'attempt': attempt,
        'fileName': fileName,
        'sourceDbPath': sourceDbPath,
        'size': size,
        'sha256': sha256,
        'backupComplete': backupComplete,
        'reusedBackupFile': reusedBackupFile,
        'createdAt': createdAt,
        'validatedAt': validatedAt,
        'error': error,
      };

  factory MergeHistoryBackup.fromJson(Map<String, Object?> json) {
    return MergeHistoryBackup(
      dbKey: json['dbKey']?.toString() ?? '',
      attempt: _readInt(json['attempt']) ?? 0,
      fileName: json['fileName']?.toString() ?? '',
      sourceDbPath: json['sourceDbPath']?.toString(),
      size: _readInt(json['size']),
      sha256: json['sha256']?.toString(),
      backupComplete: json['backupComplete'] == true,
      reusedBackupFile: json['reusedBackupFile'] == true,
      createdAt: _readInt(json['createdAt']),
      validatedAt: _readInt(json['validatedAt']),
      error: json['error']?.toString(),
    );
  }
}

/// 主/副历史库应用状态。
class MergeHistoryDatabaseState {
  const MergeHistoryDatabaseState({
    required this.dbKey,
    this.dbPath,
    this.state = 'pending',
    this.applied = false,
    this.skipped = false,
    this.error,
  });

  final String dbKey;
  final String? dbPath;
  final String state;
  final bool applied;
  final bool skipped;
  final String? error;

  Map<String, Object?> toJson() => <String, Object?>{
        'dbKey': dbKey,
        'dbPath': dbPath,
        'state': state,
        'applied': applied,
        'skipped': skipped,
        'error': error,
      };

  factory MergeHistoryDatabaseState.fromJson(Map<String, Object?> json) {
    return MergeHistoryDatabaseState(
      dbKey: json['dbKey']?.toString() ?? '',
      dbPath: json['dbPath']?.toString(),
      state: json['state']?.toString() ?? 'pending',
      applied: json['applied'] == true,
      skipped: json['skipped'] == true,
      error: json['error']?.toString(),
    );
  }
}

/// 未映射/孤立历史旧 target（保留原行、不删不改）。
class MergeUnmappedHistoryTarget {
  const MergeUnmappedHistoryTarget({
    required this.target,
    this.reason,
    this.status,
  });

  final String target;
  final String? reason;
  final String? status;

  Map<String, Object?> toJson() => <String, Object?>{
        'target': target,
        'reason': reason,
        'status': status,
      };

  factory MergeUnmappedHistoryTarget.fromJson(Map<String, Object?> json) {
    return MergeUnmappedHistoryTarget(
      target: json['target']?.toString() ?? '',
      reason: json['reason']?.toString(),
      status: json['status']?.toString(),
    );
  }
}

/// `image_favorites` 只读审计（不修改；仅记录计数/结论）。
class MergeImageFavoritesAudit {
  const MergeImageFavoritesAudit({
    this.oldTargetRowCount = 0,
    this.newTargetRowCount = 0,
    this.conclusion = 'unknown',
    this.anomalies = const <String>[],
  });

  /// `id` 等于任一 oldTarget 的行数。
  final int oldTargetRowCount;

  /// `id` 等于任一 newTarget 的行数。
  final int newTargetRowCount;
  final String conclusion;
  final List<String> anomalies;

  Map<String, Object?> toJson() => <String, Object?>{
        'oldTargetRowCount': oldTargetRowCount,
        'newTargetRowCount': newTargetRowCount,
        'conclusion': conclusion,
        'anomalies': anomalies,
      };

  factory MergeImageFavoritesAudit.fromJson(Map<String, Object?> json) {
    return MergeImageFavoritesAudit(
      oldTargetRowCount: _readInt(json['oldTargetRowCount']) ?? 0,
      newTargetRowCount: _readInt(json['newTargetRowCount']) ?? 0,
      conclusion: json['conclusion']?.toString() ?? 'unknown',
      anomalies: _stringList(json['anomalies']),
    );
  }
}

/// 报告 `history` 段：备份、应用状态、映射与 alias 镜像、审计等。
class MergeHistoryReport {
  const MergeHistoryReport({
    this.backups = const <MergeHistoryBackup>[],
    this.activeBackupByDbKey = const <String, String>{},
    this.databaseStates = const <MergeHistoryDatabaseState>[],
    this.mappings = const <MergeHistoryMapping>[],
    this.aliasMappings = const <MergeHistoryMapping>[],
    this.mappingCount = 0,
    this.mainRowSelectionStats = const <String, int>{},
    this.unmappedOldTargets = const <MergeUnmappedHistoryTarget>[],
    this.anomalies = const <String>[],
    this.imageFavoritesAudit,
    this.barrierReleased = false,
    this.extra = const <String, Object?>{},
  });

  final List<MergeHistoryBackup> backups;

  /// dbKey → 当前有效备份的 fileName。
  final Map<String, String> activeBackupByDbKey;
  final List<MergeHistoryDatabaseState> databaseStates;

  /// 本次按 newTarget 归组的映射（旧 target → 新 target）。
  final List<MergeHistoryMapping> mappings;

  /// 切根提交时登记进 `HistoryTargetAliasRegistry` 的 old→new 镜像
  /// （仅追踪/测试，不用于重启恢复旧页面可写）。
  final List<MergeHistoryMapping> aliasMappings;
  final int mappingCount;

  /// 主行选择统计（例如 time/readEpisode/type 等计数）。
  final Map<String, int> mainRowSelectionStats;
  final List<MergeUnmappedHistoryTarget> unmappedOldTargets;
  final List<String> anomalies;
  final MergeImageFavoritesAudit? imageFavoritesAudit;
  final bool barrierReleased;

  /// 预留的只读审计扩展（序列化往返保留，不参与成功判据）。
  final Map<String, Object?> extra;

  Map<String, Object?> toJson() => <String, Object?>{
        'backups': [for (final backup in backups) backup.toJson()],
        'activeBackupByDbKey': activeBackupByDbKey,
        'databaseStates': [for (final state in databaseStates) state.toJson()],
        'mappings': [for (final mapping in mappings) mapping.toJson()],
        'aliasMappings': [
          for (final mapping in aliasMappings) mapping.toJson()
        ],
        'mappingCount': mappingCount,
        'mainRowSelectionStats': mainRowSelectionStats,
        'unmappedOldTargets': [
          for (final target in unmappedOldTargets) target.toJson()
        ],
        'anomalies': anomalies,
        'imageFavoritesAudit': imageFavoritesAudit?.toJson(),
        'barrierReleased': barrierReleased,
        'extra': extra,
      };

  factory MergeHistoryReport.fromJson(Map<String, Object?> json) {
    final backupMaps = _mapList(json['backups']);
    final stateMaps = _mapList(json['databaseStates']);
    final mappingMaps = _mapList(json['mappings']);
    final aliasMaps = _mapList(json['aliasMappings']);
    final unmappedMaps = _mapList(json['unmappedOldTargets']);
    final audit = json['imageFavoritesAudit'];
    return MergeHistoryReport(
      backups: [for (final map in backupMaps) MergeHistoryBackup.fromJson(map)],
      activeBackupByDbKey: _stringMap(json['activeBackupByDbKey']),
      databaseStates: [
        for (final map in stateMaps) MergeHistoryDatabaseState.fromJson(map)
      ],
      mappings: [
        for (final map in mappingMaps) MergeHistoryMapping.fromJson(map)
      ],
      aliasMappings: [
        for (final map in aliasMaps) MergeHistoryMapping.fromJson(map)
      ],
      mappingCount: _readInt(json['mappingCount']) ?? 0,
      mainRowSelectionStats: _intMap(json['mainRowSelectionStats']),
      unmappedOldTargets: [
        for (final map in unmappedMaps)
          MergeUnmappedHistoryTarget.fromJson(map),
      ],
      anomalies: _stringList(json['anomalies']),
      imageFavoritesAudit: audit is Map
          ? MergeImageFavoritesAudit.fromJson(
              _stringKeyedMap(audit),
            )
          : null,
      barrierReleased: json['barrierReleased'] == true,
      extra: _stringKeyedMap(json['extra']),
    );
  }
}

/// 一个候选/处理项的完整计划与执行快照（journal items[]、报告 items[]）。
///
/// `state` 是分类/最终状态；`stage` 是 journal 细粒度阶段。`manifest` 只
/// 保存摘要，完整 manifest JSON 由 `manifestFile` 指向（journal 不臃肿）。
/// 便捷 getter [form]/[manifestDigest]/[bytes] 从 `manifest` 派生；`toJson`
/// 同时写入同名扁平字段以便阅读/兼容。
class MergeItemPlan {
  const MergeItemPlan({
    required this.itemKey,
    required this.workId,
    this.rowId,
    this.title = '',
    this.subtitle = '',
    required this.sourceFolderId,
    this.sourceFolderName,
    this.sourceName,
    required this.sourcePath,
    this.sourceRow,
    this.manifest,
    this.manifestFile,
    required this.state,
    required this.reason,
    this.reasonMessage,
    this.targetFolderId,
    this.targetFolderName,
    this.targetName,
    this.targetPath,
    this.targetRowId,
    this.oldTarget,
    this.newTarget,
    this.historyStatus,
    this.historyReason,
    this.stage,
    this.failedReason,
    this.retryable = false,
    this.error,
    this.targetCoverStatus,
    this.coverFailure,
    this.targetRowDigest,
    this.finalPath,
    this.stagingPath,
    this.handlingSteps,
    this.elapsedMs,
    this.updatedAt,
  });

  /// `<sourceFolderId>|<workId>`。
  final String itemKey;
  final String workId;
  final String? rowId;
  final String title;
  final String subtitle;
  final String sourceFolderId;
  final String? sourceFolderName;

  /// 源实体 basename（源 `directory` 的直属名）。
  final String? sourceName;

  /// 源实体绝对路径（源根/folder 下，预检已 containment 校验）。
  final String sourcePath;

  /// 源 `download` 行完整快照。
  final MergeSourceRowSnapshot? sourceRow;

  /// manifest 摘要（含 form/digest/计数/整文件 sha256）。
  final PixivManifestSummary? manifest;

  /// 完整 manifest JSON 文件路径（store 决定相对/绝对）。
  final String? manifestFile;
  final MergeItemState state;
  final String reason;
  final String? reasonMessage;

  final String? targetFolderId;
  final String? targetFolderName;

  /// 目标最终相对名（direct child basename）。
  final String? targetName;

  /// 目标最终绝对路径（拟目标或已发布/已有条目路径）。
  final String? targetPath;

  /// 目标 `download` 行 id（duplicate 指向既有行；move 为 workId）。
  final String? targetRowId;

  /// 旧本地复合 target（仅 move/duplicate 且有历史映射时非 null）。
  final String? oldTarget;

  /// 新本地复合 target（move 的新条目/duplicate 的规范既有条目）。
  final String? newTarget;
  final MergeHistoryMapStatus? historyStatus;
  final String? historyReason;

  /// journal 细粒度阶段。
  final MergeItemStage? stage;

  /// 显式失败原因（同 wire 码空间，如 [MergeReasonCode.publishIncomplete]）。
  final String? failedReason;
  final bool retryable;
  final String? error;
  final MergeCoverStatus? targetCoverStatus;
  final String? coverFailure;
  final String? targetRowDigest;

  /// `publishClaimed` 后写入/读回失败时须明确给出的 final/staging 路径。
  final String? finalPath;
  final String? stagingPath;
  final String? handlingSteps;
  final int? elapsedMs;
  final int? updatedAt;

  PixivForm get form => manifest?.form ?? PixivForm.unknown;
  String? get manifestDigest => manifest?.canonicalDigest;
  int get bytes => manifest?.copyBytes ?? 0;

  /// 报告 `items[].status` 的同义别名（wire 值与 [state] 相同）。
  MergeItemState get status => state;

  /// 预检分类名（报告/journal 的 `classification` 用词）。
  MergeItemState get classification => state;

  /// 源项是否保留（success 为 false，其余终态为 true；move 预检未定）。
  bool get retained => state.isRetained;

  String get displayReason => reasonMessage ?? MergeReasonCode.describe(reason);

  bool get isPublishIncomplete =>
      failedReason == MergeReasonCode.publishIncomplete.wire ||
      reason == MergeReasonCode.publishIncomplete.wire;

  Map<String, Object?> toJson() => <String, Object?>{
        'itemKey': itemKey,
        'workId': workId,
        'rowId': rowId,
        'title': title,
        'subtitle': subtitle,
        'sourceFolderId': sourceFolderId,
        'sourceFolderName': sourceFolderName,
        'sourceName': sourceName,
        'sourcePath': sourcePath,
        'sourceRow': sourceRow?.toJson(),
        'form': form.wire,
        'bytes': bytes,
        'manifestDigest': manifestDigest,
        'manifest': manifest?.toJson(),
        'manifestFile': manifestFile,
        'state': state.wire,
        'status': state.wire,
        'classification': state.wire,
        'retained': retained,
        'reason': reason,
        'reasonMessage': reasonMessage,
        'targetFolderId': targetFolderId,
        'targetFolderName': targetFolderName,
        'targetName': targetName,
        'targetPath': targetPath,
        'targetRowId': targetRowId,
        'oldTarget': oldTarget,
        'newTarget': newTarget,
        'historyStatus': historyStatus?.wire,
        'historyReason': historyReason,
        'stage': stage?.wire,
        'failedReason': failedReason,
        'retryable': retryable,
        'error': error,
        'targetCoverStatus': targetCoverStatus?.wire,
        'coverFailure': coverFailure,
        'targetRowDigest': targetRowDigest,
        'finalPath': finalPath,
        'stagingPath': stagingPath,
        'handlingSteps': handlingSteps,
        'elapsedMs': elapsedMs,
        'updatedAt': updatedAt,
      };

  factory MergeItemPlan.fromJson(Map<String, Object?> json) {
    final rawManifest = json['manifest'];
    PixivManifestSummary? manifest;
    if (rawManifest is Map) {
      manifest = PixivManifestSummary.fromJson(_stringKeyedMap(rawManifest));
    } else if (json['manifestDigest'] != null) {
      manifest = PixivManifestSummary(
        form: pixivFormFromWire(json['form']),
        canonicalDigest: json['manifestDigest']?.toString() ?? '',
        wholeFileBytes: _readInt(json['bytes']) ?? 0,
      );
    }
    final rawRow = json['sourceRow'];
    return MergeItemPlan(
      itemKey: json['itemKey']?.toString() ?? '',
      workId: json['workId']?.toString() ?? '',
      rowId: json['rowId']?.toString(),
      title: json['title']?.toString() ?? '',
      subtitle: json['subtitle']?.toString() ?? '',
      sourceFolderId: json['sourceFolderId']?.toString() ?? '',
      sourceFolderName: json['sourceFolderName']?.toString(),
      sourceName: json['sourceName']?.toString(),
      sourcePath: json['sourcePath']?.toString() ?? '',
      sourceRow: rawRow is Map
          ? MergeSourceRowSnapshot.fromJson(_stringKeyedMap(rawRow))
          : null,
      manifest: manifest,
      manifestFile: json['manifestFile']?.toString(),
      state: MergeItemState.tryParse(json['state']) ??
          MergeItemState.tryParse(json['status']) ??
          MergeItemState.tryParse(json['classification']) ??
          MergeItemState.unprocessed,
      reason: json['reason']?.toString() ?? '',
      reasonMessage: json['reasonMessage']?.toString(),
      targetFolderId: json['targetFolderId']?.toString(),
      targetFolderName: json['targetFolderName']?.toString(),
      targetName: json['targetName']?.toString(),
      targetPath: json['targetPath']?.toString(),
      targetRowId: json['targetRowId']?.toString(),
      oldTarget: json['oldTarget']?.toString(),
      newTarget: json['newTarget']?.toString(),
      historyStatus: MergeHistoryMapStatus.tryParse(json['historyStatus']),
      historyReason: json['historyReason']?.toString(),
      stage: MergeItemStage.tryParse(json['stage']),
      failedReason: json['failedReason']?.toString(),
      retryable: json['retryable'] == true,
      error: json['error']?.toString(),
      targetCoverStatus: MergeCoverStatus.tryParse(json['targetCoverStatus']),
      coverFailure: json['coverFailure']?.toString(),
      targetRowDigest: json['targetRowDigest']?.toString(),
      finalPath: json['finalPath']?.toString(),
      stagingPath: json['stagingPath']?.toString(),
      handlingSteps: json['handlingSteps']?.toString(),
      elapsedMs: _readInt(json['elapsedMs']),
      updatedAt: _readInt(json['updatedAt']),
    );
  }

  /// 复制并覆盖显式给出的字段；可空字段传 `null` 可清空（内部哨兵区分）。
  MergeItemPlan copyWith({
    String? itemKey,
    String? workId,
    Object? rowId = _mergeNotProvided,
    String? title,
    String? subtitle,
    String? sourceFolderId,
    Object? sourceFolderName = _mergeNotProvided,
    Object? sourceName = _mergeNotProvided,
    String? sourcePath,
    Object? sourceRow = _mergeNotProvided,
    Object? manifest = _mergeNotProvided,
    Object? manifestFile = _mergeNotProvided,
    MergeItemState? state,
    String? reason,
    Object? reasonMessage = _mergeNotProvided,
    Object? targetFolderId = _mergeNotProvided,
    Object? targetFolderName = _mergeNotProvided,
    Object? targetName = _mergeNotProvided,
    Object? targetPath = _mergeNotProvided,
    Object? targetRowId = _mergeNotProvided,
    Object? oldTarget = _mergeNotProvided,
    Object? newTarget = _mergeNotProvided,
    Object? historyStatus = _mergeNotProvided,
    Object? historyReason = _mergeNotProvided,
    Object? stage = _mergeNotProvided,
    Object? failedReason = _mergeNotProvided,
    bool? retryable,
    Object? error = _mergeNotProvided,
    Object? targetCoverStatus = _mergeNotProvided,
    Object? coverFailure = _mergeNotProvided,
    Object? targetRowDigest = _mergeNotProvided,
    Object? finalPath = _mergeNotProvided,
    Object? stagingPath = _mergeNotProvided,
    Object? handlingSteps = _mergeNotProvided,
    Object? elapsedMs = _mergeNotProvided,
    Object? updatedAt = _mergeNotProvided,
  }) {
    T? pick<T>(Object? value, T? current) =>
        identical(value, _mergeNotProvided) ? current : value as T?;
    return MergeItemPlan(
      itemKey: itemKey ?? this.itemKey,
      workId: workId ?? this.workId,
      rowId: pick<String>(rowId, this.rowId),
      title: title ?? this.title,
      subtitle: subtitle ?? this.subtitle,
      sourceFolderId: sourceFolderId ?? this.sourceFolderId,
      sourceFolderName: pick<String>(sourceFolderName, this.sourceFolderName),
      sourceName: pick<String>(sourceName, this.sourceName),
      sourcePath: sourcePath ?? this.sourcePath,
      sourceRow: pick<MergeSourceRowSnapshot>(sourceRow, this.sourceRow),
      manifest: pick<PixivManifestSummary>(manifest, this.manifest),
      manifestFile: pick<String>(manifestFile, this.manifestFile),
      state: state ?? this.state,
      reason: reason ?? this.reason,
      reasonMessage: pick<String>(reasonMessage, this.reasonMessage),
      targetFolderId: pick<String>(targetFolderId, this.targetFolderId),
      targetFolderName: pick<String>(targetFolderName, this.targetFolderName),
      targetName: pick<String>(targetName, this.targetName),
      targetPath: pick<String>(targetPath, this.targetPath),
      targetRowId: pick<String>(targetRowId, this.targetRowId),
      oldTarget: pick<String>(oldTarget, this.oldTarget),
      newTarget: pick<String>(newTarget, this.newTarget),
      historyStatus:
          pick<MergeHistoryMapStatus>(historyStatus, this.historyStatus),
      historyReason: pick<String>(historyReason, this.historyReason),
      stage: pick<MergeItemStage>(stage, this.stage),
      failedReason: pick<String>(failedReason, this.failedReason),
      retryable: retryable ?? this.retryable,
      error: pick<String>(error, this.error),
      targetCoverStatus:
          pick<MergeCoverStatus>(targetCoverStatus, this.targetCoverStatus),
      coverFailure: pick<String>(coverFailure, this.coverFailure),
      targetRowDigest: pick<String>(targetRowDigest, this.targetRowDigest),
      finalPath: pick<String>(finalPath, this.finalPath),
      stagingPath: pick<String>(stagingPath, this.stagingPath),
      handlingSteps: pick<String>(handlingSteps, this.handlingSteps),
      elapsedMs: pick<int>(elapsedMs, this.elapsedMs),
      updatedAt: pick<int>(updatedAt, this.updatedAt),
    );
  }
}

/// 预检/持久计划（只读计划，可由 D 序列化进 journal）。
class MergePlan {
  const MergePlan({
    this.mergeId,
    this.schemaVersion = kPixivLibraryMergeJournalSchemaVersion,
    required this.sourceRoot,
    required this.targetRoot,
    required this.sourceLibraryId,
    required this.targetLibraryId,
    this.fingerprint = '',
    this.folders = const <MergeFolderPlan>[],
    this.items = const <MergeItemPlan>[],
    this.historyMappings = const <MergeHistoryMapping>[],
    this.retainedItems = const <MergeRetainedItem>[],
    this.retainedCounts = const MergeRetainedCounts(),
    this.summary = const MergeSummary(),
    this.blockers = const <MergeBlocker>[],
    this.createdAt,
    this.updatedAt,
  });

  /// 确认后由 D 生成并写 journal；只读预检草稿为 null。
  final String? mergeId;
  final int schemaVersion;
  final String sourceRoot;
  final String targetRoot;
  final String sourceLibraryId;
  final String targetLibraryId;

  /// 规范 JSON 的 sha256（不含时间戳/mergeId/UI 文案）。
  final String fingerprint;
  final List<MergeFolderPlan> folders;
  final List<MergeItemPlan> items;
  final List<MergeHistoryMapping> historyMappings;
  final List<MergeRetainedItem> retainedItems;
  final MergeRetainedCounts retainedCounts;
  final MergeSummary summary;

  /// 根级阻塞（非空时不得开始/不得写盘）。
  final List<MergeBlocker> blockers;
  final int? createdAt;
  final int? updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
        'mergeId': mergeId,
        'schemaVersion': schemaVersion,
        'sourceRoot': sourceRoot,
        'targetRoot': targetRoot,
        'sourceLibraryId': sourceLibraryId,
        'targetLibraryId': targetLibraryId,
        'fingerprint': fingerprint,
        'folders': [for (final folder in folders) folder.toJson()],
        'items': [for (final item in items) item.toJson()],
        'historyMappings': [
          for (final mapping in historyMappings) mapping.toJson()
        ],
        'retainedItems': [for (final item in retainedItems) item.toJson()],
        'retainedCounts': retainedCounts.toJson(),
        'summary': summary.toJson(),
        'blockers': [for (final blocker in blockers) blocker.toJson()],
        'createdAt': createdAt,
        'updatedAt': updatedAt,
      };

  factory MergePlan.fromJson(Map<String, Object?> json) {
    final items = [
      for (final map in _mapList(json['items'])) MergeItemPlan.fromJson(map)
    ];
    final retainedItems = [
      for (final map in _mapList(json['retainedItems']))
        MergeRetainedItem.fromJson(map),
    ];
    final rawFolders = json['folders'];
    final folders = rawFolders is List
        ? [
            for (final raw in rawFolders)
              MergeFolderPlan.fromJson(_stringKeyedMap(raw))
          ]
        : <MergeFolderPlan>[];
    final mappingList = _mapList(json['historyMappings']);
    return MergePlan(
      mergeId: json['mergeId']?.toString(),
      schemaVersion: _readInt(json['schemaVersion']) ??
          kPixivLibraryMergeJournalSchemaVersion,
      sourceRoot: json['sourceRoot']?.toString() ?? '',
      targetRoot: json['targetRoot']?.toString() ?? '',
      sourceLibraryId: json['sourceLibraryId']?.toString() ?? '',
      targetLibraryId: json['targetLibraryId']?.toString() ?? '',
      fingerprint: json['fingerprint']?.toString() ?? '',
      folders: folders,
      items: items,
      historyMappings: [
        for (final map in mappingList) MergeHistoryMapping.fromJson(map)
      ],
      retainedItems: retainedItems,
      retainedCounts: json['retainedCounts'] is Map
          ? MergeRetainedCounts.fromJson(
              _stringKeyedMap(json['retainedCounts']))
          : MergeRetainedCounts.fromItems(retainedItems),
      summary: json['summary'] is Map
          ? MergeSummary.fromJson(_stringKeyedMap(json['summary']))
          : MergeSummary.fromItems(items),
      blockers: [
        for (final map in _mapList(json['blockers'])) MergeBlocker.fromJson(map)
      ],
      createdAt: _readInt(json['createdAt']),
      updatedAt: _readInt(json['updatedAt']),
    );
  }
}

/// 持久报告（`reports/<mergeId>.json`，schemaVersion 2，计划 §11.5）。
class MergeReport {
  const MergeReport({
    required this.mergeId,
    this.schemaVersion = kPixivLibraryMergeReportSchemaVersion,
    this.generatedAt = 0,
    this.updatedAt = 0,
    this.partial = false,
    this.phase = MergePhase.reporting,
    required this.sourceRoot,
    required this.targetRoot,
    required this.currentRoot,
    this.appVersion = 'unknown',
    this.stopRequested = false,
    this.targetWritesStarted = false,
    this.summary = const MergeSummary(),
    this.items = const <MergeItemPlan>[],
    this.retainedItems = const <MergeRetainedItem>[],
    this.retainedCounts = const MergeRetainedCounts(),
    this.folders = const <MergeFolderPlan>[],
    this.history = const MergeHistoryReport(),
    this.blockers = const <MergeBlocker>[],
    this.errors = const <String>[],
    this.ownedResidualPaths = const <String>[],
    this.managedFilesExcluded = const <String>[],
    this.lastError,
  });

  final String mergeId;
  final int schemaVersion;
  final int generatedAt;
  final int updatedAt;
  final bool partial;
  final MergePhase phase;
  final String sourceRoot;
  final String targetRoot;

  /// 最终当前根：成功时为 targetRoot；部分/停止时仍是 sourceRoot 并注明目标位置。
  final String currentRoot;

  /// `PackageInfo.fromPlatform()` 的 version/build；失败写 `unknown`。
  final String appVersion;
  final bool stopRequested;
  final bool targetWritesStarted;
  final MergeSummary summary;
  final List<MergeItemPlan> items;
  final List<MergeRetainedItem> retainedItems;
  final MergeRetainedCounts retainedCounts;

  /// 已创建目标文件夹映射。
  final List<MergeFolderPlan> folders;
  final MergeHistoryReport history;
  final List<MergeBlocker> blockers;
  final List<String> errors;

  /// 属于 merge 的 staging/probe/quarantine 等残余路径（成功时为空）。
  final List<String> ownedResidualPaths;

  /// 报告排除的应用管理文件审计列表（不混入 retainedItems）。
  final List<String> managedFilesExcluded;
  final String? lastError;

  Map<String, Object?> toJson() => <String, Object?>{
        'mergeId': mergeId,
        'schemaVersion': schemaVersion,
        'generatedAt': generatedAt,
        'updatedAt': updatedAt,
        'partial': partial,
        'phase': phase.wire,
        'sourceRoot': sourceRoot,
        'targetRoot': targetRoot,
        'currentRoot': currentRoot,
        'appVersion': appVersion,
        'stopRequested': stopRequested,
        'targetWritesStarted': targetWritesStarted,
        'summary': summary.toJson(),
        'items': [for (final item in items) item.toJson()],
        'retainedItems': [for (final item in retainedItems) item.toJson()],
        'retainedCounts': retainedCounts.toJson(),
        'folders': [for (final folder in folders) folder.toJson()],
        'history': history.toJson(),
        'blockers': [for (final blocker in blockers) blocker.toJson()],
        'errors': errors,
        'ownedResidualPaths': ownedResidualPaths,
        'managedFilesExcluded': managedFilesExcluded,
        'lastError': lastError,
      };

  factory MergeReport.fromJson(Map<String, Object?> json) {
    final items = [
      for (final map in _mapList(json['items'])) MergeItemPlan.fromJson(map)
    ];
    final retainedItems = [
      for (final map in _mapList(json['retainedItems']))
        MergeRetainedItem.fromJson(map),
    ];
    final rawFolders = json['folders'];
    final folders = rawFolders is List
        ? [
            for (final raw in rawFolders)
              MergeFolderPlan.fromJson(_stringKeyedMap(raw))
          ]
        : <MergeFolderPlan>[];
    final sourceRoot = json['sourceRoot']?.toString() ?? '';
    final targetRoot = json['targetRoot']?.toString() ?? '';
    return MergeReport(
      mergeId: json['mergeId']?.toString() ?? '',
      schemaVersion: _readInt(json['schemaVersion']) ??
          kPixivLibraryMergeReportSchemaVersion,
      generatedAt: _readInt(json['generatedAt']) ?? 0,
      updatedAt: _readInt(json['updatedAt']) ?? 0,
      partial: json['partial'] == true,
      phase: MergePhase.fromWire(json['phase']),
      sourceRoot: sourceRoot,
      targetRoot: targetRoot,
      currentRoot: json['currentRoot']?.toString() ?? sourceRoot,
      appVersion: json['appVersion']?.toString() ?? 'unknown',
      stopRequested: json['stopRequested'] == true,
      targetWritesStarted: json['targetWritesStarted'] == true,
      summary: json['summary'] is Map
          ? MergeSummary.fromJson(_stringKeyedMap(json['summary']))
          : MergeSummary.fromItems(items),
      items: items,
      retainedItems: retainedItems,
      retainedCounts: json['retainedCounts'] is Map
          ? MergeRetainedCounts.fromJson(
              _stringKeyedMap(json['retainedCounts']))
          : MergeRetainedCounts.fromItems(retainedItems),
      folders: folders,
      history: json['history'] is Map
          ? MergeHistoryReport.fromJson(_stringKeyedMap(json['history']))
          : const MergeHistoryReport(),
      blockers: [
        for (final map in _mapList(json['blockers'])) MergeBlocker.fromJson(map)
      ],
      errors: _stringList(json['errors']),
      ownedResidualPaths: _stringList(json['ownedResidualPaths']),
      managedFilesExcluded: _stringList(json['managedFilesExcluded']),
      lastError: json['lastError']?.toString(),
    );
  }
}

/// `estimatedRequired` 的安全余量：`max(64 MiB, ceil(moveBytes × 5%))`。
int pixivMergeSafetyMarginBytes(int moveBytes) {
  if (moveBytes < 0) {
    throw ArgumentError.value(moveBytes, 'moveBytes', '不能为负数');
  }
  final fivePercent =
      (moveBytes * kPixivLibraryMergeSafetyMarginPercent + 99) ~/ 100;
  return fivePercent > kPixivLibraryMergeMinSafetyMarginBytes
      ? fivePercent
      : kPixivLibraryMergeMinSafetyMarginBytes;
}

/// 空间估算所需字节：`moveBytes + safetyMargin(moveBytes)`（只基于 move 字节算一次）。
int pixivMergeEstimatedRequiredBytes(int moveBytes) =>
    moveBytes + pixivMergeSafetyMarginBytes(moveBytes);

/// copyWith 用来区分“不修改”和“显式置 null”的哨兵。
const Object _mergeNotProvided = Object();

Map<String, Object?> _stringKeyedMap(Object? value) {
  if (value is! Map) return <String, Object?>{};
  return <String, Object?>{
    for (final entry in value.entries) entry.key.toString(): entry.value,
  };
}

List<Map<String, Object?>> _mapList(Object? value) {
  if (value is! List) return const <Map<String, Object?>>[];
  return <Map<String, Object?>>[
    for (final item in value) _stringKeyedMap(item),
  ];
}

List<String> _stringList(Object? value) {
  if (value is! List) return const <String>[];
  return <String>[for (final item in value) item?.toString() ?? ''];
}

Map<String, String> _stringMap(Object? value) {
  final map = _stringKeyedMap(value);
  return <String, String>{
    for (final entry in map.entries) entry.key: entry.value?.toString() ?? '',
  };
}

Map<String, int> _intMap(Object? value) {
  final map = _stringKeyedMap(value);
  return <String, int>{
    for (final entry in map.entries) entry.key: _readInt(entry.value) ?? 0,
  };
}

int? _readInt(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString());
}

bool? _readBool(Object? value) {
  if (value == null) return null;
  if (value is bool) return value;
  final text = value.toString();
  if (text == 'true') return true;
  if (text == 'false') return false;
  return null;
}
