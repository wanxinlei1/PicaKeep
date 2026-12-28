// Pixiv 下载根合并：本地阅读历史（history.db）备份、精确重映射与恢复。
//
// 计划 126 §9 / §10.5 / §13.2 F。边界：
// * 本文件只做合并历史阶段；不取 gate 租约、不切根、不登记进程内 alias。
//   调用方（D）必须先 `HistoryWriteBarrier.arm(...)` 并 `acquireMergeWriter()`；
//   成功后由 D 在 cutover 提交成功、journal `cutoverDone` 后调用
//   `HistoryTargetAliasRegistry.instance.registerAll(result.aliasMappings)`，再调用
//   `releaseAfterCutoverAndDrain()`（必须在 `runAsMergeOwner` 外层调用）。
// * 只对有映射的 `local_download::pixiv_folder::<lib>::<folder>::pixiv<id>`
//   target 精确匹配；不按 type、不按前缀猜、不动其它任何行/表。
// * 所有 SQLite 连接为本阶段自持的专用连接：不调用 `HistoryManager` 的公共写
//   入口、不使用它可被 `init()` 重开的句柄、不在 `runAsMergeOwner` 内触发封面
//   同步。备份/提交状态写入 journal 的 `history` 段，供恢复重试复用。
library;

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'history.dart';
import 'local_data_source.dart';
import 'pixiv_library_merge_history_barrier.dart';
import 'pixiv_library_merge_models.dart';
import 'pixiv_library_merge_store.dart';

const _localFolderHistoryPrefix = 'local_download::pixiv_folder::';
const _primaryDbKey = 'primary';
const _secondaryDbKey = 'secondary-1';

/// `HistoryManager` 使用的主库槽位 / 首个副库槽位命名（计划 §9.3）。
String pixivMergeHistoryDbKeyForIndex(int index) {
  if (index < 0) throw ArgumentError.value(index, 'index', '必须 >= 0');
  return index == 0 ? _primaryDbKey : 'secondary-$index';
}

/// 是否是本地 Pixiv 文件夹历史复合 target。
///
/// 只做形状判定，供输入校验；合并的行筛选仍然是映射全串精确相等，绝不按前缀
/// 扫库改写。
bool isPixivLocalFolderHistoryTarget(String target) {
  final parts = target.split('::');
  if (parts.length != 5) return false;
  if (parts[0] != 'local_download' || parts[1] != 'pixiv_folder') {
    return false;
  }
  if (parts[2].trim().isEmpty || parts[3].trim().isEmpty) return false;
  return parts[4].startsWith('pixiv') && parts[4].length > 5;
}

/// 校验并规范化映射：只允许精确的本地 Pixiv 复合 target；
/// 同一 old 只能有一个 new；old 集合与新 target 集合不得交叉。
///
/// 返回按 oldTarget 唯一化的 `old → new` 表；重复的相同映射忽略。
Map<String, String> validatePixivMergeHistoryMappings(
  Iterable<MergeHistoryMapping> mappings,
) {
  final result = <String, String>{};
  for (final mapping in mappings) {
    final oldTarget = mapping.oldTarget;
    final newTarget = mapping.newTarget;
    if (!isPixivLocalFolderHistoryTarget(oldTarget) ||
        !isPixivLocalFolderHistoryTarget(newTarget)) {
      throw ArgumentError(
        '历史映射必须是本地 Pixiv 复合 target（全串）：$oldTarget → $newTarget',
      );
    }
    if (oldTarget == newTarget) {
      throw ArgumentError('历史映射的旧/新 target 不能相同：$oldTarget');
    }
    final previous = result[oldTarget];
    if (previous != null && previous != newTarget) {
      throw ArgumentError(
        '同一旧 target 被映射到多个新 target：$oldTarget → $previous / $newTarget',
      );
    }
    result[oldTarget] = newTarget;
  }
  final newTargets = result.values.toSet();
  for (final oldTarget in result.keys) {
    if (newTargets.contains(oldTarget)) {
      throw ArgumentError('历史映射的旧 target 同时作为新 target 出现：$oldTarget');
    }
  }
  return result;
}

/// apply 的结构化结果，供 D 的状态机直接判断是否可继续切根。
///
/// `success=false` 时 `report` 仍可用（含已完成的备份/数据库状态/异常）；
/// 调用方不得据此切根、删除 journal 或释放历史写屏障。
class MergeHistoryApplyResult {
  const MergeHistoryApplyResult({
    required this.report,
    required this.success,
    this.error,
    this.failedStage,
    this.appliedGroupCount = 0,
    this.activeBackupPathsByDbKey = const <String, String>{},
  });

  final MergeHistoryReport report;
  final bool success;

  /// 失败时的可读错误（不包含堆栈）。
  final String? error;

  /// 失败时正处于的阶段：backup / plan / primary / secondary / verify / audit 等。
  final String? failedStage;

  /// 本次真正发生合并（有 oldTarget 行）的 newTarget 分组数。
  final int appliedGroupCount;

  /// dbKey → 当前有效备份的绝对路径（复用或新建后）。
  final Map<String, String> activeBackupPathsByDbKey;

  /// 切根提交时**必须**登记到 `HistoryTargetAliasRegistry` 的 old→new 表。
  /// 本函数不自行登记；D 在 cutover 提交成功后、释放写屏障前登记。
  Map<String, String> get aliasMappings => <String, String>{
        for (final mapping in report.aliasMappings)
          mapping.oldTarget: mapping.newTarget,
      };

  /// 语义同 [aliasMappings]。
  Map<String, String> get oldToNewAliases => aliasMappings;
}

/// D 可传的 `@visibleForTesting` 阶段钩子：在关键阶段持久化后调用，抛错即
/// 模拟该点中断（用于恢复/备份复用测试，不改变生产逻辑）。
typedef PixivMergeHistoryStageHook = void Function(String stage);

/// 主入口：备份（或复用有效备份）→按 newTarget 聚合→逐库事务→校验→回写
/// journal 的 `history` 段。
///
/// 前置：调用方必须已处于 `HistoryWriteBarrier.arm(mergeId, ...)` 且
/// `acquireMergeWriter()` 后的 writer 状态；本函数以
/// `runAsMergeOwner(mergeId, ...)` 执行（不可重入公共写入口）。
///
/// [store]：`MergeJournalStore.forDataPath(App.dataPath)`（或调用方同一实例）。
/// [mergeId]：与 barrier 的 writer mergeId、journal.mergeId 一致。
/// [mappings]：仅 move/duplicate 项的 oldTarget→newTarget（精确全串）。
/// [blockedOldTargets]：冲突/未处理等最终不映射的旧复合 target，仅记入报告与
/// 供 barrier 拒绝；不得与 [mappings] 交叉。
/// [dataRoots]：默认 `getManagedDataRoots()`（主=first，副=roots[1]）；测试注入
/// 隔离临时根时传入，生产不要传。
/// [previousReport]：默认为 journal.history / 上一轮报告；用于备份复用判断。
/// [persistToJournal]：为 true（默认）时每一步状态写入 journal.history；要求
/// 存在可读、mergeId 一致的 journal。纯算法/单元测试可设 false 并传
/// [previousReport]。
/// [debugOnStage]：仅测试；阶段完成后调用，抛错模拟中断。
Future<MergeHistoryApplyResult> applyPixivMergeHistory({
  required MergeJournalStore store,
  required String mergeId,
  required Iterable<MergeHistoryMapping> mappings,
  Iterable<String> blockedOldTargets = const <String>[],
  List<String>? dataRoots,
  HistoryWriteBarrier? barrier,
  MergeHistoryReport? previousReport,
  bool persistToJournal = true,
  @visibleForTesting PixivMergeHistoryStageHook? debugOnStage,
}) async {
  final oldToNew = validatePixivMergeHistoryMappings(mappings);
  final blocked = <String>{
    for (final target in blockedOldTargets)
      if (target.isNotEmpty) target,
  };
  if (oldToNew.isEmpty && blocked.isEmpty && mappings.isEmpty) {
    // 没有映射也要走完整流程：备份是“切根前不丢旧数据”的一部分，且恢复时
    // 可能仍需要记录上次备份；不能在这里提前返回。
  }
  for (final target in blocked) {
    if (oldToNew.containsKey(target) || oldToNew.containsValue(target)) {
      throw ArgumentError('blockedOldTargets 与历史映射交叉：$target');
    }
  }
  if (dataRoots != null &&
      dataRoots.where((root) => root.trim().isNotEmpty).isEmpty) {
    throw ArgumentError.value(dataRoots, 'dataRoots', '不能为空');
  }

  // 输入去重 + 确定性排序（同输入不同顺序不应改变结果）。
  final seen = <String>{};
  final records = <MergeHistoryMapping>[];
  for (final mapping in mappings) {
    final key = '${mapping.oldTarget}\u0000${mapping.newTarget}';
    if (seen.add(key)) records.add(mapping);
  }
  records.sort((a, b) {
    final byNew = a.newTarget.compareTo(b.newTarget);
    if (byNew != 0) return byNew;
    return a.oldTarget.compareTo(b.oldTarget);
  });

  final effectiveBarrier = barrier ?? HistoryWriteBarrier.instance;
  return effectiveBarrier.runAsMergeOwner<MergeHistoryApplyResult>(
    mergeId,
    () async {
      final loaded = store.readJournal();
      final journal = loaded.journal;
      if (persistToJournal) {
        if (journal == null) {
          throw StateError('合并 journal 不存在或不可读，无法持久化历史阶段状态');
        }
        if (journal.mergeId != mergeId) {
          throw StateError(
            'journal.mergeId=${journal.mergeId} 与历史阶段 mergeId=$mergeId 不一致',
          );
        }
      }
      final previous = previousReport ??
          (journal != null && journal.mergeId == mergeId
              ? journal.history
              : const MergeHistoryReport());
      final roots = dataRoots != null
          ? dataRoots.where((root) => root.trim().isNotEmpty).toList()
          : await getManagedDataRoots();
      if (roots.isEmpty) {
        throw StateError('受管数据根为空，无法定位 history.db');
      }
      final run = _PixivMergeHistoryRun(
        store: store,
        mergeId: mergeId,
        oldToNew: oldToNew,
        records: records,
        blockedOldTargets: blocked,
        roots: roots.take(2).toList(growable: false),
        previousReport: previous,
        persistToJournal: persistToJournal,
        debugOnStage: debugOnStage,
      );
      return run.run();
    },
  );
}

class _HistoryCandidate {
  const _HistoryCandidate({
    required this.item,
    required this.dbIndex,
    required this.sequence,
  });

  final History item;

  /// 0 = 主库，1 = 副作用副库（主库优先）。
  final int dbIndex;
  final int sequence;
}

class _HistoryGroupPlan {
  const _HistoryGroupPlan({
    required this.newTarget,
    required this.oldTargets,
    required this.orderedCandidates,
    required this.main,
    required this.merged,
  });

  final String newTarget;
  final List<String> oldTargets;
  final List<_HistoryCandidate> orderedCandidates;
  final _HistoryCandidate main;
  final History merged;
}

class _HistoryMergeStop implements Exception {
  const _HistoryMergeStop(this.message);

  final String message;

  @override
  String toString() => message;
}

class _PixivMergeHistoryRun {
  _PixivMergeHistoryRun({
    required this.store,
    required this.mergeId,
    required this.oldToNew,
    required this.records,
    required this.blockedOldTargets,
    required this.roots,
    required this.previousReport,
    required this.persistToJournal,
    required this.debugOnStage,
  }) {
    primaryPath = p.join(roots.first, 'history.db');
    secondaryPath = roots.length > 1 ? p.join(roots[1], 'history.db') : null;
    _oldTargetsByNew = <String, List<String>>{};
    for (final entry in oldToNew.entries) {
      _oldTargetsByNew
          .putIfAbsent(entry.value, () => <String>[])
          .add(entry.key);
    }
    for (final list in _oldTargetsByNew.values) {
      list.sort();
    }
    _allOldTargets = <String>{...oldToNew.keys};
    _allNewTargets = <String>{...oldToNew.values};
    _allMappedTargets = <String>{..._allOldTargets, ..._allNewTargets};
    _backups = List<MergeHistoryBackup>.of(previousReport.backups);
    _activeBackupByDbKey = Map<String, String>.of(
      previousReport.activeBackupByDbKey,
    );
    _dbStates = <String, MergeHistoryDatabaseState>{};
  }

  final MergeJournalStore store;
  final String mergeId;
  final Map<String, String> oldToNew;
  final List<MergeHistoryMapping> records;
  final Set<String> blockedOldTargets;
  final List<String> roots;
  final MergeHistoryReport previousReport;
  final bool persistToJournal;
  final PixivMergeHistoryStageHook? debugOnStage;

  late final String primaryPath;
  late final String? secondaryPath;
  late final Set<String> _allOldTargets;
  late final Set<String> _allNewTargets;
  late final Set<String> _allMappedTargets;
  late final Map<String, List<String>> _oldTargetsByNew;

  late bool _primaryExistedAtStart;
  late bool _secondaryExistedAtStart;

  Database? _primary;
  Database? _secondary;

  late final List<MergeHistoryBackup> _backups;
  late final Map<String, String> _activeBackupByDbKey;
  late final Map<String, MergeHistoryDatabaseState> _dbStates;
  final List<_HistoryGroupPlan> _appliedGroups = <_HistoryGroupPlan>[];
  final Map<String, int> _mainRowSelectionStats = <String, int>{};
  List<MergeUnmappedHistoryTarget> _unmappedOldTargets =
      const <MergeUnmappedHistoryTarget>[];
  final List<String> _anomalies = <String>[];
  MergeImageFavoritesAudit? _imageFavoritesAudit;

  String _stage = 'init';
  String? _failureStage;
  String? _failureMessage;

  Future<MergeHistoryApplyResult> run() async {
    _primaryExistedAtStart = File(primaryPath).existsSync();
    _secondaryExistedAtStart =
        secondaryPath != null && File(secondaryPath!).existsSync();
    _dbStates[_primaryDbKey] = MergeHistoryDatabaseState(
      dbKey: _primaryDbKey,
      dbPath: primaryPath,
      state: 'pending',
    );
    if (secondaryPath != null) {
      _dbStates[_secondaryDbKey] = MergeHistoryDatabaseState(
        dbKey: _secondaryDbKey,
        dbPath: secondaryPath,
        state: _secondaryExistedAtStart ? 'pending' : 'skipped',
        skipped: !_secondaryExistedAtStart,
      );
    }
    try {
      _stage = 'auditBefore';
      _imageFavoritesAudit = _readImageFavoritesAuditFromPaths();
      _stage = 'historyIntended';
      await _persistReport();
      _stage = 'backup';
      await _backupDatabases();
      _stage = 'backupsComplete';
      await _persistReport();
      debugOnStage?.call('backupsComplete');

      _stage = 'plan';
      _openWorkingDatabases();
      _planMerge();

      if (_appliedGroups.isNotEmpty) {
        _stage = 'primary';
        _applyPrimaryTransaction();
        _dbStates[_primaryDbKey] = MergeHistoryDatabaseState(
          dbKey: _primaryDbKey,
          dbPath: primaryPath,
          state: 'applied',
          applied: true,
        );
        await _persistReport();
        debugOnStage?.call('primaryApplied');

        _stage = 'secondary';
        _applySecondaryTransaction();
        await _persistReport();
        debugOnStage?.call('secondaryApplied');

        _stage = 'verify';
        _verifyMerged();
        debugOnStage?.call('verified');
      } else {
        _markNoopStates();
      }

      _stage = 'auditAfter';
      final after = _readImageFavoritesAuditFromOpenDatabases();
      final before = previousReport.imageFavoritesAudit ??
          (_imageFavoritesAudit ?? const MergeImageFavoritesAudit());
      // image_favorites 只做只读审计，从不写它。合并期间可能有其它入口
      // 正常写图片收藏，计数变化只记录异常，不擅自判定合并失败/阻断切根。
      final expectedBefore = _auditBeforeCounts;
      if (after.oldTargetRowCount != expectedBefore.oldCount ||
          after.newTargetRowCount != expectedBefore.newCount) {
        _anomalies.add(
          'image_favorites 只读审计前后计数变化（未修改它）：旧 '
          '$expectedBefore.oldCount→${after.oldTargetRowCount}，新 '
          '$expectedBefore.newCount→${after.newTargetRowCount}',
        );
      }
      _imageFavoritesAudit = after;
      if (before.oldTargetRowCount != after.oldTargetRowCount ||
          before.newTargetRowCount != after.newTargetRowCount) {
        // 正常情况下 previousReport 是上一轮报告：第一次进入时 before 就是
        // 本轮预审计；只有外部改动/旧报告有别的上下文才会不等。
        _anomalies.add(
          'image_favorites 审计与上轮报告计数不同（只读，未修改）：'
          '旧 ${before.oldTargetRowCount}→${after.oldTargetRowCount}，'
          '新 ${before.newTargetRowCount}→${after.newTargetRowCount}',
        );
      }
      _stage = 'completed';
      await _persistReport();
      debugOnStage?.call('completed');
      return _result(success: true);
    } catch (error) {
      final failureStage = _stage;
      final message = error is _HistoryMergeStop ? error.message : '$error';
      _failureStage = failureStage;
      _failureMessage = message;
      if (!_anomalies.contains(message)) _anomalies.add(message);
      _markPendingDatabaseStatesFailed(message);
      try {
        await _persistReport();
      } catch (_) {
        // journal 写失败不能掩盖第一失败原因；结果里的 error 仍保留。
      }
      return _result(success: false);
    } finally {
      _closeWorkingDatabases();
    }
  }

  ({int oldCount, int newCount}) get _auditBeforeCounts =>
      _auditBefore ?? (oldCount: 0, newCount: 0);
  ({int oldCount, int newCount})? _auditBefore;

  void _markPendingDatabaseStatesFailed(String message) {
    final primary = _dbStates[_primaryDbKey];
    if (primary != null && primary.state == 'pending') {
      // 只有尚未成功的预审计/备份阶段需要标 failed；不把已 applied 的库改掉。
      _dbStates[_primaryDbKey] = MergeHistoryDatabaseState(
        dbKey: _primaryDbKey,
        dbPath: primaryPath,
        state: 'failed',
        error: message,
      );
    }
    final secondary = _dbStates[_secondaryDbKey];
    if (secondary != null &&
        !secondary.skipped &&
        secondary.state == 'pending') {
      _dbStates[_secondaryDbKey] = MergeHistoryDatabaseState(
        dbKey: _secondaryDbKey,
        dbPath: secondaryPath,
        state: 'failed',
        error: message,
      );
    }
  }

  MergeHistoryApplyResult _result({required bool success}) {
    return MergeHistoryApplyResult(
      report: _buildReport(),
      success: success,
      error: _failureMessage,
      failedStage: _failureStage,
      appliedGroupCount: _appliedGroups.length,
      activeBackupPathsByDbKey: Map<String, String>.unmodifiable(
        _activeBackupPaths(),
      ),
    );
  }

  Map<String, String> _activeBackupPaths() {
    final dir = store.historyBackupDirFor(mergeId);
    return <String, String>{
      for (final entry in _activeBackupByDbKey.entries)
        if (entry.value.isNotEmpty) entry.key: p.join(dir, entry.value),
    };
  }

  MergeHistoryReport _buildReport() {
    return MergeHistoryReport(
      backups: List<MergeHistoryBackup>.unmodifiable(_backups),
      activeBackupByDbKey:
          Map<String, String>.unmodifiable(_activeBackupByDbKey),
      databaseStates:
          List<MergeHistoryDatabaseState>.unmodifiable(_dbStates.values),
      mappings: List<MergeHistoryMapping>.unmodifiable(records),
      aliasMappings: List<MergeHistoryMapping>.unmodifiable(records),
      mappingCount: records.length,
      mainRowSelectionStats:
          Map<String, int>.unmodifiable(_mainRowSelectionStats),
      unmappedOldTargets:
          List<MergeUnmappedHistoryTarget>.unmodifiable(_unmappedOldTargets),
      anomalies: List<String>.unmodifiable(_anomalies),
      imageFavoritesAudit: _imageFavoritesAudit,
      barrierReleased: false,
      extra: <String, Object?>{
        'stage': _stage,
        if (_failureStage != null) 'failedStage': _failureStage,
        if (_failureMessage != null) 'error': _failureMessage,
        'plannedAppliedGroupCount': _appliedGroups.length,
        'roots': List<String>.of(roots),
        'primaryPath': primaryPath,
        if (secondaryPath != null) 'secondaryPath': secondaryPath,
        'databaseKeys': <String>[
          _primaryDbKey,
          if (secondaryPath != null) _secondaryDbKey,
        ],
      },
    );
  }

  Future<void> _persistReport() async {
    if (!persistToJournal) return;
    final loaded = store.readJournal();
    final journal = loaded.journal;
    if (journal == null) {
      throw StateError('合并 journal 不存在或不可读，无法持久化历史阶段状态');
    }
    if (journal.mergeId != mergeId) {
      throw StateError(
        'journal.mergeId=${journal.mergeId} 与历史阶段 mergeId=$mergeId 不一致',
      );
    }
    await store.writeJournal(
      journal.copyWith(
        history: _buildReport(),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 只读审计 / 表结构 / 备份
  // ---------------------------------------------------------------------------

  bool _tableExists(Database db, String name) {
    final rows = db.select(
      "SELECT 1 AS ok FROM sqlite_master WHERE type='table' AND name=? LIMIT 1",
      <Object?>[name],
    );
    return rows.isNotEmpty;
  }

  String _schemaSignature(Database db) {
    final rows = db.select(
      "SELECT type, name, sql FROM sqlite_master "
      "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
    );
    final buffer = StringBuffer();
    for (final row in rows) {
      buffer
        ..write(row['type'])
        ..write('|')
        ..write(row['name'])
        ..write('|')
        ..write(row['sql'])
        ..write('\n');
    }
    return buffer.toString();
  }

  MergeImageFavoritesAudit _readImageFavoritesAuditFromPaths() {
    final oldCount = _countImageFavoriteRowsFromPath(
      primaryPath,
      _primaryExistedAtStart,
      _allOldTargets,
    );
    final newCount = _countImageFavoriteRowsFromPath(
      primaryPath,
      _primaryExistedAtStart,
      _allNewTargets,
    );
    var totalOld = oldCount;
    var totalNew = newCount;
    if (secondaryPath != null) {
      totalOld += _countImageFavoriteRowsFromPath(
        secondaryPath!,
        _secondaryExistedAtStart,
        _allOldTargets,
      );
      totalNew += _countImageFavoriteRowsFromPath(
        secondaryPath!,
        _secondaryExistedAtStart,
        _allNewTargets,
      );
    }
    _auditBefore = (oldCount: totalOld, newCount: totalNew);
    return _auditFromCounts(totalOld, totalNew);
  }

  MergeImageFavoritesAudit _readImageFavoritesAuditFromOpenDatabases() {
    var oldCount = 0;
    var newCount = 0;
    for (final db in <Database?>[_primary, _secondary]) {
      if (db == null) continue;
      oldCount += _countImageFavoriteRows(db, _allOldTargets);
      newCount += _countImageFavoriteRows(db, _allNewTargets);
    }
    return _auditFromCounts(oldCount, newCount);
  }

  MergeImageFavoritesAudit _auditFromCounts(int oldCount, int newCount) {
    final total = oldCount + newCount;
    return MergeImageFavoritesAudit(
      oldTargetRowCount: oldCount,
      newTargetRowCount: newCount,
      conclusion: total == 0
          ? 'no_local_composite_target_reference'
          : 'local_composite_target_reference_found_read_only',
      anomalies: const <String>[],
    );
  }

  int _countImageFavoriteRowsFromPath(
    String path,
    bool existedAtStart,
    Set<String> ids,
  ) {
    if (!existedAtStart || ids.isEmpty) return 0;
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      return _countImageFavoriteRows(db, ids);
    } finally {
      db.dispose();
    }
  }

  int _countImageFavoriteRows(Database db, Set<String> ids) {
    if (ids.isEmpty || !_tableExists(db, 'image_favorites')) return 0;
    var count = 0;
    final values = ids.toList(growable: false);
    const chunkSize = 400;
    for (var offset = 0; offset < values.length; offset += chunkSize) {
      final end = offset + chunkSize < values.length
          ? offset + chunkSize
          : values.length;
      final batch = values.sublist(offset, end);
      final placeholders = List<String>.filled(batch.length, '?').join(',');
      final rows = db.select(
        'SELECT count(*) AS n FROM image_favorites WHERE id IN ($placeholders)',
        batch,
      );
      count += (rows.first['n'] as int?) ?? 0;
    }
    return count;
  }

  Future<void> _backupDatabases() async {
    if (_primaryExistedAtStart) {
      await _backupOne(_primaryDbKey, primaryPath);
    }
    if (secondaryPath != null && _secondaryExistedAtStart) {
      await _backupOne(_secondaryDbKey, secondaryPath!);
    }
  }

  String? _safeBackupPath(String backupDir, String fileName) {
    if (fileName.isEmpty || p.basename(fileName) != fileName) return null;
    if (fileName.contains('/') || fileName.contains(r'\')) return null;
    final directory = p.normalize(p.absolute(backupDir));
    final candidate = p.normalize(p.absolute(p.join(directory, fileName)));
    if (!p.isWithin(directory, candidate)) return null;
    return candidate;
  }

  String _sha256FileSync(String path) =>
      sha256.convert(File(path).readAsBytesSync()).toString();

  MergeHistoryBackup? _findReusableBackup(
    String dbKey,
    String backupDir,
    String sourceSchema,
  ) {
    final candidates = _backups
        .where((backup) =>
            backup.dbKey == dbKey &&
            backup.backupComplete &&
            backup.fileName.isNotEmpty)
        .toList();
    final active = _activeBackupByDbKey[dbKey];
    candidates.sort((a, b) {
      if (a.fileName == active && b.fileName != active) return -1;
      if (b.fileName == active && a.fileName != active) return 1;
      return b.attempt.compareTo(a.attempt);
    });
    for (final backup in candidates) {
      final path = _safeBackupPath(backupDir, backup.fileName);
      if (path == null) continue;
      try {
        final file = File(path);
        if (!file.existsSync()) continue;
        final size = backup.size;
        final hash = backup.sha256;
        if (size == null || hash == null) continue;
        if (file.lengthSync() != size) continue;
        if (_sha256FileSync(path) != hash) continue;
        final db = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          final integrity = db.select('PRAGMA integrity_check');
          if (integrity.isEmpty ||
              integrity.any((row) => row.values.first != 'ok')) {
            continue;
          }
          if (_schemaSignature(db) != sourceSchema) continue;
        } finally {
          db.dispose();
        }
        return backup;
      } catch (_) {
        // 损坏/缺失/不可读的旧备份永远不删，换下一个候选或新建 attempt。
        continue;
      }
    }
    return null;
  }

  Future<void> _backupOne(String dbKey, String dbPath) async {
    final backupDir = store.historyBackupDirFor(mergeId);
    Database? source;
    int? intentIndex;
    try {
      source = sqlite3.open(dbPath);
      final sourceSchema = _schemaSignature(source);
      final reusable = _findReusableBackup(dbKey, backupDir, sourceSchema);
      if (reusable != null) {
        _activeBackupByDbKey[dbKey] = reusable.fileName;
        final index = _backups.indexWhere((backup) =>
            backup.dbKey == dbKey &&
            backup.attempt == reusable.attempt &&
            backup.fileName == reusable.fileName);
        if (index >= 0) {
          _backups[index] = MergeHistoryBackup(
            dbKey: reusable.dbKey,
            attempt: reusable.attempt,
            fileName: reusable.fileName,
            sourceDbPath: reusable.sourceDbPath ?? dbPath,
            size: reusable.size,
            sha256: reusable.sha256,
            backupComplete: true,
            reusedBackupFile: true,
            createdAt: reusable.createdAt,
            validatedAt: DateTime.now().millisecondsSinceEpoch,
            error: reusable.error,
          );
        }
        await _persistReport();
        return;
      }

      final recorded = _backups
          .where((backup) => backup.dbKey == dbKey)
          .map((backup) => backup.attempt)
          .fold<int>(0, (max, attempt) => attempt > max ? attempt : max);
      var attempt = store.nextHistoryBackupAttempt(mergeId, dbKey);
      if (attempt <= recorded) attempt = recorded + 1;
      if (attempt < 1) attempt = 1;
      while (true) {
        final candidate = store.historyBackupPathFor(mergeId, dbKey, attempt);
        if (!File(candidate).existsSync() &&
            !Directory(candidate).existsSync()) {
          break;
        }
        attempt++;
      }
      final fileName = store.historyBackupFileNameFor(dbKey, attempt);
      final backupPath = store.historyBackupPathFor(mergeId, dbKey, attempt);
      final now = DateTime.now().millisecondsSinceEpoch;
      _backups.add(MergeHistoryBackup(
        dbKey: dbKey,
        attempt: attempt,
        fileName: fileName,
        sourceDbPath: dbPath,
        backupComplete: false,
        createdAt: now,
      ));
      intentIndex = _backups.length - 1;
      // 先写意图（journal）。写不了就不开始 VACUUM。
      await _persistReport();

      await Directory(backupDir).create(recursive: true);
      if (File(backupPath).existsSync() || Directory(backupPath).existsSync()) {
        throw StateError('备份目标文件意外出现，拒绝覆盖：$backupPath');
      }
      final journalModeRow = source.select('PRAGMA journal_mode').first;
      final journalMode = journalModeRow.values.first.toString().toLowerCase();
      if (journalMode == 'wal') {
        try {
          final checkpoint = source.select('PRAGMA wal_checkpoint(FULL)');
          if (checkpoint.isNotEmpty) {
            final busy = checkpoint.first.values.isNotEmpty
                ? checkpoint.first.values.first
                : 0;
            if (busy != 0) {
              _anomalies.add('wal_checkpoint_busy:$dbKey:$busy');
            }
          }
        } catch (error) {
          throw StateError('WAL checkpoint 失败，不能安全备份：$error');
        }
      }
      final escapedPath = backupPath.replaceAll("'", "''");
      source.execute("VACUUM INTO '$escapedPath'");
      source.dispose();
      source = null;

      final file = File(backupPath);
      if (!file.existsSync()) {
        throw StateError('VACUUM INTO 后没有找到备份文件：$backupPath');
      }
      _validateBackupFile(backupPath, expectedSchema: sourceSchema);
      final size = file.lengthSync();
      final digest = _sha256FileSync(backupPath);
      final backup = MergeHistoryBackup(
        dbKey: dbKey,
        attempt: attempt,
        fileName: fileName,
        sourceDbPath: dbPath,
        size: size,
        sha256: digest,
        backupComplete: true,
        createdAt: _backups[intentIndex].createdAt,
        validatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      _backups[intentIndex] = backup;
      _activeBackupByDbKey[dbKey] = fileName;
      await _persistReport();
    } catch (error) {
      final message = '备份历史库 $dbKey 失败：$error';
      if (intentIndex != null) {
        final old = _backups[intentIndex];
        _backups[intentIndex] = MergeHistoryBackup(
          dbKey: old.dbKey,
          attempt: old.attempt,
          fileName: old.fileName,
          sourceDbPath: old.sourceDbPath,
          size: old.size,
          sha256: old.sha256,
          backupComplete: false,
          reusedBackupFile: false,
          createdAt: old.createdAt,
          validatedAt: old.validatedAt,
          error: message,
        );
      }
      _dbStates[dbKey] = MergeHistoryDatabaseState(
        dbKey: dbKey,
        dbPath: dbPath,
        state: 'failed',
        error: message,
      );
      try {
        await _persistReport();
      } catch (_) {
        // 见 run() 的 catch。
      }
      throw _HistoryMergeStop(message);
    } finally {
      try {
        source?.dispose();
      } catch (_) {}
    }
  }

  void _validateBackupFile(String path, {required String expectedSchema}) {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      final integrity = db.select('PRAGMA integrity_check');
      if (integrity.isEmpty ||
          integrity.any((row) => row.values.first != 'ok')) {
        throw StateError('备份文件 integrity_check 未通过：$path');
      }
      if (_schemaSignature(db) != expectedSchema) {
        throw StateError('备份文件表结构与源 history.db 不一致：$path');
      }
    } finally {
      db.dispose();
    }
  }

  // ---------------------------------------------------------------------------
  // 计划（只读）与合并
  // ---------------------------------------------------------------------------

  void _openWorkingDatabases() {
    if (_primaryExistedAtStart) {
      _primary = sqlite3.open(primaryPath);
    }
    if (secondaryPath != null && _secondaryExistedAtStart) {
      _secondary = sqlite3.open(secondaryPath!);
    }
  }

  void _closeWorkingDatabases() {
    try {
      _primary?.dispose();
    } catch (_) {}
    try {
      _secondary?.dispose();
    } catch (_) {}
    _primary = null;
    _secondary = null;
  }

  History _historyFromMergeRow(Row row) {
    final target = row['target'];
    if (target is! String || target.isEmpty) {
      throw const FormatException('history.target 不是非空字符串');
    }
    final type = row['type'];
    final time = row['time'];
    final ep = row['ep'];
    final page = row['page'];
    if (type is! int || time is! int || ep is! int || page is! int) {
      throw FormatException('history 行数值字段非法：$target');
    }
    final maxPage = row['max_page'];
    if (maxPage != null && maxPage is! int) {
      throw FormatException('history.max_page 非法：$target');
    }
    final rawReadEpisode = row['readEpisode'];
    final readEpisode = <int>{};
    if (rawReadEpisode != null) {
      if (rawReadEpisode is! String) {
        throw FormatException('history.readEpisode 非字符串：$target');
      }
      for (final token in rawReadEpisode.split(',')) {
        if (token.isEmpty) continue;
        final value = int.tryParse(token);
        if (value == null) {
          throw FormatException('history.readEpisode 含非法整数：$target');
        }
        readEpisode.add(value);
      }
    }
    String metadata(String field) {
      final value = row[field];
      if (value == null) return '';
      if (value is String) return value;
      throw FormatException('history.$field 非字符串：$target');
    }

    return History(
      HistoryType(type),
      DateTime.fromMillisecondsSinceEpoch(time),
      metadata('title'),
      metadata('subtitle'),
      metadata('cover'),
      ep,
      page,
      target,
      readEpisode,
      maxPage as int?,
    );
  }

  static int _metadataCount(History item) =>
      (item.title.isNotEmpty ? 1 : 0) +
      (item.subtitle.isNotEmpty ? 1 : 0) +
      (item.cover.isNotEmpty ? 1 : 0);

  int _compareCandidates(_HistoryCandidate a, _HistoryCandidate b) {
    final ai = a.item;
    final bi = b.item;
    var result = bi.time.millisecondsSinceEpoch
        .compareTo(ai.time.millisecondsSinceEpoch);
    if (result != 0) return result;
    result = bi.readEpisode.length.compareTo(ai.readEpisode.length);
    if (result != 0) return result;
    result = (bi.maxPage != null ? 1 : 0).compareTo(ai.maxPage != null ? 1 : 0);
    if (result != 0) return result;
    result = _metadataCount(bi).compareTo(_metadataCount(ai));
    if (result != 0) return result;
    result = a.dbIndex.compareTo(b.dbIndex);
    if (result != 0) return result;
    result = ai.target.compareTo(bi.target);
    if (result != 0) return result;
    return a.sequence.compareTo(b.sequence);
  }

  String _selectionCriterion(List<_HistoryCandidate> ordered) {
    if (ordered.length < 2) return 'singleCandidate';
    final a = ordered[0];
    final b = ordered[1];
    if (a.item.time.millisecondsSinceEpoch !=
        b.item.time.millisecondsSinceEpoch) {
      return 'time';
    }
    if (a.item.readEpisode.length != b.item.readEpisode.length) {
      return 'readEpisodeLength';
    }
    if ((a.item.maxPage != null) != (b.item.maxPage != null)) {
      return 'maxPage';
    }
    if (_metadataCount(a.item) != _metadataCount(b.item)) {
      return 'metadata';
    }
    if (a.dbIndex != b.dbIndex) return 'mainDatabasePriority';
    if (a.item.target != b.item.target) return 'targetOrder';
    return 'candidateOrder';
  }

  History _mergeGroup(String newTarget, List<_HistoryCandidate> ordered) {
    final main = ordered.first.item;
    final readEpisode = <int>{};
    for (final candidate in ordered) {
      readEpisode.addAll(candidate.item.readEpisode);
    }
    final sortedReadEpisode = readEpisode.toList()..sort();
    String pick(String Function(History) field, String mainValue) {
      if (mainValue.isNotEmpty) return mainValue;
      for (final candidate in ordered) {
        final value = field(candidate.item);
        if (value.isNotEmpty) return value;
      }
      return '';
    }

    return History(
      main.type,
      main.time,
      pick((item) => item.title, main.title),
      pick((item) => item.subtitle, main.subtitle),
      pick((item) => item.cover, main.cover),
      main.ep,
      main.page,
      newTarget,
      Set<int>.from(sortedReadEpisode),
      main.maxPage,
    );
  }

  Map<String, List<_HistoryCandidate>> _readCandidates(Set<String> targets) {
    final result = <String, List<_HistoryCandidate>>{};
    final sortedTargets = targets.toList()..sort();
    var sequence = 0;
    final databases = <(Database?, int)>[
      (_primary, 0),
      (_secondary, 1),
    ];
    for (final (db, dbIndex) in databases) {
      if (db == null || !_tableExists(db, 'history')) continue;
      const chunkSize = 400;
      for (var offset = 0; offset < sortedTargets.length; offset += chunkSize) {
        final end = offset + chunkSize < sortedTargets.length
            ? offset + chunkSize
            : sortedTargets.length;
        final batch = sortedTargets.sublist(offset, end);
        final placeholders = List<String>.filled(batch.length, '?').join(',');
        final rows = db.select(
          'SELECT * FROM history WHERE target IN ($placeholders)',
          batch,
        );
        for (final row in rows) {
          final item = _historyFromMergeRow(row);
          result.putIfAbsent(item.target, () => <_HistoryCandidate>[]).add(
                _HistoryCandidate(
                  item: item,
                  dbIndex: dbIndex,
                  sequence: sequence++,
                ),
              );
        }
      }
    }
    return result;
  }

  void _planMerge() {
    final byTarget = _readCandidates(_allMappedTargets);
    final newTargets = _oldTargetsByNew.keys.toList()..sort();
    var candidateCount = 0;
    for (final newTarget in newTargets) {
      final oldTargets = _oldTargetsByNew[newTarget]!;
      final hasOld =
          oldTargets.any((target) => byTarget[target]?.isNotEmpty == true);
      if (!hasOld) continue;
      final candidates = <_HistoryCandidate>[
        for (final oldTarget in oldTargets) ...?byTarget[oldTarget],
        ...?byTarget[newTarget],
      ];
      if (candidates.isEmpty) continue;
      candidates.sort(_compareCandidates);
      final main = candidates.first;
      final merged = _mergeGroup(newTarget, candidates);
      _appliedGroups.add(_HistoryGroupPlan(
        newTarget: newTarget,
        oldTargets: List<String>.of(oldTargets),
        orderedCandidates: List<_HistoryCandidate>.unmodifiable(candidates),
        main: main,
        merged: merged,
      ));
      candidateCount += candidates.length;
      final criterion = _selectionCriterion(candidates);
      _mainRowSelectionStats[criterion] =
          (_mainRowSelectionStats[criterion] ?? 0) + 1;
    }
    _mainRowSelectionStats['appliedGroups'] = _appliedGroups.length;
    _mainRowSelectionStats['candidateRows'] = candidateCount;
    _unmappedOldTargets = _collectUnmappedOldTargets();
  }

  List<MergeUnmappedHistoryTarget> _collectUnmappedOldTargets() {
    final existingOld = <String>{};
    for (final db in <Database?>[_primary, _secondary]) {
      if (db == null || !_tableExists(db, 'history')) continue;
      final rows = db.select('SELECT target FROM history');
      for (final row in rows) {
        final target = row['target'];
        if (target is String && target.startsWith(_localFolderHistoryPrefix)) {
          existingOld.add(target);
        }
      }
    }
    final result = <String, MergeUnmappedHistoryTarget>{};
    for (final target in existingOld) {
      if (_allMappedTargets.contains(target)) continue;
      final blocked = blockedOldTargets.contains(target);
      result[target] = MergeUnmappedHistoryTarget(
        target: target,
        reason: blocked ? 'blockedOldTarget' : 'notInHistoryMappings',
        status: blocked ? 'blocked' : 'unmapped',
      );
    }
    for (final target in blockedOldTargets) {
      result.putIfAbsent(
        target,
        () => MergeUnmappedHistoryTarget(
          target: target,
          reason: 'blockedOldTarget',
          status: 'blocked',
        ),
      );
    }
    final sorted = result.values.toList()
      ..sort((a, b) => a.target.compareTo(b.target));
    return sorted;
  }

  void _ensureHistoryTableForWrite(Database db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS history (
        target text primary key,
        title text,
        subtitle text,
        cover text,
        time int,
        type int,
        ep int,
        page int,
        readEpisode text,
        max_page int
      );
    ''');
  }

  final String _upsertHistorySql = '''
    INSERT INTO history
      (target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(target) DO UPDATE SET
      title = excluded.title,
      subtitle = excluded.subtitle,
      cover = excluded.cover,
      time = excluded.time,
      type = excluded.type,
      ep = excluded.ep,
      page = excluded.page,
      readEpisode = excluded.readEpisode,
      max_page = excluded.max_page;
  ''';

  List<Object?> _historyParameters(History item) => <Object?>[
        item.target,
        item.title,
        item.subtitle,
        item.cover,
        item.time.millisecondsSinceEpoch,
        item.type.value,
        item.ep,
        item.page,
        item.readEpisode.join(','),
        item.maxPage,
      ];

  void _writeMergedRow(Database db, History item) {
    db.execute(_upsertHistorySql, _historyParameters(item));
  }

  void _deleteTargets(Database db, Iterable<String> targets) {
    for (final target in targets) {
      db.execute('DELETE FROM history WHERE target = ?', <Object?>[target]);
    }
  }

  void _applyPrimaryTransaction() {
    var db = _primary;
    if (db == null) {
      Directory(p.dirname(primaryPath)).createSync(recursive: true);
      db = sqlite3.open(primaryPath);
      _primary = db;
    }
    db.execute('BEGIN IMMEDIATE');
    try {
      _ensureHistoryTableForWrite(db);
      for (final group in _appliedGroups) {
        _writeMergedRow(db, group.merged);
      }
      for (final group in _appliedGroups) {
        _deleteTargets(db, group.oldTargets);
      }
      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }
  }

  void _applySecondaryTransaction() {
    final db = _secondary;
    if (db == null) return;
    if (!_tableExists(db, 'history')) {
      _dbStates[_secondaryDbKey] = MergeHistoryDatabaseState(
        dbKey: _secondaryDbKey,
        dbPath: secondaryPath,
        state: 'noop',
      );
      return;
    }
    var changed = 0;
    db.execute('BEGIN IMMEDIATE');
    try {
      for (final group in _appliedGroups) {
        for (final target in <String>[...group.oldTargets, group.newTarget]) {
          db.execute('DELETE FROM history WHERE target = ?', <Object?>[target]);
          changed += db.getUpdatedRows();
        }
      }
      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }
    _dbStates[_secondaryDbKey] = MergeHistoryDatabaseState(
      dbKey: _secondaryDbKey,
      dbPath: secondaryPath,
      state: changed > 0 ? 'applied' : 'noop',
      applied: changed > 0,
    );
  }

  void _markNoopStates() {
    _dbStates[_primaryDbKey] = MergeHistoryDatabaseState(
      dbKey: _primaryDbKey,
      dbPath: primaryPath,
      state: _primaryExistedAtStart ? 'noop' : 'skipped',
      skipped: !_primaryExistedAtStart,
    );
    if (secondaryPath != null) {
      _dbStates[_secondaryDbKey] = MergeHistoryDatabaseState(
        dbKey: _secondaryDbKey,
        dbPath: secondaryPath,
        state: _secondaryExistedAtStart ? 'noop' : 'skipped',
        skipped: !_secondaryExistedAtStart,
      );
    }
  }

  bool _historyEquals(History a, History b) {
    return a.target == b.target &&
        a.title == b.title &&
        a.subtitle == b.subtitle &&
        a.cover == b.cover &&
        a.time.millisecondsSinceEpoch == b.time.millisecondsSinceEpoch &&
        a.type.value == b.type.value &&
        a.ep == b.ep &&
        a.page == b.page &&
        a.maxPage == b.maxPage &&
        a.readEpisode.length == b.readEpisode.length &&
        a.readEpisode.containsAll(b.readEpisode);
  }

  History? _readSingleRow(Database db, String target) {
    if (!_tableExists(db, 'history')) return null;
    final rows = db.select(
      'SELECT * FROM history WHERE target = ?',
      <Object?>[target],
    );
    if (rows.isEmpty) return null;
    return _historyFromMergeRow(rows.first);
  }

  int _countRowsForTargets(Database db, Iterable<String> targets) {
    if (!_tableExists(db, 'history')) return 0;
    var count = 0;
    for (final target in targets) {
      final rows = db.select(
        'SELECT count(*) AS n FROM history WHERE target = ?',
        <Object?>[target],
      );
      count += (rows.first['n'] as int?) ?? 0;
    }
    return count;
  }

  void _verifyMerged() {
    final primary = _primary;
    if (primary == null) {
      throw StateError('历史校验失败：主库连接不存在');
    }
    for (final group in _appliedGroups) {
      final actual = _readSingleRow(primary, group.newTarget);
      if (actual == null || !_historyEquals(actual, group.merged)) {
        throw StateError(
          '历史校验失败：主库 newTarget 行与预期合并结果不一致（${group.newTarget}）',
        );
      }
      if (_countRowsForTargets(primary, group.oldTargets) != 0) {
        throw StateError(
          '历史校验失败：主库仍残留旧 target（${group.newTarget}）',
        );
      }
      final secondary = _secondary;
      if (secondary != null) {
        final leftovers = _countRowsForTargets(
          secondary,
          <String>[...group.oldTargets, group.newTarget],
        );
        if (leftovers != 0) {
          throw StateError(
            '历史校验失败：副库仍残留旧/新 target（${group.newTarget}）',
          );
        }
      }
    }
  }
}
