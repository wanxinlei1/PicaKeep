part of pica_reader;

extension PageControllerExtension on PageController {
  void animatedJumpToPage(int page) {
    final current = this.page?.round() ?? 0;
    if ((current - page).abs() > 1) {
      jumpToPage(page > current ? page - 1 : page + 1);
    }
    animateToPage(page,
        duration: const Duration(milliseconds: 300), curve: Curves.ease);
  }

  void jumpByDeviceType(int page) {
    if (StateController.find<ComicReadingPageLogic>().mouseScroll) {
      jumpToPage(page);
    } else {
      animatedJumpToPage(page);
    }
  }
}

class ComicReadingPageLogic extends StateController {
  ///控制页面, 用于非从上至下(连续)阅读方式
  late PageController pageController;

  ///用于从上至下(连续)阅读方式, 跳转至指定项目
  var itemScrollController = ItemScrollController();

  ///用于从上至下(连续)阅读方式, 获取当前滚动到的元素的序号
  var itemScrollListener = ItemPositionsListener.create();

  ///用于从上至下(连续)阅读方式, 控制滚动
  var scrollController = ScrollController(keepScrollOffset: true);

  ///用于从上至下(连续)阅读方式, 获取放缩大小
  int get activePhotoControllerIndex {
    if (readingMethod == ReadingMethod.topToBottomContinuously) return 0;
    if (readingMethod.isTwoPage) {
      return pageController.hasClients
          ? pageController.page!.round()
          : (singlePageForFirstScreen ? index ~/ 2 + 1 : (index + 1) ~/ 2);
    }
    return index;
  }

  PhotoViewController get photoViewController =>
      ensurePhotoViewController(activePhotoControllerIndex);

  var photoViewControllers = <int, PhotoViewController>{};
  final readerViewportKey = GlobalKey();
  final failureDiagnosticsSession = ReaderFailureDiagnosticsSession();

  /// Resolved page sizes keyed by the reader resource key (053). Pages
  /// recycled above the continuous viewport reuse them on rebuild.
  final pageSizeHints = <String, Size>{};

  final _originalPreloads = <String, VoidCallback>{};

  /// 拖条连续 move 期间窗口提交的合并窗口。只作用于 [scrubToPage] 专路。
  static const _preloadWindowDebounce = Duration(milliseconds: 150);

  Timer? _preloadWindowTimer;

  /// 只在 [scrubToPage] 的方法体内为真：让 `set index` 改用防抖提交。
  bool _scrubPreloadDebounce = false;

  /// 后向预载窗口的页数，即 `settings[28]`（默认 `'2'`）。0 表示关掉窗口。
  int get _originalPreloadCount =>
      math.max(0, int.tryParse(appdata.settings[28]) ?? 0);

  /// 当前阅读纪元的序号。**每一条切章/刷新入口都要自增**，否则"同一章再次
  /// 进入"与"上一次进入"会共用同一个 `epochKey`，旧请求会被当成新请求复用。
  ///
  /// 挂在 `jumpToNextChapter` / `jumpToChapter` / `jumpToLastChapter` /
  /// `refresh_` 上；`reload()` 全库无调用点是死代码，故意不挂。
  int _orderEpoch = 0;

  /// 上一次生效的纪元键，切章时用它丢掉旧章全部传输。
  String? _lastReaderEpochKey;

  /// 当前阅读纪元键：`sourceKey|downloadId|id|ep|orderEpoch`。
  ///
  /// 故意**不含 URL**：同一页的直链会随签名刷新，但"这是哪一章的哪一组请求"
  /// 不变，把 URL 串进来只会让切章清理对不上旧键。
  String get readerEpochKey =>
      '${data.sourceKey}|${data.downloadId}|${data.id}|$order|$_orderEpoch';

  /// 切章/刷新前调用：丢弃旧纪元的所有传输，再推进纪元序号。
  ///
  /// **必须在改 `order` 之前调用**，否则新键已经生效、旧键找不回来。
  /// 页控件侧的取消仍由各自 `abortSignal` 的既有语义负责（换章会重建视图，
  /// 旧页自然 dispose）；这里只管传输层，且**不** `_inFlight.remove`，
  /// 原因见 `OnlineImageManager.dropReaderEpoch`。
  void _rotateReaderEpoch() {
    final previous = _lastReaderEpochKey;
    if (previous != null) {
      OnlineImageManager.instance.dropReaderEpoch(previous);
    }
    _orderEpoch++;
    _lastReaderEpochKey = readerEpochKey;
    _cancelReaderFocusTimer();
    _publishedReaderFocusKey = null;
    _publishedReaderFocusPage = null;
  }

  /// 焦点通知的独立防抖计时器。
  ///
  /// **故意不与 `_preloadWindowTimer` 共用**：预载窗口每次 `set index` 都会
  /// 重置它，若共用，滚动手势一快就会把焦点通知一直往后推，门的距离始终按
  /// 旧页算 → 按距离淘汰可能踢掉用户正想看的那页。
  Timer? _readerFocusTimer;

  /// 滚动状态监听：由「滚动中」变「静止」时立即补发一次焦点通知。
  ///
  /// 持续滚动时 [reading_logic.dart] 的防抖会被反复重置（正确），但松手后若
  /// 不再补发，焦点会停在旧页上，距离全按旧页算。
  ValueNotifier<bool>? _readerScrollState;

  void Function()? _readerScrollStateListener;

  String? _publishedReaderFocusKey;
  int? _publishedReaderFocusPage;

  /// 最近一次观测到的焦点页（1-based），由滚动回调与翻页回调共同维护。
  int? _latestReaderFocusPage;

  /// 把观测到的最新焦点页**立即**发给门（无变化不重复发）。
  ///
  /// [pageIndex] 为 **1-based** 页码。连续滚动时每一项位置变化都会走这里：
  /// 距离必须跟着页走，否则按距离淘汰可能踢掉用户正在看的那一页。
  ///
  /// 这里**故意不排 Timer**：焦点通知常在最后几帧触发，多留一个挂起计时器
  /// 就是一条"退出后仍有人在工作"的失败（widget 测试直接判错）；停稳补发
  /// 已由 `_bindReaderScrollState` 的 真→假 回调覆盖。
  void _publishReaderFocus(int pageIndex) {
    if (pageIndex <= 0) return;
    _latestReaderFocusPage = pageIndex;
    _sendReaderFocus(pageIndex - 1);
  }

  void _sendReaderFocus(int page) {
    if (page < 0) return;
    final key = readerEpochKey;
    if (_publishedReaderFocusKey == key && _publishedReaderFocusPage == page) {
      return;
    }
    _publishedReaderFocusKey = key;
    _publishedReaderFocusPage = page;
    OnlineImageManager.instance.setReaderFocus(key, page);
  }

  void _cancelReaderFocusTimer() {
    _readerFocusTimer?.cancel();
    _readerFocusTimer = null;
  }

  /// 翻页/双页模式的公开焦点入口：页码 **1-based**，翻页到位即立即发出。
  ///
  /// 只通知请求门重算距离，不改 `index`、不排预载窗口，因此可以安全地在
  /// `onPageChanged` 里紧跟 `index` 赋值之后调用。
  void publishReaderFocus(int pageIndex) => _publishReaderFocus(pageIndex);

  /// 绑定连续模式的滚动状态变化：真→假（停稳）时立即补发焦点。
  void _bindReaderScrollState() {
    final position =
        scrollController.hasClients ? scrollController.position : null;
    final notifier = position?.isScrollingNotifier;
    if (notifier == null || identical(_readerScrollState, notifier)) return;
    _unbindReaderScrollState();
    _readerScrollState = notifier;
    void listener() {
      if (notifier.value) return;
      // 停稳补发：无视"同页已发过"的去重，再发一次是幂等的（门内部按页号
      // 重算距离），但能保证最后一次可见项变化即使被丢弃也已收敛。
      final latest = _latestReaderFocusPage;
      if (latest == null) return;
      _publishedReaderFocusPage = null;
      _sendReaderFocus(latest - 1);
    }

    _readerScrollStateListener = listener;
    notifier.addListener(listener);
  }

  void _unbindReaderScrollState() {
    final notifier = _readerScrollState;
    final listener = _readerScrollStateListener;
    if (notifier != null && listener != null) {
      notifier.removeListener(listener);
    }
    _readerScrollState = null;
    _readerScrollStateListener = null;
  }

  /// Primes the following pages after a page turn. Runs post-frame so the
  /// viewport is laid out and its image configuration is available.
  ///
  /// [debounce] 只由拖条期间的 `set index` 打开：每个 move 都会写一次 index，
  /// 后向窗口若每次追加，会把"经过的页"全排进 8 连接 FIFO 且旧登记永不清理。
  /// 防抖到期时**直接提交**，不再套 post-frame——松手静止后不会再有下一帧，
  /// post-frame 回调会一直挂着不执行。定位本身仍由每个 move 立即执行。
  ///
  /// 窗口页数为 0 时不排计时器：那种提交既不会创建 provider，也没有登记要
  /// 清理，排一个 150ms 的计时器只是留下一个没人消费的挂起 Timer（阅读器
  /// 在防抖窗口内退出时尤其明显）。此时退回原来的 post-frame 路径，
  /// 可观察结果完全相同。
  void _scheduleOriginalPreloadWindow({bool debounce = false}) {
    if (!debounce || _originalPreloadCount <= 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (readerViewportKey.currentContext == null) return;
        _precacheOriginalWindow(
            data, order, List<String>.unmodifiable(urls), index - 1);
      });
      return;
    }
    _preloadWindowTimer?.cancel();
    _preloadWindowTimer = Timer(_preloadWindowDebounce, () {
      _preloadWindowTimer = null;
      if (readerViewportKey.currentContext == null) return;
      _precacheOriginalWindow(
          data, order, List<String>.unmodifiable(urls), index - 1);
    });
  }

  /// 取消尚未到点的窗口提交。dispose 与 abort 都要调：abort 可能早于 dispose。
  void _cancelOriginalPreloadWindow() {
    _preloadWindowTimer?.cancel();
    _preloadWindowTimer = null;
  }

  void _clearOriginalPreloads() {
    for (final detach in _originalPreloads.values.toList()) {
      detach();
    }
    _originalPreloads.clear();
  }

  void _precacheOriginalWindow(
      ReadingData source, int episode, List<String> pages, int current) {
    // Base window only: the setting's page count. The upstream extra 3 pages
    // were gated on ImageManager.haveTask, which is now a hollow stub whose
    // haveTask is hard-coded false, so the expression had degenerated into an
    // unconditional +3 full-resolution decodes on every scroll. Reinstating the
    // bonus needs a real cross-source busy/idle observation (in-flight decodes,
    // transfer pressure); until such a signal exists, the window stays at base.
    final count = _originalPreloadCount;
    final windowPages = <int>[];
    final windowKeys = <String>{};
    for (var page = math.max(0, current + 1);
        page < pages.length && page <= current + count;
        page++) {
      windowPages.add(page);
      windowKeys.add(_readerResourceKey(source, episode, page, pages[page]));
    }
    // 先摘掉不属于新窗口的旧登记：拖条跳远之后旧窗口若一直留着，
    // 登记表会随经过的路径无限增长，而这些页的传输优先级早已过期。
    // 必须 toList() 再遍历调用——detach 会就地改写这张表。
    for (final staleKey in _originalPreloads.keys
        .where((key) => !windowKeys.contains(key))
        .toList()) {
      // detach 只摘监听、不取消底层传输：可见页仍持有自己的 listener。
      _originalPreloads[staleKey]?.call();
    }
    for (final page in windowPages) {
      final key = _readerResourceKey(source, episode, page, pages[page]);
      if (_originalPreloads.containsKey(key)) continue;
      // 预载页的优先级是"窗口内预载"（1），距离是它到当前页的真实页数差；
      // 这两个值是门的排序依据，不能用可见页的 0/0 代替。
      final provider = source.createOriginalImageProvider(
          episode, page, pages[page],
          abortSignal: imageAbortSignal,
          priority: 1,
          distance: page - current,
          epochKey: readerEpochKey);
      _startOriginalPreload(key, provider);
    }
  }

  void _startOriginalPreload(String key, ImageProvider provider) {
    // The preload reuses the visible viewport's image configuration so its SDK
    // cache key matches the one the widget itself will request.
    final viewportContext = readerViewportKey.currentContext;
    if (viewportContext == null) return;
    final configuration = createLocalImageConfiguration(viewportContext);
    ImageStream? stream;
    ImageStreamListener? listener;
    var detached = false;
    void detach() {
      if (detached) return;
      detached = true;
      if (stream != null && listener != null) {
        stream!.removeListener(listener!);
      }
      if (identical(_originalPreloads[key], detach)) {
        _originalPreloads.remove(key);
      }
    }

    _originalPreloads[key] = detach;
    Future<void> start() async {
      try {
        final sdkKey = await provider.obtainKey(configuration);
        if (detached) return;
        final status = PaintingBinding.instance.imageCache.statusForKey(sdkKey);
        // Let ordinary SDK cache ownership deduplicate warm or active pages.
        // After eviction, the next window is free to preload the file again.
        if (status.keepAlive || status.live || status.pending) {
          detach();
          return;
        }
        stream = provider.resolve(configuration);
        listener = ImageStreamListener((info, synchronous) {
          info.dispose();
          // Give a visible widget a frame to acquire the ordinary SDK entry.
          WidgetsBinding.instance.addPostFrameCallback((_) => detach());
        }, onError: (Object error, StackTrace? stack) => detach());
        stream!.addListener(listener!);
      } catch (_) {
        detach();
      }
    }

    unawaited(start());
  }

  @override
  void dispose() {
    _cancelOriginalPreloadWindow();
    _cancelReaderFocusTimer();
    _unbindReaderScrollState();
    _clearOriginalPreloads();
    failureDiagnosticsSession.dispose();
    super.dispose();
  }

  final nativePixelScales = <int, double>{};
  final _transformSubscriptions =
      <StreamSubscription<PhotoViewControllerValue>>[];

  PhotoViewController ensurePhotoViewController(int index) {
    return photoViewControllers.putIfAbsent(index, () {
      final controller = ReaderPhotoViewController();
      return controller;
    });
  }

  void probeScale(int key, double scale) {
    nativePixelScales[key] = scale;
  }

  /// The native scale of the page the settings action would zoom: continuous
  /// mode publishes to `-index`, every other layout to the active pan
  /// controller. Read-only: it never creates a controller nor starts loading.
  double? get nativePixelScale {
    final scaleKey = readingMethod == ReadingMethod.topToBottomContinuously
        ? -index
        : activePhotoControllerIndex;
    return nativePixelScales[scaleKey];
  }

  void showNativePixels() {
    // Keep the old order: take the controller first, then read the scale.
    // Reordering would change when an absent page creates its controller.
    final controller = photoViewController;
    final scale = nativePixelScale;
    if (scale != null) controller.scale = scale;
  }

  ListenVolumeController? listenVolume;

  ScrollManager? scrollManager;

  String? errorMessage;
  bool isLoadingInfo = false;
  int chapterLoadRequestId = 0;
  int? loadingOrder;
  int? previousImageCacheMaximumSizeBytes;
  int? previousImageCacheMaximumSize;

  /// 本次阅读会话内的有效阅读模式（'1'..'6'）；`null` 表示沿用全局
  /// `appdata.settings[9]`。只在构造时按来源派生，**绝不写全局设置**：
  /// 写全局会被 settings 提交链把临时值落盘（旧实现的缺陷）。
  String? sessionPageMode;

  final imageAbortSignal = StreamImageAbortSignal();

  bool _readerCacheLimitsApplied = false;

  /// Single-track reader: the original-size pipeline is the only pipeline, so
  /// its limits apply unconditionally. The session previously chose between the
  /// 100 MiB original tier and a 96 MiB / 16 MiB capped tier; that choice is
  /// gone with the tiers themselves.
  void configureReaderCacheLimits() {
    if (_readerCacheLimitsApplied) return;
    final imageCache = PaintingBinding.instance.imageCache;
    previousImageCacheMaximumSizeBytes ??= imageCache.maximumSizeBytes;
    previousImageCacheMaximumSize ??= imageCache.maximumSize;
    _readerCacheLimitsApplied = true;
    imageCache.maximumSizeBytes = 100 * 1024 * 1024;
    imageCache.maximumSize = previousImageCacheMaximumSize!;
    BaseImageProvider.clearCache();
    BaseImageProvider.setCacheSizeLimit(100 * 1024 * 1024);
  }

  void restoreReaderCacheLimits() {
    _readerCacheLimitsApplied = false;
    BaseImageProvider.clearCache();
    BaseImageProvider.setCacheSizeLimit(50 * 1024 * 1024);
    final imageCache = PaintingBinding.instance.imageCache;
    if (previousImageCacheMaximumSizeBytes != null) {
      imageCache.maximumSizeBytes = previousImageCacheMaximumSizeBytes!;
      previousImageCacheMaximumSizeBytes = null;
    }
    if (previousImageCacheMaximumSize != null) {
      imageCache.maximumSize = previousImageCacheMaximumSize!;
      previousImageCacheMaximumSize = null;
    }
    // Surfaces and the reader session dispose their owned pixels separately.
    // Restoring the global limits already trims excess entries; keep decoded
    // list covers so returning from a reader can paint them without reloading.
  }

  void clearPhotoViewControllers() {
    for (final subscription in _transformSubscriptions) {
      unawaited(subscription.cancel());
    }
    _transformSubscriptions.clear();
    nativePixelScales.clear();
    photoViewControllers.forEach((key, value) => value.dispose());
    photoViewControllers.clear();
  }

  void abortActiveImageLoads() {
    _cancelOriginalPreloadWindow();
    _cancelReaderFocusTimer();
    imageAbortSignal.abort();
    _clearOriginalPreloads();
    chapterLoadRequestId++;
  }

  bool noScroll = false;

  bool mouseScroll = false;

  double currentScale = 1.0;

  final _chapterPointers = <int>{};
  final _chapterGestureLogs = <String>{};
  int _chapterGesture = 0;
  int _chapterGestureOrder = 0;
  ReadingMethod? _chapterGestureMode;
  bool _chapterGestureInvalid = true;
  bool _chapterGestureConsumed = false;
  double _chapterPullDistance = 0;
  int _chapterPullDirection = 0;

  bool get hasNextChapter =>
      data.hasEp && order > 0 && order < (data.eps?.length ?? 0);
  bool get hasPreviousChapter =>
      data.hasEp && order > 1 && order <= (data.eps?.length ?? 0);

  void _clearChapterPull() {
    _chapterPullDistance = 0;
    _chapterPullDirection = 0;
    fABValue = 0;
  }

  void invalidateContinuousChapterGesture() {
    _chapterGestureInvalid = true;
    _clearChapterPull();
  }

  void resetContinuousChapterGesture() {
    _chapterPointers.clear();
    _chapterGestureLogs.clear();
    _chapterGestureConsumed = false;
    invalidateContinuousChapterGesture();
  }

  void syncContinuousChapterGesture() {
    if (_chapterGestureMode != readingMethod || _chapterGestureOrder != order) {
      invalidateContinuousChapterGesture();
    }
  }

  void beginContinuousChapterGesture(PointerDownEvent event) {
    if (_chapterPointers.isEmpty) {
      _chapterGesture++;
      _chapterGestureLogs.clear();
      _chapterGestureOrder = order;
      _chapterGestureMode = readingMethod;
      _chapterGestureConsumed = false;
      _chapterGestureInvalid =
          readingMethod != ReadingMethod.topToBottomContinuously ||
              isLoading ||
              urls.isEmpty ||
              !_kTouchLikeDeviceTypes.contains(event.kind) ||
              (event.kind == PointerDeviceKind.mouse &&
                  event.buttons != kPrimaryMouseButton);
      _clearChapterPull();
    } else {
      invalidateContinuousChapterGesture();
    }
    _chapterPointers.add(event.pointer);
  }

  void endContinuousChapterGesture(int pointer, {bool cancelled = false}) {
    if (cancelled) invalidateContinuousChapterGesture();
    _chapterPointers.remove(pointer);
    if (_chapterPointers.isEmpty) resetContinuousChapterGesture();
  }

  String? _chapterGestureRejection() {
    syncContinuousChapterGesture();
    if (_chapterPointers.isEmpty) return 'noPointer';
    if (_chapterGestureConsumed) return 'consumed';
    if (_chapterGestureInvalid || _chapterPointers.length != 1) {
      return 'invalidGesture';
    }
    if (isLoading || urls.isEmpty) {
      invalidateContinuousChapterGesture();
      return 'loading';
    }
    if (noScroll ||
        isCtrlPressed ||
        mouseScroll ||
        (photoViewControllers[0]?.scale ?? currentScale) > 1.05) {
      invalidateContinuousChapterGesture();
      return 'transformedOrLocked';
    }
    return null;
  }

  bool get canPullContinuousChapter => _chapterGestureRejection() == null;

  void trackContinuousChapterPointer(PointerMoveEvent event) {
    if (_chapterGestureRejection() != null) return;
    if ((_chapterPullDirection > 0 && event.delta.dy > 0) ||
        (_chapterPullDirection < 0 && event.delta.dy < 0) ||
        (fABValue > 0 && event.delta.dy > 0)) {
      _clearChapterPull();
    }
  }

  bool handleContinuousChapterScroll(
      ScrollNotification notification, int episode) {
    if (notification.depth != 0 ||
        notification.metrics.axis != Axis.vertical ||
        episode != order ||
        _chapterGestureRejection() != null) {
      return false;
    }
    final metrics = notification.metrics;
    if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      final delta = notification.scrollDelta ?? 0;
      if ((_chapterPullDirection > 0 &&
              (delta < 0 || metrics.pixels < metrics.maxScrollExtent - 24)) ||
          (_chapterPullDirection < 0 &&
              (delta > 0 || metrics.pixels > metrics.minScrollExtent + 24)) ||
          (fABValue > 0 && delta < 0)) {
        _clearChapterPull();
      }
    } else if (notification is OverscrollNotification &&
        notification.dragDetails != null) {
      final direction = notification.overscroll > 0 ? 1 : -1;
      final atBoundary = direction > 0
          ? metrics.pixels >= metrics.maxScrollExtent - 24
          : metrics.pixels <= metrics.minScrollExtent + 24;
      if (!atBoundary || notification.overscroll == 0) {
        _clearChapterPull();
        return false;
      }
      if (_chapterPullDirection != direction) _clearChapterPull();
      _chapterPullDirection = direction;
      _chapterPullDistance += notification.overscroll.abs();
      if (_chapterPullDistance >= 88) {
        requestContinuousChapterChange(direction, trigger: 'overscroll');
        _clearChapterPull();
      }
    }
    return false;
  }

  Map<String, Object?> _chapterBoundarySnapshot() {
    double? finite(double? value) =>
        value != null && value.isFinite ? value : null;
    final position =
        scrollController.hasClients ? scrollController.position : null;
    final photo = photoViewControllers[0];
    return <String, Object?>{
      'chapter': order,
      'index': index,
      'pixels': finite(position?.pixels),
      'min': finite(position?.minScrollExtent),
      'max': finite(position?.maxScrollExtent),
      'scale': finite(photo?.scale),
      'x': finite(photo?.position.dx),
      'y': finite(photo?.position.dy),
      'anchors': itemScrollListener.itemPositions.value
          .take(3)
          .map((item) => {
                'index': item.index,
                'leading': finite(item.itemLeadingEdge),
                'trailing': finite(item.itemTrailingEdge),
              })
          .toList(),
    };
  }

  bool requestContinuousChapterChange(int direction,
      {required String trigger}) {
    var reason = _chapterGestureRejection();
    if (reason == null &&
        !(direction > 0 ? hasNextChapter : hasPreviousChapter)) {
      reason = 'noAdjacentChapter';
    }
    final before = _chapterBoundarySnapshot();
    final accepted = reason == null;
    if (accepted) {
      // Navigation can synchronously rebuild the list and emit more notifications.
      _chapterGestureConsumed = true;
      direction > 0 ? jumpToNextChapter() : jumpToLastChapter();
    }
    final logKey = '$trigger:$direction:${reason ?? 'accepted'}';
    if (_chapterGestureLogs.add(logKey)) {
      try {
        LogManager.addLog(
            LogLevel.info,
            'ReaderBoundary',
            jsonEncode({
              'gesture': _chapterGesture,
              'trigger': trigger,
              'direction': direction,
              'accepted': accepted,
              'reason': reason ?? 'accepted',
              'before': before,
              'after': _chapterBoundarySnapshot(),
            }));
      } catch (_) {}
    }
    return accepted;
  }

  bool get isCtrlPressed => HardwareKeyboard.instance.isControlPressed;

  List<bool> requestedLoadingItems = [];

  bool haveUsedInitialPage = false;

  /// 本次会话打开阅读器时的目标页码（**1-based**）。
  ///
  /// 只在连续模式的首挂处使用：`ScrollablePositionedList` 的
  /// `initialScrollIndex` 取 `readerInitialPage - 1`，让首帧直接构建目标项，
  /// 而不是先构建 index 0（第 1 页）再靠 microtask 追过去。
  ///
  /// **必须是非 final**：换章、刷新、切换阅读模式都会重建列表，若不把它们
  /// 同步改回 1，新章节/新模式会错误地打开到上一份留下的旧页码。
  int readerInitialPage = 1;

  /// 双页模式下是否在第一页时显示单页
  bool get singlePageForFirstScreen => appdata.implicitData[1] == '1';

  var focusNode = FocusNode();

  static int _getIndex(int initPage, String pageMode) {
    if (pageMode == "5" || pageMode == "6") {
      if (appdata.implicitData[1] == '1') {
        return initPage <= 1 ? 1 : (initPage.isEven ? initPage : initPage - 1);
      }
      return initPage % 2 == 1 ? initPage : initPage - 1;
    } else {
      return initPage;
    }
  }

  static int _getPage(int initPage, String pageMode) {
    if (pageMode == "5" || pageMode == "6") {
      return appdata.implicitData[1] == '1'
          ? (initPage + 2) ~/ 2
          : (initPage + 1) ~/ 2;
    } else {
      return initPage;
    }
  }

  ComicReadingPageLogic(
      this.order, this.data, int initialPage, this.updateHistory,
      {this.sessionPageMode}) {
    if (initialPage <= 0) {
      initialPage = 1;
    }
    // 首次打开：字段是（已归一的）历史页，连续模式首挂落在该页即正确。
    readerInitialPage = initialPage;
    final effectiveMode = _effectivePageMode;
    pageController =
        PageController(initialPage: _getPage(initialPage, effectiveMode));
    _index = _getIndex(initialPage, effectiveMode);
    if (order <= 0) order = 1;
    itemScrollListener.itemPositions.addListener(() {
      final visible = itemScrollListener.itemPositions.value
          .where((p) => p.itemLeadingEdge < 1 && p.itemTrailingEdge > 0)
          .toList()
        ..sort((a, b) => a.index.compareTo(b.index));
      if (visible.isEmpty) return;
      var newIndex = visible.first.index + 1;
      _latestReaderFocusPage = newIndex;
      _bindReaderScrollState();
      // 焦点通知用**真实页号**（首个可见项），不用 `set index`：`set index`
      // 每次都会同步排预载窗口，在里面再通知焦点会互相触发（可重入）。
      _publishReaderFocus(newIndex);
      if (newIndex != index) {
        index = newIndex;
        update(["ToolBar"]);
      }
    });
  }

  final void Function() updateHistory;

  ReadingData data;

  bool isLoading = true;

  ///旋转方向: null-跟随系统, false-竖向, true-横向
  bool? rotation;

  ///是否应该显示悬浮按钮, 为-1表示显示上一章, 为0表示不显示, 为1表示显示下一章
  int showFloatingButtonValue = 0;

  double fABValue = 0;

  void showFloatingButton(int value) {
    if (value == 0) {
      if (showFloatingButtonValue != 0) {
        showFloatingButtonValue = 0;
        fABValue = 0;
        update();
      }
    }
    if (value == 1 && showFloatingButtonValue == 0) {
      showFloatingButtonValue = 1;
      update();
    } else if (value == -1 && showFloatingButtonValue == 0 && order != 1) {
      showFloatingButtonValue = -1;
      update();
    }
  }

  ///当前的页面, 0和最后一个为空白页, 用于进行章节跳转
  late int _index;

  ///当前的页面, 0和最后一个为空白页, 用于进行章节跳转
  int get index => _index;

  ///当前的页面, 0和最后一个为空白页, 用于进行章节跳转
  set index(int value) {
    _index = value;
    _scheduleOriginalPreloadWindow(debounce: _scrubPreloadDebounce);
    for (var element in _indexChangeCallbacks) {
      element(value);
    }
    updateHistory();
  }
  final _indexChangeCallbacks = <void Function(int)>[];

  void addIndexChangeCallback(void Function(int) callback) {
    _indexChangeCallbacks.add(callback);
  }

  void removeIndexChangeCallback(void Function(int) callback) {
    _indexChangeCallbacks.remove(callback);
  }

  ///当前的章节位置, 从1开始
  int order;

  ///工具栏是否打开
  bool tools = false;

  ///是否显示设置窗口
  bool showSettings = false;

  ///所有的图片链接
  var urls = <String>[];

  void reload() {
    invalidateContinuousChapterGesture();
    index = 1;
    // 与 PageController(initialPage: 1) 同步：列表重建后首挂必须回到第 1 页，
    // 不能沿用上次会话留下的历史页（`readerInitialPage` 注释里那条不变量）。
    readerInitialPage = 1;
    pageController = PageController(initialPage: 1);
    isLoading = true;
    update();
  }

  void change() {
    isLoading = !isLoading;
    update();
  }

  /// 有效阅读模式值的来源：Pixiv 读独立 prefs `appdata.pixivReaderPageMode`；
  /// 其余来源读公共 `settings[9]`（有会话派生 `sessionPageMode` 时优先）。
  ///
  /// **Pixiv 必须忽略 `sessionPageMode`**：41 §11 后 `readerSourcePrefersSinglePage`
  /// 仍对 Pixiv 返回真，`comic_reading_page` 会据此派生 `'1'`；若这里仍用
  /// `sessionPageMode ?? …`，会覆盖用户在 Pixiv 面板选的独立值，违背「Pixiv 与
  /// 其他源不互通」的契约。故 Pixiv 直接取独立值，其余沿用会话派生/全局。
  String get _effectivePageMode {
    if (data.comicType == ComicType.pixiv) {
      return appdata.pixivReaderPageMode;
    }
    return sessionPageMode ?? appdata.settings[9];
  }

  ReadingMethod get readingMethod =>
      ReadingMethod.values[int.parse(_effectivePageMode) - 1];

  /// 翻页方向是否反向（'2' 从右至左 / '6' 双页反向）。
  bool get isReversedPageMode =>
      readingMethod == ReadingMethod.rightToLeft ||
      readingMethod == ReadingMethod.twoPageReversed;

  /// 是否为从上至下（连续）模式（'4'）。
  bool get isContinuousPageMode =>
      readingMethod == ReadingMethod.topToBottomContinuously;

  /// 用户在设置面板显式选择后调用：放弃按来源派生的会话模式，回到全局值。
  void clearSessionPageMode() {
    sessionPageMode = null;
  }

  void jumpToNextPage() {
    if (readingMethod.index < 3) {
      pageController.jumpToPage(index + 1);
    } else if (readingMethod == ReadingMethod.topToBottomContinuously) {
      scrollController.jumpTo(scrollController.position.pixels + 600);
    } else {
      pageController.jumpToPage(pageController.page!.round() + 1);
    }
  }

  void jumpToLastPage() {
    if (readingMethod.index < 3) {
      pageController.jumpToPage(index - 1);
    } else if (readingMethod == ReadingMethod.topToBottomContinuously) {
      scrollController.jumpTo(scrollController.position.pixels - 600);
    } else {
      pageController.jumpToPage(pageController.page!.round() - 1);
    }
  }

  /// 上次成功拖条定位的视图身份。换章、换数据或替换控制器后重新定位；
  /// 不把未挂载或失败的跳转记成成功，也不改公共 index setter 的语义。
  int? _scrubSlot;
  int? _scrubOrder;
  Object? _scrubController;
  ReadingData? _scrubData;

  /// 页码 1-based → PageView 槽位，与通用 jumpToPage 保持同一映射。
  int _pageViewSlot(int page) {
    if (!readingMethod.isTwoPage) return page;
    return singlePageForFirstScreen ? page ~/ 2 + 1 : (page + 1) ~/ 2;
  }

  bool _pageViewIsAtScrubSlot(int slot) {
    if (!pageController.hasClients) return false;
    final position = pageController.position;
    if (!position.hasPixels ||
        !position.hasContentDimensions ||
        position.isScrollingNotifier.value) {
      return false;
    }
    final page = pageController.page;
    // round() 会把半页拖动当成已到位，并让旧 drag/ballistic 接着滚走。
    return page != null && (page - slot).abs() <= 1e-6;
  }

  bool _continuousIsAtScrubPage(int page) {
    if (!itemScrollController.isAttached || !scrollController.hasClients) {
      return false;
    }
    final position = scrollController.position;
    if (!position.hasPixels ||
        !position.hasContentDimensions ||
        position.isScrollingNotifier.value) {
      return false;
    }
    // 同一张长图内手滚后 index 仍相同；只有页首实际对齐且滚动停稳才算在位。
    return itemScrollListener.itemPositions.value.any((item) =>
        item.index == page - 1 &&
        item.itemLeadingEdge.abs() <= 1e-6 &&
        item.itemTrailingEdge > 0);
  }

  /// 仅供底部 CustomSlider 连续 onChanged 使用的直接定位入口（06 §5.7.1）。
  ///
  /// 每个 move 立即响应最新目标；mouse/touch 共用单页、双页、首屏单页、
  /// 反向和 continuous 的既有映射。重复 move 只省掉确实已停稳的移动，
  /// 同槽位的另一页码仍须更新 index。通用 jumpToPage/jumpByDeviceType
  /// 及章节入口的预跳、动画和微任务时序保持原样。
  void scrubToPage(int page) {
    // try 必须包住 `length <= 0` 的早退：否则早退会跳过 finally，标志永久为真，
    // 之后的普通翻页也会被防抖，预载提交时机会被莫名推迟。
    _scrubPreloadDebounce = true;
    try {
      if (length <= 0) return;
      // 父 Listener 会先为 footer down 建立章节手势；即使是同目标 move，
      // 也必须先取消它，避免章尾上拖积累 release 进度后误进下一章。
      invalidateContinuousChapterGesture();
      final target = page.clamp(1, length);
      final continuous = readingMethod == ReadingMethod.topToBottomContinuously;
      final slot = continuous ? target : _pageViewSlot(target);
      final controller = continuous ? itemScrollController : pageController;
      final sameView = _scrubSlot == slot &&
          _scrubOrder == order &&
          identical(_scrubController, controller) &&
          identical(_scrubData, data);
      final onTarget = continuous
          ? _continuousIsAtScrubPage(target)
          : _pageViewIsAtScrubSlot(slot);
      if (!sameView || !onTarget) {
        // 先清记录：未挂载或 jump 抛错时，下次相同目标仍可重试。
        _scrubSlot = null;
        _scrubOrder = null;
        _scrubController = null;
        _scrubData = null;
        var moved = false;
        if (continuous) {
          if (itemScrollController.isAttached) {
            itemScrollController.jumpTo(index: target - 1);
            moved = true;
          }
        } else if (pageController.hasClients) {
          pageController.jumpToPage(slot);
          moved = true;
        }
        if (moved) {
          _scrubSlot = slot;
          _scrubOrder = order;
          _scrubController = controller;
          _scrubData = data;
        }
      }
      if (index != target) index = target;
    } finally {
      _scrubPreloadDebounce = false;
    }
  }

  void jumpToPage(int i, [bool updateWidget = false]) {
    invalidateContinuousChapterGesture();
    i = i.clamp(1, length);
    if (readingMethod == ReadingMethod.topToBottomContinuously) {
      itemScrollController.jumpTo(index: i - 1);
    } else if (!readingMethod.isTwoPage) {
      pageController.jumpByDeviceType(i);
    } else {
      var index = singlePageForFirstScreen ? i ~/ 2 + 1 : (i + 1) ~/ 2;
      pageController.jumpByDeviceType(index);
    }
    if (index != i) {
      index = i;
    }
    if (updateWidget) {
      update(["ToolBar"]);
    }
  }

  void jumpByDeviceType(int page) {
    Future.microtask(() {
      if (mouseScroll) {
        pageController.jumpToPage(page);
      } else {
        pageController.animatedJumpToPage(page);
      }
    });
  }

  void jumpToNextChapter() {
    if (isLoading || urls.isEmpty) return;
    var eps = data.eps;
    if (!data.hasEp || order >= (eps?.length ?? 0)) {
      if (readingMethod != ReadingMethod.topToBottomContinuously) {
        if (readingMethod.index < 3) {
          jumpByDeviceType(urls.length);
        } else if (readingMethod == ReadingMethod.twoPage) {
          jumpByDeviceType((urls.length % 2 + urls.length) ~/ 2);
        }
      }
      return;
    }
    invalidateContinuousChapterGesture();
    showFloatingButtonValue = 0;
    // 切章：先丢掉旧纪元的排队/在途传输，再改 order（纪元键含 order）。
    _rotateReaderEpoch();
    order += 1;
    urls = [];
    isLoading = true;
    tools = false;
    index = 1;
    readerInitialPage = 1;
    pageController = PageController(initialPage: 1);
    clearPhotoViewControllers();
    update();
  }

  void jumpToChapter(int index) {
    invalidateContinuousChapterGesture();
    _rotateReaderEpoch();
    order = index;
    urls = [];
    isLoading = true;
    tools = false;
    this.index = 1;
    readerInitialPage = 1;
    pageController = PageController(initialPage: 1);
    clearPhotoViewControllers();
    update();
  }

  void jumpToLastChapter() {
    if (isLoading || urls.isEmpty) return;
    if (order == 1 || !data.hasEp) {
      if (readingMethod != ReadingMethod.topToBottomContinuously) {
        jumpByDeviceType(1);
      }
      return;
    }

    invalidateContinuousChapterGesture();
    showFloatingButtonValue = 0;
    _rotateReaderEpoch();
    order -= 1;
    urls = [];
    isLoading = true;
    tools = false;
    pageController = PageController(initialPage: 1);
    index = 1;
    readerInitialPage = 1;
    clearPhotoViewControllers();
    update();
  }

  ///当前章节的长度
  int get length => urls.length;

  /// 是否处于自动翻页状态
  bool runningAutoPageTurning = false;

  /// 自动翻页
  void autoPageTurning() async {
    if (index == urls.length - 1) {
      runningAutoPageTurning = false;
      update();
      return;
    }
    int sec = int.parse(appdata.settings[33]);
    for (int i = 0; i < sec * 10; i++) {
      await Future.delayed(const Duration(milliseconds: 100));
      if (!runningAutoPageTurning) {
        return;
      }
    }
    jumpToNextPage();
    autoPageTurning();
  }

  void refresh_() {
    invalidateContinuousChapterGesture();
    // 设置触发的大刷新同样换纪元：否则改完设置后旧窗口的排队项还占着队列。
    _rotateReaderEpoch();
    readerInitialPage = 1;
    pageController = PageController(initialPage: 1);
    itemScrollController = ItemScrollController();
    itemScrollListener = ItemPositionsListener.create();
    scrollController = ScrollController(keepScrollOffset: true);
    clearPhotoViewControllers();
    noScroll = false;
    currentScale = 1.0;
    showFloatingButtonValue = 0;
    index = 1;
    urls.clear();
    isLoading = true;
    tools = false;
    showSettings = false;
    update();
  }

  bool isFullScreen = false;

  void fullscreen() {
    if (App.isDesktop) {
      () async {
        try {
          final next = !(await windowManager.isFullScreen());
          await windowManager.setFullScreen(next);
          isFullScreen = next;
          focusNode.requestFocus();
          if (next) {
            StateController.findOrNull<WindowFrameController>()
                ?.hideWindowFrame();
          } else {
            StateController.findOrNull<WindowFrameController>()
                ?.showWindowFrame();
          }
          update(["ToolBar"]);
        } catch (_) {}
      }();
      return;
    }
    const channel = MethodChannel("pica_comic/full_screen");
    channel.invokeMethod("set", !isFullScreen);
    isFullScreen = !isFullScreen;
    focusNode.requestFocus();

    if (isFullScreen) {
      StateController.findOrNull<WindowFrameController>()?.hideWindowFrame();
    } else {
      StateController.findOrNull<WindowFrameController>()?.showWindowFrame();
    }
    update(["ToolBar"]);
  }

  void handleKeyboard(KeyEvent event) {
    if (event is KeyDownEvent || event is KeyRepeatEvent) {
      bool reverse = isReversedPageMode;
      switch (event.logicalKey) {
        case LogicalKeyboardKey.arrowDown:
        case LogicalKeyboardKey.arrowRight:
          reverse ? jumpToLastPage() : jumpToNextPage();
        case LogicalKeyboardKey.arrowUp:
        case LogicalKeyboardKey.arrowLeft:
          reverse ? jumpToNextPage() : jumpToLastPage();
        case LogicalKeyboardKey.f12:
          fullscreen();
      }
    }
  }

  late final void Function() openEpsView;
}
