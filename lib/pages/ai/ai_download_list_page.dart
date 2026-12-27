import 'package:flutter/material.dart';
import '../../base.dart';
import '../../components/ai_result_cover.dart';
import '../../components/progress_bar.dart';
import '../../foundation/ai/ai_download_queue.dart';
import '../../foundation/ai/ai_result_item.dart';
import '../../foundation/app.dart';
import '../../foundation/comic_source_settings.dart';
import '../../foundation/cover_lifecycle_store.dart';
import '../../foundation/online_download_manager.dart';

class AiDownloadListPage extends StatefulWidget {
  const AiDownloadListPage({super.key, this.startDownload, this.startAll});

  /// 测试注入：单条入队入口；默认走 [AiDownloadQueue.instance.startDownloadWithReason]。
  @visibleForTesting
  final Future<({bool ok, String? error})> Function(AiResultItem item)?
      startDownload;

  /// 测试注入：全部开始入口；默认走 [AiDownloadQueue.instance.startAll]。
  @visibleForTesting
  final Future<({int ok, int failed})> Function()? startAll;

  @override
  State<AiDownloadListPage> createState() => _AiDownloadListPageState();
}

class _AiDownloadListPageState extends State<AiDownloadListPage> {
  // ────────────────────────────────────────────────────────
  //  多选状态（参照 ai_item_list_page.dart 的 _selecting/_selected 模式）。
  //  两个列表（待下载/下载进度）的选中键各自用 Set<String> 存储（而不是
  //  List<bool> 按下标索引），因为两个列表长度独立、下载进度列表顺序可能变化。
  //  同一时刻只允许一个列表处于多选态，以降低复杂度。
  // ────────────────────────────────────────────────────────
  bool _selectingQueue = false; // "待下载"列表多选态
  final Set<String> _selectedQueueKeys = {}; // key = 'source:id'

  bool _selectingTasks = false; // "下载进度"列表多选态
  // key = `task.id`：管理器（retry/resumeOne/pauseOne/moveToFront/cancel/
  // removeAll）一律以 `_tasks[task.id]` 查表，而 pixiv 的 `task.id` 是复合键
  // `taskId::libraryId::folderId::operationId`。选中集合与所有动作必须用同一个
  // 键，否则 pixiv 任务会静默不生效。
  final Set<String> _selectedTaskIds = {};

  static String _itemKey(AiResultItem item) => AiDownloadQueue.itemKey(item);

  /// 40 号计划 §6.5.7：清单只展示来源可见的队列条目。
  ///
  /// 过滤只影响展示，不删除队列数据、也不取消已开始的任务；R18 开关切换或
  /// `.picadata` 导入后由 [App.displaySettingsVersion] 触发重建重算。
  List<AiResultItem> _visibleQueueItems(ComicSourceSettings config) =>
      AiDownloadQueue.instance.items
          .where((item) => config.isSourceListed(item.source))
          .toList(growable: false);

  @override
  void initState() {
    super.initState();
    App.displaySettingsVersion.addListener(_onDisplaySettingsChanged);
  }

  @override
  void dispose() {
    App.displaySettingsVersion.removeListener(_onDisplaySettingsChanged);
    super.dispose();
  }

  /// 40 号计划 §6.5.7：来源可见性变化会改变清单里实际渲染的条目集合。
  /// 多选集合必须同步收缩，否则顶栏会显示「已选 N 项」而列表里看不到对应条目，
  /// 批量删除还会命中不可见条目；这里只清选择态，不删队列数据。
  void _onDisplaySettingsChanged() {
    if (!mounted) return;
    setState(() {
      final visibleKeys = _visibleQueueItems(
        ComicSourceSettings.fromSettings(appdata.settings),
      ).map(_itemKey).toSet();
      _selectedQueueKeys.removeWhere((key) => !visibleKeys.contains(key));
      if (_selectedQueueKeys.isEmpty) _selectingQueue = false;
    });
  }

  // ────────────────────────────────────────────────────────
  //  多选：待下载列表
  // ────────────────────────────────────────────────────────

  void _onQueueTap(AiResultItem item) {
    if (!_selectingQueue) return;
    final key = _itemKey(item);
    setState(() {
      if (_selectedQueueKeys.contains(key)) {
        _selectedQueueKeys.remove(key);
      } else {
        _selectedQueueKeys.add(key);
      }
      if (_selectedQueueKeys.isEmpty) _selectingQueue = false;
    });
  }

  void _onQueueLongPress(AiResultItem item) {
    if (_selectingTasks) return; // 同一时刻只允许一个列表多选
    setState(() {
      _selectingQueue = true;
      _selectedQueueKeys.add(_itemKey(item));
    });
  }

  void _exitQueueSelection() {
    setState(() {
      _selectingQueue = false;
      _selectedQueueKeys.clear();
    });
  }

  Future<void> _deleteSelectedQueueItems() async {
    final items = AiDownloadQueue.instance.items
        .where((e) => _selectedQueueKeys.contains(_itemKey(e)))
        .toList();
    await AiDownloadQueue.instance.removeAll(items);
    _exitQueueSelection();
  }

  // ────────────────────────────────────────────────────────
  //  多选：下载进度列表
  // ────────────────────────────────────────────────────────

  void _onTaskTap(OnlineDownloadTask task) {
    if (!_selectingTasks) return;
    setState(() {
      if (_selectedTaskIds.contains(task.id)) {
        _selectedTaskIds.remove(task.id);
      } else {
        _selectedTaskIds.add(task.id);
      }
      if (_selectedTaskIds.isEmpty) _selectingTasks = false;
    });
  }

  void _onTaskLongPress(OnlineDownloadTask task) {
    if (_selectingQueue) return; // 同一时刻只允许一个列表多选
    setState(() {
      _selectingTasks = true;
      _selectedTaskIds.add(task.id);
    });
  }

  void _exitTaskSelection() {
    setState(() {
      _selectingTasks = false;
      _selectedTaskIds.clear();
    });
  }

  void _cancelSelectedTasks() {
    OnlineDownloadManager.instance.cancelAll(_selectedTaskIds.toList());
    _exitTaskSelection();
  }

  void _removeSelectedTasks() {
    OnlineDownloadManager.instance.removeAll(_selectedTaskIds.toList());
    _exitTaskSelection();
  }

  // ────────────────────────────────────────────────────────
  //  下载逻辑（循环体已搬迁至 AiDownloadQueue，本页面只负责触发调用与展示）
  // ────────────────────────────────────────────────────────

  Future<void> _startDownload(AiResultItem item) async {
    final result = await (widget.startDownload?.call(item) ??
        AiDownloadQueue.instance.startDownloadWithReason(item));
    if (!mounted) return;
    if (result.ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已加入下载队列')),
      );
      return;
    }
    // 失败必须可见：队列层给出可展示原因（125 号计划 P1），避免「点了没反应」。
    final reason = result.error ?? '未知错误';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('下载失败：$reason')),
    );
  }

  Future<void> _startAll() async {
    final result = await (widget.startAll?.call() ??
        AiDownloadQueue.instance.startAll());
    if (!mounted) return;
    // 重入保护下 startAll 会返回 (0, 0)：既有一轮在跑就不重复弹提示。
    if (result.ok + result.failed == 0) return;
    final message = result.failed == 0
        ? '已开始 ${result.ok} 项下载'
        : '已开始 ${result.ok} 项，${result.failed} 项失败';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  // ────────────────────────────────────────────────────────
  //  Build
  // ────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    return Scaffold(
      body: CustomScrollView(
        slivers: [
          // ── AppBar ──
          _selectingQueue
              ? SliverAppBar(
                  pinned: true,
                  backgroundColor:
                      Theme.of(context).colorScheme.primaryContainer,
                  leading: IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: _exitQueueSelection,
                  ),
                  title: Text('已选 ${_selectedQueueKeys.length} 项'),
                  actions: [
                    IconButton(
                      icon: const Icon(Icons.delete_outline),
                      tooltip: '批量删除',
                      onPressed: _selectedQueueKeys.isEmpty
                          ? null
                          : _deleteSelectedQueueItems,
                    ),
                  ],
                )
              : _selectingTasks
                  ? SliverAppBar(
                      pinned: true,
                      backgroundColor:
                          Theme.of(context).colorScheme.primaryContainer,
                      leading: IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: _exitTaskSelection,
                      ),
                      title: Text('已选 ${_selectedTaskIds.length} 项'),
                      actions: [
                        IconButton(
                          icon: const Icon(Icons.cancel_outlined),
                          tooltip: '批量取消',
                          onPressed: _selectedTaskIds.isEmpty
                              ? null
                              : _cancelSelectedTasks,
                        ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: '批量删除',
                          onPressed: _selectedTaskIds.isEmpty
                              ? null
                              : _removeSelectedTasks,
                        ),
                      ],
                    )
                  : SliverAppBar(
                      pinned: true,
                      title: const Text('AI 下载清单'),
                      actions: [
                        ListenableBuilder(
                          listenable: AiDownloadQueue.instance,
                          builder: (context, _) {
                            final isEmpty = _visibleQueueItems(config).isEmpty;
                            return IconButton(
                              onPressed: isEmpty ? null : _startAll,
                              icon: const Icon(
                                  Icons.download_for_offline_outlined),
                              tooltip: '全部开始下载',
                            );
                          },
                        ),
                        ValueListenableBuilder<int>(
                          valueListenable:
                              OnlineDownloadManager.instance.version,
                          builder: (context, _, __) {
                            final tasks = OnlineDownloadManager.instance.tasks;
                            final hasActive = tasks.any((t) =>
                                !t.completed &&
                                !t.cancelled &&
                                t.error == null);
                            final hasRunning = tasks.any((t) =>
                                !t.completed &&
                                !t.cancelled &&
                                !t.paused &&
                                t.error == null);
                            final hasFinished =
                                tasks.any((t) => t.completed || t.cancelled);

                            return Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (hasActive)
                                  IconButton(
                                    icon: Icon(hasRunning
                                        ? Icons.pause_outlined
                                        : Icons.play_arrow_outlined),
                                    tooltip: hasRunning ? '全部暂停' : '全部继续',
                                    onPressed: hasRunning
                                        ? OnlineDownloadManager
                                            .instance.pauseAll
                                        : OnlineDownloadManager
                                            .instance.resumeAll,
                                  ),
                                if (hasFinished)
                                  IconButton(
                                    icon: const Icon(
                                        Icons.playlist_remove_outlined),
                                    tooltip: '清除已完成',
                                    onPressed: OnlineDownloadManager
                                        .instance.clearFinished,
                                  ),
                              ],
                            );
                          },
                        ),
                      ],
                    ),

          // ── 待下载 section 标题 ──
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text(
                '待下载',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ),

          // ── 待下载列表 ──
          ListenableBuilder(
            listenable: AiDownloadQueue.instance,
            builder: (context, _) {
              final items = _visibleQueueItems(config);
              if (items.isEmpty) {
                return const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Text(
                      '暂无可显示的下载',
                      style: TextStyle(color: Colors.grey),
                    ),
                  ),
                );
              }
              return SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final item = items[index];
                    final key = _itemKey(item);
                    final isLoading =
                        AiDownloadQueue.instance.downloading.contains(key);
                    final isSelected = _selectedQueueKeys.contains(key);
                    return GestureDetector(
                      onLongPress: () => _onQueueLongPress(item),
                      onTap: _selectingQueue ? () => _onQueueTap(item) : null,
                      child: Container(
                        color: isSelected
                            ? Theme.of(context)
                                .colorScheme
                                .primary
                                .withValues(alpha: 0.12)
                            : null,
                        child: ListTile(
                          leading: _selectingQueue
                              ? Icon(
                                  isSelected
                                      ? Icons.check_circle
                                      : Icons.radio_button_unchecked,
                                  color: isSelected
                                      ? Theme.of(context).colorScheme.primary
                                      : null,
                                )
                              : _coverImage(item),
                          title: Text(
                            item.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: _sourceBadge(context, item.source),
                          trailing: _selectingQueue
                              ? null
                              : (isLoading
                                  ? const SizedBox(
                                      width: 24,
                                      height: 24,
                                      child: CircularProgressIndicator.adaptive(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : ElevatedButton(
                                      onPressed: () => _startDownload(item),
                                      child: const Text('下载'),
                                    )),
                        ),
                      ),
                    );
                  },
                  childCount: items.length,
                ),
              );
            },
          ),

          // ── 下载进度 section 标题 ──
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
              child: Text(
                '下载进度',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ),

          // ── 下载进度列表 ──
          ValueListenableBuilder<int>(
            valueListenable: OnlineDownloadManager.instance.version,
            builder: (context, _, __) {
              final tasks = OnlineDownloadManager.instance.tasks;
              if (tasks.isEmpty) {
                return const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    child: Text(
                      '暂无下载任务',
                      style: TextStyle(color: Colors.grey),
                    ),
                  ),
                );
              }
              return SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    final task = tasks[index];
                    return _buildTaskTile(context, task);
                  },
                  childCount: tasks.length,
                ),
              );
            },
          ),

          const SliverToBoxAdapter(child: SizedBox(height: 32)),
        ],
      ),
    );
  }

  // ────────────────────────────────────────────────────────
  //  辅助 Widgets
  // ────────────────────────────────────────────────────────

  Widget _coverImage(AiResultItem item) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: AiResultCover(
          item: item,
          width: 40,
          height: 56,
          requestCategory: CoverOwnerKind.aiDownloadQueue),
    );
  }

  Widget _sourceBadge(BuildContext context, String source) {
    // 127 号计划：JS 自定源显示当前源名（如「绅士漫画」），内置源沿用原 key；
    // 避免把 `custom_js_<key>` 原样贴给用户。
    final label = aiResultSourceLabel(source);
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.primaryContainer,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            color: Theme.of(context).colorScheme.onPrimaryContainer,
          ),
        ),
      ),
    );
  }

  // ────────────────────────────────────────────────────────
  //  状态辅助
  // ────────────────────────────────────────────────────────

  String _formatSpeed(int bytesPerSec) {
    if (bytesPerSec >= 1024 * 1024) {
      return '${(bytesPerSec / 1024 / 1024).toStringAsFixed(1)} MB/s';
    } else if (bytesPerSec >= 1024) {
      return '${(bytesPerSec / 1024).toStringAsFixed(0)} KB/s';
    } else if (bytesPerSec > 0) {
      return '$bytesPerSec B/s';
    }
    return '';
  }

  String _taskProgressText(OnlineDownloadTask task) {
    if (task.error != null) return '出错：${task.error}';
    if (task.completed || task.cancelled) return '';
    if (task.paused) return '已暂停';
    final speed = _formatSpeed(task.currentSpeed);
    final pages = '已下载 ${task.currentPage}/${task.totalPages} 页';
    return speed.isEmpty ? pages : '$pages  $speed';
  }

  Widget _buildTaskTile(BuildContext context, OnlineDownloadTask task) {
    final colorScheme = Theme.of(context).colorScheme;
    final finished = task.completed || task.cancelled;
    final progressText = _taskProgressText(task);
    final isSelected = _selectedTaskIds.contains(task.id);

    return GestureDetector(
      onLongPress: () => _onTaskLongPress(task),
      onTap: _selectingTasks ? () => _onTaskTap(task) : null,
      child: Container(
        color: isSelected ? colorScheme.primary.withValues(alpha: 0.12) : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
          child: SizedBox(
            height: 114,
            child: Row(
              children: [
                // 封面（多选态显示选中态勾选图标覆盖）
                Stack(
                  children: [
                    Container(
                      width: 84,
                      height: 114,
                      decoration: BoxDecoration(
                        color: colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: AiResultCover(
                        item: AiResultItem(
                          id: task.taskId,
                          source: task.sourceKey,
                          title: task.taskTitle,
                          author: '',
                          coverUrl: task.taskCover,
                          tags: const [],
                          availability: const {},
                        ),
                        width: 84,
                        height: 114,
                        requestCategory: CoverOwnerKind.aiDownloadQueue,
                        headersBuilder: () => task.taskCoverHeaders,
                      ),
                    ),
                    if (_selectingTasks)
                      Positioned(
                        top: 4,
                        right: 4,
                        child: Icon(
                          isSelected
                              ? Icons.check_circle
                              : Icons.radio_button_unchecked,
                          size: 20,
                          color:
                              isSelected ? colorScheme.primary : Colors.white,
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 12),
                // 中间信息
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        task.taskTitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 14, fontWeight: FontWeight.w500),
                      ),
                      if (task.totalEps > 1 && !finished)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            '第 ${task.currentEp}/${task.totalEps} 章：${task.currentEpName}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 11, color: colorScheme.primary),
                          ),
                        ),
                      const Spacer(),
                      if (progressText.isNotEmpty)
                        Text(
                          progressText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: task.error != null
                                ? colorScheme.error
                                : colorScheme.onSurfaceVariant,
                          ),
                        ),
                      const SizedBox(height: 4),
                      // 066 A2：与下载管理器 A1 **同源同批**（同一份
                      // `OnlineDownloadTask.progress`、同一个表达式），避免同一份
                      // 数据出现两种视觉。只换控件，布局不动。
                      PkProgressBar(
                        value:
                            task.completed ? 1 : task.progress.clamp(0.0, 1.0),
                      ),
                    ],
                  ),
                ),
                // 右侧操作区（多选态隐藏，避免误触）
                if (!_selectingTasks)
                  SizedBox(
                    width: 44,
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (task.error != null)
                          IconButton(
                            icon: const Icon(Icons.refresh, color: Colors.red),
                            tooltip: '重试',
                            iconSize: 20,
                            padding: EdgeInsets.zero,
                            onPressed: () =>
                                OnlineDownloadManager.instance.retry(task.id),
                          )
                        else if (task.completed)
                          Icon(Icons.check_circle_outline,
                              size: 20, color: colorScheme.primary)
                        // 003：取消态与下载页保持同一语义——有可恢复进度的取消
                        // 给重试入口（retry() 能正确清 cancelled/paused/error），
                        // 无进度的取消才显示叉号。
                        else if (task.cancelled && task.hasRecoverableProgress)
                          IconButton(
                            icon: const Icon(Icons.refresh),
                            tooltip: '重试',
                            iconSize: 20,
                            padding: EdgeInsets.zero,
                            onPressed: () =>
                                OnlineDownloadManager.instance.retry(task.id),
                          )
                        else if (task.cancelled)
                          Icon(Icons.cancel_outlined,
                              size: 20, color: colorScheme.onSurfaceVariant)
                        else if (task.paused)
                          IconButton(
                            icon: const Icon(Icons.play_circle_outline),
                            tooltip: '继续',
                            iconSize: 20,
                            padding: EdgeInsets.zero,
                            onPressed: () => OnlineDownloadManager.instance
                                .resumeOne(task.id),
                          )
                        else ...[
                          IconButton(
                            icon: const Icon(Icons.pause_circle_outline),
                            tooltip: '暂停',
                            iconSize: 20,
                            padding: EdgeInsets.zero,
                            onPressed: () => OnlineDownloadManager.instance
                                .pauseOne(task.id),
                          ),
                          IconButton(
                            icon: const Icon(Icons.vertical_align_top),
                            tooltip: '置顶',
                            iconSize: 18,
                            padding: EdgeInsets.zero,
                            onPressed: () => OnlineDownloadManager.instance
                                .moveToFront(task.id),
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
