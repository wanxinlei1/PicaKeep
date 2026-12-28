import 'package:flutter/material.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import '../online_common/online_comic_list_item.dart' show onlineCoverProvider;
import 'package:shimmer_animation/shimmer_animation.dart';
import 'package:picakeep/components/favorite_fill_glyph.dart';
import 'package:picakeep/components/info_value_action.dart';
import 'package:picakeep/components/tag_actions.dart';
import 'package:picakeep/tools/tags_translation.dart'
    show tagTranslateCategory, tagTranslateWithNs;

/// 通用在线漫画详情页的可复用 UI 组件集合。
///
/// 这些组件全部不依赖具体数据模型——上层 [BaseOnlineComicPage] 先用
/// `extractXxx()` 把各源站数据适配成普通字段/回调，再传进来。
/// 视觉风格对齐现有 PicaCG / JM 详情页（_ActionButton、_InfoChip 等）。

// ============================================================
// 推荐项轻量模型
// ============================================================

/// 相关推荐的轻量数据载体。
///
/// 各源站推荐项结构不一（picacg 是 Brief、JM 无推荐），统一映射成这个类型，
/// 避免推荐区耦合具体模型。
class OnlineComicRecommendation {
  const OnlineComicRecommendation({
    required this.id,
    required this.title,
    required this.cover,
    this.subTitle,
  });

  final String id;
  final String title;
  final String cover;
  final String? subTitle;
}

// ============================================================
// 网络封面图（共享 provider + 占位）
// ============================================================

/// 在线封面展示；业务入口传入带作品身份的共享 provider。
/// JM 封面需要 [headers]（`getJmImgHeaders()`），picacg 传 null 即可。
class OnlineComicCover extends StatelessWidget {
  const OnlineComicCover({
    super.key,
    required this.url,
    this.headers,
    this.provider,
    this.width = 120,
    this.height = 168,
    this.radius = 8,
    this.onTap,
  });

  final String url;
  final Map<String, String>? headers;
  final ImageProvider? provider;
  final double width;
  final double height;
  final double radius;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    Widget placeholder() => Container(
          width: width,
          height: height,
          color: colorScheme.surfaceContainerHighest,
          child: const Icon(Icons.broken_image_outlined),
        );
    return GestureDetector(
      onTap: onTap,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: url.isEmpty
            ? placeholder()
            : Image(
                image: provider ?? NetworkImage(url, headers: headers),
                width: width,
                height: height,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => placeholder(),
              ),
      ),
    );
  }
}

// ============================================================
// 加载态 / 错误态 / 空态
// ============================================================

/// 统一错误视图：中文标题/正文 + 可展开的诊断详情 + 按错误类型分流的行动按钮。
///
/// 信息层级（参照 `DirectoryReadErrorCard`）：
/// 图标 → 标题 → 正文 → 双通道说明（仅可网页排查时）→ 诊断详情（默认折叠）→ 行动按钮。
///
/// 原始错误（可能是英文异常栈）只出现在「诊断详情」里，主文案区必须是中文，
/// 否则用户再次看不懂到底发生了什么。
///
/// 按钮是否出现由 [OnlineSourceError.actions] 与对应回调是否为空**共同**决定：
/// 映射层负责「该错误类型该给哪些行动」，页面层负责「当前环境是否有对应入口」
/// （例如没有 `onOpenWeb` 时不显示网页排查）。
class OnlineComicErrorView extends StatelessWidget {
  const OnlineComicErrorView({
    super.key,
    required this.error,
    required this.onRetry,
    this.onLogin,
    this.onOpenWeb,
    this.onCopyDiagnostics,
  });

  /// 双通道说明：WebView 的 cookie/profile 与 App 的 CookieJar 相互独立。
  /// 「网页能打开」只能证明站点在浏览器里可达，不能证明 App 的接口/凭据可用。
  static const channelNote = '网页与接口是两条通道：网页能打开不代表接口可用；'
      '内嵌浏览器使用独立 Cookie，与 App 登录状态不共享。';

  final OnlineSourceError error;
  final VoidCallback onRetry;
  final VoidCallback? onLogin;
  final VoidCallback? onOpenWeb;
  final VoidCallback? onCopyDiagnostics;

  bool get _hasWebAction =>
      error.actions.contains(OnlineSourceErrorAction.openWebDiagnostics);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final textTheme = theme.textTheme;
    return Center(
      child: SingleChildScrollView(
        // 窄屏/大字号下让内容整体可滚动，按钮用 Wrap 换行，避免 Column 溢出。
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 48, color: colorScheme.error),
              const SizedBox(height: 12),
              Text(
                error.title,
                textAlign: TextAlign.center,
                style: textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                error.message,
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium,
              ),
              if (_hasWebAction) ...[
                const SizedBox(height: 10),
                Text(
                  channelNote,
                  textAlign: TextAlign.center,
                  style: textTheme.bodySmall
                      ?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
              ],
              ExpansionTile(
                key: const ValueKey('online-comic-error-detail'),
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                title: Text('诊断详情', style: textTheme.titleSmall),
                children: [
                  SelectableText(
                    error.detail,
                    style: textTheme.bodySmall
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (error.actions.contains(OnlineSourceErrorAction.retry))
                    FilledButton.icon(
                      key: const ValueKey('online-comic-error-retry'),
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh),
                      label: const Text('重试'),
                    ),
                  if (error.actions.contains(OnlineSourceErrorAction.login) &&
                      onLogin != null)
                    OutlinedButton(
                      key: const ValueKey('online-comic-error-login'),
                      onPressed: onLogin,
                      child: const Text('去登录'),
                    ),
                  if (_hasWebAction && onOpenWeb != null)
                    OutlinedButton.icon(
                      key: const ValueKey('online-comic-error-open-web'),
                      onPressed: onOpenWeb,
                      icon: const Icon(Icons.open_in_browser, size: 18),
                      label: const Text('网页排查'),
                    ),
                  if (error.actions
                          .contains(OnlineSourceErrorAction.copyDiagnostics) &&
                      onCopyDiagnostics != null)
                    TextButton.icon(
                      key: const ValueKey('online-comic-error-copy-diagnostics'),
                      onPressed: onCopyDiagnostics,
                      icon: const Icon(Icons.copy, size: 18),
                      label: const Text('复制诊断信息'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 统一加载态：与数据态布局同构的骨架屏。
///
/// 结构严格对齐 [BaseOnlineComicPage] 的 `_buildContent` 真实区块顺序，
/// 占位尺寸（封面 120×168、按钮行、标签行、章节 2 列网格）与真实组件一致，
/// 数据到达后替换无明显跳变。整片用 [Shimmer] 包裹做流光，子级为半透明灰块。
///
/// 一处改全源生效：JM / Picacg 及未来所有接入基类的源共用此加载态。
class OnlineComicLoadingView extends StatelessWidget {
  const OnlineComicLoadingView({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 占位块统一色：半透明 surfaceContainerHighest，与原项目 buildLoading 一致。
    final blockColor = cs.surfaceContainerHighest.withValues(alpha: 0.4);

    Widget bar({double? width, double height = 16, double radius = 8}) =>
        Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: blockColor,
            borderRadius: BorderRadius.circular(radius),
          ),
        );

    // 顶部圆形图标动作占位（对齐 OnlineComicIconAction：44 圆 + 下方小标签）。
    Widget iconAction() => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: blockColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(height: 8),
            bar(width: 28, height: 8, radius: 4),
          ],
        );

    return Shimmer(
      color: cs.surfaceContainerHighest,
      colorOpacity: 0.5,
      child: Padding(
        // 与数据态 _buildContent 外层同构。
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // ── 封面 + 信息区（对齐 _buildInfoSection）──
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 封面：与 OnlineComicCover 默认 120×168 / radius 8 一致。
                Container(
                  width: 120,
                  height: 168,
                  decoration: BoxDecoration(
                    color: blockColor,
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      bar(height: 20), // 标题行
                      const SizedBox(height: 8),
                      bar(width: 100, height: 12), // 源
                      const SizedBox(height: 10),
                      bar(width: 140, height: 12), // 统计行
                      const SizedBox(height: 10),
                      bar(width: 80, height: 12),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            // ── 动作按钮区（对齐 _buildActions：图标行 + 两大胶囊）──
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: [for (var i = 0; i < 5; i++) iconAction()],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(child: bar(height: 48, radius: 24)),
                const SizedBox(width: 12),
                Expanded(child: bar(height: 48, radius: 24)),
              ],
            ),
            const SizedBox(height: 20),
            const Divider(),
            // ── 信息标签区（对齐 OnlineComicTagsSection 若干行）──
            const SizedBox(height: 12),
            bar(width: 40, height: 16), // 「信息」标题
            const SizedBox(height: 12),
            for (var i = 0; i < 3; i++) ...[
              Row(
                children: [
                  bar(width: 56, height: 28, radius: 10),
                  const SizedBox(width: 6),
                  bar(width: 72, height: 28, radius: 10),
                  const SizedBox(width: 6),
                  bar(width: 60, height: 28, radius: 10),
                ],
              ),
              const SizedBox(height: 6),
            ],
            const SizedBox(height: 10),
            const Divider(),
            // ── 章节区占位（对齐 OnlineComicEpisodesList 2 列网格）──
            const SizedBox(height: 12),
            bar(width: 80, height: 16), // 「章节 (N)」标题
            const SizedBox(height: 12),
            for (var row = 0; row < 3; row++) ...[
              Row(
                children: [
                  Expanded(child: bar(height: 44, radius: 8)),
                  const SizedBox(width: 8),
                  Expanded(child: bar(height: 44, radius: 8)),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ],
        ),
      ),
    );
  }
}

// ============================================================
// 动作按钮（提取自现有详情页 _ActionButton，支持 busy / badge）
// ============================================================

/// 详情页动作按钮（阅读/下载/收藏/喜欢/评论）。
class OnlineComicActionButton extends StatelessWidget {
  const OnlineComicActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.busy = false,
    this.badge,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool busy;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: busy ? null : onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: 80,
        padding: const EdgeInsets.symmetric(vertical: 12),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            busy
                ? const SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : (badge != null
                    ? Badge(label: Text(badge!), child: Icon(icon, size: 22))
                    : Icon(icon, size: 22)),
            const SizedBox(height: 6),
            Text(label, style: Theme.of(context).textTheme.labelSmall),
          ],
        ),
      ),
    );
  }
}

// ============================================================
// 信息区统计项
// ============================================================

/// 信息区统计行的单项（图标 + 文案 + 可搜索原文）。
///
/// 为什么要有这个类型而不是直接传 widget：统计行需要**统一排版**（间距、换行、
/// 数字缩写成「1.2万」、可点搜索与长按复制）并且要能在窄屏上自动折行。让每个源
/// 自己拼 `Row`，各源的行高与图标尺寸就会漂移——这正是内置详情页与通用详情页
/// 观感不一致的来源之一。
///
/// [value] 是原始数值的字符串形态（用于语义标签与搜索意图）；[displayText] 是
/// 屏幕上显示的文字（通常等于 `_formatNumber(value)`，也可能是「12 页」这种带
/// 单位的形态）。两者分开是为了「显示缩写、搜索原文」。
class OnlineComicStat {
  const OnlineComicStat({
    required this.icon,
    required this.displayText,
    this.value,
    this.tooltip,
  });

  final IconData icon;
  final String displayText;
  final String? value;

  /// 显示文字被缩写（如「1.2万」）时，用长按/悬停补出精确值。
  final String? tooltip;
}

// ============================================================
// 信息 chip
// ============================================================

/// 详情页顶部图标动作（无圆框图标 + 下方标签）。
///
/// 对齐上游 PicaComic：从头开始 / 分享 / 收藏 / 赞 / 评论。
/// [label] 可传数字（如赞数），[active] 用于收藏/已赞高亮。
class OnlineComicIconAction extends StatelessWidget {
  const OnlineComicIconAction({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.onLongPressAt,
    this.onLongPressMove,
    this.onLongPressUp,
    this.onLongPressCancel,
    this.busy = false,
    this.active = false,
    this.iconWidget,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  /// 长按动作（目前只有「收藏」用它做"取消网络收藏"的快捷入口）。
  final VoidCallback? onLongPress;

  /// 带触点坐标的长按动作：给了它就**取代** [onLongPress]，用
  /// [GestureDetector.onLongPressStart] 拿 `globalPosition`（长按轮盘要靠它定位）。
  ///
  /// 两个参数并存是为了不破坏既有调用方：[onLongPress] 保持纯 `VoidCallback`，
  /// 需要坐标的地方改用这里，二者只会生效一个。
  final void Function(Offset globalPosition)? onLongPressAt;

  /// 长按的**位移与抬手**回调（轮盘滑动选择必需）。
  ///
  /// 为什么不能只给 [onLongPressAt]：长按识别器赢下手势竞技场后，**后续的
  /// move/up 只发给这个识别器**，不再 hit-test 到别处 —— Overlay 里再挂
  /// `Listener` 也收不到。所以"按住滑动选轮盘条目"必须由长按识别器自己把
  /// 位移/抬手转发给轮盘会话，否则表现就是"轮盘弹得出来但滑不动、也松不了手"。
  ///
  /// 只在 [onLongPressAt] 非 null 时生效。
  final void Function(Offset globalPosition)? onLongPressMove;

  /// 长按抬手回调（见 [onLongPressMove]）。
  final VoidCallback? onLongPressUp;

  /// 长按被系统打断（例如父级滚动抢走手势）时回调。
  ///
  /// ⚠️ **不能把它接到 [onLongPressUp] 上**。Flutter 的
  /// `LongPressGestureRecognizer` 在**长按没有成立**（普通快速点击等）时，
  /// pointer up 也会回调 `onLongPressCancel` —— 如果照抄成 `onLongPressUp`，
  /// 那么轮盘打开后**每一次点击都会触发一次 release**，从而按残留的高亮项
  /// 执行动作（2026-12-09 真机事故："手指离开了，点空白还是有选择操作"）。
  ///
  /// 正确接线：`up → session.release()`、`cancel → session.cancel()`，
  /// 且调用方要用"本次长按是否真的开始过"把快速点击的 cancel 过滤掉。
  final VoidCallback? onLongPressCancel;

  final bool busy;
  final bool active;

  /// 041：需要自带动效的图标（目前只有「收藏」用）。给了它就不再渲染 [icon]；
  /// 尺寸需由调用方自己保证与 24dp 图标对齐（见 [OnlineComicFavoriteIcon]）。
  final Widget? iconWidget;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 无圆框：active（如已收藏）用更实的主题色，非 active 用略淡的 onSurface。
    final color = active ? cs.primary : cs.onSurface.withValues(alpha: 0.7);
    // 两者只生效一个：要坐标时把 InkWell 自己的长按让出去（置空），改由外层
    // GestureDetector 接管 —— 否则同一次长按会被两个识别器各触发一次。
    final needPosition = onLongPressAt != null;
    final longPress = busy || needPosition ? null : onLongPress;
    final longPressAt = busy ? null : onLongPressAt;
    final content = InkWell(
      onTap: busy ? null : onTap,
      onLongPress: longPress,
      borderRadius: BorderRadius.circular(40),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            busy
                ? const SizedBox(
                    key: ValueKey('online-comic-favorite-progress'),
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : (iconWidget ?? Icon(
                    icon,
                    size: 24,
                    color: color,
                  )),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context)
                  .textTheme
                  .labelSmall
                  ?.copyWith(color: color),
            ),
          ],
        ),
      ),
    );
    if (longPressAt == null) return content;
    // 只加"长按"系列识别器，不新增 Tap 识别器：点击仍由内层 InkWell.onTap 处理，
    // 快速点击不会走到这里（长按需要按住 500ms 才赢下手势竞争）。
    //
    // move/up 必须在这里转发：识别器赢下手势后，后续指针事件只到这里，
    // Overlay 里的 Listener 收不到（轮盘滑动失效的根因）。
    return GestureDetector(
      onLongPressStart: (details) => longPressAt(details.globalPosition),
      onLongPressMoveUpdate: (details) =>
          onLongPressMove?.call(details.globalPosition),
      onLongPressUp: onLongPressUp,
      onLongPressCancel: onLongPressCancel,
      child: content,
    );
  }
}

/// 041 · 详情页「收藏」图标：与通用轻提示共用同一套 D 方案
/// （[FavoriteFillGlyph] + [favoriteFillMotion]）与同一个 [favoriteFillColor]。
///
/// 只在 `favorited` 真正翻转的那一帧播放：`false→true` 播完整 D 方案，
/// `true→false` 只淡出。首次挂载（含详情页返回后重建）直接呈现终态、不重播
/// ——与轻提示 `_FeedbackCapsuleState.initState` 的约定一致。
class OnlineComicFavoriteIcon extends StatefulWidget {
  const OnlineComicFavoriteIcon({
    super.key,
    required this.favorited,
    this.size = 24,
  });

  final bool favorited;
  final double size;

  @override
  State<OnlineComicFavoriteIcon> createState() =>
      _OnlineComicFavoriteIconState();
}

class _OnlineComicFavoriteIconState extends State<OnlineComicFavoriteIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _motion = AnimationController(
    vsync: this,
    // 043：与轻提示共用同一时长（160ms 在真机上偏快，调到 200ms）。
    duration: favoriteFillDuration,
    value: 1,
  );
  bool _reduceMotion = false;

  @override
  void didUpdateWidget(covariant OnlineComicFavoriteIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.favorited == widget.favorited) return;
    if (_reduceMotion) {
      _motion.value = 1;
    } else {
      _motion.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 在 build 里读取并缓存，避免在 didUpdateWidget 里注册 MediaQuery 依赖。
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final color = widget.favorited
        ? favoriteFillColor
        : cs.onSurface.withValues(alpha: 0.7);
    return AnimatedBuilder(
      animation: _motion,
      builder: (context, _) {
        final t = _motion.value;
        // 与轻提示的三条分支同构：加收藏走 D 方案，取消收藏只淡出。
        final motion = widget.favorited
            ? favoriteFillMotion(t)
            : (fill: 1 - t, iconScale: 1.0, ring: -1.0);
        return FavoriteFillGlyph(
          motion: motion,
          emptyIcon: Icons.bookmark_border,
          filledIcon: Icons.bookmark,
          size: widget.size,
          color: color,
        );
      },
    );
  }
}

/// 详情页主操作大胶囊按钮（下载 / 阅读）。
///
/// [filled] 为 true 时用 FilledButton（阅读），false 用 tonal（下载）。
class OnlineComicPillButton extends StatelessWidget {
  const OnlineComicPillButton({
    super.key,
    required this.label,
    required this.onTap,
    this.onLongPress,
    this.busy = false,
    this.filled = false,
  });

  final String label;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool busy;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final child = busy
        ? const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : Text(label);
    final style = ButtonStyle(
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(vertical: 14),
      ),
      shape: WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      ),
    );
    return filled
        ? FilledButton(
            onPressed: busy || onTap == null ? null : onTap,
            onLongPress: busy ? null : onLongPress,
            style: style,
            child: child,
          )
        : FilledButton.tonal(
            onPressed: busy || onTap == null ? null : onTap,
            onLongPress: busy ? null : onLongPress,
            style: style,
            child: child,
          );
  }
}

class OnlineComicInfoChip extends StatelessWidget {
  const OnlineComicInfoChip({
    super.key,
    required this.label,
    required this.color,
    required this.textColor,
  });

  final String label;
  final Color color;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        label,
        style:
            Theme.of(context).textTheme.labelSmall?.copyWith(color: textColor),
      ),
    );
  }
}

// ============================================================
// 标签分组区（分类标题 chip + 标签 chip；点击/长按）
// ============================================================

/// 标签分组区。每个分类一行：分类名 chip（不可点）+ 该类标签 chip（可点）。
///
/// - 点击标签：触发 [onTagTap]（子类通常跳搜索）。
/// - 长按标签：直接复制当前显示值；搜索复用 [onTagTap]。
class OnlineComicTagsSection extends StatelessWidget {
  const OnlineComicTagsSection({
    super.key,
    required this.tags,
    required this.onTagTap,
    this.enableTagTranslation = false,
    this.sourceKey = '',
  });

  /// 分组标签：key = 分类名，value = 该类标签列表。
  final Map<String, List<String>> tags;

  /// 标签点击/搜索回调 (tag, category)。
  final void Function(String tag, String category) onTagTap;

  /// 是否启用标签中文翻译（eh/nh 开启，jm/picacg 保持 false）。
  final bool enableTagTranslation;
  final String sourceKey;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final entries =
        tags.entries.where((e) => e.value.isNotEmpty).toList(growable: false);
    if (entries.isEmpty) return const SizedBox.shrink();
    // 分类标题柔和配色（按分类索引轮换，对齐上游多彩观感）。
    final palette = <Color>[
      cs.primaryContainer,
      cs.tertiaryContainer,
      cs.secondaryContainer,
      cs.errorContainer,
      cs.primaryContainer,
    ];
    final onPalette = <Color>[
      cs.onPrimaryContainer,
      cs.onTertiaryContainer,
      cs.onSecondaryContainer,
      cs.onErrorContainer,
      cs.onPrimaryContainer,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (i, e) in entries.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                OnlineComicInfoChip(
                  label: enableTagTranslation
                      ? tagTranslateCategory(e.key)
                      : e.key,
                  color: palette[i % palette.length],
                  textColor: onPalette[i % onPalette.length],
                ),
                for (final v in e.value)
                  if (sourceKey.isNotEmpty &&
                      !{'ID', 'Pages', '页数', '时间', 'Time', '年份', '状态'}
                          .contains(e.key))
                    TagAction(
                        data: TagActionData.forSource(
                            sourceKey,
                            v,
                            e.key,
                            enableTagTranslation
                                ? tagTranslateWithNs(v, e.key)
                                : v),
                        onTap: () => onTagTap(v, e.key),
                        child: OnlineComicInfoChip(
                            label: enableTagTranslation
                                ? tagTranslateWithNs(v, e.key)
                                : v,
                            color: cs.primary.withValues(alpha: .10),
                            textColor: cs.primary))
                  else
                    InfoValueAction(
                      data: InfoValueData(
                        displayText: enableTagTranslation
                            ? tagTranslateWithNs(v, e.key)
                            : v,
                      ),
                      onSearch: () => onTagTap(v, e.key),
                      child: OnlineComicInfoChip(
                        label: enableTagTranslation
                            ? tagTranslateWithNs(v, e.key)
                            : v,
                        color: cs.primary.withValues(alpha: 0.10),
                        textColor: cs.primary,
                      ),
                    ),
              ],
            ),
          ),
      ],
    );
  }
}

// ============================================================
// 章节列表（>20 默认折叠）
// ============================================================

/// 章节列表。超过 [defaultCollapseCount] 条时默认折叠，底部显示「显示全部 (N)」。
///
/// 两个可选参数让「同一份平铺列表」能表达分组信息，而不必重排章节：
/// - [groupLabels]：章节结构词（如「单话 / 单行本 / 番外篇」），显示在标题下；
/// - [visibleIndexes]：只展示这些 1-based 序号（分组视图里也可能在组内再分组）。
/// 两者都只影响**展示**：回调拿到的 `ep` 始终是 `episodes` 里的 1-based 序号，
/// 阅读器的 `loadEpNetwork(ep)` 因此不受展示层影响。
class OnlineComicEpisodesList extends StatefulWidget {
  const OnlineComicEpisodesList({
    super.key,
    required this.episodes,
    required this.onEpisodeTap,
    this.onEpisodeLongPress,
    this.collapsible = true,
    this.defaultCollapseCount = 20,
    this.subtitle,
    this.groupLabels,
    this.visibleIndexes,
  });

  /// 章节显示名列表。
  final List<String> episodes;

  /// 章节点击：参数为 1-based 章节序号。
  final void Function(int index) onEpisodeTap;

  /// 章节长按（可选，JM 用来强制在线阅读）：参数为 1-based 序号。
  final void Function(int index)? onEpisodeLongPress;

  final bool collapsible;
  final int defaultCollapseCount;

  /// 章节标题下方的说明文案（可选）。
  final String? subtitle;

  /// 章节结构词（如分组名）。空 / null → 不渲染这一行。
  final List<String>? groupLabels;

  /// 只展示这些 1-based 序号；null → 展示 1..N 全部。
  ///
  /// 越界序号会被丢弃：调用方（数据层）与这里（UI 层）对章节数量的判断
  /// 若短暂不一致，宁可少显示一项，也不能让 `episodes[ep - 1]` 越界抛错。
  final List<int>? visibleIndexes;

  @override
  State<OnlineComicEpisodesList> createState() =>
      _OnlineComicEpisodesListState();
}

class _OnlineComicEpisodesListState extends State<OnlineComicEpisodesList> {
  bool _expanded = false;
  bool _reversed = false;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final total = widget.episodes.length;

    // 生成展示用的 1-based 序号序列（支持倒序）。
    //
    // 有 [OnlineComicEpisodesList.visibleIndexes] 时先按它取子集，**再**折叠与倒序：
    // 折叠阈值针对「用户实际能看到的章节数」，倒序也只在这个子集内翻转。若先折
    // 再筛，屏幕上会出现「显示全部 (N)」但展开后条数对不上。
    final base = widget.visibleIndexes == null
        ? List<int>.generate(total, (i) => i + 1)
        : [
            for (final ep in widget.visibleIndexes!)
              if (ep >= 1 && ep <= total) ep
          ];
    final visibleTotal = base.length;
    final collapsedVisible = widget.collapsible &&
        !_expanded &&
        visibleTotal > widget.defaultCollapseCount;
    final shownCount =
        collapsedVisible ? widget.defaultCollapseCount : visibleTotal;
    final order = _reversed
        ? base.reversed.take(shownCount).toList()
        : base.take(shownCount).toList();
    final collapsedNow = collapsedVisible;
    // 标题里的总数用可见条数：分组视图下「章节 (656)」而列表只有 20 条会被当成 bug。
    final titleCount = visibleTotal;
    final labels = widget.groupLabels;
    final hasLabels = labels != null && labels.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text('章节 ($titleCount)', style: textTheme.titleSmall),
            ),
            if (visibleTotal > 1)
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: _reversed ? '正序' : '倒序',
                icon: Icon(
                  _reversed ? Icons.arrow_downward : Icons.arrow_upward,
                  size: 20,
                ),
                onPressed: () => setState(() => _reversed = !_reversed),
              ),
          ],
        ),
        if (widget.subtitle != null)
          Text(
            widget.subtitle!,
            style: textTheme.bodySmall
                ?.copyWith(color: colorScheme.onSurfaceVariant),
          ),
        // 结构词行：分组名的**平铺**摘要。真正按组分开的完整版由
        // `JsEpisodeGroupsSection` 承担；这里只在基类的单列表里给出一个提示，
        // 让用户知道这些章节事实上分成了几类（而不是以为 src 只给了一坨平铺）。
        if (hasLabels)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final label in labels)
                  OnlineComicInfoChip(
                    label: label,
                    color: colorScheme.surfaceContainerHighest,
                    textColor: colorScheme.onSurfaceVariant,
                  ),
              ],
            ),
          ),
        const SizedBox(height: 8),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: EdgeInsets.zero,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
            childAspectRatio: 3.2,
          ),
          itemCount: order.length,
          itemBuilder: (context, i) {
            final ep = order[i];
            final name = ep - 1 < widget.episodes.length
                ? widget.episodes[ep - 1]
                : '第$ep章';
            return InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () => widget.onEpisodeTap(ep),
              onLongPress: widget.onEpisodeLongPress == null
                  ? null
                  : () => widget.onEpisodeLongPress!(ep),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                alignment: Alignment.centerLeft,
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodyMedium,
                ),
              ),
            );
          },
        ),
        if (collapsedNow)
          Center(
            child: TextButton(
              // 折叠提示与标题一样用可见条数，避免与展开后的实际数量对不上。
              onPressed: () => setState(() => _expanded = true),
              child: Text('显示全部 ($titleCount)'),
            ),
          ),
      ],
    );
  }
}

// ============================================================
// 相关推荐（3 列网格）
// ============================================================

/// 相关推荐网格（3 列）。
class OnlineComicRecommendationGrid extends StatelessWidget {
  const OnlineComicRecommendationGrid({
    super.key,
    required this.sourceKey,
    required this.comics,
    required this.onComicTap,
    this.headers,
  });

  final String sourceKey;
  final List<OnlineComicRecommendation> comics;
  final void Function(int index) onComicTap;
  final Map<String, String>? headers;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    if (comics.isEmpty) return const SizedBox.shrink();
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: EdgeInsets.zero,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
        childAspectRatio: 0.48,
      ),
      itemCount: comics.length,
      itemBuilder: (context, index) {
        final c = comics[index];
        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => onComicTap(index),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AspectRatio(
                aspectRatio: 0.72,
                child: OnlineComicCover(
                  url: c.cover,
                  headers: headers,
                  provider: onlineCoverProvider(url: c.cover,
                      headers: headers ?? const {},
                      identity: CoverIdentity.fromSource(sourceKey, c.id)),
                  width: double.infinity,
                  height: double.infinity,
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  c.title,
                  style: textTheme.labelSmall,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
