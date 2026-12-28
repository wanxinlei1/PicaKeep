/// Pixiv 库合并残留项：只读查看与复制导出（计划 126 §11.7，P-M3）。
///
/// 与合并内核的边界：
/// * 数据来自持久报告 [MergeReport.retainedItems]，报告与 journal 仍由 D/B 负责；
///   本服务不写报告、不登记 roots、不触发扫描、不修改源/目标库。
/// * 所有路径先做词法 containment，再 lstat（`followLinks:false`）逐段核对；
///   任何链接/越界路径都标 `invalidReportPath`，不浏览、不导出。
/// * 导出是**复制**：先在用户选定目录做「真实路径 + 根外」校验与可写检查，
///   通过后才创建唯一会话目录；文件一律独占创建，失败不覆盖、不删源。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';

typedef PixivLibraryMergeResidueReportsReader = List<MergeStoredReport>
    Function({PixivLibraryMergeOptions? options});
typedef PixivLibraryMergeResidueReportReader = MergeStoredReport Function(
  String mergeId, {
  PixivLibraryMergeOptions? options,
});
typedef PixivMergeResidueWritableProbe = Future<bool> Function(
  String directory,
);

/// 仅测试：在独占创建目标文件之前调用（可用来模拟外部同名文件占用）。
/// 生产为 null；不改变所有权判定与不覆盖语义。
typedef PixivMergeResidueDebugBeforeFileCreate = FutureOr<void> Function(
  String targetPath,
);

/// 目录/文件清单中一项的只读元数据（不跟随链接）。
class PixivMergeResidueFsEntry {
  const PixivMergeResidueFsEntry({
    required this.name,
    required this.path,
    required this.exists,
    required this.accessible,
    required this.isDirectory,
    required this.isLink,
    this.bytes,
    this.error,
  });

  final String name;
  final String path;
  final bool exists;
  final bool accessible;
  final bool isDirectory;
  final bool isLink;
  final int? bytes;
  final String? error;

  Map<String, Object?> toJson() => <String, Object?>{
        'name': name,
        'path': path,
        'exists': exists,
        'accessible': accessible,
        'isDirectory': isDirectory,
        'isLink': isLink,
        'bytes': bytes,
        'error': error,
      };
}

/// 一个保留项的实时只读核对结果。
///
/// [item] 是报告里的快照；`exists/accessible/isDirectory/isLink/bytes` 是
/// 本次调用时 lstat/可读性实测值（不写回报告，不把旧字段当现况）。
class PixivMergeResidueEntry {
  const PixivMergeResidueEntry({
    required this.item,
    required this.path,
    required this.exists,
    required this.accessible,
    required this.isDirectory,
    required this.isLink,
    required this.invalidReportPath,
    this.bytes,
    this.error,
  });

  final MergeRetainedItem item;

  /// 该 side 的保留项路径（规范化）；路径缺失时为 null。
  final String? path;
  final bool exists;
  final bool accessible;
  final bool isDirectory;
  final bool isLink;

  /// 报告路径越界/含链接/根缺失等：不浏览、不导出。
  final bool invalidReportPath;
  final int? bytes;
  final String? error;

  /// 源侧可读实体才可导出；目标侧保留项只读展示。
  bool get exportable =>
      item.side == MergeSide.source &&
      !invalidReportPath &&
      path != null &&
      exists &&
      accessible &&
      !isLink;
}

/// 一次只读目录清单结果。
class PixivMergeResidueListing {
  const PixivMergeResidueListing({
    this.entries = const <PixivMergeResidueFsEntry>[],
    this.truncated = false,
    this.error,
  });

  final List<PixivMergeResidueFsEntry> entries;
  final bool truncated;
  final String? error;
}

/// 导出中单个保留项的结果。
class PixivMergeResidueExportItemResult {
  const PixivMergeResidueExportItemResult({
    required this.retainedKey,
    required this.sourcePath,
    required this.targetPath,
    required this.relativePath,
    required this.success,
    this.title,
    this.error,
    this.bytes,
    this.deduplicated = false,
  });

  final String retainedKey;
  final String? title;
  final String sourcePath;

  /// 该项在导出会话内的目标绝对路径（失败时为尝试路径，可能未创建）。
  final String? targetPath;
  final String? relativePath;
  final bool success;
  final String? error;
  final int? bytes;

  /// 与已计划导出的父目录/同一路径重叠，未重复复制。
  final bool deduplicated;

  Map<String, Object?> toJson() => <String, Object?>{
        'retainedKey': retainedKey,
        'title': title,
        'sourcePath': sourcePath,
        'targetPath': targetPath,
        'relativePath': relativePath,
        'success': success,
        'error': error,
        'bytes': bytes,
        'deduplicated': deduplicated,
      };
}

/// 一次导出（选中/全部）的汇总；判定成功与否看 [success]。
class PixivMergeResidueExportResult {
  const PixivMergeResidueExportResult({
    required this.success,
    this.sessionDirectory,
    this.destination,
    this.manifestPath,
    this.error,
    this.items = const <PixivMergeResidueExportItemResult>[],
  });

  /// 会话目录与导出清单都完成才为 true；单项失败只体现在 [items]。
  final bool success;
  final String? sessionDirectory;
  final String? destination;
  final String? manifestPath;
  final String? error;
  final List<PixivMergeResidueExportItemResult> items;

  int get successCount => items.where((item) => item.success).length;
  int get failureCount => items.where((item) => !item.success).length;
}

/// 导出过程中的单条可预期失败（不会逃出为未处理异常）。
class _ResidueExportFailure implements Exception {
  const _ResidueExportFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class _PathInspection {
  const _PathInspection({
    this.invalid = false,
    this.exists = false,
    this.isLink = false,
    this.isDirectory = false,
    this.bytes,
    this.normalizedPath,
    this.error,
  });

  final bool invalid;
  final bool exists;
  final bool isLink;
  final bool isDirectory;
  final int? bytes;
  final String? normalizedPath;
  final String? error;
}

/// 残留查看/导出的唯一入口；所有操作只读源/目标，除非显式 `export`。
class PixivLibraryMergeResidueService {
  PixivLibraryMergeResidueService({
    this.options,
    PixivLibraryMergeResidueReportsReader? readReports,
    PixivLibraryMergeResidueReportReader? readReport,
    PixivMergeResidueWritableProbe? writableProbe,
    this.debugBeforeFileCreate,
  })  : _readReports = readReports,
        _readReport = readReport,
        _writableProbe = writableProbe;

  /// 生产不传（默认 App.dataPath）；测试传临时 dataPath。
  final PixivLibraryMergeOptions? options;
  final PixivLibraryMergeResidueReportsReader? _readReports;
  final PixivLibraryMergeResidueReportReader? _readReport;
  final PixivMergeResidueWritableProbe? _writableProbe;
  final PixivMergeResidueDebugBeforeFileCreate? debugBeforeFileCreate;

  /// 目录清单单次最多返回的直属项，防止无界内存。
  static const int maxDirectoryEntries = 2000;

  List<MergeStoredReport> readReports() {
    final reader = _readReports;
    if (reader != null) return reader(options: options);
    return readPixivLibraryMergeReports(options: options);
  }

  MergeStoredReport readReport(String mergeId) {
    final reader = _readReport;
    if (reader != null) return reader(mergeId, options: options);
    return readPixivLibraryMergeReport(mergeId, options: options);
  }

  /// 实时核对报告里的每个保留项（保留顺序）。
  Future<List<PixivMergeResidueEntry>> inspectReport(
    MergeReport report,
  ) async {
    final result = <PixivMergeResidueEntry>[];
    for (final item in report.retainedItems) {
      result.add(await inspectRetainedItem(report, item));
    }
    return result;
  }

  /// 实时核对一个保留项；不跟随链接、不越界。
  Future<PixivMergeResidueEntry> inspectRetainedItem(
    MergeReport report,
    MergeRetainedItem item,
  ) async {
    final source = item.side == MergeSide.source;
    final root = source ? report.sourceRoot : report.targetRoot;
    final rawPath = source ? item.sourcePath : item.targetPath;
    final inspected = _inspectPath(rootRaw: root, rawPath: rawPath);
    var accessible = false;
    var error = inspected.error;
    if (inspected.exists &&
        !inspected.invalid &&
        !inspected.isLink &&
        inspected.normalizedPath != null) {
      try {
        if (inspected.isDirectory) {
          await Directory(inspected.normalizedPath!).list(followLinks: false).isEmpty;
        } else {
          final file = await File(inspected.normalizedPath!).open(mode: FileMode.read);
          await file.close();
        }
        accessible = true;
      } catch (e) {
        error ??= '不可读：$e';
      }
    }
    return PixivMergeResidueEntry(
      item: item,
      path: inspected.normalizedPath,
      exists: inspected.exists,
      accessible: accessible,
      isDirectory: inspected.isDirectory,
      isLink: inspected.isLink,
      invalidReportPath: inspected.invalid,
      bytes: inspected.bytes,
      error: error,
    );
  }

  /// 只读列出目录的直属项（不跟随链接；最多 [maxDirectoryEntries] 项）。
  ///
  /// [path] 必须位于报告记录的对应 side 根内；等于根也允许（用于从根浏览）。
  Future<PixivMergeResidueListing> listDirectory({
    required MergeReport report,
    required MergeSide side,
    required String path,
  }) async {
    final root = side == MergeSide.source ? report.sourceRoot : report.targetRoot;
    final inspected = _inspectPath(rootRaw: root, rawPath: path);
    if (inspected.invalid ||
        !inspected.exists ||
        inspected.isLink ||
        !inspected.isDirectory ||
        inspected.normalizedPath == null) {
      return PixivMergeResidueListing(
        error: inspected.error ??
            (!inspected.exists ? '目录不存在' : '所选路径不是可浏览的目录'),
      );
    }
    try {
      final entries = <PixivMergeResidueFsEntry>[];
      var truncated = false;
      await for (final entity in Directory(inspected.normalizedPath!)
          .list(followLinks: false)) {
        if (entries.length >= maxDirectoryEntries) {
          truncated = true;
          break;
        }
        entries.add(await _describeFsEntry(entity.path));
      }
      entries.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return PixivMergeResidueListing(entries: entries, truncated: truncated);
    } catch (e) {
      return PixivMergeResidueListing(error: '读取目录失败：$e');
    }
  }

  /// 把选中（[retainedKeys]，null=全部源侧）保留项复制导出到用户选定目录。
  ///
  /// 校验顺序：真实路径存在/可访问 → 不在源/目标根内（含链接解析后） →
  /// 可写检查 → 创建唯一会话目录 → 独占复制 → 写 `export_manifest.json`。
  /// 任何预览校验失败都在创建会话目录前返回，零导出写入。
  Future<PixivMergeResidueExportResult> export({
    required MergeReport report,
    required String destinationDirectory,
    Set<String>? retainedKeys,
  }) async {
    final destCheck = _validateDestination(report, destinationDirectory);
    if (destCheck.error != null) {
      return PixivMergeResidueExportResult(
        success: false,
        error: destCheck.error,
      );
    }
    final canonicalDest = destCheck.canonical!;
    final probe = _writableProbe;
    var writable = false;
    try {
      writable = probe != null
          ? await probe(canonicalDest)
          : await _defaultWritableProbe(canonicalDest);
    } catch (e) {
      writable = false;
    }
    if (!writable) {
      return PixivMergeResidueExportResult(
        success: false,
        destination: canonicalDest,
        error: '导出目录不可写或没有权限，请另选可写目录：$canonicalDest',
      );
    }

    final items = <MergeRetainedItem>[];
    final seenRetainedKeys = <String>{};
    for (final item in report.retainedItems) {
      if (item.retainedKey.isEmpty || !seenRetainedKeys.add(item.retainedKey)) {
        continue;
      }
      if (retainedKeys == null) {
        // 「导出全部」只取源侧保留项；目标侧从不导出（显式选中时才如实失败）。
        if (item.side != MergeSide.source) continue;
        items.add(item);
      } else if (retainedKeys.contains(item.retainedKey)) {
        items.add(item);
      }
    }
    if (items.isEmpty) {
      return PixivMergeResidueExportResult(
        success: false,
        destination: canonicalDest,
        error: retainedKeys == null ? '没有可导出的保留项' : '没有找到选中的保留项',
      );
    }

    // 显式选择目标侧项时如实失败；全量导出只取源侧。
    final results = <PixivMergeResidueExportItemResult>[];
    final candidates = <({MergeRetainedItem item, PixivMergeResidueEntry live, String relative})>[];
    for (final item in items) {
      final live = await inspectRetainedItem(report, item);
      if (item.side != MergeSide.source) {
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: live.path ?? '',
          targetPath: null,
          relativePath: null,
          success: false,
          error: '目标侧保留项只读展示，不导出',
        ));
        continue;
      }
      final sourcePath = live.path;
      if (live.invalidReportPath) {
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: sourcePath ?? item.sourcePath ?? '',
          targetPath: null,
          relativePath: null,
          success: false,
          error: live.error ?? '保留项路径不在报告记录的源根内（invalidReportPath）',
        ));
        continue;
      }
      if (!live.exportable || sourcePath == null) {
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: sourcePath ?? item.sourcePath ?? '',
          targetPath: null,
          relativePath: null,
          success: false,
          error: live.error ??
              (!live.exists ? '源路径不存在' : '源路径不可读或为链接，不能导出'),
        ));
        continue;
      }
      final relative = _relativeInsideSource(report.sourceRoot, sourcePath);
      if (relative == null) {
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: sourcePath,
          targetPath: null,
          relativePath: null,
          success: false,
          error: '保留项路径无法作为源根内的相对路径导出',
        ));
        continue;
      }
      candidates.add((item: item, live: live, relative: relative));
    }

    // 规范路径排序后去重：父子重叠时只复制一次（短的先复制）。
    candidates.sort((a, b) {
      final byDepth =
          p.split(a.relative).length.compareTo(p.split(b.relative).length);
      if (byDepth != 0) return byDepth;
      return a.relative.compareTo(b.relative);
    });
    final copiedByPath = <String, String>{};
    final copiedDirectories = <String>[];
    final plannedAbsolute = <String>{};

    Directory? session;
    String? sessionError;
    final sessionBase = 'pixiv_merge_residue_${_safeName(report.mergeId)}_'
        '${DateTime.now().toUtc().millisecondsSinceEpoch}';
    for (var attempt = 0; attempt < 100; attempt++) {
      final candidate = Directory(p.join(canonicalDest, '${sessionBase}_$attempt'));
      if (candidate.existsSync()) continue;
      try {
        await candidate.create();
        session = candidate;
        break;
      } catch (e) {
        sessionError = '$e';
        break;
      }
    }
    if (session == null) {
      return PixivMergeResidueExportResult(
        success: false,
        destination: canonicalDest,
        error: '无法在导出目录创建唯一会话目录：${sessionError ?? '候选目录均被占用'}',
      );
    }
    final sessionPath = session.path;

    for (final candidate in candidates) {
      final item = candidate.item;
      final itemRelative = candidate.relative;
      final absolute = p.normalize(p.join(sessionPath, itemRelative));
      if (!p.isWithin(sessionPath, absolute)) {
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: candidate.live.path ?? '',
          targetPath: null,
          relativePath: itemRelative,
          success: false,
          error: '相对路径越出导出会话目录，拒绝导出',
        ));
        continue;
      }
      // 与已导出的目录/文件重叠：不重复复制，保留映射。
      final covered = copiedDirectories.any((dir) => p.isWithin(dir, absolute));
      final existing = copiedByPath[absolute];
      if (covered || existing != null) {
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: candidate.live.path ?? '',
          targetPath: existing ?? absolute,
          relativePath: itemRelative,
          success: true,
          bytes: candidate.live.bytes,
          deduplicated: true,
        ));
        continue;
      }
      plannedAbsolute.add(absolute);
      final createdFiles = <String>[];
      try {
        if (candidate.live.isDirectory) {
          await _copyDirectory(
            Directory(candidate.live.path!),
            Directory(absolute),
            createdFiles,
          );
          copiedDirectories.add(absolute);
        } else {
          await _copyFileExclusive(
            File(candidate.live.path!),
            File(absolute),
            createdFiles,
          );
        }
        copiedByPath[absolute] = absolute;
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: candidate.live.path ?? '',
          targetPath: absolute,
          relativePath: itemRelative,
          success: true,
          bytes: candidate.live.bytes,
        ));
      } catch (e) {
        // 只清理本次独占创建且已知归属的文件；绝不删源、绝不删外部文件。
        await _cleanupCreatedFiles(createdFiles);
        results.add(PixivMergeResidueExportItemResult(
          retainedKey: item.retainedKey,
          title: item.title,
          sourcePath: candidate.live.path ?? '',
          targetPath: absolute,
          relativePath: itemRelative,
          success: false,
          error: '$e',
        ));
      }
    }

    final manifest = <String, Object?>{
      'schemaVersion': 1,
      'kind': 'pixiv_merge_residue_export',
      'mergeId': report.mergeId,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'mode': retainedKeys == null ? 'all' : 'selected',
      'sourceRoot': report.sourceRoot,
      'targetRoot': report.targetRoot,
      'destination': canonicalDest,
      'destinationCheck': 'passed',
      'writableCheck': 'passed',
      'items': [for (final result in results) result.toJson()],
      'successCount': results.where((result) => result.success).length,
      'failureCount': results.where((result) => !result.success).length,
    };
    final manifestFile = File(p.join(sessionPath, 'export_manifest.json'));
    try {
      await manifestFile.create(exclusive: true);
      await manifestFile.writeAsString(jsonEncode(manifest), flush: true);
    } catch (e) {
      return PixivMergeResidueExportResult(
        success: false,
        sessionDirectory: sessionPath,
        destination: canonicalDest,
        error: '导出清单写入失败：$e',
        items: results,
      );
    }
    return PixivMergeResidueExportResult(
      success: true,
      sessionDirectory: sessionPath,
      destination: canonicalDest,
      manifestPath: manifestFile.path,
      items: results,
    );
  }

  // -------------------------------------------------------------------------
  // 路径安全 / 只读元数据
  // -------------------------------------------------------------------------

  _PathInspection _inspectPath({
    required String rootRaw,
    required String? rawPath,
  }) {
    if (rawPath == null || rawPath.trim().isEmpty) {
      return const _PathInspection(error: '报告未记录该侧路径');
    }
    if (rootRaw.trim().isEmpty) {
      return const _PathInspection(invalid: true, error: '报告缺少记录根路径');
    }
    if (rawPath.contains('\u0000')) {
      return const _PathInspection(invalid: true, error: '报告路径含 NUL（invalidReportPath）');
    }
    String normalizedRoot;
    String normalizedPath;
    try {
      normalizedRoot = p.normalize(p.absolute(rootRaw));
      if (!p.isAbsolute(rawPath)) {
        return const _PathInspection(invalid: true, error: '报告路径不是绝对路径（invalidReportPath）');
      }
      normalizedPath = p.normalize(p.absolute(rawPath));
    } catch (e) {
      return _PathInspection(invalid: true, error: '报告路径无法规范化：$e');
    }
    if (!_sameOrInside(normalizedPath, normalizedRoot)) {
      return _PathInspection(
        invalid: true,
        normalizedPath: normalizedPath,
        error: '报告路径不在该侧记录根内（invalidReportPath）：$normalizedPath',
      );
    }
    String canonicalRoot;
    try {
      canonicalRoot = p.normalize(File(normalizedRoot).resolveSymbolicLinksSync());
    } catch (e) {
      return _PathInspection(
        invalid: true,
        normalizedPath: normalizedPath,
        error: '报告记录的根不可访问：$e',
      );
    }
    final relative = p.relative(normalizedPath, from: normalizedRoot);
    var cursor = normalizedRoot;
    var exists = false;
    var isDirectory = false;
    int? bytes;
    if (relative == '.') {
      exists = true;
      isDirectory = true;
    } else {
      final segments = p.split(relative);
      for (var i = 0; i < segments.length; i++) {
        cursor = p.join(cursor, segments[i]);
        final type = FileSystemEntity.typeSync(cursor, followLinks: false);
        if (type == FileSystemEntityType.notFound) {
          exists = false;
          break;
        }
        if (type == FileSystemEntityType.link) {
          return _PathInspection(
            invalid: true,
            exists: true,
            isLink: true,
            normalizedPath: normalizedPath,
            error: '路径包含链接，不跟随（invalidReportPath）',
          );
        }
        if (i < segments.length - 1 && type != FileSystemEntityType.directory) {
          return _PathInspection(
            normalizedPath: normalizedPath,
            error: '路径的父级不是目录',
          );
        }
        if (i == segments.length - 1) {
          if (type == FileSystemEntityType.directory) {
            isDirectory = true;
            exists = true;
          } else if (type == FileSystemEntityType.file) {
            exists = true;
            try {
              bytes = FileStat.statSync(cursor).size;
            } catch (_) {}
          } else {
            return _PathInspection(
              normalizedPath: cursor,
              error: '不支持的文件类型',
            );
          }
        }
      }
    }
    if (exists) {
      try {
        final real = p.normalize(File(cursor).resolveSymbolicLinksSync());
        if (!_sameOrInside(real, canonicalRoot)) {
          return _PathInspection(
            invalid: true,
            exists: true,
            isDirectory: isDirectory,
            normalizedPath: cursor,
            error: '真实路径超出报告记录的根（invalidReportPath）：$real',
          );
        }
      } catch (e) {
        return _PathInspection(
          invalid: true,
          exists: true,
          isDirectory: isDirectory,
          normalizedPath: cursor,
          error: '无法解析真实路径：$e',
        );
      }
    }
    return _PathInspection(
      exists: exists,
      isDirectory: isDirectory,
      bytes: bytes,
      normalizedPath: normalizedPath,
      error: exists ? null : '路径不存在',
    );
  }

  Future<PixivMergeResidueFsEntry> _describeFsEntry(String path) async {
    final name = p.basename(path);
    var type = FileSystemEntityType.notFound;
    try {
      type = FileSystemEntity.typeSync(path, followLinks: false);
    } catch (e) {
      return PixivMergeResidueFsEntry(
        name: name,
        path: path,
        exists: false,
        accessible: false,
        isDirectory: false,
        isLink: false,
        error: '读取类型失败：$e',
      );
    }
    if (type == FileSystemEntityType.link) {
      return PixivMergeResidueFsEntry(
        name: name,
        path: path,
        exists: true,
        accessible: false,
        isDirectory: false,
        isLink: true,
        error: '链接，不跟随',
      );
    }
    if (type == FileSystemEntityType.notFound) {
      return PixivMergeResidueFsEntry(
        name: name,
        path: path,
        exists: false,
        accessible: false,
        isDirectory: false,
        isLink: false,
        error: '不存在',
      );
    }
    if (type == FileSystemEntityType.directory) {
      var accessible = true;
      String? error;
      try {
        await Directory(path).list(followLinks: false).isEmpty;
      } catch (e) {
        accessible = false;
        error = '不可读：$e';
      }
      return PixivMergeResidueFsEntry(
        name: name,
        path: path,
        exists: true,
        accessible: accessible,
        isDirectory: true,
        isLink: false,
        error: error,
      );
    }
    if (type == FileSystemEntityType.file) {
      int? bytes;
      var accessible = true;
      String? error;
      try {
        bytes = FileStat.statSync(path).size;
        final file = await File(path).open(mode: FileMode.read);
        await file.close();
      } catch (e) {
        accessible = false;
        error = '不可读：$e';
      }
      return PixivMergeResidueFsEntry(
        name: name,
        path: path,
        exists: true,
        accessible: accessible,
        isDirectory: false,
        isLink: false,
        bytes: bytes,
        error: error,
      );
    }
    return PixivMergeResidueFsEntry(
      name: name,
      path: path,
      exists: true,
      accessible: false,
      isDirectory: false,
      isLink: false,
      error: '不支持的文件类型',
    );
  }

  ({String? canonical, String? error}) _validateDestination(
    MergeReport report,
    String rawDestination,
  ) {
    final raw = rawDestination.trim();
    if (raw.isEmpty) {
      return (canonical: null, error: '未选择导出目录，请另选一个可访问的空目录外的文件夹');
    }
    String normalized;
    try {
      normalized = p.normalize(p.absolute(raw));
    } catch (e) {
      return (canonical: null, error: '导出目录无法规范化：$e');
    }
    FileSystemEntityType type;
    try {
      type = FileSystemEntity.typeSync(normalized);
    } catch (e) {
      return (canonical: null, error: '无法访问导出目录：$e');
    }
    if (type == FileSystemEntityType.notFound) {
      return (canonical: null, error: '导出目录不存在，请先创建并选择一个已存在的可访问目录');
    }
    if (type != FileSystemEntityType.directory) {
      return (canonical: null, error: '所选路径不是文件夹，请另选导出目录');
    }
    String canonical;
    try {
      canonical = p.normalize(File(normalized).resolveSymbolicLinksSync());
    } catch (e) {
      return (canonical: null, error: '无法解析导出目录的真实路径：$e');
    }
    for (final rootRaw in <String>[report.sourceRoot, report.targetRoot]) {
      if (rootRaw.trim().isEmpty) continue;
      final rootNorm = p.normalize(p.absolute(rootRaw));
      if (_sameOrInside(normalized, rootNorm) ||
          _sameOrInside(canonical, rootNorm)) {
        return (
          canonical: null,
          error: '不能在源根或目标库目录内导出（含其子目录）；请另选两个根之外的目录',
        );
      }
      String rootReal;
      try {
        rootReal = p.normalize(File(rootNorm).resolveSymbolicLinksSync());
      } catch (_) {
        rootReal = rootNorm;
      }
      if (_sameOrInside(normalized, rootReal) ||
          _sameOrInside(canonical, rootReal)) {
        return (
          canonical: null,
          error: '不能在源根或目标库目录内导出（含通过链接进入的子目录）；请另选两个根之外的目录',
        );
      }
    }
    return (canonical: canonical, error: null);
  }

  String? _relativeInsideSource(String sourceRootRaw, String sourcePath) {
    try {
      final root = p.normalize(p.absolute(sourceRootRaw));
      final path = p.normalize(p.absolute(sourcePath));
      if (!_sameOrInside(path, root)) return null;
      final relative = p.relative(path, from: root);
      if (relative.isEmpty || relative == '.' || p.isAbsolute(relative)) {
        return null;
      }
      if (relative == '..' || relative.startsWith('..${p.separator}')) {
        return null;
      }
      return relative;
    } catch (_) {
      return null;
    }
  }

  String _safeName(String mergeId) {
    final buffer = StringBuffer();
    for (final rune in mergeId.runes) {
      final char = String.fromCharCode(rune);
      final safe = RegExp(r'[A-Za-z0-9_-]').hasMatch(char);
      buffer.write(safe ? char : '_');
      if (buffer.length >= 40) break;
    }
    final text = buffer.toString();
    return text.isEmpty ? 'merge' : text;
  }

  Future<bool> _defaultWritableProbe(String directory) async {
    final probe = File(p.join(
      directory,
      '.pixiv_merge_export_probe_${DateTime.now().microsecondsSinceEpoch}',
    ));
    try {
      await probe.create(exclusive: true);
      final raf = await probe.open(mode: FileMode.writeOnly);
      await raf.writeString('probe');
      await raf.flush();
      await raf.close();
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        if (probe.existsSync()) await probe.delete();
      } catch (_) {}
    }
  }

  Future<void> _copyFileExclusive(
    File source,
    File target,
    List<String> createdFiles,
  ) async {
    final hook = debugBeforeFileCreate;
    if (hook != null) await hook(target.path);
    await target.parent.create(recursive: true);
    // create(exclusive:true) 是唯一创建承诺：外部同路径存在就失败，不覆盖。
    await target.create(exclusive: true);
    createdFiles.add(target.path);
    final sourceBefore = FileStat.statSync(source.path);
    final raf = await target.open(mode: FileMode.writeOnly);
    try {
      await for (final chunk in source.openRead()) {
        await raf.writeFrom(chunk);
      }
      await raf.flush();
    } finally {
      await raf.close();
    }
    final targetStat = FileStat.statSync(target.path);
    if (targetStat.size != sourceBefore.size) {
      throw const _ResidueExportFailure('读回大小与源文件不一致');
    }
    final sourceHash = await _sha256File(source);
    final targetHash = await _sha256File(target);
    if (sourceHash != targetHash) {
      throw const _ResidueExportFailure('读回 sha256 与源文件不一致');
    }
    try {
      final sourceAfter = FileStat.statSync(source.path);
      if (sourceAfter.size != sourceBefore.size ||
          sourceAfter.modified != sourceBefore.modified) {
        throw const _ResidueExportFailure('复制期间源文件发生变化，已停止该项导出');
      }
    } catch (e) {
      if (e is _ResidueExportFailure) rethrow;
      throw const _ResidueExportFailure('复制后复核源文件状态失败');
    }
  }

  Future<void> _copyDirectory(
    Directory source,
    Directory target,
    List<String> createdFiles,
  ) async {
    final snapshot = await _snapshotDirectory(source);
    await target.create(recursive: true);
    final stack = <(Directory, Directory)>[(source, target)];
    while (stack.isNotEmpty) {
      final (srcDir, outDir) = stack.removeLast();
      final entries = await srcDir.list(followLinks: false).toList();
      for (final entity in entries) {
        final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
        final name = p.basename(entity.path);
        final outPath = p.join(outDir.path, name);
        if (type == FileSystemEntityType.link) {
          throw const _ResidueExportFailure('目录内含链接，不跟随且不导出');
        }
        if (type == FileSystemEntityType.directory) {
          await Directory(outPath).create(recursive: true);
          stack.add((Directory(entity.path), Directory(outPath)));
        } else if (type == FileSystemEntityType.file) {
          await _copyFileExclusive(
            File(entity.path),
            File(outPath),
            createdFiles,
          );
        } else {
          throw const _ResidueExportFailure('目录内含不支持的文件类型');
        }
      }
    }
    // 目录导出后只比较相对路径与字节数快照；不写源、不跟链接。
    final after = await _snapshotDirectory(source);
    if (!_sameSnapshot(snapshot, after)) {
      throw const _ResidueExportFailure('复制期间源目录发生变化，已停止该项导出');
    }
  }

  Future<Map<String, int>> _snapshotDirectory(Directory directory) async {
    final result = <String, int>{};
    final stack = <Directory>[directory];
    while (stack.isNotEmpty) {
      final dir = stack.removeLast();
      await for (final entity in dir.list(followLinks: false)) {
        final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
        final relative = p.relative(entity.path, from: directory.path);
        if (type == FileSystemEntityType.link) {
          throw const _ResidueExportFailure('目录内含链接，不跟随且不导出');
        }
        if (type == FileSystemEntityType.directory) {
          result['$relative${p.separator}'] = -1;
          stack.add(Directory(entity.path));
        } else if (type == FileSystemEntityType.file) {
          result[relative] = FileStat.statSync(entity.path).size;
        } else {
          throw const _ResidueExportFailure('目录内含不支持的文件类型');
        }
      }
    }
    return result;
  }

  bool _sameSnapshot(Map<String, int> a, Map<String, int> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<String> _sha256File(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  Future<void> _cleanupCreatedFiles(List<String> created) async {
    for (final path in created.reversed) {
      try {
        final file = File(path);
        if (file.existsSync()) await file.delete();
      } catch (_) {}
    }
  }

  bool _sameOrInside(String path, String root) =>
      p.equals(path, root) || p.isWithin(root, path);
}
