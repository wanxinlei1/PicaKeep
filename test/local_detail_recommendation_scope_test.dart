import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_detail_recommendation.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/pixiv_local_detail.dart';
import 'package:picakeep/foundation/remote_library_data_source.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  068 · 本地详情推荐按来源隔离 —— 纯逻辑层
//
//  这里只测「一条记录归到哪个来源 + 形态」与「它能不能进当前条目的推荐」，
//  不碰 widget 树。widget 层见 `local_detail_recommendation_isolation_test.dart`。
//
//  ⚠️ 两个 P0 硬性项（用户 2026-10-19 裁决、不得降级）单独成 group、带名字：
//     ① 老记录 `originalId` 前缀兜底（A12）
//     ② `'Komiic'` 大小写归一（A13）
// ─────────────────────────────────────────────────────────────────────────────

/// 本地库行（managed 扫描产物）。[originalId] 是 db 原始 id，
/// [itemId] 是扫描期复合 id（`local_download::<source>::<rawId>`）。
LocalLibraryComicItem _localRow({
  required String originalId,
  required String name,
  DownloadType type = DownloadType.other,
  String subTitle = '',
  List<String> tags = const <String>[],
  String sourceDisplayName = '本地扫描',
  String? sourceRowJson,
  String? itemId,
}) {
  return LocalLibraryComicItem(
    itemId: itemId ?? 'local_download::current_download::$originalId',
    originalId: originalId,
    type: type,
    name: name,
    subTitle: subTitle,
    tags: tags,
    sourceDisplayName: sourceDisplayName,
    fileSystemPath: '',
    episodeFiles: const <int, List<String>>{},
    downloadedEps: const <int>[0],
    eps: const <String>['EP 1'],
    localCoverPath: null,
    localStorageExists: true,
    canDelete: false,
    aliases: const <String>[],
    sourceRowJson: sourceRowJson,
  );
}

/// 自定义源记录（Pixiv / Komiic / 拷贝漫画都长这样，`type` 恒为 `other`）。
CustomDownloadedItem _custom({
  required String id,
  required String sourceKey,
  String sourceName = '',
  String name = '作品',
  String subTitle = '',
  List<String> tags = const <String>[],
  String comicId = '1',
}) {
  return CustomDownloadedItem(
    id: id,
    name: name,
    subTitle: subTitle,
    tags: tags,
    sourceKey: sourceKey,
    sourceName: sourceName.isEmpty ? sourceKey : sourceName,
    cover: '',
    comicId: comicId,
    downloadedEps: const <int>[0],
  );
}

/// 带 `sourceRowJson` 的本地库行：这是现网绝大多数记录的形态。
LocalLibraryComicItem _localRowFromCustom(
  CustomDownloadedItem record, {
  required String name,
  List<String> tags = const <String>[],
  String? sourceRowJson,
  String? subTitle,
}) {
  return _localRow(
    originalId: record.id,
    name: name,
    type: DownloadType.other,
    subTitle: subTitle ?? record.subTitle,
    tags: tags.isEmpty ? record.tags : tags,
    sourceDisplayName: record.sourceName,
    sourceRowJson: sourceRowJson ?? jsonEncode(record.toJson()),
  );
}

LocalLibraryComicItem _jm({
  required String comicId,
  required String name,
  String author = '同一作者',
  List<String> tags = const <String>['催眠'],
}) {
  return _localRow(
    originalId: 'jm$comicId',
    itemId: 'local_download::current_download::jm$comicId',
    type: DownloadType.jm,
    name: name,
    subTitle: author,
    tags: tags,
    sourceDisplayName: '禁漫',
    sourceRowJson: jsonEncode(<String, dynamic>{
      'comicId': comicId,
      'name': name,
      'author': author,
      'tagList': tags,
      'downloadedChapters': const <int>[0],
    }),
  );
}

/// 远程条目的最小构造（不联网：地址指向本机不可用端口，从不真正请求）。
RemoteLibraryComicItem _remote({
  required String remoteId,
  required String title,
  String rootId = 'root',
  String sourceTitle = 'src',
  String metadataSourceDisplayName = '',
  bool isArchive = false,
  List<String> tags = const <String>[],
}) {
  final client = RemoteLibraryClient.fromCurrentSettings();
  return RemoteLibraryComicItem(
    client: client,
    remoteId: remoteId,
    rootId: rootId,
    title: title,
    sourceTitle: sourceTitle,
    remotePath: '/$remoteId',
    coverUrl: '',
    detailUrl: '',
    episodesData: const <RemoteLibraryEpisode>[],
    imageCount: 0,
    totalBytes: 0,
    metadataTags: tags,
    metadataSourceDisplayName: metadataSourceDisplayName,
    isArchive: isArchive,
  );
}

/// 图集 / 压缩包的本地库行。
LocalLibraryComicItem _albumRow({
  required String originalId,
  required String name,
  bool archive = false,
}) {
  return _localRow(
    originalId: originalId,
    itemId:
        '${archive ? 'local_archive' : 'local_album'}::$originalId',
    name: name,
    sourceDisplayName: '图集',
  );
}

ScannedDownloadedComic _scanned({
  required String comicId,
  required String name,
  String author = '同一作者',
  List<String> tags = const <String>['催眠'],
}) {
  return ScannedDownloadedComic(
    comicId: comicId,
    title: name,
    author: author,
    chapters: const <String>['EP 1'],
    downloadedChapters: const <int>[0],
    tagList: tags,
  );
}

void main() {
  // 远程夹具需要一个可解析的服务地址（`fromCurrentSettings` 对空地址会抛），
  // 但全程不会真的请求；用本机不可用端口即可。
  setUpAll(() {
    appdata.settings[remoteServerAddressSettingIndex] = 'http://127.0.0.1:1';
  });

  tearDownAll(() {
    appdata.settings[remoteServerAddressSettingIndex] = '';
  });

  group('Pixiv 三形态同桶', () {
    test('custom 记录 / 带 sourceRowJson 的本地行 / 老行 都归 (illust, pixiv)', () {
      final custom = _custom(id: 'pixiv79837313', sourceKey: 'pixiv');
      final withRow = _localRowFromCustom(custom, name: '作品 A');
      final legacy = _localRow(
        originalId: 'pixiv79837313',
        name: '作品 A（老行）',
        sourceDisplayName: 'Pixiv',
      );

      expect(
        localDetailRecommendationScopeOf(custom).toString(),
        'illust:pixiv',
      );
      expect(
        localDetailRecommendationScopeOf(withRow).toString(),
        'illust:pixiv',
      );
      expect(
        localDetailRecommendationScopeOf(legacy).toString(),
        'illust:pixiv',
      );
    });

    test('老行归入 pixiv，但 PixivLocalIdentity 仍为 null（归类 ≠ 能开详情）', () {
      final legacy = _localRow(
        originalId: 'pixiv79837313',
        name: '作品 A（老行）',
        sourceDisplayName: 'Pixiv',
      );

      expect(localDetailRecommendationScopeOf(legacy).kind,
          LocalDetailRecommendationKind.illust);
      // 不伪造 identity：没有可解析的 sourceRowJson 就拿不到 workId/record，
      // 收藏/在线入口照旧不可用（现状不变）。
      expect(PixivLocalIdentity.fromItem(legacy), isNull);
    });
  });

  group('P0 硬性① 老记录兜底', () {
    // 三种退化形态：null / 空串 / 坏 JSON。判据必须全靠 `originalId` 前缀。
    final degraded = <String, LocalLibraryComicItem>{
      'sourceRowJson 为 null': _localRow(
        originalId: 'pixiv79837313',
        name: '老行 null',
        sourceDisplayName: 'Pixiv',
      ),
      'sourceRowJson 为空串': _localRow(
        originalId: 'pixiv79837313',
        name: '老行空串',
        sourceDisplayName: 'Pixiv',
        sourceRowJson: '',
      ),
      'sourceRowJson 是坏 JSON': _localRow(
        originalId: 'pixiv79837313',
        name: '老行坏 JSON',
        sourceDisplayName: 'Pixiv',
        sourceRowJson: 'not-json{',
      ),
    };

    for (final entry in degraded.entries) {
      test('${entry.key} 归 (illust, pixiv)', () {
        expect(
          localDetailRecommendationScopeOf(entry.value).toString(),
          'illust:pixiv',
        );
      });
    }

    test('反向：JM 当前项不接受任何退化老 Pixiv 行（这就是「不再混入漫画推荐」）',
        () {
      final current = _jm(comicId: '1000', name: '催眠 上');
      for (final entry in degraded.entries) {
        expect(
          isLocalDetailRecommendationCandidate(
            current: current,
            candidate: entry.value,
          ),
          isFalse,
          reason: '${entry.key} 不能进 JM 的推荐列表',
        );
      }
    });

    test('不得误伤：originalId 为 jm… 的本地行仍是 (manga, jm)', () {
      final jm = _jm(comicId: '1228705', name: '催眠 上');
      expect(localDetailRecommendationScopeOf(jm).toString(), 'manga:jm');
    });

    test('兜底只看 originalId，不看复合 item.id（后者前缀恒不命中）', () {
      // itemId 以 pixiv 开头、originalId 不是 → **不**归 pixiv。
      // 这条同时钉住实现细节：拿 `item.id` 做前缀判断会把它误判成插画。
      final tricky = _localRow(
        originalId: 'jm1',
        itemId: 'pixiv::local_download::current_download::jm1',
        name: '奇怪的行',
        type: DownloadType.jm,
      );
      expect(localDetailRecommendationScopeOf(tricky).toString(), 'manga:jm');
    });
  });

  group('P0 硬性② Komiic 归一', () {
    test('Komiic / komiic / 带空白 三种写法 scope 相等', () {
      const forms = <String>['Komiic', 'komiic', ' Komiic '];
      final scopes = [
        for (final form in forms)
          localDetailRecommendationScopeOf(
            _localRowFromCustom(
              _custom(
                id: 'komiic$form',
                sourceKey: form,
                sourceName: 'Komiic',
              ),
              name: '催眠 上',
            ),
          )
      ];
      expect(scopes.first.toString(), 'manga:komiic');
      for (final scope in scopes.skip(1)) {
        expect(scope.matches(scopes.first), isTrue);
      }
    });

    test('isLocalDetailRecommendationCandidate：Komiic 当前项接受 komiic 候选', () {
      final current = _localRowFromCustom(
        _custom(id: 'komiic1', sourceKey: 'Komiic', sourceName: 'Komiic'),
        name: '催眠 上',
      );
      final candidate = _localRowFromCustom(
        _custom(id: 'komiic2', sourceKey: 'komiic', sourceName: 'Komiic'),
        name: '催眠 下',
      );

      expect(
        isLocalDetailRecommendationCandidate(
          current: current,
          candidate: candidate,
        ),
        isTrue,
      );
    });

    test('非空断言：Komiic 当前项从 [Komiic, komiic, jm] 里恰好筛出 1 条', () {
      // 只断言「不含跨源」在恒空时也会通过，等于没测 —— 这里断言**非空且恰好 1**，
      // 防「归一漏了 → 永远零候选」这种不报错的失败。
      final current = _localRowFromCustom(
        _custom(id: 'komiic1', sourceKey: 'Komiic', sourceName: 'Komiic'),
        name: '催眠 上',
        tags: const <String>['催眠'],
        subTitle: '同一作者',
      );
      final pool = <DownloadedItem>[
        current,
        _localRowFromCustom(
          _custom(id: 'komiic2', sourceKey: 'komiic', sourceName: 'Komiic'),
          name: '催眠 下',
          tags: const <String>['催眠'],
          subTitle: '同一作者',
        ),
        _jm(comicId: '1000', name: '催眠 上'),
      ];

      final selected = [
        for (final item in pool)
          if (isLocalDetailRecommendationCandidate(
              current: current, candidate: item))
            item
      ];
      expect(selected, hasLength(1));
      expect(selected, isNotEmpty);
      expect(localDetailRecommendationScopeOf(selected.single).kind,
          LocalDetailRecommendationKind.manga);
    });

    test('反向：Komiic 当前项不接受 jm / pixiv / 图集候选', () {
      final current = _localRowFromCustom(
        _custom(id: 'komiic1', sourceKey: 'Komiic', sourceName: 'Komiic'),
        name: '催眠 上',
      );
      final rejected = <DownloadedItem>[
        _jm(comicId: '1000', name: '催眠 上'),
        _custom(id: 'pixiv1', sourceKey: 'pixiv', name: '插画'),
        _albumRow(originalId: 'album1', name: '图集'),
      ];
      for (final item in rejected) {
        expect(
          isLocalDetailRecommendationCandidate(
            current: current,
            candidate: item,
          ),
          isFalse,
          reason: '${item.name} 不该进 Komiic 推荐',
        );
      }
    });
  });

  group('七源两两互斥矩阵', () {
    final samples = <String, DownloadedItem>{
      'jm': _jm(comicId: '1000', name: 'JM 作品'),
      'picacg':
          _localRow(originalId: 'abcdefabcdefabcdefabcdef', name: 'Pica 作品'),
      'nhentai': _localRow(originalId: 'nhentai123', name: 'NH 作品'),
      'ehentai': _localRow(originalId: '123-abc', name: 'EH 作品'),
      'komiic': _localRowFromCustom(
        _custom(id: 'komiic1', sourceKey: 'Komiic', sourceName: 'Komiic'),
        name: 'Komiic 作品',
      ),
      'pixiv': _custom(id: 'pixiv1', sourceKey: 'pixiv', name: '插画'),
      '图集': _albumRow(originalId: 'album1', name: '图集'),
    };
    // picacg / nhentai / ehentai 的具体 DownloadType 由夹具的 originalId 形态
    // 决定不了，这里显式修正为对应的 type，避免矩阵测到「全是 other」。
    final tuned = <String, DownloadedItem>{
      'jm': samples['jm']!,
      'picacg': _localRow(
        originalId: 'abcdefabcdefabcdefabcdef',
        name: 'Pica 作品',
        type: DownloadType.picacg,
      ),
      'nhentai': _localRow(
        originalId: 'nhentai123',
        name: 'NH 作品',
        type: DownloadType.nhentai,
      ),
      'ehentai': _localRow(
        originalId: '123-abc',
        name: 'EH 作品',
        type: DownloadType.ehentai,
      ),
      'komiic': samples['komiic']!,
      'pixiv': samples['pixiv']!,
      '图集': samples['图集']!,
    };

    test('两两 matches 全为 false（表驱动，不漏任何一对）', () {
      final keys = tuned.keys.toList();
      for (var i = 0; i < keys.length; i++) {
        for (var j = i + 1; j < keys.length; j++) {
          final left = localDetailRecommendationScopeOf(tuned[keys[i]]!);
          final right = localDetailRecommendationScopeOf(tuned[keys[j]]!);
          expect(
            left.matches(right),
            isFalse,
            reason: '${keys[i]}($left) 不应等于 ${keys[j]}($right)',
          );
        }
      }
    });

    test('七源的 scope 字符串互不相同（钉住每个源的实际取值）', () {
      final values = {
        for (final entry in tuned.entries)
          entry.key: localDetailRecommendationScopeOf(entry.value).toString()
      };
      expect(values['jm'], 'manga:jm');
      expect(values['picacg'], 'manga:picacg');
      expect(values['nhentai'], 'manga:nhentai');
      expect(values['ehentai'], 'manga:ehentai');
      expect(values['komiic'], 'manga:komiic');
      expect(values['pixiv'], 'illust:pixiv');
      expect(values['图集'], 'album:local_album');
      expect(values.values.toSet(), hasLength(values.length));
    });
  });

  group('图集与压缩包同桶', () {
    test('local_album:: / local_archive:: 都归 (album, local_album)', () {
      final album = _albumRow(originalId: 'album1', name: '图集一');
      final archive = _albumRow(
        originalId: 'archive1',
        name: '压缩包一',
        archive: true,
      );

      expect(localDetailRecommendationScopeOf(album).toString(),
          'album:local_album');
      expect(localDetailRecommendationScopeOf(archive).toString(),
          'album:local_album');
      expect(
        isLocalDetailRecommendationCandidate(
          current: album,
          candidate: archive,
        ),
        isTrue,
      );
    });

    test('DownloadType.favorite 的本地条目落 album 桶', () {
      final item = _localRow(
        originalId: 'fav1',
        name: '收藏图集',
        type: DownloadType.favorite,
      );
      expect(localDetailRecommendationScopeOf(item).toString(),
          'album:local_album');
    });
  });

  group('扫描项同 other 桶', () {
    test('ScannedDownloadedComic → (manga, other)，且两个扫描项互相可推荐', () {
      final a = _scanned(comicId: 'scan1', name: '催眠 上');
      final b = _scanned(comicId: 'scan2', name: '催眠 下');

      expect(localDetailRecommendationScopeOf(a).toString(), 'manga:other');
      expect(localDetailRecommendationScopeOf(b).toString(), 'manga:other');
      expect(
        isLocalDetailRecommendationCandidate(current: a, candidate: b),
        isTrue,
      );
      // 显式钉住第 1 条第 4 点的决策：来源彻底未知的项共用一个桶。
      expect(
        localDetailRecommendationScopeOf(a)
            .matches(localDetailRecommendationScopeOf(b)),
        isTrue,
      );
    });

    test('other 桶不并入任何具名来源（jm 不接受扫描项）', () {
      final jm = _jm(comicId: '1000', name: '催眠 上');
      final scanned = _scanned(comicId: 'scan1', name: '催眠 上');
      expect(
        isLocalDetailRecommendationCandidate(current: jm, candidate: scanned),
        isFalse,
      );
    });
  });

  group('远程条目', () {
    test('metadataSourceDisplayName 优先，且不与本地 pixiv 合并', () {
      final remote = _remote(
        remoteId: 'r1',
        title: '远程作品',
        metadataSourceDisplayName: 'Pixiv',
      );
      final local = _custom(id: 'pixiv1', sourceKey: 'pixiv', name: '本地插画');

      expect(localDetailRecommendationScopeOf(remote).toString(),
          'manga:remote:pixiv');
      expect(
        localDetailRecommendationScopeOf(remote)
            .matches(localDetailRecommendationScopeOf(local)),
        isFalse,
      );
    });

    test('标签为空时回退 sourceTitle；两者都空则是 remote:', () {
      expect(
        localDetailRecommendationScopeOf(
          _remote(remoteId: 'r2', title: 'x', sourceTitle: 'src'),
        ).toString(),
        'manga:remote:src',
      );
      expect(
        localDetailRecommendationScopeOf(
          _remote(remoteId: 'r3', title: 'x', sourceTitle: ''),
        ).toString(),
        'manga:remote:',
      );
    });

    test('远程图集（自定义库根 / 压缩包）归 album:remote_album', () {
      final customRoot = _remote(
        remoteId: 'r4',
        title: '远程图集',
        rootId: 'custom_x',
      );
      final archive = _remote(
        remoteId: 'r5',
        title: '远程压缩包',
        isArchive: true,
      );

      expect(localDetailRecommendationScopeOf(customRoot).toString(),
          'album:remote_album');
      expect(localDetailRecommendationScopeOf(archive).toString(),
          'album:remote_album');
      // 与本地图集也不合并（一个能直读、一个要解包）。
      expect(
        localDetailRecommendationScopeOf(archive).matches(
            localDetailRecommendationScopeOf(
                _albumRow(originalId: 'album1', name: '本地图集'))),
        isFalse,
      );
    });
  });

  group('自排除', () {
    test('同 id / 同 name / originalId == 当前 id / originalId == 当前 name 都判 true',
        () {
      final current = _jm(comicId: '1000', name: '催眠 上');
      expect(
        isSameLocalDetailRecommendationItem(current, current),
        isTrue,
      );
      expect(
        isSameLocalDetailRecommendationItem(
          current,
          _jm(comicId: '1000', name: '完全不同的名字'),
        ),
        isTrue,
        reason: '同 id',
      );
      expect(
        isSameLocalDetailRecommendationItem(
          current,
          _jm(comicId: '2000', name: '催眠 上'),
        ),
        isTrue,
        reason: '同 name',
      );
      expect(
        isSameLocalDetailRecommendationItem(
          current,
          _localRow(
            originalId: current.id,
            itemId: 'local_download::other_source::${current.id}',
            name: '别名 一',
          ),
        ),
        isTrue,
        reason: '候选的 originalId == 当前 id',
      );
      expect(
        isSameLocalDetailRecommendationItem(
          current,
          _localRow(
            originalId: current.name,
            itemId: 'local_download::other_source::${current.name}',
            name: '别名 二',
          ),
        ),
        isTrue,
        reason: '候选的 originalId == 当前 name',
      );
    });

    test('不同作品判 false', () {
      expect(
        isSameLocalDetailRecommendationItem(
          _jm(comicId: '1000', name: '催眠 上'),
          _jm(comicId: '2000', name: '催眠 下'),
        ),
        isFalse,
      );
    });
  });

  group('isLocalDetailRecommendationCandidate 组合矩阵', () {
    test('同源同类 true / 跨源 false / 跨类 false', () {
      final jmCurrent = _jm(comicId: '1000', name: '催眠 上');
      final jmOther = _jm(comicId: '2000', name: '催眠 下');
      final pixiv = _custom(id: 'pixiv1', sourceKey: 'pixiv', name: '插画');
      final album = _albumRow(originalId: 'album1', name: '图集');

      expect(
        isLocalDetailRecommendationCandidate(
            current: jmCurrent, candidate: jmOther),
        isTrue,
      );
      expect(
        isLocalDetailRecommendationCandidate(
            current: jmCurrent, candidate: pixiv),
        isFalse,
      );
      expect(
        isLocalDetailRecommendationCandidate(
            current: jmCurrent, candidate: album),
        isFalse,
      );
      // 跨类：同是本地，但图集与漫画不同 kind。
      expect(
        isLocalDetailRecommendationCandidate(
            current: album,
            candidate: _localRow(
              originalId: 'album2',
              itemId: 'local_album::album2',
              name: '图集二',
            )),
        isTrue,
      );
    });

    test('跨站同作不互推是预期行为（用户已接受，不修）', () {
      // 同一部作品在 JM 与 EH 都有下载时，两者 scope 不同、候选判定为 false。
      // 这是**设计**，不是 bug：用标题/作者相似度偷偷补回来正是本次要消掉的
      // 误判源。见 068 §9 R3。
      final jm = _jm(comicId: '1000', name: '同名作品');
      final eh = _localRow(
        originalId: '123-abc',
        name: '同名作品',
        type: DownloadType.ehentai,
      );

      expect(
        localDetailRecommendationScopeOf(jm)
            .matches(localDetailRecommendationScopeOf(eh)),
        isFalse,
      );
      // name 相同会先被自排除命中，这里换一个只差一字的名字再验 scope 一层。
      final eh2 = _localRow(
        originalId: '124-bcd',
        name: '同名作品 续',
        type: DownloadType.ehentai,
      );
      expect(
        isLocalDetailRecommendationCandidate(current: jm, candidate: eh2),
        isFalse,
      );
    });
  });
}
