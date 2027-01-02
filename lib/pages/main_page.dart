import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/main_page_hub.dart';
import 'package:picakeep/tools/local_app_links.dart';
import 'package:picakeep/tools/download_notification_routes.dart';
import 'package:picakeep/tools/migration_notification_routes.dart';
import '../base.dart';
import '../components/components.dart';
import 'ai/ai_page.dart';
import 'explore/explore_page.dart';
import 'explore/explore_route_scope.dart';
import 'favorites/main_favorites_page.dart';
import 'local_search_page.dart';
import 'main_pane_host.dart';
import 'me_page.dart';
import 'online_search/online_search_page.dart';
import 'service_info_page.dart';
import 'settings/settings_page.dart';
import 'share_plaza/plaza_page.dart';
import 'share_plaza/plaza_preferences.dart';

enum _MainPaneActionPage {
  onlineSearch,
  search,
  settings,
}

/// 主导航的局部稳定标识。
///
/// `settings[23]` 是**历史存储值**（0=我，1=收藏），不是"最终数组下标"：
/// 直接拿它当索引，在开启 AI 或服务信息 tab 后含义就会漂移（1 会落到 AI）。
/// 因此固定语义映射按 id 查当前可见列表内的下标。
enum MainTabId { me, ai, favorites, explore, plaza, serviceInfo }

/// 合并只影响底栏。两个页面在宿主和桥上保留原下标与独立的保活状态。
int? hiddenMainBottomTab({
  required List<MainTabId> tabs,
  required bool merged,
  required MainTabId lastVisited,
}) {
  if (!merged || !tabs.contains(MainTabId.plaza)) return null;
  final hidden = lastVisited == MainTabId.plaza
      ? MainTabId.explore
      : MainTabId.plaza;
  return tabs.indexOf(hidden);
}

/// 顶栏放大镜在收藏页内要收窄到的收藏夹（124 §124.10 F2）。
///
/// 只有**当前主 tab 就是收藏页**且收藏页正在某个本地收藏夹里时，才把顶栏搜索
/// 限定到该夹（与收藏页操作区「搜索」/`_openFavoritesSearch` 同一口径）；其它
/// tab（即使收藏页保活在后台、仍记着上次的夹）与未进夹时都返回 null → 全局
/// 搜索。抽成纯函数便于测试输入组合，不依赖整个 MainPage 环境。
String? favoritesTopBarSearchFolder({
  required MainTabId activeTab,
  required String? favoritesCurrentFolder,
}) =>
    activeTab == MainTabId.favorites ? favoritesCurrentFolder : null;

/// 把历史设置值 `settings[23]`（`0`=我 / `1`=收藏）解析成**当前可见列表**内的下标。
///
/// 关键点：`settings[23]` 是历史存储值，含义只有"我 / 收藏"两种，**不是**最终
/// 数组下标 —— 直接拿它当索引，开启 AI 后 `1` 会落到 AI 页。因此这里按
/// [MainTabId] 在当前可见 tab 列表里查下标；坏值一律回落到「我」。
///
/// 不迁移、不改写旧存储值。
@visibleForTesting
int resolveInitialMainTabIndex({
  required List<MainTabId> visibleTabs,
  required String storedSetting,
}) {
  final wanted =
      storedSetting.trim() == '1' ? MainTabId.favorites : MainTabId.me;
  final index = visibleTabs.indexOf(wanted);
  if (index >= 0) return index;
  final fallback = visibleTabs.indexOf(MainTabId.me);
  return fallback >= 0 ? fallback : 0;
}

class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  final observer = NaviObserver();
  final _plaza = PlazaPreferences.instance;
  MainTabId _lastPair = MainTabId.explore;
  final _navigatorKey = GlobalKey<NavigatorState>();
  bool _isPaneActionNavigating = false;
  Timer? _clipboardCheckTimer;

  /// 当前选中的主 tab 下标。
  ///
  /// 它同时驱动两处，因此必须是**同一份**状态：导航壳上的选中态（`NaviPane`
  /// 自己那份 `_currentPage`）与内容宿主（[MainPaneHost]）。两者分叉就会出现
  /// "点了探索却显示我页"。
  final ValueNotifier<int> _activeTab = ValueNotifier<int>(0);

  /// 当前选中的主 tab 身份（与 [_activeTab] 始终一一对应）。
  ///
  /// 用于在 [_syncActiveTab] 中按身份而非下标保住用户正在看的页面：开关 AI /
  /// 服务信息 tab 后，下标会漂移，但身份不变，先按身份找下标才能保住当前页面。
  late final ValueNotifier<MainTabId> _activeTabId;

  bool get _showServiceInfoTab =>
      normalizeAppRuntimeMode(appdata.settings[appRuntimeModeSettingIndex]) ==
      appRuntimeModeServer;

  bool get _showAiTab => appdata.settings[showAiTabSettingIndex] == '1';

  /// 导航桥（111 §4.1）：AI 页面与导航壳只读消费它，桥本身不持有导航真源。
  ///
  /// `late final`：`initState` 里创建并注册，`dispose` 里注销；不参与 rebuild。
  late final AiMainNavBridge _naviBridge;

  /// 当前是否停在 AI 根页。
  ///
  /// 按 [MainTabId] 在**当前可见列表**里查下标再比对，**不硬编码** AI 的位置：
  /// 关闭/开启 AI 或服务信息 Tab 后下标会漂移，硬编码会把别的页面误判成 AI。
  bool get _isAiActive {
    final aiIndex = _tabs.indexWhere((tab) => tab.id == MainTabId.ai);
    return aiIndex >= 0 && _activeTab.value == aiIndex;
  }

  bool get _isPlazaActive {
    final plazaIndex = _tabs.indexWhere((tab) => tab.id == MainTabId.plaza);
    return plazaIndex >= 0 && _activeTab.value == plazaIndex;
  }

  /// 当前可见的 tab 声明（**唯一来源**）：手机底栏与桌面侧栏都由它生成，
  /// 避免"两份索引各写一遍"后分叉。
  List<({MainTabId id, Widget page, PaneItemEntry item})> get _tabs => [
        (
          id: MainTabId.me,
          page: const MePage(),
          item: PaneItemEntry(
            label: '我',
            icon: Icons.person_outline,
            activeIcon: Icons.person,
          ),
        ),
        if (_showAiTab)
          (
            id: MainTabId.ai,
            page: const AiPage(),
            item: PaneItemEntry(
              label: 'AI',
              icon: Icons.smart_toy_outlined,
              activeIcon: Icons.smart_toy,
            ),
          ),
        (
          id: MainTabId.favorites,
          page: const MainFavoritesPage(),
          item: PaneItemEntry(
            label: '收藏',
            icon: Icons.local_activity_outlined,
            activeIcon: Icons.local_activity,
          ),
        ),
        // 探索恒显示：不加隐藏开关，也不用服务配置事件兜底。
        (
          id: MainTabId.explore,
          page: const ExplorePage(),
          item: PaneItemEntry(
            label: '探索',
            icon: Icons.explore_outlined,
            activeIcon: Icons.explore,
          ),
        ),
        if (_plaza.visible)
          (
            id: MainTabId.plaza,
            page: const PlazaPage(),
            item: PaneItemEntry(
              label: '广场',
              icon: Icons.public_outlined,
              activeIcon: Icons.public,
              visibleInAi: false,
            ),
          ),
        if (_showServiceInfoTab)
          (
            id: MainTabId.serviceInfo,
            page: const ServiceInfoPage(),
            item: PaneItemEntry(
              label: '服务信息',
              icon: Icons.router_outlined,
              activeIcon: Icons.router,
            ),
          ),
      ];

  List<Widget> get _pages =>
      _tabs.map((tab) => tab.page).toList(growable: false);

  List<PaneItemEntry> get _paneItems =>
      _tabs.map((tab) => tab.item).toList(growable: false);

  _MainPaneActionPage? _currentPaneActionPage() {
    if (observer.routes.isEmpty) {
      return null;
    }
    final currentRoute =
        observer.routes.last.settings.name ?? observer.routes.last.toString();
    if (currentRoute.contains('OnlineSearchPage')) {
      return _MainPaneActionPage.onlineSearch;
    }
    if (currentRoute.contains('LocalSearchPage')) {
      return _MainPaneActionPage.search;
    }
    if (currentRoute.contains('SettingsPage')) {
      return _MainPaneActionPage.settings;
    }
    return null;
  }

  _MainPaneActionPage? _paneActionTypeOf(Widget page) {
    if (page is OnlineSearchPage) {
      return _MainPaneActionPage.onlineSearch;
    }
    if (page is LocalSearchPage) {
      return _MainPaneActionPage.search;
    }
    if (page is SettingsPage) {
      return _MainPaneActionPage.settings;
    }
    return null;
  }

  void _openHubPage(Widget Function() pageBuilder) {
    final navigator = _navigatorKey.currentState;
    final context = _navigatorKey.currentContext;
    if (navigator == null ||
        context == null ||
        _isPaneActionNavigating ||
        App.isNavigationLocked) {
      return;
    }

    final page = pageBuilder();
    final targetPage = _paneActionTypeOf(page);
    final currentPage = _currentPaneActionPage();
    if (targetPage != null && currentPage == targetPage) {
      return;
    }

    _isPaneActionNavigating = true;
    Future.delayed(const Duration(milliseconds: 350), () {
      _isPaneActionNavigating = false;
    });

    final route = AppPageRoute(
      preventRebuild: false,
      settings: RouteSettings(name: page.runtimeType.toString()),
      builder: (_) => page,
    );
    if (targetPage != null && currentPage != null) {
      navigator.pushReplacement(route);
      return;
    }
    navigator.push(route);
  }

  void _handleServiceConfigChanged() {
    if (mounted) {
      setState(() {});
      // 可见 tab 列表可能变了（AI / 服务信息开关）→ 内容宿主的下标要重新对齐。
      _syncActiveTab();
    }
  }

  void _handlePlazaChanged() {
    if (!mounted) return;
    if (!_plaza.visible) {
      _lastPair = MainTabId.explore;
      if (_activeTabId.value == MainTabId.plaza) {
        _activeTabId.value = MainTabId.explore;
      }
    }
    setState(_syncActiveTab);
    _naviBridge.update();
  }

  void _scheduleClipboardCheck() {
    _clipboardCheckTimer?.cancel();
    _clipboardCheckTimer = Timer(const Duration(milliseconds: 2800), () {
      if (!mounted) {
        return;
      }
      checkLocalClipboard();
    });
  }

  @override
  void initState() {
    super.initState();
    AppStartupTrace.log('MainPage.initState');
    App.mainNavigatorKey = _navigatorKey;
    App.serviceConfigVersion.addListener(_handleServiceConfigChanged);
    _plaza.addListener(_handlePlazaChanged);
    unawaited(_plaza.load());
    // 内容宿主的选中下标必须与 `NaviPane` 的 `initialPage` 一致（同一个
    // `_initialTabIndex()`），否则首帧会显示错误的 tab。
    final initialIndex = _initialTabIndex();
    _activeTab.value = initialIndex;
    _activeTabId = ValueNotifier<MainTabId>(
      _tabs.isNotEmpty ? _tabs[initialIndex].id : MainTabId.me,
    );
    // 111 §4.1：导航桥随 MainPage 创建/销毁。三个读值是闭包（切 Tab 时
    // MainPage 不 rebuild，必须实时读）；三个入口回调包装正式的 `_openHubPage`，
    // 保留导航锁与 350ms 防连点。
    _naviBridge = StateController.put(
      AiMainNavBridge.create(
        activeIndex: () => _activeTab.value,
        tabs: () => _paneItems,
        isAiActive: () => _isAiActive,
        hidesMainTopBar: () => _isAiActive || _isPlazaActive,
        isPlazaActive: () => _isPlazaActive,
        selectTab: _selectMainTab,
        onOnlineSearch: () => _openHubPage(() => const OnlineSearchPage()),
        onSearch: () => _openHubPage(() => const LocalSearchPage()),
        onSettings: () => _openHubPage(() => const SettingsPage()),
      ),
    );
    StateController.putIfNotExists(MainPageHub());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      AppStartupTrace.log('MainPage.firstPostFrame');
      if (!mounted) return;
      StateController.find<MainPageHub>().pushPage = _openHubPage;
      DownloadNotificationRoutes.instance.initialize();
      DownloadNotificationRoutes.instance.tryOpen();
      // 079 P1-3：迁移通知的点击路由（冷启动/后台/认证锁三条路径）。
      MigrationNotificationRoutes.instance.initialize();
      _scheduleClipboardCheck();
    });
  }

  @override
  void dispose() {
    _clipboardCheckTimer?.cancel();
    App.serviceConfigVersion.removeListener(_handleServiceConfigChanged);
    _plaza.removeListener(_handlePlazaChanged);
    // 先注销导航桥、再释放 `_activeTab`：桥的闭包仍指向它，注销后不再有人读。
    _naviBridge.dispose();
    _activeTab.dispose();
    _activeTabId.dispose();
    super.dispose();
  }

  /// 启动页下标：由历史设置值 + 当前可见 tab 列表共同决定。
  ///
  /// 不再把 `settings[23]` 直接当数组下标：开启 AI 后它会把"收藏"错落到 AI 页。
  int _initialTabIndex() {
    final stored = 23 < appdata.settings.length ? appdata.settings[23] : '';
    return resolveInitialMainTabIndex(
      visibleTabs: _tabs.map((tab) => tab.id).toList(growable: false),
      storedSetting: stored,
    );
  }

  /// 可见 tab 列表变化后，把选中项重新对齐到**同一个 tab 身份**上。
  ///
  /// `NaviPane` 在 `(_showServiceInfoTab, _showAiTab)` 变化时会整体重建、把选中
  /// 下标重置回 `initialPage`；内容宿主的下标必须跟着走，否则两边分叉 —— 用户看到
  /// 的是"顶栏写着探索、内容却是我页"。按 [MainTabId] 重新解析即可（`settings[23]`
  /// 是历史存储值，不能当数组下标用）。
  void _syncActiveTab() {
    final visibleTabs = _tabs;
    if (visibleTabs.isEmpty) return;
    // 先尝试按当前身份找下标，保住用户正在看的页面。
    final currentId = _activeTabId.value;
    final idxById = visibleTabs.indexWhere((t) => t.id == currentId);
    if (idxById >= 0) {
      _activeTab.value = idxById;
      return;
    }
    // 当前身份已不在列表，按 settings[23] 回落。
    final stored = 23 < appdata.settings.length ? appdata.settings[23] : '';
    final fallback = resolveInitialMainTabIndex(
      visibleTabs: visibleTabs.map((t) => t.id).toList(growable: false),
      storedSetting: stored,
    ).clamp(0, visibleTabs.length - 1);
    _activeTab.value = fallback;
    _activeTabId.value = visibleTabs[fallback].id;
  }

  @override
  Widget build(BuildContext context) {
    final paneItems = _paneItems;
    return NaviPane(
      key: ValueKey((_showServiceInfoTab, _showAiTab)),
      initialPage: _activeTab.value,
      hiddenBottomPage: hiddenMainBottomTab(
        tabs: _tabs.map((t) => t.id).toList(growable: false),
        merged: _plaza.merged,
        lastVisited: _lastPair,
      ),
      onBottomReselect: _reselectBottomTab,
      observer: observer,
      paneItems: paneItems,
      paneActions: [
        PaneActionEntry(
          label: '在线搜索',
          icon: Icons.travel_explore,
          onTap: () {
            _openHubPage(() => const OnlineSearchPage());
          },
        ),
        PaneActionEntry(
          label: '搜索',
          icon: Icons.search,
          onTap: () {
            // 124 §124.10 F2：收藏页进夹 → 顶栏放大镜只搜当前夹（与收藏页内
            // 搜索同一口径）；其它 tab / 未进夹 → 全局搜索（favoriteFolder null）。
            final favoriteFolder = favoritesTopBarSearchFolder(
              activeTab: _activeTabId.value,
              favoritesCurrentFolder: MainFavoritesPage.currentSearchFolder,
            );
            _openHubPage(
              () => LocalSearchPage(favoriteFolder: favoriteFolder),
            );
          },
        ),
        PaneActionEntry(
          label: '设置',
          icon: Icons.settings_outlined,
          onTap: () {
            _openHubPage(() => const SettingsPage());
          },
        ),
      ],
      pageBuilder: (index) {
        return Navigator(
          observers: [observer],
          key: _navigatorKey,
          onGenerateRoute: (settings) => AppPageRoute(
            preventRebuild: false,
            isRootRoute: true,
            builder: (context) {
              // 主 tab 内容不再由这条路由自己决定：切 tab 只改宿主内的选中下标，
              // 路由栈保持不动（清一色的根路由）。因此这里恒定渲染宿主，选中
              // 下标从 [_activeTab] 读 —— 用 `ListenableBuilder` 是为了让
              // **只有宿主这一层**重建，而不是让整条路由/导航壳跟着重建。
              // 开关可能只改可见列表、不改当前下标。根路由不会随外层
              // MainPage 自动重建，因此也订阅配置，立即增删对应保活页。
              return ListenableBuilder(
                listenable: Listenable.merge([
                  _activeTab,
                  _plaza,
                  App.serviceConfigVersion,
                  exploreCachePolicyVersion,
                ]),
                builder: (context, _) => MainPaneHost(
                  tabs: _tabs
                      .map((t) => (id: t.id as Object, page: t.page))
                      .toList(growable: false),
                  index: _activeTab.value,
                  onChange: _selectMainTab,
                  keepAlive: _keepsMainTabs,
                  pageWrapper: _wrapPage,
                ),
              );
            },
          ),
        );
      },
      onPageChange: _selectMainTab,
    );
  }

  /// 主 tab 保活开关：始终为 true，让 AI/收藏/我/探索页在会话内不被销毁。
  ///
  /// 探索页内部的 pane 保活由 [_verifyContext] 与缓存档位控制；
  /// 主 tab 层面不再随缓存档位翻转。
  bool get _keepsMainTabs => true;

  /// 只有无上层路由的根页重按才能切换。弹窗也会入栈，不能只数 PageRoute。
  void _reselectBottomTab(int index) {
    if (!_plaza.merged || App.isNavigationLocked ||
        _activeTab.value != index) {
      return;
    }
    final current = _activeTabId.value;
    if (current != MainTabId.explore && current != MainTabId.plaza) return;
    final navigator = _navigatorKey.currentState;
    if (navigator == null || observer.routes.isEmpty) return;
    final root = ModalRoute.of(context);
    if (root != null && !root.isCurrent) {
      Navigator.of(context).popUntil((route) => route == root || route.isFirst);
      return;
    }
    if (observer.routes.length > 1 || navigator.canPop()) {
      navigator.popUntil((route) => route.isFirst);
      return;
    }
    if (observer.routes.first.willHandlePopInternally) {
      unawaited(navigator.maybePop());
      return;
    }
    if (!observer.routes.first.isCurrent) return;
    final next = current == MainTabId.explore ? MainTabId.plaza : MainTabId.explore;
    final nextIndex = _tabs.indexWhere((tab) => tab.id == next);
    if (nextIndex >= 0) _selectMainTab(nextIndex);
  }

  /// 主 tab 切换（导航壳点击 → 这里）。
  ///
  /// 关键改动：切换**不再** `pushAndRemoveUntil`。原实现会移除整条路由栈，
  /// 探索页的 State 与各 feed 的 `ScrollController` 一并销毁，切回必须重拉；
  /// 现在只改选中下标，由 [MainPaneHost] 保留已访问页面的 State。
  ///
  /// 仍然保留的语义（不要顺手删）：
  /// * `App.isNavigationLocked` 时不切（与改动前一致）；
  /// * 当前若压着侧栏弹出的页面（设置 / 在线搜索 / 本地搜索），切 tab 会把它
  ///   **弹掉** —— 原来靠 `pushAndRemoveUntil` 顺带做到，现在必须显式 pop，
  ///   否则会出现"切了 tab 但屏幕上还是设置页"。
  void _selectMainTab(int index) {
    if (App.isNavigationLocked) return;
    final pages = _pages;
    if (pages.isEmpty) return;
    final next = index.clamp(0, pages.length - 1);
    HapticFeedback.selectionClick();
    final navigator = _navigatorKey.currentState;
    if (navigator != null && navigator.canPop()) {
      navigator.popUntil((route) => route.isFirst);
    }
    _activeTab.value = next;
    if (next >= 0 && next < _tabs.length) {
      final id = _tabs[next].id;
      _activeTabId.value = id;
      if ((id == MainTabId.explore || id == MainTabId.plaza) && _lastPair != id) {
        _lastPair = id;
        if (_plaza.merged) setState(() {});
      }
    }
    // 桥的导航变化通知点：B2 在 `_NaviPaneState` 内订阅它启动底栏过渡动画
    // （本轮没有订阅者，`update()` 是空转，不改变既有行为）。
    _naviBridge.update();
  }

  /// 给 tab 页面套上导航 padding 与**路由恢复作用域**。
  ///
  /// 探索页需要知道自己何时"重新成为当前路由"，才能在从侧栏设置/详情/账号页
  /// 返回后做一次上下文核对 —— 它拿不到那些 push 的 Future，只能靠路由观察。
  ///
  /// `key` 必须是 [MainPaneHost] 传进来的**稳定槽位 key**：它挂在最外层，
  /// 决定内容宿主是否能复用这颗子树。自造 key 会让每次构建都换一批身份。
  Widget _wrapPage(Widget page, Key key) {
    return ExploreRouteScope(
      key: key,
      observer: observer,
      child: NaviPaddingWidget(child: page),
    );
  }
}
