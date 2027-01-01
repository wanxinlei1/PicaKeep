/// 统一「在线作品完整详情」的纯数据类型（122 号计划 T1）。
///
/// 为什么单独一个文件：120 §13 的 `OnlineDetailInfo`（收藏写回口径）只覆盖
/// title/author/cover/tags/uploader/subTitle；导入 venera 的匹配、AI 详情工具等
/// 后置主线还需要章节、简介、页数、状态、评分、时间与源特有标量。这里定义统一
/// 完整模型与取数结果类型；逐源映射留在 `online_detail_info.dart`。
///
/// 依赖方向（必须保持单向）：本文件**不** import `online_detail_info.dart`；
/// `online_detail_info.dart` import 本文件，并用 extension `OnlineComicDetailProjection`
/// 提供 `toOnlineDetailInfo()` 兼容投影。
///
/// 字段口径（详见 122 §4.1 / §5.2）：
/// - `tags`：详情全量（`flattenDetailTags` 口径：EH 裸值 / NH 全桶拍平 / 其它原样），
///   不可变；`tagCategories` 同时保留源侧分桶（EH/NH 原桶、JS 的 tags 分桶），
///   供 AI 主线需要 `namespace:tag` 形态时重建；其它源为空。
/// - `author`：单作者口径（`', '` 分隔的展示串，供「更新信息」等既有消费方）；
///   `authors`：多作者列表（Komiic/JM/EH/NH 来自源列表；单作者源为 `[author]`
///   或空）。AI 主线迁移时需适配 author 形态：AI 现有 `_ehJson` / `_nhentaiJson`
///   的 `author` 是 `List<String>`（`resolveEhAuthorsFromFlatTags(...)` /
///   `resolveNhentaiAuthors(...)`），`_jmJson.author` 是 `authors.join(' / ')`；
///   `authors` 可重建旧形态。
/// - `coverUrl` 对应旧 `OnlineDetailInfo.coverPath`（名字统一为 URL 口径）。
/// - `chapterCount` 与 `chapters.length` 通常一致；源只给计数或只给列表时按源侧
///   真实数据填（不为了对齐而编造章节）。
/// - `sourceExtras` 只放**源特有标量**（如 Pixiv 的 authorId / illustType /
///   isUgoira / viewCount / width / height）；不放鉴权信息 / 大列表 / 原始响应。
/// - `rawDetail`（[OnlineComicDetailFetchResult.rawDetail]）是单次取数的源原始
///   对象，**不入缓存**；本模型里也没有它的位置。
/// - `thumbnails`（JS 页面预览缩略图）：122 §4.1 表里 JS 行要求统一模型能表达
///   `thumbnails`，但同节类定义漏列；这里补一个可空列表字段承载
///   （`null` = 源没给预览，`[]` = 给了但为空）。仅 JS 映射填，其它源 null。
library;

/// 一条章节（id / 展示名 / 所属分组 / 是否合订本「卷」）。
///
/// 不可变值对象；上层 `chapters` 列表保序（源侧顺序）。
class OnlineComicChapter {
  const OnlineComicChapter({
    required this.id,
    required this.name,
    this.group,
    this.isBook = false,
  });

  /// 源侧章节 id（下载 / 阅读接口用）。
  final String id;

  /// 章节展示名（Komiic `displayName`、JS 源 title、JM `epNames` 等）。
  final String name;

  /// 所属分组名：仅 JS 的 `chapterGroups` 有；平铺章节 / 其它源为 null。
  final String? group;

  /// 是否合订本（「卷」）：Komiic 的 `type == 'book'`；其它源恒 false。
  final bool isBook;
}

/// 完整详情取数的失败分类（122 §4.2「失败语义」）。
enum OnlineComicDetailFailureKind {
  /// target 被该源判为无效/缺失（不发请求；改 target 才可能成功）。
  invalidTarget,

  /// 源不在统一入口支持范围（目前 = 内置 6 源 + JS 源）。
  unsupportedSource,

  /// 源在，但没实现取详情（JS `comic.loadInfo` 未实现 / runtime.detail 返回 null）。
  unsupportedDetail,

  /// 网络 / 引擎 / 解析 / 超时等失败——**重试可能有用**。
  failed,
}

extension OnlineComicDetailFailureKindMessage on OnlineComicDetailFailureKind {
  /// 失败分类的建议中文文案（调用方可直接展示，也可用结果里的 `errorMessage`）。
  String get defaultMessage => switch (this) {
        OnlineComicDetailFailureKind.invalidTarget => '作品标识无效或缺失',
        OnlineComicDetailFailureKind.unsupportedSource => '不支持的详情来源',
        OnlineComicDetailFailureKind.unsupportedDetail =>
          '该源未提供作品详情接口（comic.loadInfo）',
        OnlineComicDetailFailureKind.failed => '详情获取失败',
      };
}

/// 一次完整详情取数的结果：成功带 [detail]（+ 可选单次 [rawDetail]），失败带
/// [failureKind] 与 [errorMessage]；[fromCache] 表示是否命中完整缓存。
///
/// 不变量：
/// - [isSuccess] ⇔ [detail] != null；失败时 [failureKind] 必非 null。
/// - [retryable] ⇔ `failureKind == failed`（网络/引擎/超时类可重试）。
/// - [rawDetail] 只随本次取数返回，**不进缓存**；命中缓存 / `includeRawDetail:false`
///   时为 null。
class OnlineComicDetailFetchResult {
  const OnlineComicDetailFetchResult({
    this.detail,
    this.rawDetail,
    this.fromCache = false,
    this.failureKind,
    this.errorMessage,
  });

  /// 成功结果。`detail` 必非 null（已按入口 canonical 归一 sourceKey/target）。
  const OnlineComicDetailFetchResult.success(
    OnlineComicDetail this.detail, {
    this.rawDetail,
    this.fromCache = false,
  })  : failureKind = null,
        errorMessage = null;

  /// 失败结果；[errorMessage] 缺省取该分类的建议文案。
  OnlineComicDetailFetchResult.failure(
    OnlineComicDetailFailureKind kind, {
    String? errorMessage,
  })  : detail = null,
        rawDetail = null,
        fromCache = false,
        failureKind = kind,
        errorMessage = errorMessage ?? kind.defaultMessage;

  final OnlineComicDetail? detail;

  /// 本次取数的源原始详情对象（如 `PicacgComicItem` / `Gallery` / `JsComicDetail`）；
  /// 只随本次返回、不入缓存；仅 `includeRawDetail: true` 时由入口保留。
  final Object? rawDetail;

  /// 是否来自进程内完整详情缓存（命中时 `rawDetail` 为 null）。
  final bool fromCache;

  /// 失败分类；成功为 null。
  final OnlineComicDetailFailureKind? failureKind;

  /// 失败文案；成功为 null。
  final String? errorMessage;

  /// 是否成功（有完整详情）。
  bool get isSuccess => detail != null;

  /// 重试是否有意义（仅 `failed` 分类可重试）。
  bool get retryable => failureKind == OnlineComicDetailFailureKind.failed;
}

/// 完整详情取数器（测试注入；只替换「按源取数」这一层）。
///
/// 收到 `(sourceKey, target)`：`sourceKey` 已归一（内置源小写 / JS 源 trim 后原样
/// 保留 jsKey 大小写），`target` 为入口算出的 canonical target。返回结果应带
/// [OnlineComicDetailFetchResult.failureKind] 分类；返回 success 但 `detail == null`
/// 会被入口按「注入契约违例 → failed」处理。
///
/// 生产传 null → 默认分派（内置 6 源 + JS 源）。
typedef OnlineComicDetailFetcher = Future<OnlineComicDetailFetchResult> Function(
    String sourceKey, String target);

/// 一份在线作品的**完整详情**（122 §4.1）：章节 / 简介 / 页数 / 评分 / 时间等
/// 收藏写回之外的字段，统一由各源映射填充。
///
/// 通常用 `onlineComicDetailFromXxx(...)` 构造（不可变字段由映射保证），也可直接
/// 构造用于测试。字段口径见文件顶部；`tags` / `chapters` 等列表约定不可变。
class OnlineComicDetail {
  const OnlineComicDetail({
    required this.sourceKey,
    required this.target,
    required this.id,
    this.title,
    this.subTitle,
    this.author,
    this.authors = const <String>[],
    this.uploader,
    this.coverUrl,
    this.description,
    this.tags = const <String>[],
    this.tagCategories = const <String, List<String>>{},
    this.sourceCategories = const <String>[],
    this.originalTags = const <String>[],
    this.pageCount,
    this.chapterCount,
    this.chapters = const <OnlineComicChapter>[],
    this.status,
    this.year,
    this.updateTime,
    this.publishTime,
    this.stars,
    this.likeCount,
    this.viewCount,
    this.commentCount,
    this.favoriteCount,
    this.sourceExtras = const <String, Object?>{},
    this.thumbnails,
    required this.fetchedAt,
  });

  /// 内置源固定小写常量（`'picacg'` 等）；JS 源为 `custom_js_<jsKey>` 原样（保留
  /// jsKey 大小写）。入口返回的详情一律按入口的归一规则填。
  final String sourceKey;

  /// `onlineDetailCanonicalTarget` 规范化后的 target（不含 sourceKey）。
  final String target;

  /// 源侧 id（缺失回退 [target]；EH 为 `getGalleryId(link)`，JS 为 `comicId`）。
  final String id;

  final String? title;
  final String? subTitle;

  /// 单作者口径（`', '` 分隔的展示串，供「更新信息」等既有消费方）；多作者见
  /// [authors]。AI 主线迁移需适配 author 形态（EH/NH 旧输出是 `List<String>`、JM
  /// 旧输出是 `authors.join(' / ')`），[authors] 可重建。
  final String? author;

  /// 多作者列表：Komiic / JM 源给列表；EH / NH 解析 artist 命名空间；单作者源
  /// 为 `[author]` 或空。无则 `const []`。
  final List<String> authors;

  /// EH / JS 的「上传者」；其它源 null。
  final String? uploader;

  /// 封面 URL（对应旧 `OnlineDetailInfo.coverPath`）。
  final String? coverUrl;

  /// 简介；源未给 / 空白为 null。
  final String? description;

  /// 详情全量 tags（`flattenDetailTags` 口径；EH 裸值 / NH 全桶拍平 / 其它原样）。
  final List<String> tags;

  /// 源侧分桶标签（EH / NH 原桶、JS 的 tags 分桶；其它源空）。AI 主线需要
  /// `namespace:tag` 形态时可据此重建。
  final Map<String, List<String>> tagCategories;

  /// Pica 的 categories 或 EH 的 type，区别于标签分桶。
  final List<String> sourceCategories;

  /// Pixiv 的未翻译 tag；其余来源直接使用 tags。
  final List<String> originalTags;

  /// 页数；源未给为 null（Komiic 章节制无总页数）。
  final int? pageCount;

  /// 章节数；源未给为 null（EH/NH 单作品没有章节概念，为 null）。
  final int? chapterCount;

  /// 章节列表（保序）；无章节为 `const []`。
  final List<OnlineComicChapter> chapters;

  /// 连载 / 连载状态（Komiic 等）。
  final String? status;

  /// 年份（Komiic 等）。
  final String? year;

  /// 更新时间（字符串原样；Pixiv `uploadDate`、EH `time`、picacg `updatedAt` 等）。
  final String? updateTime;

  /// 发布时间（`uploadTime`，目前只有 JS 源可填；其它源 null）。
  final String? publishTime;

  /// 星级评分（EH / JS 等）。
  final double? stars;

  final int? likeCount;
  final int? viewCount;
  final int? commentCount;
  final int? favoriteCount;

  /// 源特有标量（Pixiv 的 authorId / illustType / isUgoira / viewCount / width /
  /// height）；不放鉴权 / 大列表 / raw。
  final Map<String, Object?> sourceExtras;

  /// JS 页面预览缩略图：`null` = 源没给预览；`[]` = 给了但为空。仅 JS 映射填。
  final List<String>? thumbnails;

  /// 取数时间（映射函数缺省 `DateTime.now()`，测试可注入）。
  final DateTime fetchedAt;

  /// 返回一份只替换 `sourceKey` / `target` 的副本（入口把身份归一到 canonical 时用）。
  OnlineComicDetail copyWithIdentity({
    required String sourceKey,
    required String target,
  }) =>
      OnlineComicDetail(
        sourceKey: sourceKey,
        target: target,
        id: id,
        title: title,
        subTitle: subTitle,
        author: author,
        authors: authors,
        uploader: uploader,
        coverUrl: coverUrl,
        description: description,
        tags: tags,
        tagCategories: tagCategories,
        sourceCategories: sourceCategories,
        originalTags: originalTags,
        pageCount: pageCount,
        chapterCount: chapterCount,
        chapters: chapters,
        status: status,
        year: year,
        updateTime: updateTime,
        publishTime: publishTime,
        stars: stars,
        likeCount: likeCount,
        viewCount: viewCount,
        commentCount: commentCount,
        favoriteCount: favoriteCount,
        sourceExtras: sourceExtras,
        thumbnails: thumbnails,
        fetchedAt: fetchedAt,
      );
}
