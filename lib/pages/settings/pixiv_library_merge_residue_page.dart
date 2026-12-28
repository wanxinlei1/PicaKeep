/// Pixiv 库合并源根保留项（残留）只读页（计划 126 §11.7，P-M3）。
///
/// 从持久报告读取 `retainedItems` 并实时 lstat 核对；应用内可列目录/文件清单、
/// 复制路径，并把选中的源侧项复制导出到用户选择的根外目录。这里不是第二库
/// 入口：不登记 roots、不扫描、不删除、不移动源或目标中的任何内容。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_residue.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:picakeep/pages/settings/pixiv_library_merge_directory_picker.dart';
import 'package:picakeep/tools/translations.dart';

typedef PixivLibraryMergeResiduePageReportReader = MergeStoredReport Function(
  String mergeId, {
  PixivLibraryMergeOptions? options,
});

String _residueSideLabel(MergeSide side) =>
    side == MergeSide.source ? '源根' : '目标库';

String _residueKindLabel(MergeRetainedKind kind) {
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

String _residueReasonLabel(String reason) {
  final described = MergeReasonCode.describe(reason);
  if (described == reason) return reason.isEmpty ? '未知原因' : reason;
  return '$described（$reason）';
}

String _residueBytes(int? bytes) {
  if (bytes == null || bytes < 0) return '—';
  if (bytes < 1024) return '$bytes B';
  final kib = bytes / 1024;
  if (kib < 1024) return '${kib.toStringAsFixed(1)} KiB';
  final mib = kib / 1024;
  if (mib < 1024) return '${mib.toStringAsFixed(1)} MiB';
  return '${(mib / 1024).toStringAsFixed(2)} GiB';
}

String _residueTime(int? ms) {
  if (ms == null || ms <= 0) return '时间未知';
  final local = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}';
}

String _residueBoolLabel(bool? value, {String yes = '是', String no = '否'}) =>
    value == null ? '未知' : (value ? yes : no);

/// 从持久报告读取的只读残留页。
class PixivLibraryMergeResiduePage extends StatefulWidget {
  const PixivLibraryMergeResiduePage({
    super.key,
    this.report,
    this.mergeId,
    this.initialRetainedKey,
    this.options,
    this.readReport,
    this.service,
    this.pickDirectory,
  });

  /// 已知报告（通常来自报告页/合并结果页）；若提供 [readReport] 会再读一次。
  final MergeReport? report;
  final String? mergeId;
  final String? initialRetainedKey;
  final PixivLibraryMergeOptions? options;
  final PixivLibraryMergeResiduePageReportReader? readReport;

  /// 测试可注入服务（例如不可写探针、临时目录）。
  final PixivLibraryMergeResidueService? service;
  final PixivLibraryMergeDirectoryPick? pickDirectory;

  @override
  State<PixivLibraryMergeResiduePage> createState() =>
      _PixivLibraryMergeResiduePageState();
}

class _PixivLibraryMergeResiduePageState
    extends State<PixivLibraryMergeResiduePage> {
  late final PixivLibraryMergeResidueService _service;
  bool _loading = true;
  String? _loadError;
  MergeReport? _report;
  List<PixivMergeResidueEntry> _entries = const <PixivMergeResidueEntry>[];
  final Set<String> _selected = <String>{};

  MergeSide? _sideFilter;
  MergeRetainedKind? _kindFilter;
  String? _folderFilter;

  bool _exporting = false;
  String? _notice;
  String? _exportSummary;
  String? _exportError;
  String? _exportSessionDirectory;
  List<PixivMergeResidueExportItemResult>? _exportItems;

  // 只读清单浏览
  MergeSide? _browseSide;
  String? _browsePath;
  PixivMergeResidueListing? _browseListing;

  @override
  void initState() {
    super.initState();
    _service = widget.service ??
        PixivLibraryMergeResidueService(
          options: widget.options,
          readReport: widget.readReport,
        );
    unawaited(_loadInitial());
  }

  String _folderLabelOf(MergeRetainedItem item) =>
      (item.folder ?? '').trim().isNotEmpty
          ? item.folder!
          : ((item.folderId ?? '').trim().isNotEmpty ? item.folderId! : '（未记录文件夹）');

  Future<void> _loadInitial() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      var report = widget.report;
      final mergeId = widget.mergeId ?? report?.mergeId;
      final shouldReadStored = widget.readReport != null || report == null;
      if (shouldReadStored && mergeId != null && mergeId.isNotEmpty) {
        final stored = _service.readReport(mergeId);
        if (stored.isValid && stored.report != null) {
          report = stored.report;
        } else if (stored.isCorrupt) {
          if (!mounted) return;
          setState(() {
            _loading = false;
            _report = null;
            _entries = const <PixivMergeResidueEntry>[];
            _loadError = '报告损坏，无法读取保留项（未删除报告）：'
                '${stored.error ?? '未知错误'}${stored.path.isEmpty ? '' : '\n报告路径：${stored.path}'}';
          });
          return;
        } else if (stored.isMissing && widget.report == null) {
          if (!mounted) return;
          setState(() {
            _loading = false;
            _report = null;
            _entries = const <PixivMergeResidueEntry>[];
            _loadError = '报告不存在（mergeId=$mergeId）；没有可查看的保留项。';
          });
          return;
        }
      }
      if (report == null) {
        if (mounted) {
          setState(() {
            _loading = false;
            _loadError = '没有可查看的 Pixiv 库合并报告。';
          });
        }
        return;
      }
      final entries = await _service.inspectReport(report);
      if (!mounted) return;
      final validKeys = {for (final entry in entries) entry.item.retainedKey};
      setState(() {
        _report = report;
        _entries = entries;
        _selected.retainWhere(validKeys.contains);
        _loading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '读取保留项失败：$e';
      });
    }
  }

  /// 刷新实时存在/可读状态，同时清掉已不在报告里的旧选择。
  Future<void> _refreshLive({bool showSpinner = true}) async {
    final report = _report;
    if (report == null) return;
    if (showSpinner && mounted) setState(() => _loading = true);
    try {
      final entries = await _service.inspectReport(report);
      if (!mounted) return;
      final validKeys = {for (final entry in entries) entry.item.retainedKey};
      setState(() {
        _entries = entries;
        _selected.retainWhere(validKeys.contains);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _notice = '刷新失败：$e';
      });
    }
  }

  Future<void> _refreshAll() async {
    await _loadInitial();
    if (!mounted) return;
    await _refreshLive(showSpinner: false);
  }

  List<PixivMergeResidueEntry> _visibleEntries() {
    final focus = widget.initialRetainedKey;
    final list = _entries.where((entry) {
      final item = entry.item;
      if (_sideFilter != null && item.side != _sideFilter) return false;
      if (_kindFilter != null && item.kind != _kindFilter) return false;
      if (_folderFilter != null && _folderLabelOf(item) != _folderFilter) {
        return false;
      }
      return true;
    }).toList();
    if (focus != null) {
      list.sort((a, b) {
        final aFocus = a.item.retainedKey == focus ? 0 : 1;
        final bFocus = b.item.retainedKey == focus ? 0 : 1;
        return aFocus.compareTo(bFocus);
      });
    }
    return list;
  }

  List<String> _folders() {
    final folders = <String>[];
    for (final entry in _entries) {
      final label = _folderLabelOf(entry.item);
      if (!folders.contains(label)) folders.add(label);
    }
    folders.sort();
    return folders;
  }

  Future<void> _copyText(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) setState(() => _notice = '已复制路径：$text');
    } catch (e) {
      if (mounted) setState(() => _notice = '复制路径失败：$e');
    }
  }

  Future<void> _pickAndExport({required bool all}) async {
    final report = _report;
    if (report == null || _exporting) return;
    final Set<String> keys;
    if (all) {
      keys = {
        for (final entry in _entries)
          if (entry.exportable) entry.item.retainedKey,
      };
    } else {
      keys = Set<String>.from(_selected);
    }
    if (keys.isEmpty) {
      setState(() {
        _exportError = all ? '没有可导出的源侧保留项' : '请先勾选要导出的保留项';
        _exportItems = null;
      });
      return;
    }
    String? picked;
    try {
      final picker = widget.pickDirectory;
      picked = picker != null
          ? await picker(context, initialPath: null)
          : await pickPixivMergeExportDirectory(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          _exportError = '选择导出目录失败：$e';
          _exportItems = null;
        });
      }
      return;
    }
    if (!mounted) return;
    if (picked == null || picked.trim().isEmpty) {
      setState(() => _notice = '已取消选择导出目录');
      return;
    }
    setState(() {
      _exporting = true;
      _exportError = null;
      _exportSummary = null;
      _exportItems = null;
      _exportSessionDirectory = null;
      _notice = null;
    });
    try {
      final result = await _service.export(
        report: report,
        destinationDirectory: picked,
        retainedKeys: all ? null : keys,
      );
      if (!mounted) return;
      setState(() {
        _exporting = false;
        if (result.success) {
          _exportSummary =
              '导出完成：成功 ${result.successCount} 项，失败 ${result.failureCount} 项。';
          _exportSessionDirectory = result.sessionDirectory;
          _exportItems = result.items;
        } else {
          _exportError = result.error ?? '导出失败';
          _exportSessionDirectory = result.sessionDirectory;
          _exportItems = result.items.isEmpty ? null : result.items;
        }
      });
      if (result.success || result.items.isNotEmpty) {
        await _refreshLive(showSpinner: false);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _exporting = false;
        _exportError = '导出失败：$e';
      });
    }
  }

  Future<void> _openDirectory(MergeSide side, String path) async {
    final report = _report;
    if (report == null) return;
    setState(() {
      _notice = null;
      _browseSide = side;
      _browsePath = path;
      _browseListing = null;
    });
    final listing = await _service.listDirectory(
      report: report,
      side: side,
      path: path,
    );
    if (!mounted) return;
    if (_browsePath != path || _browseSide != side) return;
    setState(() => _browseListing = listing);
  }

  Future<void> _openEntryLocation(PixivMergeResidueEntry entry) async {
    final report = _report;
    final path = entry.path;
    if (report == null || path == null) return;
    if (entry.invalidReportPath || entry.isLink) {
      setState(() => _notice = '路径无效或为链接，不浏览：${entry.error ?? ''}');
      return;
    }
    if (entry.isDirectory) {
      await _openDirectory(entry.item.side, path);
      return;
    }
    final root = entry.item.side == MergeSide.source
        ? report.sourceRoot
        : report.targetRoot;
    final parent = p.dirname(path);
    if (p.equals(parent, path) || !_isInsideOrEqual(parent, root)) {
      setState(() => _notice = '无法打开所在目录：路径不在记录根内');
      return;
    }
    await _openDirectory(entry.item.side, parent);
  }

  bool _isInsideOrEqual(String path, String root) {
    try {
      final normalizedPath = p.normalize(p.absolute(path));
      final normalizedRoot = p.normalize(p.absolute(root));
      return p.equals(normalizedPath, normalizedRoot) ||
          p.isWithin(normalizedRoot, normalizedPath);
    } catch (_) {
      return false;
    }
  }

  void _closeBrowse() {
    setState(() {
      _browseSide = null;
      _browsePath = null;
      _browseListing = null;
    });
  }

  void _goBrowseParent() {
    final side = _browseSide;
    final path = _browsePath;
    final report = _report;
    if (side == null || path == null || report == null) return;
    final root = side == MergeSide.source ? report.sourceRoot : report.targetRoot;
    final parent = p.dirname(path);
    if (p.equals(parent, path) || !_isInsideOrEqual(parent, root)) return;
    unawaited(_openDirectory(side, parent));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('源根保留项'.tl),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('pixiv-residue-refresh'),
            tooltip: '刷新实时状态'.tl,
            icon: const Icon(Icons.refresh),
            onPressed: _loading ? null : _refreshAll,
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading && _report == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadError != null && _report == null) {
      return _buildMessageState(
        context,
        icon: Icons.report_problem_outlined,
        title: '无法查看保留项',
        message: _loadError!,
        onRetry: _refreshAll,
      );
    }
    final report = _report;
    if (report == null) {
      return _buildMessageState(
        context,
        icon: Icons.inbox_outlined,
        title: '没有可查看的保留项',
        message: '还没有 Pixiv 库合并报告，或报告里没有保留项。',
      );
    }
    if (_browsePath != null) {
      return _buildBrowser(context, report);
    }
    return _buildList(context, report);
  }

  Widget _buildMessageState(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String message,
    Future<void> Function()? onRetry,
  }) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 56, color: Theme.of(context).colorScheme.outline),
            const SizedBox(height: 12),
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            SelectableText(message, textAlign: TextAlign.center),
            if (onRetry != null) ...<Widget>[
              const SizedBox(height: 16),
              FilledButton(onPressed: onRetry, child: Text('重试 / 刷新'.tl)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildList(BuildContext context, MergeReport report) {
    final theme = Theme.of(context);
    final visible = _visibleEntries();
    final exportableCount =
        _entries.where((entry) => entry.exportable).length;
    final selectedExportable = _selected.where((key) {
      return _entries.any(
        (entry) => entry.item.retainedKey == key && entry.exportable,
      );
    }).length;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('源根保留项（只读）'.tl,
                    style: theme.textTheme.titleMedium),
                const SizedBox(height: 6),
                const Text(
                  '不会删除、移动或修改源根/目标库中的任何内容，也不会把源根登记成第二库。导出只是复制到另一个目录。',
                ),
                const SizedBox(height: 8),
                SelectableText('合并：${report.mergeId}'),
                SelectableText('源根：${report.sourceRoot}'),
                SelectableText('目标库：${report.targetRoot}'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: <Widget>[
                    Chip(label: Text('源侧保留 ${report.retainedCounts.sourceTotal} 项')),
                    Chip(label: Text('目标侧只读 ${report.retainedCounts.targetTotal} 项')),
                    Chip(label: Text('可导出 $exportableCount 项')),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '报告时间：${_residueTime(report.updatedAt > 0 ? report.updatedAt : report.generatedAt)}',
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: <Widget>[
                    OutlinedButton.icon(
                      key: const ValueKey('pixiv-residue-reload'),
                      onPressed: _loading ? null : _refreshAll,
                      icon: const Icon(Icons.refresh, size: 18),
                      label: Text('重新核对存在/可读'.tl),
                    ),
                    Text(
                      _loading ? '正在核对…' : '存在/可读为打开时实测值',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (_notice != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _notice!,
              key: const ValueKey('pixiv-residue-notice'),
            ),
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            FilterChip(
              key: const ValueKey('pixiv-residue-side-all'),
              label: const Text('全部侧'),
              selected: _sideFilter == null,
              onSelected: (_) => setState(() => _sideFilter = null),
            ),
            FilterChip(
              key: const ValueKey('pixiv-residue-side-source'),
              label: const Text('源根'),
              selected: _sideFilter == MergeSide.source,
              onSelected: (_) => setState(() => _sideFilter = MergeSide.source),
            ),
            FilterChip(
              key: const ValueKey('pixiv-residue-side-target'),
              label: const Text('目标库（只读）'),
              selected: _sideFilter == MergeSide.target,
              onSelected: (_) => setState(() => _sideFilter = MergeSide.target),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
              child: DropdownButton<MergeRetainedKind?>(
                key: const ValueKey('pixiv-residue-kind-filter'),
                value: _kindFilter,
                isExpanded: true,
                hint: const Text('全部类别', overflow: TextOverflow.ellipsis),
                items: <DropdownMenuItem<MergeRetainedKind?>>[
                  const DropdownMenuItem<MergeRetainedKind?>(
                    value: null,
                    child: Text('全部类别', overflow: TextOverflow.ellipsis),
                  ),
                  for (final kind in MergeRetainedKind.values)
                    DropdownMenuItem<MergeRetainedKind?>(
                      value: kind,
                      child: Text(_residueKindLabel(kind),
                          overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (value) => setState(() => _kindFilter = value),
              ),
            ),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
              child: DropdownButton<String?>(
                key: const ValueKey('pixiv-residue-folder-filter'),
                value: _folderFilter,
                isExpanded: true,
                hint: const Text('全部文件夹', overflow: TextOverflow.ellipsis),
                items: <DropdownMenuItem<String?>>[
                  const DropdownMenuItem<String?>(
                    value: null,
                    child: Text('全部文件夹', overflow: TextOverflow.ellipsis),
                  ),
                  for (final folder in _folders())
                    DropdownMenuItem<String?>(
                      value: folder,
                      child: Text(folder, overflow: TextOverflow.ellipsis),
                    ),
                ],
                onChanged: (value) => setState(() => _folderFilter = value),
              ),
            ),
            TextButton(
              onPressed: (_sideFilter != null ||
                      _kindFilter != null ||
                      _folderFilter != null)
                  ? () => setState(() {
                        _sideFilter = null;
                        _kindFilter = null;
                        _folderFilter = null;
                      })
                  : null,
              child: const Text('清除筛选'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: <Widget>[
            FilledButton.icon(
              key: const ValueKey('pixiv-residue-export-selected'),
              onPressed: _exporting || selectedExportable == 0
                  ? null
                  : () => _pickAndExport(all: false),
              icon: const Icon(Icons.download_outlined, size: 18),
              label: Text('导出选中（$selectedExportable）'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('pixiv-residue-export-all'),
              onPressed:
                  _exporting || exportableCount == 0 ? null : () => _pickAndExport(all: true),
              icon: const Icon(Icons.save_alt, size: 18),
              label: Text('导出全部可导出项（$exportableCount）'),
            ),
            TextButton(
              onPressed: _exporting || exportableCount == 0
                  ? null
                  : () {
                      setState(() {
                        _selected
                          ..clear()
                          ..addAll(<String>[
                            for (final entry in _entries)
                              if (entry.exportable) entry.item.retainedKey,
                          ]);
                      });
                    },
              child: const Text('全选可导出项'),
            ),
          ],
        ),
        if (_exporting) ...<Widget>[
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
          const Text('正在导出到所选目录（不删源、不覆盖已有文件）…'),
        ],
        if (_exportError != null) ...<Widget>[
          const SizedBox(height: 8),
          Card(
            color: theme.colorScheme.errorContainer,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('导出未完成'.tl,
                      style: TextStyle(color: theme.colorScheme.onErrorContainer)),
                  const SizedBox(height: 4),
                  SelectableText(
                    _exportError!,
                    key: const ValueKey('pixiv-residue-export-error'),
                    style: TextStyle(color: theme.colorScheme.onErrorContainer),
                  ),
                ],
              ),
            ),
          ),
        ],
        if (_exportItems != null || _exportSummary != null || _exportSessionDirectory != null)
          _buildExportPanel(theme),
        const SizedBox(height: 8),
        if (visible.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(
              child: Text(
                _entries.isEmpty
                    ? '这次合并没有保留项（或在当前筛选条件下没有保留项）。'
                    : '当前筛选条件下没有保留项。',
              ),
            ),
          ),
        for (final entry in visible) _buildEntryCard(theme, entry),
        const SizedBox(height: 12),
        Text(
          '只读说明：源根保留项退出应用扫描与库列表，不作为第二套库展示。'
          '导出只复制到所选目录的新会话目录；导出完成/失败都不会删除源文件。',
          style: theme.textTheme.bodySmall,
        ),
        ],
      ),
    );
  }

  Widget _buildExportPanel(ThemeData theme) {
    return Card(
      key: const ValueKey('pixiv-residue-export-panel'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (_exportSummary != null)
              Text(_exportSummary!, style: theme.textTheme.titleMedium),
            if (_exportSessionDirectory != null) ...<Widget>[
              const SizedBox(height: 4),
              SelectableText('导出目录：$_exportSessionDirectory'),
            ],
            if (_exportItems != null) ...<Widget>[
              const SizedBox(height: 8),
              for (final item in _exportItems!) ...<Widget>[
                const Divider(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      item.success ? Icons.check_circle_outline : Icons.error_outline,
                      size: 18,
                      color: item.success
                          ? theme.colorScheme.primary
                          : theme.colorScheme.error,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            '${item.success ? '成功' : '失败'} · ${item.title ?? item.retainedKey}'
                            '${item.deduplicated ? '（已随父目录/同一路径导出）' : ''}',
                          ),
                          SelectableText('源：${item.sourcePath}'),
                          if (item.targetPath != null)
                            SelectableText(
                              '${item.success ? '导出到' : '尝试目标'}：${item.targetPath}',
                            ),
                          if (item.error != null)
                            SelectableText(
                              '原因：${item.error}',
                              style: TextStyle(color: theme.colorScheme.error),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  String _liveStatus(PixivMergeResidueEntry entry) {
    if (entry.invalidReportPath) return '当前：路径无效或不安全（不浏览、不导出）';
    if (entry.isLink) return '当前：链接，不跟随';
    if (!entry.exists) return '当前：不存在';
    if (entry.isDirectory) {
      return entry.accessible ? '当前：目录，可读' : '当前：目录，不可读';
    }
    return entry.accessible ? '当前：文件，可读' : '当前：文件，不可读';
  }

  Widget _buildEntryCard(ThemeData theme, PixivMergeResidueEntry entry) {
    final item = entry.item;
    final source = item.side == MergeSide.source;
    final path = entry.path;
    final pathText = path ?? (source ? item.sourcePath : item.targetPath) ?? '（报告未记录路径）';
    final reportedExists = source ? item.sourceExists : item.targetExists;
    final reportedAccessible =
        source ? item.sourceAccessible : item.targetAccessible;
    final focused = widget.initialRetainedKey == item.retainedKey;
    return Card(
      key: ValueKey('pixiv-residue-entry-${item.retainedKey}'),
      shape: focused
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: theme.colorScheme.primary),
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Checkbox(
                  key: ValueKey('pixiv-residue-select-${item.retainedKey}'),
                  value: _selected.contains(item.retainedKey),
                  onChanged: entry.exportable
                      ? (value) {
                          setState(() {
                            if (value == true) {
                              _selected.add(item.retainedKey);
                            } else {
                              _selected.remove(item.retainedKey);
                            }
                          });
                        }
                      : null,
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        item.title?.trim().isNotEmpty == true
                            ? item.title!
                            : (item.workId ?? item.rowId ?? item.retainedKey),
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 2),
                      Wrap(
                        spacing: 6,
                        runSpacing: 2,
                        children: <Widget>[
                          Chip(
                            label: Text('${_residueSideLabel(item.side)} · ${_residueKindLabel(item.kind)}'),
                            visualDensity: VisualDensity.compact,
                          ),
                          Chip(
                            label: Text(item.status.isEmpty ? 'retained' : item.status),
                            visualDensity: VisualDensity.compact,
                          ),
                          Chip(
                            label: Text(_folderLabelOf(item)),
                            visualDensity: VisualDensity.compact,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (item.workId != null) SelectableText('workId：${item.workId}'),
            if (item.rowId != null) SelectableText('rowId：${item.rowId}'),
            const SizedBox(height: 4),
            SelectableText('原因：${_residueReasonLabel(item.reason)}'),
            const SizedBox(height: 4),
            SelectableText('路径：$pathText'),
            const SizedBox(height: 4),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: <Widget>[
                Text('类型：${entry.isLink ? '链接' : (entry.isDirectory ? '目录' : (entry.exists ? '文件' : '不存在'))}'),
                Text('大小：${_residueBytes(entry.bytes ?? item.bytes)}'),
                Text('报告可导出：${item.exportable ? '是' : '否'}'),
              ],
            ),
            Text(
              '报告记录：存在 ${_residueBoolLabel(reportedExists)} / 可访问 ${_residueBoolLabel(reportedAccessible)}（生成时快照）',
              style: theme.textTheme.bodySmall,
            ),
            Text(_liveStatus(entry), style: theme.textTheme.bodySmall),
            if (entry.error != null)
              SelectableText('说明：${entry.error}',
                  style: theme.textTheme.bodySmall),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 2,
              children: <Widget>[
                OutlinedButton(
                  key: ValueKey('pixiv-residue-copy-${item.retainedKey}'),
                  onPressed: pathText.startsWith('（')
                      ? null
                      : () => _copyText(pathText),
                  child: const Text('复制路径'),
                ),
                OutlinedButton(
                  key: ValueKey('pixiv-residue-view-${item.retainedKey}'),
                  onPressed: entry.invalidReportPath || entry.isLink || path == null
                      ? null
                      : () => _openEntryLocation(entry),
                  child: Text(entry.isDirectory ? '查看目录' : '查看所在目录'),
                ),
                if (item.side == MergeSide.source)
                  Text(
                    entry.exportable ? '可导出' : '不可导出',
                    style: theme.textTheme.bodySmall,
                  )
                else
                  Text('目标侧只读，不导出', style: theme.textTheme.bodySmall),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBrowser(BuildContext context, MergeReport report) {
    final theme = Theme.of(context);
    final side = _browseSide ?? MergeSide.source;
    final path = _browsePath!;
    final root = side == MergeSide.source ? report.sourceRoot : report.targetRoot;
    final listing = _browseListing;
    final canGoParent = !p.equals(p.normalize(p.absolute(path)), p.normalize(p.absolute(root)));
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
        Card(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    OutlinedButton.icon(
                      key: const ValueKey('pixiv-residue-browse-back'),
                      onPressed: _closeBrowse,
                      icon: const Icon(Icons.arrow_back, size: 18),
                      label: const Text('返回保留项'),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      key: const ValueKey('pixiv-residue-browse-parent'),
                      onPressed: canGoParent ? _goBrowseParent : null,
                      child: const Text('上一级'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text('只读清单 · ${_residueSideLabel(side)}',
                    style: theme.textTheme.titleMedium),
                const SizedBox(height: 4),
                SelectableText('目录：$path'),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  children: <Widget>[
                    OutlinedButton(
                      onPressed: () => _copyText(path),
                      child: const Text('复制路径'),
                    ),
                    OutlinedButton(
                      onPressed: () => _openDirectory(side, path),
                      child: const Text('刷新清单'),
                    ),
                  ],
                ),
                const Text('仅列直属项，不跟随链接，不递归、不写盘。'),
              ],
            ),
          ),
        ),
        if (listing == null)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (listing.error != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('无法列出此目录', style: theme.textTheme.titleMedium),
                SelectableText(listing.error!),
              ],
            ),
          )
        else if (listing.entries.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: Text('这个目录是空的。')),
          )
        else ...<Widget>[
          if (listing.truncated)
            const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: Text('目录项过多，仅显示前 2000 项（不递归、不跟随链接）。'),
            ),
          for (final entry in listing.entries)
            Card(
              child: ListTile(
                leading: Icon(
                  entry.isLink
                      ? Icons.link
                      : (entry.isDirectory
                          ? Icons.folder_outlined
                          : Icons.insert_drive_file_outlined),
                ),
                title: Text(entry.name),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${entry.isLink ? '链接，不跟随' : (entry.isDirectory ? '目录' : '文件')}'
                      ' · ${entry.isDirectory ? '' : _residueBytes(entry.bytes)}'
                      ' · ${entry.accessible ? '可读' : '不可读'}'
                      '${entry.exists ? '' : ' · 不存在'}',
                    ),
                    if (entry.error != null) Text(entry.error!),
                  ],
                ),
                onTap: entry.isDirectory && !entry.isLink
                    ? () => _openDirectory(side, entry.path)
                    : null,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
