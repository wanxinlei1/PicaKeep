// venera 口径 → 本应用统一下载身份的纯函数（89 §15.3 / §15.10 T1）。
//
// 为什么需要：§14 的暂存库把 venera 目录登记成「另类条目」——id 为
// `venera_<sha1>`、sourceKey 是旧口径 `custom_<key>`、tags 恒空——下游按
// sourceKey / DownloadType 分流时全部掉进 other 分支（§15.1）。§15 的做法是
// 导入时把有线索的目录直接归一为与本应用原生下载**同形**的条目：同一个
// download id、同一个 sourceKey，已下载页 / 在线详情 / 更新信息 / 收藏才能
// 按原生规则识别它们（§15.4）。
//
// 本文件只做纯字符串规则（不读库、不看文件、不查源是否已安装）；规则逐源对照
// 本应用原生下载 id 的生成处，避免两套口径分叉：
// - JS 源：`JsComicIdentity(prefixedSourceKey, comicId).downloadId`
//   （`OnlineDownloadManager.jsDownloadId`，`online_download_manager.dart:1991`）
// - nhentai / jm / pixiv / komiic：在线下载任务的 `前缀 + 数字 id`
//   （`online_download_manager.dart:267-295`）
// - ehentai：`getGalleryId(link)`（无前缀，与 `DownloadedGallery.id` 同形）
// - picacg：裸 `comicId`（原生 `_comic!.id`）
//
// 本应用没有内置下载实现的源（hitomi / htManga / 未知串等）→ null（不归一，
// 保留 `venera_` 行继续走匹配，见 §15.4）。
//
// ⚠️ `comicId` 含 `/` / `\` / 空白的约定：内置源的作品 id 是单个标识符，出现
// 这些字符说明它不是可用的 id（例如误把整条链接当 id），一律 null —— 两个
// 例外：
// - ehentai：链接形态是合法输入，由 `getGalleryId` 转成 `gid-token` 后再校验；
// - JS 源：`JsComicIdentity` 明文允许完整 URL 作为作品 id，原生 `jsDownloadId`
//   也原样哈希；若在这里拒绝 `/` 会与原生下载 id 分叉。

import 'package:picakeep/foundation/favorite_source_id.dart'
    show extractJmNumericId, extractNhentaiNumericId, extractPixivNumericId;
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';

/// 本应用有原生下载实现的内置源（统一 sourceKey 为小写）。
const Set<String> _unifiedBuiltInSourceKeys = <String>{
  'picacg',
  'jm',
  'ehentai',
  'nhentai',
  'pixiv',
  'komiic',
};

const String _jsSourceKeyPrefix = 'custom_js_';
const String _legacyCustomSourceKeyPrefix = 'custom_';

/// 作品 id 里的非法字符：路径分隔符与空白（trim 后内部仍可能出现）。
final RegExp _unsafePlainIdChars = RegExp(r'[/\\\s]');

/// E-Hentai 画廊 id 的统一形态（`<gid>-<token>`，与 `DownloadedGallery` 的
/// 识别规则 `^\d+-[a-z0-9]+$` 一致）。
final RegExp _ehentaiGalleryIdPattern = RegExp(r'^\d+-[a-z0-9]+$');

/// 把 venera 口径的 sourceKey 归一为本应用下载记录使用的统一 sourceKey。
///
/// 规则（89 §15.3）：
/// 1. 内置 6 源（大小写不敏感）→ 小写常量；
/// 2. `custom_js_<jsKey>`（统一口径）→ 原样，保留 jsKey 大小写；
/// 3. `custom_<jsKey>`（venera 旧口径）→ `custom_js_<jsKey>`，保留大小写；
/// 4. 其它 / 空 → null（不归一）。
///
/// 不处理 `custom_<key>_2`（类型哈希碰撞回退形态）：本函数是纯函数、没有
/// 「哪个 JS 源已安装」的信息，无法区分它表示「源 key 本身以 `_2` 结尾」还是
/// 「碰撞回退」；猜任何一种都会把部分源归错。这类线索由匹配链路的
/// `resolveVeneraDetailSourceKey`（带已安装检查）裁决；此处按字面拼装，
/// 保持纯函数、不依赖运行时状态。
String? unifiedSourceKeyForVeneraSourceKey(String sourceKey) {
  final trimmed = sourceKey.trim();
  if (trimmed.isEmpty) return null;

  final lower = trimmed.toLowerCase();
  if (_unifiedBuiltInSourceKeys.contains(lower)) return lower;

  if (trimmed.startsWith(_jsSourceKeyPrefix)) {
    final jsKey = trimmed.substring(_jsSourceKeyPrefix.length);
    return jsKey.isEmpty ? null : trimmed;
  }

  if (trimmed.startsWith(_legacyCustomSourceKeyPrefix)) {
    final jsKey = trimmed.substring(_legacyCustomSourceKeyPrefix.length);
    return jsKey.isEmpty ? null : '$_jsSourceKeyPrefix$jsKey';
  }

  return null;
}

/// 把 venera 口径的 `(sourceKey, comicId)` 映射为本应用统一 download id。
///
/// 返回 null 表示「不满足归一条件」（未知源 / 空 id / 非法 id / 源无原生下载
/// 实现），调用方应保留 `venera_<sha1>` 行（§15.4）。返回的 id 与本应用原生
/// 下载 id 同形：
/// - JS 源：`js_<sha256('custom_js_<jsKey>:<comicId>')>`；
/// - nhentai / jm / pixiv / komiic：`<源前缀><纯数字 id>`（历史前缀形态
///   `jm123` / `nhentai123` / `pixiv123` 与裸数字等价，复用详情链路的提取器）；
/// - ehentai：`<gid>-<token>`（输入可为画廊链接或 `gid-token`）；
/// - picacg：`<comicId>`。
///
/// ⚠️ JS 源与 ehentai 的 `/` 例外见文件头注释；其余源含 `/` / `\` / 空白 → null。
String? unifiedDownloadIdFor(String sourceKey, String comicId) {
  final unifiedSourceKey = unifiedSourceKeyForVeneraSourceKey(sourceKey);
  if (unifiedSourceKey == null) return null;

  final rawId = comicId.trim();
  if (rawId.isEmpty) return null;

  // JS 源：comicId 可任意（含完整 URL、冒号等），原样参与哈希以对齐
  // `OnlineDownloadManager.jsDownloadId`；空串已在上面拒绝。
  if (unifiedSourceKey.startsWith(_jsSourceKeyPrefix)) {
    return JsComicIdentity(unifiedSourceKey, rawId).downloadId;
  }

  switch (unifiedSourceKey) {
    case 'jm':
      return _withNumericId(rawId, 'jm', extractJmNumericId);
    case 'nhentai':
      return _withNumericId(rawId, 'nhentai', extractNhentaiNumericId);
    case 'pixiv':
      return _withNumericId(rawId, 'pixiv', extractPixivNumericId);
    case 'komiic':
      final id = _plainComicId(rawId);
      return id == null ? null : 'komiic$id';
    case 'picacg':
      return _plainComicId(rawId);
    case 'ehentai':
      // getGalleryId 对不认识的输入原样返回；再校验成 gallery id 形态，
      // 防止把带 `/` 的链接或任意字符串当成统一 id。
      final galleryId = getGalleryId(rawId).trim();
      return _ehentaiGalleryIdPattern.hasMatch(galleryId) ? galleryId : null;
  }
  return null;
}

/// 数字型源（jm / nhentai / pixiv）：先挡路径分隔符与空白，再复用详情链路
/// 的数字提取器，拼成 `<prefix><数字>`；非法返回 null。
String? _withNumericId(
  String rawId,
  String prefix,
  String? Function(String) extractNumeric,
) {
  if (_unsafePlainIdChars.hasMatch(rawId)) return null;
  final numeric = extractNumeric(rawId);
  return numeric == null ? null : '$prefix$numeric';
}

/// 裸 id 源（picacg / komiic）：只做合法性校验后原样返回。
String? _plainComicId(String rawId) =>
    _unsafePlainIdChars.hasMatch(rawId) ? null : rawId;
