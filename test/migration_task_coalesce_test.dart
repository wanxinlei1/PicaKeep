/// 104 · 进度通知合并（`kUiCoalesceMsDefault = 15`）的契约测试。
///
/// ## 为什么单独有这个文件
///
/// 15 ms 合并是**生产默认**（103 实测 −939 ms），但 `test/flutter_test_config.dart`
/// 为了让 30+ 个「report 后立刻断言」的老用例保持同步语义，全局把它关掉了
/// （`debugUiCoalesceMsOverride = 0`）。
///
/// 结果就是：**最赚钱的一刀零覆盖**。任何一次重构把 `_notifyCoalesced` 改坏
/// （改回 `Timer.periodic`、忘了 `_uiTimer = null`、终态不清脏标记），
/// 全量测试依然全绿，生产静默退化。
///
/// ## 为什么用「真实监听器」而不是内部计数器
///
/// 第一版用 `debugUiNotifyCount` 断言，结果**注入 `notifyListeners()` 直发时
/// 测试仍然全绿** —— 因为计数器只在合并路径里自增，绕过合并的直发不会被计到。
/// 这是典型的假绿。
///
/// 现在改成 `controller.addListener(...)` 自己数**真实回调次数**：
/// 不管通知从哪条路径发出，只要监听器被调用就会计数。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/migration_task.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final controller = MigrationTaskController.instance;

  /// 真实监听器收到的通知次数。
  var notified = 0;
  void onNotify() => notified++;

  setUp(() {
    // 显式打开 15 ms 合并（覆盖 flutter_test_config 的全局关闭）。
    MigrationTaskController.debugUiCoalesceMsOverride = 15;
    final current = controller.current;
    if (current != null) {
      controller.finish(current.id);
    }
    notified = 0;
    controller.addListener(onNotify);
  });

  tearDown(() {
    controller.removeListener(onNotify);
    final current = controller.current;
    if (current != null) {
      controller.finish(current.id);
    }
    MigrationTaskController.debugUiCoalesceMsOverride = null;
  });

  MigrationTaskHandle beginTask() => controller.begin(
        kind: kDownloadMigrationTaskKind,
        source: '/tmp/a',
        target: '/tmp/b',
        total: 10,
        unit: MigrationUnit.items,
      );

  MigrationProgress frame(int completed, {int bytes = 0}) => MigrationProgress(
        stage: 'copying',
        completed: completed,
        total: 10,
        unit: MigrationUnit.items,
        processedBytes: bytes,
      );

  test('15 ms 内连发 5 次 report，监听器只被调用 1 次', () async {
    final h = beginTask();
    notified = 0;

    for (var i = 1; i <= 5; i++) {
      controller.report(h.id, frame(i, bytes: i * 1024 * 1024));
    }
    // 同步阶段一次都不该到监听器（全部被合并）。
    expect(notified, 0, reason: '合并开启时，report 不得同步通知监听器');

    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(notified, 1, reason: '5 次 report 必须只产生 1 次真实通知');

    // 通知的内容必须是**最后一次**的进度（不是中间值）。
    expect(controller.progress?.completed, 5);
  });

  test('finish() 立即通知监听器，不被 15 ms 合并延迟', () async {
    final h = beginTask();
    controller.report(h.id, frame(3, bytes: 3 * 1024 * 1024)); // 置脏
    notified = 0;

    controller.finish(h.id);
    // 关键：终态必须**同步**生效，否则面板停在 99%。
    expect(notified, 1, reason: 'finish 必须立即通知监听器');
    expect(controller.current, isNull);
    expect(controller.progress?.stage, 'done');
  });

  test('终态之后不得残留待发通知（防 dispose 后崩溃）', () async {
    final h = beginTask();
    controller.report(h.id, frame(4, bytes: 4 * 1024 * 1024)); // 置脏 + 挂定时器
    controller.finish(h.id); // 终态：必须取消挂起的定时器
    final afterFinish = notified;

    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(notified, afterFinish,
        reason: 'finish 之后定时器必须已取消，不得再通知第二次');
  });

  test('fail() 立即通知，且不残留待发通知', () async {
    final h = beginTask();
    controller.report(h.id, frame(2, bytes: 2 * 1024 * 1024));
    notified = 0;

    controller.fail(h.id, StateError('boom'));
    expect(notified, 1, reason: 'fail 必须立即通知');
    expect(controller.progress?.stage, 'failed');

    final afterFail = notified;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(notified, afterFail, reason: 'fail 之后不得再有定时器通知');
  });

  test('reportStage 立即通知，不参与合并', () async {
    final h = beginTask();
    controller.report(h.id, frame(1, bytes: 1024 * 1024)); // 置脏
    notified = 0;

    controller.reportStage(h.id, 'cleaningUp');
    expect(notified, 1, reason: '阶段切换必须立即通知（低频且用户可见）');
    expect(controller.progress?.stage, 'cleaningUp');
  });

  test('定时器是一次性自续约：刷完之后不再空转', () async {
    final h = beginTask();
    notified = 0; // begin() 自己会通知一次，必须从 0 起算
    controller.report(h.id, frame(1, bytes: 1024 * 1024));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(notified, 1);
    // 关键：刷完之后**不能还有挂起的定时器**。
    // 只数通知次数抓不到 `Timer.periodic` 退化（空闲时有 _uiDirty 守卫，不会多发），
    // 必须直接看定时器是否还挂着。
    expect(controller.debugUiTimerActive, isFalse,
        reason: '一次性定时器刷完必须自清，不能像 periodic 那样永久挂着');

    // 再等 100 ms（约 6 个 15 ms 周期）：一次都不该再发。
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(notified, 1,
        reason: '没有新的 report 就不该有新通知（一次性定时器，不是 periodic）');
    expect(controller.debugUiTimerActive, isFalse);
  });

  test('终态会取消挂起的定时器（debugUiTimerActive 归零）', () async {
    final h = beginTask();
    controller.report(h.id, frame(2, bytes: 2 * 1024 * 1024));
    // report 之后应该有一个挂起的定时器
    expect(controller.debugUiTimerActive, isTrue,
        reason: 'report 之后必须已预约一次刷新');
    controller.finish(h.id);
    expect(controller.debugUiTimerActive, isFalse,
        reason: 'finish 必须取消挂起的定时器，否则 dispose 后可能再发一次');
  });
}
