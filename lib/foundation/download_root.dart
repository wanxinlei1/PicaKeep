import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 应用默认下载根：`<App 数据目录>/download`。
///
/// 与 `settings[22]` 为空时的运行时落盘位置保持同一来源；下载器、在线下载、
/// 本地库与设置页展示都必须经过这里，避免各自内联一份规则后漂移。
Future<String> defaultDownloadRoot() async {
  final support = await getApplicationSupportDirectory();
  return '${support.path}${Platform.pathSeparator}download';
}

/// 路径是否是 Android POSIX 风格（以 `/` 开头）。
///
/// 只在 Windows 上视为「不可用」：Windows 盘符（`D:/`、`C:\`）和 UNC
/// （`\\server\share`）都不以 `/` 开头；而 `/storage`、`/data` 会被 Dart
/// 解析成当前盘根下的 `\storage\...`，正是 P1 要兜底的情况。
bool isWindowsPosixDownloadPath(String path, {bool? isWindows}) {
  final windows = isWindows ?? Platform.isWindows;
  if (!windows) {
    return false;
  }
  return path.trim().startsWith('/');
}

/// 把 `settings[22]` 的原始值折算成「当前平台真正生效的自定义根」。
///
/// - 空白 → `''`（表示使用默认根）；
/// - Windows 上的 POSIX 路径 → `''`（运行期兜底到默认根，**不改设置**）；
/// - 其它 → 原值（trim 后）。
String effectiveConfiguredDownloadRoot(String configured, {bool? isWindows}) {
  final value = configured.trim();
  if (value.isEmpty) {
    return '';
  }
  if (isWindowsPosixDownloadPath(value, isWindows: isWindows)) {
    return '';
  }
  return value;
}

/// 当前平台实际使用的下载根：生效配置为空时落 [defaultDownloadRoot]。
Future<String> resolvedDownloadRoot({
  required String configured,
  bool? isWindows,
}) async {
  final effective =
      effectiveConfiguredDownloadRoot(configured, isWindows: isWindows);
  return effective.isEmpty ? await defaultDownloadRoot() : effective;
}

/// 设置页「本应用下载目录」tile 的纯显示决策。
///
/// 文案保持原文返回，由 tile 统一 `.tl`；三个平台分支只在这里定义一次：
/// - 非桌面（Android）：空 →「未设置 (应用内)」+ 私有目录说明（语义不变）；
/// - 桌面空值 →「默认位置」+「App 数据目录：<defaultRoot>」；
/// - Windows + POSIX 配置 → 警告并说明实际使用默认位置。
/// - 桌面非空且正常 → 原路径、无副标题。
({String display, String subtitle, bool warning}) resolveDownloadDirTileView({
  required String configuredPath,
  required String defaultRoot,
  required bool isDesktop,
  required bool isWindows,
}) {
  final value = configuredPath.trim();
  if (!isDesktop) {
    if (value.isEmpty) {
      return (
        display: '未设置 (应用内)',
        subtitle: '将使用应用私有目录 (文件管理器不可见)',
        warning: false,
      );
    }
    return (display: value, subtitle: '', warning: false);
  }
  if (value.isEmpty) {
    return (
      display: '默认位置',
      subtitle: 'App 数据目录：$defaultRoot',
      warning: false,
    );
  }
  if (isWindows && isWindowsPosixDownloadPath(value, isWindows: true)) {
    return (
      display: value,
      subtitle: 'Android 路径在 Windows 不可用；实际使用默认位置：$defaultRoot',
      warning: true,
    );
  }
  return (display: value, subtitle: '', warning: false);
}
