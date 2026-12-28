// 收藏 → 导出请求适配层的纯函数测试。
//
// 只覆盖 `buildLocalFavoriteExportRequests` / `buildNetworkFavoriteExportRequests`
// 两个入口的字段映射与边界口径；不碰界面、不初始化应用、不打开本地库。
//
// 本地收藏走的是「未命中已下载条目」的降级路径：测试环境没有初始化
// `App.dataPath`，适配层内部的本地库查询会安全失败并按「未命中」降级，
// 这正是本轮清单导出在无本地内容时的默认路径。

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/download_export/download_export_core.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/favorite_export_adapter.dart';

/// 构造一个本地收藏条目；只填 `FavoriteItem` 的必需字段，其余用默认值。
FavoriteItem _localItem({
  String name = '本地收藏作品',
  String author = '作者甲, 作者乙',
  FavoriteType? type,
  List<String> tags = const <String>['tag1', 'tag2'],
  String target = '1466163',
  String coverPath = '',
  String? time,
}) {
  final item = FavoriteItem(
    target: target,
    name: name,
    coverPath: coverPath,
    author: author,
    type: type ?? FavoriteType.jm,
    tags: List<String>.of(tags),
  );
  if (time != null) {
    item.time = time;
  }
  return item;
}

/// 网络收藏卡片模型的最小实现；`CustomComic` 是 `BaseComic` 的现成具体类。
CustomComic _comic({
  String title = '网络收藏作品',
  String subTitle = '作者甲, 作者乙',
  String cover = 'https://img.example.com/cover.jpg',
  String id = '987654',
  List<String> tags = const <String>['tag1'],
}) =>
    CustomComic(
      title,
      subTitle,
      cover,
      id,
      List<String>.of(tags),
      '简介',
      'pixiv_',
    );

ComicSource _source({
  String key = 'pixiv',
  String name = 'Pixiv',
  FavoriteData? favoriteData,
}) =>
    ComicSource.named(key: key, name: name, favoriteData: favoriteData);

FavoriteData _favoriteData(String title) => FavoriteData(
      key: 'pixiv',
      title: title,
      loadComic: (page, [folder]) async =>
          const Res<List<BaseComic>>(<BaseComic>[]),
    );

void main() {
  group('本地收藏 → 导出请求', () {
    test('title/author/id/source/rawTags 按收藏元数据映射', () async {
      final requests = await buildLocalFavoriteExportRequests([
        _localItem(
          name: '示例作品',
          author: '作者甲, 作者乙',
          target: '1466163',
          tags: ['tag1', 'tag2'],
        ),
      ]);

      expect(requests, hasLength(1));
      final request = requests.single;
      final descriptor = request.descriptor;
      expect(descriptor.title, '示例作品');
      expect(descriptor.author, ['作者甲', '作者乙']);
      expect(descriptor.id, '1466163');
      expect(descriptor.source, FavoriteType.jm.name);
      expect(descriptor.sourceKind, DownloadExportSourceKind.other);
      expect(descriptor.rawTags, ['tag1', 'tag2']);
      // 不传 translateTag 时按恒等翻译输出。
      expect(descriptor.translatedTags, ['tag1', 'tag2']);
      // 收藏条目本身没有可导出的本地内容，清单导出一律降级为“不支持的内容源”。
      expect(request.source, isA<DownloadExportUnsupportedSource>());
    });

    test('coverPath 是 URL 时置空（含 nhentai 协议相对 + 双后缀），像本地文件路径的值保留',
        () async {
      final requests = await buildLocalFavoriteExportRequests([
        _localItem(coverPath: 'https://img.example.com/cover.jpg'),
        _localItem(coverPath: r'D:\covers\cover.jpg'),
        _localItem(coverPath: ''),
        // 归一后是 https URL（不再是被当成「含 / 的本地路径」的协议相对串）→ 同样置空。
        _localItem(coverPath: '//t1.nhentai.net/galleries/1/cover.webp.webp'),
      ]);

      expect(requests[0].descriptor.coverPath, '');
      expect(requests[1].descriptor.coverPath, r'D:\covers\cover.jpg');
      expect(requests[2].descriptor.coverPath, '');
      expect(requests[3].descriptor.coverPath, '');
    });

    test('收藏时间不映射为下载时间', () async {
      final requests = await buildLocalFavoriteExportRequests([
        _localItem(time: '2026-01-02 03:04:05'),
      ]);

      final descriptor = requests.single.descriptor;
      expect(descriptor.downloadTime, isNull);
      expect(descriptor.sourceTime, '');
    });

    test('target 是 http(s) 链接时填链接列，否则留空', () async {
      const ehLink = 'https://e-hentai.org/g/7654321/abcdef1234/';
      final requests = await buildLocalFavoriteExportRequests([
        _localItem(target: ehLink, type: FavoriteType.ehentai),
        _localItem(target: '1466163'),
      ]);

      expect(requests[0].descriptor.link, ehLink);
      // 本轮接受的口径：清单 ID 列就是收藏 target 原文，EH 完整链接直接输出。
      expect(requests[0].descriptor.id, ehLink);
      expect(requests[1].descriptor.id, '1466163');
      expect(requests[1].descriptor.link, '');
    });

    test('自定义标签翻译器只影响 translatedTags', () async {
      final requests = await buildLocalFavoriteExportRequests(
        [_localItem(tags: ['原标签'])],
        translateTag: (tag) => '译:$tag',
      );

      final descriptor = requests.single.descriptor;
      expect(descriptor.rawTags, ['原标签']);
      expect(descriptor.translatedTags, ['译:原标签']);
    });
  });

  group('网络收藏 → 导出请求', () {
    test('来源名取收藏夹标题，无标题时回落源名', () async {
      final withTitle = await buildNetworkFavoriteExportRequests(
        source: _source(favoriteData: _favoriteData('我的收藏夹')),
        comics: [_comic()],
      );
      expect(withTitle.single.descriptor.source, '我的收藏夹');

      final withoutTitle = await buildNetworkFavoriteExportRequests(
        source: _source(),
        comics: [_comic()],
      );
      expect(withoutTitle.single.descriptor.source, 'Pixiv');
    });

    test('内容源为 DownloadExportUnsupportedSource', () async {
      final requests = await buildNetworkFavoriteExportRequests(
        source: _source(),
        comics: [_comic()],
      );

      final source = requests.single.source;
      expect(source, isA<DownloadExportUnsupportedSource>());
      expect((source as DownloadExportUnsupportedSource).reason, isNotEmpty);
    });

    test('EH 完整链接 id 原样进入 ID 列与链接列，非链接 id 不填链接', () async {
      const galleryUrl = 'https://e-hentai.org/g/1234567/abcdef1234/';
      final requests = await buildNetworkFavoriteExportRequests(
        source: _source(key: 'ehentai', name: 'E-Hentai'),
        comics: [
          _comic(id: galleryUrl, tags: ['artist:画师甲']),
          _comic(id: '987654'),
        ],
      );

      expect(requests[0].descriptor.id, galleryUrl);
      expect(requests[0].descriptor.link, galleryUrl);
      expect(requests[1].descriptor.id, '987654');
      expect(requests[1].descriptor.link, '');
    });

    test('作者走 resolveSourceAuthors 口径', () async {
      const ehTags = ['artist:画师甲', 'female:女性'];
      final eh = await buildNetworkFavoriteExportRequests(
        source: _source(key: 'ehentai', name: 'E-Hentai'),
        comics: [_comic(subTitle: '上传者', tags: ehTags)],
      );
      expect(
        eh.single.descriptor.author,
        resolveSourceAuthors(
          source: 'ehentai',
          flatTags: ehTags,
          fallbackAuthor: '上传者',
        ),
      );
      // EH 只认 artist: 命名空间，上传者 subTitle 不得冒充作者。
      expect(eh.single.descriptor.author, ['画师甲']);

      final pixiv = await buildNetworkFavoriteExportRequests(
        source: _source(),
        comics: [_comic(subTitle: '作者甲, 作者乙')],
      );
      expect(pixiv.single.descriptor.author, ['作者甲', '作者乙']);
    });

    test('封面 URL 不落入封面路径列，本地语义字段一律留空', () async {
      final descriptor = (await buildNetworkFavoriteExportRequests(
        source: _source(),
        comics: [_comic(cover: 'https://img.example.com/cover.jpg')],
      ))
          .single
          .descriptor;

      expect(descriptor.coverPath, '');
      expect(descriptor.localPath, '');
      expect(descriptor.sizeBytes, isNull);
      expect(descriptor.downloadTime, isNull);
      expect(descriptor.sourceTime, '');
      expect(descriptor.pageCount, isNull);
      expect(descriptor.chapters, isEmpty);
    });
  });

  test('空集合返回空清单（本地与网络入口）', () async {
    expect(
      await buildLocalFavoriteExportRequests(const <FavoriteItem>[]),
      isEmpty,
    );
    expect(
      await buildNetworkFavoriteExportRequests(
        source: _source(),
        comics: const <BaseComic>[],
      ),
      isEmpty,
    );
  });
}