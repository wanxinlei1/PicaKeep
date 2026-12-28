import 'package:flutter/material.dart';

/// 封面卡片的入场动效版本。
enum CoverMotionVariant {
  v1FadeOnly('V1 微光', '只改变透明度'),
  v2FadeRise('V2 浮起', '淡入并上浮'),
  v3ScaleFade('V3 浮现', '缩放、淡入并上浮'),
  v4Stagger('V4 交错', '按顺序错峰上浮'),
  v6Stagger('V6 波浪', '按批次错峰上浮');

  const CoverMotionVariant(this.label, this.summary);

  final String label;
  final String summary;
}

/// 封面图片到达后的过渡版本。
enum LoadTransitionVariant {
  r1Fade('R1 微光淡入', '真图淡入'),
  r2PlaceholderHold('R2 占位保持', '占位底保持并淡入真图'),
  r3ScaleFade('R3 缩放淡入', '真图淡入并轻微缩放'),
  r4HardCut('R4 硬切', '直接显示真图'),
  r5RiseUp('R5 浮现', '封面层缩放、淡入并上浮');

  const LoadTransitionVariant(this.label, this.summary);

  final String label;
  final String summary;
}

/// V4 交错参数。
@immutable
class CoverMotionV4Tuning {
  const CoverMotionV4Tuning({
    this.durationMs = 360,
    this.staggerStepMs = 80,
    this.riseDp = 40,
  });

  static const int minDurationMs = 200;
  static const int maxDurationMs = 1200;
  static const int minStaggerStepMs = 20;
  static const int maxStaggerStepMs = 240;
  static const double minRiseDp = 8;
  static const double maxRiseDp = 40;

  final int durationMs;
  final int staggerStepMs;
  final double riseDp;

  static const CoverMotionV4Tuning defaults = CoverMotionV4Tuning();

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
}

/// 入场动效参数表。动效只改变透明度和变换，不改变卡片布局尺寸。
abstract final class CoverMotionSpec {
  static const Duration v1Duration = Duration(milliseconds: 190);
  static const Duration v2Duration = Duration(milliseconds: 220);
  static const Duration v3ListDuration = Duration(milliseconds: 260);
  static const Duration v3WaterfallDuration = Duration(milliseconds: 200);
  static const Duration v6Duration = Duration(milliseconds: 200);
  static const Curve v1Curve = Curves.easeOut;
  static const Curve v2Curve = Curves.easeOutCubic;
  static const Curve v3Curve = Curves.easeOutCubic;
  static const Curve v4Curve = Curves.easeOutCubic;
  static const Curve v6Curve = Curves.easeOutCubic;
  static const double v2ListRise = 16;
  static const double v2WaterfallRise = 10;
  static const double v3ListScaleFrom = 0.90;
  static const double v3WaterfallScaleFrom = 0.96;
  static const double v3ListRise = 8;
  static const double v6Rise = 10;
  static const int v4MaxStaggerSteps = 4;
  static const int v6MaxStaggerSteps = 3;

  static Duration itemDurationFor(
    CoverMotionVariant variant, {
    required bool isList,
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) =>
      switch (variant) {
        CoverMotionVariant.v1FadeOnly => v1Duration,
        CoverMotionVariant.v2FadeRise => v2Duration,
        CoverMotionVariant.v3ScaleFade =>
          isList ? v3ListDuration : v3WaterfallDuration,
        CoverMotionVariant.v4Stagger =>
          Duration(milliseconds: v4.sanitized().durationMs),
        CoverMotionVariant.v6Stagger => v6Duration,
      };

  static Curve curveFor(CoverMotionVariant variant) => switch (variant) {
        CoverMotionVariant.v1FadeOnly => v1Curve,
        CoverMotionVariant.v2FadeRise => v2Curve,
        CoverMotionVariant.v3ScaleFade => v3Curve,
        CoverMotionVariant.v4Stagger => v4Curve,
        CoverMotionVariant.v6Stagger => v6Curve,
      };

  static double riseFor(
    CoverMotionVariant variant, {
    required bool isList,
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) =>
      switch (variant) {
        CoverMotionVariant.v1FadeOnly => 0,
        CoverMotionVariant.v2FadeRise =>
          isList ? v2ListRise : v2WaterfallRise,
        CoverMotionVariant.v3ScaleFade => isList ? v3ListRise : 0,
        CoverMotionVariant.v4Stagger => v4.sanitized().riseDp,
        CoverMotionVariant.v6Stagger => v6Rise,
      };

  static double scaleFromFor(
    CoverMotionVariant variant, {
    required bool isList,
  }) =>
      variant == CoverMotionVariant.v3ScaleFade
          ? (isList ? v3ListScaleFrom : v3WaterfallScaleFrom)
          : 1;

  static Duration staggerDelayFor(
    CoverMotionVariant variant,
    int index, {
    CoverMotionV4Tuning v4 = CoverMotionV4Tuning.defaults,
  }) {
    final maxSteps = variant == CoverMotionVariant.v4Stagger
        ? v4MaxStaggerSteps
        : v6MaxStaggerSteps;
    final step = index.clamp(0, maxSteps);
    final stepMs = variant == CoverMotionVariant.v4Stagger
        ? v4.sanitized().staggerStepMs
        : 40;
    return Duration(milliseconds: step * stepMs);
  }
}

/// 加载过渡的参数表。
abstract final class LoadTransitionSpec {
  static const Duration r1Duration = Duration(milliseconds: 180);
  static const Duration r2Duration = Duration(milliseconds: 220);
  static const Duration r3Duration = Duration(milliseconds: 200);
  static const Duration r5Duration = Duration(milliseconds: 260);
  static const Curve r1Curve = Curves.easeOut;
  static const Curve r2Curve = Curves.easeOut;
  static const Curve r3Curve = Curves.easeOutCubic;
  static const Curve r5Curve = Curves.easeOutCubic;

  static Duration baseDurationFor(LoadTransitionVariant variant) => switch (variant) {
        LoadTransitionVariant.r1Fade => r1Duration,
        LoadTransitionVariant.r2PlaceholderHold => r2Duration,
        LoadTransitionVariant.r3ScaleFade => r3Duration,
        LoadTransitionVariant.r4HardCut => Duration.zero,
        LoadTransitionVariant.r5RiseUp => r5Duration,
      };

  static Curve curveFor(LoadTransitionVariant variant) => switch (variant) {
        LoadTransitionVariant.r1Fade => r1Curve,
        LoadTransitionVariant.r2PlaceholderHold => r2Curve,
        LoadTransitionVariant.r3ScaleFade => r3Curve,
        LoadTransitionVariant.r4HardCut => Curves.linear,
        LoadTransitionVariant.r5RiseUp => r5Curve,
      };

  static double scaleFromFor(
    LoadTransitionVariant variant,
    double configured,
  ) =>
      variant == LoadTransitionVariant.r3ScaleFade ||
              variant == LoadTransitionVariant.r5RiseUp
          ? configured.clamp(0.70, 0.95)
          : 1;
}

