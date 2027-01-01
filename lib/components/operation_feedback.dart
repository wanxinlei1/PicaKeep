import 'dart:async';
import 'package:flutter/material.dart';

import 'favorite_fill_glyph.dart';

enum OperationFeedbackKind { favorite, localFavorite, download, tag, exit, hint }

enum OperationFeedbackStatus { waiting, success, existing, partial, failed }

/// Pure presentation ticket. It never submits, retries or reverses a transaction.
class OperationFeedbackTicket {
  OperationFeedbackTicket._(
      this._host, this.operationId, this.identityIsCurrent);
  final _FeedbackHost _host;
  final int operationId;
  final bool Function()? identityIsCurrent;
  bool _settled = false;
  bool get isCurrent =>
      !_host.disposed && _host.current && (identityIsCurrent?.call() ?? true);

  /// 仅更新等待中的文案（如「正在获取作品信息…（i/N）」的进度）；不结算、不改
  /// 状态、不排保留计时。已结算、宿主已销毁、当前路由已不活跃或
  /// `identityIsCurrent` 失效时忽略。
  ///
  /// 120 号计划 G4 S2 收尾：进度提示需要一个可反复更新且随时可撤下的提示通道，
  /// 而不能复用 SnackBar 的 `ScaffoldFeatureController`（`close()` 只认队首）。
  void update(String text) {
    if (_settled) return;
    if (!isCurrent) return;
    _host.update(operationId, text);
  }
  void finish(String text,
      {OperationFeedbackStatus status = OperationFeedbackStatus.success}) {
    if (_settled) return;
    _settled = true;
    if (!isCurrent) {
      _host.remove(operationId);
      return;
    }
    _host.finish(operationId, text, status);
  }

  void cancel() {
    if (!_settled) {
      _settled = true;
      _host.remove(operationId);
    }
  }
}

OperationFeedbackTicket beginOperationFeedback(
    BuildContext context, String waiting,
    {OperationFeedbackKind kind = OperationFeedbackKind.favorite,
    String? identity,
    bool Function()? identityIsCurrent,
    bool? favoriteTarget,
    bool rootOverlay = false}) {
  final route = ModalRoute.of(context);
  final key = _FeedbackHostKey(route, rootOverlay);
  final overlay = Overlay.of(context, rootOverlay: rootOverlay);
  final host = _hosts[key] ??= _FeedbackHost(context, overlay, route, key);
  final id = ++_nextOperation;
  final ticket = OperationFeedbackTicket._(host, id, identityIsCurrent);
  host.add(_FeedbackItem(id, waiting, kind, OperationFeedbackStatus.waiting,
      favoriteTarget: favoriteTarget));
  return ticket;
}

void showOperationFeedback(BuildContext context, String text,
    {OperationFeedbackKind kind = OperationFeedbackKind.favorite,
    OperationFeedbackStatus status = OperationFeedbackStatus.success,
    bool? favoriteTarget}) {
  if (!context.mounted) return;
  final ticket = beginOperationFeedback(context, text,
      kind: kind, favoriteTarget: favoriteTarget);
  ticket.finish(text, status: status);
}

final _hosts = <_FeedbackHostKey, _FeedbackHost>{};
int _nextOperation = 0;

class _FeedbackHostKey {
  const _FeedbackHostKey(this.route, this.rootOverlay);

  final ModalRoute<dynamic>? route;
  final bool rootOverlay;

  @override
  bool operator ==(Object other) =>
      other is _FeedbackHostKey &&
      identical(other.route, route) &&
      other.rootOverlay == rootOverlay;

  @override
  int get hashCode => Object.hash(identityHashCode(route), rootOverlay);
}

class _FeedbackItem {
  _FeedbackItem(this.id, this.text, this.kind, this.status,
      {this.favoriteTarget});
  final int id;
  String text;
  final OperationFeedbackKind kind;
  OperationFeedbackStatus status;

  /// 041：本次操作的目标收藏方向。`null` 表示不播图标填充动效（老路径）；
  /// `true` 表示"目标 = 已收藏"（播 D 方案），`false` 表示"目标 = 未收藏"（只淡出）。
  final bool? favoriteTarget;
  Timer? retention;

  /// Exiting entries still hold their visible slot until the exit plays out.
  bool exiting = false;
}

class _FeedbackHost {
  _FeedbackHost(this.context, this.overlay, this.route, this.key) {
    entry = OverlayEntry(builder: (context) => _FeedbackLifetime(host: this));
    overlay.insert(entry);
    lifecycle = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!current) dispose();
    });
  }
  final BuildContext context;
  final OverlayState overlay;
  final ModalRoute<dynamic>? route;
  final _FeedbackHostKey key;
  late final OverlayEntry entry;
  late final Timer lifecycle;
  final items = <_FeedbackItem>[];
  bool disposed = false;

  /// Mirrors `MediaQuery.disableAnimations`; refreshed on every build.
  bool _reducedMotion = false;
  bool get current => context.mounted && (route == null || route!.isCurrent);
  void add(_FeedbackItem item) {
    if (!disposed) {
      items.add(item);
      entry.markNeedsBuild();
    }
  }

  /// 等待中条目的文案原地更新（进度 i/N），不结算、不排保留计时。
  void update(int id, String text) {
    if (disposed) return;
    final matches = items.where((item) => item.id == id);
    if (matches.isEmpty) return;
    final item = matches.first;
    if (item.exiting || item.text == text) return;
    item.text = text;
    entry.markNeedsBuild();
  }

  void finish(int id, String text, OperationFeedbackStatus status) {
    final matches = items.where((item) => item.id == id);
    if (disposed || matches.isEmpty) return;
    final item = matches.first;
    final safeText = text.replaceAll(
        RegExp(
            r'(?:Bearer\s+[\w.\-]+|(?:Cookie|Authorization|password|token|csrf|apikey)\s*[:=]\s*[^\s;,]+)',
            caseSensitive: false),
        '[已隐藏凭据]');
    item.text =
        safeText.length > 180 ? '${safeText.substring(0, 177)}…' : safeText;
    item.status = status;
    _scheduleRetentions();
    entry.markNeedsBuild();
  }

  List<_FeedbackItem> get visibleItems {
    final media = MediaQuery.maybeOf(context);
    final slots = (media?.size.height ?? 800) < 420 ||
            (media?.textScaler.scale(14) ?? 14) > 21
        ? 1
        : 3;
    final errors = items.where((i) =>
        i.status == OperationFeedbackStatus.failed ||
        i.status == OperationFeedbackStatus.partial);
    return [...errors, ...items.where((i) => !errors.contains(i))]
        .take(slots)
        .toList();
  }

  void _scheduleRetentions() {
    final media = MediaQuery.maybeOf(context);
    final extended = media?.accessibleNavigation == true ||
        (media?.textScaler.scale(14) ?? 14) > 20;
    for (final item in visibleItems.where((i) =>
        i.status != OperationFeedbackStatus.waiting && i.retention == null)) {
      item.retention = Timer(
          Duration(
              seconds: extended
                  ? 6
                  : item.status == OperationFeedbackStatus.failed ||
                          item.status == OperationFeedbackStatus.partial
                      ? 4
                      : 2),
          () => remove(item.id));
    }
  }

  /// Marks the entry as exiting. It keeps its visible slot until the capsule's
  /// own exit animation reports completion and calls [finishExit] — driving the
  /// removal off the animation instead of a parallel timer keeps the two in
  /// lockstep under a fake test clock.
  void remove(int id) {
    if (disposed) return;
    final matches = items.where((item) => item.id == id);
    if (matches.isEmpty) return;
    final item = matches.first;
    item.retention?.cancel();
    item.retention = null;
    if (item.exiting) return;
    if (_reducedMotion) {
      finishExit(item);
      return;
    }
    item.exiting = true;
    entry.markNeedsBuild();
  }

  /// Called by the capsule once its exit transition has fully played, or
  /// straight away under reduced motion. Idempotent.
  void finishExit(_FeedbackItem item) {
    if (disposed || !items.contains(item)) return;
    item.retention?.cancel();
    items.remove(item);
    _scheduleRetentions();
    if (items.isEmpty) {
      dispose();
    } else {
      entry.markNeedsBuild();
    }
  }

  void dispose() {
    if (disposed) return;
    disposed = true;
    lifecycle.cancel();
    for (final item in items) {
      item.retention?.cancel();
    }
    items.clear();
    entry.remove();
    entry.dispose();
    if (_hosts[key] == this) _hosts.remove(key);
  }

  Widget _build(BuildContext context) {
    final media = MediaQuery.of(context);
    final cs = Theme.of(context).colorScheme;
    _reducedMotion = media.disableAnimations;
    // Accepted operations stay in the model; only their visible slots are bounded.
    final visible = visibleItems;
    return Positioned(
        left: 24,
        right: 24,
        bottom: mathBottom(media),
        child: IgnorePointer(
            child: SafeArea(
                top: false,
                child: Semantics(
                  liveRegion: true,
                  label: items.map((i) => i.text).join('；'),
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    for (final item in visible) _capsuleFor(item),
                    if (items.length > visible.length)
                      Text('另有 ${items.length - visible.length} 项操作',
                          style: TextStyle(color: cs.onSurface)),
                  ]),
                ))));
  }

  Widget _capsuleFor(_FeedbackItem item) {
    final glyph = _glyph(item);
    return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: _FeedbackCapsule(
            key: ValueKey(item.id),
            text: item.text,
            icon: glyph.empty,
            filledIcon: glyph.filled,
            waiting: item.status == OperationFeedbackStatus.waiting,
            favoriteTarget: item.favoriteTarget,
            // 042：两种收藏用各自的实心色，在线玫红 / 本地珊瑚橙。
            glyphFillColor: item.kind == OperationFeedbackKind.localFavorite
                ? localFavoriteFillColor
                : favoriteFillColor,
            failed: item.status == OperationFeedbackStatus.failed,
            reducedMotion: _reducedMotion,
            exiting: item.exiting,
            onExited: () => finishExit(item)));
  }

  double mathBottom(MediaQueryData media) =>
      media.viewInsets.bottom > 0 ? media.viewInsets.bottom + 12 : 92;

  /// 041：图标呈现。`filled == null` 的老路径与 041 之前逐字一致；
  /// 收藏语义返回"空心态 + 实心态"的图标对，交给 [FavoriteFillGlyph] 交叉淡入。
  ({IconData empty, IconData? filled}) _glyph(_FeedbackItem item) {
    if (item.status == OperationFeedbackStatus.waiting) {
      return (empty: Icons.more_horiz, filled: null);
    }
    if (item.status == OperationFeedbackStatus.failed) {
      return (empty: Icons.error_outline, filled: null);
    }
    if (item.status == OperationFeedbackStatus.partial) {
      return (empty: Icons.warning_amber_rounded, filled: null);
    }
    if (item.status == OperationFeedbackStatus.existing) {
      // 041：existing 对收藏有两种相反语义——「已收藏过」（静态实心书签）与
      // 「当前未收藏，无需取消」（必须留信息图标）。靠调用方显式声明的方向
      // 区分，不拿 status 猜；不声明的保持 041 之前的信息图标。
      // 实心态用 filled: null 的单图标，绕开填充动效（existing 不该播）。
      return item.kind == OperationFeedbackKind.favorite &&
              item.favoriteTarget == true
          ? (empty: Icons.bookmark, filled: null)
          : (empty: Icons.info_outline, filled: null);
    }
    return switch (item.kind) {
      OperationFeedbackKind.download => (
          empty: Icons.download_done,
          filled: null
        ),
      OperationFeedbackKind.localFavorite => (
          empty: Icons.folder_outlined,
          filled: Icons.folder
        ),
      OperationFeedbackKind.favorite => (
          empty: Icons.bookmark_border,
          filled: Icons.bookmark
        ),
      OperationFeedbackKind.tag => (empty: Icons.label_outline, filled: null),
      OperationFeedbackKind.hint => (empty: Icons.swap_vert, filled: null),
      OperationFeedbackKind.exit => (empty: Icons.exit_to_app, filled: null),
    };
  }
}

class _FeedbackLifetime extends StatefulWidget {
  const _FeedbackLifetime({required this.host});
  final _FeedbackHost host;
  @override
  State<_FeedbackLifetime> createState() => _FeedbackLifetimeState();
}

class _FeedbackLifetimeState extends State<_FeedbackLifetime> {
  @override
  void dispose() {
    widget.host.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.host._build(context);
}

/// One capsule. Owns its own animation controllers so that each entry's
/// entrance / completion / exit timeline is independent of the others.
///
/// The host never animates: it only flips `exiting` and removes the entry from
/// the model once the exit has played.
class _FeedbackCapsule extends StatefulWidget {
  const _FeedbackCapsule({
    required this.text,
    required this.icon,
    required this.filledIcon,
    required this.waiting,
    required this.favoriteTarget,
    required this.glyphFillColor,
    required this.failed,
    required this.reducedMotion,
    required this.exiting,
    required this.onExited,
    super.key,
  });

  final String text;

  /// 空心态图标（也是非收藏 kind 的唯一图标）。
  final IconData icon;

  /// 041：实心态图标；`null` 表示这条提示不参与收藏填充动效。
  final IconData? filledIcon;

  /// 120 号计划终审 should-3：是否仍处于等待态。等待态原地改文案（进度 i/N）
  /// 只换字、不重播完成脉冲；进入终态（成功 / 失败 / 部分成功等）仍照旧重播。
  final bool waiting;

  /// 041：收藏方向，决定动效分支（见 [FavoriteFillGlyph] 与 `_favoriteMotion`）。
  final bool? favoriteTarget;

  /// 042：实心态色。在线收藏玫红、本地收藏珊瑚橙。
  final Color glyphFillColor;

  final bool failed;
  final bool reducedMotion;
  final bool exiting;

  /// Fired once the exit has fully played (or immediately under reduced
  /// motion). The host uses this to drop the entry from its model.
  final VoidCallback onExited;

  @override
  State<_FeedbackCapsule> createState() => _FeedbackCapsuleState();
}

class _FeedbackCapsuleState extends State<_FeedbackCapsule>
    with TickerProviderStateMixin {
  late final _entrance = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
  );
  late final _completion = AnimationController(
    vsync: this,
    // 043：与详情页按钮共用同一时长，用户在真机反馈 160ms 太快。
    duration: favoriteFillDuration,
  );
  late final _exit = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
  );
  late final _entranceCurve = CurvedAnimation(
    parent: _entrance,
    curve: Curves.easeOutCubic,
  );
  late final _exitCurve = CurvedAnimation(
    parent: _exit,
    curve: Curves.easeInCubic,
  );
  late final _exitSize = ReverseAnimation(_exitCurve);

  @override
  void initState() {
    super.initState();
    // A capsule that mounts already settled (e.g. a rebuilt list) must not
    // replay the completion pulse.
    //
    // 042 例外：带收藏方向的条目在**一次性**路径（`showOperationFeedback` 同步
    // begin+finish）首次挂载时就已是终态，`didUpdateWidget` 永远不会触发。
    // 若不在首帧主动播一次，「点收藏」的轻提示就永远只是静态图标——生产上
    // 绝大多数收藏提示正是这条路。判据天然排除其它情形：等待态、failed、
    // partial、existing 静态实心都没有实心态（`filledIcon == null`）。
    if (!widget.reducedMotion &&
        widget.favoriteTarget != null &&
        widget.filledIcon != null) {
      _completion.value = 0;
      _completion.forward();
    } else {
      _completion.value = 1;
    }
    _exit.addStatusListener(_onExitStatus);
    if (widget.reducedMotion) {
      _entrance.value = 1;
    } else {
      _entrance.forward();
    }
    _syncExit();
  }

  /// Removal is driven off the animation itself, never a parallel timer, so
  /// the entry cannot be dropped before its exit has finished playing.
  void _onExitStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) widget.onExited();
  }

  void _syncExit() {
    if (widget.reducedMotion) {
      // No transition runs, so the removal has to be reported directly.
      if (widget.exiting && _exit.value != 1) {
        _exit.value = 1;
        widget.onExited();
      }
    } else if (widget.exiting) {
      if (_exit.status != AnimationStatus.completed &&
          _exit.status != AnimationStatus.forward) {
        _exit.forward();
      }
    } else if (_exit.value != 0) {
      _exit.value = 0;
    }
  }

  @override
  void didUpdateWidget(covariant _FeedbackCapsule oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.reducedMotion) {
      _entrance.value = 1;
      _completion.value = 1;
    } else if (!(oldWidget.waiting && widget.waiting) &&
        (oldWidget.text != widget.text ||
            oldWidget.icon != widget.icon ||
            oldWidget.filledIcon != widget.filledIcon ||
            oldWidget.favoriteTarget != widget.favoriteTarget ||
            oldWidget.failed != widget.failed)) {
      // 041：「同文案但收藏方向变了」也必须重播，否则取消收藏只是图标硬切。
      // 120 号计划终审 should-3：等待态原地改文案（进度 i/N）只换字、不播
      // 160ms 完成脉冲；waiting → 终态仍按上面的字段变化照旧重播。
      _completion.forward(from: 0);
    }
    _syncExit();
  }

  @override
  void dispose() {
    _exit.removeStatusListener(_onExitStatus);
    _entranceCurve.dispose();
    _exitCurve.dispose();
    _entrance.dispose();
    _completion.dispose();
    _exit.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    // 039:配色跟随模式而不是反色。`inverseSurface` 是"与 surface 相反"的语义，
    // 浅色主题下反而给深灰胶囊（实测 #2E3135），深色主题下反而给近白胶囊
    // （#E1E2E8）——这正是"想要白色却是深色"的来源。改用 pixiv 轻提示
    // （pixiv_bookmark_queue.dart:145-147）同一口径：
    // 浅色 surfaceContainerLowest（纯白）/ 深色 surfaceContainerHigh（深灰）。
    final dark = cs.brightness == Brightness.dark;
    final bg = widget.failed
        ? cs.errorContainer
        : dark
            ? cs.surfaceContainerHigh
            : cs.surfaceContainerLowest;
    final fg = widget.failed ? cs.onErrorContainer : cs.onSurface;
    // Nesting order mirrors the Pixiv queue: horizontal size collapse -> exit
    // fade -> exit slide -> entrance fade -> entrance slide -> completion pulse.
    return AnimatedBuilder(
      animation: Listenable.merge([_entrance, _completion, _exit]),
      // 045 第八轮：不能用 `SizeTransition`——它内部包了一层 `ClipRect`，
      // 会把胶囊外溢出的阴影（以及 1.05 的完成脉冲）按矩形裁掉，
      // 这才是"阴影露出方角"的真正原因，与 blur / Impeller 无关。
      // `Align(widthFactor:)` 做同样的水平收缩但不裁剪。
      builder: (context, _) => Align(
        key: const ValueKey('operation-feedback-exit-size'),
        alignment: AlignmentDirectional.centerStart,
        widthFactor: _exitSize.value.clamp(0.0, 1.0),
        heightFactor: 1,
        child: FadeTransition(
          key: const ValueKey('operation-feedback-exit-opacity'),
          opacity: _exitSize,
          child: Transform.translate(
            key: const ValueKey('operation-feedback-exit-translation'),
            offset: Offset(-24 * _exitCurve.value, 0),
            child: FadeTransition(
              key: const ValueKey('operation-feedback-entrance-opacity'),
              opacity: _entranceCurve,
              child: Transform.translate(
                key: const ValueKey('operation-feedback-entrance-translation'),
                offset: Offset(12 * (1 - _entranceCurve.value), 0),
                child: Transform.scale(
                  key: const ValueKey('operation-feedback-completion-scale'),
                  scale: widget.reducedMotion ? 1.0 : _completionScale,
                  // 045 第八轮：阴影与 Pixiv 轻提示同参（pixiv_bookmark_queue.dart:156-161）。
                  // 前几轮"方角"并非 blur/Impeller 问题，而是外层 SizeTransition 的
                  // ClipRect 把溢出胶囊的阴影按矩形裁掉了；去掉裁剪后正常 blur 即可。
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      shadows: [
                        BoxShadow(
                          color:
                              Colors.black.withValues(alpha: dark ? .18 : .10),
                          blurRadius: 18,
                          offset: const Offset(0, 6),
                        ),
                      ],
                      shape: const StadiumBorder(),
                    ),
                    child: Material(
                      // 边框仍由 shape 的 side 画（`_ShapeBorderPaint`），
                      // elevation 归零后不再产生 drawShadow。
                      // surfaceTintColor 保留：防止主题带 tint 时把纯白压灰。
                      surfaceTintColor: Colors.transparent,
                      color: bg,
                      shape: StadiumBorder(
                          side: BorderSide(color: cs.outlineVariant)),
                      elevation: 0,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 18, vertical: 12),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _glyphLayer(fg),
                            const SizedBox(width: 10),
                            Flexible(
                                child: Text(widget.text,
                                    style: TextStyle(color: fg))),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 041：有图标对时走 [FavoriteFillGlyph]（收藏填充动效），
  /// 其余 kind 仍是单个 `Icon`——老路径的尺寸、颜色、位置与 041 之前一致。
  Widget _glyphLayer(Color fg) {
    final filled = widget.filledIcon;
    if (filled == null) {
      return Icon(widget.icon, size: 20, color: fg);
    }
    final progress = widget.reducedMotion ? 1.0 : _completion.value;
    return FavoriteFillGlyph(
      motion: _favoriteMotion(progress),
      emptyIcon: widget.icon,
      filledIcon: filled,
      size: 20,
      color: fg,
      fillColor: widget.glyphFillColor,
    );
  }

  /// 041 · 收藏填充动效的三条分支（D 方案见 `favoriteFillMotion`）：
  /// - `true`：收缩 → 过冲 → 回落 + 圆环；
  /// - `false`：只淡出（取消收藏不该有庆祝感）；
  /// - `null`：不播，直接给"空心态"（`existing` 的空心态本身就是实心书签）。
  ({double fill, double iconScale, double ring}) _favoriteMotion(double t) {
    final target = widget.favoriteTarget;
    if (target == null) {
      return (fill: 0, iconScale: 1, ring: -1);
    }
    if (target == false) {
      return (fill: 1 - t, iconScale: 1, ring: -1);
    }
    return favoriteFillMotion(t);
  }

  /// 041：收藏路径的胶囊峰值降到 1.05，避免与图标动作叠加过重；
  /// 老路径仍是 012 定的 1.1。
  double get _completionScale {
    final peak = widget.favoriteTarget != null ? .05 : .1;
    return 1 + peak * (1 - (2 * _completion.value - 1).abs());
  }
}
