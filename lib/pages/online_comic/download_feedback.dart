import 'package:flutter/material.dart';
import 'package:picakeep/components/operation_feedback.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/network/res.dart';

void showDownloadEnqueueFeedback(BuildContext context, Res<bool> result) {
  final receipt = result.subData;
  showOperationFeedback(
      context,
      result.error
          ? '入队失败，请重试'
          : receipt is DownloadEnqueueReceipt
              ? receipt.message
              : '已加入下载队列',
      kind: OperationFeedbackKind.download,
      status: result.error
          ? OperationFeedbackStatus.failed
          : receipt is DownloadEnqueueReceipt &&
                  receipt.status == DownloadEnqueueStatus.existing
              ? OperationFeedbackStatus.existing
              : OperationFeedbackStatus.success);
}

Future<Res<bool>> enqueueDownloadWithFeedback(
    BuildContext context, Future<Res<bool>> Function() submit,
    {bool Function()? identityIsCurrent}) async {
  if (identityIsCurrent?.call() == false) return const Res.error('来源或账号已改变');
  final ticket = beginOperationFeedback(context, '正在加入下载队列…',
      kind: OperationFeedbackKind.download,
      identityIsCurrent: identityIsCurrent);
  try {
    final result = await submit();
    final receipt = result.subData;
    ticket.finish(
        result.error
            ? '入队失败，请重试'
            : receipt is DownloadEnqueueReceipt
                ? receipt.message
                : '已加入下载队列',
        status: result.error
            ? OperationFeedbackStatus.failed
            : receipt is DownloadEnqueueReceipt &&
                    receipt.status == DownloadEnqueueStatus.existing
                ? OperationFeedbackStatus.existing
                : OperationFeedbackStatus.success);
    return result;
  } catch (_) {
    ticket.finish('入队失败，未能确认保存结果', status: OperationFeedbackStatus.failed);
    return const Res.error('下载入队失败');
  } finally {
    ticket.cancel();
  }
}
