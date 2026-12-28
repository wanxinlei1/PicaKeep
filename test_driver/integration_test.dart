/// 078 §P1-3：`flutter drive` 的 driver 入口。
///
/// `integration_test` 的 A10 命令需要一个 driver 才能跑：
/// ```text
/// flutter drive --driver=test_driver/integration_test.dart \
///   --target=integration_test/xxh3_bench_test.dart -d <A10_SERIAL> --profile
/// ```
/// 少了这个文件，上面那条命令会直接报"driver not found"，基准无法在真机上执行。
///
/// ⚠️ 本文件只在临时副本里配合 `integration_test` dev 依赖使用；
/// 主工作树**不**加 `integration_test` 依赖（078 §P1-3 明确"不进入生产"）。
/// 因此这里用条件导入的写法会破坏 analyze，改用纯注释 + 标准模板：
/// 临时副本里把它恢复成
/// ```dart
/// import 'package:integration_test/integration_test_driver.dart';
/// Future<void> main() => integrationDriver();
/// ```
/// 即可（本文件当前形态是**占位**，不会被主工作树的测试引用）。
library;

import 'dart:io';

Future<void> main() async {
  stderr.writeln('这是 078 P1-3 的占位 driver：');
  stderr.writeln('临时副本里把本文件替换为 integrationDriver() 实现，');
  stderr.writeln('并只在临时 pubspec 的 dev_dependencies 加 integration_test。');
  stderr.writeln('主工作树不引入 integration_test 依赖（不进入生产）。');
  exitCode = 1;
}
