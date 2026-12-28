/// Pixiv 下载根合并的**持久化与只读校验原语**（计划 §4.2 / §11.1）。
///
/// 本文件只负责四类底层能力，不编排状态机、不自动开始/继续/删源：
/// 1. 独立合并存储目录（默认 `<App.dataPath>/pixiv_library_merge/`）：
///    - `journal.json` 活动/未完成 journal（原子替换，写 `.part` + flush + rename）；
///    - `reports/<mergeId>.json` 持久报告（schemaVersion 2，用 A 的 `MergeReport`）；
///    - `manifests/<mergeId>/<itemKeyHash>.json` 完整内容 manifest；
///    - `history-backups/<mergeId>/history-<dbKey>-r<attempt>.db` 备份路径；
///    - `archive/<mergeId>-journal*.json` 成功后的 journal 归档副本（不覆盖旧档）。
/// 2. `sqlite3.open(mode: OpenMode.readOnly)` 的根/子库只读校验与行读取；
/// 3. 目标登记、新目标文件夹创建、源 download 行删除的专用 SQLite 原语；
/// 4. 隔离目录（`.pixiv_merge_removed_<mergeId>/<workId>`）的无链接清理。
///
/// **不导入 `App`、不在顶层读 `App.dataPath`**：生产调用方显式传
/// `MergeJournalStore.forDataPath(App.dataPath)`（或自己拼
/// `pixivLibraryMergeBaseDirForDataPath(dataPath)`）；测试一律传临时目录。
///
/// 只读校验的边界：
/// - 不允许调用 `PixivLibrary.initialize` / `openDownloads` / 任何写入 API；
/// - 只读连接不会 checkpoint/删除 `download.db-wal/-shm`，不创建缺失的 DB。
///   WAL 中有已提交数据时仍会读到；WAL 需要恢复/锁不可得时按
///   `dbOpenFailed`/`dbCorrupt` 保守失败，不修、不删。SQLite 在 WAL 模式下
///   可能更新既有 `-shm` 的读锁标记，数据文件字节不变；
/// - 所有校验失败都体现在返回的 `issues` 里（`isValid == false`），不抛异常，
///   也不把未知/损坏当成合法。
///
/// journal 的模型（A 的 models 未定义 `MergeJournal`）在本文件按计划 §11.1
/// 的顶层字段定义：`schemaVersion`、`mergeId`、`createdAt/updatedAt`、`phase`
/// （阶段字段）、`sourceRoot/targetRoot`、`sourceLibraryId/targetLibraryId`、
/// `planFingerprint`、`targetWritesStarted`、`guards`、`folders[]`、`items[]`、
/// `history`、`cutover`、`locations`、`ownedPaths`、`stopRequested`、`partial`、
/// `reportPath`、`lastError` 以及原样往返的未知顶层字段（`extra`）。
/// `guards` 由 [MergeJournal.toJson] 从顶层字段**重新生成**：固定含
/// `mergeId/sourceRoot/targetRoot/active/phase/targetWritesStarted/
/// historyBarrierArmed`，避免两处字段漂移。C 的启动闸门可同步调用
/// [MergeJournalStore.readJournalStatusOnly]（永不抛）：`missing` 才表示没有
/// journal，`valid`/`corrupt`/`unsupportedVersion` 都算 `exists == true`，
/// 应 fail-closed 阻断。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'pixiv_library.dart' show PixivLibrary;
import 'pixiv_library_merge_models.dart';
import 'windows_rename_retry.dart';

/// 默认存储目录名（位于 `App.dataPath` 下）。
const String kPixivLibraryMergeDirName = 'pixiv_library_merge';

/// 活动 journal 文件名。
const String kPixivLibraryMergeJournalFileName = 'journal.json';

/// 生产调用方拼生产目录用；本文件自身绝不读全局 `App.dataPath`。
String pixivLibraryMergeBaseDirForDataPath(String dataPath) =>
    p.join(dataPath, kPixivLibraryMergeDirName);

final RegExp _mergeIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');

/// mergeId 会直接成为 `reports/<mergeId>.json` 等文件名，必须是安全单段：
/// 仅 `[A-Za-z0-9._-]`、字母数字开头、最长 128 字符、不含 `..`、不以点结尾。
bool isValidPixivMergeId(String mergeId) =>
    _mergeIdPattern.hasMatch(mergeId) &&
    !mergeId.contains('..') &&
    !mergeId.endsWith('.');

final RegExp _backupKeyPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$');

/// `manifestFile` / staging 子目录使用的 itemKey 哈希：itemKey 的 UTF-8
/// sha256 前 32 个十六进制字符（128 bit）。同一 itemKey 永远同一路径。
String pixivMergeItemKeyHash(String itemKey) =>
    sha256.convert(utf8.encode(itemKey)).toString().substring(0, 32);

/// 目标登记行摘要（journal `targetRowDigest` 用）：
/// 固定顺序 id/title/subtitle/time/directory/size/json 的 JSON 数组 UTF-8 sha256。
/// `directory` 是**目标**相对名（不是源行原值）。不参与状态机的成败判定，
/// 仅用于核对“写入/读回的是同一行”。
String pixivMergeDownloadRowDigest(MergeSourceRowSnapshot row) {
  final canonical = jsonEncode(<Object?>[
    row.id,
    row.title,
    row.subtitle,
    row.time,
    row.directory,
    row.size == null ? null : (row.size as num).toDouble(),
    row.json,
  ]);
  return sha256.convert(utf8.encode(canonical)).toString();
}

// ---------------------------------------------------------------------------
// 异常：读写语义（与返回结果的 non-throwing 读区分开）
// ---------------------------------------------------------------------------

/// 本文件所有显式失败的基类。
class MergeStoreException implements Exception {
  const MergeStoreException(this.message, {this.path});

  final String message;
  final String? path;

  @override
  String toString() =>
      '$runtimeType: $message${path == null ? '' : ' ($path)'}';
}

/// 活动 journal 损坏/字段不合 schema。**绝不覆盖、绝不删除**。
class MergeJournalCorruptException extends MergeStoreException {
  const MergeJournalCorruptException(super.message, {super.path});
}

/// 需要活动 journal 的更新/归档/清除时它不存在。
class MergeJournalMissingException extends MergeStoreException {
  const MergeJournalMissingException(super.message, {super.path});
}

/// 持久报告文件损坏、schema 不符或 mergeId 不匹配。
class MergeReportCorruptException extends MergeStoreException {
  const MergeReportCorruptException(super.message, {super.path});
}

/// 完整 manifest 文件损坏或与存档摘要不一致。
class MergeManifestCorruptException extends MergeStoreException {
  const MergeManifestCorruptException(super.message, {super.path});
}

/// 写入/清理时的状态冲突（如已有不同内容的归档/manifest、mergeId 不匹配）。
class MergeStoreConflictException extends MergeStoreException {
  const MergeStoreConflictException(super.message, {super.path});
}

// ---------------------------------------------------------------------------
// Activity journal 模型（本文件定义；A models 只读）
// ---------------------------------------------------------------------------

enum MergeJournalReadState { missing, valid, corrupt, unsupportedVersion }

/// 完整 journal 的读取结果；损坏不抛异常，用 [state] 区分。
class MergeJournalReadResult {
  const MergeJournalReadResult({
    required this.state,
    required this.path,
    this.journal,
    this.error,
  });

  final MergeJournalReadState state;
  final String path;
  final MergeJournal? journal;
  final String? error;

  bool get exists => state != MergeJournalReadState.missing;
  bool get isValid => state == MergeJournalReadState.valid && journal != null;
}

/// 给启动闸门/恢复提示用的轻量 journal 状态（不解码 items/folders/history）。
class MergeJournalStatus {
  const MergeJournalStatus({
    required this.state,
    required this.path,
    this.mergeId,
    this.sourceRoot,
    this.targetRoot,
    this.phase,
    this.schemaVersion,
    this.targetWritesStarted = false,
    this.historyBarrierArmed = false,
    this.hasPartFile = false,
    this.error,
  });

  final MergeJournalReadState state;
  final String path;
  final String? mergeId;
  final String? sourceRoot;
  final String? targetRoot;
  final MergePhase? phase;
  final int? schemaVersion;
  final bool targetWritesStarted;
  final bool historyBarrierArmed;
  final bool hasPartFile;
  final String? error;

  bool get exists => state != MergeJournalReadState.missing;
  bool get isValid => state == MergeJournalReadState.valid;
  bool get isCorrupt => state == MergeJournalReadState.corrupt;
  bool get isUnsupportedVersion =>
      state == MergeJournalReadState.unsupportedVersion;

  /// 任何残留（包括损坏/不支持的版本）都算未完成，闸门必须 fail-closed。
  bool get blocksWrites => exists;
}

const Object _mergeJournalNotProvided = Object();

const Set<String> _mergeJournalStandardKeys = <String>{
  'schemaVersion',
  'mergeId',
  'createdAt',
  'updatedAt',
  'phase',
  'sourceRoot',
  'targetRoot',
  'sourceLibraryId',
  'targetLibraryId',
  'planFingerprint',
  'targetWritesStarted',
  'guards',
  'folders',
  'items',
  'history',
  'cutover',
  'locations',
  'ownedPaths',
  'stopRequested',
  'partial',
  'reportPath',
  'lastError',
};

/// 合并活动 journal（计划 §11.1）。
///
/// 它只保存“进度/意图/快照”，不保存完整 manifest（只存 `manifestFile` 路径
/// 与摘要）；完整报告用 [MergeReport]。`phase` 是阶段字段（wire 名即 plan
/// 的 phase）；各 `items[].stage` 用 A 的 [MergeItemStage]。
///
/// 未知顶层字段会保留在 [extra] 并在 [toJson] 中展开写回（便于 D 添加
/// 版本内附加字段而不丢）；标准字段永远以本类字段为准。
class MergeJournal {
  const MergeJournal({
    this.schemaVersion = kPixivLibraryMergeJournalSchemaVersion,
    required this.mergeId,
    this.createdAt,
    this.updatedAt,
    this.phase = MergePhase.prepared,
    required this.sourceRoot,
    required this.targetRoot,
    this.sourceLibraryId = '',
    this.targetLibraryId = '',
    this.planFingerprint = '',
    this.targetWritesStarted = false,
    this.guards = const <String, Object?>{},
    this.folders = const <MergeFolderPlan>[],
    this.items = const <MergeItemPlan>[],
    this.history = const MergeHistoryReport(),
    this.cutover = const <String, Object?>{},
    this.locations = const <String, Object?>{},
    this.ownedPaths = const <String, Object?>{},
    this.stopRequested = false,
    this.partial = false,
    this.reportPath,
    this.lastError,
    this.extra = const <String, Object?>{},
  });

  final int schemaVersion;
  final String mergeId;
  final int? createdAt;
  final int? updatedAt;
  final MergePhase phase;

  /// 规范绝对根；guards 会镜像同一对值，C 的闸门直接读取。
  final String sourceRoot;
  final String targetRoot;
  final String sourceLibraryId;
  final String targetLibraryId;
  final String planFingerprint;

  /// 只要为 true，放弃窗口已关闭（创建任何 probe/staging 之前必须先持久置 true）。
  final bool targetWritesStarted;

  /// 持久守卫字段。标准镜像键由 toJson 生成；调用方可附加自定义键。
  final Map<String, Object?> guards;
  final List<MergeFolderPlan> folders;
  final List<MergeItemPlan> items;
  final MergeHistoryReport history;

  /// 由 D/E 自行解释的阶段附加状态（locations 切根快照、cutover、ownedPaths 等）。
  final Map<String, Object?> cutover;
  final Map<String, Object?> locations;
  final Map<String, Object?> ownedPaths;
  final bool stopRequested;
  final bool partial;
  final String? reportPath;
  final String? lastError;
  final Map<String, Object?> extra;

  /// guards 中的历史 barrier 标记（只需 D 在进入 history 阶段时置 true）。
  bool get historyBarrierArmed => guards['historyBarrierArmed'] == true;

  Map<String, Object?> toJson() {
    final normalizedGuards = <String, Object?>{
      ...guards,
      'mergeId': mergeId,
      'sourceRoot': sourceRoot,
      'targetRoot': targetRoot,
      'active': true,
      'phase': phase.wire,
      'targetWritesStarted': targetWritesStarted,
      'historyBarrierArmed': historyBarrierArmed,
    };
    return <String, Object?>{
      'schemaVersion': schemaVersion,
      'mergeId': mergeId,
      'createdAt': createdAt,
      'updatedAt': updatedAt,
      'phase': phase.wire,
      'sourceRoot': sourceRoot,
      'targetRoot': targetRoot,
      'sourceLibraryId': sourceLibraryId,
      'targetLibraryId': targetLibraryId,
      'planFingerprint': planFingerprint,
      'targetWritesStarted': targetWritesStarted,
      'guards': normalizedGuards,
      'folders': [for (final folder in folders) folder.toJson()],
      'items': [for (final item in items) item.toJson()],
      'history': history.toJson(),
      'cutover': cutover,
      'locations': locations,
      'ownedPaths': ownedPaths,
      'stopRequested': stopRequested,
      'partial': partial,
      'reportPath': reportPath,
      'lastError': lastError,
      for (final entry in extra.entries)
        if (!_mergeJournalStandardKeys.contains(entry.key))
          entry.key: entry.value,
    };
  }

  factory MergeJournal.fromJson(Map<String, Object?> json) {
    final rawGuards = json['guards'];
    final guards =
        rawGuards is Map ? _stringKeyedMap(rawGuards) : <String, Object?>{};
    final rawFolders = json['folders'];
    final folders = <MergeFolderPlan>[
      if (rawFolders is List)
        for (final raw in rawFolders)
          if (raw is Map) MergeFolderPlan.fromJson(_stringKeyedMap(raw)),
    ];
    final rawItems = json['items'];
    final items = <MergeItemPlan>[
      if (rawItems is List)
        for (final raw in rawItems)
          if (raw is Map) MergeItemPlan.fromJson(_stringKeyedMap(raw)),
    ];
    final rawHistory = json['history'];
    final rawCutover = json['cutover'];
    final rawLocations = json['locations'];
    final rawOwned = json['ownedPaths'];
    final extra = <String, Object?>{};
    for (final entry in json.entries) {
      if (!_mergeJournalStandardKeys.contains(entry.key)) {
        extra[entry.key] = entry.value;
      }
    }
    return MergeJournal(
      schemaVersion: _readIntValue(json['schemaVersion']) ??
          kPixivLibraryMergeJournalSchemaVersion,
      mergeId: json['mergeId']?.toString() ?? '',
      createdAt: _readIntValue(json['createdAt']),
      updatedAt: _readIntValue(json['updatedAt']),
      phase: MergePhase.fromWire(json['phase']),
      sourceRoot: json['sourceRoot']?.toString() ?? '',
      targetRoot: json['targetRoot']?.toString() ?? '',
      sourceLibraryId: json['sourceLibraryId']?.toString() ?? '',
      targetLibraryId: json['targetLibraryId']?.toString() ?? '',
      planFingerprint: json['planFingerprint']?.toString() ?? '',
      targetWritesStarted: json['targetWritesStarted'] == true,
      guards: guards,
      folders: folders,
      items: items,
      history: rawHistory is Map
          ? MergeHistoryReport.fromJson(_stringKeyedMap(rawHistory))
          : const MergeHistoryReport(),
      cutover: rawCutover is Map ? _stringKeyedMap(rawCutover) : const {},
      locations: rawLocations is Map ? _stringKeyedMap(rawLocations) : const {},
      ownedPaths: rawOwned is Map ? _stringKeyedMap(rawOwned) : const {},
      stopRequested: json['stopRequested'] == true,
      partial: json['partial'] == true,
      reportPath: json['reportPath']?.toString(),
      lastError: json['lastError']?.toString(),
      extra: extra,
    );
  }

  MergeJournal copyWith({
    int? schemaVersion,
    String? mergeId,
    Object? createdAt = _mergeJournalNotProvided,
    Object? updatedAt = _mergeJournalNotProvided,
    MergePhase? phase,
    String? sourceRoot,
    String? targetRoot,
    String? sourceLibraryId,
    String? targetLibraryId,
    String? planFingerprint,
    bool? targetWritesStarted,
    Map<String, Object?>? guards,
    bool? historyBarrierArmed,
    List<MergeFolderPlan>? folders,
    List<MergeItemPlan>? items,
    MergeHistoryReport? history,
    Map<String, Object?>? cutover,
    Map<String, Object?>? locations,
    Map<String, Object?>? ownedPaths,
    bool? stopRequested,
    bool? partial,
    Object? reportPath = _mergeJournalNotProvided,
    Object? lastError = _mergeJournalNotProvided,
    Map<String, Object?>? extra,
  }) {
    T? pick<T>(Object? value, T? current) =>
        identical(value, _mergeJournalNotProvided) ? current : value as T?;
    var nextGuards = guards ?? this.guards;
    if (historyBarrierArmed != null) {
      nextGuards = <String, Object?>{
        ...nextGuards,
        'historyBarrierArmed': historyBarrierArmed,
      };
    }
    return MergeJournal(
      schemaVersion: schemaVersion ?? this.schemaVersion,
      mergeId: mergeId ?? this.mergeId,
      createdAt: pick<int>(createdAt, this.createdAt),
      updatedAt: pick<int>(updatedAt, this.updatedAt),
      phase: phase ?? this.phase,
      sourceRoot: sourceRoot ?? this.sourceRoot,
      targetRoot: targetRoot ?? this.targetRoot,
      sourceLibraryId: sourceLibraryId ?? this.sourceLibraryId,
      targetLibraryId: targetLibraryId ?? this.targetLibraryId,
      planFingerprint: planFingerprint ?? this.planFingerprint,
      targetWritesStarted: targetWritesStarted ?? this.targetWritesStarted,
      guards: nextGuards,
      folders: folders ?? this.folders,
      items: items ?? this.items,
      history: history ?? this.history,
      cutover: cutover ?? this.cutover,
      locations: locations ?? this.locations,
      ownedPaths: ownedPaths ?? this.ownedPaths,
      stopRequested: stopRequested ?? this.stopRequested,
      partial: partial ?? this.partial,
      reportPath: pick<String>(reportPath, this.reportPath),
      lastError: pick<String>(lastError, this.lastError),
      extra: extra ?? this.extra,
    );
  }
}

/// 报告列表/按 mergeId 读取的单条记录；损坏文件也形成一条可展示记录。
enum MergeReportReadState { missing, valid, corrupt }

class MergeStoredReport {
  const MergeStoredReport({
    required this.state,
    required this.mergeId,
    required this.path,
    this.report,
    this.error,
    this.sortTimeMs = 0,
  });

  final MergeReportReadState state;
  final String mergeId;
  final String path;
  final MergeReport? report;
  final String? error;
  final int sortTimeMs;

  bool get isValid => state == MergeReportReadState.valid && report != null;
  bool get isCorrupt => state == MergeReportReadState.corrupt;
  bool get isMissing => state == MergeReportReadState.missing;
}

// ---------------------------------------------------------------------------
// 存储：journal / report / manifest / 备份路径 / 归档
// ---------------------------------------------------------------------------

class MergeJournalStore {
  MergeJournalStore({required String baseDir})
      : baseDir = p.normalize(p.absolute(baseDir));

  /// 生产便捷构造：`MergeJournalStore.forDataPath(App.dataPath)`。
  factory MergeJournalStore.forDataPath(String dataPath) => MergeJournalStore(
        baseDir: pixivLibraryMergeBaseDirForDataPath(dataPath),
      );

  final String baseDir;

  String get journalPath => p.join(baseDir, kPixivLibraryMergeJournalFileName);
  String get journalPartPath => '$journalPath.part';
  String get reportsDirPath => p.join(baseDir, 'reports');
  String get manifestsDirPath => p.join(baseDir, 'manifests');
  String get historyBackupsDirPath => p.join(baseDir, 'history-backups');
  String get archiveDirPath => p.join(baseDir, 'archive');

  String _checkedMergeId(String mergeId, [String name = 'mergeId']) {
    if (!isValidPixivMergeId(mergeId)) {
      throw ArgumentError.value(mergeId, name, '不是安全的 mergeId');
    }
    return mergeId;
  }

  String reportPathFor(String mergeId) =>
      p.join(reportsDirPath, '${_checkedMergeId(mergeId)}.json');

  String manifestDirFor(String mergeId) =>
      p.join(manifestsDirPath, _checkedMergeId(mergeId));

  /// manifest 的稳定路径；`itemKey` 的哈希见 [pixivMergeItemKeyHash]。
  String manifestPathFor(String mergeId, String itemKey) => p.join(
        manifestDirFor(mergeId),
        '${pixivMergeItemKeyHash(itemKey)}.json',
      );

  String historyBackupDirFor(String mergeId) =>
      p.join(historyBackupsDirPath, _checkedMergeId(mergeId));

  /// `history-<dbKey>-r<attempt>.db`；dbKey 只允许 `[A-Za-z0-9_-]`。
  String historyBackupFileNameFor(String dbKey, int attempt) {
    if (!_backupKeyPattern.hasMatch(dbKey)) {
      throw ArgumentError.value(dbKey, 'dbKey', '不是安全的备份键');
    }
    if (attempt < 1) {
      throw ArgumentError.value(attempt, 'attempt', '必须 >= 1');
    }
    return 'history-$dbKey-r$attempt.db';
  }

  String historyBackupPathFor(String mergeId, String dbKey, int attempt) =>
      p.join(
        historyBackupDirFor(mergeId),
        historyBackupFileNameFor(dbKey, attempt),
      );

  String archiveJournalPathFor(String mergeId) =>
      p.join(archiveDirPath, '${_checkedMergeId(mergeId)}-journal.json');

  // ----- journal 读取（全部同步、读-only） -----

  /// 原始解码：只负责“文件是否存在 + 是 JSON Map”，不校验业务字段。
  /// 缺失返回 null；不可读/非 JSON/非对象抛 [MergeJournalCorruptException]。
  Map<String, Object?>? readJournalRaw() {
    final file = File(journalPath);
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) {
        throw const FormatException('journal 顶层不是 JSON 对象');
      }
      return _stringKeyedMap(decoded);
    } on FormatException catch (error) {
      throw MergeJournalCorruptException(
        'journal.json 不是合法 JSON 对象：${error.message}',
        path: journalPath,
      );
    } on FileSystemException catch (error) {
      throw MergeJournalCorruptException(
        '无法读取 journal.json：${error.message}',
        path: journalPath,
      );
    }
  }

  ({MergeJournalReadState state, Map<String, Object?>? raw, String? error})
      _loadJournalForGate() {
    final file = File(journalPath);
    bool exists;
    try {
      exists = file.existsSync();
    } catch (error) {
      return (
        state: MergeJournalReadState.corrupt,
        raw: null,
        error: '无法访问 journal.json：$error',
      );
    }
    if (!exists) {
      return (
        state: MergeJournalReadState.missing,
        raw: null,
        error: null,
      );
    }
    Map<String, Object?> raw;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) {
        return (
          state: MergeJournalReadState.corrupt,
          raw: null,
          error: 'journal.json 顶层不是 JSON 对象',
        );
      }
      raw = _stringKeyedMap(decoded);
    } on FileSystemException catch (error) {
      return (
        state: MergeJournalReadState.corrupt,
        raw: null,
        error: '无法读取 journal.json：${error.message}',
      );
    } on FormatException catch (error) {
      return (
        state: MergeJournalReadState.corrupt,
        raw: null,
        error: 'journal.json 不是合法 JSON：${error.message}',
      );
    } catch (error) {
      return (
        state: MergeJournalReadState.corrupt,
        raw: null,
        error: '读取 journal.json 失败：$error',
      );
    }
    final version = raw['schemaVersion'];
    if (version is! int) {
      return (
        state: MergeJournalReadState.corrupt,
        raw: raw,
        error: 'journal.json 缺少整数 schemaVersion',
      );
    }
    if (version != kPixivLibraryMergeJournalSchemaVersion) {
      return (
        state: MergeJournalReadState.unsupportedVersion,
        raw: raw,
        error: '不支持的 journal schemaVersion：$version',
      );
    }
    final schemaError = _journalGateSchemaError(raw);
    if (schemaError != null) {
      return (
        state: MergeJournalReadState.corrupt,
        raw: raw,
        error: schemaError,
      );
    }
    return (state: MergeJournalReadState.valid, raw: raw, error: null);
  }

  /// 完整读取：`valid` 时才给出可用的 [MergeJournal]；损坏/版本不符不抛。
  MergeJournalReadResult readJournal() {
    final loaded = _loadJournalForGate();
    if (loaded.state != MergeJournalReadState.valid || loaded.raw == null) {
      return MergeJournalReadResult(
        state: loaded.state,
        path: journalPath,
        error: loaded.error,
      );
    }
    try {
      return MergeJournalReadResult(
        state: MergeJournalReadState.valid,
        path: journalPath,
        journal: MergeJournal.fromJson(loaded.raw!),
      );
    } catch (error) {
      return MergeJournalReadResult(
        state: MergeJournalReadState.corrupt,
        path: journalPath,
        error: 'journal 内容解析失败：$error',
      );
    }
  }

  /// 启动闸门用：同步、永不抛、只读必需字段（不解码 items/folders）。
  ///
  /// `exists == true`（即使 `corrupt`/`unsupportedVersion`）就应阻断。
  /// 只读不写，不删除损坏 journal。
  MergeJournalStatus readJournalStatusOnly() {
    try {
      final loaded = _loadJournalForGate();
      final partPresent = File(journalPartPath).existsSync();
      if (loaded.state != MergeJournalReadState.valid || loaded.raw == null) {
        return MergeJournalStatus(
          state: loaded.state,
          path: journalPath,
          hasPartFile: partPresent,
          error: loaded.error,
        );
      }
      final raw = loaded.raw!;
      final guards = _stringKeyedMap(raw['guards']);
      return MergeJournalStatus(
        state: MergeJournalReadState.valid,
        path: journalPath,
        mergeId: raw['mergeId'] as String,
        sourceRoot: raw['sourceRoot'] as String,
        targetRoot: raw['targetRoot'] as String,
        phase: MergePhase.fromWire(raw['phase']),
        schemaVersion: raw['schemaVersion'] as int,
        targetWritesStarted: raw['targetWritesStarted'] == true,
        historyBarrierArmed: guards['historyBarrierArmed'] == true,
        hasPartFile: partPresent,
      );
    } catch (error) {
      // 绝不把“读不出来”当没有 journal。
      return MergeJournalStatus(
        state: MergeJournalReadState.corrupt,
        path: journalPath,
        error: '读取 journal 状态失败：$error',
      );
    }
  }

  // ----- journal 写入 / 更新 / 归档 / 清除 -----

  /// 原子写入活动 journal（首写或同 mergeId 替换）。失败时旧 `journal.json`
  /// 保持不变；`.part` 尽力清理。
  ///
  /// 守卫（fail-closed）：已有损坏/不支持版本的 journal、或已有**另一个**
  /// mergeId 的合法 journal → 拒绝写入（不覆盖）。因此新合并绝不能靠
  /// writeJournal 抹掉旧证物；必须先显式恢复/归档/清除。同 mergeId 的合法
  /// journal 允许原子替换（等价 update）。
  Future<void> writeJournal(MergeJournal journal) async {
    _validateJournalForWrite(journal);
    final existing = readJournal();
    if (existing.state == MergeJournalReadState.corrupt ||
        existing.state == MergeJournalReadState.unsupportedVersion) {
      throw MergeJournalCorruptException(
        existing.error ?? '已有 journal 损坏/版本不支持，拒绝覆盖',
        path: journalPath,
      );
    }
    if (existing.state == MergeJournalReadState.valid &&
        existing.journal!.mergeId != journal.mergeId) {
      throw MergeStoreConflictException(
        '已有另一个未完成合并的 journal（mergeId=${existing.journal!.mergeId}），'
        '拒绝用 ${journal.mergeId} 覆盖',
        path: journalPath,
      );
    }
    final bytes = utf8.encode(jsonEncode(journal.toJson()));
    await _atomicWriteFile(journalPath, bytes);
  }

  /// 读取-校验-修改-原子写回；仅 `valid` 的 journal 可改。
  ///
  /// 缺失抛 [MergeJournalMissingException]，损坏抛 [MergeJournalCorruptException]，
  /// 且绝不覆盖损坏文件。`mergeId` 不允许改变。
  Future<MergeJournal> updateJournal(
    MergeJournal Function(MergeJournal current) update, {
    bool touchUpdatedAt = true,
    int? nowMs,
  }) async {
    final result = readJournal();
    switch (result.state) {
      case MergeJournalReadState.missing:
        throw MergeJournalMissingException('活动 journal 不存在', path: journalPath);
      case MergeJournalReadState.valid:
        break;
      case MergeJournalReadState.corrupt:
      case MergeJournalReadState.unsupportedVersion:
        throw MergeJournalCorruptException(
          result.error ?? 'journal 不可用',
          path: journalPath,
        );
    }
    final current = result.journal!;
    final next = update(current);
    if (next.mergeId != current.mergeId) {
      throw MergeStoreConflictException(
        'updateJournal 不允许修改 mergeId（${current.mergeId} → ${next.mergeId}）',
        path: journalPath,
      );
    }
    final updated = touchUpdatedAt
        ? next.copyWith(
            updatedAt: nowMs ?? DateTime.now().millisecondsSinceEpoch,
          )
        : next;
    await writeJournal(updated);
    return updated;
  }

  /// 把活动 journal 复制归档到 `archive/<mergeId>-journal.json`（**不删除活动**）。
  /// 已有同内容档直接复用；内容不同则递增 `-2`、`-3`，绝不覆盖旧档。
  Future<String> archiveJournal({String? expectedMergeId}) async {
    final result = readJournal();
    if (result.state == MergeJournalReadState.missing) {
      throw MergeJournalMissingException('活动 journal 不存在，无法归档',
          path: journalPath);
    }
    if (!result.isValid) {
      throw MergeJournalCorruptException(
        result.error ?? 'journal 不可用，拒绝归档',
        path: journalPath,
      );
    }
    final journal = result.journal!;
    if (expectedMergeId != null && journal.mergeId != expectedMergeId) {
      throw MergeStoreConflictException(
        '活动 journal 的 mergeId=${journal.mergeId}，与期望 $expectedMergeId 不符',
        path: journalPath,
      );
    }
    return _writeUniqueArchive(
      archiveDirPath,
      journal.mergeId,
      'journal',
      utf8.encode(jsonEncode(journal.toJson())),
    );
  }

  /// 仅在 `valid` 且 mergeId 与期望一致时删除活动 journal（以及自有 `.part`）。
  /// 缺失返回 false（幂等）；损坏/不匹配抛异常且不删除。
  Future<bool> clearJournal({required String mergeId}) async {
    final result = readJournal();
    if (result.state == MergeJournalReadState.missing) return false;
    if (!result.isValid) {
      throw MergeJournalCorruptException(
        result.error ?? 'journal 不可用，拒绝删除',
        path: journalPath,
      );
    }
    if (result.journal!.mergeId != mergeId) {
      throw MergeStoreConflictException(
        '活动 journal 的 mergeId=${result.journal!.mergeId}，不允许用 $mergeId 清除',
        path: journalPath,
      );
    }
    final file = File(journalPath);
    if (await file.exists()) await file.delete();
    await _tryDeleteRegularFile(journalPartPath);
    if (await file.exists()) {
      throw MergeStoreException('活动 journal 删除后仍存在', path: journalPath);
    }
    return true;
  }

  /// 先归档（不覆盖）再清活动 journal；任一步失败都不继续。返回归档路径。
  Future<String> archiveAndClearJournal({required String mergeId}) async {
    final archivePath = await archiveJournal(expectedMergeId: mergeId);
    await clearJournal(mergeId: mergeId);
    return archivePath;
  }

  /// 清理本存储自有 `.part` 残留（绝不动正式 journal/report/manifest/archive）。
  /// 返回删除成功的文件数；删除失败不阻塞（不抛）。
  Future<int> cleanupOwnPartFiles({String? mergeId}) async {
    var removed = 0;
    Future<void> tryRemove(String path) async {
      try {
        final type = FileSystemEntity.typeSync(path, followLinks: false);
        if (type == FileSystemEntityType.file &&
            await _tryDeleteRegularFile(path)) {
          removed++;
        }
      } catch (_) {
        // 清理 .part 是尽力而为，不阻塞恢复。
      }
    }

    await tryRemove(journalPartPath);
    final base = Directory(baseDir);
    if (!base.existsSync()) return removed;
    if (mergeId != null) {
      _checkedMergeId(mergeId);
      await tryRemove('${reportPathFor(mergeId)}.part');
      final manifestDir = Directory(manifestDirFor(mergeId));
      if (manifestDir.existsSync()) {
        for (final entity in manifestDir.listSync(followLinks: false)) {
          if (entity is File && entity.path.endsWith('.json.part')) {
            await tryRemove(entity.path);
          }
        }
      }
      final archiveDir = Directory(archiveDirPath);
      if (archiveDir.existsSync()) {
        final prefix = '$mergeId-journal';
        for (final entity in archiveDir.listSync(followLinks: false)) {
          if (entity is File &&
              p.basename(entity.path).startsWith(prefix) &&
              entity.path.endsWith('.json.part')) {
            await tryRemove(entity.path);
          }
        }
      }
      return removed;
    }
    try {
      for (final entity in base.listSync(recursive: true, followLinks: false)) {
        if (entity is File) {
          final name = p.basename(entity.path);
          if (name == 'journal.json.part' || name.endsWith('.json.part')) {
            await tryRemove(entity.path);
          }
        }
      }
    } catch (_) {
      // 目录遍历失败只影响清理覆盖度，不影响正式文件。
    }
    return removed;
  }

  // ----- 报告 -----

  /// 原子写入（更新同一 mergeId 的部分报告是允许的）；schemaVersion 必须为 2。
  Future<void> writeReport(MergeReport report) async {
    if (report.schemaVersion != kPixivLibraryMergeReportSchemaVersion) {
      throw ArgumentError.value(
        report.schemaVersion,
        'report.schemaVersion',
        '只接受 schemaVersion $kPixivLibraryMergeReportSchemaVersion',
      );
    }
    _checkedMergeId(report.mergeId);
    final map = report.toJson();
    final error = _reportSchemaError(map, report.mergeId);
    if (error != null) {
      throw ArgumentError.value(error, 'report', '报告结构不符合 schema v2');
    }
    await _atomicWriteFile(
      reportPathFor(report.mergeId),
      utf8.encode(jsonEncode(map)),
    );
  }

  /// 读取单份报告：缺失 → null；损坏/版本不符 → 抛 [MergeReportCorruptException]。
  MergeReport? readReport(String mergeId) {
    final record = readReportRecord(mergeId);
    switch (record.state) {
      case MergeReportReadState.missing:
        return null;
      case MergeReportReadState.valid:
        return record.report;
      case MergeReportReadState.corrupt:
        throw MergeReportCorruptException(
          record.error ?? '报告损坏',
          path: record.path,
        );
    }
  }

  /// 非抛版本：缺失/损坏/有效用 [MergeStoredReport.state] 区分。
  MergeStoredReport readReportRecord(String mergeId) {
    _checkedMergeId(mergeId);
    final path = reportPathFor(mergeId);
    final file = File(path);
    if (!file.existsSync()) {
      return MergeStoredReport(
        state: MergeReportReadState.missing,
        mergeId: mergeId,
        path: path,
      );
    }
    return _decodeStoredReport(file, mergeId);
  }

  /// 枚举全部持久报告（损坏的也保留为 corrupt 条目，不抛、不删）。
  /// 按 updatedAt（缺失则 generatedAt/修改时间）倒序，同时间按 mergeId 升序。
  List<MergeStoredReport> listReports() {
    final directory = Directory(reportsDirPath);
    if (!directory.existsSync()) return const <MergeStoredReport>[];
    final result = <MergeStoredReport>[];
    List<FileSystemEntity> entries;
    try {
      entries = directory.listSync(followLinks: false);
    } catch (_) {
      return const <MergeStoredReport>[];
    }
    for (final entity in entries) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (!name.endsWith('.json') || name.endsWith('.json.part')) continue;
      final mergeId = name.substring(0, name.length - '.json'.length);
      // 文件名不合 mergeId 规则的仍作为损坏记录展示，不猜、不删。
      result.add(_decodeStoredReport(entity, mergeId));
    }
    result.sort((a, b) {
      final byTime = b.sortTimeMs.compareTo(a.sortTimeMs);
      if (byTime != 0) return byTime;
      return a.mergeId.compareTo(b.mergeId);
    });
    return result;
  }

  MergeStoredReport _decodeStoredReport(File file, String expectedMergeId) {
    final path = file.path;
    int modified = 0;
    try {
      modified = file.lastModifiedSync().millisecondsSinceEpoch;
    } catch (_) {}
    MergeStoredReport corrupt(String message) => MergeStoredReport(
          state: MergeReportReadState.corrupt,
          mergeId: expectedMergeId,
          path: path,
          error: message,
          sortTimeMs: modified,
        );
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return corrupt('报告顶层不是 JSON 对象');
      final map = _stringKeyedMap(decoded);
      final error = _reportSchemaError(map, expectedMergeId);
      if (error != null) return corrupt(error);
      final report = MergeReport.fromJson(map);
      final updated = report.updatedAt > 0
          ? report.updatedAt
          : (report.generatedAt > 0 ? report.generatedAt : modified);
      return MergeStoredReport(
        state: MergeReportReadState.valid,
        mergeId: report.mergeId,
        path: path,
        report: report,
        sortTimeMs: updated,
      );
    } on FileSystemException catch (error) {
      return corrupt('读取报告失败：${error.message}');
    } on FormatException catch (error) {
      return corrupt('报告不是合法 JSON：${error.message}');
    } catch (error) {
      return corrupt('解析报告失败：$error');
    }
  }

  /// 把有效报告复制归档到 `archive/<mergeId>-report*.json`（**不移动/不删除**
  /// `reports/<mergeId>.json`）。已有同内容档复用，不覆盖旧档。报告本身按
  /// 计划永久保留在 reports/，应用不自动清理。
  Future<String> archiveReport(String mergeId) async {
    final record = readReportRecord(mergeId);
    if (record.state == MergeReportReadState.missing) {
      throw MergeStoreConflictException('报告不存在，无法归档', path: record.path);
    }
    if (!record.isValid) {
      throw MergeReportCorruptException(
        record.error ?? '报告损坏，拒绝归档',
        path: record.path,
      );
    }
    final bytes = await File(record.path).readAsBytes();
    return _writeUniqueArchive(
      archiveDirPath,
      mergeId,
      'report',
      bytes,
    );
  }

  // ----- manifest -----

  /// 写入完整 manifest（原子写）。同一 itemKey 同内容幂等；不同内容/损坏文件
  /// 不覆盖，抛 [MergeStoreConflictException]/[MergeManifestCorruptException]。
  Future<String> writeManifest(
    String mergeId,
    String itemKey,
    PixivEntityManifest manifest,
  ) async {
    final path = manifestPathFor(mergeId, itemKey);
    final existingFile = File(path);
    if (existingFile.existsSync()) {
      final existing = readManifest(mergeId, itemKey);
      if (existing != null &&
          existing.form == manifest.form &&
          existing.canonicalDigest == manifest.canonicalDigest) {
        return path;
      }
      throw MergeStoreConflictException(
        '该 itemKey 已有不同内容的 manifest，拒绝覆盖',
        path: path,
      );
    }
    await _atomicWriteFile(path, utf8.encode(jsonEncode(manifest.toJson())));
    return path;
  }

  /// 读取完整 manifest：缺失 → null；损坏/摘要不符 → [MergeManifestCorruptException]。
  PixivEntityManifest? readManifest(String mergeId, String itemKey) {
    final path = manifestPathFor(mergeId, itemKey);
    final file = File(path);
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) {
        throw const FormatException('manifest 顶层不是 JSON 对象');
      }
      return PixivEntityManifest.fromJson(_stringKeyedMap(decoded));
    } on FileSystemException catch (error) {
      throw MergeManifestCorruptException(
        '读取 manifest 失败：${error.message}',
        path: path,
      );
    } on FormatException catch (error) {
      throw MergeManifestCorruptException(
        'manifest 损坏：${error.message}',
        path: path,
      );
    } catch (error) {
      throw MergeManifestCorruptException(
        'manifest 解析失败：$error',
        path: path,
      );
    }
  }

  // ----- 历史备份路径（实际 VACUUM INTO / 校验由 E 的自有连接完成） -----

  List<String> listHistoryBackups(String mergeId) {
    final directory = Directory(historyBackupDirFor(mergeId));
    if (!directory.existsSync()) return const <String>[];
    final paths = <String>[];
    try {
      for (final entity in directory.listSync(followLinks: false)) {
        if (entity is File && entity.path.endsWith('.db')) {
          paths.add(entity.path);
        }
      }
    } catch (_) {
      return const <String>[];
    }
    paths.sort();
    return paths;
  }

  /// 第一个不存在的 attempt（从 1 起）；不创建目录、不写文件。
  /// 仅看目录内已有文件名，不替代 journal 里已记录的 attempts。
  int nextHistoryBackupAttempt(String mergeId, String dbKey) {
    // 校验 dbKey，即使目录不存在也尽早失败。
    historyBackupFileNameFor(dbKey, 1);
    final directory = Directory(historyBackupDirFor(mergeId));
    if (!directory.existsSync()) return 1;
    final pattern = RegExp(
      '^history-${RegExp.escape(dbKey)}-r([0-9]+)\\.db\$',
    );
    var maxSeen = 0;
    try {
      for (final entity in directory.listSync(followLinks: false)) {
        if (entity is! File) continue;
        final match = pattern.firstMatch(p.basename(entity.path));
        if (match == null) continue;
        final attempt = int.tryParse(match.group(1)!) ?? 0;
        if (attempt > maxSeen) maxSeen = attempt;
      }
    } catch (_) {
      return maxSeen + 1;
    }
    return maxSeen + 1;
  }

  // ----- 内部原子写/归档辅助 -----

  Future<void> _atomicWriteFile(String path, List<int> bytes) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    final part = File('$path.part');
    try {
      await part.writeAsBytes(bytes, flush: true);
      await retryWindowsRename(() => part.rename(path));
    } catch (_) {
      await _tryDeleteRegularFile(part.path);
      rethrow;
    }
  }

  Future<String> _writeUniqueArchive(
    String archiveDirectory,
    String mergeId,
    String kind,
    List<int> bytes,
  ) async {
    final safeId = _checkedMergeId(mergeId);
    for (var attempt = 1;; attempt++) {
      final name =
          attempt == 1 ? '$safeId-$kind.json' : '$safeId-$kind-$attempt.json';
      final candidate = p.join(archiveDirectory, name);
      final file = File(candidate);
      if (file.existsSync()) {
        try {
          final existing = await file.readAsBytes();
          if (_bytesEqual(existing, bytes)) return candidate;
        } catch (_) {
          // 读不了旧档，按“已有不同内容”处理，换下一个后缀，绝不覆盖。
        }
        continue;
      }
      await _atomicWriteFile(candidate, bytes);
      return candidate;
    }
  }

  Future<bool> _tryDeleteRegularFile(String path) async {
    try {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type != FileSystemEntityType.file) return false;
      await File(path).delete();
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// 只读闸门/写入校验共用的字段检查（不含 folders/items 的深度解码）。
String? _journalGateSchemaError(Map<String, Object?> raw) {
  final mergeId = raw['mergeId'];
  if (mergeId is! String || !isValidPixivMergeId(mergeId)) {
    return 'journal.json 的 mergeId 缺失或不安全';
  }
  for (final key in const <String>['sourceRoot', 'targetRoot']) {
    final value = raw[key];
    if (value is! String || value.trim().isEmpty) {
      return 'journal.json 的 $key 缺失或为空';
    }
  }
  final phaseWire = raw['phase'];
  final phase = MergePhase.fromWire(phaseWire);
  if (phase == MergePhase.unknown || phaseWire is! String) {
    return 'journal.json 的 phase 缺失或不合法';
  }
  if (raw['targetWritesStarted'] is! bool) {
    return 'journal.json 的 targetWritesStarted 缺失或不是 bool';
  }
  final rawGuards = raw['guards'];
  if (rawGuards is! Map) return 'journal.json 的 guards 缺失或不是对象';
  final guards = _stringKeyedMap(rawGuards);
  if (guards['mergeId'] != mergeId ||
      guards['sourceRoot'] != raw['sourceRoot'] ||
      guards['targetRoot'] != raw['targetRoot'] ||
      guards['phase'] != phaseWire ||
      guards['targetWritesStarted'] != raw['targetWritesStarted']) {
    return 'journal.json 的 guards 与顶层字段不一致';
  }
  if (guards['active'] is! bool || guards['historyBarrierArmed'] is! bool) {
    return 'journal.json 的 guards 缺少 active/historyBarrierArmed';
  }
  for (final key in const <String>['folders', 'items']) {
    final value = raw[key];
    if (value != null &&
        (value is! List || value.any((element) => element is! Map))) {
      return 'journal.json 的 $key 不是对象数组';
    }
  }
  for (final key in const <String>[
    'history',
    'cutover',
    'locations',
    'ownedPaths'
  ]) {
    final value = raw[key];
    if (value != null && value is! Map) {
      return 'journal.json 的 $key 不是对象';
    }
  }
  for (final key in const <String>['stopRequested', 'partial']) {
    final value = raw[key];
    if (value != null && value is! bool) {
      return 'journal.json 的 $key 不是 bool';
    }
  }
  for (final key in const <String>['createdAt', 'updatedAt']) {
    final value = raw[key];
    if (value != null && value is! int) {
      return 'journal.json 的 $key 不是整数';
    }
  }
  for (final key in const <String>['reportPath', 'lastError']) {
    final value = raw[key];
    if (value != null && value is! String) {
      return 'journal.json 的 $key 不是字符串';
    }
  }
  for (final key in const <String>[
    'sourceLibraryId',
    'targetLibraryId',
    'planFingerprint',
  ]) {
    final value = raw[key];
    if (value != null && value is! String) {
      return 'journal.json 的 $key 不是字符串';
    }
  }
  return null;
}

void _validateJournalForWrite(MergeJournal journal) {
  if (journal.schemaVersion != kPixivLibraryMergeJournalSchemaVersion) {
    throw ArgumentError.value(
      journal.schemaVersion,
      'journal.schemaVersion',
      '只支持 $kPixivLibraryMergeJournalSchemaVersion',
    );
  }
  if (!isValidPixivMergeId(journal.mergeId)) {
    throw ArgumentError.value(
        journal.mergeId, 'journal.mergeId', '不是安全的 mergeId');
  }
  if (journal.sourceRoot.trim().isEmpty || journal.targetRoot.trim().isEmpty) {
    throw ArgumentError('journal.sourceRoot/targetRoot 不能为空');
  }
  if (journal.phase == MergePhase.unknown) {
    throw ArgumentError.value(journal.phase, 'journal.phase', '不能写入 unknown');
  }
  // 校验可 JSON 编码（Map/List 中混入非编码对象时尽早失败，避免半写）。
  jsonEncode(journal.toJson());
}

String? _reportSchemaError(Map<String, Object?> raw, String expectedMergeId) {
  final version = raw['schemaVersion'];
  if (version is! int || version != kPixivLibraryMergeReportSchemaVersion) {
    return '报告 schemaVersion 不是 $kPixivLibraryMergeReportSchemaVersion';
  }
  final mergeId = raw['mergeId'];
  if (mergeId is! String || mergeId.isEmpty) return '报告缺少 mergeId';
  if (mergeId != expectedMergeId) {
    return '报告 mergeId=$mergeId 与文件/期望 $expectedMergeId 不一致';
  }
  for (final key in const <String>['sourceRoot', 'targetRoot', 'currentRoot']) {
    final value = raw[key];
    if (value is! String || value.isEmpty) return '报告缺少 $key';
  }
  for (final key in const <String>['summary', 'history', 'retainedCounts']) {
    if (raw[key] is! Map) return '报告缺少对象字段 $key';
  }
  for (final key in const <String>['items', 'retainedItems', 'folders']) {
    if (raw[key] is! List) return '报告缺少数组字段 $key';
  }
  final phaseWire = raw['phase'];
  final phase = MergePhase.fromWire(phaseWire);
  if (phaseWire is! String || phase == MergePhase.unknown) {
    return '报告 phase 缺失或不合法';
  }
  for (final key in const <String>[
    'partial',
    'stopRequested',
    'targetWritesStarted',
  ]) {
    final value = raw[key];
    if (value != null && value is! bool) return '报告 $key 不是 bool';
  }
  for (final key in const <String>['generatedAt', 'updatedAt']) {
    final value = raw[key];
    if (value != null && value is! int) return '报告 $key 不是整数';
  }
  for (final key in const <String>[
    'blockers',
    'errors',
    'ownedResidualPaths',
    'managedFilesExcluded',
  ]) {
    final value = raw[key];
    if (value != null && value is! List) return '报告 $key 不是数组';
  }
  return null;
}

Map<String, Object?> _stringKeyedMap(Object? value) {
  if (value is! Map) return <String, Object?>{};
  return <String, Object?>{
    for (final entry in value.entries) entry.key.toString(): entry.value,
  };
}

int? _readIntValue(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString());
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// 只读 SQLite 校验 / 行读取（绝不写、绝不调用 PixivLibrary 的写方法）
// ---------------------------------------------------------------------------

/// 只读校验的稳定问题码（wire 字符串；D 可映射为 MergeBlocker.code）。
abstract final class PixivMergeDbIssueCodes {
  static const String rootMissing = 'rootMissing';
  static const String rootIsLink = 'rootIsLink';
  static const String rootNotDirectory = 'rootNotDirectory';
  static const String dbMissing = 'dbMissing';
  static const String dbIsLink = 'dbIsLink';
  static const String dbNotRegularFile = 'dbNotRegularFile';
  static const String dbOpenFailed = 'dbOpenFailed';
  static const String dbCorrupt = 'dbCorrupt';
  static const String tableMissing = 'tableMissing';
  static const String columnMissing = 'columnMissing';
  static const String libraryRowCountInvalid = 'libraryRowCountInvalid';
  static const String libraryIdEmpty = 'libraryIdEmpty';
  static const String rootFolderInvalid = 'rootFolderInvalid';
  static const String folderIdInvalid = 'folderIdInvalid';
  static const String folderInactive = 'folderInactive';
  static const String folderPathInvalid = 'folderPathInvalid';
  static const String folderPathDuplicate = 'folderPathDuplicate';
  static const String folderDirMissing = 'folderDirMissing';
  static const String folderDirIsLink = 'folderDirIsLink';
  static const String folderDirNotDirectory = 'folderDirNotDirectory';
  static const String identityRowCountInvalid = 'identityRowCountInvalid';
  static const String identityMismatch = 'identityMismatch';
  static const String sqliteReadFailed = 'sqliteReadFailed';
}

class PixivMergeDbIssue {
  const PixivMergeDbIssue({
    required this.code,
    required this.message,
    this.path,
    this.folderId,
  });

  final String code;
  final String message;

  /// 出问题的数据库/目录路径（可定位；不用于写）。
  final String? path;
  final String? folderId;

  Map<String, Object?> toJson() => <String, Object?>{
        'code': code,
        'message': message,
        'path': path,
        'folderId': folderId,
      };
}

/// 一个 active folder 的只读快照。`rows` 是 `download` 表原始列（含非 Pixiv 行）。
class PixivMergeReadOnlyFolder {
  const PixivMergeReadOnlyFolder({
    required this.id,
    required this.name,
    required this.relativePath,
    required this.absolutePath,
    required this.state,
    required this.position,
    required this.isDefault,
    required this.isRoot,
    required this.rows,
    this.walFilePresent = false,
    this.shmFilePresent = false,
  });

  final String id;
  final String name;
  final String relativePath;
  final String absolutePath;
  final String state;
  final int position;
  final bool isDefault;
  final bool isRoot;

  /// `download` 表原始行（未按 Pixiv/非 Pixiv 过滤）；校验失败时可能为空。
  final List<Map<String, Object?>> rows;
  final bool walFilePresent;
  final bool shmFilePresent;
}

/// 根库整体只读快照；`isValid == issues.isEmpty`。
class PixivMergeReadOnlyLibrary {
  const PixivMergeReadOnlyLibrary({
    required this.root,
    required this.libraryId,
    required this.folders,
    required this.inactiveFolders,
    required this.operations,
    required this.pendingOperations,
    required this.issues,
    this.rootWalFilePresent = false,
    this.rootShmFilePresent = false,
  });

  /// 规范化（不解析链接）的绝对根路径。
  final String root;
  final String? libraryId;

  /// active folders，按 `position, id` 顺序（与 `PixivLibrary.folders()` 一致）。
  final List<PixivMergeReadOnlyFolder> folders;

  /// state 不是 active 的 `pixiv_folders` 原始行（存在即 issue `folderInactive`）。
  final List<Map<String, Object?>> inactiveFolders;

  /// 根 `pixiv_operations` 全部行（表缺失时为空）。
  final List<Map<String, Object?>> operations;

  /// 其中 stage 不属于 `complete`/`trashed` 的行（即 `PixivLibrary.pending()` 口径）。
  final List<Map<String, Object?>> pendingOperations;
  final List<PixivMergeDbIssue> issues;
  final bool rootWalFilePresent;
  final bool rootShmFilePresent;

  /// 结构、schema、identity 全部通过校验时为 true；任何 issue 都是 false。
  bool get isValid => issues.isEmpty;

  PixivMergeReadOnlyFolder? folderById(String id) {
    for (final folder in folders) {
      if (folder.id == id) return folder;
    }
    return null;
  }

  PixivMergeReadOnlyFolder? get rootFolder => folderById('root');

  Map<String, Object?> toSummaryJson() => <String, Object?>{
        'root': root,
        'libraryId': libraryId,
        'folders': [
          for (final folder in folders)
            <String, Object?>{
              'id': folder.id,
              'name': folder.name,
              'path': folder.relativePath,
              'position': folder.position,
              'isDefault': folder.isDefault,
              'rowCount': folder.rows.length,
            },
        ],
        'inactiveFolders': inactiveFolders.length,
        'pendingOperations': pendingOperations.length,
        'valid': isValid,
        'issues': [for (final issue in issues) issue.toJson()],
      };
}

bool _isRegularFileNoFollow(String path) {
  try {
    return FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.file;
  } catch (_) {
    return false;
  }
}

bool _sqliteQuickCheckOk(Database db) {
  try {
    final rows = db.select('PRAGMA quick_check');
    if (rows.length != 1) return false;
    final value = rows.single.values.isEmpty ? null : rows.single.values.first;
    return value?.toString().toLowerCase() == 'ok';
  } catch (_) {
    return false;
  }
}

Set<String> _sqliteTableNames(Database db) {
  final names = <String>{};
  for (final row in db.select(
    "SELECT name FROM sqlite_master WHERE type='table'",
  )) {
    names.add(row['name'].toString().toLowerCase());
  }
  return names;
}

Set<String> _sqliteColumnNames(Database db, String table) {
  final names = <String>{};
  for (final row in db.select('PRAGMA table_info($table)')) {
    final name = row['name']?.toString().toLowerCase();
    if (name != null) names.add(name);
  }
  return names;
}

bool _checkTableColumns(
  Database db,
  String table,
  Set<String> requiredColumns, {
  required String dbPath,
  String? folderId,
  required List<PixivMergeDbIssue> issues,
}) {
  var ok = true;
  final columns = _sqliteColumnNames(db, table);
  for (final column in requiredColumns) {
    if (!columns.contains(column)) {
      ok = false;
      issues.add(PixivMergeDbIssue(
        code: PixivMergeDbIssueCodes.columnMissing,
        message: '数据表 $table 缺少列 $column',
        path: dbPath,
        folderId: folderId,
      ));
    }
  }
  return ok;
}

List<Map<String, Object?>> _rowsToMaps(ResultSet rows) =>
    <Map<String, Object?>>[
      for (final row in rows) Map<String, Object?>.from(row),
    ];

const Set<String> _downloadColumns = <String>{
  'id',
  'title',
  'subtitle',
  'time',
  'directory',
  'size',
  'json',
};

/// 只读校验一个 Pixiv 根库（以及它的全部 active 子库）。
///
/// 校验口径对应计划 §5.2：根目录/DB 存在可读、不是链接；根表
/// `download/pixiv_library/pixiv_folders` 齐全且列齐；`pixiv_library` 恰好 1
/// 行且 id 非空；`pixiv_folders` 恰好 1 条 active root（id=root/path=.）；
/// active 非 root 行 path 通过 `PixivLibrary.validateSegment` 且不重复、目录
/// 存在且非链接、子库存在可读、`pixiv_folder_identity` 恰好一行且
/// `(library_id, folder_id)` 与根匹配；`pixiv_operations` 如存在可读。
///
/// 非 active folder、缺列、损坏、缺失、identity 不符都会出现在 `issues` 中且
/// `isValid == false`。本函数不会创建目录/DB、不会写入、不会删除或 checkpoint
/// WAL/SHM；对 `download.db-wal` 中已提交数据用 SQLite 只读连接自然读取。
PixivMergeReadOnlyLibrary inspectPixivLibraryReadOnly(String rootPath) {
  final root = p.normalize(p.absolute(rootPath));
  final issues = <PixivMergeDbIssue>[];
  final folders = <PixivMergeReadOnlyFolder>[];
  final inactiveFolders = <Map<String, Object?>>[];
  var operations = <Map<String, Object?>>[];
  var pendingOperations = <Map<String, Object?>>[];
  String? libraryId;
  var rootWalPresent = false;
  var rootShmPresent = false;

  void addIssue(
    String code,
    String message, {
    String? path,
    String? folderId,
  }) {
    issues.add(PixivMergeDbIssue(
      code: code,
      message: message,
      path: path,
      folderId: folderId,
    ));
  }

  PixivMergeReadOnlyLibrary build() => PixivMergeReadOnlyLibrary(
        root: root,
        libraryId: libraryId,
        folders: List<PixivMergeReadOnlyFolder>.unmodifiable(folders),
        inactiveFolders:
            List<Map<String, Object?>>.unmodifiable(inactiveFolders),
        operations: List<Map<String, Object?>>.unmodifiable(operations),
        pendingOperations: List<Map<String, Object?>>.unmodifiable(
          pendingOperations,
        ),
        issues: List<PixivMergeDbIssue>.unmodifiable(issues),
        rootWalFilePresent: rootWalPresent,
        rootShmFilePresent: rootShmPresent,
      );

  try {
    final rootType = FileSystemEntity.typeSync(root, followLinks: false);
    if (rootType == FileSystemEntityType.notFound) {
      addIssue(
        PixivMergeDbIssueCodes.rootMissing,
        '下载根目录不存在',
        path: root,
      );
      return build();
    }
    if (rootType == FileSystemEntityType.link) {
      addIssue(
        PixivMergeDbIssueCodes.rootIsLink,
        '下载根不能是链接/联接',
        path: root,
      );
      return build();
    }
    if (rootType != FileSystemEntityType.directory) {
      addIssue(
        PixivMergeDbIssueCodes.rootNotDirectory,
        '下载根不是目录',
        path: root,
      );
      return build();
    }
  } catch (error) {
    addIssue(
      PixivMergeDbIssueCodes.rootMissing,
      '无法访问下载根目录：$error',
      path: root,
    );
    return build();
  }

  final rootDbPath = p.join(root, 'download.db');
  rootWalPresent = _isRegularFileNoFollow('$rootDbPath-wal');
  rootShmPresent = _isRegularFileNoFollow('$rootDbPath-shm');
  try {
    final dbType = FileSystemEntity.typeSync(rootDbPath, followLinks: false);
    if (dbType == FileSystemEntityType.notFound) {
      addIssue(
        PixivMergeDbIssueCodes.dbMissing,
        '下载根缺少 download.db',
        path: rootDbPath,
      );
      return build();
    }
    if (dbType == FileSystemEntityType.link) {
      addIssue(
        PixivMergeDbIssueCodes.dbIsLink,
        'download.db 不能是链接',
        path: rootDbPath,
      );
      return build();
    }
    if (dbType != FileSystemEntityType.file) {
      addIssue(
        PixivMergeDbIssueCodes.dbNotRegularFile,
        'download.db 不是普通文件',
        path: rootDbPath,
      );
      return build();
    }
  } catch (error) {
    addIssue(
      PixivMergeDbIssueCodes.dbOpenFailed,
      '无法访问 download.db：$error',
      path: rootDbPath,
    );
    return build();
  }

  Database? db;
  try {
    try {
      db = sqlite3.open(rootDbPath, mode: OpenMode.readOnly);
      db.execute('PRAGMA busy_timeout=5000');
    } catch (error) {
      addIssue(
        PixivMergeDbIssueCodes.dbOpenFailed,
        _walHint(
          '只读打开根 download.db 失败：$error',
          rootWalPresent,
        ),
        path: rootDbPath,
      );
      db?.dispose();
      return build();
    }
    if (!_sqliteQuickCheckOk(db)) {
      addIssue(
        PixivMergeDbIssueCodes.dbCorrupt,
        _walHint('根 download.db 未通过 SQLite quick_check', rootWalPresent),
        path: rootDbPath,
      );
      return build();
    }
    Set<String> tables;
    try {
      tables = _sqliteTableNames(db);
    } catch (error) {
      addIssue(
        PixivMergeDbIssueCodes.sqliteReadFailed,
        '读取根库表清单失败：$error',
        path: rootDbPath,
      );
      return build();
    }
    var rootSchemaOk = true;
    for (final table in const <String>[
      'download',
      'pixiv_library',
      'pixiv_folders',
    ]) {
      if (!tables.contains(table)) {
        rootSchemaOk = false;
        addIssue(
          PixivMergeDbIssueCodes.tableMissing,
          '下载根缺少表 $table',
          path: rootDbPath,
        );
      }
    }
    if (!rootSchemaOk) return build();
    final downloadColumnsOk = _checkTableColumns(
      db,
      'download',
      _downloadColumns,
      dbPath: rootDbPath,
      issues: issues,
    );
    final libraryColumnsOk = _checkTableColumns(
      db,
      'pixiv_library',
      const <String>{'id'},
      dbPath: rootDbPath,
      issues: issues,
    );
    final foldersColumnsOk = _checkTableColumns(
      db,
      'pixiv_folders',
      const <String>{
        'id',
        'name',
        'path',
        'position',
        'is_default',
        'state',
      },
      dbPath: rootDbPath,
      issues: issues,
    );
    if (!downloadColumnsOk || !libraryColumnsOk || !foldersColumnsOk) {
      return build();
    }

    // pixiv_library：恰好一行且 id 非空。
    if (libraryColumnsOk) {
      try {
        final rows = db.select('SELECT id FROM pixiv_library');
        if (rows.length != 1) {
          addIssue(
            PixivMergeDbIssueCodes.libraryRowCountInvalid,
            'pixiv_library 应恰好 1 行，实际 ${rows.length} 行',
            path: rootDbPath,
          );
        } else {
          final value = rows.single['id']?.toString() ?? '';
          if (value.isEmpty) {
            addIssue(
              PixivMergeDbIssueCodes.libraryIdEmpty,
              'pixiv_library.id 为空',
              path: rootDbPath,
            );
          } else {
            libraryId = value;
          }
        }
      } catch (error) {
        addIssue(
          PixivMergeDbIssueCodes.sqliteReadFailed,
          '读取 pixiv_library 失败：$error',
          path: rootDbPath,
        );
      }
    }

    // pixiv_operations 可选；存在就必须列齐可读。pending 口径与
    // PixivLibrary.pending() 一致：stage NOT IN ('complete','trashed')。
    if (tables.contains('pixiv_operations')) {
      final opsSchemaOk = _checkTableColumns(
        db,
        'pixiv_operations',
        const <String>{'id', 'kind', 'payload', 'stage', 'error'},
        dbPath: rootDbPath,
        issues: issues,
      );
      if (opsSchemaOk) {
        try {
          operations = _rowsToMaps(db.select('SELECT * FROM pixiv_operations'));
          pendingOperations = <Map<String, Object?>>[
            for (final row in operations)
              if (!const <String>{'complete', 'trashed'}
                  .contains(row['stage']?.toString()))
                row,
          ];
        } catch (error) {
          addIssue(
            PixivMergeDbIssueCodes.sqliteReadFailed,
            '读取 pixiv_operations 失败：$error',
            path: rootDbPath,
          );
        }
      }
    }

    List<Map<String, Object?>> rootRows = <Map<String, Object?>>[];
    if (downloadColumnsOk) {
      try {
        rootRows = _rowsToMaps(db.select('SELECT * FROM download'));
      } catch (error) {
        addIssue(
          PixivMergeDbIssueCodes.sqliteReadFailed,
          '读取根 download 行失败：$error',
          path: rootDbPath,
        );
      }
    }

    List<Map<String, Object?>> folderRows;
    try {
      folderRows = _rowsToMaps(
        db.select('SELECT * FROM pixiv_folders ORDER BY position, id'),
      );
    } catch (error) {
      addIssue(
        PixivMergeDbIssueCodes.sqliteReadFailed,
        '读取 pixiv_folders 失败：$error',
        path: rootDbPath,
      );
      return build();
    }

    var activeRootCount = 0;
    final seenPaths = <String>{};
    for (final row in folderRows) {
      final id = row['id']?.toString() ?? '';
      final name = row['name']?.toString() ?? '';
      final relativePath = row['path']?.toString() ?? '';
      final state = row['state']?.toString() ?? '';
      final position = _readIntValue(row['position']) ?? 0;
      final isDefault = (row['is_default'] == 1) || (row['is_default'] == true);
      if (state != 'active') {
        inactiveFolders.add(row);
        addIssue(
          PixivMergeDbIssueCodes.folderInactive,
          '文件夹 $id 的状态是 $state（不是 active），请先处理回收站/已删除文件夹',
          path: rootDbPath,
          folderId: id,
        );
        continue;
      }
      if (id.isEmpty) {
        addIssue(
          PixivMergeDbIssueCodes.folderIdInvalid,
          'pixiv_folders 存在空 id 的 active 行',
          path: rootDbPath,
        );
        continue;
      }
      if (id == 'root') {
        activeRootCount++;
        if (relativePath != '.') {
          addIssue(
            PixivMergeDbIssueCodes.rootFolderInvalid,
            "root 文件夹的 path 必须是 '.'，实际 '$relativePath'",
            path: rootDbPath,
            folderId: id,
          );
          continue;
        }
        folders.add(PixivMergeReadOnlyFolder(
          id: id,
          name: name,
          relativePath: relativePath,
          absolutePath: root,
          state: state,
          position: position,
          isDefault: isDefault,
          isRoot: true,
          rows: rootRows,
          walFilePresent: rootWalPresent,
          shmFilePresent: rootShmPresent,
        ));
        continue;
      }

      try {
        PixivLibrary.validateSegment(relativePath);
      } catch (error) {
        addIssue(
          PixivMergeDbIssueCodes.folderPathInvalid,
          '文件夹 $id 的 path 不合法：$error',
          path: p.join(root, relativePath),
          folderId: id,
        );
        continue;
      }
      final pathKey = relativePath.toLowerCase();
      if (!seenPaths.add(pathKey)) {
        addIssue(
          PixivMergeDbIssueCodes.folderPathDuplicate,
          '活动文件夹 path 重复：$relativePath',
          path: rootDbPath,
          folderId: id,
        );
      }
      final folderPath = p.join(root, relativePath);
      PixivMergeReadOnlyFolder emptyFolder({
        required bool walPresent,
        required bool shmPresent,
      }) =>
          PixivMergeReadOnlyFolder(
            id: id,
            name: name,
            relativePath: relativePath,
            absolutePath: folderPath,
            state: state,
            position: position,
            isDefault: isDefault,
            isRoot: false,
            rows: const <Map<String, Object?>>[],
            walFilePresent: walPresent,
            shmFilePresent: shmPresent,
          );

      FileSystemEntityType folderType;
      try {
        folderType = FileSystemEntity.typeSync(folderPath, followLinks: false);
      } catch (error) {
        addIssue(
          PixivMergeDbIssueCodes.folderDirMissing,
          '无法访问文件夹目录 $id：$error',
          path: folderPath,
          folderId: id,
        );
        folders.add(emptyFolder(walPresent: false, shmPresent: false));
        continue;
      }
      if (folderType == FileSystemEntityType.notFound) {
        addIssue(
          PixivMergeDbIssueCodes.folderDirMissing,
          '文件夹 $id 的目录不存在：$relativePath',
          path: folderPath,
          folderId: id,
        );
        folders.add(emptyFolder(walPresent: false, shmPresent: false));
        continue;
      }
      if (folderType == FileSystemEntityType.link) {
        addIssue(
          PixivMergeDbIssueCodes.folderDirIsLink,
          '文件夹 $id 的目录是链接，不跟随',
          path: folderPath,
          folderId: id,
        );
        folders.add(emptyFolder(walPresent: false, shmPresent: false));
        continue;
      }
      if (folderType != FileSystemEntityType.directory) {
        addIssue(
          PixivMergeDbIssueCodes.folderDirNotDirectory,
          '文件夹 $id 的路径不是目录',
          path: folderPath,
          folderId: id,
        );
        folders.add(emptyFolder(walPresent: false, shmPresent: false));
        continue;
      }

      final subDbPath = p.join(folderPath, 'download.db');
      final subWalPresent = _isRegularFileNoFollow('$subDbPath-wal');
      final subShmPresent = _isRegularFileNoFollow('$subDbPath-shm');
      FileSystemEntityType subType;
      try {
        subType = FileSystemEntity.typeSync(subDbPath, followLinks: false);
      } catch (error) {
        addIssue(
          PixivMergeDbIssueCodes.dbOpenFailed,
          '无法访问文件夹 $id 的 download.db：$error',
          path: subDbPath,
          folderId: id,
        );
        folders.add(
          emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
        );
        continue;
      }
      if (subType == FileSystemEntityType.notFound) {
        addIssue(
          PixivMergeDbIssueCodes.dbMissing,
          '文件夹 $id 缺少 download.db',
          path: subDbPath,
          folderId: id,
        );
        folders.add(
          emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
        );
        continue;
      }
      if (subType == FileSystemEntityType.link) {
        addIssue(
          PixivMergeDbIssueCodes.dbIsLink,
          '文件夹 $id 的 download.db 是链接',
          path: subDbPath,
          folderId: id,
        );
        folders.add(
          emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
        );
        continue;
      }
      if (subType != FileSystemEntityType.file) {
        addIssue(
          PixivMergeDbIssueCodes.dbNotRegularFile,
          '文件夹 $id 的 download.db 不是普通文件',
          path: subDbPath,
          folderId: id,
        );
        folders.add(
          emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
        );
        continue;
      }

      Database? subDb;
      try {
        try {
          subDb = sqlite3.open(subDbPath, mode: OpenMode.readOnly);
          subDb.execute('PRAGMA busy_timeout=5000');
        } catch (error) {
          addIssue(
            PixivMergeDbIssueCodes.dbOpenFailed,
            _walHint(
              '只读打开文件夹 $id 的 download.db 失败：$error',
              subWalPresent,
            ),
            path: subDbPath,
            folderId: id,
          );
          subDb?.dispose();
          subDb = null;
          folders.add(
            emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
          );
          continue;
        }
        if (!_sqliteQuickCheckOk(subDb)) {
          addIssue(
            PixivMergeDbIssueCodes.dbCorrupt,
            _walHint(
              '文件夹 $id 的 download.db 未通过 SQLite quick_check',
              subWalPresent,
            ),
            path: subDbPath,
            folderId: id,
          );
          folders.add(
            emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
          );
          continue;
        }
        Set<String> subTables;
        try {
          subTables = _sqliteTableNames(subDb);
        } catch (error) {
          addIssue(
            PixivMergeDbIssueCodes.sqliteReadFailed,
            '读取文件夹 $id 的表清单失败：$error',
            path: subDbPath,
            folderId: id,
          );
          folders.add(
            emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
          );
          continue;
        }
        var subSchemaOk = true;
        for (final table in const <String>[
          'download',
          'pixiv_folder_identity',
        ]) {
          if (!subTables.contains(table)) {
            subSchemaOk = false;
            addIssue(
              PixivMergeDbIssueCodes.tableMissing,
              '文件夹 $id 缺少表 $table',
              path: subDbPath,
              folderId: id,
            );
          }
        }
        if (!subSchemaOk) {
          folders.add(
            emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
          );
          continue;
        }
        final subDownloadOk = _checkTableColumns(
          subDb,
          'download',
          _downloadColumns,
          dbPath: subDbPath,
          folderId: id,
          issues: issues,
        );
        final identityOk = _checkTableColumns(
          subDb,
          'pixiv_folder_identity',
          const <String>{'library_id', 'folder_id'},
          dbPath: subDbPath,
          folderId: id,
          issues: issues,
        );
        if (!subDownloadOk || !identityOk) {
          folders.add(
            emptyFolder(walPresent: subWalPresent, shmPresent: subShmPresent),
          );
          continue;
        }

        try {
          final identityRows = subDb.select(
              'SELECT library_id, folder_id FROM pixiv_folder_identity');
          if (identityRows.length != 1) {
            addIssue(
              PixivMergeDbIssueCodes.identityRowCountInvalid,
              '文件夹 $id 的 pixiv_folder_identity 应恰好 1 行，实际 ${identityRows.length} 行',
              path: subDbPath,
              folderId: id,
            );
          } else if (libraryId != null &&
              (identityRows.single['library_id']?.toString() != libraryId ||
                  identityRows.single['folder_id']?.toString() != id)) {
            addIssue(
              PixivMergeDbIssueCodes.identityMismatch,
              '文件夹 $id 的 identity（library_id=${identityRows.single['library_id']}, '
              'folder_id=${identityRows.single['folder_id']}）与根库登记不符',
              path: subDbPath,
              folderId: id,
            );
          }
        } catch (error) {
          addIssue(
            PixivMergeDbIssueCodes.sqliteReadFailed,
            '读取文件夹 $id 的 identity 失败：$error',
            path: subDbPath,
            folderId: id,
          );
        }

        var subRows = <Map<String, Object?>>[];
        try {
          subRows = _rowsToMaps(subDb.select('SELECT * FROM download'));
        } catch (error) {
          addIssue(
            PixivMergeDbIssueCodes.sqliteReadFailed,
            '读取文件夹 $id 的 download 行失败：$error',
            path: subDbPath,
            folderId: id,
          );
        }
        folders.add(PixivMergeReadOnlyFolder(
          id: id,
          name: name,
          relativePath: relativePath,
          absolutePath: folderPath,
          state: state,
          position: position,
          isDefault: isDefault,
          isRoot: false,
          rows: subRows,
          walFilePresent: subWalPresent,
          shmFilePresent: subShmPresent,
        ));
      } finally {
        subDb?.dispose();
      }
    }
    if (activeRootCount != 1) {
      addIssue(
        PixivMergeDbIssueCodes.rootFolderInvalid,
        "pixiv_folders 应恰好有 1 条 active root 行（id='root', path='.'），实际 $activeRootCount 条",
        path: rootDbPath,
      );
    }
  } catch (error) {
    addIssue(
      PixivMergeDbIssueCodes.sqliteReadFailed,
      '只读校验根库时发生未预期错误：$error',
      path: rootDbPath,
    );
  } finally {
    db?.dispose();
  }
  return build();
}

String _walHint(String message, bool walPresent) => walPresent
    ? '$message（存在未 checkpoint 的 download.db-wal；只读校验不修改、不删除、不 recovery）'
    : message;

// ---------------------------------------------------------------------------
// 目标登记：只 INSERT，绝不 INSERT OR REPLACE / ON CONFLICT
// ---------------------------------------------------------------------------

enum MergeTargetRowWriteOutcome {
  /// 本次事务新插入并已提交、读回校验一致。
  inserted,

  /// 同 ID 行已存在且与期望完全一致（恢复幂等，不再插入）。
  alreadyRegistered,

  /// 同 ID 已存在但字段不同：绝不覆盖，报冲突。
  conflictExistingRow,

  /// 同 folder 已有**其它 ID** 的行占用同一 directory 名：报冲突。
  conflictDirectoryOccupied,

  /// DB 缺失/打不开/插入/校验失败（D 按恢复规则处理；不把失败当已登记）。
  failed,
}

class MergeTargetRowWriteResult {
  const MergeTargetRowWriteResult({
    required this.outcome,
    required this.targetFolderPath,
    required this.targetDbPath,
    required this.downloadId,
    required this.targetDirectory,
    this.targetRowDigest,
    this.existingRow,
    this.error,
  });

  final MergeTargetRowWriteOutcome outcome;
  final String targetFolderPath;
  final String targetDbPath;
  final String downloadId;
  final String targetDirectory;

  /// 期望目标行的 [pixivMergeDownloadRowDigest]（inserted/alreadyRegistered 时有）。
  final String? targetRowDigest;

  /// 冲突时已有同 ID 或占用 directory 的行，供报告/诊断。
  final Map<String, Object?>? existingRow;
  final String? error;

  bool get ok =>
      outcome == MergeTargetRowWriteOutcome.inserted ||
      outcome == MergeTargetRowWriteOutcome.alreadyRegistered;
  bool get inserted => outcome == MergeTargetRowWriteOutcome.inserted;
  bool get alreadyRegistered =>
      outcome == MergeTargetRowWriteOutcome.alreadyRegistered;
  bool get conflicted =>
      outcome == MergeTargetRowWriteOutcome.conflictExistingRow ||
      outcome == MergeTargetRowWriteOutcome.conflictDirectoryOccupied;
}

/// 期望写入目标 folder 的行：源行值原样（id/title/subtitle/time/size/json），
/// `directory` 改为目标该 folder 的直属相对名 [targetDirectory]。
MergeSourceRowSnapshot mergeExpectedTargetRow(
  MergeSourceRowSnapshot sourceRow,
  String targetDirectory,
) {
  return MergeSourceRowSnapshot(
    id: sourceRow.id,
    title: sourceRow.title,
    subtitle: sourceRow.subtitle,
    time: sourceRow.time,
    directory: targetDirectory,
    size: sourceRow.size,
    json: sourceRow.json,
  );
}

bool _isSafeChildName(String name) {
  if (name.isEmpty ||
      name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains('\\') ||
      name.contains('\x00') ||
      p.basename(name) != name) {
    return false;
  }
  return true;
}

bool _sameDownloadRow(
  MergeSourceRowSnapshot a,
  MergeSourceRowSnapshot b,
) {
  return a.id == b.id &&
      a.title == b.title &&
      a.subtitle == b.subtitle &&
      a.time == b.time &&
      a.directory == b.directory &&
      _numEquals(a.size, b.size) &&
      a.json == b.json;
}

bool _numEquals(num? a, num? b) {
  if (a == null || b == null) return a == null && b == null;
  return a == b;
}

/// 在目标 folder 子库（或目标 root 库，目标 folder 为 root 时）登记一条
/// `download` 行。
///
/// - 整个操作在一个 `BEGIN IMMEDIATE` 事务里：先查同 ID；同 ID 存在且与
///   期望完全一致 → 幂等返回 [MergeTargetRowWriteOutcome.alreadyRegistered]；
///   不同 → [MergeTargetRowWriteOutcome.conflictExistingRow]，**不 UPDATE、
///   不 REPLACE、不删除**；同 ID 不存在但有其它行占用目标 directory →
///   `conflictDirectoryOccupied`。
/// - 插入用普通 `INSERT INTO download(...) VALUES(...)`，插入后同事务 SELECT
///   校验字段全等 + `getUpdatedRows()==1`，再 COMMIT；任何失败 ROLLBACK。
/// - 不创建数据库（`OpenMode.readWrite`，DB 缺失直接 failed）、不改动其他
///   folder/行/表，不写 `pixiv_operations`，不处理封面。
///
/// 调用方：D 仅在该项目标实体已完整发布、准备登记时调用；重试同一项时若
/// 返回 `alreadyRegistered`，可视为幂等成功并继续核对字段摘要。
MergeTargetRowWriteResult registerMergeTargetDownloadRow({
  required String targetFolderPath,
  required MergeSourceRowSnapshot sourceRow,
  required String targetDirectory,
}) {
  final folderPath = p.normalize(p.absolute(targetFolderPath));
  final dbPath = p.join(folderPath, 'download.db');

  MergeTargetRowWriteResult failed([String? message]) =>
      MergeTargetRowWriteResult(
        outcome: MergeTargetRowWriteOutcome.failed,
        targetFolderPath: folderPath,
        targetDbPath: dbPath,
        downloadId: sourceRow.id,
        targetDirectory: targetDirectory,
        error: message ?? '目标 download 行登记失败',
      );

  if (sourceRow.id.trim().isEmpty) return failed('源行 id 为空，拒绝登记');
  if (!_isSafeChildName(targetDirectory)) {
    return failed('目标 directory 不是安全的直属相对名：$targetDirectory');
  }
  if (!_isRegularFileNoFollow(dbPath)) {
    return failed('目标 folder 的 download.db 不存在或不是普通文件：$dbPath');
  }

  final expected = mergeExpectedTargetRow(sourceRow, targetDirectory);
  final digest = pixivMergeDownloadRowDigest(expected);
  Database? db;
  try {
    db = sqlite3.open(dbPath, mode: OpenMode.readWrite);
    db.execute('PRAGMA busy_timeout=5000');
  } catch (error) {
    db?.dispose();
    return failed('无法打开目标 download.db：$error');
  }
  var inTransaction = false;
  try {
    db.execute('BEGIN IMMEDIATE');
    inTransaction = true;

    final existing = db.select(
      'SELECT id,title,subtitle,time,directory,size,json FROM download WHERE id=?',
      <Object?>[expected.id],
    );
    if (existing.isNotEmpty) {
      final row = Map<String, Object?>.from(existing.first);
      db.execute('ROLLBACK');
      inTransaction = false;
      if (_sameDownloadRow(
        MergeSourceRowSnapshot.fromRow(row),
        expected,
      )) {
        return MergeTargetRowWriteResult(
          outcome: MergeTargetRowWriteOutcome.alreadyRegistered,
          targetFolderPath: folderPath,
          targetDbPath: dbPath,
          downloadId: expected.id,
          targetDirectory: targetDirectory,
          targetRowDigest: pixivMergeDownloadRowDigest(
            MergeSourceRowSnapshot.fromRow(row),
          ),
          existingRow: row,
        );
      }
      return MergeTargetRowWriteResult(
        outcome: MergeTargetRowWriteOutcome.conflictExistingRow,
        targetFolderPath: folderPath,
        targetDbPath: dbPath,
        downloadId: expected.id,
        targetDirectory: targetDirectory,
        existingRow: row,
        error: '目标库已存在同 ID 但字段不同的行，拒绝覆盖',
      );
    }

    final directoryHit = db.select(
      'SELECT id,title,subtitle,time,directory,size,json FROM download '
      'WHERE id<>? AND directory=?',
      <Object?>[expected.id, expected.directory],
    );
    if (directoryHit.isNotEmpty) {
      final row = Map<String, Object?>.from(directoryHit.first);
      db.execute('ROLLBACK');
      inTransaction = false;
      return MergeTargetRowWriteResult(
        outcome: MergeTargetRowWriteOutcome.conflictDirectoryOccupied,
        targetFolderPath: folderPath,
        targetDbPath: dbPath,
        downloadId: expected.id,
        targetDirectory: targetDirectory,
        existingRow: row,
        error: '目标 directory 已被其它 ID 的行占用，拒绝覆盖',
      );
    }

    db.execute(
      'INSERT INTO download(id,title,subtitle,time,directory,size,json) '
      'VALUES(?,?,?,?,?,?,?)',
      <Object?>[
        expected.id,
        expected.title,
        expected.subtitle,
        expected.time,
        expected.directory,
        expected.size,
        expected.json,
      ],
    );
    if (db.getUpdatedRows() != 1) {
      throw StateError('INSERT 影响行数不是 1');
    }
    final insertedRows = db.select(
      'SELECT id,title,subtitle,time,directory,size,json FROM download WHERE id=?',
      <Object?>[expected.id],
    );
    if (insertedRows.length != 1 ||
        !_sameDownloadRow(
          MergeSourceRowSnapshot.fromRow(insertedRows.single),
          expected,
        )) {
      throw StateError('INSERT 后 SELECT 校验不一致');
    }
    db.execute('COMMIT');
    inTransaction = false;
    return MergeTargetRowWriteResult(
      outcome: MergeTargetRowWriteOutcome.inserted,
      targetFolderPath: folderPath,
      targetDbPath: dbPath,
      downloadId: expected.id,
      targetDirectory: targetDirectory,
      targetRowDigest: digest,
    );
  } catch (error) {
    if (inTransaction) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {
        // 原始错误更有价值。
      }
    }
    return failed('目标 download 行登记失败（事务已回滚）：$error');
  } finally {
    db.dispose();
  }
}

// ---------------------------------------------------------------------------
// 新目标 folder 的专用创建原语（目录 + 子库 + identity + 根 folder 行）
// ---------------------------------------------------------------------------

enum MergeTargetFolderOutcome { created, alreadyProvisioned, conflict, failed }

class MergeTargetFolderResult {
  const MergeTargetFolderResult({
    required this.outcome,
    required this.folderId,
    required this.folderPath,
    this.errorCode,
    this.message,
    this.directoryCreated = false,
    this.databaseCreated = false,
    this.identityInserted = false,
    this.folderRowInserted = false,
  });

  final MergeTargetFolderOutcome outcome;
  final String folderId;
  final String folderPath;

  /// 稳定错误码（见 ensureMergeTargetFolder 文档）；成功为 null。
  final String? errorCode;
  final String? message;
  final bool directoryCreated;
  final bool databaseCreated;
  final bool identityInserted;
  final bool folderRowInserted;

  bool get ok =>
      outcome == MergeTargetFolderOutcome.created ||
      outcome == MergeTargetFolderOutcome.alreadyProvisioned;
  bool get created => outcome == MergeTargetFolderOutcome.created;
  bool get alreadyProvisioned =>
      outcome == MergeTargetFolderOutcome.alreadyProvisioned;
  bool get conflicted => outcome == MergeTargetFolderOutcome.conflict;
}

/// `ensureMergeTargetFolder` 失败/冲突时的稳定 errorCode：
/// `targetRootInvalid`, `targetLibraryInvalid`, `folderIdInvalid`,
/// `folderNameInvalid`, `nameOccupiedByOtherFolder`,
/// `existingFolderRowMismatch`, `existingPathNotDirectory`,
/// `existingDirectoryEmpty`, `existingDirectoryNotEmpty`,
/// `existingFolderDatabaseInvalid`, `directoryCreateFailed`,
/// `databaseCreateFailed`, `folderRowInsertFailed`。
///
/// **初始创建**：`adoptExistingDirectory=false` 时若目标目录已存在（即使为空）
/// 一律 conflict（计划 §7：前置校验 notFound，否则不加后缀/不覆盖）。
/// **恢复**：journal 已记录该 mapping 且处于尚未建完的中间态时，传
/// `adoptExistingDirectory=true`；本函数只接管下列“可证明为空/未完成”的目录：
///   - 空目录；
///   - 仅含 `download.db(+ -wal/-shm/-journal)`，且 identity
///     == (targetLibraryId, folderId)、download 表存在、download 行为 0；
///   - 0 字节的 download.db（建库当天崩溃的残留）。
/// 其它内容/异 identity/已有行一律 conflict，不删除、不改名、不覆盖。
///
/// 成功（`created`）后：`pixiv_folders` 新行为 `is_default=0,state='active'`，
/// `position` 由调用方按已冻结映射传入；目录/子库 identity 使用目标 libraryId
/// 与新 folderId（绝不复制源库身份）；不写 `pixiv_operations`，不动既有夹。
/// 可重入：同 folderId/名称/position 已完整存在时返回 `alreadyProvisioned`。
MergeTargetFolderResult ensureMergeTargetFolder({
  required String targetRoot,
  required String targetLibraryId,
  required String folderId,
  required String name,
  required int position,
  bool adoptExistingDirectory = false,
}) {
  final root = p.normalize(p.absolute(targetRoot));
  final targetDbPath = p.join(root, 'download.db');
  final folderPath = p.join(root, name);
  var directoryCreated = false;
  var databaseCreated = false;
  var identityInserted = false;
  var folderRowInserted = false;

  MergeTargetFolderResult result(
    MergeTargetFolderOutcome outcome, {
    String? code,
    String? message,
  }) =>
      MergeTargetFolderResult(
        outcome: outcome,
        folderId: folderId,
        folderPath: folderPath,
        errorCode: code,
        message: message,
        directoryCreated: directoryCreated,
        databaseCreated: databaseCreated,
        identityInserted: identityInserted,
        folderRowInserted: folderRowInserted,
      );

  MergeTargetFolderResult failed(String code, String message) =>
      result(MergeTargetFolderOutcome.failed, code: code, message: message);
  MergeTargetFolderResult conflict(String code, String message) =>
      result(MergeTargetFolderOutcome.conflict, code: code, message: message);

  if (targetLibraryId.trim().isEmpty) {
    return failed('targetLibraryInvalid', 'targetLibraryId 为空');
  }
  if (folderId.isEmpty || folderId == 'root' || folderId.length > 256) {
    return failed('folderIdInvalid', 'folderId 必须是非空且不是 root 的新 ID');
  }
  try {
    PixivLibrary.validateSegment(name);
  } catch (error) {
    return failed('folderNameInvalid', '目标文件夹名不合法：$error');
  }

  try {
    final rootType = FileSystemEntity.typeSync(root, followLinks: false);
    if (rootType != FileSystemEntityType.directory) {
      return failed('targetRootInvalid', '目标根不存在或不是目录（且不能是链接）');
    }
    if (FileSystemEntity.typeSync(targetDbPath, followLinks: false) !=
        FileSystemEntityType.file) {
      return failed('targetLibraryInvalid', '目标根缺少普通文件 download.db');
    }
  } catch (error) {
    return failed('targetRootInvalid', '无法访问目标根：$error');
  }

  // 一次性读取目标根现状（只读）。
  String rootLibraryId;
  List<Map<String, Object?>> allFolderRows;
  Database? readOnly;
  try {
    readOnly = sqlite3.open(targetDbPath, mode: OpenMode.readOnly);
    readOnly.execute('PRAGMA busy_timeout=5000');
    final libraryRows = readOnly.select('SELECT id FROM pixiv_library');
    rootLibraryId = libraryRows.length == 1
        ? (libraryRows.single['id']?.toString() ?? '')
        : '';
    if (rootLibraryId != targetLibraryId) {
      return failed(
        'targetLibraryInvalid',
        '目标根 libraryId 与期望不一致（读到 "$rootLibraryId"）',
      );
    }
    final rootRows = readOnly.select(
      "SELECT id,path,state FROM pixiv_folders WHERE id='root'",
    );
    if (rootRows.length != 1 ||
        rootRows.single['path']?.toString() != '.' ||
        rootRows.single['state']?.toString() != 'active') {
      return failed('targetLibraryInvalid', '目标根缺少合法的 active root folder 行');
    }
    allFolderRows = _rowsToMaps(readOnly.select('SELECT * FROM pixiv_folders'));
  } catch (error) {
    return failed('targetLibraryInvalid', '只读读取目标根失败：$error');
  } finally {
    readOnly?.dispose();
  }

  bool rowMatchesPlan(Map<String, Object?> row) {
    return row['id']?.toString() == folderId &&
        row['name']?.toString() == name &&
        row['path']?.toString() == name &&
        _readIntValue(row['position']) == position &&
        (row['is_default'] == 0 || row['is_default'] == false) &&
        row['state']?.toString() == 'active';
  }

  Map<String, Object?>? existingRow;
  for (final row in allFolderRows) {
    if (row['id']?.toString() == folderId) existingRow = row;
  }
  final lowerName = name.toLowerCase();
  for (final row in allFolderRows) {
    if (row['id']?.toString() == folderId) continue;
    final otherName = row['name']?.toString().toLowerCase() ?? '';
    final otherPath = row['path']?.toString().toLowerCase() ?? '';
    if (otherName == lowerName || otherPath == lowerName) {
      return conflict(
        'nameOccupiedByOtherFolder',
        '目标库已有其它 folder 使用同名/同路径（id=${row['id']}）；不自动改名、不覆盖',
      );
    }
  }

  if (existingRow != null) {
    if (!rowMatchesPlan(existingRow)) {
      return conflict(
        'existingFolderRowMismatch',
        '目标库已有同 folderId 的行但字段与冻结映射不一致（name/path/position/is_default/state）',
      );
    }
    final folderCheck = _checkExistingFolderDatabase(
      folderPath,
      targetLibraryId: targetLibraryId,
      folderId: folderId,
      requireEmptyRows: false,
    );
    if (folderCheck != null) {
      return conflict('existingFolderDatabaseInvalid', folderCheck);
    }
    return result(MergeTargetFolderOutcome.alreadyProvisioned);
  }

  // 根行尚不存在：文件系统只能新建，或（恢复时）接管空的/未完成的目录。
  final dbPath = p.join(folderPath, 'download.db');
  var folderType = FileSystemEntityType.notFound;
  try {
    folderType = FileSystemEntity.typeSync(folderPath, followLinks: false);
  } catch (error) {
    return failed('targetRootInvalid', '无法检查目标目录名是否已占用：$error');
  }
  if (folderType == FileSystemEntityType.notFound) {
    try {
      Directory(folderPath).createSync();
      directoryCreated = true;
    } catch (error) {
      return failed('directoryCreateFailed', '创建目标文件夹目录失败：$error');
    }
  } else if (folderType != FileSystemEntityType.directory) {
    return conflict('existingPathNotDirectory', '目标目录名已被文件/链接占用');
  } else {
    final List<FileSystemEntity> entries;
    try {
      entries = Directory(folderPath).listSync(followLinks: false);
    } catch (error) {
      return failed('targetRootInvalid', '无法列出既有目标目录：$error');
    }
    if (!adoptExistingDirectory) {
      return conflict(
        entries.isEmpty
            ? 'existingDirectoryEmpty'
            : 'existingDirectoryNotEmpty',
        entries.isEmpty
            ? '目标目录已存在（空目录也不覆盖）；恢复时若可证明属于本 merge 才传 adoptExistingDirectory=true'
            : '目标目录已存在且非空，拒绝覆盖',
      );
    }
    final allowed = <String>{
      'download.db',
      'download.db-wal',
      'download.db-shm',
      'download.db-journal',
    };
    for (final entity in entries) {
      if (entity is! File || !allowed.contains(p.basename(entity.path))) {
        return conflict('existingDirectoryNotEmpty', '既有目标目录含未知内容，拒绝接管');
      }
    }
    final hasDb =
        entries.any((entity) => p.basename(entity.path) == 'download.db');
    if (entries.isNotEmpty && !hasDb) {
      return conflict(
          'existingDirectoryNotEmpty', '既有目标目录只有 DB 辅助文件、无 download.db，拒绝接管');
    }
    if (hasDb) {
      int dbLength = 0;
      try {
        dbLength = File(dbPath).lengthSync();
      } catch (error) {
        return failed('targetRootInvalid', '无法读取既有 download.db 大小：$error');
      }
      if (dbLength > 0) {
        final folderCheck = _checkExistingFolderDatabase(
          folderPath,
          targetLibraryId: targetLibraryId,
          folderId: folderId,
          requireEmptyRows: true,
        );
        if (folderCheck != null) {
          return conflict('existingFolderDatabaseInvalid', folderCheck);
        }
      }
    }
  }

  // 建库（或接管 0 字节未完成子库后建 schema）；DDL 与 identity 同事务。
  var needsCreateSchema = false;
  try {
    final type = FileSystemEntity.typeSync(dbPath, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      needsCreateSchema = true;
    } else if (type == FileSystemEntityType.file) {
      needsCreateSchema = File(dbPath).lengthSync() == 0;
      if (!needsCreateSchema && existingRow == null) {
        // adopt 分支已经校验过；这里再确认不是外部并发塞入的内容。
        final again = _checkExistingFolderDatabase(
          folderPath,
          targetLibraryId: targetLibraryId,
          folderId: folderId,
          requireEmptyRows: true,
        );
        if (again != null) {
          return conflict('existingFolderDatabaseInvalid', again);
        }
      }
    } else {
      return conflict('existingFolderDatabaseInvalid', 'download.db 路径不是普通文件');
    }
  } catch (error) {
    return failed('targetRootInvalid', '检查目标子库文件失败：$error');
  }

  if (needsCreateSchema) {
    Database? writeDb;
    var inTx = false;
    try {
      writeDb = sqlite3.open(dbPath);
      databaseCreated = true;
      writeDb.execute('PRAGMA busy_timeout=5000');
      writeDb.execute('BEGIN IMMEDIATE');
      inTx = true;
      writeDb.execute(
        'CREATE TABLE IF NOT EXISTS download ('
        'id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, time INT, '
        'directory TEXT, size REAL, json TEXT)',
      );
      writeDb.execute(
        'CREATE TABLE IF NOT EXISTS pixiv_folder_identity('
        'library_id TEXT, folder_id TEXT)',
      );
      writeDb.execute(
        'INSERT INTO pixiv_folder_identity(library_id, folder_id) VALUES(?,?)',
        <Object?>[targetLibraryId, folderId],
      );
      identityInserted = true;
      final check = writeDb.select(
        'SELECT library_id, folder_id FROM pixiv_folder_identity',
      );
      if (check.length != 1 ||
          check.single['library_id']?.toString() != targetLibraryId ||
          check.single['folder_id']?.toString() != folderId) {
        throw StateError('pixiv_folder_identity 写入校验不一致');
      }
      writeDb.execute('COMMIT');
      inTx = false;
    } catch (error) {
      if (inTx) {
        try {
          writeDb?.execute('ROLLBACK');
        } catch (_) {}
      }
      return failed('databaseCreateFailed', '创建目标子库/identity 失败：$error');
    } finally {
      writeDb?.dispose();
    }
  }

  // 根 download.db 事务：再查同 ID/同名冲突 → 普通 INSERT → SELECT 校验 → COMMIT。
  Database? writeRoot;
  var inTx = false;
  try {
    writeRoot = sqlite3.open(targetDbPath, mode: OpenMode.readWrite);
    writeRoot.execute('PRAGMA busy_timeout=5000');
    writeRoot.execute('BEGIN IMMEDIATE');
    inTx = true;
    final currentLibrary = writeRoot.select('SELECT id FROM pixiv_library');
    if (currentLibrary.length != 1 ||
        currentLibrary.single['id']?.toString() != targetLibraryId) {
      writeRoot.execute('ROLLBACK');
      inTx = false;
      return failed('targetLibraryInvalid', '事务内目标 libraryId 已变化');
    }
    final rows = _rowsToMaps(writeRoot.select('SELECT * FROM pixiv_folders'));
    final rowById =
        rows.where((row) => row['id']?.toString() == folderId).firstOrNull;
    if (rowById != null) {
      writeRoot.execute('ROLLBACK');
      inTx = false;
      if (!rowMatchesPlan(rowById)) {
        return conflict(
            'existingFolderRowMismatch', '事务内出现同 folderId 的不同行，拒绝覆盖');
      }
      return result(
        directoryCreated || databaseCreated || identityInserted
            ? MergeTargetFolderOutcome.created
            : MergeTargetFolderOutcome.alreadyProvisioned,
      );
    }
    for (final row in rows) {
      final otherName = row['name']?.toString().toLowerCase() ?? '';
      final otherPath = row['path']?.toString().toLowerCase() ?? '';
      if (otherName == lowerName || otherPath == lowerName) {
        writeRoot.execute('ROLLBACK');
        inTx = false;
        return conflict(
          'nameOccupiedByOtherFolder',
          '事务内出现同名/同路径 folder（id=${row['id']}），拒绝覆盖',
        );
      }
    }
    writeRoot.execute(
      'INSERT INTO pixiv_folders(id,name,path,position,is_default,state) '
      "VALUES(?,?,?,?,0,'active')",
      <Object?>[folderId, name, name, position],
    );
    if (writeRoot.getUpdatedRows() != 1) {
      throw StateError('INSERT pixiv_folders 影响行数不是 1');
    }
    final inserted = writeRoot.select(
      'SELECT * FROM pixiv_folders WHERE id=?',
      <Object?>[folderId],
    );
    if (inserted.length != 1 ||
        !rowMatchesPlan(Map<String, Object?>.from(inserted.single))) {
      throw StateError('INSERT 后 SELECT 校验 pixiv_folders 不一致');
    }
    writeRoot.execute('COMMIT');
    inTx = false;
    folderRowInserted = true;
  } catch (error) {
    if (inTx) {
      try {
        writeRoot?.execute('ROLLBACK');
      } catch (_) {}
    }
    return failed('folderRowInsertFailed', '写入目标根 pixiv_folders 行失败：$error');
  } finally {
    writeRoot?.dispose();
  }

  return result(MergeTargetFolderOutcome.created);
}

/// 校验一个已存在 folder 子库；失败返回原因（供 conflict.message），通过返回 null。
/// `requireEmptyRows=false`：已登记的 folder 允许已经有作品行。
String? _checkExistingFolderDatabase(
  String folderPath, {
  required String targetLibraryId,
  required String folderId,
  required bool requireEmptyRows,
}) {
  final dbPath = p.join(folderPath, 'download.db');
  if (!_isRegularFileNoFollow(dbPath)) return '缺少普通文件 download.db';
  Database? db;
  try {
    db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    db.execute('PRAGMA busy_timeout=5000');
    if (!_sqliteQuickCheckOk(db)) return '子库未通过 SQLite quick_check';
    final tables = _sqliteTableNames(db);
    if (!tables.contains('download')) return '子库缺少 download 表';
    if (!tables.contains('pixiv_folder_identity')) {
      return '子库缺少 pixiv_folder_identity 表';
    }
    final downloadCols = _sqliteColumnNames(db, 'download');
    if (!_downloadColumns.every(downloadCols.contains)) {
      return '子库 download 表列不齐';
    }
    final identityCols = _sqliteColumnNames(db, 'pixiv_folder_identity');
    if (!identityCols.contains('library_id') ||
        !identityCols.contains('folder_id')) {
      return '子库 pixiv_folder_identity 表列不齐';
    }
    final identity = db.select(
      'SELECT library_id, folder_id FROM pixiv_folder_identity',
    );
    if (identity.length != 1 ||
        identity.single['library_id']?.toString() != targetLibraryId ||
        identity.single['folder_id']?.toString() != folderId) {
      return '子库 identity 不是恰好一行且与目标 libraryId/folderId 不符';
    }
    if (requireEmptyRows) {
      final count = db.select('SELECT count(*) AS n FROM download');
      final n = _readIntValue(count.isEmpty ? null : count.single['n']) ?? -1;
      if (n != 0) return '子库 download 表非空（$n 行），不能当作本 merge 未完成的空夹接管';
    }
    return null;
  } catch (error) {
    return '只读校验既有子库失败：$error';
  } finally {
    db?.dispose();
  }
}

// ---------------------------------------------------------------------------
// 源清理原语：删除源 download 行（不删文件、不自动调用）
// ---------------------------------------------------------------------------

enum MergeSourceRowDeleteOutcome {
  deleted,

  /// 行已不存在（恢复幂等；D 可继续 journal 预期的隔离清理/标记）。
  alreadyAbsent,

  /// 同 ID 行还在但内容与计划快照不同：不删，交 D 记 sourceChanged。
  snapshotMismatch,
  failed,
}

class MergeSourceRowDeleteResult {
  const MergeSourceRowDeleteResult({
    required this.outcome,
    required this.sourceFolderPath,
    required this.sourceDbPath,
    required this.downloadId,
    this.existingRow,
    this.error,
  });

  final MergeSourceRowDeleteOutcome outcome;
  final String sourceFolderPath;
  final String sourceDbPath;
  final String downloadId;
  final Map<String, Object?>? existingRow;
  final String? error;

  bool get ok =>
      outcome == MergeSourceRowDeleteOutcome.deleted ||
      outcome == MergeSourceRowDeleteOutcome.alreadyAbsent;
  bool get deleted => outcome == MergeSourceRowDeleteOutcome.deleted;
  bool get alreadyAbsent =>
      outcome == MergeSourceRowDeleteOutcome.alreadyAbsent;
}

/// 删除源 folder `download.db` 中**仅这一条**、且与 `expectedRow`（源行完整
/// 快照：id/title/subtitle/time/directory/size/json）逐字段一致的行。
///
/// - 幂等：行已不存在 → `alreadyAbsent`（不插入，不改其他行）。
/// - 同 ID 但任何关键字段变了/或 size 不同 → `snapshotMismatch`，不删。
/// - 所有步骤在 `BEGIN IMMEDIATE` 事务；按 id 删除并核对影响行数 1、
///   SELECT 确认不存在后 COMMIT；失败 ROLLBACK。
/// - **不删除/移动任何文件实体**；源隔离改名、目录清理由 D 的
///   `retryWindowsRename` 与 [cleanupMergeQuarantineEntity] 另行完成。
/// - **跨库前置条件**（目标行/实体/封面登记读回成功、源实体已隔离改名）不在
///   本原语能看到的源 DB 里；D 必须只在 journal 的 `sourceRowDeleteIntended`
///   阶段（`targetRegistered` + `coverRegistered` + `sourceQuarantined` 之后）
///   调用，绝不单独调用本函数来“删源”。
/// - 不删除源根/folder 行、identity、`pixiv_library`、`pixiv_operations`。
MergeSourceRowDeleteResult deleteMergeSourceDownloadRow({
  required String sourceFolderPath,
  required MergeSourceRowSnapshot expectedRow,
}) {
  final folderPath = p.normalize(p.absolute(sourceFolderPath));
  final dbPath = p.join(folderPath, 'download.db');
  MergeSourceRowDeleteResult failed(String message) =>
      MergeSourceRowDeleteResult(
        outcome: MergeSourceRowDeleteOutcome.failed,
        sourceFolderPath: folderPath,
        sourceDbPath: dbPath,
        downloadId: expectedRow.id,
        error: message,
      );
  if (expectedRow.id.trim().isEmpty) return failed('源行 id 为空，拒绝删除');
  if (!_isRegularFileNoFollow(dbPath)) {
    return failed('源 folder 的 download.db 不存在或不是普通文件');
  }
  Database? db;
  try {
    db = sqlite3.open(dbPath, mode: OpenMode.readWrite);
    db.execute('PRAGMA busy_timeout=5000');
  } catch (error) {
    db?.dispose();
    return failed('无法打开源 download.db：$error');
  }
  var inTx = false;
  try {
    db.execute('BEGIN IMMEDIATE');
    inTx = true;
    final rows = db.select(
      'SELECT id,title,subtitle,time,directory,size,json FROM download WHERE id=?',
      <Object?>[expectedRow.id],
    );
    if (rows.isEmpty) {
      db.execute('ROLLBACK');
      inTx = false;
      return MergeSourceRowDeleteResult(
        outcome: MergeSourceRowDeleteOutcome.alreadyAbsent,
        sourceFolderPath: folderPath,
        sourceDbPath: dbPath,
        downloadId: expectedRow.id,
      );
    }
    final existing = Map<String, Object?>.from(rows.single);
    if (!_sameDownloadRow(
      MergeSourceRowSnapshot.fromRow(existing),
      expectedRow,
    )) {
      db.execute('ROLLBACK');
      inTx = false;
      return MergeSourceRowDeleteResult(
        outcome: MergeSourceRowDeleteOutcome.snapshotMismatch,
        sourceFolderPath: folderPath,
        sourceDbPath: dbPath,
        downloadId: expectedRow.id,
        existingRow: existing,
        error: '源行与计划快照不一致，拒绝删除',
      );
    }
    db.execute(
      'DELETE FROM download WHERE id=? AND directory=? AND json=?',
      <Object?>[expectedRow.id, expectedRow.directory, expectedRow.json],
    );
    if (db.getUpdatedRows() != 1) {
      throw StateError('DELETE 影响行数不是 1');
    }
    final remaining = db.select(
      'SELECT 1 FROM download WHERE id=? LIMIT 1',
      <Object?>[expectedRow.id],
    );
    if (remaining.isNotEmpty) {
      throw StateError('DELETE 后同 ID 行仍存在');
    }
    db.execute('COMMIT');
    inTx = false;
    return MergeSourceRowDeleteResult(
      outcome: MergeSourceRowDeleteOutcome.deleted,
      sourceFolderPath: folderPath,
      sourceDbPath: dbPath,
      downloadId: expectedRow.id,
      existingRow: existing,
    );
  } catch (error) {
    if (inTx) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
    }
    return failed('删除源 download 行失败（事务已回滚）：$error');
  } finally {
    db.dispose();
  }
}

// ---------------------------------------------------------------------------
// 隔离目录清理：只清 merge 自己的 `.pixiv_merge_removed_<mergeId>/<workId>`
// ---------------------------------------------------------------------------

enum MergeQuarantineCleanupOutcome {
  cleaned,
  alreadyAbsent,

  /// 路径结构/ID 不安全（路径穿越、非法单段等），完全不动。
  unsafePath,

  /// 隔离实体（或内部）含链接：不跟随也不删除，保留现场。
  containsLink,
  failed,
}

class MergeQuarantineCleanupResult {
  const MergeQuarantineCleanupResult({
    required this.outcome,
    required this.quarantineRootPath,
    required this.entityPath,
    this.removedFiles = 0,
    this.removedDirectories = 0,
    this.quarantineRootRemoved = false,
    this.error,
  });

  final MergeQuarantineCleanupOutcome outcome;
  final String quarantineRootPath;
  final String entityPath;
  final int removedFiles;
  final int removedDirectories;
  final bool quarantineRootRemoved;
  final String? error;

  bool get ok =>
      outcome == MergeQuarantineCleanupOutcome.cleaned ||
      outcome == MergeQuarantineCleanupOutcome.alreadyAbsent;
  bool get cleaned => outcome == MergeQuarantineCleanupOutcome.cleaned;
  bool get alreadyAbsent =>
      outcome == MergeQuarantineCleanupOutcome.alreadyAbsent;
}

/// 递归删除**隔离目录内**已通过目标登记/源行删除的单个作品实体
/// （计划 §8.2-5 `sourceCleanupIntended`）。
///
/// 路径由本函数按固定布局推导，绝不接受任意路径：
/// `<sourceFolderPath>/.pixiv_merge_removed_<mergeId>/<workId>`。
/// - 预扫描整棵树（`followLinks:false`）：发现任何链接 → `containsLink`，
///   **一个都不删**；遇到非普通文件/目录（socket 等）→ `failed`。
/// - 正常：由叶到根删除普通文件与空目录；只删这一个实体，不递归删父级；
///   最后只在隔离根已空时删除隔离根本身（`.pixiv_merge_removed_<mergeId>`）。
/// - 绝不碰源根/源 folder 的其它文件、DB、identity、`.nomedia`、未知项；
///   绝不改源 DB 行（请先调用 [deleteMergeSourceDownloadRow]）。
/// - 删除过程中失败 → `failed`，保留剩余隔离路径（可续跑），不报告成功。
/// - 幂等：实体与隔离根都不存在 → `alreadyAbsent`。
///
/// 前置断言（目标已登记/封面已读回/源行已按快照删除）不由本函数验证；D 必须
/// 只在 journal `sourceCleanupIntended` 之后调用。本函数不主动为任何项调用。
MergeQuarantineCleanupResult cleanupMergeQuarantineEntity({
  required String sourceFolderPath,
  required String mergeId,
  required String workId,
}) {
  final folderPath = p.normalize(p.absolute(sourceFolderPath));
  final quarantineRoot = p.join(folderPath, '.pixiv_merge_removed_$mergeId');
  final entityPath = p.join(quarantineRoot, workId);

  MergeQuarantineCleanupResult result(
    MergeQuarantineCleanupOutcome outcome, {
    int removedFiles = 0,
    int removedDirectories = 0,
    bool quarantineRootRemoved = false,
    String? error,
  }) =>
      MergeQuarantineCleanupResult(
        outcome: outcome,
        quarantineRootPath: quarantineRoot,
        entityPath: entityPath,
        removedFiles: removedFiles,
        removedDirectories: removedDirectories,
        quarantineRootRemoved: quarantineRootRemoved,
        error: error,
      );

  if (!isValidPixivMergeId(mergeId)) {
    return result(
      MergeQuarantineCleanupOutcome.unsafePath,
      error: 'mergeId 不安全，拒绝推导隔离路径',
    );
  }
  if (!_isSafeChildName(workId) ||
      !p.isWithin(quarantineRoot, entityPath) ||
      !p.isWithin(folderPath, quarantineRoot)) {
    return result(
      MergeQuarantineCleanupOutcome.unsafePath,
      error: 'workId/隔离路径不在源 folder 的 merge 自有目录内',
    );
  }

  try {
    final folderType =
        FileSystemEntity.typeSync(folderPath, followLinks: false);
    if (folderType != FileSystemEntityType.directory) {
      return result(
        MergeQuarantineCleanupOutcome.unsafePath,
        error: '源 folder 不存在或是链接/非目录',
      );
    }
    final rootType =
        FileSystemEntity.typeSync(quarantineRoot, followLinks: false);
    if (rootType == FileSystemEntityType.notFound) {
      return result(MergeQuarantineCleanupOutcome.alreadyAbsent);
    }
    if (rootType == FileSystemEntityType.link) {
      return result(
        MergeQuarantineCleanupOutcome.containsLink,
        error: '隔离根是链接，不跟随不删除',
      );
    }
    if (rootType != FileSystemEntityType.directory) {
      return result(
        MergeQuarantineCleanupOutcome.unsafePath,
        error: '隔离根不是目录',
      );
    }
    final entityType =
        FileSystemEntity.typeSync(entityPath, followLinks: false);
    if (entityType == FileSystemEntityType.notFound) {
      final rootRemoved = _removeEmptyQuarantineRoot(quarantineRoot);
      return result(
        MergeQuarantineCleanupOutcome.alreadyAbsent,
        quarantineRootRemoved: rootRemoved,
      );
    }

    var removedFiles = 0;
    var removedDirectories = 0;

    // 第一遍只读预扫描：发现链接/特殊实体就完全不删。
    String? unsafeReason;
    void scan(String path, FileSystemEntityType type) {
      if (unsafeReason != null) return;
      if (type == FileSystemEntityType.link) {
        unsafeReason = '隔离实体内含链接：$path';
        return;
      }
      if (type == FileSystemEntityType.file) return;
      if (type == FileSystemEntityType.directory) {
        for (final entity in Directory(path).listSync(followLinks: false)) {
          if (unsafeReason != null) return;
          final childType =
              FileSystemEntity.typeSync(entity.path, followLinks: false);
          scan(entity.path, childType);
        }
        return;
      }
      unsafeReason = '隔离实体内含特殊文件类型（$type）：$path';
    }

    scan(entityPath, entityType);
    if (unsafeReason != null) {
      return result(
        unsafeReason!.contains('链接')
            ? MergeQuarantineCleanupOutcome.containsLink
            : MergeQuarantineCleanupOutcome.failed,
        error: unsafeReason,
      );
    }

    void deleteTree(String path, FileSystemEntityType type) {
      if (type == FileSystemEntityType.file) {
        File(path).deleteSync();
        removedFiles++;
        return;
      }
      if (type != FileSystemEntityType.directory) {
        throw StateError('不可删除的实体类型：$type（$path）');
      }
      for (final entity in Directory(path).listSync(followLinks: false)) {
        final childType =
            FileSystemEntity.typeSync(entity.path, followLinks: false);
        if (childType == FileSystemEntityType.link) {
          throw StateError('删除前发现链接，停止：${entity.path}');
        }
        deleteTree(entity.path, childType);
      }
      Directory(path).deleteSync();
      removedDirectories++;
    }

    deleteTree(entityPath, entityType);
    final rootRemoved = _removeEmptyQuarantineRoot(quarantineRoot);
    return result(
      MergeQuarantineCleanupOutcome.cleaned,
      removedFiles: removedFiles,
      removedDirectories: removedDirectories,
      quarantineRootRemoved: rootRemoved,
    );
  } on FileSystemException catch (error) {
    return result(
      MergeQuarantineCleanupOutcome.failed,
      error: '清理隔离实体失败：${error.message} ($error)',
    );
  } catch (error) {
    return result(
      MergeQuarantineCleanupOutcome.failed,
      error: '清理隔离实体失败：$error',
    );
  }
}

bool _removeEmptyQuarantineRoot(String quarantineRoot) {
  try {
    final type = FileSystemEntity.typeSync(quarantineRoot, followLinks: false);
    if (type != FileSystemEntityType.directory) return false;
    final directory = Directory(quarantineRoot);
    if (directory.listSync(followLinks: false).isNotEmpty) return false;
    directory.deleteSync();
    return true;
  } catch (_) {
    // 空隔离根删不掉只是一个自有空目录残留，不伪称成功；不抛。
    return false;
  }
}
