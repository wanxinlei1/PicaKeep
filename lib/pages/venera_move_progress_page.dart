// 「搬到本应用下载目录」进度页（89 §15.7 / §15.10 T6）。
//
// 页面只订阅 [VeneraMoveController]（默认 [VeneraMoveController.instance]）：
// 不做任何同步 IO，也不持有搬迁的生命周期 —— 控制器是 app 级单例，**离开页面
// （pop）搬迁仍在后台跑**，再次进入就能看到当前进度（运行中会直接显示当前
// 进度，不需要重新启动）。
//
// 进入时调 [VeneraMoveController.refreshPending] 读上一次没跑完的记录：有
// pending 就提示「上次有未完成的搬迁（N 条）」并由用户点「继续搬」；**不自动
// 重跑**（`start()` 本身幂等，会重新扫描还能搬的条目）。
//
// 状态机（[VeneraMoveStatus]）：idle（未开始 / 等待继续）→ running（进度 +
// 取消）→ done / cancelled（汇总 + 失败 / 跳过明细 + 提醒），error（原因 +
// 重试）。所有结果都来自控制器，页面不自己维护副本。

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:picakeep/foundation/venera_move.dart'
    show VeneraMoveEntryResult, VeneraMoveEntryStatus;
import 'package:picakeep/foundation/venera_move_controller.dart';
import 'package:picakeep/tools/translations.dart';

/// 「搬到本应用下载目录」进度页。
///
/// [controller] 为空用 [VeneraMoveController.instance]（app 级单例）；测试注入。
class VeneraMoveProgressPage extends StatefulWidget {
  const VeneraMoveProgressPage({super.key, this.controller});

  /// 搬迁控制器；为空用 [VeneraMoveController.instance]。
  final VeneraMoveController? controller;

  @override
  State<VeneraMoveProgressPage> createState() => _VeneraMoveProgressPageState();
}

class _VeneraMoveProgressPageState extends State<VeneraMoveProgressPage> {
  late final VeneraMoveController _controller =
      widget.controller ?? VeneraMoveController.instance;

  @override
  void initState() {
    super.initState();
    // 重启续跑提示：读持久化的 pending（运行中不会覆盖内存态）；不自动启动。
    unawaited(_controller.refreshPending());
  }

  void _start() {
    if (_controller.isBusy) return;
    // start() 是幂等的：重新扫描还能搬的条目（已搬走的不再在暂存清单里）。
    unawaited(_controller.start());
  }

  void _cancel() {
    _controller.cancel();
  }

  void _finish() {
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('搬到本应用下载目录'.tl)),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _controller,
          builder: (context, _) => _buildBody(context),
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    final status = _controller.status;
    final showProgress = status == VeneraMoveStatus.running ||
        status == VeneraMoveStatus.done ||
        status == VeneraMoveStatus.cancelled;
    return Column(
      children: <Widget>[
        Expanded(
          child: ListView(
            key: const ValueKey('venera-move-progress-list'),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            children: <Widget>[
              _buildHeader(theme, status),
              if (showProgress) ...<Widget>[
                const SizedBox(height: 12),
                _buildProgressCard(theme, status),
              ],
              if (status == VeneraMoveStatus.running) ...<Widget>[
                const SizedBox(height: 8),
                Text(
                  '离开这个页面不会中断搬迁，可以稍后再回来查看进度。'.tl,
                  key: const ValueKey('venera-move-leave-hint'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              if (status == VeneraMoveStatus.idle) ...<Widget>[
                if (_controller.hasPending) ...<Widget>[
                  const SizedBox(height: 12),
                  _buildPendingCard(theme, idle: true),
                ] else ...<Widget>[
                  const SizedBox(height: 12),
                  _buildHowItWorks(theme),
                ],
              ],
              if (status == VeneraMoveStatus.done ||
                  status == VeneraMoveStatus.cancelled) ...<Widget>[
                if (_controller.hasPending) ...<Widget>[
                  const SizedBox(height: 12),
                  _buildPendingCard(theme, idle: false),
                ],
                ..._buildResultDetails(theme),
              ],
              if (status == VeneraMoveStatus.error) ...<Widget>[
                const SizedBox(height: 12),
                _buildErrorCard(theme),
              ],
            ],
          ),
        ),
        _buildActions(theme, status),
      ],
    );
  }

  // ── 头部状态 ───────────────────────────────────────────────────────────────

  Widget _buildHeader(ThemeData theme, VeneraMoveStatus status) {
    final counts = _counts();
    final pendingCount = _controller.pending?.pendingIds.length ?? 0;
    final IconData icon;
    final Color foreground;
    final Color background;
    String title;
    String subtitle;
    switch (status) {
      case VeneraMoveStatus.idle:
        icon = Icons.drive_file_move_outline;
        foreground = theme.colorScheme.onPrimaryContainer;
        background = theme.colorScheme.primaryContainer;
        if (_controller.hasPending) {
          title = '上次有未完成的搬迁（$pendingCount 条）'.tl;
          subtitle = '上次没搬完。点「继续搬」接着做：已经搬好的不会重复搬。'.tl;
        } else {
          title = '准备搬到本应用下载目录'.tl;
          subtitle = '只搬已经匹配到来源的已下载作品；venera 里的文件会被移过来。'.tl;
        }
      case VeneraMoveStatus.running:
        icon = Icons.sync;
        foreground = theme.colorScheme.onPrimaryContainer;
        background = theme.colorScheme.primaryContainer;
        title = (_controller.isCancelling ? '正在取消搬迁…' : '正在搬到本应用下载目录…').tl;
        subtitle = _controller.isCancelling
            ? '当前这一条搬完就停；已经搬过去的会保留。'.tl
            : '文件会从 venera 下载目录移到本应用下载目录。'.tl;
      case VeneraMoveStatus.done:
        if (counts.total == 0) {
          icon = Icons.inbox_outlined;
          foreground = theme.colorScheme.onPrimaryContainer;
          background = theme.colorScheme.primaryContainer;
          title = '没有可搬的条目'.tl;
          subtitle = 'venera 下载目录里没有可搬的作品：可能都还没匹配到来源，或者已经搬过了。'.tl;
        } else if (counts.failed > 0) {
          icon = Icons.error_outline;
          foreground = theme.colorScheme.onErrorContainer;
          background = theme.colorScheme.errorContainer;
          title = '搬迁完成，有 ${counts.failed} 条没搬成'.tl;
          subtitle = '搬好的已经在本应用下载目录里；没搬成的还留在 venera 原目录，可以再试一次。'.tl;
        } else {
          icon = Icons.task_alt;
          foreground = theme.colorScheme.onPrimaryContainer;
          background = theme.colorScheme.primaryContainer;
          title = '搬迁完成'.tl;
          subtitle = '搬过来的作品已经在本应用下载目录里，可以去下载页或本地库查看。'.tl;
        }
      case VeneraMoveStatus.cancelled:
        icon = Icons.pause_circle_outline;
        foreground = theme.colorScheme.onSecondaryContainer;
        background = theme.colorScheme.secondaryContainer;
        title = '已取消搬迁'.tl;
        subtitle = '已经搬过去的条目会保留；没搬的还在 venera 原目录里。'.tl;
      case VeneraMoveStatus.error:
        icon = Icons.error_outline;
        foreground = theme.colorScheme.onErrorContainer;
        background = theme.colorScheme.errorContainer;
        title = '搬迁出错了'.tl;
        subtitle = '没搬完的条目还在 venera 原目录里，可以重试。'.tl;
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Icon(icon, size: 24, color: foreground),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                title,
                key: const ValueKey('venera-move-status-title'),
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                key: const ValueKey('venera-move-status-subtitle'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// 说明「会搬什么、不会搬什么」（idle 且没有续跑记录时）。
  Widget _buildHowItWorks(ThemeData theme) {
    return Container(
      key: const ValueKey('venera-move-how-it-works'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _bullet(theme, '只搬已经匹配到来源的下载作品；没匹配到的留在 venera 目录里等匹配。'),
          _bullet(theme, '是「移动」不是复制：搬到本应用下载目录后，venera 原应用里将不再显示这些条目（可能显示为空白）。'),
          _bullet(theme, '本应用里已有同作品或同名目录时会自动跳过，不会覆盖已有下载。'),
        ],
      ),
    );
  }

  Widget _bullet(ThemeData theme, String text) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text('· ', style: theme.textTheme.bodySmall),
          Expanded(child: Text(text.tl, style: theme.textTheme.bodySmall)),
        ],
      ),
    );
  }

  // ── 进度 / 计数 ────────────────────────────────────────────────────────────

  ({int total, int done, int moved, int skipped, int failed}) _counts() {
    final status = _controller.status;
    final result = _controller.result;
    if ((status == VeneraMoveStatus.done ||
            status == VeneraMoveStatus.cancelled) &&
        result != null) {
      final moved = result.moved;
      final skipped = result.skipped;
      final failed = result.failed;
      return (
        total: result.totalEntries,
        done: moved + skipped + failed,
        moved: moved,
        skipped: skipped,
        failed: failed,
      );
    }
    final progress = _controller.progress;
    if (progress != null) {
      final moved = progress.movedEntries;
      final skipped = progress.skippedEntries;
      final failed = progress.failedEntries;
      return (
        total: progress.totalEntries,
        done: progress.doneEntries,
        moved: moved,
        skipped: skipped,
        failed: failed,
      );
    }
    return (total: 0, done: 0, moved: 0, skipped: 0, failed: 0);
  }

  Widget _buildProgressCard(ThemeData theme, VeneraMoveStatus status) {
    final running = status == VeneraMoveStatus.running;
    final progress = _controller.progress;
    final counts = _counts();
    // 不确定进度：运行中但还没有清单 / 总数（显示 indeterminate）。
    final indeterminate =
        running && (progress == null || progress.totalEntries <= 0);
    final double? barValue =
        indeterminate ? null : progress?.fraction;
    final String progressText;
    if (counts.total > 0) {
      progressText = running
          ? '已完成 ${counts.done} / ${counts.total} 条'.tl
          : '共 ${counts.total} 条'.tl;
    } else {
      progressText = running ? '正在读取待搬清单…'.tl : '共 0 条'.tl;
    }
    final currentEntry = progress?.currentEntry ?? '';
    final currentFile = progress?.currentFile ?? '';
    final showEntryProgress = running &&
        progress != null &&
        (progress.totalFiles > 0 || progress.totalBytes > 0);
    return Container(
      key: const ValueKey('venera-move-progress-card'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  progressText,
                  key: const ValueKey('venera-move-progress-text'),
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              if (running &&
                  progress != null &&
                  progress.entryIndex > 0 &&
                  progress.totalEntries > 0)
                Text(
                  '第 ${progress.entryIndex} / ${progress.totalEntries} 条'.tl,
                  key: const ValueKey('venera-move-progress-index'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              key: const ValueKey('venera-move-progress-bar'),
              value: barValue,
              minHeight: 8,
            ),
          ),
          if (running && currentEntry.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Text(
              '当前条目'.tl,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              currentEntry,
              key: const ValueKey('venera-move-current-entry'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall,
            ),
          ],
          if (running && currentFile.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              '正在复制：$currentFile'.tl,
              key: const ValueKey('venera-move-current-file'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          if (showEntryProgress) ...<Widget>[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                key: const ValueKey('venera-move-entry-progress-bar'),
                value: progress.currentEntryFraction,
                minHeight: 4,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              <String>[
                if (progress.totalFiles > 0)
                  '${progress.doneFiles} / ${progress.totalFiles} 个文件',
                if (progress.totalBytes > 0)
                  '${_formatBytes(progress.doneBytes)} / ${_formatBytes(progress.totalBytes)}',
              ].join(' · '),
              key: const ValueKey('venera-move-entry-progress-text'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              _buildStat(theme, '已搬', counts.moved,
                  const ValueKey('venera-move-count-moved')),
              const SizedBox(width: 8),
              _buildStat(theme, '跳过', counts.skipped,
                  const ValueKey('venera-move-count-skipped')),
              const SizedBox(width: 8),
              _buildStat(theme, '失败', counts.failed,
                  const ValueKey('venera-move-count-failed')),
            ],
          ),
          if (!running) ...<Widget>[
            const SizedBox(height: 10),
            Text(
              '共 ${counts.total} 条：搬了 ${counts.moved} 条 / '
                      '跳过 ${counts.skipped} 条 / 失败 ${counts.failed} 条'
                  .tl,
              key: const ValueKey('venera-move-summary'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStat(ThemeData theme, String label, int count, Key key) {
    return Expanded(
      child: Container(
        key: key,
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          children: <Widget>[
            Text(
              '$count',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              label.tl,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── 续跑提示 / 错误 ─────────────────────────────────────────────────────────

  Widget _buildPendingCard(ThemeData theme, {required bool idle}) {
    final pending = _controller.pending;
    final count = pending?.pendingIds.length ?? 0;
    final failed = pending?.failedIds.length ?? 0;
    final title = idle
        ? '上次有未完成的搬迁（$count 条）'.tl
        : '还有 $count 条没有搬完'.tl;
    final detail = failed > 0
        ? '其中 $failed 条上次失败；已经搬好的不会重复搬。'.tl
        : '已经搬好的不会重复搬。'.tl;
    return Container(
      key: const ValueKey('venera-move-pending'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.history,
            size: 18,
            color: theme.colorScheme.onTertiaryContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  key: const ValueKey('venera-move-pending-text'),
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onTertiaryContainer,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  detail,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onTertiaryContainer,
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            key: const ValueKey('venera-move-clear-pending'),
            onPressed: () => unawaited(_controller.clearPending()),
            child: Text('忽略'.tl),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorCard(ThemeData theme) {
    final message = _controller.errorMessage?.trim() ?? '';
    return Container(
      key: const ValueKey('venera-move-error'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Text(
        message.isEmpty ? '发生未知错误，没有完成搬迁。'.tl : message.tl,
        key: const ValueKey('venera-move-error-message'),
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onErrorContainer,
        ),
      ),
    );
  }

  // ── 结果明细：提醒 / 失败 / 跳过 ────────────────────────────────────────────

  List<Widget> _buildResultDetails(ThemeData theme) {
    final result = _controller.result;
    if (result == null) return const <Widget>[];
    final warnings = result.warnings;
    final failed = <VeneraMoveEntryResult>[];
    final skipped = <VeneraMoveEntryResult>[];
    for (final entry in result.entries) {
      switch (entry.status) {
        case VeneraMoveEntryStatus.failed:
          failed.add(entry);
        case VeneraMoveEntryStatus.skipped:
          skipped.add(entry);
        case VeneraMoveEntryStatus.moved:
          break;
      }
    }
    return <Widget>[
      if (warnings.isNotEmpty) ...<Widget>[
        const SizedBox(height: 16),
        _sectionTitle(theme, '提醒', const ValueKey('venera-move-warnings-title')),
        const SizedBox(height: 6),
        Container(
          key: const ValueKey('venera-move-warnings'),
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              for (var i = 0; i < warnings.length; i++)
                Padding(
                  padding: EdgeInsets.only(top: i == 0 ? 0 : 6),
                  child: Text(
                    '· ${warnings[i]}'.tl,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
      ],
      if (failed.isNotEmpty) ...<Widget>[
        const SizedBox(height: 16),
        _sectionTitle(
          theme,
          '失败的条目（${failed.length}）',
          const ValueKey('venera-move-failed-title'),
        ),
        const SizedBox(height: 6),
        _issueList(theme, failed, 'venera-move-failed'),
      ],
      if (skipped.isNotEmpty) ...<Widget>[
        const SizedBox(height: 16),
        _sectionTitle(
          theme,
          '跳过的条目（${skipped.length}）',
          const ValueKey('venera-move-skipped-title'),
        ),
        const SizedBox(height: 6),
        _issueList(theme, skipped, 'venera-move-skipped'),
      ],
      if (result.totalEntries > 0 &&
          failed.isEmpty &&
          skipped.isEmpty &&
          warnings.isEmpty) ...<Widget>[
        const SizedBox(height: 16),
        Text(
          '全部顺利搬完，没有需要处理的条目。'.tl,
          key: const ValueKey('venera-move-all-clear'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    ];
  }

  Widget _sectionTitle(ThemeData theme, String text, Key key) {
    return Text(
      text.tl,
      key: key,
      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
    );
  }

  Widget _issueList(
    ThemeData theme,
    List<VeneraMoveEntryResult> entries,
    String keyPrefix,
  ) {
    const limit = 60;
    final visible = entries.length > limit ? entries.sublist(0, limit) : entries;
    return Container(
      key: ValueKey('$keyPrefix-list'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          for (var i = 0; i < visible.length; i++) ...<Widget>[
            if (i > 0) const Divider(height: 1),
            Padding(
              key: ValueKey('$keyPrefix-${visible[i].id}'),
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    visible[i].name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                  if (visible[i].reason.trim().isNotEmpty) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      visible[i].reason,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (entries.length > visible.length) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
              child: Text(
                '还有 ${entries.length - visible.length} 条未列出'.tl,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ── 底部操作 ───────────────────────────────────────────────────────────────

  Widget _buildActions(ThemeData theme, VeneraMoveStatus status) {
    final pendingCount = _controller.pending?.pendingIds.length ?? 0;
    final Widget primary;
    Widget? secondary;
    switch (status) {
      case VeneraMoveStatus.idle:
        if (_controller.hasPending) {
          primary = FilledButton.icon(
            key: const ValueKey('venera-move-resume'),
            onPressed: _start,
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: Text('继续搬（$pendingCount 条）'.tl),
          );
        } else {
          primary = FilledButton.icon(
            key: const ValueKey('venera-move-start'),
            onPressed: _start,
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: Text('开始搬'.tl),
          );
        }
      case VeneraMoveStatus.running:
        primary = OutlinedButton.icon(
          key: const ValueKey('venera-move-cancel'),
          onPressed: _controller.isCancelling ? null : _cancel,
          icon: const Icon(Icons.stop_circle_outlined, size: 18),
          label: Text(
            _controller.isCancelling ? '正在取消…'.tl : '取消搬迁'.tl,
          ),
        );
      case VeneraMoveStatus.done:
        if (_controller.hasPending) {
          primary = FilledButton.icon(
            key: const ValueKey('venera-move-resume'),
            onPressed: _start,
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: Text('继续搬（$pendingCount 条）'.tl),
          );
          secondary = OutlinedButton(
            key: const ValueKey('venera-move-done'),
            onPressed: _finish,
            child: Text('完成'.tl),
          );
        } else {
          primary = FilledButton(
            key: const ValueKey('venera-move-done'),
            onPressed: _finish,
            child: Text('完成'.tl),
          );
        }
      case VeneraMoveStatus.cancelled:
        if (_controller.hasPending) {
          primary = FilledButton.icon(
            key: const ValueKey('venera-move-resume'),
            onPressed: _start,
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: Text('继续搬（$pendingCount 条）'.tl),
          );
          secondary = OutlinedButton(
            key: const ValueKey('venera-move-done'),
            onPressed: _finish,
            child: Text('完成'.tl),
          );
        } else {
          primary = FilledButton(
            key: const ValueKey('venera-move-done'),
            onPressed: _finish,
            child: Text('完成'.tl),
          );
        }
      case VeneraMoveStatus.error:
        primary = FilledButton.icon(
          key: const ValueKey('venera-move-retry'),
          onPressed: _start,
          icon: const Icon(Icons.refresh, size: 18),
          label: Text('重试'.tl),
        );
        secondary = OutlinedButton(
          key: const ValueKey('venera-move-done'),
          onPressed: _finish,
          child: Text('返回'.tl),
        );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      child: Row(
        children: <Widget>[
          if (secondary != null) ...<Widget>[
            Expanded(child: secondary),
            const SizedBox(width: 8),
          ],
          Expanded(child: primary),
        ],
      ),
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = <String>['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  final text = unit == 0
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(value >= 100 ? 0 : 1);
  return '$text ${units[unit]}';
}
