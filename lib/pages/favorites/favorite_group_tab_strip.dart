import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 收藏页「组」页签条里的一项。
///
/// 只描述**显示所需**的东西，不认识任何数据层类型：调用方把组快照映射成
/// 这个结构，因此本组件可以在没有数据库、没有组服务的环境里单独测量与预览。
@immutable
class FavoriteGroupTab {
  const FavoriteGroupTab({
    required this.groupId,
    required this.label,
    this.isDefault = false,
    this.folderCount = 0,
  });

  /// 稳定身份。**选择以它为准**，不是下标，也不是名字：
  /// 组的增删与排序会让下标漂移，名字允许重复改。
  final String groupId;

  /// 用户可见名称（默认组也允许改名）。
  final String label;

  /// 默认组只能改名/排序，不能删除，页签上给一个小标记提示它不可删。
  final bool isDefault;

  /// 该组内的收藏夹数量；负数表示"还没算出来"，此时读屏文案里省略它。
  final int folderCount;
}

/// 收藏页组页签条：**M3 下划线页签**（外形照设计稿 `panel-local.html` 的
/// `.tabbar` / `.tabbar__tab` / `.tabbar__indicator`）。
///
/// ## 为什么自己画而不是直接用 `TabBar`
///
/// 1. 选中身份是 [FavoriteGroupTab.groupId]，而 `TabBar` 的对外接口是下标 +
///    `TabController`；把"下标 → groupId"的换算藏进 controller 会在组增删时
///    产生一帧错位（controller 长度变了但 index 还没对齐）。
/// 2. 组页签与内容 pager 是**两个独立可测单元**：本组件只管高亮与回调，
///    pager 只管页面缓存，二者通过 groupId 沟通（`test/local_favorite_groups_ui_test.dart`
///    分别断言"点/滑都改同一个权威 groupId"）。
/// 3. 只需要"可横滚 + 选中可见 + 明确高亮"三个能力，`TabBar` 的指示器动画在
///    组列表变化时会跟着长度重排，反而更难控。
///
/// ## 视觉（设计稿口径）
///
/// - 高 42（[tabHeight] 常量不变：`main_favorites_page.dart` 的 `_buildGroupFlow`
///   用它算整块高度，改它会让网格被裁）；
/// - 宽 = **文字宽 + 左右各 [labelPadding]**，默认组额外加星标（16 + 4）；
///   **不是均分、也不是固定宽**；
/// - 选中 = 文字 `primary` + 底部 **3dp** 主色下划线（宽 = 文字宽，贴页签底边）；
/// - 未选中 = 文字 `onSurfaceVariant`，无下划线；
/// - **无胶囊底、无描边、无圆角**（这正是真机反馈「怎么还是胶囊」的那一处）；
/// - 左右边距 [horizontalPadding] = 16、组间距 [tabSpacing] = 0、超宽横滑。
///
/// ## 宽度只有一个出处
///
/// 页签宽只由 [_tabWidthOf] 算（它内部用 [_labelWidthOf] 量文字），下划线的
/// 宽度也取自 [_labelWidthOf] 的同一个返回值。**不要**在任何地方按
/// padding / SizedBox 反推第二次宽度——那会让下划线与文字边缘错开半像素，
/// 也会让"选中态不改尺寸"的断言失效。
class FavoriteGroupTabStrip extends StatefulWidget {
  const FavoriteGroupTabStrip({
    super.key,
    required this.groups,
    required this.selectedGroupId,
    required this.onSelected,
    this.trailing,
    this.onLongPressGroup,
    this.pickMode = false,
    this.pickTargetId,
    this.pickOriginId,
  });

  /// 已按用户排序排好的组（顺序即显示顺序）。
  final List<FavoriteGroupTab> groups;

  /// 当前选中的组 ID；不在 [groups] 里时（例如刚被删）不画高亮，
  /// 由上层负责把权威状态切到默认组。
  final String? selectedGroupId;

  /// 点击页签：参数是目标 `groupId`。
  final ValueChanged<String> onSelected;

  /// 固定在页签条右端、不参与横滚的**可选**入口。
  ///
  /// **收藏页已不再挂它**：原来那个 `Icons.tune`「分组管理」按钮已删除，
  /// 分组管理改由**长按某个组页签**弹出针对该组的菜单（见 [onLongPressGroup]，
  /// 那条路径是收藏页**唯一**的组管理入口）。参数保留是因为它是本组件的通用
  /// 能力：预览出图（`test/preview/favorite_group_ui_preview_test.dart`）与
  /// 页签条几何断言（`test/local_favorite_groups_ui_test.dart` 的「组数很多时
  /// 横向可滚，trailing 入口仍留在屏内」）都还在用它量"固定入口不被横滚区挤出"。
  ///
  /// 放在页签条而不是收藏页操作区：操作区已有 5 个按钮，320 dp 下每个只剩
  /// 52 dp（`test/favorites_action_row_layout_test.dart` 守着单行契约），
  /// 再加第 6 个必然折行。
  final Widget? trailing;

  /// 长按页签：给上层挂**针对该组**的菜单（重命名／设为默认／组内排序／删除）。
  ///
  /// 参数是该组本身（不是下标，也不是名字）与长按落点的全局坐标——菜单要贴着
  /// 手指弹出，需要真实位置。
  ///
  /// ⚠️ **长按是收藏页唯一的组管理入口**：页签条右端的管理按钮已按用户要求
  /// 删除（用户原话「哪一个分组栏右边的按钮就不用了，直接长按分组就能出菜单」），
  /// 因此上层**必须**接住这个回调，否则分组将无法改名/排序/删除。
  final void Function(FavoriteGroupTab group, Offset globalPosition)?
      onLongPressGroup;

  /// 是否处于「选目标」态（多选栏点「移动 / 复制」后）。
  ///
  /// 与 [GroupTabBarMode.pick]（`lib/components/group_tab_bar.dart`）同一套定稿
  /// 口径：还没选目标时每枚页签的描边**呼吸**；选定后目标组下方实心指示条、
  /// 原分组（[pickOriginId]）半亮条，且**凡有指示条的组框常驻高亮不呼吸**。
  ///
  /// 这里只搬规则、不搬组件：收藏页的页签条还带长按组菜单、
  /// `ensureVisible` 与稳定 groupId 身份，换组件会牵动既有几何断言，爆炸半径大。
  final bool pickMode;

  /// 选目标态：已选中的目标组 id；null = 还没选（此时呼吸中）。
  ///
  /// 非选目标态忽略。
  final String? pickTargetId;

  /// 选目标态：原分组 id（进入选目标前的当前分组），其下保留半亮指示条。
  ///
  /// 非选目标态忽略；为 null 时退回 [selectedGroupId]。与 [pickTargetId] 相同时
  /// 按目标处理（实心条优先）。
  final String? pickOriginId;

  /// 单个页签的高度，与设计稿 `.tabbar__tab` / 探索页来源页签一致。
  static const double tabHeight = 42;

  /// 页签之间的水平间距：设计稿里组间距为 **0**（页签紧挨），间距感来自每枚
  /// 页签自身的 [labelPadding]。
  static const double tabSpacing = 0;

  /// 页签条左右边距（设计稿 `.tabbar { padding: 0 var(--gutter) }`，gutter = 16）。
  static const double horizontalPadding = 16;

  /// 页签文字的左右内边距（单侧）。页签宽 = 文字宽 + 2 × 它。
  static const double labelPadding = 16;

  /// 选中态下划线高度（设计稿 `.tabbar__indicator { height: 3px }`）。
  static const double indicatorHeight = 3;

  /// **指示器滑动时长**（用户 223 逐条确认：**1200ms**）。
  ///
  /// 用于本文件里那条跨页签的 `AnimatedPositioned`（见
  /// `_buildIndicatorOverlay`）：点击页签后横线**平滑滑过去**。
  ///
  /// 内容区那侧是**无动画**的（`favorite_group_pager._jumpToSelected` 用
  /// `jumpToPage`；用户 223 定稿「内容区不必了，只要指示器和蓝色展开」），
  /// 所以"内容先到位、横线慢慢追过去"是**预期观感**，不是 bug。
  static const Duration indicatorSlideDuration = Duration(milliseconds: 1200);

  /// **指示器滑动曲线**：`easeOutExpo`。
  ///
  /// 单调不过冲：过冲会让横线"冲过头再回来"，读起来是抖动而不是滑动。
  static const Curve indicatorSlideCurve = Curves.easeOutExpo;

  /// **蓝色多选栏展开/收起的时长**（用户 228 从 223 的 1200ms 调整为 600ms）。
  ///
  /// 用在 `favorite_group_pager` 的 `_buildAnimatedSelectionBar` 里 ——
  /// **内层**负责 `0 ↔ barH` 的高度动画（226 ③：外层做动画裁不到蓝条，
  /// 蓝条自己是"啪一下"出来的）。高度按 `AnimatedSize` 量到的**真实内容高**
  /// （227：手算值曾算出 110 dp 而实际 56 dp）。曲线见 [selectionBarCurve]。
  ///
  /// 放在本类里而不是 pager 内：本类已经是这几档时长的**唯一集合处**
  /// （[indicatorSlideDuration] 也在这里），改时长只用看一个地方。
  ///
  /// ⚠️ 与 [indicatorSlideDuration]（1200ms）**故意不同**：指示器是"切组"的
  /// 视觉伴随，多选栏是独立的布局变化，用户分别指定过值。
  static const Duration selectionBarDuration = Duration(milliseconds: 600);

  /// **蓝色多选栏的高度曲线**：`easeOutBack`（末段过冲，体现"弹开"）。
  ///
  /// 高度过冲只会让容器短暂比目标高一点、随即回落，不会裁到内容（内容用
  /// `OverflowBox` 按目标高度布局、顶部对齐），所以这里可以放心用过冲曲线。
  static const Curve selectionBarCurve = Curves.easeOutBack;

  /// 页签最小可点宽度。低于 44 dp 的可点区域在触屏上不可靠；
  /// 文字极短（如「组 1」）时靠内边距撑到这个宽度。
  static const double minTabWidth = 48;

  /// 尾部入口（若挂了的话）的最小可点宽度。
  ///
  /// Material 3 的 `IconButton` 默认最小只有 40 dp，`VisualDensity.compact`
  /// 还会再缩；本计划要求可点范围 ≥ 44 dp，因此由页签条统一抬高尾部入口的
  /// 最小宽度，而不是让每个调用方各自记得设。
  ///
  /// 收藏页已不再使用尾部入口（改为长按页签出菜单），此常量保留给仍在挂
  /// `trailing` 的预览出图与几何断言使用。
  static const double trailingMinWidth = 44;

  // ── 选目标态（pick）的视觉常量，与 `lib/components/group_tab_bar.dart` 同值 ──

  /// 呼吸单程时长（描边由下界升到上界，或反之）。往返 = 2 × 它 = 2600ms。
  static const Duration breathHalfPeriod = Duration(milliseconds: 1300);

  /// 呼吸描边不透明度的下界 / 上界。
  static const double breathMinAlpha = 0.25;
  static const double breathMaxAlpha = 0.60;

  /// 原分组（[pickOriginId]）那条半亮指示条的不透明度。
  static const double originIndicatorAlpha = 0.45;

  /// 呼吸框在页签内左右各缩进多少。
  ///
  /// 页签紧挨着排（[tabSpacing] = 0），每枚页签都画框时两框会粘成一片；
  /// 各缩 2 之后相邻框之间留出 4 的缝，看起来是"每枚页签一个框"。
  static const double frameInsetH = 2;

  /// 呼吸框的上下留白：框高 = 文字高 + 2 × 它。
  static const double framePadV = 5;

  /// 呼吸框描边宽度（由 `DecoratedBox` 画，不参与布局，不撑大框）。
  static const double frameBorderWidth = 1.4;

  /// 呼吸相位 → 描边不透明度。
  ///
  /// 映射用 `cos(π · phase)`（不是 `2π`）：controller 是 `repeat(reverse: true)`，
  /// 相位本身已走完 0→1→0，所以单程 1300ms 就是一次完整"淡→浓"。
  static double breathAlphaOfPhase(double phase) {
    final wave = 0.5 - 0.5 * math.cos(phase * math.pi);
    return breathMinAlpha + wave * (breathMaxAlpha - breathMinAlpha);
  }

  /// 指示条不透明度（0 = 不画）。
  ///
  /// - 常规态：当前分组下面一条实心条（对应 M3 `TabBar` 的下划线）；
  /// - 呼吸态（还没选目标）：一个都不画（此时还没有任何选择，先画一条会与
  ///   "请你选一个"自相矛盾）；
  /// - 已选目标：目标实心、原分组半亮、其余不画；两者相同时实心优先。
  static double indicatorAlphaOf({
    required bool browsing,
    required bool isSelected,
    required bool isTarget,
    required bool isOrigin,
  }) {
    if (browsing) return isSelected ? 1 : 0;
    if (isTarget) return 1;
    if (isOrigin) return originIndicatorAlpha;
    return 0;
  }

  @override
  State<FavoriteGroupTabStrip> createState() => _FavoriteGroupTabStripState();
}

class _FavoriteGroupTabStripState extends State<FavoriteGroupTabStrip>
    with SingleTickerProviderStateMixin {
  /// 每个 groupId 的锚点：选中变化时用它把页签滚进可视区。
  final _tabKeys = <String, GlobalKey>{};

  // ── 选目标态的呼吸动画（与 `GroupTabBar` 同口径）─────────────────────────
  //
  // 单程 1300ms、往返 2600ms 一次完整"吸气-呼气"；描边不透明度在
  // [breathMinAlpha] → [breathMaxAlpha] 之间按 `0.5 − 0.5·cos(π·phase)` 往返。
  // **永续**（`repeat(reverse: true)`）：只要停在"选目标态且未选目标"就一直跑，
  // 因此测试里该状态**禁用 `pumpAndSettle`**（会空转到超时），改用 `pump(Duration)`。
  late final AnimationController _breath = AnimationController(
    vsync: this,
    duration: FavoriteGroupTabStrip.breathHalfPeriod,
  );

  /// 系统「减弱动画」是否开启（无障碍降级）。
  bool _animationsDisabled = false;

  /// 是否该跑呼吸：选目标态 + 还没选目标 + 有组 + 系统未禁动画。
  bool get _breathing =>
      widget.pickMode &&
      _resolvedPickTargetId == null &&
      widget.groups.isNotEmpty;

  /// 目标 id，只在它确实存在于 [widget.groups] 里时才算数。
  ///
  /// 上层可能在一帧里先给出已被删掉的目标 id；那种情况按"还没选目标"处理，
  /// 否则会出现"既没呼吸、也没指示条"的哑态。
  String? get _resolvedPickTargetId {
    final target = widget.pickTargetId;
    if (target == null) return null;
    for (final group in widget.groups) {
      if (group.groupId == target) return target;
    }
    return null;
  }

  /// 原分组 id：缺省退回当前选中组。
  String? get _resolvedPickOriginId =>
      widget.pickOriginId ?? widget.selectedGroupId;

  void _syncBreathing() {
    final shouldRun = _breathing && !_animationsDisabled;
    if (!shouldRun) {
      if (_breath.isAnimating) _breath.stop();
      // 定格在区间中点：读起来是"框在那里、没在动"，不是"没有框"。
      _breath.value = 0.5;
      return;
    }
    if (!_breath.isAnimating) {
      _breath.value = 0;
      _breath.repeat(reverse: true);
    }
  }

  /// 呼吸框描边不透明度。
  ///
  /// - 不在呼吸（常规态 / 已选目标 / 无组）：有指示条的组常亮 1，
  ///   其余降到下界（安静但不消失）；
  /// - 呼吸但系统关了动画：定格在区间中点（ticker 没启动，这是唯一来源）。
  double _breathAlphaOf({required bool isHighlighted}) {
    if (!_breathing) {
      return isHighlighted ? 1 : FavoriteGroupTabStrip.breathMinAlpha;
    }
    if (_animationsDisabled) {
      return FavoriteGroupTabStrip.breathAlphaOfPhase(0.5);
    }
    return FavoriteGroupTabStrip.breathAlphaOfPhase(_breath.value);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _animationsDisabled = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _syncBreathing();
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  GlobalKey _keyFor(String groupId) =>
      _tabKeys.putIfAbsent(groupId, () => GlobalKey());

  @override
  void didUpdateWidget(covariant FavoriteGroupTabStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 组被删掉后旧 key 不该继续留着：组 ID 稳定，但同名新组可能复用显示名，
    // 留着旧 key 会让下一帧滚到已不在树里的位置。
    final alive = {for (final group in widget.groups) group.groupId};
    _tabKeys.removeWhere((groupId, _) => !alive.contains(groupId));
    if (oldWidget.selectedGroupId != widget.selectedGroupId) {
      _revealSelected();
    }
    _syncBreathing();
  }

  /// 把当前选中页签滚进可视区。
  ///
  /// 用 `Scrollable.ensureVisible` 而不是自己算偏移：页签宽度随文字与字号
  /// 变化，手算偏移在超大字号或长组名下会滚不准。跨页滑动切换组时同样走
  /// 这里，保证页签条与内容 pager 永远同步。
  void _revealSelected() {
    final groupId = widget.selectedGroupId;
    if (groupId == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _tabKeys[groupId]?.currentContext;
      if (ctx == null) return;
      final reduceMotion =
          MediaQuery.maybeDisableAnimationsOf(context) ?? false;
      Scrollable.ensureVisible(
        ctx,
        alignment: 0.5,
        duration:
            reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }

  /// 跨页签的**滑动指示器**（223 ①）。
  ///
  /// ## 为什么要从页签内部搬到这里
  ///
  /// 早先每枚页签在自己的 `Stack` 里画一条 `Positioned` 指示条：语义是
  /// "旧的那个消失、新的那个出现"，`left` 一改就是**瞬间跳**，用户看到的就是
  /// 「切换还是太快了，直接跳过去的，没有过渡」。
  ///
  /// 现在整条栏只有**一条**指示器，位置由"选中页签的累计 x + 文字区间偏移"算出，
  /// 用 `AnimatedPositioned` 平滑过渡 ⇒ 它真的会**从旧组滑到新组**。
  ///
  /// ## 为什么挂在 `ListView` 的最后一个 item 上
  ///
  /// 指示器的 x 是"相对整条滚动内容"的坐标，横向滚动时必须跟着页签一起移动。
  /// 放到 `ListView` **外面**（比如 Stack 的兄弟节点）就拿不到滚动偏移，得手动
  /// 监听 `ScrollController` 再补一刀，容易与 `ensureVisible` 的动画错位。
  /// 作为 item 放进同一条横向列表，滚动与定位天然同源。
  ///
  /// 这个 item 本身**不占宽度、不参与视觉**（`SizedBox.shrink` + `Stack`
  /// 允许溢出），真实绘制由叠在它上面的 `AnimatedPositioned` 完成；它的 x
  /// 从 0 算起，正好等于前面 N 枚页签的累计宽度。
  ///
  /// ## 规则与旧实现一致（不要弄丢）
  ///
  /// - 常规态：当前组实心条；
  /// - 选目标态：目标组实心、原分组半亮（[FavoriteGroupTabStrip.originIndicatorAlpha]）、
  ///   呼吸态（还没选目标）一条都不画；
  /// - 页签内的 `AnimatedContainer` 不动：它仍是页签 Rect 的唯一锚点
  ///   （测试的几何断言依赖它）。
  Widget _buildIndicatorOverlay(
    BuildContext context,
    List<FavoriteGroupTab> groups,
  ) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final textScaler = MediaQuery.textScalerOf(context);
    // 与页签内用的是同一份字样式与宽度算法（`_tabWidthOf` / `_labelWidthOf`），
    // 因此指示器的 x / 宽与页签逐像素对齐。
    final baseStyle = theme.textTheme.bodyMedium?.copyWith(fontSize: 15);

    final targetId = _resolvedPickTargetId;
    final originId = _resolvedPickOriginId;
    // 谁该有指示条、多透明：与页签内原来的 `indicatorAlphaOf` 完全同一套判据。
    double alphaOf(FavoriteGroupTab group) =>
        FavoriteGroupTabStrip.indicatorAlphaOf(
          browsing: !widget.pickMode,
          isSelected: group.groupId == widget.selectedGroupId,
          isTarget: group.groupId == targetId,
          isOrigin: group.groupId == originId,
        );

    // 找出"要画的那一条"：常规态是当前组；选目标态是目标组（优先）或原分组。
    // 注意两者**不会同时**需要两条同时滑——目标确定后只有目标实心 + 原分组半亮，
    // 半亮那条按规则也画（见 `indicatorAlphaOf`）。这里取二者中 alpha 最大的
    // 那条做主滑动条，其余（最多一条半亮）单独静态画，避免两条互相追。
    int mainIndex = -1;
    double mainAlpha = 0;
    for (var i = 0; i < groups.length; i++) {
      final alpha = alphaOf(groups[i]);
      if (alpha > mainAlpha) {
        mainAlpha = alpha;
        mainIndex = i;
      }
    }

    // 累计 x：前面 i 枚页签的宽度和（与 ListView 的排布完全一致：页签紧挨、
    // 组间距 0，间距感来自每枚页签自身的内边距）。
    double xOf(int index) {
      var x = 0.0;
      for (var i = 0; i < index; i++) {
        x += _FavoriteGroupTabCell._tabWidthOf(
          style: baseStyle,
          label: groups[i].label,
          isDefault: groups[i].isDefault,
          textScaler: textScaler,
        );
      }
      return x;
    }

    // ── 坐标系修正（226 ①，实测过）────────────────────────────────────
    //
    // overlay 是横向 `ListView` 的**最后一个 item**，`ListView` 按顺序排布 ⇒
    // 它的原点落在**所有页签的右边缘**，而不是内容原点。而 `AnimatedPositioned`
    // 的 `left` 是相对 overlay 自身算的，于是指示器整体右移了"所有页签总宽"。
    //
    // 实测（4 个组，360 dp 宽，选中「默认」）：
    // - 页签文字 Rect = `(52.0, 10.5, 83.0, 31.5)`（中心 x ≈ 67.5）
    // - 指示器 Rect   = `(349.8, 39.0, 400.8, 42.0)`（中心 x ≈ 375.3）
    // - 偏差 **+307.8** ≈ 页签总宽 307.8 ⇒ 正是这块偏移。
    //
    // 所以要减掉 [allTabsWidth] 把坐标拉回"内容原点"。`SizedBox(width: 0)` +
    // `Stack(clipBehavior: Clip.none)` 允许画到盒外，负 `left` 是合法的。
    //
    // 横向滚动时**不需要额外补偿**：页签与 overlay 在同一条 `ListView` 的内容
    // 坐标系里，一起滚动，相对位置不变。
    final allTabsWidth = xOf(groups.length);

    // 主指示条的宽度与 [barFor] 同一算式：文字宽 + 默认组星标宽。
    // 抽成局部变量是因为 `AnimatedPositioned` 的 `left` 与 `width` 都要用它，
    // 内联两遍同一长算式极易改一处漏一处。
    double barWidthOf(int index) {
      final group = groups[index];
      final labelWidth = _FavoriteGroupTabCell._labelWidthOf(
          baseStyle, group.label, textScaler);
      return labelWidth +
          (group.isDefault
              ? _FavoriteGroupTabCell._starSize + _FavoriteGroupTabCell._starGap
              : 0);
    }

    final mainBarWidth = mainIndex >= 0 ? barWidthOf(mainIndex) : 0.0;

    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    // 指示器有**自己的**时长（用户 223：1200ms，比切组 800ms 慢）。
    final duration = reduceMotion
        ? Duration.zero
        : FavoriteGroupTabStrip.indicatorSlideDuration;

    Widget barFor(int index, double alpha) {
      final group = groups[index];
      final tabWidth = _FavoriteGroupTabCell._tabWidthOf(
        style: baseStyle,
        label: group.label,
        isDefault: group.isDefault,
        textScaler: textScaler,
      );
      final barWidth = barWidthOf(index);
      return Positioned(
        left: xOf(index) + (tabWidth - barWidth) / 2 - allTabsWidth,
        bottom: 0,
        width: barWidth,
        height: FavoriteGroupTabStrip.indicatorHeight,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: scheme.primary.withValues(alpha: alpha),
            borderRadius: BorderRadius.circular(2),
          ),
        ),
      );
    }

    // `SizedBox` 包一层是**必需**的：本方法返回的是横向 `ListView` 的一个 item，
    // 主轴上**没有有界约束**（`Stack` 会断言 `size.isFinite`）。给一个 0 宽、
    // 页签高的盒子：它自身不占宽度，而 `Stack` 的 `clipBehavior: Clip.none`
    // 允许指示条画到盒子外面（指示条的 x 是从内容坐标原点算的绝对位置）。
    return SizedBox(
      width: 0,
      height: FavoriteGroupTabStrip.tabHeight,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // 主滑动条：`AnimatedPositioned` 让它在切组时**滑过去**（不是跳）。
          if (mainIndex >= 0)
            AnimatedPositioned(
              key: const ValueKey<String>('favorite-group-indicator'),
              duration: duration,
              curve: FavoriteGroupTabStrip.indicatorSlideCurve,
              // 与 [barFor] 同一算式（页签宽、文字宽/星号宽），只是目标换成
              // `mainIndex`，并同样减掉 [allTabsWidth] 修正 overlay 原点。
              left: xOf(mainIndex) +
                  (_FavoriteGroupTabCell._tabWidthOf(
                            style: baseStyle,
                            label: groups[mainIndex].label,
                            isDefault: groups[mainIndex].isDefault,
                            textScaler: textScaler,
                          ) -
                          mainBarWidth) /
                      2 -
                  allTabsWidth,
              bottom: 0,
              width: mainBarWidth,
              height: FavoriteGroupTabStrip.indicatorHeight,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: mainAlpha),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          // 选目标态下"原分组"那条半亮条：位置固定，不与主条抢滑动。
          for (var i = 0; i < groups.length; i++)
            if (i != mainIndex && alphaOf(groups[i]) > 0)
              barFor(i, alphaOf(groups[i])),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final groups = widget.groups;
    return SizedBox(
      height: FavoriteGroupTabStrip.tabHeight,
      child: Stack(
        // `passthrough`：非定位子级（页签的 `Row`）直接吃本层约束，因此它的
        // 高度仍由外层 42 决定，与加线之前逐像素相同。
        fit: StackFit.passthrough,
        // 不裁切：加这层 Stack 之前页签区没有裁剪，别顺手改掉（描边/涟漪
        // 都在 42 内，但将来若有外扩装饰不该被这层吃掉）。
        clipBehavior: Clip.none,
        children: [
          // ── 贯穿整条底部的分隔线（M3 `TabBar` 的 divider 口径）────────────
          //
          // 设计稿的分组条是 SDK `TabBar`，它自带一条贯穿整条的 `dividerColor`
          // 分隔线，而**选中指示器就画在那条线上**：选中处看起来是"线变粗"，
          // 其余处是细线。自绘页签条早先只有指示器、没有这条线，于是看起来像
          // "指示器 + 下面选目标栏的边"两截（用户原话「和下面的指示线同一行」）。
          //
          // 画法要点（改这里之前先读）：
          // - 由 `Positioned` 画，**不参与布局** ⇒ 不加高、不改页签 Rect，
          //   `tabHeight` 仍是 42，调用方 `_buildGroupFlow` 的高度算式无需跟着改；
          // - 全宽（含左右 16 的 padding 之外），照 M3 是整条；
          // - 指示器高 3、贴 `bottom: 0`，正好把这 1dp 线压在下面 ⇒ 选中处线变粗；
          // - 常规态与选目标态**都画**：底线是分组条本身的结构，不属于某一态。
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 1,
            child:
                ColoredBox(color: Theme.of(context).colorScheme.outlineVariant),
          ),
          Semantics(
            container: true,
            explicitChildNodes: true,
            label: '收藏分组',
            child: Row(
              children: [
                Expanded(
                  child: groups.isEmpty
                      ? const SizedBox.shrink()
                      : ListView.builder(
                          scrollDirection: Axis.horizontal,
                          padding: const EdgeInsets.symmetric(
                              horizontal:
                                  FavoriteGroupTabStrip.horizontalPadding),
                          // 最后一个 item 是**跨页签的指示器层**（见
                          // `_buildIndicatorOverlay`）：它必须和页签在**同一个**
                          // 滚动坐标系里，否则横向滚动时指示器不会跟着页签走。
                          itemCount: groups.length + 1,
                          itemBuilder: (context, index) {
                            if (index == groups.length) {
                              return _buildIndicatorOverlay(context, groups);
                            }
                            final group = groups[index];
                            final isTarget =
                                group.groupId == _resolvedPickTargetId;
                            final isOrigin =
                                group.groupId == _resolvedPickOriginId;
                            // 选目标态下"当前选中"不再画实心条：那时页签表示"能放到
                            // 哪个组"，不是"正在看哪个组"。高亮全靠目标/原分组两条。
                            final selected =
                                group.groupId == widget.selectedGroupId;
                            return _FavoriteGroupTabCell(
                              key: _keyFor(group.groupId),
                              group: group,
                              selected: selected,
                              pickMode: widget.pickMode,
                              isPickTarget: isTarget,
                              isPickOrigin: isOrigin,
                              // 呼吸相位来源：只有真在跑动画时才传 controller，
                              // 其余情况传 null 让单元格画静止值。
                              breath: _breathing && !_animationsDisabled
                                  ? _breath
                                  : null,
                              breathAlpha: _breathAlphaOf(
                                isHighlighted: isTarget || isOrigin,
                              ),
                              onTap: () {
                                // 选目标态下点击**总是**下发：用户是在挑"放到哪个组"，
                                // 点原分组（= 当前选中组）也可能是有意的（例如想在
                                // 目标组里再确认一次），这里不能按"同值"早退。
                                if (widget.pickMode) {
                                  widget.onSelected(group.groupId);
                                  return;
                                }
                                // 常规态：点当前已选中的页签是 no-op，上层收到同值
                                // 回调会白跑一遍"切组 → 重建 pager"，快照 revision
                                // 一涨就让滚动位置重算。这里不下发；涟漪仍在。
                                if (group.groupId == widget.selectedGroupId) {
                                  return;
                                }
                                widget.onSelected(group.groupId);
                              },
                              onLongPress: widget.onLongPressGroup == null
                                  ? null
                                  : (position) =>
                                      widget.onLongPressGroup!(group, position),
                            );
                          },
                        ),
                ),
                if (widget.trailing != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    // 尾部入口由页签条统一保证可点宽度。
                    //
                    // M3 的 `IconButton` 默认只要 40 dp，`PopupMenuButton` 也一样；
                    // 这里给外层一个最小宽度约束，它会**向下传导**：`_InputPadding`
                    // 把收到的约束原样交给子级 `ConstrainedBox`，后者用
                    // `BoxConstraints.enforce` 抬到 44，因此量到的真实 RenderBox
                    // 就是 44 宽，而不是只在外层包一层 padding 骗过测量。
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: FavoriteGroupTabStrip.trailingMinWidth,
                      ),
                      child: widget.trailing,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 单个组页签：文字（+ 默认组星标）+ 选中态下划线。
///
/// ## 为什么保留 `AnimatedContainer`
///
/// `test/local_favorite_groups_ui_test.dart` 的三条几何断言都用
/// `find.ancestor(of: find.text(label), matching: find.byType(AnimatedContainer))`
/// 量页签尺寸（选中前后逐像素相等、超长组名宽度有上限）。删掉它那三条会直接
/// 抛 `Bad state: No element`。这里让它承担两件事，尺寸在两态下**完全相同**：
///
/// 1. 包住整个页签内容，因此它的 Rect 就是页签 Rect；
/// 2. 让文字色随选中平滑过渡（下划线由 `Stack` 里一个 `Positioned` 画，
///    **不参与布局**，所以出现/消失都不会改变任何布局量）。
class _FavoriteGroupTabCell extends StatelessWidget {
  const _FavoriteGroupTabCell({
    super.key,
    required this.group,
    required this.selected,
    required this.onTap,
    this.onLongPress,
    this.pickMode = false,
    this.isPickTarget = false,
    this.isPickOrigin = false,
    this.breath,
    this.breathAlpha = 1,
  });

  final FavoriteGroupTab group;
  final bool selected;
  final VoidCallback onTap;
  final void Function(Offset globalPosition)? onLongPress;

  /// 选目标态（多选栏点「移动 / 复制」后）：页签描边呼吸/指示条规则生效。
  final bool pickMode;

  /// 是否为已选中的目标组（其实心指示条 + 常驻高亮框）。
  final bool isPickTarget;

  /// 是否为原分组（其半亮指示条 + 常驻高亮框）。
  final bool isPickOrigin;

  /// 呼吸相位驱动；null = 不呼吸（用 [breathAlpha] 的静态值）。
  final Animation<double>? breath;

  /// 不呼吸时的描边不透明度（有指示条的组为 1，其余为呼吸下界）。
  final double breathAlpha;

  /// 默认组星标的尺寸与它和文字的间距（设计稿 `.chip__star` 16 + gap 4）。
  static const double _starSize = 16;
  static const double _starGap = 4;

  /// 页签文字最大宽度：超长组名在同一页签内省略，不把页签拉成整屏宽。
  static const double _maxLabelWidth = 160;

  /// 文字宽的安全余量（0.5 dp）。
  ///
  /// 文字区只要比排版宽度小零点几像素就会**断行**（「默认」曾被拆成两行），
  /// 所以量出来以后加 0.5。下划线宽度用的也是这个含余量的值，条与文字左右
  /// 边缘才对得齐。
  static const double _textWidthSlack = 0.5;

  /// 一枚页签的**文字宽**（唯一测量点，已按 [_maxLabelWidth] 截断）。
  static double _labelWidthOf(
    TextStyle? style,
    String label,
    TextScaler textScaler,
  ) {
    final painter = TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: TextDirection.ltr,
      textScaler: textScaler,
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return math.min(width + _textWidthSlack, _maxLabelWidth);
  }

  /// **页签宽（宽度唯一真相）**：文字宽 + 左右各
  /// [FavoriteGroupTabStrip.labelPadding]，默认组再加星标位。
  ///
  /// 指示条宽直接复用 [_labelWidthOf] 的结果，不由页签宽反推 padding。
  static double _tabWidthOf({
    required TextStyle? style,
    required String label,
    required bool isDefault,
    required TextScaler textScaler,
  }) {
    final width = _labelWidthOf(style, label, textScaler) +
        FavoriteGroupTabStrip.labelPadding * 2 +
        (isDefault ? _starSize + _starGap : 0);
    return math.max(width, FavoriteGroupTabStrip.minTabWidth);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final textScaler = MediaQuery.textScalerOf(context);
    // 字号取 15（设计稿 `--text-base`），其余（fontFamily / 行高）沿用主题：
    // 裸 `TextStyle` 会丢 fontFamily，中文直接变豆腐块。
    final baseStyle = theme.textTheme.bodyMedium?.copyWith(fontSize: 15);
    final textColor = selected ? scheme.primary : scheme.onSurfaceVariant;

    final labelWidth = _labelWidthOf(baseStyle, group.label, textScaler);
    final tabWidth = _tabWidthOf(
      style: baseStyle,
      label: group.label,
      isDefault: group.isDefault,
      textScaler: textScaler,
    );

    // 指示条透明度**不再在页签内使用**（指示器已上提到分组栏层，见
    // `_buildIndicatorOverlay`；那层用同一个
    // `FavoriteGroupTabStrip.indicatorAlphaOf` 判定，规则没变）。

    // 手势分两层，**各有各的活**，不要合并：
    //
    // - 点击归 `InkWell`：它自己画涟漪（设计稿要求按压有水波纹），
    //   而且涟漪需要一个 `Material` 祖先 —— 本组件可能被嵌在没有 Material 的
    //   对话框 / 面板里，所以自带一层透明 `Material`，不依赖宿主。
    // - 长按归外层 `GestureDetector.onLongPressStart`：只有它能拿到
    //   `details.globalPosition`，组菜单要靠这个位置定位。
    //
    // 两个手势类型不同（tap vs long press），`GestureDetector` 包 `InkWell`
    // 不会竞争；因此 `InkWell` 上**不要**再设 `onLongPress`，否则两个长按
    // 识别器会互相抢（表现为"长按有时弹菜单、有时没反应"）。
    //
    // 桌面端（Windows / Linux / macOS）没有"长按"这个直觉，**右键等价于长按**：
    // 两者都进同一个 `onLongPress(globalPosition)` 回调，菜单在鼠标位置弹出。
    // 收藏页其它长按入口（夹卡片 `main_favorites_page.dart`、漫画卡片
    // `comic_tile.dart`）已经是这个口径，这里补齐分组页签。
    return GestureDetector(
      onLongPressStart: onLongPress == null
          ? null
          : (details) => onLongPress!(details.globalPosition),
      onSecondaryTapDown: onLongPress == null
          ? null
          : (details) => onLongPress!(details.globalPosition),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          child: Tooltip(
            // 长按已被组菜单占用，默认组不可删除这层语义靠悬停提示兜底。
            message: group.isDefault ? '${group.label}（默认组，不可删除）' : group.label,
            // ⚠️ **必须 manual**（默认是 `longPress`）：默认触发方式会让
            // `RawTooltip` 在 `Listener.onPointerDown` 里注册一个
            // `LongPressGestureRecognizer`，而长按的手势竞技场里**最深**的那个
            // 识别器胜出 —— 本页签自己那个 `GestureDetector.onLongPressStart`
            // 因此永远收不到回调，长按只会弹出"组名提示"，组菜单永远出不来。
            // 改成 `manual` 只摘掉"长按触发提示"这一路：悬停/读屏提示走的是
            // `_ExclusiveMouseRegion` 与 `Semantics`，与 triggerMode 无关，
            // 桌面上鼠标悬停仍会显示；长按则完整交还给组菜单（收藏页里那是
            // **唯一**的组管理入口）。
            triggerMode: TooltipTriggerMode.manual,
            child: Semantics(
              button: true,
              selected: selected,
              label: group.isDefault
                  ? (group.folderCount >= 0
                      ? '${group.label}，默认组，${group.folderCount} 个收藏夹'
                      : '${group.label}，默认组')
                  : (group.folderCount >= 0
                      ? '${group.label}，${group.folderCount} 个收藏夹'
                      : group.label),
              excludeSemantics: true,
              child: SizedBox(
                width: tabWidth,
                height: FavoriteGroupTabStrip.tabHeight,
                child: AnimatedContainer(
                  // 保留这个 AnimatedContainer 是测试契约的一部分（见类注释）：
                  // 它就是页签的 Rect，两态尺寸必须逐像素相同。
                  duration: reduceMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  // 无胶囊底、无描边、无圆角：设计稿里页签只有文字与下划线。
                  child: Stack(
                    children: [
                      // ── 呼吸框（仅选目标态）────────────────────────────────
                      //
                      // 框 = 页签内左右各缩 2、上下各留 5 的直角描边；描边由
                      // `DecoratedBox` 画，**不参与布局**，所以两态几何恒等。
                      // 有指示条的组（目标 / 原分组）常驻高亮 1、不参与呼吸：
                      // 看得到指示条就不该再忽明忽暗，否则"已定"与"待选"会读混。
                      if (pickMode && (isPickTarget || isPickOrigin))
                        Positioned(
                          left: FavoriteGroupTabStrip.frameInsetH,
                          right: FavoriteGroupTabStrip.frameInsetH,
                          top: FavoriteGroupTabStrip.framePadV,
                          bottom: FavoriteGroupTabStrip.indicatorHeight +
                              FavoriteGroupTabStrip.framePadV,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: scheme.primary
                                    .withValues(alpha: breathAlpha),
                                width: FavoriteGroupTabStrip.frameBorderWidth,
                              ),
                            ),
                          ),
                        )
                      else if (pickMode && breath != null)
                        // 呼吸态：每枚页签的框一起明暗（同一相位）。
                        Positioned.fill(
                          child: AnimatedBuilder(
                            animation: breath!,
                            builder: (context, _) {
                              final alpha =
                                  FavoriteGroupTabStrip.breathAlphaOfPhase(
                                      breath!.value);
                              return Padding(
                                padding: const EdgeInsets.only(
                                  left: FavoriteGroupTabStrip.frameInsetH,
                                  right: FavoriteGroupTabStrip.frameInsetH,
                                  top: FavoriteGroupTabStrip.framePadV,
                                  bottom:
                                      FavoriteGroupTabStrip.indicatorHeight +
                                          FavoriteGroupTabStrip.framePadV,
                                ),
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    border: Border.all(
                                      color: scheme.primary
                                          .withValues(alpha: alpha),
                                      width: FavoriteGroupTabStrip
                                          .frameBorderWidth,
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                        )
                      else if (pickMode && breath == null)
                        // 已选目标但系统关了动画 / 其余组：框降到下界，
                        // 静但不消失（与 `GroupTabBar` 的 "_kIdleFrameAlpha" 同义）。
                        Positioned(
                          left: FavoriteGroupTabStrip.frameInsetH,
                          right: FavoriteGroupTabStrip.frameInsetH,
                          top: FavoriteGroupTabStrip.framePadV,
                          bottom: FavoriteGroupTabStrip.indicatorHeight +
                              FavoriteGroupTabStrip.framePadV,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: scheme.primary
                                    .withValues(alpha: breathAlpha),
                                width: FavoriteGroupTabStrip.frameBorderWidth,
                              ),
                            ),
                          ),
                        ),
                      // 文字区：水平居中、垂直居中。星标只在默认组出现。
                      Center(
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (group.isDefault) ...[
                              Icon(
                                Icons.star_rounded,
                                size: _starSize,
                                color: textColor,
                              ),
                              const SizedBox(width: _starGap),
                            ],
                            // 宽度给死（= 量出来的文字宽），超长组名在这里省略。
                            SizedBox(
                              width: labelWidth,
                              child: Text(
                                group.label,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: baseStyle?.copyWith(
                                  color: textColor,
                                  fontWeight: selected
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      // 下划线**已上提到分组栏层**（`_buildIndicatorOverlay`）：
                      // 页签内再画一条会变成"两条指示器"。这里刻意留空。
                      //
                      // 为什么搬走：页签内的 `Positioned.left` 一变就是**瞬间跳**，
                      // 而用户要的是"滑过去"；跨页签滑动必须由一条统一的
                      // `AnimatedPositioned` 承担（见 `_buildIndicatorOverlay`
                      // 的注释：它挂在 ListView 的最后一个 item 上，才能随横向
                      // 滚动一起移动）。
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
