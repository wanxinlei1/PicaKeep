import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';

import 'operation_queue_capsule.dart';
import 'operation_queue_light_toast.dart';
import 'operation_queue_model.dart';

/// 操作任务队列的页面级宿主。
///
/// 位置规则（53 号计划 §7 A3，2026-12-03 拍板）：
/// - 宿主应放在页面底部栏上方的布局里（与底栏同一个 `Column` 的 `Expanded`
///   子级，或 `Scaffold.body` 的 `Stack`；`bottomNavigationBar` 在 body 之外）。
///   底栏的实际高度由布局自然扣除，**不写死 92/116/140**；
/// - 若宿主无法放在底栏上方布局而铺满整页，用 `bottomBarHeight` 传底栏实测
///   高度（含 margin，默认 0）；
/// - 无底栏页面传 `includeSafeArea: true, bottomOffset: 24`，退化为
///   「底部安全区 + 24dp」；
/// - 有 `viewInsets`（键盘）时在底栏之上继续上移；
/// - 只命中胶囊自身：`Positioned.fill → Padding → Align` 不拦截胶囊外区域，
///   页面其它手势可正常穿透。
class OperationQueueFeedbackHost extends StatefulWidget {
  const OperationQueueFeedbackHost({
    super.key,
    required this.controller,
    required this.toastController,
    required this.child,
    this.bottomOffset = 12,
    this.bottomBarHeight = 0,
    this.includeSafeArea = false,
    this.avoidViewInsets = true,
    this.notificationSettings,
    required this.onTapTask,
  });

  final OperationQueueController controller;
  final OperationQueueToastController toastController;
  final Widget child;

  /// 胶囊底边与「安全区 + 底栏」之间的间距，通常 12~16dp。
  final double bottomOffset;

  /// 底栏实测高度（含 margin）。
  ///
  /// 默认 0：页面把宿主放在底栏同一 Column 的 Expanded 或 body Stack 时，
  /// 底栏高度由布局自然扣除，不需要传；只有宿主铺满整页、底栏在其外部布局
  /// 时，才用 `GlobalKey` 实测后传入，**禁止硬编码 92/116/140**。
  final double bottomBarHeight;

  /// 无底栏页面为 true：把 `viewPadding.bottom` 计入底部间距。
  ///
  /// 有底栏页面必须为 false，避免底栏的 SafeArea 与宿主双算（54 号 S5）。
  final bool includeSafeArea;

  /// 是否在键盘弹出时继续上移。
  final bool avoidViewInsets;

  /// 「操作队列通知」四项设置（计数行/单条文案/完成停留时长/位置偏移）。
  ///
  /// 为空时使用出厂默认（与 [OperationQueueNotificationSettings] 的默认构造一致）；
  /// 生产入口由 `OperationQueueFeedbackHostFromApp` 从 `appdata.settings` 注入。
  final OperationQueueNotificationSettings? notificationSettings;

  final ValueChanged<OperationQueueTask> onTapTask;

  @override
  State<OperationQueueFeedbackHost> createState() =>
      _OperationQueueFeedbackHostState();
}

class _OperationQueueFeedbackHostState
    extends State<OperationQueueFeedbackHost> {
  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final notificationSettings = widget.notificationSettings ??
        const OperationQueueNotificationSettings();
    // 宿主每次 build 都把 reducedMotion 同步进控制器：退场动画立即结束。
    widget.controller.setAnimationsDisabled(media.disableAnimations);
    // 57 计划 E2：完成停留时长按设置同步（只影响之后开始的完成计时）。
    widget.controller
        .setSuccessRetention(notificationSettings.completedRetention);

    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        Positioned.fill(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final safe =
                  widget.includeSafeArea ? media.viewPadding.bottom : 0.0;
              final keyboard =
                  widget.avoidViewInsets ? media.viewInsets.bottom : 0.0;
              final bottom = math.min(
                safe +
                    widget.bottomBarHeight +
                    keyboard +
                    widget.bottomOffset +
                    notificationSettings.bottomOffsetExtra,
                math.max(0.0, constraints.maxHeight - 64),
              );
              return Padding(
                padding: EdgeInsets.fromLTRB(16, 8, 16, bottom),
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: AnimatedBuilder(
                    animation: Listenable.merge(
                        [widget.controller, widget.toastController]),
                    builder: (context, _) {
                      final tasks = widget.controller.tasks;
                      final toastVisible = widget.toastController.visible;
                      if (tasks.isEmpty && !toastVisible) {
                        return const SizedBox.shrink();
                      }
                      return Material(
                        type: MaterialType.transparency,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            AnimatedSize(
                              duration: media.disableAnimations
                                  ? Duration.zero
                                  : const Duration(milliseconds: 180),
                              alignment: Alignment.bottomCenter,
                              child: toastVisible
                                  ? Padding(
                                      padding: const EdgeInsets.only(bottom: 8),
                                      child: OperationQueueLightToast(
                                        text: widget.toastController.text,
                                        status: widget.toastController.status,
                                        visible: true,
                                        onTap: widget.toastController.dismiss,
                                      ),
                                    )
                                  : const SizedBox.shrink(),
                            ),
                            if (tasks.isNotEmpty)
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxHeight:
                                      math.max(0.0, constraints.maxHeight - 64),
                                ),
                                child: OperationQueueCapsule(
                                  tasks: tasks,
                                  reducedMotion: media.disableAnimations,
                                  onTapTask: widget.onTapTask,
                                  showCounts: notificationSettings.showCounts,
                                  showSingleText:
                                      notificationSettings.showSingleText,
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
