// ⚠️ 这个文件**不是**可运行的测试入口，它只做 re-export。
//
// `CircularIotToggle` 的 20 条用例已搬到 `test/circular_iot_toggle_test.dart`
// （与正式组件 `lib/components/circular_iot_toggle.dart` 同处置）。
//
// ## 为什么保留 re-export，而不是删掉或复制一份
//
// - 删掉：按旧路径 import 本文件的地方会突然编译失败；
// - 复制一份：两套用例各改各的，会描述两个不同版本的组件契约。
//
// ## ⚠️ 不能直接 `flutter test` 这个路径
//
// `export` 不重导出 `main`，所以 `flutter test test/ui_preview/ios_switch/ios_switch_test.dart`
// 会报 `Missing definition of main method`。**请改成**：
//
//     flutter test test/circular_iot_toggle_test.dart
//
// 本目录真正的可执行入口是 `preview.dart`（dart_live / flutter run 用，不是测试）。
library;

export '../../circular_iot_toggle_test.dart';
