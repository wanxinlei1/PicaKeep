// venera 匹配队列的数据模型与独立 SQLite 库（89 §14.3 / §14.6 T6.1）。
//
// ## 为什么另起一个库
// `venera_import_marks`（`venera_import_staging.dart`）是「导入时目录在包里有来源」
// 的**只读快照**：`VeneraImportStaging.build` 逐条 `INSERT OR REPLACE`（不删旧行），
// 重导会把整份快照按当前目录重写；而且它存在 venera 原下载根里，用户删/移目录就丢。
// 匹配状态（已匹配 / 已忽略 / 失败原因）是本应用自己的资产，所以放在
// `${App.dataPath}/venera_match.db`，主键 `(root_path, entry_id)`——
// `entry_id = download.id = venera_<sha1(目录名) 前 16>`，带根路径才能按暂存根隔离。
//
// ## 本文件职责
// 表结构（DDL）、按根 / 档 / 单条读写、状态机（covered / uncovered / matched /
// ignored）与计数。基线同步（读 marks + 对账 + 回放）在 `venera_match_sync.dart`，
// 写回器在 `venera_match_writer.dart`，执行器在 `venera_match_runner.dart`。
//
// ## 状态机（89 §14.3.3）
// - 无行 → `covered` / `uncovered`：基线同步按 `VeneraMark.covered` 建行；
// - `covered` → `matched`（via=covered）或手动（via=manual）；
// - `uncovered` → `matched`（via=auto / manual）；
// - 任意未匹配 → `ignored`（不计三档）；`ignored` → 回基线档；
// - `matched` → `resetToBaseline`（重新匹配）→ 回基线档；
// - 失败类结果不改 state，只写 `last_error_*` / `attempt_count`。
//
// `last_error_kind` 只存 [VeneraMatchOutcome] 里 `isError` 为 true 的值；
// 取消 / 跳过不算错误，不落库。

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';

/// 匹配队列的档位：三档（`covered` / `uncovered` / `matched`）+ 归档态 `ignored`。
///
/// 三档互斥（单值 `state`）；`ignored` 不计入三档，由页面单独入口展示。
enum VeneraMatchState {
  covered,
  uncovered,
  matched,
  ignored;

  /// 按存储值反查；未知值返回 null（不抛：旧库 / 手改库不让整页崩）。
  static VeneraMatchState? tryParse(Object? raw) {
    final text = raw?.toString().trim() ?? '';
    if (text.isEmpty) return null;
    for (final value in VeneraMatchState.values) {
      if (value.name == text) return value;
    }
    return null;
  }
}

/// 匹配达成的方式（`match_via` 列）。
enum VeneraMatchVia {
  /// 覆盖档：拿导入基线里的来源与作品 id 直接拉详情。
  covered,

  /// 未覆盖档：反向搜索命中。
  auto,

  /// 用户手动指定来源 + 作品 id。
  manual,

  /// 收藏「更新信息」成功后同步：该收藏对应的待匹配行直接标 matched
  /// （124 §124.16）。不走覆盖 / 搜索 / 手动指定，只同步状态与回放快照。
  ///
  /// 只增不改：旧库里的 covered / auto / manual 值保持可读，`tryParse` 按
  /// `name` 反查即可识别新值。
  favoriteUpdate;

  static VeneraMatchVia? tryParse(Object? raw) {
    final text = raw?.toString().trim() ?? '';
    for (final value in VeneraMatchVia.values) {
      if (value.name == text) return value;
    }
    return null;
  }
}

/// 收藏夹写回结果（`favorite_write_state` 列）。
///
/// `NULL`（未写过）与 `skipped`（没有收藏夹线索，只补了下载记录）不同：
/// 后者是「这次匹配不涉及收藏夹」的确定结论。
enum VeneraFavoriteWriteState {
  /// 收藏夹条目已更新。
  updated,

  /// 条目存在但没有字段发生变化（无变化 = 幂等成功，不算失败）。
  unchanged,

  /// 收藏夹条目找不到（可能已删 / 被移动）——不阻塞 matched。
  missing,

  /// 没有收藏夹线索（历史 / 图片收藏命中、旧 marks 同步、手动匹配）——只写下载记录。
  skipped,

  /// 写收藏夹时抛异常——不阻塞 matched，页面单独提示。
  failed;

  static VeneraFavoriteWriteState? tryParse(Object? raw) {
    final text = raw?.toString().trim() ?? '';
    if (text.isEmpty) return null;
    for (final value in VeneraFavoriteWriteState.values) {
      if (value.name == text) return value;
    }
    return null;
  }
}

/// 「更新信息成功 → 同步已匹配」逐级放宽查找的命中层级（124 §124.18）。
///
/// 顺序固定、命中即止：先 [exact]（folder + target + type 三样全等）；没有命中才
/// [targetAndType]（忽略 folder）；再没有才 [targetOnly]（只看 target，同 target 的
/// 待匹配行全标）。更宽的层不会顺带改掉上层已能精确对应的其它行。
enum VeneraFavoriteIdentityMatchTier {
  /// 三样全等：`favorite_folder` + `favorite_target` + `favorite_type`。
  exact,

  /// 忽略 folder：`favorite_target` + `favorite_type`。
  targetAndType,

  /// 忽略 folder 与 type：仅 `favorite_target`（同 target 的待匹配行全标）。
  targetOnly;

  /// 日志用中文说明（含放宽条件，便于真机日志核对）。
  String get label => switch (this) {
        VeneraFavoriteIdentityMatchTier.exact =>
          '按 folder+target+type 精确命中',
        VeneraFavoriteIdentityMatchTier.targetAndType =>
          '按 target+type 兼容命中（忽略 folder）',
        VeneraFavoriteIdentityMatchTier.targetOnly =>
          '仅按 target 兼容命中（忽略 folder/type）',
      };
}

/// 按收藏身份同步命中 0 行时的诊断（124 §124.18），只用于日志定位、不参与业务判断。
class VeneraFavoriteIdentityMissDiagnosis {
  /// 本根 `favorite_target = target` 的行数（任何状态，含 matched / ignored）。
  final int sameTargetRows;

  /// 其中 state = matched 的行数。
  final int sameTargetMatchedRows;

  /// 其中 state = ignored 的行数。
  final int sameTargetIgnoredRows;

  /// 本根待匹配（covered + uncovered）总行数。
  final int pendingRowsInRoot;

  /// 本根全部行数（含 ignored）。
  final int totalRowsInRoot;

  const VeneraFavoriteIdentityMissDiagnosis({
    required this.sameTargetRows,
    required this.sameTargetMatchedRows,
    required this.sameTargetIgnoredRows,
    required this.pendingRowsInRoot,
    required this.totalRowsInRoot,
  });

  /// 同 target 一条行都没有 —— 收藏线索与匹配行对不上（或匹配库是空的）。
  bool get hasNoSameTargetRow => sameTargetRows == 0;

  /// 同 target 的行全部已是 matched / ignored（本次 0 行 = 幂等补调 / 用户已忽略）。
  bool get isAlreadyHandled =>
      sameTargetRows > 0 &&
      sameTargetMatchedRows + sameTargetIgnoredRows == sameTargetRows;
}

/// [VeneraMatchStore.markMatchedByFavoriteIdentityDetailed] 的结果（124 §124.18）。
class VeneraFavoriteIdentityMatchResult {
  /// 本次被标记成 matched 的行数（与旧 `markMatchedByFavoriteIdentity` 返回值同口径）。
  final int marked;

  /// 命中的层级；未命中时为 null。
  final VeneraFavoriteIdentityMatchTier? tier;

  /// 未命中（[marked] == 0 且实际查了库）时的诊断；命中 / 空输入时为 null。
  final VeneraFavoriteIdentityMissDiagnosis? miss;

  const VeneraFavoriteIdentityMatchResult({
    required this.marked,
    this.tier,
    this.miss,
  });

  /// 空输入（空根 / 空夹名 / 空 target）：没查库，不算未命中。
  const VeneraFavoriteIdentityMatchResult.empty()
      : marked = 0,
        tier = null,
        miss = null;

  bool get matched => marked > 0;

  /// 走的是放宽后的兼容层（b/c：忽略 folder 或 type）。
  bool get usedFallback =>
      tier == VeneraFavoriteIdentityMatchTier.targetAndType ||
      tier == VeneraFavoriteIdentityMatchTier.targetOnly;

  /// 真正未命中：查了库、0 行被标，且同 target 连已匹配 / 已忽略的行都没有
  /// （收藏线索与匹配行对不上，或匹配库里还没有这个 target）。
  bool get isMiss => marked == 0 && miss != null && miss!.sameTargetRows == 0;

  /// 有同 target 的行但全部在 matched / ignored（本次 0 行）：幂等补调 / 用户已忽略。
  bool get isAlreadyHandled =>
      marked == 0 && miss != null && miss!.sameTargetRows > 0;
}

/// 单条匹配的结果分类（89 §14.4.1 / §14.3.3）。
///
/// [success] / [cancelled] / [skipped] 不写 `last_error_*`；只有 [isError] 的
/// 值才会落 `last_error_kind`。`failed` / `writeFailed` 是调度器会重试的两类。
enum VeneraMatchOutcome {
  success,
  failed,
  invalidTarget,
  unsupportedSource,
  unsupportedDetail,
  writeFailed,
  noMatch,
  noSearchableSource,
  cancelled,
  replayFailed,

  /// 行已不在待匹配档（已 matched / ignored / 行不存在）：本次不处理。
  skipped;

  /// 是否属于「失败」——只有失败类才写 `last_error_*`。
  bool get isError =>
      this != VeneraMatchOutcome.success &&
      this != VeneraMatchOutcome.cancelled &&
      this != VeneraMatchOutcome.skipped;

  /// 调度器是否应重试：只有网络 / 写回这两类失败值得重试。
  bool get retryable =>
      this == VeneraMatchOutcome.failed || this == VeneraMatchOutcome.writeFailed;

  /// 页面用的简短中文文案（说人话，不出现实现术语）。
  String get label => switch (this) {
        VeneraMatchOutcome.success => '已匹配',
        VeneraMatchOutcome.failed => '获取失败，可重试',
        VeneraMatchOutcome.invalidTarget => '作品标识无效',
        VeneraMatchOutcome.unsupportedSource => '不支持的来源',
        VeneraMatchOutcome.unsupportedDetail => '该来源未提供作品详情',
        VeneraMatchOutcome.writeFailed => '写回失败，可重试',
        VeneraMatchOutcome.noMatch => '未找到相似的作品',
        VeneraMatchOutcome.noSearchableSource => '没有可用的搜索来源',
        VeneraMatchOutcome.cancelled => '已取消',
        VeneraMatchOutcome.replayFailed => '元数据回放失败',
        VeneraMatchOutcome.skipped => '无需处理',
      };

  static VeneraMatchOutcome? tryParse(Object? raw) {
    final text = raw?.toString().trim() ?? '';
    if (text.isEmpty) return null;
    for (final value in VeneraMatchOutcome.values) {
      if (value.name == text) return value;
    }
    return null;
  }
}

/// `matched_meta_json` 的快照结构：写回用元数据（重导回放 / 展示的最小集合）。
///
/// 键：`title` / `author` / `cover` / `tags` / `uploader` / `subTitle` /
/// `pageCount` / `sourceName`（`cover` 即 `OnlineComicDetail.coverUrl`）。
class VeneraMatchMeta {
  final String? title;
  final String? author;
  final String? cover;
  final List<String> tags;
  final String? uploader;
  final String? subTitle;
  final int? pageCount;
  final String? sourceName;

  const VeneraMatchMeta({
    this.title,
    this.author,
    this.cover,
    this.tags = const <String>[],
    this.uploader,
    this.subTitle,
    this.pageCount,
    this.sourceName,
  });

  /// JSON 编码（写 `matched_meta_json`）。
  String encode() => jsonEncode(<String, Object?>{
        'title': title,
        'author': author,
        'cover': cover,
        'tags': tags,
        'uploader': uploader,
        'subTitle': subTitle,
        'pageCount': pageCount,
        'sourceName': sourceName,
      });

  /// 容错解析：空串 / 非 JSON / 非对象 → null（不抛）。
  static VeneraMatchMeta? tryParse(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final tags = <String>[];
      final rawTags = decoded['tags'];
      if (rawTags is List) {
        for (final value in rawTags) {
          if (value == null) continue;
          final tag = value.toString().trim();
          if (tag.isNotEmpty) tags.add(tag);
        }
      }
      final rawPageCount = decoded['pageCount'];
      return VeneraMatchMeta(
        title: _cleanText(decoded['title']),
        author: _cleanText(decoded['author']),
        cover: _cleanText(decoded['cover']),
        tags: List<String>.unmodifiable(tags),
        uploader: _cleanText(decoded['uploader']),
        subTitle: _cleanText(decoded['subTitle']),
        pageCount: rawPageCount is int
            ? rawPageCount
            : int.tryParse(rawPageCount?.toString() ?? ''),
        sourceName: _cleanText(decoded['sourceName']),
      );
    } catch (_) {
      return null;
    }
  }

  static String? _cleanText(Object? value) {
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }
}

/// 重导回放时写进暂存库 `download` 行的参数（**下载记录口径**）。
///
/// 由 `veneraMatchWritebackForReplay(entry)` 从 matched 行重建，也由执行器在拿到
/// 详情后构造——两条路共用同一个写回器（`VeneraMatchWriter`）。
class VeneraMatchDownloadWriteback {
  /// 下载记录 `sourceKey`：内置小写；JS 源写旧口径 `custom_<key>`（§14.9-4）。
  final String sourceKey;

  /// 下载记录 `comicId`：`detail.id`；**ehentai 写完整画廊链接**（`detail.target`）。
  final String comicId;

  /// 源显示名。
  final String? sourceName;

  /// 封面 URL（非空才写）。
  final String? cover;

  /// 详情全量 tags（写回前会再经 `sanitizeFavoriteTags`；空 → 保留原值）。
  final List<String> tags;

  final String? uploader;
  final String? subTitle;
  final int? pageCount;

  const VeneraMatchDownloadWriteback({
    required this.sourceKey,
    required this.comicId,
    this.sourceName,
    this.cover,
    this.tags = const <String>[],
    this.uploader,
    this.subTitle,
    this.pageCount,
  });
}

/// 匹配表里的一行（`venera_match_entries`）。
///
/// 不可变值对象；所有字段与表列一一对应。
class VeneraMatchEntry {
  /// 规范化后的暂存根绝对路径（`p.normalize(p.absolute(...))`，去尾分隔符）。
  final String rootPath;

  /// `download.id` = `venera_<sha1(目录名) 前 16>`。
  final String entryId;

  /// 目录名（`download.title` / `json.name`）。
  final String directoryName;

  /// 导入基线快照：该目录在导入包里是否有来源。
  final bool baselineCovered;
  final String? baselineSourceKey;
  final String? baselineComicId;
  final String? baselineTitle;

  /// 收藏夹来源线索（只在收藏夹命中时才有；历史 / 图片收藏 / 旧 marks 为 null）。
  final String? favoriteFolder;

  /// `VeneraFavoriteItem.id`（导入后 `FavoriteItem.target` 原值，**不是 canonical target**）。
  final String? favoriteTarget;
  final int? favoriteType;

  /// 当前档位。
  final VeneraMatchState state;

  /// 匹配成功后的统一详情口径：内置小写 / `custom_js_<key>`。
  final String? matchedSourceKey;

  /// 统一详情 canonical target（`detail.target`）。
  final String? matchedTarget;

  /// 写回下载记录的 `comicId`（`detail.id`；EH 特例写完整链接）。
  final String? matchedComicId;

  final VeneraMatchVia? matchVia;
  final double? similarity;
  final String? matchedMetaJson;
  final VeneraFavoriteWriteState? favoriteWriteState;
  final VeneraMatchOutcome? lastErrorKind;
  final String? lastErrorMessage;
  final int attemptCount;

  /// 匹配成功时间（毫秒）；未匹配为 null。
  final int? matchedAt;

  /// 最近一次状态变化（毫秒）。
  final int updatedAt;

  const VeneraMatchEntry({
    required this.rootPath,
    required this.entryId,
    required this.directoryName,
    required this.baselineCovered,
    this.baselineSourceKey,
    this.baselineComicId,
    this.baselineTitle,
    this.favoriteFolder,
    this.favoriteTarget,
    this.favoriteType,
    required this.state,
    this.matchedSourceKey,
    this.matchedTarget,
    this.matchedComicId,
    this.matchVia,
    this.similarity,
    this.matchedMetaJson,
    this.favoriteWriteState,
    this.lastErrorKind,
    this.lastErrorMessage,
    this.attemptCount = 0,
    this.matchedAt,
    required this.updatedAt,
  });

  /// 是否具备「回放」所需的全部输入：meta + matched_source_key + matched_comic_id
  /// + matched_target（§14.13 M1：缺任一项都按旧数据重置 baseline 档）。
  bool get hasReplayInput =>
      (matchedMetaJson?.trim().isNotEmpty ?? false) &&
      (matchedSourceKey?.trim().isNotEmpty ?? false) &&
      (matchedComicId?.trim().isNotEmpty ?? false) &&
      (matchedTarget?.trim().isNotEmpty ?? false);

  /// 解析后的元数据快照（坏 JSON → null）。
  VeneraMatchMeta? get matchedMeta => VeneraMatchMeta.tryParse(matchedMetaJson);

  /// 是否有收藏夹线索（三个字段齐全）。
  bool get hasFavoriteClue =>
      (favoriteFolder?.trim().isNotEmpty ?? false) &&
      (favoriteTarget?.trim().isNotEmpty ?? false) &&
      favoriteType != null;

  /// 是否处于「待匹配」的两档之一。
  bool get isPending =>
      state == VeneraMatchState.covered || state == VeneraMatchState.uncovered;

  /// 该行当前显示用的来源 key（已匹配用 matched，否则用 baseline）。
  String? get displaySourceKey {
    if (state == VeneraMatchState.matched) {
      return matchedSourceKey ?? baselineSourceKey;
    }
    return baselineSourceKey;
  }
}

/// 页面需要的匹配库读取 / 归档操作面（测试可注入假实现）。
abstract interface class VeneraMatchRepository {
  /// 按档计数；返回的 Map 恒包含四档（缺省 0）。
  Future<Map<VeneraMatchState, int>> counts({required String rootPath});

  /// 读取指定档（null = 全部，含 ignored）的条目；按目录名排序。
  Future<List<VeneraMatchEntry>> listEntries({
    required String rootPath,
    VeneraMatchState? state,
  });

  /// 单条查询；不存在返回 null。
  Future<VeneraMatchEntry?> entry({
    required String rootPath,
    required String entryId,
  });

  /// 标记「不需要匹配」→ `ignored`（清匹配字段与错误）。
  Future<bool> markIgnored({
    required String rootPath,
    required String entryId,
  });

  /// 「重新加入匹配」：`ignored` → 基线档（covered / uncovered），清匹配字段与错误。
  Future<bool> restoreIgnored({
    required String rootPath,
    required String entryId,
  });

  /// 「重新匹配」：任意状态 → 基线档，清匹配字段 / 元数据 / 错误 / 尝试计数。
  Future<bool> resetToBaseline({
    required String rootPath,
    required String entryId,
  });
}

/// 把路径规范化成匹配表主键用的 `root_path`：绝对路径 + normalize（去尾分隔符）。
String normalizeVeneraMatchRoot(String rootPath) {
  final trimmed = rootPath.trim();
  if (trimmed.isEmpty) return '';
  return p.normalize(p.absolute(trimmed));
}

/// 匹配表 / 元数据表的表名（测试与同步代码共用）。
const String veneraMatchEntriesTable = 'venera_match_entries';
const String veneraMatchMetaTable = 'venera_match_meta';

const String _entriesSchema = '''
CREATE TABLE IF NOT EXISTS $veneraMatchEntriesTable (
  root_path TEXT NOT NULL,
  entry_id TEXT NOT NULL,
  directory_name TEXT NOT NULL,
  baseline_covered INTEGER NOT NULL,
  baseline_source_key TEXT,
  baseline_comic_id TEXT,
  baseline_title TEXT,
  favorite_folder TEXT,
  favorite_target TEXT,
  favorite_type INTEGER,
  state TEXT NOT NULL
    CHECK (state IN ('covered','uncovered','matched','ignored')),
  matched_source_key TEXT,
  matched_target TEXT,
  matched_comic_id TEXT,
  match_via TEXT,
  similarity REAL,
  matched_meta_json TEXT,
  favorite_write_state TEXT,
  last_error_kind TEXT,
  last_error_message TEXT,
  attempt_count INTEGER NOT NULL DEFAULT 0,
  matched_at INTEGER,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (root_path, entry_id)
)''';

const String _stateIndexSchema = '''
CREATE INDEX IF NOT EXISTS idx_venera_match_state
  ON $veneraMatchEntriesTable(root_path, state)''';

const String _metaSchema = '''
CREATE TABLE IF NOT EXISTS $veneraMatchMetaTable (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
)''';

/// 匹配队列的独立 SQLite 库（`venera_match.db`）。
///
/// 读取路径（[counts] / [listEntries] / [entry]）遇到「库文件不存在 / 表不存在」
/// 一律按空数据处理且**不建库**；库损坏（不是合法 SQLite 文件等）则让异常上抛，
/// 由页面显示错误 + 重试。写入路径（[ensureSchema] 及各类状态变更）首次调用时建库。
///
/// 每次操作独立开关连接：SQLite 调用是同步的，短连接足够快，也避免 Windows 上
/// 长期持有句柄导致暂存根被临时目录清理 / 用户重命名时文件删不掉。
class VeneraMatchStore implements VeneraMatchRepository {
  VeneraMatchStore({String? dbPath, DateTime Function()? now})
      : _dbPathOverride = dbPath,
        _now = now ?? DateTime.now;

  static VeneraMatchStore? _instance;

  /// 生产单例：库路径 `<App.dataPath>/venera_match.db`。
  static VeneraMatchStore get instance => _instance ??= VeneraMatchStore();

  /// 匹配库文件名（位于 `App.dataPath` 下）。
  static const String fileName = 'venera_match.db';

  final String? _dbPathOverride;
  final DateTime Function() _now;

  /// 匹配库路径：测试可注入临时路径；默认 `<App.dataPath>/venera_match.db`。
  String get dbPath => _dbPathOverride ?? p.join(App.dataPath, fileName);

  int _nowMs() => _now().millisecondsSinceEpoch;

  /// 建库建表（幂等）：首次写入 / 同步 / 页面首次打开时调用。
  Future<void> ensureSchema() async {
    final db = _openForWrite();
    db.dispose();
  }

  /// 按档计数（四档都返回；缺省 0）。
  @override
  Future<Map<VeneraMatchState, int>> counts({required String rootPath}) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final result = <VeneraMatchState, int>{
      for (final state in VeneraMatchState.values) state: 0,
    };
    if (root.isEmpty) return result;
    return _withReadDb<Map<VeneraMatchState, int>>(
      (db) {
        final rows = db.select(
          'SELECT state, COUNT(*) AS n FROM $veneraMatchEntriesTable '
          'WHERE root_path = ? GROUP BY state',
          <Object?>[root],
        );
        for (final row in rows) {
          final state = VeneraMatchState.tryParse(row['state']);
          final count = _asInt(row['n']);
          if (state != null) result[state] = count;
        }
        return result;
      },
      () => result,
    );
  }

  /// 直接插入一条基线行（已存在则不动；**测试 / 工具预置数据**用）。
  ///
  /// 生产路径由 `venera_match_sync.dart` 的 `syncFromStaging` 写入；这里只做
  /// `INSERT OR IGNORE` 的幂等插入，返回是否插入了新行。
  Future<bool> insertBaselineEntry({
    required String rootPath,
    required String entryId,
    required String directoryName,
    required bool covered,
    String? sourceKey,
    String? comicId,
    String? title,
    String? favoriteFolder,
    String? favoriteTarget,
    int? favoriteType,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    final now = _nowMs();
    return _withWriteDb<bool>((db) {
      db.execute(
        'INSERT OR IGNORE INTO $veneraMatchEntriesTable('
        'root_path, entry_id, directory_name, baseline_covered, '
        'baseline_source_key, baseline_comic_id, baseline_title, '
        'favorite_folder, favorite_target, favorite_type, state, '
        'attempt_count, updated_at'
        ') VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)',
        <Object?>[
          root,
          id,
          directoryName,
          covered ? 1 : 0,
          sourceKey,
          comicId,
          title,
          favoriteFolder,
          favoriteTarget,
          favoriteType,
          covered
              ? VeneraMatchState.covered.name
              : VeneraMatchState.uncovered.name,
          now,
        ],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 读取某档条目（`state == null` → 全部，含 ignored）；按目录名、entry_id 排序。
  @override
  Future<List<VeneraMatchEntry>> listEntries({
    required String rootPath,
    VeneraMatchState? state,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    if (root.isEmpty) return const <VeneraMatchEntry>[];
    return _withReadDb<List<VeneraMatchEntry>>(
      (db) {
        final rows = state == null
            ? db.select(
                'SELECT * FROM $veneraMatchEntriesTable WHERE root_path = ? '
                'ORDER BY directory_name COLLATE NOCASE ASC, entry_id ASC',
                <Object?>[root],
              )
            : db.select(
                'SELECT * FROM $veneraMatchEntriesTable '
                'WHERE root_path = ? AND state = ? '
                'ORDER BY directory_name COLLATE NOCASE ASC, entry_id ASC',
                <Object?>[root, state.name],
              );
        return rows.map(entryFromRow).toList(growable: false);
      },
      () => const <VeneraMatchEntry>[],
    );
  }

  /// 单条查询；不存在 → null。
  @override
  Future<VeneraMatchEntry?> entry({
    required String rootPath,
    required String entryId,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return null;
    return _withReadDb<VeneraMatchEntry?>(
      (db) {
        final rows = db.select(
          'SELECT * FROM $veneraMatchEntriesTable '
          'WHERE root_path = ? AND entry_id = ? LIMIT 1',
          <Object?>[root, id],
        );
        return rows.isEmpty ? null : entryFromRow(rows.first);
      },
      () => null,
    );
  }

  /// 写入一条 matched 行（任意状态 → matched）。
  ///
  /// [incrementAttempt] 默认 true：把本次成功尝试计入 `attempt_count`
  /// （每次真正尝试 +1，含调度器重试）。
  /// 成功会清掉 `last_error_*`。返回是否有行被更新（行不存在 → false）。
  Future<bool> markMatched({
    required String rootPath,
    required String entryId,
    required String matchedSourceKey,
    required String matchedTarget,
    required String matchedComicId,
    required VeneraMatchVia matchVia,
    double? similarity,
    required String matchedMetaJson,
    VeneraFavoriteWriteState? favoriteWriteState,
    bool incrementAttempt = true,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    final now = _nowMs();
    return _withWriteDb<bool>((db) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET '
        'state = ?, matched_source_key = ?, matched_target = ?, '
        'matched_comic_id = ?, match_via = ?, similarity = ?, '
        'matched_meta_json = ?, favorite_write_state = ?, '
        'last_error_kind = NULL, last_error_message = NULL, '
        'matched_at = ?, updated_at = ?, '
        'attempt_count = attempt_count + ? '
        'WHERE root_path = ? AND entry_id = ?',
        <Object?>[
          VeneraMatchState.matched.name,
          matchedSourceKey.trim(),
          matchedTarget.trim(),
          matchedComicId.trim(),
          matchVia.name,
          similarity,
          matchedMetaJson,
          favoriteWriteState?.name,
          now,
          now,
          incrementAttempt ? 1 : 0,
          root,
          id,
        ],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 「收藏更新信息成功」→ 按收藏身份把待匹配行标成 matched（124 §124.16 / §124.18）。
  ///
  /// 调用方只有收藏身份（收藏夹名 + 收藏 target + 收藏 type），没有匹配行的
  /// `entry_id`。**逐级放宽、命中即止**（同一 SET 子句分三步 UPDATE，同一写事务）：
  /// 1. [VeneraFavoriteIdentityMatchTier.exact]：`favorite_folder` + `favorite_target`
  ///    + `favorite_type` 三样全等（原语义）；
  /// 2. [VeneraFavoriteIdentityMatchTier.targetAndType]：忽略 folder，`favorite_target`
  ///    + `favorite_type` 相等；
  /// 3. [VeneraFavoriteIdentityMatchTier.targetOnly]：再忽略 type，只看
  ///    `favorite_target`（同一 target 的待匹配行全标）。
  ///
  /// 三层都限定 `root_path` 且 `state IN ('covered','uncovered')`：
  /// - 同一个收藏可能对应多条下载行（重名目录 / 多目录共用一条收藏）→ 全部标记；
  /// - 已 `matched` / `ignored` 的行不动（幂等：重复调用第二次 0 行）；
  /// - 找不到行 → 返回 0，不建行、不抛；[miss] 带诊断（同 target 行数 / 本根待匹配数）；
  /// - 不计 `attempt_count`（这不是一次匹配尝试，是状态同步）、清掉 `last_error_*`；
  /// - `favorite_write_state` 由调用方给：更新信息刚刚写回了收藏夹 → `updated`
  ///   或 `unchanged`（「已是最新」也是幂等成功）。
  ///
  /// 注意：本方法**只改匹配队列**，不写 `download` 行——回放快照（[matchedMetaJson]
  /// + matched_* 四件套）会在下次 `syncFromStaging(replay: true)`（打开匹配页的
  /// warm-up 同步）时补写 download 行。
  Future<VeneraFavoriteIdentityMatchResult>
      markMatchedByFavoriteIdentityDetailed({
    required String rootPath,
    required String favoriteFolder,
    required String favoriteTarget,
    required int favoriteType,
    required String matchedSourceKey,
    required String matchedTarget,
    required String matchedComicId,
    required VeneraMatchVia matchVia,
    double? similarity,
    required String matchedMetaJson,
    VeneraFavoriteWriteState? favoriteWriteState,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final folder = favoriteFolder.trim();
    final target = favoriteTarget.trim();
    if (root.isEmpty || folder.isEmpty || target.isEmpty) {
      return const VeneraFavoriteIdentityMatchResult.empty();
    }
    final now = _nowMs();
    // 三层共用同一份 SET 参数（state / matched_* / 清错 / 时间），不改 attempt_count。
    final markArgs = <Object?>[
      VeneraMatchState.matched.name,
      matchedSourceKey.trim(),
      matchedTarget.trim(),
      matchedComicId.trim(),
      matchVia.name,
      similarity,
      matchedMetaJson,
      favoriteWriteState?.name,
      now,
      now,
    ];
    return _withWriteDb<VeneraFavoriteIdentityMatchResult>((db) {
      db.execute('BEGIN IMMEDIATE');
      try {
        VeneraFavoriteIdentityMatchResult? hit;
        // a. 三样全等（原语义）。
        var marked = _executeFavoriteIdentityMark(
          db,
          markArgs,
          'root_path = ? AND favorite_folder = ? AND favorite_target = ? '
          'AND favorite_type = ?',
          <Object?>[root, folder, target, favoriteType],
        );
        if (marked > 0) {
          hit = VeneraFavoriteIdentityMatchResult(
            marked: marked,
            tier: VeneraFavoriteIdentityMatchTier.exact,
          );
        } else {
          // b. 忽略 folder：target + type。
          marked = _executeFavoriteIdentityMark(
            db,
            markArgs,
            'root_path = ? AND favorite_target = ? AND favorite_type = ?',
            <Object?>[root, target, favoriteType],
          );
          if (marked > 0) {
            hit = VeneraFavoriteIdentityMatchResult(
              marked: marked,
              tier: VeneraFavoriteIdentityMatchTier.targetAndType,
            );
          } else {
            // c. 再忽略 type：仅 target（同 target 多行全标）。
            marked = _executeFavoriteIdentityMark(
              db,
              markArgs,
              'root_path = ? AND favorite_target = ?',
              <Object?>[root, target],
            );
            if (marked > 0) {
              hit = VeneraFavoriteIdentityMatchResult(
                marked: marked,
                tier: VeneraFavoriteIdentityMatchTier.targetOnly,
              );
            }
          }
        }
        final result = hit ??
            VeneraFavoriteIdentityMatchResult(
              marked: 0,
              miss: _diagnoseFavoriteIdentityMiss(db, root: root, target: target),
            );
        db.execute('COMMIT');
        return result;
      } catch (_) {
        try {
          db.execute('ROLLBACK');
        } catch (_) {
          // 回滚失败说明事务已不在活动状态；保留并上抛原始异常。
        }
        rethrow;
      }
    });
  }

  /// [markMatchedByFavoriteIdentityDetailed] 的原签名兼容版：只返回被标记的行数。
  ///
  /// 现有调用方 / 既有测试按 int 使用；需要命中层级与未命中诊断时改用 Detailed 版。
  Future<int> markMatchedByFavoriteIdentity({
    required String rootPath,
    required String favoriteFolder,
    required String favoriteTarget,
    required int favoriteType,
    required String matchedSourceKey,
    required String matchedTarget,
    required String matchedComicId,
    required VeneraMatchVia matchVia,
    double? similarity,
    required String matchedMetaJson,
    VeneraFavoriteWriteState? favoriteWriteState,
  }) async {
    final result = await markMatchedByFavoriteIdentityDetailed(
      rootPath: rootPath,
      favoriteFolder: favoriteFolder,
      favoriteTarget: favoriteTarget,
      favoriteType: favoriteType,
      matchedSourceKey: matchedSourceKey,
      matchedTarget: matchedTarget,
      matchedComicId: matchedComicId,
      matchVia: matchVia,
      similarity: similarity,
      matchedMetaJson: matchedMetaJson,
      favoriteWriteState: favoriteWriteState,
    );
    return result.marked;
  }

  /// 记录一次失败尝试：**不改 state**，只写 `last_error_*` 并把 `attempt_count` +1。
  ///
  /// 只对 `covered` / `uncovered` 行生效（`matched` / `ignored` 行上的失败记录
  /// 会污染展示，直接忽略）。返回是否命中一行。
  Future<bool> recordFailure({
    required String rootPath,
    required String entryId,
    required VeneraMatchOutcome outcome,
    String? message,
    bool incrementAttempt = true,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    if (!outcome.isError) return false;
    final now = _nowMs();
    return _withWriteDb<bool>((db) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET '
        'last_error_kind = ?, last_error_message = ?, updated_at = ?, '
        'attempt_count = attempt_count + ? '
        "WHERE root_path = ? AND entry_id = ? AND state IN ('covered','uncovered')",
        <Object?>[
          outcome.name,
          message?.trim(),
          now,
          incrementAttempt ? 1 : 0,
          root,
          id,
        ],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 元数据回放失败：状态仍是 `matched`，只把 `last_error_kind` 记成 `replayFailed`。
  ///
  /// 下次同步会再次尝试回放；成功后由 [clearReplayError] 清掉这条错误。
  Future<bool> markReplayFailed({
    required String rootPath,
    required String entryId,
    String? message,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    return _withWriteDb<bool>((db) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET last_error_kind = ?, '
        'last_error_message = ?, updated_at = ? '
        "WHERE root_path = ? AND entry_id = ? AND state = 'matched'",
        <Object?>[
          VeneraMatchOutcome.replayFailed.name,
          message?.trim(),
          _nowMs(),
          root,
          id,
        ],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 回放成功后清掉 `replayFailed` 错误（不动其它字段）。返回是否更新了一行。
  Future<bool> clearReplayError({
    required String rootPath,
    required String entryId,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    return _withWriteDb<bool>((db) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET '
        "last_error_kind = NULL, last_error_message = NULL, updated_at = ? "
        "WHERE root_path = ? AND entry_id = ? AND state = 'matched' "
        'AND last_error_kind = ?',
        <Object?>[
          _nowMs(),
          root,
          id,
          VeneraMatchOutcome.replayFailed.name,
        ],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 标记「不需要匹配」→ `ignored`：清匹配字段、元数据、错误与尝试计数。
  ///
  /// 允许从任意状态进入（含已匹配行改主意）；恢复时统一回基线档（见
  /// [restoreIgnored]）。
  @override
  Future<bool> markIgnored({
    required String rootPath,
    required String entryId,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    return _withWriteDb<bool>((db) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET '
        'state = ?, matched_source_key = NULL, matched_target = NULL, '
        'matched_comic_id = NULL, match_via = NULL, similarity = NULL, '
        'matched_meta_json = NULL, favorite_write_state = NULL, '
        'last_error_kind = NULL, last_error_message = NULL, '
        'matched_at = NULL, attempt_count = 0, updated_at = ? '
        'WHERE root_path = ? AND entry_id = ?',
        <Object?>[VeneraMatchState.ignored.name, _nowMs(), root, id],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 「重新加入匹配」：`ignored` → 基线档（`baseline_covered ? covered : uncovered`），
  /// 清匹配字段 / 元数据 / 错误；非 ignored 行返回 false。
  @override
  Future<bool> restoreIgnored({
    required String rootPath,
    required String entryId,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    return _withWriteDb<bool>((db) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET '
        'state = CASE WHEN baseline_covered != 0 THEN ? ELSE ? END, '
        'matched_source_key = NULL, matched_target = NULL, '
        'matched_comic_id = NULL, match_via = NULL, similarity = NULL, '
        'matched_meta_json = NULL, favorite_write_state = NULL, '
        'last_error_kind = NULL, last_error_message = NULL, '
        'matched_at = NULL, attempt_count = 0, updated_at = ? '
        "WHERE root_path = ? AND entry_id = ? AND state = 'ignored'",
        <Object?>[
          VeneraMatchState.covered.name,
          VeneraMatchState.uncovered.name,
          _nowMs(),
          root,
          id,
        ],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 「重新匹配」：任意状态 → 基线档，清匹配字段 / 元数据 / 错误 / 尝试计数。
  ///
  /// 与 [restoreIgnored] 的区别：不要求当前是 ignored；用于已匹配行回到待匹配档。
  @override
  Future<bool> resetToBaseline({
    required String rootPath,
    required String entryId,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final id = entryId.trim();
    if (root.isEmpty || id.isEmpty) return false;
    return _withWriteDb<bool>((db) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET '
        'state = CASE WHEN baseline_covered != 0 THEN ? ELSE ? END, '
        'matched_source_key = NULL, matched_target = NULL, '
        'matched_comic_id = NULL, match_via = NULL, similarity = NULL, '
        'matched_meta_json = NULL, favorite_write_state = NULL, '
        'last_error_kind = NULL, last_error_message = NULL, '
        'matched_at = NULL, attempt_count = 0, updated_at = ? '
        'WHERE root_path = ? AND entry_id = ?',
        <Object?>[
          VeneraMatchState.covered.name,
          VeneraMatchState.uncovered.name,
          _nowMs(),
          root,
          id,
        ],
      );
      return db.getUpdatedRows() > 0;
    });
  }

  /// 在**单个写事务**里执行 [action]（`BEGIN IMMEDIATE` … `COMMIT`）。
  ///
  /// 供基线同步（`venera_match_sync.dart`）把整批 diff + 回放放进一个事务：
  /// 任何异常 → `ROLLBACK` 并原样上抛，绝不半途改状态；成功才 `COMMIT`。
  ///
  /// `action` 必须是同步的（事务回调里不要 `await`）；可直接用 [Database] 与
  /// 公共表名常量（[veneraMatchEntriesTable] / [veneraMatchMetaTable]），
  /// 不要再调用本类其它读写方法——那会另开连接，可能被自己的事务锁住。
  Future<T> withWriteTransaction<T>(T Function(Database db) action) async {
    final db = _openForWrite();
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        final result = action(db);
        db.execute('COMMIT');
        return result;
      } catch (_) {
        try {
          db.execute('ROLLBACK');
        } catch (_) {
          // 回滚失败说明事务已不在活动状态；保留并上抛原始异常。
        }
        rethrow;
      }
    } finally {
      db.dispose();
    }
  }

  /// 删除本根一批条目的匹配行（只删传进来的 id；返回删除的行数）。
  ///
  /// 用途：作品已经搬进本应用下载目录（`VeneraMoveController`）后，它们不再
  /// 属于 venera 暂存目录，也不该再出现在「已匹配 / 待处理」匹配队列里。
  /// 搬走会删掉暂存 `download` 行与 `venera_import_marks` 行；同步对账在
  /// 「marks 全空」时会因空快照护栏跳过，所以搬完的收尾由调用方显式调这里。
  ///
  /// 非 [VeneraMatchRepository] 接口方法（避免改动接口、破坏各测试 fake）；
  /// 页面仅在 `_repository is VeneraMatchStore` 时调用。
  Future<int> removeEntries({
    required String rootPath,
    required Iterable<String> entryIds,
  }) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    final ids = entryIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    if (root.isEmpty || ids.isEmpty) return 0;
    return _withWriteDb<int>((db) {
      final placeholders = List<String>.filled(ids.length, '?').join(', ');
      db.execute(
        'DELETE FROM $veneraMatchEntriesTable '
        'WHERE root_path = ? AND entry_id IN ($placeholders)',
        <Object?>[root, ...ids],
      );
      return db.getUpdatedRows();
    });
  }

  /// 读取 `venera_match_meta` 的键值（同步 / 指纹用）；不存在 → null。
  Future<String?> readMetaValue(String key) async {
    final trimmed = key.trim();
    if (trimmed.isEmpty) return null;
    return _withReadDb<String?>(
      (db) {
        if (!_hasMetaTable(db)) return null;
        final rows = db.select(
          'SELECT value FROM $veneraMatchMetaTable WHERE key = ? LIMIT 1',
          <Object?>[trimmed],
        );
        return rows.isEmpty ? null : rows.first['value']?.toString();
      },
      () => null,
    );
  }

  /// 写一条 `venera_match_meta`（`INSERT OR REPLACE`）。
  Future<void> writeMetaValue(String key, String value) async {
    final trimmed = key.trim();
    if (trimmed.isEmpty) return;
    _withWriteDb<void>((db) {
      db.execute(
        'INSERT OR REPLACE INTO $veneraMatchMetaTable(key, value) VALUES(?, ?)',
        <Object?>[trimmed, value],
      );
    });
  }

  /// 本根当前的行数（含 ignored）——空快照护栏用。
  Future<int> totalCount({required String rootPath}) async {
    final root = normalizeVeneraMatchRoot(rootPath);
    if (root.isEmpty) return 0;
    return _withReadDb<int>(
      (db) => _asInt(db.select(
        'SELECT COUNT(*) AS n FROM $veneraMatchEntriesTable WHERE root_path = ?',
        <Object?>[root],
      ).first['n']),
      () => 0,
    );
  }

  // ── 内部：连接与行映射 ─────────────────────────────────────────────────────

  Database _openForWrite() {
    final path = dbPath;
    Directory(p.dirname(path)).createSync(recursive: true);
    ensureVeneraStagingSqliteLibrary();
    final db = sqlite3.open(path);
    db.execute('PRAGMA busy_timeout=2000');
    db.execute(_entriesSchema);
    db.execute(_stateIndexSchema);
    db.execute(_metaSchema);
    return db;
  }

  /// 读连接：库或主表不存在 → null（空数据，不建库）；损坏 → 抛异常。
  Database? _openForRead() {
    final path = dbPath;
    if (!File(path).existsSync()) return null;
    ensureVeneraStagingSqliteLibrary();
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      db.execute('PRAGMA busy_timeout=2000');
      final hasTable = db.select(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
        <Object?>[veneraMatchEntriesTable],
      ).isNotEmpty;
      if (!hasTable) {
        db.dispose();
        return null;
      }
      return db;
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  T _withReadDb<T>(T Function(Database db) action, T Function() whenNoDb) {
    final db = _openForRead();
    if (db == null) return whenNoDb();
    try {
      return action(db);
    } finally {
      db.dispose();
    }
  }

  T _withWriteDb<T>(T Function(Database db) action) {
    final db = _openForWrite();
    try {
      return action(db);
    } finally {
      db.dispose();
    }
  }

  static bool _hasMetaTable(Database db) => db.select(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
        <Object?>[veneraMatchMetaTable],
      ).isNotEmpty;

  static VeneraMatchEntry entryFromRow(Row row) {
    return VeneraMatchEntry(
      rootPath: row['root_path']?.toString() ?? '',
      entryId: row['entry_id']?.toString() ?? '',
      directoryName: row['directory_name']?.toString() ?? '',
      baselineCovered: _asInt(row['baseline_covered']) != 0,
      baselineSourceKey: _nullableText(row['baseline_source_key']),
      baselineComicId: _nullableText(row['baseline_comic_id']),
      baselineTitle: _nullableText(row['baseline_title']),
      favoriteFolder: _nullableText(row['favorite_folder']),
      favoriteTarget: _nullableText(row['favorite_target']),
      favoriteType: row['favorite_type'] == null
          ? null
          : _asInt(row['favorite_type']),
      state: VeneraMatchState.tryParse(row['state']) ??
          VeneraMatchState.uncovered,
      matchedSourceKey: _nullableText(row['matched_source_key']),
      matchedTarget: _nullableText(row['matched_target']),
      matchedComicId: _nullableText(row['matched_comic_id']),
      matchVia: VeneraMatchVia.tryParse(row['match_via']),
      similarity: row['similarity'] == null
          ? null
          : _asDouble(row['similarity']),
      matchedMetaJson: _nullableText(row['matched_meta_json']),
      favoriteWriteState:
          VeneraFavoriteWriteState.tryParse(row['favorite_write_state']),
      lastErrorKind: VeneraMatchOutcome.tryParse(row['last_error_kind']),
      lastErrorMessage: _nullableText(row['last_error_message']),
      attemptCount: _asInt(row['attempt_count']),
      matchedAt: row['matched_at'] == null ? null : _asInt(row['matched_at']),
      updatedAt: _asInt(row['updated_at']),
    );
  }
}

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('${value ?? ''}') ?? 0;
}

double _asDouble(Object? value) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  return double.tryParse('${value ?? ''}') ?? 0;
}

String? _nullableText(Object? value) {
  if (value == null) return null;
  final text = value.toString().trim();
  return text.isEmpty ? null : text;
}

/// 「收藏身份 → matched」三步 UPDATE 共用的 SET 子句（124 §124.18）。
///
/// 只写匹配字段并清错；**不动 `attempt_count`**（状态同步不是匹配尝试）。
const String _favoriteIdentityMarkSetSql =
    'UPDATE $veneraMatchEntriesTable SET '
    'state = ?, matched_source_key = ?, matched_target = ?, '
    'matched_comic_id = ?, match_via = ?, similarity = ?, '
    'matched_meta_json = ?, favorite_write_state = ?, '
    'last_error_kind = NULL, last_error_message = NULL, '
    'matched_at = ?, updated_at = ? ';

/// 执行一步「收藏身份 → matched」UPDATE（`whereSql` 不含 `WHERE`）。
///
/// 固定追加待匹配档限定 `state IN ('covered','uncovered')`：已 matched / ignored
/// 的行永远不动（幂等）。返回本步实际标记的行数。
int _executeFavoriteIdentityMark(
  Database db,
  List<Object?> markArgs,
  String whereSql,
  List<Object?> whereArgs,
) {
  db.execute(
    '$_favoriteIdentityMarkSetSql'
    "WHERE $whereSql AND state IN ('covered','uncovered')",
    <Object?>[...markArgs, ...whereArgs],
  );
  return db.getUpdatedRows();
}

/// 三层 UPDATE 都没命中时，查一次诊断计数（124 §124.18，只供日志定位）。
///
/// 一次聚合查询同时给出：本根 `favorite_target = target` 的各状态行数、本根待匹配
/// 总数、本根总行数。用来区分「同 target 已全部匹配 / 忽略（幂等）」和「线索与
/// 匹配行对不上（待匹配仍有 N 条但同 target 0 条）」。
VeneraFavoriteIdentityMissDiagnosis _diagnoseFavoriteIdentityMiss(
  Database db, {
  required String root,
  required String target,
}) {
  final row = db.select(
    'SELECT '
    'SUM(CASE WHEN favorite_target = ? THEN 1 ELSE 0 END) AS same_target, '
    'SUM(CASE WHEN favorite_target = ? AND state = ? THEN 1 ELSE 0 END) '
    'AS same_target_matched, '
    'SUM(CASE WHEN favorite_target = ? AND state = ? THEN 1 ELSE 0 END) '
    'AS same_target_ignored, '
    "SUM(CASE WHEN state IN ('covered','uncovered') THEN 1 ELSE 0 END) "
    'AS pending, '
    'COUNT(*) AS total '
    'FROM $veneraMatchEntriesTable WHERE root_path = ?',
    <Object?>[
      target,
      target,
      VeneraMatchState.matched.name,
      target,
      VeneraMatchState.ignored.name,
      root,
    ],
  ).first;
  return VeneraFavoriteIdentityMissDiagnosis(
    sameTargetRows: _asInt(row['same_target']),
    sameTargetMatchedRows: _asInt(row['same_target_matched']),
    sameTargetIgnoredRows: _asInt(row['same_target_ignored']),
    pendingRowsInRoot: _asInt(row['pending']),
    totalRowsInRoot: _asInt(row['total']),
  );
}
