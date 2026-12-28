// ignore_for_file: depend_on_referenced_packages

import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:picakeep/foundation/cjk_variant_fold.dart';

final tagTranslationChanges = ValueNotifier<int>(0);
Future<void>? _twLoading;
bool _twReady = false;
int _tableRevision = 0;
final _displayTagCache = <String, String>{};

/// [tagAliasesForTag] 的查询缓存（key 为 trim+lower 后的标签词）。
///
/// 英文搜索现在也会触发全表遍历（双向反查），命中一次后复用结果避免重复
/// 扫 1.26MB 的简繁两张表。容量 64，按插入序先进先出淘汰；表替换/重置时
/// 由 [_tableChanged] 整体清空，保证不会返回旧表的别名。
final _aliasCache = <String, List<String>>{};

/// [authorAliasesForName] 的查询缓存（key 为 trim+lower 后的作者名）。
///
/// 与 [_aliasCache] 同容量同淘汰策略；作者别名只扫 artist 命名空间，但仍复用
/// 同一份折叠索引，表替换/重置时随 [_tableChanged] 一起清空。
final _authorAliasCache = <String, List<String>>{};

/// 折叠索引（惰性构建）；`_tableRevision` 变化时重建，见 [_getFoldedTagIndex]。
_FoldedTagIndex? _foldedTagIndex;
int _foldedTagIndexRevision = -1;

void _tableChanged() {
  _tableRevision++;
  _displayTagCache.clear();
  _aliasCache.clear();
  _authorAliasCache.clear();
  _foldedTagIndex = null;
  _foldedTagIndexRevision = -1;
}

const _pathCN = "assets/tags.json";
const _pathTW = "assets/tags_tw.json";

Map<String, Map<String, String>> _tagTranslations = {};
Map<String, Map<String, String>> _tagTranslationsTW = {};
TagTranslationLoadState _tagTranslationLoadState =
    TagTranslationLoadState.notLoaded;
Future<void>? _tagTranslationLoadFuture;

enum TagTranslationLoadState { notLoaded, loading, ready, failed }

class TagTranslationLookupResult {
  const TagTranslationLookupResult({
    required this.displayText,
    required this.found,
    required this.normalizedNamespace,
    required this.normalizedRawTag,
    required this.matchedNamespace,
    required this.translationReady,
  });

  final String displayText;
  final bool found;
  final String normalizedNamespace;
  final String normalizedRawTag;
  final String matchedNamespace;
  final bool translationReady;

  bool get missing => translationReady && !found;
  bool get translated => found;
}

Future<void> loadTagTranslations() {
  if (_tagTranslationLoadState == TagTranslationLoadState.ready) {
    return Future<void>.value();
  }
  final pending = _tagTranslationLoadFuture;
  if (pending != null) {
    return pending;
  }
  final future = _loadTagTranslationsInternal();
  _tagTranslationLoadFuture = future;
  return future.whenComplete(() {
    if (identical(_tagTranslationLoadFuture, future)) {
      _tagTranslationLoadFuture = null;
    }
  });
}

Future<void> _loadTagTranslationsInternal() async {
  _tagTranslationLoadState = TagTranslationLoadState.loading;
  Future<void>.microtask(() => tagTranslationChanges.value++);
  try {
    _tagTranslations = await _loadTagTranslationFile(_pathCN);
    _tagTranslationLoadState = TagTranslationLoadState.ready;
    _tableChanged();
    tagTranslationChanges.value++;
  } catch (_) {
    _tagTranslations = {};
    _tagTranslationLoadState = TagTranslationLoadState.failed;
    _tableChanged();
    tagTranslationChanges.value++;
    rethrow;
  }
}

Future<void> loadTagTranslationsTW() {
  if (_twReady) return Future.value();
  return _twLoading ??= _loadTagTranslationFile(_pathTW).then((value) {
    _tagTranslationsTW = value;
    _twReady = true;
    _tableChanged();
    tagTranslationChanges.value++;
  }).whenComplete(() => _twLoading = null);
}

/// Pure display adaptation. Raw tags remain untouched for every action/store.
String displayOnlineTag(String rawTag, String sourceKey, Locale locale) {
  if (locale.languageCode != 'zh' ||
      !{'ehentai', 'nhentai'}.contains(sourceKey)) {
    return rawTag;
  }
  final traditional = locale.scriptCode == 'Hant' ||
      {'TW', 'HK', 'MO'}.contains(locale.countryCode);
  final colon = sourceKey == 'ehentai' ? rawTag.indexOf(':') : -1;
  final namespace = colon < 0 ? 'tags' : rawTag.substring(0, colon);
  final raw = colon < 0 ? rawTag : rawTag.substring(colon + 1);
  if (RegExp(r'^\d+$').hasMatch(raw)) return rawTag;
  final cacheKey =
      '$sourceKey/${locale.toLanguageTag()}/$_tableRevision/$rawTag';
  final cached = _displayTagCache[cacheKey];
  if (cached != null) return cached;
  final lookup = lookupTagTranslationInTables(raw, namespace,
      translations: traditional ? _tagTranslationsTW : _tagTranslations,
      translationReady: traditional ? _twReady : tagTranslationsReady);
  final display =
      lookup.translationReady && lookup.found ? lookup.displayText : rawTag;
  if (lookup.translationReady) {
    if (_displayTagCache.length >= 2048) {
      _displayTagCache.remove(_displayTagCache.keys.first);
    }
    _displayTagCache[cacheKey] = display;
  }
  return display;
}

Future<Map<String, Map<String, String>>> _loadTagTranslationFile(
    String path) async {
  // The table has its own ready cache. An asset-bundle cached failed future
  // would make the explicit retry fail forever even after the asset recovers.
  final data = jsonDecode(await rootBundle.loadString(path, cache: false));
  final result = <String, Map<String, String>>{};
  if (data is! Map) return result;
  for (final categoryEntry in data.entries) {
    final category = categoryEntry.key.toString();
    final values = categoryEntry.value;
    if (values is! Map) continue;
    result[category] = {
      for (final tagEntry in values.entries)
        tagEntry.key.toString().toLowerCase(): tagEntry.value.toString(),
    };
  }
  return result;
}

Map<String, Map<String, String>> get tagTranslations => _tagTranslations;

Map<String, Map<String, String>> get tagTranslationsTW => _tagTranslationsTW;

TagTranslationLoadState get tagTranslationLoadState => _tagTranslationLoadState;

bool get tagTranslationsReady =>
    _tagTranslationLoadState == TagTranslationLoadState.ready;

String normalizeTagNamespace(String namespace) {
  final lower = namespace.trim().toLowerCase();
  const plural2Ns = <String, String>{
    'parodies': 'parody',
    'characters': 'character',
    'artists': 'artist',
    'groups': 'group',
    'languages': 'language',
    'categories': 'reclass',
  };
  return plural2Ns[lower] ?? (lower.isEmpty ? 'tags' : lower);
}

String normalizeTagValue(String value) => value.trim().toLowerCase();

TagTranslationLookupResult lookupTagTranslation(String key, String namespace) {
  return lookupTagTranslationInTables(
    key,
    namespace,
    translations: _tagTranslations,
    translationReady: tagTranslationsReady,
  );
}

final _translationIndexes = Expando<_TranslationIndex>();

class _TranslationIndex {
  _TranslationIndex(Map<String, Map<String, String>> tables) {
    for (final table in tables.entries) {
      final ns = normalizeTagNamespace(table.key);
      final values = namespaces.putIfAbsent(ns, () => {});
      for (final tag in table.value.entries) {
        values[tag.key] = tag.value;
        flat.putIfAbsent(tag.key, () => (value: tag.value, namespace: ns));
      }
    }
  }
  final namespaces = <String, Map<String, String>>{};
  final flat = <String, ({String value, String namespace})>{};
}

TagTranslationLookupResult lookupTagTranslationInTables(
  String key,
  String namespace, {
  required Map<String, Map<String, String>> translations,
  bool translationReady = true,
}) {
  final rawKey = key.trim();
  final normalizedRawTag = normalizeTagValue(rawKey);
  final normalizedNamespace = normalizeTagNamespace(namespace);

  final index =
      _translationIndexes[translations] ??= _TranslationIndex(translations);
  final scoped = index.namespaces[normalizedNamespace]?[normalizedRawTag];
  final any = index.flat[normalizedRawTag];
  final translated = scoped ?? any?.value;
  final matchedNamespace =
      scoped != null ? normalizedNamespace : any?.namespace ?? '';
  return TagTranslationLookupResult(
    displayText: translated ?? rawKey,
    found: translated != null,
    normalizedNamespace: normalizedNamespace,
    normalizedRawTag: normalizedRawTag,
    matchedNamespace: matchedNamespace,
    translationReady: translationReady,
  );
}

/// Test-only injection keeps lookup tests independent from Flutter asset loading.
///
/// [tw] / [twReady] 用于把繁体表也注入成测试 fixture（不读 `assets/tags_tw.json`）。
/// 与 [loadTagTranslationsTW] 一样，注入后清空显示缓存；**不广播**
/// `tagTranslationChanges`，需要触发页面重放的用例自行递增（真实加载路径会广播）。
void setTagTranslationsForTesting(
  Map<String, Map<String, String>> value, {
  bool ready = true,
  Map<String, Map<String, String>>? tw,
  bool twReady = true,
}) {
  _tagTranslations = {
    for (final entry in value.entries)
      entry.key: {
        for (final tag in entry.value.entries)
          tag.key.trim().toLowerCase(): tag.value,
      },
  };
  _tagTranslationsTW = {
    for (final entry in (tw ?? const <String, Map<String, String>>{}).entries)
      entry.key: {
        for (final tag in entry.value.entries)
          tag.key.trim().toLowerCase(): tag.value,
      },
  };
  _twReady = twReady;
  _tagTranslationLoadState =
      ready ? TagTranslationLoadState.ready : TagTranslationLoadState.notLoaded;
  _tableChanged();
}

void resetTagTranslationsForTesting() {
  _tagTranslations = {};
  _tagTranslationLoadState = TagTranslationLoadState.notLoaded;
  _tagTranslationLoadFuture = null;
  _tableChanged();
  _tagTranslationsTW = {};
  _twReady = false;
  _twLoading = null;
}

// ─────────────────────────────────────────────────────────────────────────────
//  翻译辅助函数
// ─────────────────────────────────────────────────────────────────────────────

/// namespace 名 → 中文分类标题。
/// 用于详情页标签区分类 chip 显示，例如 "female" → "女性"。
/// 若 [namespace] 不在映射表中则原样返回（如 JM/Picacg 的中文key "作者" 等）。
String tagTranslateCategory(String namespace) =>
    _tagCategoryZh[namespace.toLowerCase()] ?? namespace;

/// 按 namespace 查具体标签的中文译名。
/// 例如 tagTranslateWithNs("witch", "female") → "女巫装"。
/// 若找不到则全表兜底（nhentai "Tags" 类别无固定 namespace，需跨表查）。
String tagTranslateWithNs(String key, String namespace) {
  return lookupTagTranslation(key, namespace).displayText;
}

/// 输入中文分类名（如“作者/画师/标签/女性”）时，返回对应 namespace 列表。
/// 搜索建议用它把“作者”映射到 artist/group/cosplayer 等 namespace。
List<String> tagNamespacesForChineseCategory(String input) {
  final text = input.trim();
  if (text.isEmpty) return const [];
  final exact = <String>[];
  final partial = <String>[];
  for (final entry in _tagCategoryZh.entries) {
    final ns = entry.key;
    final cn = entry.value;
    if (cn == text || ns == text.toLowerCase()) {
      exact.add(ns);
    } else if (cn.contains(text) || text.contains(cn)) {
      partial.add(ns);
    }
  }
  return {...exact, ...partial}.toList(growable: false);
}

const _tagCategoryZh = <String, String>{
  // 单数（ehentai / 通用）
  'language': '语言',
  'artist': '画师',
  'male': '男性',
  'female': '女性',
  'mixed': '混合',
  'other': '其它',
  'parody': '原作',
  'character': '角色',
  'group': '团队',
  'cosplayer': 'Coser',
  'reclass': '重新分类',
  'rows': '分类',
  'tag': '标签',
  'tags': '标签',
  'series': '原作',
  'category': '分类',
  'categories': '分类',
  // nhentai 特有字段
  'pages': '页数',
  'page': '页数',
  // nhentai HTML 返回的首字母大写复数形式
  'parodies': '原作',
  'characters': '角色',
  'artists': '画师',
  'groups': '团队',
  'languages': '语言',
  // 自然中文输入映射
  'author': '作者',
  'uploader': '上传者',
};

/// 单条「已折叠」标签条目：别名反查/译名逆查/作者反查共用的缓存形态。
///
/// 在表加载后一次性把 key/value 折叠+去空白，避免每次键入都对 3.4 万条重新
/// 折叠（`tagAliasesForTag` 与建议逆查都走这一份索引）。
class _FoldedTagEntry {
  const _FoldedTagEntry({
    required this.namespace,
    required this.key,
    required this.value,
    required this.valueLower,
    required this.foldedKey,
    required this.foldedValueLower,
  });

  /// 归一后的 namespace（如 `Characters` → `character`、`artist`）。
  final String namespace;

  /// 英文 key（表加载时已统一小写）。
  final String key;

  /// 中文译名/显示名（已 trim，保留原大小写，用于原样返回给别名与建议）。
  final String value;

  /// [value] 的小写形式（原样比较用）。
  final String valueLower;

  /// [key] 折叠+去空白后的形式。
  final String foldedKey;

  /// [valueLower] 折叠+去空白后的形式（大小写不敏感）。
  final String foldedValueLower;
}

/// 惰性构建的折叠索引；`_tableRevision` 变化（表加载/替换/重置）时整体重建。
///
/// - [cnEntries]：仅简体表，保持译名逆查「只用 `tagTranslations`」的既有口径；
/// - [allEntries]：简 + 繁（繁体表就绪时），供 `tagAliasesForTag` 使用；
/// - [artistEntries]：`allEntries` 里 namespace 为 `artist` 的子集，供
///   `authorAliasesForName`（作者点击只做 artist 命名空间反查）。
class _FoldedTagIndex {
  _FoldedTagIndex({
    required this.cnEntries,
    required this.allEntries,
    required this.artistEntries,
    required this.artistSeparatorEntries,
  });

  final List<_FoldedTagEntry> cnEntries;
  final List<_FoldedTagEntry> allEntries;
  final List<_FoldedTagEntry> artistEntries;

  /// `artistEntries` 中含 `,，、|｜` 分隔符的子集（真实表约 30 条）。
  ///
  /// 作者反查主循环只做整串折叠形 O(1) 比较；只有这些条目需要拆段匹配，
  /// 避免为 2.5 万条逐条跑分隔符判断（实测首次作者点击可降到个位数 ms）。
  final List<_FoldedTagEntry> artistSeparatorEntries;
}

_FoldedTagIndex _getFoldedTagIndex() {
  final cached = _foldedTagIndex;
  if (cached != null && _foldedTagIndexRevision == _tableRevision) {
    return cached;
  }
  List<_FoldedTagEntry> build(Map<String, Map<String, String>> table) {
    final entries = <_FoldedTagEntry>[];
    for (final category in table.entries) {
      final namespace = normalizeTagNamespace(category.key);
      for (final tag in category.value.entries) {
        final value = tag.value.trim();
        final valueLower = value.toLowerCase();
        entries.add(
          _FoldedTagEntry(
            namespace: namespace,
            key: tag.key,
            value: value,
            valueLower: valueLower,
            foldedKey: foldCjkForMatch(tag.key),
            foldedValueLower: foldCjkForMatch(valueLower),
          ),
        );
      }
    }
    return entries;
  }

  final cnEntries = build(_tagTranslations);
  final allEntries = <_FoldedTagEntry>[...cnEntries];
  for (final table in _allTagTables()) {
    // 简体表已在上面构建过；这里只补繁体（就绪时 `_allTagTables` 才产出它）。
    if (!identical(table, _tagTranslations)) {
      allEntries.addAll(build(table));
    }
  }
  final artistEntries = <_FoldedTagEntry>[
    for (final entry in allEntries)
      if (entry.namespace == 'artist') entry,
  ];
  final index = _FoldedTagIndex(
    cnEntries: cnEntries,
    allEntries: allEntries,
    artistEntries: artistEntries,
    artistSeparatorEntries: <_FoldedTagEntry>[
      for (final entry in artistEntries)
        if (_hasAuthorAliasSeparator(entry.key) ||
            _hasAuthorAliasSeparator(entry.value))
          entry,
    ],
  );
  _foldedTagIndex = index;
  _foldedTagIndexRevision = _tableRevision;
  return index;
}

/// 本地 tag 的跨语言别名集合（不含自身；冒号前缀先剥离）。
/// 正向：英文 key → 中文译名；反向：中文译名 → 英文 key。
/// eh 的 "namespace:tag" 会额外产出纯 tag 别名。
///
/// 同时遍历简体（`assets/tags.json`）与繁体（`assets/tags_tw.json`）两张表：
/// 中文标签名搜索既要能用简体译名反查，也要能用繁体译名反查。
/// 繁体表尚未就绪时跳过它（不阻塞首帧），就绪后由调用方重放。
///
/// **跨字型匹配（2026-12-15）**：key/value 与查询的比较是「原样 OR 折叠+去空白」。
/// 例：查询 `长濑彻` / `長瀬彻` / `長瀬 徹` 都能反向命中 artist 表
/// `nagase tooru → 長瀬 徹`，从而带出 `nagase tooru`；查询 `nagase tooru`
/// 正向带出 `長瀬 徹`。折叠不改变原有 key==t → 加 value、value contains t →
/// 加 key 的规则与最短 2 字符 / 64 条上限保护。
///
/// 保护：关键词 trim 后不足 2 字符直接返回空——单字（如「女」）几乎命中半张表，
/// 会产生数百别名并让本地搜索把结果放得过宽；返回别名截断到 64 条控制
/// `matchesLocalDownloadedItem` 的「条目 × 别名」开销。
List<String> tagAliasesForTag(String tag) {
  final t = tag.trim().toLowerCase();
  if (t.length < 2) return const [];
  final cached = _aliasCache[t];
  if (cached != null) return cached;
  final postColon = t.contains(':') ? t.split(':').last.trim() : '';
  final foldedT = foldCjkForMatch(t);
  final foldedPostColon =
      postColon.isEmpty ? '' : foldCjkForMatch(postColon);
  final aliases = <String>{};
  if (postColon.isNotEmpty && postColon != t) aliases.add(postColon);
  for (final entry in _getFoldedTagIndex().allEntries) {
    final keyExact = entry.key == t ||
        (postColon.isNotEmpty && entry.key == postColon);
    final keyFolded = entry.foldedKey == foldedT ||
        (foldedPostColon.isNotEmpty &&
            entry.foldedKey == foldedPostColon);
    if (keyExact || keyFolded) {
      aliases.add(entry.value);
      continue;
    }
    final valueExact = entry.valueLower.contains(t) ||
        (postColon.isNotEmpty && entry.valueLower.contains(postColon));
    final valueFolded = entry.foldedValueLower.contains(foldedT) ||
        (foldedPostColon.isNotEmpty &&
            entry.foldedValueLower.contains(foldedPostColon));
    if (valueExact || valueFolded) {
      aliases.add(entry.key);
    }
  }
  // 返回不可变列表：调用方拿到的是缓存引用，必须防止就地修改污染缓存。
  final out = List<String>.unmodifiable(aliases.take(64));
  if (_aliasCache.length >= 64) {
    // 先进先出：LinkedHashMap 保持插入序，淘汰最早一条。
    _aliasCache.remove(_aliasCache.keys.first);
  }
  _aliasCache[t] = out;
  return out;
}

/// 作者名/别名分隔符：按真实 artist 表数据定（2026-12-15）：
/// `|` 分隔多别名（如 `URAN | 雨兰`、`ルリ | るり | 瑠璃`，27 条）；`、` / `，` 各 1 条；
/// 多作者 chip 由 `resolveDownloadedAuthors(...).join(', ')` / `join(', ')` 产出。
/// 不拆 `/`（`MOYURU/n`、`AJ/鯵太郎` 等是单个名字的一部分）、`・`（日本人名间隔号）、
/// `&`（`TA&A`）。
final RegExp _authorAliasSeparator = RegExp(r'[,，、|｜]');
final RegExp _authorAliasWhitespace = RegExp(r'\s');

/// 快速判断是否含分隔符：作者反查要扫 2.5 万条 artist，逐条跑 RegExp 太慢；
/// 这里用 5 次单字符 contains（绝大多数条目命中第一个 false 即短路）。
bool _hasAuthorAliasSeparator(String value) =>
    value.contains('|') ||
    value.contains('｜') ||
    value.contains(',') ||
    value.contains('，') ||
    value.contains('、');

List<String> _splitAuthorAliasSegments(String raw) => raw
    .split(_authorAliasSeparator)
    .map((part) => part.trim())
    .where((part) => part.isNotEmpty)
    .toList(growable: false);

/// 把一个 key/value 转成匹配层可用的别名：
/// - 不含分隔符：整串原样加入（如 `長瀬 徹` 会被匹配层按空格拆成两个词，仍可命中）；
/// - 含分隔符：按分隔符拆段加入（避免 `URAN | 雨兰` 被拆出 `|` 词后永不命中）；
///   若整串不含空白（如 `断铁（干支門三十四，〇タ）`），整串也保留。
void _addAuthorAliasStrings(Set<String> aliases, String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return;
  if (!_hasAuthorAliasSeparator(trimmed)) {
    aliases.add(trimmed);
    return;
  }
  for (final segment in _splitAuthorAliasSegments(trimmed)) {
    aliases.add(segment);
  }
  if (!_authorAliasWhitespace.hasMatch(trimmed)) {
    aliases.add(trimmed);
  }
}

/// 作者点击专用别名反查：**只扫 `artist` 命名空间**（简 + 繁表）。
///
/// 为什么单独开函数而不复用 [tagAliasesForTag]：作者名点击若走通用标签反查，
/// 会把其它 namespace 的 key 也带进来（例如 cosplayer/character 里的同名中文
/// 词），搜索范围被意外放宽。这里只认 artist 表：作者名与条目 key/value
/// 折叠+去空白后**相等**即命中，返回 key 与 value（去重、上限 64）。
///
/// 多别名/多作者（2026-12-15 复审）：真实 artist value 有 `URAN | 雨兰`、
/// `ルリ | るり | 瑠璃` 这类 `|` 分隔多别名，多作者 chip 形如 `作者: A, B`。
/// 查询与条目 key/value 都按 `[,，、|｜]` 拆段，逐段「折叠+去空白相等」匹配；
/// 命中后返回该条目的 key 与可用别名（不含分隔符的整串，或拆分后的各段）。
/// 多作者查询拆段后逐个匹配、汇总。注意：整串 `authorAliasesForName('A, B')`
/// 长度 ≥2 即进入匹配；单字查询（如 `濑`）仍按最短 2 字符保护返回空。
///
/// 例：`authorAliasesForName('长濑彻')` → `['nagase tooru', '長瀬 徹']`；
/// `authorAliasesForName('雨兰')` → `['uran', 'URAN', '雨兰']`；
/// `authorAliasesForName('A, B')` → 两个 artist 的 key/别名汇总；
/// 未命中 artist 表（如普通标签名）返回空列表——控制器 `authorClick` 模式据此
/// 按空别名处理（不固化、表晚到时重算），不会退化成通用标签反查。
List<String> authorAliasesForName(String name) {
  final n = name.trim().toLowerCase();
  if (n.length < 2) return const [];
  final cached = _authorAliasCache[n];
  if (cached != null) return cached;

  // 查询形态：整串（兼容名字自带逗号/括号）+ 按分隔符拆段；折叠+去空白后去重。
  final queryForms = <String>{};
  void addQueryForm(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;
    queryForms.add(foldCjkForMatch(trimmed));
  }

  addQueryForm(n);
  for (final segment in _splitAuthorAliasSegments(n)) {
    addQueryForm(segment);
  }

  final aliases = <String>{};
  final index = _getFoldedTagIndex();
  // 主循环：绝大多数 artist 条目无分隔符，只比较已预算的整串折叠形（O(1) 查找）。
  for (final entry in index.artistEntries) {
    if (queryForms.contains(entry.foldedKey) ||
        queryForms.contains(entry.foldedValueLower)) {
      _addAuthorAliasStrings(aliases, entry.key);
      _addAuthorAliasStrings(aliases, entry.value);
    }
  }
  // 含分隔符的少数条目（真实表约 30 条）：再按段匹配；整串已在主循环命中的
  // 会重复 add，由 Set 去重。
  for (final entry in index.artistSeparatorEntries) {
    var hit = false;
    for (final segment in _splitAuthorAliasSegments(entry.key)) {
      if (queryForms.contains(foldCjkForMatch(segment))) {
        hit = true;
        break;
      }
    }
    if (!hit) {
      // valueLower 已小写；拆段后再折叠+去空白。
      for (final segment in _splitAuthorAliasSegments(entry.valueLower)) {
        if (queryForms.contains(foldCjkForMatch(segment))) {
          hit = true;
          break;
        }
      }
    }
    if (!hit) continue;
    _addAuthorAliasStrings(aliases, entry.key);
    _addAuthorAliasStrings(aliases, entry.value);
  }
  final out = List<String>.unmodifiable(aliases.take(64));
  if (_authorAliasCache.length >= 64) {
    _authorAliasCache.remove(_authorAliasCache.keys.first);
  }
  _authorAliasCache[n] = out;
  return out;
}

/// 中文译名逆查：返回简体表中译名（value）包含 [input] 的英文 key。
///
/// 只扫简体表（与既有 `LocalSearchPage` 逆查口径一致）；比较为「折叠+去空白后
/// contains」，因此输入 `长濑` / `長瀬` / `長瀬 徹` 都能命中 `nagase tooru` 的
/// 译名 `長瀬 徹`，再把 chips 里的 `作者: nagase tooru` 带出来。
/// 结果按表顺序（可能跨 namespace 重复），调用方按 Set 去重即可。
List<String> tagTranslationKeysForChineseInput(String input) {
  final folded = foldCjkForMatch(input.trim().toLowerCase());
  if (folded.isEmpty) return const [];
  final result = <String>[];
  for (final entry in _getFoldedTagIndex().cnEntries) {
    if (entry.foldedValueLower.contains(folded)) {
      result.add(entry.key);
    }
  }
  return result;
}

/// 简体 + 繁体标签表的统一迭代入口。
///
/// 繁体表未就绪时只产出简体表；调用方在 [tagTranslationChanges] 后重算即可。
Iterable<Map<String, Map<String, String>>> _allTagTables() sync* {
  yield _tagTranslations;
  if (_twReady) yield _tagTranslationsTW;
}

/// 把 `namespace:value` 形式的已下载/收藏标签转换为展示文案。
///
/// 行为与旧私有实现（曾位于 `download_page.dart` / `lost_downloads_page.dart`）
/// **逐字符等价**：trim → 第一个 `:` 前视为 namespace（无则 `tags`）→ 剥离尾部
/// ` ♀` / ` ♂` 性别后缀 → 查表翻译 value → 命中则回填译名 + 后缀，未命中则
/// 回填剥离前缀后的 value + 后缀；异常回退原始串。
///
/// 只做展示适配，**不改数据层 `tags` 原始值**：`resolveDownloadedAuthors`、
/// 转存、标签编辑等仍按原串工作。调用方必须自行做来源/语言门控
/// （EH/NH + 中文，见 `shouldTranslateLocalDetailTags`），JM/Picacg 的中文
/// 标签不能被二次处理。
String translatePrefixedTagLabel(String tag) {
  try {
    var value = tag.trim();
    final separator = value.indexOf(':');
    final namespace = separator > 0 ? value.substring(0, separator) : 'tags';
    if (separator > 0) value = value.substring(separator + 1).trim();
    var suffix = '';
    if (value.endsWith(' ♀')) {
      suffix = '♀';
      value = value.substring(0, value.length - 2).trim();
    } else if (value.endsWith(' ♂')) {
      suffix = '♂';
      value = value.substring(0, value.length - 2).trim();
    }
    final result = lookupTagTranslation(value, namespace);
    if (result.found) {
      return '${result.displayText}$suffix';
    }
    return '$value$suffix';
  } catch (_) {}
  return tag;
}
