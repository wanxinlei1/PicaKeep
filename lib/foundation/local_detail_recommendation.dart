/// 本地详情「相关推荐」的**来源隔离**归类层（068）。
///
/// ## 为什么需要这一层
///
/// `LocalComicDetailPage` 的候选池是 `LocalLibraryManager().getAll()` 的**全库
/// 结果**，而全库既有 Pixiv 插画、也有漫画与图集。原先的候选筛选只做
/// 「不是自己 + 名称/作者/标签相似」，**没有任何来源谓词**，于是
/// 「JM 详情推荐出 Pixiv」与「Pixiv 详情推荐出漫画」是同一个函数的两个方向。
///
/// 判据**不能**用 [DownloadType]：Pixiv / Komiic / 拷贝漫画的记录都构造成
/// [CustomDownloadedItem]，其 `type` 恒为 `other`（见 `download_model.dart`），
/// 扫描期又原样透传。唯一权威判据是数据自带的 `sourceKey`
/// （藏在 [LocalLibraryComicItem.sourceRowJson] 里），因此这里把归类做成
/// source + kind 双键。
///
/// ## 为什么是 source + kind 两个键
///
/// 同一个站点里「图集」与「漫画」是两种完全不同的浏览形态，只按 source 归一
/// 会让本地图集与漫画互相推荐。远程条目没有稳定 `sourceKey`（服务端 payload
/// 不含该字段），只能按展示标签分桶，并且**不与本地任何具名来源合并**。
///
/// ## 本文件是纯逻辑
///
/// 不直接 import 任何页面/UI 组件，`test/local_detail_recommendation_scope_test.dart`
/// 可以直接单测，不必拉起 widget 树。
library;

import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';

/// 一条推荐候选的**形态**：插画 / 图集 / 漫画。
enum LocalDetailRecommendationKind { illust, album, manga }

/// 「来源 + 形态」双键。只有两个键都相等，两条记录才可互为推荐。
class LocalDetailRecommendationScope {
  /// 构造时归一化（**068 P0 硬性②**）：`trim().toLowerCase()`。
  ///
  /// ⚠️ **不能写成 const 构造**：归一化必须在构造体内完成，否则每个调用点都要
  /// 自己记得 lowercase。`'Komiic'`（写入侧真实形态）与 `'komiic'`
  /// （[ComicSource.key] 与注册表形态）差一个大小写，漏一处就是
  /// 「Komiic 详情永远零候选」——静默、无报错。
  LocalDetailRecommendationScope({
    required this.kind,
    required String sourceKey,
  }) : sourceKey = sourceKey.trim().toLowerCase();

  final LocalDetailRecommendationKind kind;

  /// 归一化后的来源标识（小写、无首尾空白）。
  ///
  /// 归类函数保证不会产出空串（最后一步落到 `'other'` 桶）；
  /// 允许构造空串只是为了单测能直接构造非法输入。
  final String sourceKey;

  bool matches(LocalDetailRecommendationScope other) =>
      kind == other.kind && sourceKey == other.sourceKey;

  @override
  String toString() => '${kind.name}:$sourceKey';
}

LocalDetailRecommendationScope _scopeOf(
  LocalDetailRecommendationKind kind,
  String sourceKey,
) =>
    LocalDetailRecommendationScope(kind: kind, sourceKey: sourceKey);

/// 条目归到哪个「来源 + 形态」。容忍老记录；**不负责**「能不能打开某个详情」。
///
/// 规则顺序即优先级，**不得调换**：
///
/// 1. **Pixiv（P0 硬性①）**：`isPixivDownloadRecord` 为真，**或**本地库行是
///    `LocalLibraryComicItem` 且 `originalId` 以 `pixiv` 开头（大小写不敏感）。
///    第 2 个分支是给「`sourceRowJson` 缺失/坏」的老行用的兜底：
///    `isPixivDownloadRecord` 对本地库条目只读 `sourceRowJson`，坏行会返回
///    false，只留第一个分支的话老 Pixiv 行会重新混进漫画推荐，且没有任何报错。
///
///    ⚠️ 兜底**只能用 `originalId`，不能用 `item.id`**：后者是
///    `local_download::<source>::<rawId>` 复合 id，前缀判据恒不命中。
///    两个分支缺一不可：只留第二个，正常 Pixiv 行会被前缀判据漏掉
///    （`originalId` 也可能是非 `pixiv` 形态的历史值）。
///
/// 2. **图集/压缩包**：本地库的 `isAlbum`（含 `local_album::` / `local_archive::`
///    与「图集」展示名）、远程的自定义图集根/压缩包、或 [DownloadType.favorite]
///    → `album`，sourceKey 本地为 `local_album`、远程为 `remote_album`
///    （两种形态互不合并：远程图集解压不了、本地图集读不了）。
///
/// 3. **远程漫画**：`(manga, 'remote:' + 归一化标签)`，标签取
///    `metadataSourceDisplayName`，空则 `sourceTitle`，再空则空串。
///    **不与本地任何源合并**。
///
///    ⚠️ 已知边界（P1-2）：远程按标签分桶，**跨根同标签会合并**；这是目前唯一
///    稳定信号（服务端 payload 不含 `sourceKey`），改它需要服务端补字段（P2）。
///
/// 4. **本地漫画**：`(manga, sourceKey)`。sourceKey 优先级：
///    ① `sourceRowJson` 还原出的自定义记录的 `sourceKey`（覆盖 Komiic / 拷贝 /
///    `custom_*`）→ ② [sourceKeyForDownloadType]（覆盖 jm / picacg / nhentai /
///    ehentai / hitomi / htmanga）→ ③ `'other'`。
///
///    **`'other'` 桶是显式决策**：所有「来源未知」的扫描项（
///    [ScannedDownloadedComic] 等）共用一个桶、可以互相推荐。理由：它们本来就是
///    同一 App 扫描出来的同形态条目，没有可核验的来源；若一项一桶，扫描型用户的
///    相关推荐会永远是空。**不要**把它当成漏洞「修」成一个条目一个桶。
LocalDetailRecommendationScope localDetailRecommendationScopeOf(
  DownloadedItem item,
) {
  // 1. Pixiv。先于图集判定：Pixiv 记录永远不是 local_album / local_archive
  //    （managed 下载 id 是 local_download::…），此顺序只是防将来 id 形态变化。
  if (isPixivDownloadRecord(item) || _hasPixivOriginalIdPrefix(item)) {
    return _scopeOf(LocalDetailRecommendationKind.illust, 'pixiv');
  }

  // 2. 图集 / 压缩包。
  if (item is LocalLibraryComicItem && item.isAlbum) {
    return _scopeOf(LocalDetailRecommendationKind.album, 'local_album');
  }
  if (item is RemoteLibraryComicItem &&
      (item.isCustomLibraryRoot || item.isArchive)) {
    return _scopeOf(LocalDetailRecommendationKind.album, 'remote_album');
  }
  if (item.type == DownloadType.favorite) {
    return _scopeOf(
      LocalDetailRecommendationKind.album,
      item is RemoteLibraryComicItem ? 'remote_album' : 'local_album',
    );
  }

  // 3. 远程漫画：只能按展示标签分桶，且不与本地合并。
  if (item is RemoteLibraryComicItem) {
    final label = item.metadataSourceDisplayName.trim().isNotEmpty
        ? item.metadataSourceDisplayName.trim()
        : item.sourceTitle.trim();
    return _scopeOf(LocalDetailRecommendationKind.manga, 'remote:$label');
  }

  // 4. 本地漫画。
  final customKey = customDownloadedRecordOfItem(item)?.sourceKey ?? '';
  if (customKey.trim().isNotEmpty) {
    return _scopeOf(LocalDetailRecommendationKind.manga, customKey);
  }
  final typedKey = sourceKeyForDownloadType(item.type);
  if (typedKey.trim().isNotEmpty) {
    return _scopeOf(LocalDetailRecommendationKind.manga, typedKey);
  }
  return _scopeOf(LocalDetailRecommendationKind.manga, 'other');
}

/// 老 Pixiv 行的兜底判据：**只看 `originalId` 前缀**。
///
/// 复合 `item.id`（`local_download::<source>::<rawId>`）前缀恒不命中，
/// 拿它当兜底等于没有兜底（见 `local_library_illust_view.dart:383-386` 的教训）。
bool _hasPixivOriginalIdPrefix(DownloadedItem item) =>
    item is LocalLibraryComicItem &&
    item.originalId.trim().toLowerCase().startsWith('pixiv');

/// 当前条目的推荐候选是否只能是本人（自排除，逻辑与现状**逐字等价**）。
///
/// 三项：同 `id`、同 `name`、候选是本地库行且其 `originalId` 等于当前项的
/// `id` / `name`。注意第三项**只看候选一侧**：当前项是 [LocalLibraryComicItem]、
/// 候选是具体子类时并不排除（与改动前一致，放宽会改变既有推荐集）。
bool isSameLocalDetailRecommendationItem(DownloadedItem a, DownloadedItem b) =>
    a.id == b.id ||
    a.name == b.name ||
    (b is LocalLibraryComicItem &&
        (b.originalId == a.id || b.originalId == a.name));

/// 一条候选是否可进入当前条目的推荐列表（自排除 + 同源同形态）。
bool isLocalDetailRecommendationCandidate({
  required DownloadedItem current,
  required DownloadedItem candidate,
}) {
  if (isSameLocalDetailRecommendationItem(current, candidate)) {
    return false;
  }
  return localDetailRecommendationScopeOf(candidate)
      .matches(localDetailRecommendationScopeOf(current));
}

/// 从 `download.db` 该行的 `json` 列还原具体子类实例（信息区 / 在线入口同款）。
///
/// 解析失败（空串 / 老式行 / 坏 JSON）返回 null —— 调用方必须静默回退。
/// 页面侧保留原名包装 `restoreConcreteDownloadedRecord`，实现只有这一份。
DownloadedItem? restoreConcreteDownloadedRecordOf(DownloadedItem comic) {
  if (comic is! LocalLibraryComicItem) {
    return null;
  }
  final rawJson = comic.sourceRowJson;
  if (rawJson == null || rawJson.trim().isEmpty) {
    return null;
  }
  try {
    return parseDownloadedItemRecordJson(comic.originalId, rawJson);
  } catch (_) {
    return null;
  }
}

/// 还原条目对应的 [CustomDownloadedItem] 具体记录；不是自定义源条目时返回 null。
///
/// 自定义源（Pixiv / Komiic / 拷贝漫画…）的 [DownloadType] 恒为 `other`，
/// **类型上无法区分来源**。可靠的身份只有数据自带的 `sourceKey`，而它在 managed
/// 加载链路上藏在 [LocalLibraryComicItem.sourceRowJson] 里。页面侧保留原名包装
/// `customDownloadedRecordOf`，实现只有这一份。
CustomDownloadedItem? customDownloadedRecordOfItem(DownloadedItem comic) {
  if (comic is CustomDownloadedItem) {
    return comic;
  }
  if (comic is LocalLibraryComicItem) {
    final restored = restoreConcreteDownloadedRecordOf(comic);
    if (restored is CustomDownloadedItem) {
      return restored;
    }
  }
  return null;
}
