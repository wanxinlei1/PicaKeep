/// 与项目 `lib/components/animated_segmented_control.dart` 同观感的分段控件。
///
/// ## 为什么不直接 import
///
/// 项目组件的 `SegmentedSpringScope` 依赖 `foundation/cover_motion_settings.dart`
/// → `base.dart` 的全局初始化；这份设计稿要求独立可运行、不触碰 appdata。
/// 项目内 `test/preview/_cover_motion/animated_segmented_control.dart` 也是
/// 同样原因的独立副本，这里沿用先例。
///
/// ## 复刻的参数与观感
///
/// * 轨道 `surfaceContainerHighest` + 1px `outlineVariant` 描边；
/// * 默认外形：外圆角 11 / 内圆角 8 / padding 3 / 视觉高 40 / 字号 13；
///   这些尺寸都可由调用方覆盖（顶栏档位分段用 34 高 / 10-7 圆角 / 12 号）；
/// * 默认选中滑块 `primary` 实心，弹簧切换（默认手感：`stiffness = 220 + 680·t²`、
///   阻尼比 `0.50 + 0.45·t`、`t = 0.25`，即 262.5 / 0.6125 / mass 1）；
/// * 默认文字在 `onSurfaceVariant` 与 `onPrimary` 之间按滑块进度插值，
///   选中 600 / 未选 500；reduce-motion 直接跳终态；
/// * 每档可用 [PlazaSegment.selectedColor] / [PlazaSegment.selectedForegroundColor]
///   指定选中色（如档位分段的淡绿 / 紫）。滑块按滑块进度在相邻档颜色间插值，
///   文字按各自档位的选中前景色插值；不传时保持主题 `primary` / `onPrimary`。
/// * 每档还可用 [PlazaSegment.tone] 传入完整色板（轨道底 / 描边 / 滑块 /
///   滑块投影 / 未选与选中文字）：轨道底、描边、未选文字、滑块与投影都按
///   滑块位置在相邻档色板间插值；不传时回落到主题默认（紫白、无投影）。
///
/// 与项目组件的差异（为了本任务的可点区下限）：每项可点区恒为 48 高，轨道
/// 垂直居中；默认字号 13（40 高时比默认 12 略大，中文更清楚）。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import '../tokens.dart';

/// 一个分段项。[key] 可挂在点击层上，方便预览测试按稳定 key 点击。
@immutable
class PlazaSegment<T> {
  const PlazaSegment({
    required this.value,
    required this.label,
    this.key,
    this.selectedColor,
    this.selectedForegroundColor,
    this.tone,
  });

  final T value;
  final String label;
  final Key? key;

  /// 选中时滑块底色；为 null 时用主题 [ColorScheme.primary]。
  final Color? selectedColor;

  /// 选中时文字颜色；为 null 时用主题 [ColorScheme.onPrimary]。
  final Color? selectedForegroundColor;

  /// 整档完整色板（优先于 [selectedColor] / [selectedForegroundColor]）。
  ///
  /// 传入时：轨道底 / 描边 / 未选文字 / 滑块 / 投影 / 选中文字全部走色板，
  /// 并随滑块位置在相邻档间插值。为 null 时回落到主题默认观感（无投影）。
  final PlazaToneColors? tone;
}

class PlazaSegmentedTabs<T> extends StatefulWidget {
  const PlazaSegmentedTabs({
    super.key,
    required this.segments,
    required this.selected,
    this.onChanged,
    this.enabled = true,
    this.semanticGroupLabel,
    this.trackHeight = 40,
    this.trackPadding = 3,
    this.outerRadius = 11,
    this.innerRadius = 8,
    this.fontSize = 13,
    this.labelHorizontalPadding = 4,
  });

  /// 档位（宽度均分）。为空时不渲染内容。要求父级给出有限宽度。
  final List<PlazaSegment<T>> segments;

  final T selected;

  /// 为 null 表示禁用。
  final ValueChanged<T>? onChanged;

  /// 与 [onChanged] 同时为 false 时按 0.5 透明度弱化，点击与语义 tap 均无效。
  final bool enabled;

  /// 读屏给整组的说明，例如「浏览档位」。
  final String? semanticGroupLabel;

  /// 轨道视觉高度（默认 40）；最外层可点区恒为 48，轨道垂直居中。
  final double trackHeight;

  /// 轨道内边距（默认 3）；滑块与轨道之间的缝。
  final double trackPadding;

  /// 轨道外圆角（默认 11）。
  final double outerRadius;

  /// 滑块内圆角（默认 8）。
  final double innerRadius;

  /// 文字字号（默认 13）。
  final double fontSize;

  /// 每档文字左右留白（默认 4；顶栏紧凑态用 2）。
  final double labelHorizontalPadding;

  @override
  State<PlazaSegmentedTabs<T>> createState() => _PlazaSegmentedTabsState<T>();
}

class _PlazaSegmentedTabsState<T> extends State<PlazaSegmentedTabs<T>>
    with SingleTickerProviderStateMixin {
  /// 项目默认手感（SegmentedSpringFeel.defaults = 25）。
  static const double _springT = 0.25;
  static const double _stiffness = 220 + (900 - 220) * _springT * _springT;
  static const double _dampingRatio = 0.50 + 0.45 * _springT;

  static final SpringDescription _spring = SpringDescription(
    mass: 1,
    stiffness: _stiffness,
    damping: 2 * _dampingRatio * math.sqrt(_stiffness),
  );

  late final AnimationController _controller;

  int get _selectedIndex {
    final int index = widget.segments.indexWhere(
      (PlazaSegment<T> segment) => segment.value == widget.selected,
    );
    return index < 0 ? 0 : index;
  }

  double _normalized(int index) {
    final int count = widget.segments.length;
    if (count <= 1) return 0;
    return index.clamp(0, count - 1) / (count - 1);
  }

  bool get _interactive => widget.enabled && widget.onChanged != null;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController.unbounded(vsync: this);
    _controller.value = _normalized(_selectedIndex);
  }

  @override
  void didUpdateWidget(covariant PlazaSegmentedTabs<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final double target = _normalized(_selectedIndex);
    if (widget.segments.length != oldWidget.segments.length) {
      _controller.value = target;
      return;
    }
    if (widget.selected == oldWidget.selected) return;
    if (MediaQuery.maybeDisableAnimationsOf(context) == true) {
      _controller.value = target;
      return;
    }
    _controller.animateWith(
      SpringSimulation(_spring, _controller.value, target, _controller.velocity),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleTap(int index) {
    if (!_interactive || index == _selectedIndex) return;
    widget.onChanged?.call(widget.segments[index].value);
  }

  @override
  Widget build(BuildContext context) {
    final int count = widget.segments.length;
    if (count == 0) return const SizedBox.shrink();

    final ThemeData theme = Theme.of(context);
    final ColorScheme cs = theme.colorScheme;
    final bool enabled = _interactive;
    final double trackHeight = widget.trackHeight;
    final double trackTop = (plazaMinTapTarget - trackHeight) / 2;
    final double trackPadding = widget.trackPadding;

    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: widget.semanticGroupLabel,
      child: Opacity(
        opacity: enabled ? 1 : 0.5,
        alwaysIncludeSemantics: true,
        child: SizedBox(
          height: plazaMinTapTarget,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final double width = constraints.maxWidth;
              return AnimatedBuilder(
                animation: _controller,
                builder: (BuildContext context, Widget? child) {
                  final double maxPosition = (count - 1).toDouble();
                  final double position =
                      (_controller.value * maxPosition).clamp(0.0, maxPosition);
                  final double innerWidth =
                      width - trackPadding * 2 - 2; // 2 = 轨道左右各 1px 描边
                  final double segmentWidth = innerWidth / count;
                  // 整档色板：在相邻档的色板之间按滑块进度插值；未指定色板
                  // 的档位回落到主题默认（紫白、无投影），保持旧观感。
                  final int leftIndex = position.floor().clamp(0, count - 1);
                  final int rightIndex =
                      (leftIndex + 1).clamp(0, count - 1);
                  final double colorBlend =
                      (position - leftIndex).clamp(0.0, 1.0);
                  PlazaToneColors toneOf(PlazaSegment<T> segment) =>
                      segment.tone ??
                      PlazaToneColors(
                        trackColor: cs.surfaceContainerHighest,
                        borderColor: cs.outlineVariant,
                        thumbColor: segment.selectedColor ?? cs.primary,
                        thumbShadowColor: Colors.transparent,
                        inactiveForegroundColor: cs.onSurfaceVariant,
                        selectedForegroundColor:
                            segment.selectedForegroundColor ?? cs.onPrimary,
                      );
                  final PlazaToneColors leftTone =
                      toneOf(widget.segments[leftIndex]);
                  final PlazaToneColors rightTone =
                      toneOf(widget.segments[rightIndex]);
                  final PlazaToneColors activeTone = PlazaToneColors(
                    trackColor: Color.lerp(
                      leftTone.trackColor,
                      rightTone.trackColor,
                      colorBlend,
                    )!,
                    borderColor: Color.lerp(
                      leftTone.borderColor,
                      rightTone.borderColor,
                      colorBlend,
                    )!,
                    thumbColor: Color.lerp(
                      leftTone.thumbColor,
                      rightTone.thumbColor,
                      colorBlend,
                    )!,
                    thumbShadowColor: Color.lerp(
                      leftTone.thumbShadowColor,
                      rightTone.thumbShadowColor,
                      colorBlend,
                    )!,
                    inactiveForegroundColor: Color.lerp(
                      leftTone.inactiveForegroundColor,
                      rightTone.inactiveForegroundColor,
                      colorBlend,
                    )!,
                    selectedForegroundColor: Color.lerp(
                      leftTone.selectedForegroundColor,
                      rightTone.selectedForegroundColor,
                      colorBlend,
                    )!,
                  );
                  final Color sliderColor = activeTone.thumbColor;
                  final Color inactiveLabelColor =
                      activeTone.inactiveForegroundColor;
                  final Color sliderShadowColor =
                      activeTone.thumbShadowColor;
                  final List<BoxShadow>? sliderShadows =
                      sliderShadowColor.a == 0
                          ? null
                          : <BoxShadow>[
                              BoxShadow(
                                color: sliderShadowColor,
                                blurRadius: 8,
                                offset: const Offset(0, 2),
                              ),
                            ];
                  final List<Widget> labels = <Widget>[];
                  final List<Widget> hitAreas = <Widget>[];
                  for (int index = 0; index < count; index++) {
                    final PlazaSegment<T> segment = widget.segments[index];
                    final double selectedness =
                        (1 - (position - index).abs()).clamp(0.0, 1.0);
                    final Color textColor = Color.lerp(
                      inactiveLabelColor,
                      toneOf(segment).selectedForegroundColor,
                      selectedness,
                    )!;
                    labels.add(
                      Expanded(
                        child: ExcludeSemantics(
                          child: Center(
                            child: Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: widget.labelHorizontalPadding,
                              ),
                              child: Text(
                                segment.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: (theme.textTheme.labelLarge ??
                                        const TextStyle())
                                    .copyWith(
                                  fontSize: widget.fontSize,
                                  height: 1.1,
                                  letterSpacing: 0.1,
                                  fontWeight: selectedness > 0.5
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: textColor,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                    hitAreas.add(
                      Expanded(
                        child: KeyedSubtree(
                          key: segment.key,
                          child: Semantics(
                            button: true,
                            selected: index == _selectedIndex,
                            enabled: enabled,
                            inMutuallyExclusiveGroup: true,
                            label: segment.label,
                            onTap: enabled ? () => _handleTap(index) : null,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: enabled ? () => _handleTap(index) : null,
                              child: const SizedBox.expand(),
                            ),
                          ),
                        ),
                      ),
                    );
                  }
                  return Stack(
                    clipBehavior: Clip.none,
                    children: <Widget>[
                      // 轨道。
                      Positioned(
                        left: 0,
                        right: 0,
                        top: trackTop,
                        height: trackHeight,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: activeTone.trackColor,
                            borderRadius:
                                BorderRadius.circular(widget.outerRadius),
                            border: Border.all(color: activeTone.borderColor),
                          ),
                        ),
                      ),
                      // 选中滑块（位置由弹簧驱动）。
                      Positioned(
                        left: trackPadding + 1 + segmentWidth * position,
                        top: trackTop + trackPadding,
                        width: segmentWidth,
                        height: trackHeight - trackPadding * 2,
                        child: DecoratedBox(
                          key: const ValueKey<String>(
                            'plaza-segmented-indicator',
                          ),
                          decoration: BoxDecoration(
                            color: sliderColor,
                            borderRadius:
                                BorderRadius.circular(widget.innerRadius),
                            boxShadow: sliderShadows,
                          ),
                        ),
                      ),
                      // 文字层（只做视觉，语义由点击层给）。
                      Positioned(
                        left: 0,
                        right: 0,
                        top: trackTop,
                        height: trackHeight,
                        child: Row(children: labels),
                      ),
                      // 点击层：整格 48 高，含轨道上下的留白。
                      Positioned.fill(
                        child: Row(children: hitAreas),
                      ),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }
}
