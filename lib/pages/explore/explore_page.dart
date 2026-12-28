/// Exploration keeps each visited source and entry alive until this page closes.
library;

import 'dart:async';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/components/batch_download_operation_queue.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/components/pixiv_bookmark_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/pages/online_common/blocked_comic_placeholder.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustWaterfallColumnsSettingIndex, normalizeIllustWaterfallColumns;
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/explore/explore_selection_state.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/explore/explore_snapshot_store.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/explore/explore_category_panel.dart';
import 'package:picakeep/pages/explore/explore_common.dart';
import 'package:picakeep/pages/explore/explore_list_controller.dart';
import 'package:picakeep/pages/explore/explore_keep_alive_switcher.dart';
import 'package:picakeep/pages/explore/explore_result_page.dart';
import 'package:picakeep/pages/explore/explore_route_scope.dart';
import 'package:picakeep/pages/explore/explore_source_pager.dart';
import 'package:picakeep/pages/online_comic/online_source_diagnostics.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/online_recommendation_card.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart' show ComicSourcePagesSettingsPage;

enum ExploreTabKind { recommend, ranking, category }

/// 当前档位是否就是 `'2'`（重启后仍保持）。落盘快照的**读写两侧**都以本判定为准。
///
/// 刻意不像 `exploreCachePolicyKeepsAlive` 那样把 `'1'` 也算进来：`'1'` 的契约是
/// "应用运行期间保持"，重启后必须重拉。若读侧跟着 `keepsAlive` 放行，档位 `'1'`
/// 重启后会拿上次进程落盘的快照顶上首次加载，直接违背该档位的产品语义。
///
/// 定义在文件级而不是某个 State 里，是因为两个 State 都要用：页级
/// `_ExplorePageState._onCachePolicyChanged`（切走该档位时清盘）与
/// `_ExploreFeedState`（首次加载读、加载完成写）。放其中一边、另一边抄一份，
/// 正是本计划要消灭的那类"两份算法"。
bool _snapshotPolicyIsPersistent() =>
    normalizeExploreCachePolicy(
        exploreCachePolicySettingIndex < appdata.settings.length
            ? appdata.settings[exploreCachePolicySettingIndex]
            : null) ==
    exploreCachePolicyPersistent;

String? _sessionSourceKey;
ExploreTabKind _sessionKind = ExploreTabKind.recommend;

class ExplorePage extends StatefulWidget {
  const ExplorePage({
    super.key,
    @visibleForTesting this.batchDownloadEntryBuilder,
  });

  @visibleForTesting
  final OnlineBatchDownloadEntryBuilder? batchDownloadEntryBuilder;

  @override
  State<ExplorePage> createState() => _ExplorePageState();
}

class _ExplorePageState extends State<ExplorePage>
    with WidgetsBindingObserver, ExploreRouteRestoreMixin<ExplorePage> {
  final _visited = <String>{};
  final _sourceKinds = <String, ExploreTabKind>{};
  final _sourceContexts = <String, (String, bool)>{};
  final _sourcePanes = <String, _SourceExplorePane>{};
  final _batchDownloadSession = BatchDownloadSession();
  final _operationQueue = OperationQueueController();
  final _queueHighlight = OperationQueueHighlightController();
  final _queueToast = OperationQueueToastController();
  final _queueTargetKeys = OperationQueueTargetKeys();

  /// 通知点击后的定位请求：由页面转发给当前激活的 `_ExploreFeed`。
  ///
  /// 键 = `BatchDownloadSession` 的 session key（`sourceKey:comicId`）；token 每次
  /// 点击递增，feed 只在 token 变化时处理，避免重建/切页时重复滚动。
  final _queueReveal = ValueNotifier<({String key, int token})?>(null);
  int _queueRevealSequence = 0;
  final _pendingBatchKeys = <String>{};
  final _batchRequestVersions = <String, int>{};
  int _batchContextGeneration = 0;
  bool? _wasBatchPaneActive;
  List<String> _sourceProjection = const [];
  int _displayRevision = 0;
  String? _sourceKey;
  ExploreTabKind _kind = _sessionKind;

  @override
  void initState() {
    super.initState();
    ComicSource.availabilityChanges.addListener(_verifyContext);
    exploreCachePolicyVersion.addListener(_onCachePolicyChanged);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ComicSource.availabilityChanges.removeListener(_verifyContext);
    exploreCachePolicyVersion.removeListener(_onCachePolicyChanged);
    _operationQueue.dispose();
    _queueHighlight.dispose();
    _queueToast.dispose();
    _queueReveal.dispose();
    _batchDownloadSession.dispose();
    super.dispose();
  }

  /// 缓存档位被改：把页内已积累的会话丢弃，让新档位从下一次进入开始生效。
  ///
  /// **刻意不 `setState` / 不 `_displayRevision++`**：改档发生在设置页，用户返回
  /// 探索页时正看着当前内容，就地清屏重拉是明显的倒退。真正的"关闭"语义由主 tab
  /// 宿主承担（`MainPaneHost.keepAlive == false` ⇒ 切走即销毁），本页只需要丢掉
  /// 自己攒下的 pane 缓存，避免旧档位的产物越过一次页面重建继续存在。
  void _onCachePolicyChanged() {
    if (!mounted) return;
    if (!_keepsExplorePanes) {
      _clearBatchSelection();
      _sourcePanes.clear();
      _visited.clear();
    }
    // 落盘快照只在档位 `'2'` 有意义。档位不再是 `'2'` 时立刻清掉，
    // 否则下次回到 `'2'`（甚至只是本档位被别的会话改过）会拿上次的陈旧
    // 内容顶上首次加载——那是"用户已经明确关掉跨重启保持"之后不该发生的事。
    //
    // 用**当前档位**判断而非"旧档位"，因此重复通知是幂等的；实际写盘放在
    // 微任务里，监听器内不做 I/O（改档发生在设置页，不该被一次目录删除卡住）。
    if (!_snapshotPolicyIsPersistent()) {
      unawaited(Future<void>.microtask(ExploreSnapshotStore.instance.clearAll));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _verifyContext();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final routeIsCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final tickersEnabled = TickerMode.valuesOf(context).enabled;
    if (_wasBatchPaneActive == true && routeIsCurrent && !tickersEnabled) {
      _clearBatchSelection();
    }
    _wasBatchPaneActive = routeIsCurrent && tickersEnabled;
  }

  @override
  void onExploreRouteRestored() {
    _verifyContext();
    if (_batchDownloadSession.isActive &&
        _batchDownloadSession.selectedCount == 0 &&
        _pendingBatchKeys.isEmpty) {
      _clearBatchSelection();
    }
  }

  /// 上下文核对：只在**身份/站点真的变了**时丢弃对应源的已加载内容。
  ///
  /// 三条触发通路共用本函数（`ComicSource.availabilityChanges`、App `resumed`、
  /// `onExploreRouteRestored`），所以分流只有这一处 —— 分散改会出现"刚设完又被清"。
  ///
  /// **红线：保活 ≠ 永不清。** 登录态/站点指纹变化时该源**必须**清（否则切了账号
  /// 还显示上一个账号的内容，是隐私与正确性问题，优先于保活）。因此：
  /// - 档位 `'0'`（关闭）：维持改动前的无条件清空；
  /// - 档位 `'1'`/`'2'`：只清 [refreshContext] 报告**真正变化**的源，其余 pane 保留。
  ///
  /// 变化过的源即使在这里没被清，`build` 里的身份比对
  /// （`_sourceContexts[key] != (fingerprint, loggedIn)`）也会把它摘掉并重建 ——
  /// 那条路是账号切换能立即重载的兜底，不要依赖本函数做唯一保证。
  void _verifyContext() {
    if (!mounted) return;
    ExploreBindings.instance?.refreshContext();

    final changed = <String>{};
    for (final key in _sourceContexts.keys.toList(growable: false)) {
      final identity = _sourceIdentity(key);
      if (identity == null) continue;
      if (_sourceContexts[key] != identity) changed.add(key);
    }

    if (_keepsExplorePanes) {
      final registry = ExploreBindings.instance?.registry;
      final projection = registry == null
          ? const <String>[]
          : _orderedSources(registry)
              .map((source) => source.descriptor.sourceKey)
              .toList();
      final structureChanged = projection.length != _sourceProjection.length ||
          projection
              .asMap()
              .entries
              .any((entry) => _sourceProjection[entry.key] != entry.value);
      // 源身份变化或当前源被移出可见投影时，暂存条目不再有当前页面来源上下文。
      if (changed.contains(_sourceKey) ||
          (structureChanged && !projection.contains(_sourceKey))) {
        _clearBatchSelection();
      }
      // 顺序/可见性是 UI 投影，不属于账号指纹；保存配置也必须即时更新页签。
      if (changed.isEmpty && !structureChanged) return;
      _visited.removeWhere((key) => key != _sourceKey && changed.contains(key));
      for (final key in changed) {
        _sourcePanes.remove(key);
      }
    } else {
      _visited.removeWhere((key) => key != _sourceKey && changed.contains(key));
      _sourcePanes.clear();
      // 关闭档保留原来的显示刷新语义；保活档不把无关源一起推进代际。
      _displayRevision++;
    }
    setState(() {});
  }

  /// 某个源的当前身份（`(指纹, 登录态)`）；源已不在注册表里返回 `null`。
  ///
  /// 与 `build` 里用的判定完全同源，避免"两处各写一份身份比较"再次分叉。
  (String, bool)? _sourceIdentity(String key) {
    final provider = ExploreBindings.instance?.registry.providerOf(key);
    if (provider == null) return null;
    return (provider.contextFingerprint, provider.isLoggedIn);
  }

  /// 当前是否处于保活档（`'1'`/`'2'`；`'2'` 在本计划内等同 `'1'`）。
  bool get _keepsExplorePanes => exploreCachePolicyKeepsAlive(
      exploreCachePolicySettingIndex < appdata.settings.length
          ? appdata.settings[exploreCachePolicySettingIndex]
          : null);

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
    required ComicSource source,
    required int sourceGeneration,
    required Object? account,
  }) =>
      mounted &&
      _batchDownloadSession.isActive &&
      TickerMode.valuesOf(context).enabled &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      _pendingBatchKeys.contains(key) &&
      _batchRequestVersions[key] == requestVersion &&
      _batchContextGeneration == contextGeneration &&
      _sourceKey == source.key &&
      identical(ComicSource.find(source.key), source) &&
      source.onlineGeneration == sourceGeneration &&
      source.isEnabled &&
      (!source.requiresLogin || source.isLoggedIn) &&
      source.data['token'] == account;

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
              source: source,
              sourceGeneration: sourceGeneration,
              account: account,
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
    // 53 号计划 C3/C6：逐条准备/提交反馈由 `BatchDownloadOperationQueueBinding`
    // 投影；页面不再弹旧的汇总 SnackBar，避免同屏双通道。
    await _batchDownloadSession.enqueueAll(context: context);
  }

  /// 点击队列条目：先弹轻提示（失败带原因），再转发页内定位请求。
  void _handleQueueTaskTap(OperationQueueTask task) {
    final detail = task.detail;
    _queueToast.show(
      detail == null || detail.isEmpty ? task.text : '${task.text} · $detail',
      task.status,
    );
    final key = task.targetKey;
    if (key == null) return;
    _queueReveal.value = (key: key, token: ++_queueRevealSequence);
  }

  void _selectKind(ExploreTabKind kind) {
    if (_kind == kind) return;
    _clearBatchSelection();
    setState(() {
      _kind = kind;
      _sessionKind = kind;
      if (_sourceKey != null) _sourceKinds[_sourceKey!] = kind;
    });
  }

  /// 统一的来源选择入口：**点页签、内容区横滑、以及 build 里的兜底重选**
  /// 三路输入都只走这里，`_sourceKey` 是唯一权威。
  ///
  /// 为什么必须在页面这一层收敛：`TabController.index` 只是"当前有序可用来源"
  /// 的投影。若允许页签/滑动各改一份状态，来源停用或重排后就会出现"页签指着 A、
  /// 内容却是 B"。这里同时把「本次会话记住哪个源」与「该源上次选的内部页签」
  /// 一并落定，避免下一次 build 再猜一遍。
  void _selectSource(String sourceKey) {
    if (!mounted || _sourceKey == sourceKey) return;
    // `describe` 对未知/已停用/不可见的源返回 null：停用源的残留回调
    // （例如迟到的手势或已卸载页签）不得把选择改到一个已消失的源上。
    final descriptor = ExploreBindings.instance?.registry.describe(sourceKey);
    if (descriptor == null) return;
    _clearBatchSelection();
    setState(() {
      _sourceKey = sourceKey;
      _sessionSourceKey = sourceKey;
      _sourceKinds.putIfAbsent(sourceKey, () => _storedKind(descriptor));
      _kind = _sourceKinds[sourceKey]!;
    });
  }

  /// 「邻页马上会被看到」——**只实体化内容，不改选中源**。
  ///
  /// 横滑时 `PageView` 真的会把邻页滑进视口；若邻页还是空盒子，用户会看到一整页
  /// 空白滑进来。所以在拖动一开始就把邻页加进已访问集合，让它按正常路径建 pane
  /// 并发起首次加载。
  ///
  /// **不写 `_sourceKey`**：取消拖动（松手回弹）不需要回滚任何状态，选中源始终
  /// 只由 [onSelected] 改。代价是"拖了又取消"会多一次请求，但结果留在保活 pane
  /// 里，下次真进入该源时不再重复请求。
  ///
  /// **也不写 `_sourceKinds`**：实体化 / 邻页预取**不等于选择**。这里若顺手
  /// `putIfAbsent(_storedKind(...))`，等于把"当前页此刻的内部页签"冒充成"该源
  /// 记住的页签"，之后真正进入该源时 `_selectSource` 的 `putIfAbsent` 变成 no-op，
  /// 用户会停在自己从没选过的页签上（实测：横滑预览哔咔 → 在禁漫切到「分类」→
  /// 点进哔咔，哔咔的「分类」胶囊未选中、目录不渲染）。
  /// 内部页签只由 [_selectSource]（首次真正进入该源）与 [_selectKind]（用户点页签）
  /// 落定；预览构造 pane 时的临时 kind 见 [_paneFor]（不落定、也不写这张表）。
  void _markVisited(String sourceKey) {
    if (!mounted || _visited.contains(sourceKey)) return;
    final descriptor = ExploreBindings.instance?.registry.describe(sourceKey);
    if (descriptor == null) return;
    setState(() => _visited.add(sourceKey));
  }

  ExploreTabKind _storedKind(ExploreSourceDescriptor descriptor) {
    if (descriptor.sourceKey != 'pixiv') return _kind;
    final stored = selectionForDescriptor(
      sourceKey: descriptor.sourceKey,
      descriptor: descriptor,
      raw: appdata.settings.length > exploreSelectionSettingIndex
          ? appdata.settings[exploreSelectionSettingIndex]
          : null,
    );
    return stored.kind == exploreSelectionKindRanking
        ? ExploreTabKind.ranking
        : ExploreTabKind.recommend;
  }

  Widget _paneFor(ExploreRegistry registry, ExploreSourceState source) {
    final key = source.descriptor.sourceKey;
    if (!_visited.contains(key)) return const SizedBox.shrink();
    final active = key == _sourceKey;
    final cached = _sourcePanes[key];
    final reuseCached = cached != null &&
        identical(cached.registry, registry) &&
        identical(cached.descriptor, source.descriptor);
    // 内部页签的**落定**只有两处：`_selectSource`（第一次真正进入该源）与
    // `_selectKind`（用户点胶囊）。`_sourceKinds` 里没有记录 ⇒ 这一页只是被
    // `onNeighborVisible` **预览**实体化过（横滑滑进来又滑回去），还没有选择。
    // 预览期间沿用已建 pane 的 kind，而不是每帧按当前页的 `_kind` 现算：
    // 否则用户在 A 源把页签切到「分类」，隔壁**没被选中**的 B 预览 pane 会跟着
    // 重建成分类、顺手多打一次目录请求（纯预取副作用）。预览不落定，选择才落定。
    final settled = _sourceKinds[key];
    final kind =
        settled ?? (reuseCached ? cached.kind : _storedKind(source.descriptor));
    if (reuseCached &&
        cached.active == active &&
        cached.kind == kind &&
        cached.loggedIn == source.loggedIn) {
      // active 变化时由 didUpdateWidget 更新，无需重建 pane
      return cached;
    }
    return _sourcePanes[key] = _SourceExplorePane(
      key: ValueKey((registry, key, _sourceContexts[key])),
      registry: registry,
      descriptor: source.descriptor,
      loggedIn: source.loggedIn,
      active: active,
      kind: kind,
      displayRevision: _displayRevision,
      onKindChanged: _selectKind,
      onAccountsChanged: _verifyContext,
      batchDownloadSession: _batchDownloadSession,
      onSelectBatchComic: _toggleBatchSelection,
      onSelectionContextChanged: _clearBatchSelection,
      queueHighlight: _queueHighlight,
      queueTargetKeys: _queueTargetKeys,
      queueReveal: _queueReveal,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      child: Column(
        children: [
          Expanded(
            child: BatchDownloadOperationQueueBinding(
              session: _batchDownloadSession,
              queue: _operationQueue,
              child: OperationQueueFeedbackHostFromApp(
                controller: _operationQueue,
                toastController: _queueToast,
                bottomOffset: 12,
                includeSafeArea: false,
                onTapTask: _handleQueueTaskTap,
                child: _buildPage(context),
              ),
            ),
          ),
          BatchDownloadActionBar(
            session: _batchDownloadSession,
            onCancel: _clearBatchSelection,
            onDownload: _enqueueBatchSelection,
            disableDownloadWhileResolving: true,
            disableLegacyFeedback: true,
          ),
        ],
      ),
    );
  }

  /// 有序来源。
  ///
  /// ⚠️ 分区名是 **`'explore'`**，不是 `'sources'`：写这份配置的是
  /// `ComicSourcePagesSettingsPage`（设置 → 漫画源 → 关联页面可见性与顺序），
  /// 它对「探索与排行榜」这一档写的是 `pageOrder['explore']` / 
  /// `pageVisibility['explore/...']`，迁移逻辑（`comic_source_settings.dart`
  /// 的 `orders['explore']`）也是这个名字。早先这里误写 `'sources'`，于是
  /// **用户在设置页拖的排序永远不生效**（只是读不到，不报错，所以一直没被发现）。
  ///
  /// ## 为什么 `orderPages` 之后还要再排一次
  ///
  /// 设置页写进 `pageOrder['explore']` 的是**页面键** `${sourceKey}/${entryId}`
  /// （一行 = 一个源的一个探索入口），不是源 key；`orderPages` 按源 key 查不到
  /// 位置，只能退回注册顺序。所以这里再按「该源在配置顺序里**第一次**出现的
  /// 位置」把页面键顺序投影成源顺序：把某个源的入口拖到最前，它的 tab 就排到
  /// 最前。纯源 key 的写法（例如 `pageOrder['explore'] = ['jm', …]`）
  /// `split('/')` 恒等，两种写法都兼容。
  List<ExploreSourceState> _orderedSources(ExploreRegistry registry) {
    final config = ComicSourceSettings.fromSettings(appdata.settings);
    final sources = config.orderPages('explore', registry.listSourceStates(),
        (source) => source.descriptor.sourceKey);
    final configured = config.pageOrder['explore'] ?? const <String>[];
    if (configured.isEmpty || sources.length < 2) return sources;
    // 老用户没写过 JSON 时，`pageOrder['explore']` 来自旧布局 `settings[77]` 的
    // 迁移值 —— 那不是"用户排过的顺序"，按它重排会让升级当天的页签突然变序。
    final migrated =
        ComicSourceSettings.fromSettings(appdata.settings, preferLegacy: true)
                .pageOrder['explore'] ??
            const <String>[];
    if (listEquals(configured, migrated)) return sources;
    final positions = <String, int>{};
    for (var index = 0; index < configured.length; index++) {
      final sourceKey = configured[index].split('/').first;
      if (sourceKey.isNotEmpty) positions.putIfAbsent(sourceKey, () => index);
    }
    if (positions.isEmpty) return sources;
    final originalIndex = <String, int>{
      for (var index = 0; index < sources.length; index++)
        sources[index].descriptor.sourceKey: index,
    };
    final ordered = List<ExploreSourceState>.of(sources);
    ordered.sort((a, b) {
      // 没出现在配置里的源排在已配置源之后，并保持注册顺序（而不是随机顺序）。
      int rank(ExploreSourceState source) =>
          positions[source.descriptor.sourceKey] ?? configured.length;
      final byPosition = rank(a).compareTo(rank(b));
      if (byPosition != 0) return byPosition;
      return originalIndex[a.descriptor.sourceKey]! -
          originalIndex[b.descriptor.sourceKey]!;
    });
    return ordered;
  }

  /// 页签条末尾「排序来源」入口：打开既有的「关联页面管理」。
  ///
  /// 为什么复用设置页而不是自建排序页：顺序与可见性只存
  /// `ComicSourceSettings.pageOrder/pageVisibility` 一份，设置页已有
  /// `ReorderableListView` + 落盘链路（`ComicSourcePreferences.saveConfig`）。
  /// 再写一份排序页等于给同一份数据开第二个写入口。
  ///
  /// ## 返回后不必手动刷新
  ///
  /// 排序页每次改动都会 `saveConfig` → `ComicSource.notifyAvailabilityChanged`；
  /// 本页在 `initState` 里注册的 `_verifyContext` 监听器正是既有收敛点，会把新的
  /// 顺序/可见性投影成页签。保存是异步的：即使返回时回调还没到，它到达后也会
  /// 补一帧，所以这里**不要**再手写一次 `_verifyContext` —— 默认的「关闭」档下
  /// 它会再次清空 pane，用户返回后反而白等第二次加载。
  void _openSourceManager() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const ComicSourcePagesSettingsPage()),
    );
  }

  Widget _buildPage(BuildContext context) {
    final registry = ExploreBindings.instance?.registry;
    if (registry == null) {
      return exploreErrorView(
          error: '探索能力尚未初始化', onRetry: () async => _verifyContext());
    }
    final sources = _orderedSources(registry);
    _sourceProjection = [
      for (final source in sources) source.descriptor.sourceKey
    ];
    final available = _sourceProjection.toSet();
    _visited.removeWhere((key) => !available.contains(key));
    _sourcePanes.removeWhere((key, _) => !available.contains(key));
    _sourceContexts.removeWhere((key, _) => !available.contains(key));
    _sourceKinds.removeWhere((key, _) => !available.contains(key));
    for (final source in sources) {
      final key = source.descriptor.sourceKey;
      final identity =
          (registry.providerOf(key)!.contextFingerprint, source.loggedIn);
      if (_sourceContexts[key] != identity) {
        _visited.remove(key);
        _sourcePanes.remove(key);
        _sourceContexts[key] = identity;
      }
    }
    if (sources.isEmpty) return const Center(child: Text('没有可用的探索源'));
    if (!sources.any((s) => s.descriptor.sourceKey == _sourceKey)) {
      _sourceKey = (sources
                  .where((s) => s.descriptor.sourceKey == _sessionSourceKey)
                  .firstOrNull ??
              sources.where((s) => s.loggedIn).firstOrNull ??
              sources.first)
          .descriptor
          .sourceKey;
    }
    _visited.add(_sourceKey!);
    final activeSource = sources
        .where((source) => source.descriptor.sourceKey == _sourceKey)
        .first;
    // 只有"当前选中的源"在 build 里的兜底重选会落定页签：它是本轮真正的选择
    // （首帧、或来源被停用/重排后落到新源），语义等同 [_selectSource] 的一次调用。
    // 邻页预览**不走这里** —— 它只进 `_visited`，页签留到第一次真正进入时再落定
    // （见 [_markVisited] / [_paneFor]）。
    _sourceKinds.putIfAbsent(
        _sourceKey!, () => _storedKind(activeSource.descriptor));
    _kind = _sourceKinds[_sourceKey!]!;
    // 源页签要跟主导航顶栏留出一点距离：`NaviPane` 的内容区是
    // `MediaQuery.removePadding(removeTop: …)` 之后的区域（状态栏那一段由导航壳的
    // 顶栏负责），所以本页自己必须补这一档 —— 否则页签会直接贴顶栏下沿，
    // 而且向下滚时内容首行会钻进顶栏底下。与本站其它页留白一致。
    final topGap = MediaQuery.of(context).padding.top <= 0
        ? 8.0
        : (MediaQuery.of(context).padding.top / 3)
            .clamp(8.0, 16.0)
            .roundToDouble();
    final byKey = <String, ExploreSourceState>{
      for (final source in sources) source.descriptor.sourceKey: source,
    };
    return ExploreSourcePager(
      // 外层分页器自持 controller：`sourceKey` 才是权威选择，页签下标只是它在
      // 「当前有序可用来源」上的投影。旧实现用 `DefaultTabController` +
      // `initialIndex`，顺序/长度一变就与真实选择脱节，且内容区不能横滑。
      sources: [
        for (final source in sources)
          ExploreSourceTabData(
            sourceKey: source.descriptor.sourceKey,
            // 「（未登录）」只在**该源确实需要登录才有内容**时才加。
            // `requiresLogin == false` 的源（Pixiv / Komiic）游客也能浏览
            // 推荐与榜单，打上"未登录"会让人以为页签点进去是空的。
            label: (source.loggedIn || !source.descriptor.requiresLogin)
                ? source.descriptor.name
                : '${source.descriptor.name}（未登录）',
          ),
      ],
      selectedKey: _sourceKey!,
      onSelected: _selectSource,
      onNeighborVisible: _markVisited,
      onManageSources: _openSourceManager,
      topGap: topGap,
      itemBuilder: (_, sourceKey) => _paneFor(registry, byKey[sourceKey]!),
    );
  }
}

class _SourceExplorePane extends StatefulWidget {
  const _SourceExplorePane(
      {super.key,
      required this.registry,
      required this.descriptor,
      required this.loggedIn,
      required this.active,
      required this.kind,
      required this.displayRevision,
      required this.onKindChanged,
      required this.onAccountsChanged,
      required this.batchDownloadSession,
      required this.onSelectBatchComic,
      required this.onSelectionContextChanged,
      required this.queueHighlight,
      required this.queueTargetKeys,
      required this.queueReveal});
  final ExploreRegistry registry;
  final ExploreSourceDescriptor descriptor;
  final bool loggedIn;
  final bool active;
  final ExploreTabKind kind;
  final int displayRevision;
  final ValueChanged<ExploreTabKind> onKindChanged;
  final VoidCallback onAccountsChanged;
  final BatchDownloadSession batchDownloadSession;
  final Future<void> Function(ComicSource source, BaseComic comic)
      onSelectBatchComic;
  final VoidCallback onSelectionContextChanged;
  final OperationQueueHighlightController queueHighlight;
  final OperationQueueTargetKeys queueTargetKeys;
  final ValueNotifier<({String key, int token})?> queueReveal;
  @override
  State<_SourceExplorePane> createState() => _SourceExplorePaneState();
}

class _SourceExplorePaneState extends State<_SourceExplorePane> {
  String? _recommendId;
  String? _rankOption;
  final _visitedEntries = <String>{};
  final _entryWidgets = <String, Widget>{};

  bool get _isPixiv => widget.descriptor.sourceKey == 'pixiv';

  @override
  void initState() {
    super.initState();
    _restorePixivSelection();
  }

  void _restorePixivSelection() {
    if (!_isPixiv) return;
    final state = selectionForDescriptor(
      sourceKey: widget.descriptor.sourceKey,
      descriptor: widget.descriptor,
      raw: appdata.settings.length > exploreSelectionSettingIndex
          ? appdata.settings[exploreSelectionSettingIndex]
          : null,
    );
    _recommendId = state.entryId;
    _rankOption = state.rankingOption;
  }

  void _persistPixivSelection({ExploreTabKind? kind}) {
    if (!_isPixiv || appdata.settings.length <= exploreSelectionSettingIndex) {
      return;
    }
    final selectedKind = kind ?? widget.kind;
    final state = ExploreSelectionState(
      kind: selectedKind == ExploreTabKind.ranking
          ? exploreSelectionKindRanking
          : exploreSelectionKindRecommend,
      entryId: _recommendId ?? '',
      rankingOption: _rankOption ?? '',
    );
    appdata.settings[exploreSelectionSettingIndex] = updateExploreSelectionJson(
      raw: appdata.settings[exploreSelectionSettingIndex],
      sourceKey: widget.descriptor.sourceKey,
      state: state,
    );
    unawaited(appdata.updateSettings());
  }

  @override
  void didUpdateWidget(covariant _SourceExplorePane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.descriptor != widget.descriptor ||
        oldWidget.displayRevision != widget.displayRevision) {
      _entryWidgets.clear();
      if (oldWidget.descriptor != widget.descriptor) {
        _recommendId = null;
        _rankOption = null;
        _restorePixivSelection();
      }
    }
  }

  Widget _entryFor(
      ExploreEntry entry, String? activeId, ExploreEntry? ranking) {
    if (!_visitedEntries.contains(entry.id)) return const SizedBox.shrink();
    final cached = _entryWidgets[entry.id];
    if (entry.directoryAsTab) {
      return _entryWidgets[entry.id] = cached ??
          ExploreCategoryPanel(
            key: ValueKey(entry.id),
            sourceKey: widget.descriptor.sourceKey,
            entryId: entry.id,
          );
    }
    final active = widget.active && activeId == entry.id;
    final options = entry == ranking && _rankOption != null
        ? ExploreOptions.single(_rankOption!)
        : ExploreOptions.none;
    if (cached is _ExploreFeed &&
        cached.active == active &&
        cached.options == options) {
      // active 变化时由 didUpdateWidget 更新，无需重建 feed
      return cached;
    }
    return _entryWidgets[entry.id] = _ExploreFeed(
      key: ValueKey(entry.id),
      registry: widget.registry,
      descriptor: widget.descriptor,
      entry: entry,
      active: active,
      onContextChanged: widget.onAccountsChanged,
      options: options,
      batchDownloadSession: widget.batchDownloadSession,
      onSelectBatchComic: widget.onSelectBatchComic,
      queueHighlight: widget.queueHighlight,
      queueTargetKeys: widget.queueTargetKeys,
      queueReveal: widget.queueReveal,
    );
  }

  void _selectCategoryEntry(ExploreEntry entry) {
    widget.onSelectionContextChanged();
    setState(() {
      if (entry.kind == ExploreSectionKind.recommend) _recommendId = entry.id;
    });
    _persistPixivSelection(
      kind: entry.kind == ExploreSectionKind.ranking
          ? ExploreTabKind.ranking
          : ExploreTabKind.recommend,
    );
    widget.onKindChanged(entry.kind == ExploreSectionKind.ranking
        ? ExploreTabKind.ranking
        : ExploreTabKind.recommend);
  }

  void _selectKind(ExploreTabKind kind) {
    _persistPixivSelection(kind: kind);
    widget.onKindChanged(kind);
  }

  void _selectChoice(ExploreTabKind kind, String id) {
    widget.onSelectionContextChanged();
    setState(() {
      if (kind == ExploreTabKind.recommend) {
        _recommendId = id;
      } else {
        _rankOption = id;
      }
    });
    _persistPixivSelection(kind: kind);
  }

  Widget _categories() {
    if (!_visitedEntries.contains('_categories')) {
      return const SizedBox.shrink();
    }
    return _entryWidgets.putIfAbsent(
        '_categories',
        () => ExploreCategoryPanel(
              sourceKey: widget.descriptor.sourceKey,
              onSelectEntry: _selectCategoryEntry,
            ));
  }

  @override
  Widget build(BuildContext context) {
    final recommend = widget.descriptor
        .entriesOf(ExploreSectionKind.recommend)
        .where((e) => e.availableAsTab)
        .toList();
    final selected = recommend.where((e) => e.id == _recommendId).firstOrNull ??
        recommend.firstOrNull;
    _recommendId = selected?.id;
    final ranking =
        widget.descriptor.entriesOf(ExploreSectionKind.ranking).firstOrNull;
    if (ranking != null && !ranking.options.any((o) => o.id == _rankOption)) {
      _rankOption = ranking.defaultOptionIdOrFirst;
    }
    final kinds = <(ExploreTabKind, String)>[
      if (recommend.isNotEmpty) (ExploreTabKind.recommend, '推荐'),
      if (ranking != null) (ExploreTabKind.ranking, '榜单'),
      if (widget.descriptor.entriesOf(ExploreSectionKind.category).isNotEmpty)
        (ExploreTabKind.category, '分类'),
    ];
    final kind = kinds.any((k) => k.$1 == widget.kind)
        ? widget.kind
        : kinds.firstOrNull?.$1;
    final activeId = switch (kind) {
      ExploreTabKind.recommend => selected?.id,
      ExploreTabKind.ranking => ranking?.id,
      ExploreTabKind.category => '_categories',
      null => null,
    };
    final loggedIn = !widget.descriptor.requiresLogin || widget.loggedIn;
    if (loggedIn && activeId != null) _visitedEntries.add(activeId);
    final entries = [...recommend, if (ranking != null) ranking];
    final ids = [...entries.map((e) => e.id), '_categories'];
    final choices = kind == ExploreTabKind.recommend
        ? [for (final e in recommend) ExploreOption(id: e.id, label: e.label)]
        : kind == ExploreTabKind.ranking
            ? ranking?.options ?? <ExploreOption>[]
            : <ExploreOption>[];
    final choiceId =
        kind == ExploreTabKind.recommend ? selected?.id : _rankOption;
    final toolbar = LayoutBuilder(builder: (context, constraints) {
      final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
      // 页签与右侧入口**同一套胶囊**（同一 `_FloatingCapsule`）：圆角 20、
      // 未选中完全透明、选中 `secondaryContainer`。**不用 `ChoiceChip`** ——
      // 它的背景由 M3 chip 自己那层 `Material` 绘制，既带细描边、圆角与内边距
      // 也跟入口对不齐；自绘后背景是普通 `Container`，浮层淡出时不会留残影。
      // 多于三个 tab 时 `Wrap` 会换行（与「窄屏 + 大字号」的既有分支一致）。
      final navigation = Wrap(children: [
        for (final k in kinds)
          Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _FloatingCapsule(
                key: ValueKey('explore-tab-${k.$2}'),
                selected: kind == k.$1,
                semanticLabel: k.$2,
                onTap: () => _selectKind(k.$1),
                child: Text(k.$2),
              ))
      ]);
      final selector = choices.length > 1
          ? _EntryMenu(
              title:
                  '${widget.descriptor.name} · ${kind == ExploreTabKind.recommend ? '推荐入口' : '榜单范围'}',
              options: choices,
              selectedId: choiceId,
              floatingStyle: true,
              onSelected: (id) => _selectChoice(kind!, id),
            )
          : const SizedBox.shrink();
      // 水平内边距留在这一层；`explore-toolbar` 这个 key 由浮层那边统一挂
      // （见 `_FloatingExploreLayout`），避免同一把 key 出现在两处。
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: largeText || constraints.maxWidth < 340
            ? Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [navigation, selector])
            : Row(children: [
                navigation,
                const SizedBox(width: 4),
                Expanded(
                    child: Align(
                        alignment: Alignment.centerRight, child: selector))
              ]),
      );
    });
    final content = !loggedIn
        ? exploreLoginRequiredView(
            sourceName: widget.descriptor.name,
            onManageAccounts: () async {
              await showExploreAccountsPage(context);
              if (mounted) widget.onAccountsChanged();
            })
        : activeId == null
            ? const Center(child: Text('没有可用的探索入口'))
            : ExploreKeepAliveSwitcher(
                index: ids.indexOf(activeId),
                animate: widget.active,
                motionKey:
                    kind == ExploreTabKind.ranking ? _rankOption : activeId,
                children: [
                    for (final entry in entries)
                      _entryFor(entry, activeId, ranking),
                    _categories(),
                  ]);
    return _FloatingExploreLayout(
      // 页签 / 榜期 / 入口变了就是"换了内容"：停泊区要按新内容重新判断。
      motionKey: (kind, choiceId, activeId),
      toolbar: toolbar,
      child: content,
    );
  }
}

class _FloatingExploreLayout extends StatefulWidget {
  const _FloatingExploreLayout({
    required this.motionKey,
    required this.toolbar,
    required this.child,
  });

  /// 内容身份（页签 / 榜期 / 入口）。它一变，停泊区就按新内容重新从顶部算 ——
  /// 否则会沿用上一个页签的滚动位置。
  final Object? motionKey;
  final Widget toolbar;
  final Widget child;

  @override
  State<_FloatingExploreLayout> createState() => _FloatingExploreLayoutState();
}

class _FloatingExploreLayoutState extends State<_FloatingExploreLayout>
    with SingleTickerProviderStateMixin {
  /// 工具栏的**实测**高度（`toolbarHeight`）。只有它是"按钮真正占的高度"，
  /// 才能既让内容首行从浮层下方开始、又在收起时精确归零 —— 写死 56 就是 027
  /// 被推翻的那种"固定占位"。
  static const double _fallbackDockExtent = 36;

  late final AnimationController _settle;
  final GlobalKey _dockKey = GlobalKey();
  double _progress = 0;
  int _direction = 0;

  /// 停泊区当前高度 = 工具栏实测高度。
  double _dockExtent = _fallbackDockExtent;
  double? _lastTextScale;

  /// 内容当前的纵向滚动位置（停泊区跟着它收缩）。用 notifier 是为了让这一层
  /// 独立重建，滚动时不必每帧重建整页。
  final ValueNotifier<double> _pixels = ValueNotifier<double>(0);

  /// 停泊区当前高度。
  ///
  /// 两个上限取小值，缺一不可：
  ///
  /// * **`_dockExtent - pixels`**（跟真实滚动位置）：滚过一个工具栏高度就归零，
  ///   内容可以顶到浮层下方（"悬浮"就是这么来的）。**不能只跟 `_settle.value`** ——
  ///   进度是按滚动增量**累加**的，滚半屏也只到 0.7 左右，避让会一直留着一截，
  ///   内容顶不上去，看起来就像"工具栏又有了背景"（实测踩过）。
  /// * **`_dockExtent * (1 - _settle.value)`**（跟浮层显隐进度）：保证"浮层已经
  ///   整个露出来"时避让一定完整，不会出现"按钮全在、下面却只让出一点点"。
  ///
  /// 完全收起时两者都是 0 ⇒ 不会留下 027 那种"隐藏的固定占位"。
  double get _dockPadding {
    final byScroll = _dockExtent - _pixels.value;
    final byProgress = _dockExtent * (1 - _settle.value);
    final smallest = byScroll < byProgress ? byScroll : byProgress;
    return smallest > 0 ? smallest : 0;
  }

  /// 浮层不透明度：`1 - _progress`。
  ///
  /// 停泊区不走 `_progress` 字段，而是直接跟这条动画曲线 —— 滚动手势里
  /// `_settle.stop()` 之后 `_settle.value` 就是手输的进度（两者恒等，实测
  /// `_settle.value == _progress`），所以合并成一个可监听源不会改变手感，
  /// 却能让"内容 padding"这一层独立重建（`AnimatedBuilder`），
  /// **不必每帧重建内容子树**。
  double get _opacity => 1 - _settle.value;

  @override
  void initState() {
    super.initState();
    _settle = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
      value: 0,
    )..addListener(() {
        if (mounted) setState(() => _progress = _settle.value);
      });
    // 首帧之后按实测高度校正一次（默认值只是为了让第一帧就有避让、不闪）。
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureDock());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 系统字号变了 → 工具栏高度变了 → 停泊区必须跟着重新量。
    final scale = MediaQuery.textScalerOf(context);
    if (_lastTextScale != scale.scale(14)) {
      _lastTextScale = scale.scale(14);
      WidgetsBinding.instance.addPostFrameCallback((_) => _measureDock());
    }
  }

  @override
  void didUpdateWidget(covariant _FloatingExploreLayout oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.motionKey != widget.motionKey) {
      // 换页签 / 换榜期：上一个内容的位置不再适用，避让按新内容的顶部算。
      _pixels.value = 0;
    }
  }

  @override
  void dispose() {
    _settle.dispose();
    _pixels.dispose();
    super.dispose();
  }

  void _measureDock() {
    if (!mounted) return;
    final box = _dockKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final height = box.size.height;
    if (height <= 0 || (height - _dockExtent).abs() < 0.5) return;
    setState(() => _dockExtent = height);
  }

  /// 把实时滚动位置写进停泊区的判据（见 `_dockPadding`）。
  bool _onScrollMetrics(ScrollMetricsNotification notification) {
    final metrics = notification.metrics;
    if (metrics.axis != Axis.vertical) return false;
    _pixels.value = metrics.pixels;
    return false;
  }

  void _setProgress(double value) {
    final next = value.clamp(0.0, 1.0).toDouble();
    if ((next - _progress).abs() < 0.001) return;
    _settle.stop();
    _settle.value = next;
    setState(() => _progress = next);
  }

  void _settleTo(double target) {
    // 已经在目标上（或正朝它动）就不要重启动画：重启会让跟手滚动一顿一顿的。
    if ((_settle.value - target).abs() < 0.001) return;
    _settle.stop();
    _settle.value = _progress;
    _settle.animateTo(target, curve: Curves.easeOutCubic);
  }

  bool _onScroll(ScrollNotification notification) {
    if (notification is ScrollUpdateNotification &&
        notification.metrics.axis == Axis.vertical) {
      // 停泊区跟着**实际**滚动位置收缩（程序化滚动同样计数）：顶端留出整个
      // 工具栏高度，滚过一个工具栏高度就归零。跟"实际位置"而不是跟手势进度，
      // 是为了让内容位移只由滚动决定 —— 否则程序化滚动后避让突然归零，内容
      // 会凭空跳一下，出现"点不到的浮层/找不到的条目"。
      final pixels = notification.metrics.pixels;
      _pixels.value = pixels;
      // 靠近顶部**无条件显示**（手感来源 `FlSQLite_Viewer` 的
      // `_handleTableSelectorScroll`：`offset < 0` 时直接收回进度）：
      // 只要内容回到停泊区那一带，浮层就露出来——拖到一半停住、再往上挪一点，
      // 也能立刻看到它在回来，而不是"必须滚到顶"或"必须累够 192"。
      // 这里用**动画**而不是直接赋值，避免"滚到一半突然整块跳出来"。
      if (pixels < _dockExtent) {
        _settleTo(0);
        return false;
      }
      final delta = notification.scrollDelta ?? 0;
      if (delta.abs() < 0.5) return false;
      if (delta > 0) {
        _direction = 1;
        _setProgress(_progress + delta / 96);
      } else {
        _direction = -1;
        final distance = -delta;
        final revealDistance = pixels <= 0 ? 160 : 128;
        // **不再要求累计够 192**：一向上回滚，浮层就跟着手指按距离淡回来
        // （"往上挪一点就见它回来一点"）。原来的门槛会让回滚的前 192dp
        // 完全没反应，看起来就像"动画被打断了"。
        _setProgress(_progress - distance / revealDistance);
      }
    } else if (notification is ScrollEndNotification) {
      if (_direction > 0 && _progress >= 0.25) {
        _settleTo(1);
      } else if (_direction < 0 && _progress <= 0.8) {
        _settleTo(0);
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    // 收起后 `Opacity` 已经降到 0（完全看不见），所以不再额外套 `IgnorePointer`：
    // 那会在顶部留下一条"看不见、点不到、却仍然占着布局"的死区。
    final toolbar = Material(
      // `MaterialType.transparency` 只把水波纹收进这一层、并负责圆角裁切：它不画
      // 底色，所以浮层没有"整条工具区背景"（需求 §3.4）；水波纹落在透明 Material
      // 上，也不会再出现"文字淡出、背景残留"。
      type: MaterialType.transparency,
      child: Opacity(
        opacity: _opacity,
        child: Transform.scale(
          alignment: Alignment.topCenter,
          scale: 1 - 0.2 * _progress,
          child: KeyedSubtree(
            key: const ValueKey('explore-toolbar'),
            // `_dockKey` 挂在工具栏最外侧（不含额外内边距）→ 量到的就是这个
            // 工具栏真实占的高度，正是停泊区要留出的距离。
            child: KeyedSubtree(key: _dockKey, child: widget.toolbar),
          ),
        ),
      ),
    );
    return Stack(children: [
      NotificationListener<ScrollMetricsNotification>(
        onNotification: _onScrollMetrics,
        child: NotificationListener<ScrollNotification>(
          onNotification: _onScroll,
          child: AnimatedBuilder(
            animation: Listenable.merge([_settle, _pixels]),
            // 只重建这一层 Padding：内容子树是 `child` 实例，不跟着重建。
            child: widget.child,
            builder: (context, child) => Padding(
              padding: EdgeInsets.only(top: _dockPadding),
              child: child,
            ),
          ),
        ),
      ),
      Positioned(left: 0, right: 0, top: 0, child: toolbar),
    ]);
  }
}

class _EntryMenu extends StatefulWidget {
  const _EntryMenu(
      {required this.title,
      required this.options,
      required this.selectedId,
      this.floatingStyle = false,
      required this.onSelected});
  final String title;
  final List<ExploreOption> options;
  final String? selectedId;
  final bool floatingStyle;
  final ValueChanged<String> onSelected;
  @override
  State<_EntryMenu> createState() => _EntryMenuState();
}

class _EntryMenuState extends State<_EntryMenu> {
  /// 反查 state 用的 key，只弹出菜单而已。
  ///
  /// ⚠️ 两条约束缺一不可：
  ///
  /// 1. **必须是 State 的 `final` 字段**（不能写成 getter）：`GlobalKey` 一旦每次
  ///    build 都新建，跨帧就不再是同一把，`currentState` 恒为 `null`、菜单永远弹不
  ///    出来（实测踩过）。
  /// 2. **每个实例各自一把**（不能 `static const` 共用）：探索页用 keep-alive
  ///    同时挂着多个源的 pane，各源的 `_EntryMenu` 会同时存在于树上，共用一把
  ///    `GlobalKey` 时第二个及以后的 `PopupMenuButton` 注册失败被整棵丢弃
  ///    ⇒ **入口按钮在新切过去的源上直接消失**（实测报错：`the second time a
  ///    key is seen, the previous … build scope unexpectedly does not contain
  ///    that widget`）。
  final GlobalKey<PopupMenuButtonState<String>> _buttonKey =
      GlobalKey<PopupMenuButtonState<String>>();
  bool _open = false;
  bool _pressed = false;

  @override
  void didUpdateWidget(covariant _EntryMenu oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 切换入口 / 榜期后菜单内容变了，把它收起来，避免停在半开状态。
    if (oldWidget.selectedId != widget.selectedId) _open = false;
  }

  void _setOpen(bool value) {
    if (mounted && _open != value) setState(() => _open = value);
  }

  void _setPressed(bool value) {
    if (mounted && _pressed != value) setState(() => _pressed = value);
  }

  /// 胶囊自己的 `InkWell` 负责点击与水波纹，弹出菜单仍由 `PopupMenuButton`
  /// 提供（菜单锚点、定位与 `MediaQuery` 适配都不变）。
  void _openMenu() => _buttonKey.currentState?.showButtonMenu();

  IconData _optionIcon(String id) => switch (id.split('.').last) {
        'home' => Icons.auto_awesome_outlined,
        'latest' || 'recent' => Icons.update_rounded,
        'week' || 'mv_w' || 'popular-week' || 'D7' => Icons.date_range_outlined,
        'random' => Icons.shuffle_rounded,
        'collections' => Icons.collections_bookmark_outlined,
        'popular' => Icons.local_fire_department_outlined,
        'mv_t' ||
        'popular-today' ||
        'H24' ||
        'yesterday' =>
          Icons.today_outlined,
        'mv_m' ||
        'popular-month' ||
        'D30' ||
        'month' ||
        'year' =>
          Icons.calendar_month_outlined,
        _ => Icons.leaderboard_outlined,
      };

  @override
  Widget build(BuildContext context) {
    final selected =
        widget.options.where((o) => o.id == widget.selectedId).firstOrNull ??
            widget.options.first;
    final colors = Theme.of(context).colorScheme;
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final menuWidth = (largeText ? 288.0 : 240.0)
        .clamp(0.0, MediaQuery.sizeOf(context).width - 32);
    // 这里挂的是**反查 state 用的实例级 `GlobalKey`**（见 `_buttonKey`）：
    // 胶囊自己的 `InkWell` 负责点击，`_openMenu` 靠它拿到 state 弹菜单。
    // 测试定位请用 `find.byType(PopupMenuButton<String>)`。
    return PopupMenuButton<String>(
      key: _buttonKey,
      tooltip: '切换${selected.label}',
      position: PopupMenuPosition.under,
      offset: const Offset(0, 4),
      requestFocus: true,
      borderRadius: BorderRadius.circular(14),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(color: colors.outlineVariant.withValues(alpha: 0.6)),
      ),
      color: colors.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      shadowColor: colors.shadow.withValues(alpha: 0.18),
      elevation: 8,
      clipBehavior: Clip.antiAlias,
      constraints: BoxConstraints.tightFor(width: menuWidth),
      menuPadding: const EdgeInsets.all(8),
      popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: Duration(milliseconds: 220),
              curve: Curves.easeOutQuad,
              reverseCurve: Curves.easeInCubic,
            ),
      onOpened: () => _setOpen(true),
      onCanceled: () => _setOpen(false),
      onSelected: (id) {
        _setOpen(false);
        if (id != selected.id) widget.onSelected(id);
      },
      itemBuilder: (_) => [
        PopupMenuItem<String>(
          enabled: false,
          height: 36,
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Text(widget.title,
              style: TextStyle(
                  color: colors.onSurfaceVariant,
                  fontSize: 12,
                  fontWeight: FontWeight.w500)),
        ),
        for (final option in widget.options)
          PopupMenuItem<String>(
            key: ValueKey('explore-entry-option-${option.id}'),
            value: option.id,
            padding: EdgeInsets.zero,
            child: Semantics(
              selected: option.id == selected.id,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 52),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: option.id == selected.id
                        ? colors.secondaryContainer
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(children: [
                    Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: option.id == selected.id
                            ? colors.surface.withValues(alpha: 0.65)
                            : colors.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(_optionIcon(option.id),
                          size: 19,
                          color: option.id == selected.id
                              ? colors.onSecondaryContainer
                              : colors.onSurfaceVariant),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(option.label,
                          style: TextStyle(
                              fontSize: 14,
                              fontWeight: option.id == selected.id
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: option.id == selected.id
                                  ? colors.onSecondaryContainer
                                  : colors.onSurface)),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 20,
                      child: option.id == selected.id
                          ? Icon(Icons.check_circle_rounded,
                              size: 20, color: colors.primary)
                          : null,
                    ),
                  ]),
                ),
              ),
            ),
          ),
      ],
      child: _FloatingCapsule(
        floating: widget.floatingStyle,
        selected: widget.floatingStyle && _open,
        // 展开期间保持轻反馈（非浮层外观下这就是原来的 `secondaryContainer`）。
        pressed: _pressed || _open,
        semanticLabel: selected.label,
        onTap: _openMenu,
        onTapState: _setPressed,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Flexible(
            child: Text(selected.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: colors.primary)),
          ),
          const SizedBox(width: 4),
          AnimatedRotation(
            turns: _open ? 0.5 : 0,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 220),
            child: Icon(Icons.expand_more, size: 18, color: colors.primary),
          ),
        ]),
      ),
    );
  }
}

/// 浮层里的**胶囊**：左侧「推荐 / 榜单 / 分类」与右侧入口按钮共用一套外观。
///
/// **背景画在普通 `Container` 上**（不是 `Ink.decoration`）—— ink 装饰由祖先
/// `Material` 的 ink layer 绘制，浮层淡出时容易留下"文字没了、色块还在"的残影；
/// 普通容器处在浮层的绘制子树内，`Opacity` 一定管得住。
/// 水波纹交给内层透明 `Material` + `InkWell`，圆角裁切与热区一并解决。
class _FloatingCapsule extends StatelessWidget {
  const _FloatingCapsule({
    super.key,
    required this.child,
    required this.selected,
    required this.onTap,
    this.floating = true,
    this.pressed = false,
    this.semanticLabel,
    this.onTapState,
  });

  final Widget child;
  final bool selected;

  /// 浮层外观（圆角 20 / 最小高度 32 / 未选中透明）。`false` 时回到内嵌外观
  /// （圆角 12 / 最小高度 40 / 有底色），供页面里非浮层的入口复用。
  final bool floating;
  final bool pressed;
  final String? semanticLabel;
  final VoidCallback onTap;
  final ValueChanged<bool>? onTapState;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // 浮层态：未选中**完全透明**、选中 `secondaryContainer`，按下/展开时只给
    // 一层很轻的 `primary` 叠色 —— 不再有"恒亮的浅紫块"。
    final background = floating
        ? (selected
            ? colors.secondaryContainer
            : pressed
                ? colors.primary.withValues(alpha: 0.10)
                : Colors.transparent)
        : (selected || pressed
            ? colors.secondaryContainer
            : colors.surfaceContainer);
    final foreground = floating
        ? (selected ? colors.onSecondaryContainer : colors.onSurfaceVariant)
        : (selected ? colors.onSecondaryContainer : colors.onSurface);
    final radius = BorderRadius.circular(floating ? 20 : 12);
    return Semantics(
      selected: selected,
      button: true,
      label: semanticLabel,
      child: Material(
        // 透明 Material 只负责"接住水波纹 + 按圆角裁切"，不画任何底色。
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          onTapDown: onTapState == null ? null : (_) => onTapState!(true),
          onTapUp: onTapState == null ? null : (_) => onTapState!(false),
          onTapCancel: onTapState == null ? null : () => onTapState!(false),
          borderRadius: radius,
          child: DecoratedBox(
            decoration: BoxDecoration(color: background, borderRadius: radius),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: floating ? 32 : 40,
                maxWidth: floating ? 220 : double.infinity,
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: floating ? 6 : 8,
                ),
                child: DefaultTextStyle(
                  // DefaultTextStyle 是替换语义，裸 TextStyle 会连外层 fontFamily 一起丢掉，
                  // 所以改用 merge：只覆盖下面的字号/字重/颜色，继承字体族等其余属性。
                  // 本修法依赖祖先 DefaultTextStyle 携带 fontFamily（当前由外层
                  // Material 的 bodyMedium 提供）；胶囊若移出 Material 或换掉其
                  // textStyle，豆腐块会复发。
                  style: DefaultTextStyle.of(context).style.merge(TextStyle(
                        fontSize: floating ? 13 : 14,
                        fontWeight:
                            selected ? FontWeight.w600 : FontWeight.w500,
                        color: foreground,
                      )),
                  child: Center(widthFactor: 1, heightFactor: 1, child: child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ExploreFeed extends StatefulWidget {
  const _ExploreFeed(
      {super.key,
      required this.registry,
      required this.descriptor,
      required this.entry,
      required this.active,
      required this.onContextChanged,
      required this.options,
      required this.batchDownloadSession,
      required this.onSelectBatchComic,
      required this.queueHighlight,
      required this.queueTargetKeys,
      required this.queueReveal});
  final ExploreRegistry registry;
  final ExploreSourceDescriptor descriptor;
  final ExploreEntry entry;
  final bool active;
  final VoidCallback onContextChanged;
  final ExploreOptions options;
  final BatchDownloadSession batchDownloadSession;
  final Future<void> Function(ComicSource source, BaseComic comic)
      onSelectBatchComic;
  final OperationQueueHighlightController queueHighlight;
  final OperationQueueTargetKeys queueTargetKeys;
  final ValueNotifier<({String key, int token})?> queueReveal;
  @override
  State<_ExploreFeed> createState() => _ExploreFeedState();
}

class _ExploreFeedState extends State<_ExploreFeed> {
  final _scroll = ScrollController();
  final _bookmarks = RecommendationBookmarkController.shared();
  ExploreOverview? _overview;
  // Virtualize individual comics, not entire recommendation sections. A single
  // section can contain dozens of cards whose metadata is expensive to build.
  List<({ExploreSection section, BaseComic? comic, bool header})>
      _overviewRows = [];
  ExploreListController? _controller;
  ExploreListState? _retainedRecommendationState;
  String? _session;
  ExploreError? _error;
  bool _loading = true;
  int _generation = 0;
  int _presentationRevision = 0;
  int _lastRevealToken = 0;

  /// 是否已尝试过快照恢复。只允许**首次** load 尝试一次，刷新一律走网络。
  ///
  /// 不用 `preserveContent` 代劳：那个参数表达的是"保留可见内容的重载"，
  /// 与"这是不是本次实例的第一次加载"并不等价（下拉刷新也带它）。
  ///
  /// 语义是"**已尝试过**"而不是"恢复出内容了"：只有显式声明 `allowRestore: true`
  /// 的调用方（`initState` 与 options 就位后的 `didUpdateWidget`）才会进恢复分支，
  /// 且**进分支即置位**（置位点在 `mounted / generation` 检查之后，见 `_load`）。
  /// 021 原本"命中才置位"，是为了让榜单首帧 options 为空的那一轮不消耗尝试机会；
  /// 那个保护现由 `_snapshotOptionReady()` 这个独立门承担 —— 首帧根本进不了分支。
  /// 换成"进分支即置位"顺带修掉了下拉刷新重入恢复分支（刷新会读回自己刚写的快照、
  /// 零网络请求，用户以为刷新了其实什么都没发生）。
  bool _restoreAttempted = false;
  late final String? _fingerprint = widget.registry
      .providerOf(widget.descriptor.sourceKey)
      ?.contextFingerprint;
  bool _contextCheckScheduled = false;

  bool get _usesPixivWaterfall =>
      widget.descriptor.sourceKey.toLowerCase() == 'pixiv' &&
      (widget.entry.kind == ExploreSectionKind.recommend ||
          widget.entry.kind == ExploreSectionKind.ranking);

  bool get _contextMatches =>
      _fingerprint ==
          widget.registry
              .providerOf(widget.descriptor.sourceKey)
              ?.contextFingerprint &&
      (!widget.descriptor.requiresLogin ||
          (widget.registry
                  .providerOf(widget.descriptor.sourceKey)
                  ?.isLoggedIn ??
              false));

  void _contextChanged() {
    if (_contextCheckScheduled) return;
    _contextCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _contextCheckScheduled = false;
      if (mounted) widget.onContextChanged();
    });
  }

  /// 快照 ID：`sourceKey|entryId|optionId|userId`。
  ///
  /// 保存（[_maybeSaveSnapshotAndPinCovers]）与恢复（[_load] 的首次分支）**必须**
  /// 共用本方法：早先保存侧内联了这段算法，若恢复侧再抄一份，任何一侧改口径
  /// （比如换 `userId` 的取值优先级）都会让两边永远命中不了，而且不报错、只静默失效。
  ///
  /// `optionId` 取 `widget.options.first`（榜单类入口的当前选项）；与
  /// `ExploreListController` 的 `state.optionId` 同源 —— 后者由同一份 options 驱动。
  String? _snapshotId() {
    final sourceKey = widget.descriptor.sourceKey;
    final entryId = widget.entry.id;
    final optionId = widget.options.first ?? '';
    final source = ComicSource.find(sourceKey);
    final data = source?.data;
    final userId = (data != null
            ? (data['userId'] ?? data['user_id'])?.toString()
            : null) ??
        'anon';
    return '$sourceKey|$entryId|$optionId|$userId';
  }

  /// 当前 `options` 是否已能代表这个入口的真实选项。
  ///
  /// 榜单入口的选项由 `_SourceExplorePane` 恢复/选择后才传下来，首帧可能为空
  /// （`widget.options` 为空、入口却声明了 `options` 或 `defaultOptionId`）。
  /// 此时 `_snapshotId()` 里的 `optionId` 与写盘时不一致，读快照是白读 ——
  /// 直接等下一轮 `didUpdateWidget`，别把这次尝试当成"已经试过"。
  bool _snapshotOptionReady() {
    final declared = widget.entry.options;
    if (declared.isEmpty && widget.entry.defaultOptionId == null) return true;
    if (widget.options.isEmpty) return false;
    if (declared.isEmpty) return true;
    return declared.any((o) => o.id == widget.options.first);
  }

  /// 当前源的可持久化上下文摘要（快照判废用）。
  ///
  /// `ExploreBindings` 未就绪时用字面量 `'unavailable'`，读写两侧**共用本方法**，
  /// 保证两侧永远得到同一个值（两侧各写一遍是最容易分叉的地方）。
  /// 实读确认：`_buildPage` 在 `ExploreBindings.instance.registry == null` 时
  /// 直接返回错误视图，所以 feed 子树根本不会构建，这条降级在实际时序下不可达；
  /// 保留它只是廉价保险（未来若有人把 feed 挪到 `instance` 之外构建，结果只是
  /// "摘要恒等 ⇒ 多走一次网络"，而不是崩溃），不要删。
  String _currentContextDigest() =>
      ExploreBindings.instance?.contextDigestFor(widget.descriptor.sourceKey) ??
      'unavailable';

  /// 快照是否仍适用于当前上下文。
  ///
  /// **不再看 `ComicSource.onlineGeneration`**：那个值只存在于内存、从不落盘，
  /// 冷启动恒为 0，而上个进程只要 bump 过一次就恒不等 ⇒ 对绝大多数快照恒判废，
  /// 把恢复能力整体废掉（bump 通路有账号退出/重登，以及一次全局设置保存）。
  /// 现在比对的是可持久化的上下文摘要（见 `ExploreBindings.contextDigestFor`），
  /// 它只由已落盘的身份/站点/启用态决定，跨进程守恒。
  ///
  /// 与 ExplorePage 的 `_verifyContext` 取舍不同（那边是清保活 pane）：两者
  /// 今天字段相近，但那边服务于"会话失效"，应当灵敏；这边服务于"跨进程判废"，
  /// 应当保守。刻意各写一份，避免改一处连带影响另一处。
  bool _isSnapshotCompatible(Map<String, dynamic> data) {
    final meta = data['meta'];
    if (meta is! Map) return false;
    return meta['contextDigest'] == _currentContextDigest();
  }

  void _onScroll() {
    final controller = _controller;
    if (_loading ||
        !widget.active ||
        controller == null ||
        !_scroll.hasClients) {
      return;
    }
    if (!_contextMatches) {
      _contextChanged();
      return;
    }
    final state = controller.state;
    if (state.items.every((item) => item.isBlocked)) return;
    if (!state.loading &&
        !state.loadingMore &&
        state.moreError == null &&
        state.hasMore &&
        _scroll.position.extentAfter < 320) {
      unawaited(controller.loadMore());
    }
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _lastRevealToken = widget.queueReveal.value?.token ?? 0;
    widget.queueReveal.addListener(_handleQueueReveal);
    App.displaySettingsVersion.addListener(_onDisplaySettingsChanged);
    QueryCollections.changes.addListener(_onBlockingChanged);
    tagTranslationChanges.addListener(_onBlockingChanged);
    // Capture identity before the first request, rather than after its completion.
    final identity = _fingerprint;
    assert(identity != null);
    // 本次实例的首次加载：允许读快照。
    unawaited(_load(allowRestore: true));
  }

  void _onBlockingChanged() {
    _controller?.applyBlockingResolver(buildExploreBlockingResolver());
    if (mounted) setState(() {});
  }

  void _onDisplaySettingsChanged() {
    if (mounted &&
        (_usesPixivWaterfall ||
            widget.entry.kind == ExploreSectionKind.recommend)) {
      setState(() {});
    }
  }

  /// 处理页面转发的定位请求：只由当前激活的 feed 消费。
  ///
  /// 非激活 pane 不滚动隐藏列表；token 去重保证同一请求不会被重建/切页重放。
  void _handleQueueReveal() {
    final request = widget.queueReveal.value;
    if (request == null || request.token == _lastRevealToken) return;
    _lastRevealToken = request.token;
    if (!mounted || !widget.active) return;
    unawaited(_revealBatchItem(request.key));
  }

  String _batchKeyOf(ComicSource source, BaseComic comic) =>
      '${source.key}:${comic.id}';

  /// 把 session key 定位到当前 feed 的列表或瀑布流分支（53 号计划 D2/D5）。
  ///
  /// - 非 Pixiv 概览（多 section）：按实际渲染行 index 估算，header 高度未知，
  ///   只承诺滚到分区附近（不承诺条目级精度）；
  /// - 非 Pixiv 单列表：按 `onlineComicHeight + 8` 累加精确偏移（起始 8）；
  /// - Pixiv 瀑布流：`SliverMasonryGrid` 无 index→offset，交给
  ///   [revealLazyItem] 估算 + 有限微调；
  /// - 无论是否确认构建都 `flash`：2.4s 窗口内目标一旦构建仍可起播。
  Future<bool> _revealBatchItem(String sessionKey) async {
    if (!mounted || !widget.active) return false;
    final source = ComicSource.find(widget.descriptor.sourceKey);
    if (source == null) return false;

    final overview = _overview;
    if (overview != null && !_usesPixivWaterfall) {
      final index = _overviewRows.indexWhere((row) {
        final comic = row.comic;
        return comic != null && _batchKeyOf(source, comic) == sessionKey;
      });
      if (index < 0) return false;
      final targetComic = _overviewRows[index].comic;
      if (targetComic != null) {
        final blockedBy = buildExploreBlockingResolver()?.call(targetComic);
        if (blockedBy != null &&
            blockedBy != blockingTranslationPending &&
            readHideBlockedComics()) {
          return false;
        }
      }
      final revealed = await revealLazyItem(
        controller: _scroll,
        index: index,
        itemCount: _overviewRows.length,
        targetKey: sessionKey,
        isVisible: () => widget.queueTargetKeys.isBuilt(sessionKey),
        contextOf: () => widget.queueTargetKeys.contextFor(sessionKey),
      );
      // 目标可能在滚动帧内才完成构建；等这一帧结束再发 token，避免高亮层
      // 的 State 在 flash 之后才 init（S6 规定首次构建不补播）。
      await SchedulerBinding.instance.endOfFrame;
      widget.queueHighlight.flash(sessionKey);
      return revealed;
    }

    final items = overview != null
        ? <({BaseComic comic, String? blockedBy})>[
            for (final section in overview.sections)
              ..._recommendItems(section.items),
          ]
        : _recommendItems(
            (_retainedRecommendationState ??
                    _controller?.state ??
                    const ExploreListState())
                .items
                .map((item) => item.comic),
          );
    final index = items.indexWhere(
      (item) => _batchKeyOf(source, item.comic) == sessionKey,
    );
    if (index < 0 || items[index].blockedBy != null) return false;

    double? exactOffset;
    if (!_usesPixivWaterfall && overview == null) {
      var offset = 8.0;
      var exact = true;
      for (var i = 0; i < index; i++) {
        if (items[i].blockedBy != null) {
          exact = false;
          break;
        }
        offset += onlineComicHeight(context, items[i].comic) + 8;
      }
      if (exact) exactOffset = offset;
    }

    final revealed = await revealLazyItem(
      controller: _scroll,
      index: index,
      itemCount: items.length,
      exactOffset: exactOffset,
      targetKey: sessionKey,
      isVisible: () => widget.queueTargetKeys.isBuilt(sessionKey),
      contextOf: () => widget.queueTargetKeys.contextFor(sessionKey),
    );
    await SchedulerBinding.instance.endOfFrame;
    widget.queueHighlight.flash(sessionKey);
    return revealed;
  }

  @override
  void didUpdateWidget(covariant _ExploreFeed oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.queueReveal, widget.queueReveal)) {
      oldWidget.queueReveal.removeListener(_handleQueueReveal);
      _lastRevealToken = widget.queueReveal.value?.token ?? 0;
      widget.queueReveal.addListener(_handleQueueReveal);
    }
    if (widget.options != oldWidget.options) {
      if (_scroll.hasClients) _scroll.jumpTo(0);
      // 榜单首帧 options 为空时读不中快照（见 `_snapshotOptionReady()`），
      // options 就位后的这一轮才是真正该恢复的那一轮：仍允许读盘。
      unawaited(_load(allowRestore: true));
    }
  }

  void _release() {
    _controller?.releaseSession();
    _controller?.dispose();
    _controller = null;
    widget.registry.releaseSession(_session ?? '');
    _session = null;
  }

  @override
  void dispose() {
    _generation++;
    widget.queueReveal.removeListener(_handleQueueReveal);
    App.displaySettingsVersion.removeListener(_onDisplaySettingsChanged);
    QueryCollections.changes.removeListener(_onBlockingChanged);
    tagTranslationChanges.removeListener(_onBlockingChanged);
    _bookmarks.dispose();
    _release();
    _scroll.dispose();
    super.dispose();
  }

  /// 加载当前目标。
  ///
  /// [allowRestore] 是**白名单**：只有"本次实例的首次加载"（`initState`，以及
  /// 榜单首帧 options 就位后的 `didUpdateWidget`）才允许读快照。它默认 false，
  /// 因为 `_load` 有 4 个调用点，其中「下拉刷新」会读回页面自己刚写的那份快照
  /// （零网络请求、用户以为刷新了），「账号变更重载」则会把**陈旧快照盖在新内容上**。
  /// 把"允许读盘"从"靠状态推断"变成"靠调用方声明"。
  Future<void> _load({
    bool preserveContent = false,
    bool allowRestore = false,
    bool manualRefresh = false,
  }) async {
    if (!_contextMatches) {
      _contextChanged();
      return;
    }
    final generation = ++_generation;
    final retainContent = preserveContent &&
        (_overview != null ||
            (_controller?.state.items.isNotEmpty ?? false) ||
            _retainedRecommendationState != null);
    final retainedState = retainContent
        ? _retainedRecommendationState ?? _controller?.state
        : null;
    _bookmarks.reset(preserveConfirmed: retainContent);
    _release();
    setState(() {
      _loading = true;
      _error = null;
      _retainedRecommendationState = retainedState;
      if (!retainContent) {
        _overview = null;
        _overviewRows = [];
      }
    });
    _session = widget.registry.createSession();
    final sourceKey = widget.descriptor.sourceKey;
    if (widget.entry.kind == ExploreSectionKind.recommend &&
        !widget.entry.singlePage) {
      final result = await widget.registry.loadOverview(ExploreRequest(
          sessionId: _session!,
          sourceKey: sourceKey,
          entryId: widget.entry.id));
      if (!mounted || generation != _generation) return;
      if (!_contextMatches) {
        _contextChanged();
        return;
      }
      if (result.errorOrNull?.code != ExploreErrorCode.unsupported) {
        if (retainContent && result.errorOrNull != null) {
          setState(() => _loading = false);
          _showRefreshError(result.errorOrNull!);
          return;
        }
        _bookmarks.reset(preserveConfirmed: retainContent);
        setState(() {
          _overview = result.dataOrNull;
          _overviewRows = [
            for (final section
                in _overview?.sections ?? <ExploreSection>[]) ...[
              (section: section, comic: null, header: true),
              if (section.error != null || section.items.isEmpty)
                (section: section, comic: null, header: false)
              else
                for (final comic in section.items)
                  (section: section, comic: comic, header: false),
            ],
          ];
          _error = result.errorOrNull;
          _retainedRecommendationState = null;
          _loading = false;
        });
        if (manualRefresh && result.errorOrNull == null) {
          setState(() => _presentationRevision++);
        }
        return;
      }
    }
    final controller = ExploreListController(
        registry: widget.registry,
        sourceKey: sourceKey,
        entryId: widget.entry.id,
        sessionId: _session!,
        blockingResolver: buildExploreBlockingResolver());
    _controller = controller;
    controller.addListener(() {
      if (mounted && generation == _generation) setState(() {});
    });

    // 首次加载：持久档下先尝试从快照恢复，命中就跳过首次网络请求。
    //
    // 为什么条件要比 `_keepsExplorePanes`（`keepsAlive`）更严，只认 `'2'`：
    // 快照是**跨进程**产物，而档位 `'1'`（会话内保持）的产品语义是"应用运行
    // 期间保持"——跨重启它必须重拉（见计划验收表：「会话内保持」下重启应重新加载）。
    // 若跟着 `keepsAlive` 一起放行，档位 `'1'` 重启后会拿上次进程落盘的快照顶上，
    // 直接违背该档位的契约。
    //
    // `_restoreAttempted` 由"命中才置位"改为"**进分支即置位**"，配合两道门：
    //   - [allowRestore]：只有 `initState` 与 options 就位后的 `didUpdateWidget`
    //     传 true。刷新/账号变更一律不读盘。
    //   - `_snapshotOptionReady()`：榜单类入口的 options 来自 `_SourceExplorePane`，
    //     首帧可能还是空 —— 那时 `_snapshotId()` 拼出的 `optionId` 与写盘时不同、
    //     必然读不中。**首帧根本进不了这个分支**，所以"options 未就位的轮次不消耗
    //     尝试机会"这条 021 的核心保护继续成立，不需要靠"命中才置位"来实现。
    var restoredFromSnapshot = false;
    if (allowRestore &&
        !_restoreAttempted &&
        _snapshotPolicyIsPersistent() &&
        _snapshotOptionReady()) {
      final snapshotId = _snapshotId();
      if (snapshotId != null) {
        final data = await ExploreSnapshotStore.instance.load(snapshotId);
        // 恢复是异步的：期间用户可能已切源/切档，`_load` 也可能被重入。
        //
        // 置位点**必须在这道检查之后**：若提到分支第一行，则"本轮 load 在磁盘 I/O
        // 完成前就被下一轮抢先"时，旧轮消耗掉了尝试机会却从未真正恢复，紧随的
        // 那一轮 `_restoreAttempted` 已为 true，恢复能力白丢一次。被抢说明有更新的
        // 一轮在处理，应由最新一轮决定是否恢复。
        //
        // 已知残窗（不改，写下来）：置位点仍在下面 `_contextMatches` 早退**之前**，
        // 所以"快照读回来了、但写回 controller 之前上下文就变了"会消耗掉一次尝试
        // 机会、并以 `_contextChanged()` 收场。这是可接受的：`_contextChanged()`
        // 本就让这一轮的产物整体作废，下次进这个上下文是新的 `_ExploreFeedState`，
        // `_restoreAttempted` 归零。
        if (!mounted || generation != _generation) return;
        _restoreAttempted = true;
        if (data != null && _isSnapshotCompatible(data)) {
          controller.restoreFromSnapshot(data);
          if (controller.state.items.isNotEmpty) {
            restoredFromSnapshot = true;
          }
        }
      }
    }

    if (!restoredFromSnapshot) {
      await controller.load(options: widget.options, clearCategory: true);
    }
    if (!mounted || generation != _generation) return;
    if (!_contextMatches) {
      _contextChanged();
      return;
    }
    // Restore the previously loaded range in the new session before replacing
    // the visible grid. Old continuation handles belong to the released session.
    //
    // 快照恢复路径整段跳过：目标范围本来就是"上个会话续到哪"，而快照里的
    // `hasMore`/条目数已经是那一刻的事实，再按 `retainedState` 追一遍既无对象
    // （跨重启时它必为 null）也可能对着快照的选项续页，属于凭空多打一轮网络。
    final targetCount =
        restoredFromSnapshot ? 0 : (retainedState?.items.length ?? 0);
    while (controller.state.error == null &&
        controller.state.moreError == null &&
        controller.state.hasMore &&
        controller.state.items.length < targetCount) {
      final previousCount = controller.state.items.length;
      await controller.loadMore();
      if (!mounted || generation != _generation) return;
      if (!_contextMatches) {
        _contextChanged();
        return;
      }
      if (controller.state.items.length <= previousCount) break;
    }
    final refreshError = controller.state.error ?? controller.state.moreError;
    if (retainContent && refreshError != null) {
      setState(() => _loading = false);
      _showRefreshError(refreshError);
      return;
    }
    _bookmarks.reset(preserveConfirmed: retainContent);
    setState(() {
      _overview = null;
      _overviewRows = [];
      _retainedRecommendationState = null;
      _loading = false;
    });
    if (manualRefresh &&
        controller.state.error == null &&
        controller.state.moreError == null) {
      setState(() => _presentationRevision++);
    }
    // 档位 '2'（跨重启持久）时保存快照及其作品关联。
    //
    // 恢复命中的那一轮**跳过**：盘上那份就是刚读出来的同一份，再序列化原子写一遍
    // 恢复路径没有产生新条目、也没有新的
    // 游标语义（重铸出的新 handle 与旧 handle 在下次启动时都要再重铸，两者等价）。
    // 真正该写盘的下一轮完整 `_load`（刷新 / 从头刷新 / 上下文变更）照常写。
    if (!restoredFromSnapshot) {
      unawaited(_maybeSaveSnapshot(controller));
    }
  }

  /// 持久档只保存业务快照，字节保留由快照存储对账给统一封面账本。
  Future<void> _maybeSaveSnapshot(ExploreListController controller) async {
    // 写盘与读盘用**同一个**判定（`'2'` 专属）：档位 `'1'` 也写的话，
    // 用户先选 `'1'` 落一份、再改到 `'2'` 重启，读到的可能是 `'1'` 时代
    // 那份没有保证的产物。读写对称，不存在"谁写谁读"的口径分歧。
    if (!_snapshotPolicyIsPersistent()) return;
    final snapshot = controller.toSnapshot();
    if (snapshot == null) return;
    final snapshotId = _snapshotId();
    if (snapshotId == null) return;
    // `meta` 写在展开之前，让 `toSnapshot()` 的键保持最后落笔（两者键名不冲突，
    // 固定一种次序即可读性考虑）。恢复侧靠 `meta.contextDigest` 判废。
    //
    // 为什么不是 `onlineGeneration`：那个值只存在于内存、从不落盘，冷启动恒为 0，
    // 上个进程只要 bump 过一次（账号退出/重登、一次全局设置保存）就恒不等，
    // 等于对绝大多数快照恒判废。摘要只由已落盘的身份/站点/启用态决定。
    await ExploreSnapshotStore.instance.save(snapshotId, {
      'meta': {'contextDigest': _currentContextDigest()},
      if (DeclarativeSources.runtimes[widget.descriptor.sourceKey]
          case final runtime?)
        'sourceInstallationId': runtime.installationId,
      ...snapshot,
    });
  }

  void _showRefreshError(ExploreError error) {
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(content: Text('刷新失败：${error.message}')));
  }

  Widget _message(Widget child) => CustomScrollView(
      controller: _scroll,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [SliverFillRemaining(hasScrollBody: false, child: child)]);

  @override
  Widget build(BuildContext context) {
    if (!_contextMatches) {
      _contextChanged();
      return const Center(child: CircularProgressIndicator());
    }
    final source = ComicSource.find(widget.descriptor.sourceKey);
    final error = _retainedRecommendationState == null
        ? _error ?? _controller?.state.error
        : null;
    Widget body;
    if (_loading && _overview == null && _retainedRecommendationState == null) {
      body = _message(const Center(child: CircularProgressIndicator()));
    } else if (error != null) {
      body = _message(exploreListErrorView(
        sourceKey: widget.descriptor.sourceKey,
        error: error,
        onRetry: _load,
        context: context,
      ));
    } else if (source == null) {
      body = _message(const Center(child: Text('源未注册')));
    } else if (_overview != null) {
      final sections = _overview!.sections;
      // 同一作品可能在多个分区重复出现；GlobalKey 只挂到第一个渲染行。
      final firstIndexByBatchKey = <String, int>{};
      for (var i = 0; i < _overviewRows.length; i++) {
        final comic = _overviewRows[i].comic;
        if (comic != null) {
          firstIndexByBatchKey.putIfAbsent(_batchKeyOf(source, comic), () => i);
        }
      }
      body = sections.isEmpty
          ? _message(const Center(child: Text('没有推荐内容')))
          : _usesPixivWaterfall
              ? _recommendOverview(source, sections)
              : ListView.builder(
                  controller: _scroll,
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.only(top: 4, bottom: 12),
                  itemCount: _overviewRows.length,
                  itemBuilder: (_, i) {
                    final row = _overviewRows[i];
                    if (row.header) return _sectionHeader(row.section);
                    final comic = row.comic;
                    return Padding(
                      padding: EdgeInsets.only(
                          bottom: comic == null ||
                                  identical(comic, row.section.items.last)
                              ? 8
                              : 0),
                      child: comic == null
                          ? _sectionMessage(row.section)
                          : _comic(source, comic,
                              attachTargetKey: firstIndexByBatchKey[
                                      _batchKeyOf(source, comic)] ==
                                  i),
                    );
                  });
    } else {
      final state = _retainedRecommendationState ??
          _controller?.state ??
          const ExploreListState();
      final items = state.items;
      body = items.isEmpty && !state.hasMore
          ? _message(const Center(child: Text('没有内容')))
          : _usesPixivWaterfall
              ? _recommendList(source, state)
              : ListView.builder(
                  controller: _scroll,
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.only(top: 4, bottom: 12),
                  itemCount: items.length + 1,
                  itemBuilder: (_, i) => i == items.length
                      ? _footer(state)
                      : _comic(source, items[i].comic));
    }
    return PixivBookmarkFeedbackHost(
      active: widget.active && _contextMatches,
      identity: (
        widget.descriptor.sourceKey,
        widget.entry.id,
        widget.options,
        _generation,
        source == null ? '' : pixivDetailAccountIdentity(source)
      ),
      child: CoverMotionPageHost(
        // 账号维度不进 itemScopeKey：进程级共享已播集合已负责「同作品不重播」，
        // 而账号/令牌字段可能从空到有值地变化，会把「数据就绪」误判成换范围并
        // 清空已播集合（2026-11-27 实机：探索推荐轻滚/分页后旧卡重播）。
        itemScopeKey: Object.hash(
          widget.descriptor.sourceKey,
          widget.entry.id,
          widget.options,
        ),
        presentationScopeKey: _presentationRevision,
        child: Column(children: [
          if (widget.entry.kind == ExploreSectionKind.ranking &&
              widget.descriptor.sourceKey == 'ehentai')
            exploreHintBar(context, widget.entry.description),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () => _load(
                preserveContent: true,
                manualRefresh: true,
              ),
              child: body,
            ),
          ),
        ]),
      ),
    );
  }

  List<({BaseComic comic, String? blockedBy})> _recommendItems(
      Iterable<BaseComic> comics) {
    final resolver = buildExploreBlockingResolver();
    final hide = readHideBlockedComics();
    final result = <({BaseComic comic, String? blockedBy})>[];
    for (final comic in comics) {
      final blockedBy = resolver?.call(comic);
      if (!hide ||
          blockedBy == null ||
          blockedBy == blockingTranslationPending) {
        result.add((comic: comic, blockedBy: blockedBy));
      }
    }
    return result;
  }

  Widget _recommendCard(ComicSource source,
      List<({BaseComic comic, String? blockedBy})> items, int index,
      {bool attachTargetKey = true}) {
    final item = items[index];
    if (item.blockedBy == blockingTranslationPending) {
      return const TagBlockingPendingPlaceholder();
    }
    if (item.blockedBy != null) return const BlockedComicPlaceholder();
    final comic = item.comic;
    final key = '${source.key}:${comic.id}';
    final card = OnlineRecommendationCard(
      key: ValueKey((source.key, comic.id)),
      source: source,
      comic: item.comic,
      requestCategory: source.key == 'pixiv'
          ? CoverOwnerKind.illustrationExplore
          : CoverOwnerKind.comicExplore,
      blockedBy: item.blockedBy,
      bookmarks: _bookmarks,
      actionsEnabled: !_loading,
      feedbackCurrent: widget.active && _contextMatches,
      onAccountsChanged: () {
        widget.onContextChanged();
        if (_contextMatches) {
          unawaited(_load(preserveContent: true));
        }
      },
      // 详情返回时保留当前 feed 和滚动控制器；卡片只校验所选作品的收藏权威态，
      // 整页重载只属于显式刷新或上下文变更。
      detailSessionBuilder: () => _detailSession(
        source,
        items.map((item) => item.comic).toList(),
        paginated: _overview == null,
      ),
      batchSelectionActive: () => widget.batchDownloadSession.isActive,
      onLongPress: () => widget.onSelectBatchComic(source, comic),
      onBatchDownload: () => widget.onSelectBatchComic(source, comic),
    );
    // 探索主栏瀑布流（仅 Pixiv 走 `_recommendGrid`）：卡片根有
    // `Padding(all: 3)`，覆盖层同量内缩才贴住卡片内容矩形（封面圆角 8）；
    // 不分档。几何表见 26 号计划 §7 E2。
    final coverGeometry = SelectionCoverGeometry.forWaterfallCard();
    final highlightedCard = OperationQueueItemHighlight(
      key: widget.active && attachTargetKey
          ? widget.queueTargetKeys.keyFor(key)
          : null,
      controller: widget.queueHighlight,
      targetKey: key,
      radius: coverGeometry.radius,
      inset: coverGeometry.inset,
      child: card,
    );
    return AnimatedBuilder(
      animation: widget.batchDownloadSession,
      child: highlightedCard,
      builder: (context, child) => BatchDownloadSelectionMarker(
        selected: widget.batchDownloadSession.contains(key),
        inset: coverGeometry.inset,
        radius: coverGeometry.radius,
        coverKey: kBatchDownloadSelectionCoverKey,
        child: child!,
      ),
    );
  }

  Widget _recommendGrid(
      ComicSource source, List<({BaseComic comic, String? blockedBy})> items,
      {bool completeSection = false,
      Map<String, int>? firstIndexByBatchKey,
      int itemBaseIndex = 0}) {
    final columns = normalizeIllustWaterfallColumns(
        appdata.settings[illustWaterfallColumnsSettingIndex]);
    bool attachForKey(int index) {
      if (firstIndexByBatchKey == null) return true;
      return firstIndexByBatchKey[_batchKeyOf(source, items[index].comic)] ==
          itemBaseIndex + index;
    }

    if (completeSection) {
      // Overview prefixes can scroll completely out of the leading cache while
      // later sections remain visible. Masonry 0.7.0 then loses column anchors
      // and corrects the whole viewport backwards. Lay out the finite prefix as
      // one box instead; production only pays for the ten recommendation cards.
      // The final (48-item bookmarks) section and paged feeds stay lazy below.
      return SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: StaggeredGrid.count(
            crossAxisCount: columns,
            children: [
              for (var index = 0; index < items.length; index++)
                StaggeredGridTile.fit(
                  crossAxisCellCount: 1,
                  child: _recommendCard(source, items, index,
                      attachTargetKey: attachForKey(index)),
                ),
            ],
          ),
        ),
      );
    }
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      sliver: SliverMasonryGrid.count(
        crossAxisCount: columns,
        childCount: items.length,
        itemBuilder: (_, index) => _recommendCard(source, items, index,
            attachTargetKey: attachForKey(index)),
      ),
    );
  }

  PixivDetailSession _detailSession(ComicSource source, List<BaseComic> items,
      {required bool paginated}) {
    final generation = _generation;
    final controller = _controller;
    final account = pixivDetailAccountIdentity(source);
    return PixivDetailSession(
      scope: PixivDetailScope.recommendation,
      entries: items.map((item) => onlinePixivDetailEntry(source, item)),
      hasMore: paginated && (controller?.state.hasMore ?? false),
      ownerIsCurrent: () =>
          mounted &&
          generation == _generation &&
          _contextMatches &&
          account == pixivDetailAccountIdentity(source) &&
          (!paginated || identical(controller, _controller)),
      loadMore: paginated && controller != null
          ? () async {
              await controller.loadMore();
              final state = controller.state;
              if (state.moreError != null) {
                throw StateError(state.moreError!.message);
              }
              return PixivDetailBatch(
                _recommendItems(state.items.map((item) => item.comic))
                    .map((item) => onlinePixivDetailEntry(source, item.comic)),
                hasMore: state.hasMore,
                allowEmptyContinuation: state.hasMore,
              );
            }
          : null,
    );
  }

  Widget _recommendOverview(ComicSource source, List<ExploreSection> sections) {
    // 同一作品可能在多个分区重复出现；GlobalKey 只允许挂到第一个 occurrence。
    // 先按完整数据算稳定首现 index，itemBuilder 每帧用同一判据，避免滚动重建时
    // key 在 GlobalKey/null 之间切换导致高亮 State 被重建（闪光丢失）。
    final firstIndexByBatchKey = <String, int>{};
    final sectionBaseIndexes = <int, int>{};
    var base = 0;
    for (var index = 0; index < sections.length; index++) {
      sectionBaseIndexes[index] = base;
      if (sections[index].error != null || sections[index].items.isEmpty) {
        continue;
      }
      final items = _recommendItems(sections[index].items);
      for (var i = 0; i < items.length; i++) {
        firstIndexByBatchKey.putIfAbsent(
            _batchKeyOf(source, items[i].comic), () => base + i);
      }
      base += items.length;
    }
    return CustomScrollView(
      key: const Key('explore-recommend-scroll'),
      controller: _scroll,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        for (var index = 0; index < sections.length; index++) ...[
          SliverToBoxAdapter(child: _sectionHeader(sections[index])),
          if (sections[index].error != null || sections[index].items.isEmpty)
            SliverToBoxAdapter(child: _sectionMessage(sections[index]))
          else
            _recommendGrid(source, _recommendItems(sections[index].items),
                completeSection: index < sections.length - 1,
                firstIndexByBatchKey: firstIndexByBatchKey,
                itemBaseIndex: sectionBaseIndexes[index]!),
          const SliverToBoxAdapter(child: SizedBox(height: 8)),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 12)),
      ],
    );
  }

  Widget _recommendList(ComicSource source, ExploreListState state) {
    final items = _recommendItems(state.items.map((item) => item.comic));
    final firstIndexByBatchKey = <String, int>{};
    for (var i = 0; i < items.length; i++) {
      firstIndexByBatchKey.putIfAbsent(
          _batchKeyOf(source, items[i].comic), () => i);
    }
    return CustomScrollView(
      key: const Key('explore-recommend-scroll'),
      controller: _scroll,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        _recommendGrid(source, items,
            firstIndexByBatchKey: firstIndexByBatchKey),
        SliverToBoxAdapter(child: _footer(state)),
        const SliverToBoxAdapter(child: SizedBox(height: 12)),
      ],
    );
  }

  Widget _comic(ComicSource source, BaseComic comic,
      {bool attachTargetKey = true}) {
    final blockedBy = buildExploreBlockingResolver()?.call(comic);
    if (blockedBy == blockingTranslationPending) {
      return const TagBlockingPendingPlaceholder();
    }
    if (blockedBy != null) {
      return readHideBlockedComics()
          ? const SizedBox.shrink()
          : const BlockedComicPlaceholder();
    }
    final key = '${source.key}:${comic.id}';
    final card = OnlineComicListItem(
      source: source,
      comic: comic,
      requestCategory: source.key == 'pixiv'
          ? CoverOwnerKind.illustrationExplore
          : CoverOwnerKind.comicExplore,
      onTap: () {
        if (widget.batchDownloadSession.isActive) {
          widget.onSelectBatchComic(source, comic);
          return;
        }
        if (source.key != 'pixiv') {
          openOnlineComic(context, source, comic);
          return;
        }
        final section = _overview?.sections
            .where(
                (section) => section.items.any((item) => item.id == comic.id))
            .firstOrNull;
        final comics = section?.items ??
            _controller?.state.items.map((item) => item.comic).toList() ??
            [comic];
        openOnlineComic(
          context,
          source,
          comic,
          detailSession: _detailSession(
            source,
            _recommendItems(comics).map((item) => item.comic).toList(),
            paginated: section == null,
          ),
        );
      },
      onLongPress: () => widget.onSelectBatchComic(source, comic),
      onBatchDownload: () => widget.onSelectBatchComic(source, comic),
      highlighted: blockedBy != null,
      trailing: blockedBy == null ? null : Text('已屏蔽：$blockedBy'),
    );
    // 探索主栏列表（非 Pixiv 源）：`OnlineComicListItem` 根即
    // `DownloadedComicTile`，详细档框贴 `InkWell(12)`、简略档按卡片根
    // `Padding(6,8)` 内缩贴 `Material(8)`。档位判定与卡片同源。
    final coverGeometry = SelectionCoverGeometry.forListTile(
      detailed: downloadedTileIsDetailedMode,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: AnimatedBuilder(
        animation: widget.batchDownloadSession,
        child: OperationQueueItemHighlight(
          key: widget.active && attachTargetKey
              ? widget.queueTargetKeys.keyFor(key)
              : null,
          controller: widget.queueHighlight,
          targetKey: key,
          radius: coverGeometry.radius,
          inset: coverGeometry.inset,
          child: card,
        ),
        builder: (context, child) => BatchDownloadSelectionMarker(
          selected: widget.batchDownloadSession.contains(key),
          inset: coverGeometry.inset,
          radius: coverGeometry.radius,
          coverKey: kBatchDownloadSelectionCoverKey,
          child: child!,
        ),
      ),
    );
  }

  Widget _sectionHeader(ExploreSection section) {
    return Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 8, 0),
        child: Row(children: [
          Expanded(
              child: Text(section.title,
                  style: Theme.of(context).textTheme.titleMedium)),
          if (section.moreEntryId != null)
            TextButton(
                onPressed: () {
                  Navigator.of(context).push(AppPageRoute(
                      builder: (_) => ExploreResultPage(
                          sourceKey: widget.descriptor.sourceKey,
                          entryId: section.moreEntryId!,
                          category: section.moreTarget ??
                              ExploreCategoryTarget(
                                  kind: 'section', value: section.id),
                          categoryId: section.id,
                          title: section.title)));
                },
                child: const Text('查看更多')),
        ]));
  }

  /// 分区/页脚的列表错误：登记了诊断能力的源换成中文 title/message 并给出
  /// 「网页排查」；未登记源返回 null，调用方保持原文案（不换文案是防回归契约）。
  OnlineSourceError? _mappedListError(ExploreError error) {
    final sourceKey = widget.descriptor.sourceKey;
    if (!hasOnlineSourceDiagnostics(sourceKey)) return null;
    return onlineSourceErrorFromExplore(
      sourceKey: sourceKey,
      context: OnlineSourceErrorContext.list,
      error: error,
    );
  }

  void _openErrorDiagnostics(OnlineSourceError error) {
    final url = error.diagnosticUrl;
    if (url == null) return;
    unawaited(openOnlineSourceWebDiagnostics(context, url));
  }

  Widget _sectionMessage(ExploreSection section) {
    final error = section.error;
    if (error == null) {
      return const Padding(padding: EdgeInsets.all(16), child: Text('暂无内容'));
    }
    final mapped = _mappedListError(error);
    // 与结果页初始列表/页脚同一判断：行动集合 + URL 同时成立才显示按钮。
    final canOpenWeb =
        mapped != null && exploreErrorHasWebDiagnostics(mapped);
    return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(children: [
          Expanded(child: Text(mapped?.message ?? error.message)),
          if (canOpenWeb)
            TextButton(
                onPressed: () => _openErrorDiagnostics(mapped),
                child: const Text('网页排查')),
          TextButton(onPressed: _load, child: const Text('重试'))
        ]));
  }

  Widget _footer(ExploreListState state) {
    if (state.loadingMore) {
      return const Padding(
          padding: EdgeInsets.all(16),
          child: Center(child: CircularProgressIndicator()));
    }
    final error = _retainedRecommendationState == null
        ? state.moreError
        : _controller?.state.error ?? _controller?.state.moreError;
    final mapped = error == null ? null : _mappedListError(error);
    final canOpenWeb =
        mapped != null && exploreErrorHasWebDiagnostics(mapped);
    if (error != null || state.hasMore) {
      final restart = _retainedRecommendationState != null ||
          error?.code == ExploreErrorCode.expiredContinuation ||
          !state.hasMore;
      return Padding(
          padding: const EdgeInsets.all(12),
          child: Column(children: [
            if (error != null) Text(mapped?.message ?? error.message),
            Wrap(spacing: 8, runSpacing: 4, children: [
              OutlinedButton(
                  onPressed: _loading
                      ? null
                      : restart
                          ? () => _load(
                                preserveContent:
                                    _retainedRecommendationState != null,
                                manualRefresh: true,
                              )
                          : _controller!.loadMore,
                  child: Text(restart
                      ? '从头刷新'
                      : error != null
                          ? '重试'
                          : '加载更多')),
              if (canOpenWeb)
                TextButton(
                    onPressed: () => _openErrorDiagnostics(mapped),
                    child: const Text('网页排查')),
            ]),
          ]));
    }
    return const SizedBox(height: 16);
  }
}
