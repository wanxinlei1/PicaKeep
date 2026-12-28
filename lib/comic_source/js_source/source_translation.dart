// 源声明文案的翻译：读取源自带的 `translation` 表并按当前界面语言查表。
//
// ## 这个文件解决什么
//
// venera 的 JS API 允许源在类里声明一张翻译表：
//
// ```javascript
// translation = {
//   'zh_CN': {'Refresh Domain List': '刷新域名列表', 'Custom Domain': '自定义域名'},
//   'zh_TW': {'Refresh Domain List': '刷新域名列表', 'Custom Domain': '自定義域名'},
// }
// ```
//
// 源里的**声明文案**（设置项标题 / 按钮文字 / 选项文本 / 错误消息）一律写英文，
// 由宿主在展示时按语言换成译文——这样同一个源文件能给多种语言用。本仓过去完全
// 没读这个字段，于是中文用户看到的是英文设置项（真机反馈：绅士漫畫的设置面板）。
//
// ## 为什么解析与查找分两层
//
// - **解析**在 `sources.dart`（安装期从引擎读，或装载期从 `.js` 文本静态补），
//   因为它要复用那里的 JS 字面量读取器；
// - **查找**在本文件：纯函数、只依赖 `Locale` 与翻译表，任何时候都能被 UI 调用，
//   不需要引擎、不需要磁盘。
//
// 这样 UI 层（`components/source_settings_list.dart`）只依赖这份纯逻辑，
// 不必为一次标题翻译把编辑器的生命周期牵扯进来。
//
// ## 查找顺序（与 venera `utils/translations.dart` 的 `ts()` 一致）
//
// 1. `语言_地区`（如 `zh_CN` / `zh_TW`）整张表；
// 2. 该 locale 表不存在时退到语言码（`zh` / `en`）；
// 3. 都没有、或表里没有这一条 → **原样返回**。
//
// ⚠️ 第 2 步是**整表**回退，不是逐条回退：venera 写的是
// `translations[key] ?? translations[lc]`，`??` 只在「整张表缺失」时生效。
// 如果 `zh_TW` 表存在但少了某一条，venera 显示原文而不是简体——这里保持同口径，
// 免得同一个源在两个 App 里显示不同文字，也避免把简体文案硬塞给繁体用户。

import 'package:flutter/widgets.dart' show Locale;
import 'package:picakeep/foundation/app.dart';

/// `locale → 原文 → 译文` 的翻译表（与 venera `translations` 字段同构）。
///
/// 顶层键是 locale 标识（`zh_CN` / `zh_TW` / `en`），内层是「源里的英文原文 →
/// 译文」。空表与 null 的语义不同：
/// - `null`：**不知道**（老索引没有这个字段，或静态解析失败）；
/// - `{}`：**明确没有**翻译表（新装源已确认，或源里写的是空对象）。
///
/// UI 对两者的处理相同（都显示原文），但索引升级层靠这个区别决定要不要再读一次
/// `.js` 文件——把「没有」记成 null 会让每次冷启动都白读几十个源文件。
typedef SourceTranslations = Map<String, Map<String, String>>;

/// 把 JS 侧读回的 `translation` 值规范化成 [SourceTranslations]。
///
/// 源的声明来自不可信的外部文件：locale 键可能是数字、内层值可能是函数 / 对象 /
/// null。这里只收「字符串键 → 字符串值」，其余整项丢弃。
///
/// 返回 null 表示**值不是对象**（调用方视为「不知道」）；返回空表表示对象里没有
/// 任何可用译文（明确没有）。
SourceTranslations? normalizeSourceTranslations(Object? raw) {
  if (raw is! Map) return null;
  final out = <String, Map<String, String>>{};
  for (final localeEntry in raw.entries) {
    final locale = '${localeEntry.key}'.trim();
    if (locale.isEmpty) continue;
    final table = localeEntry.value;
    if (table is! Map) continue;
    final strings = <String, String>{};
    for (final entry in table.entries) {
      final key = '${entry.key}';
      if (key.isEmpty) continue;
      final value = entry.value;
      // 只认字符串：把函数 / 对象 `toString()` 化会把 `_JSFunction` 之类的内部
      // 表示写进界面，比不翻译更糟。
      if (value is String) strings[key] = value;
    }
    if (strings.isNotEmpty) out[locale] = strings;
  }
  return out;
}

/// 当前 locale 对应的候选表键，按查找顺序排列：`zh_CN` → `zh`。
///
/// 地区码缺失时只给语言码；两段相同（`zh` + 空）时去重，避免重复查同一张表。
List<String> translationLocaleKeys(Locale locale) {
  final language = locale.languageCode.trim();
  if (language.isEmpty) return const <String>[];
  final country = locale.countryCode?.trim() ?? '';
  if (country.isEmpty) return <String>[language];
  return <String>['${language}_$country', language];
}

/// 用 [translations] 翻译 [text]；[locale] 缺省为当前界面语言（`App.locale`）。
///
/// 查不到时**原样返回**：源声明文案的绝大多数条目本来就没有译文，返回原文是
/// 唯一正确的行为（翻译表不是「必填映射」，是「可选覆盖」）。
String translateSourceTextInTable(
  SourceTranslations? translations,
  String text, {
  Locale? locale,
}) {
  if (translations == null || translations.isEmpty || text.isEmpty) {
    return text;
  }
  final target = locale ?? App.locale;
  // 整表回退（见文件头第 2 步说明）：找到第一张存在的表就只用它。
  Map<String, String>? table;
  for (final key in translationLocaleKeys(target)) {
    final candidate = translations[key];
    if (candidate != null) {
      table = candidate;
      break;
    }
  }
  final translated = table?[text];
  return (translated == null || translated.isEmpty) ? text : translated;
}

/// 翻译一段**源返回的错误消息**。
///
/// 与 [translateSourceTextInTable] 的区别：错误消息常常被宿主再包一层
/// （`执行源函数失败：JsSourceError: ... Custom domain is not set`），整串精确
/// 匹配永远命中不了，所以先在整串上查一次，命中就直接用；没命中再按译文表的键
/// 做**最长优先**的子串替换。
///
/// ## 为什么敢于做子串替换
///
/// 译文表的键是源作者自己写的**完整英文句子**（`Custom domain is not set`），
/// 不是单词；只在长度 ≥ 4 时才替换，避免 `Day` / `Week` 这种短词误伤正常句子。
/// 替换只影响展示，不改变抛错本身（源侧行为与日志原文都不动）——这一点很关键：
/// 翻译永远不该改变业务判断，只改变用户读到的那一句。
String translateSourceMessageInTable(
  SourceTranslations? translations,
  String message, {
  Locale? locale,
}) {
  if (translations == null || translations.isEmpty || message.isEmpty) {
    return message;
  }
  final exact = translateSourceTextInTable(translations, message, locale: locale);
  if (exact != message) return exact;
  final target = locale ?? App.locale;
  Map<String, String>? table;
  for (final key in translationLocaleKeys(target)) {
    final candidate = translations[key];
    if (candidate != null) {
      table = candidate;
      break;
    }
  }
  if (table == null || table.isEmpty) return message;
  final keys = table.keys.where((k) => k.length >= 4).toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  var result = message;
  for (final key in keys) {
    if (!result.contains(key)) continue;
    final translated = table[key];
    if (translated == null || translated.isEmpty) continue;
    result = result.replaceAll(key, translated);
  }
  return result;
}
