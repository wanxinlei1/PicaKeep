/// 可从页面面板重新打开的迁移进度对话框（077 P1 / 079 P0-1、P0-5）。
///
/// 只观察 [MigrationTaskController]，**不启动/不取消任务**；关闭对话框不会
/// 停止迁移。
///
/// ## 079 固定外宽 helper
///
/// 这个文件同时是"迁移对话框固定外宽"的唯一落点：四个入口
/// （M1/M2/M3/M4）都 import 这里的三个函数与常量，避免五份宽度公式漂移。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:picakeep/components/migration_progress_view.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_library.dart'
    show kPixivBatchMigrationTaskKind;
import 'package:picakeep/foundation/pixiv_library_locations.dart'
    show kPixivRootMoveTaskKind;
import 'package:picakeep/tools/migration_notification_controller.dart';

/// 迁移对话框内容区的左右内边距（与 [migrationDialogContentWidth] 必须同一个
/// 常量）。
const double kMigrationDialogContentPadding = 20;

/// 对话框**外宽**：只由屏幕宽度决定，与内容无关。
///
/// 为什么必须由屏幕算：`AlertDialog` 的宽度来自 content 的 intrinsic，内容
/// （长文件名）一变宽，整框就跟着变 —— 那是"一跳一跳"的直接成因。
double migrationDialogOuterWidth(BuildContext context) {
  final screen = MediaQuery.sizeOf(context).width;
  return math.max(280.0, math.min(screen * 0.9, 520.0));
}

/// 内容区可用宽度（= 外宽 - 左右内边距）。
double migrationDialogContentWidth(BuildContext context) =>
    migrationDialogOuterWidth(context) - kMigrationDialogContentPadding * 2;

/// 让 `AlertDialog` 的外宽精确等于 [migrationDialogOuterWidth]。
///
/// `AlertDialog` 用 `insetPadding` 反推可用宽度，所以左右各留
/// `(screen - outer) / 2` 就能把外宽钉死，不依赖 intrinsic。
EdgeInsets migrationDialogInsetPadding(BuildContext context) {
  final screen = MediaQuery.sizeOf(context).width;
  final outer = migrationDialogOuterWidth(context);
  return EdgeInsets.symmetric(
    horizontal: math.max((screen - outer) / 2, 0),
    vertical: 24,
  );
}

/// 内容区的固定宽度盒子 key：测试**只能**量它（`AlertDialog` 自身的
/// render box 是整屏的 `AnimatedPadding`，量出来是屏幕宽，不是对话框宽）。
const Key kMigrationDialogContentKey = Key('migration-dialog-content');

/// 迁移对话框的固定宽度内容壳（079 P0-1）。
///
/// 用法：`content: migrationDialogContent(context, child)`。
/// `SingleChildScrollView`（M1/M3 有）必须放在**里面** —— 包在外面会让宽度
/// 重新跟内容走。
Widget migrationDialogContent(BuildContext context, Widget child) {
  return SizedBox(
    key: kMigrationDialogContentKey,
    width: migrationDialogContentWidth(context),
    child: child,
  );
}

/// 迁移对话框统一的内容内边距。
const EdgeInsets kMigrationDialogContentPaddingInsets =
    EdgeInsets.fromLTRB(kMigrationDialogContentPadding, 12,
        kMigrationDialogContentPadding, 8);

Future<void> showMigrationProgressDialog({
  required BuildContext context,
  required String title,
  required String kind,
  String Function(MigrationProgress)? stageLabelBuilder,
  double? Function(MigrationProgress)? valueBuilder,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => MigrationProgressDialog(
      title: title,
      kind: kind,
      stageLabelBuilder: stageLabelBuilder,
      valueBuilder: valueBuilder,
    ),
  );
}

/// 通用对话框的"是否显示条数"（079 P0-5，按 **kind** 定死）。
///
/// 按 progress 判会让 M2 的字节行在阶段间反复出现/消失。
bool migrationDialogShowItemCount(String kind) =>
    kind != kPixivRootMoveTaskKind;

/// 通用对话框的"是否显示任务字节行（已处理 / 总量）"（079 P0-5，按 **kind** 定死）。
///
/// M4 显示的**不是**这一行：它走 [MigrationProgressView.showRemainingTotals]
/// （TwinTrack 同款「剩余 / 总」两行），所以这里仍然排除 M4。
/// M3 的批次总量本来就没有，同样关掉。
bool migrationDialogShowByteTotals(String kind) =>
    kind != kPixivBatchMigrationTaskKind && kind != kDownloadMigrationTaskKind;

/// 通用对话框的"是否显示 M4 两行：剩余项 + 速度"（133）。
bool migrationDialogShowRemainingTotals(String kind) =>
    kind == kDownloadMigrationTaskKind;

class MigrationProgressDialog extends StatelessWidget {
  const MigrationProgressDialog({
    super.key,
    required this.title,
    required this.kind,
    this.stageLabelBuilder,
    this.valueBuilder,
  });

  final String title;
  final String kind;
  final String Function(MigrationProgress)? stageLabelBuilder;
  final double? Function(MigrationProgress)? valueBuilder;

  @override
  Widget build(BuildContext context) {
    final controller = MigrationTaskController.instance;
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final current = controller.current;
        final progress = controller.progress;
        final matches = current?.kind == kind && progress != null;
        return AlertDialog(
          insetPadding: migrationDialogInsetPadding(context),
          contentPadding: kMigrationDialogContentPaddingInsets,
          title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
          content: migrationDialogContent(
            context,
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (matches)
                  MigrationProgressView(
                    progress: progress,
                    value: valueBuilder?.call(progress) ??
                        progress.displayFraction,
                    stageLabel: stageLabelBuilder?.call(progress) ??
                        _defaultStageLabel(progress.stage),
                    showItemCount: migrationDialogShowItemCount(kind),
                    showByteTotals: migrationDialogShowByteTotals(kind),
                    showRemainingTotals: migrationDialogShowRemainingTotals(kind),
                    // 079 P1-4：五个对话框都传，否则"关闭通知后跑 M2"在真机上
                    // 永远看不到提示（与 P2-2 #11 的验收矛盾）。
                    notice: MigrationNotificationController.instance.notice,
                  )
                else
                  Text(
                    controller.isRunning
                        ? '另一条迁移正在运行'
                        : '当前没有该链路的任务',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                const SizedBox(height: 12),
                Text(
                  '关闭对话框不会停止迁移，可在入口重新打开查看。',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }

  String _defaultStageLabel(String stage) => switch (stage) {
        'scanning' => '正在统计大小',
        'moving' || 'batch' || 'transfer' => '正在处理文件',
        'copy' => '正在复制',
        'done' => '已完成',
        'failed' => '已失败',
        _ => '正在迁移',
      };
}
