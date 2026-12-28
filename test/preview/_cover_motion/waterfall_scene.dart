/// 场景 B：图集「插画」瀑布流卡片（真实容器 + 真实卡片）。
///
/// 骨架照 `lib/pages/local_library_illust_view.dart:71-199` 与
/// `lib/pages/local_library_page.dart:3039-3133`：
///
/// ```
/// CustomScrollView(cacheExtent: 0)
/// └ LocalLibraryIllustSlivers(showTagFilter: false, columns: 2)
///   └ itemBuilder: IllustCard(entry, imageProvider, onTap, onLongPress)
/// ```
///
/// ## 图片就绪动效为什么是「覆盖层」而不是「整卡淡入」
///
/// `IllustCard` 是**外部控件**，没有 `onCoverReady` / `frameBuilder`
/// （`lib/pages/local_library_illust_card.dart:341-362` 只有 `errorBuilder`），
/// 真实落地时应该在那个 `Image` 上补 `frameBuilder` 做「占位 → 真图」淡入。
/// 预览不改 lib，只能在图片区上方叠一块与占位同色的覆盖层淡出：
///
/// - 覆盖层放在 `Positioned.fill` 里 → **不参与** Stack 尺寸，卡片高度仍由
///   卡片自身决定（瀑布流高度绝不能被动效带偏，调研 04 §4）；
/// - 覆盖层位置/尺寸由 `illustCardGap` + `entry.aspectRatio` 算出，与卡片
///   第一段（`Padding(all: 3)` → `Column` 首子 `AspectRatio`）严格对齐；
/// - 颜色取 `colorScheme.secondaryContainer`，与 `IllustCard` 的破图占位同色
///   （`local_library_illust_card.dart:367-377`），淡出过程不会闪白/黑板。
///
/// ## 列数固定 2
///
/// 390 宽的画幅下 2 列每格约 190 宽，是手机端真实观感；3 列在 390 宽会挤到
/// 看不清位移幅度。真要验证 3 列请改 `size`（右边画布）而不是改这里。
library;


import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import 'package:picakeep/components/scrollable.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart'
    show WaterfallTagDisplayConfig;
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart'
    show CoverDecodeTarget;
import 'package:picakeep/foundation/image_pipeline/cover_thumbnail_size.dart'
    show coverFramePhysicalTarget;
import 'package:picakeep/foundation/local_library_illust_view.dart'
    show IllustLibraryEntry, IllustTagSummary;
import 'package:picakeep/pages/local_library_illust_card.dart';
import 'package:picakeep/pages/local_library_illust_view.dart';

import 'cover_motion.dart';
import 'fixtures.dart';
import 'load_transition.dart' show LoadTransitionTuning, LoadTransitionVariant;

/// 场景 B 的内容区（不含页头控件）。
class IllustWaterfallScene extends StatefulWidget {
  const IllustWaterfallScene({
    super.key,
    required this.variant,
    required this.entranceEnabled,
    required this.readyEnabled,
    required this.readyVariant,
    required this.readyTuning,
    required this.playOnce,
    required this.slowLoadDelay,
    this.v4Tuning = CoverMotionV4Tuning.defaults,
  });

  final CoverMotionVariant variant;
  final bool entranceEnabled;
  final bool readyEnabled;

  /// 「加载完成」用哪一版过渡（R1–R5），与入场版本正交。
  final LoadTransitionVariant readyVariant;

  /// 加载过渡的共享参数（时长 / 幅度），来自 Shell 单一来源。
  final LoadTransitionTuning readyTuning;
  final bool playOnce;
  final Duration slowLoadDelay;

  /// V4 交错档的可调参数（时长/步长/位移）；只在入场 = V4 时生效。
  final CoverMotionV4Tuning v4Tuning;

  @override
  State<IllustWaterfallScene> createState() => _IllustWaterfallSceneState();
}

class _IllustWaterfallSceneState extends State<IllustWaterfallScene>
    with TickerProviderStateMixin {
  /// 场景级滚动 tick（同场景 A 的理由：视口判定复查的合并触发源）。
  final ValueNotifier<int> _scrollNotify = ValueNotifier<int>(0);

  final CoverMotionBatchClock _batchClock = CoverMotionBatchClock();

  /// 场景级「波」进度：**所有入场卡共用这一条**（帧驱动）。
  ///
  /// 为什么由场景持有而不是每卡各跑一个：同屏卡要共享同一个时间基准；共享一个
  /// AnimationController 才能保证任意帧读到的是同一条进度（含波在播时新进入
  /// 可见区、直接接当前进度的那种卡），每张卡再按自己的**波内错峰位**换算成
  /// 本卡进度（见 [CoverMotionStaggeredWaveProgress]）。
  ///
  /// 时长 = 单项动效时长 + 波内最大错峰窗口：最后一张卡也要能走完。
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: CoverMotionSpec.controllerDurationFor(
          widget.variant,
          flavor: CoverMotionFlavor.waterfall,
          v4: widget.v4Tuning,
        ) +
        waterfallWaveMaxDelayFor(widget.variant, v4: widget.v4Tuning),
  );

  /// 「整批入场」协调器：同屏可见卡共享一次起播与同一条进度，
  /// 视觉上是整批一起向上移动（而不是每张卡自己跳一下）。
  ///
  /// [variant] / V4 参数变了要重建（duration/曲线/错峰窗口都由它们决定）。
  late _WaterfallEntranceCoordinator _entranceCoordinator =
      _WaterfallEntranceCoordinator(
    variant: widget.variant,
    v4: widget.v4Tuning,
    wave: _wave,
  );

  /// 页面级「已播过」集合（比 item 长寿，列表不保活）。
  final Set<String> _playedIds = <String>{};

  static const int _columns = 2;

  @override
  void initState() {
    super.initState();
    _warmUpFixtures();
  }

  @override
  void didUpdateWidget(covariant IllustWaterfallScene oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playOnce != widget.playOnce) {
      _playedIds.clear();
      _batchClock.reset();
      // 「一次只播一次」开关变了 = 用户要重新演示 → 清掉场景级已播集合。
      _entranceCoordinator.resetPlayed();
    }
    if (oldWidget.variant != widget.variant ||
        oldWidget.v4Tuning != widget.v4Tuning) {
      _playedIds.clear();
      _batchClock.reset();
      // duration/curve/错峰窗口跟着版本与 V4 参数走：重建协调器与共享进度
      // （旧波已无意义）。重建后已播集合自然清空 → 新参数会重新演示。
      _entranceCoordinator.dispose();
      _wave
        ..stop()
        ..duration = CoverMotionSpec.controllerDurationFor(
              widget.variant,
              flavor: CoverMotionFlavor.waterfall,
              v4: widget.v4Tuning,
            ) +
            waterfallWaveMaxDelayFor(widget.variant, v4: widget.v4Tuning);
      _entranceCoordinator = _WaterfallEntranceCoordinator(
        variant: widget.variant,
        v4: widget.v4Tuning,
        wave: _wave,
      );
    }
  }

  @override
  void dispose() {
    _entranceCoordinator.dispose();
    _wave.dispose();
    _scrollNotify.dispose();
    super.dispose();
  }

  /// 提前构图：瀑布流首屏就要同时解码 6-8 张，先把手里的 PNG 编好。
  void _warmUpFixtures() {
    CoverFixtures.instance.warmUp();
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    _scrollNotify.value++;
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final List<IllustLibraryEntry> entries = illustFixtureEntries;

    return CoverMotionScope(
      scrollTick: _scrollNotify,
      batchClock: _batchClock,
      entranceCoordinator: _entranceCoordinator,
      entranceWave: _wave,
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScrollNotification,
        child: SmoothCustomScrollView(
          // 真页是 250（`local_library_page.dart:3268-3269`）；预览设 0
          // 让「建卡 ≈ 可见」，见场景 A 的说明。
          cacheExtent: 0,
          slivers: <Widget>[
            LocalLibraryIllustSlivers(
              allEntries: entries,
              entries: entries,
              tags: const <IllustTagSummary>[],
              selectedTags: const <String>{},
              loading: false,
              errorText: null,
              columns: _columns,
              showTagFilter: false,
              onToggleTag: (String _) {},
              onClearTags: () {},
              itemBuilder: (BuildContext context, IllustLibraryEntry entry) {
                final int index = entries.indexOf(entry);
                final int coverIndex =
                    index < 0 ? 0 : index % CoverFixtures.specs.length;
                return CoverMotionEntrance(
                  key: ValueKey<String>(
                    'waterfallB-${widget.variant.name}-${entry.id}',
                  ),
                  variant: widget.variant,
                  flavor: CoverMotionFlavor.waterfall,
                  itemId: 'waterfallB-${entry.id}',
                  playedIds: _playedIds,
                  playOnce: widget.playOnce,
                  entranceEnabled: widget.entranceEnabled,
                  // ★ 入场**不等图**：卡片进入视口就随波起播（占位一起动），图到达只影响
                  // 封面过渡。入场只做位移/缩放、不动透明度（占位已可见）。
                  entranceMotionOnly: true,
                  readyEnabled: widget.readyEnabled,
                  readyVariant: widget.readyVariant,
                  readyTuning: widget.readyTuning,
                  imageProvider: CoverFixtures.instance.coverAt(coverIndex),
                  slowLoadDelay: widget.slowLoadDelay,
                  v4Tuning: widget.v4Tuning,
                  // 图片区覆盖层：**不透明占位底 + 真图动效层**（只盖图片区，不做整卡淡入）。
                  // provider 用与 `IllustCard` 内部**值相等**的 `CoverDecodeTarget`
                  // （同 provider、同 frameWidth/Height、同 `BoxFit.contain`）→
                  // 命中同一 ImageCache 条目，撤层瞬间是同一帧位图，无重影。
                  veilBuilder: (BuildContext context, double imageOpacity,
                      double imageScale, double imageTranslateY,
                      BoxConstraints constraints,
                      ImageProvider<Object> imageProvider,
                      VoidCallback onImageFrame) {
                    ImageProvider<Object> shared = imageProvider;
                    const double g = CoverMotionSpec.waterfallCardGap;
                    final double w = constraints.maxWidth - g * 2;
                    if (w > 0) {
                      final double h = w / entry.aspectRatio;
                      final ({int width, int height}) target =
                          coverFramePhysicalTarget(
                        Size(w, h),
                        MediaQuery.devicePixelRatioOf(context),
                      );
                      shared = CoverDecodeTarget(
                        shared,
                        frameWidth: target.width,
                        frameHeight: target.height,
                        fit: BoxFit.contain,
                      );
                    }
                    return _CoverReadyVeil(
                      imageOpacity: imageOpacity,
                      imageScale: imageScale,
                      imageTranslateY: imageTranslateY,
                      constraints: constraints,
                      aspectRatio: entry.aspectRatio,
                      overlayProvider: shared,
                      onImageFrame: onImageFrame,
                    );
                  },
                  builder: (BuildContext context, CoverMotionSlot slot) {
                    return IllustCard(
                      entry: entry,
                      imageProvider: slot.imageProvider,
                      // 预览不接业务：点按/长按都空实现。
                      onTap: () {},
                      onLongPress: () {},
                      // 标签显示：真实图集页面会按设置渲染，这里给「显示 2 行」
                      // 让卡片高度更接近真实（`WaterfallTagDisplayConfig` 默认
                      // 不显示标签，卡片会矮一截）。
                      tagConfig: const WaterfallTagDisplayConfig(
                        showTags: true,
                        tagRows: 2,
                      ),
                    );
                  },
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// 瀑布流「整批入场」协调器：**场景级共享进度**，同屏可见卡一起上浮。
///
/// ## 为什么从「小批 + 错峰」一路改成「共享进度」
///
/// 第一版用 60ms 登记窗口 + 批间 40ms 错峰。真实连续滚动下卡片是一两张陆续
/// 进入视口的：窗口把它们切成很多 1–2 张的小批，再叠加 40ms 错峰，视觉上就是
/// 「单卡依次往上跳」（用户实测原话：「还是单个上移……像最早形态对比页的 V6
/// 波浪」）。
///
/// 第二版把窗口放大到 400ms 并用 `DateTime.now()` 算「波已播到哪」——但进度
/// 必须与**帧时钟**同源：墙钟和 `AnimationController` 是两套时间轴，测试里
/// （假的帧时钟）会立刻错开，卡片就会各自从 ~0 起播，仍是「单卡依次」。
///
/// 现在：
/// 1. **场景级共享进度**：波进度就是场景的 [AnimationController]（`_wave`），
///    帧驱动；任何一帧里「在动的卡」读到的都是同一个值；
/// 2. **登记即起播**：第一张卡进入视口登记时波立刻开始走，不再有聚合窗口、
///    也不再看图是否就绪（用户 2026-11-25：「看到卡片，卡片就动；封面加载是
///    后面的事」）。同一帧内登记的卡读到同一个起点；晚一两帧进来的卡按当前
///    波进度半途接上 —— 这也正是「同屏一起动、但有先后」的来源；
/// 3. **运行中直接接进度**：波在播时新进入可见区的卡不再新开波，直接拿当前
///    进度接上（半途接上、不重播）；
/// 4. **波内错峰**（用户要的「交错上浮」）：同波内按进入可见区的顺序分配
///    递增延迟（V4 默认 120ms、其余 40ms，封顶 3–4 步），每张卡的进度 =
///    共享波进度减去自身延迟后按单项时长归一（见
///    [CoverMotionStaggeredWaveProgress]）→ 依次开始、错落结束，但整体仍是
///    一个连贯的波；波与波之间**没有**额外错峰；
/// 5. 图就绪与入场**解耦**：图晚到只影响封面加载过渡（R1–R5），不会让入场
///    重新从头播，也不会把入场往后推。
class _WaterfallEntranceCoordinator implements CoverMotionEntranceCoordinator {
  _WaterfallEntranceCoordinator({
    required this.variant,
    required this.v4,
    required AnimationController wave,
  }) : _wave = wave {
    _wave.addStatusListener(_onWaveStatus);
  }

  final CoverMotionVariant variant;

  /// V4 交错档的可调参数（波内步长/封顶都按它算）。
  final CoverMotionV4Tuning v4;

  /// 场景级共享进度（帧驱动）。所有成员与「中途加入」的卡都读它。
  final AnimationController _wave;

  final ValueNotifier<int> _batchTick = ValueNotifier<int>(0);

  /// 当前节拍内已登记、还没起播的卡。
  final Set<String> _pending = <String>{};
  final Map<String, bool> _imageReady = <String, bool>{};

  bool _waveRunning = false;
  int _serial = 0;

  /// 场景级「已播过入场」集合（跨波持久、有界）。
  ///
  /// 用户要求「只有新显示的那部分卡片动」：已经播过入场的卡（包括滚出视口后
  /// State 被销毁、再滚回来重建的）必须保持终态，不登记、不入波、不被重新
  /// 驱动。这里按 entry id 记，滚动来回都不会重播。
  ///
  /// 只有「重播 / 切版本 / 切参数」导致整批重建时才 [resetPlayed]。
  final Set<String> _played = <String>{};

  /// 已播集合上限（有界，防止长时间滚动无限增长）。
  static const int _playedCapacity = 600;

  /// 当前波内已分配出去的下一个错峰位（按进入可见区顺序递增）。
  int _nextDelayIndex = 0;

  @override
  ValueListenable<int> get batchTick => _batchTick;

  @override
  bool isPlayed(String id) => _played.contains(id);

  @override
  void resetPlayed() => _played.clear();

  /// 记入「已播过」（有界：满了淘汰最早的一条）。
  void _markPlayed(String id) {
    if (_played.contains(id)) return;
    if (_played.length >= _playedCapacity) {
      _played.remove(_played.first);
    }
    _played.add(id);
  }

  @override
  ({int serial, double? progress, int delayIndex, bool accepted})
      registerMember(
    String id, {
    required bool imageReady,
  }) {
    // 已播过 → 直接拒绝：调用方保持终态（这才是「只有新卡动」的真闸门）。
    if (_played.contains(id)) {
      return (
        serial: _serial,
        progress: null,
        delayIndex: 0,
        accepted: false,
      );
    }
    _markPlayed(id);
    if (_waveRunning) {
      // 波在播：**不新开波**，按当前波进度 + 队尾错峰位接上（半途接上，不重播）。
      final int delay = _clampDelayIndex(_nextDelayIndex++);
      return (
        serial: _serial,
        progress: _wave.value.clamp(0.0, 1.0),
        delayIndex: delay,
        accepted: true,
      );
    }
    if (_pending.isEmpty) _nextDelayIndex = 0;
    _pending.add(id);
    _imageReady[id] = imageReady;
    final int delay = _clampDelayIndex(_nextDelayIndex++);
    // 本卡所属波的序号必须在**起播之前**算好：`_tryStartWave()` 会在本次调用里
    // 同步 `_startWave()` → `_serial++` 并发出 `batchTick`，若起播后再用
    // `_serial + 1` 就会比 tick 大 1，卡片永远等不到自己那一拍（表现：卡片停在
    // 场次起点不动，覆盖层撤掉时整块图上跳 = 用户说的「闪一下」）。
    final int serial = _serial + 1;
    // 登记即起播：入场只由**可见性**驱动，不等图、不攒批。
    _tryStartWave();
    return (
      serial: serial,
      progress: null,
      delayIndex: delay,
      accepted: true,
    );
  }
  /// 错峰位封顶：按版本封顶（V4 = 4 档，其余 = 3 档），之后的卡都按最后一步算。
  int _clampDelayIndex(int index) =>
      index.clamp(0, waterfallWaveStaggerMaxStepsFor(variant));
  @override
  void markImageReady(String id) {
    // 波不再据此起播：图就绪只决定**封面过渡**什么时候播（在卡片里判）。
    // 这里只更新状态，便于将来需要「按图齐备程度错峰」时复用。
    if (!_pending.contains(id)) return;
    _imageReady[id] = true;
  }

  @override
  void unregisterMember(String id) {
    _pending.remove(id);
    _imageReady.remove(id);
  }

  /// 起播本波：**立刻**（不等聚合窗口、不等图）。
  void _tryStartWave() {
    if (_pending.isEmpty || _waveRunning) return;
    _startWave();
  }

  void _startWave() {
    if (_pending.isEmpty || _waveRunning) return;
    _pending.clear();
    _imageReady.clear();
    _waveRunning = true;
    // ⚠️ 这里**不能**重置 `_nextDelayIndex`：起播这张卡已经取走了 0 号位，
    // 之后陆续登记、半途接上来的卡应该依次拿 1/2/3… 才有「交错」。
    // 重置会让所有加入者都拿 0 号位 → 同屏卡片完全同步（「交错」丢失）。
    // 归零只在「一波结束后的第一个新卡」处做（见 `registerMember` 的 freshBurst）。
    _wave.forward(from: 0);
    _batchTick.value = ++_serial;
  }

  void _onWaveStatus(AnimationStatus status) {
    if (status != AnimationStatus.completed) return;
    _waveRunning = false;
  }

  void dispose() {
    _wave.removeStatusListener(_onWaveStatus);
    _pending.clear();
    _imageReady.clear();
    _batchTick.dispose();
  }
}

/// 图片区「加载过渡」覆盖层：**不透明占位底 + 真图动效层**。
///
/// 几何：`IllustCard` = `Padding(all: illustCardGap)` → `Column`，
/// 首子 = `ClipRRect(radius 4)` → `AspectRatio(entry.aspectRatio)`。
/// 所以图片区在卡片内的矩形恒为：
/// `left = gap`、`top = gap`、`width = 卡片宽 - 2 * gap`、
/// `height = width / aspectRatio`。
///
/// 与 `local_library_illust_card.dart:128-143` 对齐；若那边改了留白/圆角，
/// 这里会错位 —— 属于预览的已知近似（真实落地是给那个 `Image` 加
/// `frameBuilder`，不依赖外部几何）。
///
/// ## 为什么需要「占位底」
///
/// 图到货时卡片就已经拿到真图了（提前交图，让它在整个过渡期间解码/绘制），
/// 所以这层必须先用一块**不透明**、外观与 `IllustCard` 的占位完全一致的底
/// （`secondaryContainer` + `Icons.image_not_supported_outlined` size 22 +
/// 圆角 4）把卡片图盖住 —— 否则真图一开始就在，R 版动效等于没做。
/// 占位底**不参与** R3/R5 的缩放/位移（旧版卡片自己的占位也是静止的）。
///
/// ## 首帧信号
///
/// 真图层的 `frameBuilder` 报出帧时回调 [onImageFrame]：这层与卡片用同一个
/// provider → 同一 ImageCache 条目 → 同一帧位图，所以那一刻卡片图也在同一帧
/// 上屏，调用方据此撤层（不猜帧数）。
class _CoverReadyVeil extends StatelessWidget {
  const _CoverReadyVeil({
    required this.imageOpacity,
    required this.imageScale,
    required this.imageTranslateY,
    required this.constraints,
    required this.aspectRatio,
    required this.overlayProvider,
    required this.onImageFrame,
  });

  /// 当前真图的不透明度（R 版曲线算出的值；关过渡/硬切时为 1）。
  final double imageOpacity;

  /// 当前真图的缩放（R3/R5；其它情况为 1）。
  final double imageScale;

  /// 当前真图的位移（R5；其它情况为 0）。
  final double imageTranslateY;

  final BoxConstraints constraints;
  final double aspectRatio;

  /// 与底层 `IllustCard` **同一个** provider（ImageCache 命中同一帧）。
  final ImageProvider<Object> overlayProvider;

  /// 真图层「本帧有可画帧」时回调（= 卡片图已上屏的信号）。
  final VoidCallback onImageFrame;

  @override
  Widget build(BuildContext context) {
    if (constraints.maxWidth <= 0) return const SizedBox.shrink();
    const double gap = CoverMotionSpec.waterfallCardGap;
    final double width = constraints.maxWidth - gap * 2;
    if (width <= 0) return const SizedBox.shrink();
    final double height = width / aspectRatio;
    final BorderRadius radius =
        BorderRadius.circular(CoverMotionSpec.waterfallCoverRadius);

    // 底色用页面底色（见下方 Stack 里的说明）：不再复刻占位外观 ——
    // 覆盖层只在「图已到」之后出现，占位由卡片自己画。

    // 真图动效层：只动这一层（占位底保持静止，与旧版「卡片占位底不动」一致）。
    Widget imageLayer = ClipRRect(
      borderRadius: radius,
      child: Image(
        image: overlayProvider,
        // 与 `IllustCard` 的图片层逐项对齐（`local_library_illust_card.dart:352`）：
        // - `BoxFit.contain`：fit 不一致会在接替瞬间跳一下；
        // - `FilterQuality.medium`：卡片用 medium，这里若不设就是 low ——
        //   同一张图在同样的框里**采样结果不同**，撤层那一帧整块轻微变色
        //   （实测封面区均值 Δ≈4.25），正是「显示完毕之后又闪一下」。
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        gaplessPlayback: true,
        frameBuilder: (BuildContext context, Widget child, int? frame,
            bool synchronous) {
          if (frame != null || synchronous) onImageFrame();
          return child;
        },
      ),
    );
    if (imageTranslateY != 0) {
      imageLayer = Transform.translate(
        offset: Offset(0, imageTranslateY),
        child: imageLayer,
      );
    }
    if (imageScale != 1) {
      imageLayer = Transform.scale(scale: imageScale, child: imageLayer);
    }

    return Align(
      alignment: Alignment.topLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: gap, top: gap),
        child: SizedBox(
          width: width,
          height: height,
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              // 底色：**必须与卡片「真图背后露出来的颜色」一致**，且保持全不透明。
              //
              // 两个要求同时满足才不闪：
              // 1. 不透明 —— 过渡期间卡片已经提前拿到真图（提前交图），漏一点
              //    就会让过渡「看不见」；
              // 2. 颜色一致 —— 真图是 `BoxFit.contain`，比例不吻合时四周有信箱边，
              //    那几条边露的就是这层色。这里原来用占位色
              //    （`secondaryContainer` + 图标），而卡片那边真图背后是页面底色，
              //    撤层瞬间整块变色（实测封面区均值 96.1 → 91.3，Δ≈4.8）——
              //    用户看到的就是「显示完毕之后再闪一下」。
              //    改成页面底色后，过渡终点（图 100%）与卡片外观逐像素相同，
              //    撤层不产生任何可测变化。
              //
              // 图到之前这层不存在（[_overlayVisible] 要求 provider 已到），
              // 占位仍由卡片自己画，所以这里不需要占位外观与图标。
              ColoredBox(color: Theme.of(context).scaffoldBackgroundColor),
              Opacity(
                key: coverMotionVeilImageLayerKey,
                opacity: imageOpacity.clamp(0.0, 1.0),
                child: imageLayer,
              ),
            ],
          ),
        ),
      ),
    );
  }
}



