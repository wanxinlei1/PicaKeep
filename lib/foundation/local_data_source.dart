import 'dart:io';

import 'package:path_provider/path_provider.dart';

const managedDataSourceModeCurrentOnly = '0';
const managedDataSourceModeCurrentAndOriginal = '1';
const managedDataSourceModeOriginalOnly = '2';
const managedDataSourceModeSettingIndex = 75;

String _managedDataSourceMode = managedDataSourceModeCurrentOnly;
String? _managedDataRootOverride;

/// 直接写 runtime 指针被协调方拒绝时抛出。
///
/// 这不是“配置非法”，而是“现在不能写”：根/模式切换已经冻结了新操作，调用方必须
/// 改走 `LocalFavoriteGroupService.requestManagedDataRootSwitch`（异步请求入口），
/// 由服务先 settle 旧操作再统一应用指针。冷启动 bootstrap 阶段没有协调者，不会抛。
class ManagedDataSourceWriteBusyException implements Exception {
  const ManagedDataSourceWriteBusyException(this.message);

  final String message;

  @override
  String toString() => 'ManagedDataSourceWriteBusyException: $message';
}

/// 协调方（收藏分组服务）安装的写守卫：返回非 null 表示拒绝原因。
typedef ManagedDataSourceWriteGuard = String? Function(String field);

ManagedDataSourceWriteGuard? _writeGuard;

/// 安装/卸载写守卫。传 null 表示无人协调（冷启动、服务关闭）。
void setManagedDataSourceWriteGuard(ManagedDataSourceWriteGuard? guard) {
  _writeGuard = guard;
}

void _ensureManagedDataSourceWritable(String field) {
  final guard = _writeGuard;
  if (guard == null) return;
  final reason = guard(field);
  if (reason != null) throw ManagedDataSourceWriteBusyException(reason);
}

String normalizeManagedDataSourceMode([String? value]) {
  switch (value) {
    case managedDataSourceModeCurrentAndOriginal:
    case managedDataSourceModeOriginalOnly:
      return value!;
    default:
      return managedDataSourceModeCurrentOnly;
  }
}

void setManagedDataSourceMode(String value) {
  _ensureManagedDataSourceWritable('mode');
  _managedDataSourceMode = normalizeManagedDataSourceMode(value);
}

String get managedDataSourceMode => _managedDataSourceMode;

void setManagedDataRootOverride(String? value) {
  _ensureManagedDataSourceWritable('override');
  final path = value?.trim();
  _managedDataRootOverride = path != null && path.isNotEmpty ? path : null;
}

/// 当前显式设置的受管数据根；`null` 表示未覆写。
String? getManagedDataRootOverride() => _managedDataRootOverride;

Future<String> getCurrentManagedDataRoot() async {
  final override = _managedDataRootOverride?.trim();
  if (override != null && override.isNotEmpty) {
    return Directory(override).absolute.path;
  }
  return (await getApplicationSupportDirectory()).path;
}

Future<String?> getOriginalManagedDataRoot() async {
  if (Platform.isWindows) {
    final appData = Platform.environment['APPDATA']?.trim();
    if (appData != null && appData.isNotEmpty) {
      return '$appData${Platform.pathSeparator}com.github.pacalini${Platform.pathSeparator}pica_comic';
    }
  }

  final home = Platform.environment['HOME']?.trim();
  if (home == null || home.isEmpty) {
    return null;
  }

  if (Platform.isLinux) {
    return '$home/.local/share/com.github.pacalini/pica_comic';
  }
  if (Platform.isMacOS) {
    return '$home/Library/Application Support/com.github.pacalini/pica_comic';
  }
  return null;
}

Future<List<String>> getManagedDataRoots([String? mode]) async {
  final normalized =
      normalizeManagedDataSourceMode(mode ?? _managedDataSourceMode);
  final current = await getCurrentManagedDataRoot();
  final original = await getOriginalManagedDataRoot();

  switch (normalized) {
    case managedDataSourceModeCurrentAndOriginal:
      final roots = <String>[current];
      if (original != null && original.isNotEmpty && original != current) {
        roots.add(original);
      }
      return roots;
    case managedDataSourceModeOriginalOnly:
      if (original != null && original.isNotEmpty) {
        return [original];
      }
      return [current];
    default:
      return [current];
  }
}

String managedDataFilePath(String root, String fileName) {
  return '$root${Platform.pathSeparator}$fileName';
}
