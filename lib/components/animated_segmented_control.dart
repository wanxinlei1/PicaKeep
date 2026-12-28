/// 带弹簧滑块的圆角分段控件。
///
/// 控件只负责绘制和切换动画，手感由最近的 [SegmentedSpringScope] 提供。
/// 生产环境里 `main.dart` 的 `MaterialApp.builder` 会全局包一层 scope（手感取自
/// `readSegmentedSpringFeel()`），动效页另保留更近的本地 scope 用于拖动实时预览
/// （InheritedWidget 近者优先）；独立使用（如组件测试）时退回
/// [SegmentedSpringFeel.defaults]，仍有稳定默认行为。
library;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../foundation/cover_motion_settings.dart';

/// 给分段控件子树提供统一的切换手感。
class SegmentedSpringScope extends InheritedWidget {
  const SegmentedSpringScope({
    super.key,
    required this.feel,
    required super.child,
  });

  final SegmentedSpringFeel feel;

  static SegmentedSpringFeel of(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<SegmentedSpringScope>();
    return scope?.feel ?? SegmentedSpringFeel.defaults;
  }

  @override
  bool updateShouldNotify(SegmentedSpringScope oldWidget) =>
      oldWidget.feel != feel;
}

/// 一个分段项。
@immutable
class AnimatedSegment<T> {
  const AnimatedSegment({required this.value, required this.label});

  final T value;
  final String label;
}

/// 选中指示器（滑块）的稳定 Key。测试用它读取滑块的真实几何位置（横/竖排
/// 重排与弹簧收敛都不改 widget 类型，只能按 Key 取 Rect）。
const Key segmentedControlIndicatorKey =
    ValueKey<String>('segmented-control-indicator');

/// 圆角方形分段控件，选中指示器使用弹簧滑动。
///
/// 只支持单选（[selected] + [onChanged]），不提供多选、取消选中或拖拽 API。
/// 视觉内核固定：实心 [ColorScheme.primary] 滑块、[ColorScheme.surfaceContainerHighest]
/// 轨道 + 1px [ColorScheme.outlineVariant] 描边、`SpringSimulation` 物理切换、
/// reduce-motion 直接跳终态；尺寸项（[height]、[fontSize]、[outerRadius]、
/// [innerRadius]、[padding]）允许按场景调整，外边距由调用方决定。
///
/// 宽度契约：默认填满父约束宽，没有 intrinsic width；放进 `Row` / `AppBar.actions`
/// 等无界宽度槽位前，调用方必须用 `SizedBox(width:)` 等给定有限宽度。
class AnimatedSegmentedControl<T> extends StatefulWidget {
  const AnimatedSegmentedControl({
    super.key,
    required this.segments,
    required this.selected,
    this.onChanged,
    this.height = 34,
    this.fontSize = 12,
    this.outerRadius = 11,
    this.innerRadius = 8,
    this.padding = 3,
    this.orientation = Axis.horizontal,
    this.disabledOpacity = 0.5,
  }) : assert(disabledOpacity >= 0 && disabledOpacity <= 1,
            'disabledOpacity 必须在 0..1 之间');

  /// 档位（宽度均分）；为空时不渲染任何内容。
  final List<AnimatedSegment<T>> segments;

  /// 当前选中档。[segments] 中找不到时按首档显示（沿用既有静默回退行为）。
  final T selected;

  /// 点击某档时回调。为 null 表示**禁用**：整体按 [disabledOpacity] 变淡，
  /// 点击与语义 tap action 均无效，但布局和命中区不变。
  final ValueChanged<T>? onChanged;

  /// 排列方向：横排（默认，动效设置页基准）或竖排（窄槽位兜底）。
  ///
  /// 竖排时 [height] 是**每一档**的高度，控件总高 =
  /// `档位数 × height + 2 × padding`；横排时 [height] 是控件总高。
  ///
  /// 竖排滑块高度 = [height]（贴满整项），而不是沿用横排的
  /// `height - 2 × padding`：横排的 28 是「轨道内缩」后的视觉厚度，竖排若沿用
  /// 会在每项底部留 2×padding 的空隙、顶部只留 padding，整条滑块看起来上偏。
  /// 竖排判定由调用方按可用宽度给出（本组件**不自动**横竖切换，避免标签长度
  /// 差异造成隐式布局变化）。
  final Axis orientation;

  /// 控件总高（横排）；竖排时表示每项高度。默认 34（与动效页基准一致）。
  final double height;

  /// 文字字号。默认 12；档位超过 5 个时调用方可传 11。
  final double fontSize;

  /// 轨道外圆角。默认 11。
  final double outerRadius;

  /// 选中滑块内圆角。默认 8。
  final double innerRadius;

  /// 轨道四周内边距；滑块与轨道之间的缝。默认 3。
  final double padding;

  /// 禁用态（[onChanged] == null）的整体不透明度。默认 0.5。
  ///
  /// 只作用于视觉层（`Opacity`），不改变布局与命中区；启用时不会额外套
  /// `Opacity`，避免无意义的合成层。
  final double disabledOpacity;

  @override
  State<AnimatedSegmentedControl<T>> createState() =>
      _AnimatedSegmentedControlState<T>();
}

class _AnimatedSegmentedControlState<T>
    extends State<AnimatedSegmentedControl<T>>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController.unbounded(vsync: this);
    _controller.value = _normalizedIndex(_selectedIndex);
  }

  int get _selectedIndex => _indexOf(widget.selected);

  int _indexOf(T value) {
    final index =
        widget.segments.indexWhere((segment) => segment.value == value);
    return index < 0 ? 0 : index;
  }

  double _normalizedIndex(int index) {
    final count = widget.segments.length;
    if (count <= 1) return 0;
    return index.clamp(0, count - 1) / (count - 1);
  }

  @override
  void didUpdateWidget(covariant AnimatedSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = _normalizedIndex(_selectedIndex);
    // 档位数或排列方向变化时，「归一化位置 → 几何位置」的映射整体改变：
    // 直接跳到目标位置（不播弹簧），否则会滑向一个与选中档无关的位置。
    if (widget.segments.length != oldWidget.segments.length ||
        widget.orientation != oldWidget.orientation) {
      _controller.value = target;
      return;
    }
    if (widget.selected == oldWidget.selected) return;

    if (MediaQuery.maybeDisableAnimationsOf(context) == true) {
      _controller.value = target;
      return;
    }

    final feel = SegmentedSpringScope.of(context);
    _controller.animateWith(
      SpringSimulation(
          feel.spring, _controller.value, target, _controller.velocity),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.segments.length;
    if (count == 0) return const SizedBox.shrink();

    final colors = Theme.of(context).colorScheme;
    final isVertical = widget.orientation == Axis.vertical;
    // 竖排每项高 height；横排 height 就是控件总高（沿用动效页基准）。
    final totalHeight =
        isVertical ? count * widget.height + widget.padding * 2 : widget.height;
    final content = SizedBox(
      height: totalHeight,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final innerWidth = constraints.maxWidth - widget.padding * 2;
          final segmentWidth = innerWidth / count;
          return AnimatedBuilder(
            animation: _controller,
            builder: (context, child) {
              final maxPosition = (count - 1).toDouble();
              final rawPosition = _controller.value * maxPosition;
              // 弹簧允许过冲；几何位置 clamp 在轨道内，文字颜色用同一 clamp 值
              // （沿用基准行为，避免过冲时颜色越界抖动）。
              final position = rawPosition.clamp(0.0, maxPosition).toDouble();
              final segments = <Widget>[
                for (var index = 0; index < count; index++)
                  Expanded(
                    child: _SegmentTapArea<T>(
                      segment: widget.segments[index],
                      fontSize: widget.fontSize,
                      selectedness: (1 - (position - index).abs())
                          .clamp(0.0, 1.0)
                          .toDouble(),
                      enabled: widget.onChanged != null,
                      onTap: () {
                        final callback = widget.onChanged;
                        if (callback == null ||
                            widget.segments[index].value == widget.selected) {
                          return;
                        }
                        callback(widget.segments[index].value);
                      },
                    ),
                  ),
              ];
              return DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(widget.outerRadius),
                  border: Border.all(color: colors.outlineVariant),
                ),
                child: Stack(
                  children: [
                    Positioned(
                      left: isVertical
                          ? widget.padding
                          : widget.padding + segmentWidth * position,
                      top: isVertical
                          ? widget.padding + widget.height * position
                          : widget.padding,
                      width: isVertical ? innerWidth : segmentWidth,
                      height: isVertical
                          ? widget.height
                          : widget.height - widget.padding * 2,
                      child: DecoratedBox(
                        key: segmentedControlIndicatorKey,
                        decoration: BoxDecoration(
                          color: colors.primary,
                          borderRadius:
                              BorderRadius.circular(widget.innerRadius),
                        ),
                      ),
                    ),
                    // 文字层：横排保持基准的「全宽 Row」（每档整体均分）；
                    // 竖排把文字层缩进 padding 内，让每项正好是 height，
                    // 文字中心与「贴满整项」的滑块中心对齐。
                    if (isVertical)
                      Positioned(
                        left: widget.padding,
                        top: widget.padding,
                        right: widget.padding,
                        bottom: widget.padding,
                        child: Column(children: segments),
                      )
                    else
                      Row(children: segments),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
    // 整组一个语义容器（读屏把多个档位当作一组互斥选项朗读）；禁用时只叠加
    // 透明度，语义节点与布局/命中区都保持原样。`alwaysIncludeSemantics` 保证
    // 即使调用方把 disabledOpacity 调到 0，读屏仍能读到「一组禁用的选项」。
    return Semantics(
      container: true,
      child: widget.onChanged == null
          ? Opacity(
              opacity: widget.disabledOpacity,
              alwaysIncludeSemantics: true,
              child: content,
            )
          : content,
    );
  }
}

/// 单档的点击区 + 文字（文字颜色按 [selectedness] 在 onPrimary 与 onSurfaceVariant
/// 之间插值，支持弹簧中间态）。
class _SegmentTapArea<T> extends StatelessWidget {
  const _SegmentTapArea({
    required this.segment,
    required this.fontSize,
    required this.selectedness,
    required this.enabled,
    required this.onTap,
  });

  final AnimatedSegment<T> segment;
  final double fontSize;
  final double selectedness;

  /// 是否可点击。为 false 时只影响语义 `enabled` 与 GestureDetector 回调，
  /// 不改变任何布局尺寸（整组的禁用视觉由外层 `Opacity` 表达）。
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final textColor = Color.lerp(
      colors.onSurfaceVariant,
      colors.onPrimary,
      selectedness,
    )!;
    return Semantics(
      button: true,
      selected: selectedness > 0.5,
      enabled: enabled,
      // 单选互斥：读屏会把同组选项当 radio 组处理。
      inMutuallyExclusiveGroup: true,
      label: segment.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              segment.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: fontSize,
                height: 1.1,
                color: textColor,
                fontWeight:
                    selectedness > 0.5 ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
