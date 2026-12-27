import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/comic_source/js_source/load_outcome.dart'
    show JsRuntimeUnavailableException;
import 'package:picakeep/comic_source/search_query.dart' show SearchQuery;
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/network/komiic_network/komiic_network.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/network/pixiv_network/pixiv_network.dart';
import 'package:picakeep/network/res.dart' show Res;

import '../ai_js_sources.dart';
import '../ai_sources.dart';
import '../ai_tool.dart';

/// 内置 6 源的静态顺序（与历史 schema enum 一致）；当前给 AI 用的 JS 源追加其后。
const List<String> _builtInSearchSources = <String>[
  aiSourcePicacg,
  aiSourceJm,
  aiSourceEhentai,
  aiSourceNhentai,
  aiSourcePixiv,
  aiSourceKomiic,
];

class SearchOnlineTool extends AiTool {
  const SearchOnlineTool();

  @override
  String get name => 'search_online';

  @override
  String get description => '搜索在线漫画源，返回候选漫画的基础信息。';

  /// 当前应暴露给模型的在线来源：内置 6 源（原序）+ `aiActiveJsSourceKeys()`
  /// （能力开关开启 ∧ 已勾选 ∩ 已安装且启用，按源显示名/key 排序）。
  ///
  /// 127 §C：`parametersSchema` 原先只有静态 6 源；有 `allowedSources` 限制时
  /// `constrainAiToolSchemasBySources` 会用 `orderedAiSourceKeys()` 覆盖 enum
  /// （已含 active JS 源），但**无限制**时 schema 原样给模型 → JS 源必须在
  /// schema 自身里动态出现。每次读 schema 重新计算（不缓存），设置切换 / 装源 /
  /// 停用后立即生效。
  List<String> _currentSources() => <String>[
        ..._builtInSearchSources,
        ...aiActiveJsSourceKeys(),
      ];

  String _sourceDescription(List<String> jsSources) {
    final builtIn = _builtInSearchSources.join(' / ');
    if (jsSources.isEmpty) {
      return '在线源：$builtIn。JS 自定源：custom_js_<key>（当前未启用；'
          '需先在 AI 设置开启「JS 自定源」并勾选对应源）';
    }
    return '在线源：$builtIn。JS 自定源：custom_js_<key>（当前启用：'
        '${jsSources.join('、')}）';
  }

  @override
  Map<String, Object?> get parametersSchema {
    final sources = _currentSources();
    final jsSources = sources.sublist(_builtInSearchSources.length);
    return {
      'type': 'object',
      'properties': {
        'source': {
          'type': 'string',
          'enum': sources,
          'description': _sourceDescription(jsSources),
        },
        'keyword': {'type': 'string', 'description': '搜索关键词'},
        'page': {'type': 'integer', 'description': '页码，默认1'},
      },
      'required': ['source', 'keyword'],
    };
  }

  @override
  Future<AiToolResult> execute(Map<String, dynamic> args) async {
    final source = normalizeAiSource(args['source']);
    final keyword = args['keyword']?.toString().trim() ?? '';
    final page = _intArg(args['page']) ?? 1;
    if (source == null) return const AiToolResult.failure('unsupported source');
    if (keyword.isEmpty) {
      return const AiToolResult.failure('keyword is required');
    }
    if (page <= 0) return const AiToolResult.failure('page must be >= 1');

    // 127 §C：JS 自定源走源声明的搜索会话；下面 switch 仍是 6 个内置源的既有
    // 分支与返回形状（未改）。
    if (isAiJsSourceKey(source)) {
      return _executeJsSearch(source, keyword, page);
    }

    switch (source) {
      case aiSourcePicacg:
        final res = await PicacgNetwork().search(keyword, 'dd', page);
        if (res.error) return AiToolResult.failure(res.errorMessageWithoutNull);
        return AiToolResult.success({
          'source': source,
          'page': page,
          'items': res.data
              .map((comic) => _baseComicJson(comic, source: source))
              .toList(),
          'note': 'picacg 搜索结果含 pages 字段，映射为 pageCount。',
        });
      case aiSourceJm:
        final res = await JmNetwork().search(keyword, 'mr', page);
        if (res.error) return AiToolResult.failure(res.errorMessageWithoutNull);
        return AiToolResult.success({
          'source': source,
          'page': page,
          'maxPage': res.subData,
          'items': res.data
              .map((comic) => _baseComicJson(comic, source: source))
              .toList(),
          'note': 'jm 搜索结果不含 pageCount。',
        });
      case aiSourceEhentai:
        if (page != 1) {
          return const AiToolResult.failure(
              'ehentai 搜索使用 next 游标；AI地基本轮仅支持第一页');
        }
        final res = await EhNetwork().search(keyword);
        if (res.error) return AiToolResult.failure(res.errorMessageWithoutNull);
        final galleries = res.data;
        return AiToolResult.success({
          'source': source,
          'page': page,
          'hasNext': galleries.next != null,
          'items': galleries.galleries.map(_ehBriefJson).toList(),
          'note': 'ehentai 搜索结果含 pages 字段，映射为 pageCount；翻页为 next 游标，本工具暂不暴露。',
        });
      case aiSourceNhentai:
        final res = await NhentaiNetwork().search(keyword, page);
        if (res.error) return AiToolResult.failure(res.errorMessageWithoutNull);
        return AiToolResult.success({
          'source': source,
          'page': page,
          'maxPage': res.subData,
          'items': res.data
              .map((comic) => _baseComicJson(comic, source: source))
              .toList(),
          'note': 'nhentai 搜索结果不含 pageCount/author。',
        });
      case aiSourcePixiv:
        // 排序固定用最新（date_d）；Pixiv 的 popular* 排序需要 Premium，
        // 不在 AI 工具里暴露，避免模型选到必然失败的排序。
        final res = await PixivNetwork().search(keyword, page, 'date_d');
        if (res.error) return AiToolResult.failure(res.errorMessageWithoutNull);
        return AiToolResult.success({
          'source': source,
          'page': page,
          'maxPage': res.subData,
          'items': res.data
              .map((comic) => _baseComicJson(comic, source: source))
              .toList(),
          'note': 'pixiv 搜索固定 mode=safe（不含 R-18）；'
              '结果含 illustType（2 为 Ugoira 动图）与 pageCount。',
        });
      case aiSourceKomiic:
        // Komiic 的搜索 GraphQL operation 不接受分页参数，只返回第一页；
        // 这里对 page > 1 直接返回空结果，避免模型以为还能继续翻。
        if (page > 1) {
          return AiToolResult.success({
            'source': source,
            'page': page,
            'maxPage': 1,
            'items': const <Object?>[],
            'note': 'komiic 搜索接口不支持分页，仅返回第一页；page>1 必为空。',
          });
        }
        final res = await KomiicNetwork().search(keyword);
        if (res.error) return AiToolResult.failure(res.errorMessageWithoutNull);
        return AiToolResult.success({
          'source': source,
          'page': page,
          'maxPage': 1,
          'items': res.data
              .map((comic) => _baseComicJson(comic, source: source))
              .toList(),
          'note': 'komiic 搜索接口不支持分页，仅返回第一页；'
              '结果标签来自 categories，updateTime 为最近更新时间。',
        });
    }
    return const AiToolResult.failure('unsupported source');
  }

  /// JS 自定源搜索（127 §C）。
  ///
  /// 前置可用性与 `veneraSearchSourceUsable` / `online_search_logic.prepare`
  /// 同口径：已安装且启用、提供 `searchPageData`、需要登录的源已登录；三项分开
  /// 给出可读文案（未安装/卸载仍是内置未知源同款 `unsupported source`）。
  ///
  /// 取数走 `SearchPageData.openSession(SearchQuery)`（与 `veneraSearchFirstPage`
  /// 和在线搜索页同一入口）：`option` 用源默认值，`jsOptions` 留空 → JS 源
  /// `createSession` 用 `buildJsSearchArguments(groups, {})` 逐组回落源声明默认
  /// 值，不硬造选择；没有选项组的源按空实参/单值兜底。不直接调 `runtime.search`，
  /// 保证搜索页 / 反搜 / AI 三处发给源的实参口径一致。
  ///
  /// 返回形状与内置源分支对齐：`{source, page, maxPage?, items, note}`；`maxPage`
  /// 只在 `Res.subData` 是源声明的整数最大页时带上（源没给就不写，别把「未知」
  /// 说成 1）。`items` 复用 [_baseComicJson]（JS 的 `CustomComic` 有
  /// id/title/subTitle/cover/tags；author 取 subTitle，无 pageCount 字段）。
  Future<AiToolResult> _executeJsSearch(
    String sourceKey,
    String keyword,
    int page,
  ) async {
    final jsSource = ComicSource.find(sourceKey);
    if (jsSource == null) {
      // 形态合法但当前没有已安装的 JS 源（未安装 / 已卸载）。
      return const AiToolResult.failure('unsupported source');
    }
    if (!jsSource.isEnabled) {
      return const AiToolResult.failure('JS 源已停用，请先在来源设置里启用');
    }
    // 「给 AI 用的 JS 源」闸门（127）：能力开关开 ∧ 已勾选（`aiActiveJsSourceKeys`）。
    // schema enum 已按 active 集合收窄；模型凭历史上下文或被注入的文本幻觉调用
    // 未激活的 JS 源时，必须在这里本地拒绝（与 download_comic / 队列同一口径）。
    // 放在 isEnabled 之后：停用的源先给可读原因，而不是笼统的 unsupported。
    if (!aiActiveJsSourceKeys().contains(sourceKey)) {
      return const AiToolResult.failure('unsupported source');
    }
    final data = jsSource.searchPageData;
    if (data == null) {
      return const AiToolResult.failure('该来源不支持搜索');
    }
    if (jsSource.requiresLogin && !jsSource.isLoggedIn) {
      return const AiToolResult.failure('该来源需要登录后才能搜索，请先在账号页登录');
    }

    final Res<List<BaseComic>> result;
    try {
      final query = SearchQuery(
        sourceKey: jsSource.key,
        inputKeyword: keyword,
        option: data.defaultOption,
        effectiveKeyword: keyword,
      );
      result = await data.openSession(query)(page);
    } catch (error) {
      // 不把堆栈带进工具结果（会进模型上下文与会话存档）；异常文案压成单行并限长。
      return AiToolResult.failure('搜索失败：${_jsErrorText(error)}');
    }
    if (result.error) {
      return AiToolResult.failure(result.errorMessageWithoutNull);
    }
    final comics = result.dataOrNull;
    if (comics == null) {
      return const AiToolResult.failure('搜索失败：来源未返回结果');
    }
    final maxPage = result.subData;
    return AiToolResult.success({
      'source': sourceKey,
      'page': page,
      if (maxPage is int) 'maxPage': maxPage,
      'items': comics
          .map((comic) => _baseComicJson(comic, source: sourceKey))
          .toList(),
      'note': 'JS 自定源搜索结果直接映射源返回的 comics：author 取自 subTitle，'
          '不含 pageCount/description；maxPage 仅在源返回时给出。',
    });
  }

  /// 异常 → 单行短文案（不带堆栈、限长 200）。
  ///
  /// JS 运行时取不到时用 [JsRuntimeUnavailableException.userMessage]（病因 +
  /// 出路），其余异常退回 `toString()`（如 `StateError('JS 源 x 搜索失败')`）。
  String _jsErrorText(Object error) {
    final raw =
        error is JsRuntimeUnavailableException ? error.userMessage : error.toString();
    final text = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return '未知错误';
    return text.length <= 200 ? text : '${text.substring(0, 200)}…';
  }

  Map<String, Object?> _baseComicJson(
    BaseComic comic, {
    required String source,
  }) =>
      {
        'id': comic.id,
        'title': comic.title,
        'author': resolveSourceAuthors(
          source: source,
          flatTags: comic.tags,
          fallbackAuthor: comic.subTitle,
        ).join(', '),
        'coverUrl': comic.cover,
        'tags': comic.tags,
        if (comic is PicacgComicItemBrief && comic.pages != null)
          'pageCount': comic.pages,
      };

  Map<String, Object?> _ehBriefJson(EhGalleryBrief comic) => {
        'id': comic.id,
        'title': comic.title,
        'author': resolveSourceAuthors(
          source: aiSourceEhentai,
          flatTags: comic.tags,
        ).join(', '),
        'coverUrl': comic.cover,
        'tags': comic.tags,
        if (comic.pages != null) 'pageCount': comic.pages,
      };

  int? _intArg(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }
}
