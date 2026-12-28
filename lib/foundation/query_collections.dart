import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';

class FavoriteQuery {
  const FavoriteQuery(this.storedValue, this.sourceKey, this.rawQuery);
  final String storedValue, sourceKey, rawQuery;
  ComicSource? get source => ComicSource.find(sourceKey);
  static String canonicalSource(String key) =>
      const {
        'Picacg': 'picacg',
        'EHentai': 'ehentai',
        'E-Hentai': 'ehentai',
        'JMComic': 'jm',
        'JmComic': 'jm',
        'Nhentai': 'nhentai',
        'NHentai': 'nhentai',
        'Pixiv': 'pixiv',
        'Komiic': 'komiic',
        'Hitomi': 'hitomi',
        'HtManga': 'htmanga'
      }[key] ??
      key;
  static FavoriteQuery parse(String value) {
    final colon = value.indexOf(':');
    return colon < 1
        ? FavoriteQuery(value, '', value)
        : FavoriteQuery(value, canonicalSource(value.substring(0, colon)),
            value.substring(colon + 1));
  }
}

enum FavoriteQueryKind { query, author, tag }

/// Optional display facts captured at the actual tag action. They never
/// participate in search identity or change the executable raw query.
class FavoriteQueryMetadata {
  const FavoriteQueryMetadata(
      {required this.kind, required this.content, this.namespace = ''});
  final FavoriteQueryKind kind;
  final String content, namespace;
  String get typeLabel => switch (kind) {
        FavoriteQueryKind.query => '搜索词',
        FavoriteQueryKind.author => '作者',
        FavoriteQueryKind.tag => const {
              '标签': '标签',
              'tag': '标签',
              'tags': '标签',
              'female': '女性',
              'male': '男性',
              'language': '语言',
              'parody': '作品',
              'character': '角色',
              'group': '团队',
              'artist': '作者',
              'author': '作者',
              '作者': '作者',
              'category': '分类',
              '分类': '分类',
              'mixed': '混合',
              'other': '其他',
              'reclass': '分类',
            }[namespace.toLowerCase()] ??
            (namespace.isEmpty ? '标签' : namespace),
      };
  Map<String, String> toJson() =>
      {'kind': kind.name, 'content': content, 'namespace': namespace};
  static FavoriteQueryMetadata? fromJson(Object? value) {
    if (value is! Map ||
        value['content'] is! String ||
        (value['content'] as String).trim().isEmpty ||
        (value['namespace'] != null && value['namespace'] is! String)) {
      return null;
    }
    final kind = FavoriteQueryKind.values
        .where((kind) => kind.name == value['kind'])
        .firstOrNull;
    return kind == null
        ? null
        : FavoriteQueryMetadata(
            kind: kind,
            content: value['content'] as String,
            namespace: value['namespace'] as String? ?? '');
  }
}

/// One durable owner for the legacy favoriteTags and blockingKeyword keys.
/// Each write changes one collection, serializes, then publishes; failures leave
/// visible state intact. Search history has its own key and cannot overwrite it.
class QueryCollections {
  static const metadataPreferenceKey = 'favoriteQueryMetadata';
  static final changes = ValueNotifier<int>(0);
  static final historyChanges = ValueNotifier<int>(0);
  static Future<void>? _tail;
  static String metadataIdentity(String sourceKey, String rawQuery) =>
      jsonEncode([FavoriteQuery.canonicalSource(sourceKey), rawQuery]);
  static FavoriteQueryMetadata? metadataFor(
          String sourceKey, String rawQuery) =>
      favorites.any((query) =>
              query.sourceKey == FavoriteQuery.canonicalSource(sourceKey) &&
              query.rawQuery == rawQuery)
          ? appdata.favoriteQueryMetadata[metadataIdentity(sourceKey, rawQuery)]
          : null;
  static Map<String, FavoriteQueryMetadata> decodeMetadata(
      Iterable<String> serialized,
      {bool strict = false}) {
    final result = <String, FavoriteQueryMetadata>{};
    for (final encoded in serialized) {
      try {
        final value = jsonDecode(encoded);
        final metadata = FavoriteQueryMetadata.fromJson(value);
        if (value is! Map ||
            value['sourceKey'] is! String ||
            (value['sourceKey'] as String).isEmpty ||
            value['rawQuery'] is! String ||
            metadata == null) {
          throw const FormatException('查询收藏元数据无效');
        }
        result[metadataIdentity(
                value['sourceKey'] as String, value['rawQuery'] as String)] =
            metadata;
      } catch (_) {
        if (strict) throw const FormatException('查询收藏元数据无效');
      }
    }
    return result;
  }

  static Map<String, FavoriteQueryMetadata> metadataForFavorites(
      Map<String, FavoriteQueryMetadata> metadata, Iterable<String> favorites) {
    final identities = favorites
        .map(FavoriteQuery.parse)
        .map((query) => metadataIdentity(query.sourceKey, query.rawQuery))
        .toSet();
    return Map.fromEntries(
        metadata.entries.where((entry) => identities.contains(entry.key)));
  }

  static List<String> encodeMetadata(
          Map<String, FavoriteQueryMetadata> values) =>
      [
        for (final entry in values.entries)
          jsonEncode({
            'sourceKey': (jsonDecode(entry.key) as List)[0],
            'rawQuery': (jsonDecode(entry.key) as List)[1],
            ...entry.value.toJson(),
          })
      ];
  static Future<void> _write(
      SharedPreferences prefs, Map<String, List<String>> values) async {
    final before = {
      for (final key in values.keys) key: prefs.getStringList(key)
    };
    try {
      for (final entry in values.entries) {
        if (!await prefs.setStringList(entry.key, entry.value)) {
          throw StateError('查询数据保存失败');
        }
      }
    } catch (_) {
      for (final entry in before.entries) {
        try {
          if (entry.value == null) {
            await prefs.remove(entry.key);
          } else {
            await prefs.setStringList(entry.key, entry.value!);
          }
        } catch (_) {/* Preserve the original persistence error. */}
      }
      rethrow;
    }
  }

  static List<FavoriteQuery> get favorites {
    final identities = <Object>{};
    final result = <FavoriteQuery>[];
    for (final stored in appdata.favoriteTags) {
      final query = FavoriteQuery.parse(stored);
      if (identities.add((query.sourceKey, query.rawQuery))) result.add(query);
    }
    return result;
  }

  static Future<T> _serial<T>(Future<T> Function() action) {
    final result = (_tail ?? Future<void>.value()).then((_) => action());
    final settled =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _tail = settled;
    settled.then((_) {
      if (identical(_tail, settled)) _tail = null;
    });
    return result;
  }

  static Future<void> editHistory(void Function(List<String>) edit) =>
      _serial(() async {
        final next = List<String>.from(appdata.searchHistory);
        edit(next);
        final prefs = await SharedPreferences.getInstance();
        await _write(prefs, {'search': next});
        appdata.searchHistory
          ..clear()
          ..addAll(next);
        historyChanges.value++;
      });
  static Future<void> persistAppdata(Appdata owner) => _serial(() async {
        final prefs = await SharedPreferences.getInstance();
        await _write(prefs, {
          'search': List.of(owner.searchHistory),
          'favoriteTags': owner.favoriteTags.toList(),
          metadataPreferenceKey: encodeMetadata(metadataForFavorites(
              owner.favoriteQueryMetadata, owner.favoriteTags)),
          'blockingKeyword': List.of(owner.blockingKeyword)
        });
        historyChanges.value++;
        changes.value++;
      });
  static Future<bool> addFavorite(String sourceKey, String rawQuery,
          {FavoriteQueryMetadata? metadata}) =>
      _serial(() async {
        final raw = rawQuery;
        if (raw.trim().isEmpty || sourceKey.isEmpty) {
          throw const FormatException('请选择来源并输入非空搜索词');
        }
        final key = FavoriteQuery.canonicalSource(sourceKey);
        final exists =
            favorites.any((q) => q.sourceKey == key && q.rawQuery == raw);
        final nextMetadata = metadataForFavorites(
            appdata.favoriteQueryMetadata, appdata.favoriteTags);
        if (metadata != null) {
          if (metadata.content.trim().isEmpty) {
            throw const FormatException('标签内容不能为空');
          }
          nextMetadata[metadataIdentity(key, raw)] = metadata;
        }
        if (exists && metadata == null) return false;
        final next = exists
            ? Set<String>.from(appdata.favoriteTags)
            : {...appdata.favoriteTags, '$key:$raw'};
        final prefs = await SharedPreferences.getInstance();
        await _write(prefs, {
          'favoriteTags': next.toList(),
          metadataPreferenceKey: encodeMetadata(nextMetadata)
        });
        appdata.favoriteTags = next;
        appdata.favoriteQueryMetadata = nextMetadata;
        changes.value++;
        return !exists;
      });
  static Future<void> removeFavorite(String? storedValue) => _serial(() async {
        final next = Set<String>.from(appdata.favoriteTags);
        if (storedValue == null) {
          next.clear();
        } else {
          final target = FavoriteQuery.parse(storedValue);
          next.removeWhere((value) {
            final candidate = FavoriteQuery.parse(value);
            return target.sourceKey.isEmpty
                ? value == storedValue
                : candidate.sourceKey == target.sourceKey &&
                    candidate.rawQuery == target.rawQuery;
          });
        }
        final prefs = await SharedPreferences.getInstance();
        final nextMetadata =
            metadataForFavorites(appdata.favoriteQueryMetadata, next);
        await _write(prefs, {
          'favoriteTags': next.toList(),
          metadataPreferenceKey: encodeMetadata(nextMetadata)
        });
        appdata.favoriteTags = next;
        appdata.favoriteQueryMetadata = nextMetadata;
        changes.value++;
      });
  static Future<bool> addBlocking(String keyword) => _serial(() async {
        final values = keyword
            .split(';')
            .map((w) => w.trim())
            .where((w) => w.isNotEmpty)
            .toList();
        final next = <String>{...appdata.blockingKeyword, ...values}.toList();
        if (next.length == appdata.blockingKeyword.length) return false;
        await _saveBlocking(next);
        return true;
      });
  static Future<void> removeBlocking(String keyword) => _serial(() async {
        final next = List<String>.from(appdata.blockingKeyword)
          ..remove(keyword);
        await _saveBlocking(next);
      });
  static Future<void> _saveBlocking(List<String> next) async {
    final prefs = await SharedPreferences.getInstance();
    await _write(prefs, {'blockingKeyword': next});
    appdata.blockingKeyword = next;
    changes.value++;
  }

  static Future<void> persistCurrent() => _serial(() async {
        final prefs = await SharedPreferences.getInstance();
        await _write(prefs, {
          'favoriteTags': appdata.favoriteTags.toList(),
          metadataPreferenceKey: encodeMetadata(metadataForFavorites(
              appdata.favoriteQueryMetadata, appdata.favoriteTags)),
          'blockingKeyword': List.of(appdata.blockingKeyword)
        });
        changes.value++;
      });
  static Future<Map<String, Object>> exportSnapshot() => _serial(() async {
        final prefs = await SharedPreferences.getInstance();
        return {
          'version': 2,
          'favoriteTags': prefs.getStringList('favoriteTags') ??
              appdata.favoriteTags.toList(),
          'blockingKeyword':
              prefs.getStringList('blockingKeyword') ?? appdata.blockingKeyword,
          metadataPreferenceKey: prefs.getStringList(metadataPreferenceKey) ??
              encodeMetadata(metadataForFavorites(
                  appdata.favoriteQueryMetadata, appdata.favoriteTags)),
        };
      });
  static Future<void> importSnapshot(Map snapshot) => _serial(() async {
        if (!const {1, 2}.contains(snapshot['version']) ||
            snapshot['favoriteTags'] is! List ||
            snapshot['blockingKeyword'] is! List ||
            (snapshot['favoriteTags'] as List).any((v) => v is! String) ||
            (snapshot['blockingKeyword'] as List).any((v) => v is! String)) {
          throw const FormatException('查询收藏/屏蔽备份格式无效');
        }
        final encodedMetadata = snapshot[metadataPreferenceKey];
        if (encodedMetadata != null &&
            (encodedMetadata is! List ||
                encodedMetadata.any((value) => value is! String))) {
          throw const FormatException('查询收藏元数据格式无效');
        }
        final importedMetadata = decodeMetadata(
            List<String>.from(encodedMetadata ?? const <String>[]),
            strict: true);
        final prefs = await SharedPreferences.getInstance();
        final beforeFavorites = prefs.getStringList('favoriteTags') ??
            appdata.favoriteTags.toList();
        final beforeRules =
            prefs.getStringList('blockingKeyword') ?? appdata.blockingKeyword;
        final favorites = <String>{
          ...beforeFavorites,
          ...List<String>.from(snapshot['favoriteTags'])
        }.toList();
        final rules = <String>{
          ...beforeRules,
          ...List<String>.from(snapshot['blockingKeyword'])
              .map((v) => v.trim())
              .where((v) => v.isNotEmpty)
        }.toList();
        final metadata = metadataForFavorites({
          ...decodeMetadata(prefs.getStringList(metadataPreferenceKey) ??
              encodeMetadata(appdata.favoriteQueryMetadata)),
          ...importedMetadata,
        }, favorites);
        await _write(prefs, {
          'favoriteTags': favorites,
          'blockingKeyword': rules,
          metadataPreferenceKey: encodeMetadata(metadata)
        });
        appdata.favoriteTags = favorites.toSet();
        appdata.favoriteQueryMetadata = metadata;
        appdata.blockingKeyword = rules;
        changes.value++;
      });
}
