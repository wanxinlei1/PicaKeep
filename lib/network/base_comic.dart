abstract class BaseComic {
  const BaseComic();

  String get title;

  String get subTitle;

  String get cover;

  String get id;

  List<String> get tags;

  String get description;

  bool get enableTagsTranslation => false;

  /// JSON 序列化，供探索页快照持久化使用。
  /// 实现必须包含 `'kind'` 字段以便 [baseComicFromJson] 分发。
  Map<String, dynamic> toJson();
}

class CustomComic extends BaseComic {
  const CustomComic(
    this.title,
    this.subTitle,
    this.cover,
    this.id,
    this.tags,
    this.description,
    this.sourceKey,
  );

  CustomComic.fromJson(Map json, this.sourceKey)
      : title = json['title']?.toString() ?? '',
        subTitle = json['subTitle']?.toString() ?? '',
        cover = json['cover']?.toString() ?? '',
        id = json['id']?.toString() ?? '',
        tags = List<String>.from(json['tags'] ?? const <String>[]),
        description = json['description']?.toString() ?? '';

  @override
  final String title;

  @override
  final String subTitle;

  @override
  final String cover;

  @override
  final String id;

  @override
  final List<String> tags;

  @override
  final String description;

  final String sourceKey;

  @override
  Map<String, dynamic> toJson() => {
    'kind': sourceKey, // custom_ 前缀
    'title': title,
    'subTitle': subTitle,
    'cover': cover,
    'id': id,
    'tags': tags,
    'description': description,
    'sourceKey': sourceKey,
  };
}
