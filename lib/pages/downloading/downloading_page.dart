import 'dart:io';

import 'package:flutter/material.dart';

import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/progress_bar.dart';
import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/foundation/app.dart';
import '../online_common/online_comic_list_item.dart';
import 'package:picakeep/foundation/download_chapter_display.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/tools/download_notification_controller.dart';
import 'download_background_support.dart';

import 'downloading_logic.dart';

class DownloadingPage extends StatefulWidget {
  const DownloadingPage({super.key, this.manager});

  final OnlineDownloadManager? manager;

  @override
  State<DownloadingPage> createState() => _DownloadingPageState();
}

class _DownloadingPageState extends State<DownloadingPage> {
  late final DownloadingLogic _logic;
  final _selected = <String>{};
  bool _selectMode = false;

  OnlineDownloadManager get _manager => _logic.manager;

  @override
  void initState() {
    super.initState();
    _logic = DownloadingLogic(manager: widget.manager);
    _manager.version.addListener(_handleChanged);
  }

  @override
  void dispose() {
    _manager.version.removeListener(_handleChanged);
    super.dispose();
  }

  void _handleChanged() {
    if (mounted) setState(() {});
  }

  bool get _hasActiveDownloading => _logic.tasks.any(
        (t) => !t.completed && !t.cancelled && !t.paused && t.error == null,
      );

  bool get _hasTasks => _logic.tasks.isNotEmpty;

  void _toggleGlobalPause() {
    if (_hasActiveDownloading) {
      _manager.pauseAll();
    } else {
      _manager.resumeAll();
    }
  }

  void _enterSelectMode(String id) {
    setState(() {
      _selectMode = true;
      _selected.add(id);
    });
  }

  void _exitSelectMode() {
    setState(() {
      _selectMode = false;
      _selected.clear();
    });
  }

  void _toggleSelect(String id) {
    setState(() {
      if (_selected.contains(id)) {
        _selected.remove(id);
        if (_selected.isEmpty) _selectMode = false;
      } else {
        _selected.add(id);
      }
    });
  }

  void _selectAll() {
    setState(() {
      _selected.addAll(_logic.tasks.map((t) => t.id));
    });
  }

  List<OnlineDownloadTask> get _selectedTasks =>
      _logic.tasks.where((t) => _selected.contains(t.id)).toList();

  void _multiCancel() {
    final ids = _selectedTasks
        .where((t) => !t.completed && !t.cancelled)
        .map((t) => t.id)
        .toList();
    _manager.cancelAll(ids);
    _exitSelectMode();
  }

  void _multiRemove() {
    _manager.removeAll(_selected.toList());
    _exitSelectMode();
  }

  void _multiPause() {
    for (final t in _selectedTasks) {
      if (!t.paused && !t.completed && !t.cancelled && t.error == null) {
        _manager.pauseOne(t.id);
      }
    }
    _exitSelectMode();
  }

  void _multiResume() {
    for (final t in _selectedTasks) {
      if (t.paused) _manager.resumeOne(t.id);
    }
    _exitSelectMode();
  }

  @override
  Widget build(BuildContext context) {
    final tasks = _logic.tasks.toList(growable: false);
    final downloading = _hasActiveDownloading;

    return PopScope(
      canPop: !_selectMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _exitSelectMode();
      },
      child: Scaffold(
        appBar: _selectMode
            ? _buildSelectAppBar()
            : _buildNormalAppBar(downloading),
        body: tasks.isEmpty
            ? const Center(child: Text('暂无下载任务'))
            : CoverMotionPageHost(
                itemScopeKey: Object.hashAll(tasks.map((task) => task.id)),
                child: ListView.builder(
                  // 065：纵向间距完全由卡片的 `ComicSelectionFrame.margin`（竖 2+2）
                  // 提供；左右各 4 与 margin 4 相加 = 屏边 8，与已下载页/收藏夹一致。
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  itemCount: tasks.length,
                  itemBuilder: (context, index) {
                    final task = tasks[index];
                    final isSelected = _selected.contains(task.id);
                    // 065：外层 `GestureDetector` 已删除 —— `DownloadedComicTile`
                    // 内部的 `InkWell` 会赢过它（命中测试优先级），再包一层等于
                    // 埋一个"永远不触发"的回调。点击/长按直接接进卡片（见
                    // `_DownloadingTile` 的 `onSelect` / `onEnterSelectMode`）。
                    return _DownloadingTile(
                      task: task,
                      selectMode: _selectMode,
                      isSelected: isSelected,
                      onSelect: () => _toggleSelect(task.id),
                      onEnterSelectMode: () => _enterSelectMode(task.id),
                      onPauseResume: () => task.paused
                          ? _manager.resumeOne(task.id)
                          : _manager.pauseOne(task.id),
                      onMoveToFront: () => _manager.moveToFront(task.id),
                      onRetry: () => _manager.retry(task.id),
                    );
                  },
                ),
              ),
      ),
    );
  }

  AppBar _buildNormalAppBar(bool downloading) {
    return AppBar(
      title: const Text('下载管理器'),
      actions: [
        if (App.isAndroid)
          ValueListenableBuilder<String?>(
            valueListenable: DownloadNotificationController.instance.warning,
            builder: (_, warning, __) => IconButton(
              tooltip: warning ?? '后台下载与通知',
              icon: Icon(warning == null
                  ? Icons.notifications_outlined
                  : Icons.notification_important_outlined),
              onPressed: () => showDownloadBackgroundSupport(context),
            ),
          ),
        if (_hasTasks)
          IconButton(
            tooltip: downloading ? '暂停全部' : '继续全部',
            icon: Icon(
              downloading
                  ? Icons.pause_circle_outline
                  : Icons.play_circle_outline,
            ),
            onPressed: _toggleGlobalPause,
          ),
        if (_hasTasks && _logic.tasks.any((t) => t.completed || t.cancelled))
          IconButton(
            tooltip: '清除已完成/已取消',
            icon: const Icon(Icons.cleaning_services_outlined),
            onPressed: _manager.clearFinished,
          ),
      ],
    );
  }

  AppBar _buildSelectAppBar() {
    final count = _selected.length;
    final hasActive = _selectedTasks.any(
        (t) => !t.completed && !t.cancelled && !t.paused && t.error == null);
    final hasPaused = _selectedTasks.any((t) => t.paused);
    final hasStoppable =
        _selectedTasks.any((t) => !t.completed && !t.cancelled);

    return AppBar(
      backgroundColor: Theme.of(context).colorScheme.primaryContainer,
      leading: IconButton(
        icon: const Icon(Icons.close),
        onPressed: _exitSelectMode,
      ),
      title: Text('已选择 $count 个项目'),
      actions: [
        PopupMenuButton<String>(
          icon: const Icon(Icons.more_horiz),
          onSelected: (v) {
            switch (v) {
              case 'selectAll':
                _selectAll();
              case 'pause':
                _multiPause();
              case 'resume':
                _multiResume();
              case 'cancel':
                _multiCancel();
              case 'remove':
                _multiRemove();
            }
          },
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'selectAll', child: Text('全选')),
            if (hasActive)
              const PopupMenuItem(value: 'pause', child: Text('暂停所选')),
            if (hasPaused)
              const PopupMenuItem(value: 'resume', child: Text('继续所选')),
            if (hasStoppable)
              const PopupMenuItem(value: 'cancel', child: Text('取消所选')),
            const PopupMenuItem(value: 'remove', child: Text('从列表移除')),
          ],
        ),
      ],
    );
  }
}

class _DownloadingTile extends StatelessWidget {
  const _DownloadingTile({
    required this.task,
    required this.selectMode,
    required this.isSelected,
    required this.onSelect,
    required this.onEnterSelectMode,
    required this.onPauseResume,
    required this.onMoveToFront,
    required this.onRetry,
  });

  final OnlineDownloadTask task;
  final bool selectMode;
  final bool isSelected;

  /// 多选态下点击卡片的回调（页面传入 `_toggleSelect(task.id)`）。
  final VoidCallback onSelect;

  /// 非多选态长按进入多选（页面传入 `_enterSelectMode(task.id)`）。
  final VoidCallback onEnterSelectMode;

  final VoidCallback onPauseResume;
  final VoidCallback onMoveToFront;
  final VoidCallback onRetry;

  String _progressText() {
    if (task.error != null) return '出错：${task.error}';
    if (task.completed) return '';
    // 磁力任务借用 100 份虚拟进度（0-90 下载字节、91-99 解开、100 完成），
    // 不能按逐页下载的「第 x/y 页」展示，否则会出现「已下载 0/100」的误解。
    final magnet = task.downloadType == 3;
    // 003：有进度的取消任务下面挂着「重试」，进度文案要跟着露出来，
    // 否则一个带重试按钮的条目却什么进度都不写，用户不知道能恢复多少。
    if (task.cancelled) {
      if (!task.hasRecoverableProgress) return '';
      return magnet
          ? '已取消 · 已下载 ${_magnetPercent()}%'
          : '已取消 · 已下载 ${task.currentPage}/${task.totalPages}';
    }
    if (task.paused) {
      return magnet ? '已暂停 · 已下载 ${_magnetPercent()}%' : '已暂停';
    }
    if (task.waitingForNetwork) return '等待网络恢复';
    if (magnet) {
      final bytes = task.magnetTotalBytes > 0
          ? ' · ${_formatBytes(task.magnetReceivedBytes)}'
              '/${_formatBytes(task.magnetTotalBytes)}'
          : '';
      return '已下载 ${_magnetPercent()}%$bytes · '
          '${bytesPerSecToText(task.currentSpeed)}';
    }
    final pages = '已下载 ${task.currentPage}/${task.totalPages}';
    return '$pages · ${bytesPerSecToText(task.currentSpeed)}';
  }

  /// 磁力任务的百分比：totalPages 固定 100，currentPage 已是百分比刻度。
  int _magnetPercent() {
    final total = task.totalPages;
    if (total <= 0) return 0;
    return ((task.currentPage / total) * 100).clamp(0, 100).round();
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// 003：右侧操作区。
  ///
  /// 旧实现是一条互斥 if-else 链，首项条件 `finished = completed || cancelled`
  /// 把「已取消」和「已完成」当成同一件事：已取消的任务**永远**只会渲染成
  /// 圆圈叉号（`Icons.cancel_outlined`），重试分支不可达 —— 任务既下不动、
  /// 又只能清理，这就是用户报的「卡死」。
  ///
  /// 拆开之后有四种情形，语义各自独立：
  /// - `completed`：真终态，给对勾，不给操作；
  /// - `cancelled` 且 [OnlineDownloadTask.hasRecoverableProgress]：**给重试**。
  ///   `retry()` 本来就能正确清 `cancelled` / `paused` / `error`，缺的只是入口；
  /// - `cancelled` 且无进度：叉号。这类任务在写盘侧也被过滤掉（见
  ///   `OnlineDownloadManager._shouldPersist`），两处判定同源；
  /// - 其余：出错给重试，正常给「暂停/继续 + 置顶」。
  Widget _buildActionArea(ColorScheme colorScheme) {
    if (task.completed) {
      return Center(
        child: Icon(Icons.check_circle_outline, color: colorScheme.primary),
      );
    }
    if (task.cancelled) {
      if (!task.hasRecoverableProgress) {
        return Center(
          child:
              Icon(Icons.cancel_outlined, color: colorScheme.onSurfaceVariant),
        );
      }
      return Center(
        child: IconButton(
          tooltip: '重试',
          icon: const Icon(Icons.refresh),
          onPressed: onRetry,
        ),
      );
    }
    if (task.error != null) {
      return Center(
        child: IconButton(
          tooltip: '重试',
          icon: const Icon(Icons.refresh),
          onPressed: onRetry,
        ),
      );
    }
    return Column(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        // 左上：暂停/继续
        IconButton(
          tooltip: task.paused ? '继续' : '暂停',
          padding: EdgeInsets.zero,
          icon: Icon(
            task.paused
                ? Icons.play_circle_outline
                : Icons.pause_circle_outline,
            size: 22,
          ),
          onPressed: onPauseResume,
        ),
        // 右下：置顶
        IconButton(
          tooltip: '置顶',
          padding: EdgeInsets.zero,
          icon: const Icon(Icons.vertical_align_top, size: 22),
          onPressed: onMoveToFront,
        ),
      ],
    );
  }

  /// 章节/进度摘要行（详细档 `size` 槽位）。
  ///
  /// 与旧 114 卡里那段 `chapter.position == null ? '已选择 N 章' : '第 x/y 章：…'`
  /// 同源（都走 `downloadChapterPosition`），但**不再**用 `finished` 屏蔽：
  /// 已完成/已取消的任务同样需要"下到第几章"，否则卡片会只剩标题。
  ///
  /// ⚠️ 070 起调用方只在 `task.totalEps > 1` 时才进本函数（单章直接给空串），
  /// 所以开头那段 `totalEps <= 1 → '已下载 x/y'` 已是**死代码**。本轮刻意保留
  /// 逻辑面不动，但**不要**把它读成"单章也可以走这条"的许可：单章一旦再渲染
  /// 「已下载 x/y」，就会和进度区文案重复，正是 070 要修的那个 bug 回潮。
  /// 真正清理（删分支或改返回空串）请另开计划。
  String _chapterLine() {
    if (task.totalEps <= 1) {
      return '已下载 ${task.currentPage}/${task.totalPages}';
    }
    final chapter = downloadChapterPosition(
      currentEp: task.currentEp,
      totalEps: task.totalEps,
      chapterIndexes: task.chapterIndexes,
    );
    final position = chapter.position;
    if (position != null) {
      return '第 $position/${chapter.total} 章：${task.currentEpName}';
    }
    if (chapter.total > 0) {
      return '已选择 ${chapter.total} 章';
    }
    return '已下载 ${task.currentPage}/${task.totalPages}';
  }

  /// 065 §4.9 进度区：来源标 → 文案 → 4dp 胶囊条，自上而下。
  ///
  /// 070：来源标（`E-Hentai` 等）从卡片**底部行**上移到本区顶部，单独一行、
  /// 排在进度文案之上 —— 用户反馈"太小太靠下"的实质是位置，不是字号，
  /// 所以字号仍是 10（与 `comic_tile.dart` 的 `_ComicBadge` 一致），只换位置，
  /// 且**不得**再回到 `_buildFooter`。
  ///
  /// 072：对齐由左改**右**（用户看 070 预览后定档）。`Align` 在 `Column` 松跨轴
  /// 约束下会撑满整行宽度，所以 `centerRight` 的右边界就是本 footer 的可用右边界
  /// —— 即进度条右端，**不是**卡片右沿：卡内还有 `fromLTRB(16, 8, 24, 8)` 的右
  /// padding 24 与非多选态操作区 50，`cardRect.right - 8` 这个算式不成立（072 原
  /// 计划里的常量是预估，实测以 `barRect.right` 为准）。
  ///
  /// 条本身的一切视觉（4dp、`radius = height/2`、`primary` / `#E7E0EC`、指数平滑、
  /// 收尾 100%、内部局部刷新）都由 [PkProgressBar] 保证，页面里**不得**内联
  /// 私有实现 —— 066 的 A1 正是为此把这处 `LinearProgressIndicator` 收拢过去。
  Widget _buildProgressArea(ColorScheme colorScheme, String progressText) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 072：来源标右对齐（对齐容器撑满本 footer 宽度）。
        Align(
          alignment: Alignment.centerRight,
          child: _SourceBadge(
            key: ValueKey('download-source-badge-${task.id}'),
            text: downloadSourceBadgeText(task.sourceKey),
          ),
        ),
        const SizedBox(height: 4),
        if (progressText.isNotEmpty) ...[
          Text(
            progressText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10,
              color: task.error != null
                  ? colorScheme.error
                  : colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
        ],
        PkProgressBar(
          // key 必须挂在组件根的 `SizedBox` 上（而不是内部 `CustomPaint`）：
          // 测试用 `getRect` 量几何，挂进 painter 会量到 0 尺寸且不提示原因。
          key: ValueKey('download-progress-${task.id}'),
          value: task.completed ? 1 : task.progress.clamp(0.0, 1.0),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final progressText = _progressText();

    // 065：卡面整卡复用「已下载页」的详细档 `DownloadedComicTile`（标题 / 作者 /
    // 标签 / 来源角标 / 章节行），只额外接一条进度区 footer。旧的
    // 「84 贴边封面 + 贴底裸进度条 + `Positioned.fill` 选中层」整体删除。
    //
    // 070：卡片高度从 188 收到 **160**，与已下载页同高（网格 item 164 = 卡片
    // 160 + 上下 margin 2+2）。188 是 065 为"底部多一行来源标+章节行"付的账，
    // 070 把来源标搬进进度区顶部、单章去掉重复行之后这段高度不再需要，留着只会
    // 让管理器比已下载页明显高一截。
    //
    // ⚠️ `SizedBox(height: 160)` 与 `crossAxisAlignment: stretch` **必须同时**
    // 存在：`ListView` 给的是无界主轴约束，详细档 `LayoutBuilder` 会把
    // `maxHeight - 16` 算成 ∞（`coverWidth` 随之 ∞）并直接抛错（R17）。
    return ComicSelectionFrame(
      selected: isSelected,
      radius: kComicSelectionFrameRadius,
      // `frameKey` 挂内层 `DecoratedBox`（不含 margin），Rect 与
      // `download-card-*` 的 `ClipRRect` 恒等；**常驻**，未选中时只把颜色置透明
      // —— 不要用它判断"是否选中"（R13）。
      frameKey: ValueKey('download-selection-${task.id}'),
      child: ClipRRect(
        key: ValueKey('download-card-${task.id}'),
        borderRadius:
            const BorderRadius.all(Radius.circular(kComicSelectionFrameRadius)),
        child: SizedBox(
          height: 160,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: DownloadedComicTile(
                  name: task.taskTitle,
                  // `OnlineDownloadTask` 没有 author/tags getter：**不伪造**，
                  // 空串/空列表时详细档不渲染这两行（R21）。
                  author: '',
                  tag: const <String>[],
                  // 070：来源标已移进进度区顶部（`_buildProgressArea`），底部
                  // 行不再画它 —— 传 null 让 `_buildFooter` 右侧为空。
                  type: null,
                  // 070：单章（`totalEps <= 1`，含 0）底部那行「已下载 x/y」与
                  // 进度文案完全重复，直接传空串让它整行消失；多章保留
                  // 「第 x/y 章：…」。
                  size: task.totalEps > 1 ? _chapterLine() : '',
                  // 每卡查询成本（R18）：`isFavoriteOverride: false` 跳过
                  // `allFoldersStream` + 8 次 `isComicFavorited`；
                  // 不 override `comicID`（基类恒 null）跳过
                  // `HistoryManager().findSync`。两者缺一，30+ 任务列表会周期性卡顿。
                  isFavoriteOverride: false,
                  readingHistoryOverride: null,
                  coverKey: ValueKey('download-cover-${task.id}'),
                  // `settings[44]` 选简略档时也不能丢标题/进度区。
                  forceDetailedMode: true,
                  // 在线封面：必须带该源的请求头（Pixiv / Komiic 校验 Referer），
                  // 裸加载只剩破图。本地路径填空 `File('')` 让 provider 生效。
                  imagePath: File(''),
                  imageProvider: onlineCoverProvider(
                    url: task.taskCover,
                    headers: task.taskCoverHeaders,
                    identity: task.coverIdentity,
                    requestCategory: CoverOwnerKind.downloadQueue,
                  ),
                  // 与 `_DownloadedPageComicTile` 保持一致的解码目标与标签行数。
                  optimizeCoverDecode: true,
                  maxTagRows: 2,
                  // 手势（R15）：外层 `GestureDetector` 已删除，回调全部接进卡片。
                  // 非多选态点击不动作（与现状 `onTap: null` 等价），长按进多选；
                  // 多选态点击切项、长按空实现（与现状一致）。
                  onTap: selectMode ? onSelect : () {},
                  onLongTap: selectMode ? () {} : onEnterSelectMode,
                  onSecondaryTap: (_) {},
                  footer: _buildProgressArea(colorScheme, progressText),
                ),
              ),
              // 多选态隐藏操作区：`Expanded` 因此变宽 50，但封面宽由高度决定
              // （`height * 0.68`），卡片外框 Rect 不变（R14）。
              if (!selectMode)
                SizedBox(
                  width: 50,
                  child: _buildActionArea(colorScheme),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 下载任务的 `sourceKey` → `DownloadType`（只用于卡片角标文案）。
///
/// `OnlineDownloadTask` 只有 `sourceKey` 字符串（含首字母大写的 `'Komiic'`），
/// 而角标用的 `downloadTypeDisplayName` 吃的是枚举；这里做唯一一处映射，
/// 认不出的源（含声明式自定义源）一律回落到 `other`（显示"其它"）。
DownloadType _downloadTypeForSourceKey(String sourceKey) {
  switch (sourceKey) {
    case 'jm':
      return DownloadType.jm;
    case 'picacg':
      return DownloadType.picacg;
    case 'ehentai':
      return DownloadType.ehentai;
    case 'nhentai':
      return DownloadType.nhentai;
    case 'pixiv':
      return DownloadType.pixiv;
    case 'Komiic':
      return DownloadType.komiic;
    default:
      return DownloadType.other;
  }
}

/// 下载管理器卡片来源标的文案（124.24）。
///
/// 旧实现是 `downloadTypeDisplayName(_downloadTypeForSourceKey(sourceKey))`：
/// 只认内置小写 key，JS 自定源（`custom_js_wnacg` 等）一律回落 `other` → 显示
/// 「其它」（用户 12-27 真机：下载管理器里正在下的绅士漫画条目显示成「其它」）。
/// 这里补上：不是内置 key 时用 `ComicSource.find(key)?.name`（→「绅士漫画」）；
/// 找不到源才回落「其它」。内置 key 的文案保持原样（哔咔 / 禁漫 / NHentai …）。
String downloadSourceBadgeText(String sourceKey) {
  final key = sourceKey.trim();
  final type = _downloadTypeForSourceKey(key);
  if (type != DownloadType.other) return downloadTypeDisplayName(type);
  try {
    final name = ComicSource.find(key)?.name.trim() ?? '';
    if (name.isNotEmpty) return name;
  } catch (_) {}
  return downloadTypeDisplayName(DownloadType.other);
}

/// 管理器卡片上的来源标（`E-Hentai` / `哔咔` / `禁漫` …）。
///
/// 070：从卡片底部行搬到进度区顶部，**单独一行**。视觉刻意与
/// `comic_tile.dart` 的私有 `_ComicBadge` 保持一致（10pt、`5/1/5/2` padding、
/// `tertiaryContainer` 底、圆角 8）—— 用户要的是"往上挪"，不是"放大"。
///
/// 072：对齐由左改右，由调用方包一层 `Align(centerRight)` 实现；本组件仍是
/// "内容自适应宽度的小胶囊"，**不得**加 `width: double.infinity` 之类 —— 那会把
/// 胶囊拉成整行，视觉上等于一条横条。
///
/// 不复用 `_ComicBadge` 的原因：它是 `comic_tile.dart` 的私有实现，且契约上
/// 属于"卡片底部角标"；本标已独立成进度区的一部分，放开可见性会诱导其它页面
/// 回到底部布局。
class _SourceBadge extends StatelessWidget {
  const _SourceBadge({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(5, 1, 5, 2),
      decoration: BoxDecoration(
        color: colorScheme.tertiaryContainer,
        borderRadius: const BorderRadius.all(Radius.circular(8)),
      ),
      child: Text(
        text,
        style: TextStyle(fontSize: 10, color: colorScheme.onTertiaryContainer),
      ),
    );
  }
}
