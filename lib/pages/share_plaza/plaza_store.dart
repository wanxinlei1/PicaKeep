import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

typedef PlazaJson = Map<String, dynamic>;
List<PlazaJson> plazaRows(dynamic rows) =>
    (rows as List? ?? []).cast<PlazaJson>();
List<String> plazaStrings(dynamic rows) => (rows as List? ?? []).cast<String>();
String snapshotHash(PlazaJson body) =>
    sha256.convert(utf8.encode(jsonEncode(body))).toString();
String plazaId() => const Uuid().v4();

/// 与服务端共用版本化的来源词表。本地计数只是预览，发布结果由服务端重算。
class PlazaRules {
  PlazaRules(this.data);
  final PlazaJson data;
  static Future<PlazaRules>? _rules;
  static Future<PlazaRules> load() => _rules ??= rootBundle
      .loadString('share_worker/src/rules.json')
      .then((s) => PlazaRules(jsonDecode(s)));
  late final RegExp _en = RegExp(
      '(?:^|[^a-z0-9])(?:${plazaStrings(data['en']).map(RegExp.escape).join('|')})'
      r'(?:$|[0-9]+users入り|[^a-z0-9])');
  late final Map<String, String> _fold = {
    for (final entry in (data['fold'] as Map? ?? const {}).entries)
      entry.key.toString(): entry.value.toString(),
  };
  String normalize(String s) {
    final buffer = StringBuffer();
    for (final code in s.runes) {
      if (code >= 0xff01 && code <= 0xff5e) {
        buffer.writeCharCode(code - 0xfee0);
      } else if (code == 0x3000 || code == 0x00a0) {
        buffer.write(' ');
      } else if (code == 0xff64) {
        buffer.write('、');
      } else if (code == 0xfe59) {
        buffer.write('(');
      } else if (code == 0xfe5a) {
        buffer.write(')');
      } else {
        final ch = String.fromCharCode(code);
        buffer.write(_fold[ch] ?? ch);
      }
    }
    return buffer.toString().toLowerCase().trim();
  }

  bool eligible(PlazaJson entry) {
    if (entry['sourceKey'] == 'komiic') return true;
    final categories = plazaStrings(entry['sourceCategories']);
    final raw = plazaStrings(entry['sourceTags']);
    final tags = [...raw, ...categories]
        .expand((s) => normalize(s).split(RegExp(r'[/|、()]')))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty);
    if (tags.isEmpty ||
        tags.any((tag) =>
            _en.hasMatch(tag) || plazaStrings(data['cn']).any(tag.contains))) {
      return false;
    }
    return switch (entry['sourceKey']) {
      'ehentai' => categories.map(normalize).contains('non-h'),
      'picacg' => tags.any(plazaStrings(data['pica']).contains),
      'pixiv' =>
        entry['xRestrict'] == 0 && entry['isMasked'] == false && raw.isNotEmpty,
      _ => false,
    };
  }
}

bool hasOnlineIdentity(PlazaJson entry) =>
    ['sourceKey', 'sourceComicId'].every((key) {
      final id = (entry[key] as String? ?? '').trim();
      return id.isNotEmpty &&
          !RegExp(
                  r'^(?:local(?:_work|_download|_album)?(?::|$)|file:|declarative:|js:|content:|archive:|data:|[a-z]:[\\/]|[\\/])|(?:^|[\\/])\.\.(?:[\\/]|$)',
                  caseSensitive: false)
              .hasMatch(id);
    });

PlazaJson _fields(PlazaJson source, List<String> keys) => {
      for (final k in keys)
        if (source[k] != null) k: source[k]
    };

/// 草稿和发布都按白名单序列化，禁止把本地路径、封面 URL 或身份凭据塞进快照。
PlazaJson plazaSnapshot(PlazaJson draft, {bool local = false}) {
  final items = plazaRows(draft['items']);
  if (items.length > 100) throw const FormatException('每份清单最多 100 条');
  if (!local) {
    final title = (draft['title'] as String? ?? '').trim();
    if (title.isEmpty || title.runes.length > 40 || items.isEmpty) {
      throw const FormatException('请填写标题并添加至少一部作品');
    }
    if (items.any((e) => !hasOnlineIdentity(e))) {
      throw const FormatException('有作品缺少在线来源，仅能保存本地草稿。请移除后再发布。');
    }
  }
  return {
    ..._fields(draft, [
      'title',
      'description',
      'publisherMode',
      'permission',
      'publishUserTags',
      'themeTags',
      'descriptionTags',
      'comiket',
      if (local) ...[
        'localId',
        'remoteListId',
        'remoteVersion',
        'lastPublishedHash',
        'lastPublishedAt',
        'updatedAt',
        'remoteEndpoint',
        'ownerId',
        'proposalId',
        'submissionKey',
        'submissionHash',
        'listType',
        'allAgeCount'
      ]
    ]),
    'items': [
      for (final item in items)
        _fields(item, [
          'sourceKey',
          'sourceComicId',
          'title',
          'author',
          'sourceName',
          'sourceTags',
          'sourceCategories',
          'xRestrict',
          'isMasked',
          if (local) 'localId',
          if (local || draft['publishUserTags'] == true) ...[
            'userTags',
            'userNote'
          ],
        ])
    ],
  };
}

PlazaJson emptyDraft() => {
      'localId': plazaId(),
      'title': '',
      'description': '',
      'publisherMode': 'all_age',
      'permission': 'private',
      'publishUserTags': false,
      'items': <PlazaJson>[],
      'themeTags': <String>[],
      'descriptionTags': <String>[],
    };

/// 先合并到临时列表，超出容量或取消不改变原草稿。纯本地项目不按标题去重。
void addPlazaEntries(PlazaJson draft, Iterable<PlazaJson> additions) {
  final items = [...plazaRows(draft['items'])];
  Object identity(PlazaJson e) => hasOnlineIdentity(e)
      ? (e['sourceKey'], e['sourceComicId'])
      : (e['localId'] ??= plazaId());
  final seen = items.map(identity).toSet();
  for (final item in additions) {
    if (seen.add(identity(item))) items.add(item);
  }
  if (items.length > 100) throw const FormatException('合并后超过 100 条，请减少选择');
  draft['items'] = items;
}

class PlazaStore {
  PlazaStore({Database? database}) : _db = database;
  static final instance = PlazaStore();
  final Database? _db;
  Database? _handle;
  void dispose() {
    _handle?.dispose();
    _handle = null;
    _memory.clear();
  }

  Database get _storage => _handle ??= (_db ??
      sqlite3.open('${App.dataPath}/share_list.db'))
    ..execute(
        'CREATE TABLE IF NOT EXISTS drafts (id TEXT PRIMARY KEY, updated INTEGER, body TEXT NOT NULL)')
    ..execute(
        'CREATE TABLE IF NOT EXISTS public_cache (key TEXT PRIMARY KEY, saved INTEGER, etag TEXT, body TEXT NOT NULL)');

  Future<List<PlazaJson>> drafts() async => [
        for (final row
            in _storage.select('SELECT body FROM drafts ORDER BY updated DESC'))
          jsonDecode(row['body']) as PlazaJson,
      ];

  PlazaJson? read(String id) {
    final rows = _storage.select('SELECT body FROM drafts WHERE id=?', [id]);
    return rows.isEmpty ? null : jsonDecode(rows.first['body']);
  }

  void save(PlazaJson draft) {
    draft['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    _storage.execute('INSERT OR REPLACE INTO drafts VALUES (?,?,?)', [
      draft['localId'],
      draft['updatedAt'],
      jsonEncode(plazaSnapshot(draft, local: true))
    ]);
  }

  /// 一批清单的提交凭据和返回版本各自原子落盘，避免重试时只有一部分更新。
  void saveBatch(Iterable<PlazaJson> drafts) {
    _storage.execute('BEGIN IMMEDIATE');
    try {
      for (final draft in drafts) {
        save(draft);
      }
      _storage.execute('COMMIT');
    } catch (_) {
      _storage.execute('ROLLBACK');
      rethrow;
    }
  }

  void delete(String id) =>
      _storage.execute('DELETE FROM drafts WHERE id=?', [id]);

  final _memory = <String, PlazaJson>{};
  PlazaJson? cached(String key) {
    if (_memory.containsKey(key)) return _memory[key];
    final rows =
        _storage.select('SELECT * FROM public_cache WHERE key=?', [key]);
    if (rows.isEmpty) return null;
    final row = rows.first;
    return _keep(key, {
      'saved': row['saved'],
      'etag': row['etag'],
      'body': jsonDecode(row['body'])
    });
  }

  PlazaJson _keep(String key, PlazaJson value) {
    if (_memory.length >= 50) _memory.remove(_memory.keys.first);
    return _memory[key] = value;
  }

  void cache(String key, String? etag, PlazaJson body) {
    final saved = DateTime.now().millisecondsSinceEpoch;
    _storage.execute('INSERT OR REPLACE INTO public_cache VALUES(?,?,?,?)',
        [key, saved, etag, jsonEncode(body)]);
    _storage.execute(
        'DELETE FROM public_cache WHERE key IN (SELECT key FROM public_cache ORDER BY saved DESC LIMIT -1 OFFSET 250)');
    _keep(key, {'saved': saved, 'etag': etag, 'body': body});
  }

  void invalidate() {
    _memory.clear();
    _storage.execute('DELETE FROM public_cache');
  }
}
