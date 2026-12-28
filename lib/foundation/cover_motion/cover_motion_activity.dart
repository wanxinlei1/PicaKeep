import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// 卡片图片层读取的入场状态。
class CoverMotionCardActivity extends InheritedWidget {
  const CoverMotionCardActivity({
    super.key,
    required this.readyAllowed,
    required this.previouslySeen,
    this.presentationScopeKey,
    this.presentationEpoch = 0,
    required super.child,
  });

  final ValueListenable<bool> readyAllowed;
  final bool previouslySeen;
  final Object? presentationScopeKey;

  /// 页面展示周期序号：宿主每切换一次 [presentationScopeKey] 递增。
  /// 图片层在「刷新后重新挂载」时据此识别自己处于新周期（首次进入为 0）。
  final int presentationEpoch;

  static CoverMotionCardActivity? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CoverMotionCardActivity>();

  static CoverMotionCardActivity of(BuildContext context) {
    final activity = maybeOf(context);
    assert(activity != null, 'CoverMotionCardActivity is required above.');
    return activity!;
  }

  @override
  bool updateShouldNotify(CoverMotionCardActivity oldWidget) =>
      readyAllowed != oldWidget.readyAllowed ||
      previouslySeen != oldWidget.previouslySeen ||
      presentationScopeKey != oldWidget.presentationScopeKey ||
      presentationEpoch != oldWidget.presentationEpoch;
}
