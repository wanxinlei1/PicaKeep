import 'dart:convert';

import 'package:picakeep/foundation/log.dart';

enum SearchLanguage {
  defaultPreference('默认'),
  unrestricted('不限'),
  chinese('中文'),
  english('英文'),
  japanese('日文');

  const SearchLanguage(this.label);
  final String label;
  String? get rawValue => switch (this) {
        chinese => 'chinese',
        english => 'english',
        japanese => 'japanese',
        _ => null,
      };
  static SearchLanguage fromLegacy(int? index) => switch (index) {
        1 => chinese,
        2 => english,
        3 => japanese,
        _ => unrestricted,
      };
}

class EhSearchFilters {
  const EhSearchFilters(
      {this.categoryMask = 1023,
      this.startPages,
      this.endPages,
      this.minStars,
      this.expunged = false});

  /// Included categories; EH's wire format uses the complement.
  final int categoryMask;
  final int? startPages, endPages, minStars;
  final bool expunged;
  int get fCats => 1023 ^ categoryMask;
  String? get validationError {
    if (categoryMask <= 0 || categoryMask > 1023) return '至少选择一个分类';
    if ((startPages ?? 0) < 0 || (endPages ?? 0) < 0) return '页数必须为非负整数';
    if (startPages != null && endPages != null && startPages! > endPages!) {
      return '起始页数不能大于结束页数';
    }
    if (minStars != null && (minStars! < 0 || minStars! > 5)) {
      return '评分须为 0 至 5';
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'categories': categoryMask,
        'from': startPages,
        'to': endPages,
        'stars': minStars,
        'deleted': expunged
      };
}

/// Raw input, display text and the effective wire keyword remain distinct.
/// Instances are snapshots; form drafts never mutate an active request.
class SearchQuery {
  /// ⚠️ **必须保持 `const`**：大量调用点与测试用 `const SearchQuery(...)`
  /// 构造（历史回放、收藏回放、结果页测试等）。`jsOptions` 的默认值是
  /// `const <int, JsOptionValue>{}`，就是为了让整个构造函数仍可 const——
  /// 换成 `{}`（运行时 Map）会让所有 `const SearchQuery(...)` 立刻编译失败。
  const SearchQuery(
      {required this.sourceKey,
      required this.inputKeyword,
      this.option = '',
      this.jsOptions = const <int, JsOptionValue>{},
      this.language = SearchLanguage.defaultPreference,
      this.ehFilters = const EhSearchFilters(),
      this.bypassSiteFilters = false,
      String? effectiveKeyword})
      : _effectiveKeyword = effectiveKeyword;
  final String sourceKey, inputKeyword;

  /// **单值**选项：内置源 / 声明式源的排序。JS 源走 [jsOptions]，这里保持空串。
  final String option;

  /// **多组**选项（JS 源）：「组在 `SearchPageData.optionGroups` 里的下标」→
  /// 该组选中的值。没有出现的组按源声明的默认值处理。
  ///
  /// 用下标而不是组标题当键，是因为 venera 的实参是**按声明顺序对齐的数组**，
  /// 组本身没有 id、标题还可能重复或为空。
  final Map<int, JsOptionValue> jsOptions;
  final SearchLanguage language;
  final EhSearchFilters ehFilters;

  /// EH 站点过滤器旁路开关（默认关闭）。放在顶层而不是 [EhSearchFilters]：
  /// `OnlineSearchLogic.prepare` 在选「同人/漫画/3星/4星」时会重建 filters，
  /// 只搬五个筛选字段，放在里面的开关会被静默丢掉。
  final bool bypassSiteFilters;
  final String? _effectiveKeyword;
  String get effectiveKeyword => _effectiveKeyword ?? inputKeyword;
  String get displayLabel => inputKeyword.isEmpty ? '筛选搜索' : inputKeyword;

  /// 复制查询。
  ///
  /// [option]：传 `null` 保留原值，传空串表示显式清空（与旧行为一致）。
  /// [jsOptions]：**传 `null` 保留原值**；要清空请传 `const {}`。两者语义不同，
  /// 切源时确实需要把上一个源的多组值清掉，不能靠「空 Map 当未传」糊过去。
  SearchQuery copyWith(
          {String? sourceKey,
          String? inputKeyword,
          String? option,
          Map<int, JsOptionValue>? jsOptions,
          SearchLanguage? language,
          EhSearchFilters? ehFilters,
          bool? bypassSiteFilters,
          String? effectiveKeyword}) =>
      SearchQuery(
          sourceKey: sourceKey ?? this.sourceKey,
          inputKeyword: inputKeyword ?? this.inputKeyword,
          option: option ?? this.option,
          jsOptions: jsOptions ?? this.jsOptions,
          language: language ?? this.language,
          ehFilters: ehFilters ?? this.ehFilters,
          bypassSiteFilters: bypassSiteFilters ?? this.bypassSiteFilters,
          effectiveKeyword: effectiveKeyword);

  /// 多组值按**下标排序后**编码：`Map` 的迭代顺序不参与相等语义，而
  /// `jsonEncode` 会照抄插入顺序；不排序会让「同样的选择、不同的写入顺序」成为
  /// 两条不相等的查询，表现为「点了确认却白重搜一次」。
  String get fingerprint => jsonEncode([
        sourceKey,
        inputKeyword,
        effectiveKeyword,
        option,
        [
          for (final key in jsOptions.keys.toList()..sort())
            [key, jsOptions[key]!.toJson()],
        ],
        language.name,
        // 开关变化必须让两条查询不相等，否则结果页「确认且值变化才重搜」
        // 会把只改了开关的确认当成无变化而提前 return。
        bypassSiteFilters,
        ehFilters.toJson()
      ]);
  @override
  bool operator ==(Object other) =>
      other is SearchQuery && fingerprint == other.fingerprint;
  @override
  int get hashCode => fingerprint.hashCode;
}

/// 一个 JS 源选项组当前选中的值。
///
/// ## 为什么用显式联值而不是裸 `Object?`
///
/// 三种 `type` 交给源的形态完全不同（源侧证据见 `search_option_list.dart`）：
///   - `select` → 裸字符串（`options[0]` 直接当排序键）；
///   - `multi-select` → **JSON 数组字符串**（源里写 `JSON.parse(options[0])`），
///     并且「一个都不选」是合法状态（`'[]'`）；
///   - `dropdown` → 字符串或 `null`（源里写 `if (stars)` / `if (language)`），
///     `"-<none>"` 这类空值项必须传 `null`，而 `f_srdd=0` 与「不限星级」不是
///     同一件事。
///
/// 用 `Object?` 会把「空串 / 空数组 / null」三种含义混成一团，渲染端与编码端
/// 都只能靠猜 —— 所以这里把三种"没选"显式区分开。
class JsOptionValue {
  /// `select` / `dropdown` 的已选值。
  const JsOptionValue.single(String this.single) : multi = null, isNone = false;

  /// 显式「不选」（源收到 `null`）。
  const JsOptionValue.none() : single = null, multi = null, isNone = true;

  /// `multi-select` 的已选集合（保持用户勾选顺序；空集合是合法状态）。
  const JsOptionValue.multi(List<String> this.multi)
      : single = null,
        isNone = false;

  final String? single;
  final List<String>? multi;
  final bool isNone;

  bool get isMulti => multi != null;

  /// 该组在当前值下是否勾选了 [key]（三种类型统一口径，供表单高亮）。
  bool contains(String key) {
    if (isNone) return key.isEmpty;
    final list = multi;
    if (list != null) return list.contains(key);
    return single == key;
  }

  /// 序列化：只服务 [SearchQuery.fingerprint]，不需要能反解成对象。
  Object? toJson() => isNone
      ? const ['none']
      : multi != null
          ? ['multi', multi]
          : ['single', single ?? ''];

  /// 从容错解析（入参是本类 [toJson] 的输出）。
  ///
  /// 认不出的形状返回 null 并记日志，绝不抛错：查询本身不落盘（历史只存
  /// 关键词、查询收藏只存 `source:keyword`），这里只防将来有人把指纹读回来。
  static JsOptionValue? fromJson(Object? decoded) {
    if (decoded is! List || decoded.isEmpty) {
      Log.warning('搜索选项', '无法识别的多组选项值：$decoded');
      return null;
    }
    switch (decoded.first) {
      case 'none':
        return const JsOptionValue.none();
      case 'multi':
        final list = decoded.length > 1 ? decoded[1] : null;
        if (list is! List) {
          Log.warning('搜索选项', '多选值不是数组：$decoded');
          return null;
        }
        return JsOptionValue.multi([
          for (final item in list)
            if (item is String) item,
        ]);
      case 'single':
        final value = decoded.length > 1 ? decoded[1] : null;
        return value is String ? JsOptionValue.single(value) : null;
      default:
        Log.warning('搜索选项', '无法识别的多组选项值：$decoded');
        return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is JsOptionValue &&
      other.isNone == isNone &&
      other.single == single &&
      _sameList(other.multi, multi);

  @override
  int get hashCode =>
      Object.hash(isNone, single, multi?.join('\u0000'));

  static bool _sameList(List<String>? a, List<String>? b) {
    if (a == null || b == null) return identical(a, b);
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// Only simple, standalone language clauses can be safely edited. Complex
/// expressions remain user-owned and produce a visible conflict.
String buildEffectiveSearchKeyword(String raw, SearchLanguage choice,
    {required bool supportsLanguage, int? defaultLanguageIndex}) {
  final text = raw.trim();
  if (!supportsLanguage) return text;
  final clause = RegExp(
      r'(?<!\S)language:(?:"(chinese|english|japanese)\$?"|(chinese|english|japanese)\$?)(?!\S)',
      caseSensitive: false);
  bool quotedAt(int offset) {
    var open = false;
    for (var i = 0; i < offset; i++) {
      if (text[i] == '"' && (i == 0 || text[i - 1] != r'\')) open = !open;
    }
    return open;
  }

  final matches =
      clause.allMatches(text).where((m) => !quotedAt(m.start)).toList();
  var remaining = text;
  for (final match in matches.reversed) {
    remaining = remaining.replaceRange(match.start, match.end, '');
  }

  final hasComplexLanguage =
      RegExp(r'language\s*:', caseSensitive: false).hasMatch(remaining) ||
          (matches.isNotEmpty &&
              RegExp(r'\bOR\b|[|()]', caseSensitive: false).hasMatch(text));
  if (hasComplexLanguage || matches.length > 1) {
    if (choice == SearchLanguage.defaultPreference) return text;
    throw const FormatException('语言条件存在复杂或冲突语法，请先修改关键词中的 language 条件');
  }
  if (choice == SearchLanguage.defaultPreference && matches.isNotEmpty) {
    return text;
  }
  final selected = choice == SearchLanguage.defaultPreference
      ? SearchLanguage.fromLegacy(defaultLanguageIndex)
      : choice;
  final keyword =
      choice == SearchLanguage.defaultPreference ? text : remaining.trim();
  final language = selected.rawValue;
  return language == null
      ? keyword
      : [keyword, 'language:$language'].where((v) => v.isNotEmpty).join(' ');
}
