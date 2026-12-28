/// 全局测试配置：在**所有**用例跑之前做一次性的环境修正。
///
/// ## 为什么需要它
///
/// 104 把迁移进度通知改成「默认合并 15 ms」（`kUiCoalesceMsDefault = 15`）：
/// `report()` 不再同步 `notifyListeners()`，而是置脏 + 一次性定时器在 15 ms 后刷。
///
/// 这是**生产行为**，但对单测是破坏性的：大量用例写的是
/// 「调用 `report(...)` 之后**立刻**断言进度已变」——它们断的是同步契约，
/// 而合并把契约改成了异步。让这些用例各自去 `pump(15ms)` 既啰嗦又容易漏。
///
/// 所以在这里统一把合并关掉（`debugUiCoalesceMsOverride = 0`），
/// 让测试保持「同步通知」的确定性；**生产构建不受影响**（该 seam 只在测试里赋值）。
///
/// 需要验证合并本身行为的用例，在自己的 `setUp` 里显式设回 15 即可。
library;

import 'dart:async';

import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  MigrationTaskController.debugUiCoalesceMsOverride = 0;
  // 显式测试 allow guard：只让既有单测的根写照旧；merge/journal 判断仍生效。
  // 生产不调用此 API，未安装 provider 时 PixivLibrary 根写 fail-closed。
  PixivLibraryMergeGate.installTestAllowGuard();
  await testMain();
}
