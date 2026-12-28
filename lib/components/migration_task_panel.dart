/// 迁移任务面板（077 P2/P3）。
///
/// 同时承担：
/// - 当前任务的统一进度（`PkProgressBar` 4dp，复用 [MigrationProgressView]）；
/// - 冷启动“有未完成的迁移”入口（M1/M2/M3）。
///
/// 只 `addListener` + `setState`，不同时用 `AnimatedBuilder`（避免双监听）。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/components/migration_progress_dialog.dart';
import 'package:picakeep/components/migration_progress_view.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_locations.dart';

const List<String> _pendingKinds = <String>[
  kPixivLegacyMigrationTaskKind,
  kPixivRootMoveTaskKind,
  kPixivBatchMigrationTaskKind,
];

const List<String> _currentKinds = <String>[
  ..._pendingKinds,
  kDownloadMigrationTaskKind,
];

class MigrationTaskPanel extends StatefulWidget {
  const MigrationTaskPanel({super.key});

  /// 测试用：当前存活的 panel 数（验证 dispose 真的移除了 listener）。
  @visibleForTesting
  static int debugActiveInstances = 0;

  @override
  State<MigrationTaskPanel> createState() => _MigrationTaskPanelState();
}

class _MigrationTaskPanelState extends State<MigrationTaskPanel> {
  final MigrationTaskController _controller = MigrationTaskController.instance;
  Map<String, bool> _pending = <String, bool>{};
  bool _wasRunning = false;

  @override
  void initState() {
    super.initState();
    _wasRunning = _controller.isRunning;
    _controller.addListener(_onControllerChanged);
    MigrationTaskPanel.debugActiveInstances++;
    unawaited(_refreshPending());
  }

  @override
  void dispose() {
    _controller.removeListener(_onControllerChanged);
    MigrationTaskPanel.debugActiveInstances--;
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final running = _controller.isRunning;
    final becameIdle = _wasRunning && !running;
    _wasRunning = running;
    setState(() {});
    if (becameIdle) unawaited(_refreshPending());
  }

  Future<void> _refreshPending() async {
    final next = <String, bool>{};
    for (final kind in _pendingKinds) {
      try {
        next[kind] = await _controller.hasPendingCheckpoint(kind);
      } catch (_) {
        // 一个损坏的 journal/db 不能让整个 panel 抛异常。
        next[kind] = false;
      }
    }
    if (mounted) setState(() => _pending = next);
  }

  Future<void> _resume(String kind) async {
    if (_controller.isRunning) return;
    try {
      await _controller.resumeCheckpoint(kind);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$e')),
        );
      }
    }
    if (mounted) await _refreshPending();
  }

  void _showPendingSheet(List<String> kinds) {
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => AnimatedBuilder(
        animation: _controller,
        builder: (context, _) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final kind in kinds)
                ListTile(
                  title: Text(_titleFor(kind)),
                  trailing: TextButton(
                    onPressed: _controller.isRunning
                        ? null
                        : () {
                            Navigator.pop(ctx);
                            unawaited(_resume(kind));
                          },
                    child: const Text('继续'),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final current = _controller.current;
    final progress = _controller.progress;
    final running = _controller.isRunning;
    final showCurrent = current != null &&
        progress != null &&
        _currentKinds.contains(current.kind);
    final active = showCurrent ? current : null;
    final activeProgress = showCurrent ? progress : null;
    final pendingKinds = <String>[
      for (final kind in _pendingKinds)
        if (_pending[kind] == true) kind,
    ];
    if (active == null && (running || pendingKinds.isEmpty)) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (active != null && activeProgress != null) ...<Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _titleFor(active.kind),
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                TextButton(
                  onPressed: () => showMigrationProgressDialog(
                    context: context,
                    title: _titleFor(active.kind),
                    kind: active.kind,
                    stageLabelBuilder: (p) => _stageLabelFor(active.kind, p),
                  ),
                  child: const Text('查看'),
                ),
              ],
            ),
            MigrationProgressView(
              progress: activeProgress,
              value: activeProgress.displayFraction,
              stageLabel: _stageLabelFor(active.kind, activeProgress),
              showItemCount: active.kind != kPixivRootMoveTaskKind,
              // 133：M4 走「剩余项 + 速度」两行（`showRemainingTotals`），
              // 不再渲染「已处理 / 总量」字节行；两者都复用对话框的 kind 判定，
              // 面板与对话框不会一个有一行、一个没有。
              showByteTotals: migrationDialogShowByteTotals(active.kind),
              showRemainingTotals:
                  migrationDialogShowRemainingTotals(active.kind),
              compact: true,
            ),
          ],
          if (!running && pendingKinds.isNotEmpty)
            Row(
              children: <Widget>[
                const Expanded(child: Text('有未完成的迁移')),
                TextButton(
                  onPressed:
                      running ? null : () => _showPendingSheet(pendingKinds),
                  child: const Text('继续'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  String _titleFor(String kind) => switch (kind) {
        kPixivLegacyMigrationTaskKind => 'Pixiv 旧内容归位',
        kPixivRootMoveTaskKind => 'Pixiv 下载根搬迁',
        kPixivBatchMigrationTaskKind => 'Pixiv 文件操作',
        kDownloadMigrationTaskKind => '下载目录迁移',
        _ => '迁移任务',
      };

  String _stageLabelFor(String kind, MigrationProgress progress) {
    if (kind == kPixivRootMoveTaskKind) {
      return pixivRootMoveStageLabelValue(progress.stage);
    }
    if (kind == kPixivLegacyMigrationTaskKind) {
      return progress.stage == 'scanning' ? '正在统计大小' : '正在归位旧内容';
    }
    if (kind == kPixivBatchMigrationTaskKind) {
      return '正在处理文件操作';
    }
    return switch (progress.stage) {
      // 079 P0-7：M4 迁移前有一次元数据预扫，不能再显示成"正在迁移"。
      'scanning' => '正在统计大小',
      'preparing' => '正在准备复制',
      'copying' => '正在复制',
      'cleaningUp' => '正在清理旧目录',
      'moving' => '正在转移',
      _ => '正在迁移',
    };
  }
}
