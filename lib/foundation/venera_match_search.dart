// venera「反向搜索」的纯函数与薄适配（89 §14.4.3 / §14.6 T7.3 / 124.19）。
//
// 流程（由 `venera_match_runner.dart` 拼装）：
//   目录名 → stripTitleNoise → 候选源序 → 逐源第 1 页搜索
//   → 候选标题相似度（原题与 strip 后取高；≥ 0.85）→ 命中 → 取详情 → 写回。
//   候选源序分两种（124.19）：
//   - 未覆盖档：按标题语言排的内置 4 源（`veneraSearchCandidateSourceKeys` 不传
//     `detailSourceKey`，原行为不变）；
//   - 覆盖档详情失败兜底：**只用该条目的对应源**（传 `detailSourceKey`：归一后的
//     内置小写 key 或 `custom_js_<key>`）——用户 12-26 澄清「不是，只使用对应的源
//     啊，指定源什么的，手动匹配就行了」，所以不夹带内置 4 源，也不扩散到其它 JS 源。
//
// 为什么把这层单独成文件：候选源顺序、相似度口径、可用性检查都是纯函数，
// 可脱离网络与页面单独验证；`online_search_logic.dart` 在页面层且带 UI 状态，
// foundation 不能反向依赖它——这里的可用性判断与它同口径（单点定义在本文件，
// 页面层那条是既有实现，不强行合并以免牵动搜索页）。
//
// 不猜：剥成空 → 不搜（noMatch，由调用方处理）；未达阈值 → 不采纳。

import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/comic_source/search_query.dart' show SearchQuery;
import 'package:picakeep/foundation/comic_title_matcher.dart'
    show
        defaultTitleMatchThreshold,
        stripTitleNoise,
        titleSimilarity;
import 'package:picakeep/network/base_comic.dart' show BaseComic;
import 'package:picakeep/network/res.dart' show Res;

/// 未覆盖档自动反向搜索的候选源（内置 4 源）顺序：日文 → picacg / jm 在先；
/// 英文（无 CJK 的拉丁字母）→ ehentai / nhentai 在先；其它（中文等）→ jm / picacg 在先。
///
/// 按本列表顺序「命中即停」：第一个有候选达到阈值的源被采纳。
///
/// 这 4 源只服务**未覆盖档**（124.13 的旧口径曾让覆盖档兜底也走这 4 源）。
/// 覆盖档详情失败兜底现在**只用该条目对应的源**（124.19）：对应源可以是 JS 源
/// （`custom_js_<key>`），走 `SearchPageData.createSession` + 默认 `jsOptions`
/// （见 [veneraSearchFirstPage]），不再把它压成单值 `option`，所以「多组选项
/// 不兼容单值 option」不再是排除 JS 源的理由；但也**不**把内置 4 源或其它 JS 源
/// 混进兜底，搜不到就留给「指定源 / 手动匹配」。
///
/// 用户 12-26 真机：绅士源（custom_js_wnacg）收藏 aid=401354 站点已删 → 详情
/// `TypeError: cannot read property 'text' of null` → `详情获取失败`；用户问
/// 「可是那不是绅士源吗？在对应的源也不行？」，随后澄清「不是，只使用对应的源啊，
/// 指定源什么的，手动匹配就行了」。
const List<String> veneraMatchSearchSourceOrder = <String>[
  'picacg',
  'jm',
  'ehentai',
  'nhentai',
];

/// 计算某条目的反向搜索候选源顺序。
///
/// 两种入口（124.19）：
/// - **不传 [detailSourceKey]**（未覆盖档）：保持 [veneraMatchSearchSourceOrder] 的
///   四源全集，只按标题字符（不看 UI 语言）排先后——原行为不变：
///   1. 含平假名 / 片假名（U+3040–U+30FF）→ 日文：先 `[picacg, jm]`，再 `[ehentai, nhentai]`；
///   2. 不含 CJK 且含拉丁字母 → 英文：先 `[ehentai, nhentai]`，再 `[picacg, jm]`；
///   3. 其它（含中文、纯符号数字等）→ `[jm, picacg]`，再 `[ehentai, nhentai]`。
/// - **传 [detailSourceKey]**（覆盖档详情失败兜底）：**只返回该条目的对应源**
///   （归一后的详情源 key：内置小写如 `jm`，或 JS 源 `custom_js_<key>` 如
///   `custom_js_wnacg`），不夹带内置 4 源、不追加其它 JS 源、也不按语言改序。
///   对应源搜不到 → 调用方保留原详情失败，交「指定源 / 手动匹配」。
///   显式传空串（没有对应源）→ 空列表，不退回四源乱搜。
List<String> veneraSearchCandidateSourceKeys(
  String title, {
  String? detailSourceKey,
}) {
  if (detailSourceKey != null) {
    final key = detailSourceKey.trim();
    return key.isEmpty ? const <String>[] : <String>[key];
  }
  final hasKana = _containsKana(title);
  if (hasKana) {
    return const <String>['picacg', 'jm', 'ehentai', 'nhentai'];
  }
  final hasCjk = _containsCjk(title);
  final hasLatin = _containsLatinLetter(title);
  if (!hasCjk && hasLatin) {
    return const <String>['ehentai', 'nhentai', 'picacg', 'jm'];
  }
  return const <String>['jm', 'picacg', 'ehentai', 'nhentai'];
}

/// 该搜索源此刻是否可用（与 `online_search_logic.dart` 的前置检查同口径）。
///
/// 条件：已启用、提供 `searchPageData`、需要登录的源已登录。
/// 本函数不区分内置 / 声明式 / JS 源：覆盖档详情失败兜底用对应源反搜时（124.19），
/// 对应源可能是 JS 源（`custom_js_<key>`）——JS 源注册时 `requiresLogin: false`
/// 且带 `searchPageData`（其自身登录态由 JS 源在 `search` 内判断），所以同一套
/// 判定对 JS 源成立；可用性由 runner 的 `_searchSourceUsable`（默认走本函数）按
/// 候选 key 检查（`ComicSource.find`）。未覆盖档的候选序仍只有内置 4 源。
bool veneraSearchSourceUsable(ComicSource source) {
  if (!source.isEnabled) return false;
  final data = source.searchPageData;
  if (data == null) return false;
  if (source.requiresLogin && !source.isLoggedIn) return false;
  return true;
}

/// 反向搜索前把目录名去噪（`stripTitleNoise` 的薄封装；空 → 空）。
///
/// 空串意味着「标题里剥不出作品名」：调用方应归 `noMatch`（需人工指定），
/// 绝不能拿空串去搜（`titleSimilarity('','') == 1.0` 会把任何结果当命中）。
String stripVeneraTitleForSearch(String directoryName) {
  return stripTitleNoise(directoryName).trim();
}

/// 反搜**打分**用的「全量标题」：去掉目录名尾部的重名/跳号后缀 `(N)`。
///
/// 用户 2026-12-26 真机：`[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化](2)`
/// 用 `stripTitleNoise` 后的短词 `たんプリまんが` 去搜能搜出很多结果，但
/// [titleSimilarity] 是整串 Levenshtein 归一相似度——拿短词跟完整候选比，分都
/// 到不了 0.85 → 命中失败。用户定：**打分时把「除 (2) 标号以外的整串标题」加回来**
/// 作全量匹配相似度（原短词分仍保留、取高）；搜索词不变（仍用去噪后的短词去搜）。
///
/// 注意与 `veneraDirectoryName` 无关：这里只是把尾部 `(N)` 去掉后的展示口径标题。
String veneraSearchScoreTitle(String directoryName) {
  final trimmed = directoryName.trim();
  final suffix = RegExp(r'\(\d+\)$').firstMatch(trimmed);
  if (suffix == null) return trimmed;
  final base = trimmed.substring(0, suffix.start).trimRight();
  return base.isEmpty ? trimmed : base;
}

/// 搜索第 1 页（薄适配）：`SearchPageData.openSession(SearchQuery)` 取第 1 页。
///
/// 与 `online_search_logic.dart` 的会话打开方式一致：`option` 用源的默认值；
/// `inputKeyword` 与 `effectiveKeyword` 都用剥离噪音后的标题（不再追加语言条件）。
///
/// JS 源（124.19 覆盖档兜底用对应源）：`openSession` 走 `SearchPageData.createSession`，
/// `SearchQuery.jsOptions` 保持空 Map（默认值）即「每组都用源声明的默认选项」——
/// `buildJsSearchArguments(optionGroups, {})` 对缺省组逐组回落 `_encodeGroup(…, null)`
/// （select → effectiveDefault；multi-select → 默认数组；dropdown → 默认值或 null），
/// 不会把 `option` 硬塞进某一组；源没声明任何组时 `buildJsSearchArguments` 返回 null，
/// 才回退单值 `query.option`（= `data.defaultOption`，多组时为空串 → 空实参）。
/// 不在此处动态构造 `jsOptions`：默认选择由源声明统一决定，与选项表单同一口径。
///
/// 任何异常都吞成 `Res.error`（单源失败由调用方继续下一个候选源）。
Future<Res<List<BaseComic>>> veneraSearchFirstPage(
  ComicSource source,
  String strippedTitle,
) async {
  final data = source.searchPageData;
  if (data == null) {
    return const Res<List<BaseComic>>.error('该来源不支持搜索');
  }
  try {
    final query = SearchQuery(
      sourceKey: source.key,
      inputKeyword: strippedTitle,
      option: data.defaultOption,
      effectiveKeyword: strippedTitle,
    );
    final page = await data.openSession(query)(1);
    return page;
  } catch (error) {
    return Res<List<BaseComic>>.error('搜索失败：$error');
  }
}

/// 一个候选标题的相似度：原题与 `stripTitleNoise(候选)` 两个分数取高。
///
/// 候选标题常带 `【组】` / `[DL版]` 之类噪音；只比对原题会漏掉真正同一作品。
double veneraSearchTitleScore(String strippedTitle, String candidateTitle) {
  final direct = titleSimilarity(strippedTitle, candidateTitle);
  final stripped = stripTitleNoise(candidateTitle);
  if (stripped.isEmpty) return direct;
  final cleaned = titleSimilarity(strippedTitle, stripped);
  return direct >= cleaned ? direct : cleaned;
}

/// 全量标题（去 (N) 标号）对候选的相似度（124.20）。
///
/// 与 [veneraSearchTitleScore] 的区别：这里拿的是**整串**标题，不再用去噪短词。
/// 为什么必须换：短词分里 `stripTitleNoise(候选)` 会把所有候选都剥成同一个
/// `たんプリまんが` → 全部 1.0 并列（只能取先出现的，选错）；整串比才能分得开
/// （真机：正确候选 1.0，别的候选 0.52）。
double veneraSearchFullTitleScore(String fullTitle, String candidateTitle) {
  final direct = titleSimilarity(fullTitle, candidateTitle);
  final stripped = stripTitleNoise(candidateTitle);
  if (stripped.isEmpty) return direct;
  final cleaned = titleSimilarity(fullTitle, stripped);
  return direct >= cleaned ? direct : cleaned;
}

/// 一个被采纳的反向搜索候选：作品 + 相似度（0.0 ~ 1.0）。
class VeneraSearchMatch {
  final BaseComic comic;
  final double similarity;

  const VeneraSearchMatch({required this.comic, required this.similarity});
}

/// 从一页搜索结果里挑出最高分候选；最高分未达 [threshold] → null。
///
/// - 每个候选的分数 = [veneraSearchTitleScore]（原题 / strip 后取高）；
/// - **同分取先出现者**（严格大于才替换）；
/// - [threshold] 默认 `defaultTitleMatchThreshold`（0.85）。
/// - [fullTitle]（124.20）：可选的全量打分标题（`veneraSearchScoreTitle` 去掉 (N)
///   后缀后的整串标题）。**传了它就用全量分**（[veneraSearchFullTitleScore]）
///   取代短词分 —— 短词分会对所有「含同名短词」的候选都打 1.0 并列，选不出
///   真正同一作品；整串分才分得开。`_runSearchStage`（覆盖档兜底 / 未覆盖档
///   反搜都走它）一律传 `veneraSearchScoreTitle(entry.directoryName)`；
///   不传则回退旧短词分（仅供外部按旧口径调用）。
VeneraSearchMatch? pickVeneraSearchCandidate(
  String strippedTitle,
  Iterable<BaseComic> candidates, {
  double threshold = defaultTitleMatchThreshold,
  String? fullTitle,
}) {
  final useFullTitle = fullTitle != null && fullTitle.trim().isNotEmpty;
  BaseComic? bestComic;
  var bestScore = -1.0;
  for (final candidate in candidates) {
    final score = useFullTitle
        ? veneraSearchFullTitleScore(fullTitle, candidate.title)
        : veneraSearchTitleScore(strippedTitle, candidate.title);
    if (score > bestScore) {
      bestScore = score;
      bestComic = candidate;
    }
  }
  if (bestComic == null || bestScore < threshold) return null;
  return VeneraSearchMatch(comic: bestComic, similarity: bestScore);
}

/// 源是否属于未覆盖档自动搜索的内置 4 源（覆盖档兜底只搜对应源，见 124.19）。
bool isVeneraAutoSearchSourceKey(String sourceKey) =>
    veneraMatchSearchSourceOrder.contains(sourceKey);

bool _containsKana(String text) {
  for (final rune in text.runes) {
    if (rune >= 0x3040 && rune <= 0x30FF) return true;
  }
  return false;
}

/// 是否含 CJK 表意文字（汉字；含扩展 A / 兼容区）。
bool _containsCjk(String text) {
  for (final rune in text.runes) {
    if ((rune >= 0x4E00 && rune <= 0x9FFF) ||
        (rune >= 0x3400 && rune <= 0x4DBF) ||
        (rune >= 0xF900 && rune <= 0xFAFF) ||
        (rune >= 0x20000 && rune <= 0x2FA1F)) {
      return true;
    }
  }
  return false;
}

bool _containsLatinLetter(String text) {
  for (final rune in text.runes) {
    if ((rune >= 0x41 && rune <= 0x5A) ||
        (rune >= 0x61 && rune <= 0x7A) ||
        (rune >= 0xFF21 && rune <= 0xFF3A) ||
        (rune >= 0xFF41 && rune <= 0xFF5A)) {
      return true;
    }
  }
  return false;
}
