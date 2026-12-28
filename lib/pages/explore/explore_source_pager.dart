/// 探索页最外层的来源分页器：TabController + TabBar + 按 sourceKey 保活的 PageView。
///
/// 页码只是当前有序来源的投影。内容页以 sourceKey 作为 sliver 的直接子 key，
/// 因此顺序/长度变化时 Flutter 能把已挂载 Element（含 keep-alive bucket）移到
/// 新下标；未变身份的 pane/feed/ScrollPosition 不会重新初始化。账号指纹仍由页面
/// 内层 pane 的 key 隔离，移除来源会正常销毁它的整棵子树。
///
/// 内容页沿用 SDK TabBarView 的手势、指示器同步和非相邻页跳转协议，但将 tabPanel
/// Semantics 本身也按 sourceKey 标识。SDK 3.38 的 TabBarView 会先包无 key 的
/// Semantics，再给它下标 key，导致内层局部 key 无法跨父槽保留 State。
/// 内层推荐/榜单/分类继续使用既有 ExploreKeepAliveSwitcher；隐藏页由保活槽关闭
/// tick、焦点、命中和语义，不为保状态增加额外的数据缓存或常驻布局。
///
/// **tick 的判据是真实视口，不是来源下标。** 非相邻跳转会把旧页临时搬到目标页
/// 旁边（与 SDK 同一手法），此刻"来源下标"与"物理槽位"已经不是一回事：拿下标去
/// 比动画值，会把还占着半屏的旧页判成隐藏（加载动画冻住），把已经滑走的中间页判
/// 成可见（后台白烧帧）。所以 tick 只认两份真实数据 —— `PageView` 自己的 `page`
/// 折算出的可见槽位，以及这一页此刻的物理槽位（见 [_PageViewStage]）。
library;

import 'dart:async';
import 'dart:ui' show SemanticsRole;

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// 页签上的一个来源。
///
/// 文案（含「（未登录）」后缀）由页面决定：是否需要该后缀取决于源的
/// `requiresLogin`，那是页面才掌握的语义，分页器不该再判断一次。
class ExploreSourceTabData {
  const ExploreSourceTabData({required this.sourceKey, required this.label});

  final String sourceKey;
  final String label;
}

/// 来源分页器。空来源不进入本组件（由页面显示既有空态）。
class ExploreSourcePager extends StatefulWidget {
  const ExploreSourcePager({
    super.key,
    required this.sources,
    required this.selectedKey,
    required this.onSelected,
    required this.itemBuilder,
    this.onNeighborVisible,
    this.onManageSources,
    this.topGap = 0,
  }) : assert(sources.length > 0, '没有可用来源时由页面显示空态，不构建分页器');

  /// 有序来源（已按用户配置排序并过滤掉不可见/停用的源）。
  final List<ExploreSourceTabData> sources;

  /// 权威选中来源。找不到时退回首个来源（页面每次 build 前已保证它有效）。
  final String selectedKey;

  /// 统一的来源选择入口：点页签与横滑都只走这里。
  final ValueChanged<String> onSelected;

  /// 每个来源的内容构造器。**只有被访问过的来源才会真正构建内容**：
  /// 未访问的源由页面返回空盒子，因此"首屏只请求一个源"这条不靠本组件保证，
  /// 而是靠页面不把它加进已访问集合。
  final Widget Function(BuildContext context, String sourceKey) itemBuilder;

  /// 「邻页已经开始滑进视口」的提示（**不是选择**，只用于把该页实体化）。
  ///
  /// 为什么需要它：横滑时 `PageView` 会真的把邻页滑进视口，而邻页的内容若还是
  /// 空盒子，用户会看到一整页空白滑进来 —— 比"晚一帧出内容"严重得多。所以在拖动
  /// **刚开始**（位移超过 2%）就通知页面把邻页建出来；页面只把它加进「已访问」
  /// 集合，**不改选中源**，因此取消拖动不需要回滚任何状态。
  ///
  /// 代价是"拖了又取消"会多一次请求。接受这个代价：它只在用户真的横向拖动时发生，
  /// 且结果留在保活 pane 里，下次进入该源直接可用（不会重复请求）。
  final ValueChanged<String>? onNeighborVisible;

  /// 页签与内容区之间的安全区留白（由页面按状态栏实测给出）。
  final double topGap;

  /// 页签条末尾「排序来源」入口的点击回调。
  ///
  /// 传 null 表示不显示该入口（分页器因此退回"页签数 == 来源数"的纯形态，
  /// 与加这个入口之前完全一致）。
  ///
  /// ⚠️ 这个入口**不是**一个来源：它会占一个 `TabController` 下标（`TabBar` 的
  /// 硬约束），但对内容区只是一页占位。语义是**排序 + 显隐**，不承担「添加源」。
  final VoidCallback? onManageSources;

  @override
  State<ExploreSourcePager> createState() => _ExploreSourcePagerState();
}

class _ExploreSourcePagerState extends State<ExploreSourcePager>
    // 必须用多 ticker 版本：顺序/长度/动画时长变化时会重建 TabController（每把都
    // 带一个 AnimationController），SingleTickerProviderStateMixin 第二次就断言失败。
    with
        TickerProviderStateMixin {
  TabController? _controller;
  Animation<double>? _position;

  /// 当前 controller 的动画时长。系统开了「移除动画」时是 `Duration.zero`，
  /// 此时点页签直接跳到目标页、不做 300ms 横移（与内层 Switcher 的
  /// `MediaQuery.disableAnimationsOf` 分支保持一致的无障碍行为）。
  Duration _animationDuration = kTabScrollDuration;

  /// 顺序签名。它一变就换 controller（见文件头约束 2）。
  late String _signature;

  /// 最近一次已经报给页面的来源，只用于去重。
  ///
  /// `TabController` 换一次页会通知两次（动画开始、动画结束），而页面回写
  /// `selectedKey` 要等下一帧；少了这道去重，点一下会报两遍同一个源。
  String? _reportedSelection;

  /// 已经通知过"要实体化"的邻页，只用于去重：位置动画每帧都会回调。
  final _notifiedNeighbors = <String>{};

  TabController get _tabController => _controller!;
  Animation<double> get _positionAnimation => _position!;

  static String _signatureOf(List<ExploreSourceTabData> sources) =>
      sources.map((source) => source.sourceKey).join('|');

  int get _selectedIndex {
    final index = widget.sources
        .indexWhere((source) => source.sourceKey == widget.selectedKey);
    return index < 0 ? 0 : index;
  }

  /// 是否显示页签条末尾的「排序来源」入口。
  bool get _hasManagerTab => widget.onManageSources != null;

  /// `TabBar` 的页签数量 = 来源数 +（有入口时）1。
  ///
  /// 入口必须占一个下标，否则没法让它跟着 `TabBar` 的滚动内容一起排（`TabBar`
  /// 硬断言 `tabs.length == controller.length`）。代价是内容区多一页占位。
  int get _tabCount => widget.sources.length + (_hasManagerTab ? 1 : 0);

  /// 某个下标是不是「排序来源」入口（而不是真实来源）。
  bool _isManagerIndex(int index) =>
      _hasManagerTab && index == widget.sources.length;

  @override
  void initState() {
    super.initState();
    _signature = _signatureOf(widget.sources);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 动画时长依赖 `MediaQuery`，而 `initState` 里读不到它
    // （`dependOnInheritedWidget` 在 initState 里被禁止），所以 controller 的创建
    // 放在这里 —— 它总在首次 build 之前跑，`build` 里因此始终拿得到 controller。
    final duration = (MediaQuery.maybeDisableAnimationsOf(context) ?? false)
        ? Duration.zero
        : kTabScrollDuration;
    if (_controller == null) {
      _animationDuration = duration;
      _controller = _createController();
    } else if (duration != _animationDuration) {
      _animationDuration = duration;
      _replaceController();
    }
  }

  TabController _createController() {
    final controller = TabController(
      // ⚠️ 不是 `sources.length`：「排序来源」入口也是 `TabBar` 里的一个 tab
      // （要它跟着横向滚动，就只能占一个下标），所以内容区也多一页占位。
      // `_tabCount` 把这条规则收在一处，build 与这里不会各算一遍。
      length: _tabCount,
      initialIndex: _selectedIndex,
      animationDuration: _animationDuration,
      vsync: this,
    )..addListener(_handleControllerChanged);
    _position = controller.animation!..addListener(_handlePositionTick);
    return controller;
  }

  @override
  void didUpdateWidget(covariant ExploreSourcePager oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedKey != oldWidget.selectedKey) {
      // 页面采纳了（或另选了）别的源：清掉去重记录，下一次变化照常上报。
      _reportedSelection = null;
    }
    final signature = _signatureOf(widget.sources);
    if (signature != _signature) {
      _signature = signature;
      _replaceController();
      return;
    }
    _syncIndexToSelection();
  }

  @override
  void dispose() {
    _position?.removeListener(_handlePositionTick);
    _position = null;
    _controller?.removeListener(_handleControllerChanged);
    _controller?.dispose();
    _controller = null;
    super.dispose();
  }

  /// 换一把 controller 并立刻释放旧对象。
  ///
  /// 三处调用：顺序/长度变化、动画时长变化、外部改选择。每次都以当前选择为
  /// `initialIndex`，因此换完之后下标必然与 `selectedKey` 一致。
  ///
  /// 内容宿主在 didUpdateWidget 里接收新 controller 后直接投影到新下标；
  /// sliver 依来源 key 搬移 Element，已加载内容不会因重排丢失。
  void _replaceController() {
    final old = _controller;
    _position?.removeListener(_handlePositionTick);
    _position = null;
    _reportedSelection = null;
    _notifiedNeighbors.clear();
    _controller = _createController();
    old?.removeListener(_handleControllerChanged);
    old?.dispose();
  }

  /// 把权威选择投影到 controller 下标。
  ///
  /// 外部选择以新 controller 的初始页投影；点页签/横滑时内容宿主已同步
  /// controller，下标相等便直接返回，不打断正在进行的过渡。
  void _syncIndexToSelection() {
    if (_tabController.index == _selectedIndex) return;
    _replaceController();
  }

  /// controller 下标变化 = 横滑落到了新页，或页签动画开始。
  ///
  /// 只在**真的换了来源**时回调：`TabController` 在动画开始/结束、以及拖动中
  /// 跨过多页时都会 `notifyListeners`，其中多数通知的 `index` 与当前选择相同。
  ///
  /// 拖动期间沿用 SDK 的下标/offset 协调；跨过半页不提交选择，
  /// 松手后才落到 page.round()。跨越整页时仍遵守 SDK 的范围保护。
  void _handleControllerChanged() {
    if (!mounted) return;
    final sources = widget.sources;
    final index = _tabController.index;
    if (index < 0 || index >= sources.length) return;
    final sourceKey = sources[index].sourceKey;
    if (sourceKey == widget.selectedKey) return;
    if (_reportedSelection == sourceKey) return;
    _reportedSelection = sourceKey;
    widget.onSelected(sourceKey);
  }

  /// 位置动画每帧回调：判断"邻页是不是已经开始滑进来了"。
  ///
  /// 用 2% 的阈值（约几个像素）而不是 50%：等过半才实体化，用户会先看到半屏空白。
  /// 通知一律推迟到帧后执行，避免内容宿主构建期同步页码时直接 setState。
  void _handlePositionTick() {
    final onNeighborVisible = widget.onNeighborVisible;
    if (onNeighborVisible == null) return;
    final sources = widget.sources;
    if (sources.length < 2) return;
    // 点页签驱动的动画（`indexIsChanging`）**不通知**：那条路上 `TabBar.onTap` 与
    // controller 监听器已经把选择报给页面，目标页自己就会建出来；再按"邻页"去
    // 实体化，会在一次跳页里白拉一个中间源。非相邻跳转只让旧页与目标页过渡；
    // 只有手势拖动（indexIsChanging == false）才需要提前实体化。
    if (_tabController.indexIsChanging) return;
    final delta = _positionAnimation.value - _selectedIndex.toDouble();
    if (delta.abs() < 0.02) {
      // 回到选中页（松手回弹、或动画归位）：清空去重记录，让下一次拖动仍能通知。
      _notifiedNeighbors.clear();
      return;
    }
    final neighbor = _selectedIndex + (delta > 0 ? 1 : -1);
    if (neighbor < 0 || neighbor >= sources.length) return;
    final sourceKey = sources[neighbor].sourceKey;
    if (!_notifiedNeighbors.add(sourceKey)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) onNeighborVisible(sourceKey);
    });
  }

  /// 「排序来源」入口是否是页签条的第一个（也是唯一一个）附加项。
  ///
  /// ## 为什么它被算进 `TabController.length`
  ///
  /// 用户要的是这个入口**排在所有来源之后、跟着页签一起横向滚动**（同 venera
  /// 分类页的「+ 添加」）。`TabBar` 有一条硬断言 `tabs.length ==
  /// controller.length`，想让一个"不是来源"的东西混进那排滚动内容里，就只能
  /// 让它占一个下标。于是：
  ///
  /// * `PageView` 多一页（[SourceManagerPlaceholder]，内容为空）；
  /// * 点它时先把 controller 弹回真实选中项，再打开管理页 —— 不清账的话用户
  ///   返回后会停在那一页空白上。
  ///
  /// 另一条路是自绘页签条（venera 的做法），但那要重做指示器的坐标与手势同步，
  /// 项目里已有 9 条 `explore_source_pager_test` 守着这些行为，收益不抵风险。
  ///
  /// ## 为什么能做到「跟着横向滚动」
  ///
  /// 入口是 `TabBar` 的最后一个 `Tab`（内容是 `Icons.sort`），所以它和其他页签
  /// 处在**同一条滚动内容**里 —— 页签多了往回滑，入口就自然跟到最右。它不是
  /// 钉在屏幕右沿的浮层。

  @override
  Widget build(BuildContext context) {
    final sources = widget.sources;
    final activeIndex = _selectedIndex;
    return Column(children: [
      Padding(
        padding: EdgeInsets.only(top: widget.topGap),
        child: TabBar(
          controller: _tabController,
          isScrollable: true,
          tabAlignment: TabAlignment.start,
          // 指示器"滑过去"而不是跳过去：用户要求与收藏页分组页签条同一观感
          // （那边是 1200ms / easeOutExpo 的 `AnimatedPositioned`）。`TabBar`
          // 自带这条能力，不必自绘 —— 时长仍由 controller 的动画驱动。
          indicatorAnimation: TabIndicatorAnimation.elastic,
          indicatorSize: TabBarIndicatorSize.label,
          // 点页签时 `TabBar` 自己先 `animateTo(index)`，controller 监听器已经把
          // 这次选择报出去了（并记进 [_reportedSelection]）；这里补一次去重，
          // 保证"点一下 = 一次选择回调"。
          onTap: (index) {
            if (_isManagerIndex(index)) {
              // 入口不是页面：先把 controller 弹回真实选中项（否则 `PageView`
              // 会停在末尾那页空白上），再打开管理页。
              if (_tabController.index != activeIndex) {
                _tabController.animateTo(activeIndex);
              }
              widget.onManageSources?.call();
              return;
            }
            if (index < 0 || index >= sources.length) return;
            final sourceKey = sources[index].sourceKey;
            if (sourceKey == widget.selectedKey) return;
            if (_reportedSelection == sourceKey) return;
            _reportedSelection = sourceKey;
            widget.onSelected(sourceKey);
          },
          tabs: [
            for (final source in sources) Tab(height: 42, text: source.label),
            if (_hasManagerTab)
              // 语义是**排序 + 显隐**，不承担「添加源」（源靠导入 .js 安装），
              // 所以用 `Icons.sort` 而不是 `Icons.add`。
              const Tab(
                height: 42,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 8),
                  child: Icon(Icons.sort, size: 20),
                ),
              ),
          ],
        ),
      ),
      Expanded(
        child: _SourcePageView(
          controller: _tabController,
          children: [
            for (var index = 0; index < sources.length; index++)
              _buildSlot(context, sources[index], index == activeIndex),
            // 入口那一页的占位。正常看不到（点入口会立刻弹回），只在横滑掠过
            // 或动画途中出现半帧；放一句提示而不是纯空白，避免"页面坏了"的错觉。
            if (_hasManagerTab) const SourceManagerPlaceholder(),
          ],
        ),
      ),
    ]);
  }

  /// 只造"来源身份 + 选中与否"两件事实，**不把来源下标交给槽位**。
  ///
  /// 非相邻跳转期间物理槽位会临时错位；槽位若自己按来源下标判可见，就会把还在
  /// 屏幕上的旧页停掉。可见性统一由 [_SourcePageView] 按真实 `PageView` 页算完再
  /// 下发（见 [_PageViewStage]）。
  Widget _buildSlot(
    BuildContext context,
    ExploreSourceTabData source,
    bool active,
  ) {
    return _SourcePageSlot(
      // 槽位 key 只由 `sourceKey` 决定：换账号不销毁保活壳（滚动位置与 keep-alive
      // 句柄都留着），账号指纹交给页面挂在内层 pane 上。
      key: ValueKey<String>(source.sourceKey),
      sourceKey: source.sourceKey,
      active: active,
      // 未访问的源由页面返回空盒子：这里照常包一层保活壳，但内容为空，
      // 因此不会触发任何加载。
      child: widget.itemBuilder(context, source.sourceKey),
    );
  }
}

/// 「排序来源」入口在页签条上的文案与语义：**排序 + 显隐**，不是「添加源」。
///
/// 源只能靠导入 `.js` / 声明式定义安装，这个入口只调整顺序与可见性，所以图标
/// 用 `Icons.sort` —— `Icons.add` 会让人以为点一下能装一个新源。
///
/// 放在库级常量而不是内联：测试要按它找入口（文案改了测试就该跟着改）。
const String exploreSourceManagerTooltip = '排序来源';

/// 「排序来源」入口那一页的占位内容。
///
/// 正常情况下用户看不到它：点入口会立刻把 controller 弹回真实选中项。只有
/// 快速横滑掠过时会出现半帧，所以给一句提示而不是留一片纯空白 —— 后者会被
/// 当成"这一页坏了"。
class SourceManagerPlaceholder extends StatelessWidget {
  const SourceManagerPlaceholder({super.key});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.sort,
              size: 40,
              color: Theme.of(context).colorScheme.outline,
            ),
            const SizedBox(height: 12),
            Text(
              '来源的顺序与显隐在上方的排序入口里调整',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 保留 SDK TabBarView 的滚动协调，但让 tabPanel 的直接 key 跟随来源身份。
/// PageView 的 SliverChildListDelegate.findIndexByKey 会据此搬移所有已访页，
/// 包括重排后暂不在视口/缓存范围内的页；不依赖 GlobalKey 跨懒槽的同帧重挂。
class _SourcePageView extends StatefulWidget {
  const _SourcePageView({required this.controller, required this.children});

  final TabController controller;
  final List<Widget> children;

  @override
  State<_SourcePageView> createState() => _SourcePageViewState();
}

class _SourcePageViewState extends State<_SourcePageView> {
  late final PageController _pages;

  /// 物理顺序下的页（**未包装**的槽位本身）。
  ///
  /// 平时与来源顺序一致；只有非相邻跳转期间会临时交换，与 SDK 的
  /// `_warpToNonAdjacentTab` 同一手法。`tabPanel` 的 Semantics 包装与可见性判定
  /// 都在 [build] 里按这份顺序现算，交换时不会把包装和内容拆散。
  late List<Widget> _children;

  /// 此刻真正与视口相交的**物理槽位**（不是来源下标）。
  late Set<int> _onstageSlots;

  late int _currentIndex;
  int _warpUnderway = 0;
  int _scrollUnderway = 0;
  int _generation = 0;

  /// 上一轮的帧末补算是否已经排过队，避免重复调度。
  bool _onstageRefreshScheduled = false;

  TabController get _controller => widget.controller;

  /// 按视口真实位置算"哪几格还在屏幕上"。
  ///
  /// `PageView` 的 `page` 就是"视口停在第几格"（像素折算、已按可滚动范围收敛），
  /// 它的含义是**物理槽位**，与来源下标无关；`|page - slot| < 1` 正好等价于该格
  /// 有一部分落在视口里（相邻两格各占一半时是 0.5/1.5）。临时错位期间它仍然是
  /// 屏上事实 —— 而这正是按来源下标判可见时丢掉的东西。
  Set<int> _computeOnstageSlots() {
    if (!_pages.hasClients) return <int>{_currentIndex};
    final page = _pages.page;
    if (page == null) return <int>{_currentIndex};
    final slots = <int>{};
    for (var slot = 0; slot < _children.length; slot++) {
      if ((page - slot).abs() < 1) slots.add(slot);
    }
    return slots;
  }

  /// 把父层新造的槽位按 key 套回**当前物理顺序**。
  ///
  /// 交换期间父层仍按来源顺序给出槽位，直接赋值会把临时交换冲掉；按 key 逐个替换
  /// 既保住顺序，又能吃到父层刚更新的 `active`（选中态一提交就得生效）。
  List<Widget> _syncedWith(List<Widget> incoming) {
    if (_children.length != incoming.length) return List<Widget>.of(incoming);
    final byKey = <Key, Widget>{};
    for (final child in incoming) {
      final key = child.key;
      if (key == null) return List<Widget>.of(incoming);
      byKey[key] = child;
    }
    if (byKey.length != incoming.length) return List<Widget>.of(incoming);
    final synced = <Widget>[];
    for (final child in _children) {
      final updated = byKey[child.key];
      if (updated == null) return List<Widget>.of(incoming);
      synced.add(updated);
    }
    return synced;
  }

  /// 重算可见槽位；结论真的变了才安排一次重建。
  ///
  /// 本方法是 `PageController` 的通知监听：`ScrollPosition.setPixels` /
  /// `applyContentDimensions` 都会同步回调到栈内，而它们可能正发生在 build、布局或
  /// 绘制期间。此时直接 `setState` 会在同一帧里改滚动位置，debug 下会抛
  /// "A scrollable's position should not change during build/layout/paint" 或造成
  /// 帧内跳变。因此**一律**推迟到帧末，不在回调栈内标脏。
  ///
  /// 推迟的只是"要不要重建"这个信号：重建时 [build] 会按当时的 `page` 现算，
  /// 所以推迟一帧不会让结论过期，也不会在 warp 期间冻住 tick。
  ///
  /// 滚动监听每像素都会回调，但可见集合只在跨过页边界时变化；配合
  /// [_onstageRefreshScheduled] 去重，同一帧内最多挂一个回调。
  void _refreshOnstage() {
    if (!mounted) return;
    if (setEquals(_computeOnstageSlots(), _onstageSlots)) return;
    // 已经排过就不再叠加：多个滚动通知在同一帧内到达时只保留一个回调。
    if (_onstageRefreshScheduled) return;
    _onstageRefreshScheduled = true;
    // 记下身份：换 controller（重排/换源）会让本轮结论作废，迟到的回调不能把
    // 旧视图的可见集合写进新视图。
    final generation = _generation;
    final pages = _pages;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _onstageRefreshScheduled = false;
      if (!mounted || generation != _generation || !identical(pages, _pages)) {
        return;
      }
      // 在这里**重新**取一次结论，而不是用排队时捕获的旧值：排队到帧末之间
      // 滚动可能又走了几像素（warp 动画期间每帧都在变），应用旧值会让 tick
      // 的开关落后于真实视口。
      final latest = _computeOnstageSlots();
      if (setEquals(latest, _onstageSlots)) return;
      setState(() => _onstageSlots = latest);
    });
  }

  @override
  void initState() {
    super.initState();
    _currentIndex = _controller.index;
    _pages = PageController(initialPage: _currentIndex);
    _children = List<Widget>.of(widget.children);
    _onstageSlots = <int>{_currentIndex};
    _pages.addListener(_refreshOnstage);
    _controller.animation!.addListener(_handleTabAnimation);
    // 首帧之前还没有内容尺寸，`page` 读不到；帧末补算一次，别让初始假设留着。
    // 这里直接应用结论而**不再**走 `_refreshOnstage`：后者本身就以帧末回调收尾，
    // 在帧末回调里再调它等于把补算无限往后推一帧。
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final slots = _computeOnstageSlots();
      if (setEquals(slots, _onstageSlots)) return;
      setState(() => _onstageSlots = slots);
    });
  }

  @override
  void didUpdateWidget(covariant _SourcePageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_controller != oldWidget.controller) {
      // 父层已释放旧 TabController，其 animation 此时可能已是 null。
      oldWidget.controller.animation?.removeListener(_handleTabAnimation);
      _generation++;
      _warpUnderway = 0;
      _controller.animation!.addListener(_handleTabAnimation);
      _currentIndex = _controller.index;
      // 换了 controller：物理顺序回到父层给的新顺序，可见性以新初始页为准。
      _children = List<Widget>.of(widget.children);
      _onstageSlots = <int>{_currentIndex};
      _jumpTo(_currentIndex);
    } else {
      // 同一把 controller：顺序可能正处于临时交换中，按 key 套回当前物理顺序。
      _children = _syncedWith(widget.children);
    }
  }

  @override
  void dispose() {
    _generation++;
    _controller.animation?.removeListener(_handleTabAnimation);
    _pages.dispose();
    super.dispose();
  }

  void _jumpTo(int index) {
    if (!_pages.hasClients) return;
    _warpUnderway++;
    try {
      _pages.jumpToPage(index);
    } finally {
      _warpUnderway--;
    }
  }

  void _handleTabAnimation() {
    if (_scrollUnderway > 0 || !_controller.indexIsChanging) return;
    if (_currentIndex == _controller.index) return;
    _currentIndex = _controller.index;
    unawaited(_warpToSelection());
  }

  Future<void> _warpToSelection() async {
    if (!_pages.hasClients || _pages.page == _currentIndex.toDouble()) return;
    final generation = _generation;
    final target = _currentIndex;
    final previous = _controller.previousIndex;
    final duration = _controller.animationDuration;
    if ((target - previous).abs() > 1) {
      // 与 SDK 一样，非相邻跳转只让旧页和目标页过渡；不遍历/加载中间来源。
      // 交换发生在此刻的**物理顺序**里（`_children` 已经处于真实槽位顺序），
      // 于是旧页被搬到目标页旁边，中间页原地不动、也永远不会被建出来。
      final adjacent = target > previous ? target - 1 : target + 1;
      setState(() {
        _children = List<Widget>.of(_children);
        final outgoing = _children[previous];
        _children[previous] = _children[adjacent];
        _children[adjacent] = outgoing;
        // 这里**不**算可见性：此刻视口还没跳到 `adjacent`，算出来的是交换前的
        // 旧结论。`build` 会按跳页后的真实坐标现算（见 [_computeOnstageSlots]）。
      });
      _jumpTo(adjacent);
    }
    _warpUnderway++;
    try {
      if (duration == Duration.zero) {
        _pages.jumpToPage(target);
      } else {
        await _pages.animateToPage(target,
            duration: duration, curve: Curves.ease);
      }
    } finally {
      // 结构更新会换 controller 并取消旧滚动；迟到的动画不能恢复旧页序。
      if (mounted && generation == _generation) {
        _warpUnderway--;
        setState(() {
          // 过渡结束、视口已在目标页：顺序还原成来源顺序（父层新槽位已带新
          // `active`），可见性随之收敛到目标页。
          _children = List<Widget>.of(widget.children);
        });
      }
    }
  }

  bool _handleScroll(ScrollNotification notification) {
    if (notification.depth != 0 || _warpUnderway > 0 || _scrollUnderway > 0) {
      return false;
    }
    final page = _pages.page!;
    _scrollUnderway++;
    try {
      if (notification is ScrollUpdateNotification &&
          !_controller.indexIsChanging) {
        if ((page - _controller.index).abs() > 1) {
          _controller.index = page.round();
          _currentIndex = _controller.index;
        }
        _controller.offset =
            (page - _controller.index).clamp(-1.0, 1.0).toDouble();
      } else if (notification is ScrollEndNotification) {
        _controller.index = page.round();
        _currentIndex = _controller.index;
        if (!_controller.indexIsChanging) {
          _controller.offset =
              (page - _controller.index).clamp(-1.0, 1.0).toDouble();
        }
      }
    } finally {
      _scrollUnderway--;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    // 每次 build 现算一次：位置变化可能来自滚动（已由 `_refreshOnstage` 安排在
    // 帧末重建），也可能来自本轮刚做完的临时交换/还原。两种都落在 `build` 之前，
    // 因此这里读到的 `page` 与 `_children` 是同一时刻的真实状态。
    //
    // 这里直接写字段而**不**调 `setState`：build 期间标脏是非法操作；而本字段只被
    // 本方法读来算 [onstageSourceKeys]，同一帧内保持一致即可，无需触发重建。
    final onstageSlots = _computeOnstageSlots();
    _onstageSlots = onstageSlots;
    final onstageKeys = <String>{
      for (final slot in onstageSlots)
        if (slot >= 0 && slot < _children.length)
          (_children[slot] as _SourcePageSlot).sourceKey,
    };
    return NotificationListener<ScrollNotification>(
      onNotification: _handleScroll,
      child: _PageViewStage(
        onstageSourceKeys: onstageKeys,
        child: PageView(
          controller: _pages,
          physics:
              const PageScrollPhysics().applyTo(const ClampingScrollPhysics()),
          children: [
            for (final child in _children)
              Semantics(
                // tabPanel 的 key 跟随来源身份（槽位的 key 就是 `sourceKey`），
                // PageView 的 findIndexByKey 据此搬移已访页、跨槽保住 State。
                key: ValueKey(child.key),
                role: SemanticsRole.tabPanel,
                child: child,
              ),
          ],
        ),
      ),
    );
  }
}

/// 把"此刻哪几页真的在屏幕里"按**页身份**下发给各槽位。
///
/// 为什么不按来源下标判：非相邻跳转会把旧页临时搬到目标页旁边，下标与物理位置
/// 已经错开（见 [_SourcePageViewState._computeOnstageSlots]）。这里只传事实，
/// 判定权不收回到上层 —— 槽位仍是唯一知道自己该不该开 tick 的地方。
class _PageViewStage extends InheritedWidget {
  const _PageViewStage({required this.onstageSourceKeys, required super.child});

  /// 视图里看得见的页（用 `sourceKey` 说话，它才是页的身份）。
  final Set<String> onstageSourceKeys;

  static Set<String>? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<_PageViewStage>()
      ?.onstageSourceKeys;

  @override
  bool updateShouldNotify(_PageViewStage oldWidget) =>
      !setEquals(onstageSourceKeys, oldWidget.onstageSourceKeys);
}

/// 单个来源页的保活与"隐藏即停摆"边界。
///
/// 保活：`wantKeepAlive` 恒为 true，滑出视口后 element 与 State 都留在树上
/// （PageView 只把 render object 挪进 keep-alive bucket），回切既不重新 init、
/// 也不重新请求，滚动位置随 `ScrollPosition` 一起保留。
///
/// 隐藏：bucket 里的页已经不参与布局/绘制/命中/语义，这里再补上 tick、焦点、
/// 语义、命中四道闸。其中**命中/焦点/语义只跟着"选择"走**：横滑过渡期间邻页是
/// 可见的，但它还不是选择，此时不应响应点击、抢焦点或进入读屏顺序。**tick 例外**
/// —— 它跟着"是否还在视口里"走：过渡期邻页正在被看到，把它的加载动画冻住会直接
/// 表现为"转圈卡住"，那是可见的倒退。
///
/// "是否还在视口里"由 [_PageViewStage] 按真实位置下发（非相邻跳转期间物理槽位会
/// 临时错位，按下标算必然算错），本组件只做"收到事实 → 开/关 tick"这一件事。
class _SourcePageSlot extends StatefulWidget {
  const _SourcePageSlot({
    super.key,
    required this.sourceKey,
    required this.active,
    required this.child,
  });

  /// 该页的稳定身份（等于页在 PageView 里的 key）。
  ///
  /// 用它而不是下标来认"哪一页在屏幕上"：非相邻跳转会把页临时搬到别的槽位，
  /// 下标会变，身份不会。
  final String sourceKey;

  /// 该页是否为当前选择。
  final bool active;

  final Widget child;

  @override
  State<_SourcePageSlot> createState() => _SourcePageSlotState();
}

class _SourcePageSlotState extends State<_SourcePageSlot>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    // 必须调用：注册/维持 keep-alive 句柄；返回值是占位 widget，要丢弃。
    super.build(context);
    // 依赖私有 InheritedWidget：可见页集合一变，只有真正相关的那几个槽位被标脏。
    // 取不到时（理论上不会发生）退回"只认选中页"，宁可少 tick 也不白烧帧。
    final onstage =
        _PageViewStage.maybeOf(context)?.contains(widget.sourceKey) ??
            widget.active;
    final active = widget.active;
    return TickerMode(
      // tick 跟着"是否还在视口里"走：过渡期邻页正在被看到，把它的加载动画冻住
      // 会直接表现为"转圈卡住"，那是可见的倒退。
      enabled: active || onstage,
      // 其余三闸跟着**选择**走：过渡期邻页虽然可见，但还没被选中，
      // 此时不应响应点击、抢焦点或进入读屏顺序。
      child: ExcludeFocus(
        excluding: !active,
        child: ExcludeSemantics(
          excluding: !active,
          child: IgnorePointer(ignoring: !active, child: widget.child),
        ),
      ),
    );
  }
}
