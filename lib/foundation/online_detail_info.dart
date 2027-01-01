/// 在线作品「统一详情获取能力」：完整详情模型 / 取数入口 / 兼容投影 / 缓存 / 逐源映射。
///
/// 122 号计划（T1–T4）把 120 §13 的「详情全信息」升级为统一详情能力：
/// - 完整模型与结果类型在 `online_comic_detail.dart`（纯数据类型，**不** import 本文件）；
/// - 本文件是唯一入口：`fetchOnlineComicDetail`（失败分类 / 完整 + partial 缓存 /
///   单飞 / 超时 / `useCache` / `writeCache` / `includeRawDetail`）与 7 源完整映射
///   `onlineComicDetailFromXxx`；
/// - 120 的 `OnlineDetailInfo` / `fetchOnlineDetailInfo` / `peekOnlineDetailInfo` /
///   `putOnlineDetailInfo` / `onlineDetailInfoFromXxx` 签名与语义保持不变，是本文件的
///   兼容投影（122 §4.3 / §4.4）。
///
/// 缓存契约（122 §4.3；在 120 §13.6.1 上扩展）：
/// - 同一张进程内 LRU 缓存（TTL 5 分钟、容量 128；命中移为新近、超容量淘汰最久未用）；
///   条目分两级：
///   - `complete: true`：完整详情（`fetchOnlineComicDetail` / `putOnlineComicDetail` 写），
///     `detail` 是完整 `OnlineComicDetail`，`info` 由它投影（只算一次）；
///   - `complete: false`：partial（`putOnlineDetailInfo` 写，120 的 Info 缓存），
///     `detail` 只填 Info 能表达的字段（`peekOnlineComicDetail(requireComplete:false)`
///     可读；默认 `requireComplete: true` 不命中 partial）。
/// - 同一个 key：complete 覆盖 partial；partial 不覆盖**有效** complete（返回 false）；
///   过期条目按 TTL 视为不存在（过期 complete 不阻挡新写入）。
/// - `entry.info` 始终保存**原始 `OnlineDetailInfo` 实例**：120 的 19 处 `identical`
///   断言依赖 `fetchOnlineDetailInfo` / `peekOnlineDetailInfo` 命中时返回 `entry.info`
///   原实例（不是 `toOnlineDetailInfo()` 新建）。
/// - 读：`requireComplete: true` 时 partial 视为未命中（**不移动 LRU、不动条目**）；
///   `requireComplete: false` 时两级都命中并移为新近。
/// - 失败不写、不清旧缓存；成功但 `tags` 为空 → 返回详情但不写缓存（120 语义）。
///
/// 单飞：`_onlineComicDetailInFlight`（完整入口；仅 `useCache && !includeRawDetail`
/// 参与）与 `_legacyInfoInFlight`（120 legacy 路径：`fetchOnlineDetailInfo` 传了
/// `infoFetcher` 时）。`useCache: false` 与 `includeRawDetail: true` 都绕过单飞；
/// `includeRawDetail: true` 也不读完整缓存，直接新取，只把 raw 随本次返回（不入缓存）。
///
/// 依赖方向：本文件 import `online_comic_detail.dart`（模型）与各源网络/模型；
/// `online_detail_tags.dart` import + re-export 本文件（原调用方 import 不变）。
/// 本文件不 import `online_detail_tags.dart`。
library;

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/models.dart' show JsComicDetail;
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/favorite_source_id.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';

// 新模型 / 结果类型 / 取数器类型随本文件一起导出：调用方（resolver 等）只 import
// 本文件即可拿到 `putOnlineComicDetail` 与完整映射所需的全部符号。
export 'package:picakeep/foundation/online_comic_detail.dart';

/// 一条在线作品的「详情全信息」——收藏写回与「更新信息」所需字段。
///
/// `tags` 是详情全量口径（120 拍板；EH 裸值 / NH 全桶 / 其它原样，不 sanitize）；
/// `tags` **可为空**（详情请求成功但无标签）：空 tags 的 DTO 照常返回、只是不入缓存。
///
/// 不可变值对象：`tags` 由映射函数 / 调用方保证不被事后修改（入缓存后会被共享）。
class OnlineDetailInfo {
  const OnlineDetailInfo({
    required this.sourceKey,
    required this.target,
    required this.tags,
    required this.fetchedAt,
    this.title,
    this.author,
    this.coverPath,
    this.uploader,
    this.subTitle,
  });

  /// 内置源固定源常量（`'picacg'` 等）；JS 源为 `sourceKey.trim()` 原样（保留 jsKey 大小写）。
  final String sourceKey;

  /// [onlineDetailCanonicalTarget] 规范化后的 target（不含 sourceKey）；规范化失败为 `''`。
  final String target;

  /// 详情全量 tags（不 sanitize；可为空）。
  final List<String> tags;

  /// 该 DTO 的取数时间（映射函数缺省 `DateTime.now()`，测试可注入）。
  final DateTime fetchedAt;

  final String? title;
  final String? author;
  final String? coverPath;

  /// JS 详情「上传者」；内置源目前只有 EH 映射填它（仅记录，不写本地库）。
  final String? uploader;

  /// 详情副标题（JS 的 `subTitle`；EH / NH 的 `Gallery.subTitle` /
  /// `NhentaiComic.subTitle` 也映射；空白→null）。JS 侧与 [uploader] 一起供
  /// 「上传者」回退口径与展示/校验。
  final String? subTitle;
}

/// 每源「取全信息」测试注入：只替换「每源网络取数」。
///
/// 收到 `(sourceKey, target)`——`sourceKey` 已 trim、`target` 为 trim 后未规范化的
/// 原始形态（与 `OnlineDetailTagsFetcher` 同约定）；返回 null 表示本次取数失败
/// （统一入口按失败处理：返回 null、不入缓存、不抛）。
///
/// 生产传 null → [fetchOnlineDetailInfo] 走默认分派（内置 6 源 + JS 源）。
typedef OnlineDetailInfoFetcher = Future<OnlineDetailInfo?> Function(
    String sourceKey, String target);

/// 详情全信息缓存有效期：从写入（或命中刷新后的同一 storedAt）起算，>= 5 分钟即过期。
const Duration onlineDetailInfoCacheTtl = Duration(minutes: 5);

/// 详情全信息缓存容量上限（LRU：命中移为新近，超出时淘汰最久未用）。
const int onlineDetailInfoCacheCapacity = 128;

/// 单次详情取数（完整入口 / 120 legacy 路径）的超时上限；超时按失败处理（不缓存）。
const Duration _onlineDetailInfoTimeout = Duration(seconds: 15);

/// 内置 6 源的 sourceKey（小写）集合（本文件私有；与 `online_detail_tags.dart` 的
/// tags-only 分派集合等价但不共享，避免反向依赖）。
const Set<String> _builtInDetailSourceKeys = <String>{
  'picacg',
  'jm',
  'ehentai',
  'nhentai',
  'komiic',
  'pixiv',
};

/// 把 sourceKey 归一成统一入口的内部形态：内置 6 源 → 小写常量；JS 源 →
/// `sourceKey.trim()` 原样（保留 jsKey 大小写）；其它（空 / 未知 / 声明式）→ null。
///
/// 未知源不取数、不缓存（120 语义；也是 122 的 `unsupportedSource` 判据）。
String? _normalizeDetailSourceKey(String sourceKey) {
  final source = sourceKey.trim();
  if (source.isEmpty) return null;
  final lower = source.toLowerCase();
  if (_builtInDetailSourceKeys.contains(lower)) return lower;
  if (isJsSourceKey(source)) return source;
  return null;
}

String? _nonBlankOrNull(String? value) =>
    value == null || value.trim().isEmpty ? null : value;

/// 把各源详情原始 `tags` 拍平为「本地收藏要写的详情全量 tags」。
///
/// 口径以**详情页「收藏到本地」**为准，不是下载口径：
/// - `ehentai`：`Gallery.tags` 是 `namespace → 标签` 的分桶 Map，**值本身已是
///   裸标签**（解析时已取 `split(':')[1]`，namespace 只是桶 key）；详情页收藏
///   （`eh_comic_page_v2.dart` 的 `buildLocalFavoriteItem`）取各桶 value 拍平
///   （`data.tags.values.expand`），不剥 namespace。本函数的
///   `_stripEhNamespace` 只是**兼容「值带 `namespace:` 前缀」形态的兜底**
///   （如 `artist:foo` → `foo`，真实响应通常 no-op）。下载口径的
///   `toBrief().tags` 带 `namespace:`，不能拿来当详情口径；
/// - `nhentai`：`NhentaiComic.tags` 分桶 Map **全部桶**拍平（下载口径只取
///   `Tags` 桶，不能复用）；
/// - 其余源：标签列表**原样**（不裁剪正文、不 sanitize；收藏到本地是「原样写」）。
///
/// 输入可以是 `Map`（EH / NH 的分桶）或 `Iterable<String>`；未知形态返回空列表。
/// 返回新列表，永不修改入参。
List<String> flattenDetailTags(String sourceKey, Object? rawTags) {
  final key = sourceKey.trim().toLowerCase();
  final result = <String>[];
  void addOne(Object? value) {
    if (value == null) return;
    final text = value is String ? value : '$value';
    result.add(key == 'ehentai' ? _stripEhNamespace(text) : text);
  }

  if (rawTags is Map) {
    for (final bucket in rawTags.values) {
      if (bucket is Iterable) {
        for (final value in bucket) {
          addOne(value);
        }
      } else {
        addOne(bucket);
      }
    }
  } else if (rawTags is Iterable) {
    for (final value in rawTags) {
      addOne(value);
    }
  } else if (rawTags is String) {
    addOne(rawTags);
  }
  return result;
}

/// EH 标签去 `namespace:` 前缀（`artist:foo` → `foo`）；无前缀原样返回。
///
/// **仅兼容「带前缀形态」的兜底**：真实 `Gallery.tags` 的 value 已是裸标签
/// （`eh_main_network.dart` 解析时已取 `split(':')[1]`），对真实值通常 no-op。
String _stripEhNamespace(String tag) {
  final index = tag.indexOf(':');
  if (index <= 0 || index == tag.length - 1) return tag;
  return tag.substring(index + 1);
}

/// 把本地收藏 / 在线条目的 `target` 规范化为该源详情接口接受的 id / 链接
/// ——与各源 `FavoriteData.loadComicInfo` 的校验/提取规则**同口径**。
///
/// 为什么不直接拿原始 `target` 调 `getComicInfo`：旧本地条目的 target 可能是
/// `jm123`、`nhentai123`、`pixiv123`、`https://www.pixiv.net/artworks/123`
/// 等历史形态；`loadComicInfo` 会先 extract 再请求（「更新信息」因此成功），
/// 而详情 tags 取数若拿原始字符串去请求会静默取不到 → tags 不更新。统一走
/// 本函数后两条链路同口径。
///
/// - `jm`：`extractJmNumericId`（裸数字或 `jm123` 小写历史前缀形态）；
/// - `nhentai`：`extractNhentaiNumericId`（裸数字或 `nhentai123`）；
/// - `pixiv`：`extractPixivNumericId`（裸数字 / `pixiv123`（大小写不敏感）/
///   `/artworks/<id>` 链接（可带 `/en/` 语言段与 `#锚点`））；
/// - `ehentai`：`normalizeEhGalleryLink`（仅完整画廊链接；`gid-token` 等
///   缺域名/非白名单形态返回 null，与 `loadComicInfo` 的校验一致）；
/// - `picacg` / `komiic`：原样（仅 trim；这两个源的 `loadComicInfo` 也不 extract）；
/// - 其它（含 JS 源）：原样（JS 的 `js:custom_js_<key>:<id>` 由
///   `JsComicIdentity.comicIdOfTarget` 另行剥离）。
///
/// **返回 null 表示该 target 形态不可用 → 调用方不得发起网络请求**（与
/// `loadComicInfo` 返回「缺少有效的在线 ID / 链接不可用」同义）。返回 trimmed
/// 后的新字符串，不修改入参。
String? resolveDetailTargetId(String sourceKey, String target) {
  final key = sourceKey.trim().toLowerCase();
  final raw = target.trim();
  if (raw.isEmpty) return null;
  switch (key) {
    case 'jm':
      return extractJmNumericId(raw);
    case 'nhentai':
      return extractNhentaiNumericId(raw);
    case 'pixiv':
      return extractPixivNumericId(raw);
    case 'ehentai':
      return normalizeEhGalleryLink(raw);
    default:
      return raw;
  }
}

/// 规范化一条详情目标的 `target`（不含 sourceKey；DTO.target 与映射函数使用）。
///
/// - 内置 6 源：`resolveDetailTargetId(key, raw)`（jm/nh/pixiv 提取数字、EH 校验
///   完整链接、picacg/komiic 原样）；非法 → null。
/// - JS 源（`sourceKey.trim()` 需 `isJsSourceKey`）：`raw = JsComicIdentity.comicIdOfTarget(target)`
///   后统一成 `js:custom_js_<jsKey>:<id>`（`sourceKey` 传原串、保留 jsKey 大小写）；
///   裸 id 与包装 target 得到同一个 canonical。空 id → null；**残缺的宿主包装**
///   （如 `js:custom_js_x:`，`comicIdOfTarget` 会原样返回）显式拒绝 → null，
///   否则会拼出 `js:custom_js_x:js:custom_js_x:` 这样的双包装 key。
/// - 其它来源：原样 trim；空 → null（未知源默认取数仍返回 null、`put` 也拒绝）。
String? onlineDetailCanonicalTarget(String sourceKey, String target) {
  final source = sourceKey.trim();
  if (source.isEmpty) return null;
  final raw = target.trim();
  if (raw.isEmpty) return null;
  final key = source.toLowerCase();
  if (_builtInDetailSourceKeys.contains(key)) {
    return resolveDetailTargetId(key, raw);
  }
  if (isJsSourceKey(source)) {
    final comicId = JsComicIdentity.comicIdOfTarget(raw);
    if (comicId.isEmpty) return null;
    const jsTargetPrefix = 'js:$jsSourceKeyPrefix';
    // 残缺包装：剥出来「还是原串」或剥出来的仍是一个残缺包装 → 不当作品 id。
    if (raw.startsWith(jsTargetPrefix) &&
        comicId == raw &&
        JsComicIdentity.parseTarget(raw) == null) {
      return null;
    }
    if (comicId.startsWith(jsTargetPrefix) &&
        JsComicIdentity.parseTarget(comicId) == null) {
      return null;
    }
    return JsComicIdentity(source, comicId).target;
  }
  return raw;
}

/// 统一缓存的存储 key：`sourceKey.trim().toLowerCase() + '|' + canonicalTarget`；
/// canonical 为 null → null（不取数、不缓存）。
///
/// 仅 sourceKey 段小写；target 段来自 [onlineDetailCanonicalTarget]（JS 保留原大小写）。
/// 未知源仍返回 `unknown|raw` 形态（仅用于测试/日志；`put` 会拒绝，不入缓存）。
String? onlineDetailCacheKey(String sourceKey, String target) {
  final canonical = onlineDetailCanonicalTarget(sourceKey, target);
  if (canonical == null) return null;
  final source = sourceKey.trim().toLowerCase();
  if (source.isEmpty) return null;
  return '$source|$canonical';
}

/// 统一详情缓存条目（122 §4.3）：完整（complete）与部分（partial）两级共用一张表。
///
/// - `info`：**原始 `OnlineDetailInfo` 实例**——120 的 `identical` 断言依赖它原样返回；
/// - `detail`：完整详情（complete）或由 Info 构造的部分详情（partial，默认
///   `requireComplete: true` 不命中）；
/// - `storedAt`：写入时间（TTL 判定基准；命中不移 storedAt，只移 LRU 位置）。
class _OnlineDetailCacheEntry {
  _OnlineDetailCacheEntry({
    required this.info,
    required this.detail,
    required this.complete,
    required this.storedAt,
  });

  final OnlineDetailInfo info;
  final OnlineComicDetail detail;
  final bool complete;
  final DateTime storedAt;
}

/// 进程内 LRU 缓存（最近使用在尾部）。`LinkedHashMap` 的迭代顺序即插入顺序；
/// 命中移尾、写入前先移除同 key 再插尾，超容量从头部淘汰。
final LinkedHashMap<String, _OnlineDetailCacheEntry> _onlineDetailCache =
    LinkedHashMap<String, _OnlineDetailCacheEntry>();

/// 完整详情入口（`fetchOnlineComicDetail`）进行中的取数 Future（仅
/// `useCache: true && !includeRawDetail` 时参与合并）。
final Map<String, Future<OnlineComicDetailFetchResult>>
    _onlineComicDetailInFlight = {};

/// 120 legacy 路径（`fetchOnlineDetailInfo` 传了 `infoFetcher`）进行中的取数
/// Future（仅 `useCache: true` 时参与合并）。
///
/// 与完整入口的单飞表分开：两条路径返回值 / 缓存语义不同，不能共享 Future。
final Map<String, Future<OnlineDetailInfo?>> _legacyInfoInFlight = {};

/// 读缓存条目：过期懒淘汰（`>= TTL` 移除）；`requireComplete: true` 时遇到 partial
/// 视为未命中（**不取出、不改条目、不移动 LRU**）；命中的条目移为新近（尾部）。
_OnlineDetailCacheEntry? _readOnlineDetailCacheEntry(
  String key,
  DateTime now, {
  required bool requireComplete,
}) {
  final entry = _onlineDetailCache[key];
  if (entry == null) return null;
  if (now.difference(entry.storedAt) >= onlineDetailInfoCacheTtl) {
    // 懒淘汰：TTL 到期即视为未命中并移除。
    _onlineDetailCache.remove(key);
    return null;
  }
  if (requireComplete && !entry.complete) return null;
  // LRU：命中移为新近（尾部）。
  _onlineDetailCache.remove(key);
  _onlineDetailCache[key] = entry;
  return entry;
}

/// 由 120 的 `OnlineDetailInfo` 造一份 partial 的 `OnlineComicDetail`：只填 Info
/// 能表达的字段，其余为 null / 空。用于 `peekOnlineComicDetail(requireComplete:false)`
/// 与缓存条目的统一结构（partial 不冒充完整详情）。
OnlineComicDetail _partialComicDetailFromInfo(
  OnlineDetailInfo info, {
  required String sourceKey,
  required String target,
}) {
  final author = info.author;
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: target,
    id: target,
    title: info.title,
    subTitle: info.subTitle,
    author: author,
    authors: author == null
        ? const <String>[]
        : List<String>.unmodifiable(<String>[author]),
    uploader: info.uploader,
    coverUrl: info.coverPath,
    tags: List<String>.unmodifiable(info.tags),
    fetchedAt: info.fetchedAt,
  );
}

/// 写 partial 缓存（120 的 Info 缓存；下载准备 / 更新信息 / 映射 DTO 直接 put 用）：
/// 只接受内置 6 源或 JS 源（未知源不缓存）；tags 空、target 规范化失败 → false；
/// 不抛；同 key 已有**有效 complete** 条目时不覆盖（返回 false）；complete 覆盖 partial。
///
/// [now] 仅测试时钟：`storedAt` 用 `now ?? DateTime.now()`。
bool putOnlineDetailInfo(OnlineDetailInfo info, {DateTime? now}) {
  try {
    if (info.tags.isEmpty) return false;
    final sourceKey = _normalizeDetailSourceKey(info.sourceKey);
    if (sourceKey == null) return false;
    final canonicalTarget = onlineDetailCanonicalTarget(sourceKey, info.target);
    if (canonicalTarget == null) return false;
    final key = onlineDetailCacheKey(sourceKey, canonicalTarget);
    if (key == null) return false;
    final storedAt = now ?? DateTime.now();
    final existing = _onlineDetailCache[key];
    if (existing != null) {
      final expired =
          storedAt.difference(existing.storedAt) >= onlineDetailInfoCacheTtl;
      // 有效 complete 不被 partial 覆盖（返回 false、不动条目）；过期条目视为不存在。
      if (!expired && existing.complete) return false;
      _onlineDetailCache.remove(key);
    }
    // 覆盖同 key 时先移除再插尾：既刷新 storedAt，也保持「最新写入在尾部」。
    _onlineDetailCache[key] = _OnlineDetailCacheEntry(
      info: info,
      detail: _partialComicDetailFromInfo(
        info,
        sourceKey: sourceKey,
        target: canonicalTarget,
      ),
      complete: false,
      storedAt: storedAt,
    );
    while (_onlineDetailCache.length > onlineDetailInfoCacheCapacity) {
      _onlineDetailCache.remove(_onlineDetailCache.keys.first);
    }
    return true;
  } catch (_) {
    // 写缓存永不向业务抛错（下载准备 / 更新信息不能被缓存异常打断）。
    return false;
  }
}

/// 写完整详情缓存（122 §4.2 第 11 条）：`tags` 为空 / 源不可缓存 / key 无效 → false；
/// 同 key 已存在（partial 或 complete）则**覆盖**并刷新 `storedAt`；不抛。
///
/// 缓存 key 与条目里保存的 `sourceKey` / `target` 一律按入口规则归一（内置源小写、
/// JS 保留 jsKey 大小写、target 用 `onlineDetailCanonicalTarget`），不信调用方传入的
/// `detail.target`（可能是 jm123 等历史形态或与点击 target 不同的详情 id）。
///
/// [now] 仅测试时钟：`storedAt` 用 `now ?? DateTime.now()`。
bool putOnlineComicDetail(OnlineComicDetail detail, {DateTime? now}) {
  try {
    if (detail.tags.isEmpty) return false;
    final sourceKey = _normalizeDetailSourceKey(detail.sourceKey);
    if (sourceKey == null) return false;
    final canonicalTarget = onlineDetailCanonicalTarget(sourceKey, detail.target);
    if (canonicalTarget == null) return false;
    final key = onlineDetailCacheKey(sourceKey, canonicalTarget);
    if (key == null) return false;
    final normalized =
        (detail.sourceKey == sourceKey && detail.target == canonicalTarget)
            ? detail
            : detail.copyWithIdentity(
                sourceKey: sourceKey,
                target: canonicalTarget,
              );
    final storedAt = now ?? DateTime.now();
    _onlineDetailCache.remove(key);
    _onlineDetailCache[key] = _OnlineDetailCacheEntry(
      // 完整条目同样保存一份由 detail 投影出的 info（只算一次）：120 的
      // `fetchOnlineDetailInfo` / `peekOnlineDetailInfo` 命中 complete 时返回它。
      info: normalized.toOnlineDetailInfo(),
      detail: normalized,
      complete: true,
      storedAt: storedAt,
    );
    while (_onlineDetailCache.length > onlineDetailInfoCacheCapacity) {
      _onlineDetailCache.remove(_onlineDetailCache.keys.first);
    }
    return true;
  } catch (_) {
    // 写缓存永不向业务抛错。
    return false;
  }
}

/// 只读统一详情缓存：命中 TTL 内的缓存返回该 DTO（partial 或 complete 均可），
/// 否则返回 null。
///
/// 与 [fetchOnlineDetailInfo] 使用同一套 key 规范化与 TTL/LRU 判定（命中移为新近、
/// 过期懒淘汰），但**不取数、不写缓存、不触发 single-flight**。供调用方先判断是否
/// 可复用（如 JS「更新信息」命中缓存时 0 次 `acquire` / `runtime.detail`）。
///
/// 命中时返回缓存条目里的**原始 `OnlineDetailInfo` 实例**（`identical` 兼容）。
///
/// [now] 仅测试时钟；默认 `DateTime.now`。canonical 非法（空 / 不可规范化 target）
/// 直接返回 null。
OnlineDetailInfo? peekOnlineDetailInfo({
  required String sourceKey,
  required String target,
  DateTime Function()? now,
}) {
  final key = onlineDetailCacheKey(sourceKey, target);
  if (key == null) return null;
  final entry = _readOnlineDetailCacheEntry(
    key,
    (now ?? DateTime.now)(),
    requireComplete: false,
  );
  return entry?.info;
}

/// 只读统一详情缓存中的**完整**详情（122 §4.2 第 11 条）。
///
/// - 默认 `requireComplete: true`：只命中 `complete: true` 条目；遇到 partial 视为
///   未命中（**不动该条目、不移动 LRU、不写缓存、不触发单飞**）→ 返回 null；
/// - `requireComplete: false`：partial 也可命中（返回由 Info 构造的部分详情；
///   未填字段为 null / 空，仅用来看 Info 已有字段）；
/// - 过期条目先按 TTL 懒淘汰；命中 complete 条目移为新近（LRU）。
///
/// [now] 仅测试时钟；默认 `DateTime.now`。canonical 非法 → null。
OnlineComicDetail? peekOnlineComicDetail({
  required String sourceKey,
  required String target,
  bool requireComplete = true,
  DateTime Function()? now,
}) {
  final key = onlineDetailCacheKey(sourceKey, target);
  if (key == null) return null;
  final entry = _readOnlineDetailCacheEntry(
    key,
    (now ?? DateTime.now)(),
    requireComplete: requireComplete,
  );
  return entry?.detail;
}

/// 测试专用：清空统一详情缓存与进行中的两张单飞表（避免跨用例串扰）。
@visibleForTesting
void clearOnlineDetailInfoCache() {
  _onlineDetailCache.clear();
  _onlineComicDetailInFlight.clear();
  _legacyInfoInFlight.clear();
}

/// 当前缓存条数（partial + complete 全部条目；仅测试 / 诊断用）。
@visibleForTesting
int get onlineDetailInfoCacheSize => _onlineDetailCache.length;

/// 取一条在线作品的**完整详情**（122 §4.2 统一入口）。
///
/// 流程：
/// 1. `sourceKey.trim()` 空 / 未知（非内置 6 源、非 JS 源）→ `unsupportedSource`；
///    `onlineDetailCacheKey(sourceKey, target)` 为 null → `invalidTarget`；均不发请求。
///    `sourceKey` 归一为内置小写 / JS 原样；target 归一为 canonical。
/// 2. `useCache && !includeRawDetail` 时先读**完整**缓存（partial 不算命中）→
///    `success(fromCache: true)`；再查同 key 进行中的 Future（single-flight 复用）。
/// 3. 取数：`detailFetcher ?? 默认分派`，整体 15 秒超时；失败 / 异常 / 超时 →
///    `failed`；`detail == null` 的 success 结果 → `failed`（注入契约违例）；
///    默认分派里 JS `runtime.detail` 返回 null（`comic.loadInfo` 未实现）→
///    `unsupportedDetail`；JS 运行时取不到 → `failed`（文案用
///    `jsRuntimeFailureMessage`）；网络 `Res.error` → `failed` + 该错误文案。
/// 4. 成功：`writeCache && tags.isNotEmpty` → 写**完整**缓存；返回 `success`，
///    `rawDetail` 仅 `includeRawDetail: true` 时保留（不入缓存）；`fromCache: false`。
/// 5. `useCache: false` → 跳过读缓存与单飞（强制刷新），成功后仍按 `writeCache` 写缓存。
/// 6. `includeRawDetail: true` → 跳过读完整缓存（必须新取）并**绕过 single-flight**
///    （不等待、不加入共享 in-flight；避免复用没有 raw 的结果或泄漏 raw）；成功后
///    仍按 `writeCache` 写完整缓存。
///
/// 成功返回（及写入缓存）的详情一律按入口的 `sourceKey` / canonical `target` 归一，
/// 不信注入 fetcher 返回的 `detail.target`（122 §4.2 第 9 条）。
///
/// [detailFetcher] 收到的 `(sourceKey, target)` 是归一后的 sourceKey 与 canonical
/// target；错误分类由它返回的结果给出。
/// [now] 仅测试时钟（TTL 判定与写入 `storedAt`）；默认 `DateTime.now`。
Future<OnlineComicDetailFetchResult> fetchOnlineComicDetail({
  required String sourceKey,
  required String target,
  OnlineComicDetailFetcher? detailFetcher,
  bool useCache = true,
  bool writeCache = true,
  bool includeRawDetail = false,
  DateTime Function()? now,
}) async {
  final normalizedSource = _normalizeDetailSourceKey(sourceKey);
  if (normalizedSource == null) {
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.unsupportedSource,
    );
  }
  final canonicalTarget = onlineDetailCanonicalTarget(normalizedSource, target);
  final key = canonicalTarget == null
      ? null
      : onlineDetailCacheKey(normalizedSource, canonicalTarget);
  if (canonicalTarget == null || key == null) {
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.invalidTarget,
    );
  }
  final clock = now ?? DateTime.now;
  // `useCache:false`（强制刷新）与 `includeRawDetail:true`（必须新取）都绕过
  // 读缓存与单飞；只有普通路径参与共享。
  final canUseShared = useCache && !includeRawDetail;
  if (canUseShared) {
    final cached =
        _readOnlineDetailCacheEntry(key, clock(), requireComplete: true);
    if (cached != null) {
      return OnlineComicDetailFetchResult.success(
        cached.detail,
        fromCache: true,
      );
    }
    final pending = _onlineComicDetailInFlight[key];
    if (pending != null) return pending;
  }
  final Future<OnlineComicDetailFetchResult> fetch =
      _fetchOnlineComicDetailUncached(
    sourceKey: normalizedSource,
    canonicalTarget: canonicalTarget,
    detailFetcher: detailFetcher,
    writeCache: writeCache,
    includeRawDetail: includeRawDetail,
    now: now,
  );
  if (canUseShared) {
    _onlineComicDetailInFlight[key] = fetch;
    // 独立观察者清理单飞表：只做清理，不改变结果；失败已由 fetch 内部吞成结果。
    unawaited(
      fetch
          .then<void>((_) {}, onError: (Object _, StackTrace __) {})
          .whenComplete(() {
        if (identical(_onlineComicDetailInFlight[key], fetch)) {
          _onlineComicDetailInFlight.remove(key);
        }
      }),
    );
  }
  return fetch;
}

Future<OnlineComicDetailFetchResult> _fetchOnlineComicDetailUncached({
  required String sourceKey,
  required String canonicalTarget,
  OnlineComicDetailFetcher? detailFetcher,
  required bool writeCache,
  required bool includeRawDetail,
  DateTime Function()? now,
}) async {
  final clock = now ?? DateTime.now;
  final OnlineComicDetailFetchResult fetched;
  try {
    final Future<OnlineComicDetailFetchResult> request = detailFetcher != null
        ? detailFetcher(sourceKey, canonicalTarget)
        : _fetchOnlineComicDetailDefault(sourceKey, canonicalTarget);
    fetched = await request.timeout(_onlineDetailInfoTimeout);
  } on TimeoutException {
    Log.warning(
      'OnlineComicDetail',
      '$sourceKey 详情获取超时（${_onlineDetailInfoTimeout.inSeconds}s）',
    );
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.failed,
      errorMessage: '详情获取超时',
    );
  } catch (error) {
    // 宽捕获：网络 / 解析 / JS 引擎异常与超时都按「本次失败」处理（不抛）。
    Log.warning('OnlineComicDetail', '$sourceKey 详情获取失败: $error');
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.failed,
      errorMessage: '详情获取失败：$error',
    );
  }
  final detail = fetched.detail;
  if (detail == null) {
    // 注入 fetcher 返回 success 但 detail == null → 契约违例，按 failed 处理；
    // 其余失败结果（带分类）原样透传。
    if (fetched.isSuccess || fetched.failureKind == null) {
      return OnlineComicDetailFetchResult.failure(
        OnlineComicDetailFailureKind.failed,
        errorMessage: '详情获取结果缺少详情数据',
      );
    }
    return fetched;
  }
  // 身份以入口为准：写入缓存 / 返回的 detail 的 sourceKey 与 target 一律归一。
  final normalized = (detail.sourceKey == sourceKey &&
          detail.target == canonicalTarget)
      ? detail
      : detail.copyWithIdentity(sourceKey: sourceKey, target: canonicalTarget);
  if (writeCache && normalized.tags.isNotEmpty) {
    putOnlineComicDetail(normalized, now: clock());
  }
  return OnlineComicDetailFetchResult.success(
    normalized,
    rawDetail: includeRawDetail ? fetched.rawDetail : null,
    fromCache: false,
  );
}

/// 默认取数分派（内置 6 源 + JS 源；122 §4.2 第 10 条）并给出失败分类。
///
/// 入参 `sourceKey` 已归一（内置小写 / JS 原样）、`target` 已 canonical。
/// 返回结果的 `rawDetail` 是本次取到的源原始对象（成功时）——入口按
/// `includeRawDetail` 决定是否保留。
Future<OnlineComicDetailFetchResult> _fetchOnlineComicDetailDefault(
  String sourceKey,
  String target,
) async {
  final key = sourceKey.trim().toLowerCase();
  if (_builtInDetailSourceKeys.contains(key)) {
    final resolved = resolveDetailTargetId(key, target);
    if (resolved == null) {
      return OnlineComicDetailFetchResult.failure(
        OnlineComicDetailFailureKind.invalidTarget,
      );
    }
    switch (key) {
      case 'picacg':
        final res = await PicacgNetwork().getComicInfo(resolved);
        if (res.error) {
          return OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.failed,
            errorMessage: res.errorMessageWithoutNull,
          );
        }
        return OnlineComicDetailFetchResult.success(
          onlineComicDetailFromPicacg(res.data, target: resolved),
          rawDetail: res.data,
        );
      case 'jm':
        final res = await JmNetwork().getComicInfo(resolved);
        if (res.error) {
          return OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.failed,
            errorMessage: res.errorMessageWithoutNull,
          );
        }
        return OnlineComicDetailFetchResult.success(
          onlineComicDetailFromJm(res.data, target: resolved),
          rawDetail: res.data,
        );
      case 'ehentai':
        final res = await EhNetwork().getGalleryInfo(resolved);
        if (res.error) {
          return OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.failed,
            errorMessage: res.errorMessageWithoutNull,
          );
        }
        return OnlineComicDetailFetchResult.success(
          onlineComicDetailFromEh(res.data, target: resolved),
          rawDetail: res.data,
        );
      case 'nhentai':
        final res = await NhentaiNetwork().getComicInfo(resolved);
        if (res.error) {
          return OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.failed,
            errorMessage: res.errorMessageWithoutNull,
          );
        }
        return OnlineComicDetailFetchResult.success(
          onlineComicDetailFromNhentai(res.data, target: resolved),
          rawDetail: res.data,
        );
      case 'komiic':
        final res = await KomiicNetwork().getComicInfo(resolved);
        if (res.error) {
          return OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.failed,
            errorMessage: res.errorMessageWithoutNull,
          );
        }
        return OnlineComicDetailFetchResult.success(
          onlineComicDetailFromKomiic(res.data, target: resolved),
          rawDetail: res.data,
        );
      case 'pixiv':
        final res = await PixivNetwork().getComicInfo(resolved);
        if (res.error) {
          return OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.failed,
            errorMessage: res.errorMessageWithoutNull,
          );
        }
        return OnlineComicDetailFetchResult.success(
          onlineComicDetailFromPixiv(res.data, target: resolved),
          rawDetail: res.data,
        );
    }
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.unsupportedSource,
    );
  }
  final source = sourceKey.trim();
  if (!isJsSourceKey(source)) {
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.unsupportedSource,
    );
  }
  final jsKey = jsKeyOfSourceKey(source);
  if (jsKey == null) {
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.unsupportedSource,
    );
  }
  final comicId = JsComicIdentity.comicIdOfTarget(target);
  if (comicId.isEmpty) {
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.invalidTarget,
    );
  }
  final outcome = await acquireJsRuntime(jsKey);
  final runtime = outcome.runtimeOrNull;
  if (runtime == null) {
    // 引擎取不到（未安装 / 源文件缺失 / 建造失败 / 停用）：failed + 归因文案。
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.failed,
      errorMessage: jsRuntimeFailureMessage(outcome),
    );
  }
  final detail = await runtime.detail(comicId);
  if (detail == null) {
    // 源没有实现 comic.loadInfo：能力缺失（不是暂时失败，重试无用）。
    return OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.unsupportedDetail,
    );
  }
  return OnlineComicDetailFetchResult.success(
    onlineComicDetailFromJs(detail, sourceKey: source, target: target),
    rawDetail: detail,
  );
}

/// 取一条在线作品的「详情全信息」（120 已验收接口 / 语义不变；122 兼容层）。
///
/// 流程（120 §13.6.1；122 §4.4）：
/// 1. `onlineDetailCacheKey` 为 null（target 不可规范化 / sourceKey 空）→ 直接返回
///    null，**不发请求**；
/// 2. `useCache: true` 时先读缓存（**partial 或 complete 均可命中**，命中返回
///    `entry.info` 原实例并移为新近；`now() - storedAt >= 5min` 则移除按未命中）；
/// 3. 传了 [infoFetcher] → 120 legacy 路径（只走 `_legacyInfoInFlight` 单飞 +
///    partial 缓存 + 15s 超时）：直接调用 `infoFetcher(trimmedSource, trimmedTarget)`，
///    返回它的实例（空 tags DTO 也返回原实例、不缓存；非空 tags 写 partial 缓存）；
/// 4. 没传 [infoFetcher] → 走 [fetchOnlineComicDetail] 默认分派（完整缓存 /
///    完整入口单飞 / 15s 超时 / 失败分类），成功投影成 `OnlineDetailInfo`
///    （写缓存后返回缓存条目的 `entry.info`；tags 空或未写缓存时新建投影）。
///
/// `useCache: false` 跳过读缓存与单飞合并（强制刷新），成功后仍写缓存
/// （legacy 路径写 partial；默认路径写 complete）。
///
/// [now] 仅测试时钟（TTL 判定与写入 `storedAt`）；默认 `DateTime.now`。
Future<OnlineDetailInfo?> fetchOnlineDetailInfo({
  required String sourceKey,
  required String target,
  OnlineDetailInfoFetcher? infoFetcher,
  bool useCache = true,
  DateTime Function()? now,
}) async {
  final key = onlineDetailCacheKey(sourceKey, target);
  if (key == null) return null;
  final clock = now ?? DateTime.now;
  if (useCache) {
    final cached =
        _readOnlineDetailCacheEntry(key, clock(), requireComplete: false);
    if (cached != null) return cached.info;
    if (infoFetcher != null) {
      final pending = _legacyInfoInFlight[key];
      if (pending != null) return pending;
    }
  }
  if (infoFetcher != null) {
    // 120 legacy 路径：保留 infoFetcher 注入（原 target 形态、返回原实例、partial 缓存）。
    final Future<OnlineDetailInfo?> fetch = _fetchOnlineDetailInfoLegacyUncached(
      sourceKey: sourceKey,
      target: target,
      infoFetcher: infoFetcher,
      now: now,
    );
    if (useCache) {
      _legacyInfoInFlight[key] = fetch;
      // 独立观察者清理单飞表：只做清理，不改变结果；失败已由 fetch 内部吞成 null。
      unawaited(
        fetch
            .then<void>((_) {}, onError: (Object _, StackTrace __) {})
            .whenComplete(() {
          if (identical(_legacyInfoInFlight[key], fetch)) {
            _legacyInfoInFlight.remove(key);
          }
        }),
      );
    }
    return fetch;
  }
  // 默认路径：委托统一完整入口（缓存 / 单飞 / 超时 / 失败分类都在那里）。
  final result = await fetchOnlineComicDetail(
    sourceKey: sourceKey,
    target: target,
    useCache: useCache,
    now: now,
  );
  final detail = result.detail;
  if (detail == null) return null;
  if (detail.tags.isNotEmpty) {
    // 完整入口写入成功（tags 非空）：返回缓存条目的 entry.info（与
    // peekOnlineDetailInfo / 后续缓存命中同一实例）；未写缓存/写入失败则投影新建。
    final cached =
        peekOnlineDetailInfo(sourceKey: sourceKey, target: target, now: now);
    if (cached != null) return cached;
  }
  return detail.toOnlineDetailInfo();
}

/// 120 legacy 路径：只替换「每源网络取数」（`infoFetcher` 注入）；保持 120 语义：
/// 原 target 形态传给 fetcher、返回 fetcher 的实例、非空 tags 写 partial 缓存、
/// 失败/异常/超时吞成 null、不抛。
Future<OnlineDetailInfo?> _fetchOnlineDetailInfoLegacyUncached({
  required String sourceKey,
  required String target,
  required OnlineDetailInfoFetcher infoFetcher,
  DateTime Function()? now,
}) async {
  final trimmedSource = sourceKey.trim();
  final trimmedTarget = target.trim();
  try {
    final info = await infoFetcher(trimmedSource, trimmedTarget)
        .timeout(_onlineDetailInfoTimeout);
    if (info == null) return null;
    // 空 tags 的 DTO 照常返回（「更新信息」还能写 name/author/cover），但不缓存：
    // 下一次同 key 仍会重新取数，不把空结果当命中。
    if (info.tags.isNotEmpty) {
      putOnlineDetailInfo(info, now: now?.call());
    }
    return info;
  } catch (error) {
    // 宽捕获：网络 / 解析 / JS 引擎异常与超时都按「本次没拿到」处理。
    Log.warning('OnlineDetailInfo', '$trimmedSource 详情全信息获取失败: $error');
    return null;
  }
}

String _canonicalTargetOrEmpty(String sourceKey, String rawTarget) =>
    onlineDetailCanonicalTarget(sourceKey, rawTarget) ?? '';

/// 源侧 id（缺失 / 全空白时回退 canonical target）。
String _detailIdOrTarget(String rawId, String canonicalTarget) =>
    _nonBlankOrNull(rawId) ?? canonicalTarget;

/// 不可变的分桶 tags（桶内列表与 Map 本身都不可变；保留原桶顺序）。
Map<String, List<String>> _unmodifiableTagCategories(
  Map<String, List<String>> raw,
) =>
    Map<String, List<String>>.unmodifiable(<String, List<String>>{
      for (final entry in raw.entries)
        entry.key: List<String>.unmodifiable(entry.value),
    });

/// 不可变的 `sourceExtras`。
Map<String, Object?> _unmodifiableExtras(Map<String, Object?> raw) =>
    Map<String, Object?>.unmodifiable(raw);

/// 单作者源的 authors 口径：作者非空 → `[author]`，否则空列表。
List<String> _authorsOf(String? author) => author == null
    ? const <String>[]
    : List<String>.unmodifiable(<String>[author]);

/// 120 的 `OnlineDetailInfo` 兼容投影（122 §4.4）：完整详情 → 收藏写回口径。
///
/// 8 个字段一一对应：`title/author/uploader/subTitle` 原样、`coverPath ← coverUrl`、
/// `tags` 共享模型里的不可变列表、`fetchedAt/sourceKey/target` 原样。
/// 放在本文件（extension）是为了让 `online_comic_detail.dart` 保持纯数据类型、
/// 不反向 import 本文件（单向依赖）。
extension OnlineComicDetailProjection on OnlineComicDetail {
  OnlineDetailInfo toOnlineDetailInfo() => OnlineDetailInfo(
        sourceKey: sourceKey,
        target: target,
        tags: tags,
        fetchedAt: fetchedAt,
        title: title,
        author: author,
        coverPath: coverUrl,
        uploader: uploader,
        subTitle: subTitle,
      );
}

/// 逐源完整映射：`PicacgComicItem` → [OnlineComicDetail]。
///
/// 字段口径（122 §4.1 表 / AI `_picacgJson`）：
/// title=`info.title`、author=`info.author`、cover=`info.cover`、tags=`info.tags`、
/// description=`detailDescription`、pageCount=`pagesCount`、chapterCount=`epsCount`、
/// updateTime=`updatedAt`、likeCount=`likes`、commentCount=`comments`；
/// chapters=`eps`（id/name 同值，源未给章节标题）；其余未给字段为 null / 空。
OnlineComicDetail onlineComicDetailFromPicacg(
  PicacgComicItem info, {
  String? target,
  DateTime? fetchedAt,
}) {
  const sourceKey = 'picacg';
  final rawTarget = target ?? info.id;
  final canonicalTarget = _canonicalTargetOrEmpty(sourceKey, rawTarget);
  final author = _nonBlankOrNull(info.author);
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: canonicalTarget,
    id: _detailIdOrTarget(info.id, canonicalTarget),
    title: _nonBlankOrNull(info.title),
    author: author,
    authors: _authorsOf(author),
    coverUrl: _nonBlankOrNull(info.cover),
    description: _nonBlankOrNull(info.detailDescription),
    tags: List<String>.unmodifiable(flattenDetailTags(sourceKey, info.tags)),
    sourceCategories: List<String>.unmodifiable(info.categories),
    pageCount: info.pagesCount,
    chapterCount: info.epsCount,
    chapters: List<OnlineComicChapter>.unmodifiable(<OnlineComicChapter>[
      for (final ep in info.eps) OnlineComicChapter(id: ep, name: ep),
    ]),
    updateTime: _nonBlankOrNull(info.updatedAt),
    likeCount: info.likes,
    commentCount: info.comments,
    fetchedAt: fetchedAt ?? DateTime.now(),
  );
}

/// 逐源完整映射：`JmComicInfo` → [OnlineComicDetail]。
///
/// 字段口径：author=`authors.join(', ').trim()`（空 → null，原 `jm.dart` 口径）、
/// authors=`info.authors` 原样、tags=`info.tags` **全量**（不是 `categoryTags`）、
/// cover=`coverUrl`、description=`description`、chapterCount=`series.length`、
/// chapters=`series`（按 sort 顺序，name 取 `epNames`，缺失/空白回退「第 N 章」）、
/// likeCount=`likes`、viewCount=`views`、commentCount=`comments`。
OnlineComicDetail onlineComicDetailFromJm(
  JmComicInfo info, {
  String? target,
  DateTime? fetchedAt,
}) {
  const sourceKey = 'jm';
  final rawTarget = target ?? info.id;
  final canonicalTarget = _canonicalTargetOrEmpty(sourceKey, rawTarget);
  final authors = info.authors.join(', ').trim();
  final chapterIds = info.chapterIds;
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: canonicalTarget,
    id: _detailIdOrTarget(info.id, canonicalTarget),
    title: _nonBlankOrNull(info.title),
    author: authors.isEmpty ? null : authors,
    authors: List<String>.unmodifiable(info.authors),
    coverUrl: _nonBlankOrNull(info.coverUrl),
    description: _nonBlankOrNull(info.description),
    tags: List<String>.unmodifiable(flattenDetailTags(sourceKey, info.tags)),
    chapterCount: info.series.length,
    chapters: List<OnlineComicChapter>.unmodifiable(<OnlineComicChapter>[
      for (var i = 0; i < chapterIds.length; i++)
        OnlineComicChapter(
          id: chapterIds[i],
          name: i < info.epNames.length && info.epNames[i].trim().isNotEmpty
              ? info.epNames[i]
              : '第${i + 1}章',
        ),
    ]),
    likeCount: info.likes,
    viewCount: info.views,
    commentCount: info.comments,
    fetchedAt: fetchedAt ?? DateTime.now(),
  );
}

/// 逐源完整映射：`Gallery`（EH）→ [OnlineComicDetail]。
///
/// 字段口径：id=`getGalleryId(link)`（缺失回退 target）、author 用
/// `resolveEhAuthorsFromFlatTags(info.toBrief().tags)`（artist 命名空间，不是
/// uploader）、tags 用 `Gallery.tags` **裸值全桶**（`flattenDetailTags('ehentai', ...)`，
/// 不是 `toBrief().tags` 的 `namespace:tag`）、tagCategories=`Gallery.tags` 原桶、
/// pageCount=`int.tryParse(maxPage)`、updateTime=`time`、stars=`stars`、
/// uploader=`uploader`（仅记录，不写库）；subTitle=`subTitle`（空白→null）；
/// description / chapterCount 未给 → null。
OnlineComicDetail onlineComicDetailFromEh(
  Gallery info, {
  String? target,
  DateTime? fetchedAt,
}) {
  const sourceKey = 'ehentai';
  final rawTarget = target ?? info.link;
  final canonicalTarget = _canonicalTargetOrEmpty(sourceKey, rawTarget);
  final authorList = resolveEhAuthorsFromFlatTags(info.toBrief().tags);
  final authors = authorList.join(', ').trim();
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: canonicalTarget,
    id: _detailIdOrTarget(getGalleryId(info.link), canonicalTarget),
    title: _nonBlankOrNull(info.title),
    subTitle: _nonBlankOrNull(info.subTitle),
    author: authors.isEmpty ? null : authors,
    authors: List<String>.unmodifiable(authorList),
    uploader: info.uploader,
    coverUrl: _nonBlankOrNull(info.coverPath),
    tags: List<String>.unmodifiable(flattenDetailTags(sourceKey, info.tags)),
    tagCategories: _unmodifiableTagCategories(info.tags),
    sourceCategories: List<String>.unmodifiable([info.type]),
    pageCount: int.tryParse(info.maxPage),
    updateTime: _nonBlankOrNull(info.time),
    stars: info.stars,
    fetchedAt: fetchedAt ?? DateTime.now(),
  );
}

/// 逐源完整映射：`NhentaiComic` → [OnlineComicDetail]。
///
/// 字段口径：author=`resolveNhentaiAuthors(info.tags)`（Artists 桶；空 → null）、
/// subTitle=`subTitle`（空白→null）、tags=**全桶**拍平（不是下载口径仅 `Tags` 桶；
/// `flattenDetailTags('nhentai', ...)`）、tagCategories=`info.tags` 原桶、
/// pageCount=`thumbnails.length`、cover=`cover`。
OnlineComicDetail onlineComicDetailFromNhentai(
  NhentaiComic info, {
  String? target,
  DateTime? fetchedAt,
}) {
  const sourceKey = 'nhentai';
  final rawTarget = target ?? info.id;
  final canonicalTarget = _canonicalTargetOrEmpty(sourceKey, rawTarget);
  final authorList = resolveNhentaiAuthors(info.tags);
  final authors = authorList.join(', ').trim();
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: canonicalTarget,
    id: _detailIdOrTarget(info.id, canonicalTarget),
    title: _nonBlankOrNull(info.title),
    subTitle: _nonBlankOrNull(info.subTitle),
    author: authors.isEmpty ? null : authors,
    authors: List<String>.unmodifiable(authorList),
    coverUrl: _nonBlankOrNull(info.cover),
    tags: List<String>.unmodifiable(flattenDetailTags(sourceKey, info.tags)),
    tagCategories: _unmodifiableTagCategories(info.tags),
    pageCount: info.thumbnails.length,
    fetchedAt: fetchedAt ?? DateTime.now(),
  );
}

/// 逐源完整映射：`KomiicComicInfo` → [OnlineComicDetail]。
///
/// 字段口径：author=`authors.join(', ').trim()`（空 → null）、authors=`info.authors`、
/// cover=`coverUrl`、tags=`info.tags`、description / status / year / updateTime 原样
/// （空白 → null）、chapterCount=`chapters.length`、chapters=`[{id, name=displayName,
/// isBook}]`（保序）、viewCount=`views`、favoriteCount=`favoriteCount`；本源是章节制，
/// 无总页数（pageCount=null）。
OnlineComicDetail onlineComicDetailFromKomiic(
  KomiicComicInfo info, {
  String? target,
  DateTime? fetchedAt,
}) {
  const sourceKey = 'komiic';
  final rawTarget = target ?? info.id;
  final canonicalTarget = _canonicalTargetOrEmpty(sourceKey, rawTarget);
  final authors = info.authors.join(', ').trim();
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: canonicalTarget,
    id: _detailIdOrTarget(info.id, canonicalTarget),
    title: _nonBlankOrNull(info.title),
    author: authors.isEmpty ? null : authors,
    authors: List<String>.unmodifiable(info.authors),
    coverUrl: _nonBlankOrNull(info.coverUrl),
    description: _nonBlankOrNull(info.description),
    tags: List<String>.unmodifiable(flattenDetailTags(sourceKey, info.tags)),
    chapterCount: info.chapters.length,
    chapters: List<OnlineComicChapter>.unmodifiable(<OnlineComicChapter>[
      for (final chapter in info.chapters)
        OnlineComicChapter(
          id: chapter.id,
          name: chapter.displayName,
          isBook: chapter.isBook,
        ),
    ]),
    status: _nonBlankOrNull(info.status),
    year: _nonBlankOrNull(info.year),
    updateTime: _nonBlankOrNull(info.updateTime),
    viewCount: info.views,
    favoriteCount: info.favoriteCount,
    fetchedAt: fetchedAt ?? DateTime.now(),
  );
}

/// 逐源完整映射：`PixivComicInfo` → [OnlineComicDetail]。
///
/// 字段口径：author=`info.author`（空 → null；非空原样，不 trim）、cover=`coverUrl`、
/// tags=`info.tags`、description=`description`、pageCount=`pageCount`、
/// updateTime=`uploadDate`、likeCount=`likeCount`、viewCount=`viewCount`、
/// commentCount=`commentCount`；`sourceExtras` 保留源特有标量：
/// `authorId` / `illustType` / `isUgoira` / `viewCount` / `width` / `height`
/// （`isUgoira` = `illustType == pixivIllustTypeUgoira`）。
OnlineComicDetail onlineComicDetailFromPixiv(
  PixivComicInfo info, {
  String? target,
  DateTime? fetchedAt,
}) {
  const sourceKey = 'pixiv';
  final rawTarget = target ?? info.id;
  final canonicalTarget = _canonicalTargetOrEmpty(sourceKey, rawTarget);
  final author = _nonBlankOrNull(info.author);
  final isUgoira = info.illustType == pixivIllustTypeUgoira;
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: canonicalTarget,
    id: _detailIdOrTarget(info.id, canonicalTarget),
    title: _nonBlankOrNull(info.title),
    author: author,
    authors: _authorsOf(author),
    coverUrl: _nonBlankOrNull(info.coverUrl),
    description: _nonBlankOrNull(info.description),
    tags: List<String>.unmodifiable(flattenDetailTags(sourceKey, info.tags)),
    pageCount: info.pageCount,
    updateTime: _nonBlankOrNull(info.uploadDate),
    likeCount: info.likeCount,
    viewCount: info.viewCount,
    commentCount: info.commentCount,
    originalTags: List<String>.unmodifiable(info.originalTags),
    sourceExtras: _unmodifiableExtras(<String, Object?>{
      if (info.xRestrict != null) 'xRestrict': info.xRestrict,
      if (info.isMasked != null) 'isMasked': info.isMasked,
      'authorId': info.authorId,
      'illustType': info.illustType,
      'isUgoira': isUgoira,
      'viewCount': info.viewCount,
      'width': info.width,
      'height': info.height,
    }),
    fetchedAt: fetchedAt ?? DateTime.now(),
  );
}

/// 逐源完整映射：`JsComicDetail` → [OnlineComicDetail]。
///
/// [sourceKey] 必传（调用方传 `source.key.trim()` 原样，保留 jsKey 大小写）；
/// author=`(info.uploader ?? info.subTitle).trim()`（空 → null，原
/// `local_favorites_update.dart` JS 分支口径）；tags=已拍平的 `info.tags` 原样复制；
/// tagCategories=`info.tagCategories` 原桶；subTitle 空白→null、uploader 原样收录；
/// pageCount=`maxPage`、chapterCount=`chapters.length`、chapters 按 `info.chapters`
/// 保序并用 `chapterGroups` 填 `group`、likeCount=`likesCount`、
/// commentCount=`commentCount`、updateTime=`updateTime`、publishTime=`uploadTime`、
/// stars=`stars`、thumbnails=`info.thumbnails`（null 保留）；target 缺省
/// `JsComicIdentity(sourceKey, info.id).target`。
OnlineComicDetail onlineComicDetailFromJs(
  JsComicDetail info, {
  required String sourceKey,
  String? target,
  DateTime? fetchedAt,
}) {
  final source = sourceKey.trim();
  final rawTarget = target ?? JsComicIdentity(source, info.id).target;
  final canonicalTarget = _canonicalTargetOrEmpty(source, rawTarget);
  final author = (info.uploader ?? info.subTitle).trim();
  final groupOfChapter = <String, String>{};
  for (final group in info.chapterGroups.entries) {
    for (final chapterId in group.value) {
      groupOfChapter.putIfAbsent(chapterId, () => group.key);
    }
  }
  final thumbnails = info.thumbnails;
  return OnlineComicDetail(
    sourceKey: source,
    target: canonicalTarget,
    id: _detailIdOrTarget(info.id, canonicalTarget),
    title: _nonBlankOrNull(info.title),
    subTitle: _nonBlankOrNull(info.subTitle),
    author: author.isEmpty ? null : author,
    authors: _authorsOf(author.isEmpty ? null : author),
    uploader: info.uploader,
    coverUrl: _nonBlankOrNull(info.cover),
    description: _nonBlankOrNull(info.description),
    tags: List<String>.unmodifiable(flattenDetailTags(source, info.tags)),
    tagCategories: _unmodifiableTagCategories(info.tagCategories),
    pageCount: info.maxPage,
    chapterCount: info.chapters.length,
    chapters: List<OnlineComicChapter>.unmodifiable(<OnlineComicChapter>[
      for (final entry in info.chapters.entries)
        OnlineComicChapter(
          id: entry.key,
          name: entry.value,
          group: groupOfChapter[entry.key],
        ),
    ]),
    updateTime: info.updateTime,
    publishTime: info.uploadTime,
    stars: info.stars,
    likeCount: info.likesCount,
    commentCount: info.commentCount,
    thumbnails: thumbnails == null
        ? null
        : List<String>.unmodifiable(thumbnails),
    fetchedAt: fetchedAt ?? DateTime.now(),
  );
}

/// 逐源映射（120 兼容）：`PicacgComicItem` → [OnlineDetailInfo]。
///
/// 口径沿用原 `picacg.dart` 的 `loadComicInfo`：title=`info.title`、
/// author=`info.author`（空 → null）、cover=`info.cover`、tags=`info.tags`。
/// 122 起为 `onlineComicDetailFromPicacg(...).toOnlineDetailInfo()` 的投影，
/// 与完整映射保持一致（一致性测试见 `test/online_comic_detail_test.dart`）。
OnlineDetailInfo onlineDetailInfoFromPicacg(
  PicacgComicItem info, {
  String? target,
  DateTime? fetchedAt,
}) =>
    onlineComicDetailFromPicacg(info, target: target, fetchedAt: fetchedAt)
        .toOnlineDetailInfo();

/// 逐源映射（120 兼容）：`JmComicInfo` → [OnlineDetailInfo]。
///
/// author=`info.authors.join(', ').trim()`（空 → null，原 `jm.dart` 口径）；
/// tags=`info.tags` **全量**（不是列表口径 `categoryTags`）；cover=`info.coverUrl`。
/// 122 起为 `onlineComicDetailFromJm(...)` 的投影。
OnlineDetailInfo onlineDetailInfoFromJm(
  JmComicInfo info, {
  String? target,
  DateTime? fetchedAt,
}) =>
    onlineComicDetailFromJm(info, target: target, fetchedAt: fetchedAt)
        .toOnlineDetailInfo();

/// 逐源映射（120 兼容）：`Gallery`（EH）→ [OnlineDetailInfo]。
///
/// author 用 `resolveEhAuthorsFromFlatTags(info.toBrief().tags)`（artist 命名空间，
/// 不是 uploader）；tags 用 `Gallery.tags` **裸值全桶**（不是 `toBrief().tags`）；
/// uploader 原样收录（仅记录，不写库）。target 缺省取 `info.link`。
/// 122 起为 `onlineComicDetailFromEh(...)` 的投影。
OnlineDetailInfo onlineDetailInfoFromEh(
  Gallery info, {
  String? target,
  DateTime? fetchedAt,
}) =>
    onlineComicDetailFromEh(info, target: target, fetchedAt: fetchedAt)
        .toOnlineDetailInfo();

/// 逐源映射（120 兼容）：`NhentaiComic` → [OnlineDetailInfo]。
///
/// author=`resolveNhentaiAuthors(info.tags)`（Artists 桶；空 → null）；
/// tags=**全桶**（不是下载口径仅 `Tags` 桶）；cover=`info.cover`。
/// 122 起为 `onlineComicDetailFromNhentai(...)` 的投影。
OnlineDetailInfo onlineDetailInfoFromNhentai(
  NhentaiComic info, {
  String? target,
  DateTime? fetchedAt,
}) =>
    onlineComicDetailFromNhentai(info, target: target, fetchedAt: fetchedAt)
        .toOnlineDetailInfo();

/// 逐源映射（120 兼容）：`KomiicComicInfo` → [OnlineDetailInfo]。
///
/// author=`info.authors.join(', ').trim()`（空 → null）；cover=`info.coverUrl`；
/// tags=`info.tags`。122 起为 `onlineComicDetailFromKomiic(...)` 的投影。
OnlineDetailInfo onlineDetailInfoFromKomiic(
  KomiicComicInfo info, {
  String? target,
  DateTime? fetchedAt,
}) =>
    onlineComicDetailFromKomiic(info, target: target, fetchedAt: fetchedAt)
        .toOnlineDetailInfo();

/// 逐源映射（120 兼容）：`PixivComicInfo` → [OnlineDetailInfo]。
///
/// author=`info.author`（空 → null；非空原样，原 `pixiv.dart` 不 trim）；
/// cover=`info.coverUrl`；tags=`info.tags`。122 起为
/// `onlineComicDetailFromPixiv(...)` 的投影。
OnlineDetailInfo onlineDetailInfoFromPixiv(
  PixivComicInfo info, {
  String? target,
  DateTime? fetchedAt,
}) =>
    onlineComicDetailFromPixiv(info, target: target, fetchedAt: fetchedAt)
        .toOnlineDetailInfo();

/// 逐源映射（120 兼容）：`JsComicDetail` → [OnlineDetailInfo]。
///
/// [sourceKey] 必传（调用方传 `source.key.trim()` 原样，保留 jsKey 大小写）；
/// author=`(info.uploader ?? info.subTitle).trim()`（空 → null，原
/// `local_favorites_update.dart` JS 分支口径）；tags=已拍平的 `info.tags` 原样复制；
/// uploader 原样收录、subTitle 空白→null；target 缺省 `JsComicIdentity(sourceKey, info.id).target`。
/// 122 起为 `onlineComicDetailFromJs(...)` 的投影。
OnlineDetailInfo onlineDetailInfoFromJs(
  JsComicDetail info, {
  required String sourceKey,
  String? target,
  DateTime? fetchedAt,
}) =>
    onlineComicDetailFromJs(
      info,
      sourceKey: sourceKey,
      target: target,
      fetchedAt: fetchedAt,
    ).toOnlineDetailInfo();
