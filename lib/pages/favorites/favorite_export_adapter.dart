import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/download_export/download_export_core.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/download_export/download_export_sources.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/network/base_comic.dart';

// ============================================================
// 收藏条目 → DownloadExportRequest 适配层
// ============================================================
//
// 为什么放在 `pages/favorites/` 而不是 `foundation/download_export/`：
// 导出核心是通用能力（下载页 / 本地详情页共用），若让它 import
// `foundation/local_favorites.dart` / `foundation/local_library.dart`，会把
// sqlite 与收藏库依赖灌进导出模块，形成 foundation 内部的反向依赖。适配层只
// 做「收藏数据 → 导出请求」的翻译，属于页面层对两个 foundation 模块的组合，
// 放在这里符合 `pages → foundation` 的允许方向（20 号调研 §6.5.1 推荐方案 A）。
//
// 两个入口函数的共同契约（27 号审查 S4）：
// 1. **不碰公共契约**：不改 `DownloadedItem` 的字段/构造/序列化，不改
//    `DownloadExportRequestFactory.fromItem` 的签名；命中已下载条目时只读复用。
// 2. 命中查询 `LocalLibraryManager().findCachedByCandidates(...)` 是**同步**方法，
//    调用处不要 `await`（它只查内存索引）；查询失败按「未命中」降级。
// 3. ID 口径差异（本轮接受、不做按源归一）：EH 收藏的 `target` / `BaseComic.id`
//    是完整链接，Hitomi 本地收藏的 `target` 同样可能是完整链接，因此清单「ID」
//    列会输出 URL；而已下载页 EH 的 ID 是 `123-abc` 这种下载 id 口径。清单 ID 列
//    供人读取/检索，完整链接可直接打开，归一成下载 id 需逐源逆推（且 Hitomi 无
//    网络层），属新增风险，若用户要求与已下载页一致再另开计划。

/// 把本地收藏条目转换成导出请求（清单用，不含内容源）。
///
/// 每条走两种路径：
/// 1. **命中已下载条目**：用 [FavoriteItem.candidateDownloadIds] 查本地库，
///    命中则复用 [DownloadExportRequestFactory.fromItem]（字段最全，含章节、
///    大小、真实下载时间、本地路径）；
/// 2. **未命中 / 本地库不可用（默认路径）**：只用收藏元数据手工构造
///    [DownloadExportDescriptor]，内容源固定 [DownloadExportUnsupportedSource]
///    ——收藏条目本身没有本地内容，本轮只做清单（TXT），不做含内容 ZIP。
///
/// 为什么不把 [FavoriteItem.time] 映射成「下载时间」：它是**收藏时间**
/// （`getCurTime()` 形态），而清单的「下载时间」语义是「这条内容何时被下载」。
/// 把收藏时间填进去属于语义错位，会静默误导用户；只在路径 1 命中已下载条目时
/// 由现有工厂填真实下载时间，路径 2 留空（清单输出「无」）。
///
/// [translateTag] 不传时按原样输出翻译后标签（恒等翻译）；调用方（C4）应传
/// `lib/pages/favorites/local_favorites.dart` 的 `translateFavoriteTag`。
/// 空集合直接返回 `const []`，调用方据此不推导出页。
Future<List<DownloadExportRequest>> buildLocalFavoriteExportRequests(
  Iterable<FavoriteItem> items, {
  DownloadExportTagTranslator? translateTag,
}) async {
  if (items.isEmpty) return const <DownloadExportRequest>[];
  final translator = translateTag ?? _identityTag;
  final result = <DownloadExportRequest>[];
  for (final item in items) {
    final matched = _findCachedComic(item);
    if (matched != null) {
      result.add(
        await DownloadExportRequestFactory.fromItem(
          matched,
          translateTag: translateTag,
        ),
      );
      continue;
    }
    result.add(_buildLocalFallbackRequest(item, translator));
  }
  return result;
}

/// 把网络收藏条目转换成导出请求（清单用，一律无内容源）。
///
/// 字段口径与网络收藏页卡片一致：作者用 [resolveSourceAuthors]（EH 需要从
/// `comic.tags` 的 `artist:` 命名空间取作者，不能拿 `subTitle` 冒充）；来源名取
/// 收藏夹标题（`favoriteData.title`），收藏夹本身没有标题时回落到源名。
///
/// 明确留空：`coverPath`（`comic.cover` 是 URL，填进「封面路径」会把 URL 当成本地
/// 路径、且该字段属敏感字段）、`localPath`、`sizeBytes`、`downloadTime`、
/// `sourceTime`、`chapters`、`pageCount` —— 网络收藏列表模型没有这些本地语义；
/// 补全属 P2（A5/A6），本轮明确不做。
///
/// 内容源一律 [DownloadExportUnsupportedSource]：收藏条目没有可导出的本地内容，
/// 本轮只做清单。ID 列对 EH 会输出完整链接（口径差异见文件头第 3 条）。
Future<List<DownloadExportRequest>> buildNetworkFavoriteExportRequests({
  required ComicSource source,
  required Iterable<BaseComic> comics,
  DownloadExportTagTranslator? translateTag,
}) async {
  if (comics.isEmpty) return const <DownloadExportRequest>[];
  final translator = translateTag ?? _identityTag;
  final favoriteTitle = source.favoriteData?.title ?? source.name;
  final result = <DownloadExportRequest>[];
  for (final comic in comics) {
    final descriptor = DownloadExportDescriptor(
      title: comic.title,
      author: resolveSourceAuthors(
        source: source.key,
        flatTags: comic.tags,
        fallbackAuthor: comic.subTitle,
      ),
      id: comic.id,
      // EH 的 `BaseComic.id` 就是完整链接；非链接 id 不填「链接」列。
      link: _httpLinkOrEmpty(comic.id),
      source: favoriteTitle,
      rawTags: comic.tags,
      translatedTags: comic.tags.map(translator),
      sourceKind: DownloadExportSourceKind.other,
    );
    result.add(
      DownloadExportRequest(
        descriptor: descriptor,
        source: const DownloadExportUnsupportedSource(
          '收藏条目没有可导出的本地内容',
        ),
      ),
    );
  }
  return result;
}

/// 用收藏元数据构造降级导出请求（路径 2）。
///
/// 字段映射：`name/author/target/tags/coverPath/type` 全部来自 [FavoriteItem]；
/// `author` 在收藏库里是逗号拼接文本，这里按项目既有口径 [splitAuthorNames]
/// 拆回列表，保证导出层拿到的结构与已下载条目的 `author` 一致。
DownloadExportRequest _buildLocalFallbackRequest(
  FavoriteItem item,
  DownloadExportTagTranslator translator,
) {
  final rawTags = item.tags;
  final descriptor = DownloadExportDescriptor(
    title: item.name,
    author: splitAuthorNames(item.author),
    id: item.target,
    // 只有 target 本身是 http(s) 链接（如 EH）才填「链接」列。
    link: _httpLinkOrEmpty(item.target),
    source: item.type.name,
    rawTags: rawTags,
    translatedTags: rawTags.map(translator),
    // 只有确实像本地文件路径的封面才填；URL 一律留空（见 [_localPathOrEmpty]）。
    coverPath: _localPathOrEmpty(item.coverPath),
    sourceKind: DownloadExportSourceKind.other,
    // downloadTime 刻意不传：FavoriteItem.time 是收藏时间，不是下载时间。
  );
  return DownloadExportRequest(
    descriptor: descriptor,
    source: const DownloadExportUnsupportedSource(
      '收藏条目没有可导出的本地内容',
    ),
  );
}

/// 查询本地已下载条目；任何异常都按「未命中」处理。
///
/// `findCachedByCandidates` 只读内存索引，但其中会触碰封面身份库
/// （`cover_local_owners.dart` 打开 sqlite / 建目录）。本地库从未初始化、或
/// 测试环境没有完整应用路径时可能抛异常——这类环境问题不应让整份清单导出
/// 失败，降级到「只用收藏元数据」即可，输出仍完整可用（字段缺失显示「无」）。
LocalLibraryComicItem? _findCachedComic(FavoriteItem item) {
  try {
    return LocalLibraryManager().findCachedByCandidates(
      item.candidateDownloadIds(),
    );
  } catch (_) {
    return null;
  }
}

/// 收藏 target → 「链接」列：非空且是 http(s) URL 才返回，否则空串。
String _httpLinkOrEmpty(String? value) {
  final normalized = value?.trim() ?? '';
  if (normalized.isEmpty) return '';
  final uri = Uri.tryParse(normalized);
  if (uri == null || !uri.hasAuthority) return '';
  if (uri.scheme != 'http' && uri.scheme != 'https') return '';
  return normalized;
}

/// 收藏封面路径 → 「封面路径」列：只有「像本地文件路径」的值才保留。
///
/// 网络收藏写入的 `coverPath` 是封面 URL（`network_favorites_page.dart` 里
/// `coverPath: comic.cover`），URL 填进「封面路径」会让用户误以为那是本地文件，
/// 而该列本身又属于敏感字段（`DownloadExportField.isSensitive`），所以：
/// http(s) URL 一律置空；`file://` 转成本地路径；带其它 scheme 的 URI
/// （`content:` / `data:` 等）同样不是文件路径、置空；裸文件名因为更可能是缓存
/// 键而非可定位文件，也置空。Windows 盘符形态要在 scheme 判断之前识别
/// （`Uri` 会把 `C:` 解析成 scheme）。
String _localPathOrEmpty(String? value) {
  final normalized = value?.trim() ?? '';
  if (normalized.isEmpty) return '';
  final lower = normalized.toLowerCase();
  if (lower.startsWith('http://') || lower.startsWith('https://')) return '';
  if (lower.startsWith('file://')) {
    try {
      return Uri.parse(normalized).toFilePath().trim();
    } catch (_) {
      return '';
    }
  }
  if (RegExp(r'^[A-Za-z]:[\\/]').hasMatch(normalized)) return normalized;
  final uri = Uri.tryParse(normalized);
  if (uri != null && uri.hasScheme) return '';
  if (normalized.contains('/') || normalized.contains('\\')) {
    return normalized;
  }
  return '';
}

String _identityTag(String tag) => tag;