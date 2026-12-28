import 'dart:async';

import 'package:flutter/material.dart';

import 'operation_queue_model.dart';

/// 操作任务队列的轻提示控制器。
///
/// 用于展示失败原因或点击任务后的即时反馈：默认 2.6s 自动消失，点一下可提前
/// 收起；重复 [show] 覆盖上一条并重置计时。轻提示与队列胶囊是两个独立层，
/// 避免把失败原因塞进胶囊内部。
class OperationQueueToastController extends ChangeNotifier {
  Timer? _timer;
  bool _disposed = false;
  bool _visible = false;
  String _text = '';
  OperationQueueStatus _status = OperationQueueStatus.waiting;

  bool get visible => _visible;
  String get text => _text;
  OperationQueueStatus get status => _status;

  /// 展示一条轻提示，并重置自动消失计时。
  void show(
    String text,
    OperationQueueStatus status, {
    Duration duration = const Duration(milliseconds: 2600),
  }) {
    if (_disposed) return;
    _timer?.cancel();
    _text = sanitizeOperationQueueText(text);
    _status = status;
    _visible = true;
    notifyListeners();
    _timer = Timer(duration, () {
      if (_disposed || !_visible) return;
      _visible = false;
      notifyListeners();
    });
  }

  /// 提前收起当前轻提示。
  void dismiss() {
    if (_disposed || !_visible) return;
    _timer?.cancel();
    _timer = null;
    _visible = false;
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

/// 独立轻提示胶囊：叠在队列胶囊上方，失败原因/点击反馈只在这里展示。
class OperationQueueLightToast extends StatelessWidget {
  const OperationQueueLightToast({
    super.key,
    required this.text,
    required this.status,
    required this.visible,
    required this.onTap,
  });

  final String text;
  final OperationQueueStatus status;
  final bool visible;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final background = scheme.inverseSurface;
    final foreground = scheme.onInverseSurface;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: IgnorePointer(
        ignoring: !visible,
        child: ExcludeSemantics(
          excluding: !visible,
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            child: AnimatedSlide(
              offset: visible ? Offset.zero : const Offset(0, .35),
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              child: Material(
                key: const ValueKey('operation-queue-light-toast'),
                color: background,
                borderRadius: BorderRadius.circular(999),
                child: InkWell(
                  onTap: onTap,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 9, 16, 9),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _iconFor(status),
                          size: 16,
                          color: _iconColor(scheme, status),
                        ),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            text,
                            key: const ValueKey(
                                'operation-queue-light-toast-text'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              color: foreground,
                              height: 1.35,
                            ),
                          ),
                        ),
                      ],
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

  IconData _iconFor(OperationQueueStatus status) {
    return switch (status) {
      OperationQueueStatus.waiting => Icons.more_horiz,
      OperationQueueStatus.completed => Icons.check_rounded,
      OperationQueueStatus.failed => Icons.error_outline_rounded,
    };
  }

  Color _iconColor(ColorScheme scheme, OperationQueueStatus status) {
    return switch (status) {
      // inverseSurface 上没有 inverseError，用 errorContainer 保证明暗两套都有对比。
      OperationQueueStatus.failed => scheme.errorContainer,
      OperationQueueStatus.completed => scheme.inversePrimary,
      OperationQueueStatus.waiting => scheme.onInverseSurface,
    };
  }
}
