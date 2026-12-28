// venera 下载目录的暂存库构建：在 venera 原路径写 `download.db` 与覆盖标记表。
//
// 解决什么问题：venera 的下载根是「根下直接摆作品目录」，本仓的下载库读的是
// `根/download.db`。把每个作品目录登记成一条 `CustomDownloadedItem` 之后，
// 这个 venera 根在原位置就可被已下载页识别，用户不必先搬文件再看结果。
//
// 本文件**只写**两样东西，都在 venera 原路径下：
//   1. `download.db`：`PixivLibrary` 的标准表结构（本仓读下载库的唯一口径）；
//   2. `download.db` 里的 [VeneraImportStaging.marksTable]：每个目录是否覆盖、
//      以及覆盖项的真实来源（给已下载页 / 工具页读，见 venera_import_marker.dart）。
//
// 边界：不搬文件、不改目录名、不碰任何其它数据库；重复运行按主键覆盖，幂等。
//
// 归一（89 §15.4 / §15.13 T2）：命中线索且标题归一后**完全一致**的目录，写成
// 本应用统一下载 id / sourceKey / tags / author / cover（见
// `venera_unified_identity.dart`），与本应用原生下载同形；不满足条件的仍按
// `venera_<sha1>` 登记、继续走匹配队列（§14 的匹配逻辑不变）。
//
// ⚠️ 与 venera_import_service.dart 的分工：那边把 `.venera` 包里的**内容**
// （收藏 / 历史 / cookie）写进本仓库；本文件只把 venera 的**磁盘目录**登记成
// 下载记录。两者互不引用。

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;

import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_unified_identity.dart';

/// 合并 admission/hold/journal 下，Venera 暂存根是否命中本次保护根。
bool veneraStagingPixivMergeBlocked(String path) {
  final gate = PixivLibraryMergeGate.instance;
  if (!gate.isGuardInstalled) return false;
  final value = path.trim();
  if (value.isEmpty) return false;
  final normalized = p.normalize(p.absolute(value));
  if (gate.isBlocked(normalized)) return true;
  return PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(normalized);
}

/// 暂存库构建结果。
class VeneraStagingResult {
  /// 扫描到的作品目录总数（已排除隐藏目录与库文件同名目录）。
  final int total;

  /// 判定为「覆盖」的数量（`matchVeneraDirectory` 命中；含 `(1)` 后缀回退
  /// 命中、以及因标题不完全一致 / 统一 id 冲突 / 源不可归一而**没有**归一的
  /// 条目）。
  final int covered;

  /// 判定为「未覆盖」的数量；恒等于 `total - covered`。
  final int uncovered;

  /// 归一为统一下载 id 的条数（89 §15.4 / §15.13 T2）；`covered` 中除它以外
  /// 的条目仍是 `venera_<sha1>` 记录。
  final int normalized;

  /// 命中线索、但因统一 id 已在本轮被别的目录占用而放弃归一的条数
  /// （89 §15.2 B3 / §15.4 条件 4）；这类目录保留 `venera_` 记录并记 warning。
  final int normalizationConflicts;

  /// 扫描期的降级信息（大小统计失败、统一 id 冲突等），不阻断构建。
  final List<String> warnings;

  const VeneraStagingResult({
    required this.total,
    required this.covered,
    required this.uncovered,
    this.normalized = 0,
    this.normalizationConflicts = 0,
    this.warnings = const <String>[],
  });
}

/// 在 venera 原路径生成暂存 `download.db` + 标记表。
///
/// 调用方职责：本方法内部是同步目录遍历 + 同步 SQLite 写入（只有 `exists` /
/// `list` 是异步的）。作品目录上千时会占住当前 isolate，调用侧应放在有加载态
/// 的流程里，或自行改到后台上下文执行（若改到新 isolate，记得在那边重新做
/// Windows `sqlite3.dll` 注入 —— 见 `ensureVeneraStagingSqliteLibrary` 的说明）。
class VeneraImportStaging {
  // 工具类，不允许实例化。
  VeneraImportStaging._();

  /// 标记表名。读取方（`venera_import_marker.dart`）复用这个常量，
  /// 避免两处字符串漂移。
  static const String marksTable = 'venera_import_marks';

  /// 标记表结构。
  ///
  /// ⚠️ `CREATE TABLE IF NOT EXISTS` 不会改已存在的表：将来列有变化必须另写
  /// 迁移（`ALTER TABLE ... ADD COLUMN`），否则插入会整批失败并回滚。
  static const String _marksSchema = '''
CREATE TABLE IF NOT EXISTS $marksTable (
  id TEXT PRIMARY KEY,
  covered INTEGER NOT NULL,
  source_key TEXT,
  comic_id TEXT,
  title TEXT
)''';

  /// 写下载记录。列顺序与 `pixiv_library.dart` 的 `download` 表一致，
  /// 用显式列名而不是 `VALUES` 省略列，避免将来加列时错位。
  static const String _downloadInsert = 'INSERT OR REPLACE INTO download'
      '(id, title, subtitle, time, directory, size, json) '
      'VALUES(?, ?, ?, ?, ?, ?, ?)';

  /// 写覆盖标记。
  static const String _marksInsert = 'INSERT OR REPLACE INTO $marksTable'
      '(id, covered, source_key, comic_id, title) '
      'VALUES(?, ?, ?, ?, ?)';

  /// 构建暂存库。
  ///
  /// [rootPath]：venera 的下载根。不存在时抛 [ArgumentError] —— 不存在的根
  /// 通常是用户路径写错，不能悄悄建一个空目录当成功。
  ///
  /// [coverageIndex]：由 [buildVeneraCoverageIndex] 产出。
  ///
  /// [onProgress]：每处理完一个目录回调一次，参数是「已完成 / 总数」。
  /// 开头会额外回调一次 `0 / total`，让 UI 在 0 个目录时也有终态。
  static Future<VeneraStagingResult> build({
    required String rootPath,
    required Map<String, VeneraCoveredItem> coverageIndex,
    void Function(int done, int total)? onProgress,
  }) async {
    if (veneraStagingPixivMergeBlocked(rootPath)) {
      throw PixivLibraryMergeBlocked(
        'Pixiv 库正在合并，暂不能重建相关 Venera 暂存库：$rootPath',
        path: rootPath,
        operation: 'VeneraImportStaging.build',
        reason: 'merge-related-root',
      );
    }
    final root = Directory(rootPath);
    if (!await root.exists()) {
      throw ArgumentError('venera 下载目录不存在');
    }

    final warnings = <String>[];
    final directories = await _listWorkDirectories(root);
    // 本轮全部目录名（basename）：「(N) 后缀是唯一跳号还是真重名两份」的判据
    // （2026-12-26 真机补：下载失败自动跳号 `…(2)` 且 base 不存在 → 视为完全一致）。
    final directoryNames = <String>{
      for (final directory in directories) p.basename(directory.path),
    };
    final total = directories.length;
    final sizeFailures = <String>[];
    var covered = 0;
    var normalized = 0;
    var normalizationConflicts = 0;
    // 本轮已分配的统一 id → 第一个占用它的目录名（冲突告警要指认「与谁冲突」）。
    final unifiedIdOwners = <String, String>{};
    final conflictItems = <String>[];

    _notifyProgress(onProgress, 0, total);

    // 目录已经存在，但 sqlite 首次建库仍需写权限；失败让异常如实上抛，
    // 由调用方提示用户（这里不吞，否则会返回一个「成功但没写任何记录」的结果）。
    ensureVeneraStagingSqliteLibrary();
    final db = PixivLibrary.openDownloads(rootPath);
    try {
      db.execute(_marksSchema);
      db.execute('BEGIN IMMEDIATE');
      try {
        var done = 0;
        for (final directory in directories) {
          final title = p.basename(directory.path);
          final hit = matchVeneraDirectory(title, coverageIndex);
          if (hit != null) covered += 1;

          // 归一判定（89 §15.4 / §15.13 T2），三个条件全部满足才归一：
          // 1. `hit != null`，且标题归一后**完全一致**（`veneraDirectoryName`
          //    两边比较）；`(1)` 后缀回退命中只当线索、不归一（§15.2 A2）；
          // 2. `unifiedDownloadIdFor` 能给出统一 id（未知源 / 非法 id → null）；
          // 3. 该统一 id 本轮未被先处理的目录占用（§15.2 B3：第一条归一，其余
          //    不归一 + warning，保留 venera_ 记录等匹配）。
          String? unifiedId;
          String? unifiedSourceKey;
          if (hit != null &&
              _titleMatchesHitForNormalization(
                directoryName: title,
                hitTitle: hit.title,
                allDirectoryNames: directoryNames,
              )) {
            final candidateSourceKey =
                unifiedSourceKeyForVeneraSourceKey(hit.sourceKey);
            final candidateId = unifiedDownloadIdFor(hit.sourceKey, hit.comicId);
            if (candidateSourceKey != null && candidateId != null) {
              final owner = unifiedIdOwners[candidateId];
              if (owner == null) {
                unifiedIdOwners[candidateId] = title;
                unifiedId = candidateId;
                unifiedSourceKey = candidateSourceKey;
                normalized += 1;
              } else {
                normalizationConflicts += 1;
                conflictItems.add('「$title」与「$owner」同为 $candidateId');
              }
            }
          }

          final id = unifiedId ?? workIdForDirectory(title);
          // 归一行的展示名：命中标题非空用标题（真实作品名），否则目录名。
          final hitTitle = hit?.title.trim() ?? '';
          final name = unifiedId != null && hitTitle.isNotEmpty ? hitTitle : title;
          // 归一行的作者写入 CustomDownloadedItem.subTitle（该类的 subTitle 就是
          // 作者口径，89 §15.4）；封面为空则省略键（fromJson 默认空串）。
          final subTitle = unifiedId == null ? '' : hit?.author?.trim() ?? '';
          final cover = unifiedId == null ? '' : hit?.coverPath?.trim() ?? '';
          // marks 的 source_key 也写统一口径，匹配队列的基线才与下载行对齐；
          // 未归一（含 `(1)` 回退命中 / 冲突）保留命中的 venera 口径旧值。
          final markSourceKey =
              unifiedId == null ? hit?.sourceKey : unifiedSourceKey;
          final markComicId = unifiedId == null ? hit?.comicId : hit!.comicId.trim();

          final sizeMb = _directorySizeMb(directory);
          if (sizeMb == null) sizeFailures.add(title);

          // 重导 / 重建时同一目录只保留本次生成的这一行（§15.2 F 不保留旧 alias）：
          // 旧版本写入的 `venera_<sha1>` 行、或线索变化前的旧统一 id 行若留着，
          // 会在 download / marks 表与本次行并存 —— 下载列表按目录去重时 `js_…`
          // 与 `venera_…` 同优先级，旧行还可能抢先显示；匹配队列也拿不到干净的
          // 基线。`download.directory` / `marks.title` 都是目录名（本函数约定），
          // 因此按目录名删掉其它主键即可，重复构建（id 相同）不会删任何行。
          db.execute(
            'DELETE FROM download WHERE directory = ? AND id <> ?',
            <Object?>[title, id],
          );
          db.execute(
            'DELETE FROM $marksTable WHERE title = ? AND id <> ?',
            <Object?>[title, id],
          );

          db.execute(_downloadInsert, <Object?>[
            id,
            title,
            '',
            _modifiedMs(directory),
            // 相对 venera 下载根的单段名：该根整体当一份下载根用时可直接拼接。
            title,
            sizeMb ?? 0,
            _downloadJson(
              id: id,
              name: name,
              sourceKey: unifiedId == null ? null : unifiedSourceKey,
              comicId: unifiedId == null ? null : markComicId,
              // 只有归一行才写收藏 tags；未归一（含 `(1)` 回退命中 / 冲突 / 源不可
              // 归一）保持 §15.4 的「不归一」形状（sourceKey=venera_import、tags
              // 空），线索留给 marks 表的匹配队列（§14 匹配逻辑不变）。
              tags: unifiedId == null
                  ? const <String>[]
                  : _sanitizeStagingTags(hit?.tags),
              sizeMb: sizeMb ?? 0,
              subTitle: subTitle,
              cover: cover,
            ),
          ]);
          db.execute(_marksInsert, <Object?>[
            id,
            hit != null ? 1 : 0,
            markSourceKey,
            markComicId,
            title,
          ]);

          done += 1;
          _notifyProgress(onProgress, done, total);
        }
        db.execute('COMMIT');
      } catch (_) {
        try {
          db.execute('ROLLBACK');
        } catch (_) {
          // 回滚失败说明事务已不在活动状态（连接被系统收走）。保留并上抛
          // 原始异常 —— 那才是调用方需要看到的原因。
        }
        rethrow;
      }
    } finally {
      db.dispose();
    }

    if (sizeFailures.isNotEmpty) {
      warnings.add(
        '${sizeFailures.length} 个目录的大小统计失败，已按 0 记录'
        '（多为权限不足或文件被占用）：${_previewList(sizeFailures)}',
      );
    }
    if (normalizationConflicts > 0) {
      warnings.add(
        '$normalizationConflicts 个目录命中了同一条线索、统一 id 与先处理的目录冲突，'
        '已保留 venera_ 记录待匹配：${_previewList(conflictItems)}',
      );
    }

    return VeneraStagingResult(
      total: total,
      covered: covered,
      uncovered: total - covered,
      normalized: normalized,
      normalizationConflicts: normalizationConflicts,
      warnings: List<String>.unmodifiable(warnings),
    );
  }

  /// 未归一 / 不可归一目录在 `download` 表里的**回退**主键（归一后的目录主键
  /// 是 [unifiedDownloadIdFor] 给出的统一下载 id，不再用本函数）。公开为单一
  /// 来源：匹配队列的目录对账也用它，避免两处各算一份 sha1 漂移。
  ///
  /// 为什么不用 venera 的 target：它可能是纯数字（如 PicACG 的作品 id），会与
  /// 本仓其它来源的 `id` 撞上；（`fromJson` 按 json 里的 `sourceKey` 分流能
  /// 认出类型，但 `id` 是 download 表主键，必须全局唯一）。
  ///
  /// 用目录名取 sha1 前 16 个 hex 字符：同名目录在同一根下不可能并存，因此
  /// 同一目录重复构建得到同一个 id（幂等）；16 个 hex = 64 bit，碰撞概率可忽略。
  static String workIdForDirectory(String directoryName) {
    final digest = sha1.convert(utf8.encode(directoryName)).toString();
    return 'venera_${digest.substring(0, 16)}';
  }

  /// 下载记录的 json 负载。
  ///
  /// ⚠️ 三个必须对齐的点（都来自 `download_model.dart` 的解析规则）：
  /// 1. `sourceKey` 决定 `fromJson` 走 `CustomDownloadedItem` 分支，必须写；
  /// 2. json 里的 `id` 必须与 `id` 列一致，否则 UI 选中项与库主键对不上；
  /// 3. `comicSize` 只从 json 读（`download_model.dart:1243`），不读 `size` 列，
  ///    漏写会让列表显示「大小未知」。
  /// 4. `tags` 只在归一命中时写清洗后的收藏标签（`VeneraCoveredItem.tags`），
  ///    未覆盖 / 不归一写空列表；`subTitle` 归一写入作者，`cover` 非空才写（§15.4）。
  /// 5. `sourceName` 在本层按既有结构写「与 `sourceKey` 同源」：归一 = 统一
  ///    sourceKey，否则标明「Venera 导入」（显示名映射由上层 / 后续任务负责）。
  static String _downloadJson({
    required String id,
    required String name,
    required String? sourceKey,
    required String? comicId,
    required List<String> tags,
    required double sizeMb,
    String subTitle = '',
    String cover = '',
  }) {
    return jsonEncode(<String, dynamic>{
      'sourceKey': sourceKey ?? 'venera_import',
      'id': id,
      'name': name,
      'subTitle': subTitle,
      'tags': tags,
      'downloadedEps': <int>[],
      'chapters': <String, String>{},
      // 已覆盖时用真实来源 key（与 sourceKey 一致），否则标明是导入产物。
      'sourceName': sourceKey ?? 'Venera 导入',
      'comicId': comicId ?? '',
      'comicSize': sizeMb,
      // 归一行的封面（收藏条目里的 cover_path）；空则不写键，fromJson 默认 ''。
      if (cover.isNotEmpty) 'cover': cover,
    });
  }

  /// 暂存标签清洗：去空白、去空项、去重（保持原顺序）。
  ///
  /// 不引入 `local_favorites_update.dart` 的 `sanitizeFavoriteTags`：那会多一条
  /// foundation → foundation 的依赖，且它的「过滤纯数字」是收藏页展示口径，
  /// 与下载行 json 只需「可用的字符串标签」不同。这里保持最小必要清洗。
  static List<String> _sanitizeStagingTags(List<String>? tags) {
    if (tags == null || tags.isEmpty) return const <String>[];
    final result = <String>[];
    for (final raw in tags) {
      final tag = raw.trim();
      if (tag.isEmpty || result.contains(tag)) continue;
      result.add(tag);
    }
    return result;
  }

  /// 目录的最后修改时间（毫秒）。stat 失败（刚被删除 / 无权限）按 0：
  /// 下载列表按时间倒序，0 会排到最后，不会冒充「刚下载」。
  static int _modifiedMs(Directory directory) {
    try {
      return directory.statSync().modified.millisecondsSinceEpoch;
    } catch (_) {
      return 0;
    }
  }

  /// 目录下所有文件的总字节数（MB）。遍历失败返回 null，由调用方按 0 记录
  /// 并汇总成一条 warning（不在这里逐目录刷日志）。
  static double? _directorySizeMb(Directory directory) {
    try {
      var bytes = 0;
      for (final entity in directory.listSync(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File) continue;
        try {
          bytes += entity.statSync().size;
        } catch (_) {
          // 单个文件 stat 失败（同时被删除 / 被占用）不影响其它文件求和。
        }
      }
      return bytes / (1024 * 1024);
    } catch (_) {
      return null;
    }
  }

  /// 列出下载根下的一级作品目录。
  ///
  /// - 只取 `Directory` 实体；`download.db` / `-wal` / `-shm` / `-journal` 是
  ///   文件，本来进不来，但仍按名字挡一道，防止有人把同名目录放进根里；
  /// - `followLinks: false`：符号链接目录返回的是 `Link`，会被上一条过滤掉，
  ///   顺带避免链接环把遍历带出下载根；
  /// - 隐藏目录（`.` 开头）跳过；
  /// - 结果按目录名排序：让重复构建的插入顺序与进度回调可预期。
  static Future<List<Directory>> _listWorkDirectories(Directory root) async {
    final result = <Directory>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (name.isEmpty || name.startsWith('.')) continue;
      if (_reservedDirectoryNames.contains(name)) continue;
      result.add(entity);
    }
    result.sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    return result;
  }

  /// 上报进度。回调来自 UI，其异常不能回滚已写入的数据，所以这里吞掉。
  static void _notifyProgress(
    void Function(int done, int total)? callback,
    int done,
    int total,
  ) {
    if (callback == null) return;
    try {
      callback(done, total);
    } catch (_) {
      // 见函数文档：进度是旁路信息，坏掉不影响落库结果。
    }
  }

  /// 预览列表：最多 5 项，超出时补「等 N 个」，避免 warning 过长。
  static String _previewList(List<String> values) {
    const limit = 5;
    if (values.length <= limit) return values.join('、');
    return '${values.take(limit).join('、')} 等 ${values.length} 个';
  }
}

/// 与下载库文件同名的目录：不是作品目录，跳过。
const Set<String> _reservedDirectoryNames = <String>{
  'download.db',
  'download.db-wal',
  'download.db-shm',
  'download.db-journal',
};

/// Windows 上 sqlite3 动态库默认解析不到：与项目其它 SQLite 入口保持一致，
/// 优先使用仓库 / 运行目录旁的 `windows/sqlite3.dll`；没有该目录（安装产物）
/// 时保留 sqlite3 包的默认解析，不强行指定路径。
///
/// 为什么每个入口各带一份：`open.overrideFor` 是进程级的一次性注入，本仓却
/// 没有集中的初始化点，而各入口可能在不同 isolate 里先跑（注入不会跨 isolate
/// 继承，见 `user_data_transfer_sqlite.dart` 的说明）。现有
/// `download_list_reader.dart` / `download_snapshot_reader.dart` /
/// `local_favorite_group_worker.dart` / `migration_metadata_reader.dart` /
/// `migration_background_io.dart` / `user_data_transfer_venera.dart` 都是这样做的。
void ensureVeneraStagingSqliteLibrary() {
  if (!Platform.isWindows) return;
  final library = File(
    p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
  );
  if (!library.existsSync()) return;
  final libraryPath = library.absolute.path;
  sqlite_open.open.overrideFor(
    sqlite_open.OperatingSystem.windows,
    () => DynamicLibrary.open(libraryPath),
  );
}

/// 归一阶段：目录名与线索标题是否「完全一致」（89 §15.4 / §15.13 T2）。
///
/// 基线：`veneraDirectoryName(hit.title) == veneraDirectoryName(目录名)` 才算
/// 完全一致；`(N)` 重名后缀回退命中只当线索、不归一（§15.2 A2）。
///
/// 2026-12-26 真机补一条（用户确认）：`…[種付大叔個人漢化](2)` 是**之前下载失败
/// 自动跳号**留下的唯一一份（没有 base 目录）—— 不是真的两份，应视为完全一致、
/// 可归一。只有 base 目录本轮也真实存在（真重名两份）时才仍按 A2 不归一。
bool _titleMatchesHitForNormalization({
  required String directoryName,
  required String hitTitle,
  required Set<String> allDirectoryNames,
}) {
  final expected = veneraDirectoryName(hitTitle);
  if (expected == veneraDirectoryName(directoryName)) return true;
  final suffix = RegExp(r'\(\d+\)$').firstMatch(directoryName);
  if (suffix == null) return false;
  final base = directoryName.substring(0, suffix.start).trimRight();
  if (base.isEmpty || base != expected) return false;
  // base 目录在（真重名两份）→ 不归一；不在 → 唯一跳号 → 视为完全一致。
  return !allDirectoryNames.contains(base) &&
      !allDirectoryNames.contains(expected);
}
