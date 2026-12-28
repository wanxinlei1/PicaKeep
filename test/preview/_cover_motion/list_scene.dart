/// 场景 A：已下载列表卡片（真实网格 + 真实卡片）。
///
/// 骨架照 `lib/pages/download_page.dart:956-1077`：
///
/// ```
/// CustomScrollView(cacheExtent: 0)
/// └ SliverPadding(horizontal: 4)
///   └ SliverGrid(SliverGridDelegateWithComics(...))
///     └ item: ComicSelectionFrame(selected: false)
///              └ ClipRRect(borderRadius: 16)
///                └ DownloadedComicTile(...)
/// ```
///
/// ## 为什么 `cacheExtent: 0`
///
/// 真页是**一整屏高**（`download_page.dart:784-787`）：卡片在屏外一屏就构建，
/// 「首次 build 就播」等于用户滚到时动画已经播完（调研 03 §5.8 坑 #1）。
/// 预览把它设成 0 让「建卡 ≈ 可见」，同时 [CoverMotionEntrance] 仍然做真实的
/// 几何相交判定，所以滚动时的触发时机与真页一致。
///
/// ## 用 `SmoothCustomScrollView` 而不是裸 `CustomScrollView`
///
/// 真页用前者（桌面滚轮平滑）。预览用同一个壳，鼠标滚轮的节奏才和产品里一致
/// —— 否则「快速滚动会不会追帧」的观察结论不可信。
library;

import 'dart:io';

import 'package:flutter/material.dart';

import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/layout.dart';
import 'package:picakeep/components/scrollable.dart';

import 'cover_motion.dart';
import 'fixtures.dart';
import 'load_transition.dart' show LoadTransitionTuning, LoadTransitionVariant;

/// 场景 A 的内容区（不含页头控件）。
class ComicListScene extends StatefulWidget {
  const ComicListScene({
    super.key,
    required this.variant,
    required this.entranceEnabled,
    required this.readyEnabled,
    required this.readyVariant,
    required this.readyTuning,
    required this.playOnce,
    required this.slowLoadDelay,
    required this.briefMode,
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

  /// 简略档（`settings[44] = '1,1.0'`）：整卡即封面。
  ///
  /// 档位的写回由 `preview.dart` 的 Shell 统一负责（它是 `_briefMode` 的唯一
  /// 持有者、build 早于本场景）：本控件只按 `_layoutSetting` 传 delegate 档位，
  /// **不自己写全局** —— 否则切档位时新旧 State 的 initState/dispose 会互相
  /// 覆盖（详见 Shell 的 `_syncLayoutSetting` 注释）。
  final bool briefMode;

  /// V4 交错档的可调参数（时长/步长/位移）；只在入场 = V4 时生效。
  final CoverMotionV4Tuning v4Tuning;

  @override
  State<ComicListScene> createState() => _ComicListSceneState();
}

class _ComicListSceneState extends State<ComicListScene> {
  /// 场景级滚动 tick。`CoverMotionEntrance` 监听它做「是否进入视口」复查。
  ///
  /// 为什么不用滚动像素值：卡片只需要「世界变了，重新判一次」，值本身无意义；
  /// 递增 int 还能避免「滚回同一位置不触发」。也不随卡片数量增长成本 ——
  /// 一个场景一个 notifier，订阅者只在帧后合并检查一次。
  final ValueNotifier<int> _scrollNotify = ValueNotifier<int>(0);

  final CoverMotionBatchClock _batchClock = CoverMotionBatchClock();

  /// 页面级「已播过」集合。比 item 长寿：列表不保活，离屏即销毁重建，
  /// 状态放 item 里等于没记（调研 04 §1.3 约束）。
  final Set<String> _playedIds = <String>{};

  CoverMotionFlavor get _flavor => widget.briefMode
      ? CoverMotionFlavor.listBrief
      : CoverMotionFlavor.listDetailed;

  /// 网格档位字符串：`layout.dart:41-57` 解析 `'档位,缩放'`。
  String get _layoutSetting => widget.briefMode ? '1,1.0' : '0,1.0';

  @override
  void didUpdateWidget(covariant ComicListScene oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 关掉「一次只播一次」再切回来时，旧的已播记录不该阻止新一轮播放。
    if (oldWidget.playOnce != widget.playOnce ||
        oldWidget.variant != widget.variant ||
        oldWidget.briefMode != widget.briefMode) {
      _playedIds.clear();
      _batchClock.reset();
    }
  }

  @override
  void dispose() {
    _scrollNotify.dispose();
    super.dispose();
  }

  bool _onScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    _scrollNotify.value++;
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final List<ListCardFixture> fixtures = listCardFixtures;

    return CoverMotionScope(
      scrollTick: _scrollNotify,
      batchClock: _batchClock,
      child: NotificationListener<ScrollNotification>(
        onNotification: _onScrollNotification,
        child: SmoothCustomScrollView(
          // 真页是「一屏高」预构建（`download_page.dart:784-787`），
          // 预览设 0 让「建卡 ≈ 可见」（调研 03 §5.8 #1）。
          cacheExtent: 0,
          slivers: <Widget>[
            SliverPadding(
              // 与真页一致：`download_page.dart:957`。
              padding: const EdgeInsets.symmetric(horizontal: 4),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithComics(
                  // 前两个参数走默认（useBriefMode 由 layoutSetting 决定），
                  // 第三个参数显式传档位 —— 不依赖全局设置碰巧正确。
                  false,
                  null,
                  _layoutSetting,
                ),
                delegate: SliverChildBuilderDelegate(
                  addAutomaticKeepAlives: false,
                  addRepaintBoundaries: true,
                  (BuildContext context, int index) {
                    final ListCardFixture fixture =
                        fixtures[index % fixtures.length];
                    return CoverMotionEntrance(
                      key: ValueKey<String>(
                        'listA-${widget.variant.name}-${_flavor.name}-$index',
                      ),
                      variant: widget.variant,
                      flavor: _flavor,
                      itemId: 'listA-$index',
                      playedIds: _playedIds,
                      playOnce: widget.playOnce,
                      entranceEnabled: widget.entranceEnabled,
                      readyEnabled: widget.readyEnabled,
                      readyVariant: widget.readyVariant,
                      readyTuning: widget.readyTuning,
                      // 加载过渡只作用于封面图区域：详细档按真实几何精确覆盖
                      // 封面矩形；简略档（整卡即封面）只做纯淡入，文字不动。
                      readyCoverMode: widget.briefMode
                          ? ReadyCoverMode.brief
                          : ReadyCoverMode.detailed,
                      imageProvider: CoverFixtures.instance.coverAt(index),
                      slowLoadDelay: widget.slowLoadDelay,
                      v4Tuning: widget.v4Tuning,
                      builder: (BuildContext context, CoverMotionSlot slot) {
                        return ComicSelectionFrame(
                          selected: false,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(
                              kComicSelectionFrameRadius,
                            ),
                            // 覆盖层放在**卡片内部**的 Stack 里：这样它拿到的是
                            // 与 `DownloadedComicTile` 图片层完全相同的紧约束，
                            // 算出的 provider frame / 几何与底层图一致
                            // → 接替时是同一帧位图，无重影、无错位。
                            child: Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                DownloadedComicTile(
                                  name: fixture.name,
                                  author: fixture.author,
                                  // 不读真实路径：provider 优先（`comic_tile.dart:840-845`）。
                                  imagePath: File(''),
                                  imageProvider: slot.imageProvider,
                                  onCoverReady: (ImageProvider<Object> _) =>
                                      slot.onCoverReady(),
                                  type: fixture.type,
                                  tag: fixture.tags,
                                  size: fixture.size,
                                  // 已下载页固定参数（`download_page.dart:450-453`）。
                                  optimizeCoverDecode: true,
                                  maxTagRows: 2,
                                  // 短路收藏流与阅读历史查询（`comic_tile.dart:584-614`）：
                                  // 预览没有真实库，不能构造 `LocalFavoritesManager`。
                                  isFavoriteOverride: false,
                                  readingHistoryOverride: null,
                                  onTap: () {},
                                  onLongTap: () {},
                                  onSecondaryTap: (TapDownDetails _) {},
                                ),
                                if (slot.overlayBuilder != null)
                                  LayoutBuilder(
                                    builder: slot.overlayBuilder!,
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    );
                  },
                  childCount: fixtures.length,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
