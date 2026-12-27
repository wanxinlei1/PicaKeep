/// Pixiv 库合并/残留导出的目录选择入口（计划 126 §5.1/§11.7）。
///
/// 只复用既有平台选择路径：
/// * Android 走 `openInternalDirectoryBrowser`（经 `browseDownloadDirectory`）；
/// * 桌面回退 `FilePicker.platform.getDirectoryPath`；
/// 不新增平台 API，也不把 Android SAF 的 URI 当路径使用。
library;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:picakeep/pages/settings/settings_page.dart'
    show browseDownloadDirectory, DirectoryBrowserPurpose;
import 'package:picakeep/tools/translations.dart';

/// 页面可注入的目录选择函数（测试可替换为固定返回值）。
typedef PixivLibraryMergeDirectoryPick = Future<String?> Function(
  BuildContext context, {
  String? initialPath,
});

Future<String?> _pickFolderFromSystem() async {
  try {
    return await FilePicker.platform.getDirectoryPath();
  } catch (_) {
    return null;
  }
}

/// 选择「已有 Pixiv 库」目标目录（只读选择，不在这里做任何预检/写入）。
Future<String?> pickPixivMergeTargetDirectory(
  BuildContext context, {
  String? initialPath,
}) {
  return browseDownloadDirectory(
    context,
    title: '选择已有 Pixiv 库'.tl,
    purpose: DirectoryBrowserPurpose.readOnlySource,
    initialPath: initialPath,
    fallbackPicker: _pickFolderFromSystem,
  );
}

/// 选择残留导出目的地。真正的「根外 + 可写」校验在服务里做，本方法只选路径。
Future<String?> pickPixivMergeExportDirectory(
  BuildContext context, {
  String? initialPath,
}) {
  return browseDownloadDirectory(
    context,
    title: '选择残留导出目录'.tl,
    purpose: DirectoryBrowserPurpose.downloadDestination,
    initialPath: initialPath,
    fallbackPicker: _pickFolderFromSystem,
  );
}
