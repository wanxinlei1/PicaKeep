// iOS 视觉的圆形开关：纯自绘，不依赖任何业务代码，只取 `Theme.of(context).colorScheme`
// 与 `MediaQuery` / 平台无障碍开关，因此可以放进 `lib/components/` 给任意页面复用。
//
// 来源：本组件先在 `test/ui_preview/ios_switch/ios_switch.dart` 里随交互预览一起
// 开发并通过三轮独立审查（形态、动效、禁用态合成、降动效双判据、热区），随后按
// `docs/计划/round-01/93-计划-iOS圆形开关组件与交互预览.md` 搬进正式组件目录。
// 搬迁只改文件头注释，实现与 API 一个字没改——审查通过的是这份代码本身，
// 改逻辑就得重走一遍那三轮验证。预览入口仍在
// `test/ui_preview/ios_switch/preview.dart`（已改为 import 本文件），原目录里的
// `ios_switch.dart` 已改成对本文件的 re-export，保证全仓只有一份实现、不会漂移。
//
// 首个接入方：`lib/pages/settings/comic_sources_settings.dart` 的源标题行开关。
//
// 设计形态（对照用户给的 I/O 视觉稿）：
//   关闭 = 大圆环 + 居中小圆环（同心双环，中间留一圈负空间）；
//   开启 = 大圆环 + 居中粗竖条（两端全圆角）。
// 两个状态都是「线」构成的，所以观感由线宽 / 半径 / 颜色三件事共同决定，
// 动效也围绕这三条展开：双环塌缩 → 竖条从中心长出。
//
// 为什么现在不再写「不落进 lib/」：当时的理由是"新组件要能独立预览、独立测试，
// 不反向依赖页面层"，这条约束现在依然成立（本文件不 import 任何 `lib/` 下的
// 其它文件，只依赖 Flutter SDK），所以搬进 `lib/components/` 反而更正确：
// 正式组件就该住在 lib/ 里，`test/` 只放测试与预览入口。
//
// 动效语义：
//   * 点击 280ms easeOutCubic（可改），开/关对称；
//   * 点按瞬间有 1.06 → 1.0 的脉冲，用同一条投影值的派生量计算，因此连点可
//     打断、从当前进度续跑，不会叠出两套动画；
//   * 关闭→开启时内核做一次「塌缩再长出」：小圆环收缩淡出，竖条从与内圆等高
//     的短条纵向拉长、再横向收窄到目标宽，读起来像圆被压扁成条；
//   * 拖拽只做角度跟随（上限 120°），<40° 回弹关、>80° 吸附开，松手用
//     SpringSimulation 收尾并允许微过冲；
//   * 系统「减弱动态效果」开启时，所有过渡直接跳终态，不花时间也不留半截状态。
//
// 无障碍：外层语义 box 自报 toggled / enabled / label，并带 onTap；
// 触控热区不小于 hitTarget（默认 48dp，硬下限 44dp），视觉尺寸与热区解耦，
// 所以 36 / 44 档位不会被撑胖，也不会因为视觉变小而丢掉可点性。
//
// 禁用态：用 Layer 上的同色遮罩压到 38% 不透明度，而不是把内部颜色逐个算一遍，
// 这样描边、光晕、阴影会一起变暗，保持一致。
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

/// 开关尺寸档位。
///
/// 这里存的只是**视觉外径**（dp），热区不在档位里：热区由 [CircularIotToggle.hitTarget]
/// 单独给（默认 48），build 时取 `max(hitTarget, size, 44)`。所以任何档位都不会让
/// 可点区域低于 44，视觉想多小都可以——两者解耦正是为了让「列表行里挤得下」与
/// 「手指点得中」不必互相让步（见文件头「无障碍」一段）。
class CircularIotToggleSize {
  const CircularIotToggleSize._();

  /// 极小档：给**宽度最吃紧**的并排场景用（漫画源标题行里开关与图标按钮同排）。
  ///
  /// 视觉 36dp，比 [compact] 再小一档。⚠️ 这不是一个「新的最小可点尺寸」：36dp 的
  /// 视觉圆本身低于触控下限，真正兜底的是热区——组件内部取
  /// `max(hitTarget, size, 44)`，默认 `hitTarget = 48`，所以可点区域仍是 48dp。
  /// 调用方**不要**为了配合它去调小 `hitTarget`，那会真的把无障碍兜底压掉。
  ///
  /// 图形比例与其它档位共用同一支画笔，小到 36 时线宽仍按 `radius * 0.115` 有下限
  /// （`max(2.2, …)`），不会糊成一根粗线。
  static const double compactSmall = 36;

  /// 紧凑档：列表行内开关。
  static const double compact = 44;

  /// 常规档：与 iOS 开关同量级，默认值。
  static const double regular = 56;

  /// 强调档：设置页主开关。
  static const double large = 72;

  /// 展示档：预览页大演示。
  static const double display = 96;

  /// 预览页按顺序展示的档位（从小到大）。
  static const List<double> presets = <double>[
    compactSmall,
    compact,
    regular,
    large,
    display,
  ];
}

/// 无限定的「I/O 圆形开关」。
///
/// 受控组件：状态由调用方持有，`onChanged` 为 null 即禁用。
///
/// ```dart
/// CircularIotToggle(
///   value: _on,
///   onChanged: (v) => setState(() => _on = v),
/// )
/// ```
class CircularIotToggle extends StatefulWidget {
  const CircularIotToggle({
    super.key,
    required this.value,
    this.onChanged,
    this.size = CircularIotToggleSize.regular,
    this.accentColor,
    this.duration = const Duration(milliseconds: 280),
    this.enableHaptics = true,
    this.enablePressPulse = true,
    this.enableGlow = true,
    this.enableDrag = true,
    this.semanticLabel,
    this.hitTarget = 48,
  });

  /// 当前是否开启。
  final bool value;

  /// 切换回调；为 null 时禁用。
  final ValueChanged<bool>? onChanged;

  /// 视觉外径（dp），见 [CircularIotToggleSize]。
  final double size;

  /// 开启态主色；为 null 时取 `ColorScheme.primary`。
  final Color? accentColor;

  /// 一次完整切换的时长。
  final Duration duration;

  /// 是否触发触觉反馈。
  final bool enableHaptics;

  /// 是否播放点按脉冲。
  final bool enablePressPulse;

  /// 是否在开启态绘制外圈光晕。
  final bool enableGlow;

  /// 是否允许纵向拖拽切换（关闭后只响应点击）。
  final bool enableDrag;

  /// 无障碍朗读的补充说明。
  final String? semanticLabel;

  /// 最小触控热区（dp）。
  final double hitTarget;

  @override
  State<CircularIotToggle> createState() => _CircularIotToggleState();
}

class _CircularIotToggleState extends State<CircularIotToggle>
    with TickerProviderStateMixin {
  /// 主投影值：0 = 关，1 = 开。拖拽与动画都直接读写它。
  late final AnimationController _value;

  /// 拖拽倾斜角（-1 → -120°，1 → +120°）。
  late final AnimationController _tilt;

  /// 点按脉冲：0（最大）→ 1（无）。
  late final AnimationController _pulse;

  bool _dragging = false;
  // 以便键盘可达性，且后续若要加悬停反馈可直接使用。

  double _peakTilt = 0;

  /// 指针是否按下中（用于区分点按与拖动）。
  bool _tracking = false;

  /// 拖拽平面尺寸（鼠标 / 触控板时非空），换算倾斜量用；空表示用视觉直径估算。
  Size? _dragPlane;

  /// 本次按下是否来自鼠标 / 触控板（决定拖拽行程）。
  bool _pointerDeviceIsMouse = false;
  Offset _pointerDownAt = Offset.zero;
  Duration _pointerDownStamp = Duration.zero;
  double _lastPointerDy = 0;

  bool get _enabled => widget.onChanged != null;

  @override
  void initState() {
    super.initState();
    _value = AnimationController(
      vsync: this,
      duration: widget.duration,
      value: widget.value ? 1 : 0,
    );
    _tilt = AnimationController.unbounded(vsync: this);
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 1,
    );
  }

  @override
  void didUpdateWidget(covariant CircularIotToggle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.duration != oldWidget.duration) {
      _value.duration = widget.duration;
    }
    if (widget.value == oldWidget.value) return;
    // 拖拽中不打断：松手时由拖拽逻辑自己收尾。
    if (_dragging) return;
    _animateTo(widget.value ? 1 : 0);
  }

  @override
  void dispose() {
    _value.dispose();
    _tilt.dispose();
    _pulse.dispose();
    super.dispose();
  }

  /// 降级判据：媒体查询或平台无障碍开关任一命中即视为「减弱动态效果」。
  bool get _reduceMotion =>
      MediaQuery.maybeDisableAnimationsOf(context) == true ||
      WidgetsBinding
          .instance.platformDispatcher.accessibilityFeatures.disableAnimations;

  void _animateTo(double target, {double velocity = 0}) {
    if (_reduceMotion) {
      _value.value = target;
      return;
    }
    if (velocity.abs() > 4) {
      _value.animateWith(
        SpringSimulation(
          const SpringDescription(mass: 1, stiffness: 420, damping: 26),
          _value.value,
          target,
          velocity,
        ),
      );
      return;
    }
    _value.animateTo(target, curve: Curves.easeOutCubic);
  }

  void _playPulse() {
    if (!widget.enablePressPulse || _reduceMotion) return;
    _pulse
      ..value = 0
      ..animateTo(1, curve: Curves.easeOutQuad);
  }

  void _commit(bool next) {
    if (next == widget.value) return;
    widget.onChanged?.call(next);
  }

  void _handleTap() {
    if (!_enabled) return;
    if (widget.enableHaptics) HapticFeedback.lightImpact();
    _playPulse();
    _commit(!widget.value);
  }

  // ---------------------------------------------------------------------------
  // 手势：用原生 Listener 读指针，而不是 GestureDetector。
  //
  // 原因（测试实测）：GestureDetector 的 onTap 与 onVerticalDrag* 同挂时，
  // 一次短拖也可能被判成 tap，拖拽与点按互相抢；而 Listener 只看指针本身，
  // 测试里也不用对齐手势竞技场。这里自己判定：位移超过 [_dragSlop] 才进入拖动，
  // 松手时若从未进入拖动就按点按处理。
  //
  // 用纵向（而非横向）是有意的：纵向与横向滚动手势冲突最少，长列表里也能用。
  // ---------------------------------------------------------------------------

  static const double _dragSlop = 4;

  /// 拖动平面：把每次移动按平面尺寸换算成倾斜量（0..1 = 0..120°）。
  /// 纵向正常可用；平面尺寸缺失时退回用视觉直径估算。
  double get _dragSpan {
    final plane = _dragPlane;
    final longitudinal = plane == null
        ? math.max(widget.size, 16.0)
        : math.max(plane.height, 1.0);
    return math.max(longitudinal * 2 / 3, 8.0);
  }

  /// 指针按下时的平面尺寸：鼠标 / 触控板用更长的拖动行程，
  /// 触屏用视觉直径估算（指尖移动距离短，拖动会更跟手）。
  Size? get _planeSize => _pointerDeviceIsMouse ? const Size(180, 180) : null;

  void _onPointerDown(PointerDownEvent event) {
    if (!_enabled) return;
    _pointerDeviceIsMouse = event.kind == PointerDeviceKind.mouse ||
        event.kind == PointerDeviceKind.trackpad;
    _dragPlane = _planeSize;
    _tracking = true;
    _pointerDownAt = event.localPosition;
    _lastPointerDy = event.localPosition.dy;
    _pointerDownStamp = event.timeStamp;
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (!_tracking) return;
    if (!_dragging) {
      if ((event.localPosition - _pointerDownAt).distance < _dragSlop) return;
      if (!widget.enableDrag) {
        // 允许拖拽 := false 时把移动当成「离开点击」：直接取消，不和点击抢。
        _tracking = false;
        return;
      }
      _dragging = true;
      _peakTilt = 0;
      _tilt.value = 0;
    }
    // 1.0 倾斜量 == 120°，即拖满 2/3 拖拽平面的位移。
    final dy = event.localPosition.dy - _lastPointerDy;
    _lastPointerDy = event.localPosition.dy;
    final next = (_tilt.value + dy / _dragSpan).clamp(-1.0, 1.0);
    _tilt.value = next;
    if (next.abs() > _peakTilt.abs()) _peakTilt = next;
  }

  void _onPointerUp(PointerUpEvent event) {
    if (!_tracking) return;
    _tracking = false;
    if (!_dragging) {
      _handleTap();
      return;
    }
    _dragging = false;
    // PointerUpEvent 不带速度；用按下到抬起的总位移估一个纵向速度，
    // 只用来在「中间地带」判方向，精度要求不高。
    final elapsed = event.timeStamp - _pointerDownStamp;
    final dy = event.localPosition.dy - _pointerDownAt.dy;
    final velocity = elapsed.inMicroseconds <= 0
        ? 0.0
        : dy / (elapsed.inMicroseconds / Duration.microsecondsPerSecond);
    _settleDrag(velocity);
  }

  void _onPointerCancel(PointerCancelEvent event) {
    _tracking = false;
    _dragging = false;
    _peakTilt = 0;
    _tilt.value = 0;
  }

  /// 松手收尾：上拖（倾斜量为正）= 开，下拖（倾斜量为负）= 关。
  ///
  /// 方向约定的依据是手势直觉：往上「抬起来」是开、往下「按下去」是关。
  /// 倾斜量本身按屏幕坐标记（向下为正），所以判断前先取反，避免反直觉。
  void _settleDrag(double velocityY) {
    // 角度阈值换算成归一化倾斜量：40° / 120° ≈ 0.333，80° / 120° ≈ 0.667。
    const onThreshold = 0.667;
    const offThreshold = 0.333;
    // 速度按「拖拽平面每秒」归一化，避免不同尺寸下阈值不一致。
    final speed = velocityY / (900 * (_dragSpan / 40));
    // 统一成「正值 = 想开」的正交方向：上拖为正。
    final pull = -_peakTilt;
    final flick = -speed;
    double target = widget.value ? 1 : 0;
    if (pull >= onThreshold) {
      target = 1;
    } else if (pull <= -onThreshold) {
      target = 0;
    }
    // 没越过吸附区的中间地带：认松手方向；速度足够大也认。
    if (pull.abs() > offThreshold || flick.abs() > 1) {
      final direction = flick.abs() > 1 ? flick : pull;
      target = direction > 0 ? 1 : 0;
    }
    // 以「已提交的 value」为基准判断是否真的需要切换，而不是动画进度：
    // 点击切换动画还没跑完时立刻拖拽，进度仍偏向旧值，用进度判断会误判方向。
    final armed = widget.value ? 1 : 0;
    // 注意：这里一定先复位拖拽状态再回调，否则父组件 setState 触发的
    // didUpdateWidget 会被当成「拖拽进行中」而跳过动画同步。
    _peakTilt = 0;
    _dragPlane = null;
    if (target != armed) {
      if (widget.enableHaptics) HapticFeedback.selectionClick();
      _playPulse();
      _commit(target == 1);
    }
    _animateTo(target.toDouble(), velocity: speed);
    if (_reduceMotion) {
      _tilt.value = 0;
    } else {
      _tilt.animateTo(
        0,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final accent = widget.accentColor ?? cs.primary;
    final visual = math.max(widget.size, 16.0);
    final target = math.max(widget.hitTarget, math.max(visual, 44.0));

    // 禁用态：用标准的 Opacity 合成，把整组图形（含光晕）压到 38%。
    // 这是 Flutter 的标准做法，语义正确：圆外透明区域仍然透明，
    // 不会像 canvas 内部 colorFilter 那样把"常量色"当源色去混。
    const double disabledOpacity = 0.38;
    final opacity = _enabled ? 1.0 : disabledOpacity;

    return Semantics(
      container: true,
      button: true,
      enabled: _enabled,
      toggled: widget.value,
      label: widget.semanticLabel,
      onTap: _enabled ? _handleTap : null,
      child: MouseRegion(
        cursor: _enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: Focus(
          canRequestFocus: _enabled,
          onKeyEvent: _handleKeyEvent,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _enabled ? _onPointerDown : null,
            onPointerMove: _enabled ? _onPointerMove : null,
            onPointerUp: _enabled ? _onPointerUp : null,
            onPointerCancel: _enabled ? _onPointerCancel : null,
            child: SizedBox(
              width: target,
              height: target,
              child: Opacity(
                opacity: opacity,
                child: AnimatedBuilder(
                  animation:
                      Listenable.merge(<Listenable>[_value, _tilt, _pulse]),
                  builder: (context, _) {
                    // 弹簧可能把投影值推过 1：颜色与几何都钳制到 0~1，
                    // 只让「多出来的那一点」变成轻微放大，避免图形打爆。
                    final raw = _value.value;
                    final t = raw.clamp(0.0, 1.0);
                    final overshoot =
                        math.max(0.0, math.max(raw - 1, -raw)).clamp(0.0, 0.1);
                    final pulse = widget.enablePressPulse
                        ? 1 + 0.06 * (1 - Curves.easeOut.transform(_pulse.value))
                        : 1.0;
                    return CustomPaint(
                      size: Size(target, target),
                      painter: _IotTogglePainter(
                        progress: t,
                        scale: pulse * (1 + overshoot * 0.6),
                        tilt: _tilt.value * math.pi * 120 / 180,
                        accent: accent,
                        // 盘底：取中浅灰，既能在 surfaceContainerLow 卡片上看出边界
                        // （纯白盘几乎不可见，审查指出过），又不会深到和符号一起
                        // 糊成"靶心"。深浅由 onSurface 低透明度叠加，
                        // 保证亮/暗两套主题下都是"比背景略深一点点"。
                        discOff:
                            cs.onSurface.withValues(alpha: dark ? 0.10 : 0.06),
                        // 环与符号：关闭 = 中灰（能读清但不抢戏），开启 = 主题色。
                        barOff: cs.onSurfaceVariant.withValues(alpha: 0.62),
                        dark: dark,
                        glowEnabled: widget.enableGlow,
                        visualSize: visual,
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 键盘可达性：空格 / 回车切换。这是纯桌面端才用得到的能力，但成本和
  /// 依赖都很小，且与 Semantics 的 onTap 一起构成完整的可达入口。
  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.space &&
        event.logicalKey != LogicalKeyboardKey.enter) {
      return KeyEventResult.ignored;
    }
    if (!_enabled) return KeyEventResult.ignored;
    _handleTap();
    return KeyEventResult.handled;
  }
}

/// 全部图形由这一支画笔绘制：四档尺寸共用同一套比例。
///
/// 绘制顺序只有三层，全部是纯色，没有任何渐变/高光/阴影：
///   1. 内圈柔光（仅开启态渐入，且裁剪在圆内，不外溢）；
///   2. 圆盘底：恒定的浅中性底，不随开关状态变化，只给形状一个"落点"；
///   3. 环与符号：外环 + 内环/竖条，颜色在「中灰 ↔ 主题色」之间插值。
///
/// 为什么是「浅色底盘 + 双环」：
///   * 纯描边（最早一版）：两圈等粗灰线在浅底上糊成一片，又灰又脏；
///   * 实心主色盘（中间一版）：太接近普通圆点按钮，丢掉了用户 I/O 图里的双环语义；
///   * 现在这版取两者中间：盘底永远安静，环与符号承担全部状态语义——
///     关闭是灰双环 o，开启时外环与竖条变成主题色 l。
///     主题色因此只出现在"线和符号"上。
///
/// 注意：禁用态的 38% 褪色由外层 `Opacity` 负责（标准 Flutter 合成），
/// 画笔本身不处理禁用——这样"把常量色当源色去混"的问题从根上不存在。
class _IotTogglePainter extends CustomPainter {
  const _IotTogglePainter({
    required this.progress,
    required this.scale,
    required this.tilt,
    required this.accent,
    required this.discOff,
    required this.barOff,
    required this.dark,
    required this.glowEnabled,
    required this.visualSize,
  });

  final double progress;
  final double scale;
  final double tilt;
  final Color accent;
  final Color discOff;
  final Color barOff;
  final bool dark;
  final bool glowEnabled;
  final double visualSize;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final side = math.min(visualSize, math.min(size.width, size.height));
    final radius = side / 2;

    // 三层语义，全部纯色：
    //   盘底：始终是一层浅中性底，只负责给形状一个"落点"；
    //   环与符号：承担状态对比，关闭=中灰、开启=主题色，用 easeOutCubic 插值；
    //   柔光：仅开启态，且裁剪在圆内。
    final glyphColor = Color.lerp(barOff, accent, _curve(progress)) ?? accent;

    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.rotate(tilt);
    canvas.scale(scale);

    _paintGlow(canvas, radius);
    _paintDisc(canvas, radius);
    _paintGlyph(canvas, radius, glyphColor);

    canvas.restore();
  }

  /// 进度曲线：前 60% 走完大部分颜色变化，手感更「即时」。
  double _curve(double t) => Curves.easeOutCubic.transform(t.clamp(0.0, 1.0));

  /// 外环半径——这也是**底盘与柔光的唯一合法边界**。
  ///
  /// 三处必须共用同一个值：外环描边、底盘填充、柔光裁剪。
  /// 任何一处单独变化都会立刻出现"底盘比环宽出一圈"的问题
  /// （用户截图标注过这个 bug），所以收敛成一个函数，不允许各处自己算。
  static double _outerRingRadius(double radius) => radius * 0.72;

  /// 内圈柔光：**收在圆圈内部**，不向外溢出。
  /// 柔光与底盘统一收在「外环」这条线上，都不超出它。
  ///
  /// 用户明确要求背景不要超过外环（截图标注过底盘多出来的那圈灰）。
  /// 所以两者的半径都用 [_outerRingRadius]，而不是组件外接圆的 radius：
  ///   1. 半径取外环，不再额外加系数；
  ///   2. 绘制前裁剪到该圆内，模糊向外扩散的部分会被裁掉，
  ///      保证任何一点都不会画到外环之外。
  void _paintGlow(Canvas canvas, double radius) {
    if (!glowEnabled || progress <= 0.01) return;
    final glowRadius = _outerRingRadius(radius);
    final strength = progress;
    canvas.save();
    canvas.clipPath(
      Path()..addOval(Rect.fromCircle(center: Offset.zero, radius: glowRadius)),
    );
    canvas.drawCircle(
      Offset.zero,
      glowRadius,
      Paint()
        ..color = accent.withValues(alpha: (dark ? 0.34 : 0.26) * strength)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, glowRadius * 0.40),
    );
    canvas.restore();
  }

  void _paintDisc(Canvas canvas, double radius) {
    // 盘底始终是同一层浅中性底，不随开关变化：它只负责给形状一个"落点"，
    // 状态全部交给环与符号去表达。这样切换时只有线上的颜色在动，视觉更干净。
    //
    // 关键：盘底半径 = 外环半径，**不再比外环大**。之前画到组件外接圆
    // （radius）会多出一圈灰，比外环还宽，用户明确要求收掉。
    // 底盘用低透明度中性色而非纯白，是为了在卡片背景上仍能看出边界。
    canvas.drawCircle(
      Offset.zero,
      _outerRingRadius(radius),
      Paint()..color = discOff,
    );
  }

  void _paintGlyph(Canvas canvas, double radius, Color glyphColor) {
    // 用户 I/O 图的结构：大圆环 + 同心小圆环（关）/ 大圆环 + 中央粗竖条（开）。
    // 双环是这个控件的身份，所以外环始终存在，只换颜色；内环在开启时
    // 收缩淡出，竖条同时从它的位置长出来，形成「o 被压扁拉成 l」的读法。
    final outerRadius = _outerRingRadius(radius);
    final outerStroke = math.max(2.2, radius * 0.115);
    final barWidth = math.max(2.6, radius * 0.155);
    final barHeight = radius * 1.02;
    final ringRadius = radius * 0.34;
    final ringStroke = math.max(2.0, radius * 0.115);

    // ① 外环：状态切换的全部语义都在这一圈颜色上（关闭=中灰，开启=主题色）。
    canvas.drawCircle(
      Offset.zero,
      outerRadius,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = outerStroke
        ..color = glyphColor
        ..isAntiAlias = true,
    );

    // ② 关闭态内环：开启过程中一边收缩一边淡出。
    final collapse = Curves.easeIn.transform(progress.clamp(0.0, 1.0));
    if (collapse < 0.995) {
      canvas.drawCircle(
        Offset.zero,
        ringRadius * (1 - 0.30 * collapse),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = ringStroke
          ..color = glyphColor.withValues(alpha: 1 - collapse)
          ..isAntiAlias = true,
      );
    }

    // ③ 开启态竖条：从「与内环等高」起步，纵向先长、横向再收窄成细条，
    //    读起来像圆环被压扁拉长成了「l」，而不是两条图形硬切。
    if (progress > 0.001) {
      final grow = Curves.easeOutCubic.transform(progress.clamp(0.0, 1.0));
      final slim = Curves.easeInOutCubic
          .transform(((progress - 0.32) / 0.68).clamp(0.0, 1.0));
      final startHeight = ringRadius * 2;
      final startWidth = math.max(ringRadius * 1.2, barWidth);
      final height = startHeight + (barHeight - startHeight) * grow;
      final width = startWidth + (barWidth - startWidth) * slim;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(center: Offset.zero, width: width, height: height),
          Radius.circular(math.min(width, height) / 2),
        ),
        Paint()..color = glyphColor.withValues(alpha: progress),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _IotTogglePainter old) {
    return old.progress != progress ||
        old.scale != scale ||
        old.tilt != tilt ||
        old.accent != accent ||
        old.discOff != discOff ||
        old.barOff != barOff ||
        old.dark != dark ||
        old.glowEnabled != glowEnabled ||
        old.visualSize != visualSize;
  }
}
