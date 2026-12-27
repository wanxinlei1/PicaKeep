// 下载根的 `.nomedia` 护栏（89 §15 T4）。
//
// 用户要求：venera 下载根与本应用下载目录，初次选定确定后都要检查有没有
// `.nomedia`（Android MediaScanner 看到它就跳过整棵子树），没有就放一个。
// 常量复用 `download_directory_migration.dart` 的 [kNoMediaFileName]（同一份
// 约定只留一处定义）。
//
// 只负责「补文件」：不动已有的 `.nomedia`、不建根目录、不加开关 UI；
// 失败返回 false，由调用方决定记 warning（不阻断导入/搬迁）。
//
// 同步版存在的原因：引导页 `_importDownloadDirectory` 在 `testWidgets` 的
// FakeAsync 里跑，`await File.exists()` 这类真实异步 IO 不会完成（测试挂死）。
// 这里只做「check + 写空文件」两次小操作，同步足够；异步版直接包一层。

import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:picakeep/foundation/download_directory_migration.dart'
    show kNoMediaFileName;

/// 同步版：确保 [rootPath] 这个下载根下有 `.nomedia`；返回「最终是否存在」。
///
/// - 空路径 / 目录不存在 → false（不创建目录）；
/// - 已有 `.nomedia` → true（**不动**它，内容/时间戳都不变）；
/// - 没有 → 写空文件 → true；
/// - 写失败（权限等）→ false。
bool ensureNoMediaInRootSync(String rootPath) {
  final root = rootPath.trim();
  if (root.isEmpty) return false;
  try {
    if (!Directory(root).existsSync()) return false;
    final marker = File(p.join(root, kNoMediaFileName));
    if (marker.existsSync()) return true;
    marker.writeAsStringSync('', flush: true);
    return true;
  } catch (_) {
    return false;
  }
}

/// 异步版（非 widget 测试 / 后台流程用）；语义同 [ensureNoMediaInRootSync]。
Future<bool> ensureNoMediaInRoot(String rootPath) async =>
    ensureNoMediaInRootSync(rootPath);
