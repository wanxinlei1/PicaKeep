// 依据 venera 公开 JS API 文档（doc/js_api.md）自行实现；未复制其源码（GPL-3.0）。
//
// `explore` 声明的**纯解析**：不建引擎、不碰磁盘、不依赖 Flutter 引擎栈。
//
// 为什么单独成一个文件：这段逻辑被三处复用 ——
// 1. 安装期（`sources.dart` 用引擎探针读 `{title, type}`）；
// 2. 老索引升级（`sources.dart` 读 `.js` 文本静态解析）；
// 3. 运行期补探（`JsExploreProvider` 读引擎探针结果）。
// 三处共用同一份「什么算合法探索页」的判定；放到这里也让它能被纯 Dart 测试覆盖，
// 不必导入 `comic_source.dart`（那条链会拉起账号页、网络单例等一大片）。

import 'models.dart';

/// 安装期探测 `explore` 数组静态结构时用的 eval name。
///
/// 与 [buildExploreProbeScript] 配套：同一段脚本安装期（`install`）与运行期
/// 老源补探（`JsExploreProvider`）共用，因此公开给测试直接断言生成结果。
const String exploreProbeEvalName = '<probe explore>';

/// 生成「读取 `explore` 声明静态结构」的 JS 表达式。
///
/// 只返回 `[{title, type}]` 两个字符串字段：**`load` / `loadNext` 函数一律不返回**。
/// 原因见 `JsSources` 安装期读取探索页的说明：函数读到 Dart 侧是 `_JSFunction`，
/// 无法序列化进索引，会让整个源装不上（账号能力元信息踩过同一个坑）。
///
/// `title` 可能是 `this.name`（真实源里的写法），在源实例上求值后就是字符串；
/// 非字符串统一降级成空串，由调用方用源名兜底。
String buildExploreProbeScript() => '(() => {'
    ' const source = globalThis.__jsSource;'
    ' const list = source && source.explore;'
    ' if (!Array.isArray(list)) return null;'
    ' return list.map((item) => {'
    '   if (!item || typeof item !== "object") return null;'
    '   const title = typeof item.title === "string" ? item.title : "";'
    '   const type = typeof item.type === "string" ? item.type : "";'
    '   return { title: title, type: type };'
    ' });'
    ' })()';

/// 在**不建引擎**的前提下，从源文件文本里静态解析 `explore` 声明的静态结构。
///
/// ## 为什么需要它（老索引升级）
///
/// `explorePages` 是后加的索引字段。用户已经装好的源在 `installations.json` 里
/// 没有它，而探索页要在启动路径上**同步**装配描述符 —— 不能为几十个源各建一个
/// JS 引擎。`JsSources.load()` 本来就在异步读盘，顺手把 `.js` 文本读出来解析，
/// 一次性把结构补进索引，之后与新装源走同一条注册路径。
///
/// ## 为什么是「正则配对」而不是完整 JS 解析
///
/// 只需要每个探索页条目的前两个字段，而 38 个真实源的写法高度一致
/// （`{ title: "...", type: "...", load: ... }`，`title: this.name` 是唯一变体）。
/// 完整 JS 词法分析必须正确区分正则字面量里的引号与括号（真实源里有
/// `/<a href="...">/g` 这种写法），代价与风险都远高于收益。
///
/// 本函数只接受**已知的四种 type**，并且要求 `title` 与 `type` 相邻（中间只允许
/// 注释/空白）——真实源全部满足（对 `build/venera_backup` 的 38 个源逐条核对过）。
/// 任何不确定的形态一律**不产出**条目：宁可少一个页签让运行期补探，也不把
/// `load` 里的嵌套对象当成探索页。
///
/// 返回值：
/// - `null`：找到了 `explore` 数组但一条能确定的页都没解析出来（结构未知，
///   留给运行期补探）；
/// - `[]`：源里没有 `explore` 声明（明确不支持探索页）；
/// - 非空：解析到的页。
List<JsExplorePageRecord>? parseExplorePagesFromSource(
  String sourceText, {
  required String fallbackTitle,
}) {
  final marker = RegExp(r'\bexplore\s*=\s*\[').firstMatch(sourceText);
  if (marker == null) {
    // `explore = null` / 完全没有声明都按「没有探索页」处理。
    return const <JsExplorePageRecord>[];
  }
  if (RegExp(r'\bexplore\s*=\s*\[\s*\]').hasMatch(sourceText)) {
    return const <JsExplorePageRecord>[];
  }
  // 源的探索声明都在源文件靠前的位置（最大的真实源整份文件约 39KB）；
  // 截断只是防御性上限，避免异常文件把正则拖到很大的范围上。
  final end = (marker.start + 80000).clamp(0, sourceText.length);
  final region = sourceText.substring(marker.start, end);
  final pages = <JsExplorePageRecord>[];
  for (final match in _jsExploreEntryPattern.allMatches(region)) {
    final rawType = (match.group(4) ?? match.group(5) ?? '').trim();
    if (!JsExplorePageRecord.knownTypes.contains(rawType)) continue;
    final title = _firstNonEmpty([
      unescapeJsStringLiteral(match.group(1)),
      unescapeJsStringLiteral(match.group(2)),
      unescapeJsStringLiteral(match.group(3)),
    ]);
    pages.add(JsExplorePageRecord(
      // `title: this.name` 与解析不出的标题都回落到源名：入口 ID 用 index
      // 稳定标识，标题只是展示，不能因为标题怪就让页消失。
      title: title.isEmpty || title.length > 120 ? fallbackTitle : title,
      type: rawType,
    ));
  }
  // 有声明但一条都没确定：结构未知，不写空数组（否则会永久判成"没有"）。
  return pages.isEmpty ? null : pages;
}

/// `explore` 条目的配对正则。
///
/// 形态：`{ [注释] title: "<值>", [注释] type: "<已知类型>"`。
/// `title` 允许四种写法：双引号 / 单引号 / 无插值模板串 / `this.name`。
final RegExp _jsExploreEntryPattern = RegExp(
  r"""\{\s*(?:(?:/\*[\s\S]*?\*/|//[^\n]*\n)\s*)*"""
  r"""title\s*:\s*(?:"((?:[^"\\]|\\.)*)"|'((?:[^'\\]|\\.)*)'|`([^`$]*)`|this\.name)\s*,"""
  r"""\s*(?:(?:/\*[\s\S]*?\*/|//[^\n]*\n)\s*)*"""
  r"""type\s*:\s*(?:"([A-Za-z]+)"|'([A-Za-z]+)')""",
);

/// 取第一个非空字符串（标题的三种字面量写法只会命中一种）。
String _firstNonEmpty(List<String?> candidates) {
  for (final candidate in candidates) {
    if (candidate != null && candidate.isNotEmpty) return candidate;
  }
  return '';
}

/// 还原 JS 字符串字面量里的常用转义；未知转义原样保留（不吞字符）。
///
/// 公开给 `category_declaration.dart` 的静态解析复用：两个文件都要从源文件
/// 文本里读中文标题/分类名，转义还原口径必须只有一份。
String? unescapeJsStringLiteral(String? raw) {
  if (raw == null) return null;
  if (!raw.contains('\\')) return raw;
  final buffer = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final unit = raw.codeUnitAt(i);
    if (unit != 0x5C || i + 1 >= raw.length) {
      buffer.writeCharCode(unit);
      continue;
    }
    final next = raw[i + 1];
    i++;
    switch (next) {
      case 'n':
        buffer.write('\n');
      case 'r':
        buffer.write('\r');
      case 't':
        buffer.write('\t');
      case 'b':
        buffer.write('\b');
      case 'f':
        buffer.write('\f');
      case 'u':
        if (i + 4 < raw.length) {
          final code = int.tryParse(raw.substring(i + 1, i + 5), radix: 16);
          if (code != null) {
            buffer.writeCharCode(code);
            i += 4;
            continue;
          }
        }
        buffer.write('u');
      case 'x':
        if (i + 2 < raw.length) {
          final code = int.tryParse(raw.substring(i + 1, i + 3), radix: 16);
          if (code != null) {
            buffer.writeCharCode(code);
            i += 2;
            continue;
          }
        }
        buffer.write('x');
      default:
        buffer.write(next);
    }
  }
  return buffer.toString();
}
