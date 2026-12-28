/// 探索页缓存策略（新布局 `settings[143]`；旧布局 `settings[175]`）的纯 Dart
/// 定义与归一化。
///
/// 三档语义由用户裁决：
/// * [exploreCachePolicyOff] `'0'`：每次离开页面即销毁重建（与改动前逐字节一致，默认档）；
/// * [exploreCachePolicySession] `'1'`：本次应用运行期间保持已访问的源与入口，切换不重拉；
/// * [exploreCachePolicyPersistent] `'2'`：跨重启保持（由 010 计划接上，本档在 009 内等同 `'1'`）。
///
/// 本文件**不引 `base.dart`、不引网络**（只依赖 `foundation` 的 `ValueNotifier`）：
/// 这样它能在测试里独立验证归一化，也能被 `Appdata.readSettings` /
/// `readDataFromJson` 两条路径共用同一个函数（漏接一处就会出现"导入后不生效"，
/// 是本项目踩过的坑）。
library;

import 'package:flutter/foundation.dart' show ValueNotifier;

/// 探索页缓存策略在 `settings` 数组中的下标（新布局 143；旧布局 175）。
///
/// 旧布局「0..174 已用、本项 175、其后还有 176/177(保留)/178/179 以及 06 的 180」
/// 的追加式取号说明已随 18 计划槽位重排失效：新布局按 14 个模块段分区，探索与
/// 搜索段为 143..145（在用 143，预留 144..145），新槽只能占本段预留位，不得插队
/// （见 `settings_layout_map.dart`）。
const int exploreCachePolicySettingIndex = 143;

/// 关闭：与改动前一致（切走即销毁重建）。
const String exploreCachePolicyOff = '0';

/// 本次应用会话内保持。
const String exploreCachePolicySession = '1';

/// 重启后仍保持（本计划内行为等同 [exploreCachePolicySession]，由 010 落地真实行为）。
const String exploreCachePolicyPersistent = '2';

/// 把任意值归一到 `'0'` / `'1'` / `'2'`；非法值回落 [exploreCachePolicyOff]。
///
/// 只做**精确**匹配：`'1 '`（带空格）、`'true'`、`null`、越界值一律回落 `'0'`，
/// 避免脏数据把默认（不改变现有体验）状态意外打开。
String normalizeExploreCachePolicy(String? raw) {
  switch (raw) {
    case exploreCachePolicySession:
      return exploreCachePolicySession;
    case exploreCachePolicyPersistent:
      return exploreCachePolicyPersistent;
    default:
      return exploreCachePolicyOff;
  }
}

/// 保活是否生效：档位 `'1'` 与 `'2'` 都算。
///
/// 档位 `'2'` 在本计划内**刻意**与 `'1'` 同行为（跨重启由 010 接上），此处
/// 不做区分，以免出现"选了三档却有一档什么都不做"的空档。
bool exploreCachePolicyKeepsAlive(String? policy) =>
    normalizeExploreCachePolicy(policy) != exploreCachePolicyOff;

/// 档位变更广播。
///
/// 探索页现在是**保活**的：改完设置从设置页返回时它不会重建，不通知就会出现
/// "改了档位但这一轮不生效、要等下次进探索页"。
///
/// 为什么不用 `App.displaySettingsVersion`：那条通道的语义是"显示类设置变了，
/// 受影响页面重算外观"，订阅者会重排列表与卡片；本档位只影响**会话是否丢弃**，
/// 语义不同，混用会让探索页在无关的显示设置变更时也走一遍上下文核对。
///
/// 刻意只用一个自增计数（与项目既有做法一致），不引入新的全局状态框架。
final ValueNotifier<int> exploreCachePolicyVersion = ValueNotifier<int>(0);

/// 设置页改完档位后调用。
void notifyExploreCachePolicyChanged() {
  exploreCachePolicyVersion.value++;
}
