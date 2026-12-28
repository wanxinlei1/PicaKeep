import 'package:picakeep/foundation/app_update_version.dart';

typedef AppUpdateLoader = Future<AppUpdateRelease> Function();

/// 一次「检查更新」得到的远端版本信息（数据源：GitHub Releases）。
class AppUpdateRelease {
  const AppUpdateRelease({
    required this.version,
    this.notes = '',
    this.sourceName = 'GitHub Releases',
    this.fileName,
    this.downloadUrl,
    this.releaseUrl,
  });

  final AppUpdateVersion version;

  /// 该版本的更新说明，来自 release 的 `body` 并已裁掉尾部的 HTML 下载表。
  final String notes;

  /// 数据源展示名；保留字段是为了测试可注入与将来换源时文案不用改 UI。
  final String sourceName;

  /// 选中资产（Android arm64-v8a APK）的文件名；release 没有该资产时为 null。
  final String? fileName;

  /// 选中资产的公开下载地址；release 没有该资产时为 null。
  ///
  /// 由后续「直接下载」交给系统 DownloadManager，本字段本身不发起下载。
  final Uri? downloadUrl;

  /// 该 release 的网页地址，供无法应用内下载时用浏览器兜底。
  final Uri? releaseUrl;
}

/// 可直接展示给用户的检查更新错误；不携带原始响应、URL 或传输异常。
class AppUpdateException implements Exception {
  const AppUpdateException(this.message);

  final String message;

  @override
  String toString() => message;
}
