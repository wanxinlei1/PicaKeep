import 'package:flutter/material.dart';

import 'cover_motion_spec.dart';

/// 加载完成过渡的参数。
@immutable
class CoverReadyTuning {
  const CoverReadyTuning({this.durationMs = 880, this.scaleFrom = 0.80});

  static const int minDurationMs = 80;
  static const int maxDurationMs = 1500;
  static const double minScaleFrom = 0.70;
  static const double maxScaleFrom = 0.95;

  final int durationMs;
  final double scaleFrom;

  static const CoverReadyTuning defaults = CoverReadyTuning();

  CoverReadyTuning copyWith({int? durationMs, double? scaleFrom}) =>
      CoverReadyTuning(
        durationMs: durationMs ?? this.durationMs,
        scaleFrom: scaleFrom ?? this.scaleFrom,
      );

  CoverReadyTuning sanitized() => CoverReadyTuning(
        durationMs: durationMs.clamp(minDurationMs, maxDurationMs),
        scaleFrom: scaleFrom.clamp(minScaleFrom, maxScaleFrom),
      );

  @override
  bool operator ==(Object other) =>
      other is CoverReadyTuning &&
      other.durationMs == durationMs &&
      other.scaleFrom == scaleFrom;

  @override
  int get hashCode => Object.hash(durationMs, scaleFrom);
}

/// 加载过渡的统一取值入口。
abstract final class CoverReadySpec {
  static Duration durationFor(
    LoadTransitionVariant variant, {
    CoverReadyTuning tuning = CoverReadyTuning.defaults,
  }) =>
      variant == LoadTransitionVariant.r4HardCut
          ? Duration.zero
          : Duration(milliseconds: tuning.sanitized().durationMs);

  static Curve curveFor(LoadTransitionVariant variant) =>
      LoadTransitionSpec.curveFor(variant);

  static double scaleFromFor(
    LoadTransitionVariant variant, {
    CoverReadyTuning tuning = CoverReadyTuning.defaults,
  }) =>
      LoadTransitionSpec.scaleFromFor(variant, tuning.sanitized().scaleFrom);

  static double translateYFor(LoadTransitionVariant variant) =>
      variant == LoadTransitionVariant.r5RiseUp ? 8 : 0;
}

