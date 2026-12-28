// 依据 venera 公开 JS API 文档（doc/js_comic_source.md 的 Search 章节）自行实现；
// 未复制其源码（GPL-3.0）。
//
// ## 这个文件解决什么
//
// venera 的每个 JS 源可以在 `search` 能力里声明 `optionList`，搜索页据此画出
// 「排序 / 分类 / 语言」等选项。本仓此前把这组声明**摊平**成一条单值列表，于是
// ehentai.js 声明的三组
//
//   分类(multi-select) + 最少星星(dropdown) + 语言(dropdown)
//
// 只剩第一组，且标题被写死成「排序」。本文件现在负责三件事：
//
//   1. 把源声明的 `search.optionList` 解析成可 JSON 序列化的元信息
//      （安装期存进索引，运行期从索引读，全程不需要建引擎）；
//   2. 元信息 → `SearchPageData.optionGroups`（多组，见 `SearchOptionGroup`）；
//   3. 用户选择 → venera `search.load` 的**第二个实参**（按组顺序对齐的
//      `string[]`，元素可以是 `null`）。
//
// ## 声明形态（真实源的唯一形态）
//
// ```js
// search = {
//   load: async (keyword, options, page) => { ... },   // options: string[]
//   optionList: [
//     {
//       type: "select",                       // select | multi-select | dropdown（缺省 select）
//       options: ["mr-最新", "mv-總排行"],     // 「值-显示文本」，按第一个 '-' 切分
//       label: "排序",                        // 选项组标题（可缺省）
//       default: null,                        // select/dropdown 为字符串，multi-select 为数组
//     },
//   ],
// }
// ```
//
// 实测 `build/venera_backup/comic_source/` 里 38 个源：25 个声明了非空
// `optionList`，`type` 只出现过 `select` / `multi-select` / `dropdown` 三种；
// `label` 可缺省（manga_dex.js 的三组都没有 label），`default` 可缺省或 `null`。
// `komiic.js` / `zaimanhua.js` / `hcomic.js` 声明的是空数组 `optionList: []` ——
// 必须解析成「没有选项」而不是「四个空选项」。
//
// ## 实参形态的证据（为什么值是数组、为什么元素可以是 null）
//
// venera `parser.dart:726-729` 生成 `ComicSource.sources.<key>.search.load(
// jsonEncode(keyword), jsonEncode(searchOption), jsonEncode(page))`，
// 而 `searchOption` 的类型是 `List<String>`（`SearchFunction`）。源侧的真实
// 消费方式见 `build/venera_backup/comic_source/` 原文：
//
//   * `manga_dex.js:378`  `if (options[0] !== "any") { order = {...}[options[0]] }`
//     —— 按**位置**取值，默认值是 `default` 里的每一项；
//   * `ehentai.js:468`   `let category = JSON.parse(options[0]); let stars =
//     options[1]; let language = options[2];` —— 多选是 JSON 数组字符串，
//     另两组是裸字符串，且 `if (stars)` / `if (language)` 依赖**falsy** 来判断
//     「不限」，所以没选时必须是 `null` / `''` 而不能是 `"null"`；
//   * `manhuagui.js:788` `if (options[0]) { ... options[0].split("-")[0] }`
//     —— 单选，空串表示「不排序」；
//   * `ccc.js:305`       `options[0] = "&sort_by=" + options[0]` … 按位置拼接。
//
// 也就是说 venera 把「每一组当前值」按**声明顺序**排成一个数组交给源，
// 多选值在数组里是 `JSON.stringify(array)` 得到的字符串。本仓照此编码。

import 'dart:convert';

import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/log.dart';

/// 一条 `optionList` 声明（`type` 之外都已解析成 Dart 值）。
class SearchOptionDeclaration {
  const SearchOptionDeclaration({
    required this.type,
    required this.label,
    required this.options,
    this.defaultValue,
  });

  /// 允许的三种类型；未知类型按 [selectType] 处理（见 [fromJs]）。
  static const String selectType = SearchOptionGroup.selectType;
  static const String multiSelectType = SearchOptionGroup.multiSelectType;
  static const String dropdownType = SearchOptionGroup.dropdownType;

  /// 源声明的 `type`；缺省或未知值一律归为 [selectType]。
  final String type;

  /// 选项组标题（如「排序」）；源没写时为空串，由上层回落成「选项」。
  final String label;

  /// 「值 → 显示文本」的有序映射（保持源里 `options` 数组的顺序）。
  final Map<String, String> options;

  /// 源声明的默认值：`select` / `dropdown` 是字符串，`multi-select` 是数组。
  ///
  /// 原样保留 JSON 值（`String` 或 `List<String>` 或 `null`），因为两种形态
  /// 的语义不同：字符串是「选了哪个」，数组是「选了哪些」。
  final Object? defaultValue;

  bool get isMultiSelect => type == multiSelectType;
  bool get isDropdown => type == dropdownType;
  bool get isEmpty => options.isEmpty;

  /// 默认值里的全部键（多选保留数组顺序），已过滤掉不在 [options] 里的值。
  ///
  /// **必须过滤**：源里 `options[i]` 收到一个它不认识的键时行为差异很大
  /// （有的回落到全量，有的直接报错），而写错的 default 并不少见。
  List<String> get validDefaultKeys {
    final raw = defaultValue;
    final candidates = switch (raw) {
      final String text => text.isEmpty ? const <String>[] : [text],
      final List list => [
          for (final item in list)
            if (item is String && item.isNotEmpty) item,
        ],
      _ => const <String>[],
    };
    return [
      for (final key in candidates)
        if (options.containsKey(key)) key,
    ];
  }

  /// 用户在没有其它来源时的默认选项（单选 / 下拉）。
  ///
  /// 顺序：`default` 里的第一个合法值 → `options` 的第一个值 → 空串。
  String get effectiveDefault {
    final valid = validDefaultKeys;
    if (valid.isNotEmpty) return valid.first;
    return options.isEmpty ? '' : options.keys.first;
  }

  /// 转成 [SearchPageData.optionGroups] 认识的多组选项。
  ///
  /// 空声明返回 null —— 调用方据此不渲染这一组（而不是画一个没有 chip 的标题）。
  SearchOptionGroup? toOptionGroup() => isEmpty
      ? null
      : SearchOptionGroup(
          label: label,
          type: type,
          options: Map<String, String>.unmodifiable(options),
          defaultValue: defaultValue,
        );

  /// 转成**单值契约**的 [SearchOption] 列表（`SearchPageData.searchOptions`）。
  ///
  /// ## 这份转换是给谁用的
  ///
  /// `SearchPageData.searchOptions` 是内置源的老契约（一排互斥选项 + 一个默认值）。
  /// JS 源真正要用的是 [toOptionGroup] 的多组形态，但**仍有老入口只认单值**
  /// （历史记录回放、收藏的搜索词），它们不知道 `optionGroups` 的存在。
  ///
  /// 所以从一条声明派生一份单值视图：值保持源里的原样（含 `&sort=...` 这种
  /// 查询串），显示文本用「值-文本」里 `-` 之后的部分。
  ///
  /// ⚠️ 多选（`multi-select`）也照样转成一个个独立选项：单值契约表达不了
  /// 「同时选多个」，转出来的结果只用于**展示与回放最后一个值**，真正的
  /// 多选提交走多组路径。
  List<SearchOption> toSearchOptions() => [
        for (final entry in options.entries)
          SearchOption(label: entry.value, value: entry.key),
      ];

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        if (label.isNotEmpty) 'label': label,
        'options': options,
        // 多选默认值是数组，必须原样存：只取第一个值会让「将来重装前」丢掉
        // 用户原本勾的组合。
        if (defaultValue != null) 'default': switch (defaultValue) {
          final List<String> list => list,
          final List list => [for (final item in list) '$item'],
          _ => '$defaultValue',
        },
      };

  /// 从容错解析：一条声明坏掉时返回 null（调用方跳过它，不影响其余声明）。
  static SearchOptionDeclaration? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final options = _parseOptions(raw['options']);
    if (options.isEmpty) return null;
    final type = _parseType(raw['type']);
    final rawLabel = raw['label'];
    final label = rawLabel is String ? rawLabel.trim() : '';
    return SearchOptionDeclaration(
      type: type,
      label: label,
      options: options,
      defaultValue: raw['default'],
    );
  }

  /// 从 JS 侧读回来的原始声明解析。
  ///
  /// ⚠️ 安装期 `readPath('__jsSource', 'search.optionList')` 拿到的是 flutter_qjs
  /// 转换后的 Dart 结构：对象是 `Map`、数组是 `List`、字符串是 `String`。**不要**
  /// 整包读 `search`——它的 `load` 是 JS 函数，读回来是 `_JSFunction`，无法序列化。
  ///
  /// 源可能把 `search` 写成 getter（每次访问重新构造），所以这里只接受**已经读
  /// 回来的 `optionList` 值**，由调用方负责「只访问一次」。
  static List<SearchOptionDeclaration> fromJs(Object? rawOptionList) {
    if (rawOptionList is! List) return const [];
    final out = <SearchOptionDeclaration>[];
    for (final item in rawOptionList) {
      final parsed = tryParse(item);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  /// 从索引里的 JSON 列表还原。
  static List<SearchOptionDeclaration> fromJsonList(Object? raw) {
    if (raw is! List) return const [];
    final out = <SearchOptionDeclaration>[];
    for (final item in raw) {
      final parsed = tryParse(item);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  /// 声明列表 → 多组选项，保持源里的声明顺序。
  static List<SearchOptionGroup> toOptionGroups(
      Iterable<SearchOptionDeclaration> declarations) => [
        for (final declaration in declarations)
          if (declaration.toOptionGroup() case final group?) group,
      ];

  /// 多组选项 → 声明列表（[toOptionGroups] 的反向）。
  ///
  /// 用途：运行期探测拿到的是 [SearchOptionGroup]（UI 形态），写回索引时要转成
  /// 声明（持久化形态）。两者字段一一对应，转换不丢信息。
  static List<SearchOptionDeclaration> fromGroups(
          Iterable<SearchOptionGroup> groups) =>
      [
        for (final group in groups)
          if (group.options.isNotEmpty)
            SearchOptionDeclaration(
              type: group.type,
              label: group.label,
              options: Map<String, String>.of(group.options),
              defaultValue: group.defaultValue,
            ),
      ];

  /// `"值-显示文本"` → `(值, 显示文本)`；按**第一个** `-` 切分。
  ///
  /// venera 的 `parser.dart` 也是这么切的（`split.removeAt(0)` + `join("-")`），
  /// 因为显示文本里出现 `-` 很常见（"Popular - Today"、"Custom-Domain"）。
  /// 没有 `-` 的项被丢弃（venera 同样丢弃 `!option.contains("-")` 的项）：
  /// 没有分隔符就没有「值」，这种项是源写错了。
  static (String value, String label)? splitOption(String raw) {
    final text = raw.trim();
    final dash = text.indexOf('-');
    if (dash < 0) return null;
    return (text.substring(0, dash), text.substring(dash + 1));
  }

  static Map<String, String> _parseOptions(Object? raw) {
    final out = <String, String>{};
    if (raw is List) {
      for (final item in raw) {
        if (item is! String) continue;
        final split = splitOption(item);
        if (split == null) continue;
        out[split.$1] = split.$2;
      }
    } else if (raw is Map) {
      // 宽容：个别源把 options 写成 { 值: 显示文本 } 的对象。
      for (final entry in raw.entries) {
        final value = entry.value;
        out['${entry.key}'] = value == null ? '' : '$value';
      }
    }
    return out;
  }

  static String _parseType(Object? raw) {
    final text = raw is String ? raw.trim() : '';
    return switch (text) {
      multiSelectType => multiSelectType,
      dropdownType => dropdownType,
      // 缺省与未知值都按 select：venera 的 parser 也是 `element['type'] ?? 'select'`。
      // 未知类型（源写错）按单选渲染，至少选项是能点的。
      _ => selectType,
    };
  }
}

/// 把「组声明 + 用户选择」解析成 venera `search.load` 要的 `string[]`。
///
/// ## 返回值形态（逐项）
///
/// | 组类型 | 用户没选 | 用户选了 |
/// |---|---|---|
/// | `select` | 源声明的默认值，没有默认值取 `options` 第一项 | 裸值 |
/// | `multi-select` | 默认数组（逐项过滤）→ `'[]'` | `'["0","1"]'` |
/// | `dropdown` | `null`（源用 `if (x)` 判「不限」，必须是真正的 falsy） | 裸值；选 `"-<none>"` 即 `null` |
///
/// ⚠️ 数组里出现 `null` 是**故意**的：`jsonEncode([..., null])` 在 JS 侧就是
/// `null`，正是 venera 自己 `jsonEncode(searchOption)` 的行为。
///
/// 返回 `null` 表示「这个源没有声明任何选项组」，调用方据此改走单值路径。
List<Object?>? buildJsSearchArguments(
  List<SearchOptionGroup> groups,
  Map<int, JsOptionValue> selected,
) {
  if (groups.isEmpty) return null;
  return [
    for (var index = 0; index < groups.length; index++)
      _encodeGroup(groups[index], selected[index]),
  ];
}

Object? _encodeGroup(SearchOptionGroup group, JsOptionValue? value) {
  if (group.isMultiSelect) {
    final List<String> values;
    if (value != null && value.isMulti) {
      values = [
        for (final key in value.multi!)
          if (group.options.containsKey(key)) key,
      ];
    } else {
      values = group.validDefaultKeys.where(group.options.containsKey).toList();
    }
    return jsonEncode(values);
  }
  if (group.isDropdown) {
    if (value == null) {
      // 没有选择记录：用源声明的默认值；没有默认值就是「不限」。
      final raw = group.defaultValue;
      if (raw is String) return raw.isEmpty ? null : raw;
      return null;
    }
    if (value.isNone) return null;
    final single = value.single ?? '';
    // 选中的是 `"-<none>"`（值为空串）→ 交给源 true null，与 venera 一致。
    return single.isEmpty ? null : single;
  }
  // select：必须是真实存在的值，否则回落到「第一个合法默认值 → 第一项」。
  if (value != null && !value.isMulti && !value.isNone) {
    final single = value.single ?? '';
    if (group.options.containsKey(single)) return single;
  }
  return group.effectiveDefault;
}

/// 把源选中的选项值编码成 venera `search.load` 单值路径的 `string[]`。
///
/// 单值路径服务两类调用方：
///   1. **内置源 / 声明式源**（本仓自己的 `SearchPageData.loadPage` 契约，收的是
///      裸字符串）—— 它们不走这里，见 `ComicSource` 的注册；
///   2. **只有一条 `optionList` 声明的 JS 源**：它的实参就是一个只含该值的数组，
///      与多组路径里那一项完全一致（`'mr'` → `'["mr"]'`），所以仍然走
///      [buildJsSearchArguments] 更准确；本函数保留给「已知单值」的调用点与
///      `SearchQuery.option` 的历史兼容。
///
/// ⚠️ 空选项编码成**空串**而不是 `'[]'`：源侧的缺省分支普遍写成
/// `options[0] || "popular"`，空串与空数组在 JS 里都是 falsy，但空串更接近
/// 改动之前的线上行为（`option.isEmpty` 时就是传空串），回退面最小。
String encodeSearchOptionArgument(String option) =>
    option.isEmpty ? '' : jsonEncode(<String>[option]);

/// 解码成单个选项值；无法解析时原样返回（旧格式的裸值就靠这一条）。
String decodeSearchOptionArgument(String argument) {
  final text = argument.trim();
  if (!text.startsWith('[')) return argument;
  try {
    final decoded = jsonDecode(text);
    if (decoded is List) {
      for (final item in decoded) {
        if (item is String && item.isNotEmpty) return item;
      }
      return '';
    }
  } catch (_) {
    // 不是合法 JSON：当成旧格式的裸值。
  }
  return argument;
}

/// 用户选择 → 该组当前应高亮的值（表单与预填共用同一个口径）。
///
/// `query.jsOptions` 里没有这一组时用源声明的默认值。三种类型统一返回
/// [JsOptionValue]，调用方只关心 `contains(key)`。
///
/// 记日志的两处：
///   * 源写的类型不认识时按 `select` 处理（[SearchOptionDeclaration.tryParse]
///     已归一，这里不会再遇到）；
///   * 用户值不在组里（源升级后改了 options）时回落到默认值 —— 这里**不抛错**
///     也不清空查询，只是该组显示默认值、发给源的值也是默认值，两边一致。
JsOptionValue resolveJsOptionValue(SearchOptionGroup group, JsOptionValue? value) {
  if (group.isMultiSelect) {
    if (value == null || !value.isMulti) {
      return JsOptionValue.multi(group.validDefaultKeys);
    }
    final valid = [
      for (final key in value.multi!)
        if (group.options.containsKey(key)) key,
    ];
    if (valid.length != value.multi!.length) {
      Log.warning('搜索选项',
          '源改过「${group.label}」的可选值，已丢弃不再存在的选择：${value.multi}');
    }
    return JsOptionValue.multi(valid);
  }
  if (value == null || value.isMulti) {
    return JsOptionValue.single(group.effectiveDefault);
  }
  if (value.isNone) return value;
  final single = value.single ?? '';
  if (!group.options.containsKey(single)) {
    Log.warning('搜索选项',
        '源改过「${group.label}」的可选值，选择 $single 不存在，回落默认值');
    return JsOptionValue.single(group.effectiveDefault);
  }
  return value;
}

/// 把一组的选择写回查询（其余组原样保留）。
///
/// 单独抽出来是因为在线搜索页与结果页的「搜索选项」弹窗都要改同一份草稿，
/// 两处各写一遍「复制 Map、塞值、copyWith」很容易漏掉其中一个。
SearchQuery withJsOption(SectionQueryBuilderLink link, JsOptionValue value) =>
    _withJsOption(link, value);

/// [withJsOption] 的实现（参数用记录减少接口面：调用方只给下标与值）。
typedef SectionQueryBuilderLink = ({SearchQuery query, int index});

SearchQuery _withJsOption(SectionQueryBuilderLink link, JsOptionValue value) {
  final next = Map<int, JsOptionValue>.from(link.query.jsOptions);
  next[link.index] = value;
  return link.query.copyWith(jsOptions: next);
}
