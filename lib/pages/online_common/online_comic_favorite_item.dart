import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/base_comic.dart';

/// 「在线条目 → 本地收藏」的构造结果：成功带 [item]，失败带可读 [reason]。
class OnlineFavoriteItemBuild {
  const OnlineFavoriteItemBuild.ready(FavoriteItem this.item) : reason = null;
  const OnlineFavoriteItemBuild.unsupported(String this.reason) : item = null;

  final FavoriteItem? item;
  final String? reason;

  bool get isReady => item != null;
}

/// 在线来源 key → 本地收藏类型；不支持（声明式/未知）返回 null。
///
/// 三条口径（与 `js_comic_page.dart` 的 `_favoriteItem` 同源，不可各写一份）：
/// - 内置 6 源按 [FavoriteType] 真枚举；
/// - JS 源（`custom_js_<key>`）用**原始** `source.key.hashCode`：大小写由源作者定，
///   任何 `toLowerCase()` 后的哈希都会与详情页写入的 type 不一致，打开/下载候选
///   反查不到来源；
/// - 声明式（`custom_*` 非 JS）与未知源返回 null —— 不猜来源、不回落到 picacg。
FavoriteType? onlineFavoriteTypeForSource(String sourceKey) {
  switch (sourceKey.toLowerCase()) {
    case 'picacg':
      return FavoriteType.picacg;
    case 'ehentai':
      return FavoriteType.ehentai;
    case 'jm':
      return FavoriteType.jm;
    case 'nhentai':
      return FavoriteType.nhentai;
    case 'komiic':
      return FavoriteType.komiic;
    case 'pixiv':
      return FavoriteType.pixiv;
  }
  if (isJsSourceKey(sourceKey)) return FavoriteType(sourceKey.hashCode);
  return null;
}

/// 统一构造：在线搜索 / 网络收藏 / 批量转存 / 单条转存共用，**不得另写第二份**。
///
/// 目标形态（消费侧：本地收藏打开 `resolveOpenTarget`、已收藏徽标、下载候选）：
/// - JS 必须写宿主包装 `js:custom_js_<key>:<id>`（[JsComicIdentity.target]），
///   与 `js_comic_page.dart` 的 `_favoriteItem` 一致；只用原始 sourceKey 哈希；
/// - 内置 6 源 target 保持 `comic.id.trim()` 原样（EH 是完整画廊链接，其余是作品 id）。
///
/// 只做纯构造：无 IO、无 BuildContext、无状态。作者沿用既有单条转存口径
/// （`resolveSourceAuthors(source, flatTags: comic.tags, fallbackAuthor: comic.subTitle)`），
/// 不拉详情。不支持来源或空作品 id 返回 [OnlineFavoriteItemBuild.unsupported]。
OnlineFavoriteItemBuild buildOnlineFavoriteItem({
  required ComicSource source,
  required BaseComic comic,
}) {
  final type = onlineFavoriteTypeForSource(source.key);
  if (type == null) {
    return const OnlineFavoriteItemBuild.unsupported('该来源暂不支持收藏到本地');
  }
  final rawId = comic.id.trim();
  if (rawId.isEmpty) {
    return const OnlineFavoriteItemBuild.unsupported('作品缺少可用的收藏标识');
  }
  final target = isJsSourceKey(source.key)
      ? JsComicIdentity(source.key, rawId).target
      : rawId;
  return OnlineFavoriteItemBuild.ready(FavoriteItem(
    target: target,
    name: comic.title,
    coverPath: comic.cover,
    author: resolveSourceAuthors(
      source: source.key,
      flatTags: comic.tags,
      fallbackAuthor: comic.subTitle,
    ).join(', '),
    type: type,
    tags: comic.tags,
  ));
}

/// 批量构造：按 `(type.key, target)` 去重（保留首次出现），并汇总每条不能写
/// 的跳过原因；调用方负责把「快照缺失」等其它原因并入。
///
/// 返回 record；`items` 只含可写入条目，`skipReasons` 为空表示全部可写。
/// `skipReasons` 可能含同文案多条，展示方用 `.toSet()` 合并文案、用长度计条数。
({List<FavoriteItem> items, List<String> skipReasons}) buildOnlineFavoriteItems({
  required ComicSource source,
  required Iterable<BaseComic> comics,
}) {
  final items = <FavoriteItem>[];
  final seen = <(int, String)>{};
  final skipReasons = <String>[];
  for (final comic in comics) {
    final build = buildOnlineFavoriteItem(source: source, comic: comic);
    final item = build.item;
    if (item == null) {
      skipReasons.add(build.reason ?? '该条目暂不支持收藏到本地');
      continue;
    }
    if (seen.add((item.type.key, item.target))) items.add(item);
  }
  return (items: items, skipReasons: skipReasons);
}
