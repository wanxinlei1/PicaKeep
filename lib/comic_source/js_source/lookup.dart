// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// 按 sourceKey 找 JS 源运行时的统一入口。
//
// 77 号的六处接入点（探索 provider / 历史重开 / 列表项三处 / 探索页状态）都用
// 本文件加 fallback，**只在声明式查不到时才走这里**，保证声明式既有行为不变。

import 'sources.dart';
// JsSourceRecord 定义在 store.dart；Dart 的 import 不传递，须显式引入。
import 'store.dart';

/// JS 源在 ComicSource.key 中的前缀：`custom_js_` + 源内部 key。
///
/// 公开常量：接入点需要拼装或裁剪该前缀时不要各写一份字面量。
const String jsSourceKeyPrefix = 'custom_js_';

/// 已装载（建过引擎）的 JS 源运行时；没有则 null。
///
/// [prefixedSourceKey] 形如 `custom_js_jm`（ComicSource.key 的形态）。
///
/// 本函数**同步**返回，不等待引擎初始化 —— 77 号的接入点在同步代码路径上，
/// 不能因为首次使用而卡住 UI。运行时尚未建立时返回 null；调用方若需要它，
/// 应先 `await JsSources.runtimeFor(jsKey)` 预热，再回来取。
JsSourceRuntime? jsRuntimeFor(String prefixedSourceKey) {
  final jsKey = jsKeyOfSourceKey(prefixedSourceKey);
  if (jsKey == null) return null;
  return JsSources.runtimes[jsKey];
}

/// 把 `custom_js_jm` 还原成源内部 key `jm`；不是 JS 源前缀则返回 null。
///
/// 裸 key（`jm`）和 `custom_jm` 都不算：前缀必须完整匹配 `custom_js_`，
/// 剩余部分为空（`custom_js_`）同样返回 null。
String? jsKeyOfSourceKey(String prefixedSourceKey) {
  if (!prefixedSourceKey.startsWith(jsSourceKeyPrefix)) return null;
  final jsKey = prefixedSourceKey.substring(jsSourceKeyPrefix.length);
  return jsKey.isEmpty ? null : jsKey;
}

/// 该 sourceKey 是否是 JS 源（只看前缀，不要求已装载）。
bool isJsSourceKey(String prefixedSourceKey) =>
    jsKeyOfSourceKey(prefixedSourceKey) != null;

/// 取某个已安装源（不建引擎）的安装记录；没有则 null。
///
/// 只看 [JsSources.index]（`load()` 之后的索引），不建引擎、不触发加载：
/// 未安装或尚未 `load()` 时都返回 null。
JsSourceRecord? jsSourceRecordFor(String prefixedSourceKey) {
  final jsKey = jsKeyOfSourceKey(prefixedSourceKey);
  if (jsKey == null) return null;
  return JsSources.index[jsKey];
}