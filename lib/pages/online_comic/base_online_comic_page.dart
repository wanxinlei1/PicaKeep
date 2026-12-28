import 'dart:async';

import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';

import 'package:picakeep/components/info_value_action.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/components/radial_action_menu.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/state_controller.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/tools/translations.dart';

import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/network/base_comic.dart';
import '../online_common/online_comic_list_item.dart';

import 'online_comic_page_components.dart';
import 'online_comic_page_logic.dart';
import 'online_comic_quick_local_favorite.dart';
import 'online_source_diagnostics.dart';

/// 长按收藏轮盘的「收藏到本地」项 id。
const String _favoriteWheelActionLocal = 'favorite-local';

/// 长按收藏轮盘的「取消网络收藏」项 id。
const String _favoriteWheelActionCancelPlatform = 'cancel-platform';

class FavoriteCancellationPartial implements Exception {
  const FavoriteCancellationPartial(this.message);
  final String message;
}

/// 通用在线漫画详情页基类。
///
/// 子类只需实现少量 `extractXxx()` 数据适配方法与交互回调，基类负责构建完整
/// 的详情页 UI（封面信息区、动作按钮、标签区、章节区、简介区、推荐区），
/// 并处理加载/错误/数据三态、刷新重试、AppBar 标题随滚动渐显。
///
/// 泛型 [T] 为各源站的详情数据模型。参见 `docs/新增在线源站接入指南.md`。
///
/// 注意：交互回调（[onRead] / [onDownload] / [onFavorite] / [onTagTap] 等）
/// 都接收 [BuildContext]，因为子类是 [StatelessWidget]，导航与弹窗都需要 context。
abstract class BaseOnlineComicPage<T> extends StatelessWidget {
  const BaseOnlineComicPage({super.key});

  // ==========================================================
  // 强制实现：数据加载
  // ==========================================================

  /// 加载详情数据（核心网络入口）。
  Future<Res<T>> loadData();

  /// 状态管理唯一标识，用于区分同时打开的多个详情页。
  /// 建议形如 `'$sourceKey_$id'`。
  String get tag;

  // ==========================================================
  // 强制实现：基础信息
  // ==========================================================

  /// 漫画 ID。
  String get id;

  /// 源站标识（如 `'jm'`、`'picacg'`），用于搜索/图片等。
  String get sourceKey;

  /// 源站显示名称（可用 `'xxx'.tl` 翻译）。
  String get source;

  /// 从数据提取标题。
  String? extractTitle(T data);

  /// 从数据提取封面 URL。
  String? extractCover(T data);

  /// 从数据提取标签分组：key = 分类名，value = 该类标签。
  Map<String, List<String>>? extractTags(T data);

  // ==========================================================
  // 强制实现：交互行为
  // ==========================================================

  /// 标签点击/搜索。
  void onTagTap(BuildContext context, String tag, String category);

  /// 是否启用标签中文翻译。eh/nh 源重写返回 true，jm/picacg 保持默认 false。
  bool get enableTagTranslation => false;

  /// 阅读。[ep] 为 1-based 章节序号。
  void onRead(BuildContext context, T data, {int ep});

  /// 下载。
  void onDownload(BuildContext context, T data);
  bool get supportsDownloadFolders => false;

  /// 部分章节已下载也应进入补章选择，不走整本删除重下。
  bool supportsChapterDownloads(T data) => false;
  void onDownloadLongPress(BuildContext context, T data) {}

  /// 收藏（点击收藏按钮）。完成后可通过 [refreshFavorite] 同步图标。
  void onFavorite(BuildContext context, T data);

  /// 「取消网络收藏」的实际执行者（各源实现）。
  ///
  /// 只在 [_confirmAndCancelPlatformFavorite] 的用户确认之后被调用。
  /// 返回值：
  /// - `true` —— 取消成功，**平台收藏已确定没了**（图标直接置为"未收藏"）；
  /// - `false` —— 失败；
  /// - `null` —— 请求成功但状态不确定（例如需要重新解析详情页），
  ///   此时基类回退到 [loadFavoriteState] 重新计算。
  ///
  /// 之所以要区分 `true` 与 `null`：`loadFavoriteState` 读的往往是**页面加载时的
  /// 快照**（JM 的 `data.isFavourite`、Picacg 的 `data.isFavourite`），取消后重读
  /// 仍是旧值，图标不会变 —— 这正是"提示成功但图标不动"的原因。
  Future<bool?> performCancelPlatformFavorite(T data) async => false;

  /// 长按操作栏的「收藏」按钮：确认后取消网络收藏。
  ///
  /// 做成"确认 + 执行"两步的模板方法：四个源共用同一段确认与结果处理，
  /// 各自只需实现 [performCancelPlatformFavorite]。
  @protected
  Future<void> _confirmAndCancelPlatformFavorite(
      BuildContext context, T data, bool wasFavorite) async {
    if (!wasFavorite) {
      showOperationFeedback(context, '当前未收藏，无需取消',
          status: OperationFeedbackStatus.existing);
      return;
    }
    final source = ComicSource.find(sourceKey);
    final account = source?.data['token'];
    final coverScope = source == null ? null : networkFavoriteCoverScopeFor(source);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('取消网络收藏'),
        content: const Text('确定取消这本漫画的网络收藏吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    if (!identical(source, ComicSource.find(sourceKey)) ||
        source?.data['token'] != account) {
      showOperationFeedback(context, '账号或来源已改变，请重新确认',
          status: OperationFeedbackStatus.failed);
      return;
    }
    final ticket = beginOperationFeedback(context, '正在取消网络收藏…',
        identityIsCurrent: () =>
            identical(source, ComicSource.find(sourceKey)) &&
            source?.data['token'] == account,
        // 041：取消方向只做淡出，不播收缩/过冲/圆环。
        favoriteTarget: false);
    try {
      final ok = await performCancelPlatformFavorite(data);
      if (ok == true && coverScope != null) {
        try {
          await forgetNetworkFavoriteCover(coverScope, id);
        } catch (error) {
          LogManager.addLog(LogLevel.warning, 'CoverNetworkFavorite',
              '取消成功，缓存关联待恢复：${error.runtimeType}');
        }
      }
      if (!context.mounted || !ticket.isCurrent) return;
      if (ok == null || ok == true) {
        // 图标语义是「平台 OR 本地」，但这里只做平台取消：直接熄灭图标。
        // **不能**重读 loadFavoriteState —— 四源它读的都是页面加载时的快照
        //（`data.isFavourite` / `data.favorite`），取消后重读仍是旧值，
        // 图标会"提示已取消却还亮着"（真机实测到的 bug）。
        refreshFavorite(ok == true ? false : await loadFavoriteState(data));
        if (!context.mounted) return;
        ticket.finish(ok == true ? '已取消网络收藏' : '操作已提交，收藏状态已重新核验');
      } else {
        ticket.finish('取消网络收藏失败', status: OperationFeedbackStatus.failed);
      }
    } on FavoriteCancellationPartial catch(result) {
      ticket.finish(result.message,status: OperationFeedbackStatus.partial);
    } catch (_) {
      ticket.finish('取消失败，未能确认网络收藏结果', status: OperationFeedbackStatus.failed);
    } finally {
      ticket.cancel();
    }
  }

  /// 供操作栏引用（`@protected` 的私有方法通过它暴露给同一实例的 build）。
  void Function(BuildContext context, T data, bool wasFavorite)?
      get onCancelPlatformFavorite => _confirmAndCancelPlatformFavorite;

  /// 加载收藏态（数据加载成功后调用）。
  Future<bool> loadFavoriteState(T data);

  /// 加载点赞态（数据加载成功后调用，默认 false）。
  /// 有点赞功能的源重写此方法，使点赞图标在进入页面时即反映已赞状态。
  Future<bool> loadLikeState(T data) async => false;

  // ==========================================================
  // 可选重写：附加信息
  // ==========================================================

  /// 副标题（通常是作者）。
  String? extractSubTitle(T data) => null;

  /// 简介。
  String? extractDescription(T data) => null;

  /// 总页数。
  int? extractPages(T data) => null;

  /// 浏览量。
  int? extractViews(T data) => null;

  /// 点赞数。
  int? extractLikes(T data) => null;

  /// 评论数。
  int? extractComments(T data) => null;

  /// 章节显示名列表（null 或空 = 无章节，隐藏章节区）。
  List<String>? extractEpisodes(T data) => null;

  /// 相关推荐（null 或空 = 隐藏推荐区）。
  List<OnlineComicRecommendation>? extractRecommendation(T data) => null;

  // ==========================================================
  // 可选重写：附加交互
  // ==========================================================

  /// 喜欢/点赞回调（非 null 才显示喜欢按钮）。
  void Function(BuildContext context, T data)? get onLike => null;

  /// 评论回调（非 null 才显示评论按钮）。
  void Function(BuildContext context, T data)? get onComment => null;

  /// 分享回调（非 null 才显示分享图标）。
  void Function(BuildContext context, T data)? get onShare => null;

  /// 章节长按回调（如 JM 强制在线阅读）。
  void Function(BuildContext context, T data, int ep)? get onEpisodeLongPress =>
      null;

  /// 收藏到本地。返回 null 则不显示「本地收藏」按钮。
  /// 各子类可重写此方法构建对应源的 FavoriteItem 并调用 LocalFavoritesManager。
  void Function(BuildContext context, T data)? get onLocalFavorite => null;

  /// 构建「收藏到本地」所需的本地收藏条目；返回 null 表示该源不支持本地收藏
  /// （长按轮盘里就不出现「收藏到本地」项）。
  ///
  /// 支持本地收藏的源**必须**让 [onFavorite] 也调用本方法 —— 两处共用同一份
  /// 构造，避免「长按快速收藏」与「面板收藏」写出字段口径不同的条目（各源的
  /// 目标 id / 封面 / 作者字段名本来就不统一）。
  ///
  /// Pixiv 无本地收藏，保持默认 null ⇒ 长按只有「取消网络收藏」一项。
  FavoriteItem? buildLocalFavoriteItem(T data) => null;

  /// 相似搜索回调，返回 null 则不显示「相似」按钮。
  /// 子类实现时构建搜索关键词并跳转到 OnlineSearchResultPage。
  void Function(BuildContext context, T data)? get onSearchSimilar => null;

  /// 返回当前漫画的候选下载 ID 列表，用于已下载状态检测。
  /// 返回 null 则跳过检测，按钮始终显示「下载」。
  List<String>? downloadCandidateIds(T data) => null;

  /// 推荐项点击回调。默认无操作。
  void onRecommendationTap(BuildContext context, T data, int index) {}

  /// 图片请求头（JM 封面需 `getJmImgHeaders()`，picacg 返回 null）。
  Map<String, String>? get imageHeaders => null;

  /// 章节区标题下方的说明文案。
  String? get episodesSubtitle => null;

  /// 章节标题下、按钮行上方的补充标签（可选；null 或空 → 整行不渲染）。
  ///
  /// 与 [episodesSubtitle] 的区别：后者是**固定口径**说明（如「带「卷」前缀为
  /// 合订本」），本方法是**随数据变化的标签词**（如「单话 / 单行本 / 番外篇」这类
  /// 章节分组名）。之所以要做成 `(data) → List<String>` 而不是 getter，是因为
  /// 分组名只存在于详情数据里，而 getter 在 build 时拿不到 `data`。
  /// 刻意不用 `extractTags` 冒充：标签区与章节区语义不同，混在一起会让
  /// 「信息」区出现与标签无关的章节结构词。
  List<String>? episodeGroupLabels(T data) => null;

  /// 替换「标题 → 一行元信息（来源/页数/统计）」之间的补充信息行（可选）。
  ///
  /// 基类信息区只有「来源 / 页数 / 浏览量 / 评论数」这几项固定字段；各源还有
  /// 自己的强信息（JM 的 ID，JS 源的作者、更新时间、点赞数）。给它们一个固定
  /// 插槽，就不必为了「加一行」重写整个 `_buildInfoSection`（那等于把基类的
  /// 布局整个复制一遍，后续维护两份）。
  ///
  /// 返回的 widget 接在标题之后、来源行之前；null → 完全不占位。
  Widget? buildInfoDetails(BuildContext context, T data) => null;

  /// 信息区统计行的补充项（可选；空 → 不渲染）。
  ///
  /// [OnlineComicStat] 的 `icon + 文案` 与基类自带的浏览量/评论数同款，
  /// 由基类统一排版（间距、换行、数字格式都由基类负责），子类只提供数据。
  /// `value` 用于语义与可搜索原文，`displayText` 用于展示（如「1.2万」）。
  List<OnlineComicStat>? buildInfoStats(BuildContext context, T data) => null;

  /// 信息区标题行下方、来源行上方的**次级动作条**（可选）。
  ///
  /// 用来放「继续阅读」这类只有部分源才能算出来的入口：它需要知道用户上次读到
  /// 哪一话，而基类只有 1-based 的 [onRead]，不掌握进度。做成插槽后，这种能力
  /// 留在具体页面里，基类保持源无关。
  Widget? buildSecondaryActions(
          BuildContext context, OnlineComicPageLogic<T> logic, T data) =>
      null;

  /// 章节区显示的 1-based 章节序号集合（可选；null → 显示全部 1..N）。
  ///
  /// 只影响**展示**：点击/长按回调拿到的仍是 `episodes` 列表里的 1-based 序号，
  /// 阅读链路与下载链路的口径不因它改变。分组渲染章节时用它把「组内顺序」
  /// 映射回全局序号，避免阅读器按组内序号取到别的章节。
  List<int>? visibleEpisodeIndexes(T data) => null;

  /// 替换整个章节区（可选；非 null 时完全接管）。
  ///
  /// 只给「章节需要分组展示」的源用：基类的 [OnlineComicEpisodesList] 是一张
  /// 平铺网格，表达不了分组结构，而分组又不能靠重排 `episodes` 实现——章节顺序
  /// 是阅读器 `loadEpNetwork(ep)` 的索引依据，重排会让 `ep` 指向别的章节。
  /// 返回 null → 走默认平铺列表，既有源行为零变化。
  Widget? buildEpisodesSectionOverride(
    BuildContext context,
    T data, {
    required List<String> episodes,
    required void Function(int ep) onEpisodeTap,
  }) =>
      null;

  /// 在标签区之后、简介区之前插入的自定义区块（可选）。
  Widget? buildCustomSection(BuildContext context, T data) => null;

  /// 在**简介区之后**、章节区之前插入的自定义区块（可选）。
  ///
  /// 与 [buildCustomSection] 的区别只在于插入位置：有些源的内容（例如 Pixiv 的
  /// 「作品页面预览」缩略图墙）体量大、偏"附属内容"，放在简介之后更符合阅读顺序——
  /// 先看信息与简介，再看逐页预览。
  ///
  /// 默认返回 null，对既有源零行为变化。
  Widget? buildSectionAfterDescription(BuildContext context, T data) => null;

  /// [buildSectionAfterDescription] 返回的区块是否贴满屏幕左右边缘。
  ///
  /// 默认 false：和其它详情内容一样保留 16dp 左右内边距。预览网格（venera
  /// 风格）需要为 true——由区块自己用 ListTile 的 16dp 对齐标题、网格只留
  /// 单元内边距，否则外层 16dp + 网格 8dp + 单元 4dp 会让两侧显得很空、卡片偏小。
  bool get fullBleedAfterDescription => false;

  /// 替换默认 [OnlineComicTagsSection] 的自定义标签区（可选）。
  ///
  /// 返回非 null 时，完全替代默认渲染；返回 null 则走默认逻辑。
  /// nhentai 用此钩子实现「ID 行置顶 + 页数/时间合并行」，其它源不重写。
  Widget? buildTagsSectionOverride(
          BuildContext context, T data, Map<String, List<String>> tags) =>
      null;

  // ==========================================================
  // 内部辅助
  // ==========================================================

  /// 按 [tag] 查找当前页面的逻辑层实例。
  OnlineComicPageLogic<T> get _logic =>
      StateController.find<OnlineComicPageLogic<T>>(tag: tag);

  /// 供子类在收藏操作完成后同步收藏按钮图标。
  @protected
  void refreshFavorite(bool value) => _logic.setFavorite(value);

  /// 供子类在点赞操作完成后同步点赞按钮图标。
  @protected
  void refreshLiked(bool value) => _logic.setLiked(value);

  /// 当前收藏态（子类 onFavorite 里据此正确 toggle，而非用不可变的 data 原始值）。
  @protected
  bool get currentFavorite => _logic.favorite;

  /// 当前点赞态。
  @protected
  bool get currentLiked => _logic.liked;

  // ==========================================================
  // 长按「收藏」：轮盘二选
  // ==========================================================

  /// 长按「收藏」按钮 → 轮盘二选（收藏到本地 / 取消网络收藏）。
  ///
  /// 轮盘项按当前源的能力**动态收集**：
  /// - [buildLocalFavoriteItem] 非 null（支持本地收藏）→ 加「收藏到本地」；
  /// - [onCancelPlatformFavorite] 非 null → 加「取消网络收藏」。
  ///
  /// 三项分支：
  /// - 2 项 → 弹轮盘，按回传 id 分发；
  /// - 1 项 → **直接执行**，等价改造前的单一长按行为（不为唯一选项多一次点击；
  ///   Pixiv 无本地条目，走的就是这条）；
  /// - 0 项 → 不挂长按。
  ///
  /// ## 为什么是 start / move / up 三段而不是一个函数
  ///
  /// 长按识别器赢下手势竞技场后，**后续的 move/up 只发给这个识别器**，不再
  /// hit-test 到别处 —— 轮盘 Overlay 里再挂 `Listener` 也收不到。所以必须由
  /// 长按识别器自己把位移/抬手转发给轮盘会话，否则表现就是
  /// "轮盘弹得出来、但滑不动也松不了手"。
  _FavoriteLongPressHandlers? _buildFavoriteLongPressHandlers(
      BuildContext context, OnlineComicPageLogic<T> logic, T data) {
    final localItem = buildLocalFavoriteItem(data);
    final cancelPlatform = onCancelPlatformFavorite;
    if (localItem == null && cancelPlatform == null) return null;

    final actions = <RadialAction>[
      if (localItem != null)
        const RadialAction(
          id: _favoriteWheelActionLocal,
          label: '收藏到本地',
          icon: Icons.bookmark_add_outlined,
          emphasized: true,
        ),
      if (cancelPlatform != null)
        const RadialAction(
          id: _favoriteWheelActionCancelPlatform,
          label: '取消网络收藏',
          icon: Icons.bookmark_remove_outlined,
          danger: true,
        ),
    ];

    // 当前打开的轮盘会话；move/up 都喂给它。1 项直执行分支不需要会话。
    RadialActionMenuSession? session;

    /// 本次长按是否**真的开始过**（`onLongPressStart` 被回调）。
    ///
    /// 为什么需要它：Flutter 的 `LongPressGestureRecognizer` 在**长按没有成立**
    /// 时（例如普通快速点击），pointer up 也会回调 `onLongPressCancel`。
    /// 如果把这个 cancel 无条件当成"长按被系统打断"，那么**用户在轮盘打开后
    /// 每一次点击**（包括点空白、点选项）都会先触发一次 cancel，抢在真正的
    /// 点击生效之前把轮盘收掉 —— 实测表现就是"点选项没反应"或"点空白却执行了
    /// 上一轮的高亮项"（2026-12-09 真机日志）。
    ///
    /// 只在 `start` 真正跑过之后才认 cancel，快速点击的 cancel 一律忽略。
    var longPressStarted = false;

    return _FavoriteLongPressHandlers(
      start: (globalPosition) {
        // P1：收藏请求进行中不弹轮盘（图标此时也是 busy 态），避免与进行中的
        // 收藏竞争同一份状态；写库重入另由 [OnlineComicPageLogic.localFavoriteBusy] 挡。
        if (logic.favoriteBusy) return;
        longPressStarted = true;
        if (actions.length == 1) {
          unawaited(_runFavoriteWheelAction(
              actions.single.id, context, logic, data, localItem));
          return;
        }
        session = startRadialActionMenu(
          context: context,
          globalPosition: globalPosition,
          actions: actions,
          // 首次使用的用户不知道圆环上的图标各是什么，可能把它当普通悬浮按钮；
          // 每项挂文字标签才能让"这一项是收藏到本地、那一项是取消网络收藏"自解释。
          showItemLabels: true,
        );
        final current = session!;
        unawaited(current.completed.then<void>((selected) {
          if (identical(session, current)) session = null;
          if (selected == null || !context.mounted) return;
          unawaited(
              _runFavoriteWheelAction(selected, context, logic, data, localItem));
        }));
      },
      move: (globalPosition) => session?.updatePointer(globalPosition),
      up: () {
        longPressStarted = false;
        final current = session;
        if (current == null) return;
        session = null;
        current.release();
      },
      cancel: () {
        // 快速点击（长按从未开始）的 cancel：不是手势被打断，什么都不做
        // —— 这次点击交给轮盘自己的点击层去判定（点选项选中 / 点空白收回）。
        if (!longPressStarted) return;
        longPressStarted = false;
        final current = session;
        if (current == null) return;
        session = null;
        current.cancel();
      },
    );
  }

  /// 分发长按轮盘选择。
  Future<void> _runFavoriteWheelAction(
    RadialActionId id,
    BuildContext context,
    OnlineComicPageLogic<T> logic,
    T data,
    FavoriteItem? localItem,
  ) async {
    switch (id) {
      case _favoriteWheelActionLocal:
        if (localItem != null) {
          await _addToFirstLocalFolder(context, logic, localItem);
        }
      case _favoriteWheelActionCancelPlatform:
        // 直接走现有的「确认 + 执行」模板方法，不复制它的确认框；
        // 未收藏时由它自己提示「当前未收藏，无需取消」。
        // 钩子签名是 `void Function(...)`（实现是 Future）：不 await，
        // 与改造前长按直接调用完全一致，确认与执行都在它内部完成。
        onCancelPlatformFavorite?.call(context, data, logic.favorite);
    }
  }

  /// 长按轮盘「收藏到本地」：加到默认分组的第一个收藏夹并给出明确提示。
  ///
  /// 提示文案与状态按 [QuickLocalFavoriteOutcome] 区分；「没有收藏夹」用中性
  /// 状态（不是失败），因为那只是用户还没建夹，不是写库出错。
  Future<void> _addToFirstLocalFolder(BuildContext context,
      OnlineComicPageLogic<T> logic, FavoriteItem item) async {
    // 重入保护：轮盘连点 / 长按连发时只写一次库（写库全程 await，期间为 true）。
    // 状态放在 logic 层（页面本体是 StatelessWidget，子类还都是 const 构造）。
    if (logic.localFavoriteBusy) return;
    logic.localFavoriteBusy = true;
    try {
      final outcome = await quickAddToFirstLocalFolder(item);
      if (!context.mounted) return;
      final (text, status, favoriteTarget) = _localFavoriteFeedback(outcome);
      showOperationFeedback(context, text,
          kind: OperationFeedbackKind.localFavorite,
          status: status,
          favoriteTarget: favoriteTarget);
    } finally {
      logic.localFavoriteBusy = false;
    }
  }

  /// [QuickLocalFavoriteOutcome] → （提示文案, 提示状态, 是否播收藏填充动效）。
  static (String, OperationFeedbackStatus, bool?) _localFavoriteFeedback(
      QuickLocalFavoriteOutcome outcome) {
    return switch (outcome) {
      QuickLocalFavoriteOutcome.added => (
          '已收藏到本地',
          OperationFeedbackStatus.success,
          true,
        ),
      QuickLocalFavoriteOutcome.alreadyPresent => (
          '已在本地收藏夹中',
          OperationFeedbackStatus.existing,
          null,
        ),
      QuickLocalFavoriteOutcome.noFolder => (
          '默认分组还没有收藏夹，先去收藏页新建一个',
          OperationFeedbackStatus.existing,
          null,
        ),
      QuickLocalFavoriteOutcome.failed => (
          '收藏失败，请重试',
          OperationFeedbackStatus.failed,
          null,
        ),
    };
  }

  /// 数字格式化（万位显示，如 12345 → 1.2万）。
  String _formatNumber(int n) {
    if (n < 10000) return n.toString();
    return '${(n / 10000).toStringAsFixed(1)}万';
  }

  // ==========================================================
  // build
  // ==========================================================

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: StateBuilder<OnlineComicPageLogic<T>>(
        tag: tag,
        init: OnlineComicPageLogic<T>(
          loadData: loadData,
          loadFavoriteState: loadFavoriteState,
          loadLikeState: onLike == null ? null : loadLikeState,
          onDataLoaded: _observeUntranslatedTags,
        ),
        builder: (logic) {
          logic.startLoadingIfNeeded();
          // 点击空白/非文字处清除信息区选中态：点击时让 SelectionArea 失焦，
          // SelectableRegion 焦点丢失即原生清空选区。translucent 不挡子级点击/滚动/长按选中。
          return GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => FocusScope.of(context).unfocus(),
            child: CustomScrollView(
              controller: logic.scrollController,
              slivers: [
                _buildAppBar(context, logic),
                if (logic.loading)
                  const SliverToBoxAdapter(
                    child: OnlineComicLoadingView(),
                  )
                else if (logic.error != null)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: _buildErrorView(context, logic),
                  )
                else if (logic.data != null)
                  ..._buildContent(context, logic, logic.data as T),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 把请求层的原始错误映射成中文呈现并接线行动按钮。
  ///
  /// 这段逻辑被 8 个继承页共用（6 个真源 + 声明式源示例/示例页），因此**不能**
  /// 出现源专属判断：诊断 URL 与登录能力分别来自映射层能力表和源注册表，
  /// 未登记能力的源自然不显示对应按钮。
  Widget _buildErrorView(
    BuildContext context,
    OnlineComicPageLogic<T> logic,
  ) {
    final error = describeOnlineSourceError(
      sourceKey: sourceKey,
      context: OnlineSourceErrorContext.detail,
      rawMessage: logic.error ?? '',
      errorCode: logic.errorCode,
      statusCode: logic.statusCode,
      itemId: id,
    );
    final canLogin = ComicSource.find(sourceKey)?.account != null;
    final diagnosticUrl = error.diagnosticUrl;
    return OnlineComicErrorView(
      error: error,
      onRetry: logic.retry,
      onLogin: canLogin
          ? () async {
              await openOnlineSourceLogin(context, sourceKey);
              // 登录页返回后重试一次：登录成功会刷新凭据，失败则维持错误态。
              if (context.mounted) logic.retry();
            }
          : null,
      onOpenWeb: diagnosticUrl == null
          ? null
          : () => openOnlineSourceWebDiagnostics(context, diagnosticUrl),
      onCopyDiagnostics: () => copyOnlineSourceDiagnostics(context, error),
    );
  }

  Future<void> _observeUntranslatedTags(T data, String operationId) async {
    if (sourceKey != 'ehentai' && sourceKey != 'nhentai') return;
    try {
      if (!tagTranslationsReady) {
        try {
          await loadTagTranslations();
        } catch (_) {
          // The collector keeps a bounded observation queue until retry.
        }
      }
      // A search/local/read observation may have arrived before the shared
      // translation table finished loading.  Flush that complete operation
      // before adding this detail observation so readiness does not silently
      // strand earlier tags until an unrelated future observation.
      if (tagTranslationsReady) {
        await UntranslatedTagCoordinator.instance.flushPending();
      }
      final tags = extractTags(data);
      if (tags == null || tags.isEmpty) return;
      await UntranslatedTagCoordinator.instance.observe(
        UntranslatedTagObservation(
          source: sourceKey,
          comicId: id,
          operationId: operationId,
          context: 'online-detail',
          categorized: tags,
        ),
      );
    } catch (_) {
      // Collection is diagnostic side data and must not change page behavior.
    }
  }

  /// 详情页标题栏。
  ///
  /// ## 为什么这里**没有**右上角「⋯」菜单
  ///
  /// venera 的详情页标题栏有「⋯」菜单（复制链接 / 在浏览器打开等），本仓的
  /// 内置源与 JS 源都**没有**（用户按 venera 截图对比提出过）。
  ///
  /// 刻意不做的原因：
  /// 1. **会破坏「与内置源对齐」**：8 个继承页全部共用本方法，加 actions 就是
  ///    给全部详情页一并加，而不是只补 JS 源；
  /// 2. **本仓没有等价能力**：菜单项要靠「作品页 URL」，而 `JsComicDetail` 与
  ///    内置源的详情模型都不带这个字段（venera 的 `ComicDetails` 也不带）；
  ///    能拿到的只有源主页 URL（`record.url`），打开的是站点首页而不是这本作品；
  /// 3. 要加就得给基类开一个 `buildAppBarActions` 钩子，属公共契约变更，
  ///    应由独立任务统一设计，不夹在某一次「详情页字段对齐」里顺手做。
  Widget _buildAppBar(BuildContext context, OnlineComicPageLogic<T> logic) {
    final data = logic.data;
    final title = data == null ? null : extractTitle(data as T);
    return SliverAppBar(
      pinned: true,
      title: AnimatedOpacity(
        opacity: logic.showAppbarTitle && title != null ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 200),
        child: Text(title ?? ''),
      ),
    );
  }

  List<Widget> _buildContent(
      BuildContext context, OnlineComicPageLogic<T> logic, T data) {
    // 数据态首次构建时挂载滚动监听（attachScrollListener 内部去重）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      logic.attachScrollListener();
      final candidates = downloadCandidateIds(data);
      if (candidates != null && !logic.downloaded) {
        logic.checkDownloadedState(candidates);
      }
    });

    final custom = buildCustomSection(context, data);
    final afterDescription = buildSectionAfterDescription(context, data);
    final tags = extractTags(data);
    final description = extractDescription(data);
    final episodes = extractEpisodes(data);
    final recommendation = extractRecommendation(data);

    final before = <Widget>[
      _buildInfoSection(context, data),
      const SizedBox(height: 20),
      _buildActions(context, logic, data),
      const SizedBox(height: 20),
      const Divider(),
      if (tags != null && tags.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text('信息', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        buildTagsSectionOverride(context, data, tags) ??
            OnlineComicTagsSection(
              sourceKey: sourceKey,
              tags: tags,
              onTagTap: (t, c) => onTagTap(context, t, c),
              enableTagTranslation: enableTagTranslation,
            ),
        const SizedBox(height: 16),
        const Divider(),
      ],
      if (custom != null) ...[
        const SizedBox(height: 12),
        custom,
        const SizedBox(height: 16),
        const Divider(),
      ],
      if (description != null && description.isNotEmpty) ...[
        const SizedBox(height: 12),
        Text('简介', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        Text(description, style: Theme.of(context).textTheme.bodyMedium),
        const SizedBox(height: 16),
        const Divider(),
      ],
    ];
    final after = <Widget>[
      if (episodes != null && episodes.isNotEmpty) ...[
        const SizedBox(height: 12),
        // 章节区优先给子类的完整接管（分组渲染）；返回 null 才走默认平铺。
        // 为什么不在基类里内建分组：分组结构（组名 → 章节）只有部分源的
        // 数据模型才有，基类泛型 T 拿不到，硬塞进来的结果就是一串
        // `dynamic` 转换。真正通用的部分（点击序号 → onRead）仍由基类传入。
        buildEpisodesSectionOverride(
              context,
              data,
              episodes: episodes,
              onEpisodeTap: (ep) => onRead(context, data, ep: ep),
            ) ??
            OnlineComicEpisodesList(
              episodes: episodes,
              subtitle: episodesSubtitle,
              groupLabels: episodeGroupLabels(data),
              visibleIndexes: visibleEpisodeIndexes(data),
              onEpisodeTap: (ep) => onRead(context, data, ep: ep),
              onEpisodeLongPress: onEpisodeLongPress == null
                  ? null
                  : (ep) => onEpisodeLongPress!(context, data, ep),
            ),
      ],
      if (recommendation != null && recommendation.isNotEmpty) ...[
        const SizedBox(height: 16),
        const Divider(),
        const SizedBox(height: 12),
        Text('相关推荐', style: Theme.of(context).textTheme.titleSmall),
        const SizedBox(height: 8),
        OnlineComicRecommendationGrid(
          sourceKey: sourceKey,
          comics: recommendation,
          headers: imageHeaders,
          onComicTap: (i) => onRecommendationTap(context, data, i),
        ),
      ],
      SizedBox(height: MediaQuery.of(context).padding.bottom + 16),
    ];

    if (fullBleedAfterDescription && afterDescription != null) {
      // 预览等需要贴边的区块夹在两段带 16dp 内边距的内容之间；分隔线仍与
      // 其它区块对齐，避免全宽横线显得突兀。
      return [
        SliverList(
          delegate: SliverChildListDelegate([
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: before,
              ),
            ),
            const SizedBox(height: 12),
            afterDescription,
            const SizedBox(height: 16),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 16),
              child: Divider(),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: after,
              ),
            ),
          ]),
        ),
      ];
    }

    return [
      SliverList(
        delegate: SliverChildListDelegate([
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ...before,
                if (afterDescription != null) ...[
                  const SizedBox(height: 12),
                  afterDescription,
                  const SizedBox(height: 16),
                  const Divider(),
                ],
                ...after,
              ],
            ),
          ),
        ]),
      ),
    ];
  }

  Widget _buildInfoSection(BuildContext context, T data) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final title = extractTitle(data) ?? '';
    final pages = extractPages(data);
    final views = extractViews(data);
    final comments = extractComments(data);
    final extraDetails = buildInfoDetails(context, data);
    final extraStats = buildInfoStats(context, data) ?? const <OnlineComicStat>[];

    Widget valueAction({
      required String displayText,
      String? rawSearchValue,
      required Widget child,
    }) {
      final normalized = (rawSearchValue ?? displayText).trim();
      return InfoValueAction(
        data: InfoValueData(
          displayText: displayText,
          rawSearchValue: normalized,
        ),
        onSearch:
            normalized.isEmpty ? null : () => onTagTap(context, normalized, ''),
        child: child,
      );
    }

    final stats = <Widget>[];
    void addStat(IconData icon, String displayText, String rawValue) {
      stats.add(
        valueAction(
          displayText: displayText,
          rawSearchValue: rawValue,
          child: _statRow(textTheme, colorScheme,
              OnlineComicStat(icon: icon, displayText: displayText)),
        ),
      );
    }

    if (views != null) {
      addStat(Icons.visibility_outlined, _formatNumber(views), '$views');
    }
    if (comments != null) {
      addStat(Icons.comment_outlined, _formatNumber(comments), '$comments');
    }
    // 子类补充的统计项接在内置项之后：同一行、同一套图标与文字规格，
    // 顺序上保持「基类通用字段在前，源特有字段在后」的可预期性。
    //
    // 注意 `onSearch` 一律给函数、由 [InfoValueData.hasSearchableText] 决定能不能点：
    // 数字统计（点赞数、评论数）本来就不该当搜索关键词，给 null 更明确。
    for (final stat in extraStats) {
      final raw = (stat.value ?? stat.displayText).trim();
      final row = _statRow(textTheme, colorScheme, stat);
      stats.add(
        InfoValueAction(
          data: InfoValueData(displayText: stat.displayText, rawSearchValue: raw),
          // 精确值只在被缩写时才有意义；没有 tooltip 说明显示值就是精确值。
          onSearch: null,
          child: stat.tooltip == null
              ? row
              : Tooltip(message: stat.tooltip!, child: row),
        ),
      );
    }

    final coverSource = ComicSource.find(sourceKey);
    final coverUrl = extractCover(data) ?? '';
    final coverProvider = coverSource == null
        ? onlineCoverProvider(url: coverUrl, headers: imageHeaders ?? const {},
            identity: CoverIdentity.fromSource(sourceKey, id))
        : onlineComicCoverProvider(source: coverSource,
            comic: CustomComic(title, '', coverUrl, id, const [], '', sourceKey),
            headers: imageHeaders);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        OnlineComicCover(
          url: extractCover(data) ?? '',
          headers: imageHeaders,
          provider: coverProvider,
          onTap: (extractCover(data) ?? '').isEmpty
              ? null
              : () {
                  final heroTag = 'online-cover-${sourceKey}_$id';
                  Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => _OnlineCoverPreviewPage(
                      url: extractCover(data)!,
                      headers: imageHeaders,
                      heroTag: heroTag,
                      provider: coverProvider,
                    ),
                  ));
                },
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                title,
                style: textTheme.titleMedium,
              ),
              // 源特有补充行（作者 / 更新时间 / ID…）紧跟标题：它们是「这作品是谁的、
              // 什么时候更新」这类与标题同级的识别信息，比来源站名更重要，
              // 所以排在来源行之前，而不是塞进页面下半部的标签区。
              if (extraDetails != null) ...[
                const SizedBox(height: 6),
                extraDetails,
              ],
              const SizedBox(height: 8),
              Row(children: [
                const Icon(Icons.public, size: 16),
                const SizedBox(width: 4),
                Expanded(
                  child: valueAction(
                    displayText: source,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        source,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall
                            ?.copyWith(color: colorScheme.onSurfaceVariant),
                      ),
                    ),
                  ),
                ),
              ]),
              if (pages != null) ...[
                const SizedBox(height: 6),
                Row(children: [
                  const Icon(Icons.menu_book_outlined, size: 16),
                  const SizedBox(width: 4),
                  valueAction(
                    displayText: '$pages 页',
                    rawSearchValue: '$pages',
                    child: Text(
                      '$pages 页',
                      style: textTheme.bodySmall
                          ?.copyWith(color: colorScheme.onSurfaceVariant),
                    ),
                  ),
                ]),
              ],
              if (stats.isNotEmpty) ...[
                const SizedBox(height: 6),
                Wrap(spacing: 12, runSpacing: 4, children: stats),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// 信息区统计行的单项排版：16dp 图标 + 4dp 间距 + `bodySmall` 文字。
  ///
  /// 抽成方法是因为「基类自带项」与「子类补充项」必须长得一模一样；
  /// 两处各写一份 Row 迟早会在字号或颜色上漂移。
  static Widget _statRow(
    TextTheme textTheme,
    ColorScheme colorScheme,
    OnlineComicStat stat,
  ) =>
      Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(stat.icon, size: 16),
          const SizedBox(width: 4),
          Text(
            stat.displayText,
            style:
                textTheme.bodySmall?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        ],
      );

  Widget _buildActions(
      BuildContext context, OnlineComicPageLogic<T> logic, T data) {
    final likes = extractLikes(data);
    // 长按「收藏」的三段手势回调（null = 该源没有任何长按动作）。
    // 必须在这里算一次、分别挂到 start/move/up 上：它们共享同一个轮盘会话，
    // 分三次调用会各建一个会话。
    final favoriteLongPress = _buildFavoriteLongPressHandlers(context, logic, data);

    // 上排图标行：从头开始 / 分享 / 收藏 / 赞 / 评论
    final iconActions = <Widget>[
      OnlineComicIconAction(
        icon: Icons.play_circle_outline,
        label: '从头开始',
        onTap: () => onRead(context, data, ep: 1),
      ),
      if (onShare != null)
        OnlineComicIconAction(
          icon: Icons.share_outlined,
          label: '分享',
          onTap: () => onShare!(context, data),
        ),
      OnlineComicIconAction(
        key: const ValueKey('online-comic-favorite-action'),
        icon: logic.favorite ? Icons.bookmark : Icons.bookmark_border,
        // 041：与轻提示同一套收藏填充动效（收缩 → 过冲 → 圆环 + #FF3B5C）。
        iconWidget: OnlineComicFavoriteIcon(favorited: logic.favorite),
        label: logic.favoriteBusy
            ? logic.favorite
                ? '正在取消'
                : '正在收藏'
            : logic.favorite
                ? '取消收藏'
                : '收藏',
        active: logic.favorite,
        busy: logic.favoriteBusy,
        onTap: () => onFavorite(context, data),
        onLongPressAt: favoriteLongPress?.start,
        onLongPressMove: favoriteLongPress?.move,
        onLongPressUp: favoriteLongPress?.up,
        onLongPressCancel: favoriteLongPress?.cancel,
      ),
      if (onLike != null)
        OnlineComicIconAction(
          icon: logic.liked ? Icons.thumb_up : Icons.thumb_up_outlined,
          label: likes != null ? _formatNumber(likes) : '喜欢',
          active: logic.liked,
          onTap: () => onLike!(context, data),
        ),
      if (onComment != null)
        OnlineComicIconAction(
          icon: Icons.chat_bubble_outline,
          label: '评论',
          onTap: () => onComment!(context, data),
        ),
      if (onSearchSimilar != null)
        OnlineComicIconAction(
          icon: Icons.search_outlined,
          label: '相似',
          onTap: () => onSearchSimilar!(context, data),
        ),
      if (onLocalFavorite != null)
        OnlineComicIconAction(
          icon: Icons.bookmark_add_outlined,
          label: '本地收藏',
          onTap: () => onLocalFavorite!(context, data),
        ),
    ];

    final secondary = buildSecondaryActions(context, logic, data);

    return Column(
      children: [
        // 次级动作条（可选）：放在主图标行之上。像「继续阅读第 N 话」这种
        // 依赖阅读进度的入口不属于任何源都有的能力，由子类通过插槽提供；
        // 空实现返回 null → 这里连 SizedBox 都不占，旧页面布局零变化。
        if (secondary != null) ...[
          secondary,
          const SizedBox(height: 8),
        ],
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [for (final a in iconActions) Expanded(child: a)],
        ),
        const SizedBox(height: 16),
        // 下排两个大胶囊：下载 / 阅读
        Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Expanded(
                    child: OnlineComicPillButton(
                      label: '下载',
                      onLongPress: supportsDownloadFolders
                          ? () => onDownloadLongPress(context, data)
                          : null,
                      onTap: supportsDownloadFolders ||
                              supportsChapterDownloads(data) ||
                              !logic.downloaded
                          ? () => onDownload(context, data)
                          : () async {
                              final confirm = await showDialog<bool>(
                                context: context,
                                builder: (ctx) => AlertDialog(
                                  title: const Text('重新下载'),
                                  content: const Text('已有本地文件，是否删除后重新下载？'),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.of(ctx).pop(false),
                                      child: const Text('取消'),
                                    ),
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.of(ctx).pop(true),
                                      child: const Text('删除并下载'),
                                    ),
                                  ],
                                ),
                              );
                              if (confirm == true && context.mounted) {
                                final candidates = downloadCandidateIds(data);
                                if (candidates != null) {
                                  await logic.deleteDownload(candidates);
                                }
                                if (context.mounted) {
                                  onDownload(context, data);
                                }
                              }
                            },
                    ),
                  ),
                  if (logic.downloaded &&
                      !supportsDownloadFolders &&
                      downloadCandidateIds(data) != null) ...[
                    const SizedBox(width: 4),
                    _DeleteDownloadAction(
                      onTap: logic.isDeleting
                          ? null
                          : () async {
                              final candidates = downloadCandidateIds(data);
                              if (candidates == null) return;
                              logic.isDeleting = true;
                              logic.update();
                              try {
                                final action = await showDialog<String>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    title: const Text('删除下载'),
                                    content: const Text('确定要删除本地已下载文件吗？'),
                                    actions: [
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(ctx).pop(null),
                                        child: const Text('取消'),
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(ctx).pop('permanent'),
                                        child: const Text('直接删除'),
                                      ),
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(ctx).pop('trash'),
                                        child: const Text('移入回收站'),
                                      ),
                                    ],
                                  ),
                                );
                                if (!context.mounted || action == null) {
                                  return;
                                }
                                if (action == 'permanent') {
                                  await logic.deleteDownloadPermanently(
                                    candidates,
                                  );
                                } else {
                                  await logic.deleteDownload(candidates);
                                }
                              } finally {
                                if (context.mounted) {
                                  logic.isDeleting = false;
                                  logic.update();
                                }
                              }
                            },
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: OnlineComicPillButton(
                label: '阅读',
                filled: true,
                onTap: () => onRead(context, data, ep: 1),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// 已下载时显示在下载按钮右侧的「删除下载」入口。
///
/// 样式对齐原项目图标行动作：delete_outline 图标（主题色）+ 12px 文字。
class _DeleteDownloadAction extends StatelessWidget {
  const _DeleteDownloadAction({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        height: 72,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(
              Icons.delete_outline,
              size: 24,
              color: Theme.of(context).colorScheme.primary,
            ),
            const SizedBox(height: 4),
            const Text('删除下载', style: TextStyle(fontSize: 12)),
          ],
        ),
      ),
    );
  }
}

/// 封面全屏预览页（与 picacg 详情页 `_CoverPreviewPage` 同构）。
///
/// 供 [BaseOnlineComicPage] 各源子类（jm/nhentai/eh）的封面点击预览使用；
/// [headers] 透传给 [NetworkImage]（JM 封面需要 `getJmImgHeaders()`）。
class _OnlineCoverPreviewPage extends StatelessWidget {
  const _OnlineCoverPreviewPage({
    required this.url,
    required this.headers,
    required this.heroTag,
    this.provider,
  });

  final String url;
  final Map<String, String>? headers;
  final String heroTag;
  final ImageProvider? provider;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('图片'.tl),
      ),
      body: Hero(
        tag: heroTag,
        child: PhotoView(
          minScale: PhotoViewComputedScale.contained * 0.9,
          imageProvider: provider ?? NetworkImage(url, headers: headers),
          filterQuality: FilterQuality.medium,
          loadingBuilder: (context, event) {
            return const ColoredBox(
              color: Colors.black,
              child: Center(child: CircularProgressIndicator()),
            );
          },
          errorBuilder: (context, error, stackTrace, retry) {
            return ColoredBox(
              color: Colors.black,
              child: Center(
                child: IconButton(
                  tooltip: '重试'.tl,
                  color: Colors.white,
                  icon: const Icon(Icons.refresh),
                  onPressed: retry,
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 收藏按钮长按的三段手势回调。
///
/// 拆成三段是因为长按识别器赢下手势竞技场后，后续 move/up **只发给识别器**，
/// 不会 hit-test 到轮盘所在的 Overlay；轮盘的「滑动切换高亮 / 抬手提交」
/// 必须靠这里转发。详见 [BaseOnlineComicPage._buildFavoriteLongPressHandlers]。
class _FavoriteLongPressHandlers {
  const _FavoriteLongPressHandlers({
    required this.start,
    required this.move,
    required this.up,
    required this.cancel,
  });

  /// 长按触发（`onLongPressStart`）：拿触点坐标，2 项时弹轮盘。
  final void Function(Offset globalPosition) start;

  /// 按住移动（`onLongPressMoveUpdate`）：喂给轮盘算高亮项。
  final void Function(Offset globalPosition) move;

  /// 长按抬手（`onLongPressUp`）：让轮盘提交。
  final VoidCallback up;

  /// 长按被系统打断（`onLongPressCancel`）：收起轮盘、**不提交**。
  ///
  /// ⚠️ 与 [up] 必须分开：`LongPressGestureRecognizer` 在长按**没成立**时
  /// （普通点击）也会回调 cancel，调用方要按"本次长按是否真的开始过"过滤，
  /// 否则轮盘打开后的每次点击都会先被 cancel 掉。
  final VoidCallback cancel;
}