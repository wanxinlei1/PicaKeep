/// 分享清单广场 · 广场主页面（设计主稿）。
///
/// 结构：自定义 48 高顶栏（左侧「目录 + 广场」：点按开侧栏（收藏与足迹）、
/// 长按「广场」打开预览控制；中间是紧凑的 `全年龄 | R18` 分段；右侧「我的
/// 清单」与更多菜单）→ 轻 meta 行（`共 N 份清单` / `R18 档已隐藏`）→ 当前
/// 档位的内容 / 加载骨架 / 空 / 离线缓存 / 错误 → 预览底栏。
///
/// 两档用 [IndexedStack] 常驻，切换档位保留各自滚动位置；R18 关闭时第二个
/// feed 根本不构建（不请求、不渲染任何 R18 数据）。卡片只做摘要，点击进
/// 详情，条目与备注都在详情页阅读。
///
/// 侧栏（「收藏与足迹」）：宽 `min(312, 0.86×宽)`，自绘跟手右滑（内容区任意
/// 空白处起手）、遮罩点击 / 关闭按钮 / 系统返回都先关侧栏；内容为「我的收藏
/// 清单」「最近看过」「广场说明」三块。收藏与最近都是本次预览的会话内状态
/// （不落盘，「重置演示数据」时清空）：详情右上角书签经 `initiallySaved` /
/// `onSavedChanged` 与广场页的 `_savedListIds` 联动，打开详情则记入
/// `_recentListIds`（最近在前、去重、最多 5 条）。两处都只按当前档位过滤，
/// 全年龄档 / R18 关闭时不会出现 R18-only 清单，条数都用当前档位可见数。
///
/// 接入点：
/// * 详情页 → [SharePlazaRoutes.listDetail]；
/// * 编辑 / 新建 → [SharePlazaEditorEntry]；
/// * 「我的清单」→ [SharePlazaRoutes.openMyLists]。
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../editor_entry.dart';
import '../mock_data.dart';
import '../moderation_store.dart';
import '../models.dart';
import '../plaza_discovery.dart';
import '../preview_controller.dart';
import '../routes.dart';
import '../tokens.dart';
import '../widgets/plaza_bottom_bar.dart';
import '../widgets/plaza_author_sheet.dart';
import '../widgets/plaza_category_sheet.dart';
import '../widgets/plaza_cxx_input_dialog.dart';
import '../widgets/plaza_discovery_bar.dart';
import '../widgets/plaza_drawer.dart';
import '../widgets/plaza_feedback.dart';
import '../widgets/plaza_segmented_tabs.dart';
import '../widgets/plaza_state_views.dart';
import '../widgets/preview_controls_sheet.dart';
import '../widgets/publish_notes_sheet.dart';
import '../widgets/share_list_card.dart';
import 'admin_page.dart';
import '../favorite_destination_preview.dart';
import 'notifications_page.dart';
import 'plaza_collection_page.dart';
import 'plaza_search_page.dart';
import 'plaza_settings_page.dart';
import 'user_profile_page.dart';

class PlazaPage extends StatefulWidget {
  const PlazaPage({super.key});

  @override
  State<PlazaPage> createState() => _PlazaPageState();
}

class _PlazaPageState extends State<PlazaPage>
    with SingleTickerProviderStateMixin {
  /// 每档各自的滚动控制器：IndexedStack 常驻两档，切回来不丢滚动位置。
  final Map<ShareShelf, ScrollController> _scrollControllers =
      <ShareShelf, ScrollController>{
    ShareShelf.allAges: ScrollController(),
    ShareShelf.r18: ScrollController(),
  };

  /// 侧栏开合 0..1（0 关、1 全开）；跟手拖动时直接写 value。
  late final AnimationController _drawerController;

  /// 侧栏打开时挂在当前路由上的本地历史条目：系统返回 / maybePop 先关侧栏。
  LocalHistoryEntry? _drawerHistoryEntry;
  ModalRoute<dynamic>? _drawerHostRoute;

  bool _syncInitialized = false;
  int _seenResetEpoch = 0;
  bool _wasR18Enabled = true;

  /// 发现筛选（来源 / 热门-Comiket-作者-分类）与发现栏的滚动隐藏状态。
  PlazaDiscoveryFilter _discoveryFilter = const PlazaDiscoveryFilter();
  bool _filterHidden = false;

  /// 本次预览会话内收藏的清单 id（详情右上角书签 → 侧栏「我的收藏清单」）。
  /// 只是内存态，不落盘；「重置演示数据」（resetEpoch 变化）时清空。
  final Set<String> _savedListIds = <String>{};

  /// 本次预览会话内打开过的清单 id：最近在前、去重，最多 [_maxRecentLists]
  /// 条。只是内存态，不落盘；resetEpoch 变化时清空。
  final List<String> _recentListIds = <String>[];

  /// 「最近看过」保留的最大条数。
  static const int _maxRecentLists = 5;

  @override
  void initState() {
    super.initState();
    _drawerController = AnimationController(
      vsync: this,
      duration: PlazaDurations.drawerSlide,
    );
    ModerationStore.instance.addListener(_onModerationChanged);
  }

  void _onModerationChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final PreviewController controller = PreviewScope.of(context);
    if (!_syncInitialized) {
      _syncInitialized = true;
      _seenResetEpoch = controller.resetEpoch;
      _wasR18Enabled = controller.r18Enabled;
      return;
    }
    if (controller.resetEpoch != _seenResetEpoch) {
      _seenResetEpoch = controller.resetEpoch;
      // 「重置演示数据」：收藏与最近看过都是会话内状态，一并清空。
      _savedListIds.clear();
      _recentListIds.clear();
      _discoveryFilter = const PlazaDiscoveryFilter();
      _filterHidden = false;
      _jumpToTop(ShareShelf.allAges);
    }
    if (!controller.r18Enabled && _wasR18Enabled) {
      // R18 档刚被关闭：再次开启时从头开始。
      _jumpToTop(ShareShelf.r18);
    }
    _wasR18Enabled = controller.r18Enabled;
  }

  @override
  void dispose() {
    ModerationStore.instance.removeListener(_onModerationChanged);
    _drawerController.dispose();
    for (final ScrollController controller in _scrollControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _jumpToTop(ShareShelf shelf) {
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (!mounted) return;
      final ScrollController controller = _scrollControllers[shelf]!;
      if (controller.hasClients) controller.jumpTo(0);
    });
  }

  // ───────────────────────────── 发现筛选 / 滚动隐藏 ─────────────────────────────

  void _applyDiscoveryFilter(PlazaDiscoveryFilter next, ShareShelf shelf) {
    setState(() {
      _discoveryFilter = next;
      _filterHidden = false;
    });
    _jumpToTop(shelf);
  }

  void _onEventChanged(String event, ShareShelf shelf) {
    if (_discoveryFilter.section == PlazaSection.cxx &&
        _discoveryFilter.eventTag == event) {
      return;
    }
    _applyDiscoveryFilter(
      _discoveryFilter.copyWith(
        section: PlazaSection.cxx,
        eventTag: event,
      ),
      shelf,
    );
  }

  void _onHotRangeChanged(PlazaHotRange range, ShareShelf shelf) {
    if (_discoveryFilter.hotRange == range && range != PlazaHotRange.random) {
      return;
    }
    _applyDiscoveryFilter(
      _discoveryFilter.copyWith(
        hotRange: range,
        hotRandomSeed: range == PlazaHotRange.random
            ? _discoveryFilter.hotRandomSeed + 1
            : _discoveryFilter.hotRandomSeed,
      ),
      shelf,
    );
  }

  Future<void> _pickCategory(ShareShelf shelf) async {
    final Map<String, int> counts = plazaTagCounts(
      shelf,
      sourceKey: _discoveryFilter.sourceKey,
    );
    final String? picked = await showPlazaCategorySheet(
      context,
      selected: _discoveryFilter.categoryTag,
      counts: counts,
    );
    if (!mounted || picked == null) return;
    if (picked.isEmpty) {
      _onClearCategory(shelf);
      return;
    }
    _applyDiscoveryFilter(
      _discoveryFilter.copyWith(
        section: PlazaSection.category,
        categoryTag: picked,
      ),
      shelf,
    );
  }

  Future<void> _pickAuthor(
    ShareShelf shelf, {
    PlazaAuthorSort sort = PlazaAuthorSort.name,
    bool autoFocusSearch = false,
    String title = '选择画师',
  }) async {
    final List<PlazaAuthorChoice> authors = plazaAuthorChoices(
      shelf,
      sourceKey: _discoveryFilter.sourceKey,
      sort: sort,
    );
    final String? picked = await showPlazaAuthorSheet(
      context,
      selected: _discoveryFilter.authorName,
      authors: authors,
      title: title,
      autoFocusSearch: autoFocusSearch,
    );
    if (!mounted || picked == null) return;
    if (picked.isEmpty) {
      _onClearAuthor(shelf);
      return;
    }
    _applyDiscoveryFilter(
      _discoveryFilter.copyWith(
        section: PlazaSection.author,
        authorAction: PlazaAuthorAction.input,
        authorName: picked,
      ),
      shelf,
    );
  }

  Future<void> _onAuthorAction(
    PlazaAuthorAction action,
    ShareShelf shelf,
  ) async {
    switch (action) {
      case PlazaAuthorAction.hot:
        _applyDiscoveryFilter(
          _discoveryFilter.copyWith(
            section: PlazaSection.author,
            authorAction: PlazaAuthorAction.hot,
            authorName: null,
          ),
          shelf,
        );
      case PlazaAuthorAction.latest:
        _applyDiscoveryFilter(
          _discoveryFilter.copyWith(
            section: PlazaSection.author,
            authorAction: PlazaAuthorAction.latest,
            authorName: null,
          ),
          shelf,
        );
      case PlazaAuthorAction.input:
        await _pickAuthor(
          shelf,
          autoFocusSearch: true,
          title: '输入画师',
        );
      case PlazaAuthorAction.random:
        _applyDiscoveryFilter(
          _discoveryFilter.copyWith(
            section: PlazaSection.author,
            authorAction: PlazaAuthorAction.random,
            authorName: null,
            authorRandomSeed: _discoveryFilter.authorRandomSeed + 1,
          ),
          shelf,
        );
    }
  }

  Future<void> _pickCustomEvent(ShareShelf shelf) async {
    final String? event = await showPlazaCxxInputDialog(
      context,
      currentEvent: _discoveryFilter.eventTag,
    );
    if (!mounted || event == null) return;
    _applyDiscoveryFilter(
      _discoveryFilter.copyWith(
        section: PlazaSection.cxx,
        eventTag: event,
      ),
      shelf,
    );
  }

  Future<void> _onSectionChanged(PlazaSection section, ShareShelf shelf) async {
    if (section == PlazaSection.category) {
      await _pickCategory(shelf);
      return;
    }
    _applyDiscoveryFilter(_discoveryFilter.copyWith(section: section), shelf);
  }

  void _onClearCategory(ShareShelf shelf) {
    _applyDiscoveryFilter(
      _discoveryFilter.copyWith(
        section: PlazaSection.hot,
        categoryTag: null,
      ),
      shelf,
    );
  }

  void _onClearAuthor(ShareShelf shelf) {
    _applyDiscoveryFilter(
      _discoveryFilter.copyWith(
        section: PlazaSection.author,
        authorAction: PlazaAuthorAction.hot,
        authorName: null,
      ),
      shelf,
    );
  }

  void _clearDiscoveryFilters(ShareShelf shelf) {
    _applyDiscoveryFilter(const PlazaDiscoveryFilter(), shelf);
  }

  /// 向下滚过一小段就收起发现栏，向上滚或接近顶部就回来；只跟纵向滚动。
  bool _onFeedScroll(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    if (notification is ScrollUpdateNotification) {
      final double pixels = notification.metrics.pixels;
      final double delta = notification.scrollDelta ?? 0;
      bool? next;
      if (pixels <= 8) {
        next = false;
      } else if (delta > 2 && pixels > 28) {
        next = true;
      } else if (delta < -2) {
        next = false;
      }
      if (next != null && next != _filterHidden) {
        setState(() => _filterHidden = next!);
      }
    }
    return false;
  }

  /// 顶栏下的发现筛选栏；收起时高度归零，不留固定占位。
  Widget _buildDiscoveryHeader(BuildContext context, ShareShelf shelf) {
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    return AnimatedSize(
      duration: reduceMotion
          ? const Duration(milliseconds: 1)
          : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: _filterHidden
          ? const SizedBox(width: double.infinity, height: 0)
          : PlazaDiscoveryBar(
              filter: _discoveryFilter,
              onSectionChanged: (PlazaSection section) =>
                  _onSectionChanged(section, shelf),
              onHotRangeChanged: (PlazaHotRange range) =>
                  _onHotRangeChanged(range, shelf),
              onEventChanged: (String event) => _onEventChanged(event, shelf),
              onPickCustomEvent: () => _pickCustomEvent(shelf),
              onAuthorAction: (PlazaAuthorAction action) =>
                  _onAuthorAction(action, shelf),
              onPickCategory: () => _pickCategory(shelf),
            ),
    );
  }

  // ───────────────────────────── 侧栏开合 / 返回 / 手势 ─────────────────────────────

  /// 打开侧栏时登记本地历史条目：系统返回 / Navigator.pop 先移除该条目，
  /// 只关侧栏，不把整个广场页 pop 掉（与 AI 会话侧栏同一策略）。
  void _registerDrawerHistoryEntry() {
    if (_drawerHistoryEntry != null) return;
    final ModalRoute<dynamic>? route = ModalRoute.of(context);
    if (route == null) return;
    late final LocalHistoryEntry entry;
    entry = LocalHistoryEntry(onRemove: () {
      // 程序化关闭会先清字段再移除条目，此时不重复驱动动画。
      if (!identical(_drawerHistoryEntry, entry)) return;
      _drawerHistoryEntry = null;
      if (!mounted) return;
      _animateDrawerTo(0);
    });
    _drawerHistoryEntry = entry;
    _drawerHostRoute = route;
    route.addLocalHistoryEntry(entry);
  }

  /// 只摘除登记的历史条目、不驱动动画：手势取消且未打开时用，避免残留条目
  /// 吞掉用户下一次返回键。
  void _discardDrawerHistoryEntry() {
    final LocalHistoryEntry? entry = _drawerHistoryEntry;
    if (entry == null) return;
    _drawerHistoryEntry = null;
    _drawerHostRoute?.removeLocalHistoryEntry(entry);
  }

  void _animateDrawerTo(double target) {
    if (!mounted) return;
    final bool reduceMotion =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _drawerController.stop();
    if (reduceMotion) {
      _drawerController.value = target;
      return;
    }
    _drawerController.animateTo(
      target,
      duration: PlazaDurations.drawerSlide,
      curve: Curves.easeOutCubic,
    );
  }

  void _openDrawer() {
    if (!mounted) return;
    _registerDrawerHistoryEntry();
    _animateDrawerTo(1);
  }

  /// 关闭侧栏。默认走 220ms 动画；从侧栏点进详情等需要「先关栏再 push」的
  /// 场景用 [immediate] 立即归零，避免把侧栏留在新路由下面。
  void _closeDrawer({bool immediate = false}) {
    if (_drawerHistoryEntry != null) {
      _discardDrawerHistoryEntry();
    }
    if (immediate) {
      _drawerController.stop();
      _drawerController.value = 0;
      return;
    }
    if (_drawerController.value > 0 || _drawerController.isAnimating) {
      _animateDrawerTo(0);
    }
  }

  /// 吸附阈值：开栏看 0.32、收栏看 0.76；速度超过 ±420 px/s 按方向吸附。
  void _settleDrawer({double velocity = 0, bool closing = false}) {
    final double snapOpenAt = closing ? 0.76 : 0.32;
    if (velocity > 420 ||
        (velocity >= -420 && _drawerController.value >= snapOpenAt)) {
      _openDrawer();
    } else {
      _closeDrawer();
    }
  }

  void _updateDrawer(double width, DragUpdateDetails details) {
    if (width <= 0) return;
    _drawerController.value =
        (_drawerController.value + details.delta.dx / width).clamp(0.0, 1.0);
  }

  void _beginDrawerDrag() {
    _drawerController.stop();
    _registerDrawerHistoryEntry();
  }

  /// 内容区（顶栏以下、底栏以上）右滑开栏的手势层。
  ///
  /// 只认领「明显横向向右」的拖动（dx ≥ 阈值且 dx > |dy|·1.35），纵向滚动、
  /// 点击、长按与分段切换都不会被它抢走；侧栏关闭时也可从内容任意空白处
  /// 起手。顶栏的长按「广场」与分段点击在更上层，不参与本手势。
  Widget _swipeToOpen(double width, Widget child) => RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: <Type, GestureRecognizerFactory>{
          _DrawerOpenDrag:
              GestureRecognizerFactoryWithHandlers<_DrawerOpenDrag>(
            _DrawerOpenDrag.new,
            (_DrawerOpenDrag gesture) {
              gesture.dragStartBehavior = DragStartBehavior.down;
              gesture.onStart = (_) => _beginDrawerDrag();
              gesture.onUpdate =
                  (DragUpdateDetails details) => _updateDrawer(width, details);
              gesture.onEnd = (DragEndDetails details) =>
                  _settleDrawer(velocity: details.primaryVelocity ?? 0);
              gesture.onCancel = () {
                // 手势被取消：即使侧栏一分未开，也要摘掉 onStart 时登记的
                // 历史条目，避免残留条目吞掉用户下一次返回键。
                _discardDrawerHistoryEntry();
                if (_drawerController.value > 0 &&
                    !_drawerController.isAnimating) {
                  _settleDrawer();
                }
              };
            },
          ),
        },
        child: child,
      );

  /// 遮罩与侧栏面板上的横滑 / 点击层：遮罩点按关闭；在遮罩或面板上左滑可
  /// 跟手收起（开始已是打开态，因此用收栏阈值 0.76）。
  Widget _drawerDragArea(
    double width, {
    required Widget child,
    VoidCallback? onTap,
    Key? key,
  }) =>
      GestureDetector(
        key: key,
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onTap: onTap,
        onHorizontalDragStart: (_) => _beginDrawerDrag(),
        onHorizontalDragUpdate: (DragUpdateDetails details) =>
            _updateDrawer(width, details),
        onHorizontalDragEnd: (DragEndDetails details) => _settleDrawer(
            velocity: details.primaryVelocity ?? 0, closing: true),
        onHorizontalDragCancel: () => _settleDrawer(closing: true),
        child: child,
      );

  // ───────────────────────────── 导航 ─────────────────────────────

  /// 打开清单详情：记入「最近看过」（去重、最近在前、最多 [_maxRecentLists]
  /// 条）并 push 详情。
  ///
  /// 详情右上角书签与会话内收藏集合双向联动：进入时通过
  /// [SharePlazaRoutes.listDetail] 的 `initiallySaved` 带入当前是否已收藏，
  /// 点按切换后经 `onSavedChanged` 回写；侧栏「我的收藏清单」下次打开即读到
  /// 最新结果。
  void _openDetail(ShareList list, ShareShelf shelf) {
    setState(() {
      _recentListIds.remove(list.id);
      _recentListIds.insert(0, list.id);
      if (_recentListIds.length > _maxRecentLists) {
        _recentListIds.removeRange(_maxRecentLists, _recentListIds.length);
      }
    });
    Navigator.of(context).push<void>(
      SharePlazaRoutes.listDetail(
        list: list,
        shelf: shelf,
        initiallySaved: _savedListIds.contains(list.id),
        onSavedChanged: (bool saved) {
          if (!mounted) return;
          setState(() {
            if (saved) {
              _savedListIds.add(list.id);
            } else {
              _savedListIds.remove(list.id);
            }
          });
        },
      ),
    );
  }

  void _openCreate(ShareShelf shelf) {
    Navigator.of(context).push<void>(
      SharePlazaEditorEntry.createRoute(shelf: shelf),
    );
  }

  /// 侧栏里的「我的清单」：先关侧栏再进入真实页面。
  void _openMyListsFromDrawer() {
    _closeDrawer(immediate: true);
    SharePlazaRoutes.openMyLists(context);
  }

  /// 侧栏里的「新建清单」：先关侧栏再进编辑器（当前档位作为默认分级）。
  void _openCreateFromDrawer(ShareShelf shelf) {
    _closeDrawer(immediate: true);
    _openCreate(shelf);
  }

  /// 侧栏的收藏 / 最近看过条目：先关侧栏再 push 详情；记录最近看过与收藏联动
  /// 都交给 [_openDetail]，传入的 shelf 已是当前档位。
  void _openDetailFromDrawer(ShareList list, ShareShelf shelf) {
    _closeDrawer(immediate: true);
    _openDetail(list, shelf);
  }

  /// 侧栏「广场说明」里的「发布须知」：先关侧栏，再弹现有须知浮层；顶栏更多
  /// 菜单里的同名入口仍直接调用 [showPublishNotesSheet]。
  void _openNotesFromDrawer() {
    _closeDrawer(immediate: true);
    showPublishNotesSheet(context);
  }

  /// 侧栏账号块整块点击 → 先关侧栏，再打开当前用户的「我的页」。
  void _openAccountFromDrawer(ShareShelf shelf) {
    _closeDrawer(immediate: true);
    Navigator.of(context).push<void>(
      buildUserProfileRoute(
        user: SharePlazaMock.currentUser,
        shelf: shelf,
      ),
    );
  }

  /// 侧栏「管理」入口（仅管理员可见）→ 先关侧栏，再打开管理页。
  void _openAdminFromDrawer() {
    _closeDrawer(immediate: true);
    Navigator.of(context).push<void>(buildAdminPageRoute());
  }

  /// 侧栏「我的收藏清单」入口 → 完整列表页（按当前档位过滤好的快照）。
  void _openSavedListsFromDrawer(ShareShelf shelf) {
    _closeDrawer(immediate: true);
    Navigator.of(context).push<void>(
      buildPlazaCollectionRoute(
        title: '我的收藏清单',
        lists: _savedListsOn(shelf),
        shelf: shelf,
        emptyIcon: Icons.bookmark_add_outlined,
        emptyText: '还没有收藏清单\n在清单详情右上角点书签，就能在这里找到它。',
        onOpenList: (ShareList list) => _openDetail(list, shelf),
      ),
    );
  }

  /// 侧栏「最近看过」入口 → 完整列表页（最近在前）。
  void _openRecentListsFromDrawer(ShareShelf shelf) {
    _closeDrawer(immediate: true);
    Navigator.of(context).push<void>(
      buildPlazaCollectionRoute(
        title: '最近看过',
        lists: _recentListsOn(shelf),
        shelf: shelf,
        emptyIcon: Icons.history_rounded,
        emptyText: '还没有最近看过\n点开一份清单，它会出现在这里。',
        onOpenList: (ShareList list) => _openDetail(list, shelf),
      ),
    );
  }

  /// 侧栏「通知」入口 → 通知页（先关侧栏）。
  void _openNotificationsFromDrawer() {
    _closeDrawer(immediate: true);
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => const NotificationsPage(),
      ),
    );
  }

  /// 顶栏搜索按钮 → 搜索清单页（当前只按清单 ID 搜；保留当前档位）。
  void _openSearch(ShareShelf shelf) {
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => PlazaSearchPage(
          shelf: shelf,
          onOpenList: (ShareList list) => _openDetail(list, shelf),
        ),
      ),
    );
  }

  void _openMyFavorites() {
    showPlazaMessage(context, '预览占位：「收藏」页面尚未接入');
  }

  /// 模拟一次重新拉取：先进入骨架 650ms，再回到有内容。
  Future<void> _retryFeed(PreviewController controller) async {
    if (controller.feedStatus == PlazaFeedStatus.loading) return;
    controller.setFeedStatus(PlazaFeedStatus.loading);
    await Future<void>.delayed(const Duration(milliseconds: 650));
    if (!mounted) return;
    if (controller.feedStatus == PlazaFeedStatus.loading) {
      controller.setFeedStatus(PlazaFeedStatus.content);
    }
  }

  void _handleBottomTab(int index) {
    if (index == plazaBottomTabs.length - 1) {
      // 再点一次「广场」：当前档位回到列表顶部。
      final PreviewController controller = PreviewScope.of(context);
      final ScrollController scroll = _scrollControllers[controller.shelf]!;
      if (scroll.hasClients) {
        scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOutCubic,
        );
      }
      return;
    }
    if (index == 2) {
      // 收藏 tab：本预览里用「收藏去向」交互示意页占位（说明四处入口的两档
      // 选择器）。正式收藏页仍未接入，这里不替代真实收藏页设计。
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (BuildContext context) =>
              const FavoriteDestinationPreviewPage(),
        ),
      );
      return;
    }
    showPlazaMessage(
      context,
      '预览占位：「${plazaBottomTabs[index].label}」页面尚未接入',
    );
  }

  int? _countFor(PlazaFeedStatus status, ShareShelf shelf) {
    switch (status) {
      case PlazaFeedStatus.content:
      case PlazaFeedStatus.offline:
        return SharePlazaMock.visibleOn(shelf)
            .where(ModerationStore.instance.isListPubliclyVisible)
            .length;
      case PlazaFeedStatus.empty:
        return 0;
      case PlazaFeedStatus.loading:
      case PlazaFeedStatus.error:
        return null;
    }
  }

  /// 当前档位可见的已收藏清单（按广场 feed 顺序；未知 id 丢弃）。
  ///
  /// 全年龄档 / R18 关闭时只保留 [ShareList.isVisibleOn] 为真的清单：R18-only
  /// 的收藏 id 仍留在会话集合里（重新开启 R18 后还能看到），但不会出现在
  /// 侧栏；条数由抽屉按 [ShareList.visibleCount] 计算。
  List<ShareList> _savedListsOn(ShareShelf shelf) {
    final List<ShareList> result = <ShareList>[];
    for (final ShareList list in SharePlazaMock.lists) {
      if (_savedListIds.contains(list.id) &&
          list.isVisibleOn(shelf) &&
          ModerationStore.instance.isListPubliclyVisible(list)) {
        result.add(list);
      }
    }
    return result;
  }

  /// 当前档位可见的「最近看过」（按最近在前；未知 id 丢弃）。
  ///
  /// 与 [_savedListsOn] 同一套档位过滤：全年龄档 / R18 关闭时不会出现
  /// R18-only 清单。
  List<ShareList> _recentListsOn(ShareShelf shelf) {
    final List<ShareList> result = <ShareList>[];
    for (final String id in _recentListIds) {
      final ShareList? list = SharePlazaMock.byId(id);
      if (list != null &&
          list.isVisibleOn(shelf) &&
          ModerationStore.instance.isListPubliclyVisible(list)) {
        result.add(list);
      }
    }
    return result;
  }

  Widget _buildFeed(
    BuildContext context,
    PreviewController controller,
    ShareShelf shelf,
    PlazaFeedStatus status,
  ) {
    final List<ShareList> lists = plazaListsForDiscovery(
      shelf,
      _discoveryFilter,
    );
    return SizedBox.expand(
      child: _ShelfFeed(
        key: ValueKey<String>('feed-${shelf.name}'),
        shelf: shelf,
        status: status,
        lists: lists,
        filterActive: _discoveryFilter.isActive,
        onClearFilters: () => _clearDiscoveryFilters(shelf),
        scrollController: _scrollControllers[shelf]!,
        onOpenDetail: _openDetail,
        onRetry: () {
          _retryFeed(controller);
        },
        onViewOffline: () => controller.setFeedStatus(PlazaFeedStatus.offline),
        onCreateList: () => _openCreate(shelf),
        onOpenFavorites: _openMyFavorites,
      ),
    );
  }

  /// 遮罩 + 侧栏面板层。位置与遮罩透明度由 reveal 驱动；reveal 归零时整层
  /// 不构建（侧栏 State 随之销毁）。
  ///
  /// [savedLists] / [recentLists] 由调用方按当前档位过滤好；[count] 只用于
  /// 抽屉头部的档位计数（加载中 / 失败时为 null，不显示数字）。
  Widget _buildDrawerLayer({
    required double width,
    required ShareShelf shelf,
    required bool r18Enabled,
    required List<ShareList> savedLists,
    required List<ShareList> recentLists,
    required int? count,
  }) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final Widget drawer = PlazaDrawer(
      shelf: shelf,
      r18Enabled: r18Enabled,
      count: count,
      savedLists: savedLists,
      recentLists: recentLists,
      onClose: () => _closeDrawer(),
      onOpenMyLists: _openMyListsFromDrawer,
      onCreateList: () => _openCreateFromDrawer(shelf),
      onOpenList: (ShareList list) => _openDetailFromDrawer(list, shelf),
      onShowNotes: _openNotesFromDrawer,
      onOpenAccount: () => _openAccountFromDrawer(shelf),
      onOpenAdmin: _openAdminFromDrawer,
      onOpenSavedLists: () => _openSavedListsFromDrawer(shelf),
      onOpenRecentLists: () => _openRecentListsFromDrawer(shelf),
      onOpenNotifications: _openNotificationsFromDrawer,
    );
    return AnimatedBuilder(
      animation: _drawerController,
      child: drawer,
      builder: (BuildContext context, Widget? child) {
        final double reveal = _drawerController.value;
        if (reveal <= 0) return const SizedBox.shrink();
        return Stack(
          children: <Widget>[
            Positioned(
              top: 0,
              bottom: 0,
              left: width * reveal,
              right: 0,
              child: _drawerDragArea(
                width,
                key: const ValueKey<String>('plaza-drawer-scrim'),
                onTap: () => _closeDrawer(),
                child: ColoredBox(
                  color: cs.scrim.withValues(alpha: 0.42 * reveal),
                ),
              ),
            ),
            Positioned(
              top: 0,
              bottom: 0,
              width: width,
              left: width * (reveal - 1),
              child: FocusScope(
                autofocus: true,
                child: _drawerDragArea(width, child: child!),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final PreviewController controller = PreviewScope.of(context);
    final ColorScheme cs = Theme.of(context).colorScheme;
    final bool r18Enabled = controller.r18Enabled;
    final ShareShelf shelf = r18Enabled ? controller.shelf : ShareShelf.allAges;
    final PlazaFeedStatus status = controller.feedStatus;
    final int? count = _countFor(status, shelf);
    final List<ShareList> savedLists = _savedListsOn(shelf);
    final List<ShareList> recentLists = _recentListsOn(shelf);

    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        bottom: false,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double drawerWidth =
                math.min(312.0, constraints.maxWidth * 0.86);
            // Scaffold.body 给的是松约束；侧栏层全用 Positioned，Stack 自身
            // 若不显式铺满会折叠成 0×0（主列宽度跟着变 0）。SizedBox.expand
            // 把松约束转成「铺满可用空间」，底座与遮罩才有正确尺寸。
            return SizedBox.expand(
              child: Stack(
                children: <Widget>[
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _drawerController,
                      builder: (BuildContext context, Widget? child) =>
                          ExcludeFocus(
                        excluding: _drawerController.value == 1,
                        child: child!,
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxWidth: plazaContentMaxWidth,
                          ),
                          child: Column(
                            children: <Widget>[
                              _PlazaTopBar(
                                shelf: shelf,
                                r18Enabled: r18Enabled,
                                onOpenDrawer: _openDrawer,
                                onOpenPreviewControls: () {
                                  showPreviewControlsSheet(context);
                                },
                                onOpenSettings: () {
                                  Navigator.of(context).push<void>(
                                    buildPlazaSettingsRoute(controller),
                                  );
                                },
                                onOpenSearch: () => _openSearch(shelf),
                                onShelfChanged: (ShareShelf next) {
                                  if (_filterHidden) {
                                    setState(() => _filterHidden = false);
                                  }
                                  controller.setShelf(next);
                                },
                              ),
                              _buildDiscoveryHeader(context, shelf),
                              Expanded(
                                child: NotificationListener<ScrollNotification>(
                                  onNotification: _onFeedScroll,
                                  child: _swipeToOpen(
                                    drawerWidth,
                                    IndexedStack(
                                      index:
                                          r18Enabled && shelf == ShareShelf.r18
                                              ? 1
                                              : 0,
                                      children: <Widget>[
                                        _buildFeed(
                                          context,
                                          controller,
                                          ShareShelf.allAges,
                                          status,
                                        ),
                                        if (r18Enabled)
                                          _buildFeed(
                                            context,
                                            controller,
                                            ShareShelf.r18,
                                            status,
                                          ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              PlazaBottomBar(
                                selectedIndex: plazaBottomTabs.length - 1,
                                onSelected: _handleBottomTab,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  _buildDrawerLayer(
                    width: drawerWidth,
                    shelf: shelf,
                    r18Enabled: r18Enabled,
                    savedLists: savedLists,
                    recentLists: recentLists,
                    count: count,
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

// ───────────────────────────── 顶栏 ─────────────────────────────

class _PlazaTopBar extends StatelessWidget {
  const _PlazaTopBar({
    required this.shelf,
    required this.r18Enabled,
    required this.onOpenDrawer,
    required this.onOpenPreviewControls,
    required this.onOpenSearch,
    required this.onOpenSettings,
    required this.onShelfChanged,
  });

  final ShareShelf shelf;
  final bool r18Enabled;
  final VoidCallback onOpenDrawer;
  final VoidCallback onOpenPreviewControls;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenSettings;
  final ValueChanged<ShareShelf> onShelfChanged;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    final PlazaTierColors tier = PlazaTierColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 2, 0),
      child: SizedBox(
        height: 48,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            return Row(
              children: <Widget>[
                // 目录图标 + 「广场」一体可点：点按开侧栏，长按开预览控制。
                _PlazaTitleButton(
                  onTap: onOpenDrawer,
                  onLongPress: onOpenPreviewControls,
                ),
                // 档位分段：从独立行挪进顶栏，紧凑 124 宽（单档时 72）；
                // 全年龄湖水青、R18 玫瑰粉（用户指定完整色板 PlazaTierColors），
                // 轨道底/描边/未选字/滑块/投影随档位切换，点击区仍 48 高。
                SizedBox(
                  width: r18Enabled ? 124 : 72,
                  child: PlazaSegmentedTabs<ShareShelf>(
                    segments: <PlazaSegment<ShareShelf>>[
                      PlazaSegment<ShareShelf>(
                        value: ShareShelf.allAges,
                        label: '全年龄',
                        key: const ValueKey<String>('plaza-shelf-all-ages'),
                        tone: tier.allAges,
                      ),
                      if (r18Enabled)
                        PlazaSegment<ShareShelf>(
                          value: ShareShelf.r18,
                          label: 'R18',
                          key: const ValueKey<String>('plaza-shelf-r18'),
                          tone: tier.r18,
                        ),
                    ],
                    selected: shelf,
                    onChanged: onShelfChanged,
                    semanticGroupLabel: '浏览档位',
                    trackHeight: 34,
                    trackPadding: 2.5,
                    outerRadius: 10,
                    innerRadius: 7,
                    fontSize: 12,
                    labelHorizontalPadding: 2,
                  ),
                ),
                const Spacer(),
                // 顶栏右侧恢复为设置按钮：打开广场设置（R18 开关 / 标签行数 /
                // 发布须知）；「我的清单 / 新建清单」在侧栏快捷入口里。
                IconButton(
                  key: const ValueKey<String>('plaza-search-button'),
                  tooltip: '搜索清单',
                  onPressed: onOpenSearch,
                  icon: Icon(Icons.search_rounded, color: cs.onSurface),
                ),
                IconButton(
                  key: const ValueKey<String>('plaza-settings-button'),
                  tooltip: '广场设置',
                  onPressed: onOpenSettings,
                  icon: Icon(Icons.settings_outlined, color: cs.onSurface),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// 「目录图标 + 广场」一体化按钮：点按开侧栏（收藏与足迹），长按开预览控制。
///
/// 目录图标放进标题点击区内，省下独立 48 宽按钮的位置，320 宽也能给顶栏
/// 留出分段、搜索与设置按钮；`plaza-title` 仍挂在这个可点区上，长按语义不变。
class _PlazaTitleButton extends StatelessWidget {
  const _PlazaTitleButton({
    required this.onTap,
    required this.onLongPress,
  });

  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: '广场，打开侧栏',
      hint: '点按打开侧栏（收藏与足迹），长按打开预览控制',
      onTap: onTap,
      onLongPress: onLongPress,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          key: const ValueKey<String>('plaza-title'),
          onTap: onTap,
          onLongPress: onLongPress,
          borderRadius: BorderRadius.circular(10),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: 48,
              minHeight: 48,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.toc_rounded,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 3),
                  Text('广场', style: PlazaType.pageTitle(context)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────────── 轻 meta 行 ─────────────────────────────

// ───────────────────────────── 当前档位 feed ─────────────────────────────

class _ShelfFeed extends StatelessWidget {
  const _ShelfFeed({
    super.key,
    required this.shelf,
    required this.status,
    required this.lists,
    required this.filterActive,
    required this.onClearFilters,
    required this.scrollController,
    required this.onOpenDetail,
    required this.onRetry,
    required this.onViewOffline,
    required this.onCreateList,
    required this.onOpenFavorites,
  });

  final ShareShelf shelf;
  final PlazaFeedStatus status;
  final List<ShareList> lists;
  final bool filterActive;
  final VoidCallback onClearFilters;
  final ScrollController scrollController;
  final void Function(ShareList list, ShareShelf shelf) onOpenDetail;
  final VoidCallback onRetry;
  final VoidCallback onViewOffline;
  final VoidCallback onCreateList;
  final VoidCallback onOpenFavorites;

  @override
  Widget build(BuildContext context) {
    switch (status) {
      case PlazaFeedStatus.loading:
        return const PlazaSkeletonList();
      case PlazaFeedStatus.empty:
        return PlazaEmptyView(
          shelf: shelf,
          onCreateList: onCreateList,
          onOpenFavorites: onOpenFavorites,
        );
      case PlazaFeedStatus.error:
        return PlazaErrorView(
          onRetry: onRetry,
          onViewOffline: onViewOffline,
        );
      case PlazaFeedStatus.content:
      case PlazaFeedStatus.offline:
        final bool offline = status == PlazaFeedStatus.offline;
        final bool filterEmpty = filterActive && lists.isEmpty;
        return Column(
          children: <Widget>[
            if (offline) OfflineBanner(onRetry: onRetry),
            Expanded(
              child: filterEmpty
                  ? _PlazaFilterEmpty(onClear: onClearFilters)
                  : ListView.builder(
                      key: PageStorageKey<String>('plaza-feed-${shelf.name}'),
                      controller: scrollController,
                      padding: const EdgeInsets.only(
                        top: 8,
                        bottom: PlazaSpace.xxl,
                      ),
                      itemCount: lists.length,
                      itemBuilder: (BuildContext context, int index) {
                        final ShareList list = lists[index];
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(
                            PlazaSpace.lg,
                            0,
                            PlazaSpace.lg,
                            PlazaSpace.md,
                          ),
                          child: ShareListCard(
                            key: ValueKey<String>(
                              'share-card-${shelf.name}-${list.id}',
                            ),
                            list: list,
                            shelf: shelf,
                            onOpenDetail: () => onOpenDetail(list, shelf),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
    }
  }
}

/// 筛选后没有任何清单：给出明确说明与一键清除（不是整站空态）。
class _PlazaFilterEmpty extends StatelessWidget {
  const _PlazaFilterEmpty({required this.onClear});

  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final ColorScheme cs = Theme.of(context).colorScheme;
    return ListView(
      key: const ValueKey<String>('plaza-filter-empty'),
      padding: const EdgeInsets.fromLTRB(24, 36, 24, 28),
      children: <Widget>[
        Center(
          child: Container(
            width: double.infinity,
            constraints: const BoxConstraints(maxWidth: 420),
            padding: const EdgeInsets.fromLTRB(22, 28, 22, 22),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(PlazaRadius.card),
              border: Border.all(color: cs.outlineVariant),
            ),
            child: Column(
              children: <Widget>[
                Icon(
                  Icons.filter_alt_off_outlined,
                  size: 30,
                  color: cs.onSurfaceVariant,
                ),
                const SizedBox(height: 12),
                Text(
                  '没有符合条件的清单',
                  style: PlazaType.sectionTitle(context).copyWith(
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '换个场次、画师或分类试试。',
                  textAlign: TextAlign.center,
                  style: PlazaType.bodySmall(
                    context,
                    color: cs.onSurfaceVariant,
                  ).copyWith(fontSize: 13, height: 1.55),
                ),
                const SizedBox(height: 14),
                OutlinedButton(
                  key: const ValueKey<String>('plaza-filter-clear'),
                  onPressed: onClear,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 18),
                  ),
                  child: const Text('清除筛选'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ───────────────────────────── 右滑开栏识别器 ─────────────────────────────

/// 内容区右滑开栏的横向拖拽识别器（参照 AI 会话侧栏的 `_DrawerOpenDrag`）。
///
/// 触摸右滑比纵向滚动更早认领：只有累计横向位移达到阈值且明显大于纵向
/// （dx > |dy|·1.35）才接受，因此列表纵向拖动、点击、长按都不受影响。
/// 左滑不开栏（侧栏关闭态下，向左拖动不会改变 value=0）。
class _DrawerOpenDrag extends HorizontalDragGestureRecognizer {
  _DrawerOpenDrag()
      : super(supportedDevices: const {
          PointerDeviceKind.mouse,
          PointerDeviceKind.touch,
          PointerDeviceKind.stylus,
          PointerDeviceKind.trackpad,
        }) {
    onlyAcceptDragOnThreshold = true;
  }

  Offset _movement = Offset.zero;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _movement = Offset.zero;
    super.addAllowedPointer(event);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent) _movement += event.delta;
    super.handleEvent(event);
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind kind,
    double? deviceTouchSlop,
  ) {
    final double threshold = kind == PointerDeviceKind.mouse
        ? 8.0
        : math.min(12.0, (deviceTouchSlop ?? kTouchSlop) * 0.8);
    return _movement.dx >= threshold &&
        _movement.dx > _movement.dy.abs() * 1.35;
  }
}
