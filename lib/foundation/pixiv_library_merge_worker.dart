/// Pixiv 下载根合并的 worker 边界：实体复制与独立校验。
///
/// 这些函数是“worker 可调用”的纯异步函数：只接收路径与纯模型，不访问
/// 数据库/设置/全局单例，不读源路径以外的应用状态；可由 D 直接 await，
/// 或放进后台 isolate / worker 中执行。进度回调在同一 isolate 内同步调用
/// （跨 isolate 时由调用方用 SendPort 转发），只回传累计字节与当前路径。
///
/// 边界（权责）：
/// - 只负责“源实体 → staging 副本”的复制与复制后的**独立重新扫描校验**
///   （目录逐文件 sha256/目录集合、zip 内部逐条解压 + 整文件字节、单图 sha256）。
/// - **不负责最终发布**（文件独占创建/目录 rename 发布）、目标 DB 登记、
///   封面登记、源清理；这些是 journal 编排（D）的职责。目录最终发布由 D
///   用 `retryWindowsRename` 完成，本文件的复制目标是 staging，不做 rename。
/// - **不删源、不删目标、不自动清理半成品**：失败时显式抛错并保留现场，
///   由 D 按 journal 只处理自己记录的 staging。
/// - 目标路径已存在一律拒绝（不做覆盖）；`copyFileTo` 内核默认会截断写入，
///   所以这里在调用前先确认目标不存在。staging 路径应由 D 在 merge 自己的
///   目录内创建，不把用户最终路径传给本文件。
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/copy_kernel.dart';
import 'package:picakeep/foundation/pixiv_library_merge_content.dart';

/// worker 层显式失败原因码（wire 名与 `MergeReasonCode` 同空间，便于 D 直接记报告）。
abstract final class PixivMergeWorkerReason {
  static const String copyFailed = 'copyFailed';
  static const String stagingVerifyFailed = 'stagingVerifyFailed';
  static const String sourceChanged = 'sourceChanged';
  static const String targetExists = 'targetExists';
  static const String pathInvalid = 'pathInvalid';
}

/// worker 层显式异常（内容扫描失败仍用 [PixivMergeContentException]）。
///
/// 不捕获后静默转为布尔：D 必须拿到稳定 reason 与路径，记录该项失败与 journal。
class PixivMergeWorkerException implements Exception {
  const PixivMergeWorkerException({
    required this.reason,
    required this.message,
    this.path,
    this.cause,
  });

  final String reason;
  final String message;
  final String? path;
  final Object? cause;

  @override
  String toString() {
    final where = path == null ? '' : ' [$path]';
    final why = cause == null ? '' : ' cause=$cause';
    return 'PixivMergeWorkerException($reason): $message$where$why';
  }
}

/// 进度事件的纯数据载体：累计字节、总字节（来自源 manifest 的真实合计）与路径。
///
/// `processedBytes` 只增不减；`totalBytes` 在整次复制中固定；`relativePath`
/// 是目录内当前条目的相对路径（zip/单图/根级事件为 null）。
class MergeEntityProgress {
  const MergeEntityProgress({
    required this.processedBytes,
    required this.totalBytes,
    required this.sourcePath,
    required this.targetPath,
    this.relativePath,
  });

  final int processedBytes;
  final int totalBytes;

  /// 当前正在处理的源路径（根级事件为源实体根）。
  final String sourcePath;

  /// 当前正在写入的目标路径（根级事件为目标实体根）。
  final String targetPath;
  final String? relativePath;
}

typedef MergeEntityProgressCallback = void Function(
    MergeEntityProgress progress);

/// [copyMergeEntity] 成功结果：源/目标两边重新扫描得到的 manifest 全等。
class MergeCopyResult {
  const MergeCopyResult({
    required this.sourcePath,
    required this.targetPath,
    required this.sourceManifest,
    required this.targetManifest,
    required this.copiedBytes,
  });

  final String sourcePath;
  final String targetPath;
  final PixivEntityManifest sourceManifest;
  final PixivEntityManifest targetManifest;
  final int copiedBytes;

  PixivForm get form => sourceManifest.form;
}

/// [verifyMergeEntity] 的结果（不抛异常表示“已校验通过”，false 带原因）。
class MergeVerifyResult {
  const MergeVerifyResult({
    required this.verified,
    this.actualManifest,
    this.reason,
    this.message,
  });

  final bool verified;
  final PixivEntityManifest? actualManifest;

  /// 失败时的稳定 wire 原因（如 `stagingVerifyFailed` / 内容扫描的 reason）。
  final String? reason;
  final String? message;
}

/// 重新扫描 `targetPath` 并校验它是否与 `expected` 完全一致。
///
/// 校验内容：
/// - 形态相同，`manifestsEqual`（canonical digest）与 `sameEntryList` 全等；
/// - zip/单图：整文件字节数 + 整文件 sha256 必须等于 `expected`（zip 复制的是
///   源原件字节，不能只比内部条目哈希；目录形态没有“整文件哈希”）。
///
/// 内容扫描失败（缺失/不可读/zip 损坏等）不抛出，而是返回 `verified=false`
/// 与稳定 reason，便于 D 记录该项失败；真正的程序错误（如 expected 结构非法）
/// 不会被吞。`expected` 若是 zip/单图却缺少整文件 sha256/字节数，按校验失败
/// 处理（不能伪造“整文件已核对”）。
Future<MergeVerifyResult> verifyMergeEntity({
  required String targetPath,
  required PixivEntityManifest expected,
  bool verifyWholeFile = true,
}) async {
  final PixivEntityManifest actual;
  try {
    actual = await buildEntityManifest(targetPath);
  } on PixivMergeContentException catch (error) {
    return MergeVerifyResult(
      verified: false,
      reason: error.reason,
      message: error.message,
    );
  }

  if (actual.form != expected.form) {
    return MergeVerifyResult(
      verified: false,
      actualManifest: actual,
      reason: PixivMergeWorkerReason.stagingVerifyFailed,
      message: '复制后形态不一致：期望 ${expected.form.wire}，实际 ${actual.form.wire}',
    );
  }
  if (!manifestsEqual(expected, actual) || !sameEntryList(expected, actual)) {
    return MergeVerifyResult(
      verified: false,
      actualManifest: actual,
      reason: PixivMergeWorkerReason.stagingVerifyFailed,
      message: '复制后的 manifest 与源期望不一致',
    );
  }
  if (verifyWholeFile && expected.form != PixivForm.directory) {
    final expectedSha = expected.wholeFileSha256;
    final expectedBytes = expected.wholeFileBytes;
    if (expectedSha == null ||
        expectedSha.isEmpty ||
        expectedBytes == null ||
        expectedSha != actual.wholeFileSha256 ||
        expectedBytes != actual.wholeFileBytes) {
      return MergeVerifyResult(
        verified: false,
        actualManifest: actual,
        reason: PixivMergeWorkerReason.stagingVerifyFailed,
        message: '复制后的整文件 sha256/字节数与源期望不一致（或期望缺少整文件摘要）',
      );
    }
  }
  return MergeVerifyResult(verified: true, actualManifest: actual);
}

/// 把 `sourcePath`（目录 / zip 单文件 / 单图）复制为 `targetPath` 的 staging 副本，
/// 然后**独立重新扫描** `targetPath` 校验结果。
///
/// - `sourceManifest` 可传预检/计划的源 manifest；传了就会先重新构建并核对
///   源当前内容（以及 zip/单图的整文件 sha256），不一致抛 `sourceChanged`。
///   不传则按当前源构建一条 manifest 再复制（同样满足复制后独立校验）。
/// - 目标必须不存在；`targetPath` 不能位于源目录内（防递归）；目录里的每个
///   相对路径都再过一次安全校验并做 containment 检查。
/// - 目录递归复制普通文件与目录结构（含空目录、隐藏项；不跟随链接）；
///   zip/单图用 [copyFileTo] 复制原文件字节；不重新打包 zip。
/// - 失败显式抛 [PixivMergeWorkerException] 或 [PixivMergeContentException]，
///   保留已写的 staging 现场（D 按 journal 清理/重试），不动源与目标外部对象。
Future<MergeCopyResult> copyMergeEntity({
  required String sourcePath,
  required String targetPath,
  PixivEntityManifest? sourceManifest,
  MergeEntityProgressCallback? onProgress,
}) async {
  final sourceRoot = p.normalize(p.absolute(sourcePath));
  final targetRoot = p.normalize(p.absolute(targetPath));
  if (p.equals(sourceRoot, targetRoot)) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.pathInvalid,
      message: '源与目标不能是同一路径',
      path: targetRoot,
    );
  }
  if (p.isWithin(sourceRoot, targetRoot)) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.pathInvalid,
      message: '目标位于源目录内，拒绝递归复制',
      path: targetRoot,
    );
  }

  // 重新读源（独立于传入的预检摘要）：既确定形态/大小，也发现预检后的变化。
  final currentSource = await buildEntityManifest(sourceRoot);
  if (sourceManifest != null) {
    final same = currentSource.form == sourceManifest.form &&
        manifestsEqual(currentSource, sourceManifest) &&
        sameEntryList(currentSource, sourceManifest);
    final wholeSame = sourceManifest.form == PixivForm.directory ||
        (sourceManifest.wholeFileSha256 != null &&
            sourceManifest.wholeFileSha256 == currentSource.wholeFileSha256 &&
            sourceManifest.wholeFileBytes == currentSource.wholeFileBytes);
    if (!same || !wholeSame) {
      throw PixivMergeWorkerException(
        reason: PixivMergeWorkerReason.sourceChanged,
        message: '源内容相对计划 manifest 已变化，拒绝复制',
        path: sourceRoot,
      );
    }
  }
  final manifest = currentSource;
  final totalBytes = manifest.copyBytes;

  final targetType =
      await FileSystemEntity.type(targetRoot, followLinks: false);
  if (targetType != FileSystemEntityType.notFound) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.targetExists,
      message: '目标路径已存在，拒绝覆盖',
      path: targetRoot,
    );
  }

  var processed = 0;

  void emit({
    required String source,
    required String target,
    String? relativePath,
  }) {
    final callback = onProgress;
    if (callback == null) return;
    callback(MergeEntityProgress(
      processedBytes: processed,
      totalBytes: totalBytes,
      sourcePath: source,
      targetPath: target,
      relativePath: relativePath,
    ));
  }

  emit(source: sourceRoot, target: targetRoot);

  Future<void> copyOneFile({
    required String sourceFile,
    required String targetFile,
    required int knownSize,
    required String relativePath,
  }) async {
    final sourceType =
        await FileSystemEntity.type(sourceFile, followLinks: false);
    if (sourceType != FileSystemEntityType.file) {
      throw PixivMergeWorkerException(
        reason: PixivMergeWorkerReason.sourceChanged,
        message: '源文件不再是普通文件：$relativePath',
        path: sourceFile,
      );
    }
    final destType =
        await FileSystemEntity.type(targetFile, followLinks: false);
    if (destType != FileSystemEntityType.notFound) {
      throw PixivMergeWorkerException(
        reason: PixivMergeWorkerReason.targetExists,
        message: 'staging 目标文件已存在，拒绝覆盖：$relativePath',
        path: targetFile,
      );
    }
    try {
      await Directory(p.dirname(targetFile)).create(recursive: true);
    } on FileSystemException catch (error) {
      throw PixivMergeWorkerException(
        reason: PixivMergeWorkerReason.copyFailed,
        message: '无法创建 staging 目录：${error.message}',
        path: targetFile,
        cause: error,
      );
    }
    final CopyKernelOutcome outcome;
    try {
      outcome = await copyFileTo(
        File(sourceFile),
        targetFile,
        knownSize: knownSize,
        detectSourceGrowth: true,
        fsync: true,
        onBytes: (delta) {
          processed += delta;
          emit(
            source: sourceFile,
            target: targetFile,
            relativePath: relativePath,
          );
        },
      );
    } on FileSystemException catch (error) {
      throw PixivMergeWorkerException(
        reason: PixivMergeWorkerReason.copyFailed,
        message: '复制失败：${error.message}',
        path: sourceFile,
        cause: error,
      );
    }
    if (!outcome.isSuccess) {
      throw PixivMergeWorkerException(
        reason: PixivMergeWorkerReason.copyFailed,
        message: outcome.failureReason ?? '复制内核判定写入不完整',
        path: targetFile,
      );
    }
  }

  try {
    if (manifest.form == PixivForm.directory) {
      try {
        await Directory(targetRoot).create(recursive: true);
      } on FileSystemException catch (error) {
        throw PixivMergeWorkerException(
          reason: PixivMergeWorkerReason.copyFailed,
          message: '无法创建 staging 目录：${error.message}',
          path: targetRoot,
          cause: error,
        );
      }
      // 先建全量目录（含空目录与隐式父目录）；文件条目时再兜底创建父目录。
      for (final entry in manifest.entries) {
        if (!entry.isDirectory) continue;
        final dest = _safeChildPath(targetRoot, entry.path);
        final destType = await FileSystemEntity.type(dest, followLinks: false);
        if (destType == FileSystemEntityType.notFound) {
          try {
            await Directory(dest).create(recursive: true);
          } on FileSystemException catch (error) {
            throw PixivMergeWorkerException(
              reason: PixivMergeWorkerReason.copyFailed,
              message: '无法创建 staging 子目录：${error.message}',
              path: dest,
              cause: error,
            );
          }
        } else if (destType != FileSystemEntityType.directory) {
          throw PixivMergeWorkerException(
            reason: PixivMergeWorkerReason.targetExists,
            message: 'staging 子目录路径被非目录占用',
            path: dest,
          );
        }
      }
      for (final entry in manifest.entries) {
        if (entry.isDirectory) continue;
        final src = _safeChildPath(sourceRoot, entry.path);
        final dest = _safeChildPath(targetRoot, entry.path);
        await copyOneFile(
          sourceFile: src,
          targetFile: dest,
          knownSize: entry.size,
          relativePath: entry.path,
        );
      }
    } else {
      final wholeBytes = manifest.wholeFileBytes;
      if (wholeBytes == null) {
        throw PixivMergeWorkerException(
          reason: PixivMergeWorkerReason.copyFailed,
          message: '文件形态 manifest 缺少整文件字节数',
          path: sourceRoot,
        );
      }
      await copyOneFile(
        sourceFile: sourceRoot,
        targetFile: targetRoot,
        knownSize: wholeBytes,
        relativePath: p.basename(sourceRoot),
      );
    }
  } on PixivMergeContentException {
    rethrow;
  } on PixivMergeWorkerException {
    rethrow;
  } on FileSystemException catch (error) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.copyFailed,
      message: '复制过程中发生文件系统错误：${error.message}',
      path: targetRoot,
      cause: error,
    );
  }

  if (processed != totalBytes) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.copyFailed,
      message: '复制字节数 $processed 与源 manifest 合计 $totalBytes 不一致',
      path: targetRoot,
    );
  }

  final verify = await verifyMergeEntity(
    targetPath: targetRoot,
    expected: manifest,
  );
  if (!verify.verified) {
    throw PixivMergeWorkerException(
      reason: verify.reason ?? PixivMergeWorkerReason.stagingVerifyFailed,
      message: verify.message ?? '复制后的独立校验未通过',
      path: targetRoot,
    );
  }
  final targetManifest = verify.actualManifest;
  if (targetManifest == null) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.stagingVerifyFailed,
      message: '复制后的独立校验未返回目标 manifest',
      path: targetRoot,
    );
  }

  emit(source: sourceRoot, target: targetRoot);
  return MergeCopyResult(
    sourcePath: sourceRoot,
    targetPath: targetRoot,
    sourceManifest: manifest,
    targetManifest: targetManifest,
    copiedBytes: processed,
  );
}

/// 把 manifest 内的相对条目路径安全地接到 root 下（再次校验 + containment）。
String _safeChildPath(String root, String entryPath) {
  if (!isValidPixivManifestEntryPath(entryPath)) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.pathInvalid,
      message: 'manifest 条目路径不安全：$entryPath',
      path: root,
    );
  }
  final candidate = p.normalize(p.joinAll([root, ...entryPath.split('/')]));
  if (p.equals(candidate, root) || !p.isWithin(root, candidate)) {
    throw PixivMergeWorkerException(
      reason: PixivMergeWorkerReason.pathInvalid,
      message: 'manifest 条目路径越出 staging 根：$entryPath',
      path: root,
    );
  }
  return candidate;
}
