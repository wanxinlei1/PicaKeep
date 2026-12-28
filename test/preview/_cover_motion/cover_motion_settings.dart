/// 「封面显示动效」的设置值对象（**可直接搬进 `lib/pages/settings/`**）。
///
/// 为什么单独成文件、且不引用任何预览局部状态：
/// - 用户已决定「丢设置里自由切换」，这份模型以后就是真实设置页的模型；
/// - 设置页 UI、预览卡片、将来的真实落地都只读写这一个对象；
/// - 只有 [CoverMotionSettings] 依赖项目里已有的动效枚举
///   （[CoverMotionVariant] / [LoadTransitionVariant]），不依赖任何页面。
///
/// ## 默认值（用户已认可）
///
/// 列表卡片：入场 **V3**、加载过渡 **R5**、时长 **880ms**、幅度 **0.80**。
/// 瀑布流：用户尚未定稿，先与列表一致（UI 上标注「待定/可独立配置」）。
library;

import 'package:flutter/foundation.dart' show immutable;

import 'cover_motion.dart' show CoverMotionV4Tuning, CoverMotionVariant;
import 'load_transition.dart'
    show LoadTransitionSpec, LoadTransitionTuning, LoadTransitionVariant;

/// 「入场动效」的可选档：五个版本 + 关闭。
///
/// 关闭用 [entranceOff] 表达，而不是把 `CoverMotionVariant?` 到处传 ——
/// 设置项需要「关闭」这个一等公民值（真实设置页里也是一行选项）。
enum CoverMotionEntranceChoice {
  v1('V1 微光', CoverMotionVariant.v1FadeOnly),
  v2('V2 浮起', CoverMotionVariant.v2FadeRise),
  v3('V3 浮动', CoverMotionVariant.v3ScaleFade),
  v4('V4 交错', CoverMotionVariant.v4Stagger),
  v6('V6 波浪', CoverMotionVariant.v6Stagger),
  off('关闭', null);

  const CoverMotionEntranceChoice(this.label, this.variant);

  /// 设置页显示名。
  final String label;

  /// 对应场景里的入场版本；`null` 表示关闭入场。
  final CoverMotionVariant? variant;

  bool get isEnabled => variant != null;

  /// 由场景里的入场版本反查设置档；找不到（或 null）返回「关闭」。
  static CoverMotionEntranceChoice fromVariant(CoverMotionVariant? variant) {
    for (final CoverMotionEntranceChoice choice
        in CoverMotionEntranceChoice.values) {
      if (choice.variant == variant) return choice;
    }
    return CoverMotionEntranceChoice.off;
  }
}

/// 一组「卡片形态」的动效配置（列表 / 瀑布流各一份，结构相同）。
///
/// [durationMs] / [scaleFrom] 与加载过渡页的滑条是**同一语义**：
/// - [durationMs]：R1/R2/R3/R5 的过渡时长（80–1500）；
/// - [scaleFrom]：R3/R5 的缩放起点（0.70–0.95）。
@immutable
class CoverMotionStyleSettings {
  const CoverMotionStyleSettings({
    this.entrance = CoverMotionEntranceChoice.v3,
    this.ready = LoadTransitionVariant.r5RiseUp,
    this.durationMs = 880,
    this.scaleFrom = 0.80,
    this.v4DurationMs = 600,
    this.v4StaggerStepMs = 120,
    this.v4RiseDp = 24,
  });

  /// 入场动效（含「关闭」）。
  final CoverMotionEntranceChoice entrance;

  /// 加载过渡版本。
  final LoadTransitionVariant ready;

  /// 过渡时长（ms），对应 [LoadTransitionTuning.durationMs]。
  final int durationMs;

  /// 浮现幅度（缩放起点），对应 [LoadTransitionTuning.riseScaleFrom]。
  final double scaleFrom;

  /// V4 交错的单项时长（ms，200–1200）——只在入场 = V4 时生效。
  final int v4DurationMs;

  /// V4 交错的相邻步长（ms，20–240）——只在入场 = V4 时生效。
  final int v4StaggerStepMs;

  /// V4 交错的上浮位移（dp，8–40）——只在入场 = V4 时生效。
  final double v4RiseDp;

  /// V4 参数打包给场景/卡片用（值语义，便于 `==` 比较）。
  CoverMotionV4Tuning get v4Tuning => CoverMotionV4Tuning(
        durationMs: v4DurationMs,
        staggerStepMs: v4StaggerStepMs,
        riseDp: v4RiseDp,
      );

  bool get entranceEnabled => entrance.isEnabled;

  /// 该组配置换算成场景页要的 `LoadTransitionTuning`。
  LoadTransitionTuning get tuning => LoadTransitionTuning(
        durationMs: durationMs,
        riseScaleFrom: scaleFrom,
      );

  CoverMotionStyleSettings copyWith({
    CoverMotionEntranceChoice? entrance,
    LoadTransitionVariant? ready,
    int? durationMs,
    double? scaleFrom,
    int? v4DurationMs,
    int? v4StaggerStepMs,
    double? v4RiseDp,
  }) =>
      CoverMotionStyleSettings(
        entrance: entrance ?? this.entrance,
        ready: ready ?? this.ready,
        durationMs: durationMs ?? this.durationMs,
        scaleFrom: scaleFrom ?? this.scaleFrom,
        v4DurationMs: v4DurationMs ?? this.v4DurationMs,
        v4StaggerStepMs: v4StaggerStepMs ?? this.v4StaggerStepMs,
        v4RiseDp: v4RiseDp ?? this.v4RiseDp,
      );

  /// 参数合法化：滑条/外部输入越界时夹紧，避免把非法值写进模型。
  CoverMotionStyleSettings sanitized() {
    final CoverMotionV4Tuning safeV4 = v4Tuning.sanitized();
    return CoverMotionStyleSettings(
      entrance: entrance,
      ready: ready,
      durationMs: durationMs.clamp(
        LoadTransitionSpec.minTransitionMs,
        LoadTransitionSpec.maxTransitionMs,
      ),
      scaleFrom: scaleFrom.clamp(
        LoadTransitionSpec.r5ScaleMin,
        LoadTransitionSpec.r5ScaleMax,
      ),
      v4DurationMs: safeV4.durationMs,
      v4StaggerStepMs: safeV4.staggerStepMs,
      v4RiseDp: safeV4.riseDp,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is CoverMotionStyleSettings &&
      other.entrance == entrance &&
      other.ready == ready &&
      other.durationMs == durationMs &&
      other.scaleFrom == scaleFrom &&
      other.v4DurationMs == v4DurationMs &&
      other.v4StaggerStepMs == v4StaggerStepMs &&
      other.v4RiseDp == v4RiseDp;

  @override
  int get hashCode => Object.hash(entrance, ready, durationMs, scaleFrom,
      v4DurationMs, v4StaggerStepMs, v4RiseDp);

  @override
  String toString() =>
      'CoverMotionStyleSettings(${entrance.label}, ${ready.label.split(' ').first}, '
      '${durationMs}ms, ${scaleFrom.toStringAsFixed(2)}, $v4Tuning)';
}

/// 「封面显示动效」的总设置：总开关 + 列表组 + 瀑布流组。
///
/// 以后落地时：把它序列化到 `appdata.settings` 尾部（位置寻址），
/// 或替换成项目里既有的配置管理器；UI 与场景都不用改。
@immutable
class CoverMotionSettings {
  const CoverMotionSettings({
    this.enabled = true,
    this.list = const CoverMotionStyleSettings(),
    this.waterfall = const CoverMotionStyleSettings(),
  });

  /// 总开关：关闭后所有封面动效跳过（直接终态）。
  final bool enabled;

  /// 「已下载 / 搜索」等列表卡片的配置。
  final CoverMotionStyleSettings list;

  /// 瀑布流（插画）卡片的配置。
  final CoverMotionStyleSettings waterfall;

  /// 用户已认可的默认值：列表 V3 + R5 + 880ms + 0.80。
  static const CoverMotionSettings defaults = CoverMotionSettings();

  CoverMotionSettings copyWith({
    bool? enabled,
    CoverMotionStyleSettings? list,
    CoverMotionStyleSettings? waterfall,
  }) =>
      CoverMotionSettings(
        enabled: enabled ?? this.enabled,
        list: list ?? this.list,
        waterfall: waterfall ?? this.waterfall,
      );

  CoverMotionSettings sanitized() => CoverMotionSettings(
        enabled: enabled,
        list: list.sanitized(),
        waterfall: waterfall.sanitized(),
      );

  /// 「恢复默认」：回到列表 V3 + R5 + 880ms + 0.80（瀑布流同款）。
  CoverMotionSettings restored() => CoverMotionSettings.defaults;

  @override
  bool operator ==(Object other) =>
      other is CoverMotionSettings &&
      other.enabled == enabled &&
      other.list == list &&
      other.waterfall == waterfall;

  @override
  int get hashCode => Object.hash(enabled, list, waterfall);

  @override
  String toString() =>
      'CoverMotionSettings(enabled=$enabled, list=$list, waterfall=$waterfall)';
}