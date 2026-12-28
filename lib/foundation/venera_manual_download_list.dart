// venera「手动选择已下载清单收藏夹」（89 §14.14）的数据、存取与线索索引。
//
// 从 `venera_download_list.dart` 拆出：那边只做「按固定名认领已下载清单」的
// 导入语义，不该依赖 SharedPreferences / 匹配库 / 收藏夹线索；手动选择这条
// 旁路要存选择、拍线索备份、合成覆盖索引，单独成库避免把认领核心与 UI
// 状态耦合在一起。
//
// 组成：
// - [VeneraManualDownloadListSelection]：用户手工点名的「已下载清单」夹，
//   存 SharedPreferences（[kVeneraManualDownloadListPrefsKey]），按归一化暂存根
//   [rootPath] 隔离（与匹配库主键同一口径）；
// - [VeneraManualClueSnapshot]：手动选择**生效前**各匹配行的 `favorite_*` 线索
//   备份（[kVeneraManualClueSnapshotPrefsKey]）。选夹/换夹/清除时把线索整体
//   替换为「备份 + 新夹线索」，清除时按备份回滚旧线索；
// - [buildVeneraManualFolderCoverageIndex] / [mergeVeneraManualCoverageIndex] /
//   [buildVeneraManualClueSnapshotCoverageIndex]：合成传给
//   `VeneraMatchSyncer.syncFromStaging(coverageIndex: ...)` 的覆盖索引。
//
// ⚠️ 手动选择只影响匹配行的 `favorite_*` 线索（之后匹配成功写回收藏夹用），
// 不改下载目录扫描 / 三档基线 / 匹配行为。
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:picakeep/foundation/venera_import_matcher.dart'
    show
        VeneraCoveredItem,
        matchVeneraDirectory,
        veneraCoverageOriginFolder,
        veneraDirectoryName;
import 'package:picakeep/foundation/venera_match_store.dart'
    show VeneraMatchEntry, normalizeVeneraMatchRoot;

/// 手动选择「已下载清单」时的一个候选：夹名 + 条目数。
///
/// 引导结果页的候选是**包内**收藏夹（`package.folders`），匹配页的候选是
/// **本地**收藏夹（导入后已落进本仓的那一份）；两者统一成同一个选项类型，
/// 共用同一套弹层（`showVeneraDownloadListFolderPicker`）。
class VeneraDownloadListFolderOption {
  /// 收藏夹名（按导入口径 `trim` 过；venera 侧导入到本仓时也是 trim 后的名字）。
  final String folderName;

  /// 夹里的条目数（引导页取 `package.folders[].items.length`，匹配页取
  /// `LocalFavoriteFolderView.count`）。
  final int entryCount;

  const VeneraDownloadListFolderOption({
    required this.folderName,
    required this.entryCount,
  });
}

/// 手动选为「已下载清单」的本地收藏夹条目（构造 favorite 线索用的最小字段）。
///
/// 为什么不直接用 `FavoriteItem`：本文件属于 `foundation` 的「手动选择」语义层，
/// 不应被收藏夹模型（`local_favorites.dart`）绑住；匹配页的默认读取负责从
/// `LocalFavoriteGroupService.getAllComics` 映射成这个轻量记录，测试也能直接构造。
class VeneraManualFolderEntry {
  /// 收藏里保存的作品标题（与 venera 的 `name` 同源，用于 [veneraDirectoryName]
  /// 归一后 matchVeneraDirectory 命中下载目录名）。
  final String name;

  /// `FavoriteItem.target`（导入时写入的 venera 原始 id；保持原值，trim 只用于
  /// 判空，因为写回收藏夹靠这个原值定位）。
  final String target;

  /// `FavoriteType.key`（favorite 线索第三项：[VeneraCoveredItem.favoriteType]）。
  final int typeKey;

  const VeneraManualFolderEntry({
    required this.name,
    required this.target,
    required this.typeKey,
  });
}

/// 手动选择的来源：来自导入包内的收藏夹（引导结果页）。
const String veneraManualDownloadListSourcePackage = 'package';

/// 手动选择的来源：来自本仓已导入的本地收藏夹（匹配页）。
const String veneraManualDownloadListSourceLocal = 'local';

/// 手动选择的「已下载清单」收藏夹（不是按固定名自动认领到的）。
///
/// 语义：用户点名把 [folderName] 这个夹当「已下载清单」（claim 来源）。
/// 存 SharedPreferences（[kVeneraManualDownloadListPrefsKey]，JSON 字符串），
/// 按归一化暂存根 [rootPath] 隔离——与匹配库主键同一口径
/// （[normalizeVeneraMatchRoot]）。
class VeneraManualDownloadListSelection {
  /// 归一化的暂存根（[normalizeVeneraMatchRoot] 的结果）。
  ///
  /// 选择必须绑定有效根：没有导入记录时不允许选夹（入口会提示先完成导入），
  /// 不会存出空 rootPath 的选择。
  final String rootPath;

  /// 选作「已下载清单」的收藏夹名（trim 后，与本地收藏夹夹名一致）。
  final String folderName;

  /// 选择时读到的条目数（展示用；条目内容以夹里实际为准）。
  final int entryCount;

  /// 来源标记：`package`（引导结果页从包内夹选）/ `local`（匹配页从本地夹选）。
  final String source;

  const VeneraManualDownloadListSelection({
    required this.rootPath,
    required this.folderName,
    required this.entryCount,
    this.source = veneraManualDownloadListSourcePackage,
  });

  bool get isFromLocalFavorites => source == veneraManualDownloadListSourceLocal;

  /// 序列化成 SharedPreferences 里的 JSON 字符串。
  String encode() => jsonEncode(<String, Object?>{
        'rootPath': rootPath,
        'folderName': folderName,
        'entryCount': entryCount,
        'source': source,
      });

  /// 容错解析：空串 / 非 JSON / 缺关键字段 → null（不抛）。
  static VeneraManualDownloadListSelection? tryParse(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final rootPath = decoded['rootPath']?.toString().trim() ?? '';
      final folderName = decoded['folderName']?.toString().trim() ?? '';
      if (folderName.isEmpty) return null;
      final source = decoded['source']?.toString().trim() ??
          veneraManualDownloadListSourcePackage;
      final rawCount = decoded['entryCount'];
      final entryCount = rawCount is int
          ? rawCount
          : int.tryParse(rawCount?.toString() ?? '') ?? 0;
      return VeneraManualDownloadListSelection(
        rootPath: rootPath,
        folderName: folderName,
        entryCount: entryCount < 0 ? 0 : entryCount,
        source: source.isEmpty ? veneraManualDownloadListSourcePackage : source,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  String toString() =>
      'VeneraManualDownloadListSelection(root=$rootPath, folder=$folderName, '
      'count=$entryCount, source=$source)';
}

/// 手动选择在 SharedPreferences 里的键名。
///
/// 为什么放 prefs 而不是匹配库：同一条手动选择要同时服务引导结果页与匹配页，
/// 且不依赖匹配库是否可用（换机 / 备份无意义，是纯本机状态——与
/// `kVeneraStagingRootPrefsKey` 同款先例）；按 rootPath 隔离后多根互不串。
const String kVeneraManualDownloadListPrefsKey =
    'venera_import_manual_download_list';

/// 保存手动选择（覆盖旧值）。
///
/// 拒绝空根：没有暂存根的选择保存后会因按根隔离而读不回来，直接抛
/// [ArgumentError] 让调用方暴露问题（页面已在入口处先行拦截并提示）。
/// 其它失败向上抛：调用方（引导页 / 匹配页）决定是否降级提示；写不进去
/// 不应崩页面。
Future<void> saveVeneraManualDownloadListSelection(
  VeneraManualDownloadListSelection selection,
) async {
  // 存储层统一把 rootPath 归一成匹配库主键口径：调用方传原样暂存根也能被
  // 匹配页按 rootPath 读到（load 侧按同一口径比较）。
  final normalizedRoot = normalizeVeneraMatchRoot(selection.rootPath);
  if (normalizedRoot.isEmpty) {
    throw ArgumentError.value(
      selection.rootPath,
      'selection.rootPath',
      '手动选择必须绑定有效的暂存根',
    );
  }
  final normalized = VeneraManualDownloadListSelection(
    rootPath: normalizedRoot,
    folderName: selection.folderName,
    entryCount: selection.entryCount,
    source: selection.source,
  );
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(
    kVeneraManualDownloadListPrefsKey,
    normalized.encode(),
  );
}

/// 读取手动选择；传 [rootPath] 时只有同根（归一化后相等）才返回。
///
/// 解析失败 / 未存 / 根不一致 → null（不抛）。
Future<VeneraManualDownloadListSelection?> loadVeneraManualDownloadListSelection({
  String? rootPath,
}) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final selection = VeneraManualDownloadListSelection.tryParse(
      prefs.getString(kVeneraManualDownloadListPrefsKey),
    );
    if (selection == null) return null;
    if (rootPath != null) {
      if (selection.rootPath != normalizeVeneraMatchRoot(rootPath)) return null;
    }
    return selection;
  } catch (_) {
    return null;
  }
}

/// 清除手动选择（从 prefs 删除）；返回是否真的删除了「匹配上的选择」。
///
/// - 本来就没有存选择 → true（无需删除，调用方可按「已清除」处理）；
/// - [rootPath] 非空时只删除属于该根的选择；[folderName] / [source] 非空时
///   还要求夹名 / 来源一致——避免引导结果页上的旧展示把匹配页刚改过的选择
///   删掉（返回 false，调用方应改为按 prefs 刷新展示）；
/// - 读取/删除失败向上抛，由调用方提示。
Future<bool> clearVeneraManualDownloadListSelection({
  String? rootPath,
  String? folderName,
  String? source,
}) async {
  final prefs = await SharedPreferences.getInstance();
  final current = VeneraManualDownloadListSelection.tryParse(
    prefs.getString(kVeneraManualDownloadListPrefsKey),
  );
  if (current == null) return true;
  final root = rootPath?.trim() ?? '';
  if (root.isNotEmpty &&
      current.rootPath != normalizeVeneraMatchRoot(root)) {
    return false;
  }
  final folder = folderName?.trim() ?? '';
  if (folder.isNotEmpty && current.folderName != folder) return false;
  final origin = source?.trim() ?? '';
  if (origin.isNotEmpty && current.source != origin) return false;
  await prefs.remove(kVeneraManualDownloadListPrefsKey);
  return true;
}

/// 把手动选为「已下载清单」的本地收藏夹条目转成匹配同步用的覆盖索引。
///
/// 只填 **favorite 线索**三字段（[VeneraCoveredItem.favoriteFolder] /
/// favoriteTarget / favoriteType）：`VeneraMatchSyncer` 的 `_favoriteClue` 只消费
/// 这三项；sourceKey / comicId 等由导入期的完整 coverageIndex 负责，这里留空/占位。
/// 键用 [veneraDirectoryName]（与导入期同一套目录名归一），同步时走
/// `matchVeneraDirectory` 才能命中（含 `(1)` 重名后缀回退）；重名先到先得，与
/// `buildVeneraCoverageIndex` 的 `putIfAbsent` 同口径。
Map<String, VeneraCoveredItem> buildVeneraManualFolderCoverageIndex({
  required String folderName,
  required Iterable<VeneraManualFolderEntry> entries,
}) {
  final normalizedFolder = folderName.trim();
  if (normalizedFolder.isEmpty) return const <String, VeneraCoveredItem>{};
  final index = <String, VeneraCoveredItem>{};
  for (final entry in entries) {
    final target = entry.target;
    if (target.trim().isEmpty || entry.name.trim().isEmpty) continue;
    index.putIfAbsent(
      veneraDirectoryName(entry.name),
      () => VeneraCoveredItem(
        sourceKey: '',
        comicId: target,
        title: entry.name,
        favoriteFolder: normalizedFolder,
        favoriteTarget: target,
        favoriteType: entry.typeKey,
        origin: veneraCoverageOriginFolder,
      ),
    );
  }
  return index;
}

// ── 手动选择生效前的线索备份（换夹 / 清除时回滚用） ──────────────────────────

/// 一条匹配行手动选择生效前的 `favorite_*` 线索。
class VeneraManualClueSnapshotRow {
  final String entryId;
  final String directoryName;
  final String folder;
  final String target;
  final int type;

  const VeneraManualClueSnapshotRow({
    required this.entryId,
    required this.directoryName,
    required this.folder,
    required this.target,
    required this.type,
  });

  Map<String, Object?> toJson() => <String, Object?>{
        'entryId': entryId,
        'directoryName': directoryName,
        'folder': folder,
        'target': target,
        'type': type,
      };

  static VeneraManualClueSnapshotRow? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final directoryName = raw['directoryName']?.toString().trim() ?? '';
    final folder = raw['folder']?.toString().trim() ?? '';
    final target = raw['target']?.toString().trim() ?? '';
    final rawType = raw['type'];
    final type = rawType is int ? rawType : int.tryParse('${rawType ?? ''}');
    if (directoryName.isEmpty || folder.isEmpty || target.isEmpty || type == null) {
      return null;
    }
    return VeneraManualClueSnapshotRow(
      entryId: raw['entryId']?.toString().trim() ?? '',
      directoryName: directoryName,
      folder: folder,
      target: target,
      type: type,
    );
  }

  @override
  String toString() =>
      'VeneraManualClueSnapshotRow(entry=$entryId, dir=$directoryName, '
      'folder=$folder, target=$target, type=$type)';
}

/// 手动选择生效前，某暂存根下所有匹配行的 `favorite_*` 线索快照。
///
/// 为什么需要：手动选择（匹配页选夹）会把该根的线索整体替换为「选中夹」的
/// 线索；换夹或「清除」时必须把旧线索回滚——只清不还，会把导入期
/// `buildVeneraCoverageIndex(package)` 写下的自动线索一并丢掉。所以首次
/// 生效前先拍下当前线索（只记带完整线索的行），之后换夹/清除都以它为基线。
///
/// 只存一份（与选择一样全局单条，按 [rootPath] 校验）；清除成功回滚后删除。
class VeneraManualClueSnapshot {
  /// 快照所属的暂存根（归一化）。
  final String rootPath;

  /// 带线索的匹配行（可能为空：表示生效前本来就没有线索）。
  final List<VeneraManualClueSnapshotRow> rows;

  /// 拍快照时那份 marks（导入基线）的指纹；用于判断清除回滚前基线是否已变。
  ///
  /// 选夹后重导 / staging 重建会换掉 marks 基线，此时旧快照按旧线索回滚就会
  /// 恢复过期线索。拍快照时记下 [veneraMarksFingerprint]；清除时现算对比，
  /// 不一致即视为过期、跳过回滚。null = 旧数据 / 拍时没算到（按现行行为回滚）。
  final String? marksFingerprint;

  const VeneraManualClueSnapshot({
    required this.rootPath,
    required this.rows,
    this.marksFingerprint,
  });

  /// 从匹配行拍下当前线索（只记录带完整线索的行）。
  factory VeneraManualClueSnapshot.fromEntries({
    required String rootPath,
    required Iterable<VeneraMatchEntry> entries,
    String? marksFingerprint,
  }) {
    return VeneraManualClueSnapshot(
      rootPath: normalizeVeneraMatchRoot(rootPath),
      marksFingerprint: marksFingerprint,
      rows: <VeneraManualClueSnapshotRow>[
        for (final entry in entries)
          if (entry.hasFavoriteClue)
            VeneraManualClueSnapshotRow(
              entryId: entry.entryId,
              directoryName: entry.directoryName,
              folder: entry.favoriteFolder!,
              target: entry.favoriteTarget!,
              type: entry.favoriteType!,
            ),
      ],
    );
  }

  String encode() => jsonEncode(<String, Object?>{
        'rootPath': rootPath,
        if (marksFingerprint != null) 'marksFingerprint': marksFingerprint,
        'rows': <Object?>[
          for (final row in rows) row.toJson(),
        ],
      });

  /// 容错解析：坏 JSON / 缺 rootPath → null；坏行跳过。
  static VeneraManualClueSnapshot? tryParse(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return null;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      final rootPath = decoded['rootPath']?.toString().trim() ?? '';
      if (rootPath.isEmpty) return null;
      final rawFingerprint = decoded['marksFingerprint']?.toString().trim() ?? '';
      final marksFingerprint =
          rawFingerprint.isEmpty ? null : rawFingerprint;
      final rawRows = decoded['rows'];
      final rows = <VeneraManualClueSnapshotRow>[];
      if (rawRows is List) {
        for (final rawRow in rawRows) {
          final row = VeneraManualClueSnapshotRow.tryParse(rawRow);
          if (row != null) rows.add(row);
        }
      }
      return VeneraManualClueSnapshot(
        rootPath: rootPath,
        rows: rows,
        marksFingerprint: marksFingerprint,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  String toString() =>
      'VeneraManualClueSnapshot(root=$rootPath, rows=${rows.length}, '
      'marksFingerprint=$marksFingerprint)';
}

/// 线索快照在 SharedPreferences 里的键名。
const String kVeneraManualClueSnapshotPrefsKey =
    'venera_import_manual_download_list_baseline';

/// 保存线索快照（覆盖旧值；一般只在首次手动选择生效前调用）。
Future<void> saveVeneraManualClueSnapshot(
  VeneraManualClueSnapshot snapshot,
) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString(kVeneraManualClueSnapshotPrefsKey, snapshot.encode());
}

/// 读取线索快照；传 [rootPath] 时只有同根才返回（解析失败 / 未存 → null）。
Future<VeneraManualClueSnapshot?> loadVeneraManualClueSnapshot({
  required String rootPath,
}) async {
  try {
    final root = normalizeVeneraMatchRoot(rootPath);
    if (root.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    final snapshot = VeneraManualClueSnapshot.tryParse(
      prefs.getString(kVeneraManualClueSnapshotPrefsKey),
    );
    if (snapshot == null) return null;
    return snapshot.rootPath == root ? snapshot : null;
  } catch (_) {
    return null;
  }
}

/// 删除线索快照（清除成功回滚后调用）。
Future<void> clearVeneraManualClueSnapshot() async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.remove(kVeneraManualClueSnapshotPrefsKey);
}

/// 把线索快照还原成 `syncFromStaging(coverageIndex)` 用的索引（键 = 行的目录名）。
///
/// 与 [buildVeneraManualFolderCoverageIndex] 不同：快照键直接用匹配行**当时的
/// directoryName**（而不是 title 再归一），这样 `matchVeneraDirectory` 精确命中，
/// 原样回滚旧线索。
Map<String, VeneraCoveredItem> buildVeneraManualClueSnapshotCoverageIndex(
  VeneraManualClueSnapshot snapshot,
) {
  final index = <String, VeneraCoveredItem>{};
  for (final row in snapshot.rows) {
    final directoryName = row.directoryName.trim();
    if (directoryName.isEmpty) continue;
    index.putIfAbsent(
      directoryName,
      () => VeneraCoveredItem(
        sourceKey: '',
        comicId: row.target,
        title: directoryName,
        favoriteFolder: row.folder,
        favoriteTarget: row.target,
        favoriteType: row.type,
        origin: veneraCoverageOriginFolder,
      ),
    );
  }
  return index;
}

/// 数「手动选为已下载清单的收藏夹」在匹配表里命中的下载条目数（89 §14.14）。
///
/// 命中 = 行带完整 `favorite_*` 线索且 `favorite_folder` 等于 [folderName]
/// （trim 后比较）。这些行正是选夹生效后带该夹线索的下载目录；也适用于引导
/// 结果页选的包内夹（导入期覆盖索引已给包内收藏夹条目写了线索）。
///
/// 不读 prefs / 不碰数据库：页面在读全量匹配行（`listEntries`）时现算，
/// 选夹 / 换夹 / 清除 / 重新导入后自然跟着变化，旧选择数据无需补字段。
int countVeneraManualFavoriteHits({
  required String folderName,
  required Iterable<VeneraMatchEntry> entries,
}) {
  final folder = folderName.trim();
  if (folder.isEmpty) return 0;
  var hits = 0;
  for (final entry in entries) {
    if (entry.hasFavoriteClue && entry.favoriteFolder!.trim() == folder) {
      hits++;
    }
  }
  return hits;
}

/// 合成「换夹/选夹」时要写入的覆盖索引：**新夹线索优先，其余目录回滚到快照**。
///
/// 换夹（如 A → B）时不能只传 B 的索引：旧 A 独有行的 `favorite_*` 会残留；
/// 也不能把 B 之外全清空：导入期自动线索会丢。这里以 [manualIndex]（新夹，
/// 键已按 [veneraDirectoryName] 归一）为优先层，对其余目录用 [baseline] 快照
/// 恢复旧线索；[baseline] 里能命中新夹（含 `(1)` 后缀回退）的行不再恢复。
Map<String, VeneraCoveredItem> mergeVeneraManualCoverageIndex({
  required Map<String, VeneraCoveredItem> manualIndex,
  VeneraManualClueSnapshot? baseline,
}) {
  final merged = <String, VeneraCoveredItem>{...manualIndex};
  if (baseline == null) return merged;
  for (final row in baseline.rows) {
    final directoryName = row.directoryName.trim();
    if (directoryName.isEmpty) continue;
    if (matchVeneraDirectory(directoryName, manualIndex) != null) continue;
    merged.putIfAbsent(
      directoryName,
      () => VeneraCoveredItem(
        sourceKey: '',
        comicId: row.target,
        title: directoryName,
        favoriteFolder: row.folder,
        favoriteTarget: row.target,
        favoriteType: row.type,
        origin: veneraCoverageOriginFolder,
      ),
    );
  }
  return merged;
}
