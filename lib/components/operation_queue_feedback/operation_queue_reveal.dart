import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// 页面条目的 `sessionKey -> GlobalKey` 映射（53 号计划 §7 D1）。
///
/// 键必须是**会话身份**（例如 `BatchDownloadSession` 的 session key），不能用
/// 列表 index：列表重排/过滤/续页后 index 会漂移，而会话 key 在条目生命周期内
/// 稳定。页面在每个 itemBuilder 里把 [keyFor] 返回的 GlobalKey 挂到条目内的
/// [OperationQueueItemHighlight] 上，[revealLazyItem] 才能用
/// [isBuilt]/[contextFor] 判断目标是否已经被懒加载构建。
///
/// 本类只持有 key，不持有 index/offset；index/offset 属于页面数据层，由页面
/// 在点击回调里按自己的数据列表计算后传给 [revealLazyItem]。
class OperationQueueTargetKeys {
  final Map<String, GlobalKey> _keys = <String, GlobalKey>{};

  /// 取得（必要时创建）某个 session key 的 GlobalKey。
  ///
  /// 同一 key 多次调用返回同一个实例；页面必须保证**同一个 key 只在当前可见的
  /// 一个 occurrence 上使用**（跨列表重复 id 时只给第一个 occurrence 挂 key），
  /// 否则会触发 duplicate GlobalKey 异常。
  GlobalKey keyFor(String targetKey) {
    assert(targetKey.isNotEmpty, 'targetKey 不能为空');
    return _keys.putIfAbsent(
      targetKey,
      () => GlobalKey(debugLabel: 'operation-queue-target:$targetKey'),
    );
  }

  /// 目标当前是否已构建（Scrollable 懒构建窗口内）。
  bool isBuilt(String targetKey) => _keys[targetKey]?.currentContext != null;

  /// 目标的 BuildContext；未构建时为 null。
  BuildContext? contextFor(String targetKey) =>
      _keys[targetKey]?.currentContext;

  /// 当前注册数量（测试/诊断用）。
  int get length => _keys.length;

  /// 清空全部映射（页面销毁或整个列表身份换代时可选调用）。
  void clear() {
    _keys.clear();
  }
}

/// 把懒加载列表/网格/瀑布流中的目标条目滚进视口。
///
/// 算法（53 号计划 §7 D1/D2/D3/D4）：
/// 1. 目标已经构建（[isVisible]/[contextOf] 能拿到 BuildContext）→ 直接
///    `Scrollable.ensureVisible(alignment)`，不做估算跳转；
/// 2. 否则按 [exactOffset]（定高列表/网格传入精确内容偏移）或
///    `maxScrollExtent * index / (itemCount - 1)` 估算，先动画滚动到
///    「目标估算位置 - 视口 * alignment」；
/// 3. `endOfFrame` 等 sliver 完成本帧构建后重查；未构建则最多 [refineSteps] 次
///    以 0.6/1.2 视口幅度小步修正（先向前、再向后，覆盖估算偏高/偏低两种
///    瀑布流场景）；
/// 4. 一旦构建，用 `Scrollable.ensureVisible` 做最后的像素级对齐。
///
/// 契约：本方法永不抛错（滚动过程中 controller 被 detach、目标在动画期间被
/// 销毁等异常一律吞掉并返回 false）。返回是否确认目标已可见；没有
/// [isVisible]/[contextOf] 时返回「是否已发起滚动」。
Future<bool> revealLazyItem({
  required ScrollController controller,
  required int index,
  required int itemCount,
  String? targetKey,
  double? exactOffset,
  double alignment = 0.32,
  int refineSteps = 2,
  Duration duration = const Duration(milliseconds: 220),
  Curve curve = Curves.easeOutCubic,
  bool Function()? isVisible,
  BuildContext? Function()? contextOf,
}) async {
  if (!controller.hasClients) return false;
  final position = controller.position;
  final viewport = position.viewportDimension;
  if (viewport <= 0) return false;

  var scrolled = false;

  bool isBuilt() {
    if (targetKey == null) return true;
    // BuildContext 是「真的构建过」的最强证据；只有提供 isVisible 时才退而
    // 求其次（两者都未提供 = 纯估算模式，无法确认）。
    final probeContext = contextOf?.call();
    if (probeContext != null) return true;
    return isVisible?.call() ?? true;
  }

  BuildContext? targetContext() => targetKey == null ? null : contextOf?.call();

  Future<void> moveTo(double offset) async {
    final maxExtent = controller.position.maxScrollExtent;
    final target = offset.clamp(0.0, maxExtent);
    if ((controller.position.pixels - target).abs() < 0.5) return;
    if (duration <= Duration.zero) {
      controller.jumpTo(target);
    } else {
      await controller.animateTo(target, duration: duration, curve: curve);
    }
    scrolled = true;
  }

  try {
    // 已在构建窗口内：直接对齐，避免「先估算跳走再 ensureVisible 拉回」的抖动。
    final existingContext = targetContext();
    if (existingContext != null && existingContext.mounted) {
      await Scrollable.ensureVisible(
        existingContext,
        alignment: alignment,
        duration: duration,
        curve: curve,
      );
      return true;
    }

    final maxExtent = controller.position.maxScrollExtent;
    final estimatedOffset =
        exactOffset ?? (maxExtent * index / math.max(1, itemCount - 1));
    await moveTo(estimatedOffset - viewport * alignment);
    await SchedulerBinding.instance.endOfFrame;

    for (var step = 0; step <= refineSteps; step++) {
      final context = targetContext();
      if (context != null && context.mounted) {
        await Scrollable.ensureVisible(
          context,
          alignment: alignment,
          duration: duration,
          curve: curve,
        );
        return true;
      }
      if (step == refineSteps) break;
      // 有限微调：第一步向前 0.6 屏；第二步反向 1.2 屏（净回退 0.6 屏），
      // 这样估算偏高或偏低都能在两次尝试内覆盖到。
      final forward = step.isEven;
      final distance = viewport * (step == 0 ? 0.6 : 1.2);
      final before = controller.position.pixels;
      await moveTo(forward ? before + distance : before - distance);
      if ((controller.position.pixels - before).abs() < 0.5) break;
      await SchedulerBinding.instance.endOfFrame;
    }
  } catch (_) {
    // 定位是增强体验，任何滚动异常都不能影响页面其它交互。
    return false;
  }

  if (targetKey == null) return scrolled;
  return isBuilt();
}
