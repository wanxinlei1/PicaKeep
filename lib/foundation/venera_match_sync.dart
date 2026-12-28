// venera 匹配队列的基线同步（89 §14.3.5 / §14.6 T6.3）。
//
// 把「导入时写进暂存库的覆盖快照（`venera_import_marks`）」与「已下载目录的现实」
// 对账进 `venera_match.db`，并在重导（staging 重建把 download 行 json 洗回初始）
// 之后把已匹配元数据**回放**回 download 行（不重拉网络）。
//
// 不变量：
// - **空快照护栏**：marks 为空时只读不删（返回 `skippedEmpty`）——防暂存根未挂载 /
//   读失败把千条匹配状态清空。暂存根目录不存在同样不删，返回 `rootMissing`。
// - **对账以当前实际存在为准**：`download` 表 id ∪ 一级作品目录扫描，二者都不在
//   才删行（M4：staging 逐条 upsert 不删旧行，光看 marks 会留幽灵行）。
// - **基线变化**：manual 匹配保留；自动匹配只有在新基线仍能推出同一个
//   `(sourceKey, canonicalTarget)` 时才保留，否则重置回 baseline 档（清 matched 字段）。
// - **回放输入** = matched_meta_json + matched_source_key + matched_comic_id +
//   matched_target（M1）；缺任一项按旧数据重置到 baseline 档。
// - 整批 diff + 回放后的状态记录都在一个 `BEGIN IMMEDIATE … COMMIT` 事务里；
//   回放写的是另一个库（暂存 download.db），本身幂等，主库回滚后下次同步会再做。
//
// 与暂存库写的竞态：调用方保证 staging 构建期间不并行触发匹配（导入页 / 页面
// 入口的加载态）。写 download 行时 busy_timeout 5s × 2 次尝试，仍失败记
// `replayFailed`（状态仍 matched，下次 sync 再试）。

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/online_detail_info.dart'
    show onlineDetailCanonicalTarget;
import 'package:picakeep/foundation/venera_import_marker.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart'
    show VeneraImportStaging, ensureVeneraStagingSqliteLibrary;
import 'package:picakeep/foundation/venera_match_source_key.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';

/// 同步结果状态。
enum VeneraMatchSyncStatus {
  /// 完成一轮基线对账（可能新增 / 刷新 / 重置 / 删除 / 回放）。
  synced,

  /// marks 为空（暂存库为空 / 未构建 / 读失败）：只读不删。
  skippedEmpty,

  /// 没有配置暂存根（`readVeneraStagingRoot()` 为空）。
  noRoot,

  /// 暂存根目录不存在（被删 / 被移走 / 盘未挂载）：只读不删，页面按空态展示。
  rootMissing,
}

/// 一轮基线同步的结果统计。
class VeneraMatchSyncResult {
  final VeneraMatchSyncStatus status;
  final String? rootPath;

  /// 本次读到的 marks 条数（含被识别为幽灵而跳过的）。
  final int marksCount;

  /// 新增条目数。
  final int added;

  /// baseline 相同、只刷新目录名 / 线索 / updated_at 的条数。
  final int refreshed;

  /// baseline 发生变化的条数。
  final int changed;

  /// 被重置回「待匹配档」的条数（baseline 变化重置 + 旧数据无可回放重置）。
  final int reset;

  /// 对账删除的条数（目录与 download 行都不存在）。
  final int removed;

  /// 回放成功条数。
  final int replayed;

  /// 回放失败条数（状态仍 matched，记 replayFailed，下次 sync 再试）。
  final int replayFailed;

  /// 同步结束时本根的 matched 行数（最终保留的已匹配）。
  final int keptMatched;

  /// 本根现有行数（skippedEmpty / rootMissing 时用于页面判断）。
  final int existingCount;

  /// 本次 marks 的指纹（sha1，排序后 `entry_id|covered|sourceKey|comicId`）。
  final String? fingerprint;

  /// 非致命提示（如回放失败条数）。
  final List<String> warnings;

  const VeneraMatchSyncResult({
    required this.status,
    this.rootPath,
    this.marksCount = 0,
    this.added = 0,
    this.refreshed = 0,
    this.changed = 0,
    this.reset = 0,
    this.removed = 0,
    this.replayed = 0,
    this.replayFailed = 0,
    this.keptMatched = 0,
    this.existingCount = 0,
    this.fingerprint,
    this.warnings = const <String>[],
  });

  bool get isSynced => status == VeneraMatchSyncStatus.synced;
}

/// marks 的指纹：`entry_id|covered|sourceKey|comicId` 排序后 sha1。
///
/// 只用于「本次导入快照是否变了」的判断（写 `venera_match_meta`）；不含 title
/// （title 变化不影响状态机，且 marks 的 title 就是目录名）。
String veneraMarksFingerprint(Map<String, VeneraMark> marks) {
  final ids = marks.keys.toList()..sort();
  final buffer = StringBuffer();
  for (final id in ids) {
    final mark = marks[id]!;
    buffer
      ..write(id)
      ..write('|')
      ..write(mark.covered ? 1 : 0)
      ..write('|')
      ..write(mark.sourceKey?.trim() ?? '')
      ..write('|')
      ..write(mark.comicId?.trim() ?? '')
      ..write('\n');
  }
  return sha1.convert(utf8.encode(buffer.toString())).toString();
}

/// 暂存根的现实快照：当前实际存在的 entry 集合 + download 行标题（目录名回退用）。
class _StagingReality {
  final Set<String> ids;
  final Map<String, String> titles;

  const _StagingReality({required this.ids, required this.titles});
}

/// 基线同步器。
///
/// 生产默认用 `VeneraMatchStore.instance` 与 `VeneraMatchWriter()`；测试可注入
/// 临时库路径的 store、假 marks / live 集合 / 写入器。
class VeneraMatchSyncer {
  VeneraMatchSyncer({
    VeneraMatchStore? store,
    VeneraMatchWriter? writer,
    Future<Map<String, VeneraMark>> Function()? loadMarks,
    Future<String?> Function()? readRoot,
    bool Function(String prefixedSourceKey)? jsSourceInstalled,
    DateTime Function()? now,
  })  : _store = store ?? VeneraMatchStore.instance,
        _writer = writer ?? VeneraMatchWriter(),
        _loadMarks = loadMarks ?? loadVeneraMarks,
        _readRoot = readRoot ?? readVeneraStagingRoot,
        _jsSourceInstalled = jsSourceInstalled ?? defaultVeneraJsSourceInstalled,
        _now = now ?? DateTime.now;

  final VeneraMatchStore _store;
  final VeneraMatchWriter _writer;
  final Future<Map<String, VeneraMark>> Function() _loadMarks;
  final Future<String?> Function() _readRoot;
  final bool Function(String prefixedSourceKey) _jsSourceInstalled;
  final DateTime Function() _now;

  /// 从暂存库同步基线（幂等）。参数全部可空：生产走默认读取，测试可注入。
  ///
  /// [rootPath] 为空 → `readVeneraStagingRoot()`；仍为空 → `noRoot`。
  /// [marks] 为空 → `loadVeneraMarks()`。
  /// [coverageIndex] 为 null → **不刷新 `favorite_*` 线索、也不清旧值**（warm-up
  /// 场景）；传入时用 `matchVeneraDirectory`（含 `(1)` 回退）命中且有收藏夹线索
  /// 才更新，未命中保留旧值。
  /// [replaceFavoriteClues] 为 true 时，**先清空本根所有行的 `favorite_*` 线索与
  /// `favorite_write_state`**，再按 [coverageIndex] 回填（只给手动选择换夹/清除
  /// 回滚用；默认 false 保持「未命中保留旧值」的既有语义）。清空与回填在同一
  /// 事务里；`coverageIndex` 为 null/空时即「只清线索」。注意它不清匹配结果与
  /// 档位，只动线索三列 + 写回状态。
  /// [exactFavoriteClues] 为 true 时，回填线索只做**精确目录名匹配**
  /// （`coverageIndex[directoryName]`），不做末尾 `(1)`/`(2)` 重名后缀回退。
  /// 用于**清除手动选择时的回滚**：快照按行原 directoryName 作键，精确命中才是
  /// 原本那条线索；若走回退，目录里同时有「X」与「X (1)」、快照只记「X」时，
  /// 会把「X」的线索误填给本来无线索的「X (1)」。默认 false 保持换夹/选夹的
  /// 回退语义（手动夹标题「X」要能命中目录「X (1)」）。
  /// [liveEntryIds] / [downloadTitles] 为 null → 真实读 root 下的 download 表与
  /// 一级目录扫描；测试注入时以注入值为准。
  /// [replay] 默认 true：对 matched 行按 `matched_*` 快照写回 download 行。
  Future<VeneraMatchSyncResult> syncFromStaging({
    String? rootPath,
    Map<String, VeneraCoveredItem>? coverageIndex,
    bool replaceFavoriteClues = false,
    bool exactFavoriteClues = false,
    Map<String, VeneraMark>? marks,
    Set<String>? liveEntryIds,
    Map<String, String>? downloadTitles,
    bool replay = true,
  }) async {
    final requestedRoot = rootPath?.trim() ?? '';
    final rawRoot =
        requestedRoot.isNotEmpty ? requestedRoot : (await _readRoot())?.trim() ?? '';
    final root = normalizeVeneraMatchRoot(rawRoot);
    if (root.isEmpty) {
      return const VeneraMatchSyncResult(status: VeneraMatchSyncStatus.noRoot);
    }

    // 暂存根被删 / 被移走 / 盘未挂载：只读不删（页面按空态展示）。
    // 不在这里删行——否则外接盘没挂上就会把千条状态清空。
    if (!await Directory(root).exists()) {
      final existing = await _store.totalCount(rootPath: root);
      return VeneraMatchSyncResult(
        status: VeneraMatchSyncStatus.rootMissing,
        rootPath: root,
        existingCount: existing,
      );
    }

    final marksMap = marks ?? await _loadMarks();
    if (marksMap.isEmpty) {
      // 空快照护栏：只读不删。
      final existing = await _store.totalCount(rootPath: root);
      return VeneraMatchSyncResult(
        status: VeneraMatchSyncStatus.skippedEmpty,
        rootPath: root,
        existingCount: existing,
      );
    }

    final reality = liveEntryIds != null
        ? _StagingReality(
            ids: liveEntryIds,
            titles: downloadTitles ?? const <String, String>{},
          )
        : await _readReality(root, injectedTitles: downloadTitles);

    final nowMs = _now().millisecondsSinceEpoch;
    final fingerprint = veneraMarksFingerprint(marksMap);

    final counts = await _store.withWriteTransaction<_SyncCounts>((Database db) {
      return _syncInTransaction(
        db,
        root: root,
        marks: marksMap,
        reality: reality,
        coverageIndex: coverageIndex,
        replaceFavoriteClues: replaceFavoriteClues,
        exactFavoriteClues: exactFavoriteClues,
        replay: replay,
        nowMs: nowMs,
      );
    });

    final warnings = <String>[];
    if (counts.replayFailed > 0) {
      warnings.add('${counts.replayFailed} 条已匹配作品的元数据回放失败，下次同步会再试');
    }

    return VeneraMatchSyncResult(
      status: VeneraMatchSyncStatus.synced,
      rootPath: root,
      marksCount: marksMap.length,
      added: counts.added,
      refreshed: counts.refreshed,
      changed: counts.changed,
      reset: counts.reset,
      removed: counts.removed,
      replayed: counts.replayed,
      replayFailed: counts.replayFailed,
      keptMatched: counts.keptMatched,
      existingCount: counts.keptMatched + counts.pending,
      fingerprint: fingerprint,
      warnings: List<String>.unmodifiable(warnings),
    );
  }

  /// 事务内的整批 diff + 回放。任何异常向外抛 → 调用方回滚。
  _SyncCounts _syncInTransaction(
    Database db, {
    required String root,
    required Map<String, VeneraMark> marks,
    required _StagingReality reality,
    required Map<String, VeneraCoveredItem>? coverageIndex,
    required bool replaceFavoriteClues,
    required bool exactFavoriteClues,
    required bool replay,
    required int nowMs,
  }) {
    final byId = <String, VeneraMatchEntry>{};
    for (final row in db.select(
      'SELECT * FROM $veneraMatchEntriesTable WHERE root_path = ?',
      <Object?>[root],
    )) {
      final entry = VeneraMatchStore.entryFromRow(row);
      byId[entry.entryId] = entry;
    }

    // 线索整体重算（手动选择换夹 / 清除回滚，89 §14.14）：先清掉本根全部旧线索
    // 与写回状态，再由下面的既有逻辑按 coverageIndex 回填「命中的行」。
    // 只清线索列：不动 baseline / 匹配结果 / 档位 / 错误；写回状态跟着线索走
    // （旧线索都没了，上次写回结果不再代表任何东西）。
    if (replaceFavoriteClues) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET favorite_folder = NULL, '
        'favorite_target = NULL, favorite_type = NULL, '
        'favorite_write_state = NULL WHERE root_path = ?',
        <Object?>[root],
      );
    }

    var added = 0;
    var refreshed = 0;
    var changed = 0;
    var reset = 0;
    var removed = 0;
    var replayed = 0;
    var replayFailed = 0;
    final effectiveMarkIds = <String>{};

    for (final pair in marks.entries) {
      final entryId = pair.key;
      final mark = pair.value;

      // 幽灵 mark：目录与 download 行都不存在（staging 不删旧 marks 的残留）。
      // 不建行；表里若还留着旧行则清掉。
      if (!reality.ids.contains(entryId)) {
        if (byId.remove(entryId) != null) {
          _deleteRow(db, root, entryId);
          removed++;
        }
        continue;
      }
      effectiveMarkIds.add(entryId);

      final row = byId[entryId];
      final directoryName = _directoryNameFor(entryId, mark, reality.titles);
      final covered = mark.covered;
      final markSourceKey = _clean(mark.sourceKey);
      final markComicId = _clean(mark.comicId);
      final markTitle = _clean(mark.title);
      final clue =
          _favoriteClue(directoryName, coverageIndex, exact: exactFavoriteClues);

      if (row == null) {
        _insertRow(
          db,
          root: root,
          entryId: entryId,
          directoryName: directoryName,
          covered: covered,
          sourceKey: markSourceKey,
          comicId: markComicId,
          title: markTitle,
          clue: clue,
          nowMs: nowMs,
        );
        added++;
        continue;
      }

      final baselineSame = row.baselineCovered == covered &&
          row.baselineSourceKey == markSourceKey &&
          row.baselineComicId == markComicId &&
          row.baselineTitle == markTitle;

      if (baselineSame) {
        _refreshRow(
          db,
          root: root,
          row: row,
          directoryName: directoryName,
          clue: clue,
          nowMs: nowMs,
        );
        refreshed++;
        continue;
      }

      // ── 基线变化 ──
      changed++;
      if (row.state == VeneraMatchState.matched) {
        final keepMatched = row.matchVia == VeneraMatchVia.manual ||
            _canKeepMatchedAfterBaselineChange(
              row,
              covered: covered,
              markSourceKey: markSourceKey,
              markComicId: markComicId,
            );
        if (keepMatched) {
          // 手动匹配永远保留；自动 / 覆盖匹配 / 更新信息同步（favoriteUpdate）
          // 只在仍指向同一作品时保留。
          _updateBaselineKeepingState(
            db,
            root: root,
            row: row,
            directoryName: directoryName,
            covered: covered,
            sourceKey: markSourceKey,
            comicId: markComicId,
            title: markTitle,
            clue: clue,
            nowMs: nowMs,
          );
        } else {
          // 新基线与已匹配结果不一致 → 重置回 baseline 档，必须重新匹配。
          _updateBaselineResetting(
            db,
            root: root,
            row: row,
            directoryName: directoryName,
            covered: covered,
            sourceKey: markSourceKey,
            comicId: markComicId,
            title: markTitle,
            clue: clue,
            nowMs: nowMs,
          );
          reset++;
        }
        continue;
      }

      if (row.state == VeneraMatchState.ignored) {
        // ignored 是用户的决定：只更新基线，保持归档态。
        _updateBaselineKeepingState(
          db,
          root: root,
          row: row,
          directoryName: directoryName,
          covered: covered,
          sourceKey: markSourceKey,
          comicId: markComicId,
          title: markTitle,
          clue: clue,
          nowMs: nowMs,
        );
        continue;
      }

      // covered / uncovered：切到新 baseline 对应的档；旧基线下的失败诊断作废。
      _updateBaselineResetting(
        db,
        root: root,
        row: row,
        directoryName: directoryName,
        covered: covered,
        sourceKey: markSourceKey,
        comicId: markComicId,
        title: markTitle,
        clue: clue,
        nowMs: nowMs,
      );
    }

    // 对账：marks 里没有（或已按幽灵剔除）的行 —— 以当前实际存在为准，
    // 目录与 download 行都不在才删；还在的保留（不 reset baseline）。
    final staleIds = byId.keys
        .where((id) => !effectiveMarkIds.contains(id))
        .toList(growable: false);
    for (final id in staleIds) {
      if (reality.ids.contains(id)) continue;
      _deleteRow(db, root, id);
      byId.remove(id);
      removed++;
    }
    // replaceFavoriteClues：上面已把本根旧线索整体清空；marks 内的行在循环里
    // 按 coverageIndex 回填，而 marks 外、仍在的保留行不在循环里 —— 这里给它们
    // 补上同一份回填，否则首次选夹/换夹会把它们的线索清空且再也回不来
    // （验证 must-fix；清除回滚时基线快照里的这些行也靠这里回填）。
    if (replaceFavoriteClues) {
      for (final id in staleIds) {
        if (!reality.ids.contains(id)) continue; // 已被删除
        final row = byId[id];
        if (row == null) continue;
        final clue = _favoriteClue(
          row.directoryName,
          coverageIndex,
          exact: exactFavoriteClues,
        );
        if (clue == null) continue;
        db.execute(
          'UPDATE $veneraMatchEntriesTable SET favorite_folder = ?, '
          'favorite_target = ?, favorite_type = ?, updated_at = ? '
          'WHERE root_path = ? AND entry_id = ?',
          <Object?>[
            clue.favoriteFolder,
            clue.favoriteTarget,
            clue.favoriteType,
            nowMs,
            root,
            id,
          ],
        );
      }
    }

    // 重导回放：对 matched 行把快照写回 download 行（不重拉网络）。
    if (replay) {
      final matchedRows = byId.values
          .where((row) => row.state == VeneraMatchState.matched)
          .toList(growable: false);
      for (final row in matchedRows) {
        final writeback = veneraMatchWritebackForReplay(row);
        if (writeback == null) {
          // 旧数据（meta / matched_* 不全）无可回放 → 回 baseline 档重新匹配，
          // 避免「已匹配但下载记录空」。
          _resetRowToBaseline(db, root: root, row: row, nowMs: nowMs);
          byId[row.entryId] = _copyAsPending(row, nowMs);
          reset++;
          continue;
        }
        final writeResult = _writer.writeDownload(
          rootPath: root,
          entryId: row.entryId,
          writeback: writeback,
        );
        if (writeResult.ok) {
          replayed++;
          if (row.lastErrorKind == VeneraMatchOutcome.replayFailed) {
            db.execute(
              'UPDATE $veneraMatchEntriesTable SET '
              'last_error_kind = NULL, last_error_message = NULL, updated_at = ? '
              'WHERE root_path = ? AND entry_id = ?',
              <Object?>[nowMs, root, row.entryId],
            );
          }
        } else {
          replayFailed++;
          db.execute(
            'UPDATE $veneraMatchEntriesTable SET '
            'last_error_kind = ?, last_error_message = ?, updated_at = ? '
            'WHERE root_path = ? AND entry_id = ?',
            <Object?>[
              VeneraMatchOutcome.replayFailed.name,
              writeResult.errorMessage ?? '元数据回放失败',
              nowMs,
              root,
              row.entryId,
            ],
          );
        }
      }
    }

    // 写同步元信息（last_sync_root / last_sync_at / marks_fingerprint）。
    final metaCounts = db.select(
      'SELECT state, COUNT(*) AS n FROM $veneraMatchEntriesTable '
      'WHERE root_path = ? GROUP BY state',
      <Object?>[root],
    );
    var keptMatched = 0;
    var pending = 0;
    for (final row in metaCounts) {
      final state = row['state']?.toString();
      final n = _asInt(row['n']);
      if (state == VeneraMatchState.matched.name) keptMatched = n;
      if (state == VeneraMatchState.covered.name ||
          state == VeneraMatchState.uncovered.name) {
        pending += n;
      }
    }
    db.execute(
      'INSERT OR REPLACE INTO $veneraMatchMetaTable(key, value) VALUES(?, ?)',
      <Object?>['last_sync_root', root],
    );
    db.execute(
      'INSERT OR REPLACE INTO $veneraMatchMetaTable(key, value) VALUES(?, ?)',
      <Object?>['last_sync_at', '$nowMs'],
    );
    db.execute(
      'INSERT OR REPLACE INTO $veneraMatchMetaTable(key, value) VALUES(?, ?)',
      <Object?>['marks_fingerprint', veneraMarksFingerprint(marks)],
    );

    return _SyncCounts(
      added: added,
      refreshed: refreshed,
      changed: changed,
      reset: reset,
      removed: removed,
      replayed: replayed,
      replayFailed: replayFailed,
      keptMatched: keptMatched,
      pending: pending,
    );
  }

  /// 新基线下自动 / 覆盖匹配是否仍成立：同源、且 mark.comicId 的 canonical target
  /// 与 `matched_target` 相同。
  bool _canKeepMatchedAfterBaselineChange(
    VeneraMatchEntry row, {
    required bool covered,
    required String? markSourceKey,
    required String? markComicId,
  }) {
    if (!covered) return false;
    final matchedSourceKey = row.matchedSourceKey;
    final matchedTarget = row.matchedTarget;
    if (matchedSourceKey == null || matchedTarget == null) return false;
    final resolved = resolveVeneraDetailSourceKey(
      markSourceKey,
      jsSourceInstalled: _jsSourceInstalled,
    );
    if (resolved == null || resolved != matchedSourceKey) return false;
    final comicId = markComicId;
    if (comicId == null) return false;
    final canonical = onlineDetailCanonicalTarget(resolved, comicId);
    return canonical != null && canonical == matchedTarget;
  }

  String _directoryNameFor(
    String entryId,
    VeneraMark mark,
    Map<String, String> downloadTitles,
  ) {
    final markTitle = mark.title?.trim() ?? '';
    if (markTitle.isNotEmpty) return markTitle;
    final downloadTitle = downloadTitles[entryId]?.trim() ?? '';
    if (downloadTitle.isNotEmpty) return downloadTitle;
    return entryId;
  }

  /// 某目录在本次 coverageIndex 里的收藏夹线索；没有 → null（保留旧值）。
  ///
  /// [exact] 为 false（默认）时走 `matchVeneraDirectory`（含 `(1)` 重名后缀
  /// 回退，换夹/选夹要用手动夹标题命中目录「X (1)」）；为 true 时只做精确
  /// 查表（清除回滚：快照键就是行原 directoryName，不能让「X」的线索落到
  /// 「X (1)」上）。
  VeneraCoveredItem? _favoriteClue(
    String directoryName,
    Map<String, VeneraCoveredItem>? coverageIndex, {
    bool exact = false,
  }) {
    if (coverageIndex == null) return null;
    final hit = exact
        ? coverageIndex[directoryName]
        : matchVeneraDirectory(directoryName, coverageIndex);
    if (hit == null || !hit.hasFavoriteClue) return null;
    return hit;
  }

  /// 读真实暂存根：download 表（id → title）∪ 一级目录扫描（→ entry_id）。
  ///
  /// ⚠️ 89 §15 T2 起，归一后的目录主键是统一 download id（`jm…`/`js_…`/…），
  /// 不再是 `venera_<sha1(目录名)>`。目录扫描只给「download 表里没有该目录的行」
  /// 的旧情况兜底（M4）：若表里已有该目录的行（含统一 id 行）仍补 raw workId，
  /// 旧版遗留的 `venera_` 匹配 entry 会永远被判「目录还在」而删不掉，与重导后
  /// 新建的统一 entry 并存（`download.directory` / `marks.title` 均已由 staging
  /// 重建时按同目录清理）。所以：**已有行的目录不补 raw workId**。
  Future<_StagingReality> _readReality(
    String root, {
    Map<String, String>? injectedTitles,
  }) async {
    final titles = <String, String>{...?injectedTitles};
    final ids = <String>{...?injectedTitles?.keys};
    // download 表里已有行的目录名（`directory` 列为准；空则回退 `title` 列）。
    final existingDirectories = <String>{};
    try {
      final dbPath = p.join(root, 'download.db');
      if (File(dbPath).existsSync()) {
        ensureVeneraStagingSqliteLibrary();
        final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
        try {
          db.execute('PRAGMA busy_timeout=2000');
          final hasDownload = db.select(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'download'",
          ).isNotEmpty;
          if (hasDownload) {
            for (final row
                in db.select('SELECT id, title, directory FROM download')) {
              final id = row['id']?.toString().trim() ?? '';
              if (id.isEmpty) continue;
              ids.add(id);
              final rowTitle = row['title']?.toString() ?? '';
              titles[id] = rowTitle;
              final directory = row['directory']?.toString().trim() ?? '';
              if (directory.isNotEmpty) {
                existingDirectories.add(directory);
              } else if (rowTitle.trim().isNotEmpty) {
                existingDirectories.add(rowTitle.trim());
              }
            }
          }
        } finally {
          db.dispose();
        }
      }
    } catch (_) {
      // download.db 读不到（损坏 / 被占用）：还有目录扫描兜底。
    }
    try {
      final directory = Directory(root);
      if (await directory.exists()) {
        await for (final entity in directory.list(followLinks: false)) {
          if (entity is! Directory) continue;
          final name = p.basename(entity.path);
          if (name.isEmpty || name.startsWith('.')) continue;
          // 已有 download 行（含归一后的统一 id 行）→ 不再补旧 raw id；没有行
          // 的目录仍按旧口径补，保留 M4「目录还在就不删旧 entry」的兜底。
          if (existingDirectories.contains(name)) continue;
          ids.add(VeneraImportStaging.workIdForDirectory(name));
        }
      }
    } catch (_) {
      // 目录扫描失败：download 表兜底；两者都读不到时 reality.ids 为空 →
      // 不会误删——下面的对账只在「marks 非空且根存在」时执行。
    }
    return _StagingReality(ids: ids, titles: titles);
  }

  // ── SQL 帮助函数（都在事务内调用） ─────────────────────────────────────────

  void _insertRow(
    Database db, {
    required String root,
    required String entryId,
    required String directoryName,
    required bool covered,
    required String? sourceKey,
    required String? comicId,
    required String? title,
    required VeneraCoveredItem? clue,
    required int nowMs,
  }) {
    db.execute(
      'INSERT INTO $veneraMatchEntriesTable('
      'root_path, entry_id, directory_name, baseline_covered, '
      'baseline_source_key, baseline_comic_id, baseline_title, '
      'favorite_folder, favorite_target, favorite_type, state, '
      'attempt_count, updated_at'
      ') VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?)',
      <Object?>[
        root,
        entryId,
        directoryName,
        covered ? 1 : 0,
        sourceKey,
        comicId,
        title,
        clue?.favoriteFolder,
        clue?.favoriteTarget,
        clue?.favoriteType,
        covered
            ? VeneraMatchState.covered.name
            : VeneraMatchState.uncovered.name,
        nowMs,
      ],
    );
  }

  /// baseline 相同：只刷新目录名 / 收藏夹线索（有新线索才写，保留旧值）/ 时间。
  void _refreshRow(
    Database db, {
    required String root,
    required VeneraMatchEntry row,
    required String directoryName,
    required VeneraCoveredItem? clue,
    required int nowMs,
  }) {
    if (clue != null) {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET directory_name = ?, '
        'favorite_folder = ?, favorite_target = ?, favorite_type = ?, '
        'updated_at = ? WHERE root_path = ? AND entry_id = ?',
        <Object?>[
          directoryName,
          clue.favoriteFolder,
          clue.favoriteTarget,
          clue.favoriteType,
          nowMs,
          root,
          row.entryId,
        ],
      );
    } else {
      db.execute(
        'UPDATE $veneraMatchEntriesTable SET directory_name = ?, '
        'updated_at = ? WHERE root_path = ? AND entry_id = ?',
        <Object?>[directoryName, nowMs, root, row.entryId],
      );
    }
  }

  /// 更新基线但**保留当前状态**（matched 保留 / ignored 保留）。
  void _updateBaselineKeepingState(
    Database db, {
    required String root,
    required VeneraMatchEntry row,
    required String directoryName,
    required bool covered,
    required String? sourceKey,
    required String? comicId,
    required String? title,
    required VeneraCoveredItem? clue,
    required int nowMs,
  }) {
    final clueSql = clue != null
        ? 'favorite_folder = ?, favorite_target = ?, favorite_type = ?, '
        : '';
    final clueArgs = clue != null
        ? <Object?>[clue.favoriteFolder, clue.favoriteTarget, clue.favoriteType]
        : const <Object?>[];
    db.execute(
      'UPDATE $veneraMatchEntriesTable SET directory_name = ?, '
      'baseline_covered = ?, baseline_source_key = ?, '
      'baseline_comic_id = ?, baseline_title = ?, $clueSql'
      'updated_at = ? WHERE root_path = ? AND entry_id = ?',
      <Object?>[
        directoryName,
        covered ? 1 : 0,
        sourceKey,
        comicId,
        title,
        ...clueArgs,
        nowMs,
        root,
        row.entryId,
      ],
    );
  }

  /// 更新基线并**重置回 baseline 档**（清匹配字段 / 元数据 / 错误 / 尝试计数）。
  ///
  /// 用于：基线变化后自动匹配不再成立、未匹配行切档、旧数据无可回放。
  void _updateBaselineResetting(
    Database db, {
    required String root,
    required VeneraMatchEntry row,
    required String directoryName,
    required bool covered,
    required String? sourceKey,
    required String? comicId,
    required String? title,
    required VeneraCoveredItem? clue,
    required int nowMs,
  }) {
    final clueSql = clue != null
        ? 'favorite_folder = ?, favorite_target = ?, favorite_type = ?, '
        : '';
    final clueArgs = clue != null
        ? <Object?>[clue.favoriteFolder, clue.favoriteTarget, clue.favoriteType]
        : const <Object?>[];
    db.execute(
      'UPDATE $veneraMatchEntriesTable SET directory_name = ?, '
      'baseline_covered = ?, baseline_source_key = ?, '
      'baseline_comic_id = ?, baseline_title = ?, $clueSql'
      'state = ?, matched_source_key = NULL, matched_target = NULL, '
      'matched_comic_id = NULL, match_via = NULL, similarity = NULL, '
      'matched_meta_json = NULL, favorite_write_state = NULL, '
      'last_error_kind = NULL, last_error_message = NULL, '
      'matched_at = NULL, attempt_count = 0, updated_at = ? '
      'WHERE root_path = ? AND entry_id = ?',
      <Object?>[
        directoryName,
        covered ? 1 : 0,
        sourceKey,
        comicId,
        title,
        ...clueArgs,
        covered
            ? VeneraMatchState.covered.name
            : VeneraMatchState.uncovered.name,
        nowMs,
        root,
        row.entryId,
      ],
    );
  }

  /// 旧数据无可回放：按**当前行的 baseline** 重置到待匹配档（基线不变）。
  void _resetRowToBaseline(
    Database db, {
    required String root,
    required VeneraMatchEntry row,
    required int nowMs,
  }) {
    db.execute(
      'UPDATE $veneraMatchEntriesTable SET '
      'state = CASE WHEN baseline_covered != 0 THEN ? ELSE ? END, '
      'matched_source_key = NULL, matched_target = NULL, '
      'matched_comic_id = NULL, match_via = NULL, similarity = NULL, '
      'matched_meta_json = NULL, favorite_write_state = NULL, '
      'last_error_kind = NULL, last_error_message = NULL, '
      'matched_at = NULL, attempt_count = 0, updated_at = ? '
      'WHERE root_path = ? AND entry_id = ?',
      <Object?>[
        VeneraMatchState.covered.name,
        VeneraMatchState.uncovered.name,
        nowMs,
        root,
        row.entryId,
      ],
    );
  }

  void _deleteRow(Database db, String root, String entryId) {
    db.execute(
      'DELETE FROM $veneraMatchEntriesTable '
      'WHERE root_path = ? AND entry_id = ?',
      <Object?>[root, entryId],
    );
  }

  /// 内存里把一行视为「已重置回基线档」（只用于随后不再读该行的统计，不影响库）。
  VeneraMatchEntry _copyAsPending(VeneraMatchEntry row, int nowMs) {
    return VeneraMatchEntry(
      rootPath: row.rootPath,
      entryId: row.entryId,
      directoryName: row.directoryName,
      baselineCovered: row.baselineCovered,
      baselineSourceKey: row.baselineSourceKey,
      baselineComicId: row.baselineComicId,
      baselineTitle: row.baselineTitle,
      favoriteFolder: row.favoriteFolder,
      favoriteTarget: row.favoriteTarget,
      favoriteType: row.favoriteType,
      state: row.baselineCovered
          ? VeneraMatchState.covered
          : VeneraMatchState.uncovered,
      updatedAt: nowMs,
    );
  }
}

class _SyncCounts {
  final int added;
  final int refreshed;
  final int changed;
  final int reset;
  final int removed;
  final int replayed;
  final int replayFailed;
  final int keptMatched;
  final int pending;

  const _SyncCounts({
    required this.added,
    required this.refreshed,
    required this.changed,
    required this.reset,
    required this.removed,
    required this.replayed,
    required this.replayFailed,
    required this.keptMatched,
    required this.pending,
  });
}

String? _clean(String? value) {
  final text = value?.trim() ?? '';
  return text.isEmpty ? null : text;
}

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('${value ?? ''}') ?? 0;
}

/// [VeneraFavoriteUpdateMatchSync.syncAfterFavoriteUpdateDetailed] 的结果
/// （124 §124.18）。
///
/// 在「被标记行数」之外带上命中的放宽层级与未命中诊断，供调用方记真机日志；
/// 空根 / 查库异常与「真正未命中」用不同字段区分，避免把幂等补调误报成未命中。
class VeneraFavoriteUpdateSyncResult {
  /// 实际查询匹配库的结果；暂存根为空 / 查库异常时为 null。
  ///
  /// `VeneraFavoriteIdentityMatchResult` 里：`marked` = 被标成 matched 的行数；
  /// `tier` = 命中的放宽层级（null = 没命中）；`miss` = 未命中时的诊断。
  final VeneraFavoriteIdentityMatchResult? match;

  /// 暂存根为空（没导入过 venera / 读 root 失败）：没查匹配库，不算未命中。
  final bool noRoot;

  /// 查库过程抛异常（已吞掉，按 0 行处理）。
  final bool failed;

  const VeneraFavoriteUpdateSyncResult({
    this.match,
    this.noRoot = false,
    this.failed = false,
  });

  /// 被标记为 matched 的行数（0 = 没找到待匹配行 / 已处理过 / 空根 / 异常）。
  int get marked => match?.marked ?? 0;

  /// 本次是否标记了至少一行。
  bool get matched => marked > 0;

  /// 命中的层级；没命中 / 空根 / 异常时为 null。
  VeneraFavoriteIdentityMatchTier? get tier => match?.tier;

  /// 命中的是放宽后的兼容层（b/c：忽略 folder 或 type）。
  bool get usedFallback => match?.usedFallback ?? false;

  /// 真正未命中：有暂存根、查库成功、0 行被标，且同 target 连 matched / ignored 的
  /// 行都没有（收藏线索与匹配行对不上，或匹配库里还没有这个 target）。
  bool get isMiss => match?.isMiss ?? false;

  /// 幂等 0：同 target 已有 matched / ignored 的行，本次没有再标。不算未命中
  /// （自动更新成功后页面的幂等补调、用户已忽略的行都走这里）。
  bool get isAlreadyHandled => match?.isAlreadyHandled ?? false;
}

/// 收藏「更新信息」成功 → 匹配队列同步已匹配（124 §124.16 / §124.18）。
///
/// 只做「按收藏身份找待匹配行 → [VeneraMatchStore.markMatchedByFavoriteIdentityDetailed]」，
/// 不读 marks、不跑整轮基线对账、不写 download 行（回放由下次 warm-up 同步补写）。
/// 查找逐级放宽（三样全等 → 忽略 folder → 仅 target，命中即止），详见 store 方法文档。
///
/// 边界：
/// - 暂存根为空（没导入过 venera）/ 读取 prefs 失败 → 返回 0（`noRoot`），不碰匹配库；
/// - 匹配库里没有对应待匹配行 / 行已 matched / ignored → 返回 0，不建行；
/// - 任何异常吞掉返回 0（`failed`）：收藏信息已更新成功，不能被匹配队列的失败反噬。
class VeneraFavoriteUpdateMatchSync {
  VeneraFavoriteUpdateMatchSync({
    VeneraMatchStore? store,
    Future<String?> Function()? readRoot,
  })  : _store = store ?? VeneraMatchStore.instance,
        _readRoot = readRoot ?? readVeneraStagingRoot;

  final VeneraMatchStore _store;
  final Future<String?> Function() _readRoot;

  /// 返回被标记为 matched 的行数（0 = 没找到待匹配行 / 已标过 / 空根）。
  ///
  /// 原签名兼容版；需要命中层级 / 未命中诊断时用 [syncAfterFavoriteUpdateDetailed]。
  Future<int> syncAfterFavoriteUpdate({
    required String folder,
    required String favoriteTarget,
    required int favoriteType,
    required String matchedSourceKey,
    required String matchedTarget,
    required String matchedComicId,
    required String matchedMetaJson,
    VeneraFavoriteWriteState favoriteWriteState =
        VeneraFavoriteWriteState.updated,
  }) async {
    final result = await syncAfterFavoriteUpdateDetailed(
      folder: folder,
      favoriteTarget: favoriteTarget,
      favoriteType: favoriteType,
      matchedSourceKey: matchedSourceKey,
      matchedTarget: matchedTarget,
      matchedComicId: matchedComicId,
      matchedMetaJson: matchedMetaJson,
      favoriteWriteState: favoriteWriteState,
    );
    return result.marked;
  }

  /// 详细版 [syncAfterFavoriteUpdate]：除行数外带命中层级与未命中诊断（124 §124.18）。
  Future<VeneraFavoriteUpdateSyncResult> syncAfterFavoriteUpdateDetailed({
    required String folder,
    required String favoriteTarget,
    required int favoriteType,
    required String matchedSourceKey,
    required String matchedTarget,
    required String matchedComicId,
    required String matchedMetaJson,
    VeneraFavoriteWriteState favoriteWriteState =
        VeneraFavoriteWriteState.updated,
  }) async {
    try {
      final root = normalizeVeneraMatchRoot(await _readRoot() ?? '');
      if (root.isEmpty) {
        return const VeneraFavoriteUpdateSyncResult(noRoot: true);
      }
      final match = await _store.markMatchedByFavoriteIdentityDetailed(
        rootPath: root,
        favoriteFolder: folder,
        favoriteTarget: favoriteTarget,
        favoriteType: favoriteType,
        matchedSourceKey: matchedSourceKey,
        matchedTarget: matchedTarget,
        matchedComicId: matchedComicId,
        matchVia: VeneraMatchVia.favoriteUpdate,
        matchedMetaJson: matchedMetaJson,
        favoriteWriteState: favoriteWriteState,
      );
      return VeneraFavoriteUpdateSyncResult(match: match);
    } catch (_) {
      return const VeneraFavoriteUpdateSyncResult(failed: true);
    }
  }
}
