import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_selection_frame.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/batch_download_session.dart';

class BatchDownloadFeedbackBinding extends StatefulWidget {
  const BatchDownloadFeedbackBinding({
    super.key,
    required this.session,
    required this.child,
  });

  final BatchDownloadSession session;
  final Widget child;

  @override
  State<BatchDownloadFeedbackBinding> createState() =>
      _BatchDownloadFeedbackBindingState();
}

class _BatchDownloadFeedbackBindingState
    extends State<BatchDownloadFeedbackBinding> {
  OperationFeedbackTicket? _preparationTicket;
  OperationFeedbackTicket? _submissionTicket;
  bool _feedbackSyncScheduled = false;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(_syncFeedback);
    _scheduleFeedbackSync();
  }

  @override
  void didUpdateWidget(covariant BatchDownloadFeedbackBinding oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      oldWidget.session.removeListener(_syncFeedback);
      _cancelTickets();
      widget.session.addListener(_syncFeedback);
      _scheduleFeedbackSync();
    }
  }

  void _scheduleFeedbackSync() {
    if (_feedbackSyncScheduled) return;
    _feedbackSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _feedbackSyncScheduled = false;
      if (mounted) _syncFeedback();
    });
  }

  void _syncFeedback() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _scheduleFeedbackSync();
      return;
    }
    _syncFeedbackNow();
  }

  void _syncFeedbackNow() {
    if (!mounted) return;
    if (_preparationTicket?.isCurrent == false) {
      _preparationTicket = null;
    }
    if (_submissionTicket?.isCurrent == false) {
      _submissionTicket = null;
    }
    if (widget.session.isSubmitting) {
      _preparationTicket?.cancel();
      _preparationTicket = null;
      _submissionTicket ??= beginOperationFeedback(
        context,
        '正在提交下载…',
        kind: OperationFeedbackKind.download,
        rootOverlay: true,
      );
    } else {
      _submissionTicket?.cancel();
      _submissionTicket = null;
      if (widget.session.isPreparing) {
        _preparationTicket ??= beginOperationFeedback(
          context,
          '正在准备下载…',
          kind: OperationFeedbackKind.download,
          rootOverlay: true,
        );
      } else {
        _preparationTicket?.cancel();
        _preparationTicket = null;
      }
    }
  }

  void _cancelTickets() {
    final preparationTicket = _preparationTicket;
    final submissionTicket = _submissionTicket;
    _preparationTicket = null;
    _submissionTicket = null;

    void cancel() {
      preparationTicket?.cancel();
      submissionTicket?.cancel();
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => cancel());
    } else {
      cancel();
    }
  }

  @override
  void dispose() {
    widget.session.removeListener(_syncFeedback);
    _cancelTickets();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class BatchDownloadActionBar extends StatelessWidget {
  const BatchDownloadActionBar({
    super.key,
    required this.session,
    required this.onCancel,
    required this.onDownload,
    this.disableDownloadWhileResolving = false,
    this.disableLegacyFeedback = false,
    this.onExportManifest,
    this.exportLabel = '导出清单',
    this.onAddToLocalFavorite,
    this.addToLocalFavoriteLabel = '收藏到本地',
  });

  final BatchDownloadSession session;
  final VoidCallback onCancel;
  final VoidCallback onDownload;
  final bool disableDownloadWhileResolving;

  /// 是否关闭 ActionBar 自带的旧 Overlay 轻提示（「正在准备下载…」等）。
  ///
  /// 53 号计划 C6：接入通用「操作任务队列」的页面传 `true`，由队列逐条投影
  /// 准备/提交状态；默认 `false` 保持其它页面与本组件旧测试的行为不变。
  final bool disableLegacyFeedback;

  /// 26 号计划：可选的「导出清单」入口。
  ///
  /// **默认 null = 整块不渲染**（探索 / 探索结果 / 在线搜索 3 页零变化）；
  /// 只有网络收藏页的两个调用点传入。用可选参数而不是新组件，避免 4 页 5 处
  /// 共用底栏出现入口泄漏（24 号 must-fix ① / 25 号 must-fix ①）。
  final VoidCallback? onExportManifest;

  /// 导出入口的语义文案。C5 起入口是 icon-only，没有可见文字，该文案只作为
  /// tooltip 提供给读屏 / 长按说明；组件文件不依赖 `.tl` 扩展，保持纯文本
  /// （与「已选 N 项」一致）。
  final String exportLabel;

  /// 118 号计划：可选的「收藏到本地」入口（icon-only，无可见文字）。
  ///
  /// **默认 null = 整块不渲染**（探索 / 探索结果零变化）；只有网络收藏页的
  /// 两个调用点与在线搜索结果页的一处传入。单条转存不走这个底栏。
  /// 与 [onExportManifest] 刻意分开：导出与收藏的语义、可用条件、结果反馈不同，
  /// 不能合成一个回调枚举。
  final VoidCallback? onAddToLocalFavorite;

  /// 「收藏到本地」入口的语义文案，只作为 tooltip 提供给读屏 / 长按说明；
  /// 同样保持纯文本，不依赖 `.tl`（与 [exportLabel] 同口径）。
  final String addToLocalFavoriteLabel;

  @override
  Widget build(BuildContext context) {
    final bar = AnimatedBuilder(
      animation: session,
      builder: (context, child) {
        if (!session.isActive) return const SizedBox.shrink();
        final colors = Theme.of(context).colorScheme;
        return Material(
          color: colors.surfaceContainer,
          child: DecoratedBox(
            decoration: BoxDecoration(
                border: Border(top: BorderSide(color: colors.outlineVariant))),
            child: SafeArea(
              top: false,
              child: SizedBox(
                height: 64,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      // 118 号计划：计数是 Row 里唯一可收缩项（Expanded +
                      // ellipsis）。新增收藏按钮后 390/360dp 要容纳「收藏 +
                      // 导出 + 取消 + 下载」四个按钮，窄屏时先省略计数而不是
                      // 挤压按钮或缩小可点区。
                      Expanded(
                        child: Text(
                          '已选 ${session.selectedCount} 项',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      // 118 号计划：可选的「收藏到本地」入口（仅网络收藏 2 处 +
                      // 在线搜索 1 处传入）。2026-12-19 真机反馈：用户要求它在
                      // 「导出清单」按钮的左边，故排在导出块之前。禁用条件只有
                      // 「未选中 || 正在提交」：收藏只用列表字段，不依赖下载准备
                      // 结果，故不因 `isPreparing`/`isResolvingSelection` 禁用；
                      // `isSubmitting` 时禁用与导出同口径，避免与下载提交交错。
                      if (onAddToLocalFavorite != null) ...[
                        IconButton(
                          tooltip: addToLocalFavoriteLabel,
                          onPressed: session.selectedCount == 0 ||
                                  session.isSubmitting
                              ? null
                              : onAddToLocalFavorite,
                          icon: const Icon(Icons.bookmark_add_outlined),
                        ),
                        const SizedBox(width: 4),
                      ],
                      // 26 号计划：可选导出入口（仅网络收藏页传入）。
                      // C5（icon-only 兜底）：F6 实测「图标 + 导出清单」文字版在
                      // 1 倍字号下 390dp 就溢出 30px，故入口只保留图标，完整语义
                      // 交给 tooltip（可达性），禁用条件照旧；间距由 8 收到 4
                      // （IconButton 自带内边距，8 会额外占宽）。
                      // 布局顺序（2026-12-19 真机反馈后）：已选计数（Expanded 可
                      // 省略）→ [收藏到本地] + 4 → [导出] + 4 → 取消 → 8 → 下载。
                      // 在线搜索页不传导出 → 已选 → [收藏到本地] + 4 → 取消 →
                      // 8 → 下载。
                      if (onExportManifest != null) ...[
                        IconButton(
                          tooltip: exportLabel,
                          onPressed:
                              session.selectedCount == 0 || session.isSubmitting
                                  ? null
                                  : onExportManifest,
                          icon: const Icon(Icons.assignment_outlined),
                        ),
                        const SizedBox(width: 4),
                      ],
                      TextButton.icon(
                        onPressed: onCancel,
                        icon: const Icon(Icons.close),
                        label: const Text('取消'),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.icon(
                        onPressed: session.selectedCount == 0 ||
                                session.isSubmitting ||
                                (disableDownloadWhileResolving &&
                                    session.isResolvingSelection)
                            ? null
                            : onDownload,
                        icon: const Icon(Icons.download_outlined),
                        label: const Text('下载'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
    if (disableLegacyFeedback) return bar;
    return BatchDownloadFeedbackBinding(session: session, child: bar);
  }
}

/// 批量下载多选的**选中标记**：卡片内容 + 一层不参与布局的描边覆盖层。
///
/// ## 为什么不用 `ComicSelectionFrame` 包裹卡片
///
/// `ComicSelectionFrame` 的根是 `Padding(margin)`（默认竖 2 / 横 4），套在卡片外
/// 会**真实改变 item 尺寸**（网格卡 164→160、列表总高 +4、瀑布流列高变化），
/// 进而扰动瀑布流 `KeyedSubtree` / 锚点恢复。因此这里保留 [child] 的原尺寸，
/// 只在 `Stack` 里叠一个 `Positioned.fill` 覆盖层：`Positioned.fill` 的尺寸
/// **由 Stack 决定**，其中的 `Padding(inset)` 只在覆盖层内部收缩，
/// `DecoratedBox` 是纯绘制节点（不参与布局）⇒ 卡片 `Rect`、marker `Rect`、
/// 列表 item 高度、瀑布流列高全部不变。
///
/// ## 为什么不把框向外扩（不加已下载样式的外 margin）
///
/// `Positioned.fill` 不能取负 inset；要让框画到 `Stack` 外只能改 `Stack` 的
/// 裁剪/命中语义或改 marker 尺寸，两者都与「卡片尺寸零变化」直接冲突。本轮
/// 书面放弃已下载样式的外 margin（每侧竖 2 / 横 4），相邻框间距改由「页面既有
/// 内缩 + [inset]」共同决定；各分支取值见 [SelectionCoverGeometry]。
///
/// ## 画框规格
///
/// 与已下载页**同源**：复用 `comic_selection_frame.dart` 的
/// [comicSelectionFrameSelectedDecoration] / [kComicSelectionFrameIdleDecoration]
/// 与 1.2 / 0.75 / 0.14 / 160ms 常量，不在这里重写一套颜色/宽度。
/// 覆盖层**常驻**（未选中时只把颜色置透明），几何断言在各状态下稳定；判断是否
/// 选中请读装饰颜色/描边透明度，**不要**写「未选中就 `findsNothing`」。
///
/// `Semantics(selected:)` 保留在根部（25 号 must-fix 的无障碍回归防线）；
/// 覆盖层整体 [IgnorePointer]，绝不拦截 tap / 长按 / 右键菜单。
class BatchDownloadSelectionMarker extends StatelessWidget {
  const BatchDownloadSelectionMarker({
    super.key,
    required this.selected,
    required this.child,
    this.radius = 12,
    this.inset = EdgeInsets.zero,
    this.duration = kComicSelectionFrameDuration,
    this.coverKey,
  });

  final bool selected;
  final Widget child;

  /// 覆盖层圆角（该分支**可见卡片轮廓**的圆角，不是 marker 的圆角）。
  final double radius;

  /// 覆盖层相对 marker `Rect` 向内收的距离；不改布局（见类注释）。
  final EdgeInsets inset;

  /// 选中过渡时长；系统「减弱动画」打开时强制 `Duration.zero`（与
  /// `ComicSelectionFrame` 同口径）。
  final Duration duration;

  /// 覆盖层 `DecoratedBox` 的稳定锚点（常驻，不随选中状态增删），供几何断言读
  /// `Rect` / `decoration`；**不要**挂到 marker 根上（根含 `inset` 外扩差异）。
  final Key? coverKey;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final animationsDisabled =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return Semantics(
      selected: selected,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          child,
          // 覆盖层必须排在 child 之后才能画在卡片上层；`Positioned.fill` 不参与
          // Stack 尺寸计算 ⇒ 无论 inset 多少都不改变卡片/marker 布局。
          Positioned.fill(
            child: IgnorePointer(
              child: Padding(
                padding: inset,
                child: TweenAnimationBuilder<Decoration>(
                  tween: DecorationTween(
                    begin: kComicSelectionFrameIdleDecoration(radius),
                    end: selected
                        ? comicSelectionFrameSelectedDecoration(primary, radius)
                        : kComicSelectionFrameIdleDecoration(radius),
                  ),
                  duration: animationsDisabled ? Duration.zero : duration,
                  builder: (context, decoration, _) =>
                      DecoratedBox(key: coverKey, decoration: decoration),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 多选覆盖层相对卡片 marker 的几何口径（分支 × 档位）。
///
/// - `inset` = 覆盖层 `DecoratedBox` 的 `Rect` 相对 marker `Rect` **向内收**的距离
///   （F8 几何断言的基准；横/竖分别成立）；
/// - `radius` = 该分支**可见卡片轮廓**的圆角（不是 marker 的圆角）。
///
/// 数值来自 26 号计划 §7 E2「分支 × 档位」表（27 号 M2 / 28 号 §4.2 复核）；
/// 改这里等价于一次改 4 页 6 处，避免各调用点各写一份数字后漂移。
///
/// 档位判定与 `DownloadedComicTile` 同源（[downloadedTileIsDetailedMode]）：
/// 网格/列表的详细档贴 `InkWell(borderRadius:)`（12），简略档贴
/// `Material(borderRadius: 8)` 或只包整格（8）；瀑布流不分档，统一贴
/// `OnlineWaterfallCard` 的内容矩形（封面圆角 `onlineWaterfallImageRadius = 8`）。
@immutable
class SelectionCoverGeometry {
  const SelectionCoverGeometry({required this.inset, required this.radius});

  /// 覆盖层向内收的距离：`DecoratedBox Rect = marker Rect` 四边各减 [inset]。
  final EdgeInsets inset;

  /// 可见卡片轮廓圆角。
  final double radius;

  /// 网格分支：marker 包 `Padding(all: 2)` → `DownloadedComicTile`。
  ///
  /// 详细档：框贴卡片单元矩形，与 `InkWell(borderRadius: 12)` 同心；
  /// 简略档：卡片自身还有 `Padding(horizontal: 6, vertical: 8)` 内缩，框只能
  /// 包裹整格、与可见表面**不同心（有意接受）**，圆角取 8。
  factory SelectionCoverGeometry.forGridTile({required bool detailed}) =>
      detailed
          ? const SelectionCoverGeometry(inset: EdgeInsets.all(2), radius: 12)
          : const SelectionCoverGeometry(inset: EdgeInsets.all(2), radius: 8);

  /// 瀑布流分支：marker 包 `OnlineWaterfallCard` / `OnlineRecommendationCard`
  /// （后者根节点即 `OnlineWaterfallCard`）。
  ///
  /// 卡片根有 `Padding(all: illustCardGap=3)`；覆盖层内收 3 正好抵消它 ⇒
  /// 框贴卡片内容矩形、与封面圆角 8 同心，列高/锚点不变。不分档。
  factory SelectionCoverGeometry.forWaterfallCard() =>
      const SelectionCoverGeometry(
        inset: EdgeInsets.all(3),
        radius: 8,
      );

  /// 列表分支：marker 包 `OnlineComicListItem` → `DownloadedComicTile`。
  ///
  /// 详细档：卡片根即 `InkWell(borderRadius: 12)`，框贴卡片（inset 0）；
  /// 简略档：卡片根是 `Padding(horizontal: 6, vertical: 8)` → `Material(8)`，
  /// 覆盖层按同一内缩收进去才能贴住可见表面。
  factory SelectionCoverGeometry.forListTile({required bool detailed}) =>
      detailed
          ? const SelectionCoverGeometry(inset: EdgeInsets.zero, radius: 12)
          : const SelectionCoverGeometry(
              inset: EdgeInsets.symmetric(horizontal: 6, vertical: 8),
              radius: 8);
}

/// 当前卡片是否为「详细档」——判定表达式与 `DownloadedComicTile`
/// （`comic_tile.dart:611-616`）**逐字一致**：`settings[44]` 首段 ∈ {`0`,`3`}。
/// 出厂默认 `"0,1.0"`（`base.dart:101`）→ 详细档。
///
/// 不引入 `forceDetailedMode`：那个开关只对下载管理器开放，本组 4 页均不传。
/// 档位判定收在共享文件一处，6 个调用点不再各写一份。
bool get downloadedTileIsDetailedMode {
  final typeSetting = appdata.settings[44].split(',').first;
  return typeSetting == "0" || typeSetting == "3";
}

/// 覆盖层 `DecoratedBox` 的稳定测试锚点（页面级几何断言用，不参与业务逻辑）。
///
/// 4 页 6 处都传同一个 key：每个 marker 的覆盖层都在独立子树里（`Padding` 的
/// 唯一 child，不构成兄弟 key 冲突），`find.byKey` 会拿到整页所有覆盖层，
/// 测试用 `find.descendant(of: marker, matching: find.byKey(...))` 定位具体一格。
const Key kBatchDownloadSelectionCoverKey = ValueKey('batch-selection-cover');
