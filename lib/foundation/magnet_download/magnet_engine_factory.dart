/// 磁力引擎的平台工厂：把「按平台选实现」收成一处，避免 83 的任务层直接
/// 依赖 81/82 的平台实现。
///
/// - Android → [AndroidMagnetEngine]（81，libtorrent4j）
/// - Windows → [WindowsMagnetEngine]（82，aria2 sidecar）
/// - 其余平台 → [UnsupportedMagnetEngine]（`isAvailable` 恒 false，UI 走禁用态）
///
/// ## 为什么 Windows 要注入日志写入器
///
/// 82 的引擎刻意**不 import `foundation/log.dart` / `app.dart`**：这两个入口会
/// 经 `base.dart` 把整个应用依赖图（UI / 网络 / 漫画源）拖进引擎的编译图，
/// 让引擎无法被单独单测。因此它在构造处留了 `Aria2LogWriter` 注入点；工厂是
/// 应用层与引擎层的接缝，在这里把 `Log.info` 适配进去，引擎日志就能并入应用
/// 日志文件，而引擎自身仍保持无 Flutter 依赖。
///
/// ## 测试接缝
///
/// [debugMagnetEngineFactory] 优先于平台分派：测试用它回放假引擎，避免依赖
/// 真实平台实现。生产代码不得设置该变量（默认 null）。
library;

import 'package:flutter/foundation.dart';
import 'package:picakeep/foundation/log.dart';

import 'android_magnet_engine.dart';
import 'magnet_engine.dart';
import 'windows_magnet_engine.dart';

/// 测试注入的引擎工厂；非 null 时 [createMagnetEngine] 直接使用它，忽略平台。
@visibleForTesting
MagnetEngine Function()? debugMagnetEngineFactory;

/// 按平台创建磁力引擎。
///
/// [platformOverride] 仅测试用：不传时按 [defaultTargetPlatform] 分派。
MagnetEngine createMagnetEngine(
    {@visibleForTesting TargetPlatform? platformOverride}) {
  final injected = debugMagnetEngineFactory;
  if (injected != null) {
    return injected();
  }
  switch (platformOverride ?? defaultTargetPlatform) {
    case TargetPlatform.android:
      return AndroidMagnetEngine();
    case TargetPlatform.windows:
      return WindowsMagnetEngine(
        // 82 经验层要求：在这里注入基于 Log 的写入器，引擎本身不 import app.dart。
        logWriter: (title, message) => Log.info(title, message),
      );
    default:
      return const UnsupportedMagnetEngine();
  }
}
