/// 清单标签面板的「标签库建议」示例表。
///
/// 真实实现应读取本地搜索同款 tag 表与中文翻译表；预览里放一小份贴合的
/// 片段，展示「搜索 → 点添加 → 归入当前分组」的交互。标签的 [name] 是实际
/// 写入清单 tags 的值；[source] / [cn] 只用于建议行展示与搜索匹配。
library;

import 'package:flutter/foundation.dart';

@immutable
class PlazaTagSuggestion {
  const PlazaTagSuggestion({
    required this.name,
    required this.source,
    required this.namespace,
    this.cn = '',
    this.aliases = const <String>[],
  });

  /// 实际加入清单标签的值（与固定词表同一口径，如「萝莉」「夏日祭」）。
  final String name;

  /// 标签表里的原始值（多为英文，如 lolicon / summer festival）。
  final String source;

  /// 标签命名空间（tags / female / ...），用于建议行副标题。
  final String namespace;

  /// 中文译文；与 [source] 不同时在建议行并排显示。
  final String cn;

  /// 额外可搜索的别名。
  final List<String> aliases;
}

String plazaTagNamespaceLabel(String namespace) => switch (namespace) {
      'tags' => '标签',
      'female' => '女性',
      'male' => '男性',
      'parody' => '原作',
      'character' => '角色',
      'circle' => '社团',
      'artist' => '画师',
      'author' => '作者',
      'event' => 'Comiket 场次',
      'category' => '分类',
      'language' => '语言',
      _ => namespace,
    };

/// 演示用标签库片段：覆盖 XP 向 / 题材 / 形式 / 氛围 / 场景常见标签。
const List<PlazaTagSuggestion> kPlazaTagSuggestions = <PlazaTagSuggestion>[
  // XP 向
  PlazaTagSuggestion(
    name: '萝莉',
    source: 'lolicon',
    cn: '萝莉',
    namespace: 'tags',
    aliases: <String>['loli', '蘿莉'],
  ),
  PlazaTagSuggestion(
    name: '巨乳萝莉',
    source: 'oppai loli',
    cn: '巨乳萝莉',
    namespace: 'tags',
  ),
  PlazaTagSuggestion(
    name: '低存在萝莉',
    source: 'low lolicon',
    cn: '低存在萝莉',
    namespace: 'tags',
  ),
  PlazaTagSuggestion(
      name: '兽耳', source: 'kemonomimi', cn: '兽耳', namespace: 'tags'),
  PlazaTagSuggestion(name: '女仆', source: 'maid', cn: '女仆', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '制服', source: 'uniform', cn: '制服', namespace: 'tags'),
  PlazaTagSuggestion(
    name: '黑丝',
    source: 'black thighhighs',
    cn: '黑丝',
    namespace: 'tags',
  ),
  PlazaTagSuggestion(
      name: '病娇', source: 'yandere', cn: '病娇', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '扶她', source: 'futanari', cn: '扶她', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '触手', source: 'tentacles', cn: '触手', namespace: 'tags'),
  PlazaTagSuggestion(
    name: '女装',
    source: 'crossdressing',
    cn: '女装',
    namespace: 'tags',
  ),
  PlazaTagSuggestion(name: '人妻', source: 'milf', cn: '人妻', namespace: 'tags'),
  // 题材
  PlazaTagSuggestion(
      name: '异世界', source: 'isekai', cn: '异世界', namespace: 'tags'),
  PlazaTagSuggestion(
    name: '都市传说',
    source: 'urban legend',
    cn: '都市传说',
    namespace: 'tags',
  ),
  PlazaTagSuggestion(
      name: '仙侠', source: 'xianxia', cn: '仙侠', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '历史', source: 'historical', cn: '历史', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '推理', source: 'mystery', cn: '推理', namespace: 'tags'),
  // 形式
  PlazaTagSuggestion(
      name: '条漫', source: 'webtoon', cn: '条漫', namespace: 'tags'),
  PlazaTagSuggestion(name: '四格', source: '4koma', cn: '四格', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '竖屏', source: 'vertical', cn: '竖屏', namespace: 'tags'),
  // 氛围与节奏
  PlazaTagSuggestion(
      name: '虐心', source: 'heartbreaking', cn: '虐心', namespace: 'tags'),
  PlazaTagSuggestion(name: '搞笑', source: 'comedy', cn: '搞笑', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '温馨', source: 'heartwarming', cn: '温馨', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '致郁', source: 'depressing', cn: '致郁', namespace: 'tags'),
  PlazaTagSuggestion(name: '甜宠', source: 'fluff', cn: '甜宠', namespace: 'tags'),
  PlazaTagSuggestion(name: '电波', source: 'denpa', cn: '电波', namespace: 'tags'),
  // 场景 / 其他
  PlazaTagSuggestion(
    name: '夏日祭',
    source: 'summer festival',
    cn: '夏日祭',
    namespace: 'tags',
  ),
  PlazaTagSuggestion(name: '咖啡馆', source: 'cafe', cn: '咖啡馆', namespace: 'tags'),
  PlazaTagSuggestion(
      name: '图书馆', source: 'library', cn: '图书馆', namespace: 'tags'),
  PlazaTagSuggestion(name: '电车', source: 'train', cn: '电车', namespace: 'tags'),
  PlazaTagSuggestion(name: '海边', source: 'beach', cn: '海边', namespace: 'tags'),
  PlazaTagSuggestion(name: '樱花', source: 'sakura', cn: '樱花', namespace: 'tags'),
];

List<PlazaTagSuggestion> searchPlazaTagSuggestions(String query) {
  final String q = query.trim().toLowerCase();
  if (q.isEmpty) return const <PlazaTagSuggestion>[];
  return <PlazaTagSuggestion>[
    for (final PlazaTagSuggestion suggestion in kPlazaTagSuggestions)
      if (suggestion.name.toLowerCase().contains(q) ||
          suggestion.source.toLowerCase().contains(q) ||
          suggestion.cn.toLowerCase().contains(q) ||
          suggestion.aliases.any(
            (String alias) => alias.toLowerCase().contains(q),
          ))
        suggestion,
  ];
}
