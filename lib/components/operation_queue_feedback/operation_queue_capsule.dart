import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'operation_queue_model.dart';

/// 胶囊进场时长：淡入 + 从右侧滑入。
const Duration kOperationQueueEntranceDuration = Duration(milliseconds: 180);

/// 等待图标常态轨道一圈的时长。
const Duration kOperationQueueOrbitDuration = Duration(milliseconds: 1600);

/// 完成图标的勾选弹出/光环收拢时长。
const Duration kOperationQueueCompletionDuration = Duration(milliseconds: 460);

/// 失败图标的短促抖动/警示环时长。
const Duration kOperationQueueFailureDuration = Duration(milliseconds: 420);

/// 胶囊退场时长；与 [OperationQueueController.exitDuration] 保持一致。
const Duration kOperationQueueExitDuration = Duration(milliseconds: 240);

/// 胶囊最大宽度（与 Pixiv 反馈胶囊同口径）。
const double kOperationQueueMaxWidth = 420;

/// 胶囊最小高度。
const double kOperationQueueMinHeight = 48;

/// 单个图标位的布局宽度。
///
/// 视觉图标本体 30dp；为了让可点击区域达到 44×44 的无障碍下限，槽宽取 44。
/// 53 号计划 §8 的 38 是视觉间距参考，与 §9-6 的「命中区 ≥44×44」冲突时
/// 以可点击性为准（见执行回写）。
const double kOperationQueueIconSlotWidth = 44;

/// 多条目状态图标位上限。
const int kOperationQueueMaxVisibleIcons = 6;

/// 操作任务队列胶囊。
///
/// 生产定稿形态（53 号计划 §8）：
/// - 单条：图标 + 文案（最多 2 行）；
/// - 多条：图标位队列（最多 6 个 + `＋N`）+ 计数行；
/// - 失败不改变胶囊底色、无失败详情行、无重试/关闭按钮；失败原因由页面点击后
///   通过独立轻提示展示；
/// - 进场右滑 180ms；等待图标轨道 1600ms；完成 460ms 勾选 + 光环收拢；失败
///   420ms 抖动 + 一次性警示环；退场 240ms 宽度收起 + 淡出 + 左移。
class OperationQueueCapsule extends StatelessWidget {
  const OperationQueueCapsule({
    super.key,
    required this.tasks,
    required this.reducedMotion,
    required this.onTapTask,
    this.showCounts = false,
    this.showSingleText = false,
  });

  final List<OperationQueueTask> tasks;
  final bool reducedMotion;
  final ValueChanged<OperationQueueTask> onTapTask;

  /// 多条目时是否显示计数行（「N 项等待 · N 项完成 · N 项失败」）。
  /// 57 计划起由「操作队列通知 → 显示计数行」设置控制，出厂默认关。
  final bool showCounts;

  /// 单条目时是否显示任务文案；关掉后单条胶囊只留图标位。
  /// 57 计划起由「操作队列通知 → 显示单条文案」设置控制，出厂默认关。
  final bool showSingleText;

  @override
  Widget build(BuildContext context) {
    return _OperationQueueCapsuleSurface(
      tasks: tasks,
      reducedMotion: reducedMotion,
      onTapTask: onTapTask,
      showCounts: showCounts,
      showSingleText: showSingleText,
    );
  }
}

class _OperationQueueCapsuleSurface extends StatefulWidget {
  const _OperationQueueCapsuleSurface({
    required this.tasks,
    required this.reducedMotion,
    required this.onTapTask,
    required this.showCounts,
    required this.showSingleText,
  });

  final List<OperationQueueTask> tasks;
  final bool reducedMotion;
  final ValueChanged<OperationQueueTask> onTapTask;
  final bool showCounts;
  final bool showSingleText;

  @override
  State<_OperationQueueCapsuleSurface> createState() =>
      _OperationQueueCapsuleSurfaceState();
}

class _OperationQueueCapsuleSurfaceState
    extends State<_OperationQueueCapsuleSurface> {
  bool _hovered = false;
  bool _pressed = false;
  Timer? _pressHoldTimer;
  DateTime? _pressedAt;

  /// 快速点击（约 40–100ms）也要让按压阴影至少停留这么久，否则几乎看不见。
  static const int _minPressVisibleMs = 220;

  List<OperationQueueTask> get _tasks => widget.tasks;

  bool get _single => _tasks.length == 1;

  /// 失败优先占位，其余保持插入 FIFO；已在退场的条目继续按原位置显示到删除。
  List<OperationQueueTask> get _orderedTasks {
    final failedFirst = <OperationQueueTask>[];
    final rest = <OperationQueueTask>[];
    for (final task in _tasks) {
      if (task.isFailed && !task.exiting) {
        failedFirst.add(task);
      } else {
        rest.add(task);
      }
    }
    return <OperationQueueTask>[...failedFirst, ...rest];
  }

  String get _counts {
    final waiting = _tasks.where((task) => task.isWaiting).length;
    final completed = _tasks.where((task) => task.isCompleted).length;
    final failed = _tasks.where((task) => task.isFailed).length;
    return '$waiting 项等待 · $completed 项完成 · $failed 项失败';
  }

  OperationQueueTask get _latestResult {
    final settled =
        _tasks.where((task) => task.settledSequence != null).toList();
    if (settled.isEmpty) return _tasks.last;
    settled.sort((a, b) => b.settledSequence!.compareTo(a.settledSequence!));
    return settled.first;
  }

  OperationQueueTask? get _latestError {
    final errors = _tasks.where((task) => task.isFailed).toList();
    if (errors.isEmpty) return null;
    errors.sort(
        (a, b) => (b.settledSequence ?? 0).compareTo(a.settledSequence ?? 0));
    return errors.first;
  }

  String get _semanticLabel {
    if (_single) return _tasks.first.text;
    final latest = _latestResult;
    final error = _latestError;
    final errorSuffix =
        error == null || error.id == latest.id ? '' : '。最近错误：${error.text}';
    return '$_counts。${latest.text}$errorSuffix';
  }

  int _capacity(double width, TextStyle style, TextScaler scaler) {
    for (var count =
            math.min(kOperationQueueMaxVisibleIcons, _orderedTasks.length);
        count >= 1;
        count--) {
      final hidden = _orderedTasks.length - count;
      var markerWidth = 0.0;
      if (hidden > 0) {
        final painter = TextPainter(
          text: TextSpan(text: '＋$hidden', style: style),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
        )..layout();
        markerWidth = painter.width + 8;
        painter.dispose();
      }
      if (count * kOperationQueueIconSlotWidth + markerWidth <= width) {
        return count;
      }
    }
    return 1;
  }

  void _setHovered(bool value) {
    if (_hovered == value) return;
    setState(() => _hovered = value);
  }

  void _setPressed(bool value) {
    if (value) {
      _pressHoldTimer?.cancel();
      _pressHoldTimer = null;
      _pressedAt = DateTime.now();
      if (!_pressed) setState(() => _pressed = true);
      return;
    }
    final elapsed = _pressedAt == null
        ? _minPressVisibleMs
        : DateTime.now().difference(_pressedAt!).inMilliseconds;
    _pressHoldTimer?.cancel();
    if (elapsed >= _minPressVisibleMs) {
      _clearPressed();
    } else {
      _pressHoldTimer = Timer(
        Duration(milliseconds: _minPressVisibleMs - elapsed),
        _clearPressed,
      );
    }
  }

  void _clearPressed() {
    _pressHoldTimer?.cancel();
    _pressHoldTimer = null;
    if (!_pressed || !mounted) return;
    setState(() => _pressed = false);
  }

  @override
  void dispose() {
    _pressHoldTimer?.cancel();
    super.dispose();
  }

  BoxShadow _shadowFor(bool dark) {
    if (_pressed) {
      return BoxShadow(
        color: Colors.black.withValues(alpha: dark ? .38 : .26),
        blurRadius: 46,
        spreadRadius: 9,
        offset: const Offset(0, 10),
      );
    }
    if (_hovered) {
      return BoxShadow(
        color: Colors.black.withValues(alpha: dark ? .34 : .22),
        blurRadius: 36,
        spreadRadius: 6,
        offset: const Offset(0, 8),
      );
    }
    return BoxShadow(
      color: Colors.black.withValues(alpha: dark ? .18 : .10),
      blurRadius: 18,
      spreadRadius: 0,
      offset: const Offset(0, 6),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tasks = _tasks;
    if (tasks.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final textStyle = TextStyle(
      fontSize: 14,
      fontWeight: FontWeight.w500,
      color: scheme.onSurface,
      height: 1.4,
    );
    // 失败状态不改变底色：失败只通过红色图标与计数行表达。
    final background =
        dark ? scheme.surfaceContainerHigh : scheme.surfaceContainerLowest;
    final single = _single;
    final allExiting = tasks.every((task) => task.exiting);

    return Semantics(
      key: const ValueKey('operation-queue-capsule'),
      container: true,
      liveRegion: true,
      label: _semanticLabel,
      child: MouseRegion(
        onEnter: (_) => _setHovered(true),
        onExit: (_) => _setHovered(false),
        child: Listener(
          onPointerDown: (_) => _setPressed(true),
          onPointerUp: (_) => _setPressed(false),
          onPointerCancel: (_) => _setPressed(false),
          child: AnimatedOpacity(
            opacity: allExiting ? 0 : 1,
            duration: widget.reducedMotion
                ? Duration.zero
                : kOperationQueueExitDuration,
            curve: Curves.easeInCubic,
            child: ConstrainedBox(
              constraints:
                  const BoxConstraints(maxWidth: kOperationQueueMaxWidth),
              child: AnimatedContainer(
                key: const ValueKey('operation-queue-capsule-surface'),
                duration: widget.reducedMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                constraints:
                    const BoxConstraints(minHeight: kOperationQueueMinHeight),
                padding: const EdgeInsets.fromLTRB(10, 9, 16, 9),
                decoration: BoxDecoration(
                  color: background,
                  borderRadius: BorderRadius.circular(single ? 24 : 20),
                  border: Border.all(color: scheme.outlineVariant),
                  boxShadow: [_shadowFor(dark)],
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final ordered = _orderedTasks;
                    final capacity = _capacity(
                      math.max(0, constraints.maxWidth),
                      textStyle,
                      MediaQuery.textScalerOf(context),
                    );
                    final visible =
                        ordered.take(capacity).toList(growable: false);
                    final hidden = ordered.length - visible.length;

                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (single)
                          _buildSingle(context, tasks.first, textStyle,
                              showText: widget.showSingleText)
                        else ...[
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            textDirection: TextDirection.ltr,
                            children: [
                              for (final task in visible)
                                _OperationQueueStatusSlot(
                                  key: ValueKey(
                                      'operation-queue-icon-slot-${task.id}'),
                                  task: task,
                                  slotWidth: kOperationQueueIconSlotWidth,
                                  reducedMotion: widget.reducedMotion,
                                  onTap: task.exiting
                                      ? null
                                      : () => widget.onTapTask(task),
                                ),
                              if (hidden > 0)
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 4),
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      '＋$hidden',
                                      key: const ValueKey(
                                          'operation-queue-folded'),
                                      style: textStyle,
                                      maxLines: 1,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          if (widget.showCounts) ...[
                            const SizedBox(height: 6),
                            ExcludeSemantics(
                              child: Text(
                                _counts,
                                key: const ValueKey('operation-queue-counts'),
                                style: textStyle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ],
                      ],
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

  Widget _buildSingle(
    BuildContext context,
    OperationQueueTask task,
    TextStyle textStyle, {
    bool showText = true,
  }) {
    return Material(
      color: Colors.transparent,
      child: Semantics(
        button: !task.exiting,
        label: task.text,
        hint: '点击定位到对应条目',
        onTap: task.exiting ? null : () => widget.onTapTask(task),
        child: InkWell(
          onTap: task.exiting ? null : () => widget.onTapTask(task),
          borderRadius: BorderRadius.circular(24),
          splashColor: Colors.transparent,
          highlightColor: Colors.transparent,
          hoverColor: Colors.transparent,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _OperationQueueStatusSlot(
                task: task,
                slotWidth: kOperationQueueIconSlotWidth,
                reducedMotion: widget.reducedMotion,
                onTap: task.exiting ? null : () => widget.onTapTask(task),
              ),
              if (showText) ...[
                const SizedBox(width: 10),
                Flexible(
                  child: ExcludeSemantics(
                    child: Text(
                      task.text,
                      key: const ValueKey('operation-queue-single-text'),
                      style: textStyle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 单个状态图标位：进场/常态/完成/失败/退场动效与圆形按压高亮。
class _OperationQueueStatusSlot extends StatefulWidget {
  const _OperationQueueStatusSlot({
    super.key,
    required this.task,
    required this.slotWidth,
    required this.reducedMotion,
    required this.onTap,
  });

  final OperationQueueTask task;
  final double slotWidth;
  final bool reducedMotion;
  final VoidCallback? onTap;

  @override
  State<_OperationQueueStatusSlot> createState() =>
      _OperationQueueStatusSlotState();
}

class _OperationQueueStatusSlotState extends State<_OperationQueueStatusSlot>
    with TickerProviderStateMixin {
  late final AnimationController _entrance;
  late final AnimationController _exit;
  late final AnimationController _ambient;
  late final AnimationController _completion;
  late final AnimationController _failure;
  late final CurvedAnimation _entranceCurve;
  late final CurvedAnimation _exitCurve;

  bool _pressed = false;
  Timer? _pressHoldTimer;
  DateTime? _pressedAt;

  static const int _minPressVisibleMs = 320;

  void _setPressed(bool value) {
    if (value) {
      _pressHoldTimer?.cancel();
      _pressHoldTimer = null;
      _pressedAt = DateTime.now();
      if (!_pressed) setState(() => _pressed = true);
      return;
    }
    final elapsed = _pressedAt == null
        ? _minPressVisibleMs
        : DateTime.now().difference(_pressedAt!).inMilliseconds;
    _pressHoldTimer?.cancel();
    if (elapsed >= _minPressVisibleMs) {
      _clearPressed();
    } else {
      _pressHoldTimer = Timer(
        Duration(milliseconds: _minPressVisibleMs - elapsed),
        _clearPressed,
      );
    }
  }

  void _clearPressed() {
    _pressHoldTimer?.cancel();
    _pressHoldTimer = null;
    if (!_pressed || !mounted) return;
    setState(() => _pressed = false);
  }

  @override
  void initState() {
    super.initState();
    _entrance = AnimationController(
      vsync: this,
      duration: kOperationQueueEntranceDuration,
    );
    _exit = AnimationController(
      vsync: this,
      duration: kOperationQueueExitDuration,
    );
    _ambient = AnimationController(
      vsync: this,
      duration: kOperationQueueOrbitDuration,
    );
    _completion = AnimationController(
      vsync: this,
      duration: kOperationQueueCompletionDuration,
    );
    _failure = AnimationController(
      vsync: this,
      duration: kOperationQueueFailureDuration,
    );
    _entranceCurve = CurvedAnimation(
      parent: _entrance,
      curve: Curves.easeOutCubic,
    );
    _exitCurve = CurvedAnimation(
      parent: _exit,
      curve: Curves.easeInCubic,
    );

    _completion.value = widget.task.isCompleted ? 1 : 0;
    _failure.value = widget.task.isFailed ? 1 : 0;
    if (widget.reducedMotion) {
      _entrance.value = 1;
    } else {
      _entrance.forward();
    }
    _syncAmbient();
    _syncExit();
  }

  void _syncAmbient() {
    final shouldAnimate = !widget.reducedMotion && widget.task.isWaiting;
    if (!shouldAnimate) {
      if (_ambient.isAnimating) _ambient.stop();
      if (_ambient.value != 0) _ambient.value = 0;
    } else if (!_ambient.isAnimating) {
      _ambient.repeat();
    }
  }

  void _syncExit() {
    if (widget.reducedMotion) {
      _exit.value = widget.task.exiting ? 1 : 0;
    } else if (widget.task.exiting) {
      if (_exit.status != AnimationStatus.completed &&
          _exit.status != AnimationStatus.forward) {
        _exit.forward();
      }
    } else if (_exit.value != 0) {
      _exit.value = 0;
    }
  }

  @override
  void didUpdateWidget(covariant _OperationQueueStatusSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.task.status != widget.task.status) {
      if (widget.task.isCompleted) {
        _completion.forward(from: 0);
        _failure.value = 1;
      } else if (widget.task.isFailed) {
        _completion.value = 1;
        _failure.forward(from: 0);
      } else {
        _completion.value = 1;
        _failure.value = 1;
      }
      _syncAmbient();
    }
    if (oldWidget.reducedMotion != widget.reducedMotion) {
      if (widget.reducedMotion) {
        _entrance.value = 1;
        _completion.value = 1;
        _failure.value = 1;
      }
      _syncAmbient();
    }
    _syncExit();
  }

  @override
  void dispose() {
    _pressHoldTimer?.cancel();
    _entranceCurve.dispose();
    _exitCurve.dispose();
    _entrance.dispose();
    _exit.dispose();
    _ambient.dispose();
    _completion.dispose();
    _failure.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final status = widget.task.status;
    final accent = switch (status) {
      OperationQueueStatus.waiting => scheme.onSurfaceVariant,
      OperationQueueStatus.completed => scheme.primary,
      OperationQueueStatus.failed => scheme.error,
    };

    return AnimatedBuilder(
      animation: Listenable.merge([
        _entrance,
        _exit,
        _ambient,
        _completion,
        _failure,
      ]),
      builder: (context, _) {
        final exitValue = (1 - _exitCurve.value).clamp(0.0, 1.0);
        return Align(
          key: ValueKey('operation-queue-exit-size-${widget.task.id}'),
          alignment: AlignmentDirectional.centerStart,
          widthFactor: exitValue,
          heightFactor: 1,
          child: Opacity(
            key: ValueKey('operation-queue-exit-opacity-${widget.task.id}'),
            opacity: exitValue,
            child: Transform.translate(
              offset: Offset(-18 * _exitCurve.value, 0),
              child: _applyEntrance(
                Semantics(
                  key: ValueKey('operation-queue-icon-${widget.task.id}'),
                  button: !widget.task.exiting,
                  label: '${widget.task.text}，${_statusLabel(status)}',
                  hint: '点击定位到对应条目',
                  onTap: widget.onTap,
                  child: ExcludeSemantics(
                    child: Tooltip(
                      message: widget.task.text,
                      waitDuration: const Duration(milliseconds: 500),
                      excludeFromSemantics: true,
                      child: Material(
                        color: Colors.transparent,
                        child: SizedBox(
                          width: widget.slotWidth,
                          height: 44,
                          child: Align(
                            alignment: Alignment.center,
                            child: SizedBox(
                              width: 30,
                              height: 30,
                              child: InkResponse(
                                onTap: widget.onTap,
                                radius: 19,
                                containedInkWell: true,
                                highlightShape: BoxShape.circle,
                                splashColor: Colors.transparent,
                                highlightColor: Colors.transparent,
                                hoverColor: Colors.transparent,
                                focusColor: Colors.transparent,
                                onHighlightChanged: _setPressed,
                                child: Stack(
                                  alignment: Alignment.center,
                                  clipBehavior: Clip.none,
                                  children: [
                                    // 按压高亮：46×46 实心圆，替代被 30×30 裁成
                                    // 圆角方块的 Material ink 高亮。
                                    Positioned(
                                      left: -8,
                                      top: -8,
                                      child: IgnorePointer(
                                        child: AnimatedScale(
                                          scale: _pressed ? 1 : .6,
                                          duration: widget.reducedMotion
                                              ? Duration.zero
                                              : const Duration(
                                                  milliseconds: 130),
                                          curve: Curves.easeOutCubic,
                                          child: AnimatedOpacity(
                                            opacity: _pressed ? 1 : 0,
                                            duration: widget.reducedMotion
                                                ? Duration.zero
                                                : const Duration(
                                                    milliseconds: 160),
                                            curve: Curves.easeOut,
                                            child: Container(
                                              key: ValueKey(
                                                  'operation-queue-press-highlight-${widget.task.id}'),
                                              width: 46,
                                              height: 46,
                                              decoration: BoxDecoration(
                                                shape: BoxShape.circle,
                                                color: dark
                                                    ? Colors.white
                                                        .withValues(alpha: .20)
                                                    : Colors.black
                                                        .withValues(alpha: .14),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (status ==
                                        OperationQueueStatus.completed)
                                      _buildCompletionRing(accent)
                                    else if (status ==
                                        OperationQueueStatus.failed)
                                      _buildFailurePulse(accent)
                                    else if (status ==
                                        OperationQueueStatus.waiting)
                                      _buildOrbitRing(accent),
                                    _buildBadge(accent: accent, status: status),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// 进场只包图标本体，不参与胶囊尺寸计算。
  Widget _applyEntrance(Widget child) {
    final fade = _entranceCurve.value;
    return Transform.translate(
      key: ValueKey('operation-queue-entrance-translation-${widget.task.id}'),
      offset: Offset(14 * (1 - fade), 0),
      child: Opacity(
        key: ValueKey('operation-queue-entrance-opacity-${widget.task.id}'),
        opacity: fade,
        child: child,
      ),
    );
  }

  Widget _buildBadge(
      {required Color accent, required OperationQueueStatus status}) {
    final completed = status == OperationQueueStatus.completed;
    final completion = _completion.value;

    var scale = 1.0;
    var offsetX = 0.0;

    if (completed) {
      scale = .65 + .35 * Curves.easeOutBack.transform(completion);
    } else if (status == OperationQueueStatus.failed) {
      final t = _failure.value;
      offsetX = math.sin(t * math.pi * 6) * 1.2 * (1 - t);
      scale = 1 + .06 * math.sin(math.pi * t);
    }

    return Transform.translate(
      offset: Offset(offsetX, 0),
      child: Transform.scale(
        scale: scale,
        child: AnimatedContainer(
          duration: widget.reducedMotion
              ? Duration.zero
              : const Duration(milliseconds: 180),
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: accent.withValues(alpha: .12),
          ),
          child: Center(
            child: AnimatedSwitcher(
              duration: widget.reducedMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 160),
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: ScaleTransition(
                  scale: Tween<double>(begin: .7, end: 1).animate(
                    CurvedAnimation(
                      parent: animation,
                      curve: Curves.easeOutBack,
                    ),
                  ),
                  child: child,
                ),
              ),
              child: Icon(
                _iconFor(status),
                key: ValueKey<OperationQueueStatus>(status),
                size: 18,
                color: accent,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCompletionRing(Color accent) {
    final progress = _completion.value.clamp(0.0, 1.0);
    if (progress >= 1) return const SizedBox.shrink();
    final eased = Curves.easeOutCubic.transform(progress);
    return Opacity(
      opacity: (1 - progress).clamp(0.0, 1.0) * .8,
      child: Transform.scale(
        scale: 1.6 - .6 * eased,
        child: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: accent, width: 1.5),
          ),
        ),
      ),
    );
  }

  Widget _buildFailurePulse(Color accent) {
    final progress = _failure.value.clamp(0.0, 1.0);
    if (progress >= 1) return const SizedBox.shrink();
    final eased = Curves.easeOutCubic.transform(progress);
    return Opacity(
      opacity: (1 - progress).clamp(0.0, 1.0) * .7,
      child: Transform.scale(
        scale: .8 + .8 * eased,
        child: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(color: accent, width: 1.5),
          ),
        ),
      ),
    );
  }

  Widget _buildOrbitRing(Color accent) {
    return Transform.rotate(
      key: ValueKey('operation-queue-orbit-${widget.task.id}'),
      angle: 2 * math.pi * _ambient.value,
      child: CustomPaint(
        size: const Size.square(30),
        painter: _OperationQueueOrbitRingPainter(color: accent),
      ),
    );
  }

  IconData _iconFor(OperationQueueStatus status) {
    return switch (status) {
      OperationQueueStatus.waiting => Icons.more_horiz,
      OperationQueueStatus.completed => Icons.check,
      OperationQueueStatus.failed => Icons.error_outline,
    };
  }

  String _statusLabel(OperationQueueStatus status) {
    return switch (status) {
      OperationQueueStatus.waiting => '等待中',
      OperationQueueStatus.completed => '已完成',
      OperationQueueStatus.failed => '失败',
    };
  }
}

class _OperationQueueOrbitRingPainter extends CustomPainter {
  const _OperationQueueOrbitRingPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 + 2;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final trackPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = color.withValues(alpha: .12);
    canvas.drawCircle(center, radius, trackPaint);
    final arcPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round
      ..color = color.withValues(alpha: .72);
    canvas.drawArc(rect, -math.pi / 2, math.pi * 1.25, false, arcPaint);
  }

  @override
  bool shouldRepaint(covariant _OperationQueueOrbitRingPainter oldDelegate) {
    return oldDelegate.color != color;
  }
}
