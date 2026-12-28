/// 探索统一结果页。
///
/// 榜单 / 最新 / 分类结果 / 分区更多 / 集合详情 / 随机 / 标签搜索都用这一个页面，
/// 只换 [ExploreEntry] 与初始选项/分类目标。因此"榜单选项在前、分类入口可达、
/// 追加失败保留内容、切期重置滚动"这些行为只有一份实现。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/components/batch_download_operation_queue.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/pages/online_common/blocked_comic_placeholder.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/pages/explore/explore_common.dart';
import 'package:picakeep/pages/explore/explore_list_controller.dart';
import 'package:picakeep/pages/explore/explore_route_scope.dart';
import 'package:picakeep/pages/online_comic/online_source_diagnostics.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';

class ExploreResultPage extends StatefulWidget {
  const ExploreResultPage({
    super.key,
    required this.sourceKey,
    required this.entryId,
    this.options = ExploreOptions.none,
    this.category,
    this.categoryId,
    this.title,
    @visibleForTesting this.batchDownloadEntryBuilder,
  });

  final String sourceKey;
  final String entryId;
  final ExploreOptions options;
  final ExploreCategoryTarget? category;
  final String? categoryId;

  /// 页面标题；为空时用入口 label。
  final String? title;
  @visibleForTesting
  final OnlineBatchDownloadEntryBuilder? batchDownloadEntryBuilder;

  @override
  State<ExploreResultPage> createState() => _ExploreResultPageState();
}

class _ExploreResultPageState extends State<ExploreResultPage>
    with WidgetsBindingObserver, ExploreRouteRestoreMixin<ExploreResultPage> {
  final _scrollController = ScrollController();
  final _batchDownloadSession = BatchDownloadSession();
  final _operationQueue = OperationQueueController();
  final _queueHighlight = OperationQueueHighlightController();
  final _queueToast = OperationQueueToastController();
  final _queueTargetKeys = OperationQueueTargetKeys();
  final _pendingBatchKeys = <String>{};
  final _batchRequestVersions = <String, int>{};
  int _batchContextGeneration = 0;
  ExploreListController? _controller;

  /// 最近一次渲染的列表条目：点击队列通知时按 session key 反查 index，
  /// 懒加载列表里未构建的条目只能靠这份数据算滚动位置（53 号计划 D2）。
  List<ExploreListItem> _lastRenderedItems = const <ExploreListItem>[];

  late ExploreOptions _options = widget.options;
  String? _error;

  ComicSource? get _source => ComicSource.find(widget.sourceKey);

  @override
  void initState() {
    super.initState();
    QueryCollections.changes.addListener(_applyBlocking);
    tagTranslationChanges.addListener(_applyBlocking);
    ComicSource.availabilityChanges.addListener(_onAvailabilityChanged);
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_handleScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.removeListener(_handleScroll);
    _scrollController.dispose();
    _controller?.releaseSession();
    _controller?.dispose();
    _operationQueue.dispose();
    _queueHighlight.dispose();
    _queueToast.dispose();
    _batchDownloadSession.dispose();
    QueryCollections.changes.removeListener(_applyBlocking);
    tagTranslationChanges.removeListener(_applyBlocking);
    ComicSource.availabilityChanges.removeListener(_onAvailabilityChanged);
    super.dispose();
  }

  void _applyBlocking() {
    _controller?.applyBlockingResolver(buildExploreBlockingResolver());
    if (mounted) setState(() {});
  }

  void _onAvailabilityChanged() {
    unawaited(_verifyContext());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_verifyContext());
    }
  }

  /// 从详情页 / 侧栏设置返回、重新成为当前路由时核对上下文。
  @override
  void onExploreRouteRestored() {
    unawaited(_verifyContext());
    if (_batchDownloadSession.isActive &&
        _batchDownloadSession.selectedCount == 0 &&
        _pendingBatchKeys.isEmpty) {
      _clearBatchSelection();
    }
  }

  /// 账号 / 站点变化时失效并重载；卡片与屏蔽设置变化只重算现有条目。
  Future<void> _verifyContext() async {
    final bindings = ExploreBindings.instance;
    if (bindings == null || !mounted) return;
    final previousSession = _controller;
    final changed = bindings.refreshContext();
    if (changed.contains(widget.sourceKey)) {
      _clearBatchSelection();
      previousSession?.releaseSession();
      previousSession?.dispose();
      _controller = null;
      await _start();
      return;
    }
    // 屏蔽/卡片设置：保留已加载内容，只重算展示。
    _controller?.applyBlockingResolver(buildExploreBlockingResolver());
  }

  Future<void> _start() async {
    if (!mounted) return;
    final registry = ExploreBindings.instance?.registry;
    if (registry == null) {
      setState(() => _error = '探索能力尚未初始化');
      return;
    }
    final descriptor = registry.describe(widget.sourceKey);
    if (descriptor == null) {
      setState(() => _error = '未知的探索源：${widget.sourceKey}');
      return;
    }
    final entry = descriptor.entryById(widget.entryId);
    if (entry == null) {
      setState(() => _error = '该源没有入口：${widget.entryId}');
      return;
    }
    final source = _source;
    if (source == null) {
      setState(() => _error = '源未注册：${widget.sourceKey}');
      return;
    }
    // 未登录源不发无效请求。
    if (descriptor.requiresLogin && !source.isLoggedIn) {
      setState(() => _error = null);
      return;
    }

    final options = entry.options.isEmpty
        ? ExploreOptions.none
        : (_options.isEmpty
            ? ExploreOptions.single(entry.defaultOptionIdOrFirst!)
            : _options);

    final controller = ExploreListController(
      registry: registry,
      sourceKey: widget.sourceKey,
      entryId: entry.id,
      sessionId: registry.createSession(),
      blockingResolver: buildExploreBlockingResolver(),
    );
    _controller?.releaseSession();
    _controller?.dispose();
    _controller = controller;
    controller.addListener(_onControllerChanged);
    _options = options;
    setState(() => _error = null);
    await controller.load(
      options: options,
      category: widget.category,
      categoryId: widget.categoryId,
      clearCategory: widget.category == null,
    );
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  void _handleScroll() {
    final controller = _controller;
    if (controller == null) return;
    final state = controller.state;
    if (state.loading ||
        state.loadingMore ||
        !state.hasMore ||
        state.items.every((item) => item.isBlocked)) {
      return;
    }
    if (state.moreError != null) return; // 不连续重试同一失败页
    final pos = _scrollController.position;
    // 下拉刷新时不同时触发续页；短列表由页尾按钮继续加载。
    if (pos.pixels <= 0) return;
    if (pos.pixels >= pos.maxScrollExtent - 420) {
      unawaited(controller.loadMore());
    }
  }

  Future<void> _changeOption(String optionId) async {
    final controller = _controller;
    if (controller == null || optionId == _options.first) return;
    _clearBatchSelection();
    _options = ExploreOptions.single(optionId);
    _resetScrollToTop();
    await controller.load(
      options: _options,
      category: widget.category,
      categoryId: widget.categoryId,
      clearCategory: widget.category == null,
    );
  }

  void _resetScrollToTop() {
    if (!_scrollController.hasClients) return;
    if (_scrollController.position.pixels == 0) return;
    _scrollController.jumpTo(0);
  }

  Future<void> _refresh() async {
    _clearBatchSelection();
    _resetScrollToTop();
    ExploreBindings.instance?.refreshContext();
    // 刷新创建自己的新会话，兼容 TTL 过期，并保留当前榜期和分类/期号目标。
    await _start();
  }

  @override
  Widget build(BuildContext context) {
    final registry = ExploreBindings.instance?.registry;
    final descriptor = registry?.describe(widget.sourceKey);
    final entry = descriptor?.entryById(widget.entryId);
    final source = _source;
    final needsLogin =
        (descriptor?.requiresLogin ?? true) && !(source?.isLoggedIn ?? false);

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title ?? entry?.label ?? '探索'),
        actions: [
          if (entry?.supportsRefresh ?? false)
            IconButton(
              tooltip: entry?.singlePage == true ? '换一批' : '刷新',
              icon: const Icon(Icons.refresh),
              onPressed: needsLogin ? null : _refresh,
            ),
        ],
      ),
      body: BatchDownloadOperationQueueBinding(
        session: _batchDownloadSession,
        queue: _operationQueue,
        child: OperationQueueFeedbackHostFromApp(
          controller: _operationQueue,
          toastController: _queueToast,
          bottomOffset: 12,
          includeSafeArea: false,
          onTapTask: _handleQueueTaskTap,
          child: _buildBody(context, descriptor, entry, needsLogin),
        ),
      ),
      bottomNavigationBar: BatchDownloadActionBar(
        session: _batchDownloadSession,
        onCancel: _clearBatchSelection,
        onDownload: _enqueueBatchSelection,
        disableDownloadWhileResolving: true,
        disableLegacyFeedback: true,
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    ExploreSourceDescriptor? descriptor,
    ExploreEntry? entry,
    bool needsLogin,
  ) {
    if (_error != null) {
      return exploreErrorView(
        error: _error!,
        onRetry: _start,
      );
    }
    if (descriptor == null || entry == null) {
      return const Center(child: Text('该入口不可用'));
    }
    if (needsLogin) {
      return exploreLoginRequiredView(
        sourceName: descriptor.name,
        onManageAccounts: _openAccounts,
      );
    }
    final controller = _controller;
    if (controller == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final state = controller.state;
    _lastRenderedItems = state.items;
    final source = _source!;

    return CoverMotionPageHost(
      itemScopeKey: Object.hash(
        widget.sourceKey,
        widget.entryId,
        _options,
        Object.hashAll(state.items.map((item) => item.comic.id)),
      ),
      child: Column(
        children: [
          // 榜单选项、分类入口都放在列表**之前**（不能被无限列表压到底部）。
          if (entry.options.isNotEmpty)
            exploreOptionBar(
              options: entry.options,
              selectedId: state.optionId ?? entry.defaultOptionIdOrFirst,
              onSelected: (id) => unawaited(_changeOption(id)),
            ),
          if (entry.description.isNotEmpty)
            exploreHintBar(context, entry.description),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _refresh,
              child: _buildList(context, source, state),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildList(
    BuildContext context,
    ComicSource source,
    ExploreListState state,
  ) {
    final controller = _controller!;
    if (state.loading) {
      return _buildStatusList(
        const Center(child: CircularProgressIndicator()),
      );
    }
    final error = state.error;
    if (error != null) {
      // 列表加载失败（断网/限流/接口失效）走统一中文映射 + 网页排查；
      // 未登记诊断能力的源由 helper 原样回退，外观不变。
      return _buildStatusList(
        exploreListErrorView(
          sourceKey: widget.sourceKey,
          error: error,
          onRetry: _refresh,
          context: context,
        ),
      );
    }
    if (!state.hasVisibleItems && !state.hasMore) {
      return _buildStatusList(const Center(child: Text('没有内容')));
    }

    final items = state.items;
    return ListView.builder(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(vertical: 8),
      // 过滤后全空但仍有下一页时，页尾保留"继续加载"入口。
      itemCount: items.length + 1,
      itemBuilder: (context, index) {
        if (index >= items.length) {
          return _buildFooter(context, controller, state);
        }
        final item = items[index];
        if (item.blockedBy == blockingTranslationPending) {
          return const TagBlockingPendingPlaceholder();
        }
        if (item.isBlocked && readHideBlockedComics()) {
          return const SizedBox.shrink();
        }
        if (item.isBlocked) return const BlockedComicPlaceholder();
        final comic = item.comic;
        final key = _batchKey(source, comic);
        final card = OnlineComicListItem(
          source: source,
          comic: comic,
          requestCategory: source.key == 'pixiv'
              ? CoverOwnerKind.illustrationExplore
              : CoverOwnerKind.comicExplore,
          onTap: () {
            if (_batchDownloadSession.isActive) {
              _toggleBatchSelection(source, comic);
            } else if (source.key == 'pixiv') {
              _openComic(source, comic);
            } else {
              openOnlineComic(context, source, comic);
            }
          },
          onLongPress: () => _toggleBatchSelection(source, comic),
          onBatchDownload: () => _toggleBatchSelection(source, comic),
          highlighted: item.isBlocked,
          trailing: item.isBlocked ? Text('已屏蔽：${item.blockedBy}') : null,
        );
        // 探索结果列表：`OnlineComicListItem` 根即 `DownloadedComicTile`，
        // 详细档框贴 `InkWell(12)`、简略档内缩贴 `Material(8)`；
        // 档位判定与卡片同源（设置可随时切换，所以逐 build 计算）。
        final coverGeometry = SelectionCoverGeometry.forListTile(
          detailed: downloadedTileIsDetailedMode,
        );
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: AnimatedBuilder(
            animation: _batchDownloadSession,
            child: OperationQueueItemHighlight(
              key: _queueTargetKeys.keyFor(key),
              controller: _queueHighlight,
              targetKey: key,
              radius: coverGeometry.radius,
              inset: coverGeometry.inset,
              child: card,
            ),
            builder: (context, child) => BatchDownloadSelectionMarker(
              selected: _batchDownloadSession.contains(key),
              inset: coverGeometry.inset,
              radius: coverGeometry.radius,
              coverKey: kBatchDownloadSelectionCoverKey,
              child: child!,
            ),
          ),
        );
      },
    );
  }

  String _batchKey(ComicSource source, BaseComic comic) =>
      '${source.key}:${comic.id}';

  void _clearBatchSelection() {
    _batchContextGeneration++;
    for (final key in _pendingBatchKeys) {
      _batchRequestVersions[key] = (_batchRequestVersions[key] ?? 0) + 1;
    }
    _pendingBatchKeys.clear();
    _batchDownloadSession.cancel();
  }

  bool _isBatchRequestCurrent({
    required String key,
    required int requestVersion,
    required int contextGeneration,
    required ExploreListController? controller,
    required ComicSource source,
    required int sourceGeneration,
    required Object? account,
    required ExploreOptions options,
  }) =>
      mounted &&
      _batchDownloadSession.isActive &&
      TickerMode.valuesOf(context).enabled &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      _pendingBatchKeys.contains(key) &&
      _batchRequestVersions[key] == requestVersion &&
      _batchContextGeneration == contextGeneration &&
      identical(controller, _controller) &&
      identical(source, _source) &&
      source.onlineGeneration == sourceGeneration &&
      source.isEnabled &&
      (!source.requiresLogin || source.isLoggedIn) &&
      source.data['token'] == account &&
      _options == options;

  Future<void> _toggleBatchSelection(
    ComicSource source,
    BaseComic comic,
  ) async {
    if (_batchDownloadSession.isSubmitting) return;
    final key = _batchKey(source, comic);
    if (_batchDownloadSession.contains(key)) {
      if (_pendingBatchKeys.remove(key)) {
        _batchRequestVersions[key] = (_batchRequestVersions[key] ?? 0) + 1;
      }
      _batchDownloadSession.remove(key);
      return;
    }

    final controller = _controller;
    final options = _options;
    final contextGeneration = _batchContextGeneration;
    final sourceGeneration = source.onlineGeneration;
    final account = source.data['token'];
    final requestVersion = (_batchRequestVersions[key] ?? 0) + 1;
    _batchRequestVersions[key] = requestVersion;
    _pendingBatchKeys.add(key);
    final selectionContext = context;
    final selected = _batchDownloadSession.select(
      key: key,
      title: comic.title,
      prepare: (sessionIsCurrent) async {
        bool isCurrent() =>
            sessionIsCurrent() &&
            _isBatchRequestCurrent(
              key: key,
              requestVersion: requestVersion,
              contextGeneration: contextGeneration,
              controller: controller,
              source: source,
              sourceGeneration: sourceGeneration,
              account: account,
              options: options,
            );

        void discardIfStale() {
          if (sessionIsCurrent()) _batchDownloadSession.remove(key);
        }

        try {
          if (!mounted || !isCurrent()) {
            discardIfStale();
            return null;
          }
          final builder = widget.batchDownloadEntryBuilder;
          final plan = builder == null
              ? await prepareOnlineBatchDownloadPlan(
                  source: source,
                  comic: comic,
                  key: key,
                  isCurrent: isCurrent,
                )
              // ignore: use_build_context_synchronously
              : await builder(selectionContext, source, comic, key).then(
                  (entry) =>
                      entry == null ? null : readyBatchDownloadPlan(entry),
                );
          if (!isCurrent()) {
            discardIfStale();
            return null;
          }
          if (plan == null) {
            return null;
          }
          return plan;
        } catch (error) {
          if (!isCurrent()) {
            discardIfStale();
          }
          rethrow;
        } finally {
          if (mounted && _batchRequestVersions[key] == requestVersion) {
            setState(() => _pendingBatchKeys.remove(key));
          }
        }
      },
    );
    if (!selected && mounted && _batchRequestVersions[key] == requestVersion) {
      setState(() => _pendingBatchKeys.remove(key));
    }
  }

  Future<void> _enqueueBatchSelection() async {
    // 53 号计划 C4/C6：逐条准备/提交反馈由 `BatchDownloadOperationQueueBinding`
    // 投影；页面不再弹旧的汇总 SnackBar，避免同屏双通道。
    await _batchDownloadSession.enqueueAll(context: context);
  }

  /// 点击队列条目：先弹轻提示（失败带原因），再做页内定位 + 呼吸闪烁。
  void _handleQueueTaskTap(OperationQueueTask task) {
    final detail = task.detail;
    _queueToast.show(
      detail == null || detail.isEmpty ? task.text : '${task.text} · $detail',
      task.status,
    );
    final key = task.targetKey;
    if (key == null) return;
    unawaited(_revealBatchItem(key));
  }

  /// 把 session key 定位到定高列表条目（53 号计划 D2）。
  ///
  /// 起始 offset 12 = ListView 上下 padding 8 + item 外层 vertical 4；之后按
  /// 目标之前的条目高度累加。目标之前若存在屏蔽/翻译占位（高度不固定），
  /// 放弃精确 offset 交给 [revealLazyItem] 估算 + 微调。
  Future<bool> _revealBatchItem(String sessionKey) async {
    if (!mounted) return false;
    final source = _source;
    if (source == null) return false;
    final items = _lastRenderedItems;
    final index = items.indexWhere(
      (item) => _batchKey(source, item.comic) == sessionKey,
    );
    if (index < 0) return false;

    var exactOffset = 12.0;
    var exact = true;
    for (var i = 0; i < index; i++) {
      final item = items[i];
      if (item.blockedBy != null) {
        exact = false;
        break;
      }
      exactOffset += onlineComicHeight(context, item.comic) + 8;
    }

    final revealed = await revealLazyItem(
      controller: _scrollController,
      index: index,
      itemCount: items.length,
      exactOffset: exact ? exactOffset : null,
      targetKey: sessionKey,
      isVisible: () => _queueTargetKeys.isBuilt(sessionKey),
      contextOf: () => _queueTargetKeys.contextFor(sessionKey),
    );
    // 目标可能在滚动帧内才完成构建；等这一帧结束再发 token，避免高亮层
    // 的 State 在 flash 之后才 init（S6 规定首次构建不补播）。
    await SchedulerBinding.instance.endOfFrame;
    _queueHighlight.flash(sessionKey);
    return revealed;
  }

  Future<void> _openComic(ComicSource source, BaseComic comic) async {
    final controller = _controller;
    if (controller == null) return;
    final options = _options;
    final account = pixivDetailAccountIdentity(source);
    Iterable<BaseComic> visible() => controller.state.items
        .where((item) => !(item.isBlocked && readHideBlockedComics()))
        .map((item) => item.comic);
    final session = PixivDetailSession(
      scope: PixivDetailScope.recommendation,
      entries: visible().map((item) => onlinePixivDetailEntry(source, item)),
      hasMore: controller.state.hasMore,
      ownerIsCurrent: () =>
          mounted &&
          identical(controller, _controller) &&
          options == _options &&
          account == pixivDetailAccountIdentity(source),
      loadMore: () async {
        await controller.loadMore();
        if (controller.state.moreError != null) {
          throw StateError(controller.state.moreError!.message);
        }
        return PixivDetailBatch(
          visible().map((item) => onlinePixivDetailEntry(source, item)),
          hasMore: controller.state.hasMore,
          allowEmptyContinuation: controller.state.hasMore,
        );
      },
    );
    await openOnlineComic(context, source, comic, detailSession: session);
    if (mounted) await _verifyContext();
  }

  /// 空、错误和加载态也提供一个占满剩余高度的可下拉滚动区域。
  Widget _buildStatusList(Widget child) {
    return CustomScrollView(
      controller: _scrollController,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverFillRemaining(hasScrollBody: false, child: child),
      ],
    );
  }

  /// 分页/列表错误的中文映射；未登记诊断能力的源返回 null（保持原文案）。
  OnlineSourceError? _mappedListError(ExploreError error) {
    if (!hasOnlineSourceDiagnostics(widget.sourceKey)) return null;
    return onlineSourceErrorFromExplore(
      sourceKey: widget.sourceKey,
      context: OnlineSourceErrorContext.list,
      error: error,
    );
  }

  Widget _buildFooter(
    BuildContext context,
    ExploreListController controller,
    ExploreListState state,
  ) {
    final moreError = state.moreError;
    if (moreError != null) {
      // `expiredContinuation` 的「从头刷新」语义在下方 restart 判定里，映射只换文案。
      final mapped = _mappedListError(moreError);
      // 与初始列表/分区/概览页脚同一判断（行动集合 + URL），防三入口漂移。
      final canOpenWeb =
          mapped != null && exploreErrorHasWebDiagnostics(mapped);
      final diagnosticUrl = mapped?.diagnosticUrl;
      final restart = moreError.code == ExploreErrorCode.expiredContinuation ||
          controller.nextToken == null;
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Text(
              mapped?.message ?? moreError.message,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 8),
            // 网络错误重试原 token；过期或已停止的分页必须从头刷新。
            Wrap(spacing: 8, runSpacing: 4, children: [
              OutlinedButton.icon(
                onPressed: () => unawaited(
                  restart ? _refresh() : controller.loadMore(),
                ),
                icon: const Icon(Icons.refresh),
                label: Text(restart ? '从头刷新' : '重试'),
              ),
              if (canOpenWeb)
                TextButton(
                  onPressed: () => unawaited(openOnlineSourceWebDiagnostics(
                      context, diagnosticUrl!)),
                  child: const Text('网页排查'),
                ),
            ]),
          ],
        ),
      );
    }
    if (state.loadingMore) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (state.hasMore) {
      // 短列表没填满屏幕也能点；不只依赖滚动事件。
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Center(
          child: OutlinedButton(
            onPressed: () => unawaited(controller.loadMore()),
            child: const Text('加载更多'),
          ),
        ),
      );
    }
    return const SizedBox(height: 24);
  }

  Future<void> _openAccounts() async {
    if (!mounted) return;
    // 复用账号容器；它返回的 Future 在整个容器关闭时完成。
    await showExploreAccountsPage(context);
    if (!mounted) return;
    ExploreBindings.instance?.refreshContext();
    await _start();
  }
}
