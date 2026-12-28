part of pica_reader;

/// 页控件对外暴露的取消句柄：请求门淘汰本页排队项时经它静默取消。
///
/// 只在**取消**时使用（显示占位、不显示重试）；`dispose` 与换章仍走各自的
/// `abortSignal` 语义，两者互不替代。
abstract interface class ReaderPageAbortHandle {
  /// 立即让本页进入取消态：中止本页传输并回落到加载占位。
  void cancelPage();
}

/// 按 resourceKey 登记的页控件取消句柄表。
///
/// 每次 `buildComicView` 换一张新表：旧页的迟到回调持有旧表，不会误取消
/// 新建的同名页。只有阅读器视图（`image_view.dart`）会构造它。
class ReaderPageAbortRegistry {
  final Map<String, ReaderPageAbortHandle> current = {};
}

/// Original full-size SDK ImageProvider/ImageCache display. The file provider
/// uses ImmutableBuffer.fromFilePath; this renderer adds no display admission,
/// raster materialization, target decode size, or alternate image cache.
class ReaderOriginalPageImage extends StatefulWidget {
  const ReaderOriginalPageImage({
    super.key,
    required this.resourceKey,
    required this.loadProvider,
    this.abortSignal,
    this.pageAbortHandle,
    this.onInvalidate,
    this.controller,
    this.continuousWidth,
    this.fit = BoxFit.contain,
    this.alignment = Alignment.center,
    this.backgroundDecoration,
    this.nativeScaleChanged,
    this.sizeHint,
    this.onSourceSize,
    this.failureDiagnostics,
  });

  final String resourceKey;
  final FutureOr<ImageProvider> Function(StreamImageAbortSignal) loadProvider;
  final StreamImageAbortSignal? abortSignal;

  /// 本页的取消句柄登记表；选中淘汰路径需要时用它把"淘汰"变成静默取消。
  final ReaderPageAbortRegistry? pageAbortHandle;
  final Future<void> Function()? onInvalidate;
  final PhotoViewController? controller;
  final double? continuousWidth;
  final BoxFit fit;
  final Alignment alignment;
  final BoxDecoration? backgroundDecoration;
  final ValueChanged<double>? nativeScaleChanged;
  final Size? sizeHint;
  final ValueChanged<Size>? onSourceSize;
  final ReaderFailurePageDiagnostics? failureDiagnostics;

  @override
  State<ReaderOriginalPageImage> createState() =>
      _ReaderOriginalPageImageState();
}

class _ReaderOriginalPageImageState extends State<ReaderOriginalPageImage>
    implements ReaderPageAbortHandle {
  late StreamImageAbortSignal _abort;
  // 专职信号：只用于「本页被淘汰 / 单页取消」。路由级取消仍走外部
  // `widget.abortSignal`（`_abort` 指向它的语义不变），因此两者互不覆盖：
  // 淘汰一页不能取消整条路由，关掉路由也不能让别的页以为自己是本轮取消。
  final _pageAbort = StreamImageAbortSignal();
  ImageProvider? _provider;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageConfiguration? _configuration;
  ReaderFailureAttemptDiagnostics? _diagnostics;
  Size? _size;
  Object? _error;
  int _generation = 0;
  // Backoff budget for THIS page, distinct from _generation: _generation
  // invalidates late callbacks when the resource changes, _attempt counts the
  // auto-retries of the current resource and resets on the first frame.
  int _attempt = 0;
  bool _retrying = false;
  // Where the current failure actually happened. The transfer zone overwrites
  // this from the real failure boundary (fetch/cache/transform); the
  // renderer-side assignments below only stand in when no boundary recorded.
  ReaderImageStage _stage = ReaderImageStage.fetch;
  ReaderImageStage? _observedStage;
  // The observation alive for the current generation. It must span the SDK
  // resolve, not just loadProvider: loadProvider only builds the provider,
  // while the fetch/decode that actually fails happens inside resolve.
  ReaderImageObservation? _observation;
  // Identifies ONE physical page operation, spanning its whole automatic
  // backoff cycle. Each attempt still gets its own observation/executionId, so
  // four executions stay distinguishable while sharing one operationId.
  // _operationGeneration is the same identity as a small ordinal for the
  // diagnostics: _generation cannot serve here, because it also advances on
  // every automatic retry and would make one page look like six operations.
  int? _operationId;
  int _operationGeneration = 0;

  // The provider resolves inside this zone so the failure keeps the stage of
  // the boundary that threw (a cache or transform failure inside the transfer
  // must not be relabelled as a fetch by the renderer that received it).
  ReaderImageObservation _observationFor(int generation) {
    final observed = ReaderImageObservation(isCancelled: () => _abort.isAborted);
    _observedStage = null;
    observed.attachSink((failure) {
      if (_observedStage == null && _current(generation)) {
        _observedStage = failure.stage;
      }
      observed.detachSink();
    });
    return observed;
  }

  /// Execution facts for the attempt that just ran, plus the identities the
  /// reader diagnostic contract needs: one operationId for the whole backoff
  /// cycle, one executionId per attempt, and whether this event replayed an
  /// operation that a previous consumer had already started.
  ///
  /// [error] selects the facts frozen for that exact failure; a null [error]
  /// reports the execution's accumulated facts (used on success).
  Map<String, Object?> _attemptSnapshot({Object? error, bool replayed = false}) {
    final observed = _observation;
    final facts = (error == null ? observed?.facts : observed?.factsFor(error)) ??
        const ReaderImageFacts();
    return <String, Object?>{
      // Always publish the five fact keys, even all-null: a consumer must be
      // able to tell "this execution never observed that lookup" from a missing
      // field, and the diagnostics schema treats the key set as fixed.
      ...facts.toSnapshot(),
      if (_operationId != null) 'operationId': _operationId,
      if (observed != null) 'executionId': observed.executionId,
      'replayed': replayed,
    };
  }

  @override
  void initState() {
    super.initState();
    _abort = widget.abortSignal ?? StreamImageAbortSignal();
    widget.pageAbortHandle?.current[widget.resourceKey] = this;
    _size = widget.sizeHint;
    unawaited(_start());
  }

  bool _current(int generation) => mounted && generation == _generation;

  /// 本页是否处于「取消」而不是「失败」。
  ///
  /// 两个来源：外部路由信号（关页/换章）与专职 [_pageAbort]（本页被淘汰）。
  /// 取消是**静默**的：不写 `_error`、不显示重试，页面回落到与加载中同款的
  /// 占位（见 [_failed] 与 `errorBuilder`）。
  bool get _cancelled =>
      _pageAbort.isAborted || (widget.abortSignal?.isAborted ?? false);

  /// 本页是否**没有外部上游**（`_abort` 因此指向本页自己创建的那个信号）。
  ///
  /// dispose / 换 widget 时只有这时 abort 它才安全；有外部上游时 abort 会
  /// 波及共享该 signal 的其他页。
  bool get _ownsAbortSignal => widget.abortSignal == null;

  /// 立即使本页进入取消态：先 abort 本页信号，再清掉 provider 让 build
  /// 立刻回落到占位。**不写 `_error`**（取消不是失败）。
  ///
  /// 只由「本页被淘汰」这条路径调用；dispose 与换章仍走原有 `_abort`
  /// 语义（见 [dispose]），不在这里扩大取消范围。
  ///
  /// **故意不清 `_provider`、也不 detach**：清掉 provider 就再也不会收到
  /// 底层那条失败回调，[errorBuilder] 与 [_failed] 的取消判定也就永远走不到，
  /// "取消静默化"会变成"看起来对但从未被执行"。保留监听让真实失败照常到达，
  /// 由 [_failed] 判 `_cancelled` 后清 provider 并回落到占位。
  @override
  void cancelPage() {
    if (_pageAbort.isAborted) return;
    _pageAbort.abort();
  }

  /// 安装本次 [generation] 的 provider 并立即开始观察它的图像流。  ///
  /// 同步与异步工厂都走这里，唯一区别是异步分支先等了一个真正的 Future。
  /// 已被新 scope 取代的迟到结果绝不能写进控件树，因此 generation 守卫必须
  /// 在写任何状态之前执行。
  void _installProvider(ImageProvider provider, int generation) {
    if (!_current(generation)) return;
    if (_configuration == null) {
      // 仍在 initState：首帧尚未构建，字段赋值本身对同一帧稍后的
      // didChangeDependencies/build 可见，无需（也不该）在这里 setState。
      // 此时还没有 ImageConfiguration，无法 resolve；由 didChangeDependencies
      // 在配好 configuration 后启动图像流，因此这里直接返回。
      _provider = provider;
      return;
    }
    setState(() => _provider = provider);
    _watch(provider, generation);
  }

  Future<void> _start(
      {bool explicitRetry = false, ImageProvider? previousProvider}) async {
    final generation = ++_generation;
    _error = null;
    _provider = null;
    _retrying = false;
    // One diagnostics attempt spans the whole backoff cycle (1 initial + up to
    // 3 automatic retries) so retryScheduled carries a distinct retry ordinal
    // and one page operation identity. Manual retry asks for a new attempt.
    if (explicitRetry || _diagnostics == null) {
      _diagnostics?.close();
      // A new backoff cycle is a new physical page operation: one operationId
      // and one operation-scoped generation, both stable across its automatic
      // retries so a single page never reports six different operations.
      _operationId = null;
      _operationGeneration++;
      _diagnostics = widget.failureDiagnostics?.beginAttempt(
          generation: _operationGeneration,
          qualityMode: 'sharpFirst',
          explicitRetry: explicitRetry);
    }
    _diagnostics?.rendererPath('originalProvider');
    final observed = _observationFor(generation);
    _observation = observed;
    _operationId ??= observed.executionId;
    _stage = ReaderImageStage.fetch;
    try {
      if (explicitRetry) {
        // A manual retry opens its attempt/generation BEFORE touching the
        // source: invalidating an already-failed page must be reported against
        // the retry, never the finished attempt. The eviction and the
        // invalidation run inside this attempt's observation zone, so a cache
        // boundary that throws labels the failure with its real stage instead
        // of the handler that received it.
        await previousProvider?.evict();
        if (!_current(generation)) return;
        await ReaderImageObservation.run(observed, () async {
          try {
            await widget.onInvalidate?.call();
          } catch (error, stack) {
            // Discarding this page's regenerable network cache IS a cache
            // boundary: when the I/O fails, the failure belongs to the cache,
            // not to the fetch this attempt had not started yet.
            observeReaderImageFailure(ReaderImageStage.cache, error, stack);
            rethrow;
          }
        });
        if (!_current(generation)) return;
      }
      // 工厂可能已同步拿到 provider 对象：阅读器自己的工厂只构造对象，真正的
      // IO 发生在稍后的 resolve。若对这样的对象仍 await，安装会被推迟一个
      // microtask，暖的 SDK 条目就无法在挂载后的首帧上屏，页面会多闪一帧占位。
      // 因此已产出的对象在本次启动内直接安装并监听；真正的 Future 仍按原
      // await 与 generation 守卫处理。
      final FutureOr<ImageProvider> loaded =
          ReaderImageObservation.run<FutureOr<ImageProvider>>(
              observed, () => widget.loadProvider(_abort));
      if (loaded is ImageProvider) {
        _installProvider(loaded, generation);
      } else {
        _installProvider(await loaded, generation);
      }
    } catch (error, stack) {
      _failed(error, stack, generation);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _configuration = createLocalImageConfiguration(context);
    final provider = _provider;
    if (provider != null && _stream == null) _watch(provider, _generation);
  }

  void _detach() {
    final stream = _stream;
    final listener = _listener;
    _stream = null;
    _listener = null;
    if (stream != null && listener != null) stream.removeListener(listener);
  }

  void _watch(ImageProvider provider, int generation) {
    final configuration = _configuration;
    if (configuration == null) return;
    _detach();
    _stage = ReaderImageStage.decode;
    // This ordinary SDK resolve shares the very same cache entry used by
    // ComicImage/PhotoView; observing intrinsic size does not decode twice.
    // Resolve runs inside the generation's observation zone: the load provider
    // only builds the provider, so the fetch/decode that actually fails is
    // started here, and the boundary that records the real stage must be live.
    final observed = _observation;
    final stream = observed == null
        ? provider.resolve(configuration)
        : ReaderImageObservation.run(
            observed, () => provider.resolve(configuration));
    final listener = ImageStreamListener((info, synchronous) {
      try {
        if (_current(generation)) {
          // A first frame ends the backoff cycle: the next failure starts with
          // a fresh budget, and the session hears that this page recovered.
          // Recovery reports the successful execution's own facts; no failure
          // reason may leak into it (the merge already drops the hint).
          _attempt = 0;
          _diagnostics?.recovered(snapshot: _attemptSnapshot());
          _reportSize(
              Size(info.image.width.toDouble(), info.image.height.toDouble()));
        }
      } finally {
        info.dispose();
      }
    }, onError: (Object error, StackTrace? stack) {
      _failed(error, stack, generation);
    });
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _reportSize(Size size) {
    if (!mounted || _size == size) return;
    _size = size;
    _diagnostics?.updateSource(
        sourceType: 'provider',
        backendType: 'flutterWhole',
        width: size.width,
        height: size.height);
    final generation = _generation;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_current(generation)) return;
      setState(() {});
      widget.onSourceSize?.call(size);
    });
  }

  void _failed(Object error, StackTrace? stack, int generation) {
    if (!_current(generation) || _error != null || _retrying) return;
    final stage = _observedStage ?? _stage;
    _observedStage = null;
    final snapshot = _attemptSnapshot(error: error);
    final reasonHint = (_observation?.factsFor(error))?.reasonHint;
    final delay = readerImageRetryDelay(error, _attempt + 1);
    // 取消不是失败：cancel 类错误在 `readerImageRetryDelay` 里返回 null，
    // 若不在这里分流，就会落到下面的终态分支 → 显示「加载失败 + 重试」。
    // 正确做法是清掉 provider，让 build 回落到占位：**不能**只 return，
    // 否则 `_provider` 非空且 `_error` 为空，`Image` 会复读同一条 error 流，
    // 每帧重复进入这里，页面既不是占位也不是重试按钮，而是永久空白。
    if (delay == null && _cancelled) {
      _provider = null;
      _error = null;
      _retrying = false;
      if (mounted) setState(() {});
      return;
    }
    if (delay != null && !_abort.isAborted) {
      // Nonterminal: keep the page out of the error state and retry in the
      // reader layer, which owns the classified backoff (2/4/8s). The page
      // reports the scheduled retry and the failure that caused it, so the
      // terminal-only summary cannot hide a retried attempt.
      _retrying = true;
      _attempt++;
      _diagnostics?.failure(
          stage: stage.token,
          error: error,
          stackTrace: stack,
          terminal: false,
          reasonHint: reasonHint,
          snapshot: snapshot);
      _diagnostics?.retry(
          stage: stage.token, retry: _attempt, snapshot: snapshot);
      unawaited(_scheduleRetry(delay, generation));
      return;
    }
    _error = error;
    _diagnostics?.failure(
        stage: stage.token,
        error: error,
        stackTrace: stack,
        reasonHint: reasonHint,
        snapshot: snapshot);
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_current(generation)) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  Future<void> _scheduleRetry(Duration delay, int generation) async {
    try {
      await waitForReaderImageRetry(delay, _abort);
    } on ReaderImageCancelled {
      // The reader closed or turned the page. Never fire a ghost request, and
      // never report the cancellation as a fresh failure of this page.
      return;
    }
    if (!_current(generation)) return;
    // The SDK caches a failed completer under this key, so re-entering _start
    // without eviction would re-read the same failure and spin.
    await _provider?.evict();
    if (!_current(generation)) return;
    await _start();
  }

  Future<void> _retry() async {
    final provider = _provider;
    _detach();
    // A manual retry restarts the budget: the page gets its four attempts back.
    _attempt = 0;
    _retrying = false;
    setState(() {
      _provider = null;
      _error = null;
    });
    // Eviction and source invalidation belong to the retry's own attempt and
    // generation, so they are ordered inside _start rather than here.
    await _start(explicitRetry: true, previousProvider: provider);
  }

  @override
  void didUpdateWidget(ReaderOriginalPageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resourceKey != widget.resourceKey ||
        oldWidget.abortSignal != widget.abortSignal) {
      _detach();
      // 判据与 dispose 相同：只有「旧 widget 无外部上游」时 _abort 才是本页
      // 自己创建的那个对象，abort 它不会波及共享同一 signal 的其他页。
      if (oldWidget.abortSignal == null) _abort.abort();
      _abort = widget.abortSignal ?? StreamImageAbortSignal();
      _size = widget.sizeHint;
      // A new resource never inherits the previous page's backoff count.
      _attempt = 0;
      _retrying = false;
      unawaited(_start());
    }
  }

  Widget _pending(ReaderBackgroundTheme background, [ImageChunkEvent? event]) {
    final total = event?.expectedTotalBytes;
    final value = total != null && total > 0
        ? (event!.cumulativeBytesLoaded / total).clamp(0.0, 1.0)
        : null;
    return Center(
        child: SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(
                value: value, color: background.foreground)));
  }

  Widget _failure(ReaderBackgroundTheme background) => Center(
      child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(
              _error is JmRecombineLimit
                  ? (_error! as JmRecombineLimit).message
                  : '图片暂时无法打开，请重试'.tl,
              // M1：Scaffold 内 Material 会替换外层 DefaultTextStyle，页内失败
              // 文案必须显式上色，不能依赖继承。
              style: TextStyle(color: background.foreground),
            ),
            TextButton(
                style: TextButton.styleFrom(
                    foregroundColor: background.foreground),
                onPressed: _retry,
                child: Text('重试'.tl)),
          ])));

  @override
  Widget build(BuildContext context) {
    final background = _readerBackgroundThemeOf(context);
    final provider = _provider;
    final width = widget.continuousWidth;
    final size = _size ?? widget.sizeHint;
    if (provider == null || _error != null) {
      final child =
          _error == null ? _pending(background) : _failure(background);
      return width == null
          ? child
          : SizedBox(
              width: width,
              height: width * (size == null ? 1.45 : size.height / size.width),
              child: child);
    }
    final generation = _generation;
    if (width != null) {
      if (size != null) {
        widget.nativeScaleChanged
            ?.call(size.width / width / View.of(context).devicePixelRatio);
      }
      return ComicImage(
          key: ValueKey(generation),
          image: provider,
          width: width,
          fit: widget.fit,
          alignment: widget.alignment,
          knownImageSize: size,
          onSourceSize: _reportSize,
          onError: (error, stack) => _failed(error, stack, generation),
          onRetry: _retry);
    }
    return LayoutBuilder(builder: (context, constraints) {
      if (widget.controller == null) {
        // No PhotoView here (double-page passes controllerIndex, not
        // controller), so nothing else publishes the 1:1 ratio. Mirror the old
        // reader_page_image.dart:861-866: the contained fit scale is enough for
        // the "native pixels" action to land on the decoded source size.
        if (size != null) {
          final fitScale = math.min(
              constraints.maxWidth / size.width,
              constraints.maxHeight / size.height);
          if (fitScale > 0) {
            widget.nativeScaleChanged
                ?.call(1 / fitScale / View.of(context).devicePixelRatio);
          }
        }
        return Image(
            image: provider,
            fit: widget.fit,
            alignment: widget.alignment,
            filterQuality: FilterQuality.medium,
            width: constraints.hasBoundedWidth ? constraints.maxWidth : null,
            height: constraints.hasBoundedHeight ? constraints.maxHeight : null,
            loadingBuilder: (_, child, event) =>
                event == null ? child : _pending(background, event),
            errorBuilder: (_, error, stack) {
              _failed(error, stack, generation);
              // 取消（本页被淘汰 / 路由关闭）不是失败：显示与加载中同款的
              // 占位，绝不显示重试按钮。
              return _cancelled ? _pending(background) : _failure(background);
            });
      }
      final dynamic initial = size == null
          ? PhotoViewComputedScale.contained
          : switch (widget.fit) {
              BoxFit.fitWidth => constraints.maxWidth / size.width,
              BoxFit.fitHeight => constraints.maxHeight / size.height,
              _ => PhotoViewComputedScale.contained,
            };
      widget.nativeScaleChanged?.call(1 / View.of(context).devicePixelRatio);
      return ReaderPhotoViewOwner(
          key: ValueKey(generation),
          controller: widget.controller!,
          builder: (_, controller, scaleState) => PhotoView(
              key: ValueKey(generation),
              imageProvider: provider,
              controller: controller,
              scaleStateController: scaleState,
              backgroundDecoration: widget.backgroundDecoration,
              filterQuality: FilterQuality.medium,
              minScale: PhotoViewComputedScale.contained,
              initialScale: initial,
              maxScale: PhotoViewComputedScale.covered * 8,
              basePosition: widget.fit == BoxFit.fitWidth
                  ? Alignment.topCenter
                  : widget.alignment,
              loadingBuilder: (_, event) => _pending(background, event),
              errorBuilder: (_, error, stack, legacyRetry) {
                _failed(error, stack, generation);
                return _cancelled ? _pending(background) : _failure(background);
              }));
    });
  }

  @override
  void dispose() {
    _generation++;
    _detach();
    // SDK cache/precache consumers share the route abort, so recycling one page
    // must not cancel the next consumer of that cached full-size image.
    //
    // P0-3：判据是「本页是否无外部上游」（[_ownsAbortSignal]），而不是
    // 「本次调用是否由淘汰触发」——[cancelPage] 的取消走专职 [_pageAbort]，
    // 与这里的 `_abort` 无关；因此淘汰页不会误伤共享路由信号的其他页，
    // 而滚出视口被回收的页也照旧按原语义收敛自己的加载。
    if (_ownsAbortSignal) _abort.abort();
    _diagnostics?.close();
    super.dispose();
  }
}







