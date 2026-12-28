/// 迁移通知的点击路由（079 P1-3）。
///
/// 目标固定为「设置 → 下载」分区（`SettingsPage(initialPage: 8)`）：该分区顶部
/// 就是 `MigrationTaskPanel`，用户能直接看到进度与「查看」，不新造"迁移页"。
///
/// 门控与重试**逐条照抄** `DownloadNotificationRoutes.tryOpen`
/// （`download_notification_routes.dart`），只换目标页面与路由名 —— 冷启动时
/// 导航器可能未就绪，认证锁可能还没解，这两条路径都已在那里验证过。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/pages/auth_page.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:picakeep/tools/migration_notification_controller.dart';

class MigrationNotificationRoutes {
  MigrationNotificationRoutes._();
  static final instance = MigrationNotificationRoutes._();
  bool _initialized = false;
  Route<void>? _lastRoute;
  Timer? _navigationRetry;

  void initialize() {
    if (_initialized || !App.isAndroid) return;
    _initialized = true;
    MigrationNotificationController.instance.routeVersion.addListener(tryOpen);
    unawaited(MigrationNotificationController.instance.pullRoute());
  }

  void tryOpen() {
    if (!App.isAndroid) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = App.mainNavigatorKey?.currentState;
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      final ready = navigator != null &&
          !AuthPage.lock &&
          !App.isNavigationLocked &&
          (lifecycle == null || lifecycle == AppLifecycleState.resumed);
      // 未就绪但仍有待处理路由：保留 payload，300ms 后重试，**不能 takeRoute**。
      if (!ready &&
          !AuthPage.lock &&
          navigator != null &&
          MigrationNotificationController.instance.hasPendingRoute &&
          (lifecycle == null || lifecycle == AppLifecycleState.resumed)) {
        _navigationRetry?.cancel();
        _navigationRetry = Timer(const Duration(milliseconds: 300), tryOpen);
      }
      final target =
          MigrationNotificationController.instance.takeRoute(ready: ready);
      if (target == null || navigator == null) return;
      _navigationRetry?.cancel();
      _navigationRetry = null;
      const name = 'picakeep.migration.settings';
      // 同一路由已在栈里（isActive：在栈里但不一定在顶）就拉回，避免叠两个设置页。
      if (_lastRoute != null &&
          _lastRoute!.settings.name == name &&
          _lastRoute!.isActive) {
        navigator.popUntil((r) => identical(r, _lastRoute));
        return;
      }
      final route = AppPageRoute<void>(
        settings: const RouteSettings(name: name),
        builder: (_) => const SettingsPage(initialPage: 8),
      );
      _lastRoute = route;
      unawaited(navigator.push<void>(route));
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void foregrounded() {
    initialize();
    unawaited(MigrationNotificationController.instance
        .foregrounded()
        .then((_) => tryOpen()));
  }
}
