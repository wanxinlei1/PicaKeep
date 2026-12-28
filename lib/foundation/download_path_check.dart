/// 启动时校验下载目录配置（计划 35 §13，对齐原项目 `checkDownloadPath`）。
///
/// 仅 Linux/macOS 生效：配置路径不存在时清空 `settings[22]` 回退默认根；
/// Windows 保持「运行期兜底 + 设置页提示 + 用户主动还原」，不静默改设置；
/// Android 保持现状（scoped storage 下裸 `existsSync` 可能误判）。
library;

import 'dart:io';

import '../base.dart';
import 'app.dart';
import 'download_migration_controller.dart';
import 'log.dart';
import 'migration_task.dart';

/// 判断启动时是否应清空下载目录配置。
///
/// 纯函数，平台与迁移状态由调用方注入，便于测试；生产入口
/// [checkDownloadPathOnStartup] 读取真实运行环境。
bool shouldResetDownloadPathOnStartup({
  required String configuredPath,
  required bool isDesktop,
  required bool isWindows,
  required bool migrationRunning,
  required bool migrationPending,
}) {
  if (!isDesktop || isWindows) return false;
  if (migrationRunning || migrationPending) return false;
  final value = configuredPath.trim();
  if (value.isEmpty) return false;
  return !Directory(value).existsSync();
}

/// 启动时校验下载目录配置：配置路径不存在则清空 [Appdata.settings] 的 22 槽，
/// 让下载根回退到默认位置。
///
/// 只读 `settings[22]` 与迁移状态，不改其它槽；任何失败只记 warning，不阻断
/// 启动。可选参数只用于测试注入平台/迁移状态，生产调用不传、按真实运行环境
/// 判断。
Future<void> checkDownloadPathOnStartup({
  bool? debugIsDesktop,
  bool? debugIsWindows,
  bool? debugMigrationRunning,
}) async {
  try {
    final pending = await DownloadMigrationController.instance.loadPending();
    final shouldReset = shouldResetDownloadPathOnStartup(
      configuredPath: appdata.settings[22],
      isDesktop: debugIsDesktop ?? App.isDesktop,
      isWindows: debugIsWindows ?? Platform.isWindows,
      migrationRunning:
          debugMigrationRunning ?? MigrationTaskController.instance.isRunning,
      migrationPending: pending != null,
    );
    if (!shouldReset) return;
    final old = appdata.settings[22];
    appdata.settings[22] = '';
    await appdata.updateSettings();
    LogManager.addLog(LogLevel.warning, 'IO',
        'Download path not found; reset to default (was: $old)');
  } catch (e, s) {
    // 校验失败不阻断启动，只留 warning。
    LogManager.addLog(
        LogLevel.warning, 'IO', 'Download path check failed: $e\n$s');
  }
}
