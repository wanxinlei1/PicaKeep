// 长按交互轮盘（radial action menu）——独立组件，不依赖项目业务层。
//
// 问题：详情页「收藏」按钮的长按只有「取消网络收藏」一个动作，老版本
//   「长按 = 收藏到默认夹」的快捷入口因此丢失；群友希望能自选快捷动作，
//   作者的方向是「长按多选的交互轮盘」。
// 方案：长按在触点处弹出环形快捷轮盘，按住继续滑动即可高亮某项，松手触发；
//   长按后没滑动就抬手则轮盘留在原地，转为"点击某项"，两种手感都支持。
//   组件只负责展示与回传 [RadialActionId]，业务动作由调用方决定
//   （demo 用假数据，集成时替换详情页现有的长按确认框）。
// 验收：长按收藏按钮 → 轮盘在手指附近弹出；滑向某项松手 → 回传对应 id；
//   滑回中心 / 点空白 / 系统返回 → 关闭且不回传；亮暗色全部取自 theme。
//
// 两个入口：
//   * [RadialActionMenuHost]：把任意 child 包一层长按，最省事；
//   * [startRadialActionMenu]：按钮自己已接管 `onLongPress*` 时用低层会话，
//     由调用方把指针移动/抬手喂给 [RadialActionMenuSession]。
//
// **为什么用 OverlayEntry 而不是 push 一个透明路由**：
//   Flutter 的 Navigator 在路由入栈时会 `_cancelActivePointers()`（见
//   widgets/navigator.dart），把长按中的指针直接 cancel 掉。结果就是"弹出轮盘
//   后手指继续滑动"永远收不到 move/up，滑动选择失效。OverlayEntry 不进
//   Navigator 历史，指针事件照常走 PointerRouter，所以滑动高亮可用；
//   系统返回键则通过宿主的 ModalRoute.registerPopEntry 拦截（见
//   [_RadialPopEntry]），不需要单独的路由层级。
//
// 设计约束：
//   * 不写裸 TextStyle（会丢 fontFamily 导致中文豆腐块），一律从
//     `Theme.of(context).textTheme` 派生；
//   * 颜色只取 ColorScheme，不新造品牌色，亮暗色自动适配；
//   * 图标尺寸 / 半径 / 时长都是构造参数，便于作者现场微调。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 轮盘操作项的唯一标识。组件不解释其含义，选中后原样回传。
typedef RadialActionId = String;

/// 轮盘里的一个操作项。
@immutable
class RadialAction {
  const RadialAction({
    required this.id,
    required this.label,
    required this.icon,
    this.emphasized = false,
    this.danger = false,
    this.enabled = true,
  });

  /// 回调时原样带回的标识（如 `favorite-default`）。
  final RadialActionId id;

  /// 短标签（圆环图标下方一行，建议 ≤ 6 字）。
  final String label;

  final IconData icon;

  /// 主推荐项：用主题色描边/高亮（demo 里给「收藏到默认夹」）。
  final bool emphasized;

  /// 破坏性操作：用 error 色（如「取消网络收藏」）。
  final bool danger;

  /// 置灰但保留环形位置，不接受点击/滑选。
  final bool enabled;
}

/// 一次轮盘弹出会话。
///
/// 由 [startRadialActionMenu] 创建。调用方（长按宿主）通过它驱动
/// 「滑动高亮 → 松手提交」：移动时 [updatePointer]，抬手时 [release]，
/// 手势被系统打断时 [cancel]。轮盘完全关闭后 [completed] 给出选中 id
/// （取消为 null）。
class RadialActionMenuSession {
  RadialActionMenuSession._(this.openPosition);

  /// 长按落点（全局坐标）。轮盘以它为锚点，靠近屏幕边缘时整环平移进屏内。
  final Offset openPosition;

  final Completer<RadialActionId?> _completed = Completer<RadialActionId?>();

  /// 当前指针位置（全局坐标）；轮盘内部据它算高亮项。
  /// 打开时不写入长按落点——避免"按住不动直接松手"误选离触点最近的项。
  final ValueNotifier<Offset?> _pointer = ValueNotifier<Offset?>(null);

  bool _closed = false;
  bool _releasePending = false;
  bool _dismissPending = false;
  VoidCallback? _releaseHandler;
  VoidCallback? _dismissHandler;

  Future<RadialActionId?> get completed => _completed.future;

  bool get isClosed => _closed;

  /// 指针移动：更新高亮。传 null 表示"指针离开可选中区"。
  void updatePointer(Offset? globalPosition) {
    if (_closed) return;
    _pointer.value = globalPosition;
  }

  /// 指针抬起：有高亮项则选中；没有高亮且本次长按没滑动过则保持打开、转为
  /// 点击选择；滑回中心后抬手则关闭（取消）。
  void release() {
    if (_closed) return;
    final handler = _releaseHandler;
    if (handler == null) {
      // 界面刚插入、还没挂载时抬手：等界面就绪后再执行。
      _releasePending = true;
      return;
    }
    handler();
  }

  /// 外部取消（例如长按手势被系统打断、宿主 dispose、系统返回键）。
  void cancel() {
    if (_closed) return;
    final handler = _dismissHandler;
    if (handler == null) {
      _dismissPending = true;
      return;
    }
    handler();
  }

  void _attach({
    required VoidCallback onRelease,
    required VoidCallback onDismiss,
  }) {
    _releaseHandler = onRelease;
    _dismissHandler = onDismiss;
    if (_releasePending) {
      _releasePending = false;
      // 挂载期间（initState）直接调会撞上 build，推迟到本帧结束。
      WidgetsBinding.instance.addPostFrameCallback((_) => onRelease());
      return;
    }
    if (_dismissPending) {
      _dismissPending = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => onDismiss());
    }
  }

  void _finish(RadialActionId? value) {
    if (_closed) return;
    _closed = true;
    _releaseHandler = null;
    _dismissHandler = null;
    if (!_completed.isCompleted) _completed.complete(value);
  }
}

/// 直接在 [globalPosition]（全局坐标，通常是长按落点）弹出轮盘。
///
/// 返回选中项 id；点空白 / 滑回中心松手 / 系统返回时返回 null。
///
/// ⚠️ **它只是个"壳"，不驱动指针**。轮盘的全部交互都依赖会话的指针状态：
/// 「按住滑动切高亮」要 `session.updatePointer(position)`、「抬手提交」要
/// `session.release()`、「手势被打断」要 `session.cancel()`。这些**必须由
/// 调用方的长按手势自己转发**（`onLongPressMoveUpdate` / `onLongPressUp` /
/// `onLongPressCancel`）—— 长按识别器赢下手势竞技场后，后续 move/up 只发给
/// 它，Overlay 里再挂 `Listener` 也收不到（这一点踩过坑，见 `startRadialActionMenu`
/// 里 OverlayEntry 处的注释）。
///
/// 因此**需要滑动选择的场景请直接用 [startRadialActionMenu]**，然后用返回的
/// 会话自己驱动；只想要"弹出 + 点击选择"时才用这个便捷函数。
Future<RadialActionId?> showRadialActionMenu({
  required BuildContext context,
  required Offset globalPosition,
  required List<RadialAction> actions,
  double radius = 96,
  double itemSize = 56,
  Duration enterDuration = const Duration(milliseconds: 280),
  Duration exitDuration = const Duration(milliseconds: 160),
  bool blurBackground = true,
  bool hapticFeedback = true,
  bool showItemLabels = false,
  double centerSize = 68,
}) {
  return startRadialActionMenu(
    context: context,
    globalPosition: globalPosition,
    actions: actions,
    radius: radius,
    itemSize: itemSize,
    enterDuration: enterDuration,
    exitDuration: exitDuration,
    blurBackground: blurBackground,
    hapticFeedback: hapticFeedback,
    showItemLabels: showItemLabels,
    centerSize: centerSize,
  ).completed;
}

/// 弹出轮盘并返回会话（供宿主联动指针）。
RadialActionMenuSession startRadialActionMenu({
  required BuildContext context,
  required Offset globalPosition,
  required List<RadialAction> actions,
  double radius = 96,
  double itemSize = 56,
  Duration enterDuration = const Duration(milliseconds: 280),
  Duration exitDuration = const Duration(milliseconds: 160),
  bool blurBackground = true,
  bool hapticFeedback = true,
  bool showItemLabels = false,
  double centerSize = 68,
}) {
  assert(actions.isNotEmpty, '轮盘至少需要一个操作项');
  final overlay = Overlay.of(context, rootOverlay: true);
  // 用宿主页面的 ModalRoute 拦截系统返回键；不在页面里（拿不到 route）时
  // 退化为"不拦返回键"，其余交互不受影响。
  final hostRoute = ModalRoute.of(context);
  final session = RadialActionMenuSession._(globalPosition);

  var removed = false;
  late final OverlayEntry entry;
  _RadialPopEntry? popEntry;

  void removeEntry() {
    if (removed) return;
    removed = true;
    final pop = popEntry;
    if (pop != null) {
      hostRoute?.unregisterPopEntry(pop);
      pop.dispose();
    }
    if (entry.mounted) entry.remove();
  }

  void finish(RadialActionId? value) {
    removeEntry();
    session._finish(value);
  }

  // 轮盘的指针驱动**全部由调用方转发**（`onLongPressMoveUpdate` →
  // `session.updatePointer`、`onLongPressUp` → `session.release()`），
  // 这里**不能**再挂一层全屏 `Listener` 去旁路监听指针。
  //
  // 曾经的失败尝试（已删除，留作教训）：这里用 `Listener(translucent)` 包住
  // OverlayEntry，指望"调用方不转发也能滑动"。它有两个致命问题：
  // 1. 长按识别器赢下手势竞技场后，后续 move/up **不会**再 hit-test 到这里，
  //    所以对"按住滑动"根本无效（当初就是为此改成调用方转发的）；
  // 2. 进入"点选一项"阶段后，用户**新的一次点击**却能命中这一层，于是
  //    `onPointerUp` 抢在选项 InkWell / 遮罩 onTap 之前调了 `release()` ——
  //    表现就是"点选项没反应"和"点空白却执行了上一轮的高亮项"
  //    （2026-12-09 真机事故的最终根因）。
  entry = OverlayEntry(
    builder: (overlayContext) => _RadialActionMenuScreen(
      session: session,
      actions: List<RadialAction>.unmodifiable(actions),
      radius: radius,
      itemSize: itemSize,
      enterDuration: enterDuration,
      exitDuration: exitDuration,
      blurBackground: blurBackground,
      hapticFeedback: hapticFeedback,
      showItemLabels: showItemLabels,
      centerSize: centerSize,
      onClosed: finish,
    ),
  );

  if (hostRoute != null) {
    final pop = _RadialPopEntry(
      // 系统返回：只关轮盘，不退出页面。
      onPopAttempted: session.cancel,
      // 页面真的被 pop 了（业务代码主动 pop、或路由被替换）：直接收起。
      onRoutePopped: () => finish(null),
    );
    popEntry = pop;
    hostRoute.registerPopEntry(pop);
  }

  overlay.insert(entry);
  return session;
}

/// 借用宿主 [ModalRoute] 的 PopEntry：轮盘打开期间让页面"不可被返回键 pop"，
/// 返回键改为关闭轮盘。
///
/// 这样既不需要额外路由（避免指针被 Navigator cancel），又保住返回键取消。
class _RadialPopEntry extends PopEntry<Object?> {
  _RadialPopEntry({
    required this.onPopAttempted,
    required this.onRoutePopped,
  });

  final VoidCallback onPopAttempted;
  final VoidCallback onRoutePopped;

  final ValueNotifier<bool> _canPop = ValueNotifier<bool>(false);

  @override
  ValueListenable<bool> get canPopNotifier => _canPop;

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (didPop) {
      onRoutePopped();
    } else {
      onPopAttempted();
    }
  }

  void dispose() {
    _canPop.dispose();
  }
}

/// 长按宿主：把 [child] 包一层可调时长的长按，按住后在触点弹出轮盘。
///
/// 示例：
/// ```dart
/// RadialActionMenuHost(
///   actions: const [
///     RadialAction(
///       id: 'favorite-default',
///       label: '默认收藏夹',
///       icon: Icons.bookmark_add,
///       emphasized: true,
///     ),
///   ],
///   onSelected: (id) => handleFavoriteShortcut(id),
///   child: const Icon(Icons.bookmark_border),
/// )
/// ```
///
/// 若目标按钮自己已接管 `onLongPress*`（集成时详情页正是这种情况），改用
/// [startRadialActionMenu]：`onLongPressStart` 里打开会话，
/// `onLongPressMoveUpdate` 喂指针，`onLongPressUp` 调 `release()`。
class RadialActionMenuHost extends StatefulWidget {
  const RadialActionMenuHost({
    super.key,
    required this.actions,
    required this.child,
    this.onSelected,
    this.onDismissed,
    this.enabled = true,
    this.longPressDelay = const Duration(milliseconds: 380),
    this.radius = 96,
    this.itemSize = 56,
    this.enterDuration = const Duration(milliseconds: 280),
    this.exitDuration = const Duration(milliseconds: 160),
    this.blurBackground = true,
    this.hapticFeedback = true,
    this.showItemLabels = false,
    this.centerSize = 68,
  });

  final List<RadialAction> actions;
  final Widget child;

  /// 选中某项时回调。
  final ValueChanged<RadialActionId>? onSelected;

  /// 打开后没选（点空白 / 滑回中心 / 返回键）时回调。
  final VoidCallback? onDismissed;

  /// false 时不挂长按手势（child 行为保持原样）。
  final bool enabled;

  /// 触发长按时长。默认 380ms，比系统长按（500ms）快一点，更贴近"快捷方式"。
  final Duration longPressDelay;

  /// 环半径（中心到图标中心的距离，逻辑像素）。
  final double radius;

  /// 圆环图标按钮直径。
  final double itemSize;

  final Duration enterDuration;
  final Duration exitDuration;

  /// 是否在轮盘后面加背景模糊（低端机可关掉）。
  final bool blurBackground;

  /// 高亮切换 / 触发时的触感反馈（桌面无副作用）。
  final bool hapticFeedback;

  /// 是否在圆环图标下方显示各项标签（默认 false：文字只在中心盘显示）。
  final bool showItemLabels;

  /// 中心圆盘直径。当前高亮项的标题显示在这里，比图标按钮稍大更好读。
  final double centerSize;

  @override
  State<RadialActionMenuHost> createState() => _RadialActionMenuHostState();
}

class _RadialActionMenuHostState extends State<RadialActionMenuHost> {
  RadialActionMenuSession? _session;

  @override
  void dispose() {
    _session?.cancel();
    super.dispose();
  }

  void _open(LongPressStartDetails details) {
    if (!widget.enabled) return;
    final existing = _session;
    if (existing != null && !existing.isClosed) return;
    if (widget.hapticFeedback) {
      unawaited(HapticFeedback.mediumImpact());
    }
    final session = startRadialActionMenu(
      context: context,
      globalPosition: details.globalPosition,
      actions: widget.actions,
      radius: widget.radius,
      itemSize: widget.itemSize,
      enterDuration: widget.enterDuration,
      exitDuration: widget.exitDuration,
      blurBackground: widget.blurBackground,
      hapticFeedback: widget.hapticFeedback,
      showItemLabels: widget.showItemLabels,
      centerSize: widget.centerSize,
    );
    _session = session;
    unawaited(session.completed.then<void>((id) {
      if (identical(_session, session)) _session = null;
      if (!mounted) return;
      if (id == null) {
        widget.onDismissed?.call();
      } else {
        widget.onSelected?.call(id);
      }
    }));
  }

  void _move(LongPressMoveUpdateDetails details) {
    _session?.updatePointer(details.globalPosition);
  }

  void _up() {
    _session?.release();
  }

  void _cancel() {
    _session?.cancel();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    // 用 RawGestureDetector 而不是 GestureDetector：只有它能自定义长按时长。
    return RawGestureDetector(
      gestures: <Type, GestureRecognizerFactory>{
        LongPressGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
          () => LongPressGestureRecognizer(duration: widget.longPressDelay),
          (recognizer) {
            recognizer
              ..onLongPressStart = _open
              ..onLongPressMoveUpdate = _move
              ..onLongPressUp = _up
              ..onLongPressCancel = _cancel;
          },
        ),
      },
      child: widget.child,
    );
  }
}

class _RadialActionMenuScreen extends StatefulWidget {
  const _RadialActionMenuScreen({
    required this.session,
    required this.actions,
    required this.radius,
    required this.itemSize,
    required this.enterDuration,
    required this.exitDuration,
    required this.blurBackground,
    required this.hapticFeedback,
    required this.showItemLabels,
    required this.centerSize,
    required this.onClosed,
  });

  final RadialActionMenuSession session;
  final List<RadialAction> actions;
  final double radius;
  final double itemSize;
  final Duration enterDuration;
  final Duration exitDuration;
  final bool blurBackground;
  final bool hapticFeedback;
  final bool showItemLabels;
  final double centerSize;

  /// 退出动画播完后由页面回调；调用方负责移除 OverlayEntry 并完成会话。
  final ValueChanged<RadialActionId?> onClosed;

  @override
  State<_RadialActionMenuScreen> createState() =>
      _RadialActionMenuScreenState();
}

class _RadialActionMenuScreenState extends State<_RadialActionMenuScreen>
    with TickerProviderStateMixin {
  late final AnimationController _enter = AnimationController(
    vsync: this,
    duration: widget.enterDuration,
  );
  late final AnimationController _exit = AnimationController(
    vsync: this,
    duration: widget.exitDuration,
  );

  bool _reduceMotion = false;
  bool _motionStarted = false;
  bool _closing = false;

  /// 当前高亮项下标；null 表示"松手取消"。
  int? _highlighted;

  /// 本次长按是否发生过有效滑动（超过 [_minDragDistance]）。
  ///
  /// 没滑动就抬手时（触屏快速长按、鼠标长按），轮盘不关闭而是转为"点击选择"，
  /// 详见 [_releaseByPointer]。
  bool _engaged = false;

  /// 已经抬手、等待用户点击某项。
  bool _awaitingTap = false;

  /// 轮盘内容区左上角（本层坐标）。指针命中判定要用。
  Offset _contentOrigin = Offset.zero;
  double _extent = 0;

  @override
  void initState() {
    super.initState();
    widget.session._pointer.addListener(_handlePointerChanged);
    widget.session._attach(
      onRelease: _releaseByPointer,
      onDismiss: () => _dismiss(null),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_motionStarted) return;
    _motionStarted = true;
    _reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (_reduceMotion) {
      _enter.value = 1;
    } else {
      _enter.forward();
    }
  }

  @override
  void dispose() {
    widget.session._pointer.removeListener(_handlePointerChanged);
    _enter.dispose();
    _exit.dispose();
    super.dispose();
  }

  /// 指针位置 → 高亮项下标。
  ///
  /// 规则是"方向式"的：离开中心取消区（半径 40%）后，按指针相对环心的角度
  /// 选最近的项，不要求手指精确落在圆环上——滑动距离短也能选，手感更松。
  /// 另外要求相对长按落点至少移动 [_minDragDistance]，避免按住轻微抖动就
  /// 误选离触点最近的项。
  static const double _minDragDistance = 24;

  int? _hitTest(Offset globalPosition) {
    if (_extent <= 0) return null;
    if ((globalPosition - widget.session.openPosition).distance <
        _minDragDistance) {
      return null;
    }
    final center = _contentOrigin + Offset(_extent / 2, _extent / 2);
    final delta = globalPosition - center;
    if (delta.distance < widget.radius * 0.4) return null;
    final pointerAngle = math.atan2(delta.dy, delta.dx);
    int? best;
    var bestDelta = double.infinity;
    for (var i = 0; i < widget.actions.length; i++) {
      if (!widget.actions[i].enabled) continue;
      final distance = _angleDistance(pointerAngle, _itemAngle(i));
      if (distance < bestDelta) {
        bestDelta = distance;
        best = i;
      }
    }
    return best;
  }

  void _handlePointerChanged() {
    if (_closing || !mounted) return;
    // 已经进入"点选一项"阶段（手指离开过屏幕）：此后指针位置不再影响高亮，
    // 选项只能靠**点击**决定。否则宿主的残留手势数据会把高亮重新点亮，
    // 用户看到的就不是"什么都没选"的中性态了。
    if (_awaitingTap) return;
    final pointer = widget.session._pointer.value;
    if (pointer != null &&
        (pointer - widget.session.openPosition).distance >= _minDragDistance) {
      _engaged = true;
    }
    final next = pointer == null ? null : _hitTest(pointer);
    if (next == _highlighted) return;
    if (next != null && widget.hapticFeedback) {
      unawaited(HapticFeedback.selectionClick());
    }
    setState(() => _highlighted = next);
  }

  void _releaseByPointer() {

    // ⚠️ 已经进入"点选一项"阶段（手指曾经离开过屏幕）时，后续再收到 release
    // **一律按取消处理**，绝不再执行任何动作。
    //
    // 真实事故（2026-12-09 真机日志）：
    // ```
    // releaseByPointer highlighted=1 engaged=true awaitingTap=true
    // dismiss result=cancel-platform       ← 用户只想点空白，却取消了网络收藏
    // tap SCRIM                            ← 轮盘已经关了
    // ```
    // 根因：第一次抬手进入 `_awaitingTap` 之后，宿主的长按手势仍可能再送一次
    // release（`onLongPressCancel` 也接到 `release()`），而 `_highlighted` /
    // `_engaged` 是**上一轮按住时留下的状态**，于是那次 release 按残留高亮项
    // 执行了动作。用户看到的就是"手指离开了，点空白还是有选择操作"。
    if (_awaitingTap) {

      _dismiss(null);
      return;
    }
    final index = _highlighted;
    if (index == null && !_engaged) {
      // 长按后没滑动就抬手：不关闭，转成"点击某项"，鼠标/触屏都顺手。
      //
      // 同时**清空残留的指针与高亮**：进入点选阶段后，视觉上必须是"没有任何
      // 一项被选中"的中性态（中心盘显示"点选一项"），否则用户会以为某一项
      // 已经被选中、松手就会执行。
      setState(() {
        _awaitingTap = true;
        _highlighted = null;
      });
      widget.session._pointer.value = null;
      return;
    }
    _dismiss(index == null ? null : widget.actions[index].id);
  }

  void _dismiss(RadialActionId? result) {

    if (_closing || !mounted) return;
    _closing = true;
    if (widget.hapticFeedback && result != null) {
      unawaited(HapticFeedback.mediumImpact());
    }
    if (_reduceMotion) {
      widget.onClosed(result);
      return;
    }
    _exit.forward().whenCompleteOrCancel(() {
      if (mounted) widget.onClosed(result);
    });
  }

  double _itemAngle(int index) {
    return -math.pi / 2 + 2 * math.pi * index / widget.actions.length;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final media = MediaQuery.of(context);
    final screenSize = media.size;
    final safePadding = media.padding;

    final extent = 2 * widget.radius +
        widget.itemSize +
        // 显示标签时给圆环下方留出文字高度，避免底部项的文字被裁。
        (widget.showItemLabels ? 56 : 8);
    _extent = extent;
    final half = extent / 2;
    final anchor = widget.session.openPosition;
    // anchor 是"轮盘中心"；靠近屏幕边缘时整环平移进屏内。
    // 注意：Positioned 用的是左上角，必须再减 half——直接把中心当 left 会让
    // 整环向右下偏半个尺寸（实测偏移 138px，轮盘跑出屏幕右下）。
    final center = Offset(
      _clampAxis(anchor.dx, half + 6, screenSize.width - half - 6),
      _clampAxis(
        anchor.dy,
        safePadding.top + half + 6,
        screenSize.height - safePadding.bottom - half - 6,
      ),
    );
    final origin = center - Offset(half, half);
    _contentOrigin = origin;

    // Material 提供 DefaultTextStyle / InkWell 宿主；类型用 transparent，
    // 视觉由下面的遮罩与圆环自己画，不额外铺一层底色。
    return Material(
      type: MaterialType.transparency,
      child: Stack(
        children: [
          Positioned.fill(child: _buildScrim(theme.colorScheme)),
          Positioned(
            left: origin.dx,
            top: origin.dy,
            width: extent,
            height: extent,
            child: _buildWheel(theme),
          ),
        ],
      ),
    );
  }

  Widget _buildScrim(ColorScheme cs) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _dismiss(null),
      child: AnimatedBuilder(
        animation: _enter,
        builder: (context, child) {
          return Opacity(opacity: _enter.value, child: child);
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (widget.blurBackground)
              BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                child: const SizedBox.expand(),
              ),
            ColoredBox(color: cs.scrim.withValues(alpha: 0.42)),
          ],
        ),
      ),
    );
  }

  Widget _buildWheel(ThemeData theme) {
    return AnimatedBuilder(
      animation: Listenable.merge(<Listenable>[_enter, _exit]),
      builder: (context, _) {
        final enter = _enter.value;
        final exit = _exit.value;
        final fade =
            (Curves.easeOutCubic.transform(enter) * (1 - exit)).clamp(0.0, 1.0);
        return Opacity(
          opacity: fade,
          child: Transform.scale(
            scale: 0.94 +
                0.06 * Curves.easeOutCubic.transform(enter) -
                0.03 * exit,
            child: _buildRing(theme, enter, exit),
          ),
        );
      },
    );
  }

  Widget _buildRing(ThemeData theme, double enter, double exit) {
    final cs = theme.colorScheme;
    final count = widget.actions.length;
    final extent = _extent;
    final center = Offset(extent / 2, extent / 2);
    final itemSize = widget.itemSize;
    final cellWidth =
        widget.showItemLabels ? math.max(itemSize, 88.0) : itemSize;
    final ringRadius = widget.radius;
    final children = <Widget>[
      // ── 轮盘内的「空白 = 收回」兜底层 ────────────────────────────────────
      //
      // 用户 2026-12-08：「除了滑动和点击这两个操作以外，点击其他空白的地方就
      // 自己收回来呗，别直接算作点击了。」
      //
      // 为什么不能只靠外层的 scrim：轮盘本身是一个 `extent × extent` 的方块，
      // 里面的空白（选项之间、环内、环外四角）虽然**测试环境**能穿透到 scrim，
      // 但那依赖 `Stack` 逐层 hit-test 的细节与 `Opacity`/`Transform` 的命中
      // 语义，真机上曾出现"点了没反应"。这里在轮盘 `Stack` 的**最底层**显式放
      // 一层 `opaque` 点击层，保证"轮盘范围内的非选项区域"一定走收回，不再
      // 依赖穿透。`opaque` 也顺带挡住下层页面被误点。
      //
      // 放最底层（数组第一个）⇒ 先画的在下、后画的在上；选项与中心盘都排在它
      // 之后，所以选项照常可点，只有它们之外的区域落到这一层。
      Positioned.fill(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _dismiss(null),
        ),
      ),
      // 极淡的定位圆环，让"环形"结构一眼可见。
      Positioned.fill(
        child: IgnorePointer(
          child: Center(
            child: Container(
              width: ringRadius * 2,
              height: ringRadius * 2,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: cs.outlineVariant
                      .withValues(alpha: 0.26 * enter * (1 - exit)),
                  width: 1,
                ),
              ),
            ),
          ),
        ),
      ),
    ];

    for (var i = 0; i < count; i++) {
      final action = widget.actions[i];
      // 交错出现：第一个（主推荐）先冒出，后面的依次跟上。
      final delay = count <= 1 ? 0.0 : 0.32 * i / (count - 1);
      final raw = ((enter - delay) / (1 - delay)).clamp(0.0, 1.0).toDouble();
      final pop = Curves.easeOutBack.transform(raw);
      final radiusNow = ringRadius *
          (0.55 + 0.45 * Curves.easeOutCubic.transform(raw)) *
          (1 - 0.22 * exit);
      final angle = _itemAngle(i);
      final dx = center.dx + math.cos(angle) * radiusNow;
      final dy = center.dy + math.sin(angle) * radiusNow;
      final scale = ((0.3 + 0.7 * pop) * (1 - 0.35 * exit)).clamp(0.0, 1.4);
      children.add(
        Positioned(
          left: dx - cellWidth / 2,
          top: dy - itemSize / 2,
          width: cellWidth,
          child: Opacity(
            opacity: raw,
            child: Transform.scale(
              scale: scale,
              child: _buildItem(
                theme,
                action,
                highlighted: _highlighted == i,
              ),
            ),
          ),
        ),
      );
    }

    children.add(_buildCenterDisc(theme, center, enter, exit));
    return Stack(clipBehavior: Clip.none, children: children);
  }

  Widget _buildItem(
    ThemeData theme,
    RadialAction action, {
    required bool highlighted,
  }) {
    final cs = theme.colorScheme;
    final Color background;
    final Color foreground;
    final BorderSide borderSide;
    if (highlighted) {
      background = action.danger ? cs.error : cs.primary;
      foreground = action.danger ? cs.onError : cs.onPrimary;
      borderSide = BorderSide.none;
    } else {
      background = cs.surfaceContainerHighest.withValues(alpha: 0.94);
      foreground = action.danger
          ? cs.error
          : action.emphasized
              ? cs.primary
              : cs.onSurface.withValues(alpha: 0.82);
      borderSide = BorderSide(
        color: action.danger
            ? cs.error.withValues(alpha: 0.45)
            : action.emphasized
                ? cs.primary.withValues(alpha: 0.5)
                : cs.outlineVariant.withValues(alpha: 0.55),
      );
    }
    final labelColor = highlighted
        ? (action.danger ? cs.error : cs.primary)
        : action.danger
            ? cs.error
            : cs.onSurfaceVariant;
    final itemSize = widget.itemSize;
    final labelStyle = theme.textTheme.labelSmall?.copyWith(
      color: labelColor,
      fontWeight:
          highlighted || action.emphasized ? FontWeight.w600 : FontWeight.w500,
    );

    return AnimatedScale(
      scale: highlighted ? 1.12 : 1,
      duration: const Duration(milliseconds: 140),
      curve: Curves.easeOutBack,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Material(
            shape: CircleBorder(side: borderSide),
            color: background,
            elevation: highlighted ? 10 : 3,
            shadowColor: cs.shadow.withValues(alpha: highlighted ? 0.45 : 0.3),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: action.enabled ? () => _dismiss(action.id) : null,
              child: SizedBox.fromSize(
                size: Size.square(itemSize),
                child: Icon(
                  action.icon,
                  size: itemSize * 0.42,
                  color: foreground,
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          // 标签本身也可点击：手指落在文字上一样能选中（圆形按钮之外的第二热区）。
          // 默认不显示，文字只在中心盘出现；需要时可开 showItemLabels。
          if (widget.showItemLabels)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: action.enabled ? () => _dismiss(action.id) : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                child: Text(
                  action.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: labelStyle,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildCenterDisc(
    ThemeData theme,
    Offset center,
    double enter,
    double exit,
  ) {
    final cs = theme.colorScheme;
    final highlighted =
        _highlighted == null ? null : widget.actions[_highlighted!];
    final discSize = widget.centerSize;
    // 没高亮时给当前状态一个可读提示：还在按住 → 滑动选择；已抬手 → 点选。
    final label = highlighted?.label ?? (_awaitingTap ? '点选一项' : '滑动选择');
    final discT = ((enter - 0.35) / 0.65).clamp(0.0, 1.0).toDouble();
    final fade = (discT * (1 - exit)).clamp(0.0, 1.0);
    return Positioned(
      left: center.dx - discSize / 2,
      top: center.dy - discSize / 2,
      width: discSize,
      height: discSize,
      child: Opacity(
        opacity: fade,
        child: Transform.scale(
          scale: 0.7 + 0.3 * Curves.easeOutBack.transform(discT),
          child: Material(
            shape: CircleBorder(
              side: BorderSide(
                color: highlighted == null
                    ? cs.outlineVariant.withValues(alpha: 0.7)
                    : highlighted.danger
                        ? cs.error
                        : cs.primary,
                width: 1.4,
              ),
            ),
            color: highlighted == null
                ? cs.surface.withValues(alpha: 0.72)
                : highlighted.danger
                    ? cs.errorContainer.withValues(alpha: 0.9)
                    : cs.primaryContainer.withValues(alpha: 0.9),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: () => _dismiss(null),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Center(
                  child: Text(
                    label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: highlighted == null
                          ? cs.onSurfaceVariant
                          : highlighted.danger
                              ? cs.onErrorContainer
                              : cs.onPrimaryContainer,
                      fontWeight: FontWeight.w600,
                      height: 1.15,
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
}

/// 两角之间的最小夹角（弧度，结果 ∈ [0, π]）。
double _angleDistance(double a, double b) {
  var distance = (a - b).abs() % (2 * math.pi);
  if (distance > math.pi) distance = 2 * math.pi - distance;
  return distance;
}

/// 把 [value] 夹在 [lower]–[upper]；区间非法（极小屏）时取中点，避免
/// `clamp` 在 lower > upper 时抛错。
double _clampAxis(double value, double lower, double upper) {
  if (lower > upper) return (lower + upper) / 2;
  return value.clamp(lower, upper);
}
