import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/components/batch_download_operation_queue.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/components/pixiv_bookmark_feedback.dart';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/comic_source/built_in/pixiv.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/illust_cover_size.dart'
    show illustHeaderReadBytes;
import 'package:picakeep/foundation/image_header_size.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_detail_backfill.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show illustFallbackAspectRatio;
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/network/eh_network/eh_models.dart'
    show EhGalleryBrief; // eh_models.dart 已 export brief 模型
import 'package:picakeep/network/nhentai_network/models.dart'
    show NhentaiComicBrief;
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart'
    show prepareOnlineBatchDownloadPlan, readyBatchDownloadPlan;
import 'package:picakeep/network/pixiv_network/pixiv_parsing.dart'
    show pixivProportionalThumbUrl, pixivWaterfallThumbUrls;
import 'package:picakeep/pages/online_comic/online_source_diagnostics.dart';
import 'package:picakeep/pages/online_common/online_card_tag_labels.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';
import 'package:picakeep/pages/online_common/waterfall_columns.dart';
// 118 号计划：在线条目 → 本地收藏的唯一构造 + 与本地收藏「复制到收藏夹」
// 同一套的底部选择面板（2026-12-19 真机反馈后改用它）。
import 'package:picakeep/pages/online_common/online_comic_favorite_item.dart';
// 26 号计划 C2：网络收藏多选 → 导出清单。
import 'package:picakeep/foundation/download_export/download_export_page.dart';
import 'package:picakeep/foundation/download_export/download_export_preferences.dart';
import 'package:picakeep/pages/favorites/favorite_export_adapter.dart';
import 'package:picakeep/pages/favorites/local_folder_copy_sheet.dart';
import 'package:picakeep/pages/share_plaza/plaza_destination.dart';
import 'package:picakeep/pages/share_plaza/plaza_entry.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart'
    show translateOnlineTag;
import 'package:picakeep/tools/tags_translation.dart';
import 'package:picakeep/tools/translations.dart';

typedef NetworkFavoriteBatchEntryBuilder = Future<BatchDownloadEntry?> Function(
    BuildContext context,
    ComicSource source,
    BaseComic comic,
    String? folderId,
    String key);

/// 解码宽度的冗余系数，与 `OnlineWaterfallCard` 的 `_decodeQualityScale` 同口径。
const double _pixivCoverDecodeQualityScale = 1.35;

/// 一次封面头探测任务。URL 必须与卡片**实际显示**的第一档一致，
/// 否则缓存键不同、`_inFlight` 去重失效，"共享缓存"的前提就不成立。
class _CoverProbeJob {
  const _CoverProbeJob(
      {required this.id, required this.url, required this.headers});

  final String id;
  final String url;
  final Map<String, String> headers;
}

/// 缺宽高条目的**一次性封面头探测**（067 §5.4 第 4 条分支 B）。
///
/// ## 成本必须承认
///
/// `OnlineImageManager.getImageFile` 在缓存未命中时会**下载并落盘**
/// （`online_image_manager.dart` 的 `_acquire`：miss → `_inFlight` → `_download`），
/// 所以这是"每条缺宽高的收藏最多额外一次封面下载"，**不是零请求、也不是只读缓存**。
///
/// 压到最低的四条约束（全部是硬要求）：
/// * 只对**缺宽高**的条目触发（有 `width/height` 的直接用，绝不探测）；
/// * 探测 URL 取卡片显示的第一档（`pixivWaterfallThumbUrls(...).first`），与卡片
///   共享同一缓存键与 in-flight 去重；
/// * **并发 4**，且只在卡片真正被 build（即当前屏 ±1 屏）时按需入队；
/// * **失败静默**：不提示、不重试、不写日志噪音 —— 拿不到就保持 3:4。
class _PixivCoverSizeProbe {
  _PixivCoverSizeProbe({required this.onResolved});

  /// 探测命中后的回调（在 State 里 `setState` 让该卡切到真实比例）。
  final void Function(String id, ImageHeaderSize size) onResolved;

  static const int maxConcurrent = 4;

  // 宽高是已加载列表的布局资料，生命周期与本页相同。它们不是图片缓存，
  // 不能先删尺寸再保留 attempted，否则深滚动返回会永久退回占位比例。
  final Map<String, ImageHeaderSize> _resolved = <String, ImageHeaderSize>{};
  final Set<String> _attempted = <String>{};
  final List<_CoverProbeJob> _queue = <_CoverProbeJob>[];
  int _running = 0;
  bool _disposed = false;

  ImageHeaderSize? lookup(String id) => _resolved[id];

  /// 入队（幂等：同一条只尝试一次，失败也不重试）。
  void request(_CoverProbeJob job) {
    if (_disposed) return;
    if (_resolved.containsKey(job.id)) return;
    if (!_attempted.add(job.id)) return;
    if (job.url.trim().isEmpty) return;
    _queue.add(job);
    _drain();
  }

  void _drain() {
    while (!_disposed && _running < maxConcurrent && _queue.isNotEmpty) {
      final job = _queue.removeAt(0);
      _running++;
      unawaited(_run(job));
    }
  }

  Future<void> _run(_CoverProbeJob job) async {
    try {
      // 与 WorkCoverResolver/OnlineWaterfallCard 保持同一重定向策略：
      // Referer/User-Agent 不携带凭据，可以跟随 CDN 迁移；只有 Cookie、
      // Authorization 等凭据请求才禁止把敏感头转发到 Location 目标。
      final hasCredentials = job.headers.keys.any((key) => const {
            'cookie',
            'authorization',
            'proxy-authorization'
          }.contains(key.toLowerCase()));
      final load = await CoverCache.instance.loadNetwork(
          CoverIdentity.fromSource('pixiv', job.id)!, job.url,
          headers: job.headers,
          followRedirects: !hasCredentials,
          requestCategory: CoverOwnerKind.networkFavorite);
      final header = BytesBuilder(copy: false);
      try {
        await for (final chunk in load.stream) {
          final remaining = illustHeaderReadBytes - header.length;
          header.add(
              chunk.length > remaining ? chunk.sublist(0, remaining) : chunk);
          if (header.length >= illustHeaderReadBytes) break;
        }
      } finally {
        await load.cancel?.call();
      }
      final bytes = header.takeBytes();
      final size = parseImageHeaderSize(bytes);
      if (_disposed || size == null) return;
      _resolved[job.id] = size;
      onResolved(job.id, size);
    } catch (_) {
      // 失败静默：非标准头/解码失败/网络失败都保持 3:4。
    } finally {
      _running--;
      if (!_disposed) _drain();
    }
  }

  void dispose() {
    _disposed = true;
    _queue.clear();
    _resolved.clear();
    _attempted.clear();
  }
}

/// 服务端失败里「需要登录」的中文呈现；其它失败返回 `null`（保留原文案）。
///
/// 只给服务端失败的实际落点用：夹列表 `_foldersError`、漫画列表 `_error`、
/// 手动刷新汇总。页面自己的登录前置判断（`source.isLoggedIn` 为假时的
/// `'请先登录该在线源'`）是另一条语义，**不**走这里、也不改文案（计划 64 §P1-2）。
///
/// 登录入口由 [openOnlineSourceLogin] 统一解析（源自带 `onLogin` 或账号容器），
/// 页面只负责在登录返回后重试。
@visibleForTesting
OnlineSourceError? networkFavoriteLoginFailure({
  required String sourceKey,
  required Res<dynamic> res,
}) {
  final loginRequired =
      res.errorCode == ResErrorCode.loginRequired || res.statusCode == 401;
  if (!loginRequired) return null;
  return describeOnlineSourceError(
    sourceKey: sourceKey,
    context: OnlineSourceErrorContext.list,
    rawMessage: res.errorMessageWithoutNull,
    errorCode: res.errorCode,
    statusCode: res.statusCode,
  );
}

/// 失败的实际展示文案：只有「需要登录」映射带标题，其余沿用服务端原文。
String _failureDisplayText(String rawMessage, OnlineSourceError? failure) =>
    failure == null ? rawMessage : '${failure.title}\n${failure.message}';

// ─────────────────────────────────────────────────────────────────────────────
//  NetworkFavoriteWidget — 可内嵌的网络收藏内容（无 Scaffold）
// ─────────────────────────────────────────────────────────────────────────────

class NetworkFavoriteWidget extends StatefulWidget {
  const NetworkFavoriteWidget({
    super.key,
    required this.source,
    required this.onExitSource,
    @visibleForTesting this.batchEntryBuilder,
    @visibleForTesting this.onlineDetailTagsFetcher,
  });

  final ComicSource source;

  /// 从「该源的文件夹列表」再返回一级时调用：让父级清掉 `_selectedNetworkSource`，
  /// 退回网络源列表。本组件无法自行完成——源的选择状态在父级。
  final VoidCallback onExitSource;

  @visibleForTesting
  final NetworkFavoriteBatchEntryBuilder? batchEntryBuilder;

  /// 120 号计划：详情全量 tags 的取数注入口（仅测试注入 fake；生产为 null →
  /// 走真实网络）。只替换「每源网络取数」，分派与拍平在 `online_detail_tags.dart`。
  @visibleForTesting
  final OnlineDetailTagsFetcher? onlineDetailTagsFetcher;

  @override
  State<NetworkFavoriteWidget> createState() => _NetworkFavoriteWidgetState();
}

class _NetworkFavoriteWidgetState extends State<NetworkFavoriteWidget> {
  final _batchDownloadSession = BatchDownloadSession();
  final _pendingBatchKeys = <String>{};
  final _batchRequestVersions = <String, int>{};

  /// 多选 key → 选中时的条目快照。
  ///
  /// `BatchDownloadSession` 只存 key/title，不持有 `BaseComic`；翻页 /
  /// `_rebuildItems` / 屏蔽过滤 / 循环加载都会重建 `_items`，所以批量「收藏到
  /// 本地」按 key 取本快照，不反查 `_items`（否则会漏转已选条目）。
  final _batchSelectedComics = <String, BaseComic>{};

  ComicSource? _batchContextSource;
  int? _batchContextGeneration;
  Object? _batchContextAccount;
  bool? _batchContextEnabled;

  /// 本页主动弹出的「收藏到本地」面板 / 单条「转存本地」对话框打开期间为 true。
  ///
  /// 两者都是本页自己 push 的模态路由（`showLocalFolderCopySheet` 的
  /// `showModalBottomSheet` / `_copyToLocal` 的 `showDialog`），打开期间
  /// `ModalRoute.of(context)?.isCurrent` 会变成 false，但页面并没有离开。
  /// [{_isBatchRequestCurrent}] 用它豁免路由判据，避免在飞 prepare 返回详情时被
  /// 误判过期、`discardIfStale` 清掉已选（120 §13.14.9）。离页/切源/换夹仍由
  /// 其它判据取消（TickerMode、session 活跃、待选 key、版本、来源、夹、账号）。
  bool _localFavoriteOverlayOpen = false;

  // ── 文件夹层 ────────────────────────────────────────────────────────────────
  Map<String, String>? _folders;
  bool _loadingFolders = false;
  String? _foldersError;

  /// 服务端 401 / `loginRequired` 的结构化呈现；非登录失败保持 `null`。
  /// 只为在错误视图里显示「去登录」按钮，文案本身已写进 `_foldersError`。
  OnlineSourceError? _foldersFailure;
  String? _currentFolderId; // null = 文件夹列表; 非null = 漫画列表

  // ── 漫画层 ──────────────────────────────────────────────────────────────────
  final _items = <BaseComic>[];
  int _page = 0;
  int? _maxPage;
  bool _loading = false;
  String? _error;

  /// 漫画列表的「需要登录」结构化呈现（渲染层据此显示「去登录」）。
  OnlineSourceError? _comicFailure;
  int _generation = 0;
  int _presentationRevision = 0;
  int _pixivWaterfallRevision = 0;
  int _coverRenditionRevision = 0;
  Map<String, String> _coverRenditions = {};
  Object? _coverRenditionScope;
  int? _totalCount;

  /// 动效宿主 `CoverMotionPageHost` 的稳定 itemScopeKey 缓存（见 [_coverMotionScopeKey]）。
  String? _coverMotionScopeKeyCache;
  PixivBookmarkFeedbackController? _feedback;

  /// 上次触发翻译表预热时的 locale 语言标签（如 `zh-CN`）。
  ///
  /// 只有它变化才重新预热：`didChangeDependencies` 在本页会因主题/尺寸变化
  /// 被反复调用，无条件预热等于反复发资源请求。
  String? _tagTranslationLocaleTag;

  /// Pixiv 瀑布流的滚动控制器（067）。非 Pixiv 分支用不到它，但一个
  /// `ScrollController` 的持有成本可以忽略，比"按源条件建/销毁"稳。
  final _scrollController = ScrollController();

  /// 非 Pixiv 六源网格的滚动控制器（53 号计划 C2/D3）。
  ///
  /// 该分支此前没有 controller（只靠 NotificationListener 触底续页）；点击
  /// 通知定位必须能主动滚动，所以补一个。`GridView.builder` 显式传它不影响
  /// 既有触底与下拉刷新。
  final _gridScrollController = ScrollController();

  /// `_buildSharedComicGrid` 内 `LayoutBuilder` 记录的网格交叉轴宽度。
  ///
  /// 已减去 GridView 左右各 4dp 的 padding；[SliverGridDelegateWithComics.resolveMetrics]
  /// 需要的是 sliver 内部宽度。首帧 LayoutBuilder 之前为 null，定位时退化为
  /// 按 MediaQuery 宽度估算，下一帧即被记录值覆盖。
  double? _gridCrossAxisExtent;

  /// 操作任务队列（53 号计划 A/B 组组件）：多选准备/提交与导出前置的统一反馈。
  final _operationQueue = OperationQueueController();
  final _queueHighlight = OperationQueueHighlightController();
  final _queueToast = OperationQueueToastController();

  /// sessionKey -> GlobalKey；供点击通知后判断条目是否已构建并 ensureVisible。
  final _queueTargetKeys = OperationQueueTargetKeys();

  /// 缺宽高条目的封面头探测（067 §5.4 分支 B）。
  ///
  /// **按需创建**（可空 + getter）：非 Pixiv 源走的是共用网格分支，永远不会
  /// 碰分支 B，给它们也建一个探测队列（含 Map/Set/队列与回调闭包）纯属浪费；
  /// 更重要的是 `dispose` 里若直接访问 `late final` 字段，会**强制初始化**
  /// 一个从未用过的东西 —— 那正是"非 Pixiv 源也初始化探测"的来源。
  _PixivCoverSizeProbe? _coverProbeState;
  _PixivCoverSizeProbe get _coverProbe =>
      _coverProbeState ??= _PixivCoverSizeProbe(onResolved: _onCoverProbed);

  FavoriteData get _favoriteData => widget.source.favoriteData!;

  bool get _multiFolder => _favoriteData.multiFolder;

  /// 只有 Pixiv 走瀑布流；其它源必须逐字保留原有 `GridView`。
  ///
  /// 这是本页**唯一出口**：`_buildComicList` 是六源共用的，散落判断迟早漏一个。
  bool get _isPixivWaterfall => widget.source.key.toLowerCase() == 'pixiv';

  String _batchEntryKey(BaseComic comic) =>
      '${widget.source.key}:${Uri.encodeComponent(_currentFolderId ?? '')}:${Uri.encodeComponent(comic.id)}';

  bool get _batchSourceContextChanged =>
      !identical(_batchContextSource, widget.source) ||
      _batchContextGeneration != widget.source.onlineGeneration ||
      _batchContextAccount != widget.source.data['token'] ||
      _batchContextEnabled != widget.source.isEnabled;

  void _rememberBatchSourceContext() {
    _batchContextSource = widget.source;
    _batchContextGeneration = widget.source.onlineGeneration;
    _batchContextAccount = widget.source.data['token'];
    _batchContextEnabled = widget.source.isEnabled;
  }

  void _handleSourceAvailabilityChanged() {
    if (!mounted || !_batchSourceContextChanged) return;
    _cancelBatchSelection();
    setState(_rememberBatchSourceContext);
  }

  bool _isBatchRequestCurrent({
    required String key,
    required int requestVersion,
    required ComicSource source,
    required String? folderId,
    required int sourceGeneration,
    required Object? account,
  }) =>
      mounted &&
      TickerMode.valuesOf(context).enabled &&
      // 120 §13.14.9：本页主动弹出的收藏面板 / 单条转存对话框会让本 route
      // 暂时 isCurrent=false，但页面没有离开——期间豁免该判据，避免在飞
      // prepare 晚到被判过期并 discardIfStale 清掉已选；其余判据仍生效，
      // 真正离页、切源、换夹、取消选择仍会取消准备。
      (_localFavoriteOverlayOpen ||
          (ModalRoute.of(context)?.isCurrent ?? true)) &&
      _batchDownloadSession.isActive &&
      _pendingBatchKeys.contains(key) &&
      _batchRequestVersions[key] == requestVersion &&
      identical(source, widget.source) &&
      folderId == _currentFolderId &&
      source.onlineGeneration == sourceGeneration &&
      source.data['token'] == account &&
      source.isEnabled &&
      (!source.requiresLogin || source.isLoggedIn);

  void _cancelPendingBatchRequests() {
    for (final key in _pendingBatchKeys) {
      _batchRequestVersions[key] = (_batchRequestVersions[key] ?? 0) + 1;
    }
    _pendingBatchKeys.clear();
  }

  void _cancelBatchSelection() {
    _cancelPendingBatchRequests();
    _batchDownloadSession.cancel();
    _batchSelectedComics.clear();
  }

  Future<void> _toggleBatchSelection(BaseComic comic) async {
    if (_batchDownloadSession.isSubmitting) return;
    final key = _batchEntryKey(comic);
    if (_batchDownloadSession.contains(key)) {
      if (_pendingBatchKeys.remove(key)) {
        _batchRequestVersions[key] = (_batchRequestVersions[key] ?? 0) + 1;
        if (mounted) setState(() {});
      }
      _batchDownloadSession.remove(key);
      _batchSelectedComics.remove(key);
      return;
    }

    final source = widget.source;
    final batchEntryBuilder = widget.batchEntryBuilder;
    final folderId = _currentFolderId;
    final sourceGeneration = source.onlineGeneration;
    final account = source.data['token'];
    final requestVersion = (_batchRequestVersions[key] ?? 0) + 1;
    _batchRequestVersions[key] = requestVersion;
    final selectionContext = context;
    setState(() => _pendingBatchKeys.add(key));
    final selected = _batchDownloadSession.select(
      key: key,
      title: comic.title,
      prepare: (sessionIsCurrent) async {
        bool isCurrent() =>
            sessionIsCurrent() &&
            _isBatchRequestCurrent(
              key: key,
              requestVersion: requestVersion,
              source: source,
              folderId: folderId,
              sourceGeneration: sourceGeneration,
              account: account,
            );

        void discardIfStale() {
          if (sessionIsCurrent()) {
            _batchDownloadSession.remove(key);
            _batchSelectedComics.remove(key);
          }
        }

        try {
          if (!mounted || !isCurrent()) {
            discardIfStale();
            return null;
          }
          final plan = batchEntryBuilder == null
              ? await prepareOnlineBatchDownloadPlan(
                  source: source,
                  comic: comic,
                  key: key,
                  isCurrent: isCurrent,
                )
              : await batchEntryBuilder(
                  // ignore: use_build_context_synchronously
                  selectionContext,
                  source,
                  comic,
                  folderId,
                  key,
                ).then(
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
          if (isCurrent()) {
            _showBatchMessage('读取作品信息失败：$error',
                status: OperationFeedbackStatus.failed);
          } else {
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
    if (selected && _batchDownloadSession.contains(key)) {
      _batchSelectedComics[key] = comic;
    }
    if (!selected && mounted && _batchRequestVersions[key] == requestVersion) {
      setState(() => _pendingBatchKeys.remove(key));
    }
  }

  void _handleComicTap(BaseComic comic) {
    if (_batchDownloadSession.isActive) {
      unawaited(_toggleBatchSelection(comic));
      return;
    }
    unawaited(_openComic(comic));
  }

  void _handleComicLongPress(BaseComic comic) {
    // 普通态长按就是进入下载多选并选中首项；转存/取消收藏保留在
    // 显式「更多」按钮中，避免长按先弹操作菜单而无法连续选项。
    unawaited(_toggleBatchSelection(comic));
  }

  Future<void> _enqueueBatchSelection() async {
    final results = await _batchDownloadSession.enqueueAll(context: context);
    // 成功/已存在项已移出会话；失败项仍在会话里，保留其快照供重试。
    _batchSelectedComics.removeWhere(
        (key, _) => !_batchDownloadSession.contains(key));
    if (!mounted || results.isEmpty) return;
    final added = results.where((result) => result.wasEnqueued).length;
    final existing = results.where((result) => result.alreadyPresent).length;
    final failed = results.where((result) => !result.succeeded).length;
    final firstFailure = results
        .where((result) => !result.succeeded)
        .map((result) => result.result.errorMessageWithoutNull)
        .firstOrNull;
    final message =
        existing == 0 ? '已加入下载队列 $added 项' : '新增 $added 项，已存在 $existing 项';
    _showBatchMessage(
      failed == 0
          ? message
          : '$message，失败 $failed 项：${firstFailure ?? '请重试'}',
      status: failed == 0
          ? OperationFeedbackStatus.success
          : OperationFeedbackStatus.failed,
    );
  }

  /// 当前多选是否仍与提交时是同一批 key（集合相等）且会话仍活跃。
  bool _isSameBatchSelection(List<String> submittedKeys) {
    if (!_batchDownloadSession.isActive) return false;
    final currentKeys = [
      for (final s in _batchDownloadSession.selections) s.key
    ];
    return currentKeys.length == submittedKeys.length &&
        submittedKeys.every(currentKeys.contains);
  }

  /// 把当前多选的网络收藏条目「收藏到本地」（118 号计划 §6.4；120 §13 免等待）。
  ///
  /// 按 `session.selections` 的顺序取 [_batchSelectedComics] 快照，经
  /// [buildOnlineFavoriteItems] 统一构造与去重；**同步**弹出与本地收藏「复制到
  /// 收藏夹」同一套底部面板（[showLocalFolderCopySheet] 写入模式：无来源夹 + 选中
  /// 条目），面板写库（列表 tags）完成后返回 [LocalFolderCopyOutcome]。
  ///
  /// 120 §13（免等待）：面板之前不再 `await` 取详情，也不显示任何等待/进度提示；
  /// 面板返回且 `outcome != null`（写库成功）后，**在 `if (!mounted) return;`
  /// 之前**用 `unawaited` 启动后台静默补全（[backfillLocalFavoriteDetailTags]：
  /// 对 added/alreadyPresent 关系把 tags 回写为详情全量；失败/空静默，不依赖
  /// 页面）。提示走 [buildLocalFolderCopySummary] 与 [showLocalFolderCopyFeedback]
  /// （`verb: '添加'`）。仅在 `outcome.allCompleted` 且提交后选择集合与提交时一致
  /// 时退出多选态；取消或部分失败保留选择态。
  Future<void> _collectSelectedToLocalFavorites() async {
    // 118 既有并发保护：下载提交中不弹写库面板（保留的入口检查）。
    if (_batchDownloadSession.isSubmitting) return;
    final selections = _batchDownloadSession.selections;
    if (selections.isEmpty) return;

    final submittedKeys = [for (final s in selections) s.key];
    final comics = <BaseComic>[];
    final missingReasons = <String>[];
    for (final selection in selections) {
      final comic = _batchSelectedComics[selection.key];
      if (comic == null) {
        missingReasons.add('有选中条目已失效，请重新选择');
        continue;
      }
      comics.add(comic);
    }
    // 去重（按 (type.key, target)）与「不支持/空 id」汇总都在纯函数里；
    // 页面不各自再写一份循环。
    final built =
        buildOnlineFavoriteItems(source: widget.source, comics: comics);
    final items = built.items;
    final skippedReasons = [...missingReasons, ...built.skipReasons];
    if (!mounted) return;
    if (items.isEmpty && !comics.any((item) => item.id.trim().isNotEmpty)) {
      // 声明式源可能不支持写本地收藏，但仍可按来源身份加入草稿。
      _showBatchMessage(
        skippedReasons.isEmpty
            ? '请先选择要收藏的作品'
            : '无法收藏到本地：${skippedReasons.toSet().join('；')}',
        status: OperationFeedbackStatus.partial,
      );
      return;
    }

    // 点击时快照来源：后台补全用它的 sourceKey（不读之后可能已变的 widget.source）。
    final sourceAtSubmit = widget.source;

    LocalFolderCopyOutcome? outcome;
    // 120 §13.14.9：面板是本页主动 push 的模态路由，打开期间
    // `ModalRoute.isCurrent` 变 false；标出「本页主动弹层」让在飞 prepare
    // 不被误判过期（见 [_isBatchRequestCurrent]）。`finally` 保证关闭/异常/
    // 提前 return 都会复位。
    _localFavoriteOverlayOpen = true;
    final plaza = PlazaDestination([
      for (final comic in comics) plazaEntryFromOnline(sourceAtSubmit, comic),
    ]);
    try {
      outcome = await showLocalFolderCopySheet(
        context,
        // 写库用列表 tags 的 items；详情全量由写库成功后后台补全回写。
        comics: List<FavoriteItem>.unmodifiable(items),
        verb: '添加',
        multiSelect: true,
        allowCreateFolder: true,
        title: '添加到本地收藏',
        plaza: plaza,
      );
    } catch (_) {
      if (mounted) {
        _showBatchMessage('收藏到本地失败，请重试',
            status: OperationFeedbackStatus.failed);
      }
      return;
    } finally {
      _localFavoriteOverlayOpen = false;
    }
    // ★ 后台补全必须在 `if (!mounted) return;` 之前启动：面板关闭瞬间页面可能已
    // 卸载；补全不依赖 BuildContext，仍会把 tags 补成详情全量（120 §13 D10）。
    // 只在写库成功（outcome != null）时启动；取消（null）不补。
    if (outcome != null) {
      unawaited(backfillLocalFavoriteDetailTags(
        sourceKey: sourceAtSubmit.key,
        relations: outcome.results.values.expand((r) => r.relations),
        fetcher: widget.onlineDetailTagsFetcher,
      ));
    }
    if (!mounted) return;

    // 跳过原因只能放在面板**关闭后**提示：面板前调 showOperationFeedback 会
    // 走同一 Overlay 且被模态遮罩盖住。
    final skippedText = skippedReasons.isEmpty
        ? null
        : '未收藏 ${skippedReasons.length} 条：${skippedReasons.toSet().join('；')}';
    if (outcome == null) {
      // 取消（点遮罩 / 返回键 / 下拖）：面板未写库、不改选择态；转入广场分享
      // 时并非取消收藏，不弹「已取消收藏」。
      if (!plaza.confirmed && skippedText != null) {
        _showBatchMessage('已取消收藏；$skippedText',
            status: OperationFeedbackStatus.partial);
      }
      return;
    }

    final sameSelection = _isSameBatchSelection(submittedKeys);
    if (outcome.allCompleted && sameSelection) {
      _cancelBatchSelection();
    }
    final summary = buildLocalFolderCopySummary(outcome, verb: '添加');
    if (skippedText == null) {
      showLocalFolderCopyFeedback(context, outcome, verb: '添加');
      return;
    }
    // 有跳过：结果 + 跳过原因合成**一条**（同一 route 的 feedback host 会同时
    // 保留多个胶囊，分两次提示会叠两条）；status 与无跳过时同口径，仅附加跳过。
    _showBatchMessage(
      '$summary；$skippedText',
      status: localFolderCopyOutcomeStatus(outcome),
    );
  }

  /// 26 号计划 C2：把当前多选的网络收藏导出成清单。
  ///
  /// 口径（计划 §7 C2 边界）：
  /// * 先快照选中条目再 `await`（准备期间列表可能变化）；
  /// * 只反查当前 `_items`，反查不到即忽略（页面切换/刷新清 session 属既有契约）；
  /// * 清单顺序 = `_items` 列表顺序，**不是**点击顺序；
  /// * 导出**不退出**多选（用户可继续操作/再次导出）；
  /// * 翻译必须用 `translateOnlineTag`（`translateFavoriteTag` 带
  ///   `@visibleForTesting`，跨库调用会触发 analyzer 警告）。
  Future<void> _exportSelectedFavoritesManifest() async {
    final selected = <BaseComic>[
      for (final comic in _items)
        if (_batchDownloadSession.contains(_batchEntryKey(comic))) comic,
    ];
    if (selected.isEmpty) return;
    // 53 号计划 C6-12：导出前置只包一层聚合任务（等待→完成/失败常驻），
    // 不接管导出页内部进度/复制/分享；失败原因经轻提示展示。
    final taskId = _operationQueue.begin(text: '正在准备导出清单…');
    try {
      final requests = await buildNetworkFavoriteExportRequests(
        source: widget.source,
        comics: selected,
        translateTag: translateOnlineTag,
      );
      final prefs = await readDownloadExportPreferences();
      if (!mounted) {
        _operationQueue.dismiss(taskId);
        return;
      }
      _operationQueue.complete(taskId, text: '导出清单已准备');
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => DownloadExportFieldConfigPage(
          requests: requests,
          initialFields: prefs.defaultFields,
          style: prefs.style,
        ),
      ));
    } catch (error) {
      _operationQueue.fail(taskId, text: '导出清单准备失败', detail: '$error');
    }
  }

  /// 点击队列条目：先弹轻提示（失败带原因），再做页内定位 + 呼吸闪烁。
  ///
  /// 轻提示与定位都只是增强体验：定位失败（条目已不在当前列表/换源）不弹错、
  /// 不改变选中态；胶囊内没有按钮，重试 = 取消选中再重新选中。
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

  /// 把会话 key 定位到当前列表分支的条目（53 号计划 D3/D4）。
  ///
  /// - 非 Pixiv 六源网格：`_items` 反查 index，按 delegate 的
  ///   `resolveMetrics` 算「行 × 行高 + GridView 顶部 padding 4」的精确偏移；
  /// - Pixiv 瀑布流：`SliverMasonryGrid` 无 index→offset API，交给
  ///   [revealLazyItem] 估算 + 有限微调；
  /// - 无论是否确认构建都 `flash`：2.4s 窗口内目标一旦构建仍可起播。
  Future<bool> _revealBatchItem(String sessionKey) async {
    if (!mounted) return false;
    final index =
        _items.indexWhere((comic) => _batchEntryKey(comic) == sessionKey);
    if (index < 0) return false;
    final waterfall = _isPixivWaterfall;
    final controller = waterfall ? _scrollController : _gridScrollController;
    double? exactOffset;
    if (!waterfall) {
      final crossAxisExtent =
          _gridCrossAxisExtent ?? (MediaQuery.sizeOf(context).width - 8);
      final metrics =
          SliverGridDelegateWithComics().resolveMetrics(crossAxisExtent);
      final row = index ~/ metrics.crossAxisCount;
      exactOffset = 4.0 + row * metrics.mainAxisStride;
    }
    final revealed = await revealLazyItem(
      controller: controller,
      index: index,
      itemCount: _items.length,
      exactOffset: exactOffset,
      targetKey: sessionKey,
      isVisible: () => _queueTargetKeys.isBuilt(sessionKey),
      contextOf: () => _queueTargetKeys.contextFor(sessionKey),
    );
    _queueHighlight.flash(sessionKey);
    return revealed;
  }

  void _showBatchMessage(String message,
      {OperationFeedbackStatus status = OperationFeedbackStatus.success}) {
    if (!mounted) return;
    // 收藏 tab 没有 Scaffold，SnackBar 会丢/串到已下载页；统一走 Overlay。
    showOperationFeedback(context, message,
        kind: OperationFeedbackKind.localFavorite, status: status);
  }

  bool _hasLoginAction(OnlineSourceError? failure) =>
      failure?.actions.contains(OnlineSourceErrorAction.login) ?? false;

  /// 错误视图的「去登录」：打开该源登录入口（含账号容器兜底），返回后重试。
  Future<void> _openLoginThenRetry(Future<void> Function() retry) async {
    await openOnlineSourceLogin(context, widget.source.key);
    if (!mounted) return;
    await retry();
  }

  void _showComicMenu(BaseComic comic, bool canRemove) {
    final key = _batchEntryKey(comic);
    final selected = _batchDownloadSession.contains(key);
    showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: Icon(selected
                  ? Icons.remove_circle_outline
                  : Icons.checklist_outlined),
              title: Text(selected ? '从下载选择中移除' : '多选下载'.tl),
              onTap: () {
                Navigator.pop(ctx);
                unawaited(_toggleBatchSelection(comic));
              },
            ),
            ListTile(
              leading: const Icon(Icons.playlist_add),
              title: Text('转存本地'.tl),
              onTap: () {
                Navigator.pop(ctx);
                _copyToLocal(context, comic);
              },
            ),
            if (canRemove)
              ListTile(
                leading: const Icon(Icons.bookmark_remove_outlined),
                title: Text('取消收藏'.tl),
                onTap: () {
                  Navigator.pop(ctx);
                  _removeFavorite(comic);
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBatchSelectableCard(
    BaseComic comic,
    Widget child, {
    required bool canRemove,
    required SelectionCoverGeometry geometry,
  }) {
    final key = _batchEntryKey(comic);
    return AnimatedBuilder(
      animation: _batchDownloadSession,
      builder: (context, _) => BatchDownloadSelectionMarker(
        selected: _batchDownloadSession.contains(key),
        // 几何由调用点按「分支 × 档位」传进来（网格 / 瀑布流），marker 本身
        // 不猜分支 —— 同一条卡在网格与瀑布流下的可见轮廓圆角不同。
        inset: geometry.inset,
        radius: geometry.radius,
        coverKey: kBatchDownloadSelectionCoverKey,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            // 53 号计划 C2/D3：高亮层包在卡片内容外层、选中覆盖层之内
            // （marker → Stack → highlight → 卡片），零几何变化；GlobalKey 挂在
            // 同一层，供 `isBuilt`/`ensureVisible` 判断该卡是否已被懒构建。
            OperationQueueItemHighlight(
              key: _queueTargetKeys.keyFor(key),
              controller: _queueHighlight,
              targetKey: key,
              radius: geometry.radius,
              inset: geometry.inset,
              child: child,
            ),
            if (_pendingBatchKeys.contains(key))
              PositionedDirectional(
                top: 12,
                end: 12,
                child: IgnorePointer(
                  child: SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _resetCoverRenditions() {
    _coverRenditions = {};
    _coverRenditionScope = null;
  }

  @override
  void initState() {
    super.initState();
    _rememberBatchSourceContext();
    ComicSource.availabilityChanges.addListener(
      _handleSourceAvailabilityChanged,
    );
    // 列数（`settings[156]`）现在也管本页。回调里**只允许**重读列数并 setState：
    // 写成 `_load()` 会让"改个标签行数"变成联网重拉 48 条（032 §R8 的硬约束）。
    App.displaySettingsVersion.addListener(_displaySettingsChanged);
    if (_multiFolder) {
      _loadFolders();
    } else {
      _load(reset: true);
    }
  }

  void _displaySettingsChanged() {
    if (!mounted) return;
    setState(() {});
  }

  /// 翻译表预热入口。
  ///
  /// **必须放在这里（`didChangeDependencies`）而不是 `initState`**：
  /// `Localizations.maybeLocaleOf(context)` 走 `dependOnInheritedWidgetOfExactType`，
  /// 在 `initState` 阶段调用会直接触发 debug 断言
  /// "dependOnInheritedWidgetOfExactType was called before initState() completed"。
  ///
  /// 也不挂在 `_load()` 里：翻译表加载与数据无关，挂上去会让"收藏为空 /
  /// 加载失败"这两种情况拿不到表，且 `_load` 有 reset / 续页两条路径，容易只覆盖一条。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scheduleTagTranslationWarmup();
  }

  /// 语言未变则跳过；变了就按当前 locale 预热。
  ///
  /// 用 `toLanguageTag()`（`zh-CN` / `zh-TW` / `en-US`）而不是 `languageCode`：
  /// 简繁切换只改 script/country，`languageCode` 恒为 `zh`，用后者会把
  /// 「简→繁」判成"没变"，繁体用户永远停在简体译名。
  ///
  /// 兜底用 `App.locale`（读 settings[50]），**不用** `const Locale('zh')`：
  /// 后者会在英文环境误开翻译。
  void _scheduleTagTranslationWarmup() {
    final locale = Localizations.maybeLocaleOf(context) ?? App.locale;
    final tag = locale.toLanguageTag();
    if (_tagTranslationLocaleTag == tag) return;
    _tagTranslationLocaleTag = tag;
    unawaited(_ensureTagTranslations(locale));
  }

  /// 按给定界面语言预热翻译表。
  ///
  /// 口径与搜索结果页一致（`online_comic_list_item.dart`）：只有中文界面 +
  /// EH/NH 两个源才加载；简体走 `tags.json`、繁体走 `tags_tw.json`。
  /// 表未 ready 时 `displayOnlineTag` 一律回原文且**不写缓存**，ready 后由
  /// `tagTranslationChanges` 触发重建，所以这里的失败只需静默。
  ///
  /// 显式接收 [locale] 而不是自己读 context：预热常发生在 async 尾部，
  /// 那时 context 可能已失效（本页换源会整块重建）。
  Future<void> _ensureTagTranslations(Locale locale) async {
    if (locale.languageCode.trim().toLowerCase() != 'zh') return;
    if (!onlineCardTranslatedSources
        .contains(widget.source.key.trim().toLowerCase())) {
      return; // JM / Picacg / Komiic / Pixiv 不加载任何翻译表
    }
    final traditional = locale.scriptCode == 'Hant' ||
        {'TW', 'HK', 'MO'}.contains(locale.countryCode);
    try {
      await (traditional ? loadTagTranslationsTW() : loadTagTranslations());
    } catch (_) {
      // 资源缺失时保持原文，不提示、不影响收藏列表可用性。
    }
  }

  @override
  void dispose() {
    _cancelPendingBatchRequests();
    // 队列控制器先于会话销毁：会话 dispose 会清空条目并 notify，桥接层已随
    // 子树先卸载，不依赖会话通知；这里先取消队列自己的计时器，避免测试/真机上
    // 出现「页面已销毁但完成项 2s 计时器还在跑」。
    _operationQueue.dispose();
    _queueHighlight.dispose();
    _queueToast.dispose();
    _batchDownloadSession.dispose();
    ComicSource.availabilityChanges.removeListener(
      _handleSourceAvailabilityChanged,
    );
    App.displaySettingsVersion.removeListener(_displaySettingsChanged);
    // 只释放**真正创建过**的探测（非 Pixiv 源从未走到分支 B，`_coverProbeState`
    // 仍是 null —— 不能在这里访问 `_coverProbe` getter，那会临时建一个再丢掉）。
    _coverProbeState?.dispose();
    _coverProbeState = null;
    _coverRenditions.clear();
    _coverRenditionScope = null;
    _scrollController.dispose();
    _gridScrollController.dispose();
    super.dispose();
  }

  /// 探测命中：只重排现有条目，**不重新联网拉收藏**。
  void _onCoverProbed(String id, ImageHeaderSize size) {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void didUpdateWidget(NetworkFavoriteWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_batchSourceContextChanged) {
      _cancelBatchSelection();
      _rememberBatchSourceContext();
    }
    if (oldWidget.source.key != widget.source.key) {
      _cancelBatchSelection();
      _generation++;
      _resetCoverRenditions();
      // 换源会改变"要不要加载翻译表"（EH/NH ↔ 其它源），但语言没变，
      // 所以必须先清掉语言标记，否则 `_scheduleTagTranslationWarmup()` 会直接早退。
      _tagTranslationLocaleTag = null;
      _scheduleTagTranslationWarmup();
      _folders = null;
      _currentFolderId = null;
      _foldersError = null;
      _foldersFailure = null;
      _items.clear();
      _page = 0;
      _maxPage = null;
      _loading = false;
      _totalCount = null;
      _error = null;
      _comicFailure = null;
      if (_multiFolder) {
        _loadFolders();
      } else {
        _load(reset: true);
      }
    }
  }

  // ── 文件夹加载 ──────────────────────────────────────────────────────────────

  Future<void> _loadFolders() async {
    if (_loadingFolders) return;
    if (!widget.source.isEnabled) {
      setState(() {
        _foldersError = '漫画源已停用';
        _foldersFailure = null;
      });
      return;
    }
    if (!widget.source.isLoggedIn) {
      // 本地前置判断，文案保持原文（不参与 401 统一映射）。
      setState(() {
        _foldersError = '请先登录该在线源';
        _foldersFailure = null;
      });
      return;
    }
    setState(() {
      _loadingFolders = true;
      _foldersError = null;
      _foldersFailure = null;
    });
    final loader = _favoriteData.loadFolders;
    if (loader == null) {
      // 没有 loadFolders 则直接进漫画列表——前提是源有「全部收藏」这一档。
      //
      // `allFavoritesId == null` 表示**源没有这一档**（venera 语义：JS 源没有
      // 静态常量时恒为 null，见 `comic_source/js_source/favorite_data.dart` 的
      // `jsKnownAllFavoritesFolderIds`）。此时既列不出夹、也进不了列表：不能把
      // `_currentFolderId` 留在 null——build 会按「夹列表」渲染，而 `_folders`
      // 永远是 null，表现为**一直转圈**。明确给一条错误，用户至少知道没内容。
      final allId = _favoriteData.allFavoritesId;
      if (allId == null) {
        setState(() {
          _loadingFolders = false;
          _foldersError = '该源未提供收藏夹列表';
          _foldersFailure = null;
        });
        return;
      }
      setState(() {
        _loadingFolders = false;
        _currentFolderId = allId;
      });
      _load(reset: true);
      return;
    }
    final sourceGeneration = widget.source.onlineGeneration;
    final res = await loader();
    if (!mounted ||
        !widget.source.isEnabled ||
        sourceGeneration != widget.source.onlineGeneration) {
      return;
    }
    if (res.error) {
      // 服务端 401/loginRequired → 中文「需要登录」+「去登录」；其它失败保持原文案。
      final failure = networkFavoriteLoginFailure(
        sourceKey: widget.source.key,
        res: res,
      );
      setState(() {
        _loadingFolders = false;
        _foldersFailure = failure;
        _foldersError = _failureDisplayText(res.errorMessageWithoutNull, failure);
      });
      return;
    }
    final allId = _favoriteData.allFavoritesId;
    final map = <String, String>{};
    if (allId != null && !res.data.containsKey(allId)) {
      map[allId] = '全部';
    }
    map.addAll(res.data);
    setState(() {
      _loadingFolders = false;
      _folders = map;
    });
  }

  // ── 漫画加载 ────────────────────────────────────────────────────────────────

  Future<void> _load({bool reset = false, bool manualRefresh = false}) async {
    if (reset && _batchDownloadSession.isActive) {
      _cancelBatchSelection();
    }
    if (_loading) return;
    if (!widget.source.isEnabled) {
      setState(() {
        _error = '漫画源已停用';
        _comicFailure = null;
      });
      return;
    }
    if (!widget.source.isLoggedIn) {
      // 本地前置判断，文案保持原文（不参与 401 统一映射）。
      setState(() {
        _error = '请先登录该在线源';
        _comicFailure = null;
      });
      return;
    }
    final nextPage = reset ? 1 : _page + 1;
    final generation = reset ? ++_generation : _generation;
    final account = pixivDetailAccountIdentity(widget.source);
    if (!reset && _maxPage != null && _page >= _maxPage!) return;
    if (reset && !manualRefresh && _isPixivWaterfall) {
      _pixivWaterfallRevision++;
      _coverRenditionRevision++;
    }
    setState(() {
      _loading = true;
      _error = null;
      _comicFailure = null;
      if (reset && !manualRefresh) {
        _resetCoverRenditions();
        _items.clear();
        _page = 0;
        _maxPage = null;
        _totalCount = null;
      }
    });
    final sourceGeneration = widget.source.onlineGeneration;
    final coverScope =
        networkFavoriteCoverScopeFor(widget.source, folderId: _currentFolderId);
    final res = await _favoriteData.loadComic(nextPage, _currentFolderId);
    if (!mounted ||
        !widget.source.isEnabled ||
        sourceGeneration != widget.source.onlineGeneration ||
        generation != _generation ||
        coverScope.accountFingerprint !=
            networkFavoriteCoverScopeFor(widget.source,
                    folderId: _currentFolderId)
                .accountFingerprint ||
        (widget.source.key == 'pixiv' &&
            account != pixivDetailAccountIdentity(widget.source))) {
      return;
    }
    // 「本页新增了哪些条目」必须在 `setState` 之前声明：`setState` 闭包是另一个
    // 作用域，声明在里面就在闭包外拿不到，只能在那儿投递 —— 而闭包是 build 前的
    // 同步上下文，不该夹异步落盘。
    final added = <BaseComic>[];
    // 服务端 401/loginRequired → 中文「需要登录」+「去登录」；其它失败保持原文案。
    final failure = networkFavoriteLoginFailure(
      sourceKey: widget.source.key,
      res: res,
    );
    var manualRefreshFailed = false;
    OnlineSourceError? manualRefreshFailure;
    setState(() {
      _loading = false;
      if (res.error) {
        if (manualRefresh && reset && _items.isNotEmpty) {
          manualRefreshFailed = true;
          manualRefreshFailure = failure;
        } else {
          _comicFailure = failure;
          _error = _failureDisplayText(res.errorMessageWithoutNull, failure);
        }
        return;
      }
      _comicFailure = null;
      if (manualRefresh && reset) {
        _resetCoverRenditions();
        _items.clear();
        _page = 0;
        _maxPage = null;
        _totalCount = null;
        if (_isPixivWaterfall) _coverRenditionRevision++;
        _presentationRevision++;
      }
      _page = nextPage;
      final sub = res.subData;
      _maxPage = sub is int ? sub : int.tryParse('$sub');
      if (res is PixivBookmarkSourceResult) _totalCount = res.totalCount;
      final existing = _items.map((item) => item.id).toSet();
      added.addAll(res.data.where((item) => existing.add(item.id)));
      _items.addAll(added);
      if (res.data.isEmpty) _maxPage = _page;
    });
    if (manualRefreshFailed) {
      final refreshFailure = manualRefreshFailure;
      _showBatchMessage(
        refreshFailure == null
            ? '刷新失败：${res.errorMessageWithoutNull}'
            : '刷新失败：${refreshFailure.title}。${refreshFailure.message}',
        status: OperationFeedbackStatus.failed,
      );
      return;
    }
    // 只投递**本次新增**的条目：传整个 `_items` 会让第 1 页每个标签在第 2、3 页
    // 各被记账一次，`encounterCount` 虚高、"待翻译标签"清单排序失真。
    if (added.isNotEmpty) {
      unawaited(rememberNetworkFavoriteCovers(coverScope, added)
          .catchError((Object _) {}));
      unawaited(_reportUntranslatedTags(
        added,
        generation: generation,
        page: nextPage,
      ));
    }
  }

  // ── 动效宿主作用域 ──────────────────────────────────────────────────────────

  /// 动效宿主 `CoverMotionPageHost` 的稳定作用域键。
  ///
  /// `networkFavoriteCoverScopeFor(...)` 的摘要包含 `source.data` 中的账号令牌/用户 id，
  /// 这些值可能在滚动、分页或会话刷新时变化。若每次 build 都重算，宿主会把
  /// 「令牌刷新」误判成「换账号/换收藏夹」并调用 `resetPlayed()` 清空已播集合，
  /// 已显示过的卡片随后滚出/回挂就会重播整卡入场（2026-11-27 实机现象）。
  /// 这里首次计算后缓存，只在收藏夹切换或页面重建时失效。
  String get _coverMotionScopeKey =>
      _coverMotionScopeKeyCache ??=
          networkFavoriteCoverScopeFor(widget.source, folderId: _currentFolderId).key;

  // ── 文件夹选择 ──────────────────────────────────────────────────────────────

  void _selectFolder(String folderId) {
    _cancelBatchSelection();
    _generation++;
    _coverMotionScopeKeyCache = null;
    _resetCoverRenditions();
    setState(() {
      _currentFolderId = folderId;
      _items.clear();
      _page = 0;
      _maxPage = null;
      _loading = false;
      _totalCount = null;
      _error = null;
      _comicFailure = null;
    });
    _load(reset: true);
  }

  void _backToFolders() {
    _cancelBatchSelection();
    _generation++;
    _coverMotionScopeKeyCache = null;
    _resetCoverRenditions();
    setState(() {
      _currentFolderId = null;
      _items.clear();
      _page = 0;
      _maxPage = null;
      _loading = false;
      _totalCount = null;
      _error = null;
      _comicFailure = null;
    });
    // 如果文件夹列表需要刷新（如首次进入时 loader 返回错误）可在此重新调用
  }

  // ── 其他操作 ────────────────────────────────────────────────────────────────

  Future<void> _openComic(BaseComic comic) async {
    final source = widget.source;
    if (source.key != 'pixiv') {
      await openOnlineComic(context, source, comic);
      return;
    }
    final generation = _generation;
    final folder = _currentFolderId;
    final account = pixivDetailAccountIdentity(source);
    bool isCurrent() =>
        mounted &&
        generation == _generation &&
        folder == _currentFolderId &&
        source == widget.source &&
        account == pixivDetailAccountIdentity(source);
    final session = PixivDetailSession(
      scope: PixivDetailScope.platformFavorites,
      entries: _items.map((item) => onlinePixivDetailEntry(source, item)),
      hasMore: _maxPage == null || _page < _maxPage!,
      total: _totalCount,
      ownerIsCurrent: isCurrent,
      loadMore: () async {
        if (_loading) throw StateError('入口正在加载');
        await _load();
        if (_error != null) throw StateError(_error!);
        return PixivDetailBatch(
          _items.map((item) => onlinePixivDetailEntry(source, item)),
          hasMore: _maxPage == null || _page < _maxPage!,
          total: _totalCount,
        );
      },
    );
    // 详情路由返回时继续复用内存中的瀑布流列表和控制器。返回不等于刷新列表；
    // 重建会重新排列网格并丢失滚动锚点。手动刷新和触底续页仍走各自的 _load 路径。
    await openOnlineComic(context, source, comic, detailSession: session);
  }

  Future<void> _copyToLocal(BuildContext parentCtx, BaseComic comic) async {
    final sourceAtSubmit = widget.source;
    // 118 号计划：统一构造（内置 6 源按真枚举；JS 写 `js:` 包装 + 原始 key 哈希）。
    // 声明式/未知源只提示、不进对话框、不写库（不再回落到 picacg 错数据）。
    final build =
        buildOnlineFavoriteItem(source: sourceAtSubmit, comic: comic);
    final item = build.item;
    if (item == null) {
      _showBatchMessage(build.reason ?? '该来源暂不支持收藏到本地',
          status: OperationFeedbackStatus.failed);
      return;
    }
    // 120 §13：立即弹对话框（写库用列表 tags 的 item）；详情全量由确认写库成功
    // 后的后台静默补全回写（见下方 `addComic` 返回后）。
    // 这里只是"取夹名列表"，不是换根/显式刷新：用 ensureReady 等根租约后按需
    // 打开，避免在切根窗口里强行 init 把刚重开的句柄再关一次（generation 抖动）。
    await LocalFavoritesManager().ensureReady();
    if (!parentCtx.mounted) return;
    if (!identical(widget.source, sourceAtSubmit)) return;
    final folders = LocalFavoritesManager().folderNames;
    String? folder = folders.isEmpty ? null : folders.first;
    // 120 §13.14.9：单条转存对话框同样是本页主动 push 的模态路由，打开期间
    // `ModalRoute.isCurrent` 变 false；标出「本页主动弹层」让在飞 prepare 不被
    // 误判过期（见 [_isBatchRequestCurrent]）。`finally` 保证关闭/异常都复位。
    _localFavoriteOverlayOpen = true;
    try {
      await showDialog<void>(
        context: parentCtx,
        builder: (dialogCtx) => StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            title: Text('转存本地'.tl),
            content: folders.isEmpty
                ? Text('请先创建本地收藏夹'.tl)
                : DropdownButtonFormField<String>(
                    initialValue: folder,
                    decoration: const InputDecoration(
                      labelText: '收藏夹',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final name in folders)
                        DropdownMenuItem(value: name, child: Text(name)),
                    ],
                    onChanged: (v) => setDialogState(() => folder = v),
                  ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogCtx),
                child: Text('取消'.tl),
              ),
              FilledButton(
                onPressed: folder == null
                    ? null
                    : () async {
                        final target = folder!;
                        // 写库是持久完成 Future：先 await，再关对话框与提示。
                        // 关掉对话框后只用 parentCtx（它还活着），不能用已销毁的
                        // dialogCtx 弹提示，否则提示随对话框一起消失。
                        LocalFavoriteAddStatus status;
                        try {
                          status = await LocalFavoritesManager()
                              .addComic(target, item);
                        } catch (_) {
                          status = LocalFavoriteAddStatus.failed;
                        }
                        // ★ 写库成功后、`if (!parentCtx.mounted) return;` **之前**启动
                        // 后台补全（120 §13 D10）：不依赖页面/Context，页面同时卸载
                        // 也会把 tags 补成详情全量；failed（未写入）不补。
                        if (status != LocalFavoriteAddStatus.failed) {
                          unawaited(backfillLocalFavoriteDetailTags(
                            sourceKey: sourceAtSubmit.key,
                            relations: [
                              LocalFavoriteRelationResult(
                                target,
                                item.target,
                                item.type,
                                status,
                              ),
                            ],
                            fetcher: widget.onlineDetailTagsFetcher,
                          ));
                        }
                        if (!parentCtx.mounted) return;
                        Navigator.pop(dialogCtx);
                        showOperationFeedback(
                            parentCtx,
                            status == LocalFavoriteAddStatus.failed
                                ? '转存失败，请重试'
                                : status == LocalFavoriteAddStatus.alreadyPresent
                                    ? '已在本地收藏夹中'
                                    : '已转存本地',
                            kind: OperationFeedbackKind.localFavorite,
                            // 042：只有「新增了一条本地收藏关系」才播填充；
                            // 已存在（existing）与失败都不播，别把 existing 当取消。
                            favoriteTarget: status == LocalFavoriteAddStatus.added
                                ? true
                                : null,
                            status: status == LocalFavoriteAddStatus.failed
                                ? OperationFeedbackStatus.failed
                                : status == LocalFavoriteAddStatus.alreadyPresent
                                    ? OperationFeedbackStatus.existing
                                    : OperationFeedbackStatus.success);
                      },
                child: Text('确认'.tl),
              ),
            ],
          ),
        ),
      );
    } finally {
      _localFavoriteOverlayOpen = false;
    }
  }

  Future<void> _removeFavorite(BaseComic comic) async {
    final del = _favoriteData.addOrDelFavorite;
    if (del == null) return;
    final source = widget.source;
    final account = pixivDetailAccountIdentity(source);
    final generation = _generation;
    final coverScope =
        networkFavoriteCoverScopeFor(source, folderId: _currentFolderId);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('取消收藏'.tl),
        content: Text('确定要取消收藏「${comic.title}」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('取消'.tl),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('确认'.tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (source != widget.source ||
        generation != _generation ||
        account != pixivDetailAccountIdentity(source)) {
      showOperationFeedback(context, '账号或来源已改变，请重新确认',
          status: OperationFeedbackStatus.failed);
      return;
    }
    if (coverScope.accountFingerprint !=
        networkFavoriteCoverScopeFor(source, folderId: _currentFolderId)
            .accountFingerprint) {
      showOperationFeedback(context, '账号已改变，请重新确认',
          status: OperationFeedbackStatus.failed);
      return;
    }
    final pixiv = source.key == 'pixiv';
    final ticket =
        pixiv ? _feedback?.capture(account: account, workId: comic.id) : null;
    if (pixiv &&
        (ticket?.isCurrent ?? false) &&
        !MediaQuery.disableAnimationsOf(context)) {
      HapticFeedback.selectionClick();
    }
    ticket?.startWaiting(target: false);
    final generalTicket = pixiv
        ? null
        : beginOperationFeedback(context, '正在取消网络收藏…',
            identityIsCurrent: () =>
                mounted &&
                source == widget.source &&
                generation == _generation &&
                account == pixivDetailAccountIdentity(source),
            // 041：取消方向只做淡出。
            favoriteTarget: false);
    try {
      final res = await del(comic, false);
      if (res.success) {
        unawaited(recordNetworkFavoriteCoverChange(coverScope, comic.id,
                isFavorite: false)
            .catchError((Object _) {}));
      }
      if (!mounted) {
        ticket?.cancelWaiting();
        return;
      }
      if ((source != widget.source ||
          generation != _generation ||
          account != pixivDetailAccountIdentity(source))) {
        ticket?.cancelWaiting();
        return;
      }
      if (res.success) {
        setState(() {
          if (_items.remove(comic) && pixiv) _pixivWaterfallRevision++;
        });
        if (pixiv) ticket?.finish(const PixivBookmarkFeedbackMessage.removed());
        generalTicket?.finish('已取消网络收藏');
      } else if (pixiv) {
        ticket?.finish(
            PixivBookmarkFeedbackMessage.failed(res.errorMessageWithoutNull));
      } else {
        generalTicket?.finish('取消网络收藏失败',
            status: OperationFeedbackStatus.failed);
      }
    } catch (_) {
      if (pixiv) {
        ticket?.finish(PixivBookmarkFeedbackMessage.failed('未能确认操作结果'));
      } else {
        generalTicket?.finish('未能确认取消收藏结果',
            status: OperationFeedbackStatus.failed);
      }
    } finally {
      ticket?.cancelWaiting();
      generalTicket?.cancel();
    }
  }

  // ── 构建 ────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    // 网络收藏视图内有两级，系统返回要逐级退出，而不是冒泡到 NaviPane 去
    // 切主 tab / 退出应用：
    //   ① 文件夹内的漫画列表 → 收起回该源的文件夹列表
    //   ② 该源的文件夹列表    → 退回网络源列表（`onExitSource`）
    //
    // 本组件只在某个源被选中时挂载，所以这里可以恒定 `canPop: false`，
    // 由下面的回调自己区分两级。父级 `MainFavoritesPage` 的 PopScope 判据是
    // `_currentFolder == null`，在网络视图下恒为 true（源选择与本地收藏夹互斥），
    // 因此不参与竞争，这里就是网络视图唯一的返回消费者。
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_batchDownloadSession.isActive) {
          _cancelBatchSelection();
          return;
        }
        if (_currentFolderId != null && _multiFolder) {
          _backToFolders();
          return;
        }
        // _multiFolder 为 false 的源没有文件夹列表这一级（initState 直接把
        // _currentFolderId 置为 allFavoritesId），收起只会回到同一列表，
        // 所以直接退出该源。
        widget.onExitSource();
      },
      child: _buildBody(),
    );
  }

  Widget _buildBody() {
    final Widget content;
    if (widget.source.key != 'pixiv') {
      content = _multiFolder && _currentFolderId == null
          ? _buildFolderList()
          : _buildComicList();
    } else {
      content = PixivBookmarkFeedbackHost(
        identity: (
          widget.source.key,
          pixivDetailAccountIdentity(widget.source),
          _currentFolderId,
          _generation
        ),
        child: Builder(builder: (context) {
          _feedback = PixivBookmarkFeedbackHost.maybeOf(context);
          return _multiFolder && _currentFolderId == null
              ? _buildFolderList()
              : _buildComicList();
        }),
      );
    }
    // 53 号计划 B1/C2：整页只挂一个桥接层，把会话逐条投影到队列；它只返回
    // child，不参与布局，包在 folder/comic 两个分支外层可避免切分支时重建。
    return BatchDownloadOperationQueueBinding(
      session: _batchDownloadSession,
      queue: _operationQueue,
      child: content,
    );
  }

  Widget _buildFolderList() {
    if (_foldersError != null) {
      final failure = _foldersFailure;
      return Center(
        // 服务端 401 的正文比原文案长，窄屏/大字号下要能滚动，不能挤出屏幕。
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_foldersError!,
                  textAlign: TextAlign.center,
                  style:
                      TextStyle(color: Theme.of(context).colorScheme.error)),
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('network-favorites-folders-retry'),
                    onPressed: _loadFolders,
                    icon: const Icon(Icons.refresh),
                    label: Text('重试'.tl),
                  ),
                  if (_hasLoginAction(failure))
                    OutlinedButton(
                      key: const ValueKey('network-favorites-folders-login'),
                      onPressed: () => _openLoginThenRetry(_loadFolders),
                      child: Text('去登录'.tl),
                    ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    if (_loadingFolders || _folders == null) {
      return const Center(child: CircularProgressIndicator());
    }

    final folders = _folders!;
    if (folders.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('暂无收藏夹'.tl),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _loadFolders,
              icon: const Icon(Icons.refresh),
              label: Text('刷新'.tl),
            ),
          ],
        ),
      );
    }

    // 无底栏分支：安全区 + 24dp（53 号计划 §7 A3）。这里没有 ActionBar，
    // includeSafeArea 置 true 由宿主自己吃掉底部 inset，避免胶囊贴到系统导航条。
    return OperationQueueFeedbackHostFromApp(
      controller: _operationQueue,
      toastController: _queueToast,
      bottomOffset: 24,
      includeSafeArea: true,
      onTapTask: _handleQueueTaskTap,
      child: ListView.builder(
        padding: const EdgeInsets.only(bottom: 80, top: 8),
        itemCount: folders.length,
        itemBuilder: (context, index) {
          final entry = folders.entries.elementAt(index);
          return ListTile(
            leading: Icon(
              Icons.folder_outlined,
              color: Theme.of(context).colorScheme.primary,
            ),
            title: Text(entry.value),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _selectFolder(entry.key),
          );
        },
      ),
    );
  }

  Widget _buildComicList() {
    final folderName = _multiFolder
        ? (_folders?[_currentFolderId] ?? _currentFolderId ?? '')
        : null;

    if (_error != null) {
      return Column(
        children: [
          if (_multiFolder && folderName != null)
            _FolderHeader(
              name: folderName,
              onBack: _backToFolders,
            ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_error!,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error)),
                    const SizedBox(height: 12),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          key: const ValueKey('network-favorites-comics-retry'),
                          onPressed: () => _load(reset: true),
                          icon: const Icon(Icons.refresh),
                          label: Text('重试'.tl),
                        ),
                        if (_hasLoginAction(_comicFailure))
                          OutlinedButton(
                            key: const ValueKey(
                                'network-favorites-comics-login'),
                            onPressed: () => _openLoginThenRetry(
                                () => _load(reset: true)),
                            child: Text('去登录'.tl),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    }

    if (_items.isEmpty && !_loading) {
      return Column(
        children: [
          if (_multiFolder && folderName != null)
            _FolderHeader(
              name: folderName,
              onBack: _backToFolders,
            ),
          Expanded(
            child: Center(
              child: FilledButton.icon(
                onPressed: () => _load(reset: true),
                icon: const Icon(Icons.refresh),
                label: Text('加载收藏'.tl),
              ),
            ),
          ),
        ],
      );
    }

    final canRemove = _favoriteData.addOrDelFavorite != null;

    // ── 非 Pixiv：原有 Column + NotificationListener + RefreshIndicator +
    //    GridView.builder(SliverGridDelegateWithComics) 逐字保留，一行不改。
    // 必须是**早退**而不是"整体替换返回值"：本方法被六个源共用（`_buildBody`
    // 只给 Pixiv 多包了一层反馈宿主），直接替换会让 JM/EH/NH/Picacg/Komiic 的
    // 收藏页一起变瀑布流，而且没有任何报错（019 轮 012 的同型错误）。
    if (!_isPixivWaterfall) {
      return _buildSharedComicGrid(canRemove, folderName);
    }
    // Pixiv 分支不传 `folderName`：`multiFolder: false` 的源没有文件夹层，
    // 传进去只会是个永远为 null 的未使用形参。
    return _buildPixivWaterfallList(canRemove);
  }

  /// 卡片标签的显示名序列。原始 `comic.tags` 一字不动：
  /// `author`（`resolveSourceAuthors` 找 `artist:` 前缀）、`_copyToLocal`
  /// （写入本地收藏的 tags）、去重与详情跳转全部继续读原值。
  List<String> _cardTagLabels(BaseComic comic, Locale locale) =>
      onlineCardTagLabels(
        sourceKey: widget.source.key,
        rawTags: comic.tags,
        locale: locale,
      );

  /// 六源共用的原网格（非 Pixiv 分支，**保持改动前逐字行为**）。
  Widget _buildSharedComicGrid(bool canRemove, String? folderName) {
    // 在本 State 的 build 上下文里取一次：`maybeLocaleOf` 是 InheritedWidget
    // 依赖查询，放进 `itemBuilder` 会让每个卡片各查一次（一屏 12~48 次）。
    // 兜底用 `App.locale`（读 settings[50]），不用 `const Locale('zh')`。
    final cardLocale = Localizations.maybeLocaleOf(context) ?? App.locale;
    final itemIndices = <Key, int>{
      for (var index = 0; index < _items.length; index++)
        ValueKey<String>(
          'network-favorite-item:${widget.source.key}:${_items[index].id}',
        ): index,
    };
    return Column(
      children: [
        if (_multiFolder && folderName != null)
          _FolderHeader(name: folderName, onBack: _backToFolders),
        Expanded(
          child: OperationQueueFeedbackHostFromApp(
            controller: _operationQueue,
            toastController: _queueToast,
            // 有 ActionBar 的页面：底栏由 Column 自然扣除，这里只留 12dp
            // 间隙；includeSafeArea=false 避免与 ActionBar 的 SafeArea 双算。
            bottomOffset: 12,
            includeSafeArea: false,
            onTapTask: _handleQueueTaskTap,
            child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n is ScrollEndNotification &&
                  n.metrics.pixels >= n.metrics.maxScrollExtent - 200) {
                _load();
              }
              return false;
            },
            child: RefreshIndicator(
              onRefresh: () => _load(reset: true, manualRefresh: true),
              child: ValueListenableBuilder<int>(
                valueListenable: tagTranslationChanges,
                // 回调里**只允许**重建网格。绝不能调 `_load()`：那会让"翻译表 300ms
                // 后 ready"变成"联网重拉 48 条收藏"（067 R11 的同型陷阱）。
                // 也不在这里 `loadTagTranslations()`：预热由 `didChangeDependencies`
                // 负责，build 期再发起加载会让每次滚动/翻页都白调一次。
                builder: (context, _, __) => CoverMotionPageHost(
                  itemScopeKey: _coverMotionScopeKey,
                  presentationScopeKey: _presentationRevision,
                  child: LayoutBuilder(builder: (context, constraints) {
                    // GridView 左右各 4dp padding：sliver 交叉轴宽度 = 可用宽 - 8。
                    // 记录后供点击通知定位按同一 delegate 精确算行偏移。
                    _gridCrossAxisExtent =
                        math.max(0.0, constraints.maxWidth - 8);
                    return GridView.builder(
                      controller: _gridScrollController,
                      // 显式 controller 会让 ScrollView 不再自动取
                      // AlwaysScrollableScrollPhysics（primary 分支）；不补这一行，
                      // 内容不足一屏时下拉刷新会静默失效（本页 1 条收藏即触发）。
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: const EdgeInsets.only(
                          bottom: 80, left: 4, right: 4, top: 4),
                    gridDelegate: SliverGridDelegateWithComics(),
                    findChildIndexCallback: (key) => itemIndices[key],
                    itemCount: _items.length + (_loading ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index >= _items.length) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final comic = _items[index];
                      final headers =
                          widget.source.imageHeadersBuilder?.call(comic) ?? {};
                      final imageProvider = onlineComicCoverProvider(
                          source: widget.source,
                          comic: comic,
                          headers: headers,
                          requestCategory: CoverOwnerKind.networkFavorite);
                      // 在线收藏只读「online」这一套（不区分源）：同一页面里 source
                      // 固定，逐条读取没有额外信息量。
                      final cardConfig = readOnlineComicTileDisplayConfig();
                      return KeyedSubtree(
                        key: ValueKey<String>(
                          'network-favorite-item:${widget.source.key}:${comic.id}',
                        ),
                        child: _buildBatchSelectableCard(
                          comic,
                          Padding(
                            padding: const EdgeInsets.all(2),
                            child: DownloadedComicTile(
                              cardDisplayConfig: cardConfig,
                              name: comic.title,
                              // ⚠️ `author` 必须继续用 `comic.tags`：把它换成显示名
                              // 会剥掉 `artist:` 前缀，EH 作者位会**静默变空**
                              // （不报错、不抛异常，只是没字）。
                              author: resolveSourceAuthors(
                                source: widget.source.key,
                                flatTags: comic.tags,
                                fallbackAuthor: comic.subTitle,
                              ).join(', '),
                              imagePath: File(''),
                              imageProvider: imageProvider,
                              optimizeCoverDecode: true,
                              gaplessCoverPlayback: true,
                              type: null,
                              // 只有显示名走翻译；原始 `comic.tags` 仍是转存本地、
                              // 作者解析、去重与详情跳转的唯一数据来源。
                              tag: _cardTagLabels(comic, cardLocale),
                              size: displaySourceInfoLine(
                                source: widget.source.key,
                                comicId: comic.id,
                                description: comic.description,
                                showId: cardConfig.showId,
                              ),
                              onTap: () => _handleComicTap(comic),
                              onLongTap: () => _handleComicLongPress(comic),
                              onSecondaryTap: (_) =>
                                  _showComicMenu(comic, canRemove),
                            ),
                          ),
                          canRemove: canRemove,
                          // 普通网格：marker 包 `Padding(all: 2)` → 卡片；
                          // 详细档贴 `InkWell(12)`，简略档框只包整格（8）。
                          geometry: SelectionCoverGeometry.forGridTile(
                            detailed: downloadedTileIsDetailedMode,
                          ),
                        ),
                      );
                    },
                    );
                  }),
                ),
              ),
            ),
          ),
          ),
        ),
        BatchDownloadActionBar(
          session: _batchDownloadSession,
          onCancel: _cancelBatchSelection,
          onDownload: _enqueueBatchSelection,
          onAddToLocalFavorite: _collectSelectedToLocalFavorites,
          onExportManifest: _exportSelectedFavoritesManifest,
          // 53 号计划 C6：旧「正在准备/提交下载…」浮层由新的操作任务队列接管，
          // 关闭旧 binding 避免双通道同屏（与探索/搜索结果页同款）。
          disableLegacyFeedback: true,
        ),
      ],
    );
  }

  /// Pixiv 收藏：与本地插画/搜索结果/相关作品同一套列数与卡片语言。
  ///
  /// 不接收 `folderName`：Pixiv `multiFolder: false`（`built_in/pixiv.dart`），
  /// 本分支没有文件夹层，`_currentFolderId` 恒 null。
  Widget _buildPixivWaterfallList(bool canRemove) {
    final scope = (
      widget.source.key,
      pixivDetailAccountIdentity(widget.source),
      widget.source.data['userId']?.toString(),
      _currentFolderId,
      _coverRenditionRevision,
      CoverCache.instance.viewRevision,
    );
    if (_coverRenditionScope != scope) {
      // 与已加载列表同寿命；换 Map 后旧卡片的迟到帧只能写入已退休记录，
      // 不能污染刷新、换账号或切文件夹后的新列表。
      _coverRenditions = {};
      _coverRenditionScope = scope;
    }
    final coverRenditions = _coverRenditions;
    final itemIndices = <Key, int>{
      for (var index = 0; index < _items.length; index++)
        ValueKey<String>('pixiv-favorite-item-${_items[index].id}'): index,
    };
    final columns = readWaterfallColumns();
    final dpr =
        MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0).toDouble();
    return LayoutBuilder(builder: (context, constraints) {
      final viewportWidth = constraints.maxWidth;
      return Column(children: [
        // Pixiv `multiFolder: false`（`built_in/pixiv.dart`），本方法里**无需**
        // `_FolderHeader`；文件夹层只存在于 multiFolder 源（走另一分支）。
        Expanded(
          child: OperationQueueFeedbackHostFromApp(
            controller: _operationQueue,
            toastController: _queueToast,
            bottomOffset: 12,
            includeSafeArea: false,
            onTapTask: _handleQueueTaskTap,
            child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              // 原样保留触底续页。
              if (n is ScrollEndNotification &&
                  n.metrics.pixels >= n.metrics.maxScrollExtent - 200) {
                _load();
              }
              return false;
            },
            child: RefreshIndicator(
              // 原样保留下拉刷新。
              onRefresh: () => _load(reset: true, manualRefresh: true),
              child: CoverMotionPageHost(
                itemScopeKey: _coverMotionScopeKey,
                presentationScopeKey: _presentationRevision,
                child: CustomScrollView(
                  key: const ValueKey('pixiv-network-favorites-waterfall'),
                  controller: _scrollController,
                  physics: const AlwaysScrollableScrollPhysics(),
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(2, 4, 2, 80),
                      sliver: KeyedSubtree(
                        // 尾部续页保留已有 index 与列高，不能换 Key，否则深处滚动会
                        // 被新网格纠正回顶部；重载或删中间项才重建，避免留洞。
                        key: ValueKey(
                            (_currentFolderId, _pixivWaterfallRevision)),
                        child: SliverMasonryGrid(
                          key: const ValueKey('pixiv-favorites-masonry'),
                          gridDelegate:
                              SliverSimpleGridDelegateWithFixedCrossAxisCount(
                                  crossAxisCount: columns),
                          delegate: SliverChildBuilderDelegate(
                            (context, index) => _pixivFavoriteItem(
                              _items[index],
                              canRemove,
                              columns: columns,
                              viewportWidth: viewportWidth,
                              dpr: dpr,
                              coverRenditions: coverRenditions,
                            ),
                            childCount: _items.length,
                            findChildIndexCallback: (key) => itemIndices[key],
                          ),
                        ),
                      ),
                    ),
                    if (_loading)
                      const SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.all(16),
                          child: Center(child: CircularProgressIndicator()),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          ),
        ),
        BatchDownloadActionBar(
          session: _batchDownloadSession,
          onCancel: _cancelBatchSelection,
          onDownload: _enqueueBatchSelection,
          onAddToLocalFavorite: _collectSelectedToLocalFavorites,
          onExportManifest: _exportSelectedFavoritesManifest,
          // 53 号计划 C6：旧浮层由操作任务队列接管，关闭旧 binding 避免双通道。
          disableLegacyFeedback: true,
        ),
      ]);
    });
  }

  Widget _pixivFavoriteItem(
    BaseComic comic,
    bool canRemove, {
    required int columns,
    required double viewportWidth,
    required double dpr,
    required Map<String, String> coverRenditions,
  }) {
    final brief = comic is PixivComicBrief ? comic : null;
    // 分支 A：响应带 width/height（搜索响应实测带，收藏响应未实测）→ 真实比例。
    final probed = _coverProbe.lookup(comic.id);
    final width = brief?.width ?? probed?.width;
    final height = brief?.height ?? probed?.height;
    if (width == null || height == null) {
      // 分支 B：字段缺失 → 先按 3:4 渲染，同时发起**一次性**封面头探测。
      // 只对本条（即"当前屏 ±1 屏"内被 build 的卡片）入队，并发由探测类限制为 4。
      _coverProbe.request(_CoverProbeJob(
        id: comic.id,
        url: _probeCoverUrl(
          comic.cover,
          columns: columns,
          viewportWidth: viewportWidth,
          dpr: dpr,
        ),
        headers: widget.source.imageHeadersBuilder?.call(comic) ?? const {},
      ));
    }
    // ⚠️ **不要**再包一层 `Padding(illustCardGap)`：`OnlineWaterfallCard` 的
    // 根节点本身就是 `Padding(EdgeInsets.all(illustCardGap))`（见
    // `online_waterfall_card.dart:124-125`）。再包一层会让块间距变成 2×3=6dp，
    // 与搜索页的 3dp 不一致，且 `_probeCoverUrl` 的 `columnWidth = (w-4)/n`
    // 是按"无额外水平 padding"推的 —— 间距变大意味着真实列宽略小，探测档位会
    // 偏高、可能多下载一次。key 挂在外层 `KeyedSubtree` 上供测试定位。
    return KeyedSubtree(
      key: ValueKey('pixiv-favorite-item-${comic.id}'),
      child: _buildBatchSelectableCard(
        comic,
        OnlineWaterfallCard(
          coverIdentity: CoverIdentity.fromSource(widget.source.key, comic.id),
          requestCategory: CoverOwnerKind.networkFavorite,
          title: comic.title,
          // 封面必须经 `pixivProportionalThumbUrl` + `pixivWaterfallThumbUrls`：
          // 前者把 `250x250` 方图改成保比例版（方图会被 `contain` 缩在格子中间），
          // 后者给 540/720/1200 档位。裸 `NetworkImage` 还缺磁盘缓存与 in-flight
          // 去重，瀑布流滚动会反复下载。
          cover: pixivProportionalThumbUrl(comic.cover),
          fallbackCover: comic.cover,
          coverCandidatesBuilder: (edge) =>
              pixivWaterfallThumbUrls(comic.cover, targetLongestEdge: edge),
          coverRenditions: coverRenditions,
          imageHeaders:
              widget.source.imageHeadersBuilder?.call(comic) ?? const {},
          author: resolveSourceAuthors(
            source: widget.source.key,
            flatTags: comic.tags,
            fallbackAuthor: comic.subTitle,
          ).join(', '),
          pageCount: brief?.pageCount ?? 0,
          width: width,
          height: height,
          tags: comic.tags,
          // 换卡后 `readOnlineComicTileDisplayConfig()`（online 档）不再生效，
          // 改读与推荐页/搜索页同一套 `recommendTags`（067 §5.5「卡片配置」）。
          tagConfig: readComicTileDisplaySettings().recommendTags,
          onTap: () => _handleComicTap(comic),
          onLongPress: () => _handleComicLongPress(comic),
          onSecondaryTap: (_) => _showComicMenu(comic, canRemove),
          // 不传 onToggleFavorite：取消收藏是破坏性操作，唯一入口保持
          // "更多 → 取消收藏 → 确认框"，滚动中不会误触。
        ),
        canRemove: canRemove,
        // Pixiv 瀑布流：卡片根有 `Padding(all: 3)`，覆盖层同量内缩才贴住
        // 卡片内容矩形（封面圆角 8）；不分档。
        geometry: SelectionCoverGeometry.forWaterfallCard(),
      ),
    );
  }

  /// 探测 URL 必须与卡片显示的第一档**逐字一致**，否则缓存键不同、
  /// `_inFlight` 去重失效，"共享缓存"的前提就不成立。
  ///
  /// 公式与 `OnlineWaterfallCard._buildImage` 同源，见 067 §5.4 第 4 条：
  /// `columnWidth → decodeWidth = ×dpr×1.35 → longestEdge = ratio<1 ? /ratio : decodeWidth`。
  /// **不要**图省事用 `pixivProportionalThumbUrl(cover)` 去探测 —— 那是 360 档，
  /// 与显示档不同，等于额外下载一次。
  String _probeCoverUrl(
    String cover, {
    required int columns,
    required double viewportWidth,
    required double dpr,
  }) {
    // 列宽 = (视口宽 − SliverPadding 水平 2×2dp − 卡片自身水平 padding 2×3dp) / 列数。
    //
    // 卡片侧 `OnlineWaterfallCard` 的根节点是 `Padding(illustCardGap)`，
    // 它内部 `LayoutBuilder` 拿到的 `constraints.maxWidth` **已扣掉**这 6dp
    // （`online_waterfall_card.dart:124` → `:368-372`）。探测若按"未扣"的列宽
    // 算档位，decodeWidth 会偏大 6dp/dpr，落在 540/720 档位边界附近时可能选到
    // 更高一档 → 与卡片实际请求的 URL 不同 → 缓存键不同 → 白下载一次。
    final columnWidth = (viewportWidth - 4 - 6) / columns;
    if (!columnWidth.isFinite || columnWidth <= 0) return '';
    final decodeWidth = columnWidth * dpr * _pixivCoverDecodeQualityScale;
    // 缺宽高时卡片就是按 3:4 排的，探测必须用同一比例算档位。
    const aspectRatio = illustFallbackAspectRatio;
    final longestEdge =
        aspectRatio < 1 ? decodeWidth / aspectRatio : decodeWidth;
    final urls = pixivWaterfallThumbUrls(cover, targetLongestEdge: longestEdge);
    return urls.isEmpty ? '' : urls.first;
  }

  /// 投递本页观测到的未翻译标签。
  ///
  /// 三步的权重**不一样**（不要以为缺哪步都等价）：
  /// 1. `loadTagTranslations()` —— **这一步是硬需求**。表未就绪时
  ///    `observeBatch` 只 hold 不记账，而本页每次进入都是新 State、卸载后无人
  ///    重放，于是"启动加载失败 → 本页重试成功"这条真实路径上，本页这批标签
  ///    会**永久停在原文且进不了清单**。
  /// 2. `flushPending()` —— **跨页时序的外交**，不是本页数据完整性所需：
  ///    `observeBatch` 在 ready 时内部就会 `await _flushReadyPending()`，本页
  ///    这批无论如何都会被冲出去。显式补这一步是为了让**别的页面早先被 hold
  ///    的那批**不必等到"下一次任意页面投递"才落盘，与既有四处接入同型。
  /// 3. `observeBatch(...)` —— 真正记账。
  ///
  /// 外层 try 吞掉一切异常：标签采集是诊断侧数据，绝不能影响收藏列表渲染，
  /// 也不能让收藏加载失败。
  Future<void> _reportUntranslatedTags(
    List<BaseComic> added, {
    required int generation,
    required int page,
  }) async {
    final observations = buildNetworkFavoritesTagObservations(
      sourceKey: widget.source.key,
      items: added,
      // 每页一个 operationId。coordinator 的去重键是
      // `operationId::context::source::comicId::namespace::rawTag`，所以：
      // 同一页重复 build 不会重复记账；翻到第 2 页时新条目是新 id，正常记账；
      // 而第 1 页的条目**根本不会**再次进入 `added`，不会因换页被重复累加。
      //
      // 用 `_load` 内的局部 `generation`（`reset ? ++_generation : _generation`），
      // 不要读 `_generation`：两者在 reset 路径上相等，但局部变量才是这次请求
      // 实际绑定代际。
      operationId: 'network-favorites-${widget.source.key}-$generation-$page',
    );
    if (observations.isEmpty) return;
    try {
      if (!tagTranslationsReady) {
        try {
          await loadTagTranslations();
        } catch (_) {
          // 表拿不到时 coordinator 会保留观测，重试成功后仍能记账。
        }
      }
      if (tagTranslationsReady) {
        await UntranslatedTagCoordinator.instance.flushPending();
      }
      await UntranslatedTagCoordinator.instance.observeBatch(observations);
    } catch (_) {
      // 标签采集是诊断侧数据，不得影响收藏列表。
    }
  }
}

// ── 文件夹标题行（含返回按钮）──────────────────────────────────────────────────

class _FolderHeader extends StatelessWidget {
  const _FolderHeader({required this.name, required this.onBack});

  final String name;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return Material(
      elevation: 0,
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      child: InkWell(
        onTap: onBack,
        child: SizedBox(
          height: 44,
          child: Row(
            children: [
              const SizedBox(width: 4),
              const Icon(Icons.arrow_back_ios_new, size: 18),
              const SizedBox(width: 8),
              Icon(
                Icons.folder,
                size: 20,
                color: Theme.of(context).colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 15),
                ),
              ),
              const SizedBox(width: 12),
            ],
          ),
        ),
      ),
    );
  }
}

/// 把网络收藏页的 EH/NH 条目转成未翻译标签观测。
///
/// 只对本页**真实存在**的 brief 类型投递：EH 用 `EhGalleryBrief`、NH 用
/// `NhentaiComicBrief`。类型不匹配时跳过——把 `comic.tags` 硬塞进去会让
/// 自定义源的扁平标签污染 EH/NH 的待翻译清单。
@visibleForTesting
List<UntranslatedTagObservation> buildNetworkFavoritesTagObservations({
  required String sourceKey,
  required Iterable<BaseComic> items,
  required String operationId,
}) {
  final source = sourceKey.trim().toLowerCase();
  if (!onlineCardTranslatedSources.contains(source)) {
    return const <UntranslatedTagObservation>[];
  }
  final result = <UntranslatedTagObservation>[];
  for (final item in items) {
    if (item.tags.isEmpty) continue;
    if (source == 'ehentai' && item is! EhGalleryBrief) continue;
    if (source == 'nhentai' && item is! NhentaiComicBrief) continue;
    result.add(UntranslatedTagObservation(
      source: source,
      comicId: item.id,
      flat: item.tags,
      operationId: operationId,
      context: 'network-favorites',
    ));
  }
  return result;
}

// ─────────────────────────────────────────────────────────────────────────────
//  NetworkFavoritesPage — 独立页（保留，用于原有入口 push）
// ─────────────────────────────────────────────────────────────────────────────

class NetworkFavoritesPage extends StatefulWidget {
  const NetworkFavoritesPage({super.key});

  @override
  State<NetworkFavoritesPage> createState() => _NetworkFavoritesPageState();
}

class _NetworkFavoritesPageState extends State<NetworkFavoritesPage> {
  late ComicSource? _source;

  /// 只含「应显示」且有网络收藏数据的源；R18 开关关闭时四个内置源不出现。
  ///
  /// 可见性按计划 §6.5.3 只过滤 [ComicSource.isListed]，**不叠加 `isEnabled`**：
  /// 停用源仍要能查看其网络收藏（停用只影响网络/下载能力，不隐藏历史数据）。
  Iterable<ComicSource> get _favoriteSources =>
      ComicSource.sources.where((s) => s.favoriteData != null && s.isListed);

  @override
  void initState() {
    super.initState();
    ComicSource.availabilityChanges
        .addListener(_handleSourceAvailabilityChanged);
    final sources = _favoriteSources.toList(growable: false);
    _source = sources.isEmpty ? null : sources.first;
  }

  @override
  void dispose() {
    ComicSource.availabilityChanges
        .removeListener(_handleSourceAvailabilityChanged);
    super.dispose();
  }

  /// 来源可见性变化后重建源切换 chips；当前源被隐藏/停用时回退到首个可见源，
  /// 全部不可见则清空（build 显示既有空态），不留下「chips 没有它、内容还是它」。
  void _handleSourceAvailabilityChanged() {
    if (!mounted) return;
    final sources = _favoriteSources.toList(growable: false);
    final current = _source;
    final keepCurrent =
        current != null && sources.any((s) => s.key == current.key);
    setState(() {
      if (!keepCurrent) {
        _source = sources.isEmpty ? null : sources.first;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final sources = _favoriteSources.toList(growable: false);
    if (sources.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('网络收藏')),
        body: const Center(child: Text('暂无网络收藏源')),
      );
    }
    final source = _source;
    return Scaffold(
      appBar: AppBar(
        title: const Text('网络收藏'),
        bottom: sources.length > 1
            ? PreferredSize(
                preferredSize: const Size.fromHeight(48),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Row(
                    children: [
                      for (final s in sources) ...[
                        ChoiceChip(
                          label: Text(s.favoriteData!.title),
                          selected: source?.key == s.key,
                          onSelected: (_) => setState(() => _source = s),
                        ),
                        const SizedBox(width: 8),
                      ],
                    ],
                  ),
                ),
              )
            : null,
      ),
      body: source == null
          ? const SizedBox.shrink()
          : NetworkFavoriteWidget(
              key: ValueKey(source.key),
              source: source,
              // 这是独立页（非主 tab 内联）：从该源的文件夹列表再返回一级
              // 就是退出这一页，交给 Navigator 处理。
              onExitSource: () => Navigator.of(context).maybePop(),
            ),
    );
  }
}
