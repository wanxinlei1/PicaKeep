import 'dart:convert';

import 'package:picakeep/tools/tags_translation.dart';

import 'cjk_variant_fold.dart';
import 'download_model.dart';
import 'download_author_resolver.dart';
import 'local_library.dart';

/// 本地搜索关键词规范化：剥掉引号与 EH 精确匹配后缀。
///
/// 本地标签以 `namespace:value`（无引号）存储；在线搜索的 `namespace:"value"`
/// 引号语法在本地不适用。本地详情页直接点标签会构造带引号的 query
/// （见 `local_comic_detail_page.dart` 的 `namespace:"value"` 分支），
/// 不剥引号会被按空格拆成 `parody:"blue`，必然 0 命中。
///
/// 除了半角双引号，还兼容中文输入法常见的全角 `“ ”` / `＂`；引号内与整串
/// 末尾的 EH 精确匹配后缀 `$`（如 `parody:"blue archive$"`）一并剥掉——
/// `$` 是 EH 的「精确匹配」操作符，本地标签值不含它；但值中间的 `$`
/// （如 `price$5`）保留，避免误改正常文本。
///
/// 最后把冒号前的 namespace 交给 [normalizeTagNamespace] 归一：外部来源常写
/// `Characters:"mari iochi"` / `Artists:"..."`，本地标签以单数 `character:` /
/// `artist:` 存储；不归一会按空格拆出 `characters:mari`，任何 term 都不包含
/// 它，必然 0 命中。只归一第一个冒号前的 head，值部分大小写与冒号保持原样
/// （下游匹配自行 `toLowerCase`）。
String normalizeLocalSearchKeyword(String keyword) {
  final buffer = StringBuffer();
  var inQuote = false;
  for (final rune in keyword.runes) {
    final ch = String.fromCharCode(rune);
    if (ch == '"' || ch == '“' || ch == '”' || ch == '＂') {
      inQuote = !inQuote;
      continue;
    }
    if (inQuote && ch == r'$') {
      continue;
    }
    buffer.write(ch);
  }
  // 只在整串（忽略尾部空白）以 `$` 结尾时剥：`parody:blue archive$` 是 EH
  // 精确匹配语法；中间出现的 `$` 属于正常文本，不能全局删除。
  var result = buffer.toString().replaceFirst(RegExp(r'\$\s*$'), '');
  // namespace 复数/大小写 → 单数小写：
  // 在线/外部来源常写 Characters:"mari iochi"、Artists:"..."，
  // 本地标签以单数 character:/artist: 存储，不归一会按空格拆出
  // `characters:mari`，任何 term 都不包含它 → 必然 0 命中。
  final sep = result.indexOf(':');
  if (sep > 0) {
    final head = result.substring(0, sep);
    if (head.isNotEmpty && !head.contains(' ')) {
      final ns = normalizeTagNamespace(head);
      if (ns.isNotEmpty) {
        result = '$ns${result.substring(sep)}';
      }
    }
  }
  return result;
}

Iterable<String> localSearchTagTerms(String tag) sync* {
  final raw = tag.trim();
  if (raw.isEmpty) return;
  yield raw.toLowerCase();
  if (raw.contains(':')) {
    final value = raw.split(':').last.trim();
    if (value.isNotEmpty) {
      yield value.toLowerCase();
    }
  }
}

/// 从托管下载行的原始 `json`（`LocalLibraryComicItem.sourceRowJson`）读分类桶。
///
/// `LocalLibraryComicItem` 只是扫描期的包装层：它的 `tags` 已经把 NH 的 `Tags`
/// 桶拍平，但 `Characters` / `Parodies` / `Artists` 等分类桶仍只保存在
/// `download.db` 的 `json` 列里。不读这里，已下载页搜角色名/原作名会完全失效
/// （用户真机：中英文都搜不到）。
///
/// 只有原文出现 `categorizedTags` 时才 `jsonDecode`：该判断是廉价字符串扫描，
/// 避免为库里大量没有分类桶的记录（图集、自定义源等）重复反序列化。
Map<String, List<String>>? _localItemCategorizedTags(
  LocalLibraryComicItem item,
) {
  final raw = item.sourceRowJson?.trim() ?? '';
  if (raw.isEmpty || !raw.contains('categorizedTags')) {
    return null;
  }
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final rawCategorized = decoded['categorizedTags'];
    if (rawCategorized is! Map) return null;
    final result = <String, List<String>>{};
    for (final entry in rawCategorized.entries) {
      final values = entry.value;
      if (values is! List) continue;
      final normalized = values
          .map((value) => value.toString().trim())
          .where((value) => value.isNotEmpty)
          .toList(growable: false);
      if (normalized.isNotEmpty) {
        result[entry.key.toString()] = normalized;
      }
    }
    return result.isEmpty ? null : result;
  } catch (_) {
    return null;
  }
}

/// `LocalLibraryComicItem` 的分类桶视图（等价于具体下载记录的
/// `NhentaiDownloadedComic.categorizedTags`）。
///
/// 包装层自身不保存分类桶，只能从 `sourceRowJson` 还原；扩展放在搜索核心而不是
/// `local_library.dart`，是为了让「搜索词只看这里」的依赖方向保持单向。
extension LocalLibraryComicItemTagCategories on LocalLibraryComicItem {
  Map<String, List<String>> get tagCategorizedTags =>
      _localItemCategorizedTags(this) ?? const <String, List<String>>{};
}

/// 智能匹配：把别名里的多词 key 拆出**首词**，让「玛丽」这类中文查询也能
/// 命中标题只有 `mari` 的英文作品。
///
/// 必须由调用方显式传 [enabled]（来自 `appdata.localSearchSmartMatch`，
/// 默认 false）：拆分必然放宽结果（`mari` 会连带 Marie/Mario/Marina），
/// 用户 2026-12-02 明确要求做成可配置项而非默认行为。
/// 只拆首词且要求长度 ≥ 3，避免 `a`/`the` 之类把结果放到失控。
List<String> expandAliasesForSmartMatch(
  List<String> aliases, {
  required bool enabled,
}) {
  if (!enabled) return aliases;
  final expanded = <String>{...aliases};
  for (final alias in aliases) {
    final first = alias.trim().split(RegExp(r'\s+')).first;
    if (first.length >= 3) expanded.add(first);
  }
  return expanded.take(96).toList(growable: false);
}

Iterable<String> localDownloadedItemSearchTerms(DownloadedItem item) sync* {
  yield item.name.toLowerCase();
  yield resolveDownloadedAuthors(item).join(', ').toLowerCase();
  yield item.sourceDisplayName.toLowerCase();

  for (final tag in item.tags) {
    yield* localSearchTagTerms(tag);
  }

  // NH（nhentai）下载只把「Tags」桶拍平进 `tagList`/`tags`，角色（Characters）、
  // 原作（Parodies）、画师（Artists）等分类桶留在 `categorizedTags` 里。
  // 不并入搜索词会导致「搜角色名/原作名」在 NH 下载上完全失效——用户实测
  // 「英文查询只有 EH 结果、NH 没有」就是这条链路。桶名先按标签表口径归一
  // （`Characters`→`character`、`Parodies`→`parody`），再同时产出
  // `namespace:value` 与裸 value 两种 term。
  if (item is NhentaiDownloadedComic) {
    for (final entry in item.categorizedTags.entries) {
      final namespace = normalizeTagNamespace(entry.key);
      for (final value in entry.value) {
        final normalized = value.toLowerCase().trim();
        if (normalized.isEmpty) continue;
        yield '$namespace:$normalized';
        yield normalized;
      }
    }
  }

  // 已下载页实际拿到的是 `LocalLibraryComicItem` 包装层（上面 NH 分支的类型
  // 对不上，所以必须补这一支）：分类桶藏在 `sourceRowJson` 里。与 NH 分支
  // 同口径产出 `namespace:value` 与裸 value 两种 term。
  if (item is LocalLibraryComicItem) {
    for (final entry in item.tagCategorizedTags.entries) {
      final namespace = normalizeTagNamespace(entry.key);
      for (final value in entry.value) {
        final normalized = value.toLowerCase().trim();
        if (normalized.isEmpty) continue;
        yield '$namespace:$normalized';
        yield normalized;
      }
    }
  }

  try {
    final json = item.toJson();
    for (final key in const [
      'comicId',
      'id',
      'itemId',
      'link',
      'favoriteTarget',
      'directory',
    ]) {
      final value = json[key]?.toString().trim();
      if (value != null && value.isNotEmpty) {
        yield value.toLowerCase();
      }
    }
  } catch (_) {}

  if (item is LocalLibraryComicItem) {
    yield item.itemId.toLowerCase();
    yield item.originalId.toLowerCase();
    final favoriteTarget = item.favoriteTarget?.trim();
    if (favoriteTarget != null && favoriteTarget.isNotEmpty) {
      yield favoriteTarget.toLowerCase();
    }
    final fileSystemPath = item.fileSystemPath?.trim();
    if (fileSystemPath != null && fileSystemPath.isNotEmpty) {
      yield fileSystemPath.toLowerCase();
    }
    for (final alias in item.aliases) {
      final normalized = alias.trim();
      if (normalized.isNotEmpty) {
        yield normalized.toLowerCase();
      }
    }
    if (item.isAlbum) {
      yield '图集';
    }
  }
}

/// 单字段是否命中单个关键词：原样子串【或】CJK 折叠+去空白后子串（大小写不敏感）。
///
/// 供收藏搜索（`local_favorites_query.dart` 的 `_matchesFavoriteKeyword`）等
/// 「字段 × 关键词」包含判断复用，保证收藏与已下载搜索共用同一套字型折叠语义
/// （`长濑彻` ≡ `長瀬彻` ≡ `長瀬 徹`）。已下载搜索热路径在
/// [matchesLocalDownloadedItem] 内预算折叠结果，不逐字段重复调用本函数。
bool localSearchFieldMatchesKeyword(String field, String keyword) {
  final normalizedKeyword = keyword.trim().toLowerCase();
  if (normalizedKeyword.isEmpty) return true;
  // cjkMatchContains 内含「原样 contains OR 折叠+去空白 contains」。
  return cjkMatchContains(field.toLowerCase(), normalizedKeyword);
}

/// 本地已下载条目是否命中关键词。
///
/// 语义保持「每个查询词都要在某个 term 里出现」：查询词按空白拆分；每个词先做
/// 原样 `contains`，未命中再走归一兜底：
/// - CJK 词：折叠字型 + 去空白（`长濑彻`、`長瀬彻`、`長瀬 徹` 归一后等价）；
/// - 纯 ASCII 词：只去空白（`nagasetooru` ≡ `nagase tooru`，与
///   [cjkMatchContains] 的空格变体语义一致；ASCII 无字型可折，不为此折叠全表）。
/// 别名仍是「拆词后对 terms 匹配」，由调用方传入（通常来自 `tagAliasesForTag`）。
///
/// 兜底只在原样比较失败时惰性计算，不为每个条目预分配折叠串。
bool matchesLocalDownloadedItem(DownloadedItem item, String keyword,
    {List<String> aliases = const []}) {
  final words = normalizeLocalSearchKeyword(keyword)
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((e) => e.isNotEmpty)
      .toList();
  if (words.isEmpty) {
    return true;
  }
  final terms =
      localDownloadedItemSearchTerms(item).where((e) => e.isNotEmpty).toList();
  List<String>? foldedTerms;
  List<String>? compactedTerms;
  final foldedWordCache = <String, String>{};
  String foldedWord(String word) =>
      foldedWordCache[word] ??= foldCjkForMatch(word);

  bool matchWords(List<String> ws) {
    if (ws.isEmpty) return false;
    for (final w in ws) {
      if (terms.any((t) => t.contains(w))) continue;
      if (_isAsciiOnly(w)) {
        // ASCII 词没有字型变体，但空格变体仍需等价（cjkMatchContains 同样去空白）；
        // 只去空白、不折全表，避免英语查询/大量 ASCII 别名时的额外折叠开销。
        compactedTerms ??= terms.map(compactCjkWhitespace).toList(growable: false);
        if (!compactedTerms!.any((t) => t.contains(w))) return false;
        continue;
      }
      foldedTerms ??= terms.map(foldCjkForMatch).toList(growable: false);
      final fw = foldedWord(w);
      if (!foldedTerms!.any((t) => t.contains(fw))) return false;
    }
    return true;
  }

  if (matchWords(words)) return true;
  for (final a in aliases) {
    final aw = a
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((e) => e.isNotEmpty)
        .toList();
    if (matchWords(aw)) return true;
  }
  return false;
}

/// 仅含 ASCII 字符（拉丁/数字/标点）；这类词无需 CJK 折叠，只需去空白兜底。
bool _isAsciiOnly(String value) {
  for (final rune in value.runes) {
    if (rune > 0x7F) return false;
  }
  return true;
}
