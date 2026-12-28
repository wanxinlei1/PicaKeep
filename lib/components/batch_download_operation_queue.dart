import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/batch_download_session.dart';

/// 桥接层内部阶段：同一 `targetKey` 在准备阶段与提交阶段可以各有一条任务。
enum _OperationQueueBindingPhase { preparation, submission }

/// 把 [BatchDownloadSession] 的逐项状态投影成 [OperationQueueController] 任务。
///
/// 这是 5 页多选共用的唯一投影逻辑（53 号计划 §7 B1）。边界：
/// - 只读 session 的公开快照（[BatchDownloadSession.selections] /
///   [BatchDownloadSession.preparationError] 等），不改会话语义、不调用
///   `retryPreparation`（重试 = 取消选中再重新选中）；
/// - 桥接层用 `(targetKey, phase)` 自己去重，控制器不做阶段语义；
/// - 所有同步都推迟到帧后合并，避免 build 期 `notifyListeners` 抛错；
/// - `dispose` 只退订，不销毁页面持有的队列控制器。
class BatchDownloadOperationQueueBinding extends StatefulWidget {
  const BatchDownloadOperationQueueBinding({
    super.key,
    required this.session,
    required this.queue,
    required this.child,
  });

  final BatchDownloadSession session;
  final OperationQueueController queue;
  final Widget child;

  @override
  State<BatchDownloadOperationQueueBinding> createState() =>
      _BatchDownloadOperationQueueBindingState();
}

class _BatchDownloadOperationQueueBindingState
    extends State<BatchDownloadOperationQueueBinding> {
  /// key -> 该 key 当前所有仍在模型中的任务 id（准备 + 提交）。
  final Map<String, Set<int>> _taskIdsByKey = <String, Set<int>>{};

  /// 阶段去重：同一 key 同一阶段只允许一条任务（54 号 S13）。
  final Map<String, int> _preparationTaskIds = <String, int>{};
  final Map<String, int> _submissionTaskIds = <String, int>{};

  /// 本次提交开始时各 key 已有的 error 快照：用于区分「上次提交遗留的错误」
  /// 与「本次提交新产生的错误」，避免重试时新任务被旧错误秒判失败。
  final Map<String, String?> _submissionErrorAtStart = <String, String?>{};

  /// 准备阶段最近一次投影的 session 状态。
  ///
  /// 它独立于任务 id 存活：完成项 2s 后自动退场、id 被清理后，会话仍可能是
  /// `ready`，没有这份记录就会反复重建「信息已获取」任务。
  final Map<String, BatchDownloadPreparationState> _preparationProjection =
      <String, BatchDownloadPreparationState>{};

  /// 提交阶段覆盖过的 key：退出提交后不再补播准备阶段的完成通知。
  final Set<String> _suppressedPreparationKeys = <String>{};

  bool _wasSubmitting = false;
  bool _syncScheduled = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_sync);
    _scheduleSync();
  }

  @override
  void didUpdateWidget(covariant BatchDownloadOperationQueueBinding oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.session, widget.session)) {
      oldWidget.session.removeListener(_sync);
      _dismissTrackedTasks(oldWidget.queue);
      _preparationTaskIds.clear();
      _submissionTaskIds.clear();
      _submissionErrorAtStart.clear();
      _preparationProjection.clear();
      _suppressedPreparationKeys.clear();
      _wasSubmitting = false;
      widget.session.addListener(_sync);
      _scheduleSync();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    widget.session.removeListener(_sync);
    super.dispose();
  }

  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncScheduled = false;
      if (mounted) _syncNow();
    });
  }

  void _sync() {
    if (!mounted || _disposed) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _scheduleSync();
      return;
    }
    _syncNow();
  }

  void _syncNow() {
    if (!mounted || _disposed) return;
    _pruneStaleTaskIds();

    final selections = widget.session.selections;
    final current = <String, BatchDownloadSelection>{
      for (final selection in selections) selection.key: selection,
    };
    final submitting = widget.session.isSubmitting;
    final leavingSubmission = _wasSubmitting && !submitting;
    final submissionActive = submitting || _wasSubmitting;

    // 提交过程中 session.cancel()：会话已清空但 enqueueAll 还没退出 submitting。
    // 这时不能按「提交成功移除 key」结算，必须逐条退场（含等待/失败）。
    if (submitting && !widget.session.isActive) {
      _dismissTrackedTasks(widget.queue);
      _preparationTaskIds.clear();
      _submissionTaskIds.clear();
      _submissionErrorAtStart.clear();
      _preparationProjection.clear();
      _suppressedPreparationKeys.clear();
      _wasSubmitting = false;
      return;
    }

    if (submitting && !_wasSubmitting) {
      _beginSubmission(current);
    }

    if (!submissionActive) {
      for (final selection in selections) {
        _applyPreparation(selection);
      }
    }

    if (submissionActive) {
      _syncSubmission(current);
    }

    _removeGoneKeys(current, submissionActive: submissionActive);

    if (leavingSubmission) {
      _finishSubmission(current);
    }

    _wasSubmitting = submitting;
  }

  /// 清理已被控制器删除（完成项 2s 退场后）的 id，防止旧 id 残留。
  void _pruneStaleTaskIds() {
    for (final key in _taskIdsByKey.keys.toList()) {
      final ids = _taskIdsByKey[key]!;
      ids.removeWhere((id) => widget.queue.statusOf(id) == null);
      if (ids.isEmpty) {
        _taskIdsByKey.remove(key);
      }
      final preparationId = _preparationTaskIds[key];
      if (preparationId != null && !ids.contains(preparationId)) {
        _preparationTaskIds.remove(key);
      }
      final submissionId = _submissionTaskIds[key];
      if (submissionId != null && !ids.contains(submissionId)) {
        _submissionTaskIds.remove(key);
      }
    }
  }

  void _applyPreparation(BatchDownloadSelection selection) {
    final key = selection.key;
    final state = selection.state;

    if (state == BatchDownloadPreparationState.preparing) {
      // 重新进入准备阶段（取消选中后重新选中）：旧任务退场，新任务等待。
      _suppressedPreparationKeys.remove(key);
      final projected = _preparationProjection[key];
      if (projected != BatchDownloadPreparationState.preparing) {
        final oldId = _preparationTaskIds.remove(key);
        if (oldId != null) {
          _dismissTaskOnly(key, oldId);
        }
        _preparationProjection[key] = BatchDownloadPreparationState.preparing;
        _beginPreparationTask(key, selection.title);
        return;
      }
      if (_preparationTaskIds[key] == null) {
        // 任务被外部清理但会话仍在准备：重新挂一条等待，避免桥接失明。
        _beginPreparationTask(key, selection.title);
      }
      return;
    }

    if (_suppressedPreparationKeys.contains(key)) return;

    if (state == BatchDownloadPreparationState.ready) {
      final projected = _preparationProjection[key];
      if (projected == null) {
        _preparationProjection[key] = BatchDownloadPreparationState.ready;
        final id = _beginPreparationTask(key, selection.title);
        _completeTask(key, id, selection.title);
        return;
      }
      if (projected == BatchDownloadPreparationState.preparing) {
        _preparationProjection[key] = BatchDownloadPreparationState.ready;
        final id = _preparationTaskIds[key];
        if (id != null) _completeTask(key, id, selection.title);
      }
      return;
    }

    // 124.25：准备阶段跳过（如本地已下载）→ 完成态 ✓（非失败），正文用跳过
    // 文案（`已下载，跳过`），2s 后自动退场；不再走下面的 failed 投影。
    if (state == BatchDownloadPreparationState.skipped) {
      final skipText = selection.skipMessage ?? '已跳过';
      final projected = _preparationProjection[key];
      if (projected == null) {
        _preparationProjection[key] = BatchDownloadPreparationState.skipped;
        final id = _beginPreparationTask(key, skipText);
        _completeTask(key, id, skipText);
        return;
      }
      if (projected == BatchDownloadPreparationState.preparing) {
        _preparationProjection[key] = BatchDownloadPreparationState.skipped;
        final id = _preparationTaskIds[key];
        if (id != null) _completeTask(key, id, skipText);
      }
      return;
    }

    // failed
    final projected = _preparationProjection[key];
    if (projected == null ||
        projected == BatchDownloadPreparationState.preparing) {
      _preparationProjection[key] = BatchDownloadPreparationState.failed;
      var id = _preparationTaskIds[key];
      if (id == null || widget.queue.statusOf(id) == null) {
        id = _beginPreparationTask(key, selection.title);
      }
      _failTask(
        key,
        id,
        _failureText(selection),
        widget.session.preparationError(key) ?? selection.error,
      );
      return;
    }
    if (projected == BatchDownloadPreparationState.failed &&
        _preparationTaskIds[key] == null) {
      // 失败任务被程序化关闭但会话仍失败：补一条常驻项，保证失败可见。
      final id = _beginPreparationTask(key, selection.title);
      _failTask(
        key,
        id,
        _failureText(selection),
        widget.session.preparationError(key) ?? selection.error,
      );
    }
  }

  int _beginPreparationTask(String key, String title) {
    final id = widget.queue.begin(text: title, targetKey: key);
    _registerTask(key, id, _OperationQueueBindingPhase.preparation);
    return id;
  }

  void _beginSubmission(Map<String, BatchDownloadSelection> current) {
    // 1. 收起准备阶段未结束（等待/完成）的条目；失败条目保留常驻。
    for (final key in _preparationTaskIds.keys.toList()) {
      final id = _preparationTaskIds[key]!;
      final status = widget.queue.statusOf(id);
      if (status == OperationQueueStatus.failed) continue;
      if (status != null) {
        widget.queue.dismiss(id);
      }
      _taskIdsByKey[key]?.remove(id);
      _preparationTaskIds.remove(key);
    }

    // 2. 上一次提交遗留的失败任务由本次提交任务替代，避免同 key 叠加。
    for (final entry in _submissionTaskIds.entries.toList()) {
      final id = entry.value;
      if (widget.queue.statusOf(id) != null) {
        widget.queue.dismiss(id);
      }
      _taskIdsByKey[entry.key]?.remove(id);
    }
    _submissionTaskIds.clear();
    _submissionErrorAtStart.clear();

    // 3. 当前所有非 failed 的 key 逐条新建提交任务；preparing 也先挂等待，
    //    enqueueAll 会等它。
    for (final selection in current.values) {
      if (selection.state == BatchDownloadPreparationState.failed) continue;
      // 跳过项（已下载）用跳过文案作提交任务正文；其余仍用作品名，失败时再换短原因。
      final taskText =
          selection.state == BatchDownloadPreparationState.skipped
              ? (selection.skipMessage ?? '已跳过')
              : selection.title;
      final id = widget.queue.begin(
        text: taskText,
        targetKey: selection.key,
      );
      _registerTask(selection.key, id, _OperationQueueBindingPhase.submission);
      _submissionErrorAtStart[selection.key] = selection.error;
      _preparationProjection.remove(selection.key);
      _suppressedPreparationKeys.add(selection.key);
    }
  }

  void _syncSubmission(Map<String, BatchDownloadSelection> current) {
    for (final entry in _submissionTaskIds.entries.toList()) {
      final key = entry.key;
      final id = entry.value;
      final status = widget.queue.statusOf(id);
      if (status == null) {
        _submissionTaskIds.remove(key);
        _taskIdsByKey[key]?.remove(id);
        continue;
      }
      final selection = current[key];
      if (selection == null) continue; // 统一在 _removeGoneKeys 里按成功结算。
      final hasNewError = selection.error != null &&
          selection.error!.isNotEmpty &&
          selection.error != _submissionErrorAtStart[key];
      if (selection.state == BatchDownloadPreparationState.failed ||
          hasNewError) {
        _failTask(key, id, _failureText(selection), selection.error);
      }
    }
  }

  void _finishSubmission(Map<String, BatchDownloadSelection> current) {
    for (final entry in _submissionTaskIds.entries.toList()) {
      final id = entry.value;
      if (widget.queue.statusOf(id) != OperationQueueStatus.waiting) continue;
      final selection = current[entry.key];
      final failed = selection != null &&
          (selection.state == BatchDownloadPreparationState.failed ||
              (selection.error != null && selection.error!.isNotEmpty));
      if (failed) {
        _failTask(entry.key, id, _failureText(selection), selection.error);
      } else {
        // 章节选择取消/跳过：不是错误，不伪造失败。
        widget.queue.dismiss(id);
      }
    }
    // 不在这里清空 _submissionTaskIds：失败项仍常驻，需要保留 key→id 供
    // 反选/cancel 时退场；下一次提交开始时统一替换旧任务。
  }

  void _removeGoneKeys(
    Map<String, BatchDownloadSelection> current, {
    required bool submissionActive,
  }) {
    for (final key in _taskIdsByKey.keys.toList()) {
      if (current.containsKey(key)) continue;

      if (submissionActive) {
        final submissionId = _submissionTaskIds[key];
        if (submissionId != null) {
          _completeTask(key, submissionId, null);
        }
        // 同一 key 还可能有准备阶段任务（例如失败保留项），一并退场。
        final ids = _taskIdsByKey[key]?.toList() ?? const <int>[];
        for (final id in ids) {
          if (id != submissionId && widget.queue.statusOf(id) != null) {
            widget.queue.dismiss(id);
          }
        }
      } else {
        // 非提交阶段消失：手动反选 / cancel() / 换源清空，含失败条目。
        _dismissKeyTasks(key);
      }
      _taskIdsByKey.remove(key);
      _preparationTaskIds.remove(key);
      _submissionTaskIds.remove(key);
      _submissionErrorAtStart.remove(key);
      _preparationProjection.remove(key);
      _suppressedPreparationKeys.remove(key);
    }
  }

  void _registerTask(
    String key,
    int id,
    _OperationQueueBindingPhase phase,
  ) {
    _taskIdsByKey.putIfAbsent(key, () => <int>{}).add(id);
    switch (phase) {
      case _OperationQueueBindingPhase.preparation:
        _preparationTaskIds[key] = id;
        break;
      case _OperationQueueBindingPhase.submission:
        _submissionTaskIds[key] = id;
        break;
    }
  }

  void _completeTask(String key, int id, String? text) {
    if (widget.queue.statusOf(id) == OperationQueueStatus.waiting) {
      widget.queue.complete(id, text: text);
    }
    // 准备阶段的完成项会保留到 2s 后自动退场；id 继续留在
    // _preparationTaskIds 里，供进入提交阶段时统一收起。提交阶段的完成项
    // 已经不再需要阶段去重，直接清掉映射。
    if (_submissionTaskIds[key] == id) {
      _submissionTaskIds.remove(key);
    }
  }

  void _failTask(String key, int id, String title, String? detail) {
    if (widget.queue.statusOf(id) == OperationQueueStatus.waiting) {
      widget.queue.fail(id, text: title, detail: detail);
    }
  }

  /// 失败项胶囊正文：优先用会话归类好的短原因（带数字代号），其次临时归类；
  /// 都没有时才退回作品名。完整原因仍在 `detail`（点击轻提示）与日志里。
  String _failureText(BatchDownloadSelection selection) {
    final summary = selection.failureSummary;
    if (summary != null && summary.isNotEmpty) return summary;
    final error = selection.error;
    if (error != null && error.isNotEmpty) {
      return summarizeBatchDownloadFailure(error).text;
    }
    return selection.title;
  }

  void _dismissTaskOnly(String key, int id) {
    if (widget.queue.statusOf(id) != null) {
      widget.queue.dismiss(id);
    }
    _taskIdsByKey[key]?.remove(id);
    if ((_taskIdsByKey[key]?.isEmpty ?? true)) {
      _taskIdsByKey.remove(key);
    }
    if (_preparationTaskIds[key] == id) {
      _preparationTaskIds.remove(key);
    }
    if (_submissionTaskIds[key] == id) {
      _submissionTaskIds.remove(key);
    }
  }

  void _dismissKeyTasks(String key) {
    final ids = _taskIdsByKey.remove(key);
    if (ids != null) {
      for (final id in ids) {
        if (widget.queue.statusOf(id) != null) {
          widget.queue.dismiss(id);
        }
      }
    }
    _preparationTaskIds.remove(key);
    _submissionTaskIds.remove(key);
    _submissionErrorAtStart.remove(key);
  }

  void _dismissTrackedTasks(OperationQueueController queue) {
    for (final ids in _taskIdsByKey.values) {
      for (final id in ids) {
        if (queue.statusOf(id) != null) {
          queue.dismiss(id);
        }
      }
    }
    _taskIdsByKey.clear();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
