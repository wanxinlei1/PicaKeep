part of 'components.dart';

/// 底栏跟手事件的三段回调（由 [AiMainNavBridge.addBottomBarDragListener] 注册）。
///
/// ## 归属
/// 只由导航壳 `_NaviPaneState` 注册，用来把「AI 页消息区手势」翻译成底栏呈现
/// 进度；AI 页面不直接使用本类型，它只调 [AiMainNavBridge.beginBottomBarDrag] /
/// [AiMainNavBridge.updateBottomBarDrag] / [AiMainNavBridge.endBottomBarDrag]。
class AiBottomBarDragCallbacks {
  const AiBottomBarDragCallbacks({this.onStarted, this.onUpdated, this.onEnded});

  /// 手势开始：宿主应停掉进行中的吸附动画，从当前进度接管。
  final VoidCallback? onStarted;

  /// 每帧位移（向上为负，与 [AiMainNavBridge.updateBottomBarDrag] 的入参同量纲）。
  final void Function(double deltaDy)? onUpdated;

  /// 松手：宿主按当前进度做吸附（阈值 0.24）。
  final VoidCallback? onEnded;
}

/// AI 根页与主导航壳（[NaviPane]）之间的导航桥。
///
/// 契约来源：`docs/计划/round-01/111-计划-AI界面正式接入.md` §4.1（冻结）。
///
/// ## 为什么需要它
/// AI 组页面（`lib/pages/ai/**`）不能 import `lib/pages/main_page.dart` 的
/// 私有成员，`NaviPane` 也拿不到 `MainPage` 的选中态；而 AI 根页的单层顶栏、
/// 小 Tab、顶栏三入口与底栏折叠都依赖「当前选中哪个主 Tab」。本桥由
/// `MainPage.initState` 创建并 `StateController.put`，消费方（A 组页面、
/// [NaviPane]）只 `findOrNull` 读取，随 `MainPage` 销毁注销。
///
/// ## 设计约束
/// * [activeIndex] / [tabs] / [isAiActive] 必须是**闭包实时读取**而不是构造期
///   快照：切主 Tab 时 `MainPage` 不 rebuild，快照会立刻过期；
/// * 桥不持有导航真源、不自己切 Tab：写操作全部转调 `MainPage` 注入的正式
///   回调（`_selectMainTab` / `_openHubPage`），保留导航锁与 350ms 防连点；
/// * 取不到桥时（独立预览、只挂 [NaviPane] 的测试）消费方必须优雅降级。
abstract class AiMainNavBridge extends StateController {
  /// 创建桥实例。实现类不公开，消费方只依赖本抽象类型。
  ///
  /// [tabs] 必须与 `MainPage` 当前可见主 Tab **按索引对齐**；三个入口回调由
  /// `MainPage` 包装成正式的 `_openHubPage` 路由调用。
  static AiMainNavBridge create({
    required int Function() activeIndex,
    required List<PaneItemEntry> Function() tabs,
    required bool Function() isAiActive,
    bool Function()? hidesMainTopBar,
    bool Function()? isPlazaActive,
    required void Function(int index) selectTab,
    required VoidCallback onOnlineSearch,
    required VoidCallback onSearch,
    required VoidCallback onSettings,
  }) {
    return _AiMainNavBridge(
      activeIndex: activeIndex,
      tabs: tabs,
      isAiActive: isAiActive,
      hidesMainTopBar: hidesMainTopBar,
      isPlazaActive: isPlazaActive,
      selectTab: selectTab,
      onOnlineSearch: onOnlineSearch,
      onSearch: onSearch,
      onSettings: onSettings,
    );
  }

  /// 当前主 Tab 下标（实时读取 `MainPage` 的选中态）。
  int get activeIndex;

  /// 当前可见主 Tab 的 `label` / `icon` / `activeIcon`（实时，按索引对齐）。
  List<PaneItemEntry> get tabs;

  /// AI 顶部保留原有入口。过滤后显式映射回主导航，避免「服务信息」落到广场。
  ({List<PaneItemEntry> tabs, int activeIndex, ValueChanged<int> onTap})
      get compactTabs {
    final entries = tabs;
    final indices = [
      for (var i = 0; i < entries.length; i++)
        if (entries[i].visibleInAi) i,
    ];
    return (
      tabs: [for (final i in indices) entries[i]],
      activeIndex: indices.indexOf(activeIndex),
      onTap: (index) {
        final liveEntries = tabs;
        final liveIndices = [
          for (var i = 0; i < liveEntries.length; i++)
            if (liveEntries[i].visibleInAi) i,
        ];
        if (index < 0 || index >= liveIndices.length) return;
        selectTab(liveIndices[index]);
      },
    );
  }

  /// 是否停在 AI 根页（实时）。
  ///
  /// [NaviPane] 用它决定是否允许折叠底栏；AI 页面用它决定是否渲染小 Tab。
  bool get isAiActive;

  /// 是否隐藏全局主顶栏（手机根页由页面自带单层顶栏，例如 AI / 广场）。
  ///
  /// 默认回落到 [isAiActive]，保证已有测试假类无需改动。
  bool get hidesMainTopBar => isAiActive;

  /// 是否停在分享清单广场根页（实时）。
  bool get isPlazaActive => false;

  /// 切到任意主 Tab（A 组小 Tab 可跨格点点击）。
  ///
  /// 内部走正式 `MainPage._selectMainTab`，越界与导航锁由正式路径处理。
  void selectTab(int index);

  /// 切到相邻主 Tab（`delta` 可为任意整数，负数向左）。
  ///
  /// 越界**不循环**：目标下标落在 `[0, tabs.length)` 之外时直接忽略，避免
  /// A 组横滑手势把用户带到一个不存在的 Tab 上。
  void selectRelativeTab(int delta);

  // ---------------------------------------------------------------------------
  // 导航态与底栏手势订阅（B2）
  //
  // 为什么分成两个通道：`update()`（导航变化通知点）与拖拽 API 共用同一个
  // `StateController.update()` 入口，若只有一个监听，宿主会把拖拽帧误当成
  // 「切页」并重启吸附动画，直接打断跟手。导航监听在回调里按
  // `activeIndex` / [isAiActive] 是否真的变化做幂等判断；底栏手势走独立回调。
  // ---------------------------------------------------------------------------

  final List<VoidCallback> _navigationListeners = <VoidCallback>[];

  /// 订阅「导航态可能变化」通知（通知点是 `MainPage._selectMainTab` 末尾的
  /// [update]）。
  ///
  /// 底栏拖拽 API 内部也会调 [update]，所以回调可能在 `activeIndex` /
  /// [isAiActive] 都没变时到达；监听方必须自己比较、保持幂等。
  void addNavigationListener(VoidCallback listener) {
    if (!_navigationListeners.contains(listener)) {
      _navigationListeners.add(listener);
    }
  }

  /// 取消订阅导航态通知。
  void removeNavigationListener(VoidCallback listener) {
    _navigationListeners.remove(listener);
  }

  final List<AiBottomBarDragCallbacks> _bottomBarDragListeners =
      <AiBottomBarDragCallbacks>[];

  /// 订阅底栏跟手事件（只由导航壳 `_NaviPaneState` 注册；A 组用三个拖拽
  /// 方法发事件即可，不需要关心本监听接口）。
  void addBottomBarDragListener(AiBottomBarDragCallbacks listener) {
    if (!_bottomBarDragListeners.contains(listener)) {
      _bottomBarDragListeners.add(listener);
    }
  }

  /// 取消订阅底栏跟手事件。
  void removeBottomBarDragListener(AiBottomBarDragCallbacks listener) {
    _bottomBarDragListeners.remove(listener);
  }

  void _notifyBottomBarDragStarted() {
    for (final listener
        in List<AiBottomBarDragCallbacks>.of(_bottomBarDragListeners)) {
      listener.onStarted?.call();
    }
  }

  void _notifyBottomBarDragUpdated(double deltaDy) {
    for (final listener
        in List<AiBottomBarDragCallbacks>.of(_bottomBarDragListeners)) {
      listener.onUpdated?.call(deltaDy);
    }
  }

  void _notifyBottomBarDragEnded() {
    for (final listener
        in List<AiBottomBarDragCallbacks>.of(_bottomBarDragListeners)) {
      listener.onEnded?.call();
    }
  }

  @override
  void update([List<Object>? ids]) {
    super.update(ids);
    // 导航变化通知点（`MainPage._selectMainTab` 末尾调用）。拖拽 API 也会走到
    // 这里，监听方按「activeIndex / isAiActive 是否真的变化」自行幂等。
    for (final listener in List<VoidCallback>.of(_navigationListeners)) {
      listener();
    }
  }

  /// 底栏跟手：开始拖动。
  ///
  /// 真实视觉由导航壳 `_NaviPaneState` 在 [_notifyBottomBarDragStarted] 里
  /// 接管：停掉进行中的吸附动画，从当前呈现进度继续跟手。
  void beginBottomBarDrag() {
    _bottomBarDragging = true;
    _bottomBarDragDy = 0;
    _notifyBottomBarDragStarted();
    update();
  }

  /// 底栏跟手：每帧位移累计（向上为负，单位逻辑像素，与拖动距离同量纲）。
  ///
  /// [dy] 是**增量**（与 Flutter 手势 delta 同义）；宿主用累计的
  /// [_bottomBarDragDy] 判断 -8px 起步距离，用增量做 /76 跟手换算。
  void updateBottomBarDrag(double dy) {
    if (!_bottomBarDragging) return;
    _bottomBarDragDy += dy;
    // 校验：A 组传入的位移必须是有限数，避免 NaN / Infinity 污染跟手进度。
    assert(_bottomBarDragDy.isFinite,
        'bottom bar drag delta must be finite: $_bottomBarDragDy');
    _notifyBottomBarDragUpdated(dy);
    update();
  }

  /// 底栏跟手：松手。宿主按当前进度做 0.24 吸附（240ms 升起 / 1200ms 收起）。
  void endBottomBarDrag() {
    // 未 begin 就被 end（A 组手势被打断）不应触发吸附。
    final wasDragging = _bottomBarDragging;
    _bottomBarDragging = false;
    _bottomBarDragDy = 0;
    if (wasDragging) _notifyBottomBarDragEnded();
    update();
  }

  /// 顶栏右侧「在线搜索」入口，转正式 `_openHubPage` 路由。
  VoidCallback? get onOnlineSearch;

  /// 顶栏右侧「搜索」入口，转正式 `_openHubPage` 路由。
  VoidCallback? get onSearch;

  /// 顶栏右侧「设置」入口，转正式 `_openHubPage` 路由。
  VoidCallback? get onSettings;

  // 底栏跟手累计状态：A 组每次传的是增量 dy，这里累计用于判断 -8px 起步
  // 距离；导航壳通过 `addBottomBarDragListener` 拿到三段事件后自行换算
  // 呈现进度（不直接读这两个字段，保持「事件驱动」的单一数据流）。
  bool _bottomBarDragging = false;

  double _bottomBarDragDy = 0;
}

class _AiMainNavBridge extends AiMainNavBridge {
  _AiMainNavBridge({
    required int Function() activeIndex,
    required List<PaneItemEntry> Function() tabs,
    required bool Function() isAiActive,
    bool Function()? hidesMainTopBar,
    bool Function()? isPlazaActive,
    required void Function(int index) selectTab,
    required VoidCallback onOnlineSearch,
    required VoidCallback onSearch,
    required VoidCallback onSettings,
  })  : _readActiveIndex = activeIndex,
        _readTabs = tabs,
        _readIsAiActive = isAiActive,
        _readHidesMainTopBar = hidesMainTopBar,
        _readIsPlazaActive = isPlazaActive,
        _onSelectTab = selectTab,
        _onOnlineSearch = onOnlineSearch,
        _onSearch = onSearch,
        _onSettings = onSettings;

  /// 实时读取主 Tab 下标（`MainPage._activeTab.value`）。
  final int Function() _readActiveIndex;

  /// 实时读取可见主 Tab 列表（`MainPage._paneItems`）。
  final List<PaneItemEntry> Function() _readTabs;

  /// 实时读取「是否停在 AI 根页」（`MainPage._tabs` 按 `MainTabId` 查下标）。
  final bool Function() _readIsAiActive;

  final bool Function()? _readHidesMainTopBar;

  final bool Function()? _readIsPlazaActive;

  /// 正式切 Tab 回调（`MainPage._selectMainTab`）。
  final void Function(int index) _onSelectTab;

  final VoidCallback _onOnlineSearch;

  final VoidCallback _onSearch;

  final VoidCallback _onSettings;

  @override
  int get activeIndex => _readActiveIndex();

  @override
  List<PaneItemEntry> get tabs => _readTabs();

  @override
  bool get isAiActive => _readIsAiActive();

  @override
  bool get hidesMainTopBar => _readHidesMainTopBar?.call() ?? _readIsAiActive();

  @override
  bool get isPlazaActive => _readIsPlazaActive?.call() ?? false;

  @override
  void selectTab(int index) => _onSelectTab(index);

  @override
  void selectRelativeTab(int delta) {
    final next = activeIndex + delta;
    if (next < 0 || next >= tabs.length) return;
    _onSelectTab(next);
  }

  @override
  VoidCallback? get onOnlineSearch => _onOnlineSearch;

  @override
  VoidCallback? get onSearch => _onSearch;

  @override
  VoidCallback? get onSettings => _onSettings;
}
