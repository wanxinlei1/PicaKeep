import 'dart:math' as math;

import 'package:flutter/material.dart';

// ─────────────────────────────── 公开数据 ───────────────────────────────

/// 分组条里的一项：一个组的**稳定 id** + 显示名。
///
/// 只描述显示所需的两样东西，不认识任何数据层类型：调用方把组快照映射成它，
/// 于是本组件在没有数据库、没有组服务的环境里也能单独测量与预览。
@immutable
class GroupTabBarItem {
  const GroupTabBarItem({required this.id, required this.label});

  /// 稳定身份。**选择与高亮一律以它为准**，不是下标、也不是名字。
  ///
  /// 收藏页的组可以增删、可以排序、也可以改名（`favorite_group_tab_strip.dart`
  /// 开头记着这条教训）：下标会在组增删时漂移一帧，名字允许重复、允许改。
  final String id;

  /// 用户可见的组名。
  final String label;
}

/// 分组条的两种状态。
enum GroupTabBarMode {
  /// 常规态：页签表示「当前分组」，点击 = 切换当前分组。
  browse,

  /// 选目标态：页签表示「可以放到哪个分组」，点击 = 把该组当目标。
  ///
  /// 还没选目标时该状态会跑一个永续呼吸动画，见 [GroupTabBar] 的「永续动画」。
  pick,
}

/// 页签高度（与探索页来源页签的 `Tab(height: 42)` 一致）。
const double kGroupTabBarHeight = 42;

/// 页签条左右边距。组间距为 0：间距感来自每枚页签自身的 16 内边距。
const double kGroupTabBarHorizontalPadding = 16;

/// 页签文字的左右内边距（单侧）。页签宽 = 文字宽 + 2 × 它。
const double kGroupTabLabelPadding = 16;

/// 呼吸动画单程时长（描边由下界升到上界，或反之）。往返 = 2 × 它 = 2600ms。
const Duration kGroupTabBarBreathHalfPeriod = Duration(milliseconds: 1300);

/// 呼吸描边不透明度的下界 / 上界。
const double kGroupTabBarBreathMinAlpha = 0.25;
const double kGroupTabBarBreathMaxAlpha = 0.60;

/// 原分组（`originId`）那条半亮指示条的不透明度。
const double kGroupTabBarOriginIndicatorAlpha = 0.45;

// ─────────────────────────────── 私有几何 ───────────────────────────────

/// 呼吸框在页签内左右各缩进多少。
///
/// 页签紧挨着排（组间距 0），每枚页签都画框时两框会粘成一片；各缩 2 之后
/// 相邻两框之间有 4 的净空，仍看得出是两组。
const double _kFrameInsetH = 2;

/// 呼吸框的上下留白：框高 = 文字高 + 2 × 它。
const double _kFramePadV = 5;

/// 呼吸框描边宽度。描边由 `DecoratedBox` 画，不参与布局，不撑大框。
const double _kFrameBorderWidth = 1.4;

/// 指示条高度（M3 页签下划线口径）。
const double _kIndicatorHeight = 3;

/// 文字宽的安全余量（0.5dp）。
///
/// 文字区只要比排版宽度小零点几像素就会**断行**——「默认」曾被拆成两行。
/// `TextPainter.width` 是精确值，因此给它 0.5 余量；指示条宽度用的正是这个
/// 含余量的「文字宽」，所以条与文字左右边缘仍然对齐。
const double _kTextWidthSlack = 0.5;

/// 已选目标后、**没有**指示条的那些组的框不透明度（= 呼吸下界，安静下来）。
const double _kIdleFrameAlpha = kGroupTabBarBreathMinAlpha;

/// 无障碍降级（系统关闭动画）时相位定格在的取值。
///
/// 取 0.5（而不是 0 / 1）：相位映射是 `0.5 − 0.5·cos(π·phase)`，0.5 处正好落到
/// 呼吸区间中点 `(0.25 + 0.60) / 2 = 0.425`，读起来是"框在那里、没在动"；
/// 取两端会跳到最淡，像根本没画框。
const double _kBreathRestPhase = 0.5;

// ─────────────────────────────── 宽度唯一真相 ───────────────────────────────
//
// 见 _GroupTabBarState._tabWidthOf：页签宽 = 文字宽（含 0.5 余量）+ 左右各 16。
// 指示条宽与呼吸框宽都由它反推（_indicatorWidthOf / _frameWidthOf），因此全组件
// 只有一处"页签有多宽"的出处——这是两态 Δx / Δw 恒为 0 的前提。

// ─────────────────────────────── 组件 ───────────────────────────────

/// 分组页签条：**常规切换**与**就地选目标**两种状态共用同一套布局。
///
/// 面向三处场景共用（本轮只产出组件，接线留待后续任务）：
/// 1. 收藏面板（`platform_favorite_panel.dart`）里的分组切换；
/// 2. 本地收藏对话框里的分组切换；
/// 3. 多选「移动 / 复制」时就地选目标——不再弹 move-picker / copy-picker 浮层。
///
/// ## 两种状态
///
/// - [GroupTabBarMode.browse]：页签 = 当前分组，点一个就切过去；
/// - [GroupTabBarMode.pick]：页签 = 可以放到哪个分组。还没选目标时每枚页签的
///   描边会**呼吸**（提示"这里都能点"）；一旦选定目标立即**全部停止**。
///
/// ## 为什么选目标态不能用 SDK `TabBar`（已实测，别再试）
///
/// `TabBar` 会把子 widget 包进它自己的 `Tab` 并**消化点击**——它只切自己的
/// `TabController`，外部的选目标回调**收不到**。而选目标态的核心交互恰恰是
/// "点页签 → 把组 id 交给上层"，所以它必须走横向 `ListView` + `GestureDetector`。
///
/// ## 常规态同样不用 `TabBar` 的原因
///
/// 用 `TabBar` 也能跑，但会把"宽度唯一真相"拆成两条路径：`TabBar` 按
/// `labelPadding` 自己算一份页签宽，我们按文字宽算另一份，亚像素级差异就足以让
/// 两态对不齐；它还额外带来 `indicatorWeight` 撑出的高度、M3 底部分隔线、自带的
/// 下划线指示器（与我们的指示条叠成双线），每一项都要单独抵消。本组件的判据是
/// "两态 Δx / Δw 恒为 0"，最稳的做法是让两态共用**同一条**布局代码，而不是让两
/// 套实现去对齐。
///
/// > 若将来确实要把常规态换回 `TabBar`：必须同时给
/// > `labelPadding: EdgeInsets.zero` 与
/// > `padding: EdgeInsets.symmetric(horizontal: 16)`，页签宽仍由本组件的
/// > `_tabWidthOf` 给出（外层 `SizedBox`），并显式关掉自带指示器与分隔线
/// > （`indicator: const BoxDecoration()`、`dividerHeight: 0`），否则两态宽度与
/// > 边距立刻不一致。
///
/// ## 宽度唯一真相
///
/// 页签宽**只**由 `_tabWidthOf(TextStyle?, String, TextScaler)` 算出
/// （= 文字宽 + 0.5 余量 + 左右各 [kGroupTabLabelPadding]）；指示条宽与呼吸框宽
/// 再由它反推（`_indicatorWidthOf` / `_frameWidthOf`）。两态共用同一份结果，并显式
/// 写进 `SizedBox`。因此同一枚页签在两态下 x / width 逐像素相同
/// （预览里的常驻用例守着这条不变量），切换状态时整条不会跳。
///
/// 文字的**垂直**位置也两态一致：页签底边恒定让出 3dp 给指示条，呼吸框底边压在
/// 指示条上沿（无缝相接）、框内上下各 5；常规态文字按同一条 `页签底 − 3 − 5`
/// 排，两态文字底边都是 `页签底 − 8`，切换时文字不浮动。
///
/// 改本组件时请勿给任一状态单独加 padding / gap / 自带指示器的容器。
///
/// ## ⚠ 永续动画：该状态禁用 `pumpAndSettle`
///
/// 只要停在「[GroupTabBarMode.pick] 且 [targetId] == null 且 [groups] 非空且系统
/// 未开减弱动画」，呼吸动画就会一直重绘
/// （`AnimationController.repeat(reverse: true)`，**永远到不了静止**），
/// `tester.pumpAndSettle()` 会一直空转到超时失败。测试请用
/// `tester.pump(Duration)` 手动推进（例如 `pump(900ms)` 推到较亮的一帧），或者
/// 先选中目标 / 切回 browse 再 settle。
///
/// ## 无障碍
///
/// 系统「减弱动画」（`MediaQuery.disableAnimations`）开启时**不启动** ticker：
/// 描边定格在呼吸区间中点（≈0.425），与 `comic_selection_frame.dart` 的
/// `effectiveDuration = animationsDisabled ? Duration.zero : duration` 同一口径。
/// 该状态下没有永续动画，`pumpAndSettle` 可以正常使用。
///
/// ## 指示条与呼吸框
///
/// - 呼吸态（pick 且未选目标）：**不画**任何指示条（此时还没有任何选择，先画一条
///   会与"请你选一个"自相矛盾）；
/// - 已选目标：目标组实心条、原分组（[originId]）半亮条、其余组不画；
/// - **凡有指示条的组，其呼吸框常驻高亮、不参与呼吸**：看得到指示条就不该再忽明
///   忽暗，否则"已定"和"待选"会读混；
/// - 指示条高 3、贴页签底边（页签高 = 容器高，所以也贴容器底边），与呼吸框**无
///   缝相接**——框底边 = 指示条上沿，条再往下铺满到容器底边；
/// - 常规态：当前分组下方画同一条实心指示条（对应 M3 `TabBar` 的下划线）；
/// - 呼吸框**直角**、宽 = 文字宽 + 28（页签内左右各缩 2）、高 = 文字高 + 上下各
///   5。框上方留白，是为"呼吸"留出空间感。
///
/// ## 稳定 id
///
/// 组一律用 [GroupTabBarItem.id] 标识，**不用下标**：组可增删、排序、改名，下标
/// 会漂移。本组件不持有业务状态——点击只回传 id，权威状态留在上层（上层把它写回
/// [selectedId] / [targetId]），呼吸 controller 只存在于内部并在 `dispose` 释放。
///
/// ## 边界
///
/// - 页签高固定 42（沿用探索页口径）。文字被 `maxLines: 1` +
///   `softWrap: false` 锁成单行，字号放大时页签**变宽**而不换行；若
///   `TextScaler` 把行高放大到超过 `42 − 8`，文字会溢出页签（`Stack` 不裁剪描边
///   与文字）。这与真实 `Tab(height: 42)` 的溢出行为一致，本轮不额外压缩字号。
/// - [groups] 为空时不画任何东西（不抛异常），高度仍占 42，避免布局抖动。
/// - [selectedId] / [targetId] / [originId] 指向不存在的组时不报错，相关高亮全部
///   不画，由上层修正权威状态。
/// - 总宽超屏时**横向可滚**是预期行为（与探索页一致），不折行、不压缩。
class GroupTabBar extends StatefulWidget {
  const GroupTabBar({
    super.key,
    required this.groups,
    required this.selectedId,
    required this.mode,
    required this.onSelected,
    this.targetId,
    this.originId,
  });

  /// 已按用户排序排好的组（顺序即显示顺序）。
  final List<GroupTabBarItem> groups;

  /// 常规态：当前分组 id；选目标态：通常仍传当前分组（= 原分组）。
  ///
  /// 允许为 null（例如组刚被删的那一帧）：此时不画任何高亮，由上层把权威状态
  /// 切到默认组。
  final String? selectedId;

  /// 当前状态。
  final GroupTabBarMode mode;

  /// 点击页签。参数是**被点组的 [GroupTabBarItem.id]**，两态共用：
  /// - 常规态 → 上层把 [selectedId] 切到该 id；
  /// - 选目标态 → 上层把 [targetId] 回填为该 id（呼吸随即停止）。
  ///
  /// 点"已经是当前值"的页签不下发回调（上层收到同值会白跑一遍重建）。
  final ValueChanged<String> onSelected;

  /// 选目标态：已选中的目标组 id；null 表示**还没选**（此时呼吸中）。
  ///
  /// 常规态忽略。指向不在 [groups] 里的 id 时按"未选目标"处理。
  final String? targetId;

  /// 选目标态：原分组 id（进入选目标前的当前分组），其下保留一条半亮指示条。
  ///
  /// 常规态忽略；为 null 时退回 [selectedId]。与 [targetId] 相同时按目标处理
  /// （实心条优先）。
  final String? originId;

  /// 页签的测量锚点（**仅测试用**）。
  ///
  /// 给"两态 Δx / Δw 必须为 0"这类用例按 id 取 rect 用：
  /// `tester.getRect(find.byKey(GroupTabBar.tabKeyFor(id)))`。
  /// 生产代码不要依赖它——它是测量锚点，不是对外契约。
  static Key tabKeyFor(String id) => ValueKey<String>('group-tab-bar-tab-$id');

  @override
  State<GroupTabBar> createState() => _GroupTabBarState();
}

class _GroupTabBarState extends State<GroupTabBar>
    with SingleTickerProviderStateMixin {
  /// 呼吸动画。**永续**（`repeat(reverse: true)`），只在该呼吸时跑。
  ///
  /// 单程 [kGroupTabBarBreathHalfPeriod]，往返即 2600ms = 一次完整的"吸气-呼气"。
  late final AnimationController _breath = AnimationController(
    vsync: this,
    duration: kGroupTabBarBreathHalfPeriod,
  );

  /// 每个 groupId 的滚动锚点：让当前 / 目标页签滚进可视区。
  final Map<String, GlobalKey> _anchors = <String, GlobalKey>{};

  /// 系统「减弱动画」是否开启（无障碍降级用）。
  bool _animationsDisabled = false;

  /// 首帧是否已经自动定位过一次，避免每次重建都把用户的横向滚动位置拉回去。
  bool _revealedOnce = false;

  /// 是否该在跑呼吸动画：只有"还没选目标"的选目标态才呼吸。
  ///
  /// 用 [_resolvedTargetId] 而不是裸 [GroupTabBar.targetId]：上层可能在一帧里
  /// 先给出已被删掉的目标 id，那种情况同样算"还没选目标"，否则会出现"既没有
  /// 呼吸、也没有指示条"的哑态（页签看起来全部静止且无任何选中标记）。
  bool get _breathing =>
      widget.mode == GroupTabBarMode.pick &&
      _resolvedTargetId == null &&
      widget.groups.isNotEmpty;

  /// 目标 id，但只在它确实存在于 [GroupTabBar.groups] 里时才算数。
  String? get _resolvedTargetId {
    final String? target = widget.targetId;
    if (target == null) return null;
    for (final GroupTabBarItem group in widget.groups) {
      if (group.id == target) return target;
    }
    return null;
  }

  /// 原分组 id（[GroupTabBar.originId] 缺省时退回 [GroupTabBar.selectedId]）。
  ///
  /// 不校验是否存在于 [GroupTabBar.groups]：不存在时 `isOrigin` 永远为 false，
  /// 自然不画半亮条，没有副作用。
  String? get _resolvedOriginId => widget.originId ?? widget.selectedId;

  /// 当前该被看见的 id：选目标态看 目标 → 原分组 → 当前分组；常规态看当前分组。
  String? get _activeId {
    if (widget.mode == GroupTabBarMode.pick) {
      return _resolvedTargetId ?? _resolvedOriginId ?? widget.selectedId;
    }
    return widget.selectedId;
  }

  /// 真正参与布局的组：**按 id 去重**，保留第一次出现的那个。
  ///
  /// 为什么要去重：每枚页签持有一个 `GlobalKey` 形式的滚动锚点和一个 `ValueKey`
  /// 测量锚点，二者都要求同层级内**唯一**。上层若因数据同步事故传来重复 id，
  /// 直接建树会抛 "Duplicate GlobalKey" 而不是画歪一点，故这里先兜住。
  /// 重复 id 的第二项被静默丢弃（它本就没有独立身份，画出来也无法区分）。
  List<GroupTabBarItem> get _visibleGroups {
    final Set<String> seen = <String>{};
    return <GroupTabBarItem>[
      for (final GroupTabBarItem group in widget.groups)
        if (seen.add(group.id)) group,
    ];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // MediaQuery 可能在这里变（旋转、系统字号、减弱动画开关），每次都重算。
    _animationsDisabled = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _syncBreathing();
    if (!_revealedOnce) {
      _revealedOnce = true;
      _revealActive();
    }
  }

  @override
  void didUpdateWidget(covariant GroupTabBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 组被删掉后旧锚点不该继续留着：留着已不在树里的 GlobalKey，下一帧会滚到
    // 无效位置（收藏页页签条同款处理）。
    final Set<String> alive = <String>{
      for (final GroupTabBarItem group in widget.groups) group.id,
    };
    _anchors.removeWhere((String id, GlobalKey _) => !alive.contains(id));
    _syncBreathing();
    if (oldWidget.mode != widget.mode ||
        oldWidget.selectedId != widget.selectedId ||
        oldWidget.targetId != widget.targetId ||
        oldWidget.originId != widget.originId) {
      _revealActive();
    }
  }

  @override
  void dispose() {
    // controller 由 State 持有，必须在这里释放（永续动画尤其不能漏）。
    _breath.dispose();
    super.dispose();
  }

  /// 让动画状态与「是否该呼吸」保持一致，不留"停了一半"的中间态。
  ///
  /// 1. 不该呼吸 → 硬停。目标已定 / 已回常规态时**所有框立即定格**，这就是
  ///    "一键停止"；
  /// 2. 该呼吸但系统关了动画 → 不启动 ticker（描边由 [_frameAlphaOf] 按
  ///    [_kBreathRestPhase] 定格）；
  /// 3. 该呼吸且允许动画 → 往返 repeat（**永续**，见类注释的测试约束）。
  ///
  /// 已经在呼吸时不打断相位（避免父级重建把呼吸重置回起点而闪一下）；重新进入
  /// 呼吸则从相位 0 开始，动画起点因此是确定的、测试可预期。
  void _syncBreathing() {
    if (!_breathing || _animationsDisabled) {
      _breath.stop();
      return;
    }
    if (!_breath.isAnimating) {
      _breath.value = 0;
      _breath.repeat(reverse: true);
    }
  }

  /// 把「当前该被看见的页签」滚进可视区。
  ///
  /// 用 `Scrollable.ensureVisible` 而不是自己算偏移：页签宽随文字与字号变化，
  /// 手算偏移在超大字号或长组名下会滚不准。
  ///
  /// 刻意用 `Duration.zero`（直接跳到位）而不是补间：本组件是 42dp 高的一条
  /// 页签带，需要滚动只发生在**程序化切换**（上层改 selectedId / targetId）时，
  /// 用户手点的目标本来就在视野内。好处是不产生额外动画帧——天然满足"减弱动画"
  /// 偏好，也不会让按 rect 量两态几何的测试撞上滚动补间的中间帧。
  void _revealActive() {
    final String? id = _activeId;
    if (id == null) return;
    WidgetsBinding.instance.addPostFrameCallback((Duration _) {
      if (!mounted) return;
      final BuildContext? anchor = _anchors[id]?.currentContext;
      // 目标页签还没被 ListView 构建出来（离可视区太远）：不为了滚动去强构造
      // 离屏页签，等用户自己滚。
      if (anchor == null) return;
      Scrollable.ensureVisible(anchor, alignment: 0.5, duration: Duration.zero);
    });
  }

  GlobalKey _anchorFor(String id) =>
      _anchors.putIfAbsent(id, () => GlobalKey());

  void _handleTap(GroupTabBarItem item) {
    if (widget.mode == GroupTabBarMode.browse) {
      // 点当前页签是 no-op：上层收到同值会白白跑一遍"切组 → 重建 pager"，
      // 快照 revision 一涨滚动位置就得重算（收藏页页签条同款教训）。
      if (item.id == widget.selectedId) return;
    } else {
      // 选目标态重复点同一个目标无事可做（目标没变，呼吸早已停）。
      if (item.id == _resolvedTargetId) return;
    }
    widget.onSelected(item.id);
  }

  /// 一枚页签的**文字宽**（唯一测量点，含 [_kTextWidthSlack] 余量）。
  ///
  /// `TextPainter` 量的是精确排版宽度，必须带上同一个 [TextScaler]，否则系统放大
  /// 字号时会与真实渲染的宽度对不上。
  static double _labelWidthOf(
    TextStyle? style,
    String label,
    TextScaler textScaler,
  ) {
    final TextPainter painter = TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final double width = painter.width;
    painter.dispose();
    return width + _kTextWidthSlack;
  }

  /// **页签宽（宽度唯一真相）**：`文字宽 + 左右各 [kGroupTabLabelPadding]`。
  ///
  /// 两种状态只调这一个函数，结果显式写进 `SizedBox`；指示条宽与呼吸框宽都由它
  /// 反推（见 [_indicatorWidthOf] / [_frameWidthOf]）。这样"一枚页签有多宽"只有
  /// 一个出处，两态 Δx / Δw 恒为 0 是构造上成立的。
  static double _tabWidthOf(
    TextStyle? style,
    String label,
    TextScaler textScaler,
  ) {
    return _labelWidthOf(style, label, textScaler) + kGroupTabLabelPadding * 2;
  }

  /// 指示条宽 = 页签宽 − 两端各 [kGroupTabLabelPadding]（即"文字宽 + 0.5"）。
  ///
  /// 条与文字落在同一个水平区间里，左右边缘才对得齐。
  static double _indicatorWidthOf(double tabWidth) =>
      tabWidth - kGroupTabLabelPadding * 2;

  /// 呼吸框宽 = 页签宽 − 左右各 [_kFrameInsetH]（即"文字宽 + 28"）。
  static double _frameWidthOf(double tabWidth) => tabWidth - _kFrameInsetH * 2;

  /// 呼吸相位（0 → 1 → 0）→ 描边不透明度。
  ///
  /// 用余弦而不是线性三角波：相位两端速度自然放缓，观感接近"吸气-呼气"，
  /// 不是生硬的闪烁。
  ///
  /// 映射用 `cos(π · phase)`（**不是** `2π`）：controller 是
  /// `repeat(reverse: true)`，相位本身已经走完 0→1→0，所以单程 1300ms 就是一次
  /// 完整的"淡→浓"、往返 2600ms 就是一个呼吸周期。套 `2π` 会让一次往返里出现
  /// 两次明暗，视觉周期缩成 1300ms，与"单程 1300 / 往返 2600"的口径不符。
  static double _breathAlphaOf(double phase) {
    final double wave = 0.5 - 0.5 * math.cos(phase * math.pi);
    return kGroupTabBarBreathMinAlpha +
        wave * (kGroupTabBarBreathMaxAlpha - kGroupTabBarBreathMinAlpha);
  }

  /// 呼吸框描边不透明度。
  ///
  /// 三条分支与 [_syncBreathing] 一一对应：
  /// - 不在呼吸 → 有指示条的组常亮 1，其余降到下界（安静但不消失）；
  /// - 呼吸但系统关了动画 → 定格在中点（ticker 没启动，这里是唯一来源）；
  /// - 正常呼吸 → 由 controller 相位驱动。
  double _frameAlphaOf({required bool highlighted}) {
    if (!_breathing) return highlighted ? 1 : _kIdleFrameAlpha;
    if (_animationsDisabled) return _breathAlphaOf(_kBreathRestPhase);
    return _breathAlphaOf(_breath.value);
  }

  /// 指示条不透明度（0 = 不画）。
  double _indicatorAlphaOf({
    required bool browsing,
    required bool isSelected,
    required bool isTarget,
    required bool isOrigin,
  }) {
    // 常规态：当前分组下面一条实心条（对应 M3 TabBar 的下划线）。
    if (browsing) return isSelected ? 1 : 0;
    // 呼吸态（还没选目标）：一个都不画。
    if (_breathing) return 0;
    // 已选目标：目标实心、原分组半亮、其余不画。
    if (isTarget) return 1;
    if (isOrigin) return kGroupTabBarOriginIndicatorAlpha;
    return 0;
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // 字体 / 字号一律从主题取：裸 `TextStyle` 会丢掉 fontFamily，中文变豆腐块。
    // 主题里缺 bodyMedium 时退回环境样式，也不自己造字号。
    final TextStyle labelStyle =
        theme.textTheme.bodyMedium ?? DefaultTextStyle.of(context).style;
    final TextScaler textScaler = MediaQuery.textScalerOf(context);
    final List<GroupTabBarItem> groups = _visibleGroups;

    return SizedBox(
      height: kGroupTabBarHeight,
      child: groups.isEmpty
          ? const SizedBox.shrink()
          : ScrollConfiguration(
              // 不显示滚动条、不画 overscroll 指示：这只是一条 42 高的页签带，
              // 与探索页 TabBar（`copyWith(overscroll: false)`）同一观感。
              behavior: ScrollConfiguration.of(context)
                  .copyWith(scrollbars: false, overscroll: false),
              child: ListView.builder(
                scrollDirection: Axis.horizontal,
                // 左右 16 与探索页 TabBar 的 padding 对齐；组间距 0 —— 页签紧挨
                // 着排，间距感由每枚页签自身的 16 内边距提供。
                // 总宽超屏时横向可滚是**预期行为**，不折行。
                padding: const EdgeInsets.symmetric(
                  horizontal: kGroupTabBarHorizontalPadding,
                ),
                itemCount: groups.length,
                itemBuilder: (BuildContext context, int index) => _buildTab(
                  groups[index],
                  labelStyle,
                  textScaler,
                ),
              ),
            ),
    );
  }

  Widget _buildTab(
    GroupTabBarItem item,
    TextStyle labelStyle,
    TextScaler textScaler,
  ) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool browsing = widget.mode == GroupTabBarMode.browse;
    // 与 _breathing / _activeId 用同一套"resolved"取值：目标不存在时按未选处理，
    // 否则会出现"没呼吸也没指示条"的哑态。
    final String? targetId = _resolvedTargetId;
    final String? originId = _resolvedOriginId;
    final bool isSelected = item.id == widget.selectedId;
    final bool isTarget = item.id == targetId;
    final bool isOrigin = item.id == originId;
    // 常规态高亮"当前分组"，选目标态高亮"目标分组"。
    final bool highlight = browsing ? isSelected : isTarget;

    // 页签宽（宽度唯一真相），另两个宽度都由它反推。
    final double tabWidth = _tabWidthOf(labelStyle, item.label, textScaler);
    final double indicatorAlpha = _indicatorAlphaOf(
      browsing: browsing,
      isSelected: isSelected,
      isTarget: isTarget,
      isOrigin: isOrigin,
    );
    // 有指示条 ⇔ 该组已经"定了"：它的框常驻高亮、不参与呼吸。
    final bool hasIndicator = indicatorAlpha > 0;

    // 常规态的页签文字沿用 M3 TabBar 的取色口径（选中 primary / 未选中
    // onSurfaceVariant）；选目标态不改字色 —— 那一态的表达手段是框与指示条，
    // 字色再变会抢注意力，也让人分不清"可点"与"已选"。
    //
    // copyWith 而不是裸 TextStyle：保住主题的 fontFamily / 行高，否则中文会丢字。
    final Widget label = Text(
      item.label,
      maxLines: 1,
      softWrap: false,
      style: browsing
          ? labelStyle.copyWith(
              color: highlight ? scheme.primary : scheme.onSurfaceVariant,
            )
          : labelStyle,
    );

    return Semantics(
      button: true,
      selected: highlight,
      label: item.label,
      onTap: () => _handleTap(item),
      // 子级只有一行文字，语义由这一层统一给，并避免读屏把组名重复念两遍。
      excludeSemantics: true,
      child: KeyedSubtree(
        key: _anchorFor(item.id),
        child: SizedBox(
          key: GroupTabBar.tabKeyFor(item.id),
          // 页签宽：**唯一真相**给的那个值，不由任何容器的内边距二次计算。
          width: tabWidth,
          height: kGroupTabBarHeight,
          child: _pressable(
            browsing: browsing,
            item: item,
            child: Stack(
              // 框在超大字号下可能略微超出页签，别裁掉描边。
              clipBehavior: Clip.none,
              children: <Widget>[
                // ── 框 / 纯文字 ─────────────────────────────────────────
                //
                // 两者共用同一条**底边**，切换状态时文字不浮动：
                //   · 页签底边恒定让出 3dp 给指示条；
                //   · 选目标态：框底边压在指示条上沿（无缝相接），框内上下各 5
                //     ⇒ 文字底边 = 页签底 − 3 − 5；
                //   · 常规态：文字直接按同一条 `页签底 − 3 − 5` 上排。
                // 两态文字底边都是 `页签底 − 8`，因此逐像素重合。
                //
                // 用 `Align(bottomCenter)` 而不是 `Center`：`Center` 会把这块区域
                // 撑满再居中，框/文字的底边就随文字高度浮动；`Align` 贴底对齐，
                // 底边才是一个确定的数。
                //
                // 水平方向两态都由 `Align` 居中，文字 x 也一致。
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: browsing
                      ? _kIndicatorHeight + _kFramePadV
                      : _kIndicatorHeight,
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: browsing
                        ? label
                        : SizedBox(
                            // 框宽 = 文字宽 + 28（页签内左右各缩 2）。
                            width: _frameWidthOf(tabWidth),
                            child: _buildBreathFrame(
                              scheme: scheme,
                              highlighted: hasIndicator,
                              label: label,
                            ),
                          ),
                  ),
                ),
                // ── 指示条 ─────────────────────────────────────────────
                // 宽 = 文字宽 + 0.5（= 页签宽 − 两端各 16，与文字同区间，所以条与
                // 文字左右边缘对齐）；贴页签底边、高 3，向下铺到容器底边。
                if (indicatorAlpha > 0)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: SizedBox(
                        width: _indicatorWidthOf(tabWidth),
                        height: _kIndicatorHeight,
                        child: ColoredBox(
                          color:
                              scheme.primary.withValues(alpha: indicatorAlpha),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 点击层。
  ///
  /// 常规态给涟漪（`InkWell`，与探索页 TabBar 一致），因此需要一个 `Material`
  /// 祖先：本组件可能被嵌进没有 Material 的对话框 / 面板，`InkWell` 找不到
  /// Material 会直接断言失败，所以自带一个透明 `Material`，不依赖宿主。
  ///
  /// 选目标态用 `GestureDetector`（不能是 `TabBar`，原因见类注释）且
  /// `HitTestBehavior.opaque`：页签的空白处（文字与框之外）也要能点。那一态不要
  /// 涟漪——点击反馈就是"框立刻停止呼吸、指示条立刻出现"。
  Widget _pressable({
    required bool browsing,
    required GroupTabBarItem item,
    required Widget child,
  }) {
    if (!browsing) {
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _handleTap(item),
        child: child,
      );
    }
    return Material(
      type: MaterialType.transparency,
      child: InkWell(onTap: () => _handleTap(item), child: child),
    );
  }

  /// 呼吸框：直角、高 = 文字高 + 上下各 5。
  ///
  /// 宽度由外层给（`SizedBox(width: _frameWidthOf(tabWidth))`）——不在这里算，
  /// 正是"宽度只有一个来源"。
  ///
  /// [highlighted] 的组（目标 / 原分组，即"有指示条"的组）框**常驻高亮**、
  /// 不参与呼吸。
  ///
  /// 几何固定，只有描边透明度随状态 / 动画变化：所以正常呼吸时让
  /// `AnimatedBuilder` 只重建最外那层 `DecoratedBox`，文字不参与每帧重建
  /// （永续动画尤其要省下这些）。
  Widget _buildBreathFrame({
    required ColorScheme scheme,
    required Widget label,
    required bool highlighted,
  }) {
    // 框高由内容决定：`Center` 的 heightFactor 1 让它在无界高度里收缩到文字高度，
    // 于是框高 = 文字高 + 上下各 5（描边由 `DecoratedBox` 画，不占布局）。
    final Widget content = Padding(
      padding: const EdgeInsets.symmetric(vertical: _kFramePadV),
      child: Center(widthFactor: 1, heightFactor: 1, child: label),
    );

    // 直角（这是"框"不是"标签"，与收藏页的胶囊页签区分开）。
    BoxDecoration decorationOf(double alpha) => BoxDecoration(
          border: Border.all(
            width: _kFrameBorderWidth,
            color: scheme.primary.withValues(alpha: alpha),
          ),
        );

    // 不呼吸 / 无障碍降级：框定格，不需要每帧重建。
    if (!_breathing || _animationsDisabled) {
      return DecoratedBox(
        decoration: decorationOf(_frameAlphaOf(highlighted: highlighted)),
        child: content,
      );
    }

    return AnimatedBuilder(
      animation: _breath,
      builder: (BuildContext context, Widget? built) => DecoratedBox(
        decoration: decorationOf(_frameAlphaOf(highlighted: highlighted)),
        child: built,
      ),
      child: content,
    );
  }
}
