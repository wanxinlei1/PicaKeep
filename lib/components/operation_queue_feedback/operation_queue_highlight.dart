import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 定位闪烁总时长：2.4s，两个波峰。
const Duration kOperationQueueFlashDuration = Duration(milliseconds: 2400);

/// 页面内高亮控制器。
///
/// [flash] 设置当前目标 key 并递增 token；2.4s 后自动 clear，避免目标在很久
/// 之后才构建时误播（54 号 S6）。连续点击同一 key 会从 0 重播；不同 key 交叉
/// 点击时旧闪烁立即停止（只允许一个 activeKey）。
class OperationQueueHighlightController extends ChangeNotifier {
  Timer? _timer;
  bool _disposed = false;
  String? _activeKey;
  int _token = 0;

  String? get activeKey => _activeKey;

  /// 每次 [flash] 递增。高亮层只在 token 变化时起播，不在首次构建时补播。
  int get token => _token;

  void flash(String targetKey) {
    if (_disposed || targetKey.isEmpty) return;
    _timer?.cancel();
    _activeKey = targetKey;
    _token++;
    notifyListeners();
    _timer = Timer(kOperationQueueFlashDuration, clear);
  }

  void clear() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    if (_activeKey == null) return;
    _activeKey = null;
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }
}

/// 单个条目的呼吸闪烁层。
///
/// 几何铁律：`Stack(clipBehavior: Clip.none) + Positioned.fill + IgnorePointer +
/// Padding(inset) + 纯绘制 Container`，不参与布局、不改变卡片 Rect/列表高/
/// 瀑布流列高。只由 [OperationQueueHighlightController] 的 token 变化触发，
/// 首次构建不补播。
class OperationQueueItemHighlight extends StatefulWidget {
  const OperationQueueItemHighlight({
    super.key,
    required this.controller,
    required this.targetKey,
    required this.radius,
    required this.inset,
    required this.child,
  });

  final OperationQueueHighlightController controller;
  final String targetKey;
  final double radius;
  final EdgeInsetsGeometry inset;
  final Widget child;

  @override
  State<OperationQueueItemHighlight> createState() =>
      _OperationQueueItemHighlightState();
}

class _OperationQueueItemHighlightState
    extends State<OperationQueueItemHighlight>
    with SingleTickerProviderStateMixin {
  late final AnimationController _flash;
  late int _lastToken;

  @override
  void initState() {
    super.initState();
    _flash = AnimationController(
      vsync: this,
      duration: kOperationQueueFlashDuration,
    );
    _lastToken = widget.controller.token;
    widget.controller.addListener(_handleController);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 运行中打开 reducedMotion：停止当前闪烁；后续 flash 也不再起播。
    if (MediaQuery.disableAnimationsOf(context) && _flash.isAnimating) {
      _flash.stop();
      _flash.value = 0;
    }
  }

  @override
  void didUpdateWidget(covariant OperationQueueItemHighlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_handleController);
      _lastToken = widget.controller.token;
      widget.controller.addListener(_handleController);
    }
    if (oldWidget.targetKey != widget.targetKey) {
      _lastToken = widget.controller.token;
      _flash.stop();
      _flash.value = 0;
    }
  }

  void _handleController() {
    if (!mounted) return;
    final token = widget.controller.token;
    if (token != _lastToken) {
      _lastToken = token;
      if (widget.controller.activeKey == widget.targetKey &&
          !MediaQuery.disableAnimationsOf(context)) {
        _flash.forward(from: 0);
      } else {
        _flash.stop();
        _flash.value = 0;
      }
      return;
    }
    if (widget.controller.activeKey == null && _flash.isAnimating) {
      _flash.stop();
      _flash.value = 0;
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_handleController);
    _flash.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _flash,
      builder: (context, _) {
        final progress = _flash.value;
        final active = progress > 0 && progress < 1;
        if (!active) {
          return Stack(
            clipBehavior: Clip.none,
            children: [widget.child],
          );
        }
        final scheme = Theme.of(context).colorScheme;
        final pulse = math.pow(math.sin(2 * math.pi * progress), 2).toDouble();
        return Stack(
          clipBehavior: Clip.none,
          children: [
            widget.child,
            Positioned.fill(
              child: IgnorePointer(
                child: ExcludeSemantics(
                  child: Padding(
                    padding: widget.inset,
                    child: Container(
                      key: const ValueKey('operation-queue-highlight-surface'),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(widget.radius),
                        border: Border.all(
                          color: scheme.primary.withValues(alpha: .75),
                        ),
                        color:
                            scheme.primary.withValues(alpha: .04 + .16 * pulse),
                        boxShadow: [
                          BoxShadow(
                            color:
                                scheme.primary.withValues(alpha: .30 * pulse),
                            blurRadius: 8 + 10 * pulse,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
