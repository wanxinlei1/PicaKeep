// venera 下载目录的「覆盖」判定索引（纯内存计算，不碰文件系统、不碰数据库）。
//
// 判定链路：
//   venera 条目标题 →（先截断、再 sanitize）→ 磁盘目录名 → 建索引 → 目录名查表
//
// 「覆盖」指 venera 下载根下的一个作品目录，能在导入包里找到对应条目，因此
// 落库时可以带上真实的 sourceKey 与 comicId，而不是被当成来源未知的普通目录。
//
// 只做精确匹配 + 剥重名后缀，**不做前缀 / 模糊匹配**：误配比不配更糟 —— 用户
// 会在已下载页看到来源错误的条目。
//
// 本文件不做任何 IO，也不写库，便于单独验证目录名归一化与匹配规则。

import 'package:picakeep/foundation/user_data_transfer_venera.dart';

/// [VeneraCoveredItem.origin] 的取值：命中的是收藏夹条目。
const String veneraCoverageOriginFolder = 'folder';

/// [VeneraCoveredItem.origin] 的取值：命中的是阅读历史。
const String veneraCoverageOriginHistory = 'history';

/// [VeneraCoveredItem.origin] 的取值：命中的是图片收藏。
const String veneraCoverageOriginImageFavorite = 'imageFavorite';

/// 一个「已覆盖」条目的判定结果。
class VeneraCoveredItem {
  /// 本仓口径的来源 key（`jm` / `picacg` / `custom_hitomi` 等），
  /// 取自 [VeneraTypeMapping.sourceKey]。
  ///
  /// 可能是内置源（`jm`），也可能是 `custom_<key>`：后者在本仓没有内置
  /// 解析器，但把 key 保留在下载记录里仍能让用户看清来源。
  final String sourceKey;

  /// 源侧作品 id（venera 的 `target` / `id`），落进下载记录的 `comicId`。
  final String comicId;

  /// 原始标题（未 sanitize）：落库仍用人类可读的标题，不用磁盘目录名。
  final String title;

  /// ── 以下为匹配队列（89 §14.3.6）新增的可选线索，默认 null / 空 ──
  ///
  /// 命中的收藏夹名（与导入口径一致：trim 后）；历史 / 图片收藏命中为 null。
  ///
  /// 只有收藏夹来源才具备「写回本地收藏夹」的定位信息（夹名 + target + type），
  /// 匹配成功后靠它把详情元数据写回那一条收藏。
  final String? favoriteFolder;

  /// `VeneraFavoriteItem.id`（导入后 `FavoriteItem.target` 的**原值**）。
  ///
  /// 注意它不是统一详情口径的 canonical target：`updateComicInfo` 按导入时
  /// 写入的 `(target, type)` 定位，所以必须保留原 id。
  final String? favoriteTarget;

  /// 命中条目的本仓 `FavoriteType.key`（`mapVeneraFavoriteType(...).type`）。
  final int? favoriteType;

  /// 收藏夹里的作者（预留展示 / 离线写回，本轮不消费）。
  final String? author;

  /// 收藏夹里的标签（同上；默认空列表，避免调用方判 null）。
  final List<String> tags;

  /// 收藏夹里的封面路径（`VeneraFavoriteItem.coverPath`；Venera 原值可能是 URL 或本地路径）。
  final String? coverPath;

  /// 命中来源：`folder` / `history` / `imageFavorite`（诊断与线索判断用）。
  final String? origin;

  const VeneraCoveredItem({
    required this.sourceKey,
    required this.comicId,
    required this.title,
    this.favoriteFolder,
    this.favoriteTarget,
    this.favoriteType,
    this.author,
    this.tags = const <String>[],
    this.coverPath,
    this.origin,
  });

  /// 是否带齐了「可写回本地收藏夹」的全部定位信息。
  bool get hasFavoriteClue =>
      (favoriteFolder?.trim().isNotEmpty ?? false) &&
      (favoriteTarget?.trim().isNotEmpty ?? false) &&
      favoriteType != null;
}

/// venera 下载目录名的长度上限（`comicDirectoryMaxLength`）。
///
/// 来源 venera `lib/foundation/local.dart:488-499`。
const int veneraComicDirectoryMaxLength = 80;

/// 单段文件名的兜底上限（防御性）。
///
/// 按 [veneraComicDirectoryMaxLength] 先截断的规则，这里的长度永远到不了；
/// 保留它只为将来放宽 80 字符上限时兜底。
const int _maxDirectoryNameLength = 255;

/// venera 对非法字符的替换目标是**空格**，不是下划线。
///
/// ⚠️ 不要照抄本仓 `online_download_manager.dart` 的 `_safeName`：那里把非法
/// 字符换成 `_`。规则一旦抄错，venera 磁盘上的真实目录名就对不上，覆盖判定
/// 会全部落空。来源 venera `lib/utils/io.dart:134-161`。
const String _invalidCharReplacement = ' ';

/// 非法字符集合：Windows 保留字符 + 两条路径分隔符，与 venera 一致。
final RegExp _invalidDirectoryChars = RegExp(r'[<>:"/\\|?*]');

/// 目录名末尾的重名后缀，如 `(1)`、`(12)`。
final RegExp _duplicateSuffixPattern = RegExp(r'\(\d+\)$');

/// 把 venera 的标题转成它在磁盘上的目录名。
///
/// **必须先截断再 sanitize，顺序不能反**：截断在后的话，非法字符替换出的
/// 空格会让长标题在截断点之前就被撑开，与 venera 落盘的名字错位，长标题
/// 就永远匹配不上磁盘目录。
///
/// 规则（与 venera 一致）：
/// 1. 长度超过 [veneraComicDirectoryMaxLength] 时先截断；
/// 2. 循环去掉结尾的 `.`（Windows 不允许目录名以点结尾），但不会删成空串；
/// 3. 非法字符全部替换成空格；
/// 4. `trim()`；
/// 5. 结果为空 → `untitled`；
/// 6. 255 字符兜底（第 1 步已限到 80，正常不会触发）。
String veneraDirectoryName(String rawTitle) {
  // 1. 先截断。
  var name = rawTitle.length > veneraComicDirectoryMaxLength
      ? rawTitle.substring(0, veneraComicDirectoryMaxLength)
      : rawTitle;

  // 2. 去掉结尾的点；至少留一个字符，避免整串都是点时把名字删成空串。
  while (name.length > 1 && name.endsWith('.')) {
    name = name.substring(0, name.length - 1);
  }

  // 3. 非法字符 → 空格。
  name = name.replaceAll(_invalidDirectoryChars, _invalidCharReplacement);

  // 4. 去掉替换产生的首尾空白。
  name = name.trim();

  // 5. 空标题兜底（venera 对空标题落盘的也是这个名字）。
  if (name.isEmpty) return 'untitled';

  // 6. 兜底上限；截断可能重新制造尾部空白，再清一次。
  if (name.length > _maxDirectoryNameLength) {
    name = name.substring(0, _maxDirectoryNameLength).trim();
  }
  return name;
}

/// 用导入包内的收藏 / 历史 / 图片收藏构建「目录名 → 覆盖项」索引。
///
/// 顺序与 `putIfAbsent` 一起保证**先到先得**：收藏夹里的条目信息最完整
/// （含作者、标签、封面路径），因此优先于历史与图片收藏。
///
/// 无法识别来源的条目（[VeneraTypeMapping.type] 为 null）直接跳过：没有
/// 来源信息的目录宁可显示为「未覆盖」，也不要猜一个来源出来。
Map<String, VeneraCoveredItem> buildVeneraCoverageIndex(
  VeneraPackage package,
) {
  final index = <String, VeneraCoveredItem>{};

  // 1. 收藏夹：信息最完整，优先占位；同时带上写回收藏夹所需的线索（夹名 /
  //    target / type）与作者、标签、封面（89 §14.3.6）。
  for (final folder in package.folders) {
    // 与 `VeneraImportService._importFavorites` 的夹名口径一致：trim 后的名字
    // 才是导入到本仓的夹名，`updateComicInfo` 也要用这个名字定位。
    final folderName = folder.name.trim();
    for (final item in folder.items) {
      final mapping = mapVeneraFavoriteType(item.type, package.sourceKeys);
      final sourceKey = mapping.sourceKey;
      if (mapping.type == null || sourceKey == null) continue;
      _putCoverage(
        index,
        item.name,
        sourceKey,
        item.id,
        favoriteFolder: folderName.isEmpty ? null : folderName,
        favoriteTarget: item.id,
        favoriteType: mapping.type,
        author: item.author,
        tags: item.tags,
        coverPath: item.coverPath,
        origin: veneraCoverageOriginFolder,
      );
    }
  }

  // 2. 阅读历史：只补收藏夹没有覆盖到的目录。
  //
  // ⚠️ 历史侧 `type == 0` 有歧义（venera 的本地漫画 `ComicType.local` 也是 0）。
  // [VeneraPackage] 这一层看不到 `cover` 字段，无法区分；这里按「在 venera 里
  // 读过它」认定覆盖 —— 只用于给下载目录打来源标签，不会反过来写历史。
  for (final row in package.histories) {
    final mapping = mapVeneraHistoryType(row.type, package.sourceKeys);
    final sourceKey = mapping.sourceKey;
    if (mapping.type == null || sourceKey == null) continue;
    _putCoverage(
      index,
      row.title,
      sourceKey,
      row.id,
      origin: veneraCoverageOriginHistory,
    );
  }

  // 3. 图片收藏：表里只有字符串 `source_key`，没有 type 列。venera 的 type
  //    语义是 `key.hashCode`，按同一规则反查，让映射走 hashCode 分支。
  for (final row in package.imageFavorites) {
    // 空 source_key 的 hashCode 是 0，会命中旧版枚举（picacg），属于误配；
    // 这种行本身也没有来源信息，直接排除。
    if (row.sourceKey.trim().isEmpty) continue;
    final mapping = mapVeneraHistoryType(
      row.sourceKey.hashCode,
      package.sourceKeys,
    );
    // 反查不到时用原始字符串兜底：它仍是可展示的来源名。
    _putCoverage(
      index,
      row.title,
      mapping.sourceKey ?? row.sourceKey,
      row.id,
      origin: veneraCoverageOriginImageFavorite,
    );
  }

  return index;
}

/// 判定某个目录名是否覆盖。
///
/// 两级匹配：
/// 1. 精确查表；
/// 2. 剥掉末尾重名后缀（`xxx(1)`）后再查一次。
///
/// **不做前缀 / 模糊匹配**（理由见文件头）。
/// 返回命中的覆盖项；null = 未覆盖。
VeneraCoveredItem? matchVeneraDirectory(
  String directoryName,
  Map<String, VeneraCoveredItem> index,
) {
  final exact = index[directoryName];
  if (exact != null) return exact;

  final suffix = _duplicateSuffixPattern.firstMatch(directoryName);
  if (suffix == null) return null;

  // 重名目录在不同平台上可能写成 `xxx(1)` 或 `xxx (1)`（带空格），
  // 剥掉后缀后统一去尾部空白再查。
  final base = directoryName.substring(0, suffix.start).trimRight();
  if (base.isEmpty) return null;
  return index[base];
}

/// 把一条条目的标题归一成目录名后写进索引；同名只保留先到的（见函数文档）。
void _putCoverage(
  Map<String, VeneraCoveredItem> index,
  String title,
  String sourceKey,
  String comicId, {
  String? favoriteFolder,
  String? favoriteTarget,
  int? favoriteType,
  String? author,
  List<String> tags = const <String>[],
  String? coverPath,
  String? origin,
}) {
  index.putIfAbsent(
    veneraDirectoryName(title),
    () => VeneraCoveredItem(
      sourceKey: sourceKey,
      comicId: comicId,
      title: title,
      favoriteFolder: favoriteFolder,
      favoriteTarget: favoriteTarget,
      favoriteType: favoriteType,
      author: author,
      tags: tags,
      coverPath: coverPath,
      origin: origin,
    ),
  );
}
