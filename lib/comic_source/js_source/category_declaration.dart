// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// venera `category` / `categoryComics` 的**纯解析**：不建引擎、不碰磁盘、
// 不依赖 Flutter 引擎栈。与 `explore_declaration.dart` 同一职责，只是对象不同。
//
// 为什么单独成一个文件：这份逻辑被三处复用 ——
// 1. 安装期（`sources.dart` 用临时引擎探针读静态结构，**不读任何函数**）；
// 2. 老索引升级（`sources.dart` 读 `.js` 文本静态解析，用户不用重装源）；
// 3. 运行期补探（`JsExploreProvider` 用引擎补齐动态分组/表达式分类）。
// 三处共用同一套「什么算合法分类声明」的判定；放在这里也让它能被纯 Dart
// 测试覆盖，不必导入 `comic_source.dart`（那条链会拉起账号页、网络单例等）。

import 'models.dart';
import 'explore_declaration.dart' show unescapeJsStringLiteral;

/// 安装期探测 `category` 静态结构时用的 eval name（不调用任何 `loader`）。
const String categoryProbeEvalName = '<probe category>';

/// 运行期补探分类结构时用的 eval name（会调用动态分组的 `loader`）。
const String categoryRuntimeProbeEvalName = '<probe category runtime>';

/// 生成「读取 `category` / `categoryComics` 静态结构」的 JS 表达式（安装期用）。
///
/// 只返回可 JSON 序列化的数据：
/// - `category.title` / `enableRankingPage` / `parts` 元信息；
/// - 每个 part 的 categories（字符串或新式 `{label,target}` 对象都已归一成
///   `{label, category, param}`）；
/// - `categoryComics.optionList` 与 `ranking.options` 的**原始**选项数组
///   （Dart 侧再切「值-文本」）。
///
/// **绝不调用 `p.loader`**：安装期的临时引擎没有可信的用户数据，且 loader 可能
/// 触网/读写设置；动态分组只登记「它是动态的」，条目留给运行期现算。
/// 也绝不返回任何函数值：函数进了索引会让 `jsonEncode` 抛错、整个源装不上
/// （账号能力元信息踩过同一个坑）。
String buildCategoryProbeScript() => _buildCategoryProbeScript(withLoader: false);

/// 生成「运行期补齐分类结构」的 JS 表达式（会 `await` 动态分组的 `loader`）。
///
/// 与 [buildCategoryProbeScript] 的唯一区别：`type: "dynamic"` / 带 `loader`
/// 的分组会真的调用 loader 并归一化返回的 `{label, target}` 条目。单个 loader
/// 抛错只让该分组为空，不影响其它分组（真实源里 lanraragi 在没配置分类时会抛）。
String buildCategoryRuntimeProbeScript() =>
    _buildCategoryProbeScript(withLoader: true);

String _buildCategoryProbeScript({required bool withLoader}) {
  final head = withLoader ? '(async () => {' : '(() => {';
  final loaderCall = withLoader
      // 动态分组的 loader 可能是 async；`await` 对同步返回值也成立。
      ? 'try {'
          ' list = p.loader.call(src);'
          ' if (list && typeof list.then === "function") list = await list;'
          ' } catch (e) { list = []; }'
      : 'list = null;';
  return '$head'
      ' const src = globalThis.__jsSource;'
      ' const cat = src && src.category;'
      ' if (!cat || typeof cat !== "object") return null;'
      ' const text = (v) => (typeof v === "string" ? v : "");'
      // 新式条目把请求参数藏在 target 里，且不同源的字段名不统一：
      // hcomic/kavita/komga 用 attributes.{category,param}；manga_dex 用
      // {action, keyword, param}。这里一次归一，Dart 侧就只看同一种结构。
      ' const targetInfo = (raw) => {'
      '   const t = raw && raw.target;'
      '   const attrs = (t && t.attributes) || {};'
      '   const category = text(attrs.category) || text(t && t.category)'
      '     || text(t && t.keyword) || text(raw && raw.label);'
      '   const param = attrs.param != null ? text(attrs.param)'
      '     : (t && t.param != null ? text(t.param) : null);'
      '   return { label: text(raw && raw.label), category: category, param: param };'
      ' };'
      ' const parts = [];'
      ' const rawParts = Array.isArray(cat.parts) ? cat.parts : [];'
      ' for (let index = 0; index < rawParts.length; index++) {'
      '   const p = rawParts[index];'
      '   if (!p || typeof p !== "object") continue;'
      '   const part = {'
      '     name: text(p.name),'
      '     type: text(p.type) || "fixed",'
      '     itemType: text(p.itemType) || "category",'
      '     randomNumber: typeof p.randomNumber === "number" ? p.randomNumber : null,'
      '     dynamic: typeof p.loader === "function",'
      '     incomplete: false,'
      '     items: [],'
      '   };'
      '   const params = Array.isArray(p.categoryParams) ? p.categoryParams : null;'
      '   const groupParam = typeof p.groupParam === "string" ? p.groupParam : null;'
      '   let list = null;'
      '   if (part.dynamic) {'
      '     $loaderCall'
      '   } else if (Array.isArray(p.categories)) {'
      '     list = p.categories;'
      '   } else if (p.categories != null) {'
      // 分类数组是表达式（如 Object.values(...)）：静态不可读，标 incomplete
      // 让老索引路径知道「这里必须运行期补探」。安装期引擎能求值，一般不会命中。
      '     part.incomplete = true;'
      '   }'
      '   if (Array.isArray(list)) {'
      '     for (let i = 0; i < list.length; i++) {'
      '       const raw = list[i];'
      '       if (typeof raw === "string") {'
      // venera 契约：param 优先 categoryParams[i]，缺省用 groupParam。
      '         const param = params && params[i] != null'
      '           ? String(params[i]) : groupParam;'
      '         part.items.push({ label: raw, category: raw, param: param });'
      '       } else if (raw && typeof raw === "object") {'
      '         const info = targetInfo(raw);'
      '         const label = info.label || info.category;'
      '         const category = info.category || info.label;'
      '         if (!category) continue;'
      '         const param = info.param != null ? info.param : groupParam;'
      '         part.items.push({ label: label, category: category, param: param });'
      '       }'
      '     }'
      '   }'
      '   parts.push(part);'
      ' }'
      ' const cc = src.categoryComics;'
      ' let options = null;'
      ' let ranking = null;'
      ' let hasRankingLoad = false;'
      ' if (cc && typeof cc === "object") {'
      '   if (Array.isArray(cc.optionList)) options = cc.optionList;'
      '   const r = cc.ranking;'
      '   if (r && typeof r === "object") {'
      '     if (Array.isArray(r.options)) ranking = r.options;'
      '     hasRankingLoad = typeof r.load === "function";'
      '   }'
      ' }'
      ' return {'
      '   title: text(cat.title),'
      '   enableRankingPage: cat.enableRankingPage === true,'
      '   parts: parts,'
      '   options: options,'
      '   ranking: ranking,'
      '   hasRankingLoad: hasRankingLoad,'
      ' };'
      '})()';
}

/// 把「选项组 + 用户在结果页选中的单个值」编码成 `categoryComics.load` 的
/// `options` 实参（venera 的 `string[]` 口径）。
///
/// ## 为什么只能覆盖第一组
///
/// 本仓探索结果页的选项条是**单值契约**（`ExploreEntry.options` 一排互斥选项），
/// 一次只能表达一个选择。多组筛选（地区/状态/排序）无法同时给出，所以：
/// 第一组用用户选中的值，其余组用源声明的默认值。这是如实降级：能改的那一维
/// 真的生效，改不了的那几维永远是源默认值，不会假装可改。
///
/// 多选组无默认声明时编成 `'[]'`：源侧普遍 `JSON.parse(options[i])`，空数组是
/// 合法的「什么都不选」。
List<Object?> encodeCategoryLoadOptions(
  List<JsCategoryOptionGroup> groups,
  String? selected,
) {
  if (groups.isEmpty) return const <Object?>[];
  final values = <Object?>[
    for (final group in groups) group.defaultForLoad(),
  ];
  final first = groups.first;
  if (selected != null &&
      selected.isNotEmpty &&
      !first.isMultiSelect &&
      first.hasValue(selected)) {
    values[0] = selected;
  }
  return values;
}

/// 从 `.js` 源文件文本里静态解析 `category` / `categoryComics`（**不建引擎**）。
///
/// ## 返回值的三态
///
/// - [JsCategoryDeclaration.none]：源里没有 `category = { ... }` 声明，明确没有分类；
/// - `null`：找到了声明但对象结构无法可靠解析（保持「未知」，运行期补探）；
/// - 其它：解析结果；表达式/动态分组会让 [JsCategoryDeclaration.needsProbe]
///   为 true —— 页签可以先出现，打开时再用引擎补探。
///
/// ## 解析策略
///
/// 先按 `^[ \t]*category\s*=\s*\{` 定位类字段（真实源全部是这种写法；函数里的
/// 局部变量 `category = category.replaceAll(...)` 不会命中），再做**花括号配对**
/// 跳过字符串/注释拿到对象体，最后用 [_JsLiteralReader] 把对象字面量读成 Dart
/// 数据结构。`Object.values(...)` 这类表达式会被标成 `_unknown` 而不是猜值：
/// 猜错的分类名会把用户带到错误的列表页。
///
/// 只解析**字面量**是关键取舍：真实源里 33 个声明 category 的文件中，固定分组
/// 绝大多数是字面量数组；表达式集中在 nhentai/comick/happy/hot_manga/ykmh/
/// zaimanhua，这些源会走一次运行期补探（引擎初始化本来就要发生），而不是让
/// 静态解析去执行半可信的表达式。
JsCategoryDeclaration? parseCategoryDeclarationFromSource(String sourceText) {
  final marker = _categoryFieldPattern.firstMatch(sourceText);
  if (marker == null) return JsCategoryDeclaration.none;
  final categoryBody =
      _readBalancedBraceText(sourceText, marker.end - 1);
  if (categoryBody == null) return null;
  final category = _JsLiteralReader(categoryBody).readObject();
  if (category == null) return null;

  var needsProbe = false;
  final parts = <JsCategoryPart>[];
  if (category.containsKey('parts')) {
    final rawParts = category['parts'];
    if (rawParts is List) {
      for (final rawPart in rawParts) {
        if (rawPart is! Map) {
          needsProbe = true;
          continue;
        }
        final parsed = _parseLiteralPart(rawPart);
        parts.add(parsed.part);
        if (parsed.incomplete) needsProbe = true;
      }
    } else {
      // parts 是表达式：分组的名字/数量都不可知，只能运行期补探。
      needsProbe = true;
    }
  }

  final optionGroups = <JsCategoryOptionGroup>[];
  final rankingOptions = <JsCategoryOptionValue>[];
  var hasRankingLoad = false;
  final comicsMarker = _categoryComicsFieldPattern.firstMatch(sourceText);
  if (comicsMarker != null) {
    final comicsBody = _readBalancedBraceText(sourceText, comicsMarker.end - 1);
    final comics = comicsBody == null
        ? null
        : _JsLiteralReader(comicsBody).readObject();
    if (comics == null) {
      // 找到 categoryComics 却读不懂：分类条目可能点开后加载不了，补探一次。
      needsProbe = true;
    } else {
      final rawOptionList = comics['optionList'];
      if (rawOptionList is List) {
        for (final rawGroup in rawOptionList) {
          if (rawGroup is! Map) continue;
          final group = JsCategoryOptionGroup.fromRawJs(rawGroup);
          if (group != null) {
            optionGroups.add(group);
          } else if (!_isUnknown(rawGroup)) {
            // 组本身是字面量对象但 options 不是字面量数组：选项值只能运行期拿。
            needsProbe = true;
          }
        }
      } else if (comics.containsKey('optionList') &&
          !_isUnknown(rawOptionList) &&
          rawOptionList != null) {
        needsProbe = true;
      }
      final rawRanking = comics['ranking'];
      if (rawRanking is Map) {
        hasRankingLoad = rawRanking.containsKey('load');
        final rawOptions = rawRanking['options'];
        if (rawOptions is List) {
          for (final rawOption in rawOptions) {
            final option = JsCategoryOptionValue.tryParse(rawOption);
            // 空值也是合法榜期（`"-最新发布"` = 站点默认榜），不能过滤掉：
            // 丢了它默认榜期就会错位到下一档（manhuagui 的实测差异）。
            if (option != null) rankingOptions.add(option);
          }
        }
      } else if (_isUnknown(rawRanking)) {
        // ranking 是表达式：榜单是否可用只能运行期补探。
        needsProbe = true;
      }
    }
  } else if (parts.isNotEmpty) {
    // 有分类分组但完全找不到 categoryComics：结构可疑，运行期补探确认。
    needsProbe = true;
  }

  return JsCategoryDeclaration(
    title: category['title'] is String
        ? (category['title'] as String).trim()
        : '',
    enableRankingPage: category['enableRankingPage'] == true,
    parts: parts,
    optionGroups: optionGroups,
    rankingOptions: rankingOptions,
    hasRankingLoad: hasRankingLoad,
    needsProbe: needsProbe,
  );
}

/// `category = {` 类字段的定位正则。
///
/// 必须锚定行首并允许前导缩进：真实源字段都写在类体里；不锚定会误匹配
/// 函数体内 `category = category.replaceAll(...)` 这类赋值（nhentai 有），
/// 而那是字符串赋值，不是声明。
final RegExp _categoryFieldPattern =
    RegExp(r'^[ \t]*category[ \t]*=[ \t]*\{', multiLine: true);

final RegExp _categoryComicsFieldPattern =
    RegExp(r'^[ \t]*categoryComics[ \t]*=[ \t]*\{', multiLine: true);

/// 解析一个字面量 part 对象；返回「不完整」标记供调用方汇总。
({JsCategoryPart part, bool incomplete}) _parseLiteralPart(
  Map<dynamic, dynamic> raw,
) {
  var incomplete = false;
  final name = _literalString(raw['name']) ?? '';
  final type = _literalString(raw['type']) ?? JsCategoryPart.typeFixed;
  final itemType =
      _literalString(raw['itemType']) ?? JsCategoryPart.itemTypeCategory;
  final dynamicPart =
      raw.containsKey('loader') || type == JsCategoryPart.typeDynamic;

  int? randomNumber;
  final rawRandom = raw['randomNumber'];
  if (rawRandom is num) {
    randomNumber = rawRandom.toInt();
  }

  String? groupParam;
  if (raw.containsKey('groupParam')) {
    final rawGroupParam = raw['groupParam'];
    if (rawGroupParam is String) {
      groupParam = rawGroupParam;
    } else if (rawGroupParam != null && !_isUnknown(rawGroupParam)) {
      // 例如 `groupParam: this.x`：值未知，别猜。
      incomplete = true;
    }
  }

  List<String>? categoryParams;
  if (raw.containsKey('categoryParams')) {
    final rawParams = raw['categoryParams'];
    if (rawParams is List) {
      categoryParams = <String>[];
      for (final param in rawParams) {
        if (param is String) {
          categoryParams.add(param);
        } else if (param is num) {
          categoryParams.add('$param');
        } else if (param == null) {
          categoryParams.add('');
        } else {
          // 参数列表里混进表达式：部分条目猜不出 param，运行期补探。
          incomplete = true;
          break;
        }
      }
    } else if (rawParams != null) {
      incomplete = true;
    }
  }

  final items = <JsCategoryItem>[];
  if (dynamicPart) {
    // 条目由 loader 生成，静态不可读；分组名/类型仍然可用。
  } else if (raw.containsKey('categories')) {
    final rawCategories = raw['categories'];
    if (rawCategories is List) {
      for (var index = 0; index < rawCategories.length; index++) {
        final item = _parseLiteralCategoryItem(
          rawCategories[index],
          index: index,
          categoryParams: categoryParams,
          groupParam: groupParam,
        );
        if (item == null) {
          incomplete = true;
        } else {
          items.add(item);
        }
      }
    } else {
      incomplete = true;
    }
  } else {
    // 既不是 dynamic 也没有 categories：venera 契约里这是坏声明。
    incomplete = true;
  }

  final part = JsCategoryPart(
    name: name.trim(),
    type: type.trim().isEmpty ? JsCategoryPart.typeFixed : type.trim(),
    itemType: itemType.trim().isEmpty
        ? JsCategoryPart.itemTypeCategory
        : itemType.trim(),
    randomNumber: randomNumber,
    items: items,
    isDynamic: dynamicPart,
    incomplete: incomplete,
  );
  return (part: part, incomplete: incomplete);
}

/// 解析一个分类条目：字符串（旧式）或 `{label, target}` 对象（新式）。
JsCategoryItem? _parseLiteralCategoryItem(
  Object? raw, {
  required int index,
  required List<String>? categoryParams,
  required String? groupParam,
}) {
  if (raw is String) {
    // 与引擎探针保持同一口径：categoryParams 对应位置存在就原样用它
    // （空串也是合法 param），只有缺项时才回落 groupParam。
    final param = categoryParams != null && index < categoryParams.length
        ? categoryParams[index]
        : groupParam;
    return JsCategoryItem(label: raw, category: raw, param: param);
  }
  if (raw is! Map) return null;
  final label = _literalString(raw['label']) ?? '';
  final target = raw['target'];
  if (target is! Map) {
    // `target: new PageJumpTarget({...})` 这类表达式：label 能读到，但
    // category/param 读不到。返回一条「只有 label」的条目会让点击后请求错值，
    // 宁可标不完整交给运行期补探。
    return null;
  }
  final attrs = target['attributes'];
  String? category;
  String? param;
  if (attrs is Map) {
    category = _literalString(attrs['category']);
    param = _literalString(attrs['param']);
  }
  // manga_dex 一类新式目标的字段名不同（action/keyword/param）。
  category ??= _literalString(target['category']);
  category ??= _literalString(target['keyword']);
  param ??= _literalString(target['param']);
  final safeLabel = label.isNotEmpty ? label : (category ?? '');
  final safeCategory = category ?? safeLabel;
  if (safeCategory.isEmpty) return null;
  return JsCategoryItem(
    label: safeLabel,
    category: safeCategory,
    param: param ?? groupParam,
  );
}

/// 字面量字符串（非字符串返回 null）。
String? _literalString(Object? value) => value is String ? value : null;

/// 表达式占位哨兵：用于区分「字面量 null」与「这段是表达式，读不出来」。
const Object _unknownValue = _JsUnknown();

class _JsUnknown {
  const _JsUnknown();
}

bool _isUnknown(Object? value) => identical(value, _unknownValue);

/// 从 [text] 的 [startBrace]（必须是 `{`）开始做花括号配对，返回含两侧花括号的
/// 子串；跳过字符串/模板字符串与 `//`、`/* */` 注释。
///
/// 为什么不用正则截取：category 块里有多层嵌套对象与数组、字符串里又可能含
/// 花括号（`"#{{}}"` 之类），必须真正配平才不会截到一半。
String? _readBalancedBraceText(String text, int startBrace) {
  if (startBrace < 0 ||
      startBrace >= text.length ||
      text.codeUnitAt(startBrace) != 0x7B /* { */) {
    return null;
  }
  var depth = 0;
  var index = startBrace;
  while (index < text.length) {
    final code = text.codeUnitAt(index);
    if (code == 0x22 || code == 0x27 || code == 0x60) {
      index = _skipQuoted(text, index);
      if (index < 0) return null;
      continue;
    }
    if (code == 0x2F /* / */ && index + 1 < text.length) {
      final next = text.codeUnitAt(index + 1);
      if (next == 0x2F) {
        final end = text.indexOf('\n', index + 2);
        index = end < 0 ? text.length : end + 1;
        continue;
      }
      if (next == 0x2A) {
        final end = text.indexOf('*/', index + 2);
        index = end < 0 ? text.length : end + 2;
        continue;
      }
      // 正则字面量：真实源的 `load` 里有 `/<li class="...">/g` 这种**带引号**的
      // 正则，不跳过就会把里面的引号当成字符串起点、整体配平错位（ykmh 实测：
      // 扫描在 `load` 的 `}` 处提前收尾，整段 `optionList` 丢失）。
      if (_jsRegexCanStartAt(text, index)) {
        final end = _skipJsRegex(text, index);
        if (end < 0) return null;
        index = end;
        continue;
      }
    }
    if (code == 0x7B) {
      depth++;
    } else if (code == 0x7D) {
      depth--;
      if (depth == 0) return text.substring(startBrace, index + 1);
    }
    index++;
  }
  return null;
}

/// 跳过一段字符串字面量，返回结束引号之后的下标；未闭合返回 -1。
///
/// 模板字符串只按「反引号到反引号」跳过：`${...}` 里的花括号不参与外层配平，
/// 因为整段模板对配平而言就是一个原子。真实源的分类声明里没有模板字符串；
/// 这里只是防它把扫描带偏。
int _skipQuoted(String text, int start) {
  final quote = text.codeUnitAt(start);
  var index = start + 1;
  while (index < text.length) {
    final code = text.codeUnitAt(index);
    if (code == 0x5C /* \ */) {
      index += 2;
      continue;
    }
    if (code == quote) return index + 1;
    if (code == 0x0A && quote != 0x60) return -1;
    index++;
  }
  return -1;
}

/// 判断 `start` 处的 `/` 是不是**正则字面量**的开始（而不是除号）。
///
/// 只需要在一个方向成立的启发式：前一个有效字符是标识符/`)`/`]`/`}` 时按除号
/// 处理，否则按正则处理；`return` / `typeof` 这类关键字后面仍然是正则。
/// 真实源里出问题的只有「`load` 里带引号的正则」这一种，够用即可。
bool _jsRegexCanStartAt(String text, int start) {
  var index = start - 1;
  while (index >= 0) {
    final code = text.codeUnitAt(index);
    if (code == 0x20 ||
        code == 0x09 ||
        code == 0x0A ||
        code == 0x0D ||
        code == 0x0B ||
        code == 0x0C) {
      index--;
      continue;
    }
    final isIdentifierPart = (code >= 0x30 && code <= 0x39) ||
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A) ||
        code == 0x5F ||
        code == 0x24;
    if (isIdentifierPart) {
      // 前一个词是关键字时 `/` 仍是正则（`return /re/`），否则是除号。
      final word = _trailingWordBefore(text, index);
      return word == 'return' ||
          word == 'typeof' ||
          word == 'case' ||
          word == 'in' ||
          word == 'of' ||
          word == 'new' ||
          word == 'delete' ||
          word == 'void' ||
          word == 'throw';
    }
    return code != 0x29 && code != 0x5D && code != 0x7D;
  }
  return true;
}

/// 取 `end` 之前那个标识符词（可能为空串）。
String _trailingWordBefore(String text, int end) {
  var start = end;
  while (start >= 0) {
    final code = text.codeUnitAt(start);
    final isIdentifierPart = (code >= 0x30 && code <= 0x39) ||
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A) ||
        code == 0x5F ||
        code == 0x24;
    if (!isIdentifierPart) break;
    start--;
  }
  return text.substring(start + 1, end + 1);
}

/// 跳过一段正则字面量（含字符类与转义），返回结束 `/`（及其 flags）之后的下标。
///
/// 正则不能跨行：遇到换行即判定不是正则，返回 -1 让调用方按原样继续扫描。
int _skipJsRegex(String text, int start) {
  var index = start + 1;
  var inClass = false;
  while (index < text.length) {
    final code = text.codeUnitAt(index);
    if (code == 0x0A) return -1;
    if (code == 0x5C /* \ */) {
      index += 2;
      continue;
    }
    if (code == 0x5B /* [ */) {
      inClass = true;
    } else if (code == 0x5D /* ] */) {
      inClass = false;
    } else if (code == 0x2F /* / */ && !inClass) {
      index++;
      while (index < text.length) {
        final flag = text.codeUnitAt(index);
        final isLetter = (flag >= 0x41 && flag <= 0x5A) ||
            (flag >= 0x61 && flag <= 0x7A);
        if (!isLetter) break;
        index++;
      }
      return index;
    }
    index++;
  }
  return -1;
}

/// 极简 JS 字面量读取器：只认字符串/数字/布尔/null/数组/对象/注释，
/// 其它表达式统一读成 [_unknownValue]。
///
/// 这不是 JS 解析器，只是「从源文件里安全地抄出静态声明」的工具：真实源里
/// 分类声明的前几个字段都是字面量，函数/表达式集中在最后（load/loader），
/// 我们只需要在读不懂时**停下并标记未知**，绝不猜。
class _JsLiteralReader {
  _JsLiteralReader(this.text) : pos = 0;

  final String text;
  int pos;

  /// 读取一个对象字面量（当前位置必须在 `{`）；结构不完整返回 null。
  Map<String, Object?>? readObject() {
    _skipTrivia();
    if (pos >= text.length || text.codeUnitAt(pos) != 0x7B) return null;
    pos++;
    final map = <String, Object?>{};
    while (true) {
      _skipTrivia();
      if (pos >= text.length) return null;
      if (text.codeUnitAt(pos) == 0x7D /* } */) {
        pos++;
        return map;
      }
      final key = _readKey();
      if (key == null) return null;
      _skipTrivia();
      if (pos >= text.length || text.codeUnitAt(pos) != 0x3A /* : */) {
        return null;
      }
      pos++;
      map[key] = _readValue();
      _skipTrivia();
      if (pos >= text.length) return null;
      final code = text.codeUnitAt(pos);
      if (code == 0x2C /* , */) {
        pos++;
        continue;
      }
      if (code == 0x7D /* } */) {
        pos++;
        return map;
      }
      return null;
    }
  }

  Object? _readValue() {
    _skipTrivia();
    if (pos >= text.length) return _unknownValue;
    final code = text.codeUnitAt(pos);
    if (code == 0x22 || code == 0x27) {
      final end = _skipQuoted(text, pos);
      if (end < 0) return _unknownValue;
      final raw = text.substring(pos + 1, end - 1);
      pos = end;
      return unescapeJsStringLiteral(raw) ?? '';
    }
    if (code == 0x60 /* ` */) {
      // 模板字符串：无插值时就是字符串；有 `${}` 时内容可能是表达式，按未知处理。
      final end = _skipQuoted(text, pos);
      if (end < 0) return _unknownValue;
      final raw = text.substring(pos + 1, end - 1);
      pos = end;
      return raw.contains(r'${') ? _unknownValue : raw;
    }
    if (code == 0x5B /* [ */) {
      final list = _readArray();
      return list ?? _unknownValue;
    }
    if (code == 0x7B /* { */) {
      final map = readObject();
      return map ?? _unknownValue;
    }
    if (_matchWord('true')) return true;
    if (_matchWord('false')) return false;
    if (_matchWord('null')) return null;
    final number = _matchNumber();
    if (number != null) return number;
    return _skipExpression();
  }

  List<Object?>? _readArray() {
    if (pos >= text.length || text.codeUnitAt(pos) != 0x5B) return null;
    pos++;
    final list = <Object?>[];
    while (true) {
      _skipTrivia();
      if (pos >= text.length) return null;
      if (text.codeUnitAt(pos) == 0x5D /* ] */) {
        pos++;
        return list;
      }
      list.add(_readValue());
      _skipTrivia();
      if (pos >= text.length) return null;
      final code = text.codeUnitAt(pos);
      if (code == 0x2C /* , */) {
        pos++;
        continue;
      }
      if (code == 0x5D /* ] */) {
        pos++;
        return list;
      }
      return null;
    }
  }

  /// 读一个对象键：字符串字面量或 ASCII 标识符。
  String? _readKey() {
    if (pos >= text.length) return null;
    final code = text.codeUnitAt(pos);
    if (code == 0x22 || code == 0x27) {
      final end = _skipQuoted(text, pos);
      if (end < 0) return null;
      final raw = text.substring(pos + 1, end - 1);
      pos = end;
      return unescapeJsStringLiteral(raw) ?? raw;
    }
    final start = pos;
    while (pos < text.length) {
      final unit = text.codeUnitAt(pos);
      final isDigit = unit >= 0x30 && unit <= 0x39;
      final isUpper = unit >= 0x41 && unit <= 0x5A;
      final isLower = unit >= 0x61 && unit <= 0x7A;
      if (isDigit || isUpper || isLower || unit == 0x5F || unit == 0x24) {
        pos++;
      } else {
        break;
      }
    }
    if (pos == start) return null;
    return text.substring(start, pos);
  }

  bool _matchWord(String word) {
    if (!text.startsWith(word, pos)) return false;
    final end = pos + word.length;
    if (end < text.length) {
      final unit = text.codeUnitAt(end);
      final isWord = (unit >= 0x30 && unit <= 0x39) ||
          (unit >= 0x41 && unit <= 0x5A) ||
          (unit >= 0x61 && unit <= 0x7A) ||
          unit == 0x5F ||
          unit == 0x24;
      if (isWord) return false;
    }
    pos = end;
    return true;
  }

  static final RegExp _numberPattern = RegExp(
    r'-?(?:0[xX][0-9a-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)',
  );

  num? _matchNumber() {
    final match = _numberPattern.matchAsPrefix(text, pos);
    if (match == null) return null;
    pos = match.end;
    final raw = match.group(0)!;
    return raw.contains('.') || raw.contains('e') || raw.contains('E')
        ? double.tryParse(raw)
        : int.tryParse(raw) ?? int.tryParse(raw, radix: 16);
  }

  /// 跳过一段读不懂的表达式，停在当前层的 `,` / `;` / `}` / `]` 之前。
  ///
  /// 依赖「只跳过不解释」：括号成对计数决定何时到底层；字符串与注释跳过，
  /// 所以 `load: async () => { return "}"; }` 里的花括号/引号不会把位置带偏。
  Object? _skipExpression() {
    var depth = 0;
    while (pos < text.length) {
      final code = text.codeUnitAt(pos);
      if (code == 0x22 || code == 0x27 || code == 0x60) {
        final next = _skipQuoted(text, pos);
        pos = next < 0 ? text.length : next;
        continue;
      }
      if (code == 0x2F && pos + 1 < text.length) {
        final next = text.codeUnitAt(pos + 1);
        if (next == 0x2F) {
          final end = text.indexOf('\n', pos + 2);
          pos = end < 0 ? text.length : end + 1;
          continue;
        }
        if (next == 0x2A) {
          final end = text.indexOf('*/', pos + 2);
          pos = end < 0 ? text.length : end + 2;
          continue;
        }
        // 跳过表达式时同样要跳过正则字面量：否则里面的引号/花括号会带偏扫描。
        if (_jsRegexCanStartAt(text, pos)) {
          final end = _skipJsRegex(text, pos);
          if (end < 0) return _unknownValue;
          pos = end;
          continue;
        }
      }
      if (code == 0x7B || code == 0x5B || code == 0x28) {
        depth++;
        pos++;
        continue;
      }
      if (code == 0x7D || code == 0x5D || code == 0x29) {
        if (depth == 0) return _unknownValue;
        depth--;
        pos++;
        continue;
      }
      if (depth == 0 && (code == 0x2C || code == 0x3B)) {
        return _unknownValue;
      }
      pos++;
    }
    return _unknownValue;
  }

  void _skipTrivia() {
    while (pos < text.length) {
      final code = text.codeUnitAt(pos);
      if (code == 0x20 ||
          code == 0x09 ||
          code == 0x0A ||
          code == 0x0D ||
          code == 0x0B ||
          code == 0x0C) {
        pos++;
        continue;
      }
      if (code == 0x2F && pos + 1 < text.length) {
        final next = text.codeUnitAt(pos + 1);
        if (next == 0x2F) {
          final end = text.indexOf('\n', pos + 2);
          pos = end < 0 ? text.length : end + 1;
          continue;
        }
        if (next == 0x2A) {
          final end = text.indexOf('*/', pos + 2);
          pos = end < 0 ? text.length : end + 2;
          continue;
        }
      }
      break;
    }
  }
}

/// 从安装期/运行期探针返回的 `optionList` 原始数组构造筛选组。
///
/// 单独导出给 `JsExploreProvider` 的「分类点进搜索页」复用：那时手里只有
/// `search.optionList`（同一个「值-文本」格式），不需要再走一遍类型分发。
List<JsCategoryOptionGroup> categoryOptionGroupsFromRaw(Object? raw) {
  if (raw is! List) return const <JsCategoryOptionGroup>[];
  final groups = <JsCategoryOptionGroup>[];
  for (final item in raw) {
    final group = JsCategoryOptionGroup.fromRawJs(item);
    if (group != null) groups.add(group);
  }
  return groups;
}
