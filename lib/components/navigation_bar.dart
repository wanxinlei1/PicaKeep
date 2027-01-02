part of 'components.dart';

class PaneItemEntry {
  String label;

  IconData icon;

  IconData activeIcon;

  final bool visibleInAi;

  PaneItemEntry({
    required this.label,
    required this.icon,
    required this.activeIcon,
    this.visibleInAi = true,
  });
}

class PaneActionEntry {
  String label;

  IconData icon;

  VoidCallback onTap;

  PaneActionEntry(
      {required this.label, required this.icon, required this.onTap});
}

class NaviPane extends StatefulWidget {
  const NaviPane(
      {required this.paneItems,
      required this.paneActions,
      required this.pageBuilder,
      this.initialPage = 0,
      this.onPageChange,
      this.hiddenBottomPage,
      this.onBottomReselect,
      required this.observer,
      super.key});

  final List<PaneItemEntry> paneItems;

  final List<PaneActionEntry> paneActions;

  final Widget Function(int page) pageBuilder;

  final void Function(int index)? onPageChange;

  // 仅底栏隐藏一个入口，所有点击仍回传主页面的完整下标。
  // 桌面侧栏、AI 小导航与页面缓存各自保持原身份。
  final int? hiddenBottomPage;
  final ValueChanged<int>? onBottomReselect;

  final int initialPage;

  final NaviObserver observer;

  @override
  State<NaviPane> createState() => _NaviPaneState();
}

class _NaviPaneState extends State<NaviPane>
    with TickerProviderStateMixin {
  late int _currentPage = widget.initialPage;

  int get currentPage => _currentPage;

  set currentPage(int value) {
    if (value == _currentPage) return;
    _currentPage = value;
    widget.onPageChange?.call(value);
  }

  late AnimationController controller;

  /// AI 根页底栏呈现进度：0 = 完全收起，1 = 完全露出。
  ///
  /// 定稿参数来自 `test/ui_preview/ai_chat/preview.dart`（用户明确「参考样式
  /// 始终以预览文件为准」）：
  /// * 正向升起 240ms `Curves.easeOutCubic`、反向收起 1200ms
  ///   `Curves.easeInOutCubic`（`preview.dart:67-71,198-213`）；
  /// * 跟手 -8px 起步、行程分母 76、松手按 0.24 吸附
  ///   （`preview.dart:233-263`）。
  ///
  /// 只有手机常态（`controller.value == 0`）的 AI 根页会把它从 0 拉到 1；
  /// 非 AI 页恒为 1（此时底栏渲染与内容预留与改动前完全一致）。
  late final AnimationController _bottomBarProgress;

  /// 同时监听导航形态动画与底栏进度动画，避免嵌套两层 AnimatedBuilder。
  late final Listenable _naviAnimation;

  /// 导航桥（可能为空：独立预览 / 只挂 [NaviPane] 的测试）。
  AiMainNavBridge? _bridge;

  /// 最近一次从桥读到的 AI 态，用于识别「真的切换了 AI/非 AI」。
  bool _lastAiActive = false;

  /// 最近一次从桥读到的「是否隐藏全局主顶栏」（AI 与广场共用单层顶栏）。
  bool _lastHidesMainTopBar = false;

  /// 底栏手势状态（对应预览 `_chromeScrollDistance` / `_pullingBottomTabs`）。
  bool _bottomBarDragging = false;
  bool _bottomBarPulling = false;
  double _bottomBarSwipeDistance = 0;

  /// 底栏目标可见性：吸附动画去重（已完全露出 / 已完全收起不重播）。
  bool _bottomBarTargetVisible = true;

  /// 桥的底栏手势回调（注册给 [AiMainNavBridge.addBottomBarDragListener]）。
  late final AiBottomBarDragCallbacks _bottomBarDragCallbacks =
      AiBottomBarDragCallbacks(
    onStarted: _handleBottomBarDragStart,
    onUpdated: _handleBottomBarDragUpdate,
    onEnded: _handleBottomBarDragEnd,
  );

  static const _kBottomBarHeight = 58.0;

  static const _kFoldedSideBarWidth = 80.0;

  static const _kSideBarWidth = 256.0;

  static const _kTopBarHeight = 48.0;

  double get bottomBarHeight =>
      _kBottomBarHeight + MediaQuery.of(context).padding.bottom;

  // 键盘（软键盘等临时遮挡）弹出高度。bottomBarHeight 只感知
  // padding.bottom（手势条等固定遮挡），不含这一项——若不特殊处理，
  // 键盘弹出时页面内容区仍会预留 bottomBarHeight 高度的导航栏空间，
  // 与键盘本身的遮挡叠加，导致内容区（如AI聊天页输入框下方）被顶出一段
  // 悬浮在键盘和内容之间的多余空白。
  double get _keyboardInset => MediaQuery.of(context).viewInsets.bottom;

  // 键盘开合过渡阈值：_keyboardInset 从 0 增长到该值的过程中，界面按
  // 线性插值从"键盘关"端点过渡到"键盘开"端点；超过该值后固定为"键盘开"
  // 端点（此时键盘遮挡高度可能还在变化，但界面此时已应保持稳定的"键盘
  // 已弹出"状态，不需要继续跟随）。选用固定阈值而非"相对屏幕高度"或
  // "相对键盘最终高度"的比例，是因为键盘刚开始弹出时其最终高度尚未
  // 可知，且固定阈值不受设备屏幕尺寸差异影响，插值速率在各设备上一致。
  static const _kKeyboardTransitionThreshold = 20.0;

  // 键盘开合过渡插值系数 t（0<=t<=1）：0 表示完全对应"键盘关"端点，1
  // 表示完全对应"键盘开"端点，中间值随 _keyboardInset 连续变化，逐帧
  // 跟随系统键盘收起/弹出动画的实际进度，不再存在阈值处的硬切换。
  // 仅在 animValue<=1（非宽屏侧边栏模式）时生效，与原判定的排除逻辑
  // 保持一致；宽屏模式下固定返回 0，不受键盘插入高度影响。
  double _keyboardOpenT(double animValue) {
    if (animValue > 1) return 0;
    final inset = _keyboardInset;
    if (inset <= 0) return 0;
    if (inset >= _kKeyboardTransitionThreshold) return 1;
    return inset / _kKeyboardTransitionThreshold;
  }

  double _lerpDouble(double a, double b, double t) => a + (b - a) * t;

  void onNavigatorStateChange() {
    onRebuild(context);
  }

  @override
  void initState() {
    controller = AnimationController(
        duration: const Duration(milliseconds: 250),
        lowerBound: 0,
        upperBound: 3,
        vsync: this);
    // AI 根页底栏折叠（111 §4 步骤 3）。默认值由 [_bindBridge] 按桥的实时
    // AI 态设置：AI 页 0（收起）、非 AI 页 1（旧底栏）。
    _bottomBarProgress = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
      reverseDuration: const Duration(milliseconds: 1200),
    );
    _naviAnimation = Listenable.merge([controller, _bottomBarProgress]);
    _bindBridge(StateController.findOrNull<AiMainNavBridge>());
    widget.observer.addListener(onNavigatorStateChange);
    StateController.put(NaviPaddingWidgetController());
    super.initState();
  }

  @override
  void didChangeDependencies() {
    controller.value = targetFormContext(context);
    super.didChangeDependencies();
  }

  @override
  void didUpdateWidget(covariant NaviPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 配置通知比父级重建早一帧。服务信息位于最末尾，新增广场后它的
    // 新下标可能已被旧长度截断，需要按更新后的入口数量再对齐一次。
    if (widget.paneItems.length != oldWidget.paneItems.length &&
        widget.paneItems.isNotEmpty) {
      _currentPage = (_bridge?.activeIndex ?? _currentPage)
          .clamp(0, widget.paneItems.length - 1);
    }
  }

  @override
  void dispose() {
    _bridge?.removeNavigationListener(_handleBridgeNavigationChanged);
    _bridge?.removeBottomBarDragListener(_bottomBarDragCallbacks);
    StateController.remove<NaviPaddingWidgetController>();
    _bottomBarProgress.dispose();
    controller.dispose();
    widget.observer.removeListener(onNavigatorStateChange);
    super.dispose();
  }

  /// 绑定导航桥，并按桥的实时状态初始化底栏进度与选中下标。
  ///
  /// 桥由 `MainPage.initState` 创建、`MainPage.dispose` 注销；本壳只读消费。
  /// 取不到桥（独立预览 / 只挂 [NaviPane] 的测试）时底栏进度恒 1，
  /// 渲染、内容预留与命中全部退回改动前行为。
  void _bindBridge(AiMainNavBridge? bridge) {
    _bridge = bridge;
    if (bridge == null) {
      _lastAiActive = false;
      _lastHidesMainTopBar = false;
      _bottomBarProgress.value = 1;
      _bottomBarTargetVisible = true;
      return;
    }
    bridge.addNavigationListener(_handleBridgeNavigationChanged);
    bridge.addBottomBarDragListener(_bottomBarDragCallbacks);
    _lastAiActive = bridge.isAiActive;
    _lastHidesMainTopBar = bridge.hidesMainTopBar;
    // 选中态以桥的 activeIndex 为准：收口 B1 遗留的
    // `_NaviPaneState.currentPage` 与宿主 `_activeTab` 可能不同步的问题
    // （A 组小 Tab 走桥切页时不经过 `onPageChange`）。此处直接赋值绕过
    // setter，避免初始化阶段回调宿主。
    if (widget.paneItems.isNotEmpty) {
      _currentPage =
          bridge.activeIndex.clamp(0, widget.paneItems.length - 1);
    }
    // 进 AI 默认收起；非 AI 页保持旧底栏（完全露出）。
    _bottomBarProgress.value = _lastAiActive ? 0 : 1;
    _bottomBarTargetVisible = !_lastAiActive;
  }

  double targetFormContext(BuildContext context) {
    var width = MediaQuery.of(context).size.width;
    double target = 0;
    if (widget.observer.pageCount > 1) {
      target = 1;
    }
    if (width > changePoint) {
      target = 2;
    }
    if (width > changePoint2) {
      target = 3;
    }
    return target;
  }

  double? animationTarget;

  DateTime? _lastBackPressAt;

  /// 系统返回 / 返回手势的统一落地。
  ///
  /// ## 为什么**先** maybePop 而不是先 `canPop() + pop()`
  ///
  /// 早先这里是「`mainState.canPop()` 为真就直接 `pop()`」，于是：
  /// - **收藏页**（在 MainPage 的 tab 里，不是 push 进去的）`canPop() == false`
  ///   ⇒ 落到最后那步 `maybePop()` ⇒ 页面自己的 `PopScope` 能拦住返回 ✅
  /// - **已下载页**（`Navigator.push(DownloadPage())`）`canPop() == true`
  ///   ⇒ **第一步就 pop 掉了** ⇒ 它的 `PopScope(canPop: false)` 连同
  ///   `onPopInvokedWithResult` 完全没机会执行 ❌
  ///   （用户真机：已下载页多选着按返回，直接退出整页而不是退出多选。）
  ///
  /// 现在统一先 `maybePop()`，让**当前路由的 PopScope 先表态**：
  ///
  /// 1. 页面 `canPop: true` 且无拦截 → `maybePop` 自己 pop 并返回 true ⇒ 这里
  ///    什么都不做（**不会重复 pop 两层**）；
  /// 2. 页面 `canPop: false`（多选态要多选、收藏页要折叠夹…）→ 不 pop、只调
  ///    PopEntry 回调、返回 true ⇒ 同样什么都不做；
  /// 3. 没有可 pop 的路由 → 返回 false ⇒ 继续"回首页 / 再按一次退出"。
  ///
  /// 两条闸照旧尊重：`App.temporaryDisablePopGesture`（临时禁用）与
  /// `App.isNavigationLocked`（导航锁）在此直接短路，与 `_NaviPopScope` 一致。
  void _handleBackAction() {
    if (App.temporaryDisablePopGesture || App.isNavigationLocked) return;
    final mainState = App.mainNavigatorKey?.currentState;
    if (mainState == null) {
      // 没有 tab Navigator：退回根 Navigator，语义与旧逻辑一致。
      _handleBackActionOnRootNavigator();
      return;
    }
    // 先问当前路由：它的 PopScope 可能要消费这次返回（多选态 / 折叠文件夹）。
    mainState.maybePop().then((handled) {
      if (handled) return;
      _handleBackActionOnRootNavigator();
    });
  }

  /// tab Navigator 已明确不处理返回（没有可 pop 的页、也没有 PopScope 拦下）。
  void _handleBackActionOnRootNavigator() {
    if (App.navigatorKey.currentState?.canPop() == true) {
      App.navigatorKey.currentState!.pop();
      return;
    }
    if (!App.isAndroid) {
      SystemNavigator.pop();
      return;
    }
    _handleBackToHomeOrExit();
  }

  void _handleBackToHomeOrExit() {
    if (currentPage != 0) {
      if (App.isNavigationLocked) return;
      setState(() {
        currentPage = 0;
      });
    } else {
      final now = DateTime.now();
      if (_lastBackPressAt != null &&
          now.difference(_lastBackPressAt!) <= const Duration(seconds: 2)) {
        SystemNavigator.pop();
      } else {
        _lastBackPressAt = now;
        // 主 tab 树里没有 Scaffold，`ScaffoldMessenger.showSnackBar` 会被静默丢弃
        // （SnackBar 需要 Scaffold 承载）。改用基于 OverlayEntry 的通用轻提示。
        showOperationFeedback(context, '再按一次返回退出应用'.tl,
            kind: OperationFeedbackKind.exit);
      }
    }
  }

  void onRebuild(BuildContext context) {
    double target = targetFormContext(context);
    if (controller.value != target || animationTarget != target) {
      if (controller.isAnimating) {
        if (animationTarget == target) {
          return;
        } else {
          controller.stop();
        }
      }
      if (target == 1) {
        StateController.find<NaviPaddingWidgetController>()
            .setWithPadding(true);
        controller.value = target;
      } else if (controller.value == 1 && target == 0) {
        StateController.findOrNull<NaviPaddingWidgetController>()
            ?.setWithPadding(false);
        controller.value = target;
      } else {
        controller.animateTo(target,
            duration: const Duration(milliseconds: 160), curve: Curves.ease);
      }
      animationTarget = target;
    }
  }

  /// 桥的导航变化通知（`MainPage._selectMainTab` 末尾 `update()`）。
  ///
  /// 幂等：底栏拖拽 API 内部也会触发 `update()`，此时 `activeIndex` 与
  /// `isAiActive` 都没变，直接返回、不重启任何吸附动画。
  void _handleBridgeNavigationChanged() {
    final bridge = _bridge;
    if (bridge == null || !mounted) return;
    var needsRebuild = false;

    // 1) 选中态以桥为准。A 组小 Tab / 输入区横滑走桥切页，不经过本壳的
    //    `onPageChange`；不同步会出现「内容已是收藏、底栏高亮还在我」。
    if (widget.paneItems.isNotEmpty) {
      final synced = bridge.activeIndex.clamp(0, widget.paneItems.length - 1);
      if (synced != _currentPage) {
        _currentPage = synced;
        needsRebuild = true;
      }
    }

    // 2) AI ↔ 非 AI：AI→其他页 240ms 升起；返回 AI 1200ms 非线性收起。
    //    `_setBottomBarVisible` 自带去重，「已完全露出 / 已完全收起」不重播。
    final aiActive = bridge.isAiActive;
    if (aiActive != _lastAiActive) {
      _lastAiActive = aiActive;
      _setBottomBarVisible(!aiActive);
      needsRebuild = true;
    }

    final hidesTopBar = bridge.hidesMainTopBar;
    if (hidesTopBar != _lastHidesMainTopBar) {
      _lastHidesMainTopBar = hidesTopBar;
      needsRebuild = true;
    }

    if (needsRebuild) setState(() {});
  }

  /// 底栏手势是否生效：只有手机常态（导航形态 value==0）的 AI 根页。
  ///
  /// 宽屏（value>=2）没有底栏、子路由压栈（value==1）底栏本来就被推出屏幕、
  /// 非 AI 页底栏常驻不可折叠 —— 这些情况一律忽略手势，避免动画打架。
  bool get _bottomBarInteractive {
    final bridge = _bridge;
    return bridge != null && bridge.isAiActive && controller.value == 0;
  }

  /// 底栏手势开始：从当前进度接管（停掉没走完的吸附动画）。
  void _handleBottomBarDragStart() {
    if (!_bottomBarInteractive) return;
    _bottomBarDragging = true;
    _bottomBarPulling = false;
    _bottomBarSwipeDistance = 0;
    _bottomBarProgress.stop();
  }

  /// 底栏跟手：复刻预览 `_applyChatSwipe` 的底栏部分
  /// （`test/ui_preview/ai_chat/preview.dart:233-255`）。
  ///
  /// 手指下→上（[deltaDy] < 0）越过 -8px 起步距离后跟手升起；上→下
  /// （[deltaDy] > 0）时若正在上拉则跟手下落，否则（底栏已完全露出）累计
  /// 18px 后按 1200ms 非线性收起（预览同）。
  void _handleBottomBarDragUpdate(double deltaDy) {
    if (!_bottomBarDragging || !_bottomBarInteractive) return;
    if (deltaDy == 0 || !deltaDy.isFinite) return;
    // 方向翻转时重新累计起步距离（预览用 `_chromeScrollDistance.sign`）。
    if (_bottomBarSwipeDistance.sign != deltaDy.sign) {
      _bottomBarSwipeDistance = 0;
    }
    _bottomBarSwipeDistance += deltaDy;
    final value = _bottomBarProgress.value;
    if (deltaDy < 0 &&
        (_bottomBarPulling || _bottomBarSwipeDistance <= -8) &&
        value < 1) {
      // 拉起的第一帧按累计距离补齐（预览 `distance = -_chromeScrollDistance`），
      // 之后每帧按增量 -deltaDy/76 跟手。
      final distance = _bottomBarPulling ? -deltaDy : -_bottomBarSwipeDistance;
      _bottomBarPulling = true;
      _bottomBarProgress.value = (value + distance / 76).clamp(0.0, 1.0);
    } else if (deltaDy > 0) {
      if (_bottomBarPulling) {
        // 从「上拉中」反向滑：跟手下落（预览 `preview.dart:247-250` 同）。
        _bottomBarProgress.value = (value - deltaDy / 76).clamp(0.0, 1.0);
      } else if (_bottomBarSwipeDistance >= 18 && value > 0) {
        // 底栏已完全露出时下滑：不跟手，按预览走 1200ms 非线性收起。
        // （「下滑显示标题」由 A 组消息区的浮动标题胶囊负责，不属本壳。）
        _setBottomBarVisible(false);
      }
    }
  }

  /// 底栏松手：按呈现进度 0.24 吸附（预览 `_finishBottomTabsPull` 同）。
  void _handleBottomBarDragEnd() {
    if (!_bottomBarDragging) return;
    _bottomBarDragging = false;
    final pulling = _bottomBarPulling;
    _bottomBarPulling = false;
    _bottomBarSwipeDistance = 0;
    // 非跟手手势（如「已显示时下滑」已走 1200ms 收起）松手不再改目标。
    if (!pulling) return;
    _setBottomBarVisible(_bottomBarProgress.value >= 0.24);
  }

  /// 设置底栏目标可见性并播放吸附动画。
  ///
  /// 去重规则照预览 `_setBottomTabsVisible`（`preview.dart:198-213`）：目标
  /// 相同且（动画中 / 已到端点）时直接返回 —— 这是「AI→其他页已完全露出不
  /// 重播」「返回 AI 已完全收起不重播」的实现点。
  void _setBottomBarVisible(bool visible) {
    if (_bottomBarTargetVisible == visible &&
        (_bottomBarProgress.isAnimating ||
            _bottomBarProgress.value == (visible ? 1.0 : 0.0))) {
      return;
    }
    _bottomBarTargetVisible = visible;
    if (visible) {
      _bottomBarProgress.animateTo(1, curve: Curves.easeOutCubic);
    } else {
      _bottomBarProgress.animateBack(
        0,
        duration: const Duration(milliseconds: 1200),
        curve: Curves.easeInOutCubic,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    onRebuild(context);
    return _NaviPopScope(
      action: _handleBackAction,
      popGesture: App.isIOS && !UiMode.m1(context),
      child: AnimatedBuilder(
        animation: _naviAnimation,
        builder: (context, child) {
          final value = controller.value;
          final keyboardT = _keyboardOpenT(value);
          // 111 §3 / 128：AI 与广场根页的顶栏收敛为单层——全局 `buildTop`
          // 不渲染，页容器不再为 48dp 顶栏预留，安全区原样交给页面自带顶栏。
          // 广场仍保留常驻底栏（`isAiActive` 仅对 AI 为 true）。
          final topBarHidden =
              StateController.findOrNull<AiMainNavBridge>()?.hidesMainTopBar ??
                  false;
          final singleTop = topBarHidden && value == 0;
          final topBarInset = topBarHidden ? 0.0 : _kTopBarHeight;
          final topPaddingInset =
              singleTop ? 0.0 : MediaQuery.of(context).padding.top;
          // 内容区底部预留 = 底栏实际呈现高度：
          // * 非 AI 页 `_bottomBarProgress.value == 1`，退化成旧公式
          //   `bottomBarHeight * (1 - value)`，几何与改动前完全一致；
          // * AI 根页按呈现进度伸缩（收起时内容延伸到原底栏区域）；
          // * 子路由压栈（value→1）与宽屏（value>=2）整体收敛到 0，与旧动画一致。
          final bottomBarReserve = bottomBarHeight *
              _bottomBarProgress.value *
              (1 - value).clamp(0.0, 1.0);
          return Stack(
            children: [
              if (value <= 1)
                Positioned(
                  left: 0,
                  right: 0,
                  // 键盘弹出时导航栏本身也应完全滑出屏幕（与 value==1 时的
                  // 隐藏效果一致），避免它悬浮在键盘上方占用空间。keyboardT
                  // 在"键盘关"（0）与"键盘开"（1）两端点间连续插值，逐帧
                  // 跟随键盘收起/弹出动画，不再有硬跳变。
                  bottom: _lerpDouble(bottomBarHeight * (0 - value),
                      -bottomBarHeight, keyboardT),
                  child: _buildBottomBarWithProgress(),
                ),
              // AI / 广场根页不渲染全局顶栏（页面自带唯一顶栏）。
              if (value <= 1 && !topBarHidden)
                Positioned(
                  left: 0,
                  right: 0,
                  top: _kTopBarHeight * (0 - value) +
                      MediaQuery.of(context).padding.top * (1 - value),
                  child: buildTop(),
                ),
              Positioned(
                left: _kFoldedSideBarWidth * ((value - 2.0).clamp(-1.0, 0.0)),
                top: 0,
                bottom: 0,
                child: buildLeft(),
              ),
              Positioned(
                top: topBarInset * ((1 - value).clamp(0, 1)) +
                    topPaddingInset * (value == 1 ? 0 : 1),
                left: _kFoldedSideBarWidth * ((value - 1).clamp(0, 1)) +
                    (_kSideBarWidth - _kFoldedSideBarWidth) *
                        ((value - 2).clamp(0, 1)),
                right: 0,
                // 键盘弹出时不再叠加 bottomBarHeight 这段导航栏预留高度，
                // 让内容区（pageBuilder 返回的页面，例如AI聊天页）的
                // Scaffold 自己凭 resizeToAvoidBottomInset 收缩到贴合键盘
                // 顶部，避免"导航栏预留空白"与"键盘遮挡"叠加产生悬浮空白。
                // keyboardT 连续插值，避免收起动画中途出现硬跳变。
                bottom: _lerpDouble(bottomBarReserve, 0, keyboardT),
                child: MediaQuery.removePadding(
                  // AI / 广场根页（value==0）不再由导航壳扣掉安全区：页面拿到真实
                  // padding.top 自己处理；其余分支与旧行为完全一致。
                  removeTop: !singleTop && (value >= 2 || value == 0),
                  context: context,
                  child: Material(child: widget.pageBuilder(currentPage)),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 按 AI 根页底栏呈现进度渲染底栏。
  ///
  /// 裁剪方式照预览（`test/ui_preview/ai_chat/preview.dart:284-294`）：
  /// `ClipRect + Align(heightFactor)` 只裁掉滑出屏幕的部分，**仍露出的 Tab
  /// 保持可点**；只有完全收起（进度 0 且无动画）才用 `SizedBox.shrink()`，
  /// 确保不拦截内容区触摸。非 AI 页进度恒 1，直接走原样 `buildBottom()`。
  Widget _buildBottomBarWithProgress() {
    final progress = _bottomBarProgress.value;
    if (progress >= 1) return buildBottom();
    if (progress <= 0 && !_bottomBarProgress.isAnimating) {
      return const SizedBox.shrink();
    }
    return ClipRect(
      child: Align(
        alignment: Alignment.topCenter,
        heightFactor: progress.clamp(0.0, 1.0),
        child: buildBottom(),
      ),
    );
  }

  Widget buildTop() {
    return Material(
      child: Container(
        padding: const EdgeInsets.only(left: 16, right: 16),
        height: _kTopBarHeight,
        width: double.infinity,
        child: Row(
          children: [
            Text(
              widget.paneItems[currentPage].label,
              style: const TextStyle(fontSize: 18),
            ),
            const Spacer(),
            for (var action in widget.paneActions)
              Tooltip(
                message: action.label,
                child: IconButton(
                  icon: Icon(action.icon),
                  onPressed: () {
                    if (App.isNavigationLocked) {
                      return;
                    }
                    action.onTap();
                  },
                ),
              )
          ],
        ),
      ),
    );
  }

  Widget buildBottom() {
    return Material(
      textStyle: Theme.of(context).textTheme.labelSmall,
      elevation: 0,
      child: Container(
        // 测试锚点：底栏容器随 AI 底栏进度被 `ClipRect + Align` 上移/下移，
        // 定向测试用它断言「松手前已有位移」「收起中仍在动」。
        key: const ValueKey('navi-bottom-bar'),
        height: _kBottomBarHeight + MediaQuery.of(context).padding.bottom,
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: Theme.of(context).colorScheme.outlineVariant,
              width: 0.6,
            ),
          ),
        ),
        child: Padding(
          padding:
              EdgeInsets.only(bottom: MediaQuery.of(context).padding.bottom),
          child: Row(
            children: [
              for (var i = 0; i < widget.paneItems.length; i++)
                if (i != widget.hiddenBottomPage)
                  Expanded(
                    child: Semantics(
                      button: true,
                      selected: currentPage == i,
                      label: widget.paneItems[i].label,
                      child: Tooltip(
                        message: widget.paneItems[i].label,
                        excludeFromSemantics: true,
                        child: _SingleBottomNaviWidget(
                          key: ValueKey(i),
                          enabled: currentPage == i,
                          entry: widget.paneItems[i],
                          onTap: () {
                            if (App.isNavigationLocked) return;
                            if (currentPage == i) {
                              widget.onBottomReselect?.call(i);
                              return;
                            }
                            setState(() => currentPage = i);
                          },
                        ),
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }

  Widget buildLeft() {
    final value = controller.value;
    const paddingHorizontal = 12.0;
    return Material(
      child: Container(
        width: _kFoldedSideBarWidth +
            (_kSideBarWidth - _kFoldedSideBarWidth) * ((value - 2).clamp(0, 1)),
        height: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: paddingHorizontal),
        child: Row(
          children: [
            SizedBox(
              width: value == 3
                  ? (_kSideBarWidth - paddingHorizontal * 2)
                  : (_kFoldedSideBarWidth - paddingHorizontal * 2),
              child: Column(
                children: [
                  const SizedBox(
                    height: 16,
                  ),
                  SizedBox(
                    height: MediaQuery.of(context).padding.top,
                  ),
                  ...List<Widget>.generate(
                    widget.paneItems.length,
                    (index) => _SideNaviWidget(
                      enabled: currentPage == index,
                      entry: widget.paneItems[index],
                      showTitle: value == 3,
                      onTap: () {
                        if (App.isNavigationLocked) {
                          return;
                        }
                        setState(() {
                          currentPage = index;
                        });
                      },
                      key: ValueKey(index),
                    ),
                  ),
                  const Spacer(),
                  ...List<Widget>.generate(
                    widget.paneActions.length,
                    (index) => _PaneActionWidget(
                      entry: widget.paneActions[index],
                      showTitle: value == 3,
                      key: ValueKey(index + widget.paneItems.length),
                    ),
                  ),
                  const SizedBox(
                    height: 16,
                  )
                ],
              ),
            ),
            const Spacer(),
          ],
        ),
      ),
    );
  }
}

class _SideNaviWidget extends StatefulWidget {
  const _SideNaviWidget(
      {required this.enabled,
      required this.entry,
      required this.onTap,
      required this.showTitle,
      super.key});

  final bool enabled;

  final PaneItemEntry entry;

  final VoidCallback onTap;

  final bool showTitle;

  @override
  State<_SideNaviWidget> createState() => _SideNaviWidgetState();
}

class _SideNaviWidgetState extends State<_SideNaviWidget> {
  bool isHovering = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final icon =
        Icon(widget.enabled ? widget.entry.activeIcon : widget.entry.icon);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (details) => setState(() => isHovering = true),
      onExit: (details) => setState(() => isHovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () {
          if (App.isNavigationLocked) {
            return;
          }
          widget.onTap();
        },
        child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            width: double.infinity,
            height: widget.showTitle ? 42 : 34,
            decoration: BoxDecoration(
                color: widget.enabled
                    ? colorScheme.primaryContainer
                    : isHovering
                        ? colorScheme.surfaceContainerHigh
                        : null,
                borderRadius: BorderRadius.circular(16)),
            child: widget.showTitle
                ? Row(
                    children: [
                      icon,
                      const SizedBox(
                        width: 12,
                      ),
                      Expanded(
                        child: Text(widget.entry.label, maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                      )
                    ],
                  )
                : Center(
                    child: icon,
                  )),
      ),
    );
  }
}

class _PaneActionWidget extends StatefulWidget {
  const _PaneActionWidget(
      {required this.entry, required this.showTitle, super.key});

  final PaneActionEntry entry;

  final bool showTitle;

  @override
  State<_PaneActionWidget> createState() => _PaneActionWidgetState();
}

class _PaneActionWidgetState extends State<_PaneActionWidget> {
  bool isHovering = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final icon = Icon(widget.entry.icon);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (details) => setState(() => isHovering = true),
      onExit: (details) => setState(() => isHovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: () {
          if (App.isNavigationLocked) {
            return;
          }
          widget.entry.onTap();
        },
        child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            margin: const EdgeInsets.symmetric(vertical: 4),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            width: double.infinity,
            height: widget.showTitle ? 42 : 34,
            decoration: BoxDecoration(
                color: isHovering ? colorScheme.surfaceContainerHigh : null,
                borderRadius: BorderRadius.circular(16)),
            child: widget.showTitle
                ? Row(
                    children: [
                      icon,
                      const SizedBox(
                        width: 12,
                      ),
                      Expanded(
                        child: Text(widget.entry.label, maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                      )
                    ],
                  )
                : Center(
                    child: icon,
                  )),
      ),
    );
  }
}

class _SingleBottomNaviWidget extends StatefulWidget {
  const _SingleBottomNaviWidget(
      {required this.enabled,
      required this.entry,
      required this.onTap,
      super.key});

  final bool enabled;

  final PaneItemEntry entry;

  final VoidCallback onTap;

  @override
  State<_SingleBottomNaviWidget> createState() =>
      _SingleBottomNaviWidgetState();
}

class _SingleBottomNaviWidgetState extends State<_SingleBottomNaviWidget>
    with SingleTickerProviderStateMixin {
  late AnimationController controller;

  bool isHovering = false;

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant _SingleBottomNaviWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) {
      if (widget.enabled) {
        controller.forward(from: 0);
      } else {
        controller.reverse(from: 1);
      }
    }
  }

  @override
  void initState() {
    super.initState();
    controller = AnimationController(
      value: widget.enabled ? 1 : 0,
      vsync: this,
      duration: _fastAnimationDuration,
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: CurvedAnimation(parent: controller, curve: Curves.ease),
      builder: (context, child) {
        return MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (details) => setState(() => isHovering = true),
          onExit: (details) => setState(() => isHovering = false),
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () {
              if (App.isNavigationLocked) {
                return;
              }
              widget.onTap();
            },
            child: buildContent(),
          ),
        );
      },
    );
  }

  Widget buildContent() {
    final value = controller.value;
    final colorScheme = Theme.of(context).colorScheme;
    final icon =
        Icon(widget.enabled ? widget.entry.activeIcon : widget.entry.icon);
    return Center(
      child: Container(
        width: 64,
        height: 28,
        decoration: BoxDecoration(
          borderRadius: const BorderRadius.all(Radius.circular(32)),
          color: isHovering ? colorScheme.surfaceContainer : Colors.transparent,
        ),
        child: Center(
          child: Container(
            width: 32 + value * 32,
            height: 28,
            decoration: BoxDecoration(
              borderRadius: const BorderRadius.all(Radius.circular(32)),
              color: value != 0
                  ? colorScheme.secondaryContainer
                  : Colors.transparent,
            ),
            child: Center(child: icon),
          ),
        ),
      ),
    );
  }
}

class NaviObserver extends NavigatorObserver implements Listenable {
  var routes = Queue<Route>();

  // Menus and dialogs are overlays, not a change of page. Counting them here
  // hides the main bars and resizes the Navigator while its popup is opening.
  int get pageCount => routes.whereType<PageRoute>().length;

  @override
  void didPop(Route route, Route? previousRoute) {
    routes.removeLast();
    notifyListeners();
  }

  @override
  void didPush(Route route, Route? previousRoute) {
    routes.addLast(route);
    notifyListeners();
  }

  @override
  void didRemove(Route route, Route? previousRoute) {
    routes.remove(route);
    notifyListeners();
  }

  @override
  void didReplace({Route? newRoute, Route? oldRoute}) {
    routes.remove(oldRoute);
    if (newRoute != null) {
      routes.add(newRoute);
    }
    notifyListeners();
  }

  List<VoidCallback> listeners = [];

  @override
  void addListener(VoidCallback listener) {
    listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners.remove(listener);
  }

  void notifyListeners() {
    for (var listener in listeners) {
      listener();
    }
  }
}

class _NaviPopScope extends StatelessWidget {
  const _NaviPopScope(
      {required this.child, this.popGesture = false, required this.action});

  final Widget child;
  final bool popGesture;
  final VoidCallback action;

  static bool panStartAtEdge = false;

  @override
  Widget build(BuildContext context) {
    Widget res = App.isIOS
        ? child
        : PopScope(
            canPop: App.isAndroid ? false : true,
            onPopInvokedWithResult: (didPop, result) {
              if (didPop || App.temporaryDisablePopGesture) {
                return;
              }
              if (App.isNavigationLocked) {
                return;
              }
              action();
            },
            child: child,
          );
    if (popGesture) {
      res = GestureDetector(
          onPanStart: (details) {
            if (details.globalPosition.dx < 64) {
              panStartAtEdge = true;
            }
          },
          onPanEnd: (details) {
            if (details.velocity.pixelsPerSecond.dx < 0 ||
                details.velocity.pixelsPerSecond.dx > 0) {
              if (panStartAtEdge) {
                if (App.isNavigationLocked) {
                  panStartAtEdge = false;
                  return;
                }
                action();
              }
            }
            panStartAtEdge = false;
          },
          child: res);
    }
    return res;
  }
}

class NaviPaddingWidgetController extends StateController {
  NaviPaddingWidgetController();

  bool _withPadding = false;

  void setWithPadding(bool value) {
    _withPadding = value;
    update();
  }
}

class NaviPaddingWidget extends StatelessWidget {
  const NaviPaddingWidget({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return StateBuilder<NaviPaddingWidgetController>(
      builder: (controller) {
        final hidesTopBar =
            StateController.findOrNull<AiMainNavBridge>()?.hidesMainTopBar ??
                false;
        return Padding(
          padding: controller._withPadding
              ? EdgeInsets.only(
                  top: hidesTopBar
                      ? 0
                      : _NaviPaneState._kTopBarHeight + context.padding.top,
                  bottom:
                      _NaviPaneState._kBottomBarHeight + context.padding.bottom,
                )
              : EdgeInsets.zero,
          child: child,
        );
      },
    );
  }
}
