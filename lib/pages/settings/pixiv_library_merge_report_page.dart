/// Pixiv 库合并持久报告页（计划 126 §11.5 / §12，P-M4）。
///
/// 报告列表与详情都从持久报告 JSON 读取，不依赖 Snackbar；损坏/缺失报告
/// 显示明确状态、不删除文件、不抛异常。详情提供状态筛选与「保留项/未移动项」
/// 分组（side/reason/folder/路径筛选），并可从每条保留项进入只读残留页。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_residue.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_directory_picker.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_residue_page.dart';
import 'package:picakeep/tools/translations.dart';

typedef PixivLibraryMergeReportsReader = List<MergeStoredReport> Function({
  PixivLibraryMergeOptions? options,
});
typedef PixivLibraryMergeSingleReportReader = MergeStoredReport Function(
  String mergeId, {
  PixivLibraryMergeOptions? options,
});

MergeStoredReport _readStoredPixivMergeReport(
  String mergeId, {
  PixivLibraryMergeOptions? options,
}) =>
    readPixivLibraryMergeReport(mergeId, options: options);

String _reportTimeLabel(int? ms) {
  if (ms == null || ms <= 0) return '时间未知';
  final local = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

String _reportBytesLabel(int bytes) {
  if (bytes < 0) return '—';
  if (bytes < 1024) return '$bytes B';
  final kib = bytes / 1024;
  if (kib < 1024) return '${kib.toStringAsFixed(1)} KiB';
  final mib = kib / 1024;
  if (mib < 1024) return '${mib.toStringAsFixed(1)} MiB';
  return '${(mib / 1024).toStringAsFixed(2)} GiB';
}

String _reportDurationLabel(int? ms) {
  if (ms == null || ms < 0) return '—';
  if (ms < 1000) return '$ms ms';
  final seconds = ms / 1000;
  if (seconds < 60) return '${seconds.toStringAsFixed(1)} 秒';
  final minutes = seconds / 60;
  return '${minutes.toStringAsFixed(1)} 分钟';
}

String _reportItemStateLabel(MergeItemState state) {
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

String _reportKindLabel(MergeRetainedKind kind) {
  switch (kind) {
    case MergeRetainedKind.duplicate:
      return '重复';
    case MergeRetainedKind.conflict:
      return '冲突';
    case MergeRetainedKind.failed:
      return '失败';
    case MergeRetainedKind.unprocessed:
      return '未处理';
    case MergeRetainedKind.nonPixivRow:
      return '非 Pixiv 行';
    case MergeRetainedKind.unknownEntry:
      return '未引用项';
  }
}

String _reportSideLabel(MergeSide side) =>
    side == MergeSide.source ? '源根' : '目标库';

String _reportReasonLabel(String reason) {
  final described = MergeReasonCode.describe(reason);
  if (described == reason) return reason.isEmpty ? '未知原因' : reason;
  return '$described（$reason）';
}

String _reportBoolLabel(bool? value) =>
    value == null ? '未知' : (value ? '是' : '否');

/// 固定摘要文案：N 取源侧 `retainedItems` 去重计数（与 retainedCounts 同源）。
String pixivLibraryMergeRetainedSummary(int sourceCount) =>
    '源根保留的重复/冲突/非 Pixiv/未知项 $sourceCount 项，仍在原路径，不在应用库展示；目标既有保留项不动';

String _reportPhaseLabel(MergeReport report) {
  if (report.partial) return '部分完成，可继续合并';
  if (report.phase == MergePhase.completed) return '合并成功';
  if (report.phase == MergePhase.stopped) return '已停止';
  if (report.phase == MergePhase.failed) return '未完成 / 失败';
  if (report.phase == MergePhase.reporting) return '正在生成报告';
  return '报告（${report.phase.wire}）';
}

int _distinctSourceRetainedCount(MergeReport report) {
  final keys = <String>{};
  for (final item in report.retainedItems) {
    if (item.side == MergeSide.source && item.retainedKey.isNotEmpty) {
      keys.add(item.retainedKey);
    }
  }
  if (keys.isNotEmpty) return keys.length;
  return report.retainedCounts.sourceTotal;
}

/// 持久报告列表页（空态可打开）。
class PixivLibraryMergeReportPage extends StatefulWidget {
  const PixivLibraryMergeReportPage({
    super.key,
    this.options,
    this.readReports,
    this.readReport,
    this.initialMergeId,
    this.pickExportDirectory,
    this.residueService,
  });

  final PixivLibraryMergeOptions? options;
  final PixivLibraryMergeReportsReader? readReports;
  final PixivLibraryMergeSingleReportReader? readReport;
  final String? initialMergeId;
  final PixivLibraryMergeDirectoryPick? pickExportDirectory;
  final PixivLibraryMergeResidueService? residueService;

  @override
  State<PixivLibraryMergeReportPage> createState() =>
      _PixivLibraryMergeReportPageState();
}

class _PixivLibraryMergeReportPageState
    extends State<PixivLibraryMergeReportPage> {
  bool _loading = true;
  bool _openedInitialDetail = false;
  String? _error;
  String? _initialMissingMessage;
  List<MergeStoredReport> _reports = const <MergeStoredReport>[];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final reports = (widget.readReports ?? readPixivLibraryMergeReports)(
        options: widget.options,
      );
      if (!mounted) return;
      setState(() {
        _reports = reports;
        _loading = false;
        _initialMissingMessage = null;
      });
      final initial = widget.initialMergeId;
      if (initial != null && initial.isNotEmpty && !_openedInitialDetail) {
        _openedInitialDetail = true;
        final match = _findReport(initial);
        if (match == null) {
          setState(() {
            _initialMissingMessage = '报告不存在（mergeId=$initial）';
          });
        } else {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _openStoredReport(match);
          });
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取合并报告失败：$e';
      });
    }
  }

  MergeStoredReport? _findReport(String mergeId) {
    for (final stored in _reports) {
      if (stored.mergeId == mergeId) return stored;
    }
    return null;
  }

  void _openStoredReport(MergeStoredReport stored) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PixivLibraryMergeReportDetailPage(
          report: stored.report,
          mergeId: stored.mergeId,
          initialUnavailableMessage: stored.isCorrupt
              ? (stored.error ?? '报告损坏（未删除报告）')
              : (stored.isMissing ? '报告不存在' : null),
          reportPath: stored.path,
          options: widget.options,
          readReport: widget.readReport,
          pickExportDirectory: widget.pickExportDirectory,
          residueService: widget.residueService,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text('Pixiv 库合并报告'.tl),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('pixiv-report-refresh'),
            tooltip: '刷新报告列表'.tl,
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _load,
          ),
        ],
      ),
      body: _buildBody(theme),
    );
  }

  Widget _buildBody(ThemeData theme) {
    if (_loading && _reports.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.report_problem_outlined,
                  size: 56, color: theme.colorScheme.error),
              const SizedBox(height: 8),
              Text('无法读取报告', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              SelectableText(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton(onPressed: _load, child: const Text('重试')),
            ],
          ),
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
        if (_initialMissingMessage != null)
          Card(
            color: theme.colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text(_initialMissingMessage!),
            ),
          ),
        if (_reports.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 48, horizontal: 12),
            child: Column(
              children: <Widget>[
                Icon(Icons.inbox_outlined,
                    size: 64, color: theme.colorScheme.outline),
                const SizedBox(height: 12),
                Text('还没有 Pixiv 库合并报告',
                    style: theme.textTheme.titleMedium),
                const SizedBox(height: 8),
                const Text(
                  '完成、停止或失败后都会保留一份持久报告；这里会显示逐项原因、'
                  '源/目标路径和保留项导出入口。现在还没有报告。',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _load,
                  icon: const Icon(Icons.refresh),
                  label: const Text('刷新'),
                ),
              ],
            ),
          ),
        for (final stored in _reports) _buildStoredCard(theme, stored),
        ],
      ),
    );
  }

  Widget _buildStoredCard(ThemeData theme, MergeStoredReport stored) {
    if (!stored.isValid || stored.report == null) {
      return Card(
        key: ValueKey('pixiv-report-corrupt-${stored.mergeId}'),
        color: theme.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.broken_image_outlined,
                      color: theme.colorScheme.onErrorContainer),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('报告损坏 / 无法读取',
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: theme.colorScheme.onErrorContainer,
                        )),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SelectableText('报告：${stored.mergeId}'),
              if (stored.path.isNotEmpty)
                SelectableText('文件：${stored.path}'),
              SelectableText('原因：${stored.error ?? '报告文件损坏或已缺失'}'),
              const SizedBox(height: 4),
              const Text('文件不会被自动删除；可保留用于诊断，或由用户手动处理。'),
              const SizedBox(height: 6),
              OutlinedButton(
                onPressed: () => _openStoredReport(stored),
                child: const Text('查看错误详情'),
              ),
            ],
          ),
        ),
      );
    }
    final report = stored.report!;
    return Card(
      key: ValueKey('pixiv-report-card-${stored.mergeId}'),
      child: InkWell(
        onTap: () => _openStoredReport(stored),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(_reportTimeLabel(
                    report.updatedAt > 0 ? report.updatedAt : report.generatedAt,
                  ), style: theme.textTheme.titleMedium),
                  Chip(
                    label: Text(_reportPhaseLabel(report)),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              SelectableText('源根：${report.sourceRoot}'),
              SelectableText('目标库：${report.targetRoot}'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: <Widget>[
                  _CountBadge(label: '成功', count: report.summary.movedCount),
                  _CountBadge(label: '重复', count: report.summary.duplicateCount),
                  _CountBadge(label: '冲突', count: report.summary.conflictCount),
                  _CountBadge(label: '失败', count: report.summary.failedCount),
                  _CountBadge(
                      label: '未处理', count: report.summary.unprocessedCount),
                  _CountBadge(
                      label: '源根保留', count: _distinctSourceRetainedCount(report)),
                ],
              ),
              const SizedBox(height: 6),
              Text('mergeId：${report.mergeId}', style: theme.textTheme.bodySmall),
              const SizedBox(height: 4),
              const Row(
                children: <Widget>[
                  Expanded(child: Text('打开报告，查看逐项保留原因与导出入口')),
                  Icon(Icons.chevron_right),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CountBadge extends StatelessWidget {
  const _CountBadge({required this.label, required this.count});
  final String label;
  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text('$label $count', style: theme.textTheme.labelMedium),
    );
  }
}

/// 单份报告详情：摘要、处理项、保留项筛选、残留入口。
class PixivLibraryMergeReportDetailPage extends StatefulWidget {
  const PixivLibraryMergeReportDetailPage({
    super.key,
    this.report,
    this.mergeId,
    this.initialUnavailableMessage,
    this.reportPath,
    this.options,
    this.readReport,
    this.pickExportDirectory,
    this.residueService,
  });

  final MergeReport? report;
  final String? mergeId;
  final String? initialUnavailableMessage;
  final String? reportPath;
  final PixivLibraryMergeOptions? options;
  final PixivLibraryMergeSingleReportReader? readReport;
  final PixivLibraryMergeDirectoryPick? pickExportDirectory;
  final PixivLibraryMergeResidueService? residueService;

  @override
  State<PixivLibraryMergeReportDetailPage> createState() =>
      _PixivLibraryMergeReportDetailPageState();
}

class _PixivLibraryMergeReportDetailPageState
    extends State<PixivLibraryMergeReportDetailPage> {
  MergeReport? _report;
  bool _loading = true;
  String? _error;
  String? _pathForError;
  String? _notice;

  MergeItemState? _statusFilter;
  MergeSide? _retainedSideFilter;
  String? _retainedReasonFilter;
  String? _retainedFolderFilter;
  String _pathQuery = '';
  final TextEditingController _pathController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _report = widget.report;
    _error = widget.initialUnavailableMessage;
    _pathForError = widget.reportPath;
    unawaited(_load());
  }

  @override
  void dispose() {
    _pathController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (widget.initialUnavailableMessage != null && widget.report == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = widget.initialUnavailableMessage;
        });
      }
      return;
    }
    if (_report != null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final mergeId = widget.mergeId;
    final reader = widget.readReport ?? _readStoredPixivMergeReport;
    if (mergeId == null || mergeId.isEmpty) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '缺少报告 mergeId，无法读取报告';
        });
      }
      return;
    }
    try {
      final stored = reader(mergeId, options: widget.options);
      if (!mounted) return;
      setState(() {
        _loading = false;
        if (stored.isValid && stored.report != null) {
          _report = stored.report;
          _error = null;
        } else {
          _error = stored.isCorrupt
              ? (stored.error ?? '报告损坏（未删除报告）')
              : '报告不存在（mergeId=$mergeId）';
          _pathForError = stored.path;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取报告失败：$e';
      });
    }
  }

  Future<void> _reloadFromStorage() async {
    final report = _report;
    final reader = widget.readReport;
    final mergeId = report?.mergeId ?? widget.mergeId;
    if (reader == null || mergeId == null) {
      setState(() => _notice = '已显示当前报告内容');
      return;
    }
    try {
      final stored = reader(mergeId, options: widget.options);
      if (!mounted) return;
      if (stored.isValid && stored.report != null) {
        setState(() {
          _report = stored.report;
          _error = null;
          _notice = '已重新读取持久报告';
        });
      } else {
        setState(() {
          _notice = stored.isCorrupt
              ? '报告损坏：${stored.error ?? ''}（未删除报告）'
              : '报告不存在（mergeId=$mergeId）';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _notice = '读取报告失败：$e');
    }
  }

  Future<void> _copyText(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) setState(() => _notice = '已复制路径：$text');
    } catch (e) {
      if (mounted) setState(() => _notice = '复制路径失败：$e');
    }
  }

  void _openResidue(MergeReport report, {String? retainedKey}) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PixivLibraryMergeResiduePage(
          report: report,
          mergeId: report.mergeId,
          initialRetainedKey: retainedKey,
          options: widget.options,
          readReport: widget.readReport ?? _readStoredPixivMergeReport,
          pickDirectory: widget.pickExportDirectory,
          service: widget.residueService,
        ),
      ),
    );
  }

  void _selectStatus(MergeItemState? status) => setState(() => _statusFilter = status);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text('合并报告详情'.tl),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('pixiv-report-detail-refresh'),
            tooltip: '重新读取持久报告'.tl,
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _reloadFromStorage,
          ),
        ],
      ),
      body: _buildBody(theme),
    );
  }

  Widget _buildBody(ThemeData theme) {
    if (_loading && _report == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final report = _report;
    if (report == null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.report_problem_outlined,
                  size: 56, color: theme.colorScheme.error),
              const SizedBox(height: 8),
              Text('无法显示报告', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              SelectableText(_error ?? '报告不存在或无法读取'),
              if (_pathForError != null && _pathForError!.isNotEmpty)
                SelectableText('报告路径：$_pathForError'),
              const SizedBox(height: 4),
              const Text('报告文件不会被自动删除；可保留用于诊断。'),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => Navigator.of(context).maybePop(),
                child: const Text('返回'),
              ),
            ],
          ),
        ),
      );
    }
    final items = _visibleItems(report);
    final retained = _visibleRetained(report);
    final children = <Widget>[
      _buildSummaryCard(theme, report),
      if (_notice != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(_notice!, key: const ValueKey('pixiv-report-detail-notice')),
        ),
      const SizedBox(height: 10),
      _buildItemsSection(theme, report, items),
      const SizedBox(height: 12),
      _buildRetainedSection(theme, report, retained),
      const SizedBox(height: 16),
    ];
    return RefreshIndicator(
      onRefresh: _reloadFromStorage,
      child: SingleChildScrollView(
        key: const ValueKey('pixiv-report-detail-scroll'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  Widget _buildSummaryCard(ThemeData theme, MergeReport report) {
    final summary = report.summary;
    final retainedSummary =
        '源根保留项：${_distinctSourceRetainedCount(report)} 项（按 retainedKey 去重）；目标既有保留项只读展示。';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(_reportPhaseLabel(report), style: theme.textTheme.titleLarge),
            const SizedBox(height: 4),
            SelectableText('mergeId：${report.mergeId}'),
            Text(
              '报告时间：${_reportTimeLabel(report.updatedAt > 0 ? report.updatedAt : report.generatedAt)}'
              ' · 应用版本：${report.appVersion}',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            SelectableText('当前下载根：${report.currentRoot}'),
            SelectableText('源根（保留项仍在原路径）：${report.sourceRoot}'),
            SelectableText('目标库：${report.targetRoot}'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                _CountBadge(label: '成功', count: summary.movedCount),
                _CountBadge(label: '重复', count: summary.duplicateCount),
                _CountBadge(label: '冲突', count: summary.conflictCount),
                _CountBadge(label: '失败', count: summary.failedCount),
                _CountBadge(label: '未处理', count: summary.unprocessedCount),
                _CountBadge(label: '合计', count: summary.totalCount),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '需写入/已复制：${_reportBytesLabel(summary.copiedBytes)} / '
              '${_reportBytesLabel(summary.moveBytes)}'
              '（安全余量 ${_reportBytesLabel(summary.safetyMargin)}，'
              '估算所需 ${_reportBytesLabel(summary.estimatedRequired)}）'
              ' · 耗时 ${_reportDurationLabel(summary.elapsedMs)}',
              style: theme.textTheme.bodySmall,
            ),
            if (report.stopRequested)
              const Text('本次合并收到过停止请求；未开始项保留在源根，不会自动继续。'),
            const SizedBox(height: 6),
            SelectableText(pixivLibraryMergeRetainedSummary(
              _distinctSourceRetainedCount(report),
            )),
            const SizedBox(height: 6),
            SelectableText(retainedSummary, style: theme.textTheme.bodySmall),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                FilledButton.icon(
                  key: const ValueKey('pixiv-report-open-residue'),
                  onPressed: () => _openResidue(report),
                  icon: const Icon(Icons.folder_open_outlined, size: 18),
                  label: Text('查看源根保留项（${_distinctSourceRetainedCount(report)}）'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _copyText(report.mergeId),
                  icon: const Icon(Icons.copy, size: 16),
                  label: const Text('复制 mergeId'),
                ),
              ],
            ),
            if (report.errors.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text('错误记录', style: theme.textTheme.titleSmall),
              for (final error in report.errors)
                SelectableText('· $error',
                    style: TextStyle(color: theme.colorScheme.error)),
            ],
            if (report.lastError != null && report.lastError!.isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              SelectableText('最后错误：${report.lastError}',
                  style: TextStyle(color: theme.colorScheme.error)),
            ],
            if (report.blockers.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text('阻塞项 / 需处理', style: theme.textTheme.titleSmall),
              for (final blocker in report.blockers) ...<Widget>[
                SelectableText('· ${blocker.message}'),
                if (blocker.detail != null)
                  SelectableText(blocker.detail!),
                for (final path in blocker.paths)
                  SelectableText('  $path', style: theme.textTheme.bodySmall),
              ],
            ],
            if (report.ownedResidualPaths.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text('合并自有残留路径（staging/probe/quarantine）',
                  style: theme.textTheme.titleSmall),
              const Text('这些不是用户作品保留项：不要手工删除 journal；按报告与人工处置步骤处理。'),
              for (final path in report.ownedResidualPaths)
                SelectableText('· $path'),
            ],
            ..._buildIncompleteSection(theme, report),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildIncompleteSection(ThemeData theme, MergeReport report) {
    final incomplete = report.items.where((item) => item.isPublishIncomplete).toList();
    if (incomplete.isEmpty) return const <Widget>[];
    return <Widget>[
      const SizedBox(height: 10),
      Card(
        key: const ValueKey('pixiv-report-publish-incomplete'),
        color: theme.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('发布半成品需人工处置（publishIncomplete）',
                  style: theme.textTheme.titleSmall),
              const Text(
                '请保留现场或人工保留/移走半成品（final/staging 均保留）；'
                '不要手工删除 journal，不要覆盖、清空或让应用自动重写 final。'
                '只有恢复复核 final 内容完整等于源期望后才可继续；否则会继续停止。',
              ),
              for (final item in incomplete) ...<Widget>[
                const SizedBox(height: 6),
                SelectableText('${item.workId} · ${item.title}'),
                if (item.finalPath != null)
                  SelectableText('final：${item.finalPath}'),
                if (item.stagingPath != null)
                  SelectableText('staging：${item.stagingPath}'),
                SelectableText(
                  '人工处置步骤：${item.handlingSteps ?? kPixivLibraryMergePublishIncompleteHandlingSteps}',
                ),
              ],
            ],
          ),
        ),
      ),
    ];
  }

  List<MergeItemPlan> _visibleItems(MergeReport report) {
    final filter = _statusFilter;
    if (filter == null) return report.items;
    return report.items.where((item) => item.state == filter).toList();
  }

  List<MergeRetainedItem> _visibleRetained(MergeReport report) {
    final side = _retainedSideFilter;
    final reason = _retainedReasonFilter;
    final folder = _retainedFolderFilter;
    final query = _pathQuery.trim().toLowerCase();
    return report.retainedItems.where((item) {
      if (side != null && item.side != side) return false;
      if (reason != null && item.reason != reason) return false;
      if (folder != null && _retainedFolderLabel(item) != folder) return false;
      if (query.isNotEmpty) {
        final haystack = <String?>[
          item.sourcePath,
          item.targetPath,
          item.title,
          item.workId,
          item.rowId,
          item.retainedKey,
        ].whereType<String>().join('\n').toLowerCase();
        if (!haystack.contains(query)) return false;
      }
      return true;
    }).toList();
  }

  String _retainedFolderLabel(MergeRetainedItem item) {
    final folder = (item.folder ?? '').trim();
    if (folder.isNotEmpty) return folder;
    final folderId = (item.folderId ?? '').trim();
    return folderId.isNotEmpty ? folderId : '（未记录文件夹）';
  }

  List<String> _retainedReasons(MergeReport report) {
    final reasons = <String>[];
    for (final item in report.retainedItems) {
      if (item.reason.isNotEmpty && !reasons.contains(item.reason)) {
        reasons.add(item.reason);
      }
    }
    reasons.sort();
    return reasons;
  }

  List<String> _retainedFolders(MergeReport report) {
    final folders = <String>[];
    for (final item in report.retainedItems) {
      final label = _retainedFolderLabel(item);
      if (!folders.contains(label)) folders.add(label);
    }
    folders.sort();
    return folders;
  }

  Widget _buildItemsSection(
    ThemeData theme,
    MergeReport report,
    List<MergeItemPlan> items,
  ) {
    final retainedByKey = <String, MergeRetainedItem>{};
    for (final item in report.retainedItems) {
      final key = item.itemKey;
      if (key != null && key.isNotEmpty) {
        retainedByKey.putIfAbsent(key, () => item);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('处理项（${items.length}/${report.items.length}）',
            style: theme.textTheme.titleMedium),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          children: <Widget>[
            ChoiceChip(
              key: const ValueKey('pixiv-report-status-all'),
              label: const Text('全部'),
              selected: _statusFilter == null,
              onSelected: (_) => _selectStatus(null),
            ),
            for (final state in <MergeItemState>[
              MergeItemState.success,
              MergeItemState.duplicate,
              MergeItemState.conflict,
              MergeItemState.failed,
              MergeItemState.unprocessed,
            ])
              ChoiceChip(
                key: ValueKey('pixiv-report-status-${state.wire}'),
                label: Text(_reportItemStateLabel(state)),
                selected: _statusFilter == state,
                onSelected: (_) => _selectStatus(state),
              ),
          ],
        ),
        if (items.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('当前状态筛选下没有处理项。'),
          ),
        for (final item in items)
          _buildItemCard(theme, report, item, retainedByKey[item.itemKey]),
      ],
    );
  }

  Widget _buildItemCard(
    ThemeData theme,
    MergeReport report,
    MergeItemPlan item,
    MergeRetainedItem? retained,
  ) {
    return Card(
      key: ValueKey('pixiv-report-item-${item.itemKey}'),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              item.title.trim().isNotEmpty ? item.title : item.workId,
              style: theme.textTheme.titleSmall,
            ),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                Chip(
                  label: Text(_reportItemStateLabel(item.state)),
                  visualDensity: VisualDensity.compact,
                ),
                Text('workId：${item.workId}',
                    style: theme.textTheme.bodySmall),
                if (item.rowId != null)
                  Text('rowId：${item.rowId}', style: theme.textTheme.bodySmall),
              ],
            ),
            SelectableText('原因：${item.displayReason}'),
            if (item.reason != MergeReasonCode.describe(item.reason))
              SelectableText('原因码：${item.reason}', style: theme.textTheme.bodySmall),
            SelectableText('源路径：${item.sourcePath}'),
            SelectableText(
              item.targetPath == null ? '目标路径：（无 / 不适用）' : '目标路径：${item.targetPath}',
            ),
            if (retained != null) ...<Widget>[
              const SizedBox(height: 4),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: <Widget>[
                  Text(
                    '源存在/可访问：${_reportBoolLabel(retained.sourceExists)} / ${_reportBoolLabel(retained.sourceAccessible)}',
                    style: theme.textTheme.bodySmall,
                  ),
                  Text(
                    '目标存在/可访问：${_reportBoolLabel(retained.targetExists)} / ${_reportBoolLabel(retained.targetAccessible)}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ],
            if (item.targetCoverStatus != null)
              Text('目标封面状态：${item.targetCoverStatus!.wire}'
                  '${item.coverFailure == null ? '' : '（${item.coverFailure}）'}',
                  style: theme.textTheme.bodySmall),
            if (item.historyStatus != null)
              Text('历史映射：${item.historyStatus!.wire}'
                  '${item.historyReason == null ? '' : '（${item.historyReason}）'}',
                  style: theme.textTheme.bodySmall),
            if (item.error != null && item.error!.isNotEmpty)
              SelectableText('错误：${item.error}',
                  style: TextStyle(color: theme.colorScheme.error)),
            if (item.isPublishIncomplete) ...<Widget>[
              const SizedBox(height: 6),
              Card(
                color: theme.colorScheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text('发布半成品需人工处置；恢复须 final 内容完整等于源期望，不自动重写'),
                      if (item.finalPath != null)
                        SelectableText('final：${item.finalPath}'),
                      if (item.stagingPath != null)
                        SelectableText('staging：${item.stagingPath}'),
                      SelectableText(
                        item.handlingSteps ?? kPixivLibraryMergePublishIncompleteHandlingSteps,
                      ),
                    ],
                  ),
                ),
              ),
            ],
            Wrap(
              spacing: 6,
              runSpacing: 2,
              children: <Widget>[
                OutlinedButton(
                  onPressed: () => _copyText(item.sourcePath),
                  child: const Text('复制源路径'),
                ),
                if (item.targetPath != null)
                  OutlinedButton(
                    onPressed: () => _copyText(item.targetPath!),
                    child: const Text('复制目标路径'),
                  ),
                if (retained != null)
                  OutlinedButton(
                    key: ValueKey('pixiv-report-item-residue-${item.itemKey}'),
                    onPressed: () => _openResidue(report,
                        retainedKey: retained.retainedKey),
                    child: const Text('查看/导出残留'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRetainedSection(
    ThemeData theme,
    MergeReport report,
    List<MergeRetainedItem> retained,
  ) {
    final reasons = _retainedReasons(report);
    final folders = _retainedFolders(report);
    final targetUnknown = <String, List<MergeRetainedItem>>{};
    final ordinary = <MergeRetainedItem>[];
    for (final item in retained) {
      if (item.side == MergeSide.target &&
          item.kind == MergeRetainedKind.unknownEntry) {
        targetUnknown.putIfAbsent(_retainedFolderLabel(item), () => <MergeRetainedItem>[]).add(item);
      } else {
        ordinary.add(item);
      }
    }
    final foldersOfUnknown = targetUnknown.keys.toList()..sort();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('保留项 / 未移动项', style: theme.textTheme.titleMedium),
        const SizedBox(height: 4),
        Text(
          '报告共 ${report.retainedItems.length} 条；当前筛选显示 ${retained.length} 条。'
          '保留项仍在原路径，不会在应用库展示，也不会自动清理或删除。',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            ChoiceChip(
              key: const ValueKey('pixiv-report-retained-side-all'),
              label: const Text('全部侧'),
              selected: _retainedSideFilter == null,
              onSelected: (_) => setState(() => _retainedSideFilter = null),
            ),
            ChoiceChip(
              key: const ValueKey('pixiv-report-retained-side-source'),
              label: const Text('源根'),
              selected: _retainedSideFilter == MergeSide.source,
              onSelected: (_) =>
                  setState(() => _retainedSideFilter = MergeSide.source),
            ),
            ChoiceChip(
              key: const ValueKey('pixiv-report-retained-side-target'),
              label: const Text('目标库'),
              selected: _retainedSideFilter == MergeSide.target,
              onSelected: (_) =>
                  setState(() => _retainedSideFilter = MergeSide.target),
            ),
            _ReportFilterDropdown<String>(
              key: const ValueKey('pixiv-report-retained-reason-filter'),
              label: '原因',
              value: _retainedReasonFilter,
              options: <String, String>{
                for (final reason in reasons) reason: _reportReasonLabel(reason),
              },
              onChanged: (value) =>
                  setState(() => _retainedReasonFilter = value),
            ),
            _ReportFilterDropdown<String>(
              key: const ValueKey('pixiv-report-retained-folder-filter'),
              label: '文件夹',
              value: _retainedFolderFilter,
              options: <String, String>{
                for (final folder in folders) folder: folder,
              },
              onChanged: (value) =>
                  setState(() => _retainedFolderFilter = value),
            ),
            SizedBox(
              width: 200,
              child: TextField(
                key: const ValueKey('pixiv-report-retained-path-filter'),
                controller: _pathController,
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: '筛选路径/标题',
                  border: OutlineInputBorder(),
                ),
                onChanged: (value) => setState(() => _pathQuery = value),
              ),
            ),
            TextButton(
              key: const ValueKey('pixiv-report-retained-clear-filter'),
              onPressed: (_retainedSideFilter != null ||
                      _retainedReasonFilter != null ||
                      _retainedFolderFilter != null ||
                      _pathQuery.isNotEmpty)
                  ? () {
                      _pathController.clear();
                      setState(() {
                        _retainedSideFilter = null;
                        _retainedReasonFilter = null;
                        _retainedFolderFilter = null;
                        _pathQuery = '';
                      });
                    }
                  : null,
              child: const Text('清除筛选'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (retained.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('当前筛选下没有保留项。'),
          ),
        for (final item in ordinary) _buildRetainedCard(theme, item),
        for (final folder in foldersOfUnknown)
          _buildUnknownFolderGroup(
            theme,
            folder,
            targetUnknown[folder]!,
          ),
        const SizedBox(height: 8),
        SelectableText(
          pixivLibraryMergeRetainedSummary(_distinctSourceRetainedCount(report)),
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
  }

  Widget _buildUnknownFolderGroup(
    ThemeData theme,
    String folder,
    List<MergeRetainedItem> items,
  ) {
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: ExpansionTile(
        key: ValueKey('pixiv-report-target-folder-$folder'),
        title: Text('目标未引用项 · $folder（${items.length}）'),
        subtitle: const Text('按文件夹折叠；展开查看每个具体路径'),
        childrenPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        children: <Widget>[
          for (final item in items) _buildRetainedCard(theme, item),
        ],
      ),
    );
  }

  Widget _buildRetainedCard(ThemeData theme, MergeRetainedItem item) {
    final source = item.side == MergeSide.source;
    final path = source ? item.sourcePath : item.targetPath;
    final otherPath = source ? item.targetPath : item.sourcePath;
    return Card(
      key: ValueKey('pixiv-report-retained-${item.retainedKey}'),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              item.title?.trim().isNotEmpty == true
                  ? item.title!
                  : (item.workId ?? item.rowId ?? item.retainedKey),
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                Chip(
                  label: Text('${_reportSideLabel(item.side)} · ${_reportKindLabel(item.kind)}'),
                  visualDensity: VisualDensity.compact,
                ),
                Chip(
                  label: Text(item.status.isEmpty ? 'retained' : item.status),
                  visualDensity: VisualDensity.compact,
                ),
                if (item.folder != null || item.folderId != null)
                  Chip(
                    label: Text(_retainedFolderLabel(item)),
                    visualDensity: VisualDensity.compact,
                  ),
              ],
            ),
            if (item.workId != null) SelectableText('workId：${item.workId}'),
            if (item.rowId != null) SelectableText('rowId：${item.rowId}'),
            SelectableText('原因：${_reportReasonLabel(item.reason)}'),
            SelectableText('状态：${item.status.isEmpty ? 'retained' : item.status} · 保留'),
            if (path != null)
              SelectableText('${source ? '源' : '目标'}路径：$path')
            else
              const Text('路径：（报告未记录）'),
            if (otherPath != null)
              SelectableText('另一侧路径：$otherPath',
                  style: theme.textTheme.bodySmall),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: <Widget>[
                Text('存在：${_reportBoolLabel(source ? item.sourceExists : item.targetExists)}'),
                Text('可访问：${_reportBoolLabel(source ? item.sourceAccessible : item.targetAccessible)}'),
                Text('目录：${_reportBoolLabel(item.isDirectory)}'),
                Text('大小：${item.bytes == null ? '—' : _reportBytesLabel(item.bytes!)}'),
              ],
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 2,
              children: <Widget>[
                OutlinedButton(
                  key: ValueKey('pixiv-report-copy-retained-${item.retainedKey}'),
                  onPressed: path == null ? null : () => _copyText(path),
                  child: const Text('复制路径'),
                ),
                OutlinedButton(
                  key: ValueKey('pixiv-report-residue-${item.retainedKey}'),
                  onPressed: () =>
                      _openResidue(_report!, retainedKey: item.retainedKey),
                  child: const Text('查看/导出残留'),
                ),
                if (source)
                  Text('源侧可在残留页导出', style: theme.textTheme.bodySmall)
                else
                  Text('目标侧只读，不导出', style: theme.textTheme.bodySmall),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 固定宽度 + 可扩展的筛选下拉；选项文字单行省略，避免大字号横向溢出。
class _ReportFilterDropdown<T> extends StatelessWidget {
  const _ReportFilterDropdown({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final String label;
  final T? value;
  final Map<T, String> options;
  final ValueChanged<T?> onChanged;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 220),
      child: DropdownButton<T?>(
        value: value,
        isExpanded: true,
        hint: Text('全部$label', overflow: TextOverflow.ellipsis),
        items: <DropdownMenuItem<T?>>[
          DropdownMenuItem<T?>(
            value: null,
            child: Text('全部$label', overflow: TextOverflow.ellipsis),
          ),
          for (final entry in options.entries)
            DropdownMenuItem<T?>(
              value: entry.key,
              child: Text(entry.value, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: onChanged,
      ),
    );
  }
}
