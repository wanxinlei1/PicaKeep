/// 「同意门」共享组件：30 秒倒计时 + 勾选确认 + 保持隐藏（跳过）。
///
/// ## 为什么抽成公共组件
///
/// 首次引导「使用须知」与设置页「R18（18+）内置源」开关共用同一套确认流程：
/// 进入后先等 30 秒、倒计时结束前复选框不可点、勾选后才能确认、随时可以
/// 「保持隐藏（跳过）」。两处各写一份必然漂移（倒计时结束条件、勾选禁用态、
/// 跳过文案、主按钮可用态），因此把控制器、须知列表与勾选行集中到这里；
/// 页面只负责文案、业务动作与页面级状态。
///
/// ## 契约
///
/// * [ConsentGateController.start] 每次调用都会重置倒计时与勾选状态；倒计时
///   期间 [ConsentGateController.setAcknowledged] 与 [ConsentGateController.toggleAck]
///   一律拒绝，保证「必须等满」不是只靠 UI 置灰。
/// * [ConsentGateController.canConfirm]（= [ConsentGateController.countdownDone] &&
///   [ConsentGateController.acknowledged]）是主按钮唯一的可用判据。
/// * [showConsentGateDialog] 返回 `Future<bool?>`：确认返回 `true`，跳过返回
///   `false`，系统返回键/遮罩返回 `null`。调用方必须 `?? false`，绝不能把
///   `null` 当成确认。
/// * 长按两次跳过倒计时是**仅供测试**的后门，引导页「使用须知」与
///   [showConsentGateDialog] 的判定完全一致：按住勾选行满 2 秒记一次，连续两次
///   调用 [ConsentGateController.skipCountdownForTesting]，全程无任何可见提示。
///   [ConsentAckRow] 只在调用方传入 pointer 回调时才挂 [Listener]；不传的普通
///   用法不会获得长按能力。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:picakeep/tools/translations.dart';

/// 默认倒计时秒数（与首次引导「使用须知」的 30 秒一致）。
const int kConsentGateCountdownSeconds = 30;

/// 「长按两次跳过倒计时」测试后门：单次有效长按的按住时长门槛
/// （从 pointer down 起算，与引导页 `_noticeSkipLongPressThreshold` 一致）。
const Duration _holdSkipThreshold = Duration(seconds: 2);

/// 「长按两次跳过倒计时」测试后门：需要的有效长按次数（连续两次）。
const int _holdSkipCount = 2;

/// 倒计时 + 勾选确认的状态控制器。
///
/// 只负责「时间到没到、勾没勾」，不负责弹窗进退与业务落盘；页面可以自己
/// `addListener` 刷新底部按钮，也可以交给 [ConsentAckRow] 的 [ListenableBuilder]
/// 只重建勾选行。
class ConsentGateController extends ChangeNotifier {
  ConsentGateController({
    Duration countdown = const Duration(seconds: kConsentGateCountdownSeconds),
  })  : _countdown = countdown,
        _remainingSeconds = countdown.inSeconds;

  Duration _countdown;
  int _remainingSeconds;
  bool _countdownDone = false;
  bool _acknowledged = false;
  Timer? _timer;

  /// 本次倒计时总时长（[start] 传了秒数时会同步更新）。
  Duration get countdown => _countdown;

  /// 剩余秒数；UI 用它渲染「（Ns）」。
  int get remainingSeconds => _remainingSeconds;

  /// 倒计时是否已经结束（结束后复选框才可点）。
  bool get countdownDone => _countdownDone;

  /// 是否已勾选确认。
  bool get acknowledged => _acknowledged;

  /// 主按钮是否可确认：倒计时结束且已勾选，缺一不可。
  bool get canConfirm => _countdownDone && _acknowledged;

  /// 开始（或重新开始）倒计时。
  ///
  /// [seconds] 不传时沿用构造时的 [countdown]；每次都重置剩余秒数、倒计时
  /// 完成标记与勾选状态，避免「上一轮已勾选」被当成绕过门禁的路径。
  void start([int? seconds]) {
    _timer?.cancel();
    _timer = null;
    _countdown = Duration(seconds: seconds ?? _countdown.inSeconds);
    _remainingSeconds = _countdown.inSeconds;
    _countdownDone = _remainingSeconds <= 0;
    _acknowledged = false;
    notifyListeners();
    if (_countdownDone) return;
    _timer = Timer.periodic(const Duration(seconds: 1), _onTick);
  }

  /// 停止并清空倒计时/勾选状态（离开确认步骤时调用，防计时器泄漏）。
  void stop() {
    _timer?.cancel();
    _timer = null;
    _remainingSeconds = _countdown.inSeconds;
    _countdownDone = false;
    _acknowledged = false;
    notifyListeners();
  }

  /// 设置勾选状态；只有倒计时结束后才接受。
  void setAcknowledged(bool value) {
    if (!_countdownDone || _acknowledged == value) return;
    _acknowledged = value;
    notifyListeners();
  }

  /// 切换勾选状态；倒计时未结束时等价于无效点击。
  void toggleAck() => setAcknowledged(!_acknowledged);

  /// 跳过倒计时：立即把剩余秒数置 0 并解锁复选框。
  ///
  /// **仅供测试后门使用**（引导页长按两次后调用）。产品界面不得提供任何
  /// 「跳过倒计时」入口——需求要求用户真实等待 30 秒。
  void skip() {
    _timer?.cancel();
    _timer = null;
    _remainingSeconds = 0;
    _countdownDone = true;
    notifyListeners();
  }

  /// [skip] 的语义化别名，保留引导页既有「测试后门」命名。
  void skipCountdownForTesting() => skip();

  void _onTick(Timer timer) {
    if (_remainingSeconds <= 1) {
      timer.cancel();
      _timer = null;
      _remainingSeconds = 0;
      _countdownDone = true;
    } else {
      _remainingSeconds -= 1;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }
}

/// 编号须知列表（1. 2. 3. …），视觉与引导页「使用须知」原实现一致。
class ConsentNoticeList extends StatelessWidget {
  const ConsentNoticeList({super.key, required this.notices});

  /// 须知正文；按列表顺序自动编号，调用方不要自己写「1.」。
  final List<String> notices;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var index = 0; index < notices.length; index++)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 26,
                  child: Text(
                    '${index + 1}.',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      height: 1.5,
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    notices[index].tl,
                    style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 文末右对齐的「勾选文案 + 倒计时 + Checkbox」行。
///
/// [onPointerDown]/[onPointerUp]/[onPointerCancel] 任一非空时，最外层用
/// [Listener] 包裹（并挂 [rowKey]），供调用方（引导页「使用须知」与
/// [showConsentGateDialog]）接入「长按两次跳过倒计时」测试后门；不传时不会
/// 插入 Listener，普通调用方拿不到长按能力。
class ConsentAckRow extends StatelessWidget {
  const ConsentAckRow({
    super.key,
    required this.controller,
    required this.ackLabel,
    this.rowKey,
    this.labelKey,
    this.countdownKey,
    this.checkboxKey,
    this.interactive = true,
    this.onAcknowledgedChanged,
    this.onPointerDown,
    this.onPointerUp,
    this.onPointerCancel,
  });

  final ConsentGateController controller;

  /// 勾选文案，例如「我已阅读并知晓」。
  final String ackLabel;

  /// 整行的 key（引导页传 `onboarding-notice-ack-row`）。
  final Key? rowKey;

  /// 文案 key（引导页传 `onboarding-notice-ack-label`）。
  final Key? labelKey;

  /// 倒计时文案 key（引导页传 `onboarding-notice-countdown`）。
  final Key? countdownKey;

  /// 复选框 key（引导页传 `onboarding-notice-ack`）。
  final Key? checkboxKey;

  /// 页面级附加开关；为 false 时即使倒计时结束也禁用复选框（如正在提交）。
  final bool interactive;

  /// 勾选变化回调；不传时直接写 [controller]。
  ///
  /// 引导页用它保留原来的 `_setNoticeAcknowledged`（顺带清理页面错误文案）。
  final ValueChanged<bool>? onAcknowledgedChanged;

  final PointerDownEventListener? onPointerDown;
  final PointerUpEventListener? onPointerUp;
  final PointerCancelEventListener? onPointerCancel;

  bool get _hasPointerListener =>
      onPointerDown != null || onPointerUp != null || onPointerCancel != null;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mutedColor = theme.colorScheme.onSurfaceVariant;

    return ListenableBuilder(
      listenable: controller,
      builder: (context, child) {
        final countdownDone = controller.countdownDone;
        final enabled = countdownDone && interactive;

        final row = Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                ackLabel.tl,
                key: labelKey,
                textAlign: TextAlign.end,
                style: theme.textTheme.bodyLarge?.copyWith(
                  color: enabled ? null : mutedColor,
                ),
              ),
            ),
            if (!countdownDone)
              Padding(
                padding: const EdgeInsets.only(left: 6),
                child: Text(
                  '（${controller.remainingSeconds}s）',
                  key: countdownKey,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: mutedColor,
                  ),
                ),
              ),
            Checkbox(
              key: checkboxKey,
              value: controller.acknowledged,
              onChanged: enabled
                  ? (value) {
                      final next = value ?? false;
                      final handler = onAcknowledgedChanged;
                      if (handler != null) {
                        handler(next);
                      } else {
                        controller.setAcknowledged(next);
                      }
                    }
                  : null,
            ),
          ],
        );

        if (!_hasPointerListener) {
          return Align(
            key: rowKey,
            alignment: Alignment.centerRight,
            child: row,
          );
        }
        return Align(
          alignment: Alignment.centerRight,
          child: Listener(
            key: rowKey,
            behavior: HitTestBehavior.opaque,
            onPointerDown: onPointerDown,
            onPointerUp: onPointerUp,
            onPointerCancel: onPointerCancel,
            child: row,
          ),
        );
      },
    );
  }
}

/// 弹出「30 秒倒计时 + 勾选确认 + 保持隐藏（跳过）」对话框。
///
/// 返回 `Future<bool?>`：确认返回 true，跳过返回 false，系统返回键（以及
/// 调用方显式允许时的遮罩点击）返回 null。调用方**必须**按 `?? false` 处理，
/// 不能把 null 当确认。
///
/// [countdown] 允许测试注入短时长（默认 [kConsentGateCountdownSeconds] 秒）。
/// [barrierDismissible] 默认 true：点遮罩等价「保持隐藏（跳过）」，返回 null、
/// 不写任何配置；不希望误触关闭的调用方可显式传 false。
///
/// 对话框内置与引导页「使用须知」完全一致的「长按两次跳过倒计时」测试后门：
/// 按住勾选行满 2 秒记一次，连续两次即跳过倒计时，全程无任何可见提示。产品
/// 界面不得把它做成用户可发现的入口——需求要求用户真实等待倒计时。
Future<bool?> showConsentGateDialog({
  required BuildContext context,
  required String title,
  required String intro,
  required List<String> notices,
  required String ackLabel,
  String confirmLabel = '确认开启',
  String skipLabel = '保持隐藏（跳过）',
  Duration countdown = const Duration(seconds: kConsentGateCountdownSeconds),
  bool barrierDismissible = true,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: barrierDismissible,
    builder: (dialogContext) => _ConsentGateDialog(
      title: title,
      intro: intro,
      notices: notices,
      ackLabel: ackLabel,
      confirmLabel: confirmLabel,
      skipLabel: skipLabel,
      countdown: countdown,
    ),
  );
}

/// 对话框壳：在 State 中创建/销毁控制器，避免调用方忘记清理计时器。
class _ConsentGateDialog extends StatefulWidget {
  const _ConsentGateDialog({
    required this.title,
    required this.intro,
    required this.notices,
    required this.ackLabel,
    required this.confirmLabel,
    required this.skipLabel,
    required this.countdown,
  });

  final String title;
  final String intro;
  final List<String> notices;
  final String ackLabel;
  final String confirmLabel;
  final String skipLabel;
  final Duration countdown;

  @override
  State<_ConsentGateDialog> createState() => _ConsentGateDialogState();
}

class _ConsentGateDialogState extends State<_ConsentGateDialog> {
  late final ConsentGateController _controller;

  // ── 长按两次跳过倒计时（仅供测试，与引导页一致） ────────────────────────

  /// 按下后计「是否已按满阈值」的计时器。
  ///
  /// 为什么用 Timer 而不是 `DateTime.now()` 差值：widget 测试跑在 `FakeAsync`
  /// 上，假时钟能推进 Timer 但推不动 `DateTime.now()`，用真实时间差会让「长按
  /// 2 秒」在测试里永远判负（也就测不到这个后门）。
  Timer? _holdTimer;

  /// 正在跟踪的触点 id；多指按下时只跟踪第一根手指。
  int? _holdPointer;

  /// 本次长按是否已经达到 [_holdSkipThreshold]。
  bool _holdReachedThreshold = false;

  /// 已完成的**有效**长按次数（未达阈值的、被取消的不算）。
  int _holdSkipLongPresses = 0;

  @override
  void initState() {
    super.initState();
    _controller = ConsentGateController(countdown: widget.countdown);
    _controller.start();
  }

  @override
  void dispose() {
    _resetHold();
    _controller.dispose();
    super.dispose();
  }

  /// 按下勾选行时开始计按住时长。
  ///
  /// 为什么用 [Listener] 而不是 `GestureDetector.onLongPress*`：
  /// * 后者默认要按住 500ms 才识别成长按，`onLongPressStart` 之后才开始计
  ///   2 秒，用户实际得按 2.5 秒；本后门的语义是「按住满 2 秒」即从按下起算。
  /// * [Listener] 不参与手势竞技场，只旁听原始指针事件、不抢手势，因此不会
  ///   影响 [Checkbox] 的普通点击勾选。
  /// `behavior: HitTestBehavior.opaque` 保证 Row 的透明区域也能收到事件。
  void _onPointerDown(PointerDownEvent event) {
    if (_controller.countdownDone) return;
    if (_holdPointer != null) return; // 多指时只跟踪第一根手指。
    _holdPointer = event.pointer;
    _holdTimer?.cancel();
    _holdReachedThreshold = false;
    _holdTimer = Timer(
      _holdSkipThreshold,
      () => _holdReachedThreshold = true,
    );
  }

  void _onPointerUp(PointerUpEvent event) {
    if (event.pointer != _holdPointer) return;
    final reached = _holdReachedThreshold;
    _resetHold();
    if (!reached || _controller.countdownDone) return;
    _holdSkipLongPresses += 1;
    if (_holdSkipLongPresses >= _holdSkipCount) {
      _skipCountdownForTesting();
    }
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (event.pointer != _holdPointer) return;
    _resetHold();
  }

  /// 清空本次按住状态（抬起 / 取消 / dispose 共用）。
  void _resetHold() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdReachedThreshold = false;
    _holdPointer = null;
  }

  /// 把倒计时直接置 0 并解锁复选框——**仅供测试**（见文件头）。
  ///
  /// 不做任何提示：SnackBar / 文字 / 进度都刻意没有，避免把测试后门变成用户
  /// 可发现的「跳过」入口（产品上仍然要求等满倒计时）。
  void _skipCountdownForTesting() {
    _holdSkipLongPresses = 0;
    _controller.skipCountdownForTesting();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(widget.title.tl),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.intro.tl,
                style: theme.textTheme.bodyMedium?.copyWith(
                  height: 1.6,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              ConsentNoticeList(notices: widget.notices),
              const SizedBox(height: 8),
              ConsentAckRow(
                controller: _controller,
                ackLabel: widget.ackLabel,
                rowKey: const ValueKey('consent-gate-ack-row'),
                countdownKey: const ValueKey('consent-gate-countdown'),
                checkboxKey: const ValueKey('consent-gate-ack'),
                onPointerDown: _onPointerDown,
                onPointerUp: _onPointerUp,
                onPointerCancel: _onPointerCancel,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('consent-gate-skip'),
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(widget.skipLabel.tl),
        ),
        ListenableBuilder(
          listenable: _controller,
          builder: (context, child) => FilledButton(
            key: const ValueKey('consent-gate-confirm'),
            onPressed: _controller.canConfirm
                ? () => Navigator.of(context).pop(true)
                : null,
            child: Text(widget.confirmLabel.tl),
          ),
        ),
      ],
    );
  }
}
