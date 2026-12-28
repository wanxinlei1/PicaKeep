/// 卡片标签的「显示名」构造：输入源站原始标签，输出可直接喂给卡片的显示串。
///
/// 三条硬约束（执行时不得放宽）：
/// 1. **纯函数、无状态、不读 BuildContext**：调用方负责传 Locale，本函数不查
///    Localizations，也不自己触发翻译表加载（加载是调用方的生命周期职责）。
/// 2. **不修改入参**：`rawTags` 只读；返回值是新列表，绝不 in-place 改 `comic.tags`。
/// 3. **不引入新缓存层**：`displayOnlineTag` 内部已有 locale/词表revision/rawTag
///    三维缓存，这里再包一层只会造成「表更新了但外层缓存没清」的静默过期。
library;

import 'package:flutter/widgets.dart';
import 'package:picakeep/tools/tags_translation.dart';

/// 需要翻译的源（与 [displayOnlineTag] 内部判据保持一致）。
const Set<String> onlineCardTranslatedSources = {'ehentai', 'nhentai'};

/// 把源站原始标签序列映射成卡片显示名序列。
///
/// 翻译生效（中文界面 + EH/NH）时：逐项 trim、剔除空串、**按显示文本保序去重**；
/// 不翻译时（JM / Picacg / Komiic / Pixiv、以及任意非中文界面）逐字原样返回，
/// 不 trim、不去重、不剔空 —— 与改动前完全一致。
List<String> onlineCardTagLabels({
  required String sourceKey,
  required Iterable<String> rawTags,
  required Locale locale,
}) {
  final source = sourceKey.trim().toLowerCase();
  final translate = locale.languageCode.trim().toLowerCase() == 'zh' &&
      onlineCardTranslatedSources.contains(source);
  // ⚠️ 不翻译时必须**逐字原样返回**（含空串、重复项、首尾空白）：
  // JM / Picacg / Komiic / Pixiv 以及英文界面的表现必须与改动前**完全一致**。
  // "顺手去重去空"是行为变更，不是翻译，不允许在这里夹带。
  if (!translate) return List<String>.of(rawTags);

  final result = <String>[];
  final seen = <String>{};
  for (final raw in rawTags) {
    final value = raw.trim();
    if (value.isEmpty) continue;
    final display = displayOnlineTag(value, source, locale).trim();
    if (display.isEmpty) continue;
    // 保序去重按**显示文本**（不是按原始文本）：`male:nakadashi` 与
    // `female:nakadashi` 同译「中出」，按原始文本去重挡不住视觉重复。
    if (!seen.add(display)) continue;
    result.add(display);
  }
  return List<String>.unmodifiable(result);
}
