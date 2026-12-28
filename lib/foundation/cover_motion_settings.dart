/// 封面显示动效的设置模型与持久化入口。
///
/// 此文件只保存用户设置，不包含动效内核或预览实现；真实卡片接入后应复用这里
/// 的模型与参数，不在卡片构建过程中解析 JSON。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show immutable;
import 'package:flutter/physics.dart';
import 'package:picakeep/base.dart';
import 'cover_motion/cover_motion_spec.dart' show CoverMotionVariant;
import 'cover_motion/cover_motion_spec.dart'
    show CoverMotionV4Tuning, LoadTransitionVariant;
import 'cover_motion/cover_ready_transition.dart' show CoverReadyTuning;

/// 封面动效 / 分段控件手感在新布局中的下标（旧布局 181..184；旧→新按
/// `settings_layout_map.dart` 的 90 条真映射搬移，勿按旧编号理解）。
const int coverMotionEnabledSettingIndex = 200;
const int coverMotionListSettingIndex = 201;
const int coverMotionWaterfallSettingIndex = 202;
const int segmentedSpringFeelSettingIndex = 203;

/// 入场动效设置项，映射到底层内核支持的版本。
enum CoverMotionEntranceChoice {
  v1('V1 微光', CoverMotionVariant.v1FadeOnly),
  v2('V2 浮起', CoverMotionVariant.v2FadeRise),
  v3('V3 浮动', CoverMotionVariant.v3ScaleFade),
  v4('V4 交错', CoverMotionVariant.v4Stagger),
  v6('V6 波浪', CoverMotionVariant.v6Stagger),
  off('关闭', null);

  const CoverMotionEntranceChoice(this.label, this.variant);

  final String label;
  final CoverMotionVariant? variant;
  bool get isEnabled => variant != null;

  static CoverMotionEntranceChoice fromVariant(CoverMotionVariant? variant) {
    for (final choice in values) {
      if (choice.variant == variant) return choice;
    }
    return off;
  }

  static CoverMotionEntranceChoice fromJson(Object? raw,
      {CoverMotionEntranceChoice fallback = v3}) {
    for (final choice in values) {
      if (choice.name == raw?.toString()) return choice;
    }
    return fallback;
  }
}

/// 一组卡片形态的入场及封面加载过渡参数。
@immutable
class CoverMotionStyleSettings {
  const CoverMotionStyleSettings({
    this.entrance = CoverMotionEntranceChoice.v3,
    this.ready = LoadTransitionVariant.r5RiseUp,
    this.durationMs = 880,
    this.scaleFrom = 0.80,
    this.v4DurationMs = 360,
    this.v4StaggerStepMs = 80,
    this.v4RiseDp = 40,
  });

  static const CoverMotionStyleSettings listDefaults =
      CoverMotionStyleSettings();
  static const CoverMotionStyleSettings waterfallDefaults =
      CoverMotionStyleSettings(
    entrance: CoverMotionEntranceChoice.v4,
    ready: LoadTransitionVariant.r1Fade,
  );

  static const int minTransitionMs = 80;
  static const int maxTransitionMs = 1500;
  static const double minScaleFrom = 0.70;
  static const double maxScaleFrom = 0.95;
  static const int minV4DurationMs = 200;
  static const int maxV4DurationMs = 1200;
  static const int minV4StaggerStepMs = 20;
  static const int maxV4StaggerStepMs = 240;
  static const double minV4RiseDp = 8;
  static const double maxV4RiseDp = 40;

  final CoverMotionEntranceChoice entrance;
  final LoadTransitionVariant ready;
  final int durationMs;
  final double scaleFrom;
  final int v4DurationMs;
  final int v4StaggerStepMs;
  final double v4RiseDp;

  bool get entranceEnabled => entrance.isEnabled;

  /// 供未来 [CoverMotionEntrance] 直接使用的内核参数映射。
  CoverMotionV4Tuning get v4Tuning => CoverMotionV4Tuning(
        durationMs: v4DurationMs,
        staggerStepMs: v4StaggerStepMs,
        riseDp: v4RiseDp,
      );

  /// 供未来封面出帧过渡内核使用的参数映射。
  CoverReadyTuning get readyTuning => CoverReadyTuning(
        durationMs: durationMs,
        scaleFrom: scaleFrom,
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

  CoverMotionStyleSettings sanitized() => CoverMotionStyleSettings(
        entrance: entrance,
        ready: ready,
        durationMs: durationMs.clamp(minTransitionMs, maxTransitionMs),
        scaleFrom: scaleFrom.clamp(minScaleFrom, maxScaleFrom).toDouble(),
        v4DurationMs: v4DurationMs.clamp(minV4DurationMs, maxV4DurationMs),
        v4StaggerStepMs:
            v4StaggerStepMs.clamp(minV4StaggerStepMs, maxV4StaggerStepMs),
        v4RiseDp: v4RiseDp.clamp(minV4RiseDp, maxV4RiseDp).toDouble(),
      );

  Map<String, Object?> toJson() {
    final value = sanitized();
    return <String, Object?>{
      'entrance': value.entrance.name,
      'ready': value.ready.name,
      'durationMs': value.durationMs,
      'scaleFrom': value.scaleFrom,
      'v4DurationMs': value.v4DurationMs,
      'v4StaggerStepMs': value.v4StaggerStepMs,
      'v4RiseDp': value.v4RiseDp,
    };
  }

  factory CoverMotionStyleSettings.fromJson(
    Object? raw, {
    CoverMotionStyleSettings fallback = listDefaults,
  }) {
    if (raw is! Map) return fallback;
    final readyRaw = raw['ready']?.toString();
    final ready =
        LoadTransitionVariant.values.where((item) => item.name == readyRaw);
    return CoverMotionStyleSettings(
      entrance: CoverMotionEntranceChoice.fromJson(
        raw['entrance'],
        fallback: fallback.entrance,
      ),
      ready: ready.isEmpty ? fallback.ready : ready.first,
      durationMs: _intValue(raw['durationMs'], fallback.durationMs),
      scaleFrom: _doubleValue(raw['scaleFrom'], fallback.scaleFrom),
      v4DurationMs: _intValue(raw['v4DurationMs'], fallback.v4DurationMs),
      v4StaggerStepMs:
          _intValue(raw['v4StaggerStepMs'], fallback.v4StaggerStepMs),
      v4RiseDp: _doubleValue(raw['v4RiseDp'], fallback.v4RiseDp),
    ).sanitized();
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
  int get hashCode => Object.hash(
        entrance,
        ready,
        durationMs,
        scaleFrom,
        v4DurationMs,
        v4StaggerStepMs,
        v4RiseDp,
      );
}

@immutable
class CoverMotionSettings {
  const CoverMotionSettings({
    this.enabled = true,
    this.list = CoverMotionStyleSettings.listDefaults,
    this.waterfall = CoverMotionStyleSettings.waterfallDefaults,
  });

  static const CoverMotionSettings defaults = CoverMotionSettings();

  final bool enabled;
  final CoverMotionStyleSettings list;
  final CoverMotionStyleSettings waterfall;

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

  CoverMotionSettings restored() => defaults;

  Map<String, Object?> toJson() {
    final value = sanitized();
    return <String, Object?>{
      'v': 1,
      'enabled': value.enabled,
      'list': value.list.toJson(),
      'waterfall': value.waterfall.toJson(),
    };
  }

  factory CoverMotionSettings.fromJson(Object? raw,
      {CoverMotionSettings fallback = defaults}) {
    if (raw is! Map) return fallback;
    return CoverMotionSettings(
      enabled:
          raw['enabled'] is bool ? raw['enabled'] as bool : fallback.enabled,
      list: CoverMotionStyleSettings.fromJson(raw['list'],
          fallback: fallback.list),
      waterfall: CoverMotionStyleSettings.fromJson(
        raw['waterfall'],
        fallback: fallback.waterfall,
      ),
    ).sanitized();
  }

  @override
  bool operator ==(Object other) =>
      other is CoverMotionSettings &&
      other.enabled == enabled &&
      other.list == list &&
      other.waterfall == waterfall;

  @override
  int get hashCode => Object.hash(enabled, list, waterfall);
}

/// 分段控件的弹簧手感参数（0–100），公式与交互预览保持一致。
@immutable
class SegmentedSpringFeel {
  const SegmentedSpringFeel(this.value);

  static const SegmentedSpringFeel defaults = SegmentedSpringFeel(25);
  static const double min = 0;
  static const double max = 100;

  final double value;
  double get t =>
      (value.isFinite ? value : defaults.value).clamp(min, max) / 100;
  double get stiffness => 220 + (900 - 220) * (t * t);
  double get dampingRatio => 0.50 + 0.45 * t;
  double get mass => 1;
  double get damping => 2 * dampingRatio * math.sqrt(stiffness * mass);
  SpringDescription get spring => SpringDescription(
        mass: mass,
        stiffness: stiffness,
        damping: damping,
      );

  Duration get settleUpperBound {
    final omega = math.sqrt(stiffness / mass);
    final seconds = 6.9 / (dampingRatio * omega) + 0.1;
    return Duration(microseconds: (seconds * 1e6).round());
  }

  SegmentedSpringFeel sanitized() => SegmentedSpringFeel(
        (value.isFinite ? value : defaults.value).clamp(min, max).toDouble(),
      );

  SegmentedSpringFeel copyWith({double? value}) =>
      SegmentedSpringFeel(value ?? this.value).sanitized();

  @override
  bool operator ==(Object other) =>
      other is SegmentedSpringFeel && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

/// 读取封面动效；旧版本数组和无效/缺失 JSON 字段按场景默认值补全。
CoverMotionSettings readCoverMotionSettings() {
  final listJson =
      _decodeSettingObject(_settingAt(coverMotionListSettingIndex));
  final waterfallJson =
      _decodeSettingObject(_settingAt(coverMotionWaterfallSettingIndex));
  const defaults = CoverMotionSettings.defaults;
  return CoverMotionSettings(
    enabled: _settingAt(coverMotionEnabledSettingIndex) != '0',
    list: CoverMotionStyleSettings.fromJson(
      listJson,
      fallback: defaults.list,
    ),
    waterfall: CoverMotionStyleSettings.fromJson(
      waterfallJson,
      fallback: defaults.waterfall,
    ),
  );
}

/// 只提交三个动效槽位，避免覆盖并发修改的其它设置。
Future<void> saveCoverMotionSettings(CoverMotionSettings next) =>
    appdata.settingsCommit.commitPatch(
      <int, String>{
        coverMotionEnabledSettingIndex: next.enabled ? '1' : '0',
        coverMotionListSettingIndex: jsonEncode(next.list.sanitized().toJson()),
        coverMotionWaterfallSettingIndex:
            jsonEncode(next.waterfall.sanitized().toJson()),
      },
      reason: 'coverMotion',
    );

Future<void> restoreDefaultCoverMotionSettings() =>
    saveCoverMotionSettings(CoverMotionSettings.defaults);

/// Atomically restores the cover-motion controls shown on the settings page.
Future<void> restoreDefaultCoverMotionPreferences() {
  const defaults = CoverMotionSettings.defaults;
  return appdata.settingsCommit.commitPatch(
    <int, String>{
      coverMotionEnabledSettingIndex: defaults.enabled ? '1' : '0',
      coverMotionListSettingIndex: jsonEncode(defaults.list.toJson()),
      coverMotionWaterfallSettingIndex: jsonEncode(defaults.waterfall.toJson()),
      segmentedSpringFeelSettingIndex:
          _normalizedSpringFeel(SegmentedSpringFeel.defaults.value),
    },
    reason: 'coverMotionDefaults',
  );
}

SegmentedSpringFeel readSegmentedSpringFeel() => SegmentedSpringFeel(
      double.tryParse(_settingAt(segmentedSpringFeelSettingIndex)) ??
          SegmentedSpringFeel.defaults.value,
    ).sanitized();

Future<void> saveSegmentedSpringFeel(SegmentedSpringFeel feel) =>
    appdata.settingsCommit.commitPatch(
      <int, String>{
        segmentedSpringFeelSettingIndex:
            _normalizedSpringFeel(feel.sanitized().value),
      },
      reason: 'segmentedSpring',
    );

String normalizeCoverMotionSlot(Object? raw) {
  final value = raw?.toString() ?? '';
  if (value.trim().isEmpty) return '';
  try {
    return jsonDecode(value) is Map ? value : '{}';
  } catch (_) {
    return '{}';
  }
}

String normalizeCoverMotionEnabled(Object? raw) =>
    raw?.toString() == '0' ? '0' : '1';

String normalizeSegmentedSpringFeel(Object? raw) {
  final parsed = double.tryParse(raw?.toString() ?? '');
  if (parsed == null ||
      !parsed.isFinite ||
      parsed < SegmentedSpringFeel.min ||
      parsed > SegmentedSpringFeel.max) {
    return _normalizedSpringFeel(SegmentedSpringFeel.defaults.value);
  }
  return _normalizedSpringFeel(parsed);
}

String _normalizedSpringFeel(double value) => value == value.roundToDouble()
    ? value.toInt().toString()
    : value.toString();

String _settingAt(int index) =>
    index < appdata.settings.length ? appdata.settings[index] : '';

Object? _decodeSettingObject(String raw) {
  if (raw.trim().isEmpty) return null;
  try {
    final value = jsonDecode(raw);
    return value is Map ? value : null;
  } catch (_) {
    return null;
  }
}

int _intValue(Object? value, int fallback) =>
    value is int ? value : int.tryParse(value?.toString() ?? '') ?? fallback;

double _doubleValue(Object? value, double fallback) {
  if (value is num && value.toDouble().isFinite) return value.toDouble();
  final parsed = double.tryParse(value?.toString() ?? '');
  return parsed != null && parsed.isFinite ? parsed : fallback;
}
