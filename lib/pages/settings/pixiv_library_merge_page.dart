/// Pixiv 下载根合并（合并到已有 Pixiv 库）主页面（计划 126 §12，P0-E）。
///
/// 职责：
/// * 只读预检（通过可注入 runner；生产调用 D 的 `preflightPixivLibraryMerge`）；
/// * 目标选择（已登记库快捷项 + 既有目录选择器）；
/// * 二次确认、后台进度观察（只监听 `MigrationTaskController` / 注入观察源）、
///   显式停止（条目边界，页面不取消任务）、返回仅收起页面（「返回后台继续」）；
/// * 结束态（成功/部分/停止/失败）的摘要、报告/残留入口与显式「继续合并」；
/// * 安全放弃（仅 `targetWritesStarted==false` 且无 probe/staging 证据时可见）。
///
/// 页面不持有/不取消任务 future；生产由 D 的服务持有。测试可整体注入
/// [PixivLibraryMergeUiDependencies]（含 options.dataPath 临时目录与 fake runner）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart'
    show effectivePixivDownloadRoot;
import 'package:picakeep/foundation/pixiv_library_locations.dart'
    show pixivLibraryRoots;
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_residue.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_directory_picker.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_report_page.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_residue_page.dart';
import 'package:picakeep/tools/translations.dart';

typedef PixivLibraryMergePreflightRunner = Future<PixivLibraryMergePreflight>
    Function({
  required String from,
  required String to,
  PixivLibraryMergeOptions? options,
});
typedef PixivLibraryMergeStartRunner = Future<PixivLibraryMergeResult> Function({
  required String from,
  required String to,
  String? expectedFingerprint,
  PixivLibraryMergeOptions? options,
});
typedef PixivLibraryMergeResumeRunner = Future<PixivLibraryMergeResult>
    Function({PixivLibraryMergeOptions? options});
typedef PixivLibraryMergeStopCall = Future<bool> Function([String? mergeId]);
typedef PixivLibraryMergeAbandonRunner = Future<bool> Function({
  PixivLibraryMergeOptions? options,
});
typedef PixivLibraryMergeJournalStatusReader = MergeJournalStatus Function({
  PixivLibraryMergeOptions? options,
});
typedef PixivLibraryMergeJournalReader = MergeJournalReadResult Function({
  PixivLibraryMergeOptions? options,
});

List<String> _defaultRegisteredPixivLibraryRoots() {
  final current = effectivePixivDownloadRoot();
  return pixivLibraryRoots(current);
}

/// 任务观察源抽象：生产默认读 `MigrationTaskController.instance`；
/// 测试可注入自己的 [ChangeNotifier]（不触碰全局任务壳）。
abstract class PixivLibraryMergeTaskObservation implements Listenable {
  /// 当前任务的 kind；没有任务时为 null。
  String? get runningKind;
  MigrationProgress? get progress;
}

/// 生产默认观察源：只读 `current?.kind` / `progress`，不调用 begin/finish。
class PixivLibraryMergeControllerObservation
    implements PixivLibraryMergeTaskObservation {
  const PixivLibraryMergeControllerObservation([this.controller]);

  final MigrationTaskController? controller;

  MigrationTaskController get _controller =>
      controller ?? MigrationTaskController.instance;

  @override
  String? get runningKind => _controller.current?.kind;

  @override
  MigrationProgress? get progress => _controller.progress;

  @override
  void addListener(VoidCallback listener) => _controller.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      _controller.removeListener(listener);
}

/// 合并页全部外部依赖（默认生产 D 真实 API；测试整体替换）。
class PixivLibraryMergeUiDependencies {
  const PixivLibraryMergeUiDependencies({
    this.options,
    this.preflight = preflightPixivLibraryMerge,
    this.start = startPixivLibraryMerge,
    this.resume = resumePixivLibraryMerge,
    this.stop = requestPixivLibraryMergeStop,
    this.abandon = abandonPixivLibraryMergeBeforeTargetWrite,
    this.readReports = readPixivLibraryMergeReports,
    this.readReport = readPixivLibraryMergeReport,
    this.readJournalStatus = readPixivLibraryMergeJournalStatus,
    this.readJournal = readPixivLibraryMergeJournal,
    this.readSourceRoot = effectivePixivDownloadRoot,
    this.readRegisteredRoots = _defaultRegisteredPixivLibraryRoots,
    this.pickDirectory = pickPixivMergeTargetDirectory,
    this.pickExportDirectory = pickPixivMergeExportDirectory,
    this.taskObservation,
    this.residueService,
  });

  /// 生产一律省略；测试传 `PixivLibraryMergeOptions(dataPath: 临时目录, …)`。
  final PixivLibraryMergeOptions? options;
  final PixivLibraryMergePreflightRunner preflight;
  final PixivLibraryMergeStartRunner start;
  final PixivLibraryMergeResumeRunner resume;
  final PixivLibraryMergeStopCall stop;
  final PixivLibraryMergeAbandonRunner abandon;
  final PixivLibraryMergeReportsReader readReports;
  final PixivLibraryMergeSingleReportReader readReport;
  final PixivLibraryMergeJournalStatusReader readJournalStatus;
  final PixivLibraryMergeJournalReader readJournal;
  final String Function() readSourceRoot;
  final List<String> Function() readRegisteredRoots;
  final PixivLibraryMergeDirectoryPick pickDirectory;
  final PixivLibraryMergeDirectoryPick pickExportDirectory;
  final PixivLibraryMergeTaskObservation? taskObservation;

  /// 仅测试注入；生产为 null（残留页内部创建真实只读/导出服务）。
  final PixivLibraryMergeResidueService? residueService;
}

String _mergePhaseLabel(MergePhase phase) {
  switch (phase) {
    case MergePhase.prepared:
      return '已准备（尚未开始写入）';
    case MergePhase.probing:
      return '检查目标写入权限';
    case MergePhase.folders:
      return '创建目标文件夹';
    case MergePhase.items:
      return '迁移作品';
    case MergePhase.history:
      return '继承本地阅读进度';
    case MergePhase.cutover:
      return '切换当前下载根';
    case MergePhase.reporting:
      return '写入持久报告';
    case MergePhase.stopped:
      return '已停止（未自动继续）';
    case MergePhase.completed:
      return '已完成';
    case MergePhase.failed:
      return '未完成 / 失败';
    case MergePhase.unknown:
      return '未知阶段';
  }
}

String _mergeStageLabel(String stage) {
  switch (stage) {
    case 'start':
      return '正在准备';
    case 'preparing':
      return '准备合并';
    case 'probing':
      return '检查目标写入权限';
    case 'folders':
      return '创建目标文件夹';
    case 'items':
      return '迁移作品（复制校验 → 登记 → 清理源）';
    case 'verifying':
      return '校验副本';
    case 'publishing':
      return '发布到目标';
    case 'history':
      return '继承本地阅读进度';
    case 'cutover':
      return '切换当前下载根';
    case 'reporting':
      return '写入持久报告';
    case 'stopped':
      return '已停止';
    case 'failed':
      return '未完成';
    case 'done':
      return '完成';
    default:
      return stage.isEmpty ? '准备中' : stage;
  }
}

String _mergeStateLabel(MergeItemState state) {
  switch (state) {
    case MergeItemState.move:
      return '可迁移';
    case MergeItemState.success:
      return '成功';
    case MergeItemState.duplicate:
      return '重复';
    case MergeItemState.conflict:
      return '冲突';
    case MergeItemState.failed:
      return '失败';
    case MergeItemState.unprocessed:
      return '未处理';
  }
}

String _mergeBytes(int bytes) {
  if (bytes < 0) return '—';
  if (bytes < 1024) return '$bytes B';
  final kib = bytes / 1024;
  if (kib < 1024) return '${kib.toStringAsFixed(1)} KiB';
  final mib = kib / 1024;
  if (mib < 1024) return '${mib.toStringAsFixed(1)} MiB';
  return '${(mib / 1024).toStringAsFixed(2)} GiB';
}

int _distinctSourceRetained(MergeReport? report) {
  if (report == null) return 0;
  final keys = <String>{};
  for (final item in report.retainedItems) {
    if (item.side == MergeSide.source && item.retainedKey.isNotEmpty) {
      keys.add(item.retainedKey);
    }
  }
  if (keys.isNotEmpty) return keys.length;
  return report.retainedCounts.sourceTotal;
}

/// 合并主页面。
class PixivLibraryMergePage extends StatefulWidget {
  const PixivLibraryMergePage({
    super.key,
    this.dependencies = const PixivLibraryMergeUiDependencies(),
    this.autoResumeOnOpen = false,
  });

  final PixivLibraryMergeUiDependencies dependencies;

  /// 只有启动恢复 Host 的「继续合并」显式点击才会传 true；设置入口默认 false，
  /// 打开页面只显示 journal/报告进度，不自动 resume。
  final bool autoResumeOnOpen;

  @override
  State<PixivLibraryMergePage> createState() => _PixivLibraryMergePageState();
}

class _PixivLibraryMergePageState extends State<PixivLibraryMergePage> {
  late final PixivLibraryMergeUiDependencies _deps;
  late final PixivLibraryMergeTaskObservation _taskObservation;

  bool _initializing = true;
  bool _loadErrorRetryNeeded = false;
  bool _preflighting = false;
  bool _busy = false;
  bool _running = false;
  bool _freshResult = false;
  bool _allowPop = false;
  bool _backDialogOpen = false;
  bool _stopCallPending = false;
  bool _stopRejected = false;
  bool _abandonHidden = false;
  bool _autoResumeScheduled = false;
  bool _observedMergeKind = false;

  String _sourceRoot = '';
  String? _targetRoot;
  List<String> _registeredRoots = const <String>[];
  PixivLibraryMergePreflight? _preflight;
  String? _preflightError;
  String? _loadError;
  MergeJournalStatus? _journalStatus;
  MergeJournal? _journal;
  MergeReport? _report;
  MergeReport? _resultReport;
  PixivLibraryMergeResult? _result;
  String? _actionError;
  String? _notice;
  bool _stopRequested = false;

  @override
  void initState() {
    super.initState();
    _deps = widget.dependencies;
    _taskObservation = _deps.taskObservation ??
        const PixivLibraryMergeControllerObservation();
    _taskObservation.addListener(_onTaskChanged);
    try {
      ensurePixivLibraryMergeResumeHandlerRegistered();
    } catch (_) {}
    unawaited(_loadInitial());
  }

  @override
  void dispose() {
    // 只移除监听：不 stop、不 dispose 控制器、不取消/持有后台任务 future。
    _taskObservation.removeListener(_onTaskChanged);
    super.dispose();
  }

  void _onTaskChanged() {
    if (!mounted) return;
    final kind = _taskObservation.runningKind;
    if (kind == kPixivLibraryMergeTaskKind) {
      final wasObserved = _observedMergeKind;
      _observedMergeKind = true;
      // 每一条进度通知都要重建：阶段/当前项/完成数/字节都来自同一个
      // `controller.progress`。此前只在 `_running` 为 false 时 setState，
      // 而从 `_startMerge` 进入时 `_running` 已是 true，导致 begin 后后续
      // 真实进度通知全被早退、页面冻结在 begin 快照（通知正常刷新）。
      // 控制器生产端已做 50ms 合并，这里不需要再加节流。
      setState(() => _running = true);
      if (!wasObserved) {
        // 任务一旦开始就能读到 journal（mergeId/停止判定用）；只读重读，
        // 不写盘、不改变任务。
        unawaited(_reloadStorage());
      }
      return;
    }
    if (!_observedMergeKind) {
      // 观察源变化（例如我们自己的 await 结束后任务壳清了 current）：
      // 必须触发一次重建，让 _isRunningNow 重新按实际状态计算。
      setState(() {});
      return;
    }
    // 观察到合并任务结束（页面可能是重进后只观察，未持有 result）。
    // 不把未知当成功：重新读取持久 journal/report，由报告事实决定终态。
    _observedMergeKind = false;
    final observedMergeId = _journal?.mergeId ?? _result?.mergeId;
    setState(() => _running = false);
    unawaited(_reloadStorage(
      preferredMergeId: observedMergeId,
      preferFreshReport: true,
    ));
  }

  bool get _isRunningNow =>
      _running || _taskObservation.runningKind == kPixivLibraryMergeTaskKind;

  MigrationProgress? get _currentProgress {
    if (_taskObservation.runningKind != kPixivLibraryMergeTaskKind) return null;
    return _taskObservation.progress;
  }

  MergeReport? get _displayReport => _report ?? _resultReport;

  Future<void> _loadInitial() async {
    if (mounted) {
      setState(() {
        _initializing = true;
        _loadError = null;
      });
    }
    try {
      _sourceRoot = _deps.readSourceRoot();
    } catch (e) {
      _sourceRoot = '';
      _loadError = '无法读取当前 Pixiv 下载根：$e';
    }
    try {
      _registeredRoots = _deps.readRegisteredRoots();
    } catch (_) {
      _registeredRoots = const <String>[];
    }
    MergeJournalStatus? status;
    MergeJournal? journal;
    List<MergeStoredReport> stored = const <MergeStoredReport>[];
    String? readError;
    try {
      status = _deps.readJournalStatus(options: _deps.options);
      if (status.isValid) {
        final loaded = _deps.readJournal(options: _deps.options);
        if (loaded.isValid) journal = loaded.journal;
      }
    } catch (e) {
      readError = '读取合并状态失败：$e';
    }
    try {
      stored = _deps.readReports(options: _deps.options);
    } catch (_) {}
    MergeReport? report;
    if (journal != null) {
      for (final storedReport in stored) {
        if (storedReport.mergeId == journal.mergeId &&
            storedReport.isValid &&
            storedReport.report != null) {
          report = storedReport.report;
          break;
        }
      }
    }
    final running =
        _taskObservation.runningKind == kPixivLibraryMergeTaskKind;
    if (!mounted) return;
    setState(() {
      _initializing = false;
      _loadError = readError ?? _loadError;
      _loadErrorRetryNeeded = readError != null;
      _journalStatus = status;
      _journal = journal;
      _report = report;
      _running = running;
      _observedMergeKind = running;
      _stopRequested = journal?.stopRequested ?? false;
    });
    if (widget.autoResumeOnOpen &&
        journal != null &&
        !running &&
        !_autoResumeScheduled) {
      _autoResumeScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _journal != null && !_isRunningNow) {
          unawaited(_resumeMerge());
        }
      });
    }
  }

  Future<void> _reloadStorage({
    String? preferredMergeId,
    bool preferFreshReport = false,
  }) async {
    MergeJournalStatus? status;
    MergeJournal? journal;
    List<MergeStoredReport> stored = const <MergeStoredReport>[];
    String? readError;
    try {
      status = _deps.readJournalStatus(options: _deps.options);
      if (status.isValid) {
        final loaded = _deps.readJournal(options: _deps.options);
        if (loaded.isValid) journal = loaded.journal;
      }
    } catch (e) {
      readError = '读取合并状态失败：$e';
    }
    try {
      stored = _deps.readReports(options: _deps.options);
    } catch (_) {}
    MergeReport? report;
    final id = preferredMergeId ??
        journal?.mergeId ??
        _result?.mergeId ??
        _resultReport?.mergeId;
    if (id != null) {
      for (final storedReport in stored) {
        if (storedReport.mergeId == id &&
            storedReport.isValid &&
            storedReport.report != null) {
          report = storedReport.report;
          break;
        }
      }
    }
    final wroteFreshResult =
        preferFreshReport && report != null && _result == null;
    if (journal == null &&
        _result == null &&
        _resultReport == null &&
        !wroteFreshResult) {
      report = null;
    }
    if (!mounted) return;
    setState(() {
      _journalStatus = status;
      _journal = journal;
      if (wroteFreshResult) {
        _freshResult = true;
        _resultReport = report;
        _report = report;
      } else {
        _report = report ?? _report;
      }
      _stopRequested = journal?.stopRequested ?? _stopRequested;
      if (readError != null) _loadError = readError;
    });
  }

  // -------------------------------------------------------------------------
  // 目标选择 + 只读预检
  // -------------------------------------------------------------------------

  Future<void> _selectTarget(String target) async {
    if (_isRunningNow || _busy || _preflighting) return;
    final normalized = target.trim();
    if (normalized.isEmpty) {
      setState(() => _preflightError = '没有选择目标目录');
      return;
    }
    setState(() {
      _targetRoot = normalized;
      _preflight = null;
      _preflightError = null;
      _preflighting = true;
      _notice = null;
    });
    try {
      final preflight = await _deps.preflight(
        from: _sourceRoot,
        to: normalized,
        options: _deps.options,
      );
      if (!mounted) return;
      setState(() {
        _preflight = preflight;
        _preflighting = false;
        if (preflight.plan.sourceRoot.isNotEmpty) {
          _sourceRoot = preflight.plan.sourceRoot;
        }
        if (preflight.plan.targetRoot.isNotEmpty) {
          _targetRoot = preflight.plan.targetRoot;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _preflighting = false;
        _preflight = null;
        _preflightError = '$e';
      });
    }
  }

  Future<void> _pickTarget() async {
    if (_isRunningNow || _busy) return;
    String? picked;
    try {
      picked = await _deps.pickDirectory(
        context,
        initialPath: _targetRoot ?? _sourceRoot,
      );
    } catch (e) {
      if (mounted) setState(() => _preflightError = '选择目录失败：$e');
      return;
    }
    if (!mounted) return;
    if (picked == null || picked.trim().isEmpty) {
      setState(() => _notice = '已取消选择目标目录');
      return;
    }
    await _selectTarget(picked);
  }

  List<String> get _otherRegisteredRoots {
    final source = _sourceRoot;
    final result = <String>[];
    for (final root in _registeredRoots) {
      final trimmed = root.trim();
      if (trimmed.isEmpty) continue;
      if (p.equals(trimmed, source)) continue;
      if (!result.contains(trimmed)) result.add(trimmed);
    }
    return result;
  }

  void _showReportPage({String? mergeId}) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PixivLibraryMergeReportPage(
          options: _deps.options,
          readReports: _deps.readReports,
          readReport: _deps.readReport,
          initialMergeId: mergeId,
          pickExportDirectory: _deps.pickExportDirectory,
          residueService: _deps.residueService,
        ),
      ),
    );
  }

  void _showResiduePage(MergeReport report, {String? retainedKey}) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PixivLibraryMergeResiduePage(
          report: report,
          mergeId: report.mergeId,
          initialRetainedKey: retainedKey,
          options: _deps.options,
          readReport: _deps.readReport,
          pickDirectory: _deps.pickExportDirectory,
          service: _deps.residueService,
        ),
      ),
    );
  }

  // -------------------------------------------------------------------------
  // 开始 / 继续 / 停止 / 放弃
  // -------------------------------------------------------------------------

  Future<void> _showConfirmAndStart() async {
    final preflight = _preflight;
    if (preflight == null || !preflight.canStart || _busy || _isRunningNow) {
      return;
    }
    final plan = preflight.plan;
    final summary = preflight.summary;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('pixiv-merge-confirm-dialog'),
        title: const Text('确认合并到已有 Pixiv 库'),
        content: SizedBox(
          width: 430,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text('将移动不重复项到目标；重复/冲突留源原路径。'),
                const SizedBox(height: 8),
                SelectableText('源根：${plan.sourceRoot}'),
                SelectableText('目标库：${plan.targetRoot}'),
                Text(
                  '可迁移 ${summary.movedCount} 项 · 重复 ${summary.duplicateCount} 项 · '
                  '冲突 ${summary.conflictCount} 项 · 未处理 ${summary.unprocessedCount} 项',
                ),
                const SizedBox(height: 8),
                const Text(
                  '不重复的完整作品会从源根移动到目标库：复制校验、目标登记、'
                  '封面登记成功后才删除源中原件。',
                ),
                const SizedBox(height: 6),
                const Text(
                  '重复/冲突/非 Pixiv/未知项留在源根原路径，且不再在应用中展示；'
                  '可在报告/残留页查看、导出。',
                ),
                const SizedBox(height: 6),
                const Text('完成后当前 Pixiv 下载根切换为目标库。'),
                const SizedBox(height: 6),
                const Text('此操作不可自动回滚已成功项；重复/冲突不在应用库展示。'),
                const SizedBox(height: 6),
                const Text('返回页面不会停止合并；合并会在后台继续，可从设置重新进入。'),
              ],
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey('pixiv-merge-confirm-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('pixiv-merge-confirm-start'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认合并'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _startMerge(plan);
  }

  Future<void> _startMerge(MergePlan plan) async {
    setState(() {
      _busy = true;
      _running = true;
      _freshResult = false;
      _result = null;
      _resultReport = null;
      _actionError = null;
      _notice = null;
      _stopRequested = false;
      _stopRejected = false;
      _abandonHidden = false;
      _allowPop = false;
      _observedMergeKind = false;
    });
    try {
      final result = await _deps.start(
        from: plan.sourceRoot,
        to: plan.targetRoot,
        expectedFingerprint: plan.fingerprint,
        options: _deps.options,
      );
      if (!mounted) return;
      await _handleResult(result);
    } on PixivLibraryMergePreflightException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _running = false;
        _actionError = e.message;
        _preflightError = e.message;
      });
      unawaited(_reloadStorage());
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _running = false;
        _actionError = '$e';
      });
      unawaited(_reloadStorage());
    }
  }

  Future<void> _resumeMerge() async {
    if (_busy || _isRunningNow) return;
    setState(() {
      _busy = true;
      _running = true;
      _freshResult = false;
      _result = null;
      _resultReport = null;
      _actionError = null;
      _notice = null;
      _stopRejected = false;
      _abandonHidden = false;
      _allowPop = false;
      _observedMergeKind = false;
    });
    try {
      final result = await _deps.resume(options: _deps.options);
      if (!mounted) return;
      await _handleResult(result);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _running = false;
        _actionError = '$e';
      });
      unawaited(_reloadStorage());
    }
  }

  Future<void> _handleResult(PixivLibraryMergeResult result) async {
    MergeReport? report = result.report;
    final id = result.mergeId;
    if (id != null && id.isNotEmpty) {
      try {
        final stored = _deps.readReport(id, options: _deps.options);
        if (stored.isValid && stored.report != null) report = stored.report;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _running = false;
      _freshResult = true;
      _result = result;
      _resultReport = report;
      if (report != null) _report = report;
      _actionError = result.success || result.noop
          ? null
          : (result.error ?? report?.lastError ?? '合并未完成，请查看报告与恢复提示');
      _notice = null;
      _stopCallPending = false;
      _observedMergeKind = false;
    });
    await _reloadStorage();
  }

  Future<void> _requestStop() async {
    if (_stopCallPending) return;
    setState(() {
      _stopCallPending = true;
      _notice = null;
      _stopRejected = false;
    });
    final mergeId = _journal?.mergeId ?? _result?.mergeId;
    try {
      final accepted = await _deps.stop(mergeId);
      if (!mounted) return;
      setState(() {
        _stopCallPending = false;
        if (accepted) {
          _stopRequested = true;
          _notice = '已请求停止：当前作品完成后停止；不会自动回滚已成功项；'
              '页面可重新进入查看/继续；停止后不自动继续。';
        } else {
          _stopRejected = true;
          _notice = '正在收尾（历史进度/切换根阶段），不能中途停止；请等待合并完成或结束后查看报告。';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _stopCallPending = false;
        _notice = '停止请求失败：$e';
      });
    }
  }

  bool _ownedPathEvidencePresent(MergeJournal journal) {
    for (final key in const <String>[
      'probes',
      'stagingItems',
      'stagingRoots',
      'quarantines',
      'folderAttempts',
      'createdFolders',
    ]) {
      final raw = journal.ownedPaths[key];
      if (raw is List && raw.isNotEmpty) return true;
      if (raw is Map && raw.isNotEmpty) return true;
    }
    return false;
  }

  bool get _canAbandonNow {
    final journal = _journal;
    if (journal == null || _isRunningNow || _abandonHidden || _busy) {
      return false;
    }
    if (journal.targetWritesStarted) return false;
    if (_ownedPathEvidencePresent(journal)) return false;
    if (journal.mergeId.isEmpty) return false;
    for (final root in <String>[journal.sourceRoot, journal.targetRoot]) {
      if (root.trim().isEmpty) continue;
      try {
        final probe = p.join(root, '.pixiv_merge_probe_${journal.mergeId}');
        if (FileSystemEntity.typeSync(probe, followLinks: false) !=
            FileSystemEntityType.notFound) {
          return false;
        }
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  Future<void> _confirmAndAbandon() async {
    if (!_canAbandonNow || _busy || _isRunningNow) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('pixiv-merge-abandon-dialog'),
        title: const Text('放弃此合并？'),
        content: const SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '仅允许在尚未创建 probe/staging 等任何目标侧写入之前放弃。'
                '确认后只清理自有的合并 journal/.part 与内存闸门；'
                '该窗口内不存在 probe/staging，不承诺清理 staging。',
              ),
              SizedBox(height: 8),
              Text('不会删除源根或目标库中的任何文件/记录；放弃后可重新预检。'),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey('pixiv-merge-abandon-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('pixiv-merge-abandon-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认放弃'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      final abandoned = await _deps.abandon(options: _deps.options);
      if (!mounted) return;
      if (abandoned) {
        setState(() {
          _busy = false;
          _journal = null;
          _journalStatus = null;
          _report = null;
          _resultReport = null;
          _result = null;
          _freshResult = false;
          _preflight = null;
          _targetRoot = null;
          _abandonHidden = false;
          _stopRequested = false;
          _notice = '已放弃这次合并：仅清理了自有的 journal/.part 与内存闸门；'
              '未删除源根或目标库中的任何内容。';
        });
        unawaited(_reloadStorage());
      } else {
        setState(() {
          _busy = false;
          _notice = '没有可放弃的合并记录（可能已被其他入口处理）。';
        });
        unawaited(_reloadStorage());
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _abandonHidden = true;
        _notice = '无法放弃：$e';
      });
      unawaited(_reloadStorage());
    }
  }

  Future<void> _confirmLeaveRunning() async {
    if (_backDialogOpen) return;
    _backDialogOpen = true;
    final leave = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('pixiv-merge-back-dialog'),
        title: const Text('返回后台继续？'),
        content: const Text(
          '合并会在后台继续，可从设置 → Pixiv 库合并重新进入；'
          '要停止请用合并页的「停止合并」。',
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey('pixiv-merge-back-stay'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('留在此页'),
          ),
          FilledButton(
            key: const ValueKey('pixiv-merge-back-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('返回后台继续'),
          ),
        ],
      ),
    );
    _backDialogOpen = false;
    if (leave == true && mounted) {
      setState(() => _allowPop = true);
      Navigator.of(context).pop();
    }
  }

  // -------------------------------------------------------------------------
  // Build
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final running = _isRunningNow;
    return PopScope(
      canPop: !running || _allowPop,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_isRunningNow) unawaited(_confirmLeaveRunning());
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text('合并到已有 Pixiv 库'.tl),
          actions: <Widget>[
            IconButton(
              key: const ValueKey('pixiv-merge-reports-action'),
              tooltip: '查看合并报告'.tl,
              icon: const Icon(Icons.assignment_outlined),
              onPressed: () => _showReportPage(),
            ),
          ],
        ),
        body: _buildBody(context),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    if (_initializing) {
      return const Center(child: CircularProgressIndicator());
    }
    final children = <Widget>[];
    if (_loadError != null) {
      children.add(
        Card(
          color: theme.colorScheme.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text('读取合并状态或报告失败'),
                SelectableText(_loadError!),
                if (_loadErrorRetryNeeded)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      key: const ValueKey('pixiv-merge-load-retry'),
                      onPressed: _loadInitial,
                      child: const Text('重试'),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    }
    if (_notice != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Text(
            _notice!,
            key: const ValueKey('pixiv-merge-notice'),
            style: theme.textTheme.bodyMedium,
          ),
        ),
      );
    }
    if (_actionError != null) {
      children.add(
        Card(
          color: theme.colorScheme.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: SelectableText(
              _actionError!,
              key: const ValueKey('pixiv-merge-action-error'),
            ),
          ),
        ),
      );
    }
    if (_isRunningNow) {
      children.addAll(_buildRunning(theme));
    } else if (_journal != null) {
      children.addAll(_buildRecovery(theme, _journal!));
    } else if (_journalStatus?.exists == true) {
      children.add(_buildCorruptJournal(theme));
    } else if (_freshResult ||
        (_result != null && _result?.noop != true) ||
        _resultReport != null) {
      children.add(_buildTerminal(theme));
    } else {
      children.addAll(_buildSelectionAndPreflight(theme));
    }
    return SingleChildScrollView(
      key: const ValueKey('pixiv-merge-scroll'),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }

  Widget _buildSourceCard(ThemeData theme) {
    return Card(
      key: const ValueKey('pixiv-merge-source-card'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('当前 Pixiv 下载根（源根，只读）'.tl,
                style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            SelectableText(
              _sourceRoot.isEmpty ? '（未读取到当前 Pixiv 下载根）' : _sourceRoot,
              key: const ValueKey('pixiv-merge-source-path'),
            ),
            const SizedBox(height: 4),
            const Text(
              '只有不重复且可安全导入的完整作品会移入已有库；重复/冲突留在源位置。'
              '合并完成后源根退出应用扫描/库列表，不作为第二套库展示。',
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildRunning(ThemeData theme) {
    final progress = _currentProgress;
    final stage = progress?.stage ?? 'preparing';
    final fraction = progress?.displayFraction;
    final widgets = <Widget>[
      _buildSourceCard(theme),
      Card(
        key: const ValueKey('pixiv-merge-running'),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('正在合并（后台运行）'.tl, style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              Text('阶段：${_mergeStageLabel(stage)}',
                  key: const ValueKey('pixiv-merge-stage')),
              const SizedBox(height: 8),
              LinearProgressIndicator(value: fraction),
              const SizedBox(height: 8),
              if (progress != null) ...<Widget>[
                if (progress.total > 0)
                  Text('已完成 ${progress.completed}/${progress.total} 项'),
                if (progress.currentEntry.isNotEmpty)
                  Text('当前作品：${progress.currentEntry}'),
                Text(
                  progress.totalBytes > 0
                      ? '已处理 ${_mergeBytes(progress.processedBytes)} / '
                          '${_mergeBytes(progress.totalBytes)}'
                      : '已处理 ${_mergeBytes(progress.processedBytes)}（总量未知）',
                ),
              ] else
                const Text('正在准备任务与读取状态；尚未收到第一份真实进度。'),
              const SizedBox(height: 4),
              const Text('进度来自任务进度上报的真实计数/字节；不会显示虚假的初始百分比。'),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  OutlinedButton.icon(
                    key: const ValueKey('pixiv-merge-stop'),
                    onPressed: _stopCallPending ? null : _requestStop,
                    icon: const Icon(Icons.stop_circle_outlined, size: 18),
                    label: const Text('停止合并'),
                  ),
                  if (_stopRequested)
                    const Text('已请求停止，等待当前作品完成'),
                  if (_stopRejected)
                    const Text('正在收尾，不能中途停止'),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                '当前作品完成后停止；不会自动回滚已成功项；页面可重新进入查看/继续；停止后不自动继续。',
              ),
              const SizedBox(height: 6),
              const Text(
                '返回页面只收起本页：合并在后台继续，可从设置 → Pixiv 库合并重新进入。'
                '要停止请用上面的「停止合并」。',
              ),
            ],
          ),
        ),
      ),
    ];
    return widgets;
  }

  Widget _summaryChips(ThemeData theme, MergeSummary summary) {
    Widget chip(String label, int count) => Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: theme.colorScheme.secondaryContainer,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text('$label $count', style: theme.textTheme.labelMedium),
        );
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: <Widget>[
        chip('可迁移/成功', summary.movedCount),
        chip('重复', summary.duplicateCount),
        chip('冲突', summary.conflictCount),
        chip('失败', summary.failedCount),
        chip('未处理', summary.unprocessedCount),
        chip('合计', summary.totalCount),
      ],
    );
  }

  List<Widget> _buildRecovery(ThemeData theme, MergeJournal journal) {
    final report = _displayReport;
    final widgets = <Widget>[
      _buildSourceCard(theme),
      Card(
        key: const ValueKey('pixiv-merge-recovery'),
        color: theme.colorScheme.tertiaryContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('未完成的 Pixiv 库合并（不会自动继续）'.tl,
                  style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              const Text(
                '源/目标根写与扫描已冻结以保护数据。这里只展示进度；'
                '请确认状态后显式点「继续合并」才会恢复，不会自动 resume 或写探针。',
              ),
              const SizedBox(height: 6),
              SelectableText('mergeId：${journal.mergeId}'),
              SelectableText('源根：${journal.sourceRoot}'),
              SelectableText('目标库：${journal.targetRoot}'),
              Text('journal 阶段：${_mergePhaseLabel(journal.phase)}'),
              if (journal.lastError != null && journal.lastError!.isNotEmpty)
                SelectableText('最后错误：${journal.lastError}',
                    style: TextStyle(color: theme.colorScheme.error)),
              if (_stopRequested || journal.stopRequested)
                const Text(
                  '已请求停止：当前作品完成后停止；不会自动回滚已成功项；'
                  '页面可重新进入查看/继续；停止后不自动继续。',
                ),
              if (_result != null && !_result!.success)
                Text(
                  '上次结果：${_result!.stopped || journal.phase == MergePhase.stopped ? '已停止' : (_result!.noop ? '没有未完成的合并' : '未完成 / 需要处理')}。'
                  '已完成的项仍保留在目标，不会自动回滚，也不会自动继续或回滚。',
                ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  FilledButton.icon(
                    key: const ValueKey('pixiv-merge-resume'),
                    onPressed: _busy || _isRunningNow ? null : _resumeMerge,
                    icon: const Icon(Icons.play_arrow, size: 18),
                    label: const Text('继续合并'),
                  ),
                  if (_canAbandonNow)
                    OutlinedButton.icon(
                      key: const ValueKey('pixiv-merge-abandon'),
                      onPressed: _busy ? null : _confirmAndAbandon,
                      icon: const Icon(Icons.warning_amber_outlined, size: 18),
                      label: const Text('放弃此合并'),
                    ),
                  if (report != null)
                    OutlinedButton(
                      key: const ValueKey('pixiv-merge-view-report'),
                      onPressed: () => _showReportPage(mergeId: report.mergeId),
                      child: const Text('查看报告'),
                    ),
                  if (report != null)
                    OutlinedButton(
                      key: const ValueKey('pixiv-merge-view-residue'),
                      onPressed: () => _showResiduePage(report),
                      child: const Text('查看源根保留项'),
                    ),
                ],
              ),
              if (_canAbandonNow) ...<Widget>[
                const SizedBox(height: 4),
                const Text(
                  '放弃窗口：仅限尚未创建 probe/staging 等任何目标侧写入之前；'
                  '确认后只清理自有的 journal/.part 与内存闸门，不删源、不删目标。',
                  style: TextStyle(fontSize: 12),
                ),
              ],
            ],
          ),
        ),
      ),
    ];
    if (report != null) {
      widgets.addAll(_buildReportSummary(theme, report, recovery: true));
    } else {
      widgets.add(
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Text('这次合并还没有写入报告；当前下载根仍是源根。完成/停止后会生成持久报告。'),
        ),
      );
    }
    return widgets;
  }

  List<Widget> _buildReportSummary(
    ThemeData theme,
    MergeReport report, {
    bool recovery = false,
  }) {
    final widgets = <Widget>[
      Card(
        key: const ValueKey('pixiv-merge-result-summary'),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SelectableText('mergeId：${report.mergeId}'),
              Text('状态：${_reportPhase(report)}',
                  style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              SelectableText('当前下载根：${report.currentRoot}'),
              const SizedBox(height: 4),
              _summaryChips(theme, report.summary),
              const SizedBox(height: 6),
              SelectableText(
                '源根保留的重复/冲突/非 Pixiv/未知项 ${_distinctSourceRetained(report)} 项，'
                '仍在原路径，不在应用库展示；目标既有保留项不动',
                key: const ValueKey('pixiv-merge-retained-summary'),
              ),
              const SizedBox(height: 4),
              Text(
                '源根保留 ${report.retainedCounts.sourceTotal} 项；'
                '目标既有保留 ${report.retainedCounts.targetTotal} 项。'
                '当前根${report.currentRoot == report.sourceRoot ? '仍为源根（未切换）' : '已切换为目标库'}。',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
    ];
    final incomplete =
        report.items.where((item) => item.isPublishIncomplete).toList();
    for (final item in incomplete) {
      widgets.add(
        Card(
          key: ValueKey('pixiv-merge-publish-incomplete-${item.itemKey}'),
          color: theme.colorScheme.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('发布半成品需人工处置（${item.workId} · ${item.title}）',
                    style: theme.textTheme.titleSmall),
                const Text(
                  '请保留现场，或人工保留/移走该半成品（final 与 staging 都保留）；'
                  '不要手工删除 journal，不要覆盖、清空或让应用自动重写 final。'
                  '只有再次显式恢复并复核 final manifest 完整等于源期望时才可继续；'
                  '否则会继续停止，不自动成功。',
                ),
                if (item.finalPath != null)
                  SelectableText('final：${item.finalPath}'),
                if (item.stagingPath != null)
                  SelectableText('staging：${item.stagingPath}'),
                SelectableText(
                  '人工处置步骤：${item.handlingSteps ?? kPixivLibraryMergePublishIncompleteHandlingSteps}',
                ),
              ],
            ),
          ),
        ),
      );
    }
    return widgets;
  }

  String _reportPhase(MergeReport report) {
    if (report.partial) return '部分完成，可继续合并';
    if (report.phase == MergePhase.completed) return '合并成功';
    if (report.phase == MergePhase.stopped) return '已停止';
    if (report.phase == MergePhase.failed) return '未完成 / 失败';
    return _mergePhaseLabel(report.phase);
  }

  Widget _buildCorruptJournal(ThemeData theme) {
    final status = _journalStatus!;
    return Card(
      key: const ValueKey('pixiv-merge-corrupt-journal'),
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('Pixiv 库合并状态损坏，已暂停相关写入与扫描',
                style: theme.textTheme.titleMedium),
            const SizedBox(height: 6),
            const Text(
              'journal 无法解析或版本不支持：不会删除任何文件、不会自动继续或修复。'
              '请保留合并目录供诊断；可查看报告或稍后处理。',
            ),
            if (status.path.isNotEmpty) SelectableText('journal：${status.path}'),
            if (status.error != null) SelectableText('原因：${status.error}'),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: <Widget>[
                OutlinedButton(
                  onPressed: () => _showReportPage(),
                  child: const Text('查看报告 / 诊断'),
                ),
                OutlinedButton(
                  onPressed: _reloadStorage,
                  child: const Text('重新读取状态'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTerminal(ThemeData theme) {
    final result = _result;
    final report = _displayReport;
    final success = result?.success ??
        (report != null &&
            report.phase == MergePhase.completed &&
            !report.partial);
    final reportPath = report;
    return Card(
      key: const ValueKey('pixiv-merge-terminal'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              result?.noop == true
                  ? '没有未完成的合并'
                  : (success ? '合并成功' : '合并未完成'),
              style: theme.textTheme.titleLarge,
            ),
            const SizedBox(height: 6),
            if (result?.noop == true)
              Text(result?.error ?? '没有未完成的 Pixiv 库合并')
            else if (!success)
              SelectableText(
                result?.error ?? report?.lastError ?? '合并未完成；请查看报告与恢复提示。',
                key: const ValueKey('pixiv-merge-terminal-error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            if (success) ...<Widget>[
              SelectableText(
                '当前下载根：${report?.currentRoot ?? _preflight?.plan.targetRoot ?? '目标库'}',
                key: const ValueKey('pixiv-merge-current-root'),
              ),
              const Text('源根已退出应用扫描/库列表；重复/冲突仍留在源根原路径。'),
            ],
            if (!success && report != null)
              SelectableText('当前下载根：${report.currentRoot}'),
            if (report != null) ...<Widget>[
              const SizedBox(height: 6),
              _summaryChips(theme, report.summary),
              const SizedBox(height: 6),
              SelectableText(
                '源根保留的重复/冲突/非 Pixiv/未知项 ${_distinctSourceRetained(report)} 项，'
                '仍在原路径，不在应用库展示；目标既有保留项不动',
                key: const ValueKey('pixiv-merge-retained-summary'),
              ),
            ],
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                OutlinedButton(
                  key: const ValueKey('pixiv-merge-view-report'),
                  onPressed: () => _showReportPage(
                    mergeId: reportPath?.mergeId ?? result?.mergeId,
                  ),
                  child: const Text('查看报告'),
                ),
                if (report != null)
                  OutlinedButton(
                    key: const ValueKey('pixiv-merge-view-residue'),
                    onPressed: () => _showResiduePage(report),
                    child: const Text('查看源根保留项'),
                  ),
                TextButton(
                  key: const ValueKey('pixiv-merge-back-settings'),
                  onPressed: () => Navigator.of(context).maybePop(),
                  child: const Text('返回设置'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildSelectionAndPreflight(ThemeData theme) {
    final widgets = <Widget>[
      _buildSourceCard(theme),
      Card(
        key: const ValueKey('pixiv-merge-target-card'),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('目标：已有 Pixiv 库'.tl, style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              const Text(
                '只选择已有的 Pixiv 库根（download.db/pixiv_folders 已存在）；'
                '空目录/普通目录请使用旧入口「转移到新目录」。不会移动或覆盖目标既有作品。',
              ),
              if (_targetRoot != null) ...<Widget>[
                const SizedBox(height: 6),
                SelectableText('已选目标：$_targetRoot'),
              ],
              const SizedBox(height: 6),
              Text('已登记的其他 Pixiv 库', style: theme.textTheme.titleSmall),
              if (_otherRegisteredRoots.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 4),
                  child: Text('没有其他已登记库，可点「选择其他目录…」。'),
                ),
              for (var i = 0; i < _otherRegisteredRoots.length; i++)
                ListTile(
                  key: ValueKey('pixiv-merge-quick-root-$i'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  leading: const Icon(Icons.library_books_outlined),
                  title: Text(_otherRegisteredRoots[i]),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _preflighting || _busy
                      ? null
                      : () => _selectTarget(_otherRegisteredRoots[i]),
                ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  FilledButton.icon(
                    key: const ValueKey('pixiv-merge-choose-target'),
                    onPressed: _preflighting || _busy ? null : _pickTarget,
                    icon: const Icon(Icons.folder_open_outlined, size: 18),
                    label: const Text('选择其他目录…'),
                  ),
                  if (_targetRoot != null)
                    OutlinedButton(
                      key: const ValueKey('pixiv-merge-repreflight'),
                      onPressed: _preflighting || _busy
                          ? null
                          : () => _selectTarget(_targetRoot!),
                      child: const Text('重新预检'),
                    ),
                ],
              ),
              const Text('预检只读：不建目录、不写 journal、不写 roots/settings/DB、不调用写探针。'),
            ],
          ),
        ),
      ),
    ];
    if (_preflighting) {
      widgets.add(
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 20),
          child: Column(
            children: <Widget>[
              LinearProgressIndicator(),
              SizedBox(height: 8),
              Text('正在只读预检…（不写盘）'),
            ],
          ),
        ),
      );
    } else if (_preflightError != null) {
      widgets.add(
        Card(
          key: const ValueKey('pixiv-merge-preflight-error'),
          color: theme.colorScheme.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text('预检失败 / 不合法'),
                SelectableText(_preflightError!),
                if (_targetRoot != null)
                  TextButton(
                    onPressed: () => _selectTarget(_targetRoot!),
                    child: const Text('重新预检'),
                  ),
              ],
            ),
          ),
        ),
      );
    } else if (_preflight != null) {
      widgets.addAll(_buildPreflightSummary(theme, _preflight!));
    }
    return widgets;
  }

  List<Widget> _buildPreflightSummary(
    ThemeData theme,
    PixivLibraryMergePreflight preflight,
  ) {
    final plan = preflight.plan;
    final space = preflight.space;
    final widgets = <Widget>[
      Card(
        key: const ValueKey('pixiv-merge-preflight-summary'),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('只读预检结果', style: theme.textTheme.titleMedium),
              const SizedBox(height: 4),
              SelectableText('源根：${plan.sourceRoot}'),
              SelectableText('目标库：${plan.targetRoot}'),
              const SizedBox(height: 6),
              _summaryChips(theme, preflight.summary),
              const SizedBox(height: 4),
              Text(
                '需写入约 ${_mergeBytes(preflight.summary.moveBytes)}；'
                '安全余量 ${_mergeBytes(preflight.summary.safetyMargin)}；'
                '估算所需 ${_mergeBytes(preflight.summary.estimatedRequired)}。',
              ),
              Text(
                '源根保留 ${preflight.retainedCounts.sourceTotal} 项；'
                '目标既有保留 ${preflight.retainedCounts.targetTotal} 项。'
                '将新建 ${preflight.folders.where((folder) => folder.isNew).length} 个目标文件夹。',
              ),
              if (space != null) ...<Widget>[
                const SizedBox(height: 4),
                if (space.unknown)
                  Text('目标卷可用空间未知：请自行确认足够（约需 ${_mergeBytes(space.requiredBytes)}）。')
                else
                  Text(
                    '目标卷可用 ${_mergeBytes(space.availableBytes)} / 需要 ${_mergeBytes(space.requiredBytes)}'
                    '（${space.sufficient == true ? '足够' : '不足'}）',
                  ),
                if (space.warning != null)
                  Text(space.warning!, style: theme.textTheme.bodySmall),
              ] else
                const Text('空间：未估算（未知不阻止；写入期 ENOSPC 仍会安全失败并保留源）。'),
              for (final warning in preflight.warnings)
                Text('提醒：$warning', style: theme.textTheme.bodySmall),
              const SizedBox(height: 6),
              const Text('预检不写盘、不调用写探针；确认后服务还会在锁内重检指纹。'),
            ],
          ),
        ),
      ),
    ];

    if (preflight.blockers.isNotEmpty) {
      widgets.add(
        Card(
          key: const ValueKey('pixiv-merge-blockers'),
          color: theme.colorScheme.errorContainer,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('阻塞项（${preflight.blockers.length}）：请处理后再「重新预检」',
                    style: theme.textTheme.titleMedium),
                for (final blocker in preflight.blockers) ...<Widget>[
                  const SizedBox(height: 6),
                  SelectableText('· ${blocker.message}',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  if (blocker.code == 'relatedDownloadTasks')
                    const Text(
                      '相关未完成任务：本流程不会自动暂停、取消或改写任务或队列；'
                      '请到下载列表等待完成/自行取消并清理后重新预检。',
                    ),
                  if (blocker.detail != null)
                    for (final line in blocker.detail!.split('\n'))
                      if (line.trim().isNotEmpty) SelectableText('  - $line'),
                  for (final path in blocker.paths) ...<Widget>[
                    SelectableText('  $path', style: theme.textTheme.bodySmall),
                    TextButton(
                      onPressed: () => _copyText(path),
                      child: const Text('复制路径'),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
      );
    }

    if (plan.items.isNotEmpty) {
      final preview = plan.items.take(80).toList();
      widgets.add(
        Card(
          child: ExpansionTile(
            key: const ValueKey('pixiv-merge-preflight-items'),
            title: Text('查看预检清单（${plan.items.length} 项）'),
            subtitle: const Text('可迁移 / 重复 / 冲突 / 未处理预览；只读'),
            childrenPadding: const EdgeInsets.symmetric(horizontal: 8),
            children: <Widget>[
              for (final item in preview)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '${item.title.isEmpty ? item.workId : item.title} · '
                        '${_mergeStateLabel(item.state)}',
                        style: theme.textTheme.titleSmall,
                      ),
                      SelectableText('原因：${item.displayReason}'),
                      SelectableText('源：${item.sourcePath}'),
                      if (item.targetPath != null)
                        SelectableText('拟目标：${item.targetPath}'),
                    ],
                  ),
                ),
              if (plan.items.length > preview.length)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: Text('仅显示前 ${preview.length} 项（共 ${plan.items.length} 项）；完整结果以报告为准。'),
                ),
            ],
          ),
        ),
      );
    }

    widgets.add(
      Wrap(
        spacing: 8,
        runSpacing: 6,
        children: <Widget>[
          FilledButton.icon(
            key: const ValueKey('pixiv-merge-start'),
            onPressed: (preflight.canStart && !_preflighting && !_busy)
                ? _showConfirmAndStart
                : null,
            icon: const Icon(Icons.merge_type, size: 18),
            label: const Text('开始合并'),
          ),
          OutlinedButton(
            key: const ValueKey('pixiv-merge-preflight-refresh'),
            onPressed: _preflighting || _busy || _targetRoot == null
                ? null
                : () => _selectTarget(_targetRoot!),
            child: const Text('重新预检'),
          ),
          if (!preflight.canStart)
            const Text('存在阻塞项：开始按钮已禁用；请处理阻塞项后重新预检。'),
        ],
      ),
    );
    return widgets;
  }

  Future<void> _copyText(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) setState(() => _notice = '已复制路径：$text');
    } catch (e) {
      if (mounted) setState(() => _notice = '复制路径失败：$e');
    }
  }
}

/// 启动恢复 Host（计划 126 §12）：只包裹通过应用锁与引导后的 `MainPage`。
///
/// * 仅当 `PixivLibraryMergeGate` 的启动快照有 pending/corrupt 时由
///   `startupHome()` 创建；不抢在 Auth/Onboarding 前。
/// * 只读 journal 状态，不自动 resume、不写探针、不删除任何 journal。
/// * 「稍后处理」只在本次页面实例隐藏提示；设置入口与报告入口仍可重新进入。
class PixivLibraryMergeRecoveryHost extends StatefulWidget {
  const PixivLibraryMergeRecoveryHost({
    super.key,
    required this.child,
    this.dependencies = const PixivLibraryMergeUiDependencies(),
  });

  final Widget child;
  final PixivLibraryMergeUiDependencies dependencies;

  @override
  State<PixivLibraryMergeRecoveryHost> createState() =>
      _PixivLibraryMergeRecoveryHostState();
}

class _PixivLibraryMergeRecoveryHostState
    extends State<PixivLibraryMergeRecoveryHost> {
  MergeJournalStatus? _status;
  String? _readError;
  bool _dismissed = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    try {
      ensurePixivLibraryMergeResumeHandlerRegistered();
    } catch (_) {}
    _refreshStatus();
  }

  void _refreshStatus() {
    MergeJournalStatus? status;
    String? error;
    try {
      status = widget.dependencies.readJournalStatus(
        options: widget.dependencies.options,
      );
    } catch (e) {
      error = '读取 Pixiv 库合并恢复状态失败：$e';
    }
    if (!mounted) return;
    setState(() {
      _status = status;
      _readError = error;
      _loading = false;
    });
  }

  Future<void> _openMerge({required bool autoResume}) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PixivLibraryMergePage(
          dependencies: widget.dependencies,
          autoResumeOnOpen: autoResume,
        ),
      ),
    );
    if (!mounted) return;
    _refreshStatus();
  }

  void _openReports({String? mergeId}) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PixivLibraryMergeReportPage(
          options: widget.dependencies.options,
          readReports: widget.dependencies.readReports,
          readReport: widget.dependencies.readReport,
          initialMergeId: mergeId,
          pickExportDirectory: widget.dependencies.pickExportDirectory,
          residueService: widget.dependencies.residueService,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final showBanner = !_dismissed &&
        !_loading &&
        ((status?.exists ?? false) || _readError != null);
    return Stack(
      children: <Widget>[
        widget.child,
        if (showBanner)
          Positioned(
            left: 12,
            right: 12,
            bottom: 16 + MediaQuery.paddingOf(context).bottom,
            child: Material(
              key: const ValueKey('pixiv-merge-recovery-banner'),
              elevation: 6,
              borderRadius: BorderRadius.circular(12),
              color: status?.isValid == true
                  ? Theme.of(context).colorScheme.tertiaryContainer
                  : Theme.of(context).colorScheme.errorContainer,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: _buildBannerContent(context, status),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  List<Widget> _buildBannerContent(
    BuildContext context,
    MergeJournalStatus? status,
  ) {
    final theme = Theme.of(context);
    if (_readError != null) {
      return <Widget>[
        Text('Pixiv 库合并恢复状态读取失败',
            style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        SelectableText(_readError!),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          children: <Widget>[
            TextButton(
              key: const ValueKey('pixiv-merge-recovery-later'),
              onPressed: () => setState(() => _dismissed = true),
              child: const Text('稍后处理'),
            ),
            TextButton(
              onPressed: _refreshStatus,
              child: const Text('重新读取'),
            ),
          ],
        ),
      ];
    }
    if (status == null) return const <Widget>[];
    if (!status.isValid) {
      return <Widget>[
        Row(
          children: <Widget>[
            Icon(Icons.warning_amber_rounded,
                color: theme.colorScheme.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text('Pixiv 库合并状态损坏，相关写入与扫描已冻结以保护数据',
                  style: theme.textTheme.titleMedium),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const Text(
          '不会删除 journal；请保留下面的目录供诊断，不要手动删除。'
          '可查看报告/诊断，或稍后处理。',
        ),
        if (status.path.isNotEmpty) SelectableText('合并目录：${status.path}'),
        if (status.error != null) SelectableText('原因：${status.error}'),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: <Widget>[
            OutlinedButton(
              key: const ValueKey('pixiv-merge-recovery-report'),
              onPressed: () => _openReports(),
              child: const Text('查看报告 / 诊断'),
            ),
            TextButton(
              key: const ValueKey('pixiv-merge-recovery-later'),
              onPressed: () => setState(() => _dismissed = true),
              child: const Text('稍后处理'),
            ),
          ],
        ),
      ];
    }
    return <Widget>[
      Row(
        children: <Widget>[
          Icon(Icons.merge_type, color: theme.colorScheme.onTertiaryContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text('Pixiv 库合并未完成', style: theme.textTheme.titleMedium),
          ),
        ],
      ),
      const SizedBox(height: 4),
      const Text(
        '源/目标根写与扫描已冻结以保护数据；不会自动继续。'
        '请选择「继续合并」显式恢复，或「查看报告」/「稍后处理」。',
      ),
      const SizedBox(height: 4),
      if (status.mergeId != null) SelectableText('mergeId：${status.mergeId}'),
      Text('阶段：${status.phase == null ? '未知' : _mergePhaseLabel(status.phase!)}'),
      if (status.sourceRoot != null)
        SelectableText('源根：${status.sourceRoot}'),
      if (status.targetRoot != null)
        SelectableText('目标库：${status.targetRoot}'),
      const SizedBox(height: 6),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: <Widget>[
          FilledButton(
            key: const ValueKey('pixiv-merge-recovery-resume'),
            onPressed: () => _openMerge(autoResume: true),
            child: const Text('继续合并'),
          ),
          OutlinedButton(
            key: const ValueKey('pixiv-merge-recovery-report'),
            onPressed: () => _openReports(mergeId: status.mergeId),
            child: const Text('查看报告'),
          ),
          TextButton(
            key: const ValueKey('pixiv-merge-recovery-later'),
            onPressed: () => setState(() => _dismissed = true),
            child: const Text('稍后处理'),
          ),
        ],
      ),
    ];
  }
}
