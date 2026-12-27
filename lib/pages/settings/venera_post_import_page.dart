/// 导入后「更新信息 + 匹配」进度页（124 §124.16）。
///
/// ## 这个页面在解决什么
///
/// 用户 2026-12-26 真机反馈：收藏那边自动更新了信息（封面 / 标签 / 作者），
/// 导入管理页却还是「已匹配 0 / 待匹配 50」——两套状态各自为政；而且导入完成后
/// 结果页就结束了，用户还得自己去匹配页点匹配。本页把导入后的收尾串成一条线：
///
/// ```text
/// 导入完成（venera · 连同下载目录 · 暂存库建成）
///   ├─ 没找到「已下载清单」且没手动选过 → 选夹页（包内夹，可选 / 可跳过）
///   └─ 自动认领 / 已手动选过 → 直接进进度页
/// → 进度页：① 更新信息 → ② 匹配 → 结果（去导入管理 / 完成）
/// ```
///
/// ## 两个阶段与合并进度
///
/// - **阶段 1「更新信息」**：对「已下载清单」收藏夹逐条跑现有的
///   [updateLocalFavoritesCardInfo]（一次详情拿全名 / 作者 / 标签 / 封面）。
///   该函数每条 `updated` / `unchanged` 成功后会同步匹配队列（按收藏身份把
///   对应待匹配行标 matched，见 `syncVeneraMatchAfterFavoriteInfoUpdate`）——
///   用户要的「更新信息成功即同步已匹配」就在这里生效；本页不再重复同步。
/// - **阶段 2「匹配」**：重读剩余待匹配数 → 静态预检（有问题弹窗，用户可选
///   跳过匹配）→ `VeneraMatchRunner.runBatch(allUnmatched)`。只跑剩下的，
///   已因更新信息同步成 matched 的条目不会再被匹配到。
/// - **合并进度**：一条 `LinearProgressIndicator`，分母 = 更新信息总条数 +
///   当前待匹配条数，分子 = 两阶段已完成条数；同时分两行展示各阶段状态
///   （等待中 / 进行中 / 已完成 / 已跳过 / 已取消 / 失败）与当前计数。
///
/// ## 边界
///
/// - 只给 `withDownloadDir` 且导入结果 `ok`、暂存库建成时用（导入页负责判定）；
///   `dataOnly` / 原项目 / 暂存库失败仍走原结果页。
/// - **不**加 124.14 的网络可用性闸门（用户明说只放在导入前）；匹配前只做
///   既有静态预检（不联网）。
/// - 运行中锁返回（`PopScope`），底部「取消」→ 更新信息以 `isCancelled` 收尾、
///   匹配 `runner.cancel()`，已完成的保留并显示结果；done 后「完成」pop(true)
///   由导入页关闭整个导入路由，系统返回 / 返回按钮 pop(false) 回导入结果页。
/// - 所有真实 IO（更新链路 / 匹配执行器 / 匹配库 / 选夹器 / 管理页）都可注入，
///   widget 测试不会真的联网或写库。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:picakeep/foundation/local_favorites_update.dart'
    show LocalFavoriteUpdateReport, updateLocalFavoritesCardInfo;
import 'package:picakeep/foundation/venera_download_list.dart'
    show VeneraDownloadListOutcome, veneraDownloadListFolderName;
import 'package:picakeep/foundation/venera_manual_download_list.dart'
    show
        VeneraDownloadListFolderOption,
        VeneraManualDownloadListSelection,
        saveVeneraManualDownloadListSelection,
        veneraManualDownloadListSourcePackage;
import 'package:picakeep/foundation/venera_match_precheck.dart'
    show
        VeneraMatchPrecheckProbe,
        VeneraMatchPrecheckResult,
        runVeneraMatchPrecheck,
        selectVeneraMatchPrecheckEntries;
import 'package:picakeep/foundation/venera_match_runner.dart'
    show
        VeneraMatchBatchReport,
        VeneraMatchBatchScope,
        VeneraMatchProgress,
        VeneraMatchRunner,
        VeneraMatchStage;
import 'package:picakeep/foundation/venera_match_store.dart'
    show VeneraMatchEntry, VeneraMatchStore, normalizeVeneraMatchRoot;
import 'package:picakeep/pages/venera_import_management_page.dart'
    show VeneraImportManagementPage, showVeneraDownloadListFolderPicker;
import 'package:picakeep/tools/translations.dart';

/// 更新信息阶段注入：生产走 [updateLocalFavoritesCardInfo]（真实网络 / 写库）。
typedef VeneraPostImportUpdateRunner = Future<LocalFavoriteUpdateReport>
    Function(
  String folder, {
  void Function(int completed, int total)? onProgress,
  bool Function()? isCancelled,
});

/// 选夹弹层注入（测试用）；生产走 [showVeneraDownloadListFolderPicker]。
typedef VeneraPostImportFolderPicker = Future<VeneraDownloadListFolderOption?>
    Function(
  BuildContext context, {
  required List<VeneraDownloadListFolderOption> options,
  String? currentFolderName,
  String? description,
});

/// 生产默认的「更新信息」阶段：整夹逐条走既有链路（成功即同步匹配队列）。
Future<LocalFavoriteUpdateReport> _defaultPostImportUpdateRunner(
  String folder, {
  void Function(int completed, int total)? onProgress,
  bool Function()? isCancelled,
}) {
  return updateLocalFavoritesCardInfo(
    folder,
    onProgress: onProgress,
    isCancelled: isCancelled,
  );
}

Future<VeneraDownloadListFolderOption?> _defaultPostImportFolderPicker(
  BuildContext context, {
  required List<VeneraDownloadListFolderOption> options,
  String? currentFolderName,
  String? description,
}) {
  return showVeneraDownloadListFolderPicker(
    context,
    options: options,
    currentFolderName: currentFolderName,
    description: description,
  );
}

/// 页面大阶段。
enum _Phase {
  /// 没找到「已下载清单」且没手动选过：先手选（也可跳过只匹配）。
  pickFolder,

  /// 更新信息 + 匹配执行中（进度条推进）。
  running,

  /// 结束（结果摘要 + 入口按钮）。
  done,
}

/// 运行中的子阶段（只用于展示更新信息 / 匹配哪段在跑）。
enum _RunStage { update, match, idle }

/// 单个阶段的展示状态。
enum _StageState { waiting, running, done, skipped, cancelled, failed }

/// 导入后「更新信息 + 匹配」进度页。
class VeneraPostImportPage extends StatefulWidget {
  const VeneraPostImportPage({
    super.key,
    required this.rootPath,
    required this.outcome,
    this.folderOptions = const <VeneraDownloadListFolderOption>[],
    this.autoFolderName,
    this.initialFolderName,
    this.updateRunner,
    this.matchRunner,
    this.store,
    this.precheckProbe,
    this.folderPicker,
    this.matchManagementPageBuilder,
  });

  /// 归一化后的 venera 暂存根（匹配库按它隔离；必填非空）。
  final String rootPath;

  /// 导入期「已下载清单」认领结果：`missing` 且没有已保存的手动选择 →
  /// 先进选夹页；其它（matched / skipped）直接进进度页。
  final VeneraDownloadListOutcome outcome;

  /// 选夹页的候选（包内收藏夹：夹名 + 条数）。
  final List<VeneraDownloadListFolderOption> folderOptions;

  /// 导入期自动认领到的「已下载清单」夹名（outcome == matched 时）。
  final String? autoFolderName;

  /// 已保存的手动选择夹名（prefs，按根隔离；优先于自动认领）。
  final String? initialFolderName;

  /// 更新信息阶段注入；为空用 [updateLocalFavoritesCardInfo]。
  final VeneraPostImportUpdateRunner? updateRunner;

  /// 匹配执行器注入；为空新建 [VeneraMatchRunner]（真实网络）。
  final VeneraMatchRunner? matchRunner;

  /// 匹配库注入；为空用 [VeneraMatchStore.instance]。
  final VeneraMatchStore? store;

  /// 匹配前静态预检探针注入；为空用默认（不联网）。
  final VeneraMatchPrecheckProbe? precheckProbe;

  /// 选夹弹层注入；为空用 [showVeneraDownloadListFolderPicker]。
  final VeneraPostImportFolderPicker? folderPicker;

  /// 「去 venera 导入管理」页面构造（测试注入用；为空打开
  /// [VeneraImportManagementPage]）。
  final WidgetBuilder? matchManagementPageBuilder;

  @override
  State<VeneraPostImportPage> createState() => _VeneraPostImportPageState();
}

class _VeneraPostImportPageState extends State<VeneraPostImportPage> {
  late final VeneraMatchRunner _matchRunner =
      widget.matchRunner ?? VeneraMatchRunner();
  late final VeneraMatchStore _store =
      widget.store ?? VeneraMatchStore.instance;

  _Phase _phase = _Phase.running;
  _RunStage _stage = _RunStage.update;

  /// 当前「已下载清单」收藏夹名（空 = 没有 → 跳过更新信息阶段）。
  String _folderName = '';

  bool _running = false;
  bool _cancelled = false;
  bool _picking = false;
  String? _pickError;

  // 阶段 1：更新信息。
  int _updateDone = 0;
  int _updateTotal = 0;
  LocalFavoriteUpdateReport? _updateReport;
  bool _updateSkipped = false;
  String? _updateError;

  // 阶段 2：匹配。
  bool _matchSkipped = false;
  String? _matchSkipReason;
  int _matchDone = 0;
  int _matchTotal = 0;
  VeneraMatchProgress? _matchProgress;
  VeneraMatchBatchReport? _matchReport;
  String? _matchError;

  @override
  void initState() {
    super.initState();
    _folderName = _resolveInitialFolder();
    _updateSkipped = _folderName.isEmpty;
    _phase = _needsFolderPick ? _Phase.pickFolder : _Phase.running;
    if (!_needsFolderPick) {
      // 等首帧建完再自动开跑：initState 里不 setState，也不在 build 中做 IO。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_runAll());
      });
    }
  }

  @override
  void dispose() {
    // 路由被外部移除时别让匹配在后台继续发请求（正常完成 / 取消时它已不在跑）。
    _matchRunner.cancel();
    super.dispose();
  }

  bool get _needsFolderPick =>
      widget.outcome == VeneraDownloadListOutcome.missing &&
      _resolveInitialFolder().isEmpty;

  /// 进入进度页时「已下载清单」夹名的初始值：已保存的手动选择优先（匹配页换成
  /// 本地夹也走这里），其次导入期自动认领的夹名；都没有 → 空。
  String _resolveInitialFolder() {
    final saved = widget.initialFolderName?.trim() ?? '';
    if (saved.isNotEmpty) return saved;
    return widget.autoFolderName?.trim() ?? '';
  }

  // ── 进度 ─────────────────────────────────────────────────────────────────

  int _clamp(int value, int max) {
    if (value < 0) return 0;
    if (value > max) return max;
    return value;
  }

  /// 合并进度：两阶段「已完成 / 总条数」。总数为 0 → null（不确定进度条）。
  double? get _overallProgress {
    if (_phase == _Phase.done) return 1;
    final total = _updateTotal + _matchTotal;
    if (total <= 0) return null;
    final done =
        _clamp(_updateDone, _updateTotal) + _clamp(_matchDone, _matchTotal);
    return (done / total).clamp(0.0, 1.0);
  }

  String get _overallLabel {
    if (_phase == _Phase.done) return '全部处理完成'.tl;
    final total = _updateTotal + _matchTotal;
    if (total <= 0) return '准备中…'.tl;
    final done =
        _clamp(_updateDone, _updateTotal) + _clamp(_matchDone, _matchTotal);
    return '总进度 $done / $total 条'.tl;
  }

  // ── 阶段状态 ──────────────────────────────────────────────────────────────

  _StageState get _updateState {
    if (_updateError != null) return _StageState.failed;
    final report = _updateReport;
    if (report != null) {
      return report.cancelled ? _StageState.cancelled : _StageState.done;
    }
    if (_updateSkipped) return _StageState.skipped;
    if (_running && _stage == _RunStage.update) return _StageState.running;
    return _StageState.waiting;
  }

  _StageState get _matchState {
    if (_matchError != null) return _StageState.failed;
    final report = _matchReport;
    if (report != null) {
      return report.cancelledByUser ? _StageState.cancelled : _StageState.done;
    }
    if (_matchSkipped) return _StageState.skipped;
    if (_running && _stage == _RunStage.match) return _StageState.running;
    return _StageState.waiting;
  }

  String get _updateDetail {
    switch (_updateState) {
      case _StageState.waiting:
        return '等待开始'.tl;
      case _StageState.running:
        return '正在逐条更新封面 / 作者 / 标签；成功一条就同步一条为已匹配…'.tl;
      case _StageState.skipped:
        return '没有已下载清单收藏夹，已跳过更新信息'.tl;
      case _StageState.failed:
        return '更新信息失败：${_updateError ?? '未知错误'}'.tl;
      case _StageState.cancelled:
        final done = (_updateReport?.updated ?? 0) + (_updateReport?.unchanged ?? 0);
        return '已取消，剩余条目未处理（已处理 $done 条）'.tl;
      case _StageState.done:
        final report = _updateReport!;
        final parts = <String>[
          '成功 ${report.updated + report.unchanged} 条',
          if (report.updated > 0) '已更新 ${report.updated}',
          if (report.unchanged > 0) '已是最新 ${report.unchanged}',
          if (report.unsupported > 0) '不支持 ${report.unsupported}',
          if (report.failed > 0) '失败 ${report.failed}',
        ];
        return parts.join('，').tl;
    }
  }

  String get _matchDetail {
    switch (_matchState) {
      case _StageState.waiting:
        return '等更新信息跑完后开始（只跑剩下的未匹配条目）'.tl;
      case _StageState.running:
        final detailStage = _matchProgress?.stage == VeneraMatchStage.searching
            ? '搜索中'
            : '拉取详情并写回';
        return '$detailStage…'.tl;
      case _StageState.skipped:
        return (_matchSkipReason ?? '没有需要匹配的条目').tl;
      case _StageState.failed:
        return '匹配失败：${_matchError ?? '未知错误'}'.tl;
      case _StageState.cancelled:
        final report = _matchReport!;
        return '已取消，剩余条目未处理（已匹配 ${report.success} 条）'.tl;
      case _StageState.done:
        final report = _matchReport!;
        final parts = <String>[
          '已匹配 ${report.success} 条',
          if (report.notFound > 0) '未找到 ${report.notFound}',
          if (report.unsupported > 0) '不支持 ${report.unsupported}',
          if (report.failed > 0) '失败 ${report.failed}',
        ];
        return parts.join('，').tl;
    }
  }

  // ── 执行 ─────────────────────────────────────────────────────────────────

  void _startFlow() {
    if (_running) return;
    if (mounted) {
      setState(() {
        _phase = _Phase.running;
        _stage = _RunStage.update;
        _cancelled = false;
      });
    }
    unawaited(_runAll());
  }

  /// 读当前待匹配数（`covered` + `uncovered`）。库不存在 / 不可读 → 0。
  Future<int> _pendingCount() async {
    try {
      final entries = await _store.listEntries(rootPath: widget.rootPath);
      return entries.where((entry) => entry.isPending).length;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _runAll() async {
    if (_running) return;
    _running = true;
    _cancelled = false;
    _updateReport = null;
    _updateError = null;
    _updateDone = 0;
    _updateTotal = 0;
    _updateSkipped = _folderName.isEmpty;
    _matchReport = null;
    _matchError = null;
    _matchSkipped = false;
    _matchSkipReason = null;
    _matchProgress = null;
    _matchDone = 0;
    _matchTotal = 0;
    _phase = _Phase.running;
    _stage = _RunStage.update;
    if (mounted) setState(() {});

    // 先读一次待匹配数做合并进度的分母；更新信息成功会同步标 matched，
    // 进入阶段 2 前会再读一次（只跑剩下的）。
    setState(() => _matchTotal = 0);
    final pendingBefore = await _pendingCount();
    if (!mounted) return;
    setState(() => _matchTotal = pendingBefore);
    if (_cancelled) {
      _finishRun();
      return;
    }

    // 阶段 1：更新信息（整夹逐条；成功一条 → 匹配队列同步一条已匹配）。
    if (!_updateSkipped) {
      await _runUpdateStage();
    }
    if (!mounted) return;
    if (_cancelled) {
      _finishRun();
      return;
    }

    // 阶段 2：匹配（只跑剩下的未匹配行）。
    final pending = await _pendingCount();
    if (!mounted) return;
    setState(() {
      _matchTotal = pending;
      _matchDone = 0;
    });
    if (_cancelled) {
      _finishRun();
      return;
    }
    if (pending == 0) {
      setState(() {
        _matchSkipped = true;
        _matchSkipReason = '没有待匹配的条目';
      });
      _finishRun();
      return;
    }
    final proceed = await _confirmPrecheckIfNeeded();
    if (!mounted) return;
    if (!proceed) {
      setState(() {
        _matchSkipped = true;
        _matchSkipReason = '匹配前预检未确认，已跳过匹配';
      });
      _finishRun();
      return;
    }
    if (_cancelled) {
      _finishRun();
      return;
    }
    await _runMatchStage();
    if (!mounted) return;
    _finishRun();
  }

  Future<void> _runUpdateStage() async {
    if (!mounted) return;
    setState(() {
      _stage = _RunStage.update;
      _updateDone = 0;
      _updateTotal = 0;
    });
    final runner = widget.updateRunner ?? _defaultPostImportUpdateRunner;
    try {
      final report = await runner(
        _folderName,
        onProgress: (completed, total) {
          if (!mounted) return;
          setState(() {
            _updateDone = completed;
            _updateTotal = total;
          });
        },
        isCancelled: () => _cancelled,
      );
      if (!mounted) return;
      setState(() => _updateReport = report);
      if (report.cancelled) _cancelled = true;
    } catch (error) {
      if (mounted) setState(() => _updateError = '$error');
    }
  }

  Future<void> _runMatchStage() async {
    if (!mounted) return;
    setState(() {
      _stage = _RunStage.match;
      _matchDone = 0;
    });
    try {
      final report = await _matchRunner.runBatch(
        rootPath: widget.rootPath,
        scope: VeneraMatchBatchScope.allUnmatched,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() {
            _matchDone = progress.completed;
            if (progress.total > 0) _matchTotal = progress.total;
            _matchProgress = progress;
          });
        },
      );
      if (!mounted) return;
      setState(() => _matchReport = report);
    } catch (error) {
      if (mounted) setState(() => _matchError = '$error');
    }
  }

  /// 匹配前静态预检（不联网）：有问题弹窗问「仍然匹配 / 跳过匹配」；
  /// 无问题直接返回 true；读库 / 预检失败不阻塞匹配（沿用管理页口径）。
  Future<bool> _confirmPrecheckIfNeeded() async {
    List<VeneraMatchEntry> entries;
    try {
      entries = await _store.listEntries(rootPath: widget.rootPath);
    } catch (_) {
      return true;
    }
    if (entries.isEmpty) return true;
    VeneraMatchPrecheckResult precheck;
    try {
      precheck = runVeneraMatchPrecheck(
        entries: selectVeneraMatchPrecheckEntries(
          entries,
          VeneraMatchBatchScope.allUnmatched,
        ),
        probe: widget.precheckProbe ?? const VeneraMatchPrecheckProbe(),
      );
    } catch (_) {
      return true;
    }
    if (!precheck.hasIssues) return true;
    if (!mounted) return false;
    return _showPrecheckDialog(precheck);
  }

  Future<bool> _showPrecheckDialog(VeneraMatchPrecheckResult result) async {
    final proceed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          key: const ValueKey('venera-post-import-precheck-dialog'),
          title: Text('匹配前预检'.tl),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '发现 ${result.issues.length} 个可能影响匹配的问题：'.tl,
                    style: theme.textTheme.bodyMedium,
                  ),
                  for (final issue in result.issues)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            issue.title.tl,
                            style: theme.textTheme.titleSmall?.copyWith(
                              color: theme.colorScheme.error,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(issue.detail.tl, style: theme.textTheme.bodySmall),
                          const SizedBox(height: 2),
                          Text(
                            '建议：${issue.suggestion}'.tl,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey('venera-post-import-precheck-skip'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text('跳过匹配'.tl),
            ),
            FilledButton(
              key: const ValueKey('venera-post-import-precheck-proceed'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('仍然匹配'.tl),
            ),
          ],
        );
      },
    );
    return proceed == true;
  }

  void _finishRun() {
    if (!mounted) return;
    setState(() {
      _running = false;
      _phase = _Phase.done;
      _stage = _RunStage.idle;
    });
  }

  /// 运行中「取消」：更新信息阶段由 `isCancelled` 让循环收尾（报告 cancelled），
  /// 匹配阶段 `runner.cancel()` 取消排队任务；已完成的保留。
  void _cancel() {
    if (!_running || _cancelled) return;
    setState(() => _cancelled = true);
    _matchRunner.cancel();
  }

  // ── 手选收藏夹（没找到「已下载清单」时）─────────────────────────────────

  Future<void> _pickFolder() async {
    if (_picking || _running) return;
    setState(() {
      _picking = true;
      _pickError = null;
    });
    final picker = widget.folderPicker ?? _defaultPostImportFolderPicker;
    VeneraDownloadListFolderOption? picked;
    try {
      picked = await picker(
        context,
        options: widget.folderOptions,
        currentFolderName: _folderName.isEmpty ? null : _folderName,
        description: '从导入包的收藏夹里选一个，把它当作「已下载清单」。',
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _picking = false;
        _pickError = '选择收藏夹失败：$error';
      });
      return;
    }
    if (!mounted) return;
    final choice = picked;
    if (choice == null) {
      setState(() => _picking = false);
      return;
    }
    final selection = VeneraManualDownloadListSelection(
      rootPath: normalizeVeneraMatchRoot(widget.rootPath),
      folderName: choice.folderName,
      entryCount: choice.entryCount,
      source: veneraManualDownloadListSourcePackage,
    );
    try {
      await saveVeneraManualDownloadListSelection(selection);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _picking = false;
        _pickError = '记录手动选择失败：$error';
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _picking = false;
      _folderName = choice.folderName;
      _updateSkipped = false;
    });
    // 选好夹 = 进入进度页并开跑（用户不用再点一次开始）。
    _startFlow();
  }

  void _skipPick() {
    if (_picking || _running) return;
    setState(() {
      _folderName = '';
      _updateSkipped = true;
    });
    _startFlow();
  }

  Future<void> _openManagement() async {
    if (_running) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: widget.matchManagementPageBuilder ??
            (BuildContext context) => const VeneraImportManagementPage(),
      ),
    );
  }

  // ── 构建 ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _phase != _Phase.running,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_phase == _Phase.running) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(content: Text('正在更新信息与匹配，请先点「取消」再离开'.tl)),
          );
        }
      },
      child: _phase == _Phase.pickFolder
          ? _buildPickPage(context)
          : _buildProgressPage(context),
    );
  }

  /// 与导入结果页同一套外壳：居中卡片（maxWidth 560 / maxHeight 620）+ 底部按钮区。
  Widget _pageShell(
    BuildContext context, {
    required Widget body,
    required Widget bottom,
  }) {
    final theme = Theme.of(context);
    return Scaffold(
      backgroundColor: theme.colorScheme.surfaceContainerLow,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560, maxHeight: 620),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 20),
              child: Material(
                color: theme.colorScheme.surface,
                elevation: 1,
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: <Widget>[
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(24, 24, 24, 8),
                        child: body,
                      ),
                    ),
                    bottom,
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPickPage(BuildContext context) {
    final theme = Theme.of(context);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(
              Icons.playlist_add_check_circle_outlined,
              size: 40,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '选择已下载清单收藏夹'.tl,
                key: const ValueKey('venera-post-import-pick-title'),
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          '没找到 $veneraDownloadListFolderName 这个收藏夹。'
                  '可以从导入包的收藏夹里选一个，把它当作「已下载清单」；'
                  '选好后会先更新信息，再匹配剩下的条目。'
              .tl,
          key: const ValueKey('venera-post-import-pick-hint'),
          style: theme.textTheme.bodyLarge?.copyWith(
            height: 1.6,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        if (_pickError != null) ...<Widget>[
          const SizedBox(height: 8),
          Text(
            _pickError!.tl,
            key: const ValueKey('venera-post-import-pick-error'),
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ],
        const SizedBox(height: 12),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '接下来会做两件事'.tl,
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '① 更新信息：给「已下载清单」收藏夹里的收藏逐条更新封面 / 作者 / 标签；'
                        '更新成功的条目直接算「已匹配」，不用再跑匹配。'
                    .tl,
                style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
              ),
              const SizedBox(height: 4),
              Text(
                '② 匹配：对还没匹配的已下载条目做匹配（只跑剩下的）。'.tl,
                style: theme.textTheme.bodySmall?.copyWith(height: 1.5),
              ),
            ],
          ),
        ),
      ],
    );
    final bottom = Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const ValueKey('venera-post-import-pick-folder'),
              style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
              onPressed: _picking ? null : _pickFolder,
              icon: const Icon(Icons.folder_special_outlined, size: 18),
              label: Text('手动选择收藏夹'.tl),
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            width: double.infinity,
            child: TextButton(
              key: const ValueKey('venera-post-import-pick-skip'),
              onPressed: _picking ? null : _skipPick,
              child: Text('跳过，直接匹配'.tl),
            ),
          ),
          SizedBox(
            width: double.infinity,
            child: TextButton(
              key: const ValueKey('venera-post-import-pick-back'),
              onPressed: _picking
                  ? null
                  : () => Navigator.of(context).pop(false),
              child: Text('返回'.tl),
            ),
          ),
        ],
      ),
    );
    return _pageShell(context, body: body, bottom: bottom);
  }

  Widget _buildProgressPage(BuildContext context) {
    final theme = Theme.of(context);
    final done = _phase == _Phase.done;
    final cancelled = done && _cancelled;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(
              done
                  ? (cancelled
                      ? Icons.remove_circle_outline
                      : Icons.check_circle_outline)
                  : Icons.tune_rounded,
              size: 40,
              color: cancelled
                  ? theme.colorScheme.error
                  : theme.colorScheme.primary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                (done
                        ? (cancelled ? '已取消' : '更新信息与匹配完成')
                        : '更新信息与匹配')
                    .tl,
                key: const ValueKey('venera-post-import-title'),
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          _folderLine.tl,
          key: const ValueKey('venera-post-import-folder'),
          style: theme.textTheme.bodyMedium?.copyWith(
            height: 1.5,
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 14),
        // 合并进度条：更新信息 + 匹配 共用一条；两阶段计数 / 状态在下面分开写。
        LinearProgressIndicator(
          key: const ValueKey('venera-post-import-overall-progress'),
          value: _overallProgress,
          minHeight: 6,
          borderRadius: BorderRadius.circular(3),
        ),
        const SizedBox(height: 6),
        Text(
          _overallLabel,
          key: const ValueKey('venera-post-import-overall-label'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 14),
        _stageCard(
          context,
          keyName: 'venera-post-import-update-stage',
          title: '更新信息',
          icon: Icons.drive_file_rename_outline,
          state: _updateState,
          done: _updateDone,
          total: _updateTotal,
          detail: _updateDetail,
        ),
        const SizedBox(height: 10),
        _stageCard(
          context,
          keyName: 'venera-post-import-match-stage',
          title: '匹配',
          icon: Icons.tune_rounded,
          state: _matchState,
          done: _matchDone,
          total: _matchTotal,
          detail: _matchDetail,
        ),
        if (done) ...<Widget>[
          const SizedBox(height: 12),
          _resultSummary(context),
        ],
      ],
    );
    final bottom = done
        ? Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    key: const ValueKey('venera-post-import-open-management'),
                    style:
                        OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                    onPressed: _openManagement,
                    icon: const Icon(Icons.tune_rounded, size: 18),
                    label: Text('去 venera 导入管理'.tl),
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    key: const ValueKey('venera-post-import-finish'),
                    style:
                        FilledButton.styleFrom(minimumSize: const Size(0, 48)),
                    onPressed: () => Navigator.of(context).pop(true),
                    child: Text('完成'.tl),
                  ),
                ),
              ],
            ),
          )
        : Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
            child: SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                key: const ValueKey('venera-post-import-cancel'),
                style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                onPressed: _cancelled ? null : _cancel,
                child: Text((_cancelled ? '正在取消…' : '取消').tl),
              ),
            ),
          );
    return _pageShell(context, body: body, bottom: bottom);
  }

  String get _folderLine {
    if (_folderName.isEmpty) {
      return '没有已下载清单收藏夹：跳过更新信息，直接匹配剩下的条目';
    }
    return '已下载清单收藏夹：$_folderName';
  }

  Widget _stageCard(
    BuildContext context, {
    required String keyName,
    required String title,
    required IconData icon,
    required _StageState state,
    required int done,
    required int total,
    required String detail,
  }) {
    final theme = Theme.of(context);
    final Color color;
    final IconData stateIcon;
    switch (state) {
      case _StageState.waiting:
        color = theme.colorScheme.onSurfaceVariant;
        stateIcon = Icons.radio_button_unchecked;
      case _StageState.running:
        color = theme.colorScheme.primary;
        stateIcon = Icons.autorenew_rounded;
      case _StageState.done:
        color = theme.colorScheme.primary;
        stateIcon = Icons.check_circle;
      case _StageState.skipped:
        color = theme.colorScheme.onSurfaceVariant;
        stateIcon = Icons.remove_circle_outline;
      case _StageState.cancelled:
        color = theme.colorScheme.error;
        stateIcon = Icons.cancel_outlined;
      case _StageState.failed:
        color = theme.colorScheme.error;
        stateIcon = Icons.error_outline;
    }
    final stateLabel = switch (state) {
      _StageState.waiting => '等待中',
      _StageState.running => '进行中',
      _StageState.done => '已完成',
      _StageState.skipped => '已跳过',
      _StageState.cancelled => '已取消',
      _StageState.failed => '失败',
    };
    final showCount = total > 0 || state == _StageState.running;
    return Container(
      key: ValueKey(keyName),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: state == _StageState.running
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: color,
                    ),
                  )
                : Icon(stateIcon, size: 18, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(icon, size: 16, color: color),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        title.tl,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      stateLabel.tl,
                      key: ValueKey('$keyName-state'),
                      style: theme.textTheme.labelMedium?.copyWith(color: color),
                    ),
                  ],
                ),
                // 计数单独一行：大字号 / 窄屏下与「标题 + 状态」同行会横向溢出。
                if (showCount) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    '$done / $total 条',
                    key: ValueKey('$keyName-count'),
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
                const SizedBox(height: 4),
                Text(
                  detail,
                  key: ValueKey('$keyName-detail'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    height: 1.5,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _resultSummary(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      key: const ValueKey('venera-post-import-summary'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '本次结果'.tl,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '更新信息：$_updateSummary',
            key: const ValueKey('venera-post-import-update-summary'),
            style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
          ),
          const SizedBox(height: 4),
          Text(
            '匹配：$_matchSummary',
            key: const ValueKey('venera-post-import-match-summary'),
            style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
          ),
          if (_matchError != null || _updateError != null) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              '有些步骤异常中止；已完成的条目已保留，可去「venera 导入管理」查看并重试。'.tl,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  String get _updateSummary {
    if (_updateError != null) return '失败：$_updateError';
    final report = _updateReport;
    if (report != null) {
      if (report.cancelled) {
        return '已取消（成功 ${report.updated + report.unchanged} 条，剩余未处理）';
      }
      final parts = <String>[
        '成功 ${report.updated + report.unchanged} 条',
        if (report.updated > 0) '已更新 ${report.updated}',
        if (report.unchanged > 0) '已是最新 ${report.unchanged}',
        if (report.unsupported > 0) '不支持 ${report.unsupported}',
        if (report.failed > 0) '失败 ${report.failed}',
      ];
      return parts.join('，');
    }
    if (_updateSkipped) return '已跳过（没有已下载清单收藏夹）';
    return '未完成';
  }

  String get _matchSummary {
    if (_matchError != null) return '失败：$_matchError';
    final report = _matchReport;
    if (report != null) {
      if (report.cancelledByUser) {
        return '已取消（已匹配 ${report.success} 条，剩余未处理）';
      }
      final parts = <String>[
        '已匹配 ${report.success} 条',
        if (report.notFound > 0) '未找到 ${report.notFound}',
        if (report.unsupported > 0) '不支持 ${report.unsupported}',
        if (report.failed > 0) '失败 ${report.failed}',
      ];
      return parts.join('，');
    }
    if (_matchSkipped) return _matchSkipReason ?? '已跳过';
    return '未完成';
  }
}
