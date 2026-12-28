// venera 匹配队列的执行器（89 §14.4 / §14.6 T7.2–T7.5）。
//
// 职责：
// - 覆盖档：把导入基线的 sourceKey 归一成统一详情口径 → `fetchOnlineComicDetail`
//   → 写回（download 行 json + 收藏夹 4 字段）→ 写匹配表 state=matched；
//   详情失败（`failed`，如站点已删作品）再复用未覆盖档的反向搜索兜底（124.13）；
// - 未覆盖档：stripTitleNoise → 按标题语言的候选源顺序并发搜索 → 取最高分候选
//   （≥ 0.85）→ 详情 + 写回；
// - 手动指定：用户给的 sourceKey + target 走同一「详情 + 写回」入口（via=manual）；
// - 批量：`SourceTaskScheduler` 按**真实源 key** 分 lane（同源串行、不同源并发），
//   未覆盖档两阶段（搜索 → 详情+写回）；**先提交、后 await**（§14.13 M5）；
// - 重试：只有 `failed` / `writeFailed` 可重试（`_RetryableMatchFailure` →
//   scheduler `shouldRetry`）；其余分类直接落表、不重试；
// - 取消：置标志 + `cancelPending()`；任务边界检查标志抛 `SourceTaskCancelled`；
//   已完成写库保留、未开始保持原档、可续跑；
// - 手动 / 忽略 / 恢复 / 重新匹配（reset → 按 baseline 档重新执行）。
//
// 失败语义：
// - 失败类结果**不改 state**（store.recordFailure 只对 covered/uncovered 行生效），
//   只写 `last_error_*` 并把 `attempt_count` +1（每次真正尝试 +1，含重试）；
// - 取消不写错误、不计尝试；`ignored` / `matched` 行不会被批量处理；
// - 写回顺序：详情成功 → 写 download 行（失败 → writeFailed）→ 写收藏夹（只记
//   状态，不阻塞 matched）→ 一次 UPDATE 成 matched。

import 'dart:async';

import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/foundation/online_comic_detail.dart'
    show
        OnlineComicDetail,
        OnlineComicDetailFailureKind,
        OnlineComicDetailFetcher;
import 'package:picakeep/foundation/online_detail_info.dart'
    show fetchOnlineComicDetail;
import 'package:picakeep/foundation/source_task_scheduler.dart'
    show SourceTaskCancelled, SourceTaskScheduler;
import 'package:picakeep/foundation/venera_match_search.dart';
import 'package:picakeep/foundation/venera_match_source_key.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';
import 'package:picakeep/network/base_comic.dart' show BaseComic;
import 'package:picakeep/network/res.dart' show Res;

/// 单条匹配的结果（立即返回给页面 / 计入批量报告）。
class VeneraMatchSingleResult {
  final String entryId;
  final VeneraMatchOutcome outcome;

  /// 失败文案（成功 / 取消为 null）。
  final String? errorMessage;

  const VeneraMatchSingleResult({
    required this.entryId,
    required this.outcome,
    this.errorMessage,
  });
}

/// 批量范围。
enum VeneraMatchBatchScope {
  /// 覆盖档 + 未覆盖档的全部未匹配行（含失败 / 未找到的行 → 续跑也用它）。
  allUnmatched,

  /// 只补覆盖档。
  covered,

  /// 只搜未覆盖档。
  uncovered,

  /// 只重试上次是 `failed` / `writeFailed` 的未匹配行（不重跑 noMatch 等）。
  retryFailed,
}

/// 批量进度阶段。
enum VeneraMatchStage {
  /// 搜索未覆盖档（覆盖档的详情请求可与它并行）。
  searching,

  /// 拉取详情 + 写回。
  fetchingDetails,
}

/// 一次进度回调的快照。
class VeneraMatchProgress {
  final int completed;
  final int total;
  final VeneraMatchStage stage;
  final int activeSourceCount;
  final int pendingTaskCount;

  const VeneraMatchProgress({
    required this.completed,
    required this.total,
    required this.stage,
    required this.activeSourceCount,
    required this.pendingTaskCount,
  });
}

/// 一批匹配的汇总报告（页面「完成摘要」与单测用）。
class VeneraMatchBatchReport {
  final int total;
  final int success;
  final int notFound;
  final int unsupported;
  final int failed;
  final int cancelled;
  final bool cancelledByUser;
  final List<VeneraMatchSingleResult> results;

  const VeneraMatchBatchReport({
    required this.total,
    required this.success,
    required this.notFound,
    required this.unsupported,
    required this.failed,
    required this.cancelled,
    required this.cancelledByUser,
    required this.results,
  });

  factory VeneraMatchBatchReport.fromResults(
    List<VeneraMatchSingleResult> results, {
    required int total,
    required bool cancelledByUser,
  }) {
    var success = 0;
    var notFound = 0;
    var unsupported = 0;
    var failed = 0;
    var cancelled = 0;
    for (final result in results) {
      switch (result.outcome) {
        case VeneraMatchOutcome.success:
          success++;
        case VeneraMatchOutcome.noMatch:
        case VeneraMatchOutcome.noSearchableSource:
          notFound++;
        case VeneraMatchOutcome.invalidTarget:
        case VeneraMatchOutcome.unsupportedSource:
        case VeneraMatchOutcome.unsupportedDetail:
          unsupported++;
        case VeneraMatchOutcome.failed:
        case VeneraMatchOutcome.writeFailed:
          failed++;
        case VeneraMatchOutcome.cancelled:
          cancelled++;
        case VeneraMatchOutcome.replayFailed:
        case VeneraMatchOutcome.skipped:
          // 批量不会产出 replayFailed / skipped；真出现了也不归入任何摘要。
          break;
      }
    }
    return VeneraMatchBatchReport(
      total: total,
      success: success,
      notFound: notFound,
      unsupported: unsupported,
      failed: failed,
      cancelled: cancelled,
      cancelledByUser: cancelledByUser,
      results: List<VeneraMatchSingleResult>.unmodifiable(results),
    );
  }

  int get completed => results.length;

  /// 摘要文案：成功 N / 未找到 N / 不支持 N / 失败 N / 取消 M。
  String get summary =>
      '成功 $success / 未找到 $notFound / 不支持 $unsupported / 失败 $failed / 取消 $cancelled';
}

/// 可重试失败（携带给调用方的单条结果）；只在内部流转给调度器。
class _RetryableMatchFailure implements Exception {
  final VeneraMatchSingleResult result;

  const _RetryableMatchFailure(this.result);

  @override
  String toString() => 'retryable match failure: ${result.outcome.name}';
}

class _CoveredTarget {
  final VeneraMatchEntry entry;
  final String sourceKey;

  const _CoveredTarget({required this.entry, required this.sourceKey});
}

class _PendingDetail {
  final VeneraMatchEntry entry;
  final String sourceKey;
  final String target;
  final double similarity;

  const _PendingDetail({
    required this.entry,
    required this.sourceKey,
    required this.target,
    required this.similarity,
  });
}

class _SearchStageOutcome {
  final VeneraMatchSingleResult? result;
  final _PendingDetail? pending;

  const _SearchStageOutcome.result(VeneraMatchSingleResult this.result)
      : pending = null;
  const _SearchStageOutcome.pending(_PendingDetail this.pending)
      : result = null;
}

class _SourceSearchOutcome {
  final List<BaseComic>? comics;
  final String? errorMessage;
  final bool cancelled;

  const _SourceSearchOutcome.comics(List<BaseComic> this.comics)
      : errorMessage = null,
        cancelled = false;
  const _SourceSearchOutcome.error(String this.errorMessage)
      : comics = null,
        cancelled = false;
  const _SourceSearchOutcome.cancelled()
      : comics = null,
        errorMessage = null,
        cancelled = true;
}

/// 未覆盖档的搜索函数（测试注入）：给源 key 与剥离后的标题，返回该源第 1 页。
typedef VeneraMatchSearchFetcher = Future<Res<List<BaseComic>>> Function(
  String sourceKey,
  String strippedTitle,
);

/// 某搜索源此刻是否可用（启用 + 有搜索 + 登录满足；测试注入）。
typedef VeneraMatchSearchSourceUsable = bool Function(String sourceKey);

/// venera 匹配执行器。
///
/// 页面用默认构造（真实 store / writer / 统一详情入口）；测试注入假 fetcher、
/// 假搜索、假启用判断与临时库路径的 store。
class VeneraMatchRunner {
  VeneraMatchRunner({
    VeneraMatchStore? store,
    VeneraMatchWriter? writer,
    OnlineComicDetailFetcher? detailFetcher,
    VeneraMatchSearchFetcher? searchFetcher,
    VeneraMatchSearchSourceUsable? searchSourceUsable,
    bool Function(String detailSourceKey)? sourceEnabled,
    bool Function(String prefixedSourceKey)? jsSourceInstalled,
    String Function(String detailSourceKey)? sourceDisplayName,
    this.maxConcurrentSources = 3,
    this.retryLimit = 2,
    this.retryBaseDelay = const Duration(milliseconds: 200),
  })  : _store = store ?? VeneraMatchStore.instance,
        _writer = writer ?? VeneraMatchWriter(),
        _detailFetcher = detailFetcher,
        _searchFetcher = searchFetcher ?? _defaultSearchFetcher,
        _searchSourceUsable = searchSourceUsable ?? _defaultSearchSourceUsable,
        _sourceEnabled = sourceEnabled ?? defaultVeneraMatchSourceEnabled,
        _jsSourceInstalled =
            jsSourceInstalled ?? defaultVeneraJsSourceInstalled,
        _sourceDisplayName = sourceDisplayName ?? _defaultSourceDisplayName;

  final VeneraMatchStore _store;
  final VeneraMatchWriter _writer;
  final OnlineComicDetailFetcher? _detailFetcher;
  final VeneraMatchSearchFetcher _searchFetcher;
  final VeneraMatchSearchSourceUsable _searchSourceUsable;
  final bool Function(String detailSourceKey) _sourceEnabled;
  final bool Function(String prefixedSourceKey) _jsSourceInstalled;
  final String Function(String detailSourceKey) _sourceDisplayName;

  final int maxConcurrentSources;
  final int retryLimit;
  final Duration retryBaseDelay;

  bool _isRunning = false;
  bool _cancelled = false;
  SourceTaskScheduler? _scheduler;

  /// 是否有批量 / 单条正在执行（页面用来禁用按钮、拦截重复点击）。
  bool get isRunning => _isRunning;

  /// 是否已被请求取消（页面状态展示用）。
  bool get isCancelled => _cancelled;

  SourceTaskScheduler _createScheduler() => SourceTaskScheduler(
        maxConcurrentSources: maxConcurrentSources,
        retryLimit: retryLimit,
        retryBaseDelay: retryBaseDelay,
      );

  /// 请求取消：置标志 + 取消排队任务；进行中的任务自然结束。
  ///
  /// 取消后已完成写库的条目保留；未开始的保持原档；可再次触发续跑。
  void cancel() {
    _cancelled = true;
    _scheduler?.cancelPending();
  }

  // ── 单条入口 ───────────────────────────────────────────────────────────────

  /// 按当前状态匹配单条：覆盖档 → 详情（失败 → 搜索兜底 → 详情）；
  /// 未覆盖档 → 搜索 → 详情。
  ///
  /// 只对 `covered` / `uncovered` 行生效；已 matched / ignored / 不存在的行返回
  /// `skipped`（不写库、不发请求）。**并发运行中调用会抛 `StateError`**。
  Future<VeneraMatchSingleResult> matchEntry({
    required String rootPath,
    required String entryId,
    bool useCache = true,
  }) async {
    final entry = await _store.entry(rootPath: rootPath, entryId: entryId);
    if (entry == null ||
        (entry.state != VeneraMatchState.covered &&
            entry.state != VeneraMatchState.uncovered)) {
      return VeneraMatchSingleResult(
        entryId: entryId,
        outcome: VeneraMatchOutcome.skipped,
      );
    }
    if (_isRunning) throw StateError('匹配正在进行中，请稍候');
    _isRunning = true;
    _cancelled = false;
    final scheduler = _createScheduler();
    _scheduler = scheduler;
    try {
      if (entry.state == VeneraMatchState.covered) {
        final normalized = resolveVeneraDetailSourceKey(
          entry.baselineSourceKey,
          jsSourceInstalled: _jsSourceInstalled,
        );
        if (normalized == null) {
          return _finishFailure(
            entry,
            VeneraMatchOutcome.unsupportedSource,
            message: '来源不支持或未安装，需手动指定',
          );
        }
        // 必须 await：否则 `finally` 的 scheduler.dispose() 会在兜底搜索
        // 提交任务之前执行（Dart 的 finally 先于返回 Future 完成）。
        return await _runCoveredDetailStage(
          scheduler,
          entry,
          detailSourceKey: normalized,
          target: entry.baselineComicId ?? '',
          useCache: useCache,
        );
      }

      final stageOutcome = await _runSearchStage(scheduler, entry);
      final pending = stageOutcome.pending;
      if (pending == null) {
        return stageOutcome.result ??
            VeneraMatchSingleResult(
              entryId: entryId,
              outcome: VeneraMatchOutcome.cancelled,
            );
      }
      if (_cancelled) {
        return VeneraMatchSingleResult(
          entryId: entryId,
          outcome: VeneraMatchOutcome.cancelled,
        );
      }
      return await _executeWithScheduler(
        scheduler,
        entry: entry,
        laneKey: pending.sourceKey,
        task: () => _attemptDetailAndWrite(
          entry,
          detailSourceKey: pending.sourceKey,
          target: pending.target,
          via: VeneraMatchVia.auto,
          similarity: pending.similarity,
          useCache: useCache,
        ),
      );
    } finally {
      scheduler.dispose();
      _scheduler = null;
      _isRunning = false;
      _cancelled = false;
    }
  }

  /// 手动指定来源 + 作品 id：不搜索，走同一「详情 + 写回」入口（via=manual）。
  ///
  /// - [sourceKey] 是用户选的 `ComicSource.key`（内置小写或 `custom_js_<key>`）；
  ///   声明式源 / 未启用源 → `unsupportedSource`（不改 state）；
  /// - target 直接传统一详情入口（`resolveDetailTargetId` 接受的形态才行），
  ///   非法 → `invalidTarget`（不改 state）；
  /// - 可对已匹配行执行（重新指定）；失败不改 state、就地返回分类错误。
  Future<VeneraMatchSingleResult> manualMatch({
    required String rootPath,
    required String entryId,
    required String sourceKey,
    required String target,
  }) async {
    final entry = await _store.entry(rootPath: rootPath, entryId: entryId);
    if (entry == null) {
      return VeneraMatchSingleResult(
        entryId: entryId,
        outcome: VeneraMatchOutcome.skipped,
      );
    }
    if (_isRunning) throw StateError('匹配正在进行中，请稍候');
    _isRunning = true;
    _cancelled = false;
    final scheduler = _createScheduler();
    _scheduler = scheduler;
    try {
      final normalized = resolveVeneraDetailSourceKey(
        sourceKey,
        jsSourceInstalled: _jsSourceInstalled,
      );
      if (normalized == null) {
        return _finishFailure(
          entry,
          VeneraMatchOutcome.unsupportedSource,
          message: '不支持的来源，请重新选择',
        );
      }
      return await _executeWithScheduler(
        scheduler,
        entry: entry,
        laneKey: normalized,
        task: () => _attemptDetailAndWrite(
          entry,
          detailSourceKey: normalized,
          target: target.trim(),
          via: VeneraMatchVia.manual,
        ),
      );
    } finally {
      scheduler.dispose();
      _scheduler = null;
      _isRunning = false;
      _cancelled = false;
    }
  }

  /// 「重新匹配」：先回 baseline 档（清匹配字段 / 错误 / 尝试计数），再按档位执行一次。
  ///
  /// 失败时停在 baseline 档并记录错误（等于「回基线档 + 尝试」），不算已完成。
  /// **强制不走详情缓存**（`useCache: false`）：用户主动重新匹配，应当重新拉一次
  /// 详情，而不是在 5 分钟 TTL 内拿到同一个旧结果。
  Future<VeneraMatchSingleResult> rematchEntry({
    required String rootPath,
    required String entryId,
  }) async {
    if (_isRunning) throw StateError('匹配正在进行中，请稍候');
    final reset = await _store.resetToBaseline(
      rootPath: rootPath,
      entryId: entryId,
    );
    if (!reset) {
      return VeneraMatchSingleResult(
        entryId: entryId,
        outcome: VeneraMatchOutcome.skipped,
      );
    }
    return matchEntry(rootPath: rootPath, entryId: entryId, useCache: false);
  }

  /// 标记「不需要匹配」→ `ignored`（不计三档，清匹配字段与错误）。
  Future<bool> ignoreEntry({
    required String rootPath,
    required String entryId,
  }) {
    return _store.markIgnored(rootPath: rootPath, entryId: entryId);
  }

  /// 「重新加入匹配」：`ignored` → baseline 档（covered / uncovered）。
  Future<bool> restoreIgnored({
    required String rootPath,
    required String entryId,
  }) {
    return _store.restoreIgnored(rootPath: rootPath, entryId: entryId);
  }

  // ── 批量入口 ───────────────────────────────────────────────────────────────

  /// 批量匹配。固定一次条目快照；结束 / 取消后释放调度器。
  ///
  /// [scope] 决定处理哪些未匹配行；已 matched / ignored 的行永远不会被批量处理。
  /// 运行中重复调用抛 `StateError`（页面用 [isRunning] 拦截按钮）。
  Future<VeneraMatchBatchReport> runBatch({
    required String rootPath,
    VeneraMatchBatchScope scope = VeneraMatchBatchScope.allUnmatched,
    void Function(VeneraMatchProgress progress)? onProgress,
  }) async {
    if (_isRunning) throw StateError('匹配正在进行中，请稍候');
    _isRunning = true;
    _cancelled = false;
    final scheduler = _createScheduler();
    _scheduler = scheduler;

    final results = <VeneraMatchSingleResult>[];
    var completed = 0;
    var total = 0;
    var stage = VeneraMatchStage.fetchingDetails;

    void notify() {
      onProgress?.call(VeneraMatchProgress(
        completed: completed,
        total: total,
        stage: stage,
        activeSourceCount: scheduler.activeSourceCount,
        pendingTaskCount: scheduler.pendingTaskCount,
      ));
    }

    try {
      final all = await _store.listEntries(rootPath: rootPath);
      final targets = _selectTargets(all, scope);
      total = targets.length;
      if (total == 0) {
        return const VeneraMatchBatchReport(
          total: 0,
          success: 0,
          notFound: 0,
          unsupported: 0,
          failed: 0,
          cancelled: 0,
          cancelledByUser: false,
          results: <VeneraMatchSingleResult>[],
        );
      }

      final covered = <_CoveredTarget>[];
      final uncovered = <VeneraMatchEntry>[];
      for (final entry in targets) {
        if (entry.state == VeneraMatchState.covered) {
          final normalized = resolveVeneraDetailSourceKey(
            entry.baselineSourceKey,
            jsSourceInstalled: _jsSourceInstalled,
          );
          if (normalized == null) {
            // 归一失败不入队：直接 unsupportedSource（不重试）。
            final result = await _finishFailure(
              entry,
              VeneraMatchOutcome.unsupportedSource,
              message: '来源不支持或未安装，需手动指定',
            );
            results.add(result);
            completed++;
          } else {
            covered.add(_CoveredTarget(entry: entry, sourceKey: normalized));
          }
        } else {
          uncovered.add(entry);
        }
      }

      stage = uncovered.isNotEmpty
          ? VeneraMatchStage.searching
          : VeneraMatchStage.fetchingDetails;
      notify();

      final pendingDetails = <_PendingDetail>[];
      final futures = <Future<void>>[];

      // 覆盖档：每条提交「详情 + 写回（失败后标题反搜兜底）」任务
      // （详情 lane = 归一后的详情源 key；兜底搜索/候选详情各自按真实源 key 入队）。
      for (final target in covered) {
        futures.add(
          _runCoveredDetailStage(
            scheduler,
            target.entry,
            detailSourceKey: target.sourceKey,
            target: target.entry.baselineComicId ?? '',
          ).then((result) {
            results.add(result);
            completed++;
            notify();
          }),
        );
      }

      // 未覆盖档阶段 1「搜索」：先提交、后 await（M5）。每条 entry 的可用候选源
      // 任务一次性全部提交进 scheduler；同源串行、不同源并发。
      for (final entry in uncovered) {
        futures.add(
          _runSearchStage(scheduler, entry).then((outcome) {
            final pending = outcome.pending;
            if (pending != null) {
              // 命中的详情任务在阶段 2 统一提交；此时不增加 completed。
              pendingDetails.add(pending);
            } else {
              results.add(outcome.result!);
              completed++;
              notify();
            }
          }),
        );
      }

      await Future.wait(futures);

      if (pendingDetails.isNotEmpty) {
        if (_cancelled) {
          // 取消后不再提交阶段 2 的详情任务：命中的条目保持待匹配档（不算失败）。
          for (final pending in pendingDetails) {
            results.add(VeneraMatchSingleResult(
              entryId: pending.entry.entryId,
              outcome: VeneraMatchOutcome.cancelled,
            ));
            completed++;
          }
          notify();
        } else {
          stage = VeneraMatchStage.fetchingDetails;
          notify();
          // 未覆盖档阶段 2「详情 + 写回」：同样先提交后 await，跨源并发、
          // 同源由 scheduler 串行（lane = 采纳的详情源 key）。
          final detailFutures = <Future<void>>[];
          for (final pending in pendingDetails) {
            detailFutures.add(
              _executeWithScheduler(
                scheduler,
                entry: pending.entry,
                laneKey: pending.sourceKey,
                task: () => _attemptDetailAndWrite(
                  pending.entry,
                  detailSourceKey: pending.sourceKey,
                  target: pending.target,
                  via: VeneraMatchVia.auto,
                  similarity: pending.similarity,
                ),
              ).then((result) {
                results.add(result);
                completed++;
                notify();
              }),
            );
          }
          await Future.wait(detailFutures);
        }
      }

      return VeneraMatchBatchReport.fromResults(
        results,
        total: total,
        cancelledByUser: _cancelled,
      );
    } finally {
      scheduler.dispose();
      _scheduler = null;
      _isRunning = false;
      _cancelled = false;
    }
  }

  // ── 批量 / 单条共用的执行核心 ──────────────────────────────────────────────

  List<VeneraMatchEntry> _selectTargets(
    List<VeneraMatchEntry> all,
    VeneraMatchBatchScope scope,
  ) {
    switch (scope) {
      case VeneraMatchBatchScope.allUnmatched:
        return all.where((entry) => entry.isPending).toList(growable: false);
      case VeneraMatchBatchScope.covered:
        return all
            .where((entry) => entry.state == VeneraMatchState.covered)
            .toList(growable: false);
      case VeneraMatchBatchScope.uncovered:
        return all
            .where((entry) => entry.state == VeneraMatchState.uncovered)
            .toList(growable: false);
      case VeneraMatchBatchScope.retryFailed:
        return all
            .where((entry) =>
                entry.isPending &&
                (entry.lastErrorKind == VeneraMatchOutcome.failed ||
                    entry.lastErrorKind == VeneraMatchOutcome.writeFailed))
            .toList(growable: false);
    }
  }

  /// 经 scheduler 执行一个详情 + 写回任务：同源串行、不同源并发、可重试、可取消。
  Future<VeneraMatchSingleResult> _executeWithScheduler(
    SourceTaskScheduler scheduler, {
    required VeneraMatchEntry entry,
    required String laneKey,
    required Future<VeneraMatchSingleResult> Function() task,
  }) async {
    try {
      return await scheduler.run<VeneraMatchSingleResult>(
        laneKey,
        task,
        shouldRetry: (error) => error is _RetryableMatchFailure,
      );
    } on _RetryableMatchFailure catch (failure) {
      return failure.result;
    } on SourceTaskCancelled {
      return VeneraMatchSingleResult(
        entryId: entry.entryId,
        outcome: VeneraMatchOutcome.cancelled,
      );
    } catch (error) {
      // 非预期的异常（不应发生；兜底按 failed 记一次，不让整批挂掉）。
      final message = '匹配失败：$error';
      if (entry.isPending) {
        await _store.recordFailure(
          rootPath: entry.rootPath,
          entryId: entry.entryId,
          outcome: VeneraMatchOutcome.failed,
          message: message,
        );
      }
      return VeneraMatchSingleResult(
        entryId: entry.entryId,
        outcome: VeneraMatchOutcome.failed,
        errorMessage: message,
      );
    }
  }

  /// 覆盖档：先按导入基线 target 拉详情 + 写回；`failed` 时用该条目的**对应源**
  /// 反搜兜底（124.13 引入「标题去噪 → 相似度搜索」；124.19 收窄为只搜对应源）。
  ///
  /// 用户 12-26 真机：绅士收藏（JS 源 custom_js_wnacg）aid=401354 站点已删 →
  /// `TypeError: cannot read property 'text' of null` → `详情获取失败`；用户问
  /// 「可是那不是绅士源吗？在对应的源也不行？」，随后澄清「不是，只使用对应的源
  /// 啊，指定源什么的，手动匹配就行了」→ 兜底搜索只把**归一后的详情源**
  /// （[detailSourceKey]，内置小写 key 或 `custom_js_<key>`）交给
  /// `_runSearchStage` 当唯一候选：不夹带内置 4 源，也不扩散到其它 JS 源。
  /// 对应源搜不到 / 不可用 → 保留原详情失败，交「指定源 / 手动匹配」。
  /// 反搜本身仍复用未覆盖档同一套 `stripTitleNoise → titleSimilarity`
  /// （`venera_match_search.dart`），不新增规则；JS 源走它自己的 `searchPageData`
  /// （`createSession` + 默认 `jsOptions`，见 `veneraSearchFirstPage`）。
  ///
  /// 边界：
  /// - 只有详情结果是 [VeneraMatchOutcome.failed]（详情加载失败，含站点已删 /
  ///   JS `loadInfo` 抛错）才兜底；
  ///   `invalidTarget` / `unsupportedSource` / `unsupportedDetail`（源本身不支持）/
  ///   `writeFailed`（已拿到详情，是写回坏了，重搜没有意义）/ `cancelled` 都不兜底；
  /// - 兜底搜索在详情任务（含调度器重试）结束、lane 让出**之后**才提交：若在
  ///   详情 task 内嵌套 `_runSearchStage`，会在同一 `sourceKey` lane 上等自己的
  ///   链尾而死锁（见 `SourceTaskScheduler.run`）；124.19 起兜底候选就是同一个
  ///   对应源，这条约束更直接（必为同 lane，必须等详情任务让出）；
  /// - 兜底搜索不写失败记录（`recordFailures: false`）：搜索没命中时**原样返回
  ///   原来的详情失败结果**（分类 / 文案 / `attempt_count` 均保持第一次详情失败），
  ///   不能把「详情获取失败」覆盖成含糊的 noMatch；state 仍为 covered，可重试；
  /// - 搜索命中：用对应源 + 候选 target 走同一 `_attemptDetailAndWrite`
  ///   （via=auto、similarity=搜索相似度，与未覆盖档命中口径一致）；候选详情
  ///   失败时返回该次失败的真实分类（不吞成 noMatch）；
  /// - 兜底过程中被取消 → cancelled（不改 state / 不覆盖已有失败记录）。
  Future<VeneraMatchSingleResult> _runCoveredDetailStage(
    SourceTaskScheduler scheduler,
    VeneraMatchEntry entry, {
    required String detailSourceKey,
    required String target,
    bool useCache = true,
  }) async {
    final coveredResult = await _executeWithScheduler(
      scheduler,
      entry: entry,
      laneKey: detailSourceKey,
      task: () => _attemptDetailAndWrite(
        entry,
        detailSourceKey: detailSourceKey,
        target: target,
        via: VeneraMatchVia.covered,
        useCache: useCache,
      ),
    );
    if (coveredResult.outcome != VeneraMatchOutcome.failed || _cancelled) {
      return coveredResult;
    }

    final stageOutcome = await _runSearchStage(
      scheduler,
      entry,
      recordFailures: false,
      // 124.19：兜底只用该条目的对应源（归一后的 detailSourceKey），不夹带内置 4 源。
      detailSourceKey: detailSourceKey,
    );
    if (_cancelled ||
        stageOutcome.result?.outcome == VeneraMatchOutcome.cancelled) {
      return VeneraMatchSingleResult(
        entryId: entry.entryId,
        outcome: VeneraMatchOutcome.cancelled,
      );
    }
    final pending = stageOutcome.pending;
    if (pending == null) {
      // 搜索没命中（空标题 / 无可用源 / 全源失败 / 低于阈值）：保留原详情失败。
      return coveredResult;
    }

    return _executeWithScheduler(
      scheduler,
      entry: entry,
      laneKey: pending.sourceKey,
      task: () => _attemptDetailAndWrite(
        entry,
        detailSourceKey: pending.sourceKey,
        target: pending.target,
        via: VeneraMatchVia.auto,
        similarity: pending.similarity,
        useCache: useCache,
      ),
    );
  }

  /// 记录一次失败（不改 state），并在可重试时抛给调度器。
  ///
  /// 每次调用（= 每次真正尝试）都会 `attempt_count += 1`（含调度器重试）。
  /// [record] 为 false 时只构造结果、不写表：覆盖档兜底的探测搜索失败时用，
  /// 避免把原来的详情失败记录覆盖成 noMatch / 多计一次尝试。
  Future<VeneraMatchSingleResult> _finishFailure(
    VeneraMatchEntry entry,
    VeneraMatchOutcome outcome, {
    String? message,
    bool retryable = false,
    bool record = true,
  }) async {
    final rawMessage = message?.trim() ?? '';
    final text = rawMessage.isNotEmpty ? rawMessage : outcome.label;
    if (record && outcome.isError) {
      await _store.recordFailure(
        rootPath: entry.rootPath,
        entryId: entry.entryId,
        outcome: outcome,
        message: text,
      );
    }
    final result = VeneraMatchSingleResult(
      entryId: entry.entryId,
      outcome: outcome,
      errorMessage: text,
    );
    if (retryable && outcome.retryable) {
      throw _RetryableMatchFailure(result);
    }
    return result;
  }

  /// 详情 + 写回 + 置 matched（覆盖档 / 搜索命中 / 手动指定共用）。
  Future<VeneraMatchSingleResult> _attemptDetailAndWrite(
    VeneraMatchEntry entry, {
    required String detailSourceKey,
    required String target,
    required VeneraMatchVia via,
    double? similarity,
    bool useCache = true,
  }) async {
    if (_cancelled) throw const SourceTaskCancelled();
    // 停用源 / 未注册源前置拦截（统一详情入口本身不看启用开关）。
    if (!_sourceEnabled(detailSourceKey)) {
      return _finishFailure(
        entry,
        VeneraMatchOutcome.unsupportedSource,
        message: '来源未启用或不可用，需手动指定',
      );
    }
    final fetched = await fetchOnlineComicDetail(
      sourceKey: detailSourceKey,
      target: target,
      detailFetcher: _detailFetcher,
      useCache: useCache,
      writeCache: true,
    );
    final detail = fetched.detail;
    if (detail == null || !fetched.isSuccess) {
      final outcome = switch (fetched.failureKind) {
        OnlineComicDetailFailureKind.invalidTarget =>
          VeneraMatchOutcome.invalidTarget,
        OnlineComicDetailFailureKind.unsupportedSource =>
          VeneraMatchOutcome.unsupportedSource,
        OnlineComicDetailFailureKind.unsupportedDetail =>
          VeneraMatchOutcome.unsupportedDetail,
        _ => VeneraMatchOutcome.failed,
      };
      return _finishFailure(
        entry,
        outcome,
        message: fetched.errorMessage ?? outcome.label,
        retryable: outcome.retryable,
      );
    }

    return _writeBackAndMarkMatched(
      entry,
      detail,
      via: via,
      similarity: similarity,
    );
  }

  /// 写回两步 + 匹配表置 matched（顺序固定，见文件头）。
  Future<VeneraMatchSingleResult> _writeBackAndMarkMatched(
    VeneraMatchEntry entry,
    OnlineComicDetail detail, {
    required VeneraMatchVia via,
    double? similarity,
  }) async {
    final sourceName = _sourceDisplayName(detail.sourceKey);
    final writeback =
        veneraMatchWritebackForDetail(detail, sourceName: sourceName);
    final written = _writer.writeDownload(
      rootPath: entry.rootPath,
      entryId: entry.entryId,
      writeback: writeback,
    );
    if (!written.ok) {
      return _finishFailure(
        entry,
        VeneraMatchOutcome.writeFailed,
        message: written.errorMessage ?? '写回下载记录失败',
        retryable: true,
      );
    }
    // 收藏夹写回：wireless 线索 → skipped；missing / failed 不阻塞 matched。
    final favoriteState =
        await _writer.writeFavoriteForEntry(entry: entry, detail: detail);
    final meta = veneraMatchMetaFromDetail(detail, sourceName: sourceName);
    final ok = await _store.markMatched(
      rootPath: entry.rootPath,
      entryId: entry.entryId,
      matchedSourceKey: detail.sourceKey,
      matchedTarget: detail.target,
      matchedComicId: detail.id,
      matchVia: via,
      similarity: similarity,
      matchedMetaJson: meta.encode(),
      favoriteWriteState: favoriteState,
    );
    if (!ok) {
      return _finishFailure(
        entry,
        VeneraMatchOutcome.writeFailed,
        message: '写回匹配状态失败：记录可能已被删除',
        retryable: true,
      );
    }
    return VeneraMatchSingleResult(
      entryId: entry.entryId,
      outcome: VeneraMatchOutcome.success,
    );
  }

  /// 未覆盖档 / 覆盖档失败兜底：搜索阶段。返回「命中 → pending（待阶段 2
  /// 提交详情）」或直接结果。
  ///
  /// [recordFailures] 为 false 时不写 `last_error_*` / 不增加 `attempt_count`，
  /// 只返回本次探测结果（覆盖档兜底用：搜索没命中必须保留原详情失败记录）。
  ///
  /// [detailSourceKey]（124.19）：非空 = 覆盖档详情失败兜底，候选源**只有该条目的
  /// 对应源**（`veneraSearchCandidateSourceKeys` 传 `detailSourceKey`）——内置小写
  /// key 或 `custom_js_<key>`（如 `custom_js_wnacg`）；对应源不可用 / 搜不到时返回
  /// result，调用方保留原详情失败，交「指定源 / 手动匹配」。为空 = 未覆盖档：
  /// 仍按标题语言排内置 4 源，原行为不变。
  Future<_SearchStageOutcome> _runSearchStage(
    SourceTaskScheduler scheduler,
    VeneraMatchEntry entry, {
    bool recordFailures = true,
    String? detailSourceKey,
  }) async {
    if (_cancelled) {
      return _SearchStageOutcome.result(VeneraMatchSingleResult(
        entryId: entry.entryId,
        outcome: VeneraMatchOutcome.cancelled,
      ));
    }
    final stripped = stripVeneraTitleForSearch(entry.directoryName);
    // 124.20：搜索词仍是上面的去噪短词（能搜出很多结果），但**打分**改用
    // 「除 (N) 标号以外的整串标题」的全量相似度 —— 短词分会把所有含同名短词的
    // 候选都打成 1.0（并列、选错）；全量分才分得开（30 真机：1.0 vs 0.52）。
    final fullTitle = veneraSearchScoreTitle(entry.directoryName);
    if (stripped.isEmpty) {
      // 剥成空 → 无法反查；留在未覆盖（noMatch，不算网络失败）。
      return _SearchStageOutcome.result(await _finishFailure(
        entry,
        VeneraMatchOutcome.noMatch,
        message: '标题难以辨认，需手动指定',
        record: recordFailures,
      ));
    }

    final ordered = veneraSearchCandidateSourceKeys(
      stripped,
      detailSourceKey: detailSourceKey,
    );
    final available = <String>[];
    for (final key in ordered) {
      if (_searchSourceUsable(key)) available.add(key);
    }
    if (available.isEmpty) {
      return _SearchStageOutcome.result(await _finishFailure(
        entry,
        VeneraMatchOutcome.noSearchableSource,
        message: '没有可用的搜索来源（检查是否启用/登录）',
        record: recordFailures,
      ));
    }

    // M5：先提交、后 await —— 本条 entry 的可用候选源任务全部先提交进 scheduler，
    // 再统一 await；同源串行 / 不同源并发（D12）。
    final futures = <Future<_SourceSearchOutcome>>[];
    for (final key in available) {
      futures.add(_submitSearchTask(scheduler, key, stripped));
    }
    final outcomes = await Future.wait(futures);

    if (_cancelled) {
      return _SearchStageOutcome.result(VeneraMatchSingleResult(
        entryId: entry.entryId,
        outcome: VeneraMatchOutcome.cancelled,
      ));
    }

    var anySuccess = false;
    var anyError = false;
    var anyCancelled = false;
    // 按候选源顺序采纳第一个命中的源（命中即停）；每源内取最高分候选。
    for (var i = 0; i < available.length; i++) {
      final outcome = outcomes[i];
      if (outcome.cancelled) {
        anyCancelled = true;
        continue;
      }
      final comics = outcome.comics;
      if (comics == null) {
        anyError = true;
        continue;
      }
      anySuccess = true;
      final match = pickVeneraSearchCandidate(
        stripped,
        comics,
        fullTitle: fullTitle,
      );
      if (match != null) {
        return _SearchStageOutcome.pending(_PendingDetail(
          entry: entry,
          sourceKey: available[i],
          target: match.comic.id,
          similarity: match.similarity,
        ));
      }
    }

    if (anySuccess) {
      return _SearchStageOutcome.result(await _finishFailure(
        entry,
        VeneraMatchOutcome.noMatch,
        message: '未找到相似的作品，需手动指定',
        record: recordFailures,
      ));
    }
    if (anyError) {
      // 搜索阶段不在 scheduler.run 的任务内，**不抛**可重试异常（无外层重试）；
      // 落表为 failed 后，下次「匹配」/「仅重试失败」会再跑。
      return _SearchStageOutcome.result(await _finishFailure(
        entry,
        VeneraMatchOutcome.failed,
        message: '搜索失败，请重试',
        record: recordFailures,
      ));
    }
    if (anyCancelled) {
      return _SearchStageOutcome.result(VeneraMatchSingleResult(
        entryId: entry.entryId,
        outcome: VeneraMatchOutcome.cancelled,
      ));
    }
    return _SearchStageOutcome.result(await _finishFailure(
      entry,
      VeneraMatchOutcome.noSearchableSource,
      message: '没有可用的搜索来源（检查是否启用/登录）',
      record: recordFailures,
    ));
  }

  Future<_SourceSearchOutcome> _submitSearchTask(
    SourceTaskScheduler scheduler,
    String sourceKey,
    String strippedTitle,
  ) async {
    try {
      return await scheduler.run<_SourceSearchOutcome>(
        sourceKey,
        () async {
          if (_cancelled) throw const SourceTaskCancelled();
          return _searchOneSource(sourceKey, strippedTitle);
        },
        // 搜索单源错误不重试（继续下一源）；只有取消/未预期异常会抛出来。
        shouldRetry: (_) => false,
      );
    } on SourceTaskCancelled {
      return const _SourceSearchOutcome.cancelled();
    } catch (error) {
      return _SourceSearchOutcome.error('$error');
    }
  }

  Future<_SourceSearchOutcome> _searchOneSource(
    String sourceKey,
    String strippedTitle,
  ) async {
    try {
      final result = await _searchFetcher(sourceKey, strippedTitle);
      if (result.error) {
        return _SourceSearchOutcome.error(result.errorMessageWithoutNull);
      }
      return _SourceSearchOutcome.comics(
        result.dataOrNull ?? const <BaseComic>[],
      );
    } catch (error) {
      return _SourceSearchOutcome.error('$error');
    }
  }
}

String _defaultSourceDisplayName(String detailSourceKey) {
  final source = ComicSource.find(detailSourceKey);
  return source?.name ?? detailSourceKey;
}

Future<Res<List<BaseComic>>> _defaultSearchFetcher(
  String sourceKey,
  String strippedTitle,
) async {
  final source = ComicSource.find(sourceKey);
  if (source == null) {
    return const Res<List<BaseComic>>.error('来源未安装');
  }
  return veneraSearchFirstPage(source, strippedTitle);
}

bool _defaultSearchSourceUsable(String sourceKey) {
  final source = ComicSource.find(sourceKey);
  if (source == null) return false;
  return veneraSearchSourceUsable(source);
}
