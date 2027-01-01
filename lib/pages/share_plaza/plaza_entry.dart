import 'dart:convert';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/picacg_network/picacg_brief_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'plaza_store.dart';

/// 只拷贝公开来源元数据，不把封面、路径、来源响应或安装标识带进草稿。
PlazaJson _entry({
  required String key,
  required String id,
  required String title,
  required String author,
  required String sourceName,
  required List<String> tags,
  Iterable<String> categories = const [],
  int? xRestrict,
  bool? isMasked,
}) {
  final identity = {'sourceKey': key.trim(), 'sourceComicId': id.trim()};
  final online = hasOnlineIdentity(identity) &&
      !const {'local_album', 'other', 'unknown'}.contains(key) &&
      !id.startsWith('declarative:') &&
      !id.startsWith('js:');
  // 收藏没有单独的来源分类列。仅复用同一来源、同一作品尚未过期的详情，
  // 不补发请求、不持久化原始响应。旧缓存或纯本地条目仍按缺失处理。
  final detail = online && const {'picacg', 'ehentai', 'pixiv'}.contains(key)
      ? peekOnlineComicDetail(sourceKey: key, target: id)
      : null;
  final rawCategories = categories.where((s) => s.trim().isNotEmpty).toSet();
  if (detail != null && (key == 'picacg' || rawCategories.isEmpty)) {
    rawCategories
        .addAll(detail.sourceCategories.where((s) => s.trim().isNotEmpty));
  }
  final rawTags = {
    ...tags,
    if (detail != null) ...(key == 'pixiv' ? detail.originalTags : detail.tags),
    if (key == 'picacg') ...rawCategories,
  };
  // 出现冲突时保留受限信号。缺少明确值不推断为安全。
  if (key == 'pixiv' && detail != null) {
    final restriction = detail.sourceExtras['xRestrict'];
    final masked = detail.sourceExtras['isMasked'];
    if (restriction is int && (xRestrict == null || restriction != 0)) {
      xRestrict = restriction;
    }
    if (masked is bool && (isMasked == null || masked)) isMasked = masked;
  }
  return {
    if (online)
      ...identity
    else ...{
      'sourceKey': '',
      'sourceComicId': '',
      'localId': plazaId(),
    },
    'title': title,
    'author': author,
    'sourceName': online ? sourceName : '仅本地',
    'sourceTags': rawTags.toList(),
    'sourceCategories': rawCategories.toList(),
    if (key == 'pixiv' && xRestrict != null) 'xRestrict': xRestrict,
    if (key == 'pixiv' && isMasked != null) 'isMasked': isMasked,
    'userTags': <String>[],
    'userNote': '',
  };
}

/// 在线条目直接读取原始标签和来源字段，不借用 UI 的翻译文本或本地收藏类型。
PlazaJson plazaEntryFromOnline(ComicSource source, BaseComic comic) {
  return _entry(
    key: source.key,
    id: comic.id,
    title: comic.title,
    author: comic.subTitle,
    sourceName: source.name,
    tags: comic is PixivComicBrief ? comic.originalTags : comic.tags,
    categories: switch (comic) {
      EhGalleryBrief() => [comic.type],
      PicacgComicItemBrief() => comic.categories,
      _ => const [],
    },
    xRestrict: comic is PixivComicBrief ? comic.xRestrict : null,
    isMasked: comic is PixivComicBrief ? comic.isMasked : null,
  );
}

/// 本地收藏只保留了来源类型和 target。自定义源优先读宿主包装的原始 key，
/// 不能把 JS 的同名站点误当内置来源，也不从标题或封面猜来源。
PlazaJson plazaEntryFromFavorite(FavoriteItem item) {
  const domain = SourceTypeDomain.favorite;
  final type = item.type.key;
  final js = JsComicIdentity.parseTarget(item.target);
  final declared = parseDeclarativeReference(item.target);
  var key = js?.sourceKey ??
      ComicSourceTypeRegistry.builtinSourceKeyOf(domain, type) ??
      ComicSourceTypeRegistry.jsPrefixedSourceKeyForBareHash(type);
  if (declared != null) {
    key = null;
    for (final source in DeclarativeSources.runtimes.entries) {
      if (source.value.installationId == declared.installationId &&
          source.key.hashCode == type) {
        key = source.key;
        break;
      }
    }
  } else if (key == null) {
    final custom = ComicSourceTypeRegistry.sourceKeyOf(domain, type);
    if (custom != null && custom.isNotEmpty) {
      key = custom.startsWith('custom_') ? custom : 'custom_js_$custom';
    }
  }
  return _entry(
    key: key ?? '',
    id: js?.comicId ?? declared?.comicId ?? item.target,
    title: item.name,
    author: item.author,
    sourceName: item.type.name,
    // 收藏里的 Pixiv 标签可能已翻译，不能把它们当作原始标签。
    tags: key == 'pixiv' ? const [] : item.tags,
  );
}

/// 托管下载把下载记录的来源身份保存在 sourceRowJson。损坏或缺失时只用
/// 确实存在的来源字段，尤其不采用 FavoriteType 的历史默认值 picacg。
PlazaJson plazaEntryFromDownload(DownloadedItem comic,
    {FavoriteItem? favorite}) {
  final item =
      favorite ?? FavoriteItem.fromDownloadedItem(comic, coverPath: '');
  var metadata = comic.toJson();
  final sourceRow = metadata['sourceRowJson'];
  if (sourceRow is String && sourceRow.isNotEmpty) {
    try {
      final decoded = jsonDecode(sourceRow);
      if (decoded is PlazaJson) metadata = decoded;
    } on FormatException {
      metadata = {};
    }
  }
  var key = (metadata['sourceKey'] ?? sourceKeyForDownloadType(comic.type))
      .toString()
      .trim();
  if (key == 'Komiic') key = 'komiic';
  final id = (metadata['comicId'] ?? item.target).toString().trim();
  if (comic is RemoteLibraryComicItem ||
      comic is RemoteLibraryRootItem ||
      comic.id.startsWith('local_work::') ||
      comic.id.startsWith('local_download::') ||
      item.target.startsWith('local_work::') ||
      item.target.startsWith('local_download::') ||
      (comic.type == DownloadType.other && metadata['comicId'] == null)) {
    key = '';
  }
  final categories = metadata['categories'];
  final gallery = metadata['gallery'];
  return _entry(
    key: key,
    id: id,
    title: item.name,
    author: item.author,
    sourceName: comic.sourceDisplayName,
    tags: key != 'pixiv'
        ? item.tags
        : metadata['originalTags'] is List
            ? (metadata['originalTags'] as List).whereType<String>().toList()
            : const [],
    categories: [
      if (categories is List) ...categories.whereType<String>(),
      if (key == 'ehentai') ...[
        if (metadata['type'] is String) metadata['type'],
        if (metadata['category'] is String) metadata['category'],
        if (gallery is Map && gallery['type'] is String) gallery['type'],
      ],
    ],
    xRestrict: int.tryParse(metadata['xRestrict']?.toString() ?? ''),
    isMasked: metadata['isMasked'] is bool ? metadata['isMasked'] : null,
  );
}
