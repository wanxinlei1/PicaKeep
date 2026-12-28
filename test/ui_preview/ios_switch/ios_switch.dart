// ⚠️ 这里不再有实现：`CircularIotToggle` 已搬进正式组件目录。
//
// 2026-12-09 按 `docs/计划/round-01/93-计划-iOS圆形开关组件与交互预览.md` 搬迁：
// 组件本体在 `lib/components/circular_iot_toggle.dart`（只改了文件头注释，逻辑
// 一行没动）。本文件保留下来只是为了让**已登记的预览入口**与任何还在按旧路径
// import 的代码继续可用，内容改成 re-export。
//
// 为什么是 re-export 而不是「复制一份」或「自己实现一个转发类」：
//   复制会立刻产生两份实现，下一处修复只改一份，预览和业务页看到的就是两个
//   行为不同的开关；转发类则会让 `find.byType(CircularIotToggle)` 之类按类型
//   定位的代码认不出外层壳。re-export 的导出表与原文件完全相同（同一个类、
//   同样的公开符号），所以 `import 'ios_switch.dart'` 的老代码无需改动。
//
// 新代码请直接 `import 'package:picakeep/components/circular_iot_toggle.dart';`。
library;

export 'package:picakeep/components/circular_iot_toggle.dart';