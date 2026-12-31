// 045 · 图片收藏本地漫画无法打开 —— 决策层单测（TDD 起点）。
//
// 本文件只测纯决策层与本地目标构造 helper：
//  - 不初始化 HistoryManager、不扫用户真实目录；
//  - 本地用例的目录/图片/zip 全部是本文件在系统临时目录里建的真实文件
//    （U02 的目录图集走 `_sortImagePathsAsync` 的真实存在性过滤，假路径会红）；
//  - 远程用例用 `RemoteLibraryClient.fromCurrentSettings()` 的真实构造
//    （设置一个不会联网的地址，构造本身不发请求）。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/local_favorites.dart' show FavoriteType;
import 'package:picakeep/foundation/remote_library_data_source.dart';
import 'package:picakeep/pages/image_favorites_open.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';

import 'support/cover_lifecycle_fixture.dart';

ImageFavorite _favorite({
  required String id,
  String imagePath = 'C:/tmp/image-favorite.png',
  String title = 'title',
  int ep = 1,
  int page = 2,
  Map<String, dynamic> other = const <String, dynamic>{},
}) {
  return ImageFavorite(id, imagePath, title, ep, page, Map.of(other));
}

LocalLibraryComicItem _localItem({
  required String itemId,
  required String fileSystemPath,
  required Map<int, List<String>> episodeFiles,
  DownloadType type = DownloadType.favorite,
  String sourceDisplayName = '图集',
  List<String> eps = const <String>[],
  List<int> downloadedEps = const <int>[],
  List<String> aliases = const <String>[],
}) {
  return LocalLibraryComicItem(
    itemId: itemId,
    originalId: fileSystemPath,
    type: type,
    name: 'local title',
    subTitle: '',
    tags: const <String>[],
    sourceDisplayName: sourceDisplayName,
    fileSystemPath: fileSystemPath,
    episodeFiles: episodeFiles,
    downloadedEps: downloadedEps,
    eps: eps,
    localCoverPath: null,
    localStorageExists: true,
    canDelete: false,
    aliases: aliases,
  );
}

String _join(String dir, String name) => '$dir${Platform.pathSeparator}$name';

void main() {
  test('压缩包章键只在交给阅读器时转为角标位置，保留文件映射', () async {
    final keys = [1, 2];
    final item = _localItem(
      itemId: 'local_archive::example.cbz',
      fileSystemPath: 'example.cbz',
      eps: const ['第一章', '第二章'],
      downloadedEps: keys,
      episodeFiles: const {1: ['a.jpg'], 2: ['b.jpg']},
    );
    final reader = item.createLocalReadingData();
    expect(reader.downloadedEps, [0, 1]);
    for (final ep in [1, 2, 2, 1]) {
      expect(reader.checkEpDownloaded(ep), isTrue);
      expect(await reader.loadEp(ep), ep == 1 ? ['a.jpg'] : ['b.jpg']);
    }
    expect(item.downloadedEps, [1, 2]);
    expect(item.episodeFiles.keys, [1, 2]);
  });

  test('单组、旧零基压缩包及普通本地条目不重复偏移', () {
    for (final (id, keys) in [
      ('local_archive::single.zip', [0]),
      ('local_archive::old.zip', [0, 1]),
      ('local_download::sample', [1]),
    ]) {
      final single = id.contains('single');
      final item = _localItem(
        itemId: id,
        fileSystemPath: 'example',
        eps: single ? const ['第一章'] : const ['第一章', '第二章'],
        downloadedEps: keys,
        episodeFiles: single ? const {0: ['a']} : const {1: ['a'], 2: ['b']},
      );
      expect(item.createLocalReadingData().downloadedEps, keys);
    }
  });

  late Directory tempRoot;
  late File png1;
  late File png2;
  late File zipFile;

  setUpAll(() async {
    tempRoot = Directory.systemTemp.createTempSync('image_fav_target_');
    configureCoverLifecycleSqlite();
    App.dataPath = _join(tempRoot.path, 'app');
    png1 = File(_join(tempRoot.path, '01.png'))
      ..writeAsBytesSync(<int>[137, 80, 78, 71]);
    png2 = File(_join(tempRoot.path, '02.png'))
      ..writeAsBytesSync(<int>[137, 80, 78, 71]);
    zipFile = File(_join(tempRoot.path, 'album.zip'))
      ..writeAsBytesSync(<int>[80, 75, 3, 4]);
  });

  tearDownAll(() {
    if (tempRoot.existsSync()) tempRoot.deleteSync(recursive: true);
  });

  group('候选 id（U01/U12 基础契约）', () {
    test('U01 downloadId 与「id 剥离 sourceKey-」重复命中并被去重', () {
      final image = _favorite(
        id: 'local_album-local_album::/a/b',
        other: const {
          'sourceKey': 'local_album',
          'downloadId': 'local_album::/a/b',
          'eps': <String>[],
        },
      );

      final candidates = imageFavoriteCandidateIds(image);
      expect(candidates.first, 'local_album::/a/b');
      expect(candidates, contains('local_album::/a/b'));
      expect(candidates.where((c) => c == 'local_album::/a/b').length, 1);
      expect(candidates, isNot(contains('')));
      expect(isLocalImageFavoriteId('local_album::/a/b'), isTrue);
      expect(isLocalImageFavoriteId('local_archive::/a/b'), isTrue);
      expect(isLocalImageFavoriteId('local_download::s::1'), isTrue);
      expect(isLocalImageFavoriteId('remote::r1'), isFalse);
      expect(imageFavoriteComicId(image), 'local_album::/a/b');
    });

    test('otherInfo 非列表的 eps 不导致候选提取抛异常', () {
      final image = _favorite(
        id: 'jm-1',
        other: const {
          'sourceKey': 'jm',
          'downloadId': 'jm1',
          'eps': 'not-a-list',
        },
      );
      expect(() => imageFavoriteCandidateIds(image), returnsNormally);
      expect(imageFavoriteCandidateIds(image), contains('1'));
    });
  });

  group('本地形态', () {
    test('U02 目录图集：真实临时文件 → 本地页 + loadEp 非空', () async {
      final dir = tempRoot.path;
      final image = _favorite(
        id: 'local_album-local_album::$dir',
        ep: 1,
        other: {
          'sourceKey': 'local_album',
          'downloadId': 'local_album::$dir',
          'eps': const <String>[],
        },
      );
      final item = _localItem(
        itemId: 'local_album::$dir',
        fileSystemPath: dir,
        episodeFiles: {
          0: <String>[png1.path, png2.path],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => buildLocalImageFavoriteTarget(item, image),
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'local_album');
      final widget = page.build();
      expect(widget, isA<ComicReadingPage>());
      final page0 = widget as ComicReadingPage;
      expect(page0.readingData, isA<LocalPathReadingData>());
      final urls = await page0.readingData.loadEp(image.ep);
      expect(urls, isNotEmpty);
      expect(urls, <String>[png1.path, png2.path]);
    });

    test('U03 本地未命中 → 不可用且文案含「本地文件」', () async {
      final image = _favorite(
        id: 'local_album-local_album::/a/b',
        other: const {
          'sourceKey': 'local_album',
          'downloadId': 'local_album::/a/b',
          'eps': <String>[],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => null,
        openRemote: (_, __) async => null,
      );

      expect(target, isA<ImageFavoriteOpenUnavailable>());
      expect((target as ImageFavoriteOpenUnavailable).reason, contains('本地文件'));
    });

    test('U03b 单图/已下载页文件缺失 → 存在性 false + 不可用、不产生阅读页', () async {
      final missing = _join(tempRoot.path, 'missing-single.png');
      final image = _favorite(
        id: 'pixiv-local_download::src::pixivX',
        other: const {
          'sourceKey': 'pixiv',
          'downloadId': 'local_download::src::pixivX',
          'eps': <String>[],
        },
      );
      final item = _localItem(
        itemId: 'local_download::src::pixivX',
        fileSystemPath: missing,
        episodeFiles: {
          0: <String>[missing],
        },
        type: DownloadType.pixiv,
        sourceDisplayName: 'Pixiv',
      );

      expect(await localImageFavoriteFilesExist(item), isFalse);
      final target = await buildLocalImageFavoriteTarget(item, image);
      expect(target, isA<ImageFavoriteOpenUnavailable>());
      expect((target as ImageFavoriteOpenUnavailable).reason, contains('本地文件'));
    });

    test('U03c 目录专辑路径不存在 → 存在性 false，但仍返回 Page（不预判拦死）', () async {
      final missingDir = _join(tempRoot.path, 'missing-album-dir');
      final image = _favorite(
        id: 'local_album-local_album::$missingDir',
        other: {
          'sourceKey': 'local_album',
          'downloadId': 'local_album::$missingDir',
          'eps': const <String>[],
        },
      );
      final item = _localItem(
        itemId: 'local_album::$missingDir',
        fileSystemPath: missingDir,
        episodeFiles: const {},
      );

      expect(await localImageFavoriteFilesExist(item), isFalse);
      final target = await buildLocalImageFavoriteTarget(item, image);
      expect(target, isA<ImageFavoriteOpenPage>());
      expect((target as ImageFavoriteOpenPage).kind, 'local_album');
    });

    test('U04 zip 图集：多章 index 沿用条目 episodeFiles', () async {
      final image = _favorite(
        id: 'local_album-local_archive::${zipFile.path}',
        ep: 1,
        other: {
          'sourceKey': 'local_album',
          'downloadId': 'local_archive::${zipFile.path}',
          'eps': const <String>['第1话', '第2话'],
        },
      );
      final item = _localItem(
        itemId: 'local_archive::${zipFile.path}',
        fileSystemPath: zipFile.path,
        sourceDisplayName: '压缩包',
        eps: const <String>['第1话', '第2话'],
        episodeFiles: {
          1: <String>['archive://c1.png'],
          2: <String>['archive://c2.png'],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => buildLocalImageFavoriteTarget(item, image),
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'local_archive');
      final widget = page.build() as ComicReadingPage;
      expect(widget.readingData.id, startsWith('local_work::'));
      expect(widget.readingData.downloadId, startsWith('local_archive::'));
      expect(await widget.readingData.loadEp(1), <String>['archive://c1.png']);
      expect(await widget.readingData.loadEp(2), <String>['archive://c2.png']);
    });

    test('U05 单图产物：可构造页面且 loadEp 非空', () async {
      final image = _favorite(
        id: 'pixiv-local_download::src::pixivX',
        ep: 0,
        other: const {
          'sourceKey': 'pixiv',
          'downloadId': 'local_download::src::pixivX',
          'eps': <String>[],
        },
      );
      final item = _localItem(
        itemId: 'local_download::src::pixivX',
        fileSystemPath: png1.path,
        episodeFiles: {
          0: <String>[png1.path],
        },
        type: DownloadType.pixiv,
        sourceDisplayName: 'Pixiv',
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => buildLocalImageFavoriteTarget(item, image),
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'local_library');
      final widget = page.build() as ComicReadingPage;
      expect(await widget.readingData.loadEp(0), isNotEmpty);
    });

    test('U06a 已下载页 local_download 条目：本地库命中 → loadEp 非空', () async {
      final image = _favorite(
        id: 'jm-local_download::src::jm123',
        ep: 0,
        other: const {
          'sourceKey': 'jm',
          'downloadId': 'local_download::src::jm123',
          'eps': <String>[],
        },
      );
      final item = _localItem(
        itemId: 'local_download::src::jm123',
        fileSystemPath: png1.path,
        episodeFiles: {
          0: <String>[png1.path],
        },
        type: DownloadType.jm,
        sourceDisplayName: '已下载',
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => buildLocalImageFavoriteTarget(item, image),
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'local_library');
      final widget = page.build() as ComicReadingPage;
      expect(widget.readingData, isA<LocalPathReadingData>());
      expect(await widget.readingData.loadEp(0), isNotEmpty);
    });

    test('U12 旧记录（无 comicId）仍能从 id 剥离得到本地候选并命中', () async {
      final dir = tempRoot.path;
      final image = _favorite(
        id: 'local_album-local_album::$dir',
        other: {
          'sourceKey': 'local_album',
          'downloadId': 'local_album::$dir',
          'eps': const <String>[],
        },
      );
      expect(image.otherInfo.containsKey('comicId'), isFalse);
      final item = _localItem(
        itemId: 'local_album::$dir',
        fileSystemPath: dir,
        episodeFiles: {
          0: <String>[png1.path],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => buildLocalImageFavoriteTarget(item, image),
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      expect((target as ImageFavoriteOpenPage).kind, 'local_album');
      expect(imageFavoriteCandidateIds(image), contains('local_album::$dir'));
    });
  });

  group('已下载回归（download.db 真 id）', () {
    test('U06b 多章 eps → 原 LocalReadingData、hasEp 与章节数保持', () async {
      final image = _favorite(
        id: 'jm-jm123',
        other: const {
          'sourceKey': 'jm',
          'downloadId': 'jm123',
          'eps': <String>['第1话', '第2话'],
        },
      );
      var localCalls = 0;
      var remoteCalls = 0;

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (id) async => id == 'jm123',
        openLocal: (_, __) async {
          localCalls++;
          return null;
        },
        openRemote: (_, __) async {
          remoteCalls++;
          return null;
        },
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'downloaded');
      final widget = page.build() as ComicReadingPage;
      expect(widget.readingData, isA<LocalReadingData>());
      expect(widget.readingData.hasEp, isTrue);
      expect(widget.readingData.eps?.length, 2);
      expect(localCalls, 0);
      expect(remoteCalls, 0);
    });
  });

  group('远程库', () {
    RemoteLibraryComicItem buildRemoteItem() {
      final previous = appdata.settings[remoteServerAddressSettingIndex];
      appdata.settings[remoteServerAddressSettingIndex] = 'http://127.0.0.1:1';
      try {
        final client = RemoteLibraryClient.fromCurrentSettings();
        return RemoteLibraryComicItem(
          client: client,
          remoteId: 'r1',
          rootId: 'root',
          title: 'remote title',
          sourceTitle: 'src',
          remotePath: '/r1',
          coverUrl: '',
          detailUrl: '',
          episodesData: const <RemoteLibraryEpisode>[
            RemoteLibraryEpisode(
              index: 1,
              title: 'ep1',
              path: '/r1/1',
              imageCount: 2,
              totalBytes: 0,
              coverUrl: '',
              pages: <String>['u1', 'u2'],
            ),
            RemoteLibraryEpisode(
              index: 2,
              title: 'ep2',
              path: '/r1/2',
              imageCount: 2,
              totalBytes: 0,
              coverUrl: '',
              pages: <String>['u3', 'u4'],
            ),
          ],
          imageCount: 4,
          totalBytes: 0,
        );
      } finally {
        appdata.settings[remoteServerAddressSettingIndex] = previous;
      }
    }

    test('U07 远程命中 → RemoteLibraryReadingData，hasEp 与条目一致', () async {
      final item = buildRemoteItem();
      final image = _favorite(
        id: 'remote_library-r1',
        other: const {
          'sourceKey': 'remote_library',
          'downloadId': 'remote::r1',
          'eps': <String>[],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => null,
        openRemote: (img, candidates) async {
          expect(candidates, contains('remote::r1'));
          expect(candidates, contains('r1'));
          return ImageFavoriteOpenPage(
            () => ComicReadingPage(
              RemoteLibraryReadingData(item: item),
              img.page,
              item.hasMultipleEpisodes ? img.ep : 0,
            ),
            kind: 'remote',
          );
        },
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'remote');
      final widget = page.build() as ComicReadingPage;
      expect(widget.readingData, isA<RemoteLibraryReadingData>());
      expect(widget.readingData.hasEp, item.hasMultipleEpisodes);
    });

    test('U08 远程未配置/返回 null → 不可用且文案含「远程」', () async {
      final image = _favorite(
        id: 'remote_library-r1',
        other: const {
          'sourceKey': 'remote_library',
          'downloadId': 'remote::r1',
          'eps': <String>[],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => null,
        openRemote: (_, __) async => null,
      );

      expect(target, isA<ImageFavoriteOpenUnavailable>());
      expect((target as ImageFavoriteOpenUnavailable).reason, contains('远程'));
    });
  });

  group('在线详情兜底', () {
    test('U09 在线 JM → JmComicPageV2(1472970)', () async {
      final image = _favorite(
        id: 'jm-1472970',
        other: const {
          'sourceKey': 'jm',
          'downloadId': 'jm1472970',
          'eps': <String>[],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => null,
        openRemote: (_, __) async => null,
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'online_detail');
      final widget = page.build();
      expect(widget, isA<JmComicPageV2>());
      expect((widget as JmComicPageV2).comicId, '1472970');
    });

    test('U09b 在线 Komiic（sourceKey 大写 K）→ KomiicComicPageV2', () async {
      final image = _favorite(
        id: 'Komiic-abc123',
        other: const {
          'sourceKey': 'Komiic',
          'downloadId': 'komiicabc123',
          'eps': <String>[],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => null,
        openRemote: (_, __) async => null,
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'online_detail');
      final widget = page.build();
      expect(widget, isA<KomiicComicPageV2>());
      expect((widget as KomiicComicPageV2).comicId, 'abc123');
    });

    test('U10 在线 EH 完整链接 → EhentaiComicPageV2 且链接原样', () async {
      const link = 'https://e-hentai.org/g/1/a/';
      final image = _favorite(
        id: 'ehentai-$link',
        other: const {
          'sourceKey': 'ehentai',
          'downloadId': '1-a',
          'eps': <String>[],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => null,
        openRemote: (_, __) async => null,
      );

      expect(target, isA<ImageFavoriteOpenPage>());
      final page = target as ImageFavoriteOpenPage;
      expect(page.kind, 'online_detail');
      final widget = page.build();
      expect(widget, isA<EhentaiComicPageV2>());
      expect((widget as EhentaiComicPageV2).link, link);
    });

    test('U10b EH 遗留 gid-token → 不可用且文案含「画廊链接」', () async {
      final image = _favorite(
        id: 'ehentai-1-a',
        other: const {
          'sourceKey': 'ehentai',
          'downloadId': '1-a',
          'eps': <String>[],
        },
      );

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async => false,
        openLocal: (_, __) async => null,
        openRemote: (_, __) async => null,
      );

      expect(target, isA<ImageFavoriteOpenUnavailable>());
      expect(
        (target as ImageFavoriteOpenUnavailable).reason,
        contains('画廊链接'),
      );
    });
  });

  group('空标识短路', () {
    test('U11 空 sourceKey/id → 不调用任何查询依赖', () async {
      final image = _favorite(
        id: '',
        other: const {
          'sourceKey': '',
          'downloadId': '',
          'eps': <String>[],
        },
      );
      var downloadedCalls = 0;
      var localCalls = 0;
      var remoteCalls = 0;

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async {
          downloadedCalls++;
          return false;
        },
        openLocal: (_, __) async {
          localCalls++;
          return null;
        },
        openRemote: (_, __) async {
          remoteCalls++;
          return null;
        },
      );

      expect(target, isA<ImageFavoriteOpenUnavailable>());
      expect(
        (target as ImageFavoriteOpenUnavailable).reason,
        contains('缺少作品标识'),
      );
      expect(downloadedCalls, 0);
      expect(localCalls, 0);
      expect(remoteCalls, 0);
    });

    test('U11b 纯空白 id → 同上短路', () async {
      final image = _favorite(
        id: '   ',
        other: const {
          'sourceKey': '',
          'downloadId': '   ',
          'eps': <String>[],
        },
      );
      var downloadedCalls = 0;

      final target = await resolveImageFavoriteOpenTarget(
        image,
        isDownloaded: (_) async {
          downloadedCalls++;
          return false;
        },
      );

      expect(target, isA<ImageFavoriteOpenUnavailable>());
      expect(downloadedCalls, 0);
    });
  });

  group('组件类型自检', () {
    test('在线页类型可被构造（供 U09/U09b/U10 断言）', () {
      const jm = JmComicPageV2('1');
      const eh = EhentaiComicPageV2('https://e-hentai.org/g/1/a/');
      const komiic = KomiicComicPageV2('x');
      expect(jm, isA<Widget>());
      expect(eh, isA<Widget>());
      expect(komiic, isA<Widget>());
      expect(FavoriteType.komiic.name, 'Komiic');
    });
  });
}
