import 'package:flutter/material.dart';
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/app.dart' show App;
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';

import 'operation_queue_host.dart';
import 'operation_queue_light_toast.dart';
import 'operation_queue_model.dart';

/// 读设置的页面级宿主适配层（57 计划 E4）。
///
/// 与 [OperationQueueFeedbackHost] 的唯一差别：
/// - 从 `appdata.settings` 读「操作队列通知」四项设置；
/// - 监听 [App.displaySettingsVersion]，设置页改值后已打开的宿主立即按新值重建
///   （不用冷启动）。
///
/// 生产 5 页统一使用本组件；组件测试仍可直接用 [OperationQueueFeedbackHost]
/// 并手写 `notificationSettings`，不依赖 `Appdata`。
class OperationQueueFeedbackHostFromApp extends StatelessWidget {
  const OperationQueueFeedbackHostFromApp({
    super.key,
    required this.controller,
    required this.toastController,
    required this.child,
    this.bottomOffset = 12,
    this.bottomBarHeight = 0,
    this.includeSafeArea = false,
    this.avoidViewInsets = true,
    required this.onTapTask,
  });

  final OperationQueueController controller;
  final OperationQueueToastController toastController;
  final Widget child;
  final double bottomOffset;
  final double bottomBarHeight;
  final bool includeSafeArea;
  final bool avoidViewInsets;
  final ValueChanged<OperationQueueTask> onTapTask;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: App.displaySettingsVersion,
      builder: (context, _, __) {
        final settings = OperationQueueNotificationSettings.fromSettings(
          appdata.settings,
        );
        return OperationQueueFeedbackHost(
          controller: controller,
          toastController: toastController,
          bottomOffset: bottomOffset,
          bottomBarHeight: bottomBarHeight,
          includeSafeArea: includeSafeArea,
          avoidViewInsets: avoidViewInsets,
          notificationSettings: settings,
          onTapTask: onTapTask,
          child: child,
        );
      },
    );
  }
}
