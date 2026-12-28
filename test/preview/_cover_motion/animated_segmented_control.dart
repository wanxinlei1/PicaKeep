/// 圆角方形、带滑动指示器的多档切换开关（替换 `SegmentedButton`）。
///
/// 用户反馈原话：「这种条的样式需要改，我要那种圆角方形的带切换动效的多档
/// 切换开关。」——要的是：
/// - 外框是**圆角方形**（不是 Material 默认的胶囊连体）；
/// - 选中项是一块**圆角方块**指示器，切换时在档位之间滑动；
/// - 文字颜色/字重跟着渐变。
///
/// 后续反馈：「这个多档按钮的切换动效还是差点意思……你先做图里这种动效」
/// （参考图是**弹簧物理**）→ 指示器改成 [SpringSimulation] 驱动：带轻微
/// overshoot 的 Q 弹手感，且**手感可调**（见 [SegmentedSpringFeel]）。
///
/// ## 为什么自己写而不是改 `SegmentedButton` 的 style
///
/// `SegmentedButton` 的选中态是「给那一格套一层 border/背景」，切换时是**瞬切**
/// 而不是滑动；它的形状也固化为「连体胶囊 + 首尾圆角」。把这两点都改掉等于
/// 重写，所以直接做一个受控小组件。
///
/// ## 动效（弹簧）
///
/// - 指示器位置由 `_controller` 驱动，值是**归一化 0..1**（当前档/(档数-1)），
///   不是档位索引：`AnimationController` 默认上界是 1，用索引当值会被 clamp 死，
///   第 3 档往后就再也动不了（用户实测「只有前两档有指示」）；
/// - 切换时用 `animateWith(SpringSimulation(...))`：**从当前位置 + 当前速度**
///   继续，所以中途再点一下是平滑打断（不跳回），而不是重新起一段缓动；
/// - 弹簧单位是「归一化位置/秒」，同一套参数在 3–6 档上都成立；
/// - overshoot 允许：控制器是 `unbounded`，`pos` 会被 clamp 在轨道内，
///   **文字颜色用 clamp 后的进度**（否则过冲时颜色会越界抖动）；
/// - 系统「减动态效果」开启时直接跳到终态。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

/// 分段控件指示器的**切换手感**（0–100，越大越紧越脆、越小越弹越慢）。
///
/// 映射思路：固定 `mass = 1`，把滑条映射到「固有频率 + 阻尼比」这两个**物理量**
/// 上，而不是分别线性映射 stiffness/damping —— 否则阻尼比会随 stiffness 漂：
///
/// - stiffness：220 → 900（`t²` 缓入，低段更细腻，高段更干脆）；
/// - 阻尼比 ζ：0.50（明显回弹）→ 0.95（几乎不弹）；
/// - damping = 2ζ√(k·m)。
///
/// 默认值 **25**（用户在调参页定下来的）≈ `k≈263、c≈19.8、ζ≈0.61` ——
/// overshoot 约 +8.8% 行程、约 795ms 收敛，就是用户要的「Q 弹但不晃」。
@immutable
class SegmentedSpringFeel {
  const SegmentedSpringFeel(this.value);

  /// 滑条值（0–100）。
  final double value;

  /// 默认手感（25 = 用户调定的「Q 弹」档）。
  static const SegmentedSpringFeel defaults = SegmentedSpringFeel(25);

  /// 滑条范围。
  static const double min = 0;
  static const double max = 100;

  /// 归一化 0..1。
  double get t => (value.clamp(min, max)) / 100;

  /// 刚度：低段更软更慢，高段更硬更快（`t²` 让低段变化更细腻）。
  double get stiffness => 220 + (900 - 220) * (t * t);

  /// 阻尼比：0.50（弹）→ 0.95（不弹）。
  double get dampingRatio => 0.50 + 0.45 * t;

  /// 质量固定 1（可调的话用户很难建立手感直觉）。
  double get mass => 1;

  /// 阻尼系数 c = 2ζ√(k·m)。
  double get damping => 2 * dampingRatio * math.sqrt(stiffness * mass);

  /// 交给 [SpringSimulation] 的描述。
  SpringDescription get spring => SpringDescription(
        mass: mass,
        stiffness: stiffness,
        damping: damping,
      );

  /// 收敛时长的**保守上限**（动画控制器用它做兜底；弹簧通常会自己提前停）。
  ///
  /// 依据：欠阻尼二阶系统的包络衰减到 0.1% 约需 `6.9 / (ζ·ωn)` 秒，
  /// `ωn = √(k/m)`。加 100ms 余量，避免 `animateWith` 因容差判定悬在末尾。
  Duration get settleUpperBound {
    final double omega = math.sqrt(stiffness / mass);
    final double seconds = 6.9 / (dampingRatio * omega) + 0.1;
    return Duration(microseconds: (seconds * 1e6).round());
  }

  SegmentedSpringFeel copyWith({double? value}) =>
      SegmentedSpringFeel(value ?? this.value);

  @override
  bool operator ==(Object other) =>
      other is SegmentedSpringFeel && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() =>
      'SegmentedSpringFeel(${value.toStringAsFixed(0)}, k=${stiffness.toStringAsFixed(0)}, '
      'c=${damping.toStringAsFixed(1)})';
}

/// 给子树里的所有 [AnimatedSegmentedControl] 提供统一手感（全局生效）。
///
/// 用 InheritedWidget 而不是每个调用点传参：分段控件在预览里出现 4 处（模式条、
/// 入场版本条、设置页两组），逐个传参会让「改手感忘改一处」变成常驻风险。
class SegmentedSpringScope extends InheritedWidget {
  const SegmentedSpringScope({
    super.key,
    required this.feel,
    required super.child,
  });

  final SegmentedSpringFeel feel;

  /// 取最近的手感；没有 scope 时退回 [SegmentedSpringFeel.defaults]。
  static SegmentedSpringFeel of(BuildContext context) {
    final SegmentedSpringScope? scope =
        context.dependOnInheritedWidgetOfExactType<SegmentedSpringScope>();
    return scope?.feel ?? SegmentedSpringFeel.defaults;
  }

  @override
  bool updateShouldNotify(SegmentedSpringScope oldWidget) =>
      oldWidget.feel != feel;
}

/// 指器的稳定 Key（一次性测试按它读当前 `left` 与宽度，验证 overshoot）。
const Key segmentedControlIndicatorKey =
    ValueKey<String>('segmented-control-indicator');

/// 一个档位。
@immutable
class AnimatedSegment<T> {
  const AnimatedSegment({required this.value, required this.label});

  final T value;
  final String label;
}

/// 圆角方形多档切换开关（受控）。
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
    this.duration = const Duration(milliseconds: 220),
    this.curve = Curves.easeOutCubic,
    this.padding = 3,
  });

  /// 档位（3–6 个；宽度均分）。
  final List<AnimatedSegment<T>> segments;

  /// 当前选中档。
  final T selected;

  /// 点击某档时回调。为 null 表示**禁用**（控件仍显示，但不响应点击）。
  final ValueChanged<T>? onChanged;

  /// 控件总高。
  final double height;

  /// 文字字号。
  final double fontSize;

  /// 外框圆角（圆角方形，不是胶囊）。
  final double outerRadius;

  /// 选中指示器圆角。
  final double innerRadius;

  /// 保留的历史参数：**弹簧动效不再使用**它（留着是为了不改调用点签名）。
  final Duration duration;

  /// 保留的历史参数：**弹簧动效不再使用**它。
  final Curve curve;

  /// 外框内边距（指示器与外框之间的缝）。
  final double padding;

  @override
  State<AnimatedSegmentedControl<T>> createState() =>
      _AnimatedSegmentedControlState<T>();
}

class _AnimatedSegmentedControlState<T>
    extends State<AnimatedSegmentedControl<T>>
    with SingleTickerProviderStateMixin {
  /// 指示器位置控制器：**归一化 0..1**（落到第几档的百分比）。
  ///
  /// ⚠️ 绝不能把索引 0..count-1 直接当 controller 值：`AnimationController`
  /// 默认 `upperBound = 1`，`value` 会被 clamp 到 1 —— 指示器只到得了第 2 档。
  ///
  /// `unbounded` 不够：弹簧会越过目标（overshoot），上下界必须放开，否则回弹
  /// 会被裁掉（视觉上「到了就不动」，Q 弹感消失）。留 ±30% 行程的余量：
  /// 既不会削平弹簧，也不至于因为极端参数跑到离谱的位置（超出轨道部分在
  /// `build` 里 clamp）。
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
    value: _normFor(_indexOf(widget.selected)),
    lowerBound: -0.3,
    upperBound: 1.3,
  );

  int get _segmentCount => widget.segments.length;

  /// 档位索引 → 控制器值：`index / (count - 1)`。
  double _normFor(int index) {
    final int count = _segmentCount;
    if (count <= 1) return 0;
    return index.clamp(0, count - 1) / (count - 1);
  }

  int _indexOf(T value) {
    final int index = widget.segments
        .indexWhere((AnimatedSegment<T> s) => s.value == value);
    return index < 0 ? 0 : index;
  }

  @override
  void didUpdateWidget(covariant AnimatedSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final int target = _indexOf(widget.selected);
    final double targetNorm = _normFor(target);
    // 档位数变了：「归一化值 → 索引」的映射跟着变，直接落位（否则会滑到
    // 一个与选中档无关的位置）。档数在预览里是固定的，属兜底。
    if (widget.segments.length != oldWidget.segments.length) {
      _controller.value = targetNorm;
      return;
    }
    if (widget.selected == oldWidget.selected) return;
    final bool reduce =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduce) {
      _controller.value = targetNorm;
      return;
    }
    _animateTo(targetNorm);
  }

  /// 用弹簧把指示器推到 [targetNorm]。
  ///
  /// 关键点是 **从当前位置 + 当前速度** 继续：
  /// - 中途再点一下 = 打断在飞的弹簧，从「此刻位置 + 此刻速度」重新发给目标，
  ///   观感是「顺势拐过去」而不是「顿一下再重来」；
  /// - 速度也要换算：控制器值是归一化的，`_controller.velocity` 正好是
  ///   「归一化位置/秒」，可以直接交给 `SpringSimulation`（单位一致）。
  void _animateTo(double targetNorm) {
    final SegmentedSpringFeel feel = SegmentedSpringScope.of(context);
    final double velocity = _controller.velocity;
    _controller.animateWith(
      SpringSimulation(feel.spring, _controller.value, targetNorm, velocity),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final int count = widget.segments.length;
    if (count == 0) return const SizedBox.shrink();

    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double total = constraints.maxWidth;
          final double inner = total - widget.padding * 2;
          final double segmentWidth = inner / count;

          return AnimatedBuilder(
            animation: _controller,
            builder: (BuildContext context, Widget? _) {
              // 控制器是归一化值，乘回索引范围才是「指示器落在第几档」的
              // 小数索引（count == 1 时 maxPos 为 0，固定停在第 0 档）。
              final double maxPos = (count - 1).toDouble();
              // 弹簧会过冲；位置 clamp 在轨道内（允许在中档之间过冲，
              // 但不许把指示器推出发条外面）。
              final double pos =
                  (_controller.value * maxPos).clamp(0.0, maxPos);
              // 文字颜色用**未 clamp 到轨道内**的原始进度再 clamp 0..1：
              // 过冲时「下一档」的文字会略微提前亮起来又退回去，这正是
              // Q 弹的一部分；champ 在 0..1 是为了颜色不进非法区间。
              final double rawPos = _controller.value * maxPos;
              return DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(widget.outerRadius),
                  border: Border.all(
                    color: colorScheme.outlineVariant.withValues(alpha: 0.7),
                  ),
                ),
                child: Stack(
                  children: <Widget>[
                    // 选中指示器：圆角方块，位置随弹簧滑动。
                    Positioned(
                      key: segmentedControlIndicatorKey,
                      left: widget.padding + segmentWidth * pos,
                      top: widget.padding,
                      width: segmentWidth,
                      height: widget.height - widget.padding * 2,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: colorScheme.primary,
                          borderRadius:
                              BorderRadius.circular(widget.innerRadius),
                          boxShadow: <BoxShadow>[
                            BoxShadow(
                              color:
                                  colorScheme.primary.withValues(alpha: 0.18),
                              blurRadius: 4,
                              offset: const Offset(0, 1),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // 文字行：每档占均分宽度，点击切换。
                    Row(
                      children: <Widget>[
                        for (int i = 0; i < count; i++)
                          Expanded(
                            child: _SegmentTapArea(
                              label: widget.segments[i].label,
                              fontSize: widget.fontSize,
                              // 选中态由「指示器离本档多近」决定 → 切换时文字
                              // 颜色平滑过渡，而不是瞬变。
                              selectedness:
                                  (1 - (rawPos - i).abs()).clamp(0.0, 1.0),
                              onTap: () {
                                final ValueChanged<T>? cb = widget.onChanged;
                                if (cb == null) return;
                                final T value = widget.segments[i].value;
                                if (value == widget.selected) return;
                                cb(value);
                              },
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// 单档的点击区 + 文字（文字颜色按 [selectedness] 在 onPrimary 与 onSurface 之间插值）。
class _SegmentTapArea extends StatelessWidget {
  const _SegmentTapArea({
    required this.label,
    required this.fontSize,
    required this.selectedness,
    required this.onTap,
  });

  final String label;
  final double fontSize;

  /// 0 = 未选中，1 = 完全选中（用于颜色插值，支持动画中间值）。
  final double selectedness;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final Color textColor = Color.lerp(
      colorScheme.onSurfaceVariant,
      colorScheme.onPrimary,
      selectedness,
    )!;
    return Semantics(
      button: true,
      selected: selectedness > 0.5,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: fontSize,
                height: 1.1,
                color: textColor,
                fontWeight: selectedness > 0.5
                    ? FontWeight.w600
                    : FontWeight.w500,
              ),
            ),
          ),
        ),
      ),
    );
  }
}