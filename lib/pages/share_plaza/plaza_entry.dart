import 'dart:convert';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/declarative_identity.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/favorite_source_id.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_detail_recommendation.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/foundation/venera_match_source_key.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/picacg_network/picacg_brief_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'plaza_store.dart';

const Set<String> _nonOnlineKeys = {
  'local_album',
  'local_archive',
  'venera_import',
  'other',
  'unknown',
};

String _cleanSingleLine(String raw, int maxRunes) {
  final folded = raw.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]+'), ' ').trim();
  if (folded.runes.length <= maxRunes) return folded;
  return String.fromCharCodes(folded.runes.take(maxRunes)).trim();
}

List<String> _cleanList(Iterable<String> raw, int maxCount, int maxRunes) {
  final seen = <String>{};
  final out = <String>[];
  for (final s in raw) {
    final clean = _cleanSingleLine(s, maxRunes);
    if (clean.isEmpty || !seen.add(clean)) continue;
    out.add(clean);
    if (out.length >= maxCount) break;
  }
  return out;
}

String _normalizeSourceKey(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed == 'Komiic') return 'komiic';
  if (trimmed == 'htManga') return 'htmanga';
  if (trimmed == 'copyManga') return 'copy_manga';
  if (trimmed.startsWith('custom_') &&
      !trimmed.startsWith('custom_js_') &&
      ComicSource.find(trimmed) == null &&
      !DeclarativeSources.runtimes.containsKey(trimmed)) {
    final resolved = resolveVeneraDetailSourceKey(trimmed);
    if (resolved != null && resolved.isNotEmpty) return resolved;
  }
  return trimmed;
}

String _resolveSourceDisplayName(String key, String fallback) {
  final raw = fallback.trim();
  // Venera 迁移记录常把 sourceName 写成 sourceKey，优先翻译成可读站点名。
  if (raw.isEmpty || raw == key || raw.startsWith('custom_')) {
    for (final type in DownloadType.values) {
      if (sourceKeyForDownloadType(type) == key) {
        return downloadTypeDisplayName(type);
      }
    }
    try {
      final found = ComicSource.find(key)?.name.trim() ?? '';
      if (found.isNotEmpty) return found;
    } catch (_) {}
  }
  return raw.isNotEmpty ? raw : key;
}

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
  final normalizedKey = _normalizeSourceKey(key);
  final normalizedId = id.trim();
  final identity = {'sourceKey': normalizedKey, 'sourceComicId': normalizedId};
  final online = hasOnlineIdentity(identity) &&
      !_nonOnlineKeys.contains(normalizedKey) &&
      !normalizedId.startsWith('declarative:') &&
      !normalizedId.startsWith('js:') &&
      !normalizedId.startsWith('local_work::') &&
      !normalizedId.startsWith('local_download::') &&
      !normalizedId.startsWith('local_album::') &&
      !normalizedId.startsWith('local_archive::');
  // 收藏与下载没有单独的来源分类列。仅复用同一来源、同一作品尚未过期的详情，
  // 异步补全由 enrichPlazaEntryFromOnlineDetail / enrichSavedPlazaDraft 负责。
  final detail =
      online && const {'picacg', 'ehentai', 'pixiv'}.contains(normalizedKey)
          ? peekOnlineComicDetail(sourceKey: normalizedKey, target: normalizedId)
          : null;
  final rawCategories = _cleanList([
    ...categories,
    if (detail != null &&
        (normalizedKey == 'picacg' ||
            categories.every((s) => s.trim().isEmpty)))
      ...detail.sourceCategories,
  ], 128, 256);
  final rawTags = _cleanList([
    ...tags,
    if (detail != null)
      ...(normalizedKey == 'pixiv' ? detail.originalTags : detail.tags),
    if (normalizedKey == 'picacg') ...rawCategories,
  ], 512, 256);
  // 出现冲突时保留受限信号。缺少明确值不推断为安全。
  if (normalizedKey == 'pixiv' && detail != null) {
    final restriction = detail.sourceExtras['xRestrict'];
    final masked = detail.sourceExtras['isMasked'];
    if (restriction is int && (xRestrict == null || restriction != 0)) {
      xRestrict = restriction;
    }
    if (masked is bool && (isMasked == null || masked)) isMasked = masked;
  }
  final cleanTitle = _cleanSingleLine(title, 512);
  return {
    if (online)
      ...identity
    else ...{
      'sourceKey': '',
      'sourceComicId': '',
      'localId': plazaId(),
    },
    'title': cleanTitle.isNotEmpty
        ? cleanTitle
        : (normalizedId.isNotEmpty ? _cleanSingleLine(normalizedId, 512) : '未命名作品'),
    'author': _cleanSingleLine(author, 256),
    'sourceName': online
        ? _cleanSingleLine(_resolveSourceDisplayName(normalizedKey, sourceName), 100)
        : '仅本地',
    'sourceTags': rawTags,
    'sourceCategories': rawCategories,
    if (normalizedKey == 'pixiv' && xRestrict != null) 'xRestrict': xRestrict,
    if (normalizedKey == 'pixiv' && isMasked != null) 'isMasked': isMasked,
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
      (type == 'Komiic'.hashCode || type == 'komiic'.hashCode
          ? 'komiic'
          : type == 'pixiv'.hashCode
              ? 'pixiv'
              : null) ??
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
      key = _normalizeSourceKey(
        custom.startsWith('custom_') ? custom : 'custom_js_$custom',
      );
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

Map<String, dynamic> _decodeSourceRowJson(DownloadedItem comic) {
  final rawJson = comic.toJson();
  final sourceRow = rawJson['sourceRowJson'];
  if (sourceRow is String && sourceRow.isNotEmpty) {
    try {
      final decoded = jsonDecode(sourceRow);
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      return const {};
    }
  }
  return rawJson;
}

String _stripPrefix(String raw, String prefix) {
  final trimmed = raw.trim();
  if (trimmed.toLowerCase().startsWith(prefix.toLowerCase())) {
    return trimmed.substring(prefix.length).trim();
  }
  return trimmed;
}

/// 托管下载把真实记录保存在 `LocalLibraryComicItem.sourceRowJson`；
/// 解包具体子类后按来源提取在线身份，不再一刀切拒绝 `local_download::`
/// 或因含 `/` 的 URL 式 ID 被 `FavoriteItem.fromDownloadedItem` 回退成 `local_work::`。
PlazaJson plazaEntryFromDownload(DownloadedItem comic,
    {FavoriteItem? favorite}) {
  final metadata = _decodeSourceRowJson(comic);
  final wrappedLocal = comic is LocalLibraryComicItem ? comic : null;
  final concrete = restoreConcreteDownloadedRecordOf(comic) ?? comic;
  final title = (favorite?.name ?? comic.name).trim();
  final author = (favorite?.author ?? comic.subTitle).trim();
  final fallbackTags = favorite?.tags ?? comic.tags;

  final isTrulyLocal = comic is RemoteLibraryComicItem ||
      comic is RemoteLibraryRootItem ||
      comic.id.startsWith('local_album::') ||
      comic.id.startsWith('local_archive::') ||
      (wrappedLocal != null &&
          (wrappedLocal.isAlbum ||
              wrappedLocal.isArchiveItem ||
              (wrappedLocal.sourceRowJson == null &&
                  wrappedLocal.type == DownloadType.other))) ||
      (concrete is ScannedDownloadedComic &&
          (wrappedLocal == null || wrappedLocal.type == DownloadType.other));

  if (isTrulyLocal) {
    return _entry(
      key: '',
      id: '',
      title: title,
      author: author,
      sourceName: comic.sourceDisplayName,
      tags: fallbackTags,
    );
  }

  String key = '';
  String id = '';
  String sourceName = comic.sourceDisplayName;
  List<String> tags = fallbackTags;
  final categories = <String>[];
  int? xRestrict;
  bool? isMasked;

  final rawId = wrappedLocal != null && wrappedLocal.originalId.trim().isNotEmpty
      ? wrappedLocal.originalId.trim()
      : comic.id.trim();

  if (concrete is CustomDownloadedItem) {
    key = _normalizeSourceKey(concrete.sourceKey);
    id = concrete.comicId.trim();
    sourceName = concrete.sourceName.trim().isNotEmpty
        ? concrete.sourceName
        : comic.sourceDisplayName;
    if (key == 'pixiv') {
      tags = metadata['originalTags'] is List
          ? (metadata['originalTags'] as List).whereType<String>().toList()
          : const [];
      xRestrict = int.tryParse(metadata['xRestrict']?.toString() ?? '');
      isMasked = metadata['isMasked'] is bool ? metadata['isMasked'] : null;
    } else if (tags.isEmpty) {
      tags = concrete.tags;
    }
    if (id.isEmpty && !key.startsWith('custom_js_')) {
      final candidate = _stripPrefix(rawId, key);
      if (!candidate.startsWith('js_') && !candidate.startsWith('local_')) {
        id = candidate;
      }
    }
    final rawCats = metadata['categories'];
    if (rawCats is List) categories.addAll(rawCats.whereType<String>());
  } else if (concrete is DownloadedComic) {
    key = 'picacg';
    id = concrete.comicId.trim();
    if (id.isEmpty) id = _stripPrefix(rawId, 'picacg');
    categories.addAll(concrete.categories);
    tags = concrete.tagList.isNotEmpty ? concrete.tagList : fallbackTags;
  } else if (concrete is DownloadedGallery) {
    key = 'ehentai';
    final gallery = metadata['gallery'];
    final link = concrete.link.trim().isNotEmpty
        ? concrete.link.trim()
        : (gallery is Map ? gallery['link']?.toString().trim() ?? '' : '');
    id = onlineDetailCanonicalTarget('ehentai', link) ?? link;
    if (metadata['type'] is String) categories.add(metadata['type']);
    if (metadata['category'] is String) categories.add(metadata['category']);
    if (gallery is Map && gallery['type'] is String) {
      categories.add(gallery['type']);
    }
    tags = concrete.tagList.isNotEmpty ? concrete.tagList : fallbackTags;
  } else if (concrete is DownloadedJmComic) {
    key = 'jm';
    id = extractJmNumericId(
          concrete.comicId.trim().isNotEmpty ? concrete.comicId : rawId,
        ) ??
        '';
    tags = concrete.tagList.isNotEmpty ? concrete.tagList : fallbackTags;
  } else if (concrete is NhentaiDownloadedComic) {
    key = 'nhentai';
    id = extractNhentaiNumericId(
          concrete.comicID.trim().isNotEmpty ? concrete.comicID : rawId,
        ) ??
        '';
    tags = concrete.tagList.isNotEmpty ? concrete.tagList : fallbackTags;
  } else if (concrete is DownloadedHtComic) {
    key = 'htmanga';
    id = concrete.comicId.trim().isNotEmpty
        ? concrete.comicId.trim()
        : _stripPrefix(rawId, 'Ht');
    tags = concrete.tagList.isNotEmpty ? concrete.tagList : fallbackTags;
  } else if (concrete is DownloadedHitomiComic) {
    key = 'hitomi';
    id = concrete.comicId.trim().isNotEmpty
        ? concrete.comicId.trim()
        : _stripPrefix(rawId, 'hitomi');
    tags = concrete.tagList.isNotEmpty ? concrete.tagList : fallbackTags;
  } else {
    key = _normalizeSourceKey(
      (metadata['sourceKey'] ?? sourceKeyForDownloadType(comic.type))
          .toString(),
    );
    id = (metadata['comicId'] ?? metadata['comicID'] ?? '').toString().trim();
    if (id.isEmpty &&
        favorite != null &&
        !favorite.target.startsWith('local_work::') &&
        !favorite.target.startsWith('local_download::')) {
      id = favorite.target.trim();
    }
    if (metadata['categories'] is List) {
      categories.addAll((metadata['categories'] as List).whereType<String>());
    }
    if (key == 'pixiv') {
      tags = metadata['originalTags'] is List
          ? (metadata['originalTags'] as List).whereType<String>().toList()
          : const [];
      xRestrict = int.tryParse(metadata['xRestrict']?.toString() ?? '');
      isMasked = metadata['isMasked'] is bool ? metadata['isMasked'] : null;
    }
  }

  return _entry(
    key: key,
    id: id,
    title: title,
    author: author,
    sourceName: sourceName,
    tags: tags,
    categories: categories,
    xRestrict: xRestrict,
    isMasked: isMasked,
  );
}

typedef PlazaOnlineDetailFetcher = Future<OnlineComicDetailFetchResult>
    Function({required String sourceKey, required String target});

/// 判断草稿条目是否缺少分级/展示关键的在线元数据，适合后台或手动补全。
bool plazaEntryNeedsOnlineEnrichment(PlazaJson entry) {
  if (!hasOnlineIdentity(entry)) return false;
  final key = _normalizeSourceKey(entry['sourceKey']?.toString() ?? '');
  final categories = plazaStrings(entry['sourceCategories']);
  final tags = plazaStrings(entry['sourceTags']);
  final author = entry['author']?.toString().trim() ?? '';
  if (key == 'picacg' || key == 'ehentai') {
    if (categories.isEmpty) return true;
  }
  if (key == 'pixiv') {
    if (entry['xRestrict'] == null || entry['isMasked'] == null || tags.isEmpty) {
      return true;
    }
  }
  return tags.isEmpty || author.isEmpty;
}

/// 复用统一详情能力补全公开元数据；断网/来源未启用/失败均返回 null，不阻塞草稿保存。
Future<PlazaJson?> enrichPlazaEntryFromOnlineDetail(
  PlazaJson entry, {
  PlazaOnlineDetailFetcher? fetcher,
}) async {
  if (!hasOnlineIdentity(entry)) return null;
  final key = _normalizeSourceKey(entry['sourceKey']?.toString() ?? '');
  final id = entry['sourceComicId']?.toString().trim() ?? '';
  if (key.isEmpty || id.isEmpty) return null;
  if (fetcher == null) {
    final source = ComicSource.find(key);
    if (source == null || !source.isEnabled) return null;
  }
  final result = fetcher != null
      ? await fetcher(sourceKey: key, target: id)
      : await fetchOnlineComicDetail(
          sourceKey: key,
          target: id,
          useCache: true,
        );
  final detail = result.detail;
  if (detail == null) return null;

  final updated = Map<String, dynamic>.from(entry);
  final title = updated['title']?.toString().trim() ?? '';
  final author = updated['author']?.toString().trim() ?? '';
  final fetchedTitle = detail.title?.trim() ?? '';
  final fetchedAuthor = detail.author?.trim() ?? '';
  if (title.isEmpty && fetchedTitle.isNotEmpty) {
    updated['title'] = _cleanSingleLine(fetchedTitle, 512);
  }
  if (author.isEmpty && fetchedAuthor.isNotEmpty) {
    updated['author'] = _cleanSingleLine(fetchedAuthor, 256);
  }
  final existingCats = plazaStrings(updated['sourceCategories']);
  final mergedCats = _cleanList([
    ...existingCats,
    ...detail.sourceCategories,
  ], 128, 256);
  updated['sourceCategories'] = mergedCats;

  final existingTags = plazaStrings(updated['sourceTags']);
  final mergedTags = _cleanList([
    ...existingTags,
    ...(key == 'pixiv' ? detail.originalTags : detail.tags),
    if (key == 'picacg') ...mergedCats,
  ], 512, 256);
  updated['sourceTags'] = mergedTags;

  if (key == 'pixiv') {
    final restriction = detail.sourceExtras['xRestrict'];
    final masked = detail.sourceExtras['isMasked'];
    final currentRestriction = updated['xRestrict'];
    final currentMasked = updated['isMasked'];
    if (restriction is int &&
        (currentRestriction == null ||
            (currentRestriction is int &&
                currentRestriction == 0 &&
                restriction != 0))) {
      updated['xRestrict'] = restriction;
    }
    if (masked is bool && (currentMasked == null || masked)) {
      updated['isMasked'] = masked;
    }
  }
  return updated;
}

/// 后台非阻塞补全已保存草稿的在线元数据；写回前重新读库避免覆盖用户并发编辑。
Future<int> enrichSavedPlazaDraft(
  PlazaStore store,
  String localId, {
  PlazaOnlineDetailFetcher? fetcher,
}) async {
  final snapshot = store.read(localId);
  if (snapshot == null) return 0;
  final candidates = plazaRows(snapshot['items'])
      .where(plazaEntryNeedsOnlineEnrichment)
      .toList();
  if (candidates.isEmpty) return 0;

  final enrichedByIdentity = <(String, String), PlazaJson>{};
  for (final item in candidates) {
    try {
      final enriched =
          await enrichPlazaEntryFromOnlineDetail(item, fetcher: fetcher);
      if (enriched != null) {
        enrichedByIdentity[(
          enriched['sourceKey'].toString(),
          enriched['sourceComicId'].toString(),
        )] = enriched;
      }
    } catch (_) {
      // 单条失败不影响其余条目补全或本地草稿可用性。
    }
  }
  if (enrichedByIdentity.isEmpty) return 0;

  final latest = store.read(localId);
  if (latest == null) return 0;
  var changed = 0;
  final mergedItems = <PlazaJson>[];
  for (final item in plazaRows(latest['items'])) {
    if (!hasOnlineIdentity(item)) {
      mergedItems.add(item);
      continue;
    }
    final key = (item['sourceKey'].toString(), item['sourceComicId'].toString());
    final enriched = enrichedByIdentity[key];
    if (enriched == null) {
      mergedItems.add(item);
      continue;
    }
    mergedItems.add({
      ...item,
      if ((item['title']?.toString().trim() ?? '').isEmpty)
        'title': enriched['title'],
      if ((item['author']?.toString().trim() ?? '').isEmpty)
        'author': enriched['author'],
      'sourceCategories': _cleanList([
        ...plazaStrings(item['sourceCategories']),
        ...plazaStrings(enriched['sourceCategories']),
      ], 128, 256),
      'sourceTags': _cleanList([
        ...plazaStrings(item['sourceTags']),
        ...plazaStrings(enriched['sourceTags']),
      ], 512, 256),
      if (enriched.containsKey('xRestrict'))
        'xRestrict': item['xRestrict'] is int && item['xRestrict'] != 0
            ? item['xRestrict']
            : enriched['xRestrict'],
      if (enriched.containsKey('isMasked'))
        'isMasked': item['isMasked'] == true ? true : enriched['isMasked'],
    });
    changed++;
  }
  if (changed == 0) return 0;
  latest['items'] = mergedItems;
  store.save(latest);
  return changed;
}
