import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

/// Windows 真退出统一入口的状态守卫。
///
/// `true` 表示「退出请求已投递」：成功路径保持到进程退出，避免窗口尚未销毁时
/// 再次点击产生第三个 `WM_CLOSE`；仅失败或复查发现窗口仍在时复位，允许重试。
bool _quitting = false;

/// `close()` 返回后复查窗口是否仍在的延迟。
///
/// 测试可缩短；生产默认 300 ms。该复查是「非阻塞」的：`quitWindowsApplication`
/// 投递 close 后立即返回，不会把它计入 T3（进程正常退出时该定时器不会执行）。
@visibleForTesting
Duration windowExitRecheckDelay = const Duration(milliseconds: 300);

/// 单次窗口状态查询（`isVisible`）的有界等待，避免平台通道挂起把 `_quitting`
/// 永久卡在 true（复审 SF-17）。
@visibleForTesting
Duration windowExitProbeTimeout = const Duration(milliseconds: 500);

/// 托盘图标销毁的有界等待：best-effort，不参与退出时序（复审 MF-1/SF-14）。
@visibleForTesting
Duration windowExitTrayTimeout = const Duration(milliseconds: 500);

/// Windows 真退出统一入口：先 `setPreventClose(false)` 再 `close()`，走系统默认销毁。
///
/// 不使用 `windowManager.destroy()`：Windows 实现仅 `PostQuitMessage(0)`，HWND
/// 未销毁，是「退出过久」待验证的崩溃路径（00-汇总 §4 A）。本函数只负责投递
/// 退出请求，不执行任何应用级清理；托盘图标销毁是 close 之后的 best-effort。
Future<void> quitWindowsApplication({bool destroyTrayIcon = false}) async {
  if (!Platform.isWindows || _quitting) return;
  _quitting = true;
  try {
    await windowManager.setPreventClose(false);
    await windowManager.close();
  } catch (error, stackTrace) {
    await _restorePreventCloseOnFailure();
    _quitting = false;
    LogManager.addLog(
      LogLevel.error,
      'WindowExit',
      '退出失败: $error\n$stackTrace',
    );
    return;
  }
  // close() 返回不代表窗口已销毁：延迟复查只用于发现静默失败，不阻塞退出调用，
  // 也不参与 T3（进程正常退出时该 timer 不会执行）。
  unawaited(_recheckWindowClosed());
  // 不 await：托盘图标清理是 best-effort（500ms 超时），不参与退出时序，P1-3 独立验收。
  if (destroyTrayIcon) {
    unawaited(_destroyTrayIconBestEffort());
  }
}

/// close 后复查窗口是否仍在；仍在则复位 `_quitting` 允许重试（绝不 fallback 到 destroy）。
Future<void> _recheckWindowClosed() async {
  try {
    await Future<void>.delayed(windowExitRecheckDelay);
    final visible = await windowManager.isVisible().timeout(
          windowExitProbeTimeout,
        );
    if (visible) {
      _quitting = false;
      LogManager.addLog(
        LogLevel.warning,
        'WindowExit',
        'close 返回后窗口仍可见；已复位 _quitting 允许重试（不执行 destroy 兜底）',
      );
    }
  } catch (error, stackTrace) {
    _quitting = false;
    LogManager.addLog(
      LogLevel.warning,
      'WindowExit',
      'close 后窗口状态复查失败；已复位 _quitting: $error\n$stackTrace',
    );
  }
}

/// 退出失败时，仅在窗口仍可见时恢复关窗拦截；查询/恢复失败只记日志。
Future<void> _restorePreventCloseOnFailure() async {
  try {
    final visible = await windowManager.isVisible().timeout(
          windowExitProbeTimeout,
        );
    if (visible) {
      await windowManager.setPreventClose(true);
    }
  } catch (error, stackTrace) {
    LogManager.addLog(
      LogLevel.warning,
      'WindowExit',
      '退出失败后确认窗口状态/恢复关窗拦截失败: $error\n$stackTrace',
    );
  }
}

/// 托盘图标销毁 best-effort：500ms 超时，失败只记日志，不影响退出。
Future<void> _destroyTrayIconBestEffort() async {
  try {
    await trayManager.destroy().timeout(windowExitTrayTimeout);
  } catch (error, stackTrace) {
    LogManager.addLog(
      LogLevel.warning,
      'WindowExit',
      '托盘图标销毁失败/超时: $error\n$stackTrace',
    );
  }
}

/// 测试用：复位退出守卫，隔离用例。
@visibleForTesting
void resetWindowExitStateForTest() => _quitting = false;
