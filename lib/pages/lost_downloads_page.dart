/// 084 · 工具页「已丢失的漫画」页面。
///
/// ## 这一页只做三件事
///
/// 1. 把 `download.db` 里「有记录、磁盘上页图已没」的漫画列出来；
/// 2. 卡片视觉与已下载页一致（`DownloadedComicTile` + `ComicSelectionFrame`）；
/// 3. 把选中项 / 全部项按 `AiDownloadQueue.instance.startDownload` 串行入队。
///
/// ## 几个不能改的细节（085）
///
/// - **`imagePath` 必须同时传 `File('')`**：只传 `imageProvider` 而把
///   `imagePath` 留空之外的东西，会让本地封面分支走 `_RecoverableLocalComicCover`
///   的 5 秒失败重试（`comic_tile.dart:411-417`、`:512-519`）。
/// - **`isFavoriteOverride: false`**：不传它时每张卡各自一个
///   `StreamBuilder`（`comic_tile.dart:174-180`），141 本 = 141 个订阅。
/// - **多选按已下载页事实**：长按进入并选中；点按切换、计数归零才退出；
///   「全选」在更多菜单里；标题是「已选择 N 个项目」；退出靠 AppBar 关闭。
/// - **下载全部不能只放多选底栏**（085 A5-8）：底栏常驻「下载全部」。
/// - **停止只取消本页入队的任务**：`cancelAll(ids)` 而不是全局 `pauseAll()`，
///   避免把用户其它下载一起暂停。
/// - **成功入队后先从本地列表移除**（085 A5-14）：避免刚入队的条目在扫描里
///   原样列回来；**等本批任务全部结束（完成/失败/取消）后再重扫一次**，
///   补回成功的会消失、失败的会重新列出。监听的是
///   `OnlineDownloadManager.instance.version`（完成态回调），不是轮询。
///   用户点「停止」的那一批不自动重扫（取消后磁盘本来就没有新文件）。
library;

import 'dart:async';
import 'dart:io';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'online_common/online_comic_list_item.dart';

import 'package:flutter/material.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/ai/ai_sources.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/favorite_source_id.dart';
import 'package:picakeep/foundation/lost_downloads.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/tools/translations.dart';

class LostDownloadsPage extends StatefulWidget {
  const LostDownloadsPage({
    super.key,
    this.entriesOverride,
    this.scanOverride,
    this.disableIsolateForTesting = false,
  });

  /// 测试注入口：直接给结果，跳过 db + 磁盘扫描（085 A5-17）。
  ///
  /// 传空列表会渲染空态；传 null 才走真实扫描。
  final List<LostDownloadEntry>? entriesOverride;

  /// 测试注入口：替换扫描流（用于验证进度/错误/未知态）。
  final Stream<LostDownloadEntry> Function()? scanOverride;

  /// 测试注入口：不在扫描里开 isolate（纯 Dart 测试更快、更可控）。
  final bool disableIsolateForTesting;

  @override
  State<LostDownloadsPage> createState() => _LostDownloadsPageState();
}

class _LostDownloadsPageState extends State<LostDownloadsPage> {
  final List<LostDownloadEntry> _entries = <LostDownloadEntry>[];
  final List<bool> _selected = <bool>[];
  final List<LostDownloadEntry> _failedEntries = <LostDownloadEntry>[];
  final Map<String, ImageProvider<Object>?> _coverProviders =
      <String, ImageProvider<Object>?>{};
  final List<String> _sessionTaskIds = <String>[];
  Map<String, History> _readingHistoryById = const <String, History>{};
  bool _readingHistoryResolved = false;

  StreamSubscription<LostDownloadEntry>? _scanSubscription;
  VoidCallback? _downloadCompletionListener;
  int _scanGeneration = 0;
  int _scanned = 0;
  int _scanTotal = 0;
  int _unknownCount = 0;
  bool _scanning = false;
  String? _scanError;
  bool _disposed = false;

  bool _selecting = false;
  int _selectedNum = 0;

  bool _downloading = false;
  bool _stopRequested = false;
  int _downloadDone = 0;
  int _downloadTarget = 0;

  @override
  void initState() {
    super.initState();
    // post-frame 启动：扫描是重活，不能在首帧前跑（085 A5-4）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_startScan());
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _scanGeneration++;
    _detachDownloadCompletionListener();
    unawaited(_scanSubscription?.cancel());
    super.dispose();
  }

  Future<void> _startScan() async {
    final generation = ++_scanGeneration;
    await _scanSubscription?.cancel();
    if (!mounted) {
      return;
    }
    setState(() {
      _entries.clear();
      _selected.clear();
      _selecting = false;
      _selectedNum = 0;
      _scanned = 0;
      _scanTotal = 0;
      _unknownCount = 0;
      _scanError = null;
      _scanning = true;
      _failedEntries.clear();
      _coverProviders.clear();
      _readingHistoryById = const <String, History>{};
      _readingHistoryResolved = false;
    });

    final override = widget.entriesOverride;
    if (override != null) {
      await _loadReadingHistory(override, generation);
      if (!mounted || generation != _scanGeneration) return;
      _applyOverrideEntries(override);
      return;
    }

    final Stream<LostDownloadEntry> stream;
    try {
      stream = widget.scanOverride?.call() ?? _defaultScanStream(generation);
    } catch (error) {
      _finishScanWithError(error, generation);
      return;
    }

    _scanSubscription = stream.listen(
      (entry) {
        if (generation != _scanGeneration || !mounted) {
          return;
        }
        _onScanEntry(entry);
      },
      onError: (Object error) => _finishScanWithError(error, generation),
      onDone: () {
        if (generation != _scanGeneration || !mounted) {
          return;
        }
        setState(() => _scanning = false);
      },
      cancelOnError: false,
    );
  }

  Stream<LostDownloadEntry> _defaultScanStream(int generation) async* {
    final candidates = await collectLostDownloadCandidates();
    if (!mounted || generation != _scanGeneration) {
      return;
    }
    await _loadReadingHistoryForItems(
      candidates.map((candidate) => candidate.item),
      generation,
    );
    if (!mounted || generation != _scanGeneration) {
      return;
    }
    setState(() => _scanTotal = candidates.length);
    yield* scanLostDownloadCandidates(
      candidates: candidates,
      usePrivilegedListing: shouldUsePrivilegedLostDownloadsListing(),
      useIsolate: !widget.disableIsolateForTesting,
      shouldStop: () => _disposed || generation != _scanGeneration,
    );
  }

  Future<void> _loadReadingHistory(
      Iterable<LostDownloadEntry> entries, int generation) async {
    await _loadReadingHistoryForItems(
      entries.map((entry) => entry.item),
      generation,
    );
  }

  Future<void> _loadReadingHistoryForItems(
      Iterable<DownloadedItem> items, int generation) async {
    if (appdata.settings[73] != '1') {
      if (mounted && generation == _scanGeneration) {
        setState(() => _readingHistoryResolved = true);
      }
      return;
    }
    final ids = items
        .map((item) => item.id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    final result = <String, History>{};
    if (ids.isNotEmpty) {
      final manager = HistoryManager();
      if (!manager.isInitialized) {
        await manager.init();
      }
      result.addAll(manager.findManySync(ids));
    }
    if (!mounted || generation != _scanGeneration) return;
    setState(() {
      _readingHistoryById = result;
      _readingHistoryResolved = true;
    });
  }

  void _applyOverrideEntries(List<LostDownloadEntry> override) {
    final lost =
        override.where((entry) => entry.isLost).toList(growable: false);
    setState(() {
      _entries
        ..clear()
        ..addAll(lost);
      _selected
        ..clear()
        ..addAll(List<bool>.filled(lost.length, false));
      _unknownCount = override
          .where((entry) => entry.kind == LostDownloadKind.unknown)
          .length;
      _scanned = override.length;
      _scanTotal = override.length;
      _scanning = false;
    });
  }

  void _onScanEntry(LostDownloadEntry entry) {
    setState(() {
      _scanned++;
      if (entry.kind == LostDownloadKind.unknown) {
        _unknownCount++;
      } else if (entry.isLost) {
        _entries.add(entry);
        _selected.add(false);
      }
    });
  }

  void _finishScanWithError(Object error, int generation) {
    if (generation != _scanGeneration || !mounted) {
      return;
    }
    setState(() {
      _scanning = false;
      _scanError = '$error';
    });
  }

  // ──────────────────────────────────────────────────────────────
  //  封面
  // ──────────────────────────────────────────────────────────────

  String _coverKey(LostDownloadEntry entry) =>
      '${entry.id}::${entry.absoluteDirectory}';

  ImageProvider<Object>? _coverProviderFor(LostDownloadEntry entry) {
    final key = _coverKey(entry);
    if (_coverProviders.containsKey(key)) {
      return _coverProviders[key];
    }
    final remote = lostDownloadRemoteCoverFor(entry.item);
    // 只在卡片真正取图时解析，扫描不预取整页，也不在 build 探测磁盘。
    final provider = widget.entriesOverride == null
        ? StreamImageProvider.withProgress(
            () async =>
                loadWorkCoverProvider(await resolveLostDownloadCover(entry)),
            'local_cover::lost::$key::${App.localDataVersion.value}')
        : remote == null
            ? null
            : onlineCoverProvider(
                url: remote.url,
                headers: remote.headers ?? const {},
                identity: downloadedCoverIdentity(entry.item));
    _coverProviders[key] = provider;
    return provider;
  }

  // ──────────────────────────────────────────────────────────────
  //  多选
  // ──────────────────────────────────────────────────────────────

  void _handleTap(int index) {
    if (_selecting) {
      setState(() {
        _selected[index] = !_selected[index];
        _selected[index] ? _selectedNum++ : _selectedNum--;
        if (_selectedNum <= 0) {
          _selectedNum = 0;
          _selecting = false;
        }
      });
      return;
    }
    // 文件已丢，不能进阅读器：直接弹「重新下载」确认（文案不复用
    // 「已有本地文件，是否删除后重新下载？」——丢失项没有本地文件）。
    unawaited(_confirmAndDownload(<LostDownloadEntry>[_entries[index]]));
  }

  void _handleLongPress(int index) {
    if (_selecting) {
      return;
    }
    setState(() {
      _selected[index] = true;
      _selectedNum++;
      _selecting = true;
    });
  }

  void _exitSelection() {
    setState(() {
      _selecting = false;
      _selectedNum = 0;
      for (var i = 0; i < _selected.length; i++) {
        _selected[i] = false;
      }
    });
  }

  void _selectAll() {
    setState(() {
      for (var i = 0; i < _selected.length; i++) {
        _selected[i] = true;
      }
      _selectedNum = _entries.length;
      _selecting = _entries.isNotEmpty;
    });
  }

  List<LostDownloadEntry> get _selectedEntries {
    final result = <LostDownloadEntry>[];
    for (var i = 0; i < _entries.length && i < _selected.length; i++) {
      if (_selected[i]) {
        result.add(_entries[i]);
      }
    }
    return result;
  }

  // ──────────────────────────────────────────────────────────────
  //  下载
  // ──────────────────────────────────────────────────────────────

  AiResultItem? _aiItemFor(LostDownloadEntry entry) {
    final item = entry.item;
    switch (item.type) {
      case DownloadType.jm:
        if (extractJmNumericId(item.id) == null) {
          return null;
        }
        return AiResultItem(
          id: item.id,
          title: item.name,
          author: resolveDownloadedAuthors(item).join(', '),
          coverUrl: lostDownloadRemoteCoverFor(item)?.url ?? '',
          source: aiSourceJm,
          tags: item.tags,
          availability: const <String, dynamic>{},
        );
      case DownloadType.nhentai:
        if (extractNhentaiNumericId(item.id) == null) {
          return null;
        }
        return AiResultItem(
          id: item.id,
          title: item.name,
          author: resolveDownloadedAuthors(item).join(', '),
          coverUrl: lostDownloadRemoteCoverFor(item)?.url ?? '',
          source: aiSourceNhentai,
          tags: item.tags,
          availability: const <String, dynamic>{},
        );
      case DownloadType.ehentai:
        final link = item is DownloadedGallery
            ? normalizeEhGalleryLink(item.link)
            : null;
        if (link == null) {
          return null;
        }
        return AiResultItem(
          id: link,
          title: item.name,
          author: resolveDownloadedAuthors(item).join(', '),
          coverUrl: lostDownloadRemoteCoverFor(item)?.url ?? '',
          source: aiSourceEhentai,
          tags: item.tags,
          availability: const <String, dynamic>{},
        );
      case DownloadType.picacg:
        if (item.id.trim().isEmpty) {
          return null;
        }
        return AiResultItem(
          id: item.id,
          title: item.name,
          author: resolveDownloadedAuthors(item).join(', '),
          coverUrl: lostDownloadRemoteCoverFor(item)?.url ?? '',
          source: aiSourcePicacg,
          tags: item.tags,
          availability: const <String, dynamic>{},
        );
      case DownloadType.hitomi:
      case DownloadType.htmanga:
      case DownloadType.copyManga:
      case DownloadType.komiic:
      case DownloadType.other:
      case DownloadType.favorite:
      case DownloadType.pixiv:
        return null;
    }
  }

  Future<void> _confirmAndDownload(List<LostDownloadEntry> source) async {
    if (_downloading || source.isEmpty) {
      return;
    }
    final targets = <(LostDownloadEntry, AiResultItem)>[];
    var skipped = 0;
    for (final entry in source) {
      final item = _aiItemFor(entry);
      if (item == null) {
        skipped++;
        continue;
      }
      targets.add((entry, item));
    }
    if (targets.isEmpty) {
      // hitomi / htmanga / komiic / pixiv / copyManga 是**已知**来源，只是
      // `AiDownloadQueue` 没接入；不能写成「来源无法识别」让用户以为记录坏了。
      _showMessage('这 ${source.length} 本：该来源暂不支持自动补下');
      return;
    }
    final totalMb = targets.fold<double>(
      0,
      (sum, target) => sum + target.$1.sizeMb,
    );
    final coverOnly = targets
        .where((target) => target.$1.kind == LostDownloadKind.coverOnly)
        .length;
    final buffer = StringBuffer(
      '将按顺序补下 ${targets.length} 本，约 ${_formatSize(totalMb)}。'
      '开始后可以随时停止。',
    );
    if (coverOnly > 0) {
      buffer.write('\n其中 $coverOnly 本只剩封面。');
    }
    if (skipped > 0) {
      buffer.write('\n其中 $skipped 本该来源暂不支持自动补下，将被跳过。');
    }
    final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(source.length == 1
                ? '重新下载「@title」？'
                    .tlParams(<String, String>{'title': source.first.title})
                : '补下丢失的漫画'.tl),
            content: Text(buffer.toString()),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: Text('取消'.tl),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text('开始下载'.tl),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed || !mounted) {
      return;
    }
    await _runDownloadBatch(targets);
  }

  Future<void> _runDownloadBatch(
    List<(LostDownloadEntry, AiResultItem)> targets,
  ) async {
    _sessionTaskIds.clear();
    _detachDownloadCompletionListener();
    setState(() {
      _downloading = true;
      _stopRequested = false;
      _downloadDone = 0;
      _downloadTarget = targets.length;
      _failedEntries.clear();
    });

    var enqueued = 0;
    final failed = <LostDownloadEntry>[];
    try {
      for (var i = 0; i < targets.length; i++) {
        if (!mounted || _stopRequested) {
          break;
        }
        setState(() => _downloadDone = i);
        final target = targets[i];
        final before = _currentTaskIds();
        var ok = false;
        try {
          ok = await AiDownloadQueue.instance.startDownload(target.$2);
        } catch (_) {
          ok = false;
        }
        if (ok) {
          // 记下本批真正入队的 task id：停止时只取消这些，不碰用户其它下载。
          _recordSessionTasksFor(target.$2, before);
        }
        if (!mounted) {
          return;
        }
        if (ok) {
          enqueued++;
          setState(() {
            _removeEntry(target.$1);
            _downloadDone = i + 1;
          });
        } else {
          failed.add(target.$1);
        }
      }
    } finally {
      if (_stopRequested && _sessionTaskIds.isNotEmpty) {
        OnlineDownloadManager.instance
            .cancelAll(List<String>.from(_sessionTaskIds));
      }
      if (mounted) {
        setState(() {
          _downloading = false;
          _failedEntries
            ..clear()
            ..addAll(failed);
        });
      }
    }

    if (!mounted) {
      return;
    }
    if (_stopRequested) {
      _showMessage('已停止：本次入队 $enqueued 本');
      return;
    }
    // 全部结束（完成/失败/取消）后再重扫一次（085 A5-14）。入队成功后立刻
    // 重扫会把刚入队、还没落盘的条目原样列回来，所以只在这里挂完成态监听。
    _watchDownloadCompletion();
    if (enqueued == 0) {
      _showMessage('没有条目进入下载队列（可重试）');
    } else if (failed.isEmpty) {
      _showMessage('已加入下载队列 $enqueued 本，补下完成后会自动刷新列表');
    } else {
      _showMessage('已入队 $enqueued 本，失败 ${failed.length} 本（可重试）');
    }
  }

  /// 记下本批入队的任务 id。
  ///
  /// 两类来源都要记：
  /// 1. 入队前后 task id 的差集（常规新增任务）；
  /// 2. 由目标 item 反推的 task id —— 章节任务命中同 id 旧任务时会**合并到
  ///    旧任务**而不是新建（`online_download_manager.dart:1188-1224`），此时
  ///    差集为空；不补记的话 `cancelAll` 停不掉这个任务（P3-5）。
  void _recordSessionTasksFor(AiResultItem item, Set<String> before) {
    for (final id in _currentTaskIds().difference(before)) {
      _addSessionTaskId(id);
    }
    final expected = lostDownloadTaskIdForAiItem(item);
    if (expected == null) {
      return;
    }
    final taskExists = OnlineDownloadManager.instance.tasks
        .any((task) => task.id == expected || task.taskId == expected);
    if (taskExists) {
      _addSessionTaskId(expected);
    }
  }

  void _addSessionTaskId(String id) {
    if (!_sessionTaskIds.contains(id)) {
      _sessionTaskIds.add(id);
    }
  }

  Set<String> _currentTaskIds() {
    try {
      return OnlineDownloadManager.instance.tasks
          .map((task) => task.id)
          .toSet();
    } catch (_) {
      return const <String>{};
    }
  }

  /// 监听 `OnlineDownloadManager.version`，本批任务全部结束后只重扫一次。
  ///
  /// 完成 / 失败 / 取消都算「结束」；管理器里已经不存在的 task 视为已结束
  /// （`clearFinished()` / 队列清理）。
  void _watchDownloadCompletion() {
    _detachDownloadCompletionListener();
    if (_sessionTaskIds.isEmpty) {
      return;
    }
    final watched = List<String>.from(_sessionTaskIds);
    void listener() {
      if (!mounted) {
        _detachDownloadCompletionListener();
        return;
      }
      final tasks = <({String id, bool finished})>[
        for (final task in OnlineDownloadManager.instance.tasks)
          (
            id: task.id,
            finished: task.completed || task.cancelled || task.error != null,
          ),
      ];
      if (!areLostDownloadTasksFinished(watched, tasks)) {
        return;
      }
      _detachDownloadCompletionListener();
      _showMessage('补下任务已结束，正在重新扫描');
      unawaited(_startScan());
    }

    _downloadCompletionListener = listener;
    OnlineDownloadManager.instance.version.addListener(listener);
    // 可能入队时就已经结束（例如瞬间失败 / 目标已存在），先主动判一次。
    listener();
  }

  void _detachDownloadCompletionListener() {
    final listener = _downloadCompletionListener;
    if (listener == null) {
      return;
    }
    _downloadCompletionListener = null;
    OnlineDownloadManager.instance.version.removeListener(listener);
  }

  void _stopDownload() {
    _stopRequested = true;
    if (_sessionTaskIds.isNotEmpty) {
      OnlineDownloadManager.instance
          .cancelAll(List<String>.from(_sessionTaskIds));
    }
    setState(() {});
  }

  void _removeEntry(LostDownloadEntry entry) {
    final remaining = removeLostDownloadEntry(
      entries: _entries,
      selected: _selected,
      entry: entry,
    );
    if (remaining == null) {
      return;
    }
    _selectedNum = remaining;
    if (_selectedNum <= 0) {
      _selectedNum = 0;
      _selecting = false;
    }
  }

  void _showMessage(String message) {
    if (!mounted) {
      return;
    }
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(content: Text(message)));
  }

  // ──────────────────────────────────────────────────────────────
  //  UI
  // ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: _selecting
            ? Text('已选择 @num 个项目'.tlParams(
                <String, String>{'num': '$_selectedNum'},
              ))
            : Text('已丢失的漫画'.tl),
        leading: _selecting
            ? IconButton(
                tooltip: '退出多选'.tl,
                onPressed: _exitSelection,
                icon: const Icon(Icons.close),
              )
            : null,
        actions: [
          if (_selecting)
            PopupMenuButton<int>(
              tooltip: '更多'.tl,
              icon: const Icon(Icons.more_horiz),
              onSelected: (value) {
                if (value == 0) {
                  _selectAll();
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem<int>(
                  value: 0,
                  height: kMinInteractiveDimension,
                  child: Text('全选'.tl),
                ),
              ],
            )
          else
            IconButton(
              tooltip: '重新扫描'.tl,
              onPressed: _scanning || _downloading ? null : _startScan,
              icon: const Icon(Icons.refresh),
            ),
        ],
      ),
      body: Column(
        children: [
          if (_scanning) _buildScanProgress(theme),
          if (_scanError != null) _buildScanError(theme),
          if (_unknownCount > 0) _buildUnknownBanner(theme),
          if (_failedEntries.isNotEmpty) _buildFailureBanner(theme),
          Expanded(child: _buildBody(theme)),
        ],
      ),
      bottomNavigationBar: _buildBottomBar(theme),
    );
  }

  Widget _buildScanProgress(ThemeData theme) {
    final text = _scanTotal <= 0
        ? '正在读取下载记录…'.tl
        : '正在扫描 @done/@total'.tlParams(
            <String, String>{'done': '$_scanned', 'total': '$_scanTotal'},
          );
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinearProgressIndicator(
            value: _scanTotal <= 0 ? null : _scanned / _scanTotal,
          ),
          const SizedBox(height: 6),
          Text(text, style: theme.textTheme.bodySmall),
        ],
      ),
    );
  }

  Widget _buildScanError(ThemeData theme) {
    return Container(
      width: double.infinity,
      color: theme.colorScheme.errorContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          const Icon(Icons.error_outline, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '扫描失败：$_scanError',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall,
            ),
          ),
          TextButton(onPressed: _startScan, child: Text('重试'.tl)),
        ],
      ),
    );
  }

  Widget _buildUnknownBanner(ThemeData theme) {
    return Container(
      width: double.infinity,
      color: theme.colorScheme.surfaceContainerHighest,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          const Icon(Icons.help_outline, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '@count 项无法判定（目录读取失败），未计入列表'.tlParams(
                <String, String>{'count': '$_unknownCount'},
              ),
              style: theme.textTheme.bodySmall,
            ),
          ),
          TextButton(
            onPressed: _scanning || _downloading ? null : _startScan,
            child: Text('重试'.tl),
          ),
        ],
      ),
    );
  }

  Widget _buildFailureBanner(ThemeData theme) {
    return Container(
      width: double.infinity,
      color: theme.colorScheme.errorContainer,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          const Icon(Icons.error_outline, size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '失败 @count 本'.tlParams(
                <String, String>{'count': '${_failedEntries.length}'},
              ),
              style: theme.textTheme.bodySmall,
            ),
          ),
          TextButton(
            onPressed: _downloading ? null : _showFailedEntries,
            child: Text('重试失败'.tl),
          ),
        ],
      ),
    );
  }

  /// 逐条失败反馈（085 A5-12）：列出失败标题，可整批重试。
  Future<void> _showFailedEntries() async {
    if (_failedEntries.isEmpty || _downloading) {
      return;
    }
    final retry = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          '失败 @count 本'.tlParams(
            <String, String>{'count': '${_failedEntries.length}'},
          ),
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView(
            shrinkWrap: true,
            children: [
              for (final entry in _failedEntries)
                ListTile(
                  dense: true,
                  title: Text(
                    entry.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(entry.item.sourceDisplayName),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text('关闭'.tl),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('重试'.tl),
          ),
        ],
      ),
    );
    if (retry == true && mounted) {
      await _confirmAndDownload(List.of(_failedEntries));
    }
  }

  Widget _buildBody(ThemeData theme) {
    if (_entries.isNotEmpty) {
      // 与已下载页同一套网格参数与屏边：左右 4（SliverPadding/GridView padding）
      // + selection frame margin 4 = 8。
      return CoverMotionPageHost(
        itemScopeKey: Object.hashAll(_entries.map((entry) => entry.item.id)),
        child: GridView.builder(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          gridDelegate: SliverGridDelegateWithComics(
            false,
            null,
            appdata.settings[44],
          ),
          itemCount: _entries.length,
          itemBuilder: (context, index) => _buildItem(context, index),
        ),
      );
    }
    if (_scanning) {
      return const Center(child: CircularProgressIndicator());
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          '没有发现丢失的漫画'.tl,
          textAlign: TextAlign.center,
          style: theme.textTheme.titleMedium,
        ),
      ),
    );
  }

  Widget _buildItem(BuildContext context, int index) {
    final entry = _entries[index];
    final selected = index < _selected.length ? _selected[index] : false;
    final coverOnly = entry.kind == LostDownloadKind.coverOnly;
    return ComicSelectionFrame(
      selected: selected,
      radius: kComicSelectionFrameRadius,
      // frameKey 常驻（含未选中态），与已下载页同语义。
      frameKey: ValueKey('lost-selection-${entry.id}'),
      child: ClipRRect(
        key: ValueKey('lost-card-${entry.id}'),
        borderRadius: const BorderRadius.all(
          Radius.circular(kComicSelectionFrameRadius),
        ),
        // P3-6：「只剩封面」不能只有数据态，卡片上必须让用户看懂封面还在、
        // 内容没了；因此单独加角标，而不是只写在批量确认文案里。
        child: Stack(
          fit: StackFit.expand,
          children: [
            _LostComicTile(
              // P3-8：与已下载页同口径，用 db 原始身份 id 查阅读历史角标。
              comicId: entry.item.id,
              name: entry.title,
              author: _authorFor(entry.item),
              // 085 A5-10：必须同时给 File('')，否则会走本地封面 5 秒失败重试。
              imagePath: File(''),
              imageProvider: _coverProviderFor(entry),
              readingHistoryOverride: _readingHistoryById[entry.item.id],
              readingHistoryResolved: _readingHistoryResolved,
              // 141 张卡不能各自订阅收藏流（085 A5-11）。
              isFavoriteOverride: false,
              type: entry.item.sourceDisplayName,
              tag: _displayTags(entry.item),
              size: _sizeText(entry.item),
              onTap: () => _handleTap(index),
              onLongTap: () => _handleLongPress(index),
              onSecondaryTap: (_) {},
            ),
            if (coverOnly)
              Positioned(
                left: 6,
                top: 6,
                child: Semantics(
                  label: '仅封面，内容已丢失'.tl,
                  child: DecoratedBox(
                    key: ValueKey('lost-cover-only-${entry.id}'),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.62),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Text(
                        '仅封面'.tl,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          height: 1.2,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBottomBar(ThemeData theme) {
    if (_downloading) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    LinearProgressIndicator(
                      value: _downloadTarget <= 0
                          ? null
                          : _downloadDone / _downloadTarget,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '正在补下 @done/@total'.tlParams(<String, String>{
                        'done': '$_downloadDone',
                        'total': '$_downloadTarget',
                      }),
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.tonal(
                onPressed: _stopDownload,
                child: Text('停止'.tl),
              ),
            ],
          ),
        ),
      );
    }
    if (_entries.isEmpty) {
      return const SizedBox.shrink();
    }
    final totalMb =
        _entries.fold<double>(0, (sum, entry) => sum + entry.sizeMb);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '共 @count 项 · 约 @size'.tlParams(<String, String>{
                  'count': '${_entries.length}',
                  'size': _formatSize(totalMb),
                }),
                style: theme.textTheme.bodyMedium,
              ),
            ),
            if (_selecting) ...[
              FilledButton.tonal(
                onPressed: _selectedNum <= 0
                    ? null
                    : () => _confirmAndDownload(_selectedEntries),
                child: Text('下载选中 (@num)'.tlParams(
                  <String, String>{'num': '$_selectedNum'},
                )),
              ),
              const SizedBox(width: 8),
            ],
            FilledButton(
              onPressed: _scanning ? null : () => _confirmAndDownload(_entries),
              child: Text('下载全部 (@count)'.tlParams(
                <String, String>{'count': '${_entries.length}'},
              )),
            ),
          ],
        ),
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────
//  卡片与纯逻辑接缝（可单测，不依赖网络/下载管理器）
// ──────────────────────────────────────────────────────────────

/// 已下载页的卡片同款：`comicID` 用 db 原始身份 id，阅读历史角标才查得到
/// （`download_page.dart:418-442` / `comic_tile.dart:152-160`）。
class _LostComicTile extends DownloadedComicTile {
  const _LostComicTile({
    required this.comicId,
    required super.name,
    required super.author,
    required super.imagePath,
    super.imageProvider,
    super.readingHistoryOverride,
    super.readingHistoryResolved,
    super.isFavoriteOverride,
    required super.type,
    required super.tag,
    required super.size,
    required super.onTap,
    required super.onLongTap,
    required super.onSecondaryTap,
  }) : super(optimizeCoverDecode: true, maxTagRows: 2);

  final String comicId;

  @override
  String? get comicID => comicId;
}

/// 从 [entries] / [selected] 同步移除一条，返回剩余选中数；没找到返回 null。
///
/// 单独抽成纯函数是为了锁住「移除后两个列表必须同长」：扫描是逐条 append
/// 的，若只裁 `entries` 不裁 `selected`，后续点按 `_selected[index]` 会越界。
@visibleForTesting
int? removeLostDownloadEntry({
  required List<LostDownloadEntry> entries,
  required List<bool> selected,
  required LostDownloadEntry entry,
}) {
  final index = entries.indexWhere(
    (candidate) =>
        candidate.id == entry.id &&
        candidate.absoluteDirectory == entry.absoluteDirectory,
  );
  if (index < 0) {
    return null;
  }
  entries.removeAt(index);
  if (index < selected.length) {
    selected.removeAt(index);
  }
  return selected.where((value) => value).length;
}

/// 本页入队的任务是否都已结束。
///
/// 管理器里已经不存在的 id 视为已结束（完成即出队 / `clearFinished()`）；
/// 仍在管理器里的任务必须 `completed` / `cancelled` / `error != null`。
@visibleForTesting
bool areLostDownloadTasksFinished(
  Iterable<String> taskIds,
  Iterable<({String id, bool finished})> tasks,
) {
  final finishedById = <String, bool>{
    for (final task in tasks) task.id: task.finished,
  };
  for (final id in taskIds) {
    final finished = finishedById[id];
    if (finished == null) {
      continue;
    }
    if (!finished) {
      return false;
    }
  }
  return true;
}

/// 由 AI 条目反推 `OnlineDownloadManager` 的 task id（P3-5 补记用）。
///
/// 口径与 `online_download_manager.dart:175-198` 的 `taskId` 一致：
/// JM `jm<数字>`、NH `nhentai<数字>`、EH `getGalleryId(link)`、Picacg 原 id。
@visibleForTesting
String? lostDownloadTaskIdForAiItem(AiResultItem item) {
  switch (item.source) {
    case aiSourceJm:
      final numeric = extractJmNumericId(item.id);
      return numeric == null ? null : 'jm$numeric';
    case aiSourceNhentai:
      final numeric = extractNhentaiNumericId(item.id);
      return numeric == null ? null : 'nhentai$numeric';
    case aiSourceEhentai:
      return getGalleryId(item.id);
    case aiSourcePicacg:
      final id = item.id.trim();
      return id.isEmpty ? null : id;
    default:
      return null;
  }
}

// ──────────────────────────────────────────────────────────────
//  卡片文案（口径对齐已下载页，但私有函数不能跨文件复用）
// ──────────────────────────────────────────────────────────────

String _authorFor(DownloadedItem item) {
  final authors = resolveDownloadedAuthors(item).join(', ');
  if (authors.isNotEmpty) {
    return authors;
  }
  // 只对自定义源回退到 subTitle：它本身就是作者（Pixiv/Komiic 写入口径）。
  // EH/NH 的 subTitle 是 uploader，不能让 uploader 冒充作者。
  if (item is CustomDownloadedItem) {
    return item.subTitle.trim();
  }
  return '';
}

String _sizeText(DownloadedItem item) {
  final size = item.comicSize;
  return size != null ? '${size.toStringAsFixed(2)}MB' : '未知大小'.tl;
}

List<String> _displayTags(DownloadedItem item) {
  final result = <String>[];
  for (final raw in item.tags) {
    final display = translatePrefixedTagLabel(raw);
    if (display.isNotEmpty) {
      result.add(display);
    }
  }
  return result;
}

String _formatSize(double sizeMb) {
  if (sizeMb.isNaN || sizeMb.isInfinite || sizeMb <= 0) {
    return '0 MB';
  }
  if (sizeMb >= 1024) {
    return '${(sizeMb / 1024).toStringAsFixed(2)} GB';
  }
  return '${sizeMb.toStringAsFixed(1)} MB';
}
