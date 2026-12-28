/// 107 回退后的契约测试：controller 层**不做**合并。
///
/// ## 为什么这里必须锁住「不合并」
///
/// 107 曾在这一层加 15 ms 合并，实测 copy 4,559 → 4,522 ms（区间重叠，**无效**）。
/// 原因：`DownloadMigrationController` 只有一个监听者
/// （`migration_task.dart:809`），而那一层已经被 103 合并过 15 ms 了 ——
/// 在同一层合并两次只增加最坏 30 ms 延迟，不减少任何重建。
///
/// 真正吃时间的是 widget 重建 + `PkProgressBar` 的 ticker 重启
/// （108 实测：进度条改 `immediate` 后 copy 4,522 → 3,968 ms，−554 ms）。
///
/// 所以这组测试锁的是「**逐次同步转发**」：将来若有人手滑把合并加回来，
/// 或者把 `_notifyProgress` 改成异步，这里会红。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_migration_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final controller = DownloadMigrationController.instance;

  var notified = 0;
  void onNotify() => notified++;

  setUp(() {
    notified = 0;
    controller.addListener(onNotify);
    controller.debugProgressNotifyCount = 0;
    controller.debugProgressReportCount = 0;
  });

  tearDown(() {
    controller.removeListener(onNotify);
  });

  test('每次 _notifyProgress 都同步转发（不合并、不延迟）', () async {
    notified = 0;
    for (var i = 0; i < 5; i++) {
      controller.debugNotifyProgressForTest();
    }
    // 107 的合并会让这里是 0；回退后必须立刻是 5。
    expect(notified, 5, reason: 'controller 层不合并，必须逐次同步通知');
    expect(controller.debugProgressReportCount, 5);
    expect(controller.debugProgressNotifyCount, 5);
  });

  test('跨 await 也是逐次转发（不存在「攒一批」的行为）', () async {
    notified = 0;
    for (var i = 0; i < 4; i++) {
      controller.debugNotifyProgressForTest();
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(notified, 4, reason: '每次调用都应立刻通知，不应有定时器攒批');
  });

  test('计数 seam 与真实通知次数一致（防「计数虚高」）', () async {
    notified = 0;
    controller.debugNotifyProgressForTest();
    controller.debugNotifyProgressForTest();
    expect(controller.debugProgressNotifyCount, 2);
    expect(notified, 2, reason: '计数器必须与监听器侧观测一致');
  });
}
