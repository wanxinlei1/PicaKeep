/// 「加载过渡」专档：只看「占位 / 无图 → 真图显示」这一段过渡，**不播入场**。
///
/// ## 为什么要单独一档
///
/// 现有预览把「入场动效」和「加载完成」混在两个场景页里，用户看到的是叠加
/// 效果，没法单独判断「图片出现的那一下」该怎么做。本页把它们拆开：
/// 入场固定关闭，只循环演示「占位 → 延迟 → 给图 → 过渡 → 保持 → 重播」。
///
/// ## 5 版候选
///
/// | 版 | 名字 | 过渡 |
/// |---|---|---|
/// | R1 | 微光淡入 | 真图层 opacity 0→1（180ms easeOut），占位底在图片下被完全盖住 |
/// | R2 | 占位底保持 | 占位色块一直垫着；真图渐显，同时占位**图标**交叉淡出（220ms easeOut） |
/// | R3 | 轻缩放淡入 | 真图 opacity 0→1 + scale 0.96→1（200ms easeOutCubic） |
/// | R4 | 硬切 baseline | 无过渡，直接出现（0ms），只作对照 |
/// | R5 | 浮现（加载版） | **整块** opacity 0→1 + scale 0.80→1 + 上浮 8dp→0（260ms easeOutCubic） |
///
/// R1 与 R2 的区别值得亲眼看一眼：R1 的图标是被真图「盖」掉的，R2 的图标是
/// 与真图**交叉淡出**的，后者更像「图显影出来」，前者更像「图翻上来」。
///
/// R5 与列表 V3 入场同源语义（用户认可过 V3 的「整卡浮现」），但**语义不同**：
/// V3 是卡片入场（整卡），R5 是加载完成后整块封面浮现。缩放/上浮作用于整块，
/// 起点由页内「浮现幅度」滑条（0.70–0.95，默认 0.80）控制。
///
/// ## 预览近似
///
/// 真实落地时「浮现」只能作用于**封面层**（图片 + 占位那一块），不能动卡片
/// 布局；本页并排格是自绘的封面块（≈真实封面层），真实卡区用覆盖层整块缩放
/// 近似（卡片内部图片无法从外部 transform）。
///
/// ## 预览近似（落地时不是这样）
///
/// 真实落地必须在**图片层**做（A：`lib/components/comic_tile.dart` 的
/// `frameBuilder`；B：给 `lib/pages/local_library_illust_card.dart` 的 `Image`
/// 补 `frameBuilder`）。预览不改 lib，因此：
/// - 4 版并排小格用「与真实卡同款的封面层」自绘（`secondaryContainer` 底 +
///   `image_not_supported` 图标 + 圆角 8），布局与 `comic_tile.dart:700-710`
///   一致，但**不是** `DownloadedComicTile` 本身；
/// - 上方「真实卡」区用真正的 `DownloadedComicTile`（详细档）+ 一块按内部
///   几何精确对齐的覆盖层做**近似**（详细档封面几何在外部可复刻，简略档不行，
///   所以这里固定详细档）；
/// - 「加载延迟」是人为定时器，不是真实解码耗时。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';

import 'fixtures.dart';

// ───────────────────────────── 参数 ─────────────────────────────

/// 加载过渡的 5 版候选。
enum LoadTransitionVariant {
  /// R1：真图层淡入，占位底在图片下面。
  r1Fade('R1 微光淡入', '真图 opacity 0→1｜180ms easeOut｜占位被盖住'),

  /// R2：占位色块保留、真图渐显，占位图标交叉淡出。
  r2PlaceholderHold('R2 占位底保持', '真图渐显 + 图标交叉淡出｜220ms easeOut｜占位底不动'),

  /// R3：淡入 + 轻缩放。
  r3ScaleFade('R3 轻缩放淡入', '真图 opacity + scale 0.96→1｜200ms easeOutCubic'),

  /// R4：硬切 baseline。
  r4HardCut('R4 硬切（对照）', '无过渡，直接出现｜0ms｜用来量「加了过渡值不值」'),

  /// R5：浮现（加载版）。
  ///
  /// 与列表 V3 入场**同源语义**（整块从更小、更靠下的位置放大到位），但语义
  /// 不同：V3 是「卡片入场」，R5 是「图片加载完成时整块封面浮现」。缩放/上浮
  /// 作用于**整个封面块**（不是图片层内部），起点由页内「浮现幅度」滑条控制
  /// （默认 0.80）。
  r5RiseUp(
    'R5 浮现（加载版）',
    '整块 opacity 0→1 + scale 0.80→1 + 上浮 8dp→0｜260ms easeOutCubic',
  );

  const LoadTransitionVariant(this.label, this.summary);

  final String label;
  final String summary;
}

/// 加载过渡参数表。**唯一来源**：本页的演示、说明文字、将来的落地实现都从这里取。
///
/// 数值是候选起点值，用户可以按观感调；调整必须改在这里。
abstract final class LoadTransitionSpec {
  // ── 逐版参数 ──────────────────────────────────────────────────────────────
  /// R1 淡入时长（`easeOut`：短时长下比 easeOutCubic 更不易显拖）。
  static const Duration r1Duration = Duration(milliseconds: 180);
  static const Curve r1Curve = Curves.easeOut;

  /// R2 交叉淡入时长：比 R1 稍长，让「图标淡出 + 真图淡入」有一段重叠。
  static const Duration r2Duration = Duration(milliseconds: 220);
  static const Curve r2Curve = Curves.easeOut;

  /// R3 缩放淡入：项目里 V3 入场用的是同一组曲线/起点，保持一致。
  static const Duration r3Duration = Duration(milliseconds: 200);
  static const Curve r3Curve = Curves.easeOutCubic;
  static const double r3ScaleFrom = 0.96;

  /// R4 硬切：零时长（仅作对照）。
  static const Duration r4Duration = Duration.zero;

  /// R5 浮现（加载版）：与列表场景的 V3 入场**同源语义**
  ///（整块从更小、更靠下的位置浮现到位），但只在「加载完成」这一刻播。
  ///
  /// 起点从 0.90 调到 **0.80**：用户实测反馈「那个浮现的没有更小的吗，
  /// 也就是更小的样子在放大，就像列表那个一样」—— 0.90 在 ~118dp 的演示块上
  /// 只有约 12dp 的视觉差，几乎看不出「更小」。0.80 在同样块上约 24dp，
  /// 与列表 V3 的观感一致。
  ///
  /// 缩放/位移作用于**整个封面演示块**（不是图片层内部），见 `_CoverDemoBlock`。
  static const Duration r5Duration = Duration(milliseconds: 260);
  static const Curve r5Curve = Curves.easeOutCubic;

  /// R5 的默认起点（「浮现幅度」滑条的初始值）。
  static const double r5ScaleFrom = 0.80;

  /// 「浮现幅度」滑条范围：0.70（更小）– 0.95（更接近硬切）。
  static const double r5ScaleMin = 0.70;
  static const double r5ScaleMax = 0.95;

  /// R5 的上浮距离（与列表 V3 的 8dp 同源）。
  static const double r5Rise = 8;

  // ── 循环时间轴 ────────────────────────────────────────────────────────────
  /// 「加载延迟」默认值：占位先显示 600ms 再给真图。
  static const int defaultLoadDelayMs = 600;

  /// 「加载延迟」滑条范围。
  static const int minLoadDelayMs = 0;
  static const int maxLoadDelayMs = 1500;

  /// 「过渡时长」滑条范围（统一覆盖 5 版的时长；R4 恒为 0）。
  ///
  /// 上限从 400ms 提到 **1500ms**（用户要求「过渡时长的条子增加到 1500ms」），
  /// 用来观察「慢过渡」是否比短过渡更适合封面显影。
  static const int minTransitionMs = 80;
  static const int maxTransitionMs = 1500;

  /// 滑条步长（20ms）：1420ms 跨度用 20ms → 71 段，手感够细又不至于拖不精确。
  static const int transitionStepMs = 20;

  /// 「过渡时长」滑条默认值 = 各版自身值的最大者（R5 260ms）。
  ///
  /// 取最大值而不是平均：默认状态下每版都应按自己的原生时长演示，
  /// 只有用户主动拖滑条时才统一覆盖（R4 恒 0）。
  static const int defaultTransitionMs = 260;

  /// 过渡播完后保持多久再重播（让用户看清终态）。
  static const Duration holdDuration = Duration(milliseconds: 900);

  // ── 与真实卡片对齐的几何/视觉常量 ─────────────────────────────────────────
  /// 占位底色/图标取自真实卡：`comic_tile.dart:704-707`（`secondaryContainer`）、
  /// `:940`（`Icons.image_not_supported`）。封面圆角 8 同 `:706`。
  static const double coverRadius = 8;
  static const double placeholderIconSize = 22;

  /// 自绘并排小格的目标宽度（4 列 × ~86，取 76 留余量）。
  static const double demoCoverWidth = 76;

  /// 上方真实卡演示区的固定卡片尺寸（详细档行高 164 的等比缩放版）。
  ///
  /// 用固定尺寸 + `FittedBox` 缩放到可用宽度，这样内部几何（封面宽 =
  /// (高度-16) × 0.68）是确定的，覆盖层才能精确对齐。
  static const Size realCardSize = Size(320, 140);

  /// 该版本在给定「过渡时长覆盖值」下的实际时长。R4 恒 0，其余取覆盖值。
  static Duration transitionDurationFor(
    LoadTransitionVariant variant,
    Duration override,
  ) {
    if (variant == LoadTransitionVariant.r4HardCut) return Duration.zero;
    return override;
  }

  /// 该版本的原始时长（滑条未覆盖时的默认）。
  static Duration baseDurationFor(LoadTransitionVariant variant) =>
      switch (variant) {
        LoadTransitionVariant.r1Fade => r1Duration,
        LoadTransitionVariant.r2PlaceholderHold => r2Duration,
        LoadTransitionVariant.r3ScaleFade => r3Duration,
        LoadTransitionVariant.r4HardCut => r4Duration,
        LoadTransitionVariant.r5RiseUp => r5Duration,
      };

  /// 该版本的曲线。
  static Curve curveFor(LoadTransitionVariant variant) => switch (variant) {
        LoadTransitionVariant.r1Fade => r1Curve,
        LoadTransitionVariant.r2PlaceholderHold => r2Curve,
        LoadTransitionVariant.r3ScaleFade => r3Curve,
        LoadTransitionVariant.r4HardCut => Curves.linear,
        LoadTransitionVariant.r5RiseUp => r5Curve,
      };

  /// 「图片就绪」过渡的画面帧：只算 opacity / scale / translateY。
  ///
  /// **场景页（列表 / 瀑布流）也用它**：那边的「加载完成」只会用各版**默认
  /// 参数**（[baseDurationFor] / [curveFor] / 本函数的默认幅度），与加载过渡页
  /// 的滑条完全解耦 —— 用户在本页把时长拖到 1500ms 或把 R5 起点拖到 0.70，
  /// 不会改变场景页里的组合表现。
  ///
  /// [curvedProgress] 必须是**已按曲线变换**的进度（0..1）。
  /// [scaleFrom] 是「浮现幅度」覆盖值：R3/R5 用它当缩放起点；R1/R2/R4 忽略。
  /// 传 null 时各版用自己的默认起点（R3 0.96 / R5 0.80）。
  static ({double opacity, double scale, double translateY}) readyFrame(
    LoadTransitionVariant variant,
    double curvedProgress, {
    double? scaleFrom,
  }) {
    final double t = curvedProgress.clamp(0.0, 1.0).toDouble();
    switch (variant) {
      case LoadTransitionVariant.r1Fade:
        return (opacity: t, scale: 1, translateY: 0);
      case LoadTransitionVariant.r2PlaceholderHold:
        // 保留用户已经认可的「亮一下」语义：不从全透明起，避免一图两动。
        return (
          opacity: 0.72 + (1 - 0.72) * t,
          scale: 1,
          translateY: 0,
        );
      case LoadTransitionVariant.r3ScaleFade:
        final double from = scaleFrom ?? r3ScaleFrom;
        return (
          opacity: t,
          scale: from + (1 - from) * t,
          translateY: 0,
        );
      case LoadTransitionVariant.r4HardCut:
        // 硬切：始终终态（无过渡可看）。
        return (opacity: 1, scale: 1, translateY: 0);
      case LoadTransitionVariant.r5RiseUp:
        final double from = scaleFrom ?? r5ScaleFrom;
        return (
          opacity: t,
          scale: from + (1 - from) * t,
          translateY: r5Rise * (1 - t),
        );
    }
  }
}

// ───────────────────────────── 页面 ─────────────────────────────

/// 本页所处的循环阶段。
enum _LoadPhase {
  /// 占位显示中（模拟加载）。
  loading,

  /// 真图已给，过渡进行中。
  revealing,

  /// 过渡已结束，保持终态。
  holding,
}

/// 加载过渡的「可调参数」快照：过渡时长 + 浮现幅度。
///
/// **Shell 级共享状态**（单一来源）：加载过渡页的两条滑条与列表/瀑布流场景页
/// 里的「加载完成」过渡读的是同一份值，所以在加载过渡页调好的参数能直接在
/// 真实滚动场景里看到（用户需求原话：「能使加载过渡那边的参数在卡片列表那边
/// 的预览生效吗，我想好好看」）。
///
/// 语义：
/// - [durationMs]：R1/R2/R3/R5 的实际过渡时长（80–1500）；**R4 恒 0**（硬切）。
/// - [riseScaleFrom]：「浮现幅度」，只有需要缩放的 R3/R5 使用；R1/R2/R4 忽略。
@immutable
class LoadTransitionTuning {
  const LoadTransitionTuning({
    this.durationMs = LoadTransitionSpec.defaultTransitionMs,
    this.riseScaleFrom = LoadTransitionSpec.r5ScaleFrom,
  });

  final int durationMs;
  final double riseScaleFrom;

  LoadTransitionTuning copyWith({int? durationMs, double? riseScaleFrom}) =>
      LoadTransitionTuning(
        durationMs: durationMs ?? this.durationMs,
        riseScaleFrom: riseScaleFrom ?? this.riseScaleFrom,
      );

  /// 该版本实际用的过渡时长（R4 恒 0）。
  Duration durationFor(LoadTransitionVariant variant) =>
      variant == LoadTransitionVariant.r4HardCut
          ? Duration.zero
          : Duration(milliseconds: durationMs);

  /// 该版本实际用的缩放起点：只有 R3/R5 用；其它版本返回 null（忽略幅度）。
  double? scaleFromFor(LoadTransitionVariant variant) =>
      switch (variant) {
        LoadTransitionVariant.r3ScaleFade ||
        LoadTransitionVariant.r5RiseUp =>
          riseScaleFrom,
        _ => null,
      };

  @override
  bool operator ==(Object other) =>
      other is LoadTransitionTuning &&
      other.durationMs == durationMs &&
      other.riseScaleFrom == riseScaleFrom;

  @override
  int get hashCode => Object.hash(durationMs, riseScaleFrom);

  @override
  String toString() =>
      'LoadTransitionTuning(${durationMs}ms, ${riseScaleFrom.toStringAsFixed(2)})';
}

/// 「加载过渡」专档页：5 版并排 + 真实卡演示 + 两条滑条 + 自动循环/重播。
///
/// 与入场动效**解耦**：本页不创建 `CoverMotionEntrance`，也不读
/// `_entranceEnabled`；入场固定视为关闭（页内有说明）。
class LoadTransitionScene extends StatefulWidget {
  const LoadTransitionScene({
    super.key,
    required this.tuning,
    required this.onTuningChanged,
  });

  /// Shell 级共享参数（过渡时长 / 浮现幅度）。本页滑条与场景页读同一份。
  final LoadTransitionTuning tuning;

  /// 滑条松手后把新参数上报给 Shell（Shell 更新共享状态并让场景页重播）。
  ///
  /// 拖动过程中不上报：只改本页 local 值做即时反馈，否则每一帧都会触发
  /// Shell setState + 场景整批重建，手感会卡。
  final ValueChanged<LoadTransitionTuning> onTuningChanged;

  @override
  State<LoadTransitionScene> createState() => LoadTransitionSceneState();
}

/// 对外暴露 State，仅为了让外壳的「重播」按钮能触发一次重播（方法语义私有）。
class LoadTransitionSceneState extends State<LoadTransitionScene>
    with TickerProviderStateMixin {
  /// 4 版共用的一条过渡进度（0..1 走完「过渡时长」滑条的值）。
  ///
  /// 共用而不是每版一个 controller：这样五列是**同一时刻**对齐的，谁快谁慢
  /// 一眼可比（同一时间轴上并排比较）。
  late final AnimationController _transition = AnimationController(
    vsync: this,
    duration: const Duration(
      milliseconds: LoadTransitionSpec.defaultTransitionMs,
    ),
  );

  Timer? _delayTimer;
  Timer? _holdTimer;

  _LoadPhase _phase = _LoadPhase.loading;

  double _loadDelayMs = LoadTransitionSpec.defaultLoadDelayMs.toDouble();

  /// 过渡时长（local 镜像，拖动中即时生效；松手后上报 Shell 共享状态）。
  double _transitionMs = LoadTransitionSpec.defaultTransitionMs.toDouble();

  /// R5「浮现幅度」起点（local 镜像；0.70–0.95）。
  double _riseScaleFrom = LoadTransitionSpec.r5ScaleFrom;
  bool _autoReplay = true;

  @override
  void initState() {
    super.initState();
    // 从 Shell 共享状态初始化：切回本页时数值与场景页保持一致。
    _transitionMs = widget.tuning.durationMs.toDouble();
    _riseScaleFrom = widget.tuning.riseScaleFrom;
    _transition.addStatusListener(_onTransitionStatus);
    _restartLoop();
  }

  @override
  void didUpdateWidget(covariant LoadTransitionScene oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 共享状态被别处改动（例如以后从场景页调）时同步 local 镜像。
    if (oldWidget.tuning != widget.tuning) {
      _transitionMs = widget.tuning.durationMs.toDouble();
      _riseScaleFrom = widget.tuning.riseScaleFrom;
    }
  }

  /// 真图是否已交给卡片（决定占位是否还在）。
  bool get _imageGiven =>
      _phase != _LoadPhase.loading;

  @override
  void dispose() {
    _cancelTimers();
    _transition.removeStatusListener(_onTransitionStatus);
    _transition.dispose();
    super.dispose();
  }

  void _cancelTimers() {
    _delayTimer?.cancel();
    _delayTimer = null;
    _holdTimer?.cancel();
    _holdTimer = null;
  }

  void _onTransitionStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    if (!mounted) return;
    setState(() => _phase = _LoadPhase.holding);
    if (!_autoReplay) return;
    _holdTimer?.cancel();
    _holdTimer = Timer(LoadTransitionSpec.holdDuration, () {
      if (!mounted || !_autoReplay) return;
      _restartLoop();
    });
  }

  /// 从头开始一轮：占位 → 延迟 → 给图 → 播过渡。
  void _restartLoop() {
    _cancelTimers();
    _transition.stop();
    _transition.value = 0;
    setState(() => _phase = _LoadPhase.loading);

    _delayTimer = Timer(Duration(milliseconds: _loadDelayMs.round()), () {
      if (!mounted) return;
      setState(() => _phase = _LoadPhase.revealing);
      // 给图之后再起进度：先让「真图已在卡片里（占位撤掉）」这一帧画出来，
      // 下一帧才开始过渡，否则过渡的第 0 帧会因为同帧重建被跳过。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _transition.duration = Duration(milliseconds: _transitionMs.round());
        _transition.forward(from: 0);
      });
    });
  }

  // ── 控件回调 ──────────────────────────────────────────────────────────────

  void _applyLoadDelay(double value) {
    final int ms = value.round();
    if (ms == _loadDelayMs.round()) return;
    setState(() => _loadDelayMs = ms.toDouble());
    _restartLoop();
  }

  void _applyTransitionDuration(double value) {
    final int ms = value.round();
    setState(() => _transitionMs = ms.toDouble());
    // 只改下一次播放的时长（当前 simulation 已按旧时长生成）。
    _transition.duration = Duration(milliseconds: ms);
    // 上报 Shell：场景页里同样的「加载完成」过渡会立刻改用这个时长。
    //
    // **必须与共享状态比较、不能与 local 镜像比较**：拖动过程中 `onChanged`
    // 已经把 `_transitionMs` 改成新值，若这里比 `_transitionMs` 就会直接 return，
    // 共享状态永远传不出去（实测就是这么漏掉的）。
    if (ms != widget.tuning.durationMs) {
      widget.onTuningChanged(widget.tuning.copyWith(durationMs: ms));
    }
    _restartLoop();
  }

  /// 「浮现幅度」滑条：R3/R5 的缩放起点，松手后重启循环 + 上报 Shell。
  void _applyRiseScale(double value) {
    // 滑条步长 0.01，避免浮点噪声导致每帧都 setState。
    final double next = (value * 100).roundToDouble() / 100;
    setState(() => _riseScaleFrom = next);
    // 同上：与共享状态比较，避免被「拖动中已更新的 local 镜像」短路。
    if ((next - widget.tuning.riseScaleFrom).abs() >= 0.005) {
      widget.onTuningChanged(widget.tuning.copyWith(riseScaleFrom: next));
    }
    _restartLoop();
  }

  void _toggleAutoReplay(bool value) {
    setState(() => _autoReplay = value);
    if (value) {
      _restartLoop();
    } else {
      _cancelTimers();
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final Widget body = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildIntro(context),
            _buildSliders(context),
            Expanded(child: _buildColumns(context)),
          ],
        );
        if (constraints.maxHeight >= 420) return body;
        // 极矮（窗口被压扁）时退回可滚动，绝不溢出。
        return SingleChildScrollView(
          child: SizedBox(height: 420, child: body),
        );
      },
    );
  }

  Widget _buildIntro(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
      child: Text(
        '只演示「占位 → 真图」这一段，不含入场。真实落地要在图片层 frameBuilder 上做。',
        style: theme.textTheme.bodySmall?.copyWith(
          color: colorScheme.onSurfaceVariant,
        ),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  // ── 控制行 ────────────────────────────────────────────────────────────────

  Widget _buildSliders(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final String phaseLabel = switch (_phase) {
      _LoadPhase.loading => '加载中（占位）',
      _LoadPhase.revealing => '过渡中',
      _LoadPhase.holding => '已显示',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text('加载延迟 ${_loadDelayMs.round()}ms',
                  style: theme.textTheme.labelSmall),
              const Spacer(),
              Text(
                phaseLabel,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.primary,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            ),
            child: Slider(
              value: _loadDelayMs,
              min: LoadTransitionSpec.minLoadDelayMs.toDouble(),
              max: LoadTransitionSpec.maxLoadDelayMs.toDouble(),
              divisions:
                  LoadTransitionSpec.maxLoadDelayMs - LoadTransitionSpec.minLoadDelayMs,
              onChangeEnd: _applyLoadDelay,
              onChanged: (double value) =>
                  setState(() => _loadDelayMs = value.roundToDouble()),
              // 拖动中只改数字，松手才重启循环 —— 否则每帧都重头开始，
              // 什么都看不清（场景页的两条共享滑条同一取舍）。
            ),
          ),
          Row(
            children: <Widget>[
              Text('过渡时长 ${_transitionMs.round()}ms',
                  style: theme.textTheme.labelSmall),
              const Spacer(),
              Text(
                'R4 恒 0ms',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: 10,
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            ),
            child: Slider(
              value: _transitionMs,
              min: LoadTransitionSpec.minTransitionMs.toDouble(),
              max: LoadTransitionSpec.maxTransitionMs.toDouble(),
              divisions: (LoadTransitionSpec.maxTransitionMs -
                      LoadTransitionSpec.minTransitionMs) ~/
                  LoadTransitionSpec.transitionStepMs,
              onChangeEnd: _applyTransitionDuration,
              onChanged: (double value) =>
                  setState(() => _transitionMs = value.roundToDouble()),
            ),
          ),
          Row(
            children: <Widget>[
              Text(
                '浮现幅度 起点 ${_riseScaleFrom.toStringAsFixed(2)}',
                style: theme.textTheme.labelSmall,
              ),
              const Spacer(),
              Text(
                '仅 R5：整块从多大开始放大',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: 10,
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 2,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
            ),
            child: Slider(
              value: _riseScaleFrom,
              min: LoadTransitionSpec.r5ScaleMin,
              max: LoadTransitionSpec.r5ScaleMax,
              divisions: ((LoadTransitionSpec.r5ScaleMax -
                          LoadTransitionSpec.r5ScaleMin) *
                      100)
                  .round(),
              onChangeEnd: _applyRiseScale,
              onChanged: (double value) =>
                  setState(() => _riseScaleFrom = value),
            ),
          ),
          Row(
            children: <Widget>[
              FilterChip(
                label: const Text('自动循环'),
                selected: _autoReplay,
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                onSelected: _toggleAutoReplay,
              ),
              const SizedBox(width: 6),
              FilledButton.tonalIcon(
                onPressed: _restartLoop,
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.replay, size: 16),
                label: const Text('重播'),
              ),
              const Spacer(),
              Text(
                '同一时间轴对比',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: 10,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ── 5 版并排（2 行网格 3+2）+ 真实卡 ─────────────────────────────────────

  /// 5 版用「2 行网格（3+2）」而不是横向可滑的 5 列。
  ///
  /// 理由：
  /// - 390 宽下 5 列每列只有约 68dp，版名（「R5 浮现（加载版）」）会被截成
  ///   「R5 浮…」，加横向滚动又会让「哪一列是 R5」需要滑动才能看到，违背
  ///   「并排对比、一眼看全」；
  /// - 2 行网格每列约 118dp，版名/时长/状态都能完整显示，且 5 版**同屏可见**，
  ///   不用动手指头就能横向比较；
  /// - 滑条/开关/重播仍在网格上方，完全不受影响（横向滚动方案会把它们和
  ///   网格挤在同一个滚动区里，容易出现「滑到 R5 时看不到滑条」）。
  Widget _buildColumns(BuildContext context) {
    const List<LoadTransitionVariant> variants =
        LoadTransitionVariant.values;
    // 第一行 3 个、第二行 2 个；第二行用等宽占位让两列与上行对齐。
    final List<LoadTransitionVariant> firstRow = variants.take(3).toList();
    final List<LoadTransitionVariant> secondRow = variants.skip(3).toList();

    Widget row(List<LoadTransitionVariant> items, {required bool padTail}) {
      final int slots = padTail ? 3 : 1;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (int i = 0; i < items.length; i++)
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(
                  left: i == 0 ? 0 : 3,
                  right: i == items.length - 1 ? 0 : 3,
                ),
                child: _LoadColumn(
                  variant: items[i],
                  transition: _transition,
                  imageGiven: _imageGiven,
                  transitionMs: _transitionMs.round(),
                  coverIndex: variants.indexOf(items[i]),
                  scaleFrom: _riseScaleFrom,
                ),
              ),
            ),
          // 第二行只有 2 项时补一个等宽空位，避免两列被拉宽后与上行错位。
          if (padTail && items.length < slots)
            for (int i = items.length; i < slots; i++)
              const Expanded(child: SizedBox.shrink()),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Expanded(
            flex: 3,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(child: row(firstRow, padTail: true)),
                const SizedBox(height: 3),
                Expanded(child: row(secondRow, padTail: true)),
              ],
            ),
          ),
          const SizedBox(height: 6),
          Expanded(flex: 2, child: _buildRealCard(context)),
        ],
      ),
    );
  }

  /// 真实 `DownloadedComicTile` 演示：选一版过渡（R5 浮现）在真卡上看。
  ///
  /// 换成 R5 而不是 R2：R5 现在作用于**整块封面**，在真实卡上最容易看出
  /// 「整块从更小浮现」的观感；R2 的交叉淡入在并排格里已经能看清。
  Widget _buildRealCard(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    const LoadTransitionVariant variant = LoadTransitionVariant.r5RiseUp;
    final ListCardFixture fixture = listCardFixtures.first;
    final int durationMs = _transitionMs.round();

    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '真实列表卡（详细档）：${variant.label} 的覆盖层近似',
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontSize: 10,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 4),
          Expanded(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.topLeft,
              child: _RealCardDemo(
                fixture: fixture,
                transition: _transition,
                imageGiven: _imageGiven,
                transitionMs: durationMs,
                variant: variant,
                scaleFrom: _riseScaleFrom,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────────── 4 版并排小格 ─────────────────────────────

/// 并排里的一列：版名 + 参数 + 封面演示块 + 状态。
///
/// 封面块是**与真实卡同款的封面层**（占位底 + 图标 + 圆角 8），不是整卡 ——
/// 4 列 × ~86dp 放不下真实的详细档卡片，而且过渡本来就只该作用于图片层。
class _LoadColumn extends StatelessWidget {
  const _LoadColumn({
    required this.variant,
    required this.transition,
    required this.imageGiven,
    required this.transitionMs,
    required this.coverIndex,
    required this.scaleFrom,
  });

  final LoadTransitionVariant variant;
  final Animation<double> transition;
  final bool imageGiven;
  final int transitionMs;
  final int coverIndex;

  /// R5「浮现幅度」起点（0.70–0.95）。
  final double scaleFrom;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colorScheme = theme.colorScheme;
    final bool isHardCut = variant == LoadTransitionVariant.r4HardCut;
    final bool isR5 = variant == LoadTransitionVariant.r5RiseUp;
    final String stateLabel = !imageGiven
        ? '加载中'
        : (transition.value >= 1 ? '已显示' : '过渡中');
    final int effectiveMs = LoadTransitionSpec.transitionDurationFor(
      variant,
      Duration(milliseconds: transitionMs),
    ).inMilliseconds;
    // R5 额外把「当前起点」写进参数行，滑条一动这里就跟着变，用户不用猜。
    final String durationLabel = isHardCut
        ? '0ms'
        : (isR5
            ? '${effectiveMs}ms · ${scaleFrom.toStringAsFixed(2)}→1'
            : '${effectiveMs}ms');

    return Container(
      padding: const EdgeInsets.fromLTRB(4, 5, 4, 5),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            variant.label,
            style: theme.textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w700,
              fontSize: 11,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          Text(
            durationLabel,
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.primary,
              fontWeight: FontWeight.w700,
              fontSize: 10,
            ),
            maxLines: 1,
          ),
          const SizedBox(height: 4),
          Expanded(
            child: Align(
              alignment: Alignment.topCenter,
              child: AnimatedBuilder(
                animation: transition,
                builder: (BuildContext context, Widget? _) {
                  return _CoverDemoBlock(
                    variant: variant,
                    progress: transition.value,
                    imageGiven: imageGiven,
                    coverIndex: coverIndex,
                    width: LoadTransitionSpec.demoCoverWidth,
                    scaleFrom: scaleFrom,
                  );
                },
              ),
            ),
          ),
          const SizedBox(height: 3),
          Text(
            stateLabel,
            style: theme.textTheme.labelSmall?.copyWith(
              color: imageGiven ? colorScheme.primary : colorScheme.outline,
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
            maxLines: 1,
          ),
        ],
      ),
    );
  }
}

/// 与真实卡同款的封面层演示块（占位底 + 图标 + 真图）。
///
/// 4 版差异全部在这里实现；**只动 opacity / transform，不改尺寸**。
class _CoverDemoBlock extends StatelessWidget {
  const _CoverDemoBlock({
    required this.variant,
    required this.progress,
    required this.imageGiven,
    required this.coverIndex,
    required this.width,
    required this.scaleFrom,
  });

  final LoadTransitionVariant variant;

  /// 共用过渡进度 0..1（已按滑条时长归一化）。
  final double progress;
  final bool imageGiven;
  final int coverIndex;
  final double width;

  /// R5「浮现幅度」的起点（0.70–0.95，来自页内滑条）。其它版本忽略。
  final double scaleFrom;

  @override
  Widget build(BuildContext context) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    // 并排小格用 3:4 固定比例，与已下载页详细档封面比例接近。
    final double height = width * 4 / 3;

    final Widget placeholder = ColoredBox(
      color: colorScheme.secondaryContainer,
      child: Center(
        child: Icon(
          Icons.image_not_supported,
          size: LoadTransitionSpec.placeholderIconSize,
          color: colorScheme.onSecondaryContainer,
        ),
      ),
    );

    final Widget image = Image(
      image: CoverFixtures.instance.coverAt(coverIndex),
      fit: BoxFit.cover,
      gaplessPlayback: true,
    );

    // 未给图：只显示占位。
    if (!imageGiven) {
      return _frame(width, height, placeholder);
    }

    // 硬切 baseline：给图即终态，零过渡。
    if (variant == LoadTransitionVariant.r4HardCut) {
      return _frame(width, height, image);
    }

    final double curved =
        LoadTransitionSpec.curveFor(variant).transform(progress.clamp(0.0, 1.0));
    // 统一从 `readyFrame` 取帧（场景页也用同一个函数，保证「同一套过渡语义」）。
    // 本页的「浮现幅度」滑条覆盖 R3/R5 的缩放起点。
    final ({double opacity, double scale, double translateY}) frame =
        LoadTransitionSpec.readyFrame(
      variant,
      curved,
      scaleFrom: scaleFrom,
    );

    // R3 轻缩放（0.96）**只缩图片层**（占位底不动，避免露背景）；
    // R5 的缩放/上浮作用于整块（在末尾处理）。
    final double imageScale =
        variant == LoadTransitionVariant.r3ScaleFade ? frame.scale : 1.0;

    // R2 的占位图标一直浮在真图上方并同步淡出（交叉淡入）；R1/R3/R4/R5 的图标
    // 被真图自然盖住（占位底在图片下面）。
    final bool keepIconOnTop = variant == LoadTransitionVariant.r2PlaceholderHold;

    final Widget imageLayer = Transform.scale(
      scale: imageScale,
      child: Opacity(
        opacity: frame.opacity.clamp(0.0, 1.0),
        child: image,
      ),
    );

    final Widget stack = Stack(
      fit: StackFit.expand,
      children: <Widget>[
        // 占位底：R2 明确「保持不动」，其余版本也在图片下面垫着（避免露白/黑板）。
        placeholder,
        imageLayer,
        if (keepIconOnTop)
          Opacity(
            // 图标与真图交叉淡出：真图越清楚，图标越淡。
            opacity: (1 - curved).clamp(0.0, 1.0),
            child: Center(
              child: Icon(
                Icons.image_not_supported,
                size: LoadTransitionSpec.placeholderIconSize,
                color: colorScheme.onSecondaryContainer,
              ),
            ),
          ),
      ],
    );

    final Widget block = _frame(width, height, stack);

    // R5 浮现：用 frame 里的 scale / translateY 作用于**整块**（含占位底与真图），
    // 视觉上就是「一块更小的封面从下方浮上来放大到位」，与列表场景 V3 的整卡
    // 浮现一致。这是用户点名要的观感（缩放做在图片层内部时，占位底不动，
    // 看起来像「图在框里放大」，而不是「整块浮现」）。
    if (variant != LoadTransitionVariant.r5RiseUp) return block;

    return Transform.translate(
      offset: Offset(0, frame.translateY),
      child: Transform.scale(scale: frame.scale, child: block),
    );
  }

  Widget _frame(double width, double height, Widget child) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(LoadTransitionSpec.coverRadius),
      child: SizedBox(width: width, height: height, child: child),
    );
  }
}

// ───────────────────────────── 真实卡演示 ─────────────────────────────

/// 真实 `DownloadedComicTile`（详细档）+ 按内部几何精确对齐的覆盖层。
///
/// 详细档封面几何（`lib/components/comic_tile.dart:684-710`）：
/// - 卡片 `Padding(fromLTRB(16, 8, 24, 8))`；
/// - 封面 `Container` 宽 = `(卡片高 - 16) * 0.68`、高撑满内边距区、圆角 8。
/// 所以覆盖层 left=16、top=8、宽 = `(h-16)*0.68`、高 = `h-16`。
class _RealCardDemo extends StatelessWidget {
  const _RealCardDemo({
    required this.fixture,
    required this.transition,
    required this.imageGiven,
    required this.transitionMs,
    required this.variant,
    required this.scaleFrom,
  });

  final ListCardFixture fixture;
  final Animation<double> transition;
  final bool imageGiven;
  final int transitionMs;
  final LoadTransitionVariant variant;

  /// R5「浮现幅度」起点（0.70–0.95）。
  final double scaleFrom;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    const Size size = LoadTransitionSpec.realCardSize;
    // 详细档卡片高 140 → 内部高 = 140-16 = 124，封面宽 = 124*0.68 = 84.3。
    final double coverHeight = size.height - 16;
    final double coverWidth = coverHeight * 0.68;

    return SizedBox(
      width: size.width,
      height: size.height,
      child: Stack(
        children: <Widget>[
          // 真实卡片：这时 provider 已按「是否给图」切换。
          ComicSelectionFrame(
            selected: false,
            child: ClipRRect(
              borderRadius:
                  BorderRadius.circular(kComicSelectionFrameRadius),
              child: DownloadedComicTile(
                name: fixture.name,
                author: fixture.author,
                imagePath: File(''),
                imageProvider: imageGiven
                    ? CoverFixtures.instance.coverAt(fixture.coverIndex)
                    : null,
                type: fixture.type,
                tag: fixture.tags,
                size: fixture.size,
                optimizeCoverDecode: true,
                maxTagRows: 2,
                isFavoriteOverride: false,
                readingHistoryOverride: null,
                onTap: () {},
                onLongTap: () {},
                onSecondaryTap: (TapDownDetails _) {},
              ),
            ),
          ),
          // 覆盖层：只在「已给图」时叠上去，模拟图片层过渡。
          //
          // R5 是「整块浮现」：覆盖层整体**从 scaleFrom 放大到 1 + 上浮 8dp**
          // 同时淡出。这样在真实卡上看到的就是「一块更小的封面从下方浮上来、
          // 放大到位并透出真图」，与并排格 / 列表 V3 的语义一致。
          //
          // 近似说明：真实卡内部的图片由卡片自己绘制，外部无法对它做 transform，
          // 所以这里用「覆盖层整块缩放 + 淡出」来表现；落地时应直接对封面层做
          // transform（不动卡片布局）。
          if (imageGiven)
            Positioned(
              left: 16,
              top: 8,
              width: coverWidth,
              height: coverHeight,
              child: IgnorePointer(
                child: AnimatedBuilder(
                  animation: transition,
                  builder: (BuildContext context, Widget? _) {
                    final double curved = LoadTransitionSpec.curveFor(variant)
                        .transform(transition.value.clamp(0.0, 1.0));
                    final double veil = 1 - curved;
                    if (veil <= 0.01) return const SizedBox.shrink();

                    Widget layer = DecoratedBox(
                      decoration: BoxDecoration(
                        color: theme.colorScheme.secondaryContainer
                            .withValues(alpha: veil),
                        borderRadius: BorderRadius.circular(
                          LoadTransitionSpec.coverRadius,
                        ),
                      ),
                    );
                    if (variant == LoadTransitionVariant.r5RiseUp) {
                      // 整块缩放 + 上浮：缩放中心放在底部中心，看起来像
                      // 「从底下浮上来」，而不是「原地缩小」。
                      final double blockScale =
                          scaleFrom + (1 - scaleFrom) * curved;
                      layer = Transform.translate(
                        offset: Offset(
                          0,
                          LoadTransitionSpec.r5Rise * (1 - curved),
                        ),
                        child: Transform.scale(scale: blockScale, child: layer),
                      );
                    }
                    return layer;
                  },
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 便于外壳读取「本页重播」的钩子。
///
/// 用全局 key 而不是回调：本页与外壳分属不同文件，且外壳只在 AppBar 上放一个
/// 重播按钮。key 是唯一稳定引用，比在构造链上层层传 callback 干净。
final GlobalKey<LoadTransitionSceneState> loadTransitionSceneKey =
    GlobalKey<LoadTransitionSceneState>();