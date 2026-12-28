/// 通用进度条：**4dp 胶囊 + 指数平滑**（`docs/UI设计规范-选中框与进度条.md` §3）。
///
/// ## 为什么不用 `LinearProgressIndicator`
///
/// 本项目 `useMaterial3: true`，`LinearProgressIndicator` 的 `year2023` 默认为
/// `true`，走 `_LinearProgressIndicatorDefaultsM3Year2023`，该默认**不提供
/// `borderRadius`**，painter 在 `borderRadius == null` 时直接 `canvas.drawRect`
/// —— 所以所有既有调用点都露直角，而规范 §3.1 要求"两端全圆角，填充末端也
/// 必须是圆角"。改传 `year2023: false` 会同时引入 4dp `trackGap` 与末端 stop
/// 圆点，与"胶囊无缺口"冲突。自绘是唯一能同时满足"全圆角 + 无缺口 + 可控
/// 平滑"的路径。
///
/// ## 自绘必须自己补三样东西
///
/// 1. **语义角色**：原生免费给了 `progressBar` 角色 + 0/100 区间 + 百分比，
///    这里显式补；
/// 2. **`width: double.infinity`**：宿主常在 `CrossAxisAlignment.start` 的
///    `Column` 里，不撑满会塌成 0 宽；
/// 3. **几何稳定性**：调用方传的 `key` 挂在根 `SizedBox` 上，`getRect` 量到的
///    就是条本身。
///
/// ## 两条硬门槛（踩过就会挂死的地方）
///
/// - **静止判据必须是容差比较**：指数追赶是渐近的，`display == target` 在
///   double 下几乎永不成立，ticker 会一直有下一帧，于是所有用到
///   `pumpAndSettle()` 的测试逐个 10s 超时（报 "pumpAndSettle timed out"，
///   看不出是组件 bug）。所以判据是 `(target - display).abs() <= 1e-3`
///   时直接赋值并 `stop()` ticker。
/// - **不确定态是无限动画**：`value == null` 且走 `smooth` 时是**唯一**会常驻
///   ticker 的分支；`immediate` / 减动效下画静态 30% 半格且**不创建 ticker**，
///   给调用方一个能与 `pumpAndSettle` 共存的出口。
///
/// ## 组件只管"给定一个 `double?` 怎么画"
///
/// 文案、按钮、阶段名、百分比文字全部留在调用方。一旦这里开始收业务文案，
/// 就会长出一张布尔矩阵（"要不要显示速度 / 章节 / 错误"），那不是进度条。
library;

import 'dart:math' as math;
// `SemanticsRole` 只由 `dart:ui` 提供，`material.dart` 不导出它
// （Flutter 自己的 `progress_indicator.dart` 同样是直接 import `dart:ui`）。
import 'dart:ui' show SemanticsRole;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// 规范值：进度条高度 4dp。
const double kPkProgressHeight = 4;

/// 浅色主题下的底槽色（规范 §3.1 定值）。
///
/// 深色主题不套用这个值 —— 浅灰紫在深底上显得"发白的一整条"，
/// 改走 `colorScheme.surfaceContainerHighest`，与卡片层次一致。
const Color kPkProgressTrackLight = Color(0xFFE7E0EC);

/// 进度推进方式。
enum PkProgressMotion {
  /// 指数平滑追赶真实值（默认）。
  smooth,

  /// 直接跳到真实值，不启动任何 ticker。
  ///
  /// 供"减动效"之外的显式场景使用（例如列表里几十个条同时刷新时不希望
  /// 每个都跑 ticker）。
  immediate,
}

/// 自绘进度条（胶囊、指数平滑、不确定态扫动）。
///
/// 用法：`PkProgressBar(value: task.progress)`。`value` 是 **0..1 的真实进度**，
/// `null` 表示**总大小未知**（不确定态），此时画扫动而不是假装一个百分比。
class PkProgressBar extends StatefulWidget {
  const PkProgressBar({
    super.key,
    required this.value,
    this.height = kPkProgressHeight,
    this.radius,
    this.color,
    this.trackColor,
    this.motion = PkProgressMotion.smooth,
    this.smoothingTau = const Duration(milliseconds: 250),
    this.semanticsLabel,
    this.semanticsValue,
    this.liveRegion = false,
  });

  /// 0..1 的真实进度；`null` = 不确定态（扫动），**不得**当成 0。
  final double? value;

  /// 条高，默认 4dp（规范值）。
  final double height;

  /// 圆角；null → [height] / 2，即两端全圆角的胶囊。
  final double? radius;

  /// 填充色；null → `colorScheme.primary`。
  final Color? color;

  /// 底槽色；null → 深色主题 `surfaceContainerHighest`，浅色 [kPkProgressTrackLight]。
  ///
  /// 需要与旧视觉逐字一致时**必须显式传**（否则浅色主题下会换一档底色）。
  final Color? trackColor;

  /// 推进方式，见 [PkProgressMotion]。
  final PkProgressMotion motion;

  /// 指数平滑的时间常数 τ，默认 250ms（规范 §3.2）。
  final Duration smoothingTau;

  /// 语义标签（如"正在下载 第 3 章"）。
  final String? semanticsLabel;

  /// 语义值；null → 自动用真实进度的百分比整数。
  final String? semanticsValue;

  /// 是否为无障碍实时区域（进度频繁变化时通常**不要**开）。
  final bool liveRegion;

  @override
  State<PkProgressBar> createState() => PkProgressBarState();
}

class PkProgressBarState extends State<PkProgressBar>
    with SingleTickerProviderStateMixin {
  /// 平滑后的显示值，仅供测试与语义使用。
  ///
  /// 业务判断（完成 / 关闭对话框）**必须**用调用方自己的状态：平滑会滞后，
  /// 靠它判"完成"会让对话框晚关。
  double? get displayValue => _model.display;

  /// 一个 ticker 同时承担两种职责：平滑追赶与不确定态扫动。
  ///
  /// `SingleTickerProviderStateMixin` 只允许建一个，所以不按职责开两个；
  /// 用 `_model.sweeping` 区分当前是哪种模式即可。
  ///
  /// **必须惰性且可空**：若写成 `late final _ticker = createTicker(...)`，
  /// 那么一条从未动过的条在 `dispose()` 里第一次读它就会去查
  /// `TickerMode` 的祖先 —— 此时 element 已经 deactivate，
  /// 直接抛 "Looking up a deactivated widget's ancestor is unsafe"。
  Ticker? _ticker;

  Ticker get _tickerHandle => _ticker ??= createTicker(_onTick);

  final _ProgressModel _model = _ProgressModel();

  /// 最近一帧的时间戳；null 表示"下一帧只记基准、不推进"。
  Duration? _lastTick;

  /// 目标值缓存：ticker 回调里不能再读 [widget]（两帧之间 widget 可能被换掉）。
  double? _target;

  /// 减动效（`MediaQuery.disableAnimations`），在 [didChangeDependencies] 里同步。
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    // 首帧不做入场动画：直接落在目标位置。
    //
    // A1 的宿主是三十多张卡片的列表，若从 0 爬升，会看到"整屏进度条一起
    // 从 0 长出来"的假动效；而且首帧的几何断言会读到接近 0 的宽度。
    _target = _clamp(widget.value);
    _model.display = _target;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduce = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final changed = reduce != _reduceMotion;
    _reduceMotion = reduce;
    if (changed) {
      // 减动效开关变化要立刻生效，不能让条停在中间慢慢爬。
      _applyTarget(jump: true);
    } else if (_model.display == null && _sweepAllowed) {
      // **不确定态的扫动只能在这里起步**：`initState` 里建 ticker 会去查
      // `TickerMode` 的祖先，那时 element 还没挂上树，直接抛
      // "Looking up a deactivated widget's ancestor is unsafe"。
      _startSweep();
    }
  }

  @override
  void didUpdateWidget(covariant PkProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _clamp(widget.value);
    if (next == _target && widget.value != null && oldWidget.value != null) {
      return;
    }
    _target = next;
    _applyTarget();
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _model.dispose();
    super.dispose();
  }

  static double? _clamp(double? value) => value?.clamp(0.0, 1.0);

  /// 是否允许跑无限扫动：只有 `smooth` 且未开减动效才允许（契约 §11）。
  bool get _sweepAllowed =>
      widget.motion == PkProgressMotion.smooth && !_reduceMotion;

  /// 把 `_target` 应用到显示层。
  ///
  /// [jump] 为 true 时不做任何平滑（减动效切换、`immediate`）。
  void _applyTarget({bool jump = false}) {
    final target = _target;
    if (target == null) {
      _model.display = null;
      if (_sweepAllowed) {
        _startSweep();
      } else {
        _model
          ..sweeping = false
          ..sweep = 0;
        _stopTicker();
        _model.bump();
      }
      return;
    }
    final current = _model.display;
    // 一次到位的情形：
    // - 显式 jump（减动效 / `immediate`）；
    // - 从不确定态进入确定态（不从扫动位置爬）；
    // - **回退不平滑**，否则表现为"进度条倒着爬"；
    // - 收尾强制 1.0，不停在 99%。
    if (jump ||
        current == null ||
        widget.motion == PkProgressMotion.immediate ||
        _reduceMotion ||
        target < current ||
        target >= 1) {
      _model
        ..display = target
        ..sweeping = false;
      _stopTicker();
      _model.bump();
      return;
    }
    _model.sweeping = false;
    _startSmoothing();
  }

  void _startSmoothing() {
    _lastTick = null;
    final ticker = _tickerHandle;
    if (!ticker.isActive) {
      ticker.start();
    }
  }

  void _startSweep() {
    _model.sweeping = true;
    _lastTick = null;
    final ticker = _tickerHandle;
    if (!ticker.isActive) {
      ticker.start();
    }
    _model.bump();
  }

  void _stopTicker() {
    final ticker = _ticker;
    if (ticker != null && ticker.isActive) {
      ticker.stop();
    }
    _lastTick = null;
  }

  void _onTick(Duration elapsed) {
    final previous = _lastTick;
    _lastTick = elapsed;
    if (_model.sweeping) {
      // 每周期 1.2s；位置在 painter 里再套 easeInOut，避免匀速"跳格"。
      _model
        ..sweep = (elapsed.inMicroseconds % 1200000) / 1200000
        ..bump();
      return;
    }
    final target = _target;
    final current = _model.display;
    if (target == null || current == null) {
      _stopTicker();
      return;
    }
    if (previous == null) {
      return;
    }
    final dt =
        (elapsed - previous).inMicroseconds / Duration.microsecondsPerSecond;
    if (dt <= 0) {
      return;
    }
    // 时间基准：帧率无关。`tau` 在最后 2% 减半，避免"99% 卡很久"后突然到 100%。
    final tau =
        target >= 0.98 ? widget.smoothingTau ~/ 2 : widget.smoothingTau;
    final tauSeconds = tau.inMicroseconds / Duration.microsecondsPerSecond;
    final alpha = tauSeconds <= 0 ? 1.0 : 1 - math.exp(-dt / tauSeconds);
    var next = current + (target - current) * alpha;
    // **容差**判据，不能写 `next == target`：指数追赶下它几乎永不成立，
    // ticker 会永远有下一帧，`pumpAndSettle()` 直接超时挂死。
    final reached = (target - next).abs() <= 1e-3;
    if (reached) {
      next = target;
    }
    _model
      ..display = next
      ..bump();
    if (reached) {
      _stopTicker();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final height = widget.height > 0 ? widget.height : kPkProgressHeight;
    final color = widget.color ?? scheme.primary;
    final trackColor = widget.trackColor ??
        (theme.brightness == Brightness.dark
            ? scheme.surfaceContainerHighest
            : kPkProgressTrackLight);
    final value = widget.value;
    final indeterminate = value == null;
    // Flutter 会校验 "progressBar 角色的 value/minValue/maxValue 必须是合法
    // 数字"，且三者缺一不可（`SemanticsNode._addToUpdate` 直接抛
    // `A progress bar must have a minValue`）。
    //
    // 因此两条分支必须严格配对：
    // - 自由文本（如"一半"）→ 角色降级 [SemanticsRole.none]，不给区间；
    // - **数字型自定义值（如"50"）→ 仍是 progressBar，必须同时给 0/100 区间**。
    //   这里曾经写成 `custom == null && !indeterminate`，把数字型自定义值漏掉了
    //   —— 那是**休眠 bug**：断言只在"调用方传了数字型 semanticsValue"时触发，
    //   而本轮 6 处接入都没传，所以现有测试全绿也发现不了。
    final custom = widget.semanticsValue;
    final numeric = custom == null || double.tryParse(custom) != null;
    final resolvedRole = !numeric
        ? SemanticsRole.none
        : (indeterminate ? SemanticsRole.loadingSpinner : SemanticsRole.progressBar);
    // 区间跟着 `numeric` 走，不跟着 `custom == null` 走（见上）。
    final autoPercent = numeric && !indeterminate;
    return SizedBox(
      width: double.infinity,
      height: height,
      child: Semantics(
        // 原生 `LinearProgressIndicator` 免费给了 `progressBar` 角色与 0/100
        // 区间，自绘必须自己补上，否则读屏软件只会念出一串没有范围的数字。
        role: resolvedRole,
        label: widget.semanticsLabel,
        value: widget.semanticsValue ??
            (value == null ? null : '${(value.clamp(0.0, 1.0) * 100).round()}'),
        minValue: autoPercent ? '0' : null,
        maxValue: autoPercent ? '100' : null,
        liveRegion: widget.liveRegion,
        child: RepaintBoundary(
          child: CustomPaint(
            painter: _PkProgressPainter(
              model: _model,
              revision: _model.revision,
              color: color,
              trackColor: trackColor,
              height: height,
              radius: widget.radius ?? height / 2,
            ),
          ),
        ),
      ),
    );
  }
}

/// 重绘数据的持有者：ticker 改这里的字段再 [bump]，
/// `CustomPaint` 通过 `repaint:` 直接重绘，**不重建**任何 widget。
class _ProgressModel extends ChangeNotifier {
  double? display;
  bool sweeping = false;
  double sweep = 0;

  /// 单调递增的版本号：`shouldRepaint` 靠它判断"值变了要重画"。
  ///
  /// 只比较 [display] 不够 —— 跳变（回退 / 收尾）与扫动相位变化都可能让
  /// display 数值不变但画面必须更新。
  int revision = 0;

  void bump() {
    revision++;
    notifyListeners();
  }
}

class _PkProgressPainter extends CustomPainter {
  _PkProgressPainter({
    required this.model,
    required this.revision,
    required this.color,
    required this.trackColor,
    required this.height,
    required this.radius,
  }) : super(repaint: model);

  final _ProgressModel model;
  final int revision;
  final Color color;
  final Color trackColor;
  final double height;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) {
      return;
    }
    final track = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(math.min(radius, size.shortestSide / 2)),
    );
    canvas.drawRRect(track, Paint()..color = trackColor);

    final display = model.display;
    final Paint fill = Paint()..color = color;
    if (display == null) {
      final blockWidth = 0.3 * size.width;
      final double left;
      if (model.sweeping) {
        final progress =
            Curves.easeInOut.transform(model.sweep.clamp(0.0, 1.0));
        // 从完全在左侧之外扫到完全在右侧之外。
        left = (size.width + blockWidth) * progress - blockWidth;
      } else {
        // 减动效 / `immediate`：静态半格，居中偏左。
        left = 0.3 * size.width;
      }
      canvas.save();
      canvas.clipRRect(track);
      canvas.drawRect(
        Rect.fromLTWH(left, 0, blockWidth, size.height),
        fill,
      );
      canvas.restore();
      return;
    }

    if (display <= 0) {
      return;
    }
    // 极小进度也要留住圆角：最窄不小于条高。
    final width = math.max(display * size.width, math.min(height, size.width));
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(0, 0, width, size.height),
        Radius.circular(math.min(radius, width / 2)),
      ),
      fill,
    );
  }

  @override
  bool shouldRepaint(covariant _PkProgressPainter oldDelegate) {
    return oldDelegate.revision != revision ||
        oldDelegate.color != color ||
        oldDelegate.trackColor != trackColor ||
        oldDelegate.height != height ||
        oldDelegate.radius != radius;
  }
}
