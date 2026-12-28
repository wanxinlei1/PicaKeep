import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/preview_adapter.dart';
import 'package:picakeep/comic_source/js_source/runtime_ops.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/components/grouped_episode_list.dart';
import 'package:picakeep/components/js_comic_detail_sections.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log_query.dart' show AppLogSanitizer;
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart';
import 'package:picakeep/pages/online_comic/download_feedback.dart';
import 'package:picakeep/pages/online_comic/local_favorite_actions.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_components.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_logic.dart';
import 'package:picakeep/pages/online_comic/platform_favorite_panel.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:share_plus/share_plus.dart';

import 'base_online_comic_page.dart';

/// JS 源的通用详情页。
///
/// ## 这一页负责什么
///
/// 把 venera 式 `ComicDetails`（[JsComicDetail]）的全部可用字段渲染成与内置源
/// 同等的详情页。页面本体只做三件事：
///
/// 1. **数据适配**：实现 [BaseOnlineComicPage] 的 `extractXxx()`，把 JS 模型的
///    字段翻译成基类认识的普通值；
/// 2. **能力接线**：阅读 / 下载 / 收藏 / 标签搜索分别接到哪些现有设施
///    （阅读器、本地收藏、搜索页）；
/// 3. **区块插槽**：分组章节、补充信息行、作者/更新时间、统计项、标签分组，
///    这些在基类里没有固定位置的区块，通过钩子挂进去。
///
/// ## 为什么不写源分支
///
/// 任何「这个源才有的东西」都只能由**数据是否为空**决定：`chapterGroups` 空 →
/// 平铺章节；`tagCategories` 空 → 用平铺 `tags`；`recommendation` 空 → 不渲染
/// 推荐区。源之间没有 `if (sourceKey == ...)`，新装的源自动获得全部能力。
///
/// ## 字段为空时的降级口径
///
/// | 字段 | 为空时 |
/// |---|---|
/// | `uploader` / `updateTime` | 整行不渲染（`JsUploaderRow` 返回 0 尺寸） |
/// | `likesCount` / `commentCount` | 不出现在统计行 |
/// | `chapterGroups` | 退回 `chapters` 平铺网格 |
/// | `recommendation` | 推荐区整块不出现 |
/// | `tagCategories` | 用平铺 `tags`（归一成空分类名的一条） |
///
/// 「为空」一律按 `null` 或空串/空集合处理，页面里不出现「未知」「暂无」占位。
class JsComicPage extends BaseOnlineComicPage<JsComicDetail> {
  const JsComicPage(this.runtime, this._target, {super.key});

  final JsSourceRuntime runtime;
  final String _target;

  // 旧入口可能直接传历史 target。详情、重试、预览与状态键必须共用站点 ID。
  String get comicId => JsComicIdentity.comicIdFor(sourceKey, _target) ?? '';

  /// 详情加载：成功直接给数据；失败时把**真实原因**交给统一错误视图。
  ///
  /// ## 为什么这里要分类（而不是继续报「详情为空」）
  ///
  /// `runtime.detail` 已经把异常如实抛出来了（见 `runtime_ops.dart` 的说明），
  /// 但 `BaseOnlineComicPage` 的错误视图只认 `Res` 的三个通道
  /// （errorMessage / errorCode / statusCode）。分类必须在**这一层**做：
  /// 只有这里既拿得到原始异常，又知道它是 JS 源详情调用。
  ///
  /// 分类结果按「首行提示 + 换行 + 原始文本」写进 `errorMessage`：
  /// 首行让 `foundation/online_source_error` 精确还原分类并挑标题/文案/按钮，
  /// 其余进诊断详情（用户可复制给开发者）。**不能**只留分类不留原文——
  /// 原文是判断「源该修哪一行」的唯一依据。
  @override
  Future<Res<JsComicDetail>> loadData() async {
    if (comicId.isEmpty) {
      return const Res.error(
        '作品标识缺失或与当前来源不匹配，请从搜索结果重新打开。',
        errorCode: ResErrorCode.invalidArgument,
      );
    }
    try {
      final detail = await runtime.detail(comicId);
      if (detail == null) {
        // 只有「源没有实现 comic.loadInfo」会走到 null：能力缺口，不是网络问题。
        return Res.error(
          _jsDetailCapabilityMissing.resMessage,
          errorCode: ResErrorCode.unsupported,
        );
      }
      return Res(detail);
    } catch (error) {
      final failure = jsDetailFailureFromError(error);
      return Res.error(
        failure.resMessage,
        errorCode: failure.errorCode,
        statusCode: failure.statusCode,
      );
    }
  }

  /// 同源同作品共用一个状态，避免多开详情页时互相覆盖。
  @override
  String get tag => '${runtime.prefixedSourceKey}:$comicId';

  @override
  String get id => comicId;

  /// 必须用带 `custom_js_` 前缀的 key：搜索、图片与收藏都按 SourceKey 归档。
  @override
  String get sourceKey => runtime.prefixedSourceKey;

  @override
  String get source => runtime.record.name;

  // ==========================================================
  // 数据适配
  // ==========================================================

  @override
  String? extractTitle(JsComicDetail data) => data.title;

  @override
  String? extractCover(JsComicDetail data) => data.cover;

  /// 副标题 / 作者名（venera `ComicDetails.subtitle`）。
  ///
  /// ⚠️ **这个 override 目前没有渲染效果**：基类
  /// `BaseOnlineComicPage._buildInfoSection` 从不调用 `extractSubTitle`（全库
  /// 零调用点，只有 9 个 override）。作者实际是通过 [buildInfoDetails] 里的
  /// `JsUploaderRow(author:)` 画在「标题正下方第 1 行」的——那是基类给
  /// `buildInfoDetails` 的唯一落点，位置与 venera 的 `✍ 作者` 一致。
  ///
  /// 保留它是因为它是基类契约的一部分（将来基类接线时会直接生效），
  /// **不要**据此认为「作者已经显示了」而删掉 [buildInfoDetails] 里的 author。
  @override
  String? extractSubTitle(JsComicDetail data) => data.subTitle;

  @override
  String? extractDescription(JsComicDetail data) => data.description;

  @override
  int? extractPages(JsComicDetail data) => data.maxPage;

  @override
  int? extractLikes(JsComicDetail data) => data.likesCount;

  @override
  int? extractComments(JsComicDetail data) => data.commentCount;

  /// 分组标签；分组为空时退到平铺 `tags`。
  ///
  /// 空分类名（平铺标签）刻意保留成 `''` 而不是折成「标签」：分组标签区会跳过
  /// 空分类名的标题 chip，折成中文名会让「平铺标签」看起来像一个源给出的分组名。
  @override
  Map<String, List<String>>? extractTags(JsComicDetail data) {
    if (data.tagCategories.isNotEmpty) return data.tagCategories;
    if (data.tags.isNotEmpty) return {'': List<String>.of(data.tags)};
    return null;
  }

  /// 章节显示名（1-based 序号 → 名字），**顺序即 `chapters` 的顺序**。
  ///
  /// ⚠️ 这是阅读链路的索引基准：`JsReadingData.loadEpNetwork(ep)` 取
  /// `chapters.keys.elementAt(ep - 1)`。任何「按分组重排」的做法都会让本列表与
  /// `chapters` 的顺序错位，从而打开错的章节。分组只改**展示**，见
  /// [buildEpisodesSectionOverride]。
  ///
  /// **无章节（单本漫画）返回 `null`**：基类只在
  /// `episodes != null && episodes.isNotEmpty` 时渲染章节区
  /// （`base_online_comic_page.dart`），返回 `null` 让整块**不出现**——
  /// 而不是显示一块空列表或「未命名章节」。单本的「阅读 / 下载」按钮照常可用，
  /// 语义是「整本」。
  @override
  List<String>? extractEpisodes(JsComicDetail data) {
    if (data.chapters.isEmpty) return null;
    // 与下载落库 / 阅读器章节标题同一口径（[jsChapterDisplayName]）：空标题
    // 退化成序号名。若这里留「未命名章节」，用户在选择下载面板里看到的名字
    // 会与下载完成后列表里的名字对不上。
    return [
      for (var index = 0; index < data.chapters.length; index++)
        jsChapterDisplayName(data.chapters.values.elementAt(index), index + 1),
    ];
  }

  /// 剥隐藏链接的实现放在 `models.dart` 的 [stripJsHiddenLinks]。
  ///
  /// 为什么上移：下载队列落库的章节名、阅读器里的章节标题与本章节格子用的是
  /// 同一批 `chapters` 值，剥法一旦在两处各写一份，用户会在三个地方看到三种
  /// 标题。这里保留薄封装只是为了让本页的调用点读起来仍然表达「显示名」。
  static String _stripHiddenLinks(String raw) => stripJsHiddenLinks(raw);

  /// 分组章节 → 组内章节的**全局** 1-based 序号。
  ///
  /// 返回 null 表示「不需要分组视图」：
  /// - `chapterGroups` 为空 → 源本来就没有分组；
  /// - 只有一个非空组 → 分组标题毫无信息量，不如直接平铺。
  ///
  /// 组的呈现顺序：先按 `chapterGroups` 的顺序输出各组，再补给「没有出现在任何
  /// 组里」的章节（源只分了部分章节时）。补出来的章节单独成一组排在最后，
  /// 否则它们会从页面上凭空消失——看起来像章节丢了。
  List<EpisodeGroup>? _episodeGroups(JsComicDetail data) {
    if (data.chapterGroups.isEmpty) return null;
    final globalIndex = <String, int>{};
    var next = 1;
    for (final chapterId in data.chapters.keys) {
      globalIndex[chapterId] = next++;
    }
    if (globalIndex.isEmpty) return null;

    final groups = <EpisodeGroup>[];
    final seen = <int>{};
    for (final entry in data.chapterGroups.entries) {
      final episodes = <int>[];
      for (final chapterId in entry.value) {
        final ep = globalIndex[chapterId];
        // 组里出现了 chapters 里不存在的 id：跳过。这类脏数据在源解析失败时可能
        // 出现，画出来只会得到一个点了没反应的空格子。
        if (ep == null || !seen.add(ep)) continue;
        episodes.add(ep);
      }
      if (episodes.isNotEmpty) {
        groups.add(EpisodeGroup(name: entry.key, episodes: episodes));
      }
    }
    final ungrouped = [
      for (final ep in globalIndex.values)
        if (!seen.contains(ep)) ep
    ];
    if (ungrouped.isNotEmpty) {
      groups.add(EpisodeGroup(name: '', episodes: ungrouped));
    }
    // 只有一个组时分组没有意义（组名 + 一整个列表 = 平铺列表多一行标题）。
    if (groups.length <= 1) return null;
    return groups;
  }

  // ==========================================================
  // 区块插槽
  // ==========================================================

  /// 信息区的补充行：作者 / 上传者 / 上传时间 / 更新时间。
  ///
  /// ## 落点与 venera 的对应关系（用户按截图逐项核对过）
  ///
  /// 基类 `_buildInfoSection` 的渲染顺序是：
  /// `标题 → buildInfoDetails → 🌐 来源行 → 页数 → 统计行`。
  /// 所以本插槽天然落在**标题正下方第 1 行**，正好承载 venera 的 `✍ 作者`；
  /// 来源行（🌐 源名）紧随其后，再往下才是上传者 chip 与两个时间。
  ///
  /// ```
  /// [だいおん] 天羽真白はニセモノ天使…   ← 标题
  /// ✍ 飞鸟                            ← 本插槽：作者（author）
  /// 🌐 绅士漫畫                        ← 基类：来源
  /// [上传者 飞鸟]                       ← 本插槽末行：上传者 chip
  /// ```
  ///
  /// ## 作者**只能**在这里画
  ///
  /// `extractSubTitle` 目前是**死代码**（基类从没调用它，见该 override 的注释），
  /// 所以 `subTitle` 不在这里画就哪都不显示。反过来，**不要**在别处再画一遍
  /// `subTitle`——那才会变成用户看到的「同一个名字出现两次」。
  /// 上传者（[JsUploaderRow.uploader]）与作者同名时照样画：venera 就是两处都显示。
  ///
  /// ## 为什么上传时间单独一行
  ///
  /// 统计行是「数字 + 图标」的口径（`OnlineComicStat` 的 `value` 是可搜索的原文
  /// 值），时间串塞进去会让「12 页 / 3.4k / uploadTime」这种混排出现，也会和基类
  /// 在同一行放两个时间串的宽度打架。与更新时间同处「元信息行」语义最贴近 venera
  /// 信息区的排法（Upload Time / Update Time 各一行）。
  @override
  Widget? buildInfoDetails(BuildContext context, JsComicDetail data) {
    // ⚠️ 这里**只放作者**（`subTitle`）。上传者**不在这里**——本插槽的落点是
    // 「标题正下方」，上传者放这儿会变成「标题 → 上传者 → 源名」（2026-12-12
    // 真机就是这样，用户要求「应该在信息区」）。上传者由 `JsTagsSection`
    // 渲染在「信息」区最后一行（见 `buildTagsSectionOverride`）。
    final row = JsUploaderRow(
      // 作者：`subTitle` 是**唯一**的数据源（模型里没有 author 字段）。
      author: data.subTitle,
      updateTime: data.updateTime,
      uploadTime: data.uploadTime,
    );
    // 各项都为空时组件自己也不画，但返回 null 能让基类连 SizedBox 都不占，
    // 避免标题下多出一段空白间距。
    final hasAny = data.subTitle.trim().isNotEmpty ||
        (data.updateTime?.trim().isNotEmpty ?? false) ||
        (data.uploadTime?.trim().isNotEmpty ?? false);
    return hasAny ? row : null;
  }

  /// 信息区统计行的补充项：页数与点赞/评论的**精确值**。
  ///
  /// 页数基类已自带（`extractPages`），这里**不重复加**：重复会让同一行出现
  /// 两个「12 页」。点赞/评论基类只用于操作栏的点赞按钮标签与评论入口，
  /// 信息区没有展示，所以在这里补。
  @override
  List<OnlineComicStat>? buildInfoStats(BuildContext context, JsComicDetail data) {
    final likes = data.likesCount;
    final comments = data.commentCount;
    final stats = <OnlineComicStat>[
      if (likes != null && likes >= 0)
        OnlineComicStat(
          icon: Icons.thumb_up_outlined,
          displayText: formatJsCount(likes),
          // 显示值被缩写成「1.2万」时，长按/悬停给出精确值；
          // 一万以下显示值就是精确值，不该再套一层 tooltip（等于什么都没说）。
          tooltip: likes >= 10000 ? '点赞 $likes' : null,
        ),
      if (comments != null && comments >= 0)
        OnlineComicStat(
          icon: Icons.chat_bubble_outline,
          displayText: formatJsCount(comments),
          tooltip: comments >= 10000 ? '评论 $comments' : null,
        ),
    ];
    if (stats.isEmpty) return null;
    return stats;
  }

  /// 页面预览区（venera `ComicDetails.thumbnails` + `comic.loadThumbnails`）。
  ///
  /// ## 为什么要这一块
  ///
  /// venera 的详情页有「Preview」缩略图墙，点任意一页直接跳到阅读器对应页；
  /// 本仓此前只有内置 eh / 声明式源有（`BoundedComicPreview`），JS 源完全没有。
  ///
  /// ## 数据来源
  ///
  /// `comic.loadInfo` 可以自带一批 `thumbnails`（通常只有首屏几张），其余靠
  /// `comic.loadThumbnails(id, next)` 带游标续取。两边的数据形态不同（venera 是
  /// 纯 URL 数组、本仓是带页码/裁切的 `ComicPreviewEntry`），转换在
  /// `preview_adapter.dart` 的 `jsThumbnailsToPreviewDocument`，这里只负责接线。
  ///
  /// ## 什么时候渲染、什么时候不渲染
  ///
  /// 与 venera `buildThumbnails()` 同一条件：`thumbnails != null ||
  /// 源实现了 comic.loadThumbnails`。**只实现 `loadThumbnails`、`loadInfo` 不给
  /// thumbnails 的源也要渲染**（ehentai.js 就是这样：首批为空，翻到最后一页时
  /// 由分页填充）。`loadInfo` 给了空数组也照常渲染，由组件显示「暂无」。
  ///
  /// ## 累计偏移放哪
  ///
  /// 续取时页码必须接着已取条数往下数，而本方法**每次父级 notify 都会重跑**
  /// （基类 `_buildContent` 在 `StateController.update()` 后重新调用），闭包里的
  /// 局部变量每批都会归零。所以「游标 + 已取条数」编码进
  /// [ComicPreviewDocument.next]（[JsPreviewCursor]），由组件当作 opaque 游标
  /// 携带：本页每次只做无状态解码，抗重建。
  @override
  bool get fullBleedAfterDescription => true;

  @override
  Widget? buildSectionAfterDescription(
      BuildContext context, JsComicDetail data) {
    final canPage = _canLoadThumbnails();
    // venera 的渲染条件：有首批，或源实现了分页加载。
    if (data.thumbnails == null && !canPage) return null;
    final first = data.thumbnails ?? const <String>[];
    final scope = '${runtime.prefixedSourceKey}:$comicId';
    // 首批的游标 = (源游标 null, 偏移 0)。**无条件**给：源只实现了
    // loadThumbnails 时首批为空，组件必须有一个非 null 的 `next` 才会在最后一页
    // 预取；`encode(allowEmptyNext: true)` 正是为这个情形准备的。
    final firstCursor =
        const JsPreviewCursor(offset: 0).encode(allowEmptyNext: true)!;
    return BoundedComicPreview(
      key: ValueKey('js-preview-$scope'),
      document: ComicPreviewDocument(
        jsThumbnailsToPreviewDocument(first, startIndex: 0).entries,
        next: canPage ? firstCursor : null,
      ),
      scope: scope,
      currentScope: () => '${runtime.prefixedSourceKey}:$comicId',
      // 点击缩略图 → 阅读器跳到**该页**（首页章节）。
      //
      // ⚠️ 不能走 `onRead(context, data, ep: page)`：`ComicReadingPage(readingData,
      // initialPage, initialEp)` 的第二参才是页码，把 page 当 `ep` 传会打开
      // 「第 N 章第 1 页」。见 [readPreviewPage]。
      onRead: (page) => readPreviewPage(context, data, page),
      // 不给 `loadThumbnail`：让组件走默认的 `OnlineImageManager` 路径。
      //
      // ## 为什么不接 `comic.onImageLoad`
      // 源可以给缩略图加防盗链头，但那条路径要把 `loadImageBytes` 的字节手工包成
      // `StreamImageLoadResult.stream`，中间还要处理取消与解码上限——组件默认
      // 路径已经做了这些。而声明了 `onImageLoad` 的源里，真正需要给**缩略图**
      // 加头的极少（多数只在章节原图上要 Referer）。权衡下来先走默认路径；真机
      // 遇到缩略图 403 再按那个源的实际情况补。
      headers: (_) => const <String, String>{},
      loadDocumentWithAbort: canPage
          ? (cursor, abort) async {
              final decoded = JsPreviewCursor.decode(cursor);
              final page = await runtime.thumbnails(
                comicId,
                next: decoded.next,
              );
              // `hasPath` 已过滤「源没实现」，走到 null 只能是真实失败：抛错让
              // 组件显示「重试」，而不是静默当成「到底了」停在一屏空白上。
              if (page == null) throw StateError('预览分页不可用');
              // 偏移按**源给的条数**推进（含不可用 URL）：页码锚在源的页序上。
              final nextCursor = JsPreviewCursor(
                next: page.next,
                offset: decoded.offset + page.thumbnails.length,
              ).encode();
              final batch = jsThumbnailsToPreviewDocument(
                page.thumbnails,
                startIndex: decoded.offset,
              );
              return ComicPreviewDocument(batch.entries, next: nextCursor);
            }
          : null,
    );
  }

  /// 源是否实现了 `comic.loadThumbnails`（venera 的预览渲染条件之一）。
  bool _canLoadThumbnails() {
    try {
      return runtime.host.hasPath('__jsSource', 'comic.loadThumbnails');
    } catch (_) {
      // 引擎已释放等极端情况：当作没有分页能力，至少不把异常抛进 build。
      return false;
    }
  }

  /// 标签区：分组标签 + 平铺兜底（详见 [extractTags]），可选星级与中文翻译。
  ///
  /// ## 为什么星级挂在这里，而不是 [buildCustomSection]
  ///
  /// 基类两个钩子的落点（`base_online_comic_page.dart` 的 `_buildContent`）：
  /// - `buildCustomSection`：在**标签区之后**（顺序是 信息 → 操作栏 → 标签区 →
  ///   自定义区块 → 简介），内置 eh 用它挂 `_EhRatingSection`。放星级的话它会
  ///   排在标签下面、简介上面，与它「作品整体评分」的语义不搭——用户扫完标签
  ///   才看到星级，而这个数字应该和「这是哪部作品」一起被读到；
  /// - `buildInfoDetails`：在**信息区标题下方**，但它是一行紧凑的元信息
  ///   （作者 / 时间），塞 5 个星标 + 两位小数会把那一行撑高，且与内置源
  ///   「星级自成一行、在信息区内」的观感不一致。
  ///
  /// 所以由标签区自己带一行评星（`JsTagsSection.stars`）：它落在基类的「信息」
  /// 标题之下、标签 chips 之上，正是 venera 信息区里「标题 → 评分 → 标签」的
  /// 顺序；也不需要动基类或 `online_comic_page_components.dart`（另一会话正在改）。
  ///
  /// ## 翻译开关
  ///
  /// `enableTagsTranslate` 走 [ComicSource.jsTagsTranslateEnabledFor]：纯内存读
  /// 安装索引，不建引擎。只有 ehentai / hitomi / nhentai 这类源声明 true，
  /// 其余源（含没声明与老索引）都是 false，显示原文，与 venera 缺省一致。
  ///
  /// 选了「给 [JsTagsSection] 加 `enableTranslation` 参数」而不是改用
  /// `OnlineComicTagsSection`：后者会把 `pages/` 下的组件拽进本页（`pages/` →
  /// `pages/` 依赖），还会丢掉 [JsTagsSection] 的空分类名不画 chip、
  /// `categoryIsTag` 这两个 JS 源特性。
  @override
  Widget? buildTagsSectionOverride(
    BuildContext context,
    JsComicDetail data,
    Map<String, List<String>> tags,
  ) {
    return JsTagsSection(
      tags: tags,
      // 源没实现 search.load 时不能给回调：给了就是一个点了没反应的标签，
      // 比不能点更糟（用户会以为搜索失败）。能力探测走运行时，不写源名分支。
      onTagTap: _canSearch() ? (tag, category) => onTagTap(context, tag, category) : null,
      enableTranslation: ComicSource.jsTagsTranslateEnabledFor(sourceKey),
      stars: data.stars,
      // 上传者：信息区最后一行（venera 的 `buildTag(text: 'Uploader')` 位置）。
      // ⚠️ 不能挪回 `buildInfoDetails`——那是「标题正下方」，2026-12-12 真机
      // 验证过会渲染成「标题 → 上传者 → 源名」，用户明确要求放信息区。
      uploader: data.uploader,
    );
  }

  /// 章节区：有分组用分组视图，没有则交给基类的平铺网格。
  ///
  /// ⚠️ 分组视图**不改变** `extractEpisodes` 的顺序，只改变分组边界：
  /// 每个组的 `episodes` 存的是全局 1-based 序号，点击原样回传 `onEpisodeTap(ep)`，
  /// 阅读器仍按 `chapters.keys.elementAt(ep - 1)` 取章节。
  @override
  Widget? buildEpisodesSectionOverride(
    BuildContext context,
    JsComicDetail data, {
    required List<String> episodes,
    required void Function(int ep) onEpisodeTap,
  }) {
    final groups = _episodeGroups(data);
    if (groups == null) return null;
    return GroupedEpisodeList(
      groups: groups,
      // 全局序号是 1-based：episodes[ep-1]。这里越界兜底成「第 N 章」而不是
      // 抛错——数据层与展示层短暂不一致时页面必须还能看。
      labelOf: (ep) =>
          ep >= 1 && ep <= episodes.length ? episodes[ep - 1] : '第 $ep 话',
      subtitle: '按源提供的分组展示；点击进入对应章节',
      onEpisodeTap: onEpisodeTap,
    );
  }

  /// 「继续阅读」快捷条：本地历史里有进度且不是第 1 话时才出现。
  ///
  /// 为什么放在操作栏上方而不是替换主按钮：见 `JsContinueReadingBar` 的注释
  /// （主按钮语义必须稳定）。历史读取失败一律当作「没有进度」，不弹错：
  /// 这只是锦上添花的入口，不能因为它让整页进入错误态。
  @override
  Widget? buildSecondaryActions(
    BuildContext context,
    OnlineComicPageLogic<JsComicDetail> logic,
    JsComicDetail data,
  ) {
    if (data.chapters.length < 2) return null;
    return _ContinueReadingBar(
      readingTarget: JsReadingData(runtime, data).id,
      chapterCount: data.chapters.length,
      chapterLabel: (ep) =>
          ep >= 1 && ep <= data.chapters.length
              ? _stripHiddenLinks(data.chapters.values.elementAt(ep - 1))
              : '',
      onRead: (ep) => onRead(context, data, ep: ep),
    );
  }

  // ==========================================================
  // 推荐（数据结构未定，保守处理）
  // ==========================================================

  /// 推荐项。
  ///
  /// ⚠️ **不直接使用 `data.recommendation`**：它的类型是
  /// `List<Map<String, dynamic>>`，`jsDetailFromMap` 只做了「只保留 Map 项、
  /// 键统一为字符串」，**没有规定键名**（venera 文档里 `recommend` 的条目形状
  /// 是自由 Map）。没有键名契约就写死的 `['id']` / `['cover']` 取值，在源实际
  /// 用了别的键名时会渲染出一格空格子，而且看起来像「加载失败」。
  ///
  /// 因此这里只在**能从数据里确认**一个条目同时带 id 与标题时才转成基类认识的
  /// 推荐项；确认不了就当没有推荐（整块不渲染）。键名候选覆盖常见写法
  /// （`id` / `comicId` / `comic_id`，`title` / `name`，`cover` / `coverUrl` /
  /// `image`），并且全部走字符串容错——不假设值是 String。
  @override
  List<OnlineComicRecommendation>? extractRecommendation(JsComicDetail data) {
    if (data.recommendation.isEmpty) return null;
    final items = <OnlineComicRecommendation>[];
    for (final raw in data.recommendation) {
      final id = _firstNonEmpty(raw, const ['id', 'comicId', 'comic_id', 'target']);
      final title =
          _firstNonEmpty(raw, const ['title', 'name', 'comicTitle', 'comic_title']);
      // id 与标题缺一不可：只有 id 的格子点了能进详情但看不出是什么作品；
      // 只有标题的格子点了没地方去。两种都不该占位。
      if (id == null || title == null) continue;
      items.add(OnlineComicRecommendation(
        id: id,
        title: title,
        cover: _firstNonEmpty(
              raw,
              const ['cover', 'coverUrl', 'cover_url', 'image', 'imageUrl'],
            ) ??
            '',
        subTitle: _firstNonEmpty(raw, const ['subTitle', 'subtitle', 'author']),
      ));
    }
    return items.isEmpty ? null : items;
  }

  @override
  void onRecommendationTap(
      BuildContext context, JsComicDetail data, int index) {
    final items = extractRecommendation(data);
    if (items == null || index < 0 || index >= items.length) return;
    final target = items[index].id;
    // 用同一个源打开推荐作品：推荐是「同源相关内容」，跳到别的源既没有数据
    // 依据（ID 空间不同），也违反用户对「这是本源的推荐」的预期。
    Navigator.of(context).push(AppPageRoute(
      builder: (_) => JsComicPage(runtime, target),
    ));
  }

  static String? _firstNonEmpty(Map<String, dynamic> map, List<String> keys) {
    for (final key in keys) {
      final value = map[key];
      if (value == null) continue;
      final text = '$value'.trim();
      if (text.isNotEmpty) return text;
    }
    return null;
  }

  // ==========================================================
  // 交互
  // ==========================================================

  /// 源是否声明了搜索能力（用于决定标签能否点击）。
  ///
  /// 能力探测走运行时路径表而不是源名：`search.load` 不存在时标签只可复制。
  /// 探测本身是引擎内的一次 `typeof` 求值，开销可忽略。
  bool _canSearch() {
    try {
      return runtime.host.hasPath('__jsSource', 'search.load');
    } catch (_) {
      // 引擎已释放等极端情况：当作没有搜索，宁可标签不可点也不抛到 build 里。
      return false;
    }
  }

  @override
  void onTagTap(BuildContext context, String tag, String category) {
    final keyword = tag.trim();
    if (keyword.isEmpty) return;
    final source = ComicSource.find(sourceKey);
    if (source == null) return;
    Navigator.of(context).push(AppPageRoute(
      builder: (_) => OnlineSearchResultPageBuilder.build(
        source: source,
        keyword: keyword,
        option: source.searchPageData?.defaultOption ?? '',
      ),
    ));
  }

  @override
  void onRead(BuildContext context, JsComicDetail data, {int ep = 1}) async {
    // 入口能力判定留在这一处（详见 [jsCanEnterReader]）：当前恒为可进 ——
    // 「没有章节」不再代表不可读，它是单本漫画的合法形态。
    //
    // ## 单本漫画（无章节）怎么读
    //
    // `ep` 对单本没有意义（只有「整本」），但阅读器要求 `order >= 1`，所以照常
    // 传 1；真正决定打开哪一本的是 `_chapterIdAt` —— 空章节时它返回空串，
    // `comic.loadEp(comicId, '')` 由源退化成整本（wnacg 的 `epId || comicId`）。
    // 内置 EH / NH / Pixiv 等无章节源走的也是这条「hasEp=false + 整本」路径。
    if (!jsCanEnterReader(data)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该作品暂不支持在线阅读')),
      );
      return;
    }
    // 章节数可能因源刷新而变少（`ep` 来自历史或详情页旧快照），越界时回到第 1 话
    // 而不是把越界值传给阅读器。单本（空章节）时任何 `ep` 都归一到 1，
    // 与「整本只有一份内容」一致。
    final targetEp = ep < 1 || ep > data.chapters.length ? 1 : ep;
    final readingData = JsReadingData(runtime, data);
    await History.ensureForLocalRead(
      target: readingData.id,
      type: HistoryType(sourceKey.hashCode),
      title: data.title,
      subtitle: data.subTitle,
      cover: data.cover,
      ep: targetEp,
    );
    if (!context.mounted) return;
    Navigator.of(context).push(AppPageRoute(
      builder: (_) => ComicReadingPage(readingData, 1, targetEp),
    ));
  }

  /// 从预览区点某一页进入阅读器：**首页章节的第 [pageNumber] 页**。
  ///
  /// 参数顺序容易踩坑：`ComicReadingPage(readingData, initialPage, initialEp)`
  /// 第二参是**页码**、第三参才是章节。走 [onRead] 的 `ep:` 入口会打开
  /// 「第 N 章第 1 页」（点第 14 张结果进了第 14 话），所以预览点击必须单独一条
  /// 路径——与 EH 的 `readPreviewPage` 同口径：首页章节、第 N 页。
  ///
  /// 历史落点也按「首页章节」记：预览点页不是「读到某章」，章节进度沿用主按钮
  /// 的口径，页数由阅读器自己的进度上报覆盖。
  Future<void> readPreviewPage(
      BuildContext context, JsComicDetail data, int pageNumber) async {
    if (pageNumber < 1) return;
    // 与 [onRead] 同一条前提：入口判定（当前恒可进）。单本漫画的「首页章节」
    // 就是整本，预览点页同样按「第 1 章第 N 页」打开 —— 章节 id 为空串，
    // 由源把它解释成整本。
    if (!jsCanEnterReader(data)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该作品暂不支持在线阅读')),
      );
      return;
    }
    final pages = data.maxPage;
    if (pages != null && pageNumber > pages) return;
    final readingData = JsReadingData(runtime, data);
    await History.ensureForLocalRead(
      target: readingData.id,
      type: HistoryType(sourceKey.hashCode),
      title: data.title,
      subtitle: data.subTitle,
      cover: data.cover,
    );
    if (!context.mounted) return;
    Navigator.of(context).push(AppPageRoute(
      builder: (_) => ComicReadingPage(
        readingData,
        pageNumber,
        1, // 首页章节：预览点页只看页码。
      ),
    ));
  }

  /// 下载入口：走与内置/声明式源同一个章节选择面板 → `OnlineDownloadManager`
  /// 队列。
  ///
  /// 三条口径：
  /// - **候选 id 与队列任务 id 必须同形**（[OnlineDownloadManager.jsDownloadId]）：
  ///   章节状态（哪些章已下载/已排队）按候选 id 反查队列与下载库，不一致会
  ///   显示成「全部可下载」并允许重复入队。
  /// - **章节名与详情页章节格子同一口径**（[jsChapterDisplayName]）：落库/阅读器
  ///   里的章节名就是这里传下去的名字。
  /// - **只有一章时不弹选择面板**，直接下载该章并给入队回执：与 jm / Komiic 的
  ///   既有交互一致；给单章作品弹一个只有一个选项的面板是多余的一步。
  ///
  /// **单本漫画（无章节）同样可下载**：下载队列以「章」为组织单位，单本按
  /// **1 章**入队（第 0 号），章节 id 用空串交给源退化成整本 —— 与阅读侧
  /// [jsChapterIdAt] 同一语义。落库时这一「章」的名字是 `全部`（见
  /// `OnlineDownloadManager` 的 `_chapterNames`），磁盘形态与 1 章作品完全一致
  /// （`<作品目录>/1/<页>.jpg` + `cover.jpg`），回读走的是既有已下载链路。
  @override
  void onDownload(BuildContext context, JsComicDetail data) async {
    if (supportsChapterDownloads(data)) {
      await showOnlineChapterDownloadSelection(
        context,
        title: data.title,
        chapterNames: extractEpisodes(data) ?? const <String>[],
        sourceKey: runtime.prefixedSourceKey,
        candidateIds: downloadCandidateIds(data) ?? const <String>[],
        onSubmit: (indexes) => OnlineDownloadManager.instance
            .enqueueJsSource(runtime, data, chapterIndexes: indexes),
      );
      return;
    }
    // 单章作品与单本漫画都走这里：只入队第 0 号（唯一那一章）。
    final result = await OnlineDownloadManager.instance
        .enqueueJsSource(runtime, data, chapterIndexes: [0]);
    if (!context.mounted) return;
    showDownloadEnqueueFeedback(context, result);
  }

  /// 是否支持「选择章节下载」：与 jm / Komiic 同口径，多章才给选择面板。
  ///
  /// 支持后基类在「已下载」状态下仍允许点下载（补充缺的章节），并显示删除下载
  /// 入口 —— 这与 jm / 声明式源的既有交互一致。
  ///
  /// 单本漫画（0 章）与单章作品走「直接下载唯一那一章」的分支：给只有一个选项
  /// 的面板是多余的一步。注意**不要**用 `chapters.isEmpty` 当「不可下载」的判据
  /// —— 单本正是空章节。
  @override
  bool supportsChapterDownloads(JsComicDetail data) => data.chapters.length > 1;

  /// 下载状态反查候选 id（见 [onDownload] 的口径说明）。
  @override
  List<String>? downloadCandidateIds(JsComicDetail data) => [
        OnlineDownloadManager.jsDownloadId(runtime.prefixedSourceKey, data.id),
      ];

  /// 本地收藏条目（收藏面板与长按轮盘共用同一份构造，避免字段漂移）。
  ///
  /// 三个口径不能改，否则会与收藏页/本地资料对不上：
  /// - `target` 与 [JsReadingData.id] **完全同形**（`js:<带前缀 sourceKey>:<作品 id>`）：
  ///   收藏页反查下载与历史时，`_normalizeJsFavoriteTarget` 依赖 `js:` 这层包装
  ///   剥出裸作品 id 再拼候选；
  /// - `type` 用**带 `custom_js_` 前缀**的 key 哈希：`ComicSourceTypeRegistry`
  ///   的 JS 源反查只认 `custom_<key>` / `custom_js_<key>` 两种哈希形态，
  ///   用裸 key（`runtime.jsKey.hashCode`）会反查不到来源名、也匹配不上导入的收藏；
  /// - 标签用平铺 `tags`，拿不到时退回分组标签的并集（收藏页按标签筛选要用）。
  static FavoriteItem _favoriteItem(
      JsSourceRuntime runtime, JsComicDetail data) {
    return FavoriteItem(
      target: JsComicIdentity(runtime.prefixedSourceKey, data.id).target,
      name: data.title,
      coverPath: data.cover,
      author: data.uploader ?? data.subTitle,
      type: FavoriteType(runtime.prefixedSourceKey.hashCode),
      tags: data.tags.isNotEmpty
          ? List<String>.of(data.tags)
          : [
              for (final group in data.tagCategories.values) ...group
            ],
    );
  }

  @override
  FavoriteItem? buildLocalFavoriteItem(JsComicDetail data) =>
      _favoriteItem(runtime, data);

  @override
  Future<bool> loadFavoriteState(JsComicDetail data) async =>
      isLocallyFavorited(_favoriteItem(runtime, data));

  // ==========================================================
  // 分享
  // ==========================================================

  /// 分享入口（基类「分享」图标按钮的数据源）。
  ///
  /// ## 分享什么
  ///
  /// `JsComicDetail` **没有作品页 URL 字段**（venera 的 `ComicDetails` 同样没有），
  /// 所以只能分享「标题 + 来源名」文本。
  ///
  /// 为什么**不**拿 `runtime.record.url` 凑一个 URL：那是**源主页**（站点首页），
  /// 不是这本作品。分享出去对方打开的是站点首页、还得自己再搜一遍——看起来像
  /// 分享成功，实则毫无意义，比只给标题更糟。
  ///
  /// ## 为什么用 `Share.share` 而不是自己写平台通道
  ///
  /// 项目已依赖 `share_plus`（内置源 `jm_comic_page_v2.dart` 的 `onShare` 就是
  /// 这么用的），复用同一入口可保证三端（Android / Windows / Linux）行为与
  /// 内置源一致，也不新增依赖。
  @override
  void Function(BuildContext context, JsComicDetail data)? get onShare =>
      (context, data) {
        final title = data.title.trim();
        final sourceName = runtime.record.name;
        // 标题为空时只分享来源名：拼一个「\n来源：X」会得到一条以空行开头的
        // 分享文本，在部分目标应用里显示成空白首行。
        final text =
            title.isEmpty ? sourceName : '$title\n来源：$sourceName';
        Share.share(text);
      };

  // ==========================================================
  // 收藏（本地 + 平台）
  // ==========================================================

  /// 读源的 `favorites` 能力声明；**不建引擎**。
  ///
  /// ## 为什么要这么绕：索引 → 运行期补探 → 保守回退
  ///
  /// 1. **索引**：安装期会把 `favorites` 的静态结构（有哪些方法 + `multiFolder`）
  ///    写进 `JsSourceRecord.favorites`，正常路径同步可读；
  /// 2. **运行期补探**：`favorites` 是后加的索引字段，老用户 `installations.json`
  ///    里没有它。此时若 `declaredCapabilities` 明确写着 `favorites`，就现探一次
  ///    （一次 `typeof` 求值，毫秒级）——不探的话老用户会永远看不到平台收藏页签；
  /// 3. **保守回退**：探测抛错（引擎已释放等）时按「**能**调 addOrDelFavorite」
  ///    处理。让面板给出源侧的可读错误，好过让按钮看起来像「这个源不支持网络
  ///    收藏」——后者对老源是不可恢复的观感。
  ///
  /// 源完全没声明 `favorites` 时返回 null：面板只显示本地收藏，
  /// **不画一个点了就报「该源未实现」的平台页签**。
  Future<JsFavoritesDeclaration?> _favoritesDeclaration() async {
    final record = JsSources.index[runtime.jsKey];
    if (record == null) return null;
    final known = record.favorites;
    if (known != null) return known;
    if (!record.declaredCapabilities.contains('favorites')) return null;
    try {
      final probed = await runtime.probeFavoritesDeclaration();
      if (probed != null) return probed;
    } catch (_) {
      // 引擎不可用：按乐观假定继续，见方法注释第 3 条。
    }
    return const JsFavoritesDeclaration(hasAddOrDelFavorite: true);
  }

  /// 收藏按钮：**本地 + 平台**两页签，与内置源同一套面板。
  ///
  /// ## 与内置源的形态对齐
  ///
  /// 用 [showPlatformFavoritePanel] 而不是 `showLocalFavoriteFoldersWithFeedback`：
  /// 后者只有本地收藏（此前的实现），而 JS 源里有 18 个声明了 `favorites`
  /// （见 `comic_source/js_source/favorite_data.dart` 与源文件），它们的平台收藏
  /// 读写通道（`JsFavoriteData` / `JsFavoritesRuntime`）早已存在，只是详情页没接。
  /// 面板形态、本地侧语义、提交顺序（网络先写、本地后写）全部由面板组件保证，
  /// 这里只负责把源侧能力翻译成面板参数（翻译逻辑见 [jsFavoritePanelPlan]，
  /// 纯函数、可单测）。
  ///
  /// ## 能力降级（三种都要优雅）
  ///
  /// | 情形 | 处理 |
  /// |---|---|
  /// | 源没声明 `favorites` | `canFavorite: false` → 面板只显示本地，平台页签给明确原因 |
  /// | 源有声明但没登录/列夹失败 | `canFavorite: true` + 预取失败 → 用 `foldersLoader` 让面板自己重试，并把源侧原因放进 `foldersErrorText`（**不能**给空表：空表会显示「暂无平台收藏夹」，把「没登录」误解成「真没夹」） |
  /// | `multiFolder: false` | 只给一个「默认收藏夹」（空 id），与内置 jm 同口径 |
  ///
  /// ## 本地收藏不能退化
  ///
  /// 面板的「本地」页签就是原先 `showLocalFavoriteFoldersWithFeedback` 用的同一套
  /// 逻辑（同一 `LocalFavoritesManager`、同一提交语义），所有情形下都在。
  @override
  void onFavorite(BuildContext context, JsComicDetail data) async {
    final item = _favoriteItem(runtime, data);
    final wasFavorite = currentFavorite;

    final declaration = await _favoritesDeclaration();
    final plan = jsFavoritePanelPlan(declaration: declaration);
    final canPlatform = plan.canFavorite;

    // 预取一次 `loadFolders(comicId)`：它同时给「夹表」与「这本已在哪些夹」。
    //
    // 为什么必须预取：`isFavorite` 是面板的**同步**入参（打开时就要决定底部按钮是
    // 「收藏」还是「取消收藏」，也参与 `_platformTarget` 推导），拿不到就只能是
    // 「未收藏」，用户已收藏的作品会显示成可收藏。
    JsFavoriteFolderSnapshot? snapshot;
    String? snapshotError;
    if (canPlatform) {
      final res = await runtime.loadFavoriteFolderSnapshot(comicId: data.id);
      if (res.error) {
        snapshotError = res.errorMessageWithoutNull;
      } else {
        snapshot = res.dataOrNull;
      }
    }
    if (!context.mounted) return;

    final planWithData =
        jsFavoritePanelPlan(declaration: declaration, snapshot: snapshot);

    final result = await showPlatformFavoritePanel(
      context,
      sourceTitle: runtime.record.name,
      localItem: item,
      // 平台页签的「已收藏」只认平台状态：混入本地状态会让按钮显示成「取消收藏」
      // 却去打平台的取消接口（本来就没收藏），语义错位。
      isFavorite: planWithData.isFavorite,
      // ⚠️ 已知降级：预取失败（未登录 / 网络错）时 `isFavorite` 只能是 false，
      // 用户若**已经在平台收藏**了这本，面板会显示「收藏」而不是「取消收藏」。
      // 此时点「收藏」会走源侧 add 接口，多数源是幂等的（重复加收藏不报错），
      // 但不保证。
      //
      // 为什么接受这个降级而不是猜「已收藏」：预取失败时本来就读不到真实状态，
      // 猜「已收藏」会让按钮变成「取消收藏」——用户点下去是**删掉**自己本来
      // 存在（也可能不存在）的收藏，破坏性远大于「点了没变化」。宁可显示成
      // 「未收藏」，让用户自己看到源侧返回的结果。
      canFavorite: canPlatform,
      folders: planWithData.folders,
      // 预取失败时才把加载交给面板（面板会转圈 → 失败显示 `foldersErrorText`）。
      foldersLoader: (canPlatform && planWithData.folders == null)
          ? () async {
              final res =
                  await runtime.loadFavoriteFolderSnapshot(comicId: data.id);
              if (res.error) {
                // 抛给面板：它会转成 `_foldersError`，不会把异常冒到 UI 外。
                throw StateError(res.errorMessageWithoutNull);
              }
              return jsFavoritePanelFolders(
                declaration: declaration,
                snapshot: res.dataOrNull,
              )!;
            }
          : null,
      foldersErrorText: snapshotError == null
          ? null
          : '无法读取平台收藏夹，请确认已登录 ${runtime.record.name}：'
              '$snapshotError',
      onSubmitPlatform: ({String? folderId, required bool favorite}) =>
          _submitPlatformFavorite(
        data,
        multiFolder: plan.multiFolder,
        folderId: folderId,
        favorite: favorite,
      ),
    );

    if (!context.mounted || result == null) return;

    // 面板可能只落了本地侧（用户没动平台页签）→ 平台状态按打开时的值。
    final platformNow = result.platformSubmitted
        ? (result.platformTarget ?? !wasFavorite)
        : wasFavorite;
    if (result.platformSubmitted) {
      showOperationFeedback(
        context,
        result.message ?? (platformNow ? '已加入网络收藏' : '已取消网络收藏'),
        status: result.partial
            ? OperationFeedbackStatus.partial
            : OperationFeedbackStatus.success,
        favoriteTarget: platformNow,
      );
    }
    final localResult = result.localResult;
    if (localResult != null) {
      showLocalFavoriteResultFeedback(context, localResult);
    }
    // 图标语义是「平台 OR 本地」：两侧都落定后按真实状态重算一次。
    refreshFavorite(platformNow || isLocallyFavorited(item));
  }

  /// 提交一次平台收藏变更。
  ///
  /// [multiFolder] 为 false 时 `folderId` 恒传 null：venera 契约里「单夹源没有
  /// 夹这个概念」，真实单夹源的 `addOrDelFavorite` 也只读 `comicId`。
  ///
  /// ## 已知局限：`favoriteId` 只能传 null
  ///
  /// venera 的 `addOrDelFavorite(comicId, folderId, isAdding, favoriteId)` 第四个
  /// 参数藏在源的 `Comic` 对象里（`comic.favoriteId`），而 `JsComicDetail`
  /// **不携带它**。多数源只把它当形参、从不使用；但 **wnacg 取消收藏时只用它**
  /// （`/users-fav_del-id-${favoriteId}.html`），该源本次取消失败并显示源侧错误。
  /// 要支持它得让 `comic.loadInfo` 把它带进模型——属模型扩展，不在本轮范围。
  Future<PlatformFavoriteSubmitResult> _submitPlatformFavorite(
    JsComicDetail data, {
    required bool multiFolder,
    String? folderId,
    required bool favorite,
  }) async {
    try {
      final res = await runtime.addOrDelFavorite(
        comicId: data.id,
        folderId: multiFolder ? folderId : null,
        isAdding: favorite,
        favoriteId: null,
      );
      if (res.error) {
        if (res.errorCode == ResErrorCode.loginRequired) {
          return PlatformFavoriteSubmitResult.failed(
              res.errorMessageWithoutNull.trim().isEmpty
                  ? '未登录或登录已过期，请先登录 ${runtime.record.name}'
                  : '未登录或登录已过期：${res.errorMessageWithoutNull}');
        }
        final message = res.errorMessageWithoutNull.trim();
        return PlatformFavoriteSubmitResult.failed(
            message.isEmpty ? '操作失败，请稍后重试' : message);
      }
      return const PlatformFavoriteSubmitResult.ok();
    } catch (error) {
      // 运行时被释放 / 源不可用：给可读原因，不让异常冒到面板外。
      return PlatformFavoriteSubmitResult.failed('提交失败：$error');
    }
  }
}

/// 「继续阅读」条的异步状态宿主。
///
/// 为什么要单独一个 `StatefulWidget`：详情页本体是 `StatelessWidget`（基类要求），
/// 而「上次读到第几话」要读本地历史——既不能同步拿到，也不该塞进基类的
/// `OnlineComicPageLogic`（那是所有源共用的逻辑对象，JS 源独有的进度查询不该进去）。
/// 放在区块自己的 State 里，失败/未就绪时静默不渲染，对整页零影响。
class _ContinueReadingBar extends StatefulWidget {
  const _ContinueReadingBar({
    required this.readingTarget,
    required this.chapterCount,
    required this.chapterLabel,
    required this.onRead,
  });

  /// 历史表里的 target（= `JsReadingData.id`）。
  final String readingTarget;

  /// 总章节数：用于判断历史里的 ep 是否仍有效（源更新章节后旧进度可能越界）。
  final int chapterCount;

  /// 章节序号 → 显示名。
  final String Function(int ep) chapterLabel;

  final void Function(int ep) onRead;

  @override
  State<_ContinueReadingBar> createState() => _ContinueReadingBarState();
}

class _ContinueReadingBarState extends State<_ContinueReadingBar> {
  int? _episode;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    try {
      final history = HistoryManager().findSync(widget.readingTarget);
      if (history == null) return;
      // 历史里 ep 是 1-based；0 表示「还没开始读」，没有继续的意义。
      final last = history.ep;
      if (last < 2 || last > widget.chapterCount) return;
      if (!mounted) return;
      setState(() => _episode = last);
    } catch (_) {
      // 历史库未初始化 / 读失败：不显示继续阅读，不影响页面其余部分。
    }
  }

  @override
  Widget build(BuildContext context) {
    final ep = _episode;
    if (ep == null) return const SizedBox.shrink();
    return JsContinueReadingBar(
      episodeNumber: ep,
      episodeName: widget.chapterLabel(ep),
      onTap: () => widget.onRead(ep),
    );
  }
}

/// JS 源详情页「收藏面板参数」的翻译结果（纯数据，可单测）。
///
/// 抽出来的理由：面板参数有四种错误组合（`canFavorite: true` 却给了空夹表、
/// 单夹源却给了多夹表、预取失败却给 `folders` 而不是 loader…），这些组合一旦
/// 散落在 `onFavorite` 的分支里，只能靠人肉读代码保证正确。写成纯函数后
/// 每种能力组合都能直接断言，页面只负责取数据 + 调面板。
class JsFavoritePanelPlan {
  const JsFavoritePanelPlan({
    required this.canFavorite,
    required this.multiFolder,
    required this.folders,
    required this.isFavorite,
  });

  /// 是否有平台收藏能力（源声明了 `favorites.addOrDelFavorite`）。
  final bool canFavorite;

  /// 是否多收藏夹源（决定提交时传不传 `folderId`）。
  final bool multiFolder;

  /// 预置给面板的夹表；null = 让面板用 `foldersLoader` 自己加载。
  final List<FavoriteFolderOption>? folders;

  /// 平台侧「这本已收藏」的同步状态。
  final bool isFavorite;
}

/// 把源声明 + 预取快照翻译成 [PlatformFavoritePanel] 的参数。
///
/// 规则（与 `onFavorite` 的降级表一一对应）：
/// - 没能力 → `canFavorite: false`、`folders: null`、`isFavorite: false`；
/// - 有能力但**预取失败**（`snapshot == null`）→ `canFavorite: true` 且
///   `folders: null`（交给面板的 loader 重试并显示 `foldersErrorText`）；
/// - 有能力且预取成功 → 给夹表，`multiFolder` 原样透传。
JsFavoritePanelPlan jsFavoritePanelPlan({
  required JsFavoritesDeclaration? declaration,
  JsFavoriteFolderSnapshot? snapshot,
}) {
  final canFavorite = declaration?.hasAddOrDelFavorite == true;
  if (!canFavorite) {
    // 没有平台能力时**不预置夹表**：预置一张空表会让面板显示「暂无平台收藏夹」，
    // 而真相是「这个源没有平台收藏」。两者用户动作完全不同。
    return const JsFavoritePanelPlan(
      canFavorite: false,
      multiFolder: false,
      folders: null,
      isFavorite: false,
    );
  }
  final multiFolder = declaration?.multiFolder == true;
  return JsFavoritePanelPlan(
    canFavorite: true,
    multiFolder: multiFolder,
    folders: jsFavoritePanelFolders(
      declaration: declaration,
      snapshot: snapshot,
    ),
    isFavorite: snapshot?.isFavorite ?? false,
  );
}

/// 把收藏夹快照转成面板认识的 [FavoriteFolderOption] 列表。
///
/// - `snapshot == null`（预取失败）→ null，调用方改用 loader 重试；
/// - **多夹源** → 源给的夹表（保持源序；「全部」这类伪夹也一并展示，
///   收藏到「全部」在多数源上等价于默认夹）；
/// - **单夹源** → 唯一一个「默认收藏夹」（空 id）。单夹源的
///   `addOrDelFavorite` 根本不读 `folderId`，画多个夹是凭空发明的选项。
List<FavoriteFolderOption>? jsFavoritePanelFolders({
  required JsFavoritesDeclaration? declaration,
  JsFavoriteFolderSnapshot? snapshot,
}) {
  if (snapshot == null) return null;
  if (declaration?.multiFolder != true) {
    return const [FavoriteFolderOption(id: '', name: '默认收藏夹')];
  }
  return [
    for (final entry in snapshot.folders.entries)
      FavoriteFolderOption(id: entry.key, name: entry.value),
  ];
}

/// 章节序号（1-based）→ 章节 id。
///
/// - **无章节（单本漫画）→ 返回空串 `''`**，这是「整本」的合法入参，不是错误；
/// - **有章节但 `ep` 越界 → 返回 `null`**（真越界，由调用方降级成空图列表）；
/// - 其余情况返回 `chapters` 里第 `ep - 1` 个 key（真实章节 id）。
///
/// ## 「没有章节」为什么是合法形态
///
/// venera 的 `ComicDetails.chapters` 是 **nullable**，「无章节」是一等概念：
/// 画集 / 同人志 / 单行本本来就没有「第 N 话」。`wnacg.js` 只在连载目录
/// （`#sr_pub`）存在时才建 `chapters`，单本走到 `else { document.dispose() }`
/// —— `chapters` 保持 `undefined`，经 `jsDetailFromMap` 解析成空 Map。
/// 它的 `comic.loadEp` 早就给单本留了退路：
///
/// ```js
/// loadEp: async (comicId, epId) =>
///   Network.get(`${this.baseUrl}/photos-gallery-aid-${epId || comicId}.html`)
/// //                                            epId 为空 → 用 comicId —— 整本
/// ```
///
/// 所以空 chapterId 是**单本的正确入参**：阅读与下载都照常调
/// `chapterImages(comicId, '')`，由源自己退化成整本。把它当成「不可读」会把
/// 合法作品挡在门外（用户看到「该作品没有可阅读的章节」）。
///
/// ## 为什么是顶层纯函数
///
/// 它是 `RangeError (index): Index out of range: no indices are valid: 0` 这条
/// 崩溃的唯一根因所在（`chapters.keys.elementAt(ep - 1)`），必须能被单测直接
/// 覆盖。而 `JsReadingData` 的实例依赖真实 `JsSourceRuntime`（测试里起不了
/// JS 引擎），把取法抽成不碰运行时的纯函数才能测。
String? jsChapterIdAt(Map<String, String> chapters, int ep) {
  // 单本漫画：任何 ep（含阅读器归一化前的 0）都映射到「整本」。
  if (chapters.isEmpty) return '';
  final index = ep - 1;
  if (index < 0 || index >= chapters.length) return null;
  return chapters.keys.elementAt(index);
}

/// 详情页的阅读入口是否可用（纯函数，可单测）。
///
/// ## 路线：恒为 `true`（不预判源能力）
///
/// 判据的语义从「**有没有章节**」改成「**这份详情能不能进阅读器**」：无章节
/// 是单本漫画的合法形态（见 [jsChapterIdAt]），有章节则按章读，两种都该放行。
///
/// 为什么不在这里挡「源没实现 `comic.loadEp`」：那需要 runtime 能力探测，会把
/// 纯函数变成依赖引擎的判定（测试再也没法覆盖），而且与 venera 不一致 ——
/// venera 的阅读入口也不预判 `loadEp`，取不到图时在阅读器里给提示。真正失败时
/// 阅读器已有可读文案（`comic_reading_page.dart` 的
/// 「未找到可读取的图片；在线页面可能已下架或不可用」+ 重试），比在详情页凭空
/// 拒绝更接近用户能理解的事实。
///
/// 参数刻意保留：入口判定仍然是对「这份详情数据」的判定，将来若要按数据收紧
/// （例如确实需要按源能力拦截），只改这里，两个调用点（[JsComicPage.onRead] /
/// [JsComicPage.readPreviewPage]）无需变动。
bool jsCanEnterReader(JsComicDetail data) => true;

/// 只为了让 `onTagTap` 里的搜索页构造保持单行：`OnlineSearchResultPage` 的
/// 构造参数较多（还带 `@visibleForTesting` 注入点），内联会把方法体撑得难读。
///
/// 把它收在这一处也是为了将来统一改「标签点击怎么搜」：JS 源的搜索能力与选项
/// 都由源自己声明，别的页面不该各自拼 keyword/option。
abstract final class OnlineSearchResultPageBuilder {
  static Widget build({
    required ComicSource source,
    required String keyword,
    required String option,
  }) =>
      OnlineSearchResultPage(source: source, keyword: keyword, option: option);
}

/// JS 源的阅读数据：把 [JsComicDetail] 的章节与图片交给阅读器。
///
/// ## 两种作品形态
///
/// - **有章节**：`chapters` 的顺序就是阅读顺序，阅读器传入的 `ep` 是 1-based
///   （1..N），取第 `ep - 1` 个 key（真实 chapterId，如 `9832`）；
/// - **无章节（单本漫画）**：章节 id 用**空串**，`comic.loadEp(comicId, '')`
///   由源退化成整本（venera 的 `chapters` 本就是 nullable，见 [jsChapterIdAt]）。
///   此时 `hasEp == false`，阅读器不显示章节入口、`ep` 被归一成 1 且不参与取图。
///
/// 图片必须走 `runtime.loadImageBytes`：防盗链站点需要源 `comic.onImageLoad`
/// 给的 headers（通常是 Referer），裸 URL 会 403。
///
/// ⚠️ 章节的**顺序**必须与 `comic.chapters` 完全一致，**不要**为了展示分组而
/// 调整它：`loadEpNetwork(ep)` 用 `keys.elementAt(ep - 1)` 定位章节，顺序变了
/// 就会打开别的章节。`eps` 的 key 保持源给的章节 id，只有 value（展示名）会被
/// 换成剥掉隐藏链接后的文本，见下面 `eps` 的注释。
class JsReadingData extends ReadingData {
  JsReadingData(this.runtime, this.comic);

  final JsSourceRuntime runtime;
  final JsComicDetail comic;

  @override
  String get title => comic.title;

  @override
  String get id => JsComicIdentity(sourceKey, comic.id).target;

  @override
  String get sourceKey => runtime.prefixedSourceKey;

  /// 下载记录 id，**必须与队列任务 id 完全同形**（`js_<哈希>`）。
  ///
  /// 为什么不能沿用裸 `comic.id`：这个 getter 是阅读器的「是否已下载」判据
  /// （`ReadingData.downloaded = downloadManager.isExists(downloadId)`）。下完
  /// 之后用裸 id 查不到记录 → 详情页永远显示未下载、在线阅读也永远走网络。
  /// 改成与队列同形后：详情页按钮状态正确，已下载作品在在线阅读时自动读本地图
  /// （`ReadingData.loadImage` 的 downloaded 分支），断网也能看。
  @override
  String get downloadId =>
      OnlineDownloadManager.jsDownloadId(runtime.prefixedSourceKey, comic.id);

  @override
  ComicType get comicType => ComicType.other;

  @override
  FavoriteType get favoriteType => FavoriteType(sourceKey.hashCode);

  /// 是否有「章」的概念：**由 `chapters` 是否为空决定**，单本漫画为 `false`。
  ///
  /// ## `false` 只表示「没有章节」，不表示「不可读」
  ///
  /// 阅读器把 `hasEp` 用在三件事上，恰好都是单本想要的行为：
  /// 1. 不出现章节切换入口（没有第 2 章可切）；
  /// 2. `ep` 不参与取图：`order` 在 `<= 0` 时归一成 1（`ComicReadingPageLogic`
  ///    构造器），而 [_chapterIdAt] 对单本恒返回空串（0 与 1 都落到整本）；
  /// 3. 阅读进度按页码而不是章号记录（`comic_reading_page.dart` 的
  ///    `_updateHistory` 在 `hasEp == false` 时只写 `ep = 0/1`，内置 EH 同款）。
  ///
  /// 内置 EH / NH / Pixiv 这些无章节源的阅读数据同样是 `hasEp = false`，
  /// 单本 JS 源与它们完全同构。**不要**因为「阅读入口不再拦空章节」就把这里
  /// 改成 `true`：那会让阅读器去 `eps` 里找第 `ep - 1` 章，反而把单本读坏。
  ///
  /// ⚠️ 也不能硬编码 `true`（声明式源就是稳定的多章形态才那样写）：源可能返回
  /// 空章节表（未登录、解析失败、作品被下架），此时真实形态就是「整本」。
  @override
  bool get hasEp => comic.chapters.isNotEmpty;

  /// 章节序号（1-based）→ 章节 id；**单本返回空串**，真越界返回 null。
  ///
  /// ## 为什么要有这个安全取法
  ///
  /// 详情页入口已不再按空章节拦截（单本合法），但**历史记录 / 下载列表 / 深链**
  /// 仍可能用旧数据打开一个章节数已经变了的作品（源更新、作品被删章）。多章源
  /// 此时 `elementAt` 会抛 `RangeError`，整个阅读页变成错误页；返回 null 让调用方
  /// 降级成「空图列表」——阅读器会显示「未找到可读取的图片；在线页面可能已下架
  /// 或不可用」，那是一条用户能看懂、也能据此行动的提示。
  ///
  /// 单本（空章节）返回 `''` 而不是 null：那是「整本」的合法章节 id。
  String? _chapterIdAt(int ep) => jsChapterIdAt(comic.chapters, ep);

  /// 章节映射：**key 仍是源给的章节 id，value 换成展示名**。
  ///
  /// 为什么只换 value：`eps` 的 key 被阅读器当作稳定的「章节标识」用（如收藏
  /// 图片时记下第几话），必须保持源值；value 只服务展示（章节列表标题、
  /// `epDisplayName`）。源值可能是 `[第1话](https://...?onClick)` 这种带隐藏
  /// 链接的 Markdown，原样显示会让阅读器章节列表出现一条 URL。
  ///
  /// 与详情页章节格子、下载落库共用 [jsChapterDisplayName]，三处名字一致。
  /// 顺序仍由 `comic.chapters` 的插入顺序保证（下载序号/`loadEpNetwork` 都按它）。
  ///
  /// 单本（空章节）时返回空 Map：`hasEp == false`，阅读器不会读 `eps`
  /// （章节切换、章节标题都按 `hasEp` 关闭），保持空 Map 比伪造一个
  /// 「EP 1」更如实 —— 后者会让「有 1 章」与「整本」在 UI 上分不开。
  @override
  Map<String, String> get eps => _displayChapters;

  late final Map<String, String> _displayChapters = {
    for (var index = 0; index < comic.chapters.length; index++)
      comic.chapters.keys.elementAt(index): jsChapterDisplayName(
          comic.chapters.values.elementAt(index), index + 1),
  };

  /// 图片缓存作用域：用带前缀的 sourceKey，保证 JS 源与内置/声明式源不串。
  @override
  String get imageAccessScope => runtime.prefixedSourceKey;

  @override
  String buildImageKey(int ep, int page, String url) =>
      '$imageAccessScope:$id:$ep:$page:$url';

  @override
  Future<List<String>> loadEpNetwork(int ep) {
    ComicSource.requireOnline(sourceKey);
    final chapterId = _chapterIdAt(ep);
    if (chapterId == null) {
      // 越界不是「源坏了」，是本地快照比源旧：给出可读日志 + 空列表，
      // 让阅读器走它的「未找到可读取的图片」提示，而不是抛 RangeError。
      return Future.value(const <String>[]);
    }
    // 单本漫画的 `chapterId` 是空串：`comic.loadEp(comicId, '')` 由源自己
    // 退化成整本（见 [jsChapterIdAt]）。源根本没实现 `loadEp` 时这里拿到的也是
    // 空列表，阅读器显示「未找到可读取的图片」—— 与内置无章节源同一口径。
    return runtime.chapterImages(comic.id, chapterId);
  }

  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) async* {
    final chapterId = _chapterIdAt(ep);
    if (chapterId == null) {
      // 走到这里说明阅读器拿到了越界的 ep 却仍在请求图片（正常链路不会：
      // urls 为空时它不请求）。抛可读错误让图片格显示失败占位，不让 RangeError
      // 冒成整页异常。
      throw StateError('章节不存在：第 $ep 章');
    }
    // 单本（空串）也照常传：源的 `comic.onImageLoad(url, comicId, chapterId)`
    // 拿到空章节 id 与「阅读页取图」时的入参完全一致，不需要另开分支。
    yield await runtime.loadImageBytes(url,
        comicId: comic.id, chapterId: chapterId);
  }

  @override
  Future<StreamImageLoadResult> loadOriginalNetworkWithProgress(
    int ep,
    int page,
    String url, {
    StreamImageAbortSignal? abortSignal,
  }) async {
    final chapterId = _chapterIdAt(ep);
    if (chapterId == null) {
      throw StateError('章节不存在：第 $ep 章');
    }
    final bytes = await runtime.loadImageBytes(url,
        comicId: comic.id, chapterId: chapterId);
    return StreamImageLoadResult(
      stream: Stream<List<int>>.value(bytes),
      expectedTotalBytes: bytes.length,
    );
  }
}

// ============================================================================
// JS 源详情失败的分类
// ============================================================================

/// 源文件没有实现 `comic.loadInfo` 时的分类（能力缺口，不是执行失败）。
///
/// 与 `JsDetailFailure` 的其它形态分开：这里没有异常，也没有 HTTP 状态，
/// 给用户的出路是「检查源是否有更新 / 重新安装源」，不是重试网络。
const JsDetailFailure _jsDetailCapabilityMissing = JsDetailFailure(
  hint: OnlineSourceErrorHints.jsDetailCapabilityMissing,
  rawText: '源文件没有实现 comic.loadInfo（详情）能力',
);

/// 一次 JS 源详情加载失败的可展示翻译（纯数据，可单测）。
///
/// 字段与 `Res.error` 的三个通道一一对应，另外多带一个 [hint]：
///
/// - [hint] 是 `OnlineSourceErrorHints` 里的**首行提示**，映射层
///   （`foundation/online_source_error.dart`）按首行精确匹配它，从而把
///   「源执行失败 / 被站点拒绝 / 未实现详情」与「网络错误 / HTTP 错误」分开；
/// - [rawText] 是原始异常文本（截断），**只**进诊断详情与日志；
/// - [statusCode] 能提取就提取（源侧 `Invalid Status Code 403`），交给映射层
///   的既有 HTTP 分类，避免两套文案打架。
///
/// 为什么不复用 `ResErrorCode` 表达「源执行失败」：那是冻结的公共契约，只有
/// 6 个网络层语义。把源脚本错误塞进 `parse` 会被映射成「页面结构无法识别」并
/// 建议「更新应用」，对「该重新登录哪个源」毫无帮助——那正是本次要修的病。
class JsDetailFailure {
  const JsDetailFailure({
    this.hint,
    required this.rawText,
    this.statusCode,
    this.errorCode,
  });

  /// 分类提示（`OnlineSourceErrorHints` 中 JS 源那几行）；null 表示交给映射层
  /// 按 HTTP 状态码 / 兜底规则分类（404 / 429 / 400 / 5xx 走这条）。
  final String? hint;

  /// 原始异常文本（已截断，见 [jsDetailFailureFromError]）。
  ///
  /// ⚠️ 必须保留：它是判断「源该修哪一行」的唯一依据（真机那次是
  /// `wnacg.js:640` 的 `querySelector(...).text`）。主文案不许出现它，
  /// 但诊断详情必须能复制到它。
  final String rawText;

  /// 从异常文本里提取到的 HTTP 状态码；提取不到为 null。
  final int? statusCode;

  /// 结构化错误类型（只用于日志与通用分类，不参与首行提示的分流）。
  final ResErrorCode? errorCode;

  /// 写进 `Res.errorMessage` 的文本：首行分类提示 + 换行 + 原始文本。
  ///
  /// 两行格式由 `OnlineSourceErrorHints` 的「多行约定」定义：首行给映射层分类，
  /// 其余原样进诊断详情。没有 [hint] 时只放原始文本（由状态码分类）。
  String get resMessage => hint == null ? rawText : '$hint\n$rawText';
}

/// 诊断详情里保留的原始异常文本上限。
///
/// 太短会把 JS 栈截得看不出是源文件哪一行；太长会让诊断块出现整屏无意义的
/// 宿主栈（qjs 的异常带 5~8 帧）。1000 字节约等于一屏诊断文本。
const int _jsDetailRawLimit = 1000;

/// 把 `comic.loadInfo` 抛出的异常翻译成「首行分类提示 + 原始文本 + 状态码」。
///
/// 判定顺序（先认确定性最高的）：
/// 1. **HTTP 状态码**：源自己请求页面被拒时抛的 `Invalid Status Code 401/403/…`。
///    401/403 单独给「被站点拒绝（可能需要登录）」并带「去登录」——这是用户
///    唯一能自助的出路；其它状态码交给映射层既有分类（404 作品不存在、429 限流、
///    400 参数、5xx 网络/服务端），不在这里另写一套文案。
/// 2. **网络**：`SocketException` / `DioException` / `Network is unreachable` 等
///    传输层签名（宿主网络层把它们包成 `StateError('网络请求失败：…')`）。
/// 3. **源解析失败**：`TypeError: cannot read property … of null` 这类——
///    页面结构变了，或未登录拿到的是风控/登录页。
/// 4. **源其它脚本异常**：剩下的一律「源执行失败」并附原始错误摘要。
JsDetailFailure jsDetailFailureFromError(Object error) {
  final original = error.toString();
  // 先分类，再对可展示的副本脱敏、截断，避免丢掉分类所需的信息。
  final raw = _truncateJsDetailRaw(AppLogSanitizer.sanitize(
    original,
    prefixReplacements: const {},
  ));
  final status = _jsDetailHttpStatus(original);
  if (status != null) {
    if (status == 401 || status == 403) {
      return JsDetailFailure(
        hint: OnlineSourceErrorHints.jsDetailAccessRejected,
        rawText: raw,
        statusCode: status,
        errorCode: status == 401
            ? ResErrorCode.loginRequired
            : ResErrorCode.accessDenied,
      );
    }
    return JsDetailFailure(rawText: raw, statusCode: status);
  }
  if (_jsDetailLooksNetwork(original)) {
    return JsDetailFailure(
      hint: OnlineSourceErrorHints.jsDetailNetworkUnreachable,
      rawText: raw,
      errorCode: ResErrorCode.network,
    );
  }
  if (_jsDetailLooksParseFailure(original)) {
    return JsDetailFailure(
      hint: OnlineSourceErrorHints.jsDetailScriptParseFailed,
      rawText: raw,
    );
  }
  return JsDetailFailure(
    hint: OnlineSourceErrorHints.jsDetailScriptFailed,
    rawText: raw,
  );
}

/// 原始异常文本截断到 [_jsDetailRawLimit] 并标注已截断（不静默丢内容）。
String _truncateJsDetailRaw(String raw) {
  final text = raw.trim();
  if (text.length <= _jsDetailRawLimit) return text;
  return '${text.substring(0, _jsDetailRawLimit)}…（已截断，共 ${text.length} 字符）';
}

/// 从异常文本里提取 HTTP 状态码。
///
/// 只认 `Invalid Status Code <nnn>` 这一种写法（venera 风格不带冒号，内置源的
/// dio 包装带冒号 `Invalid Status Code: 401.`，两种都覆盖）。**不**扫裸数字：
/// 栈里的行号/坐标（如 `:640:34`）会被误判成状态码。
final RegExp _jsDetailStatusPattern = RegExp(
  r'Invalid Status Code[:\s]*(\d{3})\b',
  // 源自己写 throw 时大小写不统一（`Invalid Status Code 403` /
  // `invalid status code: 403` 都见过），不敏感匹配。
  caseSensitive: false,
);

int? _jsDetailHttpStatus(String raw) {
  final value = int.tryParse(
    _jsDetailStatusPattern.firstMatch(raw)?.group(1) ?? '',
  );
  if (value == null || value < 100 || value >= 600) return null;
  return value;
}

/// 传输层失败的签名（小写比对）。
///
/// 只收「一眼能认出是传输层」的词：把源脚本错误误判成网络，会把用户推去查
/// 网络/VPN，而这正是本次要修的误导；反过来漏判只是少一条「网络不可达」文案，
/// 仍会落在「源执行失败 + 原始错误摘要」上，不会说谎。
const List<String> _jsDetailNetworkSignatures = <String>[
  'socketexception',
  'dioexception',
  'network is unreachable',
  'network unreachable',
  'connection failed',
  'connection refused',
  'connection reset',
  'connection closed',
  'failed host lookup',
  'timed out',
  'timeout',
  'handshake',
  '网络请求失败',
  '连接超时',
];

bool _jsDetailLooksNetwork(String raw) {
  final lower = raw.toLowerCase();
  return _jsDetailNetworkSignatures.any(lower.contains);
}

/// 「源解析页面失败」的签名（小写比对）。
///
/// 覆盖两个常见 JS 引擎的措辞：
/// - QuickJS（本项目 flutter_qjs）：`cannot read property 'text' of null`；
/// - V8 风格：`Cannot read properties of null (reading 'text')`。
const List<String> _jsDetailParseSignatures = <String>[
  'typeerror',
  'cannot read propert',
  'is not a function',
  'is not an object',
];

bool _jsDetailLooksParseFailure(String raw) {
  final lower = raw.toLowerCase();
  return _jsDetailParseSignatures.any(lower.contains);
}