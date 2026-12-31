/// venera 导入管理页 —— 匹配队列三档视图（89 §14.5 / §14.6 T8.1–T8.2）。
///
/// 数据：匹配库 `venera_match.db`（`VeneraMatchRepository`，默认 `VeneraMatchStore.instance`）。
/// 执行：`VeneraMatchRunner`（默认真实网络 / 详情入口；测试注入假 fetcher）。
///
/// 三档（覆盖 / 未覆盖 / 已匹配）互斥；`ignored` 不计三档，由「已忽略 N 条」入口
/// 单独查看与恢复。打开页面先读暂存根做一次 warm-up 同步（幂等），未配置 / 根
/// 被删 / 没有任何条目 → 空态；库损坏 → 错误 + 重试。
///
/// 文案按「说人话」原则：不出现「暂存库」「下载根」「归宿」等实现词（89 §5）。
///
/// 手动选择收藏夹（89 §14.14）：AppBar 入口 → 候选本地收藏夹 → 选中的夹存
/// SharedPreferences（按暂存根隔离）并在顶部展示（可「更换」/「清除」）；选择会
/// 读该夹条目构造 favorite 线索、调 [VeneraMatchSyncer.syncFromStaging] 的
/// `coverageIndex` + `replaceFavoriteClues` 入口刷新匹配行的 `favorite_*` 线索
/// （之后匹配成功会写回该夹）。首次生效前先备份旧线索，换夹/清除时以备份为
/// 基线回滚（见 `venera_manual_download_list.dart`）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/comic_source/js_source/lookup.dart'
    show jsSourceKeyPrefix;
import 'package:picakeep/comic_source/declarative/bindings.dart'
    show DeclarativeSources;
import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/venera_import_marker.dart'
    show VeneraMark, loadVeneraMarks, readVeneraStagingRoot;
import 'package:picakeep/foundation/venera_import_matcher.dart'
    show VeneraCoveredItem;
import 'package:picakeep/foundation/venera_manual_download_list.dart';
import 'package:picakeep/foundation/venera_match_runner.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_precheck.dart';
import 'package:picakeep/foundation/venera_match_sync.dart';
import 'package:picakeep/foundation/venera_move.dart'
    show VeneraMoveEntry, VeneraMoveEntryResult, VeneraMoveEntryStatus;
import 'package:picakeep/foundation/venera_move_controller.dart';
import 'package:picakeep/pages/venera_match_manual_specify_page.dart';
import 'package:picakeep/pages/venera_move_progress_page.dart';
import 'package:picakeep/tools/translations.dart';

/// 管理页的筛选挡位（三档互斥）。
enum VeneraManagementFilter { covered, uncovered, matched }

/// 一行「更多」菜单的动作。
enum _RowMenuAction { manual, ignore }

/// 管理页的同步回调类型（打开页面 / 下拉刷新 / 手动选夹 / 清除手动选择后）。
///
/// 用手动选为「已下载清单」的夹条目构造的 `coverageIndex` 走
/// [VeneraMatchSyncer.syncFromStaging] 的既有 `coverageIndex` 入口刷新
/// `favorite_*` 线索；warm-up（不传）只对账、不清旧线索。
/// [replaceFavoriteClues] 为 true 时先清本根旧线索再按索引回填（换夹/清除回滚用）。
typedef VeneraMatchPageSync = Future<VeneraMatchSyncResult> Function({
  String? rootPath,
  Map<String, VeneraCoveredItem>? coverageIndex,
  bool replaceFavoriteClues,
  bool exactFavoriteClues,
});

/// venera 导入管理页（匹配队列）。
///
/// 生产用默认构造；页面测试可注入 [repository] / [runner] / [readStagingRoot] /
/// [syncStaging] / [manualSources] / [manualFolderOptions] / [manualFolderEntries]。
class VeneraImportManagementPage extends StatefulWidget {
  const VeneraImportManagementPage({
    super.key,
    this.repository,
    this.runner,
    this.readStagingRoot,
    this.syncStaging,
    this.loadMarks,
    this.manualSources,
    this.manualSearchFetcher,
    this.manualFolderOptions,
    this.manualFolderEntries,
    this.precheckProbe,
    this.moveController,
    this.listMovableEntries,
    this.moveProgressPageBuilder,
  });

  /// 匹配库读取 / 归档操作面；为空用 [VeneraMatchStore.instance]。
  final VeneraMatchRepository? repository;

  /// 匹配执行器；为空新建一个 `VeneraMatchRunner()`。
  final VeneraMatchRunner? runner;

  /// 读暂存根；为空用 [readVeneraStagingRoot]。
  final Future<String?> Function()? readStagingRoot;

  /// 打开页面 / 下拉刷新时的 warm-up 同步；为空用 `VeneraMatchSyncer().syncFromStaging`。
  final VeneraMatchPageSync? syncStaging;

  /// 读导入基线 marks（算快照 / 清除时比对指纹用）；为空用 [loadVeneraMarks]。
  /// 测试注入以避免真实读暂存库。
  final Future<Map<String, VeneraMark>> Function()? loadMarks;

  /// 手动指定的来源列表（测试注入）；为空取 `ComicSource.availableSources`
  /// 并过滤掉声明式源、按显示名排序。
  final List<ComicSource>? manualSources;

  /// 手动指定页的搜索函数（测试注入）；为空走在线搜索同一套入口。
  final VeneraManualMatchSearchFetcher? manualSearchFetcher;

  /// 手动选择「已下载清单」时的候选本地收藏夹（测试注入）；为空读
  /// `LocalFavoriteGroupService.instance.allFolders`。
  final Future<List<VeneraDownloadListFolderOption>> Function()?
      manualFolderOptions;

  /// 手动选夹后读取该夹条目（构造 favorite 线索用；测试注入）；为空用
  /// `LocalFavoriteGroupService.instance.getAllComics(folderName)`。
  final Future<List<VeneraManualFolderEntry>> Function(String folderName)?
      manualFolderEntries;

  /// 匹配前预检的探针（测试注入）；为空用真实探测（源启用 / 内置 NH 登录与过盾）。
  final VeneraMatchPrecheckProbe? precheckProbe;

  /// 搬迁控制器（「全部搬到本应用下载目录」/ 行内「搬这一条」）；为空用
  /// [VeneraMoveController.instance]（app 级单例）。
  final VeneraMoveController? moveController;

  /// 当前可搬清单（测试注入；为空调 [VeneraMoveController.listMovableEntries]）。
  final Future<List<VeneraMoveEntry>> Function()? listMovableEntries;

  /// 搬迁进度页构造（测试注入；为空打开 [VeneraMoveProgressPage]）。
  final WidgetBuilder? moveProgressPageBuilder;

  @override
  State<VeneraImportManagementPage> createState() =>
      _VeneraImportManagementPageState();
}

class _VeneraImportManagementPageState
    extends State<VeneraImportManagementPage> {
  VeneraManagementFilter _filter = VeneraManagementFilter.covered;

  late final VeneraMatchRepository _repository =
      widget.repository ?? VeneraMatchStore.instance;

  late final VeneraMatchRunner _runner = widget.runner ?? VeneraMatchRunner();

  /// 当前暂存根（规范化）；null = 未配置 / 读取失败。
  String? _rootPath;

  Map<VeneraMatchState, int> _counts = _zeroCounts();
  List<VeneraMatchEntry> _entries = const <VeneraMatchEntry>[];

  /// 当前档里「可重试失败」（failed / writeFailed）的条数。
  int _failedCount = 0;

  bool _loading = true;
  String? _loadError;

  /// 下拉刷新进行中：不置 `_loading`（整页 chrome / 列表保持可见），只用它锁住
  /// 选夹 / 行内 / 批量等并发操作；结束后（含异常）在 finally 里复位。
  bool _refreshing = false;

  /// 顶部提示（空快照护栏 / 回放失败 / 同步失败等）。
  String? _notice;

  /// 暂存根被删 / 移走：按空态展示（数据不删）。
  bool _rootMissing = false;

  /// 手动选择的「已下载清单」收藏夹（按当前暂存根从 prefs 读回 / 选择后更新）。
  VeneraManualDownloadListSelection? _manualSelection;

  /// 手动选择在匹配表里的命中下载条目数（`favorite_folder == 夹名` 的完整线索
  /// 行；89 §14.14）。null = 未选或在选夹 / 换夹 / 清除进行中、尚未重算。
  int? _manualHitCount;

  /// 本页改动 `_manualSelection` 的版本次数：刷新结束回填前比对，期间若选择已
  /// 在本地更新（选夹 / 清除完成），保留较新的值，不让刷新读到的旧 prefs 覆盖。
  int _manualSelectionRevision = 0;

  /// 手动选夹 / 清除（含线索刷新）进行中：禁用入口与顶部条按钮，防重入。
  bool _manualBusy = false;

  bool _running = false;
  bool _cancelRequested = false;
  VeneraMatchProgress? _progress;
  VeneraMatchBatchReport? _lastReport;

  final Set<String> _busyEntryIds = <String>{};

  // ── 搬迁（89 §15.7 / §15.10 T6–T7）─────────────────────────────────────

  /// 搬迁控制器（app 级单例或缺省注入）；只订阅，不做搬迁 IO。
  late final VeneraMoveController _moveController =
      widget.moveController ?? VeneraMoveController.instance;

  /// 当前可搬清单（暂存里「可归一 + 目录还在」的条目）：决定「全部搬」按钮是否
  /// 可用、行内「搬这一条」是否显示（只有统一 id 的行才可搬）。
  List<VeneraMoveEntry> _movableEntries = const <VeneraMoveEntry>[];

  /// 文档化的上一帧搬迁状态：只在 running → 结束 时清理已搬行并刷新列表。
  VeneraMoveStatus? _lastMoveStatus;

  /// 本次进页后单条「搬这一条」成功的条目 id（搬后从匹配表移除用）。
  final Set<String> _movedEntryIds = <String>{};

  /// 控制器结束时列表正被别的操作锁住（匹配批量 / 手动选夹）：等解锁后再刷新。
  bool _moveRefreshPending = false;

  static Map<VeneraMatchState, int> _zeroCounts() => <VeneraMatchState, int>{
        for (final state in VeneraMatchState.values) state: 0,
      };

  @override
  void initState() {
    super.initState();
    _lastMoveStatus = _moveController.status;
    _moveController.addListener(_onMoveControllerChanged);
    // 初始 loading 已为 true，跳过首次 setState（在 initState 里更稳妥）。
    _initialize(skipLoading: true);
  }

  @override
  void dispose() {
    _moveController.removeListener(_onMoveControllerChanged);
    super.dispose();
  }

  /// 会改匹配库 / 触发同步 / 换根的操作是否应锁住（入口、行内、批量、已忽略）。
  bool get _actionsLocked =>
      _loading ||
      _refreshing ||
      _running ||
      _manualBusy ||
      _moveController.isBusy;

  VeneraMatchState _stateFor(VeneraManagementFilter filter) =>
      switch (filter) {
        VeneraManagementFilter.covered => VeneraMatchState.covered,
        VeneraManagementFilter.uncovered => VeneraMatchState.uncovered,
        VeneraManagementFilter.matched => VeneraMatchState.matched,
      };

  /// 首次加载 / 下拉刷新：读暂存根 → warm-up 同步 → 读计数与当前档列表。
  ///
  /// [skipLoading] 为 true 时不动 `_loading`（首次加载它已是 true；下拉刷新由
  /// `_refreshing` 单独表示，整页 chrome 与列表保持可见）。
  Future<void> _initialize({bool skipLoading = false}) async {
    if (!skipLoading && mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
        _notice = null;
      });
    }
    try {
      final rawRoot = (await (widget.readStagingRoot ?? readVeneraStagingRoot)())
              ?.trim() ??
          '';
      if (rawRoot.isEmpty) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _loadError = null;
          _rootPath = null;
          _rootMissing = false;
          _counts = _zeroCounts();
          _entries = const <VeneraMatchEntry>[];
          _failedCount = 0;
          _notice = null;
          _movableEntries = const <VeneraMoveEntry>[];
          _manualSelection = null;
          _manualHitCount = null;
          _manualSelectionRevision++;
        });
        return;
      }

      String? notice;
      VeneraMatchSyncResult? syncResult;
      try {
        final sync = widget.syncStaging ?? _defaultSyncStaging;
        syncResult = await sync(rootPath: rawRoot);
      } catch (error) {
        // 同步失败不阻断读已有数据（页面还能展示上次的匹配状态）。
        notice = '刷新匹配列表失败：$error';
      }

      final root = normalizeVeneraMatchRoot(rawRoot);
      final movableEntries = await _loadMovableEntries();
      final counts = await _repository.counts(rootPath: root);
      final entries = await _repository.listEntries(
        rootPath: root,
        state: _stateFor(_filter),
      );
      final all = await _repository.listEntries(rootPath: root);
      final failed = all
          .where((entry) =>
              entry.isPending &&
              (entry.lastErrorKind == VeneraMatchOutcome.failed ||
                  entry.lastErrorKind == VeneraMatchOutcome.writeFailed))
          .length;
      // 手动选择放在最后读（紧挨 setState）：刷新期间若别处改了 prefs，也尽量
      // 拿到最新值；本地选择若在读取后又被更新（版本变了）则不回填旧值。
      final revisionBeforeSelectionRead = _manualSelectionRevision;
      VeneraManualDownloadListSelection? manualSelection;
      try {
        manualSelection =
            await loadVeneraManualDownloadListSelection(rootPath: root);
      } catch (_) {
        // 偏好读不到不影响匹配列表；手动选择按「没有」展示。
      }
      if (!mounted) return;
      final applySelection =
          revisionBeforeSelectionRead == _manualSelectionRevision;
      final hitCount = manualSelection == null
          ? null
          : countVeneraManualFavoriteHits(
              folderName: manualSelection.folderName,
              entries: all,
            );
      setState(() {
        _loading = false;
        _loadError = null;
        _rootPath = root;
        _counts = counts;
        _entries = entries;
        _failedCount = failed;
        _movableEntries = movableEntries;
        _rootMissing = syncResult?.status == VeneraMatchSyncStatus.rootMissing;
        _notice = notice ?? _noticeFor(syncResult, counts);
        if (applySelection) {
          _manualSelection = manualSelection;
          _manualHitCount = hitCount;
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = '$error';
      });
    } finally {
      if (_refreshing) {
        if (mounted) {
          setState(() => _refreshing = false);
        } else {
          _refreshing = false;
        }
      }
      _flushPendingMoveRefresh();
    }
  }

  /// 下拉刷新：`_refreshing` 锁住入口 / 行内 / 批量，不隐藏整页 chrome。
  ///
  /// 选夹 / 清除 / 批量进行中忽略本次下拉：不并发同步、不拿刷新前的旧数据
  /// 覆盖进行中的选择。
  Future<void> _onPullToRefresh() async {
    if (_actionsLocked) return;
    setState(() => _refreshing = true);
    await _initialize(skipLoading: true);
  }

  /// 本页更新手动选择并推进版本（版本用于刷新结束回填前的竞态判断）。
  ///
  /// 同时把命中数置回「未算」（null）：新夹线索还没写入匹配表，等随后的
  /// `_reload()` 按最新行现算，避免沿用上一个夹的命中数。
  void _updateManualSelection(VeneraManualDownloadListSelection? selection) {
    _manualSelectionRevision++;
    setState(() {
      _manualSelection = selection;
      _manualHitCount = null;
    });
  }

  String? _noticeFor(
    VeneraMatchSyncResult? result,
    Map<VeneraMatchState, int> counts,
  ) {
    if (result == null) return null;
    if (result.status == VeneraMatchSyncStatus.skippedUnreadable) {
      return _syncStatusReason(result.status);
    }
    if (result.status == VeneraMatchSyncStatus.rootMissing) {
      return '找不到上次导入的下载目录，暂时无法显示匹配列表。重新导入一次即可恢复。';
    }
    if (result.status == VeneraMatchSyncStatus.skippedEmpty) {
      final total = counts.values.fold<int>(0, (sum, value) => sum + value);
      if (total > 0) {
        return '没有找到可用的导入记录（可能还没导入过或文件被移走了），先保持现有匹配状态不动。';
      }
      return null;
    }
    if (result.replayFailed > 0) {
      return '${result.replayFailed} 条已匹配作品的资料没能写回下载记录，下次刷新会自动再试。';
    }
    return null;
  }

  /// 只重读匹配库（切换挡位 / 单条操作 / 批量结束后用），不重复做 warm-up 同步。
  Future<void> _reload() async {
    final root = _rootPath;
    if (root == null) return;
    final selection = _manualSelection;
    try {
      final counts = await _repository.counts(rootPath: root);
      final entries = await _repository.listEntries(
        rootPath: root,
        state: _stateFor(_filter),
      );
      final all = await _repository.listEntries(rootPath: root);
      final failed = all
          .where((entry) =>
              entry.isPending &&
              (entry.lastErrorKind == VeneraMatchOutcome.failed ||
                  entry.lastErrorKind == VeneraMatchOutcome.writeFailed))
          .length;
      final hitCount = selection == null
          ? null
          : countVeneraManualFavoriteHits(
              folderName: selection.folderName,
              entries: all,
            );
      final movableEntries = await _loadMovableEntries();
      if (!mounted) return;
      setState(() {
        _counts = counts;
        _entries = entries;
        _failedCount = failed;
        _movableEntries = movableEntries;
        _loadError = null;
        if (identical(_manualSelection, selection)) {
          _manualHitCount = hitCount;
        }
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _loadError = '$error');
    } finally {
      _flushPendingMoveRefresh();
    }
  }

  // ── 搬迁（89 §15.7 / §15.10 T6–T7）──────────────────────────────────────

  /// 读当前可搬清单；读取失败按空清单（按钮禁用 / 行内按钮不显示，不误报可搬）。
  Future<List<VeneraMoveEntry>> _loadMovableEntries() async {
    final loader =
        widget.listMovableEntries ?? _moveController.listMovableEntries;
    try {
      return await loader();
    } catch (_) {
      return const <VeneraMoveEntry>[];
    }
  }

  /// 该行是否可搬：只对统一 id 行（T2 归一 / 匹配成功改 id 之后）显示「搬这一条」；
  /// 未归一的 `venera_` 行留在 venera 目录里等匹配，不显示。
  bool _isEntryMovable(VeneraMatchEntry entry) =>
      _movableEntries.any((movable) => movable.id == entry.entryId);

  /// 控制器状态变化：只在「状态真的变了」时重建（进度帧不触发整页重绘）；批量在
  /// 后台（离开进度页后）结束时，清理已搬条目在匹配表里的行并刷新列表。
  void _onMoveControllerChanged() {
    final status = _moveController.status;
    final previous = _lastMoveStatus;
    if (status == previous) return;
    _lastMoveStatus = status;
    if (mounted) setState(() {});
    if (previous == VeneraMoveStatus.running &&
        status != VeneraMoveStatus.running) {
      unawaited(_refreshAfterMove());
    }
  }

  /// 搬完之后收尾：把已搬条目从匹配表里移除（它们已不在 venera 暂存目录，不该
  /// 再出现在已匹配 / 待处理里）、重新 warm-up 同步并刷新计数与列表。
  ///
  /// 为什么不能只靠同步对账：全部搬完时 `venera_import_marks` 为空，同步的
  /// 「空快照护栏」只读不删；所以已搬走的行要在这里显式清掉。
  Future<void> _refreshAfterMove() async {
    if (!mounted) return;
    if (_loading || _running || _manualBusy || _refreshing) {
      _moveRefreshPending = true;
      return;
    }
    _moveRefreshPending = false;
    final root = _rootPath;
    final result = _moveController.result;
    final movedIds = <String>{
      ..._movedEntryIds,
      if (result != null)
        ...result.entries
            .where((entry) => entry.moved)
            .map((entry) => entry.id),
    };
    if (root != null && movedIds.isNotEmpty) {
      final repository = _repository;
      if (repository is VeneraMatchStore) {
        try {
          await repository.removeEntries(rootPath: root, entryIds: movedIds);
        } catch (_) {
          // 清理匹配表失败不阻断刷新：已搬的文件与下载行不受影响。
        }
      }
      _movedEntryIds.removeAll(movedIds);
    }
    if (!mounted || _refreshing) return;
    setState(() => _refreshing = true);
    await _initialize(skipLoading: true);
  }

  /// 控制器结束时若列表正被别的操作锁住，等解锁后再补一次刷新。
  void _flushPendingMoveRefresh() {
    if (!_moveRefreshPending) return;
    if (_loading || _refreshing || _running || _manualBusy) return;
    _moveRefreshPending = false;
    unawaited(_refreshAfterMove());
  }

  /// 「全部搬到本应用下载目录」：先确认（move 会移走源文件 / venera 原应用里
  /// 将不再显示），再启动控制器并进入进度页。
  Future<void> _confirmMoveAll() async {
    if (_actionsLocked || _busyEntryIds.isNotEmpty) return;
    final count = _movableEntries.length;
    if (count == 0) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          key: const ValueKey('venera-move-all-dialog'),
          title: Text('全部搬到本应用下载目录？'.tl),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '会把 $count 条已匹配的下载作品从 venera 下载目录「移」到'
                    '本应用下载目录（是移动，不是复制）。'.tl,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '搬到本应用下载目录后，venera 原应用里将不再显示这些已下载'
                    '条目（可能显示为空白）。'.tl,
                    key: const ValueKey('venera-move-all-warning'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '本应用里已有同作品或同名目录时会自动跳过，不会覆盖已有下载。'.tl,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '搬到一半取消也会保留已经搬好的条目；没搬的还在 venera 目录里。'.tl,
                  ),
                ],
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              key: const ValueKey('venera-move-all-cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text('取消'.tl),
            ),
            FilledButton(
              key: const ValueKey('venera-move-all-confirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('开始搬'.tl),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    if (_actionsLocked) return;
    // start() 开头的状态切换是同步的：页面立刻显示「正在搬到…」。
    unawaited(_moveController.start(stagingRoot: _rootPath));
    await _openMoveProgress();
  }

  /// 打开搬迁进度页（离页继续 / 返回后刷新列表）。
  Future<void> _openMoveProgress() async {
    if (!mounted) return;
    final builder = widget.moveProgressPageBuilder ??
        (BuildContext context) =>
            VeneraMoveProgressPage(controller: _moveController);
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: builder),
    );
    if (!mounted) return;
    await _refreshAfterMove();
  }

  /// 行内「搬这一条」：成功 / 跳过 / 失败都给 SnackBar；成功则刷新列表（已搬
  /// 条目从已匹配里消失）。
  Future<void> _moveOne(VeneraMatchEntry entry) async {
    if (_actionsLocked || _busyEntryIds.contains(entry.entryId)) return;
    setState(() => _busyEntryIds.add(entry.entryId));
    VeneraMoveEntryResult? result;
    try {
      result = await _moveController.moveOne(
        entry.entryId,
        stagingRoot: _rootPath,
      );
    } catch (error) {
      result = VeneraMoveEntryResult(
        id: entry.entryId,
        name: entry.directoryName,
        status: VeneraMoveEntryStatus.failed,
        reason: '$error',
      );
    }
    if (!mounted) return;
    setState(() => _busyEntryIds.remove(entry.entryId));
    _showMoveOneResult(entry, result);
    if (result.moved) {
      _movedEntryIds.add(result.id);
      await _refreshAfterMove();
    }
  }

  void _showMoveOneResult(
    VeneraMatchEntry entry,
    VeneraMoveEntryResult result,
  ) {
    final name =
        result.name.trim().isNotEmpty ? result.name.trim() : entry.directoryName;
    final reason = result.reason.trim();
    final text = switch (result.status) {
      VeneraMoveEntryStatus.moved => '「$name」已搬到本应用下载目录',
      VeneraMoveEntryStatus.skipped =>
        '已跳过「$name」：${reason.isEmpty ? '本应用下载目录已有同作品或同名目录' : reason}',
      VeneraMoveEntryStatus.failed =>
        '「$name」没搬成：${reason.isEmpty ? '未知原因' : reason}',
    };
    _snack(text);
  }

  Future<void> _switchFilter(VeneraManagementFilter filter) async {
    if (_actionsLocked || filter == _filter) return;
    setState(() {
      _filter = filter;
      _entries = const <VeneraMatchEntry>[];
    });
    await _reload();
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  // ── 单条操作 ───────────────────────────────────────────────────────────────

  Future<void> _matchSingle(VeneraMatchEntry entry) async {
    final root = _rootPath;
    if (root == null ||
        _actionsLocked ||
        _busyEntryIds.contains(entry.entryId)) {
      return;
    }
    setState(() => _busyEntryIds.add(entry.entryId));
    VeneraMatchSingleResult? result;
    String? error;
    try {
      result = await _runner.matchEntry(
        rootPath: root,
        entryId: entry.entryId,
      );
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() => _busyEntryIds.remove(entry.entryId));
    _showSingleResult(result, error, name: entry.directoryName);
    await _reload();
  }

  Future<void> _rematch(VeneraMatchEntry entry) async {
    final root = _rootPath;
    if (root == null ||
        _actionsLocked ||
        _busyEntryIds.contains(entry.entryId)) {
      return;
    }
    setState(() => _busyEntryIds.add(entry.entryId));
    VeneraMatchSingleResult? result;
    String? error;
    try {
      result = await _runner.rematchEntry(
        rootPath: root,
        entryId: entry.entryId,
      );
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() => _busyEntryIds.remove(entry.entryId));
    _showSingleResult(result, error, name: entry.directoryName);
    await _reload();
  }

  Future<void> _ignore(VeneraMatchEntry entry) async {
    final root = _rootPath;
    if (root == null || _actionsLocked) return;
    try {
      final ok =
          await _runner.ignoreEntry(rootPath: root, entryId: entry.entryId);
      if (!mounted) return;
      if (ok) _snack('已移到「已忽略」，不再参与匹配');
    } catch (e) {
      _snack('操作失败：$e');
    }
    await _reload();
  }

  Future<void> _manualMatch(VeneraMatchEntry entry) async {
    final root = _rootPath;
    if (root == null || _actionsLocked) return;
    // 独立页面：先选来源 → 自动按条目名搜索 → 点结果即回传；「作品 id 或链接」
    // 作为第二选择页内切换（89 §14.16）。
    final selection = await showVeneraManualMatchPage(
      context,
      directoryName: entry.directoryName,
      sources: _resolveManualSources(),
      searchFetcher: widget.manualSearchFetcher,
    );
    if (selection == null || !mounted) return;
    setState(() => _busyEntryIds.add(entry.entryId));
    VeneraMatchSingleResult? result;
    String? error;
    try {
      result = await _runner.manualMatch(
        rootPath: root,
        entryId: entry.entryId,
        sourceKey: selection.sourceKey,
        target: selection.target,
      );
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() => _busyEntryIds.remove(entry.entryId));
    _showSingleResult(result, error, name: entry.directoryName);
    await _reload();
  }

  void _showSingleResult(
    VeneraMatchSingleResult? result,
    String? error, {
    String? name,
  }) {
    if (error != null) {
      _snack('匹配失败：$error');
      return;
    }
    if (result == null) return;
    final prefix = (name ?? '').trim();
    final text = switch (result.outcome) {
      VeneraMatchOutcome.success => prefix.isEmpty ? '已匹配' : '「$prefix」已匹配',
      VeneraMatchOutcome.cancelled => '已取消',
      VeneraMatchOutcome.skipped => '这一条已经处理过，无需重复匹配',
      _ => result.errorMessage ?? result.outcome.label,
    };
    _snack(text);
  }

  /// 手动指定的来源：全部已启用源（内置 + 已装 JS），过滤声明式源，按显示名排序。
  List<ComicSource> _resolveManualSources() {
    final injected = widget.manualSources;
    List<ComicSource> sources;
    if (injected != null) {
      sources = injected;
    } else {
      try {
        sources = ComicSource.availableSources;
      } catch (_) {
        return const <ComicSource>[];
      }
    }
    final filtered = sources.where((source) {
      final key = source.key.trim();
      if (key.isEmpty) return false;
      // 声明式源没有实现统一详情的取数，选中只会 unsupportedSource → 过滤掉。
      try {
        if (DeclarativeSources.runtimes.containsKey(key)) return false;
      } catch (_) {
        // 没加载过声明式源（或桌面测试环境）→ 无须过滤。
      }
      return true;
    }).toList();
    filtered.sort((a, b) => a.name.compareTo(b.name));
    return filtered;
  }

  // ── 批量 ───────────────────────────────────────────────────────────────────

  Future<void> _runBatch(VeneraMatchBatchScope scope) async {
    final root = _rootPath;
    if (root == null || _actionsLocked) return;
    final total = switch (scope) {
      VeneraMatchBatchScope.allUnmatched =>
        (_counts[VeneraMatchState.covered] ?? 0) +
            (_counts[VeneraMatchState.uncovered] ?? 0),
      VeneraMatchBatchScope.covered => _counts[VeneraMatchState.covered] ?? 0,
      VeneraMatchBatchScope.uncovered =>
        _counts[VeneraMatchState.uncovered] ?? 0,
      VeneraMatchBatchScope.retryFailed => _failedCount,
    };
    if (total == 0) {
      _snack(
        scope == VeneraMatchBatchScope.retryFailed
            ? '没有需要重试的条目'
            : '没有需要匹配的条目',
      );
      return;
    }
    // ── 匹配前预检（89 §14.16）────────────────────────────────────────────
    //
    // 按本次范围实际要处理的条目做检查（源未启用 / 内置 NH 未登录或没过盾 /
    // 最近被 CF 403 或 429 拦过）。有问题先弹窗，用户选「仍然匹配」才开跑；
    // 没有问题直接开跑、不打扰。预检读库失败不阻塞主流程。
    VeneraMatchPrecheckResult? precheck;
    try {
      final all = await _repository.listEntries(rootPath: root);
      final targets = selectVeneraMatchPrecheckEntries(all, scope);
      precheck = runVeneraMatchPrecheck(
        entries: targets,
        probe: widget.precheckProbe ?? const VeneraMatchPrecheckProbe(),
      );
    } catch (_) {
      precheck = null;
    }
    if (!mounted) return;
    if (precheck != null && precheck.hasIssues) {
      final proceed = await _showPrecheckDialog(precheck);
      if (!mounted || !proceed) return;
      if (_actionsLocked) return;
    }
    setState(() {
      _running = true;
      _cancelRequested = false;
      _lastReport = null;
      _progress = VeneraMatchProgress(
        completed: 0,
        total: total,
        stage: scope == VeneraMatchBatchScope.covered
            ? VeneraMatchStage.fetchingDetails
            : VeneraMatchStage.searching,
        activeSourceCount: 0,
        pendingTaskCount: 0,
      );
    });
    VeneraMatchBatchReport? report;
    String? error;
    try {
      report = await _runner.runBatch(
        rootPath: root,
        scope: scope,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _progress = progress);
        },
      );
    } catch (e) {
      error = '$e';
    }
    if (!mounted) return;
    setState(() {
      _running = false;
      _cancelRequested = false;
      _progress = null;
      _lastReport = report;
    });
    if (error != null) _snack('匹配失败：$error');
    await _reload();
  }

  /// 预检弹窗：列出问题与建议；用户选「仍然匹配」才返回 true。
  Future<bool> _showPrecheckDialog(VeneraMatchPrecheckResult result) async {
    final proceed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          key: const ValueKey('venera-match-precheck-dialog'),
          title: Text('匹配前预检'.tl),
          content: SizedBox(
            width: 460,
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
                      padding: const EdgeInsets.only(top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            issue.title,
                            style: theme.textTheme.titleSmall?.copyWith(
                              color: theme.colorScheme.error,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(issue.detail, style: theme.textTheme.bodySmall),
                          if (issue.sampleNames.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              '涉及条目（${issue.entryCount} 条）：'
                              '${issue.sampleNames.join('、')}'
                              '${issue.entryCount > issue.sampleNames.length ? ' 等' : ''}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                          const SizedBox(height: 2),
                          Text(
                            '建议：${issue.suggestion}',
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
              key: const ValueKey('venera-match-precheck-cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text('取消'.tl),
            ),
            FilledButton(
              key: const ValueKey('venera-match-precheck-proceed'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('仍然匹配'.tl),
            ),
          ],
        );
      },
    );
    return proceed == true;
  }

  void _cancelBatch() {
    if (!_running) return;
    setState(() => _cancelRequested = true);
    _runner.cancel();
  }

  Future<void> _showIgnoredSheet() async {
    final root = _rootPath;
    if (root == null || _actionsLocked) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetContext) => _IgnoredSheet(
        repository: _repository,
        runner: _runner,
        rootPath: root,
        onChanged: _reload,
      ),
    );
    if (mounted) await _reload();
  }

  // ── 手动选择「已下载清单」收藏夹（89 §14.14） ───────────────────────────────

  /// 读取候选：本机已导入的收藏夹（默认走 `LocalFavoriteGroupService` 快照）。
  Future<List<VeneraDownloadListFolderOption>> _loadManualFolderOptions() async {
    final injected = widget.manualFolderOptions;
    if (injected != null) {
      try {
        return await injected();
      } catch (e) {
        if (mounted) _snack('读取收藏夹列表失败：$e');
        return const <VeneraDownloadListFolderOption>[];
      }
    }
    try {
      final service = LocalFavoriteGroupService.instance;
      await service.ensureReady();
      final options = <VeneraDownloadListFolderOption>[
        for (final folder in service.allFolders)
          VeneraDownloadListFolderOption(
            folderName: folder.folderName,
            entryCount: folder.count,
          ),
      ];
      options.sort((a, b) => a.folderName.compareTo(b.folderName));
      return options;
    } catch (e) {
      if (mounted) _snack('读取收藏夹列表失败：$e');
      return const <VeneraDownloadListFolderOption>[];
    }
  }

  /// 读取某个本地收藏夹的条目（构造 favorite 线索用）。
  Future<List<VeneraManualFolderEntry>> _loadManualFolderEntries(
    String folderName,
  ) async {
    final injected = widget.manualFolderEntries;
    if (injected != null) return injected(folderName);
    final service = LocalFavoriteGroupService.instance;
    await service.ensureReady();
    return <VeneraManualFolderEntry>[
      for (final item in service.getAllComics(folderName))
        VeneraManualFolderEntry(
          name: item.name,
          target: item.target,
          typeKey: item.type.key,
        ),
    ];
  }

  /// AppBar 入口：从本地收藏夹里选一个当「已下载清单」。
  ///
  /// 守卫：加载中 / 批量运行中 / 选夹进行中不响应；没有暂存根（或根被删）时
  /// 拒绝选夹并提示先完成导入——存出空 root 的选择按根隔离永远读不回。
  Future<void> _chooseManualDownloadListFolder() async {
    if (_actionsLocked) return;
    final root = _rootPath;
    final unavailable = _manualUnavailableReason();
    if (unavailable != null) {
      _snack(unavailable);
      return;
    }
    setState(() => _manualBusy = true);
    try {
      final options = await _loadManualFolderOptions();
      if (!mounted) return;
      final picked = await showVeneraDownloadListFolderPicker(
        context,
        options: options,
        currentFolderName: _manualSelection?.folderName,
        description: '选一个本机已导入的收藏夹，把它当作「已下载清单」。'
            '选好后会用里面的条目刷新匹配线索，匹配成功时资料会写回这个收藏夹。',
      );
      if (picked == null || !mounted) return;
      // 选夹期间页面状态可能变过（刷新 / 根被清空）：重新校验，绝不存空根。
      if (_loading || _refreshing || _running) {
        _snack('页面正在刷新或处理中，请稍后再选');
        return;
      }
      final unavailableAfterPick = _manualUnavailableReason();
      if (unavailableAfterPick != null || _rootPath != root) {
        _snack(unavailableAfterPick ?? '页面状态已变化，请重新选择');
        return;
      }
      final selection = VeneraManualDownloadListSelection(
        rootPath: root!,
        folderName: picked.folderName,
        entryCount: picked.entryCount,
        source: veneraManualDownloadListSourceLocal,
      );
      _updateManualSelection(selection);
      try {
        await saveVeneraManualDownloadListSelection(selection);
      } catch (e) {
        if (mounted) _snack('记录手动选择失败：$e');
      }
      if (!mounted) return;
      await _applyManualSelectionClues(picked);
    } finally {
      if (mounted) {
        setState(() => _manualBusy = false);
      } else {
        _manualBusy = false;
      }
    }
  }

  /// 选夹不可用的原因；null = 可以选。
  ///
  /// - 没有暂存根（没导入过 / 根已清）：选择按根隔离，存了也读不回；
  /// - 暂存根被删（`rootMissing`）：同步只会返回 `rootMissing`，先重新导入。
  String? _manualUnavailableReason() {
    final root = _rootPath;
    if (root == null || root.isEmpty) {
      return '还没有导入记录，先完成一次导入再手动选择收藏夹';
    }
    if (_rootMissing) {
      return '找不到上次导入的下载目录，重新导入后再手动选择收藏夹';
    }
    return null;
  }

  /// 同步非 `synced` 状态的人话原因（选夹 / 清除未生效时的提示）。
  String _syncStatusReason(VeneraMatchSyncStatus status) {
    switch (status) {
      case VeneraMatchSyncStatus.noRoot:
        return '没有导入记录（暂存位置为空）';
      case VeneraMatchSyncStatus.rootMissing:
        return '找不到上次导入的下载目录，重新导入后再试';
      case VeneraMatchSyncStatus.skippedEmpty:
        return '还没有可用的导入记录，先重新导入一次再试';
      case VeneraMatchSyncStatus.skippedUnreadable:
        return '未能完整读取导入数据库或目录，已保留现有记录。请检查存储状态后重试。';
      case VeneraMatchSyncStatus.synced:
        return '';
    }
  }

  /// 把选中夹的条目当 favorite 线索刷新进匹配行（89 §14.14）。
  ///
  /// 手动选择是「叠加层」：首次生效前先拍下当前 `favorite_*` 线索备份
  /// （[VeneraManualClueSnapshot]），再用 `syncFromStaging(replaceFavoriteClues: true)`
  /// 把本根线索整体替换为「备份 + 新夹线索」（新夹优先）。这样换夹不会残留旧夹
  /// 独有行的线索，清除时也能按备份回滚导入期的自动线索。
  ///
  /// 只有同步结果真的 `synced` 才提示「线索已刷新」；`noRoot` / `rootMissing` /
  /// `skippedEmpty` 如实提示「未生效」及原因。失败只提示，不撤销已保存 / 展示的
  /// 手动选择（用户可稍后重新选择或清除）。
  ///
  /// 不论成功、未生效还是中途失败，结束时都 `_reload()` 一次：按匹配表现有
  /// 线索重算命中数，不让顶部条停在「命中统计中…」。
  Future<void> _applyManualSelectionClues(
    VeneraDownloadListFolderOption option,
  ) async {
    final root = _rootPath;
    if (root == null || root.isEmpty) {
      if (mounted) setState(() => _manualHitCount = 0);
      return;
    }
    try {
      final List<VeneraManualFolderEntry> entries;
      try {
        entries = await _loadManualFolderEntries(option.folderName);
      } catch (e) {
        if (mounted) _snack('读取「${option.folderName}」里的条目失败：$e');
        return;
      }
      if (!mounted) return;
      final index = buildVeneraManualFolderCoverageIndex(
        folderName: option.folderName,
        entries: entries,
      );
      if (index.isEmpty) {
        _snack('「${option.folderName}」里没有可用作线索的作品');
        return;
      }
      // 首次手动选择：拍下当前线索做基线；同根已有备份（换夹）则复用。
      VeneraManualClueSnapshot? baseline;
      try {
        baseline = await loadVeneraManualClueSnapshot(rootPath: root);
        if (baseline == null) {
          final rows = await _repository.listEntries(rootPath: root);
          baseline = VeneraManualClueSnapshot.fromEntries(
            rootPath: root,
            entries: rows,
            // 记下当时的导入基线指纹：清除回滚前现算对比，不一致说明重导换了基线，
            // 旧快照的线索已过期（⑤-2）。
            marksFingerprint: await _safeMarksFingerprint(),
          );
          await saveVeneraManualClueSnapshot(baseline);
        }
      } catch (e) {
        if (mounted) _snack('记录当前收藏夹线索失败，未刷新线索：$e');
        return;
      }
      if (!mounted) return;
      final coverage = mergeVeneraManualCoverageIndex(
        manualIndex: index,
        baseline: baseline,
      );
      try {
        final sync = widget.syncStaging ?? _defaultSyncStaging;
        final result = await sync(
          rootPath: root,
          coverageIndex: coverage,
          replaceFavoriteClues: true,
        );
        if (!mounted) return;
        if (result.status == VeneraMatchSyncStatus.synced) {
          _snack(
            '已把「${option.folderName}」当作已下载清单'
            '（${option.entryCount} 条），匹配线索已刷新',
          );
        } else {
          _snack('已保存手动选择，但未生效：${_syncStatusReason(result.status)}');
        }
      } catch (e) {
        if (!mounted) return;
        _snack('刷新匹配线索失败：$e');
      }
    } finally {
      // 成功 / 未生效 / 中途失败都重读一次匹配表（顺带重算命中数）。
      await _reload();
    }
  }

  /// 现算当前 marks（导入基线）指纹；读取异常返回 null（不误判为「变了」）。
  ///
  /// `loadVeneraMarks()` 自身失败会返回空 Map 而非抛出，所以「读不到」与
  /// 「确实为空」在它这层不可区分：空 Map 也给出一个合法指纹，两次读取一致即
  /// 视为未变（照旧回滚）。真正抛异常才返回 null，此时调用方按「无法判断」处理。
  Future<String?> _safeMarksFingerprint() async {
    try {
      final load = widget.loadMarks ?? loadVeneraMarks;
      return veneraMarksFingerprint(await load());
    } catch (_) {
      return null;
    }
  }

  /// 线索快照是否已过期：快照记了基线指纹、且与现算指纹都不为空且不同 → 过期。
  ///
  /// 任一为空（旧数据 / 当时没算到 / 现在读不到）→ 无法判断，按现行行为回滚。
  Future<bool> _isClueSnapshotStale(VeneraManualClueSnapshot snapshot) async {
    final recorded = snapshot.marksFingerprint;
    if (recorded == null) return false;
    final current = await _safeMarksFingerprint();
    if (current == null) return false;
    return recorded != current;
  }

  /// 清除手动选择：删 prefs、隐藏顶部条，并按备份回滚 `favorite_*` 线索。
  ///
  /// 没有备份（引导结果页选包内夹只展示 + 保存，从没动过线索）→ 只删选择，
  /// 不动匹配库。有备份 → `replaceFavoriteClues: true` 写回基线；同步失败或
  /// 非 `synced` 时提示「未能恢复」并保留备份（下次选夹 / 再清除时还会用它）。
  /// 回滚前先比基线指纹：选夹后重导 / staging 重建换了 marks → 跳过回滚（⑤-2）。
  Future<void> _clearManualDownloadListSelection() async {
    if (_actionsLocked) return;
    final root = _rootPath;
    setState(() => _manualBusy = true);
    try {
      VeneraManualClueSnapshot? baseline;
      if (root != null && root.isNotEmpty) {
        baseline = await loadVeneraManualClueSnapshot(rootPath: root);
      }
      bool removed;
      try {
        removed = await clearVeneraManualDownloadListSelection(rootPath: root);
      } catch (e) {
        if (mounted) _snack('清除手动选择失败：$e');
        return;
      }
      if (!mounted) return;
      if (!removed) {
        // 存的选择已被别处改掉（例如换了暂存根）：不删别人的，按 prefs 刷新展示。
        final latest = root == null || root.isEmpty
            ? null
            : await loadVeneraManualDownloadListSelection(rootPath: root);
        if (!mounted) return;
        _updateManualSelection(latest);
        _snack('手动选择已在别处更新，已刷新展示');
        await _reload();
        return;
      }
      _updateManualSelection(null);
      if (baseline == null || root == null || root.isEmpty) {
        _snack('已清除手动选择');
        return;
      }
      // 快照过期检测（⑤-2）：选夹后若重导 / staging 重建换了 marks 基线，快照
      // 里的旧线索已不对应当前导入，回滚它会恢复过期线索。基线变了就跳过回滚，
      // 只删选择 + 删快照。指纹拿不到（旧数据 / 读取失败）→ 视为无法判断，照旧回滚。
      if (await _isClueSnapshotStale(baseline)) {
        if (!mounted) return;
        try {
          await clearVeneraManualClueSnapshot();
        } catch (_) {
          // 删不掉快照不影响本次「不回滚」的结果，下次选夹会重拍。
        }
        if (!mounted) return;
        _snack('已清除手动选择；导入基线已变化，旧线索不再回滚');
        await _reload();
        return;
      }
      try {
        final sync = widget.syncStaging ?? _defaultSyncStaging;
        final result = await sync(
          rootPath: root,
          coverageIndex: buildVeneraManualClueSnapshotCoverageIndex(baseline),
          replaceFavoriteClues: true,
          // 回滚按快照行原 directoryName 精确命中，不能让「X」的线索落到「X (1)」。
          exactFavoriteClues: true,
        );
        if (!mounted) return;
        if (result.status == VeneraMatchSyncStatus.synced) {
          try {
            await clearVeneraManualClueSnapshot();
          } catch (_) {
            // 备份删不掉只会让下次选夹沿用旧基线，不影响本次回滚结果。
          }
          if (!mounted) return;
          _snack('已清除手动选择，收藏夹线索已恢复');
        } else {
          _snack(
            '已清除手动选择，但线索未能恢复：${_syncStatusReason(result.status)}',
          );
        }
        await _reload();
      } catch (e) {
        if (!mounted) return;
        _snack('已清除手动选择，但恢复收藏夹线索失败：$e');
      }
    } finally {
      if (mounted) {
        setState(() => _manualBusy = false);
      } else {
        _manualBusy = false;
      }
    }
  }

  /// 顶部「手动选择的已下载清单」紧凑提示条（可「更换」/「清除」）。
  ///
  /// 文案带「收藏夹 N 条 · 命中 M 条」：N = 选中夹的条目数，M = 匹配表里带该夹
  /// 完整线索（`favorite_folder == 夹名`）的下载条目数（现算，见
  /// [countVeneraManualFavoriteHits]）；线索刷新 / 清除重读期间命中数未算出时
  /// 显示「命中统计中…」。
  ///
  /// 为什么收紧：原来正文 + 两个默认尺寸（48 高）文字按钮会把提示条撑成两三行，
  /// 压在分段控件上方抢走列表空间。这里正文允许两行折行、按钮改成 36 高紧凑
  /// 文字按钮并减小外边距，文案保持原样（入口与统计信息都要能读到，不能为了
  /// 短而丢数字）。
  Widget _buildManualSelectionBanner(ThemeData theme) {
    final selection = _manualSelection!;
    final actionsEnabled = !_actionsLocked;
    final hitCount = _manualHitCount;
    final hitLabel = hitCount == null ? '命中统计中…' : '命中 $hitCount 条';
    return Container(
      key: const ValueKey('venera-match-manual-download-list-banner'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      padding: const EdgeInsets.fromLTRB(10, 2, 2, 2),
      decoration: BoxDecoration(
        color: theme.colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.folder_special_outlined,
            size: 16,
            color: theme.colorScheme.onSecondaryContainer,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '手动选择的已下载清单：${selection.folderName}'
              '（收藏夹 ${selection.entryCount} 条 · $hitLabel）',
              key: const ValueKey('venera-match-manual-download-list-text'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSecondaryContainer,
                height: 1.25,
              ),
            ),
          ),
          _compactBannerAction(
            key: const ValueKey('venera-match-manual-download-list-change'),
            label: '更换'.tl,
            onPressed:
                actionsEnabled ? _chooseManualDownloadListFolder : null,
          ),
          _compactBannerAction(
            key: const ValueKey('venera-match-manual-download-list-clear'),
            label: '清除'.tl,
            onPressed:
                actionsEnabled ? _clearManualDownloadListSelection : null,
          ),
        ],
      ),
    );
  }

  /// 横幅里的紧凑文字按钮：保持 [TextButton] 类型（既有测试按类型取
  /// `onPressed` 验禁用态），只缩点击高度 / 内边距，避免撑高整条横幅。
  Widget _compactBannerAction({
    required Key key,
    required String label,
    VoidCallback? onPressed,
  }) {
    return TextButton(
      key: key,
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        textStyle: const TextStyle(fontSize: 12),
      ),
      child: Text(label),
    );
  }

  // ── 构建 ───────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final coveredCount = _counts[VeneraMatchState.covered] ?? 0;
    final uncoveredCount = _counts[VeneraMatchState.uncovered] ?? 0;
    final matchedCount = _counts[VeneraMatchState.matched] ?? 0;
    final ignoredCount = _counts[VeneraMatchState.ignored] ?? 0;
    final total = coveredCount + uncoveredCount + matchedCount + ignoredCount;
    final hasData = _rootPath != null && !_rootMissing && total > 0;
    final showChrome = !_loading && _loadError == null && hasData;

    return Scaffold(
      appBar: AppBar(
        title: Text('venera 导入管理'.tl),
        actions: <Widget>[
          IconButton(
            key: const ValueKey('venera-match-manual-download-list'),
            tooltip: '手动选择已下载清单收藏夹'.tl,
            onPressed: _actionsLocked ? null : _chooseManualDownloadListFolder,
            icon: const Icon(Icons.playlist_add_check_circle_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: <Widget>[
            if (_manualSelection != null) _buildManualSelectionBanner(theme),
            if (_moveController.isRunning) _buildMoveRunningBanner(theme),
            if (showChrome) ...<Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: AnimatedSegmentedControl<VeneraManagementFilter>(
                  segments: <AnimatedSegment<VeneraManagementFilter>>[
                    AnimatedSegment<VeneraManagementFilter>(
                      value: VeneraManagementFilter.covered,
                      label: '覆盖 @count'.tlParams(<String, String>{
                        'count': '$coveredCount',
                      }),
                    ),
                    AnimatedSegment<VeneraManagementFilter>(
                      value: VeneraManagementFilter.uncovered,
                      label: '未覆盖 @count'.tlParams(<String, String>{
                        'count': '$uncoveredCount',
                      }),
                    ),
                    AnimatedSegment<VeneraManagementFilter>(
                      value: VeneraManagementFilter.matched,
                      label: '已匹配 @count'.tlParams(<String, String>{
                        'count': '$matchedCount',
                      }),
                    ),
                  ],
                  selected: _filter,
                  // 读取 / 刷新 / 批量 / 选夹中禁用切换。
                  onChanged:
                      _actionsLocked ? null : (value) => _switchFilter(value),
                  height: 34,
                  fontSize: 12,
                ),
              ),
              Padding(
                // 分段签上已经写着「覆盖 N / 未覆盖 N / 已匹配 N」，这里不再重复
                // 一行「覆盖 N 条 / 未覆盖 M 条」；只保留「已忽略 N 条」入口，
                // 并靠右排布，把原来的两行计数合并成一行。
                padding: const EdgeInsets.fromLTRB(16, 2, 8, 2),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    TextButton(
                      key: const ValueKey('venera-match-ignored'),
                      onPressed: _actionsLocked ? null : _showIgnoredSheet,
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 34),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(fontSize: 12),
                      ),
                      child: Text('已忽略 @count 条'.tlParams(<String, String>{
                        'count': '$ignoredCount',
                      })),
                    ),
                  ],
                ),
              ),
            ],
            if (_notice != null) _buildNotice(theme),
            if (_lastReport != null && !_running) _buildReport(theme),
            if (_running) _buildProgress(theme),
            Expanded(child: _buildBody(theme, hasData)),
            if (showChrome) _buildBatchBar(theme, coveredCount, uncoveredCount),
          ],
        ),
      ),
    );
  }

  Widget _buildNotice(ThemeData theme) {
    return Container(
      key: const ValueKey('venera-match-notice'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        _notice!,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onTertiaryContainer,
        ),
      ),
    );
  }

  /// 后台搬迁进行中的提示条（离开进度页后还能点回进度页看当前进度）。
  Widget _buildMoveRunningBanner(ThemeData theme) {
    return Container(
      key: const ValueKey('venera-move-running-banner'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.sync,
            size: 18,
            color: theme.colorScheme.onPrimaryContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '正在把作品搬到本应用下载目录…'.tl,
              key: const ValueKey('venera-move-running-text'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onPrimaryContainer,
              ),
            ),
          ),
          TextButton(
            key: const ValueKey('venera-move-view-progress'),
            onPressed: () => unawaited(_openMoveProgress()),
            child: Text('查看进度'.tl),
          ),
        ],
      ),
    );
  }

  Widget _buildReport(ThemeData theme) {
    final report = _lastReport!;
    return Container(
      key: const ValueKey('venera-match-report'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(report.summary, style: theme.textTheme.bodySmall),
          ),
          IconButton(
            key: const ValueKey('venera-match-report-close'),
            tooltip: '关闭'.tl,
            icon: const Icon(Icons.close, size: 18),
            onPressed: () => setState(() => _lastReport = null),
          ),
        ],
      ),
    );
  }

  Widget _buildProgress(ThemeData theme) {
    final progress = _progress;
    final total = progress?.total ?? 0;
    final completed = progress?.completed ?? 0;
    final stageText = switch (progress?.stage) {
      VeneraMatchStage.searching => '正在搜索…',
      VeneraMatchStage.fetchingDetails => '正在拉取详情…',
      null => '准备中…',
    };
    return Container(
      key: const ValueKey('venera-match-progress'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '已完成 $completed / $total · $stageText',
                  key: const ValueKey('venera-match-progress-text'),
                  style: theme.textTheme.bodySmall,
                ),
              ),
              TextButton(
                key: const ValueKey('venera-match-cancel'),
                onPressed: _cancelRequested ? null : _cancelBatch,
                child: Text(_cancelRequested ? '正在停止…'.tl : '停止'.tl),
              ),
            ],
          ),
          const SizedBox(height: 2),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: total > 0 ? completed / total : null,
              minHeight: 6,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody(ThemeData theme, bool hasData) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final loadError = _loadError;
    if (loadError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.error_outline, color: theme.colorScheme.error),
              const SizedBox(height: 8),
              Text('读取匹配列表失败'.tl, style: theme.textTheme.titleSmall),
              const SizedBox(height: 6),
              Text(
                loadError,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 12),
              FilledButton(
                key: const ValueKey('venera-match-reload'),
                onPressed: () => _initialize(),
                child: Text('重试'.tl),
              ),
            ],
          ),
        ),
      );
    }
    if (!hasData) {
      final text = _rootMissing
          ? '找不到上次导入的下载目录，暂时没有可匹配的作品。重新导入一次即可恢复。'
          : '还没有可匹配的下载记录。请先在导入指引里选『连同下载目录』导入一次 venera 数据。';
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.inbox_outlined,
                size: 40,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(height: 10),
              Text(
                text,
                key: const ValueKey('venera-match-empty'),
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (_entries.isEmpty) {
      final emptyText = switch (_filter) {
        VeneraManagementFilter.covered => '覆盖档还没有条目',
        VeneraManagementFilter.uncovered => '未覆盖档还没有条目',
        VeneraManagementFilter.matched => '还没有已匹配的条目',
      };
      return Center(
        child: Text(
          emptyText,
          key: const ValueKey('venera-match-empty-state'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _onPullToRefresh,
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 24),
        itemCount: _entries.length,
        separatorBuilder: (context, index) => const Divider(height: 1),
        itemBuilder: (context, index) => _buildEntryTile(_entries[index]),
      ),
    );
  }

  Widget _buildBatchBar(ThemeData theme, int coveredCount, int uncoveredCount) {
    final locked = _actionsLocked;
    // 底部主按钮只对应当前档位：覆盖档只处理覆盖条目、未覆盖档只处理未覆盖
    // 条目；已匹配档没有待匹配项，不显示主匹配按钮。之前固定写「匹配全部
    // 未匹配（covered+uncovered）」会让覆盖档（未覆盖 0）下文案/数字与眼前
    // 条目对不上。批量「全部」仍由 runner / 预检的 allUnmatched 支持，但本页
    // 的按钮按档位走，避免误以为只影响列表里的条目却顺带处理了另一档。
    final ({VeneraMatchBatchScope scope, String label, bool enabled})? primary =
        switch (_filter) {
      VeneraManagementFilter.covered => (
          scope: VeneraMatchBatchScope.covered,
          label: '匹配覆盖档（$coveredCount）',
          enabled: coveredCount > 0,
        ),
      VeneraManagementFilter.uncovered => (
          scope: VeneraMatchBatchScope.uncovered,
          label: '匹配未覆盖档（$uncoveredCount）',
          enabled: uncoveredCount > 0,
        ),
      VeneraManagementFilter.matched => null,
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (_movableEntries.isNotEmpty) ...<Widget>[
            _buildMoveAllButton(),
            const SizedBox(height: 8),
          ] else ...<Widget>[
            _buildMoveEmptyHint(theme),
            const SizedBox(height: 8),
          ],
          if (primary != null || _failedCount > 0)
            Row(
              children: <Widget>[
                if (primary != null)
                  Expanded(
                    child: FilledButton.icon(
                      key: const ValueKey('venera-match-run-all'),
                      onPressed: (locked || !primary.enabled)
                          ? null
                          : () => _runBatch(primary.scope),
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(primary.label),
                    ),
                  ),
                if (primary != null && _failedCount > 0)
                  const SizedBox(width: 8),
                if (_failedCount > 0)
                  OutlinedButton(
                    key: const ValueKey('venera-match-retry-failed'),
                    onPressed: locked
                        ? null
                        : () => _runBatch(VeneraMatchBatchScope.retryFailed),
                    child: Text(
                      '仅重试失败（@count）'.tlParams(<String, String>{
                        'count': '$_failedCount',
                      }),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  /// 「全部搬到本应用下载目录」按钮：只在有可搬条目时显示；批量进行中禁用。
  Widget _buildMoveAllButton() {
    final locked = _actionsLocked || _busyEntryIds.isNotEmpty;
    return FilledButton.tonalIcon(
      key: const ValueKey('venera-move-all'),
      onPressed: locked ? null : _confirmMoveAll,
      icon: const Icon(Icons.drive_file_move_outline, size: 18),
      label: Text(
        '全部搬到本应用下载目录（${_movableEntries.length}）'.tl,
      ),
    );
  }

  /// 没有可搬条目时的说明（不显示可点按钮，避免点了才知道没东西可搬）。
  Widget _buildMoveEmptyHint(ThemeData theme) {
    return Text(
      '没有可搬的条目：只有已匹配到来源、并且作品目录还在 venera 下载目录里的作品才能搬。'.tl,
      key: const ValueKey('venera-move-empty-hint'),
      style: theme.textTheme.bodySmall?.copyWith(
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }

  Widget _buildEntryTile(VeneraMatchEntry entry) {
    final busy = _busyEntryIds.contains(entry.entryId);
    final theme = Theme.of(context);
    // 三层信息各自独占宽度：标题（最多两行，不再被右侧三个操作挤成一两个
    // 词）→ 来源/状态副标题 → 操作行（按钮靠右，行内不再和标题抢横向空间）。
    // 原来 ListTile 把「搬这一条 + 匹配 + 更多」全塞在 trailing，360dp 宽下
    // 目录名只剩很窄一条。
    return Padding(
      key: ValueKey('venera-match-row-${entry.entryId}'),
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            entry.directoryName,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 2),
          Text(
            _subtitleFor(entry),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          _buildTrailing(entry, busy),
        ],
      ),
    );
  }

  Widget _buildTrailing(VeneraMatchEntry entry, bool busy) {
    if (busy) {
      return const Align(
        alignment: Alignment.centerRight,
        child: SizedBox(
          width: 28,
          height: 28,
          child: Padding(
            padding: EdgeInsets.all(4),
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    if (_running) return const SizedBox.shrink();
    final enabled = !_actionsLocked;
    final moveButton = _isEntryMovable(entry)
        ? _rowAction(
            key: ValueKey('venera-move-row-${entry.entryId}'),
            label: '搬这一条'.tl,
            onPressed: enabled ? () => _moveOne(entry) : null,
          )
        : null;

    if (entry.state == VeneraMatchState.matched) {
      return _rowActions(<Widget>[
        if (moveButton != null) moveButton,
        _rowAction(
          key: ValueKey('venera-match-rematch-${entry.entryId}'),
          label: '重新匹配'.tl,
          onPressed: enabled ? () => _rematch(entry) : null,
        ),
        _buildMoreMenu(entry, enabled),
      ]);
    }

    final hasError = entry.lastErrorKind != null;
    return _rowActions(<Widget>[
      if (moveButton != null) moveButton,
      _rowAction(
        key: ValueKey('venera-match-run-${entry.entryId}'),
        label: hasError ? '重试'.tl : '匹配'.tl,
        onPressed: enabled ? () => _matchSingle(entry) : null,
      ),
      _buildMoreMenu(entry, enabled),
    ]);
  }

  /// 操作行：靠右排布、必要时可折行，保证 360dp 窄屏也不和标题抢宽度。
  Widget _rowActions(List<Widget> actions) {
    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 2,
        children: actions,
      ),
    );
  }

  /// 行内紧凑文字按钮（保持 [TextButton] 类型，测试按类型取 `onPressed` 验
  /// 禁用态）；比默认 48 高按钮矮，单行操作区才不会再次把行撑高。
  Widget _rowAction({
    required Key key,
    required String label,
    VoidCallback? onPressed,
  }) {
    return TextButton(
      key: key,
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
        textStyle: const TextStyle(fontSize: 13),
      ),
      child: Text(label),
    );
  }

  Widget _buildMoreMenu(VeneraMatchEntry entry, bool enabled) {
    return PopupMenuButton<_RowMenuAction>(
      key: ValueKey('venera-match-menu-${entry.entryId}'),
      tooltip: '更多'.tl,
      enabled: enabled,
      padding: EdgeInsets.zero,
      onSelected: (action) {
        switch (action) {
          case _RowMenuAction.manual:
            _manualMatch(entry);
          case _RowMenuAction.ignore:
            _ignore(entry);
        }
      },
      itemBuilder: (context) => <PopupMenuEntry<_RowMenuAction>>[
        PopupMenuItem<_RowMenuAction>(
          value: _RowMenuAction.manual,
          child: Text('手动指定'.tl),
        ),
        PopupMenuItem<_RowMenuAction>(
          value: _RowMenuAction.ignore,
          child: Text('不需要匹配'.tl),
        ),
      ],
      child: const Padding(
        padding: EdgeInsets.all(8),
        child: Icon(Icons.more_vert, size: 20),
      ),
    );
  }

  // ── 文案 ──────────────────────────────────────────────────────────────────

  /// 来源 key → 统一的人类可读来源名。
  ///
  /// 同一条目在导入基线里可能是 venera 旧口径 `custom_<key>`（如
  /// `custom_wnacg`），匹配成功后统一详情写回的是 `ComicSource.key`
  /// （`custom_js_<key>`，如 `custom_js_wnacg`）；只按原串查注册表会出现
  /// 「覆盖档显示 custom_wnacg、已匹配档显示绅士漫画」的不一致。
  ///
  /// 顺序：直接按 [ComicSource.find] 查（内置源与已装 JS 源）→ 剥
  /// `custom_js_` / `custom_` 前缀后换 `custom_js_<key>` / `custom_<key>` /
  /// 裸 key 再查一次 → 源已卸载或注册表未装时用
  /// [ComicSourceTypeRegistry.displayNameOf]（持久化索引里记着导入时真名）
  /// 兜底 → 仍认不出才退回原始 key（既有测试环境与未知来源的行为）。
  String _sourceLabel(String? sourceKey) {
    final raw = sourceKey?.trim() ?? '';
    if (raw.isEmpty) return '未知来源';
    final direct = _registeredSourceName(raw);
    if (direct != null) return direct;

    final bare = _bareSourceKey(raw);
    if (bare.isNotEmpty) {
      for (final candidate in <String>[
        '$jsSourceKeyPrefix$bare',
        'custom_$bare',
        bare,
      ]) {
        if (candidate == raw) continue;
        final name = _registeredSourceName(candidate);
        if (name != null) return name;
      }
    }

    try {
      final display = ComicSourceTypeRegistry.displayNameOf(
        SourceTypeDomain.favorite,
        raw.hashCode,
      );
      // 注册表认不出时返回「未知来源(#type)」，不如原始 key 可排查。
      if (!display.startsWith('未知来源')) return display;
    } catch (_) {
      // 注册表 / 索引不可用（测试或未加载）→ 退回原始 key。
    }
    return raw;
  }

  String? _registeredSourceName(String key) {
    try {
      final name = ComicSource.find(key)?.name.trim() ?? '';
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  String _bareSourceKey(String raw) {
    if (raw.startsWith(jsSourceKeyPrefix)) {
      return raw.substring(jsSourceKeyPrefix.length);
    }
    if (raw.startsWith('custom_')) return raw.substring('custom_'.length);
    return raw;
  }

  String _subtitleFor(VeneraMatchEntry entry) {
    switch (entry.state) {
      case VeneraMatchState.matched:
        final name = _sourceLabel(entry.matchedSourceKey ?? entry.baselineSourceKey);
        final id = entry.matchedComicId ?? entry.matchedTarget ?? '';
        final via = switch (entry.matchVia) {
          VeneraMatchVia.covered => '导入来源',
          VeneraMatchVia.auto => '自动搜索',
          VeneraMatchVia.manual => '手动指定',
          VeneraMatchVia.favoriteUpdate => '更新信息同步',
          null => '',
        };
        final buffer = StringBuffer('$name · $id');
        if (via.isNotEmpty) buffer.write(' · $via');
        if (entry.matchVia == VeneraMatchVia.auto && entry.similarity != null) {
          buffer.write(' · 相似度 ${entry.similarity!.toStringAsFixed(2)}');
        }
        if (entry.favoriteWriteState == VeneraFavoriteWriteState.failed) {
          buffer.write(' · 收藏夹未更新');
        }
        if (entry.favoriteWriteState == VeneraFavoriteWriteState.missing) {
          buffer.write(' · 收藏夹里找不到这一条');
        }
        if (entry.lastErrorKind == VeneraMatchOutcome.replayFailed) {
          buffer.write(' · 元数据回放失败');
        }
        return buffer.toString();
      case VeneraMatchState.covered:
        final base = '来源：${_sourceLabel(entry.baselineSourceKey)}';
        if (entry.lastErrorKind != null) return base + _errorSuffix(entry);
        return '$base · 待匹配';
      case VeneraMatchState.uncovered:
        const base = '未匹配到任何源';
        if (entry.lastErrorKind != null) return base + _errorSuffix(entry);
        return base;
      case VeneraMatchState.ignored:
        return '已忽略';
    }
  }

  String _errorSuffix(VeneraMatchEntry entry) {
    final kind = entry.lastErrorKind;
    if (kind == null) return '';
    final message = entry.lastErrorMessage?.trim() ?? '';
    if (message.isEmpty || message == kind.label) return ' · ${kind.label}';
    return ' · $message';
  }
}

/// 默认同步：真实同步器（生产 store / writer）。
///
/// 无 `coverageIndex` 的 warm-up 只对账、不刷新也不清 `favorite_*` 线索；
/// 手动选夹 / 清除回滚时传覆盖索引 + `replaceFavoriteClues: true`（先清旧线索
/// 再按索引回填，89 §14.14）。
Future<VeneraMatchSyncResult> _defaultSyncStaging({
  String? rootPath,
  Map<String, VeneraCoveredItem>? coverageIndex,
  bool replaceFavoriteClues = false,
  bool exactFavoriteClues = false,
}) {
  return VeneraMatchSyncer().syncFromStaging(
    rootPath: rootPath,
    coverageIndex: coverageIndex,
    replaceFavoriteClues: replaceFavoriteClues,
    exactFavoriteClues: exactFavoriteClues,
  );
}

/// 手动选择「已下载清单」收藏夹的弹层（引导结果页与匹配页共用）。
///
/// [options] 是候选夹（夹名 + 条数）：引导结果页传包内收藏夹、匹配页传本地
/// 收藏夹；[currentFolderName] 用来预选当前值。返回选中的候选项；取消 / 关闭
/// 返回 null。
Future<VeneraDownloadListFolderOption?> showVeneraDownloadListFolderPicker(
  BuildContext context, {
  required List<VeneraDownloadListFolderOption> options,
  String? currentFolderName,
  String? description,
}) {
  return showModalBottomSheet<VeneraDownloadListFolderOption>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (sheetContext) => _DownloadListFolderPickerSheet(
      options: options,
      currentFolderName: currentFolderName,
      description: description,
    ),
  );
}

/// 手动选择「已下载清单」收藏夹弹层的本体。
class _DownloadListFolderPickerSheet extends StatefulWidget {
  const _DownloadListFolderPickerSheet({
    required this.options,
    this.currentFolderName,
    this.description,
  });

  final List<VeneraDownloadListFolderOption> options;
  final String? currentFolderName;
  final String? description;

  @override
  State<_DownloadListFolderPickerSheet> createState() =>
      _DownloadListFolderPickerSheetState();
}

class _DownloadListFolderPickerSheetState
    extends State<_DownloadListFolderPickerSheet> {
  String? _selectedFolderName;
  String? _error;

  @override
  void initState() {
    super.initState();
    final current = widget.currentFolderName;
    if (current != null &&
        widget.options.any((option) => option.folderName == current)) {
      _selectedFolderName = current;
    }
  }

  void _confirm() {
    final selected = _selectedFolderName;
    for (final option in widget.options) {
      if (option.folderName == selected) {
        Navigator.of(context).pop(option);
        return;
      }
    }
    setState(() => _error = '请选择一个收藏夹');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final options = widget.options;
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Text(
                  '手动选择已下载清单收藏夹'.tl,
                  style: theme.textTheme.titleMedium,
                ),
              ),
              if (widget.description != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Text(
                    widget.description!.tl,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              if (options.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                  child: Text(
                    '没有可选的收藏夹'.tl,
                    key: const ValueKey('venera-manual-folder-empty'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: options.length,
                    itemBuilder: (context, index) {
                      final option = options[index];
                      final selected = _selectedFolderName == option.folderName;
                      return ListTile(
                        key: ValueKey(
                          'venera-manual-folder-option-${option.folderName}',
                        ),
                        dense: true,
                        selected: selected,
                        leading: Icon(
                          selected
                              ? Icons.radio_button_checked
                              : Icons.radio_button_unchecked,
                          size: 20,
                        ),
                        title: Text(
                          option.folderName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text('${option.entryCount} 条'),
                        onTap: () => setState(() {
                          _selectedFolderName = option.folderName;
                          _error = null;
                        }),
                      );
                    },
                  ),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                  child: Text(
                    _error!,
                    key: const ValueKey('venera-manual-folder-error'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 16, 8),
                child: Row(
                  children: <Widget>[
                    TextButton(
                      key: const ValueKey('venera-manual-folder-cancel'),
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(options.isEmpty ? '关闭'.tl : '取消'.tl),
                    ),
                    const Spacer(),
                    if (options.isNotEmpty)
                      FilledButton(
                        key: const ValueKey('venera-manual-folder-confirm'),
                        onPressed: _confirm,
                        child: Text('使用这个收藏夹'.tl),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 「已忽略 N 条」弹层：列出 ignored 条目，可逐条「重新加入匹配」。
class _IgnoredSheet extends StatefulWidget {
  const _IgnoredSheet({
    required this.repository,
    required this.runner,
    required this.rootPath,
    required this.onChanged,
  });

  final VeneraMatchRepository repository;
  final VeneraMatchRunner runner;
  final String rootPath;
  final Future<void> Function() onChanged;

  @override
  State<_IgnoredSheet> createState() => _IgnoredSheetState();
}

class _IgnoredSheetState extends State<_IgnoredSheet> {
  List<VeneraMatchEntry>? _entries;
  String? _error;
  final Set<String> _busy = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final rows = await widget.repository.listEntries(
        rootPath: widget.rootPath,
        state: VeneraMatchState.ignored,
      );
      if (!mounted) return;
      setState(() {
        _entries = rows;
        _error = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = '$error');
    }
  }

  Future<void> _restore(VeneraMatchEntry entry) async {
    if (_busy.contains(entry.entryId)) return;
    setState(() => _busy.add(entry.entryId));
    try {
      await widget.runner.restoreIgnored(
        rootPath: widget.rootPath,
        entryId: entry.entryId,
      );
      await widget.onChanged();
    } catch (_) {
      // 恢复失败保留在列表里，用户可再点。
    }
    if (!mounted) return;
    setState(() => _busy.remove(entry.entryId));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final entries = _entries;
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text('已忽略'.tl, style: theme.textTheme.titleMedium),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(20),
                  child: Text('读取失败：$_error'),
                )
              else if (entries == null)
                const Padding(
                  padding: EdgeInsets.all(20),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (entries.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                  child: Text('没有已忽略的条目'.tl),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: entries.length,
                    separatorBuilder: (context, index) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final entry = entries[index];
                      final busy = _busy.contains(entry.entryId);
                      return ListTile(
                        key: ValueKey('venera-ignored-row-${entry.entryId}'),
                        title: Text(
                          entry.directoryName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: busy
                            ? const SizedBox(
                                width: 24,
                                height: 24,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : TextButton(
                                key: ValueKey(
                                  'venera-ignored-restore-${entry.entryId}',
                                ),
                                onPressed: () => _restore(entry),
                                child: Text('重新加入匹配'.tl),
                              ),
                      );
                    },
                  ),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}
