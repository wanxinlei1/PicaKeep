// 自定源（JS 源）的**显示顺序**：一份顺序、两处页面共用、全局注册表同步。
//
// ## 为什么顺序要存在 settings 槽位里，而不是一个独立 prefs 字段
//
// 顺序是用户显式改过的产品设置，必须随「设置导出 / 导入」与布局迁移一起走。
// settings 是本应用唯一的位置寻址版本化数组（见 `settings_layout_map.dart`），
// 因此按 057 R12 的取号规则占用了一个**扩展槽**：编号 232，默认 `'[]'`
// （= 按安装顺序），布局 232 → 233、版本章 `'3'` → `'4'`（108 计划）。
// 为什么不用 221（漫画源派生 JSON）：那是派生槽，每次保存都会用数据模型整份
// 重新编码，不在模型里的字段会被静默清掉——顺序会凭空丢失（与 224 踩过的坑同型）。
//
// ## 为什么不放在每个源自己的安装记录里
//
// 顺序是「这一组源之间的相对次序」，不是单个源的属性：拆到 N 条安装记录里就
// 必然出现「A 说自己在 B 前、B 说自己在 A 前」或「新装源的次序没处放」。放在
// 一个数组槽里，顺序天然就是一份全序，两页读同一份、不可能不一致。
//
// ## 三条不变量（`apply` 的语义，必须永远成立）
//
// 1. **顺序里有、但源已卸载** → 跳过（不报错、不凭空造条目）；
// 2. **源存在、但顺序里没有**（新装的源 / 顺序从未设置过） → 按原相对顺序
//    追加到末尾。**新装的源绝不能因此消失**——这是最容易写错、后果最严重的一条；
// 3. **顺序为空** → 完全按原顺序返回（= 安装顺序），不引入任何隐式排序。
//
// 顺序只作用于 **JS 自定源**（`custom_js_<jsKey>`）：`apply` 用 `keyOf` 判定
// 哪些条目参与排序，返回 null 的条目（内置源、声明式源）保持原来的位置不动。
library;

import 'dart:convert';

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/log.dart';

/// 自定源显示顺序的 settings 槽位（第 233 项，扩展段 227..232 的末位）。
///
/// 登记方式见 `docs/架构/settings.md`「自定源显示顺序槽（232）」与 057 登记表：
/// 232 = 版本槽 226 之后、101 计划源仓库地址槽 231 的下一位；占用它要求版本章
/// 从 `'3'` 升到 `'4'`（布局变更），`lib/base.dart` 的默认数组同步补到 233 项。
///
/// ⚠️ 本常量必须与 `settings_layout_map.dart` 的 `kSettingsSlotCount` 对齐：
/// `test/settings_layout_map_test.dart` 会断言 `kSettingsSlotCount == 233` 且
/// 本槽落在扩展段内，改一处漏一处会被测试拦下。
const int kCustomSourceOrderSettingIndex = 232;

/// 自定源的显示顺序（元素是 **jsKey**，不带 `custom_js_` 前缀）。
///
/// 与 `JsSources.index` 的键一致：这样即使源被卸载又重装（`ComicSource.key`
/// 不变，但安装记录会被重写），顺序仍然对得上；也不受显示名后缀（同名源
/// `（2）`）影响。
///
/// ## 为什么所有 API 都是静态的
///
/// 顺序是全局唯一的一份偏好，不需要实例状态。页面与 `ComicSource` 注册层都
/// 直接读同一个槽位，天然不存在「两页各持一份、互不同步」的可能。
abstract final class CustomSourceOrder {
  /// 读取用户保存的顺序（jsKey 列表）。
  ///
  /// 以下情况一律返回空列表（= 安装顺序），**不抛错**：
  /// * 槽位为空串（从未设置过 / 默认值）；
  /// * JSON 解析失败、根不是数组（手改盘 / 旧版本写坏）；
  /// * 元素不是字符串 / 空白串（防御不可信输入）。
  ///
  /// 为什么脏值要回落而不是抛错：这是 UI 显示顺序，读失败只该退回安装顺序，
  /// 不该让漫画源页 / 账号页整页报错。
  static List<String> read() {
    try {
      const index = kCustomSourceOrderSettingIndex;
      if (index >= appdata.settings.length) return const <String>[];
      final raw = appdata.settings[index].trim();
      if (raw.isEmpty) return const <String>[];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>[];
      return _normalise(decoded.whereType<String>());
    } catch (error) {
      Log.warning('自定源排序', '读取顺序失败，按安装顺序显示：$error');
      return const <String>[];
    }
  }

  /// 保存顺序（jsKey 列表）。
  ///
  /// 先归一化（去空白 / 去空串 / 去重、保持首次出现顺序），再写槽位：
  /// * 与当前值相同则**不写盘**（避免每次进排序页都产生一次无意义提交）；
  /// * 内存先改、落盘失败回滚并抛出，由调用方提示——顺序保存失败不该假装成功
  ///   （用户会以为下次进来仍是自己排的）。
  static Future<void> save(List<String> jsKeys) async {
    final normalised = _normalise(jsKeys);
    const index = kCustomSourceOrderSettingIndex;
    if (index >= appdata.settings.length) {
      throw StateError('设置数组长度不足，无法保存自定源顺序（布局未就绪）');
    }
    // ⚠️ 必须逐项比较：Dart 的 `List ==` 是**恒等**比较，直接写
    // `read() == normalised` 永远为 false，会变成每次进入排序页都写一次盘。
    if (_sameOrder(read(), normalised)) return;
    final previous = appdata.settings[index];
    appdata.settings[index] = jsonEncode(normalised);
    try {
      await appdata.updateSettings();
    } catch (error) {
      appdata.settings[index] = previous;
      rethrow;
    }
  }

  /// 按用户保存的顺序返回 [items] 的新列表。
  ///
  /// * 只有 `keyOf(item)` 非 null 的条目参与排序；返回 null 的条目（内置源 /
  ///   声明式源）**位置不变**——本功能只排「自定源」，不能顺带改变内置源；
  /// * 顺序里有、但 [items] 里已经没有的 key → 跳过（已卸载）；
  /// * [items] 里有、但顺序里没有的 key → 按它们在 [items] 里的原相对顺序
  ///   追加到「参与排序的那一段」的末尾（新装源必须可见）；
  /// * 顺序为空 → 返回 [items] 的原顺序副本。
  ///
  /// 实现说明：先抽出参与排序的条目按用户顺序排好，再按**原来的下标**把排好的
  /// 条目写回同一个列表的对应位置——这样内置源与声明式源连位置都不用挪，
  /// 也不存在「重排后列表变短 / 变长」的可能。
  static List<T> apply<T>(List<T> items, String? Function(T item) keyOf) {
    if (items.isEmpty) return <T>[];
    // 参与排序的下标（保持升序，写回时一一对应）。
    final sortableIndexes = <int>[];
    final sortableItems = <T>[];
    for (var i = 0; i < items.length; i++) {
      if (keyOf(items[i]) == null) continue;
      sortableIndexes.add(i);
      sortableItems.add(items[i]);
    }
    if (sortableItems.isEmpty) return List<T>.of(items);

    final ordered = _orderSortable(sortableItems, keyOf);
    final result = List<T>.of(items);
    for (var i = 0; i < sortableIndexes.length; i++) {
      result[sortableIndexes[i]] = ordered[i];
    }
    return result;
  }

  /// 把参与排序的条目按用户顺序排好；未出现在顺序里的条目追加到末尾。
  ///
  /// 用 `remaining` 逐个摘取而不是建 map：既天然支持重复 key（防御不可信状态），
  /// 也保证「未出现过的条目按原相对顺序追加」不依赖 map 的迭代顺序。
  static List<T> _orderSortable<T>(List<T> items, String? Function(T) keyOf) {
    final order = read();
    if (order.isEmpty) return List<T>.of(items);
    final remaining = List<T>.of(items);
    final ordered = <T>[];
    for (final key in order) {
      final index = remaining.indexWhere((item) => keyOf(item) == key);
      // 顺序里有、源已卸载：跳过（不报错，也不影响其它源）。
      if (index < 0) continue;
      ordered.add(remaining.removeAt(index));
      if (remaining.isEmpty) break;
    }
    // 顺序里没有的（新装源）：按原相对顺序追加到末尾。
    ordered.addAll(remaining);
    return ordered;
  }

  /// 归一化：去首尾空白、丢弃空串、按首次出现去重。
  static List<String> _normalise(Iterable<String> values) {
    final seen = <String>{};
    final result = <String>[];
    for (final value in values) {
      final key = value.trim();
      if (key.isEmpty) continue;
      if (!seen.add(key)) continue;
      result.add(key);
    }
    return result;
  }

  /// 两份顺序是否逐项相同（Dart 的 `List ==` 是恒等比较，不能直接用）。
  static bool _sameOrder(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
