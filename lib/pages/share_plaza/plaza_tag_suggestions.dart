import 'package:picakeep/tools/tags_translation.dart';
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

/// 读取宿主已经加载的原始标签和译文。

List<PlazaTagSuggestion> searchPlazaTagSuggestions(String query) {
  final term = query.toLowerCase().trim();
  if (term.isEmpty) return const [];
  final found = <PlazaTagSuggestion>[];
  for (final group in tagTranslations.entries) {
    for (final tag in group.value.entries) {
      if (!tag.key.toLowerCase().contains(term) &&
          !tag.value.toLowerCase().contains(term)) {
        continue;
      }
      found.add(PlazaTagSuggestion(
          name: tag.value.isEmpty ? tag.key : tag.value,
          source: tag.key,
          namespace: group.key,
          cn: tag.value));
      if (found.length == 20) return found;
    }
  }
  return found;
}
