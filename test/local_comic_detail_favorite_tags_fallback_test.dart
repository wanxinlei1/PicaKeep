/// 本地详情页标签回退（89 §14.19）。
///
/// 真机症状：venera 导入 NH 的已下载条目本地详情页没有标签，而同一作品的
/// 收藏条目有标签。下载行自身没有标签时，详情页按收藏条目的
/// `candidateDownloadIds()` 与本地条目的 `aliases` 求交集，**只读**回退显示
/// 关联收藏的 `tags`；不写库，也不拿别的作品 / 别的源的标签冒充。
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';

LocalLibraryComicItem _nhItem({
  List<String> tags = const <String>[],
  List<String> aliases = const <String>[
    'nhentai687575',
    '作品目录',
  ],
  String? sourceRowJson,
}) {
  return LocalLibraryComicItem(
    itemId: 'local_download::current_download::nhentai687575',
    originalId: 'nhentai687575',
    type: DownloadType.nhentai,
    name: 'NH 作品',
    subTitle: '',
    tags: tags,
    sourceDisplayName: 'Nhentai',
    fileSystemPath: '',
    episodeFiles: const <int, List<String>>{},
    downloadedEps: const <int>[0],
    eps: const <String>['EP 1'],
    localCoverPath: null,
    localStorageExists: false,
    canDelete: false,
    aliases: aliases,
    sourceRowJson: sourceRowJson,
  );
}

/// venera 匹配写回后的 managed 行（`type=other`、`sourceKey='nhentai'`）。
LocalLibraryComicItem _writebackItem({String comicId = '687575'}) {
  final record = CustomDownloadedItem(
    id: 'venera_0123456789abcdef',
    name: 'NH 作品',
    subTitle: '',
    tags: const <String>[],
    sourceKey: 'nhentai',
    sourceName: 'nhentai',
    cover: '',
    comicId: comicId,
    downloadedEps: const <int>[],
    chapters: null,
  );
  return LocalLibraryComicItem(
    itemId: 'local_download::current_download::venera_0123456789abcdef',
    originalId: 'venera_0123456789abcdef',
    type: DownloadType.other,
    name: record.name,
    subTitle: '',
    tags: const <String>[],
    sourceDisplayName: 'nhentai',
    fileSystemPath: '',
    episodeFiles: const <int, List<String>>{},
    downloadedEps: const <int>[],
    eps: const <String>['EP 1'],
    localCoverPath: null,
    localStorageExists: false,
    canDelete: false,
    aliases: const <String>[
      'venera_0123456789abcdef',
      '作品目录',
      'pk-fav-wb::nhentai::687575',
    ],
    sourceRowJson: jsonEncode(record.toJson()),
  );
}

FavoriteItem _favorite({
  required FavoriteType type,
  required String target,
  List<String> tags = const <String>[],
}) =>
    FavoriteItem(
      target: target,
      name: 'NH 作品',
      coverPath: '',
      author: '',
      type: type,
      tags: tags,
    );

void main() {
  group('resolveLocalDetailFavoriteTagsFallback · 关联收藏标签只读回退', () {
    test('内置 NH：rawId 别名与收藏下载 id 相交 → 取收藏 tags', () {
      final item = _nhItem();
      final favorite = _favorite(
        type: FavoriteType.nhentai,
        target: '687575',
        tags: const <String>['language:chinese', 'artist:someone'],
      );

      expect(
        resolveLocalDetailFavoriteTagsFallback(item, <FavoriteItem>[favorite]),
        <String>['language:chinese', 'artist:someone'],
      );
    });

    test('venera 写回：写回键与收藏候选相交 → 取收藏 tags', () {
      final item = _writebackItem();
      final favorite = _favorite(
        type: FavoriteType.nhentai,
        target: '687575',
        tags: const <String>['language:chinese'],
      );

      expect(
        favorite.candidateDownloadIds(),
        contains('pk-fav-wb::nhentai::687575'),
      );
      expect(
        resolveLocalDetailFavoriteTagsFallback(item, <FavoriteItem>[favorite]),
        <String>['language:chinese'],
      );
    });

    test('收藏 target 就是 venera 行 id（用户直接在导入条目上加收藏）也命中', () {
      final item = _writebackItem();
      final favorite = _favorite(
        type: FavoriteType.nhentai,
        target: 'venera_0123456789abcdef',
        tags: const <String>['group:team'],
      );

      expect(
        resolveLocalDetailFavoriteTagsFallback(item, <FavoriteItem>[favorite]),
        <String>['group:team'],
      );
    });

    test('先去空白 / 空项 / 去重；空标签的收藏跳过，继续找下一个命中', () {
      final item = _nhItem();
      final emptyTags = _favorite(
        type: FavoriteType.nhentai,
        target: '687575',
      );
      final withTags = _favorite(
        type: FavoriteType.nhentai,
        target: '687575',
        tags: const <String>[' artist:someone ', '', 'artist:someone', 'group:team'],
      );

      expect(
        resolveLocalDetailFavoriteTagsFallback(
          item,
          <FavoriteItem>[emptyTags, withTags],
        ),
        <String>['artist:someone', 'group:team'],
      );
    });

    test('别的源同号收藏不算（宁缺勿错）', () {
      final item = _nhItem();
      final picacgFavorite = _favorite(
        type: FavoriteType.picacg,
        target: '687575',
        tags: const <String>['other:tag'],
      );

      expect(
        resolveLocalDetailFavoriteTagsFallback(
          item,
          <FavoriteItem>[picacgFavorite],
        ),
        isEmpty,
      );
    });

    test('非 LocalLibraryComicItem（无 aliases）跳过；无交集返回空', () {
      final custom = CustomDownloadedItem(
        id: 'venera_0123456789abcdef',
        name: 'NH 作品',
        subTitle: '',
        tags: const <String>[],
        sourceKey: 'nhentai',
        sourceName: 'nhentai',
        cover: '',
        comicId: '687575',
        downloadedEps: const <int>[],
        chapters: null,
      );
      final favorite = _favorite(
        type: FavoriteType.nhentai,
        target: '687575',
        tags: const <String>['language:chinese'],
      );
      expect(
        resolveLocalDetailFavoriteTagsFallback(
          custom,
          <FavoriteItem>[favorite],
        ),
        isEmpty,
      );

      final item = _nhItem(aliases: const <String>['nhentai999999']);
      expect(
        resolveLocalDetailFavoriteTagsFallback(item, <FavoriteItem>[favorite]),
        isEmpty,
      );
    });
  });

  group('localDetailTagDisplaySource · 回退标签按锚点还原来源类型', () {
    test('venera 写回 NH（type=other）→ nhentai；EH → ehentai', () {
      expect(localDetailTagDisplaySource(_writebackItem()), DownloadType.nhentai);
      final eh = CustomDownloadedItem(
        id: 'venera_eh',
        name: 'EH',
        subTitle: '',
        tags: const <String>[],
        sourceKey: 'ehentai',
        sourceName: 'ehentai',
        cover: '',
        comicId: 'https://e-hentai.org/g/220980/abc123def/',
        downloadedEps: const <int>[],
        chapters: null,
      );
      expect(localDetailTagDisplaySource(eh), DownloadType.ehentai);
    });

    test('JS 源 key（custom_js_nhentai）按站点归一也还原；其它源不变', () {
      CustomDownloadedItem custom(String key) => CustomDownloadedItem(
            id: 'venera_x',
            name: 'x',
            subTitle: '',
            tags: const <String>[],
            sourceKey: key,
            sourceName: key,
            cover: '',
            comicId: '1',
            downloadedEps: const <int>[],
            chapters: null,
          );

      expect(localDetailTagDisplaySource(custom('custom_js_nhentai')),
          DownloadType.nhentai);
      expect(localDetailTagDisplaySource(custom('pixiv')), DownloadType.other);
      expect(localDetailTagDisplaySource(custom('custom_js_pixiv')),
          DownloadType.other);
      expect(
        localDetailTagDisplaySource(
          DownloadedJmComic(
            comicId: '1472970',
            name: 'JM',
            downloadedChapters: const <int>[0],
          ),
        ),
        DownloadType.jm,
      );
    });
  });

  group('详情页 widget：无标签时回退展示关联收藏标签', () {
    Future<void> pumpPage(
      WidgetTester tester,
      DownloadedItem item, {
      required LocalDetailFavoriteTagsLoader loader,
    }) async {
      tester.view.physicalSize = const Size(390, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: LocalComicDetailPage(
          comic: item,
          debugLocalItems: const <DownloadedItem>[],
          debugFavoriteTagsLoader: loader,
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
    }

    testWidgets('下载行无标签 → 异步加载收藏标签，按 NH 分类分组展示', (tester) async {
      final item = _nhItem();
      var calls = 0;
      Future<List<String>> loader(DownloadedItem comic) async {
        calls++;
        expect(comic, same(item));
        return const <String>['artist:fallbackartist', 'group:fallbackgroup'];
      }

      await pumpPage(tester, item, loader: loader);

      expect(calls, 1);
      expect(find.text('fallbackartist'), findsWidgets);
      expect(find.text('fallbackgroup'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('venera 写回 NH（type=other）同样回退，且按 NH 命名空间解析', (tester) async {
      final item = _writebackItem();
      Future<List<String>> loader(DownloadedItem comic) async =>
          const <String>['artist:fallbackartist', 'parody:fallbackparody'];

      await pumpPage(tester, item, loader: loader);

      expect(find.text('fallbackartist'), findsWidgets);
      expect(find.text('fallbackparody'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('自身已有标签 → 优先自身，不调用收藏回退', (tester) async {
      final item = _nhItem(tags: const <String>['artist:ownartist']);
      var calls = 0;
      Future<List<String>> loader(DownloadedItem comic) async {
        calls++;
        return const <String>['artist:favartist'];
      }

      await pumpPage(tester, item, loader: loader);

      expect(calls, 0, reason: '自身有标签时不应触发收藏回退');
      expect(find.text('ownartist'), findsWidgets);
      expect(find.text('favartist'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
