import 'declarative_account_actions.dart';
import 'dart:async';
import 'package:picakeep/foundation/declarative_identity.dart'
    show declarativeReference;
import 'package:flutter/material.dart';
import 'package:picakeep/components/bounded_comic_preview.dart';
import 'package:picakeep/foundation/comic_preview.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'base_online_comic_page.dart';
import 'chapter_download_selection.dart';
import 'local_favorite_actions.dart';

class DeclarativeComicPage extends BaseOnlineComicPage<DeclarativeDetail> {
  const DeclarativeComicPage(this.runtime, this.comicId, {super.key});
  final DeclarativeRuntime runtime;
  final String comicId;
  @override
  String get tag => '${runtime.scope}:$comicId';
  @override
  String get id => comicId;
  @override
  String get sourceKey => runtime.definition.key;
  @override
  String get source => runtime.definition.name;
  @override
  Future<Res<DeclarativeDetail>> loadData() async {
    try {
      ComicSource.requireOnline(sourceKey);
      return Res(await runtime.detail(comicId));
    } catch (_) {
      return const Res.error('自定义源详情加载失败，请检查配置或启用状态');
    }
  }

  @override
  String? extractTitle(DeclarativeDetail data) => data.title;
  @override
  String? extractCover(DeclarativeDetail data) => data.cover;
  @override
  String? extractSubTitle(DeclarativeDetail data) => data.subTitle;
  @override
  String? extractDescription(DeclarativeDetail data) => data.description;
  @override
  Map<String, List<String>>? extractTags(DeclarativeDetail data) =>
      {'标签': data.tags};
  @override
  List<String>? extractEpisodes(DeclarativeDetail data) =>
      data.chapters.values.toList();
  @override
  void onTagTap(BuildContext context, String tag, String category) {
    if (runtime.definition.endpoint('search') == null) return;
    Navigator.of(context).push(AppPageRoute(
        builder: (_) => OnlineSearchResultPage(
            keyword: tag,
            source: ComicSource.require(sourceKey),
            option:
                ComicSource.require(sourceKey).searchPageData!.defaultOption)));
  }

  @override
  void onRead(BuildContext context, DeclarativeDetail data,
      {int ep = 1}) async {
    await History.ensureForLocalRead(
        target: 'declarative:${runtime.installationId}:${data.id}',
        type: HistoryType(sourceKey.hashCode),
        title: data.title,
        subtitle: data.subTitle,
        cover: data.cover,
        ep: ep);
    if (!context.mounted) return;
    Navigator.of(context).push(AppPageRoute(
        builder: (_) =>
            ComicReadingPage(DeclarativeReadingData(runtime, data), 1, ep)));
  }

  FavoriteItem _favorite(DeclarativeDetail data) => FavoriteItem(
      target: declarativeReference(runtime.installationId, data.id),
      name: data.title,
      coverPath: data.cover,
      author: data.subTitle,
      type: FavoriteType(sourceKey.hashCode),
      tags: data.tags);

  /// 长按轮盘「收藏到本地」复用同一份构造（[_favorite]），避免两处字段漂移。
  @override
  FavoriteItem? buildLocalFavoriteItem(DeclarativeDetail data) =>
      _favorite(data);

  @override
  Future<bool> loadFavoriteState(DeclarativeDetail data) async =>
      isLocallyFavorited(_favorite(data));
  @override
  void onFavorite(BuildContext context, DeclarativeDetail data) async {
    await showLocalFavoriteFoldersWithFeedback(context, _favorite(data));
    refreshFavorite(isLocallyFavorited(_favorite(data)));
  }

  @override
  bool get supportsDownloadFolders => true;
  @override
  bool supportsChapterDownloads(DeclarativeDetail data) => true;
  @override
  Widget? buildSectionAfterDescription(
          BuildContext context, DeclarativeDetail data) =>
      Column(children: [
        if (runtime.definition.json['favorites'] != null ||
            runtime.definition.json['comments'] != null)
          DeclarativeAccountActions(runtime, data.id,
              key: ValueKey((runtime.scope, data.id))),
        if (runtime.definition.endpoint('preview') != null)
          _DeclarativePreview(runtime, data)
      ]);
  @override
  List<String>? downloadCandidateIds(DeclarativeDetail data) =>
      [runtime.downloadId(data.id)];
  @override
  void onDownload(BuildContext context, DeclarativeDetail data) async {
    await showOnlineChapterDownloadSelection(context,
        title: data.title,
        chapterNames: data.chapters.values.toList(),
        sourceKey: sourceKey,
        candidateIds: [runtime.downloadId(data.id)],
        onSubmit: (indexes) => OnlineDownloadManager.instance
            .enqueueDeclarative(runtime, data, chapterIndexes: indexes));
  }
}

class _DeclarativePreview extends StatefulWidget {
  const _DeclarativePreview(this.runtime, this.detail);
  final DeclarativeRuntime runtime;
  final DeclarativeDetail detail;
  @override
  State<_DeclarativePreview> createState() => _DeclarativePreviewState();
}

class _DeclarativePreviewState extends State<_DeclarativePreview> {
  late String chapter = widget.detail.chapters.keys.first;
  late Future<ComicPreviewDocument> pending =
      widget.runtime.previews(widget.detail.id, chapter);

  /// 同步递增：每换一次文档（切章节 / 重试）换一个 State。
  ///
  /// 它**只能**在事件回调里（下拉切换、点重试）自增，绝不能放在 `build` 里：
  /// 父级每次 notify 都会重建本组件，`build` 里自增会让 key 每次都变 →
  /// `BoundedComicPreview` 的 State 被销毁重建（连带 PageController 与已翻的页）。
  void _reload() {
    setState(() {
      _documentSerial++;
      pending = widget.runtime.previews(widget.detail.id, chapter);
    });
  }

  int _documentSerial = 0;

  @override
  Widget build(BuildContext context) => Column(children: [
        DropdownButton<String>(
            value: chapter,
            isExpanded: true,
            items: [
              for (final entry in widget.detail.chapters.entries)
                DropdownMenuItem(value: entry.key, child: Text(entry.value))
            ],
            onChanged: (value) {
              if (value == null) return;
              setState(() {
                chapter = value;
                _documentSerial++;
                pending = widget.runtime.previews(widget.detail.id, chapter);
              });
            }),
        FutureBuilder<ComicPreviewDocument>(
            future: pending,
            builder: (c, snapshot) {
              if (snapshot.hasError) {
                return TextButton(
                    onPressed: _reload, child: const Text('预览加载失败，重试'));
              }
              if (!snapshot.hasData) return const CircularProgressIndicator();
              // 预览区自己是 box（横向 PageView，高度固定、自己管横向滚动），
              // 直接放进 Column 即可。**不要**再套 `CustomScrollView(slivers:)`：
              // 那会要求子节点是 sliver，box 塞进去布局期就抛
              // 「A RenderSliver expected a RenderSliver child」。
              return BoundedComicPreview(
                  // State 内快照了条目列表与分页游标：换文档必须换 State。
                  key: ValueKey((
                    widget.runtime.scope,
                    chapter,
                    _documentSerial,
                  )),
                  document: snapshot.data!,
                  scope: widget.runtime.scope,
                  currentScope: () => DeclarativeSources.isTaskCurrent(
                          widget.runtime.definition.key,
                          widget.runtime.installationId,
                          widget.runtime.definition.revision)
                      ? widget.runtime.scope
                      : 'disabled',
                  headers: (_) => const {},
                  loadThumbnail: (uri, abort) =>
                      widget.runtime.loadImage(uri.toString(),
                          abortSignal: abort,
                          maximumBytes: 8 * 1024 * 1024),
                  onRead: (page) async {
                    await History.ensureForLocalRead(
                        target: declarativeReference(
                            widget.runtime.installationId, widget.detail.id),
                        type: HistoryType(
                            widget.runtime.definition.key.hashCode),
                        title: widget.detail.title,
                        subtitle: widget.detail.subTitle,
                        cover: widget.detail.cover,
                        ep: widget.detail.chapters.keys.toList().indexOf(chapter) +
                            1);
                    if (!c.mounted) return;
                    await Navigator.of(c).push(AppPageRoute(
                        builder: (_) => ComicReadingPage(
                            DeclarativeReadingData(
                                widget.runtime, widget.detail),
                            page,
                            widget.detail.chapters.keys
                                    .toList()
                                    .indexOf(chapter) +
                                1)));
                  });
            })
      ]);
}

class DeclarativeReadingData extends ReadingData {
  DeclarativeReadingData(this.runtime, this.comic);
  final DeclarativeRuntime runtime;
  final DeclarativeDetail comic;
  @override
  String get title => comic.title;
  @override
  String get id => 'declarative:${runtime.installationId}:${comic.id}';
  @override
  String get sourceKey => runtime.definition.key;
  @override
  String get downloadId => runtime.downloadId(comic.id);
  @override
  ComicType get comicType => ComicType.other;
  @override
  FavoriteType get favoriteType => FavoriteType(sourceKey.hashCode);
  @override
  bool get hasEp => true;
  @override
  Map<String, String> get eps => comic.chapters;
  @override
  String get imageAccessScope => runtime.scope;
  @override
  String buildImageKey(int ep, int page, String url) =>
      '${runtime.scope}:$id:$ep:$page:$url';
  @override
  Future<List<String>> loadEpNetwork(int ep) {
    ComicSource.requireOnline(sourceKey);
    return runtime.images(comic.id, comic.chapters.keys.elementAt(ep - 1));
  }

  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) async* {
    final response = await runtime.loadImage(url);
    yield* response.stream;
  }

  @override
  Future<StreamImageLoadResult> loadOriginalNetworkWithProgress(
          int ep, int page, String url,
          {StreamImageAbortSignal? abortSignal}) =>
      runtime.loadImage(url, abortSignal: abortSignal);
}
