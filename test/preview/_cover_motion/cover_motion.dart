/// 「封面显示动效」预览的动效核心。
///
/// 只放三样东西，其余（卡片、夹具、壳）在别的文件：
/// 1. [CoverMotionVariant] / [CoverMotionFlavor]：用户要挑的 5 版候选 × 3 种卡片形态；
/// 2. [CoverMotionSpec]：**唯一**的参数表（时长 / 曲线 / 位移 / 缩放 / 错峰 /
///    图片就绪淡入）。预览页、设置页、将来的落地实现都必须从这里取值，
///    避免「实验室一个速度、线上另一个速度」。
/// 3. [CoverMotionEntrance]：逐卡包装。负责「首次进入视口播一次入场」+
///    「图片就绪播一次淡入」+「已播过不重播」+「减弱动画直接终态」。
///
/// ## 两条不能破的约束
///
/// - **只用 opacity / transform**：卡片高度由网格 delegate 预先排好，任何会改
///   布局尺寸的动画都会让 `CoverDecodeTarget` 换 key 重新解码（按底层 provider
///   + 两轴尺寸 + fit 做值比较），代价是每帧重新解码一张封面。
/// - **每个控制器必须 dispose**：一屏同时 6-12 张卡、每卡两个控制器，漏一个就是
///   常驻 ticker。
///
/// ## 「入场」与「图片就绪」为什么是两段
///
/// 一次出现只归一个动效所有 —— 卡片级入场（位移/缩放/整卡淡入）只由「首次进入
/// 可视区」驱动，每个条目最多一次；图片级就绪只做「占位 → 真图」的交叉淡入，
/// 不再位移、不再缩放。预览里必须能**分别关闭**这两半。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable, immutable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';
import 'package:picakeep/foundation/image_pipeline/cover_thumbnail_size.dart'
    show coverFramePhysicalTarget;

import 'load_transition.dart'
    show LoadTransitionSpec, LoadTransitionTuning, LoadTransitionVariant;

/// 动效作用的卡片形态。
///
/// 三种形态的差异来自调研事实：列表详细档的封面有独立圆角容器、简略档
/// 「整卡即封面」（所以 V3 缩放在简略档必须退化成纯淡入，否则标题一起缩放），
/// 瀑布流的格子高度由 `AspectRatio` 预先排好、位移要更小。
enum CoverMotionFlavor {
  /// 已下载列表 · 详细档（卡片高 164）。
  listDetailed('已下载·详细档', isList: true),

  /// 已下载列表 · 简略档（整卡即封面）。
  listBrief('已下载·简略档', isList: true),

  /// 图集插画瀑布流。
  waterfall('插画瀑布流', isList: false);

  const CoverMotionFlavor(this.label, {required this.isList});

  final String label;

  /// 是否属于列表场景（V3 的列表专属参数只看这个）。
  final bool isList;
}

/// 让用户挑的候选版本（V1/V2/V3 来自调研 04，V4/V6 为用户追加）。
enum CoverMotionVariant {
  /// V1 微光：只淡入，最保守。同时是「图片加载完成」最自然的处理。
  v1FadeOnly('V1 微光', '透明度 0→1，无位移', '最保守：性能最好、两场景零布局风险'),

  /// V2 浮起：主推。最贴「往下滚动，内容浮出来」的直觉。
  v2FadeRise('V2 浮起', '淡入 + 上浮 16dp（瀑布流 10dp）', '主推：项目已有 220ms / easeOutCubic / 小位移先例'),

  /// V3 浮现：轻缩放，能明确回答「加载完成有动效」。
  v3ScaleFade(
    'V3 浮现',
    '缩放 0.90→1 + 上浮 8dp',
    '用户实测偏好：缩放 0.90→1 + 上浮 8dp、260ms；简略档退化为纯淡入',
  ),

  /// V4 交错：用户 2026-11-25 追加，参数可在滑条上自调（见 [CoverMotionV4Tuning]）。
  ///
  /// 「一个接一个」上浮；瀑布流沿用「只位移不动透明度」（卡片等图时已可见，
  /// 淡入会变成先消失一帧）。
  v4Stagger(
    'V4 交错',
    '淡入 + 上浮 24dp，按出现顺序每张递增 120ms',
    '600ms / easeOutCubic / 120ms 步长（最多 4 档）→ 逐个上浮；瀑布流只位移',
  ),

  /// V6 波浪：能体现「成批出现」的节奏的版本。
  v6Stagger('V6 波浪', '淡入 + 上浮 10dp，同批每项递增 40ms', '总窗口 ≤320ms；按出现顺序错峰，不按固定 index 累加');

  const CoverMotionVariant(this.label, this.summary, this.note);

  /// 版本名（如「V1 微光」）。
  final String label;

  /// 一句话参数说明。
  final String summary;

  /// 一句话取舍说明（界面展示给用户看）。
  final String note;
}

/// V4 交错档的**可调参数**（用户在滑条上自己拉）。
///
/// 三个值都按「用户手感」开放：时长 200–1200ms、步长 20–240ms、位移 8–40dp。
/// [CoverMotionSpec] 里的 `v4Duration` / `v4StaggerStep` / `v4Rise` 只是**默认
/// 值**；实际渲染读这里（列表组与瀑布流组各存一份，互不影响）。
@immutable
class CoverMotionV4Tuning {
  const CoverMotionV4Tuning({
    this.durationMs = 600,
    this.staggerStepMs = 120,
    this.riseDp = 24,
  });

  /// 滑条范围（UI 与 `sanitized` 共用，避免两处各写一份）。
  static const int minDurationMs = 200;
  static const int maxDurationMs = 1200;
  static const int durationStepMs = 20;

  static const int minStaggerStepMs = 20;
  static const int maxStaggerStepMs = 240;
  static const int staggerStepMsStep = 10;

  static const double minRiseDp = 8;
  static const double maxRiseDp = 40;
  static const double riseDpStep = 1;

  static const CoverMotionV4Tuning defaults = CoverMotionV4Tuning();

  final int durationMs;
  final int staggerStepMs;
  final double riseDp;

  Duration get duration => Duration(milliseconds: durationMs);
  Duration get staggerStep => Duration(milliseconds: staggerStepMs);

  CoverMotionV4Tuning copyWith({
    int? durationMs,
    int? staggerStepMs,
    double? riseDp,
  }) =>
      CoverMotionV4Tuning(
        durationMs: durationMs ?? this.durationMs,
        staggerStepMs: staggerStepMs ?? this.staggerStepMs,
        riseDp: riseDp ?? this.riseDp,
      );

  /// 夹紧到滑条范围内（外部/序列化数据可能越界）。
  CoverMotionV4Tuning sanitized() => CoverMotionV4Tuning(
        durationMs: durationMs.clamp(minDurationMs, maxDurationMs),
        staggerStepMs: staggerStepMs.clamp(minStaggerStepMs, maxStaggerStepMs),
        riseDp: riseDp.clamp(minRiseDp, maxRiseDp),
      );

  @override
  bool operator ==(Object other) =>
      other is CoverMotionV4Tuning &&
      other.durationMs == durationMs &&
      other.staggerStepMs == staggerStepMs &&
      other.riseDp == riseDp;

  @override
  int get hashCode => Object.hash(durationMs, staggerStepMs, riseDp);

  @override
  String toString() => 'V4(${durationMs}ms, 步长 ${staggerStepMs}ms, '
      '${riseDp.toStringAsFixed(1)}dp)';
}

/// 具体动画参数表。**唯一来源**，预览与将来的落地实现共用。
abstract final class CoverMotionSpec {
  // ── V1 微光 ────────────────────────────────────────────────────────────────
  static const Duration v1Duration = Duration(milliseconds: 190);
  static const Curve v1Curve = Curves.easeOut;

  // ── V2 浮起 ────────────────────────────────────────────────────────────────
  static const Duration v2Duration = Duration(milliseconds: 220);
  static const Curve v2Curve = Curves.easeOutCubic;

  /// 列表卡片的浮起距离（详细档 164 高的卡，16dp 约等于 10%）。
  static const double v2ListRise = 16;

  /// 瀑布流卡片的浮起距离（一屏多张同时动不能过头）。
  static const double v2WaterfallRise = 10;

  // ── V3 浮现 ────────────────────────────────────────────────────────────────
  //
  // 用户实测偏好：列表场景缩放 0.96 → 0.90、时长 200 → 260ms、并补 8dp 上浮；
  // 瀑布流保持原值（一屏多张同时缩放，更深更慢会显得整页在动）。

  /// V3 的基础时长（瀑布流沿用；列表场景见 [v3ListDuration]）。
  static const Duration v3Duration = Duration(milliseconds: 200);
  static const Curve v3Curve = Curves.easeOutCubic;

  /// V3 在**列表卡片**场景的时长：更慢（用户要求）。
  static const Duration v3ListDuration = Duration(milliseconds: 260);

  /// V3 的缩放起点（瀑布流沿用；列表场景见 [v3ListScaleFrom]）。
  ///
  /// **绝不大于 1**（先大后小是廉价感），也绝不 overshoot。
  static const double v3ScaleFrom = 0.96;

  /// V3 在**列表卡片**场景的缩放起点：更深（0.96 → 0.90，用户要求）。
  static const double v3ListScaleFrom = 0.90;

  /// V3 在**列表卡片**场景额外叠加的上浮距离（与缩放/淡入同时，easeOutCubic）。
  static const double v3ListRise = 8;

  // ── V4 交错 ────────────────────────────────────────────────────────────────
  //
  // 用户参考的 HTML：`translateY(24px)→0 + opacity 0→1`、0.6s、
  // `cubic-bezier(.22,.8,.3,1)`、相邻延迟 120ms。easeOutCubic 与那个贝塞尔在前段
  // 几乎一致且不 overshoot，故取 easeOutCubic。**这三个只是默认值**，实际值读
  // [CoverMotionV4Tuning]（用户可用滑条自调）。

  /// V4 单项时长（默认；实际读 [CoverMotionV4Tuning.durationMs]）。
  static const Duration v4Duration = Duration(milliseconds: 600);
  static const Curve v4Curve = Curves.easeOutCubic;

  /// V4 的上浮距离（默认；实际读 [CoverMotionV4Tuning.riseDp]）。
  static const double v4Rise = 24;

  /// V4 相邻两张卡的起始延迟（默认；实际读
  /// [CoverMotionV4Tuning.staggerStepMs]）。
  static const Duration v4StaggerStep = Duration(milliseconds: 120);

  /// V4 步数上限：默认 120ms × 4 档 = 480ms 起始窗口。
  static const int v4MaxStaggerSteps = 4;

  // ── V6 波浪 ────────────────────────────────────────────────────────────────
  static const Duration v6ItemDuration = Duration(milliseconds: 200);
  static const Curve v6Curve = Curves.easeOutCubic;

  /// 同批内相邻两项的递增延迟。
  static const Duration v6StaggerStep = Duration(milliseconds: 40);

  /// 延迟步数上限。40 × 3 = 120ms，单项 200ms → 总窗口 320ms。
  static const int v6MaxStaggerSteps = 3;

  /// V6 的上浮距离（比 V2 小，因为是成批出现）。
  static const double v6Rise = 10;

  // ── 图片就绪淡入（两场景共用）──────────────────────────────────────────────
  static const Duration readyDuration = Duration(milliseconds: 180);
  static const Curve readyCurve = Curves.easeOut;

  /// 就绪淡入的起始不透明度。
  ///
  /// 不从 0 起：卡片入场已经淡过一次，第二次再从全透明起会像「一图两动」的闪
  /// 两次。0.72 是「亮一下」而不是「重新出现」。
  static const double readyOpacityFrom = 0.72;

  /// 场景 A 封面覆盖层里占位图标的尺寸。
  static const double readyIconSize = 20;

  // ── 瀑布流覆盖层几何（与真实卡片常量对齐，仅视觉对齐用）─────────────────────
  /// 卡片四周留白。
  static const double waterfallCardGap = 3;

  /// 封面圆角。
  static const double waterfallCoverRadius = 4;

  /// 某版本是否带「按顺序递增延迟」的错峰机制（V4 交错 / V6 波浪）。
  static bool hasStagger(CoverMotionVariant variant) =>
      variant == CoverMotionVariant.v4Stagger ||
      variant == CoverMotionVariant.v6Stagger;

  /// 某版本的相邻延迟步长（V4 读用户设置，默认 120ms；V6 = 40ms）。
  static Duration staggerStepFor(
    CoverMotionVariant variant, {
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) =>
      switch (variant) {
        CoverMotionVariant.v4Stagger => v4.staggerStep,
        _ => v6StaggerStep,
      };

  /// 某版本的延迟步数上限（V4 = 4 档 / 480ms，V6 = 3 档 / 120ms）。
  static int maxStaggerStepsFor(CoverMotionVariant variant) => switch (variant) {
        CoverMotionVariant.v4Stagger => v4MaxStaggerSteps,
        _ => v6MaxStaggerSteps,
      };

  /// 某版本在批内第 [staggerStep] 位时的实际延迟（步数已按版本封顶）。
  static Duration staggerDelayFor(
    int staggerStep, {
    CoverMotionVariant variant = CoverMotionVariant.v6Stagger,
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) {
    final int maxSteps = maxStaggerStepsFor(variant);
    final int steps = math.min(math.max(staggerStep, 0), maxSteps);
    return Duration(
      microseconds: staggerStepFor(variant, v4: v4).inMicroseconds * steps,
    );
  }

  /// 某版本的最大错峰窗口（最大档延迟）。
  static Duration maxStaggerDelayFor(
    CoverMotionVariant variant, {
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) =>
      staggerDelayFor(maxStaggerStepsFor(variant), variant: variant, v4: v4);

  /// 某版本的整批总窗口（最大延迟 + 单项时长）。
  static Duration totalWindowFor(
    CoverMotionVariant variant, {
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) =>
      maxStaggerDelayFor(variant, v4: v4) + itemDurationFor(variant, v4: v4);

  /// 某版本的单项动画时长（不含递增延迟）。
  static Duration itemDurationFor(
    CoverMotionVariant variant, {
    CoverMotionFlavor? flavor,
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) =>
      switch (variant) {
        CoverMotionVariant.v1FadeOnly => v1Duration,
        CoverMotionVariant.v2FadeRise => v2Duration,
        CoverMotionVariant.v3ScaleFade =>
          (flavor?.isList ?? false) ? v3ListDuration : v3Duration,
        CoverMotionVariant.v4Stagger => v4.duration,
        CoverMotionVariant.v6Stagger => v6ItemDuration,
      };

  /// 某版本的基础曲线（不含错峰偏移）。
  static Curve baseCurveFor(CoverMotionVariant variant) => switch (variant) {
        CoverMotionVariant.v1FadeOnly => v1Curve,
        CoverMotionVariant.v2FadeRise => v2Curve,
        CoverMotionVariant.v3ScaleFade => v3Curve,
        CoverMotionVariant.v4Stagger => v4Curve,
        CoverMotionVariant.v6Stagger => v6Curve,
      };

  /// 控制器总时长：带错峰的版本 = 延迟 + 单项时长；其余 = 单项时长。
  static Duration controllerDurationFor(
    CoverMotionVariant variant, {
    int staggerStep = 0,
    CoverMotionFlavor? flavor,
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) {
    final Duration item = itemDurationFor(variant, flavor: flavor, v4: v4);
    if (!hasStagger(variant)) return item;
    return staggerDelayFor(staggerStep, variant: variant, v4: v4) + item;
  }

  /// 控制器曲线：带错峰的版本用 [Interval] 把「延迟段」压成 0，其余直接用基础曲线。
  static Curve curveFor(
    CoverMotionVariant variant, {
    int staggerStep = 0,
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) {
    final Curve base = baseCurveFor(variant);
    if (!hasStagger(variant)) return base;
    final Duration total = controllerDurationFor(
      variant,
      staggerStep: staggerStep,
      v4: v4,
    );
    final Duration delay =
        staggerDelayFor(staggerStep, variant: variant, v4: v4);
    final double start = total.inMicroseconds == 0
        ? 0
        : delay.inMicroseconds / total.inMicroseconds;
    return Interval(start, 1, curve: base);
  }

  /// V6 的总窗口（最大延迟 + 单项时长）。
  static Duration v6TotalWindow() =>
      totalWindowFor(CoverMotionVariant.v6Stagger);

  /// 把「已曲线化的进度」映射成该版本的画面帧。**只算 transform 与透明度，
  /// 绝不产出任何尺寸变化。**
  static CoverMotionFrame resolveFrame(
    CoverMotionVariant variant,
    CoverMotionFlavor flavor,
    double curvedProgress, {
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) {
    final double t = curvedProgress.clamp(0.0, 1.0).toDouble();
    return switch (variant) {
      CoverMotionVariant.v1FadeOnly => CoverMotionFrame(
          opacity: t,
          translateY: 0,
          scale: 1,
        ),
      CoverMotionVariant.v2FadeRise => CoverMotionFrame(
          opacity: t,
          translateY: _lerp(
            flavor.isList ? v2ListRise : v2WaterfallRise,
            0,
            t,
          ),
          scale: 1,
        ),
      // V3 浮现：列表场景更深更慢 + 带上浮；瀑布流保持轻缩放、无位移。
      // 简略档「整卡即封面」：缩放到整卡会把标题一起缩放，退化为纯淡入。
      CoverMotionVariant.v3ScaleFade => CoverMotionFrame(
          opacity: t,
          translateY: flavor == CoverMotionFlavor.listDetailed
              ? _lerp(v3ListRise, 0, t)
              : 0,
          scale: switch (flavor) {
            CoverMotionFlavor.listDetailed => _lerp(v3ListScaleFrom, 1, t),
            CoverMotionFlavor.listBrief => 1,
            CoverMotionFlavor.waterfall => _lerp(v3ScaleFrom, 1, t),
          },
        ),
      // V4 交错：`translateY(24dp)→0 + opacity 0→1`（位移读用户滑条值）。
      CoverMotionVariant.v4Stagger => CoverMotionFrame(
          opacity: t,
          translateY: _lerp(v4.riseDp, 0, t),
          scale: 1,
        ),
      CoverMotionVariant.v6Stagger => CoverMotionFrame(
          opacity: t,
          translateY: _lerp(v6Rise, 0, t),
          scale: 1,
        ),
    };
  }

  /// 图片就绪层的透明度：从 [readyOpacityFrom] 走到 1。
  static double resolveReadyOpacity(double progress) =>
      _lerp(readyOpacityFrom, 1, progress.clamp(0.0, 1.0).toDouble());
}

/// 一帧的画面参数（只含 transform 与透明度）。
@immutable
class CoverMotionFrame {
  const CoverMotionFrame({
    required this.opacity,
    required this.translateY,
    required this.scale,
  });

  final double opacity;
  final double translateY;
  final double scale;
}

/// 入场 transform 的稳定 Key（一次性测试用来读当前帧的位移/缩放）。
const Key coverMotionEntranceTranslateKey = ValueKey<String>(
  'cover-motion-entrance-translate',
);
const Key coverMotionEntranceScaleKey = ValueKey<String>(
  'cover-motion-entrance-scale',
);

/// 「封面加载过渡」覆盖层里**真图动效层**的稳定 Key。
///
/// 读它的 `Opacity.opacity` 就能知道过渡走到哪一步（0 = 占位完全盖住真图，
/// 1 = 真图完全显出来）。一次性测试用它验证「过渡只在图就绪后才开始」以及
/// 撤层前后没有空白/占位色闪屏（像素验收也靠它定位那一层）。
const Key coverMotionVeilImageLayerKey = ValueKey<String>(
  'cover-motion-veil-image-layer',
);

/// 卡片构建函数。
typedef CoverMotionChildBuilder = Widget Function(
  BuildContext context,
  CoverMotionSlot slot,
);

/// 图片区覆盖层构建函数（场景 B 用）。
typedef CoverMotionVeilBuilder = Widget Function(
  BuildContext context,
  double imageOpacity,
  double imageScale,
  double imageTranslateY,
  BoxConstraints constraints,
  ImageProvider<Object> imageProvider,
  VoidCallback onImageFrame,
);

/// 「加载完成」过渡的覆盖层形态（只作用于封面图区域，不碰文字）。
enum ReadyCoverMode {
  /// 不接管（场景 B 用 veilBuilder，或关掉加载过渡）。
  none,

  /// 列表详细档：封面有独立圆角容器，覆盖层贴封面区。
  detailed,

  /// 列表简略档：整卡即封面。
  brief,
}

/// 卡片构建时拿到的「动效插槽」。
@immutable
class CoverMotionSlot {
  const CoverMotionSlot({
    required this.imageProvider,
    required this.onCoverReady,
    this.overlayBuilder,
  });

  /// 当前应传给卡片的 provider；null 表示还在「慢加载」模拟中。
  final ImageProvider<Object>? imageProvider;

  /// 卡片出帧回调（幂等，重复调用只算一次）。
  final VoidCallback onCoverReady;

  /// 封面覆盖层构建函数（场景 A 用；场景 B 传 null）。
  final Widget Function(BuildContext context, BoxConstraints constraints)?
      overlayBuilder;
}

/// V6 错峰用的批序号分配器（一个场景一个）。
class CoverMotionBatchClock {
  CoverMotionBatchClock({this.batchWindow = const Duration(milliseconds: 120)});

  /// 距上次取号不超过该时长 → 视为同一批。
  final Duration batchWindow;

  DateTime? _lastClaimAt;
  int _step = 0;

  /// 取当前项的批内序号（0 起，自动按 [maxSteps] 封顶）。
  int claimStep({int maxSteps = CoverMotionSpec.v6MaxStaggerSteps}) {
    final DateTime now = DateTime.now();
    final DateTime? last = _lastClaimAt;
    if (last != null && now.difference(last) <= batchWindow) {
      _step = math.min(_step + 1, maxSteps);
    } else {
      _step = 0;
    }
    _lastClaimAt = now;
    return _step;
  }

  /// 重新开始一批（重播 / 切版本时用）。
  void reset() {
    _lastClaimAt = null;
    _step = 0;
  }
}

/// 瀑布流「波内交错上浮」协调器（场景实现，卡片通过 [CoverMotionScope] 取用）。
///
/// 卡片只负责登记与查询进度；「怎么分批、什么时候起播」由场景决定。
abstract class CoverMotionEntranceCoordinator {
  /// 卡片首次进入视口时登记。
  ///
  /// 返回该卡在当前波里的位置：
  /// - `accepted == false`：这张卡**已经播过入场**（场景级已播集合命中）→
  ///   调用方必须保持终态、不要把它加进任何波；
  /// - `serial`：所属波的序号（`batchTick` 变成它 = 这一波起播）；
  /// - `progress`：加入时**本波已在播**则为波当前进度；待起播的波为 null；
  /// - `delayIndex`：**波内错峰位**（按进入可见区的顺序，由实现方封顶）。
  ({int serial, double? progress, int delayIndex, bool accepted})
      registerMember(
    String id, {
    required bool imageReady,
  });

  /// 图后来才到 → 更新成员就绪状态（可能满足「整波可播」）。
  void markImageReady(String id);

  /// 成员销毁 / 离屏（尚未起播）→ 退出待播集合。
  void unregisterMember(String id);

  /// 清空「已播过」集合（重播 / 切版本 / 切参数导致整批重建时才调用）。
  void resetPlayed();

  /// 这张卡是否已经播过入场（场景级、跨波持久）。
  bool isPlayed(String id);

  /// 本波起播序号；它变成卡片登记的 [serial] 时，卡片与波同帧起播。
  ValueListenable<int> get batchTick;
}

/// 瀑布流波内错峰的**默认**步长（V4 的实际值读设置，见
/// [CoverMotionV4Tuning.staggerStepMs]）。
const Duration kWaterfallWaveStaggerStepDefault = Duration(milliseconds: 40);

/// 波内错峰封顶步数：V4 = 4 档（0/40/80/120/160ms 视步长而定），其余 = 3 档。
const int kWaterfallWaveStaggerMaxStepsV4 = 4;
const int kWaterfallWaveStaggerMaxStepsDefault = 3;

/// 某版本在瀑布流波内的错峰步长。
Duration waterfallWaveStaggerStepFor(
  CoverMotionVariant variant, {
  CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
}) =>
    switch (variant) {
      CoverMotionVariant.v4Stagger => v4.staggerStep,
      _ => kWaterfallWaveStaggerStepDefault,
    };

/// 某版本在瀑布流波内的错峰封顶步数。
int waterfallWaveStaggerMaxStepsFor(CoverMotionVariant variant) =>
    switch (variant) {
      CoverMotionVariant.v4Stagger => kWaterfallWaveStaggerMaxStepsV4,
      _ => kWaterfallWaveStaggerMaxStepsDefault,
    };

/// 某版本在瀑布流波内的最大错峰窗口（步长 × 封顶步数）。
Duration waterfallWaveMaxDelayFor(
  CoverMotionVariant variant, {
  CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
}) =>
    Duration(
      microseconds: waterfallWaveStaggerStepFor(variant, v4: v4)
              .inMicroseconds *
          waterfallWaveStaggerMaxStepsFor(variant),
    );

/// 把「场景共享波进度」换算成**本卡自己的入场进度**（波内错峰）。
///
/// ## 为什么要这一层
///
/// 用户要「交错上浮」：同一波内卡片不能完全同步（会显得一整块硬动），也不能
/// 各自独立起播（更早的版本就是那样，观感是「单卡依次乱跳」）。做法是把
/// **同一个波进度**按波内顺序位延迟后再归一：
///
/// ```text
/// t        = wave * (motion + maxDelay)      // 波已经走了多少毫秒
/// progress = clamp((t - delay) / motion, 0, 1)
/// ```
///
/// 于是同波内第 k 张卡在第 `k * step` 毫秒开始上浮、第 `motion + k * step`
/// 毫秒结束 —— 依次开始、错落结束，且**所有卡共享同一个时间基准**，不会各自
/// 漂移，也不会回跳（`wave` 单调、`delay` 固定 ⇒ `progress` 单调）。
///
/// 波在播时新加入的卡：延迟位排在末尾，按当前 `wave` 算出的进度可能已经 > 0
///（直接半途接上，不从头播）或仍为 0（等轮到自己再开始），两种都自然。
///
/// ## [pending]：等待本卡所属波起播
///
/// 共享波控制器是复用的：上一波刚播完时它的值是 1。如果新卡在这时登记（还在
/// 聚合窗口里等自己的波），直接按 `wave=1` 算就会得到「已到终态」的进度 →
/// 卡片先以偏移 0 出现，等自己那波起播时又跳回起点偏移 = 一次可见的 pop。
/// 所以登记后到本卡所属波起播前（[pending] = true）恒返回 0：卡片保持**场次
/// 起点**姿态静止等待；`batchTick` 到了再解除，从 0 平滑上浮。
class CoverMotionStaggeredWaveProgress extends Animation<double> {
  CoverMotionStaggeredWaveProgress({
    required this.wave,
    required this.delay,
    required this.motion,
    required this.maxDelay,
    this.pending = false,
  });

  /// 场景共享波进度（0..1，线性、帧驱动）。
  final Animation<double> wave;

  /// 本卡在波内的错峰延迟。
  final Duration delay;

  /// 本卡入场动效本身的时长（与版本有关）。
  final Duration motion;

  /// 波内最大错峰窗口（最后一档延迟）。
  final Duration maxDelay;

  /// 本卡是否还在等「自己所属的波」起播（此时恒为起点 0）。
  bool pending;

  double _progressOf(double waveValue) {
    final int motionUs = motion.inMicroseconds;
    if (motionUs <= 0) return 1;
    final int windowUs = motionUs + maxDelay.inMicroseconds;
    final int elapsedUs = (waveValue.clamp(0.0, 1.0) * windowUs).round();
    final int localUs = elapsedUs - delay.inMicroseconds;
    if (localUs <= 0) return 0;
    return (localUs / motionUs).clamp(0.0, 1.0);
  }

  @override
  double get value => pending ? 0 : _progressOf(wave.value);

  @override
  AnimationStatus get status => wave.status;

  @override
  void addListener(VoidCallback listener) => wave.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => wave.removeListener(listener);

  @override
  void addStatusListener(AnimationStatusListener listener) =>
      wave.addStatusListener(listener);

  @override
  void removeStatusListener(AnimationStatusListener listener) =>
      wave.removeStatusListener(listener);
}

/// 把场景级的滚动 tick、V6 批序号分配器与「整批入场」协调器传给每张卡。
///
/// 为什么还要一个 tick 而不是只监听 `ScrollPosition`：`ScrollPosition` 在首帧
/// 重建过程中可能还没挂到 `ScrollableState` 上（读 `position` 会触发断言）。
/// 这里给一个由场景自己 `NotificationListener<ScrollNotification>` 递增的 tick
/// 作为**兜底**，两条通道都只做同一件事 —— 调度一次「是否进入视口」检查。
class CoverMotionScope extends InheritedWidget {
  const CoverMotionScope({
    super.key,
    required this.scrollTick,
    required this.batchClock,
    this.entranceCoordinator,
    this.entranceWave,
    required super.child,
  });

  /// 场景滚动时递增（场景自己发，不随卡片数量增长成本）。
  final ValueListenable<int> scrollTick;

  /// V6 错峰用的批序号分配器（一个场景一个）。
  final CoverMotionBatchClock batchClock;

  /// 瀑布流的「整批入场」协调器；列表场景为 null（逐卡入场，保持原行为）。
  final CoverMotionEntranceCoordinator? entranceCoordinator;

  /// 瀑布流的场景级共享波进度；列表场景为 null。
  ///
  /// 卡片据此 + 自己的波内延迟位换算出「本卡的入场进度」
  /// （见 [CoverMotionStaggeredWaveProgress]），保证同波共用一个时间基准。
  final Animation<double>? entranceWave;

  static CoverMotionScope? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<CoverMotionScope>();

  @override
  bool updateShouldNotify(CoverMotionScope oldWidget) =>
      oldWidget.scrollTick != scrollTick ||
      oldWidget.batchClock != batchClock ||
      oldWidget.entranceCoordinator != entranceCoordinator ||
      oldWidget.entranceWave != entranceWave;
}

/// 逐卡动效包装：入场 + 图片就绪 + 已播判定 + 减弱动画。
///
/// ## 生命周期：入场只由**可见性**驱动，封面过渡只由**图就绪**驱动
///
/// **列表卡片（默认，两段串行）**：
/// 1. 首帧后（以及每次滚动）自建判定「本卡是否与视口相交」；
/// 2. 首次相交 → **立即**播入场动画（除非已播过 / 关掉了入场 / 减弱动画开启）；
/// 3. 图片就绪信号到达 → 等入场播完再播「占位 → 真图」淡入（避免「整卡淡入 +
///    又淡一次」叠加成闪两次）。
///
/// **瀑布流（[entranceMotionOnly] = true，波内交错上浮）**：
/// 1. 首次相交 → **立刻**登记进场景的「波」（[CoverMotionEntranceCoordinator]），
///    波随即起播；卡片入场从**场次起点**开始（可见但略偏移的占位一起动），
///    纯淡入的 V1 没有位移成分，直接停终态（不播）。
/// 2. 波负责**同步与错峰**：同波内按进入顺序每张错开步长（V4 默认 120ms、
///    其余 40ms，封顶 3–4 档），本卡进度 =
///    `clamp((波已走毫秒 - 本卡延迟) / 单项时长, 0, 1)`
///    （见 [CoverMotionStaggeredWaveProgress]）→ 依次开始、错落结束。
///
///    **波不等图**（用户 2026-11-25：「看到卡片，卡片就动；封面加载是后面的事」）：
///    第一张卡登记即起播，没有「批内图全部就绪才开播」的闸门，也没有聚合窗口
///    等待；晚一步登记的卡按当前波进度半途接上，不重播。
/// 3. 波在播时新进入可见区的卡 → **按当前波进度 + 队尾错峰位接上**（不新开波、
///    不从 0 播），与波同刻结束。
/// 4. 封面加载过渡（R1–R5）**严格等图就绪**：图到了才在封面区播放，与入场是否
///    还在跑无关（权责分开：入场动整卡、过渡只动封面层）。
///
/// **只有新露出的卡才动**（用户要求「不是整体都动，是只有新显示的那部分」）：
/// - 场景级有「已播过入场」集合（按 entry id、跨波持久、有界）：命中就直接
///   `_jumpToEnd()` / 协调器 `accepted == false`，**不登记、不入波**；
/// - 本卡所在波播完 → 立刻**锁存终态**（[_onStaggeredWaveStatus]）。不锁存的
///   话共享波控制器下一次 `forward(from: 0)` 会把这张卡按新波重新算进度 ——
///   那正是「整屏一起动」的成因。
class CoverMotionEntrance extends StatefulWidget {
  const CoverMotionEntrance({
    super.key,
    required this.variant,
    required this.flavor,
    required this.itemId,
    required this.playedIds,
    required this.playOnce,
    required this.entranceEnabled,
    required this.readyEnabled,
    required this.imageProvider,
    required this.builder,
    this.readyVariant = LoadTransitionVariant.r2PlaceholderHold,
    this.readyTuning = const LoadTransitionTuning(),
    this.readyCoverMode = ReadyCoverMode.none,
    this.entranceMotionOnly = false,
    this.slowLoadDelay = Duration.zero,
    this.v4Tuning = CoverMotionV4Tuning.defaults,
    this.veilBuilder,
  });

  /// 当前候选版本。
  final CoverMotionVariant variant;

  /// 卡片形态（决定位移量、V3 是否退化）。
  final CoverMotionFlavor flavor;

  /// 稳定条目 id（「已播过」集合的键）。
  final String itemId;

  /// 页面级「已播过」集合。必须比 item 长寿（列表不保活，离屏即销毁重建）。
  final Set<String> playedIds;

  /// 打开时：同一 id 只播一次；关闭时：每次重建都会重播。
  final bool playOnce;

  /// 「入场动效」总开关。
  final bool entranceEnabled;

  /// 「加载完成动效」总开关。
  final bool readyEnabled;

  /// 真实封面 provider（可能被 [slowLoadDelay] 人为延迟）。
  final ImageProvider<Object> imageProvider;

  /// 卡片构建函数。
  final CoverMotionChildBuilder builder;

  /// 预览用的「慢加载」延迟：>0 时首帧先不给 provider，到点才给。
  ///
  /// 真实链路里 provider 到货由封面生命周期决定；预览没有那条链路，只能人为
  /// 延迟来演示「卡片先出、图后到」（调研 03 §5.5 同款做法）。
  final Duration slowLoadDelay;

  /// 图片就绪覆盖层（场景 B 用；场景 A 传 null）。
  final CoverMotionVeilBuilder? veilBuilder;

  /// 「加载完成」过渡用哪一版（R1–R5）。
  ///
  /// 与入场版本 [variant] **正交**：两者各自独立选择、互不覆盖。只在该卡
  /// 「加载完成」开关打开时生效。
  final LoadTransitionVariant readyVariant;

  /// 加载过渡的共享参数（过渡时长 / 浮现幅度）。
  ///
  /// 来自 Shell 级单一来源：在「加载过渡」页拖的滑条会直接改变场景页里
  /// 「加载完成」过渡的快慢与浮现幅度。R4 时长恒 0；R1/R2 忽略幅度。
  final LoadTransitionTuning readyTuning;

  /// 「加载完成」过渡的覆盖层形态：**只作用于封面图区域**，不碰文字。
  ///
  /// 场景 A（列表卡）传 [ReadyCoverMode.detailed] / [ReadyCoverMode.brief]；
  /// 场景 B（瀑布流）保持 [ReadyCoverMode.none] 并改用 [veilBuilder]。
  final ReadyCoverMode readyCoverMode;

  /// 入场是否**只做位移/缩放、不碰不透明度**（瀑布流用）。
  ///
  /// 卡片在占位阶段本来就是可见的，此时若再播「透明度 0→1」会让它先整块消失
  /// 一帧再淡回来（观感是闪/跳）。所以瀑布流这类「屏上已有占位」的卡片只位移，
  /// 图显出来交给封面过渡（覆盖层）负责；列表卡片仍可淡入。
  ///
  /// **与「是否等图」无关**：入场一律「可见即播」（用户 2026-11-25 明确要求
  /// 「看到卡片，卡片就动；封面加载是后面的事」）。这个开关只决定「动什么」，
  /// 不决定「什么时候开始动」。
  final bool entranceMotionOnly;

  /// V4 交错档的可调参数（时长/步长/位移）。
  ///
  /// 只在 [variant] 为 [CoverMotionVariant.v4Stagger] 时生效；其它版本忽略。
  /// 列表组与瀑布流组各存一份，互不影响。
  final CoverMotionV4Tuning v4Tuning;

  @override
  State<CoverMotionEntrance> createState() => _CoverMotionEntranceState();
}

class _CoverMotionEntranceState extends State<CoverMotionEntrance>
    with TickerProviderStateMixin {
  late AnimationController _entrance;
  late AnimationController _ready;
  late CurvedAnimation _entranceCurve;

  /// 「加载完成」过渡的曲线（按 [CoverMotionEntrance.readyVariant] 取）。
  late CurvedAnimation _readyCurve;

  /// R4 硬切：无过渡，就绪即终态（不播动画、不建 transform）。
  bool get _readyIsHardCut =>
      widget.readyVariant == LoadTransitionVariant.r4HardCut;

  /// R3/R5 的「加载完成」需要缩放/位移（R5 是整块浮现），R1/R2 只淡入。
  bool get _readyNeedsTransform =>
      widget.readyVariant == LoadTransitionVariant.r3ScaleFade ||
      widget.readyVariant == LoadTransitionVariant.r5RiseUp;

  Timer? _loadTimer;
  ImageProvider<Object>? _provider;

  CoverMotionScope? _scope;
  ScrollPosition? _scrollPosition;
  bool _checkScheduled = false;
  bool _attachScheduled = false;

  bool _reduceMotion = false;
  bool _visible = false;
  bool _imageReady = false;
  bool _readyPlayed = false;

  /// 本卡在**这次 State 出生之前**就已经播过入场（重播 / 滚回来重建）。
  ///
  /// 只在 [initState] 里取一次快照。不能每次现算 `playedIds.contains(id)`：
  /// 那张集合在本卡**进入视口时**就会被写入，重建时现算会恒为 true。
  bool _wasPlayedAtInit = false;

  /// 卡片是否已经**画出真图首帧**。覆盖层必须保持到这一刻才能撤。
  ///
  /// 为什么必须有这个信号、不能用固定帧数：卡片内部的 `Image` 是过渡结束
  /// （或图到货）那一帧才挂载的，`ImageProvider.obtainKey` 是异步的 —— 即使
  /// ImageCache 命中，也要「本帧挂载 → microtask 里 resolve → **下一帧**才真正
  /// 画出来」。任何固定帧数都只是在赌渲染管线/解码速度；赌输就是用户看到的
  /// 「显示完毕后闪一下（空白/占位色）」。
  ///
  /// 信号来源（两个场景统一）：**覆盖层自己那张图的 `frameBuilder`**。
  /// 覆盖层的图与卡片的图是同一个 `CoverDecodeTarget`（值相等 → ImageCache
  /// 命中同一条 completer、同一帧位图），而且两者在同一帧挂载；`frameBuilder`
  /// 报告「本帧有可画帧」的那一刻，正是两者一起上屏的那一帧。
  /// 回调发生在 **build 阶段**，所以标记动作推迟到该帧末尾做（见
  /// [_onCardFrameSignal]），下一帧覆盖层才撤 —— 此时卡片图已经上屏。
  bool _cardFramePainted = false;

  /// 是否已经排过一次「标记卡片首帧」的 post-frame 回调（防重复排队）。
  bool _cardFrameMarkScheduled = false;

  /// 入场是否已经起播过（本 State 生命周期内最多一次）。
  ///
  /// 为什么不直接看 `_entrance.value != 1`：瀑布流「等图」模式下，图未到时
  /// 会**故意把 `_entrance.value` 停在 1**（静止显示占位，不播空动画），
  /// 所以 1 既可能是「还没开始」也可能是「已经播完」，用值判断会把
  /// 「图到了该起播」误判成「已经播过」，导致入场永远不播。
  bool _entranceStarted = false;

  /// 瀑布流「整批入场」协调器（列表场景为 null）。
  CoverMotionEntranceCoordinator? _entranceCoordinator;

  /// 场景级共享波进度（瀑布流）；列表为 null。
  Animation<double>? _entranceWave;

  /// 本卡在当前波内的**错峰位**（0,1,2…，由协调器按进入可见区顺序分配）。
  int _batchDelayIndex = 0;

  /// 本卡的入场动画：批模式用「共享波进度 + 自身错峰位」换算，其余用自己的
  /// 控制器（列表即此路径，行为不变）。
  CoverMotionStaggeredWaveProgress? _staggeredWaveProgress;

  /// 本卡登记到的批序号；[CoverMotionEntranceCoordinator.batchTick] 变成它时
  /// 与批同帧起播。`-1` 表示没有待起播的批。
  int _awaitingBatchSerial = -1;

  /// 当前订阅的批起播通知（随 scope 变化重新对齐，见 [_syncBatchListener]）。
  ValueListenable<int>? _batchTick;

  /// 批模式下**本卡是否还要走入场**（已播过/减弱动画 → false，直接终态）。
  bool _batchEntranceActive = true;

  /// V6 的批内序号；只在首次建立依赖（build 之前）取一次。
  int _staggerStep = 0;
  bool _staggerClaimed = false;

  bool get _needsTransform => switch (widget.variant) {
        CoverMotionVariant.v1FadeOnly => false,
        CoverMotionVariant.v2FadeRise => true,
        CoverMotionVariant.v3ScaleFade =>
          widget.flavor != CoverMotionFlavor.listBrief,
        CoverMotionVariant.v4Stagger => true,
        CoverMotionVariant.v6Stagger => true,
      };

  /// 入场控制器初值。
  ///
  /// 「只动位移」的形态（[CoverMotionEntrance.entranceMotionOnly]，即瀑布流）：
  /// - 有位移/缩放成分（V2/V3/V4/V6）：停在**场次起点** `0` —— 配合
  ///   [_waitsForImageMotionOnly] 的「不透明度恒 1」，卡片在起播前是
  ///   「可见但略偏移/略小」的占位；进入视口后立刻从 0 平滑上移到位。
  ///   若停在终态 1 再 `forward(from: 0)`，卡片会先整块消失一帧再淡入 = 闪。
  /// - 纯淡入（V1）：停在终态 `1`（静止占位；纯淡入从可见状态开始只会变成闪）。
  ///
  /// 列表从 `0` 起步（可见即播，原有行为）。
  double get _initialEntranceValue {
    if (!widget.entranceEnabled) return 1;
    // 「只动位移」的卡片（瀑布流）先停在**场次起点**：占位可见但略偏移，
    // 进入视口后立刻从 0 起播，不会出现「先整块消失一帧再淡入」的闪。
    if (widget.entranceMotionOnly) return _needsTransform ? 0 : 1;
    return 0;
  }

  /// 入场是否**只做位移/缩放、不碰不透明度**。
  ///
  /// 由 [CoverMotionEntrance.entranceMotionOnly] 显式指定（瀑布流打开），
  /// 与「是否等图」无关：入场现在一律「可见即播」，占位一起动。
  ///
  /// 纯淡入的 V1 没有可用的位移成分 → 这类卡片退化为「不播入场」（静止占位）。
  bool get _waitsForImageMotionOnly =>
      widget.entranceMotionOnly && widget.entranceEnabled && _needsTransform;

  /// 本卡入场动效自身的时长（不含波内错峰）。
  Duration get _motionDuration => CoverMotionSpec.controllerDurationFor(
        widget.variant,
        staggerStep: _staggerStep,
        flavor: widget.flavor,
        v4: widget.v4Tuning,
      );

  /// 本卡走「共享波进度 + 波内错峰」路径的条件。
  bool get _usesSharedWave =>
      _waitsForImageMotionOnly && _entranceWave != null && _batchEntranceActive;

  /// 本卡当前使用的入场动画源。
  ///
  /// 批模式：`CoverMotionStaggeredWaveProgress(共享波, 本卡延迟, 动效时长, 封顶窗口)`
  /// —— 同波内依次开始、错落结束；其余（列表 / 无协调器）：自己的控制器曲线。
  Animation<double> get _entranceAnimationSource {
    final Animation<double>? staggered = _staggeredWaveProgress;
    if (_usesSharedWave && staggered != null) return staggered;
    return _entranceCurve;
  }

  /// 本帧的入场**曲线后**进度（0..1），用于 [CoverMotionSpec.resolveFrame]。
  ///
  /// 两条路径的口径统一为「先取原始进度、再过版本曲线」：
  /// - 批模式：共享波错峰进度是线性的 → 这里过 [CoverMotionSpec.curveFor]；
  /// - 其余：`_entranceCurve` 本身已是曲线后的值。
  double get _entranceFrameProgress {
    final Animation<double>? staggered = _staggeredWaveProgress;
    if (_usesSharedWave && staggered != null) {
      return CoverMotionSpec.curveFor(
        widget.variant,
        staggerStep: _staggerStep,
        v4: widget.v4Tuning,
      ).transform(staggered.value.clamp(0.0, 1.0));
    }
    return _entranceCurve.value;
  }

  /// 按本卡错峰位重建「波内错峰进度」。
  ///
  /// 同时挂一个状态监听：所在波播完 → 把本卡**锁存到终态**
  /// （[_latchBatchEntranceTerminal]）。不锁存的话，下一次波 `forward(from:0)`
  /// 会让这张卡按新波重新算进度 —— 用户看到的就是「整屏都动了」。
  void _rebuildStaggeredWaveProgress() {
    final Animation<double>? wave = _entranceWave;
    _staggeredWaveProgress?.removeStatusListener(_onStaggeredWaveStatus);
    if (wave == null || !_waitsForImageMotionOnly) {
      _staggeredWaveProgress = null;
      return;
    }
    final Duration step =
        waterfallWaveStaggerStepFor(widget.variant, v4: widget.v4Tuning);
    final int maxSteps = waterfallWaveStaggerMaxStepsFor(widget.variant);
    final CoverMotionStaggeredWaveProgress staggered =
        CoverMotionStaggeredWaveProgress(
      wave: wave,
      delay: Duration(
        microseconds: step.inMicroseconds *
            _batchDelayIndex.clamp(0, maxSteps),
      ),
      motion: _motionDuration,
      maxDelay: waterfallWaveMaxDelayFor(widget.variant, v4: widget.v4Tuning),
      // 未起播前一律保持**起点姿态**：共享波控制器是复用的，上一波刚播完时
      // 值是 1；若此时按 value=1 算，卡片会先以「已到位」出现、等自己那波起播
      // 又跳回起点偏移（一次可见的 pop）。所以只要本卡入场还没起播
      // （`_entranceStarted == false`）就 pending → 恒 0。
      pending: !_entranceStarted,
    )..addStatusListener(_onStaggeredWaveStatus);
    _staggeredWaveProgress = staggered;
  }

  /// 所在波播完：本卡入场结束，锁存终态。
  ///
  /// `_batchEntranceActive = false` 后 build 不再读共享波，偏移/缩放回到 0/1；
  /// 之后无论开多少新波，这张卡都保持静止（符合「只有新显示的卡才动」）。
  void _onStaggeredWaveStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    if (!_batchEntranceActive || !mounted) return;
    setState(() {
      _batchEntranceActive = false;
      _entranceStarted = true;
      _entrance.value = 1;
    });
  }

  @override
  void initState() {
    super.initState();
    // 先取「出生前是否已播过」的快照，[_prepareProvider] 用它决定要不要模拟慢加载。
    _wasPlayedAtInit =
        widget.playOnce && widget.playedIds.contains(widget.itemId);
    _entrance = AnimationController(
      vsync: this,
      duration: CoverMotionSpec.controllerDurationFor(
        widget.variant,
        flavor: widget.flavor,
        v4: widget.v4Tuning,
      ),
      value: _initialEntranceValue,
    );
    _ready = AnimationController(
      vsync: this,
      duration: widget.readyTuning.durationFor(widget.readyVariant),
      value: 1,
    );
    _rebuildAnimations();
    _entrance.addStatusListener(_onEntranceStatus);
    _ready.addStatusListener(_onReadyCompleted);

    // 已播过的卡重建时要「一上来就是终态」，否则会先闪一帧偏移/透明。
    // 「只动位移」的形态（瀑布流）不看 `playOnce`：用户要求「已显示的卡不再动」，
    // 滚动来回都不重播。
    final bool playedBefore = widget.entranceMotionOnly
        ? widget.playedIds.contains(widget.itemId)
        : (widget.playOnce && widget.playedIds.contains(widget.itemId));
    if (playedBefore) {
      _readyPlayed = true;
      _batchEntranceActive = false;
      _entrance.value = 1;
      _ready.value = 1;
    }

    _prepareProvider();
    WidgetsBinding.instance.addPostFrameCallback((_) => _scheduleEvaluate());
  }

  @override
  void didUpdateWidget(covariant CoverMotionEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    final bool needsRestart = oldWidget.variant != widget.variant ||
        oldWidget.readyVariant != widget.readyVariant ||
        oldWidget.readyTuning != widget.readyTuning ||
        oldWidget.flavor != widget.flavor ||
        oldWidget.itemId != widget.itemId ||
        oldWidget.entranceEnabled != widget.entranceEnabled ||
        oldWidget.readyEnabled != widget.readyEnabled ||
        oldWidget.playOnce != widget.playOnce ||
        oldWidget.slowLoadDelay != widget.slowLoadDelay ||
        !identical(oldWidget.playedIds, widget.playedIds);
    if (needsRestart) {
      _restart();
      return;
    }
    if (!identical(oldWidget.imageProvider, widget.imageProvider)) {
      _restartProvider();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (_reduceMotion) {
      _jumpToEnd();
      return;
    }
    _attachScrollSources();
    // 瀑布流：这张卡在**场景级已播集合**里（滚动出去后 State 被销毁、又滚回来
    // 重建）→ 首帧前就落终态，既不再登记入波，也不会「先偏移一帧再归位」。
    if (widget.entranceMotionOnly &&
        _entranceCoordinator?.isPlayed(widget.itemId) == true) {
      _jumpToEnd();
      return;
    }
    _claimStaggerStepIfNeeded();
    _scheduleEvaluate();
  }

  @override
  void dispose() {
    _entrance.removeStatusListener(_onEntranceStatus);
    _ready.removeStatusListener(_onReadyCompleted);
    _leaveBatch(allowScopeLookup: false);
    _staggeredWaveProgress?.removeStatusListener(_onStaggeredWaveStatus);
    _loadTimer?.cancel();
    _scope?.scrollTick.removeListener(_scheduleEvaluate);
    _scrollPosition?.removeListener(_scheduleEvaluate);
    _entranceCurve.dispose();
    _entrance.dispose();
    _readyCurve.dispose();
    _ready.dispose();
    super.dispose();
  }

  // ── 动画装配 ──────────────────────────────────────────────────────────────

  void _rebuildAnimations() {
    _entranceCurve = CurvedAnimation(
      parent: _entrance,
      curve: CoverMotionSpec.curveFor(
        widget.variant,
        staggerStep: _staggerStep,
        v4: widget.v4Tuning,
      ),
    );
    // 「加载完成」的时长/曲线按所选 R 版取（各版默认值，与加载过渡页滑条无关）。
    _readyCurve = CurvedAnimation(
      parent: _ready,
      curve: LoadTransitionSpec.curveFor(widget.readyVariant),
    );
  }

  /// 当前「加载完成」帧（opacity / scale / translateY）。
  ///
  /// 与加载过渡页共用 [LoadTransitionSpec.readyFrame]：同一套过渡语义；
  /// 幅度来自 Shell 共享参数（[CoverMotionEntrance.readyTuning]）。
  ({double opacity, double scale, double translateY}) get _readyFrame =>
      LoadTransitionSpec.readyFrame(
        widget.readyVariant,
        _readyCurve.value,
        scaleFrom: widget.readyTuning.scaleFromFor(widget.readyVariant),
      );

  void _onEntranceStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _maybePlayReady();
    }
  }

  /// 过渡播到终态：**必须重建一次**，否则覆盖层不会被重新评估。
  ///
  /// 为什么不能省：`_overlayVisible` 只在 State 的 `build()` 里求值；过渡期间
  /// 只有 `AnimatedBuilder(_readyCurve)` 子树在重绘，State 本身并不重建。
  /// 没有这个 setState，动画播完后没人再问「能不能撤层」，覆盖层会一直留着
  /// （首版实测就是这么挂住的）。
  void _onReadyCompleted(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    if (!mounted) return;
    setState(() {});
  }

  // ── provider（慢加载模拟）─────────────────────────────────────────────────

  /// 准备 provider：**所有路径都经由定时器给出** provider。
  ///
  /// 为什么连 0 延迟也走定时器：`_onSlowLoadElapsed` 同时是「provider 到货」
  /// 的唯一信号源（瀑布流没有 `onCoverReady` 钩子）。若 0 延迟时直接塞
  /// provider、不经过这一步，瀑布流会收不到「图到了」的信号 → 封面加载过渡
  /// 永远不播（图静静出现）。注意：入场动效**不再依赖**这个信号，它只由可见性
  /// 驱动。`Timer(Duration.zero)` 只延后一个事件循环，观感没有差别。
  void _prepareProvider() {
    _loadTimer?.cancel();
    _loadTimer = null;
    final Duration delay = widget.slowLoadDelay;
    // 「本卡在**这次 State 出生之前**就已经播过」才跳过慢加载模拟（重播/滚回来
    // 重建时图本来就在）。
    //
    // ⚠️ 不能直接判 `playedIds.contains(id)`：那张集合在**进入视口时**就会被写
    // 入本卡 id（见 [_onBecameVisible]），于是任何一次重建（[didUpdateWidget] →
    // [_restart]）都会命中「已播过」→ 立刻发图并标记 `_imageReady`，把「慢加载
    // 800ms」这条模拟整个绕过：封面过渡会在首帧就开播，而卡片还在占位 ——
    // 既看不到「先占位、后出图」，也让用户以为「过渡不等图」。
    if (_wasPlayedAtInit) {
      _provider = widget.imageProvider;
      _imageReady = true;
      return;
    }
    // 图未到：卡片层先无图（它自己的占位会显示），到点由
    // [_onSlowLoadElapsed] 把 provider 交给卡片。
    _provider = null;
    _loadTimer = Timer(delay, _onSlowLoadElapsed);
  }

  /// 是否具备「覆盖层」承载图片到货那一下（场景 A 的封面层 / 场景 B 的 veil）。
  ///
  /// **与 `readyEnabled` 无关**：关掉加载过渡、或 R4 硬切时，图从无到有那一帧
  /// 同样需要一块不透明占位底顶住 —— 否则卡片「占位消失 → 自己还没画出图」
  /// 会露一帧空白/占位色（用户实测的「闪一下」）。
  bool get _usesCoverImageLayer =>
      widget.readyCoverMode != ReadyCoverMode.none ||
      widget.veilBuilder != null;

  void _restartProvider() {
    _imageReady = false;
    _readyPlayed = false;
    _ready.value = 1;
    _resetCardFramePainted();
    setState(_prepareProvider);
    // 减弱动画下没有「过渡完成」事件可等，直接落到「有图」的终态。
    if (_reduceMotion) {
      setState(() {
        _jumpToEnd();
      });
    }
  }

  void _onSlowLoadElapsed() {
    if (!mounted) return;
    // **提前交图**：图到货这一刻就把 provider 交给卡片，让它在整个过渡期间
    // 把真图解码、画在覆盖层底下。覆盖层是一块不透明占位底 + 动效图层，所以
    // 提前交图在视觉上不可见；而撤层时卡片图必然早已画好 —— 交接不依赖渲染
    // 管线时序，这是「零闪」的结构性保证（旧的「过渡结束才交图」做不到）。
    setState(() => _provider = widget.imageProvider);
    _onImageReady();
  }

  /// 覆盖层里那张图报「本帧有可画帧」→ 卡片图也在同一帧上屏。
  ///
  /// 覆盖层的图与卡片的图是同一个 `CoverDecodeTarget`（值相等 → 同一条
  /// ImageCache completer、同一帧位图），且两者在同一帧挂载，所以
  /// `frameBuilder` 报出帧的这一刻就是「卡片图正在绘制」的这一刻。
  ///
  /// 只能推迟到帧末标记：`frameBuilder` 在 build 阶段调用，直接 setState 会
  /// 抛「setState during build」。标记完成后**下一帧**覆盖层才撤，此时卡片
  /// 自己画出的真图已经在屏幕上了。
  void _onCardFrameSignal() {
    if (_cardFramePainted || _cardFrameMarkScheduled) return;
    _cardFrameMarkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _cardFrameMarkScheduled = false;
      if (_cardFramePainted) return;
      setState(() => _cardFramePainted = true);
    });
  }

  /// 重置「卡片已画出首帧」标记（重启 / 重播 / 直接落终态时用）。
  void _resetCardFramePainted() {
    _cardFramePainted = false;
    _cardFrameMarkScheduled = false;
  }

  /// 卡片（或慢加载模拟）报告「真帧可用」。幂等。
  void _onImageReady() {
    if (_imageReady) return;
    _imageReady = true;
    if (!_visible) {
      _reportBatchReadiness();
      return;
    }
    // 入场**不等图**：卡片进入视口时已经在播（见 [_onBecameVisible]）。
    // 图就绪这里只做两件事：
    // - 把「本卡图已就绪」报给波（仅作状态记录，波不再据此起播）；
    // - 触发封面加载过渡（[_maybePlayReady] 内部判 `_imageReady`）。
    _reportBatchReadiness();
    _maybePlayReady();
  }

  /// 把「本卡图已就绪」报给场景的波（没登记过就不用报）。
  void _reportBatchReadiness() {
    final CoverMotionEntranceCoordinator? coordinator = _entranceCoordinator;
    if (coordinator == null || _awaitingBatchSerial < 0) return;
    coordinator.markImageReady(widget.itemId);
  }

  // ── 播放决策 ──────────────────────────────────────────────────────────────

  void _maybePlayReady() {
    if (!widget.readyEnabled) {
      _readyPlayed = true;
      _ready.value = 1;
      _deliverProviderIfPending();
      return;
    }
    if (_readyPlayed) return;
    // 图还没到、或者还没露过面：等信号到了 / 进入视口时再处理。
    // ★ 这条是「瀑布流顺序正确」的核心：**过渡必须等图就绪**。
    if (!_imageReady || !_visible) return;
    // 列表场景：入场还在跑就等它 completed 再过渡（整卡入场 → 封面过渡）。
    // 瀑布流场景：入场**可见即播**，与过渡解耦 —— 过渡只等图，入场不必等完，
    // 允许并发（否则就成了「等入场播完才出图」的另一种卡顿）。
    if (_entrance.isAnimating && !widget.entranceMotionOnly) return;
    _readyPlayed = true;
    // R4 硬切 / 减弱动画：直接终态，不播过渡。
    if (_reduceMotion || _readyIsHardCut) {
      _ready.value = 1;
      _deliverProviderIfPending();
      return;
    }
    _ready.forward(from: 0);
  }

  /// 不走过渡（硬切 / 减弱动画 / 关闭加载完成）时，把图直接交给卡片。
  void _deliverProviderIfPending() {
    if (!_usesCoverImageLayer) return;
    if (_provider == widget.imageProvider) return;
    setState(() => _provider = widget.imageProvider);
  }

  void _onBecameVisible() {
    if (_visible) return;
    _visible = true;
    // 「只动位移」的形态（瀑布流）：**「已播过」与 `playOnce` 无关**。用户要求
    // 「只有新显示的那部分卡片动」，所以滚动回来（State 被销毁重建 / 同一卡第二
    // 次进入视口）一律直接终态，不重新播入场；协调器里还有一层场景级已播集合
    // 做兜底。列表保持原语义：`playOnce` 开关才决定是否重播。
    final bool alreadyPlayed = widget.entranceMotionOnly
        ? widget.playedIds.contains(widget.itemId) ||
            (_entranceCoordinator?.isPlayed(widget.itemId) ?? false)
        : (widget.playOnce && widget.playedIds.contains(widget.itemId));
    widget.playedIds.add(widget.itemId);
    if (alreadyPlayed) {
      _jumpToEnd();
      return;
    }
    // ★ 瀑布流：进入视口**立刻**播入场（用户 2026-11-25 明确要求
    // 「看到卡片，卡片就动；封面加载是后面的事」）。
    //
    // 仍然登记进场景的「波」而不是每卡自己起播 —— 波负责**同步与错峰**
    // （同屏一起动，而不是每张卡各自跳），但波本身**不再等图**：第一张卡登记
    // 时立刻起播，随后登记的卡按当前进度半途接上。
    // 之前的实现把起播绑在「批内图全部就绪」上，结果变成「等封面开始加载卡片
    // 才动」，与用户要的顺序正好相反。
    if (widget.entranceMotionOnly) {
      if (widget.entranceEnabled && !_reduceMotion) {
        _joinEntranceBatch();
      }
      // 入场已经动了，封面过渡仍严格等图（[_maybePlayReady] 内部判 `_imageReady`）。
      _maybePlayReady();
      return;
    }
    if (widget.entranceEnabled && !_reduceMotion) {
      _entranceStarted = true;
      _entrance.forward(from: 0);
    } else {
      _entrance.value = 1;
      _maybePlayReady();
    }
  }

  /// 登记进「当前波」（瀑布流同屏一起上浮 + 波内错峰）。
  ///
  /// 协调器返回本卡在波内的**错峰位**（[delayIndex]，按进入可见区顺序封顶），
  /// 卡片据此把共享波进度换算成自己的入场进度（见
  /// [CoverMotionStaggeredWaveProgress]）：
  /// - 待起播的波：进度从 0 开始，到自己的延迟位才动 → 依次上浮；
  /// - 已在播的波：按当前波进度 + 自己的延迟位算出进度 → 半途接上，不重播。
  ///
  /// 因为进度完全由共享波驱动，这里**不需要**再「起播自己的控制器」，
  /// 也不会出现每卡独立节奏。
  ///
  /// 没有协调器时退回「可见时图已就绪才补播」的逐卡行为（单个预览卡场景）。
  /// 没有协调器时（设置页单卡预览等）同样「可见即播」：不等图。
  void _joinEntranceBatch() {
    // 纯淡入变体（V1）在「只动位移」形态下没有可播的入场：卡片已经以占位形式
    // 可见，淡入只会变成「消失再出现」。不登记批，避免无意义的等待与启动。
    if (!_waitsForImageMotionOnly) {
      _entrance.value = 1;
      return;
    }
    final CoverMotionEntranceCoordinator? coordinator = _entranceCoordinator;
    if (coordinator == null) {
      if (!_entrance.isAnimating) {
        _entranceStarted = true;
        _entrance.forward(from: 0);
      }
      return;
    }
    final ({int serial, double? progress, int delayIndex, bool accepted}) join =
        coordinator.registerMember(
      widget.itemId,
      imageReady: _imageReady,
    );
    if (!join.accepted) {
      // 这张卡已经播过入场（场景级已播集合命中）→ 保持终态，不加波。
      _batchEntranceActive = false;
      if (mounted) setState(() => _entrance.value = 1);
      return;
    }
    _batchDelayIndex = join.delayIndex;
    _awaitingBatchSerial = join.serial;
    _rebuildStaggeredWaveProgress();
    _syncBatchListener();
    // 进度由共享波驱动 → 只需要在波起播那一刻重建一次（让 AnimatedBuilder
    // 挂到新的动画源上）；`_startBatchEntrance` 保持「只标记、不再自播」。
    if (join.progress != null) {
      _startBatchEntrance(join.progress!);
      return;
    }
    // ⚠️ 波可能已经**同步**起播了：协调器在 `registerMember` 内部就
    // `_startWave()` 并 `batchTick.value++`（见「登记即起播」），而本卡的
    // `_syncBatchListener()` 在登记**之后**才订阅 —— 这一 tick 收不到，
    // `_entranceStarted` 就永远不置位：卡片停在场次起点（V4 就是低 24dp），
    // 而覆盖层不在这层入场 `Transform` 里 → 撤层那一帧整块图上跳 24dp，
    // 用户看到的就是「显示完毕之后再闪一下」。这里按当前 tick 补一次起播。
    if (_awaitingBatchSerial >= 0 &&
        coordinator.batchTick.value >= _awaitingBatchSerial) {
      _awaitingBatchSerial = -1;
      _startBatchEntrance(0);
    }
  }

  /// `batchTick` 变化：本卡登记的波起播了 → 标记并重建（进度由共享波驱动）。
  void _onBatchTick() {
    final int serial = _entranceCoordinator?.batchTick.value ?? -1;
    if (_awaitingBatchSerial < 0 || serial != _awaitingBatchSerial) return;
    _awaitingBatchSerial = -1;
    _startBatchEntrance(0);
  }

  /// 标记「本卡入场已起播」。
  ///
  /// 批模式下**不再**驱动自己的控制器（进度来自共享波 + 错峰位），这里只做
  /// 状态标记并在需要时重建，让 AnimatedBuilder 挂上共享波动画源。
  void _startBatchEntrance(double from) {
    if (_entranceStarted || _reduceMotion || !widget.entranceEnabled) return;
    _entranceStarted = true;
    if (from >= 1) {
      _entrance.value = 1;
      return;
    }
    // 本卡所属波已起播：解除「等待起点」状态，进度开始跟随共享波。
    _staggeredWaveProgress?.pending = false;
    if (_staggeredWaveProgress != null) {
      if (!mounted) return;
      setState(() {});
      return;
    }
    // 没有共享波（退化成逐卡）：沿用原来的自播逻辑。
    if (from <= 0) {
      _entrance.forward(from: 0);
      return;
    }
    _entrance.value = from;
    _entrance.forward();
  }

  /// 退订批监听与待播登记（重启 / 销毁时用）。
  ///
  /// [allowScopeLookup] 必须在 `dispose()` 里传 false：那时 widget 已经
  /// deactivate，`CoverMotionScope.maybeOf(context)` 会抛
  /// 「Looking up a deactivated widget's ancestor is unsafe」。
  void _leaveBatch({bool allowScopeLookup = true}) {
    final CoverMotionEntranceCoordinator? coordinator = _entranceCoordinator;
    if (coordinator != null && _awaitingBatchSerial >= 0) {
      coordinator.unregisterMember(widget.itemId);
    }
    _awaitingBatchSerial = -1;
    if (allowScopeLookup) {
      _syncBatchListener();
      return;
    }
    _batchTick?.removeListener(_onBatchTick);
    _batchTick = null;
  }

  /// 把 `batchTick` 监听、共享波及本卡错峰进度与当前协调器对齐
  /// （scope 变化 / 重启后调用）。
  void _syncBatchListener() {
    final CoverMotionEntranceCoordinator? coordinator = _entranceCoordinator;
    final ValueListenable<int>? tick = coordinator?.batchTick;
    if (!identical(tick, _batchTick)) {
      _batchTick?.removeListener(_onBatchTick);
      _batchTick = tick;
      _batchTick?.addListener(_onBatchTick);
    }
    // 共享波可能随 scope 一起换（场景重建/换版本）：重建本卡的错峰进度。
    final CoverMotionScope? scope = CoverMotionScope.maybeOf(context);
    final Animation<double>? wave = scope?.entranceWave;
    if (!identical(wave, _entranceWave)) {
      _entranceWave = wave;
      _rebuildStaggeredWaveProgress();
    }
  }

  /// 直接到终态（减弱动画 / 已播过 / 重播时图本来就在）。
  ///
  /// 终态**必须有图**：覆盖层模式下卡片层要等图到货才拿 provider，而这条路径
  /// 不会再走「到货 → 过渡」的流程，不在这里把 provider 交给卡片就会出现
  /// 「占位卡永远不出图」。
  void _jumpToEnd() {
    _visible = true;
    _readyPlayed = true;
    _imageReady = true;
    _entranceStarted = true;
    _batchEntranceActive = false;
    _entrance.value = 1;
    _ready.value = 1;
    _loadTimer?.cancel();
    _loadTimer = null;
    _provider = widget.imageProvider;
    // 终态没有「覆盖层顶住等卡片出图」的过程（减弱动画路径 build 直接返回
    // 卡片本体），把信号标记清掉即可。
    _resetCardFramePainted();
  }

  void _restart() {
    _entrance.removeStatusListener(_onEntranceStatus);
    _ready.removeStatusListener(_onReadyCompleted);
    _entranceCurve.dispose();
    _entrance.dispose();
    _readyCurve.dispose();
    _ready.dispose();

    _visible = false;
    _imageReady = false;
    _readyPlayed = false;
    _entranceStarted = false;
    _batchEntranceActive = true;
    _batchDelayIndex = 0;
    _leaveBatch();
    _rebuildStaggeredWaveProgress();
    _resetCardFramePainted();
    // **不要**把 `_staggerClaimed` 置 false：`_restart()` 也由「切深浅色 /
    // 拨入场·加载完成开关」触发，那些都不是「重新进入视口」，重新取号会让
    // V6 在切主题时把同一张卡的错峰延迟改掉（观感上像跳了一下）。
    // V6 的批序号只在下面这次重建里沿用既有的 `_staggerStep`。

    _entrance = AnimationController(
      vsync: this,
      duration: CoverMotionSpec.controllerDurationFor(
        widget.variant,
        staggerStep: _staggerStep,
        flavor: widget.flavor,
        v4: widget.v4Tuning,
      ),
      value: _initialEntranceValue,
    );
    _ready = AnimationController(
      vsync: this,
      duration: widget.readyTuning.durationFor(widget.readyVariant),
      value: 1,
    );
    _rebuildAnimations();
    _entrance.addStatusListener(_onEntranceStatus);
    _ready.addStatusListener(_onReadyCompleted);
    _prepareProvider();
    _scheduleEvaluate();
    // 减弱动画期间重启（例如拨开关触发 didUpdateWidget）：`didChangeDependencies`
    // 不会重跑，[CoverMotionEntranceState._evaluate] 又会因 `_reduceMotion` 直接
    // 返回 —— 此时必须自己落到终态，否则卡片会停在「无 provider + 不播」的
    // 占位状态（覆盖层模式下卡片层本来就没有图）。
    if (_reduceMotion) _jumpToEnd();
  }

  // ── V6 批序号 ─────────────────────────────────────────────────────────────

  /// 在首次 build 之前取号并重建曲线。
  ///
  /// 必须早于 build：V6 的时间轴（`Interval` 起点）印在 `_entranceCurve` 里，
  /// 而 build 之后的 `FadeTransition` 会持有它；运行中替换曲线会让已挂上的
  /// 动画对象指向被 dispose 的实例。
  void _claimStaggerStepIfNeeded() {
    if (_staggerClaimed || !CoverMotionSpec.hasStagger(widget.variant)) {
      return;
    }
    _staggerClaimed = true;
    // 瀑布流：错峰由场景协调器的波内顺序位负责（共享波 + delayIndex），
    // 卡片自己的控制器不参与 → 这里把步位归零，让 `_motionDuration` 拿到
    // 单项时长（V4 的 120ms 步长在波那边加）。
    if (_entranceCoordinator != null && widget.entranceMotionOnly) {
      _staggerStep = 0;
      _entrance.duration = CoverMotionSpec.controllerDurationFor(
        widget.variant,
        staggerStep: 0,
        flavor: widget.flavor,
        v4: widget.v4Tuning,
      );
      _entranceCurve.dispose();
      _rebuildAnimations();
      return;
    }
    final CoverMotionBatchClock? clock = _scope?.batchClock;
    if (clock == null) return;
    // 列表：按「进入可见区的顺序」取号，步长/封顶按版本（V4 = 120ms × 4 档）。
    _staggerStep = clock.claimStep(
      maxSteps: CoverMotionSpec.maxStaggerStepsFor(widget.variant),
    );
    _entrance.duration = CoverMotionSpec.controllerDurationFor(
      widget.variant,
      staggerStep: _staggerStep,
      flavor: widget.flavor,
      v4: widget.v4Tuning,
    );
    _entranceCurve.dispose();
    _rebuildAnimations();
  }

  // ── 可见性判定（自建，不新增依赖）──────────────────────────────────────────

  void _attachScrollSources() {
    final CoverMotionScope? scope = CoverMotionScope.maybeOf(context);
    if (!identical(scope, _scope)) {
      _scope?.scrollTick.removeListener(_scheduleEvaluate);
      _scope = scope;
      _scope?.scrollTick.addListener(_scheduleEvaluate);
    }
    final CoverMotionEntranceCoordinator? coordinator = scope?.entranceCoordinator;
    if (!identical(coordinator, _entranceCoordinator)) {
      _leaveBatch();
      _entranceCoordinator = coordinator;
      _syncBatchListener();
    }
    // 共享波也可能在（同场景换版本时）换实例：对齐并重建本卡错峰进度。
    final Animation<double>? wave = scope?.entranceWave;
    if (!identical(wave, _entranceWave)) {
      _entranceWave = wave;
      _rebuildStaggeredWaveProgress();
    }
    _scheduleAttachScrollPosition();
  }

  /// 挂 `ScrollPosition` 监听。
  ///
  /// 放到 post frame 而不是 `didChangeDependencies` 里直接读：`ScrollableState`
  /// 的 `position` getter 带 `_position != null` 断言，而首帧重建过程中它可能
  /// 还没挂上。拿不到就交给场景级 scrollTick 兜底，功能不受影响。
  void _scheduleAttachScrollPosition() {
    if (_scrollPosition != null || _attachScheduled) return;
    _attachScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _attachScheduled = false;
      if (!mounted || _scrollPosition != null) return;
      final ScrollableState? scrollable = Scrollable.maybeOf(context);
      if (scrollable == null) return;
      ScrollPosition position;
      try {
        position = scrollable.position;
      } catch (_) {
        // 首帧中途重建 / Scrollable 尚未完成挂载：跳过，等下一次依赖变化或滚动。
        return;
      }
      _scrollPosition = position;
      position.addListener(_scheduleEvaluate);
    });
  }

  void _scheduleEvaluate() {
    if (_checkScheduled || !mounted) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        _checkScheduled = false;
        return;
      }
      _checkScheduled = false;
      _evaluate();
    });
  }

  void _evaluate() {
    if (_visible || _reduceMotion) return;
    if (!_isInViewport()) return;
    _onBecameVisible();
  }

  /// 本卡矩形是否与真实视口矩形相交。
  ///
  /// 用 `RenderAbstractViewport` 而不是自己猜 `mediaQuery.size`：视口可能是
  /// `CustomScrollView`，也可能是 AppBar 之下的任意区域，只有视图自身的
  /// RenderObject 才是「用户真能看到的那块」。
  bool _isInViewport() {
    final RenderObject? box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    final RenderObject? viewportRaw = RenderAbstractViewport.maybeOf(box);
    if (viewportRaw is! RenderBox) return false;
    final RenderBox viewport = viewportRaw;
    if (!viewport.attached || !viewport.hasSize) return false;
    final Rect itemRect = box.localToGlobal(Offset.zero) & box.size;
    final Rect viewportRect =
        viewport.localToGlobal(Offset.zero) & viewport.size;
    final Rect overlap = itemRect.intersect(viewportRect);
    // 只露出 1px 不算「看见」：在视口边缘起播会让用户滚到时只看到后半段。
    return overlap.height > 2 && overlap.width > 2;
  }

  // ── 构建 ──────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    // 场景 A：覆盖层要在**卡片内部**构建（拿卡片图片区的紧约束，几何才能与
    // 底层图完全一致）。用 slot.overlayBuilder 把它交回场景去放进 Stack。
    //
    // 注意这里**不带 `readyEnabled`**：关掉加载过渡时也要用这块不透明占位底
    // 顶住「卡片占位消失、真图还没画出来」的那一帧（见 [_usesCoverImageLayer]）。
    final bool wantsInnerOverlay =
        widget.readyCoverMode != ReadyCoverMode.none;
    final CoverMotionSlot slot = CoverMotionSlot(
      imageProvider: _provider,
      onCoverReady: _onImageReady,
      overlayBuilder: wantsInnerOverlay
          ? (BuildContext context, BoxConstraints constraints) {
              if (!_overlayVisible) return const SizedBox.shrink();
              return IgnorePointer(
                child: AnimatedBuilder(
                  animation: _readyCurve,
                  builder: (BuildContext context, Widget? _) =>
                      _buildCoverLayer(context, constraints),
                ),
              );
            }
          : null,
    );
    final Widget card = widget.builder(context, slot);
    if (_reduceMotion) return card;

    Widget result = card;
    if (_needsTransform) {
      result = AnimatedBuilder(
        animation: _entranceAnimationSource,
        builder: (context, inner) {
          final CoverMotionFrame frame = CoverMotionSpec.resolveFrame(
            widget.variant,
            widget.flavor,
            _entranceFrameProgress,
            v4: widget.v4Tuning,
          );
          Widget transformed = inner!;
          if (frame.translateY != 0) {
            transformed = Transform.translate(
              key: coverMotionEntranceTranslateKey,
              offset: Offset(0, frame.translateY),
              child: transformed,
            );
          }
          if (frame.scale != 1) {
            transformed = Transform.scale(
              key: coverMotionEntranceScaleKey,
              scale: frame.scale,
              child: transformed,
            );
          }
          return transformed;
        },
        child: card,
      );
    }
    if (widget.entranceEnabled) {
      // 瀑布流等图模式：只做位移/缩放，不透明度恒 1（见
      // [_waitsForImageMotionOnly]）。卡片在等待期本来就以占位形式可见，
      // 再播一次「透明度 0→1」会被看成「先消失再出现」的闪。
      result = FadeTransition(
        opacity: _waitsForImageMotionOnly
            ? const AlwaysStoppedAnimation<double>(1)
            : _entranceCurve,
        child: result,
      );
    }

    // ⚠️ 「加载完成」过渡**绝不能**作用在整卡上：入场（V 版）已经是整卡动效，
    // 若图片就绪再来一次整卡缩放/淡入，文字会跟着动（「一图两动」，用户实测
    // 反馈的错误观感）。
    //
    // 场景 A 的封面覆盖层由 `slot.overlayBuilder` 交回场景，放进**卡片内部**
    // 的 Stack（见 `list_scene.dart`）—— 那里能拿到卡片图片区的紧约束，
    // 与底层 `Image` 完全一致，接替才无缝。
    //
    // 场景 B 用下面的 veilBuilder（它本身只覆盖图片区）。
    // 同样**不带 `readyEnabled`**：关掉加载过渡 / R4 硬切时也要顶住那一帧。
    final CoverMotionVeilBuilder? veilBuilder = widget.veilBuilder;
    if (veilBuilder != null) {
      result = Stack(
        children: <Widget>[
          result,
          Positioned.fill(
            child: IgnorePointer(child: _buildVeil(veilBuilder)),
          ),
        ],
      );
    }
    return result;
  }

  /// 封面矩形（相对卡片）。几何取自 `comic_tile.dart:684-710` / `736-755`。
  ///
  /// 详细档：`Padding(fromLTRB(16, 8, 24, 8))` 内，封面 `Container` 宽 =
  /// `(maxHeight - 16) * 0.68`、高撑满内边距区（= maxHeight - 16）、垂直居中
  /// 由 Row 的 crossAxisAlignment 拉伸实现，所以 top = 8。
  ///
  /// 简略档：封面容器是 `Padding(horizontal: 6, vertical: 8)` 里的
  /// `Container(radius 8)` —— 所以矩形是**内缩 6/8**，不是整卡。
  /// （旧版按「整卡 + 圆角 12」近似，会让覆盖层比真实占位大一圈，撤层时能看出
  /// 边缘差异；这里按真实几何修正。）
  Rect _coverRect(BoxConstraints constraints) {
    if (constraints.maxWidth <= 0 || constraints.maxHeight <= 0) {
      return Rect.zero;
    }
    if (widget.readyCoverMode == ReadyCoverMode.brief) {
      const double padX = 6;
      const double padY = 8;
      final double w = constraints.maxWidth - padX * 2;
      final double h = constraints.maxHeight - padY * 2;
      if (w <= 0 || h <= 0) return Rect.zero;
      return Rect.fromLTWH(padX, padY, w, h);
    }
    final double coverHeight = constraints.maxHeight - 16;
    if (coverHeight <= 0) return Rect.zero;
    // `coverMaxWidthFraction` 默认 null → 直接用 height * 0.68。
    final double coverWidth = coverHeight * 0.68;
    return Rect.fromLTWH(16, 8, coverWidth, coverHeight);
  }

  /// 覆盖层是否还该在树上。
  ///
  /// 它是一块**不透明占位底 + 动效图层**，作用有两个：
  /// 1. 过渡期间让「卡片已提前拿到真图」不可见（卡片图在占位底下面）；
  /// 2. 图到货/过渡结束的交接期顶住卡片，直到 [_cardFramePainted] 报出
  ///    「卡片自己已经把真图画出来了」—— 这时才撤，交接处不会出现
  ///    「覆盖层没了、卡片图还没画」的空白帧。
  bool get _overlayVisible {
    // 没有覆盖层能力（调用方没给 coverMode/veilBuilder）：退回旧行为。
    if (!_usesCoverImageLayer) return false;
    // 图还没到：卡片自己的占位就够了（覆盖层会是一块重复的占位，没必要）。
    if (!_imageReady || _provider == null) return false;
    // 到终态（关过渡 / 硬切 / 过渡播完）且卡片已画出真图 → 撤。
    final bool atEnd =
        !widget.readyEnabled || _readyIsHardCut || _ready.value >= 1;
    return !(atEnd && _cardFramePainted);
  }

  /// 覆盖层里真图当前的不透明度（终态/无过渡时为 1）。
  double get _overlayImageOpacity {
    if (!widget.readyEnabled || _readyIsHardCut) return 1;
    if (!_readyPlayed) return 0;
    return _readyFrame.opacity.clamp(0.0, 1.0);
  }

  /// 覆盖层里真图当前是否要加 R3/R5 的缩放/上浮。
  ({double scale, double translateY}) get _overlayImageTransform {
    if (!widget.readyEnabled || _readyIsHardCut || !_readyPlayed) {
      return (scale: 1, translateY: 0);
    }
    if (!_readyNeedsTransform) return (scale: 1, translateY: 0);
    final ({double opacity, double scale, double translateY}) frame =
        _readyFrame;
    return (scale: frame.scale, translateY: frame.translateY);
  }

  /// 构造与卡片**值相等**的 provider，保证 ImageCache 命中同一帧。
  ///
  /// 真实卡（`comic_tile.dart:853-869`）在 `LayoutBuilder` 里用封面容器的逻辑
  /// 尺寸 + dpr 调 `coverFramePhysicalTarget`，再包成
  /// `CoverDecodeTarget(provider, frameWidth, frameHeight, fit: BoxFit.cover)`。
  /// `CoverDecodeTarget` 的 `==` 是**值相等**（provider + 四个参数），所以
  /// 只要参数一致，覆盖层这张图就会命中卡片那一份缓存，**不会二次解码**，
  /// 也不会出现「两帧不同的图」导致接替时闪一下。
  ImageProvider<Object>? _sharedCoverProvider(
      BuildContext context, double logicalWidth, double logicalHeight) {
    if (logicalWidth <= 0 || logicalHeight <= 0) return widget.imageProvider;
    final ({int width, int height}) target = coverFramePhysicalTarget(
      Size(logicalWidth, logicalHeight),
      MediaQuery.devicePixelRatioOf(context),
    );
    return CoverDecodeTarget(
      widget.imageProvider,
      frameWidth: target.width,
      frameHeight: target.height,
      fit: BoxFit.cover,
    );
  }

  /// 封面覆盖层：**不透明占位底 + 真图动效层**。
  ///
  /// ## 为什么是「占位底 + 真图层」，而不是只画真图
  ///
  /// 图到货时卡片就已经拿到真图了（提前交图，让它在整个过渡期间把图解码、
  /// 画在覆盖层底下）。如果不盖一块**不透明**占位底，过渡一开始用户就会看到
  /// 真图已经在那儿 —— R 版动效等于白做。这块底复刻真实卡的占位外观
  /// （`comic_tile.dart:700-710` 的 `secondaryContainer` 容器 + 默认
  /// `Icons.image_not_supported` 图标），所以过渡开始时和「加载中」一模一样。
  ///
  /// 真图层按 R 版做 opacity（+ R3/R5 的 scale/translate）：用户原话
  /// 「封面只有那一层覆盖表现，但是封面本身没有动效」——所以图本身必须动。
  ///
  /// 占位底**不参与** transform（旧版卡片自己的占位也是静止的），这样 R5 的
  /// 「一块更小的封面浮现」观感与旧版一致。
  ///
  /// ## 首帧信号
  ///
  /// 真图层的 `frameBuilder` 报出帧的那一刻，卡片那张图（同 provider → 同一
  /// ImageCache 条目 → 同一帧位图）也在同一帧上屏；据此撤层，交接无空白帧。
  ///
  /// 只在封面矩形内绘制，**不碰标题/作者/标签/进度**。
  Widget _buildCoverLayer(BuildContext context, BoxConstraints constraints) {
    final ColorScheme colorScheme = Theme.of(context).colorScheme;
    final Rect coverRect = _coverRect(constraints);
    if (coverRect.isEmpty) return const SizedBox.shrink();
    // 圆角：卡片封面容器统一 8（`comic_tile.dart:706` 详细档 / `:749` 简略档）。
    const double radius = 8;
    final bool brief = widget.readyCoverMode == ReadyCoverMode.brief;

    // 占位底：复刻真实卡「加载中 / 破图」占位（同色 + 同图标 + 同圆角）。
    final Widget placeholder = ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: ColoredBox(
        color: colorScheme.secondaryContainer,
        child: Center(
          child: Icon(
            Icons.image_not_supported,
            color: colorScheme.onSecondaryContainer,
          ),
        ),
      ),
    );

    Widget imageLayer = ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: Image(
        // 与卡片**值相等**的 CoverDecodeTarget（同 provider、同 frameWidth/
        // frameHeight、同 fit）→ 命中同一 ImageCache 条目，是**同一帧**位图。
        image: _sharedCoverProvider(
                context, coverRect.width, coverRect.height) ??
            widget.imageProvider,
        // 与 `comic_tile.dart:926` 一致：封面统一 `BoxFit.cover`。
        fit: BoxFit.cover,
        // 过渡帧不因解码完成而闪一下占位。
        gaplessPlayback: true,
        frameBuilder: (BuildContext context, Widget child, int? frame,
            bool synchronous) {
          if (frame != null || synchronous) _onCardFrameSignal();
          return child;
        },
      ),
    );

    // 简略档：只做纯淡入（整卡即封面，缩放会带着文字抖）。
    final ({double scale, double translateY}) transform =
        brief ? (scale: 1, translateY: 0) : _overlayImageTransform;
    if (transform.translateY != 0) {
      imageLayer = Transform.translate(
        offset: Offset(0, transform.translateY),
        child: imageLayer,
      );
    }
    if (transform.scale != 1) {
      imageLayer = Transform.scale(scale: transform.scale, child: imageLayer);
    }

    // ⚠️ `Positioned` 的父级必须是 `Stack`；这里被 `LayoutBuilder` 包着，
    // 所以不能再直接返回 `Positioned`（否则报 Incorrect use of ParentDataWidget）。
    // 多套一层 `Stack(fit: expand)` 作为 Positioned 的真正父级；这一层作为
    // 外层 Stack 的 non-positioned child 恰好撑满，不影响卡片布局。
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        // 占位底保持**全不透明**：过渡期间卡片已经提前拿到真图（提前交图），
        // 这层一旦半透明就会把底下的真图漏出来，过渡直接「看不见」。
        // 颜色差异问题在场景 B（瀑布流覆盖层）单独处理：那里图像背后是页面
        // 底色，覆盖层也改用页面底色，撤层才逐像素一致。
        // 场景 A 的覆盖层贴的是卡片自己的封面容器，图像铺满、不露底色，
        // 实测撤层前后无跳变，故保持使用占位色。
        Positioned.fromRect(rect: coverRect, child: placeholder),
        Positioned.fromRect(
          rect: coverRect,
          child: Opacity(
            key: coverMotionVeilImageLayerKey,
            opacity: _overlayImageOpacity,
            child: imageLayer,
          ),
        ),
      ],
    );
  }

  /// 图片区覆盖层（场景 B）：**不透明占位底 + 真图动效层**，与场景 A 同构。
  ///
  /// 场景 B 的卡片（`IllustCard`）没有「只淡入图片层」的钩子，也没有出帧回调，
  /// 所以这层必须自己复刻占位外观（`local_library_illust_card.dart:367-377`
  /// 的 `secondaryContainer` + `Icons.image_not_supported_outlined`），并用
  /// 真图层的 `frameBuilder` 反过来确认「卡片图已经画出来」（见
  /// [_onCardFrameSignal]）。
  ///
  /// 撤层时机只有一处来源：[_overlayVisible]（过渡到终态 **且** 卡片首帧已出）。
  Widget _buildVeil(CoverMotionVeilBuilder builder) {
    if (!_overlayVisible) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth <= 0) return const SizedBox.shrink();
        return AnimatedBuilder(
          animation: _readyCurve,
          builder: (context, _) {
            final ({double scale, double translateY}) transform =
                _overlayImageTransform;
            return builder(
              context,
              _overlayImageOpacity,
              transform.scale,
              transform.translateY,
              constraints,
              widget.imageProvider,
              _onCardFrameSignal,
            );
          },
        );
      },
    );
  }
}

double _lerp(double a, double b, double t) => a + (b - a) * t;
