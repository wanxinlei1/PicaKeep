/// 在线条目「详情全量 tags」的拉取与批量补全。
///
/// 2026-12-19 用户拍板：从在线搜索 / 网络收藏「收藏到本地」时，**所有源**
/// 一律以详情页 tags 为准（不是只补空列表），与详情页「收藏到本地」同口径；
/// 作者等其它字段不动。本文件只负责取 tags 并覆盖 `FavoriteItem.tags`。
///
/// 口径注意（`119` 调研 §3.2 / 120 §12 G4 更正确认）：
/// - **EH**：`Gallery.tags` 是 `namespace → 标签列表` 的分桶 Map，**值本身已是
///   裸标签**（`eh_main_network.dart` 解析时已取 `split(':')[1]`，namespace 只是
///   桶 key）；详情页收藏取 `data.tags.values.expand`，不剥 namespace。这里
///   `flattenDetailTags` 的 `_stripEhNamespace` 只是**兼容「值带 `namespace:`
///   前缀」形态的兜底**（真实响应通常 no-op），不是主口径。
/// - **NH**：全桶拍平——两者与**下载**口径不同，不要复用 `toBrief().tags`
///   （带 `namespace:`）/ `tags['Tags']`（仅 Tags 桶）。
/// - **JM**：要取 `JmComicInfo.tags` 全量，不能用 `FavoriteData.loadComicInfo`
///   的列表口径（只给分类）。
library;

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';

// 详情全信息的统一入口（DTO / 规范化 / 缓存 / 映射）在 `online_detail_info.dart`；
// 这里保留 tags-only 兼容 API 并 re-export 既有调用方需要的符号（搬移定义后
// `flattenDetailTags` / `resolveDetailTargetId` 仍可从本文件 import，不出现两份定义）。
export 'package:picakeep/foundation/online_detail_info.dart'
    show
        OnlineDetailInfo,
        OnlineDetailInfoFetcher,
        clearOnlineDetailInfoCache,
        fetchOnlineDetailInfo,
        flattenDetailTags,
        onlineDetailCacheKey,
        onlineDetailCanonicalTarget,
        onlineDetailInfoCacheCapacity,
        onlineDetailInfoCacheSize,
        onlineDetailInfoCacheTtl,
        onlineDetailInfoFromEh,
        onlineDetailInfoFromJm,
        onlineDetailInfoFromJs,
        onlineDetailInfoFromKomiic,
        onlineDetailInfoFromNhentai,
        onlineDetailInfoFromPicacg,
        onlineDetailInfoFromPixiv,
        peekOnlineDetailInfo,
        putOnlineDetailInfo,
        resolveDetailTargetId;

/// 每源详情 tags 取数器：**只替换「每源网络取数」这一层**，返回**已拍平**的
/// tags（失败/无能力返回 null）。
///
/// 生产传 null → [fetchOnlineDetailTags] 走默认分派（内置 6 源 + JS）；
/// 测试可注入 fake 验证批量补全、失败回退与取消。分桶拍平口径在
/// [flattenDetailTags] 里，不经过 `fetcher`，需直接单测它本身。
typedef OnlineDetailTagsFetcher = Future<List<String>?> Function(
    String sourceKey, String target);

/// 单条详情 tags 取数的超时上限；超时按失败处理（回退列表 tags，不阻断收藏）。
const Duration _detailTagsTimeout = Duration(seconds: 15);

/// 内置 6 源的 sourceKey（小写）集合。
///
/// 仅本文件 tags-only 的默认分派使用；`online_detail_info.dart` 自带等价的私有
/// 集合（两边各自独立，避免双向依赖）。
const Set<String> _builtInDetailSourceKeys = <String>{
  'picacg',
  'jm',
  'ehentai',
  'nhentai',
  'komiic',
  'pixiv',
};

/// 取一条在线条目的「详情全量 tags」；失败/超时/无能力返回 null（调用方回退
/// 列表 tags，不阻断收藏）。
///
/// [fetcher] 只替换「每源网络取数」：它接收 `(sourceKey, target)` 并返回已经
/// 拍平好的 tags（传入的是**未规范化的 trim 后 target**——本函数只做 `trim()`
/// 与空判断，不 extract id、不改写链接，协议不变）；默认实现的分派、target
/// 规范化与拍平见 [fetchOnlineDetailTagsDefaultDispatch] +
/// [resolveDetailTargetId] + [flattenDetailTags]。异常一律吞成 null（收藏不能
/// 因补标签失败而失败）。
///
/// 2026-12-20（120 §13）：`fetcher == null`（生产）走统一入口
/// [fetchOnlineDetailInfo]——同样规范化 target / 15 秒超时 / 缓存命中复用 /
/// 同 key 单飞 / 异常吞成 null；空 tags 的成功结果返回 `[]`（`null` 才表示失败）。
/// 传入 `fetcher` 时保持原直通语义（不读也不写缓存）。
Future<List<String>?> fetchOnlineDetailTags({
  required String sourceKey,
  required String target,
  OnlineDetailTagsFetcher? fetcher,
}) async {
  final key = sourceKey.trim();
  final id = target.trim();
  if (key.isEmpty || id.isEmpty) return null;
  try {
    if (fetcher != null) {
      return await fetcher(key, id).timeout(_detailTagsTimeout);
    }
    final info = await fetchOnlineDetailInfo(sourceKey: key, target: id);
    return info?.tags;
  } catch (error) {
    // 宽捕获：网络 / 解析 / JS 引擎异常与超时都按「本次没拿到」处理。
    Log.warning('OnlineDetailTags', '$key 详情 tags 获取失败: $error');
    return null;
  }
}

/// 默认分派（内置 6 源 + JS 源），不认识的来源返回 null。
///
/// 内置源**先经 [resolveDetailTargetId] 规范化 target**（与各源
/// `FavoriteData.loadComicInfo` 同口径），规范化失败直接返回 null、**不发请求**；
/// 再用规范化后的 id / 链接调各源详情接口（见 [_fetchBuiltInDetailTags]）。
/// JS 源把 `target` 交给 `JsComicIdentity.comicIdOfTarget` 剥出裸作品 id。
///
/// [builtInNetworkFetcher] 仅测试注入：替换「规范化之后、内置 6 源网络取数」
/// 一层，接收 `(sourceKey, resolvedTarget)` 返回已拍平 tags；生产传 null 走
/// 真实详情接口。JS 分支不走它（假运行时测试另测）。
@visibleForTesting
Future<List<String>?> fetchOnlineDetailTagsDefaultDispatch({
  required String sourceKey,
  required String target,
  OnlineDetailTagsFetcher? builtInNetworkFetcher,
}) async {
  final key = sourceKey.trim().toLowerCase();
  if (_builtInDetailSourceKeys.contains(key)) {
    final resolved = resolveDetailTargetId(key, target);
    if (resolved == null) return null;
    if (builtInNetworkFetcher != null) {
      return builtInNetworkFetcher(key, resolved);
    }
    return _fetchBuiltInDetailTags(key, resolved);
  }
  if (!isJsSourceKey(sourceKey)) return null;
  final jsKey = jsKeyOfSourceKey(sourceKey);
  if (jsKey == null) return null;
  final outcome = await acquireJsRuntime(jsKey);
  final runtime = outcome.runtimeOrNull;
  if (runtime == null) return null;
  final comicId = JsComicIdentity.comicIdOfTarget(target);
  if (comicId.isEmpty) return null;
  final detail = await runtime.detail(comicId);
  if (detail == null) return null;
  // JS 详情对象已由 `jsDetailFromMap` 把 Map tags 拍平（wnacg 的頁數/分類/標籤
  // 都在 `tags` 里），直接原样复制成新列表。
  return List<String>.of(detail.tags);
}

/// 用**已规范化**的 target 调各内置源的真实详情接口，并拍平 tags。
Future<List<String>?> _fetchBuiltInDetailTags(
  String key,
  String resolvedTarget,
) async {
  switch (key) {
    case 'picacg':
      final res = await PicacgNetwork().getComicInfo(resolvedTarget);
      return res.error ? null : flattenDetailTags(key, res.data.tags);
    case 'jm':
      final res = await JmNetwork().getComicInfo(resolvedTarget);
      return res.error ? null : flattenDetailTags(key, res.data.tags);
    case 'ehentai':
      // `link` 即 target（`EhGalleryBrief.id => link`）；已由
      // `normalizeEhGalleryLink` 校验为完整画廊链接。
      final res = await EhNetwork().getGalleryInfo(resolvedTarget);
      return res.error ? null : flattenDetailTags(key, res.data.tags);
    case 'nhentai':
      final res = await NhentaiNetwork().getComicInfo(resolvedTarget);
      return res.error ? null : flattenDetailTags(key, res.data.tags);
    case 'komiic':
      final res = await KomiicNetwork().getComicInfo(resolvedTarget);
      return res.error ? null : flattenDetailTags(key, res.data.tags);
    case 'pixiv':
      final res = await PixivNetwork().getComicInfo(resolvedTarget);
      return res.error ? null : flattenDetailTags(key, res.data.tags);
  }
  return null;
}

/// 一次「批量补详情 tags」的结果。
class OnlineFavoriteTagsEnrichResult {
  const OnlineFavoriteTagsEnrichResult({
    required this.items,
    required this.detailOk,
    required this.detailFailed,
    required this.cancelled,
  });

  /// 已处理的条目（取消时只含取消前处理过的部分；未取消时等于全部入参）。
  final List<FavoriteItem> items;

  /// 拿到非空详情 tags 并已覆盖 `item.tags` 的条数。
  final int detailOk;

  /// 详情失败或返回空 tags、保留原 `item.tags` 的条数。
  final int detailFailed;

  /// 是否因 `isCancelled` 提前停止。
  final bool cancelled;
}

/// 对已构造（已去重）的 [FavoriteItem] 批量补详情 tags。
///
/// 语义（120 号计划 §6.1）：
/// - 每个 item 调 [fetchOnlineDetailTags]；成功且非空 → 用详情 tags **覆盖**
///   `item.tags`（即使列表 tags 非空也覆盖，用户拍板「全源一律详情为准」）；
/// - 失败 / 空 → 保留原 `item.tags`；
/// - 串行执行并让出事件循环（同 `updateLocalFavoritesCardInfo` 先例），
///   支持 `onProgress` / `isCancelled`；
/// - 同一 `target` 只请求一次（调用方先去重；这里再兜一层，重复条目复用结果）。
///
/// `onProgress` 在开始时调用一次 `(0, total)`，每处理完一条调用一次；
/// 取消后未处理的条目不再请求、不计入返回的 `items`。
Future<OnlineFavoriteTagsEnrichResult> enrichOnlineFavoriteItemsWithDetailTags({
  required String sourceKey,
  required List<FavoriteItem> items,
  void Function(int completed, int total)? onProgress,
  bool Function()? isCancelled,
  OnlineDetailTagsFetcher? fetcher,
}) async {
  final total = items.length;
  final processed = <FavoriteItem>[];
  final fetchedByTarget = <String, List<String>?>{};
  var detailOk = 0;
  var detailFailed = 0;
  var cancelled = false;

  onProgress?.call(0, total);
  for (final item in items) {
    if (isCancelled?.call() ?? false) {
      cancelled = true;
      break;
    }
    List<String>? tags;
    if (fetchedByTarget.containsKey(item.target)) {
      tags = fetchedByTarget[item.target];
    } else {
      tags = await fetchOnlineDetailTags(
        sourceKey: sourceKey,
        target: item.target,
        fetcher: fetcher,
      );
      fetchedByTarget[item.target] = tags;
    }
    if (tags == null || tags.isEmpty) {
      detailFailed++;
    } else {
      item.tags = List<String>.of(tags);
      detailOk++;
    }
    processed.add(item);
    onProgress?.call(processed.length, total);
    // 让出事件循环：串行网络请求期间界面仍能响应取消与重绘。
    await Future<void>.delayed(Duration.zero);
  }
  return OnlineFavoriteTagsEnrichResult(
    items: processed,
    detailOk: detailOk,
    detailFailed: detailFailed,
    cancelled: cancelled,
  );
}
