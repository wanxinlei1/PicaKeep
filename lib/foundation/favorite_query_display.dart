import 'package:picakeep/foundation/query_collections.dart';

/// 18 计划 §6.3 步骤 2.3：新布局索引 137（原旧 173）。
const favoriteQueryDisplayOrderSettingIndex = 137;

/// Field order only. This never sorts the collection or rewrites a query.
enum FavoriteQueryDisplayOrder {
  typeContentSource('type-content-source', '类型 - 内容 - 来源'),
  contentTypeSource('content-type-source', '内容 - 类型 - 来源'),
  sourceTypeContent('source-type-content', '来源 - 类型 - 内容');

  const FavoriteQueryDisplayOrder(this.value, this.label);
  final String value, label;
  static FavoriteQueryDisplayOrder fromValue(Object? value) =>
      values.where((order) => order.value == value).firstOrNull ??
      typeContentSource;
  static FavoriteQueryDisplayOrder fromSettings(List<String> settings) =>
      fromValue(settings.length > favoriteQueryDisplayOrderSettingIndex
          ? settings[favoriteQueryDisplayOrderSettingIndex]
          : null);

  String format(FavoriteQuery query, {FavoriteQueryMetadata? metadata}) {
    final facts = metadata ??
        QueryCollections.metadataFor(query.sourceKey, query.rawQuery);
    final type = facts?.typeLabel ?? '搜索词';
    final content = facts?.content ?? query.rawQuery;
    final source = query.sourceKey.isEmpty ? '未知来源' : query.sourceKey;
    return switch (this) {
      typeContentSource => '$type - $content - $source',
      contentTypeSource => '$content - $type - $source',
      sourceTypeContent => '$source - $type - $content',
    };
  }
}
