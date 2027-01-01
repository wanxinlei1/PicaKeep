/// 收藏页「网络」源区（81、130 号计划）。
///
/// 两态共享同一个可排序网格。父级驱动视口高度，这里只切换滚动和排序权限。
/// 栅格与抽屉按同一组常量计算列数、行高与间距，避免折叠后漏出第四行。
///
/// ## 拖动排序：`ReorderableBuilder`，不是 `ReorderableListView`
///
/// `ReorderableListView` 只能竖排一列；这里要保留两列栅格，所以用项目里已有的
/// `flutter_reorderable_grid_view`（`pubspec.yaml:50`，`main_favorites_page.dart`
/// 的收藏夹/分组排序页已在用同一套 `ReorderableBuilder` + `longPressDelay`）。
///
/// ⚠️ 该组件要求 **`ValueKey`**、`scrollController` 与本组件的可滚子级是**同一个**，
/// 否则拖动时的自动滚动算不对（见包内 `ReorderableBuilder` 文档）。
///
/// ## 闪烁指引：复用 54 号的定位闪烁参数
///
/// 用户："比较缓慢的（节奏参考在线搜索结果的闪烁）闪烁几下"。参数直接取
/// `kOperationQueueFlashDuration`（2400 ms、两个波峰）与
/// `OperationQueueItemHighlight` 的呼吸函数，**不另立一套时长**。
///
/// 那个组件绑定的是"单一 activeKey"的队列语义（`OperationQueueHighlightController`
/// 只允许一个 key 在闪），而这里要**所有源同时闪**，所以没有直接包它，而是
/// 用同一组参数写了一个只依赖 `AnimationController` 的叠层；几何铁律照抄：
/// `Stack(clipBehavior: Clip.none) + Positioned.fill + IgnorePointer + Padding +
/// 纯绘制 Container`，**不参与布局**，栅格的 Rect / 行高 / 列宽一格都不动。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_reorderable_grid_view/widgets/reorderable_builder.dart';

import 'package:picakeep/components/operation_queue_feedback/operation_queue_highlight.dart';
import 'package:picakeep/comic_source/comic_source.dart';

/// 抽屉的折叠高度与实际网格共用这组尺寸。
const double kNetworkSourcesGridMainAxisExtent = 48;
const double kNetworkSourcesGridMaxCrossAxisExtent = 320;
const double kNetworkSourcesListHorizontalPadding = 12;
const double kNetworkSourcesGridMainAxisSpacing = 6;
const double kNetworkSourcesGridCrossAxisSpacing = 12;
const double kNetworkSourcesCollapsedBottomPadding = 8;

/// 展开态列表**底部**留白。
///
/// 为什么是 80：展开态正是要把这块铺到屏底，右下角悬浮按钮（56 高 + 20 底边
/// 距 + `SafeArea`）会压住最后一行；末项右侧那一格若被压住就"点不到也拖不动"。
/// 80 = 悬浮按钮 56 + 余量 24，保证最后一行可以滚到按钮上方，而不是被它盖住
/// （验收标准"最后一项不被底部导航遮挡"的就是这个量）。
const double kNetworkSourcesListBottomPadding = 80;

/// 展开态列表顶部的标题行 Key（测试与页面布局用例用它定位）。
const Key kNetworkSourcesListHeaderKey = Key('network-sources-list-header');

/// 闪烁叠层的绘制面 Key（供闪烁用例断言"确实闪了且不改变布局"）。
const Key kNetworkSourcesFlashSurfaceKey = Key('network-sources-flash-surface');

/// 收藏页的网络源列表。
///
/// - [sources] 是**当前显示顺序**；拖动后经 [onReorder] 回传新顺序，由页面负责
///   写 `pageOrder['favorites']`（写入口见页面 `_saveNetworkSourceOrder`）。
/// - [onOpenSource] 点某一项进入该源（页面里会同时退出展开态）。
/// - [flashToken] 每次递增 = 让整列闪一轮；0 = 不闪。
class NetworkSourcesReorderList extends StatefulWidget {
  const NetworkSourcesReorderList({
    super.key,
    required this.sources,
    required this.onReorder,
    required this.onOpenSource,
    required this.flashToken,
    this.expanded = true,
    this.dragging = false,
  });

  final List<ComicSource> sources;

  /// 当前已确认的展开状态。拖动中途松手回弹时保持原值。
  final bool expanded;

  /// 正在拖动抽屉高度。此时暂停内部的惯性滚动和长按排序。
  final bool dragging;

  /// 拖动松手后回调**新的 key 顺序**。
  final ValueChanged<List<String>> onReorder;

  final ValueChanged<ComicSource> onOpenSource;

  /// 「排序」按钮点击一次就 +1；本组件据此让所有条目同时闪一轮。
  final int flashToken;

  @override
  State<NetworkSourcesReorderList> createState() =>
      _NetworkSourcesReorderListState();
}

class _NetworkSourcesReorderListState extends State<NetworkSourcesReorderList>
    with SingleTickerProviderStateMixin {
  /// 这棵列表自己的滚动控制器。
  ///
  /// ⚠️ **不能**用抽屉那条 `_foldersScrollController`：展开态时列表外层的
  /// `CustomScrollView` 也被同一条控制器驱动，两个 `ScrollPosition` 抢一个
  /// 控制器会抛 "ScrollController attached to multiple scroll views"。
  final _scrollController = ScrollController(keepScrollOffset: false);

  bool get _canReorder => widget.expanded && !widget.dragging;

  /// 闪烁指引的播放器。
  ///
  /// 时长 = [kOperationQueueFlashDuration]（2400 ms），曲线沿用呼吸函数
  /// `sin²(2πp)` ⇒ **两个波峰**（"缓慢闪几下"）。系统「减弱动画」开启时
  /// 直接停在 0（不闪），与 `OperationQueueItemHighlight` 同一口径。
  late final AnimationController _flash;

  @override
  void initState() {
    super.initState();
    _flash = AnimationController(
      vsync: this,
      duration: kOperationQueueFlashDuration,
    );
  }

  @override
  void didUpdateWidget(covariant NetworkSourcesReorderList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.expanded && !widget.expanded) {
      _flash.reset();
      _stopScrolling(returnToTop: true);
    } else if (widget.dragging && !oldWidget.dragging) {
      _stopScrolling(returnToTop: false);
    }
    // 只响应新的排序提示。关闭再打开、进源再回来都不能重播旧提示。
    if (widget.expanded &&
        widget.flashToken > 0 &&
        widget.flashToken != oldWidget.flashToken) {
      _startFlash();
    }
  }

  void _stopScrolling({required bool returnToTop}) {
    // physics 切换会更换 ScrollPosition，布局完再取新位置。跟手期间保留
    // 当前偏移以便随时反悔，只有真正收起才回到第一行。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      if (returnToTop ? widget.expanded : !widget.dragging) return;
      final position = _scrollController.position;
      if (returnToTop) {
        position.jumpTo(position.minScrollExtent);
      } else if (position.isScrollingNotifier.value) {
        position.jumpTo(position.pixels.clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ));
      }
    });
  }

  void _startFlash() {
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return;
    // `forward(from: 0)`：连点「排序」时从 0 重播，而不是续播。
    _flash.forward(from: 0);
  }

  @override
  void dispose() {
    _flash.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _handleReorder(ReorderedListFunction reorderFunc) {
    if (!_canReorder) return;
    widget.onReorder(reorderFunc(List<String>.of(
      widget.sources.map((source) => source.key),
    )) as List<String>);
  }

  /// 缓存的 children 列表。
  ///
  /// ⚠️ **必须缓存，不能每次 `build` 现造**：`ReorderableBuilder.didUpdateWidget`
  /// 用 `children == oldWidget.children` 判断"要不要 `updateChildren`"，而
  /// `List` 的 `==` 是恒等比较 —— 现造的新 List 永远"不等"，于是**每次父级
  /// `setState` 都会走一遍 `updateChildren`**。页面里只要有一点状态变化
  /// （例如展开/收起、闪烁 token），`updateChildren` 就会在首帧 offset 还没
  /// 登记完时把条目的 `originalOrderId` 重新算成 -1，随后拖动松手
  /// `reorderList` 直接抛 `RangeError: -1`。
  ///
  /// 组件级用例（父级只在 `flashToken` 变化时 `setState`）碰巧躲过了，页面级
  /// 用例（抽屉动画每帧都在重建）立刻暴露。缓存后只在**源集合真的变了**时
  /// 才换 List 实例。
  List<Widget>? _cachedChildren;
  List<String>? _cachedSourceKeys;

  List<Widget> _buildChildren() {
    final keys = [for (final source in widget.sources) source.key];
    final cached = _cachedChildren;
    if (cached != null &&
        _cachedSourceKeys != null &&
        _cachedSourceKeys!.length == keys.length &&
        _sameKeys(_cachedSourceKeys!, keys)) {
      return cached;
    }
    _cachedSourceKeys = keys;
    _cachedChildren = [
      for (final source in widget.sources)
        // 组件要求 ValueKey，且 key 要跟着**条目身份**走（源的 key 稳定）。
        //
        // ⚠️ 外面这层 `SizedBox(height: mainAxisExtent)` **不能省**：
        // `ReorderableBuilder` 交给 `builder` 的 children 已被包成
        // `AnimatedPositioned → Transform → …`，这条链**不撑满格子的高度**
        // （交给子级的是松约束 `0..48`），于是 `Row` 会塌成内容高度（实测
        // 24 dp，只有一半）。显式钉 48 后与折叠态 `mainAxisExtent: 48`
        // 逐像素一致。
        SizedBox(
          key: ValueKey(source.key),
          height: kNetworkSourcesGridMainAxisExtent,
          child: Material(
            color: Colors.transparent,
            child: _NetworkSourceFlash(
              progress: _flash,
              child: NetworkSourceRow(
                source: source,
                onTap: () => widget.onOpenSource(source),
              ),
            ),
          ),
        ),
    ];
    return _cachedChildren!;
  }

  static bool _sameKeys(List<String> a, List<String> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 留白放在视口外。若把 8dp 放进网格，行间距只有 6dp，第四行就会
    // 露出可点击的 2dp。展开后从滚动内容底部扣回 8dp，总留白不变。
    return Padding(
      padding:
          const EdgeInsets.only(bottom: kNetworkSourcesCollapsedBottomPadding),
      child: ReorderableBuilder(
        // ⚠️ 稳定的 `key` 是**必需的**，不是保险：页面里抽屉每次 `setState`
        // （闪烁 token、切组、加载态）都会重建这棵子树；没有 key 时
        // `ReorderableBuilder` 会按位置重新 `initState`，条目实体的
        // `isBuildingOffset` 回到 true ⇒ 条目被 `Visibility` 藏起来
        // （实测长按后 `hitTestable` 为 0），松手时 `originalOrderId = -1`
        // 直接抛 `RangeError`。加上 key 后同一个 State 被复用、实体只初始化
        // 一次，长按拖动才能稳定工作。
        key: const ValueKey('network-sources-reorderable'),
        scrollController: _scrollController,
        enableDraggable: _canReorder,
        enableScrollingWhileDragging: _canReorder,
        // 150 ms 与收藏夹/分组排序页同值：既要"一按就知道在拖"，
        // 又要给轻点进入源留出足够的判定时间。
        longPressDelay: const Duration(milliseconds: 150),
        onReorder: _handleReorder,
        dragChildBoxDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          color: theme.colorScheme.surfaceContainerHighest,
        ),
        builder: (children) => GridView(
          controller: _scrollController,
          physics: _canReorder ? null : const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(
            kNetworkSourcesListHorizontalPadding,
            0,
            kNetworkSourcesListHorizontalPadding,
            kNetworkSourcesListBottomPadding -
                kNetworkSourcesCollapsedBottomPadding,
          ),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: kNetworkSourcesGridMaxCrossAxisExtent,
            mainAxisExtent: kNetworkSourcesGridMainAxisExtent,
            mainAxisSpacing: kNetworkSourcesGridMainAxisSpacing,
            crossAxisSpacing: kNetworkSourcesGridCrossAxisSpacing,
          ),
          children: children,
        ),
        children: _buildChildren(),
      ),
    );
  }
}

/// 单个网络源条目的呼吸闪烁层（参数与几何铁律照抄 `OperationQueueItemHighlight`）。
///
/// 与它的区别有两点，所以没有直接复用那个组件：
/// 1. 它按 `OperationQueueHighlightController` 的"单一 activeKey"触发，而这里要
///    **所有条目同时**闪（「排序」按钮的语义是"这一整块都能长按拖动"）；
/// 2. 它的 `inset` 是给"卡片外面一圈框"用的，这里条目本身就是 48 高的一行，
///    要贴着条目自己的圆角画。
///
/// 共同点（必须保持）：`Stack + Positioned.fill + IgnorePointer + 纯绘制`，
/// **绝不参与布局**。
class _NetworkSourceFlash extends StatelessWidget {
  const _NetworkSourceFlash({required this.progress, required this.child});

  final Animation<double> progress;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: progress,
      builder: (context, child) {
        final p = progress.value;
        // 与 54 号同一呼吸函数：`sin²(2πp)`，2 个波峰、两端为 0。
        final pulse = math.pow(math.sin(2 * math.pi * p), 2).toDouble();
        // ⚠️ `fit: StackFit.passthrough` **必须有**：`ReorderableBuilder` 交给
        // 这条链的约束是**松的**（`0..48`），默认的 `StackFit.loose` 会让 `Stack`
        // 按子树的固有高度收缩 —— 实测条目只剩 24 dp（丢了一半点按区域，视觉
        // 也和折叠态对不上）。`passthrough` 把收到的约束原样传下去，子级
        // `NetworkSourceRow` 的 `InkWell` 才会铺满 48。
        return Stack(
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: [
            child!,
            if (pulse > 0.01)
              Positioned.fill(
                child: IgnorePointer(
                  child: ExcludeSemantics(
                    child: Container(
                      key: kNetworkSourcesFlashSurfaceKey,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        // 填充与边框**都必须乘 `pulse`**：边框原来写死 `.75`，
                        // 而 `p == 1` 时 `sin(2π)` 的浮点残差约 6e-32 仍满足
                        // `pulse > 0`，于是闪完后会留下一圈**实线蓝框**不消失
                        // （用户 2026-12-08：「点过之后就一直这样」）。
                        // 阈值 + 随 pulse 衰减双保险：两端（`p=0` / `p=1`）不可见。
                        border: Border.all(
                          color: scheme.primary.withValues(alpha: .75 * pulse),
                        ),
                        color: scheme.primary.withValues(alpha: .2 * pulse),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
      child: child,
    );
  }
}

/// 一个网络源条目：云图标 + 标题 + 右箭头。
///
/// **公开**（不带下划线）供测试单独渲染：点击区域与文字省略规则要能被量到，
/// 而这些在整页用例里会被抽屉/滚动挡住（与 `FavoritesActionRow` 公开同一理由）。
///
/// 展开和折叠使用同一行（水平 12 内边距、圆角 10、
/// 云图标 24 + 间距 10、标题 15 号单行省略、右箭头 20）。
class NetworkSourceRow extends StatelessWidget {
  const NetworkSourceRow({
    super.key,
    required this.source,
    required this.onTap,
  });

  final ComicSource source;
  final VoidCallback onTap;

  /// 条目的 Key（测试用来判断"这一格在不在、位置对不对"）。
  static Key keyOf(String sourceKey) => ValueKey('network-source-$sourceKey');

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final title = source.favoriteData!.title;
    return Tooltip(
      message: title,
      child: InkWell(
        key: keyOf(source.key),
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              Icon(Icons.cloud_outlined, size: 24, color: cs.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  // 从主题派生（裸样式会丢 `fontFamily`，中文在某些机型上变豆腐块）。
                  style: theme.textTheme.bodyMedium?.copyWith(fontSize: 15),
                ),
              ),
              Icon(Icons.chevron_right, size: 20, color: cs.outline),
            ],
          ),
        ),
      ),
    );
  }
}
