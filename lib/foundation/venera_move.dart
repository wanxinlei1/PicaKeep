// venera 暂存目录 → 本应用下载目录的「搬一条」引擎（89 §15.5–§15.7 / §15.10 T5）。
//
// 背景：§15 的导入把 venera 目录登记进 venera 暂存根的 download.db；有线索且
// 归一成功的行已经带**本应用统一下载 id**（见 `venera_unified_identity.dart`）。
// 本文件负责把这些「可归一」的条目真正搬进本应用下载目录：目录 + download 行
// 一起搬（move），使它们与本应用原生下载成为同一套条目。
//
// 一条 = 暂存根下 `<directory>` 目录 + 暂存库那一行（download + 覆盖标记）。
// 未归一（`venera_` 行）不搬，留给匹配队列（89 §15.2 B1）。
//
// ## 单条流程（幂等、可重入）
// 1. 预检：源目录在不在；目标根不存在就建 + 两处根 `.nomedia` 护栏（T4）；
// 2. 撞车（B3）：目标目录已存在 / 本应用库已有同 id（或同目录名）→ 跳过，不动源；
// 3. 搬文件：
//    - 同卷优先整目录 rename（`retryWindowsRename` + 搬前量源 / 搬后量目标复核）；
//    - rename 不可行（跨卷 / 权限等）→ 走 `runFastCopy`（4 worker、按目录分散、
//      单文件双判）复制到**暂存名**（`stagingPathFor`：`.__picakeep_partial__` /
//      `.pk_partial_`，本地库扫描会排除）→ 独立测量校验（相对路径 + 大小）→
//      rename 发布为最终目录 → `syncCopiedDataToDisk`（删源前唯一能发现写回
//      失败的地方，与 `download_directory_migration` 同一次序）；
// 4. 写行：把暂存行原样（同 id/title/subtitle/time/size/json）插进本应用
//    `download.db`（事务内再查一次撞车；用 INSERT，不用 OR REPLACE —— 撞车
//    是 B3 的「跳过」，绝不能覆盖已有下载）；
// 5. 删暂存行：`download` 行 + `venera_import_marks` 行（同一事务）。标记表
//    按统一 id 存；不删的话已下载页会拿它给刚搬来的统一条目挂上「-缺」后缀，
//    匹配同步也会把它当成暂存还在的条目；
// 6. 删源目录（move 的提交点）：失败只记 warning —— 此时目标文件与两处行都
//    已完整，重跑会撞车跳过，不能再回滚把数据删掉；
// 7. 结果。**除第 6 步外任何一步失败都回滚到「源完好、目标无残留、暂存行还在」**。
//
// 取消：`shouldStop` 只在**条目边界**检查（当前条目做完再停，已搬的保留），
// 不往 `runFastCopy` 里传 —— 传进去会半途而废、回滚整条，反而白搬。
//
// 线程：批量入口里 SQLite 只做几十行读写（同步短操作，同 `PixivLibrary` 各
// 调用点）；最重的文件复制由 `runFastCopy` 自带的后台 isolate 执行；文件
// 校验与统计全走异步 IO，不阻塞 UI 事件循环。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/download_directory_migration.dart'
    show
        isMigrationPartialName,
        kDownloadDatabaseFileName,
        stagingPathFor;
import 'package:picakeep/foundation/file_copy_progress.dart'
    show syncCopiedDataToDisk;
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/migration_fast_copy.dart'
    show FastCopyProgress, isFastCopyMetaName, runFastCopy;
import 'package:picakeep/foundation/no_media_guard.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/venera_import_staging.dart'
    show
        VeneraImportStaging,
        ensureVeneraStagingSqliteLibrary,
        veneraStagingPixivMergeBlocked;
import 'package:picakeep/foundation/venera_unified_identity.dart';
import 'package:picakeep/foundation/windows_rename_retry.dart';

/// 单测 seam：引擎在关键步骤前回调 [beforeStep]；测试让它抛错即可在真实临时
/// 目录上造出「该步失败」的现场。步骤名见 [VeneraMoveSteps]；生产永不设置。
typedef VeneraMoveBeforeStep = Future<void> Function(String step, String path);

/// [VeneraMoveHooks.beforeStep] 的步骤名常量（生产代码不读它们，只用于注入）。
abstract final class VeneraMoveSteps {
  static const String beforeRename = 'before-rename';
  static const String afterCopy = 'after-copy';
  static const String afterVerify = 'after-verify';
  static const String beforeWriteRow = 'before-write-row';
  static const String afterWriteRow = 'after-write-row';
  static const String beforeDeleteStagingRow = 'before-delete-staging-row';
  static const String beforeDeleteSource = 'before-delete-source';
}

/// 引擎的测试/诊断钩子（生产不设置）。
class VeneraMoveHooks {
  const VeneraMoveHooks({this.beforeStep});

  final VeneraMoveBeforeStep? beforeStep;

  Future<void> call(String step, String path) async {
    final hook = beforeStep;
    if (hook == null) return;
    await hook(step, path);
  }
}

/// 暂存 `download` 表里一条「可归一」行 + 它在暂存根下的源目录名。
class VeneraMoveEntry {
  const VeneraMoveEntry({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.time,
    required this.directory,
    required this.size,
    required this.json,
  });

  /// 统一 id（本应用原生下载 id 同形）。
  final String id;

  /// 展示名：staging 行的 title（一般就是目录名）。
  final String title;
  final String subtitle;

  /// 原 `time`（毫秒）。
  final int time;

  /// 相对目录名（暂存根下、本应用下载根下的同一段）。
  final String directory;

  /// 目录大小（MB，staging 原值）。
  final double size;

  /// 原样搬运的下载行 json（统一 sourceKey / comicId / tags / author / cover…）。
  final String json;

  /// 展示用名字：title 非空用 title，否则目录名。
  String get name => title.trim().isNotEmpty ? title.trim() : directory;
}

/// 单条结果分类。
enum VeneraMoveEntryStatus { moved, skipped, failed }

/// 单条结果。
class VeneraMoveEntryResult {
  const VeneraMoveEntryResult({
    required this.id,
    required this.name,
    required this.status,
    this.reason = '',
    this.viaRename = false,
    this.files = 0,
    this.bytes = 0,
  });

  final String id;
  final String name;
  final VeneraMoveEntryStatus status;

  /// skipped / failed 的原因；moved 为空串。
  final String reason;

  /// 是否走了整目录 rename 快路径。
  final bool viaRename;

  /// 本条搬走的文件数 / 字节数。
  final int files;
  final int bytes;

  bool get moved => status == VeneraMoveEntryStatus.moved;
  bool get skipped => status == VeneraMoveEntryStatus.skipped;
  bool get failed => status == VeneraMoveEntryStatus.failed;

  @override
  String toString() {
    final suffix = reason.isEmpty ? '' : '（$reason）';
    return '${status.name} $name($id)$suffix';
  }
}

/// 失败明细（便于 UI 列表展示）。
class VeneraMoveFailure {
  const VeneraMoveFailure({
    required this.id,
    required this.name,
    required this.reason,
  });

  final String id;
  final String name;
  final String reason;

  @override
  String toString() => '$name：$reason';
}

/// 批量搬迁结果。
class VeneraMoveResult {
  const VeneraMoveResult({
    required this.entries,
    required this.totalEntries,
    this.stopped = false,
    this.warnings = const <String>[],
    this.remainingIds = const <String>[],
  });

  /// 已处理的条目（按处理顺序）。
  final List<VeneraMoveEntryResult> entries;

  /// 本轮待搬清单总数（`listMovableEntries()` 的长度）。
  final int totalEntries;

  /// 是否因 `shouldStop` 在条目边界提前停止（未处理的条目不在此）。
  final bool stopped;

  /// 汇总告警（`.nomedia` 写失败、撞车汇总、删源清理失败…）。
  final List<String> warnings;

  /// 因提前停止而未处理的条目 id（续跑用）。
  final List<String> remainingIds;

  int get moved => entries.where((e) => e.moved).length;
  int get skipped => entries.where((e) => e.skipped).length;
  int get failed => entries.where((e) => e.failed).length;

  List<String> get movedNames =>
      entries.where((e) => e.moved).map((e) => e.name).toList(growable: false);
  List<String> get skippedNames =>
      entries.where((e) => e.skipped).map((e) => e.name).toList(growable: false);
  List<String> get failedNames =>
      entries.where((e) => e.failed).map((e) => e.name).toList(growable: false);
  List<String> get skippedReasons =>
      entries.where((e) => e.skipped).map((e) => e.reason).toList(growable: false);
  List<String> get failedReasons =>
      entries.where((e) => e.failed).map((e) => e.reason).toList(growable: false);

  List<VeneraMoveFailure> get failures => entries
      .where((e) => e.failed)
      .map((e) => VeneraMoveFailure(id: e.id, name: e.name, reason: e.reason))
      .toList(growable: false);

  /// 失败条目的 id（续跑 pending 用）。
  List<String> get failedIds =>
      entries.where((e) => e.failed).map((e) => e.id).toList(growable: false);

  /// 是否全部成功且没有提前停止（没有 skip 也算？不算：hasSkipped 另看）。
  bool get success => failed == 0 && !stopped;
}

/// 搬迁进度（条目口径 + 当前条目的文件/字节进度）。
///
/// 条目口径（[totalEntries] / [doneEntries] / [movedEntries] / [skippedEntries]
/// / [failedEntries]）与 [VeneraMoveResult] 一致；当前条目内的文件/字节进度
/// 只在 copy 路径有（rename 快路径不产生文件级进度，字段保持 0）。
class VeneraMoveProgress {
  const VeneraMoveProgress({
    required this.totalEntries,
    required this.doneEntries,
    required this.movedEntries,
    required this.skippedEntries,
    required this.failedEntries,
    this.currentEntry = '',
    this.entryIndex = 0,
    this.currentFile = '',
    this.totalFiles = 0,
    this.doneFiles = 0,
    this.totalBytes = 0,
    this.doneBytes = 0,
  });

  /// 待搬条目总数。
  final int totalEntries;

  /// 已处理（moved + skipped + failed）的条目数。
  final int doneEntries;
  final int movedEntries;
  final int skippedEntries;
  final int failedEntries;

  /// 当前正在处理的条目名（`VeneraMoveEntry.name`）。
  final String currentEntry;

  /// 当前条目序号（1-based；0 = 未开始）。
  final int entryIndex;

  /// 当前正在复制的文件（相对条目目录；copy 路径才有，空 = 未知）。
  final String currentFile;

  /// 当前条目的文件总数 / 已完成文件数（copy 路径才有）。
  final int totalFiles;
  final int doneFiles;

  /// 当前条目的总字节 / 已写字节（copy 路径才有）。
  final int totalBytes;
  final int doneBytes;

  bool get isComplete => doneEntries >= totalEntries;

  /// 0..1 的整体完成比例（按条目数）。
  double get fraction {
    if (totalEntries <= 0) return 1;
    final value = doneEntries / totalEntries;
    return value < 0 ? 0 : (value > 1 ? 1 : value);
  }

  /// 当前条目内的完成比例（先按字节，再按文件数；都没有则 0）。
  double get currentEntryFraction {
    if (totalBytes > 0) {
      final value = doneBytes / totalBytes;
      return value < 0 ? 0 : (value > 1 ? 1 : value);
    }
    if (totalFiles > 0) {
      final value = doneFiles / totalFiles;
      return value < 0 ? 0 : (value > 1 ? 1 : value);
    }
    return 0;
  }
}

/// 该 staging download 行是否「可归一、可搬」（89 §15.4 / §15.5）。
///
/// 规则：`id` 不是 `venera_` 开头（T2 写的统一 id 行），或统一 id 与 `id`
/// 相等（理论上不会出现，保留「或」的兜底）。未归一（`venera_` 行）不搬。
bool isMovableVeneraStagingRow({
  required String id,
  required String jsonText,
}) {
  final trimmedId = id.trim();
  if (trimmedId.isEmpty) return false;
  if (!trimmedId.startsWith('venera_')) return true;
  final unified = _unifiedIdFromJson(jsonText);
  return unified != null && unified == trimmedId;
}

/// 目录名是否可作为暂存根 / 下载根下的**单段**作品目录名。
bool isSafeVeneraMoveDirectoryName(String directory) {
  final name = directory;
  if (name.trim().isEmpty) return false;
  if (name == '.' || name == '..') return false;
  if (name.contains('/') || name.contains('\\') || name.contains('\x00')) {
    return false;
  }
  if (p.basename(name) != name || p.dirname(name) != '.') return false;
  if (isMigrationPartialName(name)) return false;
  return true;
}

/// 「搬一条」引擎。
///
/// [stagingRoot]：venera 暂存根（staging `download.db` 所在处）。
/// [targetRoot]：本应用下载根（`settings[22]` 生效值 / 默认下载根）。
///
/// 两个根不能相同、不能互相嵌套（构造时抛 [ArgumentError]）。
class VeneraMoveEngine {
  VeneraMoveEngine({
    required String stagingRoot,
    required String targetRoot,
    VeneraMoveHooks? hooks,
    this.progressIntervalMs = 100,
  })  : stagingRoot = _resolveRoot(stagingRoot, 'venera 暂存根'),
        targetRoot = _resolveRoot(targetRoot, '本应用下载根'),
        _hooks = hooks ?? const VeneraMoveHooks() {
    if (p.equals(this.stagingRoot, this.targetRoot)) {
      throw ArgumentError(
        'venera 暂存根与本应用下载根不能是同一个目录：${this.stagingRoot}',
      );
    }
    if (p.isWithin(this.stagingRoot, this.targetRoot) ||
        p.isWithin(this.targetRoot, this.stagingRoot)) {
      throw ArgumentError('venera 暂存根与本应用下载根不能互相嵌套');
    }
  }

  final String stagingRoot;
  final String targetRoot;

  /// 文件级进度回调的最小间隔（毫秒）；条目边界（开始/结束）总是立即上报。
  final int progressIntervalMs;

  final VeneraMoveHooks _hooks;

  static String _resolveRoot(String value, String label) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) throw ArgumentError('$label 不能为空');
    return p.normalize(p.absolute(trimmed));
  }

  /// 待搬清单：暂存库里「可归一 + 目录名合法 + 源目录存在」的行（按暂存行序）。
  ///
  /// 只读：不建库、不写任何东西。暂存库 / 表不存在时返回空清单（未导入过）。
  Future<List<VeneraMoveEntry>> listMovableEntries() async {
    final rows = await _readStagingRows();
    final entries = <VeneraMoveEntry>[];
    for (final entry in rows) {
      if (!isMovableVeneraStagingRow(id: entry.id, jsonText: entry.json)) {
        continue;
      }
      if (!isSafeVeneraMoveDirectoryName(entry.directory)) continue;
      if (!await Directory(p.join(stagingRoot, entry.directory)).exists()) {
        continue;
      }
      entries.add(entry);
    }
    return entries;
  }

  /// 搬一条（供行内「搬这一条」用）：按 id 在暂存库里找到行再走单条流程。
  ///
  /// 不存在 / 未归一 / 目录非法 / 源目录不存在 → 返回 failed（带原因），不抛。
  Future<VeneraMoveEntryResult> moveById(String id) async {
    final trimmed = id.trim();
    if (trimmed.isEmpty) {
      return const VeneraMoveEntryResult(
        id: '',
        name: '',
        status: VeneraMoveEntryStatus.failed,
        reason: '条目 id 为空',
      );
    }
    if (veneraStagingPixivMergeBlocked(stagingRoot) ||
        veneraStagingPixivMergeBlocked(targetRoot)) {
      return VeneraMoveEntryResult(
        id: trimmed,
        name: trimmed,
        status: VeneraMoveEntryStatus.failed,
        reason: 'Pixiv 库正在合并，暂不能搬迁相关 Venera 暂存条目',
      );
    }
    final List<VeneraMoveEntry> rows;
    try {
      rows = await _readStagingRows(onlyId: trimmed);
    } catch (e) {
      return VeneraMoveEntryResult(
        id: trimmed,
        name: trimmed,
        status: VeneraMoveEntryStatus.failed,
        reason: '读取 venera 暂存库失败：${_describeError(e)}',
      );
    }
    if (rows.isEmpty) {
      return VeneraMoveEntryResult(
        id: trimmed,
        name: trimmed,
        status: VeneraMoveEntryStatus.failed,
        reason: 'venera 暂存库里没有这条下载记录（可能已搬走）',
      );
    }
    final entry = rows.first;
    if (!isMovableVeneraStagingRow(id: entry.id, jsonText: entry.json)) {
      return _failed(entry, '该条目尚未归一，不能搬到本应用下载目录（留给匹配）');
    }
    if (!isSafeVeneraMoveDirectoryName(entry.directory)) {
      return _failed(entry, '暂存记录的目录名非法：${entry.directory}');
    }
    if (!await Directory(p.join(stagingRoot, entry.directory)).exists()) {
      return _failed(entry, '源目录不存在：${entry.directory}');
    }
    return _moveWithDatabases(entry);
  }

  /// 搬一条（已有行对象时直接用；主要是批量与单测入口）。
  Future<VeneraMoveEntryResult> moveEntry(VeneraMoveEntry entry) async {
    if (veneraStagingPixivMergeBlocked(stagingRoot) ||
        veneraStagingPixivMergeBlocked(targetRoot)) {
      return _failed(entry, 'Pixiv 库正在合并，暂不能搬迁相关 Venera 暂存条目');
    }
    if (!isSafeVeneraMoveDirectoryName(entry.directory)) {
      return _failed(entry, '目录名非法：${entry.directory}');
    }
    return _moveWithDatabases(entry);
  }

  /// 批量搬：逐条调用单条流程，条目边界检查 [shouldStop]（当前条目做完再停）。
  ///
  /// [onProgress]：条目开始/结束必发；copy 路径的文件级进度按
  /// [progressIntervalMs]（默认 100ms）节流。回调异常不会影响搬迁。
  Future<VeneraMoveResult> moveAll({
    void Function(VeneraMoveProgress progress)? onProgress,
    bool Function()? shouldStop,
  }) async {
    if (veneraStagingPixivMergeBlocked(stagingRoot) ||
        veneraStagingPixivMergeBlocked(targetRoot)) {
      return const VeneraMoveResult(
        entries: [],
        totalEntries: 0,
        warnings: ['Pixiv 库正在合并，暂不能搬迁相关 Venera 暂存条目'],
      );
    }
    final warnings = <String>[];
    if (!await Directory(stagingRoot).exists()) {
      return const VeneraMoveResult(entries: [], totalEntries: 0);
    }

    final entries = await listMovableEntries();
    final total = entries.length;
    final results = <VeneraMoveEntryResult>[];
    final clock = Stopwatch()..start();
    var lastEmitUs = -1;
    var movedCount = 0;
    var skippedCount = 0;
    var failedCount = 0;

    void emit({
      required int doneEntries,
      required String currentEntry,
      required int entryIndex,
      required bool force,
      String currentFile = '',
      int totalFiles = 0,
      int doneFiles = 0,
      int totalBytes = 0,
      int doneBytes = 0,
    }) {
      final callback = onProgress;
      if (callback == null) return;
      final nowUs = clock.elapsedMicroseconds;
      if (!force &&
          lastEmitUs >= 0 &&
          nowUs - lastEmitUs < progressIntervalMs * 1000) {
        return;
      }
      lastEmitUs = nowUs;
      try {
        callback(VeneraMoveProgress(
          totalEntries: total,
          doneEntries: doneEntries,
          movedEntries: movedCount,
          skippedEntries: skippedCount,
          failedEntries: failedCount,
          currentEntry: currentEntry,
          entryIndex: entryIndex,
          currentFile: currentFile,
          totalFiles: totalFiles,
          doneFiles: doneFiles,
          totalBytes: totalBytes,
          doneBytes: doneBytes,
        ));
      } catch (_) {
        // 进度是旁路信息：回调抛错不能打断搬迁。
      }
    }

    emit(
      doneEntries: 0,
      currentEntry: total > 0 ? entries.first.name : '',
      entryIndex: total > 0 ? 1 : 0,
      force: true,
    );
    if (total == 0) {
      return VeneraMoveResult(
        entries: const <VeneraMoveEntryResult>[],
        totalEntries: 0,
        warnings: List<String>.unmodifiable(warnings),
      );
    }

    try {
      await _prepareRoots(warnings);
    } catch (e) {
      // 目标根建不出来：整批按失败记（不抛，原因一致，UI 能逐条展示）。
      final reason = '准备目标下载根失败：${_describeError(e)}';
      for (final entry in entries) {
        results.add(_failed(entry, reason));
      }
      failedCount = entries.length;
      warnings.add(reason);
      emit(
        doneEntries: total,
        currentEntry: entries.last.name,
        entryIndex: total,
        force: true,
      );
      return VeneraMoveResult(
        entries: List<VeneraMoveEntryResult>.unmodifiable(results),
        totalEntries: total,
        warnings: List<String>.unmodifiable(warnings),
      );
    }

    ensureVeneraStagingSqliteLibrary();
    Database? targetDb;
    Database? stagingDb;
    var stopped = false;
    try {
      final tdb = PixivLibrary.openDownloads(targetRoot);
      targetDb = tdb;
      final sdb = PixivLibrary.openDownloads(stagingRoot);
      stagingDb = sdb;
      for (var i = 0; i < entries.length; i++) {
        if (shouldStop?.call() ?? false) {
          stopped = true;
          break;
        }
        final entry = entries[i];
        emit(
          doneEntries: i,
          currentEntry: entry.name,
          entryIndex: i + 1,
          force: true,
        );
        VeneraMoveEntryResult result;
        try {
          result = await _moveEntry(
            entry,
            targetDb: tdb,
            stagingDb: sdb,
            warnings: warnings,
            onCopyProgress: (FastCopyProgress progress) {
              final inFlight = progress.doneBytes + progress.currentFileBytes;
              final doneBytes = progress.totalBytes <= 0
                  ? 0
                  : (inFlight > progress.totalBytes
                      ? progress.totalBytes
                      : inFlight);
              emit(
                doneEntries: i,
                currentEntry: entry.name,
                entryIndex: i + 1,
                force: false,
                currentFile: progress.currentRel,
                totalFiles: progress.totalFiles,
                doneFiles: progress.doneFiles,
                totalBytes: progress.totalBytes,
                doneBytes: doneBytes,
              );
            },
          );
        } catch (e) {
          result = _failed(entry, '未预期错误：${_describeError(e)}');
        }
        results.add(result);
        switch (result.status) {
          case VeneraMoveEntryStatus.moved:
            movedCount++;
          case VeneraMoveEntryStatus.skipped:
            skippedCount++;
          case VeneraMoveEntryStatus.failed:
            failedCount++;
        }
        emit(
          doneEntries: results.length,
          currentEntry: entry.name,
          entryIndex: i + 1,
          force: true,
        );
      }
    } finally {
      stagingDb?.dispose();
      targetDb?.dispose();
    }

    final skippedNames = results
        .where((r) => r.status == VeneraMoveEntryStatus.skipped)
        .map((r) => r.name)
        .toList(growable: false);
    if (skippedNames.isNotEmpty) {
      warnings.add(
        '已跳过 ${skippedNames.length} 条：本应用下载目录已有同作品或同名目录'
        '（${_previewList(skippedNames)}）',
      );
    }
    final remainingIds = stopped
        ? entries
            .skip(results.length)
            .map((entry) => entry.id)
            .toList(growable: false)
        : const <String>[];
    return VeneraMoveResult(
      entries: List<VeneraMoveEntryResult>.unmodifiable(results),
      totalEntries: total,
      stopped: stopped,
      warnings: List<String>.unmodifiable(warnings),
      remainingIds: remainingIds,
    );
  }

  // ───────────────────────── 单条流程 ─────────────────────────

  Future<VeneraMoveEntryResult> _moveWithDatabases(
    VeneraMoveEntry entry,
  ) async {
    if (veneraStagingPixivMergeBlocked(stagingRoot) ||
        veneraStagingPixivMergeBlocked(targetRoot)) {
      return _failed(entry, 'Pixiv 库正在合并，暂不能搬迁相关 Venera 暂存条目');
    }
    final notes = <String>[];
    try {
      await _prepareRoots(notes);
    } catch (e) {
      return _failed(entry, '准备目标下载根失败：${_describeError(e)}');
    }
    ensureVeneraStagingSqliteLibrary();
    Database? targetDb;
    Database? stagingDb;
    try {
      targetDb = PixivLibrary.openDownloads(targetRoot);
      stagingDb = PixivLibrary.openDownloads(stagingRoot);
      return await _moveEntry(
        entry,
        targetDb: targetDb,
        stagingDb: stagingDb,
        warnings: notes,
      );
    } catch (e) {
      return _failed(entry, '打开下载库失败：${_describeError(e)}');
    } finally {
      stagingDb?.dispose();
      targetDb?.dispose();
    }
  }

  Future<VeneraMoveEntryResult> _moveEntry(
    VeneraMoveEntry entry, {
    required Database targetDb,
    required Database stagingDb,
    required List<String> warnings,
    void Function(FastCopyProgress progress)? onCopyProgress,
  }) async {
    final name = entry.name;
    final directory = entry.directory;
    final sourceDir = p.join(stagingRoot, directory);
    final targetDir = p.join(targetRoot, directory);
    final partialDir = stagingPathFor(targetDir);

    // 1) 预检：源目录 / 撞车（B3：跳过，不动源）。
    if (!isSafeVeneraMoveDirectoryName(directory)) {
      return _failed(entry, '目录名非法：$directory');
    }
    if (!await Directory(sourceDir).exists()) {
      return _failed(entry, '源目录不存在：$sourceDir');
    }
    final collision = await _collisionReason(targetDb, entry);
    if (collision != null) {
      _logSkip(entry, collision);
      return VeneraMoveEntryResult(
        id: entry.id,
        name: name,
        status: VeneraMoveEntryStatus.skipped,
        reason: collision,
      );
    }

    final _TreeSnapshot sourceSnapshot;
    try {
      sourceSnapshot = await _snapshotTree(sourceDir);
    } catch (e) {
      return _failed(entry, '读取源目录失败：${_describeError(e)}');
    }

    // 2) 搬文件：整目录 rename 快路径 → 不可行再走 fast copy。
    var viaRename = false;
    String? renameError;
    try {
      await _hooks.call(VeneraMoveSteps.beforeRename, sourceDir);
      await retryWindowsRename(() => Directory(sourceDir).rename(targetDir));
      viaRename = true;
    } catch (e) {
      renameError = _describeError(e);
      // rename 的返回值只能是提示：若它抛错却实际把源移走了（极端），按已
      // 移动继续复核 —— 否则回退 copy 时会因「源不存在」误判失败。
      if (!await Directory(sourceDir).exists() &&
          await Directory(targetDir).exists()) {
        viaRename = true;
        renameError = null;
      }
    }

    if (viaRename) {
      try {
        final published = await _snapshotTree(targetDir);
        if (!sourceSnapshot.sameContent(published)) {
          throw StateError(
            '整目录重命名后复核不一致（源 ${sourceSnapshot.summary} / '
            '目标 ${published.summary}）',
          );
        }
      } catch (e) {
        // rename 已把源移走、但复核不过：尽量把目录 rename 回源；回不去就
        // 如实报告（数据在目标，不能删）。
        var rollbackNote = '';
        try {
          if (await Directory(targetDir).exists() &&
              !await Directory(sourceDir).exists()) {
            await retryWindowsRename(
              () => Directory(targetDir).rename(sourceDir),
            );
          }
        } catch (e2) {
          rollbackNote = '；回滚重命名失败：${_describeError(e2)}，数据仍在 $targetDir';
        }
        return _failed(
          entry,
          '整目录重命名复核失败：${_describeError(e)}$rollbackNote',
          viaRename: viaRename,
        );
      }
    } else {
      // 2b) copy 路径：复制到暂存名 → 独立校验 → 发布 → 删源前落盘同步。
      await _deleteTree(partialDir);
      if (await FileSystemEntity.type(targetDir, followLinks: false) !=
          FileSystemEntityType.notFound) {
        // 预检之后目标才出现（并发 / 残留）：仍按撞车跳过，源不动。
        await _deleteTree(partialDir);
        _logSkip(entry, '目标目录已存在：$directory');
        return VeneraMoveEntryResult(
          id: entry.id,
          name: name,
          status: VeneraMoveEntryStatus.skipped,
          reason: '目标目录已存在：$directory',
        );
      }
      var targetPublished = false;
      try {
        final copyResult = await runFastCopy(
          sourceRoot: sourceDir,
          targetRoot: partialDir,
          onProgress: onCopyProgress,
        );
        if (!copyResult.isSuccess) {
          final failureText = copyResult.failures.isEmpty
              ? '复制被中断'
              : copyResult.failures.take(3).join('；');
          throw StateError('快速复制未完成：$failureText');
        }
        await _hooks.call(VeneraMoveSteps.afterCopy, partialDir);
        final partialSnapshot = await _snapshotTree(partialDir);
        if (!sourceSnapshot.sameContent(partialSnapshot)) {
          throw StateError(
            '复制后校验不一致（源 ${sourceSnapshot.summary} / '
            '目标 ${partialSnapshot.summary}）',
          );
        }
        await _hooks.call(VeneraMoveSteps.afterVerify, partialDir);
        await retryWindowsRename(() => Directory(partialDir).rename(targetDir));
        targetPublished = true;
        // 删源前把数据推盘：fsync=0 的路径下这是唯一能发现写回错误的地方
        // （与 download_directory_migration 的 cleanup 前同一次序）。
        final synced = await syncCopiedDataToDisk(force: true);
        if (!synced) {
          throw StateError('删源前落盘同步（sync）失败');
        }
      } catch (e) {
        // 回滚：清暂存目录 / 已发布的目标目录（此时源目录完整保留）。
        final partialCleaned = await _deleteTree(partialDir);
        final targetCleaned = targetPublished
            ? await _deleteTree(targetDir)
            : true;
        final cleanupNote = (partialCleaned && targetCleaned)
            ? ''
            : '；未能清理目标残留（$targetDir），请手动删除';
        if (cleanupNote.isNotEmpty) {
          warnings.add('「$name」复制失败后清理目标残留失败：$targetDir');
        }
        final fallbackNote = renameError == null ? '' : '（rename 回退原因：$renameError）';
        return _failed(
          entry,
          '复制失败$fallbackNote：${_describeError(e)}$cleanupNote',
        );
      }
    }

    // 3) 写本应用下载行（先写行、后删暂存行、最后删源）。事务内再查一次撞车。
    try {
      await _hooks.call(VeneraMoveSteps.beforeWriteRow, targetDir);
      final rowCollision = await _insertTargetRow(targetDb, entry);
      if (rowCollision != null) {
        final rollback = await _rollbackPublishedFiles(
          viaRename: viaRename,
          sourceDir: sourceDir,
          targetDir: targetDir,
        );
        _logSkip(entry, rowCollision);
        return VeneraMoveEntryResult(
          id: entry.id,
          name: name,
          status: VeneraMoveEntryStatus.skipped,
          reason: rollback == null ? rowCollision : '$rowCollision（$rollback）',
        );
      }
      await _hooks.call(VeneraMoveSteps.afterWriteRow, targetDir);
    } catch (e) {
      await _deleteTargetRow(targetDb, entry.id);
      final rollback = await _rollbackPublishedFiles(
        viaRename: viaRename,
        sourceDir: sourceDir,
        targetDir: targetDir,
      );
      return _failed(
        entry,
        '写入本应用下载库失败：${_describeError(e)}'
            '${rollback == null ? '' : '；$rollback'}',
        viaRename: viaRename,
      );
    }

    // 4) 删暂存行（download + marks）。失败要回滚目标行与目标文件 —— 暂存行
    //    还在、源目录也还在，可以原样重试。
    try {
      await _hooks.call(VeneraMoveSteps.beforeDeleteStagingRow, sourceDir);
      await _deleteStagingRows(stagingDb, entry.id);
    } catch (e) {
      final rowRolledBack = await _deleteTargetRow(targetDb, entry.id);
      final fileRollback = await _rollbackPublishedFiles(
        viaRename: viaRename,
        sourceDir: sourceDir,
        targetDir: targetDir,
      );
      final notes = <String>[
        if (!rowRolledBack) '回滚目标行失败（${entry.id}）',
        if (fileRollback != null) fileRollback,
      ];
      return _failed(
        entry,
        '删除 venera 暂存记录失败：${_describeError(e)}'
            '${notes.isEmpty ? '' : '；${notes.join('；')}'}',
        viaRename: viaRename,
      );
    }

    // 5) 删源目录（move 的提交点）。rename 路径源已被移走；copy 路径删源。
    //    失败只记 warning：目标文件与两处行都已完整，重跑会撞车跳过；此时再
    //    回滚反而可能丢失唯一完整的那份数据。
    if (await Directory(sourceDir).exists()) {
      try {
        await _hooks.call(VeneraMoveSteps.beforeDeleteSource, sourceDir);
        await Directory(sourceDir).delete(recursive: true);
      } catch (e) {
        final note = '源目录未能完全删除（${_describeError(e)}）：$sourceDir —— '
            '数据已搬到本应用下载目录，请手动清理旧目录';
        warnings.add(note);
        LogManager.addLog(LogLevel.warning, 'VeneraMove', note);
      }
    }

    final via = viaRename ? '整目录重命名' : '快速复制 + 校验';
    LogManager.addLog(
      LogLevel.info,
      'VeneraMove',
      '已搬「$name」→ $targetDir（$via，${sourceSnapshot.fileCount} 个文件 / '
          '${sourceSnapshot.totalBytes} 字节）',
    );
    return VeneraMoveEntryResult(
      id: entry.id,
      name: name,
      status: VeneraMoveEntryStatus.moved,
      viaRename: viaRename,
      files: sourceSnapshot.fileCount,
      bytes: sourceSnapshot.totalBytes,
    );
  }

  // ───────────────────────── 内部步骤 ─────────────────────────

  /// 目标根不存在就建；两处根补 `.nomedia`（写不进只记 warning，不阻断）。
  Future<void> _prepareRoots(List<String> warnings) async {
    final target = Directory(targetRoot);
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    if (!ensureNoMediaInRootSync(targetRoot)) {
      warnings.add('未能写入目标下载根 .nomedia（继续搬迁）：$targetRoot');
    }
    if (await Directory(stagingRoot).exists() &&
        !ensureNoMediaInRootSync(stagingRoot)) {
      warnings.add('未能写入 venera 暂存根 .nomedia（继续搬迁）：$stagingRoot');
    }
  }

  /// 撞车预检（B3）：目标目录已存在 / 本应用库已有同 id 或同目录名行。
  Future<String?> _collisionReason(
    Database targetDb,
    VeneraMoveEntry entry,
  ) async {
    final targetDir = p.join(targetRoot, entry.directory);
    final type = await FileSystemEntity.type(targetDir, followLinks: false);
    if (type != FileSystemEntityType.notFound) {
      return '目标目录已存在：${entry.directory}';
    }
    final dup = targetDb.select(
      'SELECT 1 FROM download WHERE id = ? OR directory = ? LIMIT 1',
      <Object?>[entry.id, entry.directory],
    );
    if (dup.isNotEmpty) return '本应用下载库已有同作品：${entry.id}';
    return null;
  }

  /// 事务内复查撞车并插入下载行。返回 null = 插入成功；非 null = 撞车原因
  /// （未有写入）。异常向上抛（事务已回滚）。
  Future<String?> _insertTargetRow(
    Database db,
    VeneraMoveEntry entry,
  ) async {
    db.execute('BEGIN IMMEDIATE');
    try {
      final dup = db.select(
        'SELECT 1 FROM download WHERE id = ? OR directory = ? LIMIT 1',
        <Object?>[entry.id, entry.directory],
      );
      if (dup.isNotEmpty) {
        db.execute('ROLLBACK');
        return '本应用下载库已有同作品：${entry.id}';
      }
      db.execute(
        'INSERT INTO download(id, title, subtitle, time, directory, size, json) '
        'VALUES(?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          entry.id,
          entry.title,
          entry.subtitle,
          entry.time,
          entry.directory,
          entry.size,
          entry.json,
        ],
      );
      db.execute('COMMIT');
      return null;
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {
        // 事务已不在活动状态；保留原始异常。
      }
      rethrow;
    }
  }

  Future<bool> _deleteTargetRow(Database db, String id) async {
    try {
      db.execute('DELETE FROM download WHERE id = ?', <Object?>[id]);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 删暂存行：`download` + `venera_import_marks`（同一事务；标记表可能不存在）。
  Future<void> _deleteStagingRows(Database db, String id) async {
    final hasMarks = db.select(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
      <Object?>[VeneraImportStaging.marksTable],
    ).isNotEmpty;
    db.execute('BEGIN IMMEDIATE');
    try {
      db.execute('DELETE FROM download WHERE id = ?', <Object?>[id]);
      if (hasMarks) {
        db.execute(
          'DELETE FROM ${VeneraImportStaging.marksTable} WHERE id = ?',
          <Object?>[id],
        );
      }
      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {
        // 同上：保留原始异常。
      }
      rethrow;
    }
  }

  /// 回滚已发布的文件：rename 路径把目标 rename 回源；copy 路径删目标目录。
  /// 返回 null = 成功；非 null = 失败说明（数据仍在目标）。
  Future<String?> _rollbackPublishedFiles({
    required bool viaRename,
    required String sourceDir,
    required String targetDir,
  }) async {
    try {
      if (viaRename) {
        if (await Directory(targetDir).exists() &&
            !await Directory(sourceDir).exists()) {
          await retryWindowsRename(
            () => Directory(targetDir).rename(sourceDir),
          );
        }
        return null;
      }
      if (!await _deleteTree(targetDir)) {
        return '回滚目标目录失败（数据仍在 $targetDir，请手动清理）';
      }
      return null;
    } catch (e) {
      return '回滚目标失败：${_describeError(e)}（数据仍在 $targetDir）';
    }
  }

  Future<bool> _deleteTree(String path) async {
    try {
      final dir = Directory(path);
      if (await dir.exists()) await dir.delete(recursive: true);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<List<VeneraMoveEntry>> _readStagingRows({String? onlyId}) async {
    final dbPath = p.join(stagingRoot, kDownloadDatabaseFileName);
    if (!await File(dbPath).exists()) return const <VeneraMoveEntry>[];
    ensureVeneraStagingSqliteLibrary();
    final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
      final hasDownload = db.select(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'download' "
        'LIMIT 1',
      ).isNotEmpty;
      if (!hasDownload) return const <VeneraMoveEntry>[];
      final rows = onlyId == null
          ? db.select(
              'SELECT id, title, subtitle, time, directory, size, json '
              'FROM download ORDER BY rowid',
            )
          : db.select(
              'SELECT id, title, subtitle, time, directory, size, json '
              'FROM download WHERE id = ? LIMIT 1',
              <Object?>[onlyId],
            );
      return <VeneraMoveEntry>[
        for (final row in rows) _entryFromRow(row),
      ];
    } finally {
      db.dispose();
    }
  }

  VeneraMoveEntry _entryFromRow(Row row) => VeneraMoveEntry(
        id: _asString(row['id']).trim(),
        title: _asString(row['title']),
        subtitle: _asString(row['subtitle']),
        time: _asInt(row['time']),
        directory: _asString(row['directory']),
        size: _asDouble(row['size']),
        json: _asString(row['json']),
      );

  VeneraMoveEntryResult _failed(
    VeneraMoveEntry entry,
    String reason, {
    bool viaRename = false,
  }) {
    LogManager.addLog(
      LogLevel.warning,
      'VeneraMove',
      '搬迁失败「${entry.name}」（${entry.id}）：$reason',
    );
    return VeneraMoveEntryResult(
      id: entry.id,
      name: entry.name,
      status: VeneraMoveEntryStatus.failed,
      reason: reason,
      viaRename: viaRename,
    );
  }

  void _logSkip(VeneraMoveEntry entry, String reason) {
    LogManager.addLog(
      LogLevel.info,
      'VeneraMove',
      '跳过「${entry.name}」（${entry.id}）：$reason',
    );
  }
}

/// 源 / 目标的目录树快照（相对路径 → 文件大小 + 目录集合），用于搬前搬后的
/// 双判校验：文件数、总字节与相对路径集合必须完全一致（比文档要求的「文件数
/// + 总字节一致」再多一层路径比对，防同名错位）。
class _TreeSnapshot {
  _TreeSnapshot({required this.files, required this.directories});

  final Map<String, int> files;
  final Set<String> directories;

  int get fileCount => files.length;

  int get totalBytes =>
      files.values.fold<int>(0, (sum, size) => sum + size);

  bool sameContent(_TreeSnapshot other) {
    if (files.length != other.files.length) return false;
    if (totalBytes != other.totalBytes) return false;
    if (directories.length != other.directories.length) return false;
    for (final entry in files.entries) {
      if (other.files[entry.key] != entry.value) return false;
    }
    for (final dir in directories) {
      if (!other.directories.contains(dir)) return false;
    }
    return true;
  }

  String get summary =>
      '${files.length} 个文件 / ${directories.length} 个目录 / $totalBytes 字节';
}

/// 量一棵目录树（异步 `list` + `length`，不阻塞事件循环）。
///
/// 根级控制文件（`.nomedia` / `download.db*`）按 `runFastCopy` 的
/// `_isRootMetaRel` 同口径排除，否则校验会把被快路径过滤掉的文件当成差异。
/// 链接不支持（与 `runFastCopy._scan` 一致）→ 抛 [FileSystemException]。
Future<_TreeSnapshot> _snapshotTree(String root) async {
  final files = <String, int>{};
  final directories = <String>{};
  await for (final entity
      in Directory(root).list(recursive: true, followLinks: false)) {
    final rel = p.relative(entity.path, from: root);
    if (p.dirname(rel) == '.' && isFastCopyMetaName(p.basename(rel))) {
      continue;
    }
    if (entity is Link) {
      throw FileSystemException('目录内含链接，不能搬到本应用下载目录', entity.path);
    }
    if (entity is Directory) {
      directories.add(rel);
    } else if (entity is File) {
      files[rel] = await entity.length();
    }
  }
  return _TreeSnapshot(files: files, directories: directories);
}

String? _unifiedIdFromJson(String jsonText) {
  try {
    final decoded = jsonDecode(jsonText);
    if (decoded is! Map) return null;
    final sourceKey = decoded['sourceKey']?.toString() ?? '';
    final comicId = decoded['comicId']?.toString() ?? '';
    if (sourceKey.trim().isEmpty || comicId.trim().isEmpty) return null;
    return unifiedDownloadIdFor(sourceKey, comicId);
  } catch (_) {
    return null;
  }
}

String _asString(Object? value) => value?.toString() ?? '';

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('${value ?? ''}') ?? 0;
}

double _asDouble(Object? value) {
  if (value is num) return value.toDouble();
  return double.tryParse('${value ?? ''}') ?? 0;
}

String _describeError(Object error) {
  if (error is FileSystemException) {
    final path = error.path;
    final os = error.osError;
    final detail = os == null ? '' : '${os.message}（errno ${os.errorCode}）';
    final parts = <String>[
      error.message,
      if (path != null && path.isNotEmpty) path,
      if (detail.isNotEmpty) detail,
    ];
    return parts.join('：');
  }
  return error.toString();
}

String _previewList(List<String> values, {int limit = 5}) {
  if (values.length <= limit) return values.join('、');
  return '${values.take(limit).join('、')} 等 ${values.length} 个';
}
