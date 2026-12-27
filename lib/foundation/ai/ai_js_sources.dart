// 127 号计划 §127.2 A：AI 接入 JS 自定源的基础层（源身份 / 设置读写 / 集合计算）。
//
// 这里刻意把三个概念分开，后面的可见性层与工具层只读本文件的出口：
// 1. **JS 源身份**：`custom_js_<key>` 形态（[isAiJsSourceKey] / [jsKeyOfAiJsSource]）。
//    只认形态、不要求已安装或已选中——`normalizeAiSource` / `isSupportedAiSource`
//    用它在「不认识源」与「认识但当前不可用」之间分开，后者由工具层回具体原因。
// 2. **已安装且启用的 JS 源**（[aiAvailableJsSourceKeys]）：来自 `ComicSource`
//    注册表与来源启用配置；被停用或卸载的源即使还留在 194 里也不参与。
// 3. **给 AI 用的最终集合**（[aiActiveJsSourceKeys]）：能力开关 193=='1' 时
//    已选（194）∩ 可用；关闭或未选返回空。**关掉 193 不清空 194**，重新打开恢复
//    原选择；源临时停用也保留勾选记录，重新启用后自动恢复。
//
// 为什么选中集合存 sourceKey（`custom_js_<key>`）而不是裸 jsKey：AI 协议、对话
// 持久化、工具参数里的来源一律是 `ComicSource.key` 形态；存同一形态免去两套
// 表示来回转换，也避免不同来源体系（内置 / JS）混用同一字段时的二义性。
//
// 为什么读写都做容错：194 是用户可手改 / 导入 / 旧版本写坏的普通 JSON 槽；读失败
// 只应回退成「未选择」，不能让 AI 设置页或对话直接崩。
library;

import 'dart:convert';

import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/lookup.dart'
    show jsKeyOfSourceKey;
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/log.dart';

/// 该 sourceKey 是否是 AI 可用的 JS 源形态（`custom_js_<key>`，后缀非空）。
///
/// **只看形态**：不要求已安装、已启用或已被选中（那些由 [aiAvailableJsSourceKeys]
/// / [aiActiveJsSourceKeys] 负责）。大小写按原样保留：JS key 可以含大写，不能
/// 像内置源那样 `toLowerCase()`；前后空白先 trim（设置槽里可能出现手改空格）。
bool isAiJsSourceKey(String sourceKey) =>
    jsKeyOfSourceKey(sourceKey.trim()) != null;

/// `custom_js_wnacg` → `wnacg`；不是合法 JS 源形态返回 null。
///
/// 与 [isAiJsSourceKey] 同一口径（trim 后判前缀）。需要内置源/声明式源也不
/// 误判时用它，而不是 `startsWith('custom_')`（声明式源前缀是 `custom_`）。
String? jsKeyOfAiJsSource(String sourceKey) =>
    jsKeyOfSourceKey(sourceKey.trim());

/// 能力开关 193 是否开启：只有精确 `'1'` 算开，空串/脏值/缺项都算关。
///
/// 与其它能力开关（`isAiCapabilityEnabled` 的 `settings[idx] == '1'`）同口径；
/// 不传 [settings] 时读当前盘 [appdata.settings]（纯逻辑测试可直接注入数组）。
bool isAiJsSourceCapabilityEnabled([List<String>? settings]) =>
    (settings ?? appdata.settings)
        .elementAtOrNull(aiCapabilityJsSourceSettingIndex) ==
    '1';

/// 读取 194 里用户勾选的 JS 源 sourceKey（**不**看能力开关与源是否可用）。
///
/// 容错口径：
/// * 槽位缺失 / 空串 / JSON 非法 / 顶层不是数组 → 返回空列表（不抛错）；
/// * 数组里的非字符串元素忽略；字符串 trim 后为空、不是 `custom_js_<key>` 形态
///   （例如历史脏值或内置源 key）忽略；
/// * 按首次出现去重，保留原顺序与 key 大小写。落盘顺序由
///   [saveAiSelectedJsSourceKeys] 统一排序，读取端不强求有序。
List<String> loadAiSelectedJsSourceKeys([List<String>? settings]) {
  final raw = (settings ?? appdata.settings)
          .elementAtOrNull(aiJsSourceKeysSettingIndex)
          ?.trim() ??
      '';
  if (raw.isEmpty) return const <String>[];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const <String>[];
    return _normalizeSelectedJsSourceKeys(decoded.whereType<String>());
  } catch (error) {
    Log.warning('AI JS源', '读取已选 JS 源失败，按未选择处理：$error');
    return const <String>[];
  }
}

/// 保存 194：去空、去重、排序后写入 JSON 数组并落盘。
///
/// 排序让「同一组选择」无论从哪里勾选都得到相同槽值（避免无意义写盘与 diff
/// 噪声）；仅删除不存在的源不做过滤——可用性由 [aiActiveJsSourceKeys] 取交集，
/// 源临时停用/卸载期间仍保留用户的勾选记录。
///
/// 先改内存再 `appdata.updateSettings()`（与 `CustomSourceOrder.save` 同一模式）；
/// 落盘失败回滚槽值并 rethrow，调用方据此提示「保存失败」而不是假装成功。
/// 与当前槽值已一致时不写盘（避免每次打开面板都产生一次提交）。
Future<void> saveAiSelectedJsSourceKeys(Iterable<String> keys) async {
  final normalized = _normalizeSelectedJsSourceKeys(keys).toList()..sort();
  final encoded = jsonEncode(normalized);
  const index = aiJsSourceKeysSettingIndex;
  if (index >= appdata.settings.length) {
    throw StateError(
      '设置数组长度 ${appdata.settings.length} 不足，无法保存 AI 使用的 JS 源（布局未就绪）',
    );
  }
  if (appdata.settings[index] == encoded) return;
  final previous = appdata.settings[index];
  appdata.settings[index] = encoded;
  try {
    await appdata.updateSettings();
  } catch (error) {
    appdata.settings[index] = previous;
    rethrow;
  }
}

/// 当前**已安装且启用**的 JS 源 sourceKey（按源显示名、key 升序）。
///
/// 数据源是 `ComicSource.availableSources`（已注册 JS 源 ∧ `isEnabled`）；内置源与
/// 声明式源不在此列。JS 源不受 R18 可见性开关约束（`isSourceListed` 对非内置恒
/// true），所以这里不额外过 `isListed`。同名源由 `ComicSource` 注册层保证显示名
/// 唯一（见 `refreshJsSourceRegistrations`），排序仍以 key 兜底做到完全确定。
List<String> aiAvailableJsSourceKeys() {
  final entries = <({String key, String name})>[];
  final seen = <String>{};
  for (final source in ComicSource.availableSources) {
    final key = source.key.trim();
    if (!isAiJsSourceKey(key)) continue;
    if (!seen.add(key)) continue;
    entries.add((key: key, name: source.name));
  }
  entries.sort((a, b) {
    final byName = a.name.compareTo(b.name);
    return byName != 0 ? byName : a.key.compareTo(b.key);
  });
  return <String>[
    for (final entry in entries) entry.key,
  ];
}

/// **最终给 AI 用的 JS 源集合** = 能力开关开启 ∧ 已选 ∩ 可用。
///
/// 返回顺序即 [aiAvailableJsSourceKeys] 的顺序（源显示名、key 升序），供
/// `orderedAiSourceKeys()` / 工具 schema enum 稳定输出。开关关闭、未勾选或没有
/// 可用源都返回空列表（**不代表**清空了 194：选择记录保留，见文件头注释）。
List<String> aiActiveJsSourceKeys() {
  if (!isAiJsSourceCapabilityEnabled()) return const <String>[];
  final selected = loadAiSelectedJsSourceKeys().toSet();
  if (selected.isEmpty) return const <String>[];
  return <String>[
    for (final key in aiAvailableJsSourceKeys())
      if (selected.contains(key)) key,
  ];
}

/// 选中集合的归一化：trim、丢弃空串与非 JS 源形态、按首次出现去重、保留大小写。
List<String> _normalizeSelectedJsSourceKeys(Iterable<String> keys) {
  final seen = <String>{};
  final result = <String>[];
  for (final raw in keys) {
    final key = raw.trim();
    if (key.isEmpty) continue;
    if (!isAiJsSourceKey(key)) continue;
    if (!seen.add(key)) continue;
    result.add(key);
  }
  return result;
}
