import 'dart:async';
import 'dart:convert';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/components/batch_download_operation_queue.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/components/pixiv_bookmark_feedback.dart';
import 'package:picakeep/components/comics_page_selector.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comics_list_mode.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_detail_backfill.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/pages/illust_scroll_anchor.dart';
import 'package:picakeep/pages/online_common/blocked_comic_placeholder.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart';
import 'package:picakeep/pages/online_common/online_comic_favorite_item.dart';
import 'package:picakeep/pages/online_common/online_recommendation_card.dart';
import 'package:picakeep/pages/online_common/waterfall_columns.dart';
import 'package:picakeep/pages/favorites/local_folder_copy_sheet.dart';
import 'package:picakeep/pages/share_plaza/plaza_destination.dart';
import 'package:picakeep/pages/share_plaza/plaza_entry.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'search_options_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:uuid/uuid.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';

import 'online_search_logic.dart';

/// Converts only the tags already present in a search brief into observations.
/// Search must not issue detail requests just to fill the untranslated-tag
/// store, and pagination must reuse the caller's operation id.
@visibleForTesting
List<UntranslatedTagObservation> buildOnlineSearchTagObservations({
  required String sourceKey,
  required Iterable<BaseComic> items,
  required String operationId,
}) {
  final source = sourceKey.trim().toLowerCase();
  if (source != 'ehentai' && source != 'nhentai') {
    return const <UntranslatedTagObservation>[];
  }
  final observations = <UntranslatedTagObservation>[];
  for (final item in items) {
    final tags = item.tags;
    if (tags.isEmpty) continue;
    if (source == 'ehentai' && item is! EhGalleryBrief) continue;
    if (source == 'nhentai' && item is! NhentaiComicBrief) continue;
    observations.add(
      UntranslatedTagObservation(
        source: source,
        comicId: item.id,
        flat: tags,
        operationId: operationId,
        context: 'online-search',
      ),
    );
  }
  return observations;
}

/// 首次请求前把调用方传入的 option 规范化到该源声明的合法取值。
///
/// - 源没有搜索声明、或声明了空选项列表:原样保留传入值,不臆造选项;
/// - 传入值精确命中某个 [SearchOption.value]:原样保留(空串是 EH/NH 的合法值,
///   不能用 `isEmpty` 当成"未选择");
/// - 未命中:回落到该源 [SearchPageData.defaultOption]。
///
/// 结果页的请求与弹窗高亮共用这一个值,因此不存在"界面正确但请求仍在用旧值"的
/// 分叉;详情页标签直跳等传入空串的调用点也在这里被统一纠正。
@visibleForTesting
String resolveSearchOptionForSource(ComicSource source, String option) {
  final data = source.searchPageData;
  if (source.key == 'nhentai') {
    option = const {
          'date': '',
          'recent': '',
          'popular-today': '&sort=popular-today',
          'popular-week': '&sort=popular-week',
          'popular-month': '&sort=popular-month',
          'popular': '&sort=popular'
        }[option] ??
        option;
  }
  if (data == null || data.searchOptions.isEmpty) {
    return option;
  }
  for (final item in data.searchOptions) {
    if (item.value == option) {
      return option;
    }
  }
  return data.defaultOption;
}

/// 结果页**会话判废**用的登录态/账号摘要。
///
/// 为什么必须只取账号字段、而不能用整份 `source.data` 的哈希（原来的写法是
/// `jsonEncode(source.data).hashCode`）：详情页浏览期间会有代码**顺手补写源数据**
/// 的非账号字段，实测写入点至少四处 ——
///   * `pixiv_network.dart` 的 `_saveUserId` 写 `data['userId']`（收藏列表读不到
///     uid 时自愈补写，且**静默**不发 `availabilityChanges` 通知）；
///   * `picacg_network.dart` 的 `updateProfile` 写 `data['user']`（401 重登路径）；
///   * `jm.dart` 的 `applyJmReloginProfile` 写 token/name/uid（启动预热与手动重登）；
///   * 声明式源重装会替换实例（那一项由 `identical(...)` 单独负责）。
/// 这些写入原本会让返回时的身份比对判定"源/账号已变"，进而清空整个查询会话并
/// 从第 1 页重搜 —— 用户看到的就是"打开作品返回后列表被清空重载"。
///
/// 字段按源逐个核对自 `lib/comic_source/built_in/*.dart` 与各网络层的**实际写入点**
/// （只取登录时写入、退出时清除的字段；`account.first` 只取账号名，绝不取密码）：
///   * picacg：`token` + `user['id']`（`updateProfile` 会重写 `user`，故只取 id，
///     不取整份 profile —— 昵称/头像之类改写给进来不算换账号）；
///   * pixiv：只取 `token`。`userId`/`name` **有意排除**：`userId` 是懒补写的缓存
///     （`pixiv_login_page.dart` 从 cookie 猜、`_saveUserId` 自愈），且本页进入详情
///     时的账号身份判据就是 `pixivDetailAccountIdentity(source) => data['token']`
///     （`online_comic_list_item.dart:390`）。换账号必然换 PHPSESSID，故 token 足够；
///   * jm：`token` + `account.first`。`name`/`uid` 排除 —— `applyJmReloginProfile`
///     会在启动预热与手动重登时重写它们，纳入就是回到原 bug；
///   * ehentai / nhentai / komiic：`token` + `name`（komiic 偶发缺 name，回退到
///     `account.first`，与会话指纹 `_komiicFingerprint` 同口径）。
/// 里站/表站切换（`settings[20]`）语义等同换账号，由调用方 `_sourceIdentity` 保留。
///
/// **认不出的源（声明式源）保留原行为**：回退到整份 data 的哈希。宁可对这类源
/// 多判废一次（代价是白等一次网络），也不要在"不知道哪些字段是账号字段"时闭眼
/// 放宽 —— 放宽成"永不判废"会让换账号后继续展示上一个账号的结果。这条回退只在
/// 状态变化时命中，不在滚动热路径上。
///
/// 返回值只用于 `Object.hash`，不参与日志与公开 ID；超长 token 走 hashCode，
/// 避免把一个 JWT 原样带进身份串。函数本身**不构造网络层对象**（`EhNetwork()`
/// 的构造函数即 `sqlite3.open`，不得出现在这里）。
@visibleForTesting
String searchSourceLoginDigest(ComicSource source) {
  String text(Object? value) => value?.toString() ?? '';
  // 超长凭据只取哈希：身份比较不需要原文，也没必要把整串带进哈希入参。
  String token(Object? value) {
    final raw = text(value);
    return raw.length > 256 ? raw.hashCode.toString() : raw;
  }

  String listFirst(Object? value) =>
      value is List && value.isNotEmpty ? text(value.first) : '';

  switch (source.key) {
    case 'picacg':
      final user = source.data['user'];
      final userId = user is Map ? text(user['id']) : '';
      return 'picacg|${token(source.data['token'])}|$userId'
          '|${listFirst(source.data['account'])}';
    case 'pixiv':
      return 'pixiv|${token(source.data['token'])}';
    case 'jm':
      return 'jm|${token(source.data['token'])}'
          '|${listFirst(source.data['account'])}';
    case 'ehentai':
    case 'nhentai':
      return '${source.key}|${token(source.data['token'])}'
          '|${text(source.data['name'])}';
    case 'komiic':
      return 'komiic|${token(source.data['token'])}'
          '|${text(source.data['name']).isNotEmpty ? text(source.data['name']) : listFirst(source.data['account'])}';
    default:
      return 'unknown|${jsonEncode(source.data).hashCode}';
  }
}

class OnlineSearchResultPage extends StatefulWidget {
  const OnlineSearchResultPage({
    super.key,
    required this.source,
    required this.keyword,
    required this.option,
    this.query,
    @visibleForTesting this.batchDownloadEntryBuilder,
    @visibleForTesting this.onlineDetailTagsFetcher,
  });

  final ComicSource source;
  final String keyword;
  final String option;
  final SearchQuery? query;
  @visibleForTesting
  final OnlineBatchDownloadEntryBuilder? batchDownloadEntryBuilder;

  /// 120 号计划：详情全量 tags 的取数注入口（仅测试注入 fake；生产为 null →
  /// 走真实网络）。只替换「每源网络取数」，分派与拍平在 `online_detail_tags.dart`。
  @visibleForTesting
  final OnlineDetailTagsFetcher? onlineDetailTagsFetcher;

  @override
  State<OnlineSearchResultPage> createState() => _OnlineSearchResultPageState();
}

class _OnlineSearchResultPageState extends State<OnlineSearchResultPage> {
  /// 宽屏阈值:>=400dp 显示两个图标,<400dp 折叠为"更多"菜单。
  /// 依据原项目 search_result_page.dart 的同一阈值。
  static const double _wideLayoutThreshold = 400;

  final _logic = OnlineSearchLogic();
  final _scrollController = ScrollController();
  final _batchDownloadSession = BatchDownloadSession();
  final _pendingBatchKeys = <String>{};
  final _batchRequestVersions = <String, int>{};

  /// 多选 key → 选中时的条目快照。
  ///
  /// `BatchDownloadSession` 只存 key/title，不持有 `BaseComic`；翻页 /
  /// `_rebuildItems` / 屏蔽过滤 / 循环加载会重建 `_items`，所以批量「收藏到
  /// 本地」按 key 取本快照，不反查 `_items`（否则会漏转已选条目）。
  final _batchSelectedComics = <String, BaseComic>{};

  /// 本页主动弹出的「收藏到本地」面板打开期间为 true。
  ///
  /// 面板由本页 `showLocalFolderCopySheet`（`showModalBottomSheet`）push 为模态
  /// 路由，打开期间 `ModalRoute.of(context)?.isCurrent` 会变成 false，但页面并未
  /// 离开。[_isBatchRequestCurrent] 用它豁免路由判据，避免在飞 prepare 返回详情
  /// 时被误判过期、`discardIfStale` 清掉已选（120 §13.14.9）。离页/切源/换查询/
  /// 换代际仍由其它判据取消（TickerMode、session 活跃、待选 key、版本、来源、账号）。
  bool _localFavoriteOverlayOpen = false;

  /// 操作任务队列（53 号计划 C5）：多选准备/提交的统一反馈。
  final _operationQueue = OperationQueueController();
  final _queueHighlight = OperationQueueHighlightController();
  final _queueToast = OperationQueueToastController();

  /// sessionKey -> GlobalKey；供点击通知后判断条目是否已构建并 ensureVisible。
  final _queueTargetKeys = OperationQueueTargetKeys();

  /// 真实边界锚（067）：只服务 Pixiv 瀑布流分支。
  ///
  /// 注入页面的 `_scrollController` 而不是自建 —— 本页的触底续页、
  /// 悬浮按钮显隐都挂在那一个 controller 上，自建一个永远不会滚动的
  /// controller 会让 `capture` 恒返回 null（`IllustScrollAnchor` 已支持注入）。
  late final _illustAnchor = IllustScrollAnchor(controller: _scrollController);

  /// 瀑布流滚动视图的 Key：`capture` 需要滚动视图**自己的** RenderBox 算视口。
  ///
  /// 不能用 `MediaQuery.padding.top + searchBarHeight` 拼：`searchBarHeight` 是
  /// build 内局部量，Scaffold 还可能叠加安全区；RenderBox 与 `capture` 内部的
  /// `localToGlobal` 才是同一坐标系。
  final _scrollViewKey = GlobalKey(debugLabel: 'pixiv-search-scroll');

  /// 瀑布流卡片的收藏态控制器（与探索页同形：`shared()` 只共享 state store，
  /// controller 本身是新实例并在构造里 `addListener`，**必须**在 dispose 释放）。
  final _bookmarks = RecommendationBookmarkController.shared();
  late final _keywordController = TextEditingController(text: widget.keyword);
  final _items = <BaseComic>[];

  /// 已提交查询(与输入框草稿 [_keywordController] 有意分离)。
  late String _keyword = widget.keyword;
  late ComicSource _source;
  late String _option;
  late SearchQuery _query;
  late SearchQuerySession _session;
  final _rawPages = <int, List<BaseComic>>{};
  final _pageOffsets = <int, double>{};
  int _furthestPage = 0;
  int _segmentStart = 1;
  int _segmentEnd = 1;
  int? _failedPage;

  /// 连续自动续页次数。新搜索归零；某次续页产生可见且可滚动的列表时归零。
  /// 上限用于防止“远端持续返回空页 + next”时的瞬时连发。
  int _autoContinueCount = 0;
  int? _navigationPage;
  List<BaseComic> _lastRenderedItems = const [];
  ({String id, double inset})? _captureAnchor() {
    if (!_scrollController.hasClients || _lastRenderedItems.isEmpty) {
      return null;
    }
    // ListView 的垂直内边距把第一条推到 8dp 之后,不扣掉这个原点,
    // 捕获与恢复会各偏 8dp(来回一次再偏一次),且永远对齐不到条目边界。
    const listPadding = 8.0;
    var offset = _scrollController.offset - listPadding;
    for (final comic in _lastRenderedItems) {
      final height = _itemHeight(comic);
      if (offset < height) {
        return (id: comic.id, inset: offset < 0 ? 0.0 : offset);
      }
      offset -= height;
    }
    // 视口顶已经越过最后一条:锚到最后一条、内缩 0(原样保留)。
    return (id: _lastRenderedItems.last.id, inset: 0);
  }

  void _restoreAnchor(({String id, double inset})? anchor,
      {double fallback = 0}) {
    final generation = _searchGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _searchGeneration ||
          !_scrollController.hasClients) {
        return;
      }
      // 未命中时保持调用方给的兜底,而不是掉回 0:
      // 锚点丢失(条目被屏蔽/翻译改变导致 id 不在列表里)不得表现为"回到顶部"。
      var offset = fallback;
      if (anchor != null) {
        var sum = 8.0; // 与 `_captureAnchor` 的 listPadding 同源,见步骤 3。
        for (final comic in _visibleItems) {
          if (comic.id == anchor.id) {
            offset = sum + anchor.inset;
            break;
          }
          sum += _itemHeight(comic);
        }
      }
      _scrollController
          .jumpTo(offset.clamp(0, _scrollController.position.maxScrollExtent));
    });
  }

  int _identity = 0;
  bool get _paginated => readComicsListMode() == ComicsListMode.paginated;

  /// 只有 Pixiv 走瀑布流；其它源必须逐字保留原有 `ListView`。
  ///
  /// 参照 019 轮 012 的教训：只判"入口类型/是否推荐"会把其它源静默改版。
  /// 这里是**唯一出口**，不允许在 build 里再散落 `key == 'pixiv'` 的判断。
  bool get _isPixivWaterfall => _source.key.toLowerCase() == 'pixiv';

  int _sourceIdentity(ComicSource source) => Object.hash(
      source.key,
      identical(ComicSource.find(source.key), source),
      source.onlineGeneration,
      // 可见性与启用状态共同构成源身份：R18 开关切换后本页要立即重算/回退，
      // 不能只删除列表而让当前结果继续停留在隐藏源上。
      source.isEnabled && source.isListed,
      searchSourceLoginDigest(source),
      source.key == 'ehentai' ? appdata.settings[20] : '');

  int _page = 1;
  int? _maxPage;
  bool _loading = false;
  String? _error;
  int _searchGeneration = 0;
  String _searchOperationId = '';

  /// 弹窗进行中标记:只用于避免桌面连击叠开,不参与请求串行。
  bool _dialogOpen = false;

  /// 悬浮搜索按钮当前是否可见(向下滚隐藏、向上滚或贴边界显示)。
  bool _showFab = true;

  @override
  void initState() {
    super.initState();
    _source = widget.source;
    _option = resolveSearchOptionForSource(_source, widget.option);
    _query = widget.query ??
        SearchQuery(
            sourceKey: _source.key,
            inputKeyword: _keyword,
            option: _option,
            // query 为空的兜底路径也跟随持久化开关（正常路径由 widget.query 注入）。
            bypassSiteFilters: _source.key == 'ehentai' &&
                readEhSiteFilterBypass(source: _source));
    _identity = _sourceIdentity(_source);
    _scrollController.addListener(_handleScroll);
    _scrollController.addListener(_handleFabVisibility);
    QueryCollections.changes.addListener(_displayChanged);
    ComicSource.availabilityChanges.addListener(_availabilityChanged);
    App.displaySettingsVersion.addListener(_displayChanged);
    tagTranslationChanges.addListener(_displayChanged);
    // 旧路由/深链进入时源可能已被 R18 可见性开关隐藏：直接显示空态+提示，
    // 不发起搜索请求（入口正常时不会走到这个分支）。
    if (_source.isListed) {
      _search();
    } else {
      _error = '该来源已隐藏，请先在设置中开启 R18 内置源';
    }
  }

  @override
  void dispose() {
    QueryCollections.changes.removeListener(_displayChanged);
    ComicSource.availabilityChanges.removeListener(_availabilityChanged);
    App.displaySettingsVersion.removeListener(_displayChanged);
    tagTranslationChanges.removeListener(_displayChanged);
    _rawPages.clear();
    _pageOffsets.clear();
    _scrollController.removeListener(_handleScroll);
    _scrollController.removeListener(_handleFabVisibility);
    // 注入形态：不会二次释放 `_scrollController`（由本页自己 dispose）。
    _illustAnchor.dispose();
    // `shared()` 共享的只是 `PixivBookmarkStateStore`，controller 本身是新实例
    // 且构造时 addListener，不释放会留监听与状态条目（探索页/作者页都显式释放）。
    _bookmarks.dispose();
    // 队列控制器先于会话销毁：会话 dispose 会清空条目并 notify，桥接层已随
    // 子树先卸载；这里先取消队列自己的计时器，避免页面已销毁但完成项 2s
    // 计时器仍在跑（与网络收藏页同序）。
    _operationQueue.dispose();
    _queueHighlight.dispose();
    _queueToast.dispose();
    _batchDownloadSession.dispose();
    _scrollController.dispose();
    _keywordController.dispose();
    super.dispose();
  }

  /// 取瀑布流锚点：viewport 用滚动视图自己的 RenderBox（全局坐标）。
  ({String id, double y, double offset})? _captureWaterfallAnchor() {
    final box = _scrollViewKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    final top = box.localToGlobal(Offset.zero).dy;
    return _illustAnchor.capture(
      [for (final c in _lastRenderedItems) c.id],
      top,
      top + box.size.height,
    );
  }

  void _displayChanged() {
    if (_isPixivWaterfall) {
      // 真实边界锚：瀑布流每条高度不同，固定高度反推必错位。
      final anchor = _captureWaterfallAnchor();
      final generation = _searchGeneration;
      if (mounted) {
        setState(() {
          _rebuildItems();
        });
        _illustAnchor.restore(
          anchor,
          // 判据必须含"查询代次未变"与"仍在瀑布流分支"：否则切源/重搜后的
          // 旧回调会把新列表拉回去。
          isCurrent: () =>
              mounted &&
              generation == _searchGeneration &&
              _isPixivWaterfall &&
              _scrollController.hasClients,
        );
      }
      return;
    }
    final anchor = _captureAnchor();
    // 必须在 setState 之前取偏移:重建后布局可能被修改,
    // 之后再读就不是用户看到的位置了。
    final fallback =
        _scrollController.hasClients ? _scrollController.offset : 0.0;
    if (mounted) {
      setState(() {
        _rebuildItems();
      });
      _restoreAnchor(anchor, fallback: fallback);
    }
  }

  /// 登录/换号返回：只重读当前列表的收藏态，**不重搜**。
  ///
  /// 搜索结果本身与登录态无关；新账号的爱心由卡片按新 account 调
  /// `ensureConfirmedState` 重新解析（store 里没有该 account 的条目）。
  void _onAccountsChanged() {
    if (mounted) setState(() {});
  }

  void _availabilityChanged() {
    if (!mounted) return;
    // 设置页改了开关后，本次尚未重搜的查询也要跟随持久化值；本页自己的
    // 提交写入用 notify: false，不会走到这里。
    if (_source.key == 'ehentai' &&
        _query.bypassSiteFilters != readEhSiteFilterBypass(source: _source)) {
      _query = _query.copyWith(
          bypassSiteFilters: readEhSiteFilterBypass(source: _source));
    }
    if (_identity == _sourceIdentity(_source)) return;
    _clearBatchSelection();
    _searchGeneration++;
    final registered = ComicSource.find(_source.key);
    if (registered == null ||
        !registered.isEnabled ||
        !registered.isListed ||
        (registered.requiresLogin && !registered.isLoggedIn)) {
      setState(() {
        _loading = false;
        _items.clear();
        _rawPages.clear();
        _error = '该源已隐藏、停用或登录状态已改变';
      });
    } else {
      _source = registered;
      unawaited(_search());
    }
  }

  String? _blocking(BaseComic comic) => findBlockingKeyword(comic,
      keywords: readBlockingKeywords(),
      translateTag: (tag) => lookupTagTranslation(tag, 'tags').displayText);
  List<BaseComic> get _allowedItems => _items
      .where((c) => !needsBlockingTranslation(c) && _blocking(c) == null)
      .toList();
  List<BaseComic> get _visibleItems => readHideBlockedComics()
      ? _items
          .where((c) => needsBlockingTranslation(c) || _blocking(c) == null)
          .toList()
      : _items;
  double _itemHeight(BaseComic comic) => onlineComicHeight(context, comic);
  Future<void> _checkIdentityAfterNavigation() async {
    if (mounted && _identity != _sourceIdentity(_source)) {
      _availabilityChanged();
    } else if (mounted) {
      setState(() {});
    }
  }

  bool get _canChangeOption {
    final data = _source.searchPageData;
    return data != null &&
        (data.searchOptions.isNotEmpty ||
            // JS 自定源的多组选项走 `optionGroups`。第一组恰好没有选项时
            // `searchOptions`（从第一组派生的单值视图）会是空的，但后面几组
            // 可能仍有选项 —— 只判 `searchOptions` 会让「改选项」入口消失。
            data.optionGroups.isNotEmpty ||
            data.supportsLanguage ||
            data.supportsEhFilters);
  }

  void _handleScroll() {
    // 失败态只允许用户显式重试:错误条「重试」或重新提交搜索。
    // 不早退的话,续页失败后列表仍在原位、`_allowedItems` 非空,
    // 任何一次触底/布局通知都会把同一个失败页再发一遍。
    if (_paginated || _loading || _error != null) return;
    if (_allowedItems.isEmpty) return;
    if (_maxPage != null && _segmentEnd >= _maxPage!) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 420) {
      _search(loadMore: true);
    }
  }

  /// 悬浮搜索按钮的滚动显隐。
  ///
  /// 用 `ScrollController` 的 `userScrollDirection` 判定(不是上游的
  /// `NotificationListener` + `scrollDelta!`):`jumpTo` 这类**程序化滚动**会把方向
  /// 保持为 `idle`,所以翻页、回顶、锚点恢复都不会误触发显隐;而上游那种只看
  /// `scrollDelta` 符号的写法会被程序化滚动影响,且对可空值强解包会崩。
  void _handleFabVisibility() {
    // `_search()` 的 `_resetScrollToTop()` 与 `_items.clear()` 会让
    // `maxScrollExtent` 瞬间归零并抛出瞬态通知,不保护会越界抛异常。
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final atEdge = position.pixels <= position.minScrollExtent + 4 ||
        position.pixels >= position.maxScrollExtent - 4;
    final newShow =
        atEdge || position.userScrollDirection != ScrollDirection.reverse;
    // 必须早退:滚动通知每帧都来,不早退就是每帧 setState。
    if (newShow == _showFab) return;
    setState(() => _showFab = newShow);
  }

  /// 新一次查询回到列表顶部。
  ///
  /// 调用点已经处于 loading 状态、且 items 已清空,滚动监听不会因此触发加载
  /// 下一页;不依赖 post-frame 回调,避免旧回调重置较新查询的滚动位置。
  void _resetScrollToTop() {
    if (!_scrollController.hasClients) return;
    if (_scrollController.position.pixels == 0) return;
    _scrollController.jumpTo(0);
  }

  /// 错误条「重试」。
  ///
  /// 连续模式下，首屏从未成功（`_furthestPage == 0`）或失败页已越过
  /// “已成功页 + 1”（游标链已断）时，只能从第 1 页新建请求；
  /// 否则重试原失败页，保留已加载条目。
  /// 分页模式不做“回第 1 页”分流：用户可能从第 1 页直接跳到第 10 页，
  /// `failed(10) > _furthestPage(1) + 1` 是正常的跳页结果，不是游标断裂。
  void _retryFailedPage() {
    final failed = _failedPage;
    if (failed == null || _furthestPage == 0) {
      unawaited(_search());
      return;
    }
    if (!_paginated && failed > _furthestPage + 1) {
      unawaited(_search());
      return;
    }
    unawaited(_search(loadMore: true, targetPage: failed));
  }

  Future<void> _search({bool loadMore = false, int? targetPage}) async {
    if (loadMore && _loading) return;

    // 快照本次请求的全部归属,await 之后不再读取可变的页面配置。
    final source = _source;
    if (!source.isListed) {
      // 防御旧路由/深链：源被 R18 可见性开关隐藏后不再发起任何搜索请求。
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '该来源已隐藏，请先在设置中开启 R18 内置源';
        });
      }
      return;
    }
    final identity = _sourceIdentity(source);
    final oldPage = _page;
    if (!loadMore && identity != _identity) _clearBatchSelection();
    if (loadMore && identity != _identity) {
      await _search();
      return;
    }
    if (!loadMore) {
      try {
        _query = _logic.prepare(
            source, _query.copyWith(inputKeyword: _keyword, option: _option));
      } on FormatException catch (e) {
        setState(() {
          _error = e.message;
          _loading = false;
        });
        return;
      }
      _option = _query.option;
      _identity = identity;
      _session = source.searchPageData!.openSession(_query);
      _rawPages.clear();
      _pageOffsets.clear();
      _furthestPage = 0;
      _segmentStart = 1;
      _segmentEnd = 1;
    }

    final int generation;
    final String operationId;
    final int nextPage;
    if (loadMore) {
      generation = _searchGeneration;
      operationId = _searchOperationId;
      nextPage = targetPage ?? (_paginated ? _furthestPage : _segmentEnd) + 1;
    } else {
      _searchGeneration++;
      _searchOperationId = 'online-search-${const Uuid().v4()}';
      generation = _searchGeneration;
      operationId = _searchOperationId;
      nextPage = 1;
    }

    setState(() {
      _loading = true;
      _error = null;
      _failedPage = null;
      if (!loadMore) {
        _items.clear();
        _maxPage = null;
        _page = 1;
        // 回顶了,显式复位悬浮按钮:不依赖滚动通知兜底(程序化回顶不改
        // `userScrollDirection`,那条通知根本不会来)。写在这个 setState 里而不是
        // 外面,是为了让"清空 + 复位"落在同一次重建上。
        _showFab = true;
        // 新搜索复位自动续页计数:续页路径不得清它,否则持续空页会无限连发。
        _autoContinueCount = 0;
      }
    });
    if (!loadMore) {
      _resetScrollToTop();
    }

    final Res<List<BaseComic>> res;
    try {
      res = await _session(nextPage);
    } catch (error) {
      if (!mounted || generation != _searchGeneration) return;
      if (identity != _sourceIdentity(source)) {
        _availabilityChanged();
        return;
      }
      setState(() {
        _loading = false;
        _error = error.toString();
        _failedPage = nextPage;
        _page = oldPage;
      });
      return;
    }

    if (!mounted || generation != _searchGeneration) return;
    if (identity != _sourceIdentity(source)) {
      _availabilityChanged();
      return;
    }

    if (res.error) {
      // 错误必须在外层终止:失败 Res 的 data getter 会抛异常。
      setState(() {
        _loading = false;
        _error = res.errorMessageWithoutNull;
        _failedPage = nextPage;
        _page = oldPage;
      });
      return;
    }

    final items = res.dataOrNull ?? const <BaseComic>[];
    setState(() {
      _loading = false;
      _page = nextPage;
      final sub = res.subData;
      final total = sub is int ? sub : int.tryParse('$sub');
      if (total != null) _maxPage = total;
      _rawPages.remove(nextPage);
      _rawPages[nextPage] = List<BaseComic>.unmodifiable(items);
      if (nextPage > _furthestPage) _furthestPage = nextPage;
      if (items.isEmpty && (source.searchPageData?.stopsOnEmptyPage ?? true)) {
        _maxPage = _page;
      }
      _rebuildItems();
      _prunePages();
    });
    unawaited(
      _observeSearchResults(
        items,
        sourceKey: source.key,
        operationId: operationId,
      ),
    );
    unawaited(_maybeAutoContinue());
  }

  /// 自动续页：按钮删除后，用户“无法自己继续”的三类场景由这里接管。
  ///
  /// 必须在 post-frame 里判断：刚 setState 完的列表还没有完成布局，
  /// 此时 `maxScrollExtent` 仍是上一帧的值，直接判断会误判“不可滚动”。
  Future<void> _maybeAutoContinue() async {
    final generation = _searchGeneration;
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || generation != _searchGeneration) return;
    if (_paginated || _loading || _error != null) return;
    if (_maxPage != null && _segmentEnd >= _maxPage!) return;
    // 当前段确实成功过，否则下一帧也只会打一个无游标的页（EH 尤其如此）。
    if (_furthestPage < _segmentEnd) return;

    final needsFill = _visibleItems.isEmpty ||
        _allowedItems.isEmpty ||
        !_scrollController.hasClients ||
        _scrollController.position.maxScrollExtent <= 0;
    if (!needsFill) {
      _autoContinueCount = 0;
      return;
    }

    if (_autoContinueCount >= 3) {
      _showMessage('已自动续页多次仍无可用结果，请调整筛选或重新搜索');
      return;
    }
    _autoContinueCount++;
    await _search(loadMore: true);
  }

  Future<void> _openComic(BaseComic comic) async {
    final returnPage = _page;
    _navigationPage = returnPage;
    if (_source.key != 'pixiv') {
      await openOnlineComic(context, _source, comic);
      _navigationPage = null;
      await _checkIdentityAfterNavigation();
      return;
    }
    final source = _source;
    final generation = _searchGeneration;
    final account = pixivDetailAccountIdentity(source);
    bool isCurrent() =>
        mounted &&
        generation == _searchGeneration &&
        source == _source &&
        account == pixivDetailAccountIdentity(source);
    final session = PixivDetailSession(
      scope: PixivDetailScope.search,
      continuationPosition: _furthestPage,
      entries:
          _allowedItems.map((item) => onlinePixivDetailEntry(source, item)),
      hasMore: _maxPage == null || _page < _maxPage!,
      ownerIsCurrent: isCurrent,
      loadMore: () async {
        if (_loading) throw StateError('入口正在加载');
        await _search(loadMore: true);
        if (_error != null) throw StateError(_error!);
        return PixivDetailBatch(
          _allowedItems.map((item) => onlinePixivDetailEntry(source, item)),
          hasMore: _maxPage == null || _furthestPage < _maxPage!,
          continuationPosition: _furthestPage,
          allowEmptyContinuation: true,
        );
      },
    );
    await openOnlineComic(context, source, comic, detailSession: session);
    if (isCurrent() && _paginated && _rawPages.containsKey(returnPage)) {
      setState(() {
        _page = returnPage;
        _rebuildItems();
      });
    }
    _navigationPage = null;
    if (isCurrent()) setState(() {});
    await _checkIdentityAfterNavigation();
  }

  void _rebuildItems() {
    _items.clear();
    if (_paginated) {
      _items.addAll(_rawPages[_page] ?? const []);
    } else {
      var start = _page, end = _page;
      while (_rawPages.containsKey(start - 1)) {
        start--;
      }
      while (_rawPages.containsKey(end + 1)) {
        end++;
      }
      _segmentStart = start;
      _segmentEnd = end;
      for (var p = start; p <= end; p++) {
        _items.addAll(_rawPages[p] ?? const []);
      }
    }
    // 锚点 Key 只增不删（`IllustScrollAnchor` 内部是 `putIfAbsent`），连续模式
    // 翻十来页后头部会攒下上百个 GlobalKey。条目集合每变一次顺手清一次；不要
    // 每帧调（这已经是"集合变化"的唯一入口）。
    if (_isPixivWaterfall) {
      _illustAnchor.retain([for (final c in _items) c.id]);
    }
  }

  void _prunePages() {
    if (!_paginated) return;
    while (_rawPages.length > 8) {
      final victim =
          _rawPages.keys.firstWhere((p) => p != _page && p != _navigationPage);
      _rawPages.remove(victim);
      _pageOffsets.remove(victim);
    }
  }

  Future<void> _goPage(int page) async {
    if (_loading || page < 1 || (_maxPage != null && page > _maxPage!)) return;
    if (_scrollController.hasClients) {
      _pageOffsets[_page] = _scrollController.offset;
    }
    final cached = _rawPages.remove(page);
    if (cached != null) {
      setState(() {
        _rawPages[page] = cached;
        _page = page;
        _error = null;
        _rebuildItems();
      });
    } else {
      await _search(loadMore: true, targetPage: page);
    }
    if (!mounted || _page != page || !_scrollController.hasClients) return;
    _restoreAnchor(null, fallback: _pageOffsets[page] ?? 0);
  }

  /// 悬浮按钮的动作:**提交输入框内容**;关键词没变时**重跑当前查询**。
  ///
  /// 键盘可能正开着(用户在输入框打完字直接按按钮),先收键盘再提交,
  /// 否则结果会在一屏被键盘占掉一半的高度里刷新。
  void _submitFromFab() {
    FocusScope.of(context).unfocus();
    unawaited(_submitSearch(_keywordController.text, force: true));
  }

  Future<void> _submitSearch(String keyword, {bool force = false}) async {
    SearchQuery query;
    try {
      query = _logic.prepare(_source, _query.copyWith(inputKeyword: keyword));
    } on FormatException catch (e) {
      _showMessage(e.message);
      return;
    }
    if (!force && query == _query) return;
    _clearBatchSelection();
    try {
      await _logic.addSearchHistory(query.inputKeyword);
    } catch (_) {
      if (mounted) _showMessage('搜索历史保存失败，本次搜索仍继续');
    }
    if (!mounted) return;
    setState(() {
      _keyword = query.inputKeyword;
      _query = query;
    });
    unawaited(_search());
  }

  Future<void> _observeSearchResults(
    Iterable<BaseComic> items, {
    required String sourceKey,
    required String operationId,
  }) async {
    final observations = buildOnlineSearchTagObservations(
      sourceKey: sourceKey,
      items: items,
      operationId: operationId,
    );
    try {
      if (!tagTranslationsReady) {
        try {
          await loadTagTranslations();
        } catch (_) {
          // The coordinator retains observations while the table is unavailable.
        }
      }
      if (tagTranslationsReady) {
        await UntranslatedTagCoordinator.instance.flushPending();
      }
      if (observations.isEmpty) return;
      await UntranslatedTagCoordinator.instance.observeBatch(observations);
    } catch (_) {
      // Tag collection is side data and must not affect search rendering.
    }
  }

  /// 切换源:弹窗只改临时选择,确认后原地应用新源并按同一已提交关键词重搜。
  Future<void> _changeSource() async {
    if (_dialogOpen) return;
    _dialogOpen = true;
    try {
      FocusScope.of(context).unfocus();
      final keys = _logic.searchableSources.map((e) => e.key).toList();
      final picked = await showDialog<String>(
        context: context,
        builder: (_) => _SourcePickerDialog(
          sourceKeys: keys,
          currentKey: _source.key,
        ),
      );
      if (!mounted || picked == null) return;

      // 弹窗关闭后重新校验:期间源可能被移除、被隐藏或登录态失效。
      final target = ComicSource.find(picked);
      if (target == null || target.searchPageData == null) {
        _showMessage('该源当前不可搜索');
        return;
      }
      if (!target.isListed) {
        _showMessage('该来源已隐藏，请先在设置中开启 R18 内置源');
        return;
      }
      if (!target.isEnabled || (target.requiresLogin && !target.isLoggedIn)) {
        _showMessage('该源未登录');
        return;
      }
      if (target.key == _source.key) return;

      _clearBatchSelection();
      setState(() {
        _source = target;
        _query = _logic.initialQuery(target, keyword: _keyword);
        _option = resolveSearchOptionForSource(
          target,
          target.searchPageData!.defaultOption,
        );
      });
      unawaited(_search());
    } finally {
      _dialogOpen = false;
    }
  }

  /// 搜索选项:弹窗内只改临时选择,确认且值变化才重搜。
  Future<void> _changeOption() async {
    if (_dialogOpen) return;
    final data = _source.searchPageData;
    if (data == null || !_canChangeOption) return;
    _dialogOpen = true;
    try {
      FocusScope.of(context).unfocus();
      var draft = _query;
      String? draftError;
      final formKey = GlobalKey<FormState>();
      final picked = await showDialog<SearchQuery>(
          context: context,
          builder: (context) => StatefulBuilder(
              builder: (context, update) => AlertDialog(
                      title: const Text('搜索选项'),
                      // 外宽 = min(600, 屏宽 - 48)：水平 inset 从默认 40 降到
                      // 24，省下的 32dp 给小屏；maxWidth 封顶，避免桌面端被
                      // 内容撑到「屏宽 - 80」。
                      insetPadding: const EdgeInsets.symmetric(
                          horizontal: 24, vertical: 24),
                      constraints:
                          const BoxConstraints(minWidth: 280, maxWidth: 600),
                      content: SizedBox(
                          key: const ValueKey('search-options-content'),
                          width: double.maxFinite,
                          child: SingleChildScrollView(
                              child: Form(
                                  key: formKey,
                                  child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (draftError != null)
                                          Padding(
                                              padding: const EdgeInsets.only(
                                                  bottom: 12),
                                              child: Semantics(
                                                  liveRegion: true,
                                                  child: Text(draftError!,
                                                      style: TextStyle(
                                                          color:
                                                              Theme.of(context)
                                                                  .colorScheme
                                                                  .error)))),
                                        SearchOptionsForm(
                                            data: data,
                                            query: draft,
                                            onChanged: (v) => update(() {
                                                  draft = v;
                                                  draftError = null;
                                                }))
                                      ])))),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(context),
                            child: const Text('取消')),
                        FilledButton(
                            onPressed: () {
                              if (!(formKey.currentState?.validate() ??
                                  false)) {
                                return;
                              }
                              try {
                                final q = _logic.prepare(_source, draft);
                                draftError = null;
                                Navigator.pop(context, q);
                              } on FormatException catch (e) {
                                update(() => draftError = e.message);
                              }
                            },
                            child: const Text('确认'))
                      ])));
      if (!mounted ||
          picked == null ||
          picked == _query ||
          picked.sourceKey != _source.key) {
        return;
      }
      // 先落盘、后 setState、后重搜。写入用 notify: false，避免源可用性广播
      // 触发一次多余的并发首屏请求（本页监听 availabilityChanges）。
      if (picked.bypassSiteFilters != readEhSiteFilterBypass(source: _source)) {
        try {
          await writeEhSiteFilterBypass(_source, picked.bypassSiteFilters,
              notify: false);
        } catch (error) {
          if (mounted) _showMessage('开关保存失败：$error');
          return;
        }
      }
      _clearBatchSelection();
      setState(() {
        _query = picked;
        _option = picked.option;
      });
      unawaited(_search());
    } finally {
      _dialogOpen = false;
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  String _batchKey(ComicSource source, BaseComic comic) =>
      '${source.key}:${comic.id}';

  void _clearBatchSelection() {
    for (final key in _pendingBatchKeys) {
      _batchRequestVersions[key] = (_batchRequestVersions[key] ?? 0) + 1;
    }
    _pendingBatchKeys.clear();
    _batchDownloadSession.cancel();
    _batchSelectedComics.clear();
  }

  bool _isBatchRequestCurrent({
    required String key,
    required int requestVersion,
    required ComicSource source,
    required int sourceGeneration,
    required Object? account,
    required SearchQuery query,
    required int searchGeneration,
  }) =>
      mounted &&
      _batchDownloadSession.isActive &&
      TickerMode.valuesOf(context).enabled &&
      // 120 §13.14.9：本页主动弹出的收藏面板会让本 route 暂时 isCurrent=false，
      // 但页面没有离开——期间豁免该判据，避免在飞 prepare 晚到被判过期并
      // discardIfStale 清掉已选；其余判据仍生效，真正离页/切源/换查询仍取消准备。
      (_localFavoriteOverlayOpen ||
          (ModalRoute.of(context)?.isCurrent ?? true)) &&
      _pendingBatchKeys.contains(key) &&
      _batchRequestVersions[key] == requestVersion &&
      identical(source, _source) &&
      source.onlineGeneration == sourceGeneration &&
      source.isEnabled &&
      (!source.requiresLogin || source.isLoggedIn) &&
      source.data['token'] == account &&
      _query == query &&
      _searchGeneration == searchGeneration;

  Future<void> _toggleBatchSelection(BaseComic comic) async {
    if (_batchDownloadSession.isSubmitting) return;
    final source = _source;
    final key = _batchKey(source, comic);
    if (_batchDownloadSession.contains(key)) {
      if (_pendingBatchKeys.remove(key)) {
        _batchRequestVersions[key] = (_batchRequestVersions[key] ?? 0) + 1;
      }
      _batchDownloadSession.remove(key);
      _batchSelectedComics.remove(key);
      return;
    }

    final query = _query;
    final searchGeneration = _searchGeneration;
    final sourceGeneration = source.onlineGeneration;
    final account = source.data['token'];
    final requestVersion = (_batchRequestVersions[key] ?? 0) + 1;
    _batchRequestVersions[key] = requestVersion;
    _pendingBatchKeys.add(key);
    final selectionContext = context;
    final selected = _batchDownloadSession.select(
      key: key,
      title: comic.title,
      prepare: (sessionIsCurrent) async {
        bool isCurrent() =>
            sessionIsCurrent() &&
            _isBatchRequestCurrent(
              key: key,
              requestVersion: requestVersion,
              source: source,
              sourceGeneration: sourceGeneration,
              account: account,
              query: query,
              searchGeneration: searchGeneration,
            );

        void discardIfStale() {
          if (sessionIsCurrent()) {
            _batchDownloadSession.remove(key);
            _batchSelectedComics.remove(key);
          }
        }

        try {
          if (!mounted || !isCurrent()) {
            discardIfStale();
            return null;
          }
          final builder = widget.batchDownloadEntryBuilder;
          final plan = builder == null
              ? await prepareOnlineBatchDownloadPlan(
                  source: source,
                  comic: comic,
                  key: key,
                  isCurrent: isCurrent,
                )
              // ignore: use_build_context_synchronously
              : await builder(selectionContext, source, comic, key).then(
                  (entry) =>
                      entry == null ? null : readyBatchDownloadPlan(entry),
                );
          if (!isCurrent()) {
            discardIfStale();
            return null;
          }
          if (plan == null) {
            return null;
          }
          return plan;
        } catch (_) {
          // 逐条准备失败由 `BatchDownloadOperationQueueBinding` 投影为常驻队列
          // 项（带条目标题与原因），页面不再弹旧 SnackBar（53 号计划 C5/C6-11）。
          if (!isCurrent()) discardIfStale();
          rethrow;
        } finally {
          if (mounted && _batchRequestVersions[key] == requestVersion) {
            setState(() => _pendingBatchKeys.remove(key));
          }
        }
      },
    );
    if (selected && _batchDownloadSession.contains(key)) {
      _batchSelectedComics[key] = comic;
    }
    if (!selected && mounted && _batchRequestVersions[key] == requestVersion) {
      setState(() => _pendingBatchKeys.remove(key));
    }
  }

  Future<void> _enqueueBatchSelection() async {
    // 53 号计划 C5/C6：逐条准备/提交反馈由 `BatchDownloadOperationQueueBinding`
    // 投影；页面不再弹旧的汇总 SnackBar，避免同屏双通道。
    await _batchDownloadSession.enqueueAll(context: context);
    // 成功/已存在项已移出会话；失败项仍在会话里，保留其快照供重试。
    _batchSelectedComics.removeWhere(
        (key, _) => !_batchDownloadSession.contains(key));
  }

  /// 批量收藏失败/无跳过时的轻提示（与网络收藏页 `_showBatchMessage` 同形）：
  /// 统一走 `showOperationFeedback`，不用 SnackBar，避免与结果胶囊双通道。
  void _showBatchMessage(String message,
      {OperationFeedbackStatus status = OperationFeedbackStatus.success}) {
    if (!mounted) return;
    showOperationFeedback(context, message,
        kind: OperationFeedbackKind.localFavorite, status: status);
  }

  /// 当前多选是否仍与提交时是同一批 key（集合相等）且会话仍活跃。
  bool _isSameBatchSelection(List<String> submittedKeys) {
    if (!_batchDownloadSession.isActive) return false;
    final currentKeys = [
      for (final s in _batchDownloadSession.selections) s.key
    ];
    return currentKeys.length == submittedKeys.length &&
        submittedKeys.every(currentKeys.contains);
  }

  /// 把当前多选的搜索结果条目「收藏到本地」（118 号计划 §6.4；120 §13 免等待）。
  ///
  /// 按 `session.selections` 的顺序取 [_batchSelectedComics] 快照，经
  /// [buildOnlineFavoriteItems] 统一构造与去重；**同步**弹出与本地收藏「复制到
  /// 收藏夹」同一套底部面板（[showLocalFolderCopySheet] 写入模式：无来源夹 + 选中
  /// 条目），面板写库（列表 tags）完成后返回 [LocalFolderCopyOutcome]。
  ///
  /// 120 §13（免等待）：面板之前不再 `await` 取详情，也不显示任何等待/进度提示；
  /// 面板返回且 `outcome != null`（写库成功）后，**在 `if (!mounted) return;`
  /// 之前**用 `unawaited` 启动后台静默补全（[backfillLocalFavoriteDetailTags]：
  /// 对 added/alreadyPresent 关系把 tags 回写为详情全量；失败/空静默，不依赖
  /// 页面）。提示走 [buildLocalFolderCopySummary] 与 [showLocalFolderCopyFeedback]
  /// （`verb: '添加'`）。仅在 `outcome.allCompleted` 且提交后选择集合与提交时一致
  /// 时退出多选态；取消或部分失败保留选择态。
  Future<void> _collectSelectedToLocalFavorites() async {
    // 118 既有并发保护：下载提交中不弹写库面板（保留的入口检查）。
    if (_batchDownloadSession.isSubmitting) return;
    final selections = _batchDownloadSession.selections;
    if (selections.isEmpty) return;

    final submittedKeys = [for (final s in selections) s.key];
    final comics = <BaseComic>[];
    final missingReasons = <String>[];
    for (final selection in selections) {
      final comic = _batchSelectedComics[selection.key];
      if (comic == null) {
        missingReasons.add('有选中条目已失效，请重新选择');
        continue;
      }
      comics.add(comic);
    }
    // 去重（按 (type.key, target)）与「不支持/空 id」汇总都在纯函数里；
    // 页面不各自再写一份循环。
    final built = buildOnlineFavoriteItems(source: _source, comics: comics);
    final items = built.items;
    final skippedReasons = [...missingReasons, ...built.skipReasons];
    if (!mounted) return;
    if (items.isEmpty && !comics.any((item) => item.id.trim().isNotEmpty)) {
      // 声明式源可能不支持写本地收藏，但仍可按来源身份加入草稿。
      _showBatchMessage(
        skippedReasons.isEmpty
            ? '请先选择要收藏的作品'
            : '无法收藏到本地：${skippedReasons.toSet().join('；')}',
        status: OperationFeedbackStatus.partial,
      );
      return;
    }

    // 点击时快照来源：后台补全用它的 sourceKey（不读之后可能已变的 _source）。
    final sourceAtSubmit = _source;

    LocalFolderCopyOutcome? outcome;
    // 120 §13.14.9：面板是本页主动 push 的模态路由，打开期间
    // `ModalRoute.isCurrent` 变 false；标出「本页主动弹层」让在飞 prepare
    // 不被误判过期（见 [_isBatchRequestCurrent]）。`finally` 保证关闭/异常/
    // 提前 return 都会复位。
    _localFavoriteOverlayOpen = true;
    final plaza = PlazaDestination([
      for (final comic in comics) plazaEntryFromOnline(sourceAtSubmit, comic),
    ]);
    try {
      outcome = await showLocalFolderCopySheet(
        context,
        // 写库用列表 tags 的 items；详情全量由写库成功后后台补全回写。
        comics: List<FavoriteItem>.unmodifiable(items),
        verb: '添加',
        multiSelect: true,
        allowCreateFolder: true,
        title: '添加到本地收藏',
        plaza: plaza,
      );
    } catch (_) {
      if (mounted) {
        _showBatchMessage('收藏到本地失败，请重试',
            status: OperationFeedbackStatus.failed);
      }
      return;
    } finally {
      _localFavoriteOverlayOpen = false;
    }
    // ★ 后台补全必须在 `if (!mounted) return;` 之前启动：面板关闭瞬间页面可能已
    // 卸载；补全不依赖 BuildContext，仍会把 tags 补成详情全量（120 §13 D10）。
    // 只在写库成功（outcome != null）时启动；取消（null）不补。
    if (outcome != null) {
      unawaited(backfillLocalFavoriteDetailTags(
        sourceKey: sourceAtSubmit.key,
        relations: outcome.results.values.expand((r) => r.relations),
        fetcher: widget.onlineDetailTagsFetcher,
      ));
    }
    if (!mounted) return;

    // 跳过原因只能放在面板**关闭后**提示：面板前调 showOperationFeedback 会
    // 走同一 Overlay 且被模态遮罩盖住。
    final skippedText = skippedReasons.isEmpty
        ? null
        : '未收藏 ${skippedReasons.length} 条：${skippedReasons.toSet().join('；')}';
    if (outcome == null) {
      // 取消（点遮罩 / 返回键 / 下拖）：面板未写库、不改选择态；转入广场分享
      // 时并非取消收藏，不弹「已取消收藏」。
      if (!plaza.confirmed && skippedText != null) {
        _showBatchMessage('已取消收藏；$skippedText',
            status: OperationFeedbackStatus.partial);
      }
      return;
    }

    final sameSelection = _isSameBatchSelection(submittedKeys);
    if (outcome.allCompleted && sameSelection) {
      _clearBatchSelection();
    }
    final summary = buildLocalFolderCopySummary(outcome, verb: '添加');
    if (skippedText == null) {
      showLocalFolderCopyFeedback(context, outcome, verb: '添加');
      return;
    }
    // 有跳过：结果 + 跳过原因合成**一条**（同一 route 的 feedback host 会同时
    // 保留多个胶囊，分两次提示会叠两条）；status 与无跳过时同口径，仅附加跳过。
    _showBatchMessage(
      '$summary；$skippedText',
      status: localFolderCopyOutcomeStatus(outcome),
    );
  }

  /// 点击队列条目：先弹轻提示（失败带原因），再做页内定位 + 呼吸闪烁。
  ///
  /// 轻提示与定位都只是增强体验：定位失败（条目已不在当前列表/换源）不弹错、
  /// 不改变选中态；胶囊内没有按钮，重试 = 取消选中再重新选中。
  void _handleQueueTaskTap(OperationQueueTask task) {
    final detail = task.detail;
    _queueToast.show(
      detail == null || detail.isEmpty ? task.text : '${task.text} · $detail',
      task.status,
    );
    final key = task.targetKey;
    if (key == null) return;
    unawaited(_revealBatchItem(key));
  }

  /// 把 session key 定位到当前列表分支的条目（53 号计划 D2/D4）。
  ///
  /// - 普通列表：按「顶部 padding 8 + 目标之前各条 [_itemHeight] 累加」计算
  ///   精确偏移；目标之前若有屏蔽占位（高度不固定）则放弃精确值，交给
  ///   [revealLazyItem] 估算 + 微调；
  /// - Pixiv 瀑布流：`SliverMasonryGrid` 无 index→offset API，直接估算 + 微调；
  /// - 无论是否确认构建都 `flash`：2.4s 窗口内目标一旦构建仍可起播。
  Future<bool> _revealBatchItem(String sessionKey) async {
    if (!mounted) return false;
    final items = _lastRenderedItems;
    final index =
        items.indexWhere((comic) => _batchKey(_source, comic) == sessionKey);
    if (index < 0) return false;
    double? exactOffset;
    if (!_isPixivWaterfall) {
      var offset = 8.0; // 与 `_captureAnchor` 的 listPadding 同源。
      var exact = true;
      for (var i = 0; i < index; i++) {
        final comic = items[i];
        if (_blocking(comic) != null) {
          exact = false;
          break;
        }
        offset += _itemHeight(comic);
      }
      exactOffset = exact ? offset : null;
    }
    final revealed = await revealLazyItem(
      controller: _scrollController,
      index: index,
      itemCount: items.length,
      exactOffset: exactOffset,
      targetKey: sessionKey,
      isVisible: () => _queueTargetKeys.isBuilt(sessionKey),
      contextOf: () => _queueTargetKeys.contextFor(sessionKey),
    );
    _queueHighlight.flash(sessionKey);
    return revealed;
  }

  /// 顶栏入口:宽屏两个图标(切源 + 选项),窄屏折叠为"更多"菜单。
  ///
  /// 形态对齐上游搜索结果页(`search_result_page.dart:174-195`):顶栏**只有**
  /// 切源与选项。原先页内的「模式切换」与「刷新搜索」两个按钮已撤除 ——
  /// 模式改由「设置 → 浏览 → 漫画列表显示方式」改动(唯一入口,经
  /// `App.notifyDisplaySettingsChanged()` 回流到本页 `_displayChanged`),
  /// 刷新职责由悬浮搜索按钮承担。
  List<Widget> _buildActions(bool wideLayout) {
    final canChangeOption = _canChangeOption;
    if (wideLayout) {
      return [
        IconButton(
          icon: const Icon(Icons.dataset_outlined),
          tooltip: '切换源',
          onPressed: _changeSource,
        ),
        IconButton(
          icon: const Icon(Icons.tune),
          tooltip: '搜索选项',
          onPressed: canChangeOption ? _changeOption : null,
        ),
      ];
    }
    return [
      PopupMenuButton<int>(
        icon: const Icon(Icons.more_horiz),
        tooltip: '更多',
        // 显式分支,不留 `else` 兜底:曾有个"刷新搜索"项没有自己的分支、靠
        // `else` 兜住,删项时漏改一边就会串功能。这里两项各自闭环。
        onSelected: (value) {
          switch (value) {
            case 0:
              unawaited(_changeSource());
            case 1:
              unawaited(_changeOption());
          }
        },
        itemBuilder: (context) => [
          const PopupMenuItem<int>(
            value: 0,
            child: Row(
              children: [
                Icon(Icons.dataset_outlined, size: 20),
                SizedBox(width: 12),
                Flexible(child: Text('切换源')),
              ],
            ),
          ),
          PopupMenuItem<int>(
            value: 1,
            enabled: canChangeOption,
            child: const Row(
              children: [
                Icon(Icons.tune, size: 20),
                SizedBox(width: 12),
                Flexible(child: Text('搜索选项')),
              ],
            ),
          ),
        ],
      ),
    ];
  }

  /// Pixiv 搜索结果瀑布流（067）。
  ///
  /// 与既有 `ListView.builder` **同层**：空态/错误条/页控件/侧栏都留在外层，
  /// 两个分支共用，所以这里只负责"有结果的列表本身"。
  Widget _buildPixivWaterfall(List<BaseComic> items) {
    final source = _source;
    final columns = readWaterfallColumns();
    // ── 为什么条目 key 必须带索引（M1，067 复查）──────────────────────────
    // 连续模式 `_rebuildItems` 跨页直接 `addAll`，**不去重**；Pixiv 搜索翻页
    // 返回同一作品时，同一帧里会出现两条同 id 的条目。若两者都用
    // `_illustAnchor.keyFor(id)`（同一个 GlobalKey 实例），Flutter 会直接抛
    // `Multiple widgets used the same GlobalKey` —— 整页白屏。
    //
    // 因此：**条目唯一 key = `'<id>#<index>'`**（外层 `ValueKey`），
    // `IllustScrollAnchor` 的 `keyFor(id)` 退到**里层**：同 id 重复时只有第一个
    // 真正绑定 render box，于是 `capture` 找到的就是"首个同 id 条目"——
    // 这正是锚点要的语义（重复条目代表同一作品，停在哪条都算停在该作品上）。
    String itemKeyOf(int index) => '${items[index].id}#$index';
    final keyIndex = <Key, int>{};
    for (var i = 0; i < items.length; i++) {
      keyIndex[ValueKey(itemKeyOf(i))] = i;
    }
    // 队列高亮 GlobalKey 只挂 sessionKey 的首次出现：连续模式跨页可能返回同一
    // 作品，两条都挂同一个 GlobalKey 会直接抛 duplicate GlobalKey（53 号计划
    // D1a）；与上方锚点「只挂首条」同一口径。
    final firstIndexByBatchKey = <String, int>{};
    for (var i = 0; i < items.length; i++) {
      firstIndexByBatchKey.putIfAbsent(_batchKey(source, items[i]), () => i);
    }
    // 锚点 GlobalKey **只挂在每个 id 的首次出现**上：
    // `_illustAnchor.keyFor(id)` 对同一 id 恒返回同一实例，若两条同 id 条目都
    // 挂它，依旧会 `Multiple widgets used the same GlobalKey`。只挂首条，
    // 既保证唯一性，又让 `capture` 找到"首个同 id 条目"（锚点要的语义）。
    final anchored = <String>{};
    final anchorKeyAt = <int, GlobalKey>{};
    for (var i = 0; i < items.length; i++) {
      if (anchored.add(items[i].id)) {
        anchorKeyAt[i] = _illustAnchor.keyFor(items[i].id);
      }
    }
    return CustomScrollView(
      // 供 `_captureWaterfallAnchor` 取精确视口（RenderBox 全局坐标）。
      key: _scrollViewKey,
      // 与既有 `_handleScroll` / `_maybeAutoContinue` 同一个 controller。
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
          sliver: KeyedSubtree(
            key: WaterfallOrderKey([for (final c in items) c.id]),
            child: SliverMasonryGrid(
              key: const ValueKey('pixiv-search-masonry'),
              gridDelegate: SliverSimpleGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns),
              delegate: SliverChildBuilderDelegate(
                (context, index) {
                  final batchKey = _batchKey(source, items[index]);
                  return _pixivWaterfallItem(
                    source,
                    items[index],
                    itemKeyOf(index),
                    anchorKeyAt[index],
                    queueTargetKey:
                        firstIndexByBatchKey[batchKey] == index ? batchKey : null,
                  );
                },
                childCount: items.length,
                // `SliverMasonryGrid.count` 没有 findChildIndexCallback
                // （0.7.0 源码 39-53 行），所以这里用主构造 + 显式回调；
                // 回调必须与条目 key **同源**（同一个 `itemKeyOf`），否则查不到
                // 索引、masonry 会退化成"按旧 index 复用"。
                findChildIndexCallback: (key) => keyIndex[key],
              ),
            ),
          ),
        ),
        if (_loading)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Center(child: CircularProgressIndicator()),
            ),
          ),
      ],
    );
  }

  Widget _pixivWaterfallItem(ComicSource source, BaseComic comic,
      String itemKey, GlobalKey? anchorKey,
      {String? queueTargetKey}) {
    // 外层：唯一 key（含索引），防同 id 重复条目撞 GlobalKey。
    // 里层：`anchorKey` —— 只有该 id **首次出现**的那一条会拿到非空 GlobalKey，
    // 因此锚点仍然按 id 找首个匹配，且不会出现"两条挂同一个 GlobalKey"。
    // 卡片自身的 ValueKey 挂最里层，供测试定位。
    final content = needsBlockingTranslation(comic)
        // 占位高固定 164：与 `BlockedComicPlaceholder` /
        // `TagBlockingPendingPlaceholder` 的既有默认值一致。瀑布流下**不按
        // 比例算** —— 翻译表未就绪时按比例占位会在加载完成后跳变。
        ? const TagBlockingPendingPlaceholder(height: 164)
        : OnlineRecommendationCard(
            key: ValueKey('pixiv-search-item-${comic.id}'),
            source: source,
            comic: comic,
            bookmarks: _bookmarks,
            onAccountsChanged: _onAccountsChanged,
            blockedBy: _blocking(comic),
            actionsEnabled: !_loading,
            feedbackCurrent: true,
            onOpenDetail: () => _batchDownloadSession.isActive
                ? _toggleBatchSelection(comic)
                : _openComic(comic),
            onLongPress: () => _toggleBatchSelection(comic),
            onBatchDownload: () => _toggleBatchSelection(comic),
            // 不传 detailSessionBuilder：本页 `_openComic` 已构造 search
            // 作用域的 session。
          );
    final batchKey = _batchKey(source, comic);
    // Pixiv 搜索结果瀑布流：卡片根有 `Padding(all: 3)`，覆盖层同量内缩才
    // 贴住卡片内容矩形（封面圆角 8）；不分档。几何表见 26 号计划 §7 E2。
    final coverGeometry = SelectionCoverGeometry.forWaterfallCard();
    // 53 号计划 D1a：GlobalKey 必须挂在 item 树内层；同一 sessionKey 只挂首个
    // occurrence（`queueTargetKey == null` 表示重复条目，不挂，避免冲突）。
    final highlightedContent = queueTargetKey == null
        ? content
        : OperationQueueItemHighlight(
            key: _queueTargetKeys.keyFor(queueTargetKey),
            controller: _queueHighlight,
            targetKey: queueTargetKey,
            radius: coverGeometry.radius,
            inset: coverGeometry.inset,
            child: content,
          );
    final markedContent = AnimatedBuilder(
      animation: _batchDownloadSession,
      child: highlightedContent,
      builder: (context, child) => BatchDownloadSelectionMarker(
        selected: _batchDownloadSession.contains(batchKey),
        inset: coverGeometry.inset,
        radius: coverGeometry.radius,
        coverKey: kBatchDownloadSelectionCoverKey,
        child: child!,
      ),
    );
    return KeyedSubtree(
      key: ValueKey(itemKey),
      child: anchorKey == null
          ? markedContent
          : KeyedSubtree(key: anchorKey, child: markedContent),
    );
  }

  /// 只有 Pixiv 分支包反馈宿主；非 Pixiv 原样返回 `child`，避免改变既有语义。
  ///
  /// 位置必须是 `Expanded` 的 child（那个 `Row`）**外面**：`bottomOffset` 与轻胶囊
  /// 定位依赖它拿到的可用高度，塞进 sliver 会随滚动一起走；也不能包在 `Expanded`
  /// 外面 —— `Expanded` 必须是 `Row` 的直接子节点，外包会破坏 flex。
  Widget _wrapPixivFeedback(Widget child) => _isPixivWaterfall
      ? PixivBookmarkFeedbackHost(
          identity: (
            _source.key,
            pixivDetailAccountIdentity(_source),
            _searchGeneration
          ),
          child: child,
        )
      : child;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final visibleItems = _visibleItems;
    // 列表按「来源 + 作品 id」复用元素：屏蔽词过滤/切页导致中部增删时，
    // 没有这份索引就会按位置错配、从变化点起整段重建封面（2026-12-03，16 号 §39/§40）。
    final visibleIndexById = <String, int>{
      for (var i = 0; i < visibleItems.length; i++)
        'online-search-${_source.key}-${visibleItems[i].id}': i,
    };
    // 同一作品跨页重复出现时，队列高亮 GlobalKey 只挂第一个 occurrence；
    // 两条都挂同一个 GlobalKey 会抛 duplicate GlobalKey（53 号计划 D1a）。
    final firstIndexByBatchKey = <String, int>{};
    for (var i = 0; i < visibleItems.length; i++) {
      firstIndexByBatchKey.putIfAbsent(
          _batchKey(_source, visibleItems[i]), () => i);
    }
    final searchBarHeight =
        (MediaQuery.textScalerOf(context).scale(20) + 24).clamp(56.0, 112.0);
    _lastRenderedItems = List<BaseComic>.of(visibleItems);
    return LayoutBuilder(
      builder: (context, constraints) {
        final wideLayout = constraints.maxWidth >= _wideLayoutThreshold;
        return Scaffold(
          appBar: AppBar(
            toolbarHeight: searchBarHeight,
            titleSpacing: 0,
            title: Container(
              height: searchBarHeight - 8,
              margin: const EdgeInsets.only(right: 4),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(20),
              ),
              child: TextField(
                controller: _keywordController,
                textInputAction: TextInputAction.search,
                onSubmitted: _submitSearch,
                decoration: InputDecoration(
                  hintText: '关键词',
                  border: InputBorder.none,
                  // 框内不再放装饰性搜索图标:顶栏已有提交按钮与切源/选项入口,
                  // 重复的放大镜只会挤占输入区。
                  contentPadding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
                  suffixIcon: IconButton(
                    tooltip: '搜索',
                    icon: const Icon(Icons.search, size: 20),
                    onPressed: () => _submitSearch(_keywordController.text),
                  ),
                ),
              ),
            ),
            actions: _buildActions(wideLayout),
          ),
          bottomNavigationBar: BatchDownloadActionBar(
            session: _batchDownloadSession,
            onCancel: _clearBatchSelection,
            onDownload: _enqueueBatchSelection,
            onAddToLocalFavorite: _collectSelectedToLocalFavorites,
            disableDownloadWhileResolving: true,
            disableLegacyFeedback: true,
          ),
          // 主行动(提交/重跑搜索)。视觉与「在线搜索」页的提交 FAB 一致:
          // 不写 backgroundColor/foregroundColor,主行动靠主题默认色区分于
          // 次级动作;不写 floatingActionButtonLocation,用默认 endFloat。
          floatingActionButton: AnimatedScale(
            // 就地缩放而不是整块摘除:后者会让 Scaffold 在滚动中反复增删按钮,
            // 且 `find.byKey` 在隐藏期会直接找不到 —— 缩放只退出视觉与命中,
            // 按钮本身始终在树上。
            scale: _showFab ? 1 : 0,
            duration: const Duration(milliseconds: 150),
            child: FloatingActionButton(
                key: const ValueKey('online-search-result-submit'),
                tooltip: '搜索',
                onPressed: _submitFromFab,
                child: const Icon(Icons.search)),
          ),
          // 53 号计划 C5：Scaffold 的 `bottomNavigationBar` 在 body 之外，body
          // 天然不含底栏高度（不写死 92）；宿主只留 12dp 间隙，includeSafeArea
          // 置 false 避免与 ActionBar 自带 SafeArea 双算。
          body: BatchDownloadOperationQueueBinding(
            session: _batchDownloadSession,
            queue: _operationQueue,
            child: OperationQueueFeedbackHostFromApp(
              controller: _operationQueue,
              toastController: _queueToast,
              bottomOffset: 12,
              includeSafeArea: false,
              onTapTask: _handleQueueTaskTap,
              child: Column(
            children: [
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Row(
                    children: [
                      Expanded(
                        child: Semantics(
                            label: _error!,
                            child: InkWell(
                                onTap: () => showDialog<void>(
                                    context: context,
                                    builder: (context) => AlertDialog(
                                            title: const Text('搜索错误'),
                                            scrollable: true,
                                            content: SelectableText(_error!),
                                            actions: [
                                              TextButton(
                                                  onPressed: () =>
                                                      Navigator.pop(context),
                                                  child: const Text('关闭'))
                                            ])),
                                child: Text(
                                  _error!,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(color: colorScheme.error),
                                ))),
                      ),
                      TextButton.icon(
                        onPressed: _retryFailedPage,
                        icon: const Icon(Icons.refresh),
                        label: const Text('重试'),
                      ),
                    ],
                  ),
                ),
              if (!_paginated && _segmentStart > 1)
                Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text('当前连续内容从第 $_segmentStart 页开始')),
              Expanded(
                // 普通列表和 Pixiv 瀑布流共用查询级入场历史。
                child: CoverMotionPageHost(
                    // 续页属于同一查询。条目增多不能清空已播放记录，否则旧卡片
                    // 离屏后再滚回会重复入场；新查询由 generation 建立新范围。
                    itemScopeKey: Object.hash(_source.key, _searchGeneration),
                    child: _wrapPixivFeedback(Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                              child: visibleItems.isEmpty &&
                                      !_loading &&
                                      _error == null
                                  ? Center(
                                      child: Text(_items.isNotEmpty
                                          ? '本页结果已被屏蔽'
                                          : '无结果'))
                                  : _isPixivWaterfall
                                      ? _buildPixivWaterfall(visibleItems)
                                      : ListView.builder(
                                          controller: _scrollController,
                                          padding: const EdgeInsets.symmetric(
                                              vertical: 8),
                                          itemCount: visibleItems.length +
                                              (_loading ? 1 : 0),
                                          findChildIndexCallback: (key) {
                                            if (key is ValueKey<String>) {
                                              return visibleIndexById[key.value];
                                            }
                                            return null;
                                          },
                                          itemBuilder: (context, index) {
                                            if (index >= visibleItems.length) {
                                              return const Padding(
                                                padding: EdgeInsets.all(16),
                                                child: Center(
                                                    child:
                                                        CircularProgressIndicator()),
                                              );
                                            }
                                            final comic = visibleItems[index];
                                            final itemKey = ValueKey(
                                                'online-search-${_source.key}-${comic.id}');
                                            if (_blocking(comic) != null) {
                                              return BlockedComicPlaceholder(
                                                key: itemKey,
                                                height: _itemHeight(comic),
                                              );
                                            }
                                            // 卡片由公共组件渲染：它内部按当前源取配置
                                            // （readSearchComicTileDisplayConfig(source.key)），
                                            // 切源后当前 build 立即用新值，无需额外监听
                                            // （_source 变化一定伴随 setState）。
                                            final key =
                                                _batchKey(_source, comic);
                                            // 普通列表：详细档框贴
                                            // `InkWell(12)`，简略档按卡片根
                                            // `Padding(6,8)` 内缩贴
                                            // `Material(8)`；档位与卡片同源。
                                            final coverGeometry =
                                                SelectionCoverGeometry
                                                    .forListTile(
                                              detailed:
                                                  downloadedTileIsDetailedMode,
                                            );
                                            final card = OnlineComicListItem(
                                              source: _source,
                                              comic: comic,
                                              onTap: () => _batchDownloadSession
                                                      .isActive
                                                  ? _toggleBatchSelection(comic)
                                                  : _openComic(comic),
                                              onLongPress: () =>
                                                  _toggleBatchSelection(comic),
                                              onBatchDownload: () =>
                                                  _toggleBatchSelection(comic),
                                            );
                                            // 53 号计划 D1a：与 Pixiv 分支同口径，
                                            // GlobalKey 只挂 `_batchKey` 在当前可见列表的
                                            // 首个 occurrence —— 连续模式跨页可能返回同一
                                            // 作品，两条都挂同一个 GlobalKey 会抛
                                            // duplicate GlobalKey。
                                            final highlightedCard =
                                                firstIndexByBatchKey[key] ==
                                                        index
                                                    ? OperationQueueItemHighlight(
                                                        key: _queueTargetKeys
                                                            .keyFor(key),
                                                        controller:
                                                            _queueHighlight,
                                                        targetKey: key,
                                                        radius: coverGeometry
                                                            .radius,
                                                        inset: coverGeometry
                                                            .inset,
                                                        child: card,
                                                      )
                                                    : card;
                                            // 根节点挂稳定 key，配合上面的 findChildIndexCallback 按作品复用；
                                            // 否则 AnimatedBuilder 无 key，中部增删会错配重建（§39/§40）。
                                            return KeyedSubtree(
                                              key: itemKey,
                                              child: AnimatedBuilder(
                                                animation: _batchDownloadSession,
                                                child: highlightedCard,
                                                builder: (context, child) =>
                                                    BatchDownloadSelectionMarker(
                                                  selected: _batchDownloadSession
                                                      .contains(key),
                                                  inset: coverGeometry.inset,
                                                  radius: coverGeometry.radius,
                                                  coverKey:
                                                      kBatchDownloadSelectionCoverKey,
                                                  child: child!,
                                                ),
                                              ),
                                            );
                                          },
                                        )),
                          if (_paginated && readSidePageSelectorEnabled())
                            SizedBox(
                                width: 72,
                                child: ComicsPageSelector(
                                    currentPage: _page,
                                    maxPage: _maxPage,
                                    supportsRandomAccess: _source.searchPageData
                                            ?.supportsRandomAccess ??
                                        false,
                                    loading: _loading,
                                    side: true,
                                    onPrevious: () => _goPage(_page - 1),
                                    onNext: () => _goPage(_page + 1),
                                    onJump: _goPage)),
                        ]))),
              ),
              if (_paginated && !readSidePageSelectorEnabled())
                ComicsPageSelector(
                    currentPage: _page,
                    maxPage: _maxPage,
                    supportsRandomAccess:
                        _source.searchPageData?.supportsRandomAccess ?? false,
                    loading: _loading,
                    onPrevious: () => _goPage(_page - 1),
                    onNext: () => _goPage(_page + 1),
                    onJump: _goPage),
            ],
          ),
            ),
          ),
        );
      },
    );
  }
}

/// 切换源弹窗:列出 registry 全部可搜索源,未登录项置灰不可选。
///
/// 弹窗只持有候选 key 与临时选择;登录态与可搜索性在每次 build 和确认时通过
/// [ComicSource.find] 重新解析,因此弹窗打开期间发生的登录失效不会被快照掩盖。
class _SourcePickerDialog extends StatefulWidget {
  const _SourcePickerDialog({
    required this.sourceKeys,
    required this.currentKey,
  });

  final List<String> sourceKeys;
  final String currentKey;

  @override
  State<_SourcePickerDialog> createState() => _SourcePickerDialogState();
}

class _SourcePickerDialogState extends State<_SourcePickerDialog> {
  late String? _selected = widget.currentKey;
  String? _error;

  ComicSource? _resolve(String key) {
    final source = ComicSource.find(key);
    if (source == null ||
        !source.isEnabled ||
        !source.isListed ||
        source.searchPageData == null) {
      return null;
    }
    return source;
  }

  bool _selectable(String key) {
    final s = _resolve(key);
    return s != null && (!s.requiresLogin || s.isLoggedIn);
  }

  void _confirm() {
    final key = _selected;
    if (key == null) return;
    final source = _resolve(key);
    if (source == null) {
      setState(() => _error = '该源当前不可搜索');
      return;
    }
    if (source.requiresLogin && !source.isLoggedIn) {
      setState(() => _error = '该源未登录');
      return;
    }
    Navigator.of(context).pop(key);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final anySelectable = widget.sourceKeys.any(_selectable);
    return AlertDialog(
      title: const Text('切换源'),
      contentPadding: const EdgeInsets.symmetric(vertical: 8),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              RadioGroup<String>(
                groupValue: _selected,
                onChanged: (value) {
                  setState(() {
                    _selected = value;
                    _error = null;
                  });
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final key in widget.sourceKeys) _buildSourceTile(key),
                  ],
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  child: Text(
                    _error!,
                    style: TextStyle(color: colorScheme.error),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: anySelectable ? _confirm : null,
          child: const Text('确认'),
        ),
      ],
    );
  }

  Widget _buildSourceTile(String key) {
    final source = _resolve(key);
    final loggedIn =
        source != null && (!source.requiresLogin || source.isLoggedIn);
    return RadioListTile<String>(
      value: key,
      enabled: source != null && loggedIn,
      title: Text(source?.name ?? key),
      subtitle: loggedIn ? null : Text(source == null ? '该源当前不可搜索' : '未登录'),
      selected: _selected == key,
    );
  }
}

/// 搜索选项弹窗:当前源的单值选项(四源均为"排序"语义)。
///
/// 空串是 EH/NH 的合法选项,返回 `null` 才表示取消。
class _SearchOptionPickerDialog extends StatefulWidget {
  const _SearchOptionPickerDialog({
    required this.options,
    required this.current,
  });

  final List<SearchOption> options;
  final String current;

  @override
  State<_SearchOptionPickerDialog> createState() =>
      _SearchOptionPickerDialogState();
}

class _SearchOptionPickerDialogState extends State<_SearchOptionPickerDialog> {
  late String _selected = widget.current;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('搜索选项'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('排序', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final option in widget.options)
                    ChoiceChip(
                      label: Text(option.label),
                      selected: _selected == option.value,
                      onSelected: (_) =>
                          setState(() => _selected = option.value),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_selected),
          child: const Text('确认'),
        ),
      ],
    );
  }
}
