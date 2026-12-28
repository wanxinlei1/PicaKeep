import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/pages/online_comic/declarative_comic_page.dart';
import 'runtime.dart';

ComicSource declarativeComicSource(
    DeclarativeRuntime runtime, String dataPath) {
  final def = runtime.definition;
  final search = def.endpoint('search');
  late ComicSource source;
  source = ComicSource.named(
      key: def.key,
      name: def.name,
      requiresLogin: (def.json['account'] as Map?)?['requiresLogin'] == true,
      sourceDataPath: dataPath,
      onDataLoaded: runtime.bindAccount,
      account: def.json['account'] == null
          ? null
          : AccountConfig(
              login: runtime.login,
              logout: runtime.logout,
              allowReLogin: false,
              infoItems: () async => Res([
                AccountInfoItem(
                    title: '账号', value: source.data['name']?.toString() ?? '')
              ]),
            ),
      favoriteData: def.json['favorites'] == null
          ? null
          : FavoriteData(
              key: def.key,
              title: def.name,
              loadComic: (page, [folder]) async {
                try {
                  final result = await runtime.favorites(page);
                  return Res<List<BaseComic>>(result.items,
                      subData: result.totalPages);
                } catch (_) {
                  return const Res.error('自定义源远端收藏加载失败');
                }
              },
              addOrDelFavorite: (comic, adding) =>
                  runtime.writeFavorite(comic.id, adding),
              allFavoritesId: 'all',
              loadComicInfo: (id) async {
                try {
                  final comic = await runtime.detail(id);
                  return Res(FavoriteInfoPatch(
                      name: comic.title,
                      author: comic.subTitle,
                      tags: comic.tags,
                      coverPath: comic.cover));
                } catch (_) {
                  return const Res.error('自定义源详情加载失败');
                }
              },
            ),
      imageProviderBuilder: runtime.imageProvider,
      comicPageBuilder: (comic) => DeclarativeComicPage(runtime, comic.id),
      searchPageData: search == null
          ? null
          : SearchPageData(
              supportsEmptyKeyword: search['supportsEmpty'] == true,
              defaultOption: search['defaultOption'] as String? ?? '',
              searchOptions: [
                for (final option in search['options'] as List? ?? [])
                  SearchOption(
                      label: (option as Map)['label'] as String,
                      value: option['id'] as String)
              ],
              loadPage: (keyword, page, option) async {
                try {
                  ComicSource.requireOnline(def.key);
                  final result = await runtime.page('search',
                      keyword: keyword, page: page, option: option);
                  return Res<List<BaseComic>>(result.items,
                      subData: result.totalPages ??
                          (result.hasNext ? page + 1 : page));
                } catch (_) {
                  return const Res.error('自定义源搜索失败，请检查配置和网络域');
                }
              }));
  runtime.bindAccount(source);
  return source;
}

class DeclarativeExploreProvider extends ExploreProvider {
  DeclarativeExploreProvider(this.runtime);
  final DeclarativeRuntime runtime;
  List<ExploreEntry> get _entries {
    final browse = runtime.definition.endpoint('browse');
    if (browse == null) return [];
    final declared = browse['entries'] as List? ??
        [
          {
            'id': 'browse',
            'label': browse['label'] ?? '浏览',
            'kind': 'recommend'
          }
        ];
    final options = {
      for (final option in browse['options'] as List? ?? [])
        (option as Map)['id'] as String: ExploreOption(
            id: option['id'] as String, label: option['label'] as String)
    };
    return [
      for (final raw in declared)
        ExploreEntry(
            id: '${runtime.definition.key}.${(raw as Map)['id']}',
            label: raw['label'] as String,
            kind: ExploreSectionKind.values.byName(raw['kind'] as String),
            options: [
              for (final id in raw['options'] as List? ?? options.keys.toList())
                options[id]!
            ],
            defaultOptionId: raw['defaultOption'] as String?,
            singlePage: (browse['pagination'] as Map?)?['mode'] != 'page')
    ];
  }

  @override
  ExploreSourceDescriptor get descriptor => ExploreSourceDescriptor(
      sourceKey: runtime.definition.key,
      name: runtime.definition.name,
      requiresLogin:
          (runtime.definition.json['account'] as Map?)?['requiresLogin'] ==
              true,
      entries: _entries);
  @override
  bool get isLoggedIn =>
      ComicSource.find(runtime.definition.key)?.isLoggedIn ?? false;
  @override
  String get contextFingerprint =>
      '${runtime.scope}:${ComicSource.find(runtime.definition.key)?.onlineGeneration}';
  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
      ExploreRequest request) async {
    final entry = descriptor.entryById(request.entryId);
    if (entry == null || entry.kind != ExploreSectionKind.category) {
      return const ExploreFailure(
          ExploreError(ExploreErrorCode.unsupported, '此源没有分类目录'));
    }
    return ExploreSuccess(
        ExploreDirectory(sourceKey: runtime.definition.key, groups: [
      ExploreCategoryGroup(id: entry.id, title: entry.label, items: [
        for (final option in entry.options)
          ExploreCategoryItem(
              id: option.id,
              label: option.label,
              groupId: entry.id,
              route: ExploreCategoryTarget(
                  kind: 'native', value: option.id, optionId: option.id))
      ])
    ]));
  }

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
      ExploreRequest request) async {
    final result = await loadComics(request);
    if (result.errorOrNull != null) return ExploreFailure(result.errorOrNull!);
    final entry = descriptor.entryById(request.entryId)!;
    return ExploreSuccess(ExploreOverview(
        sourceKey: runtime.definition.key,
        entryId: entry.id,
        sections: [
          ExploreSection(
              id: entry.id,
              title: entry.label,
              entryId: entry.id,
              items: result.dataOrNull!.items,
              moreEntryId: entry.id,
              options: entry.options,
              selectedOptionId: request.options.first,
              isSinglePage: entry.singlePage)
        ]));
  }

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
      ExploreRequest request) async {
    try {
      ComicSource.requireOnline(runtime.definition.key);
      final entry = descriptor.entryById(request.entryId);
      if (entry == null) {
        return const ExploreFailure(
            ExploreError(ExploreErrorCode.invalidArgument, '浏览入口不存在'));
      }
      final page = int.tryParse(request.continuation ?? '1') ?? 1;
      if (page < 1) {
        return const ExploreFailure(
            ExploreError(ExploreErrorCode.invalidArgument, '页码无效'));
      }
      final option = request.category?.optionId ??
          request.options.first ??
          entry.defaultOptionIdOrFirst ??
          '';
      if (option.isNotEmpty && entry.optionById(option) == null) {
        return const ExploreFailure(
            ExploreError(ExploreErrorCode.invalidArgument, '浏览选项不存在'));
      }
      final result = await runtime.page('browse',
          page: page,
          option: option,
          entryId: entry.id.substring(runtime.definition.key.length + 1));
      return ExploreSuccess(ExploreComicPage(
          sourceKey: runtime.definition.key,
          entryId: request.entryId,
          items: result.items,
          totalPages: result.totalPages,
          nextToken: result.hasNext ? '${page + 1}' : null));
    } catch (_) {
      return const ExploreFailure(
          ExploreError(ExploreErrorCode.parse, '自定义源浏览失败，请检查定义'));
    }
  }
}
