/// venera 覆盖索引（`venera_import_matcher.dart`）的契约测试。
///
/// 覆盖 89 §14.3.6 / T6.2 的新增线索：
/// - 收藏夹命中的条目带齐 `favoriteFolder / favoriteTarget / favoriteType /
///   author / tags / coverPath / origin`；
/// - 历史 / 图片收藏只填 `origin`，收藏夹线索为 null（不能拿去写收藏夹）；
/// - 先到先得：同名的收藏夹条目优先于历史 / 图片收藏；
/// - 既有构造（三字段）与匹配规则（精确 + `(1)` 重名后缀）保持兼容。
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/foundation/user_data_transfer_venera.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';

VeneraPackage _package({
  List<VeneraFolder> folders = const <VeneraFolder>[],
  List<VeneraHistoryRow> histories = const <VeneraHistoryRow>[],
  List<VeneraImageFavoriteRow> imageFavorites = const <VeneraImageFavoriteRow>[],
  List<String> sourceKeys = const <String>[],
}) {
  return VeneraPackage(
    folders: folders,
    histories: histories,
    imageFavorites: imageFavorites,
    cookieBytes: null,
    sourceData: const <String, Uint8List>{},
    sourceKeys: sourceKeys,
    warnings: const <String>[],
  );
}

VeneraHistoryRow _history({
  required String id,
  required String title,
  required int type,
}) {
  return VeneraHistoryRow(
    id: id,
    title: title,
    subtitle: '',
    cover: '',
    time: 0,
    type: type,
    ep: 0,
    page: 0,
    readEpisode: null,
    maxPage: 0,
    chapterGroup: 0,
  );
}

VeneraImageFavoriteRow _imageFavorite({
  required String id,
  required String title,
  required String sourceKey,
}) {
  return VeneraImageFavoriteRow(
    id: id,
    title: title,
    subTitle: '',
    author: '',
    tags: '',
    translatedTags: '',
    time: 0,
    maxPage: 0,
    sourceKey: sourceKey,
    imageFavoritesEp: '',
    other: '',
  );
}

void main() {
  group('buildVeneraCoverageIndex 收藏夹线索（T6.2）', () {
    test('收藏夹命中：favorite_* / author / tags / coverPath / origin 全部带入', () {
      final package = _package(
        folders: <VeneraFolder>[
          const VeneraFolder(
            name: ' 我的收藏 ',
            order: 0,
            items: <VeneraFavoriteItem>[
              VeneraFavoriteItem(
                id: '350234',
                name: '作品甲',
                author: '作者A',
                coverPath: 'https://example.com/cover.jpg',
                type: 2, // 旧版收藏枚举：2 = jm
                tags: <String>['标签1', '标签2'],
              ),
            ],
          ),
        ],
      );

      final index = buildVeneraCoverageIndex(package);
      final hit = matchVeneraDirectory('作品甲', index);
      expect(hit, isNotNull);
      expect(hit!.sourceKey, 'jm');
      expect(hit.comicId, '350234');
      expect(hit.title, '作品甲');
      expect(hit.favoriteFolder, '我的收藏', reason: '夹名与导入口径一致：trim');
      expect(hit.favoriteTarget, '350234', reason: '保留 VeneraFavoriteItem.id 原值');
      expect(hit.favoriteType, 2);
      expect(hit.author, '作者A');
      expect(hit.tags, <String>['标签1', '标签2']);
      expect(hit.coverPath, 'https://example.com/cover.jpg');
      expect(hit.origin, veneraCoverageOriginFolder);
      expect(hit.hasFavoriteClue, isTrue);
    });

    test('收藏夹自定义源：sourceKey 为 custom_<key>，favoriteType 为映射后的 type', () {
      final package = _package(
        sourceKeys: <String>['hitomi'],
        folders: <VeneraFolder>[
          VeneraFolder(
            name: '自定义夹',
            order: 0,
            items: <VeneraFavoriteItem>[
              VeneraFavoriteItem(
                id: 'h-7788',
                name: '自定义作品',
                author: '作者B',
                coverPath: '/local/cover.webp',
                type: 'hitomi'.hashCode, // venera 的 type = key.hashCode
                tags: const <String>['t1'],
              ),
            ],
          ),
        ],
      );

      final hit = matchVeneraDirectory('自定义作品', buildVeneraCoverageIndex(package));
      expect(hit, isNotNull);
      expect(hit!.sourceKey, 'custom_hitomi');
      expect(hit.favoriteFolder, '自定义夹');
      expect(hit.favoriteTarget, 'h-7788');
      // 89 §15.13 T3：收藏 type 用 JS 统一口径 `custom_js_<key>` 的哈希；
      // 覆盖线索的 sourceKey 仍是旧口径 `custom_<key>`（见 VeneraTypeMapping）。
      expect(hit.favoriteType, 'custom_js_hitomi'.hashCode);
      expect(hit.origin, veneraCoverageOriginFolder);
    });

    test('历史命中：只填 origin，收藏夹线索为 null（不能写收藏夹）', () {
      final package = _package(
        histories: <VeneraHistoryRow>[
          _history(id: 'h-1', title: '历史作品', type: 2),
        ],
      );

      final hit =
          matchVeneraDirectory('历史作品', buildVeneraCoverageIndex(package));
      expect(hit, isNotNull);
      expect(hit!.sourceKey, 'jm');
      expect(hit.comicId, 'h-1');
      expect(hit.origin, veneraCoverageOriginHistory);
      expect(hit.favoriteFolder, isNull);
      expect(hit.favoriteTarget, isNull);
      expect(hit.favoriteType, isNull);
      expect(hit.author, isNull);
      expect(hit.tags, isEmpty);
      expect(hit.coverPath, isNull);
      expect(hit.hasFavoriteClue, isFalse);
    });

    test('图片收藏命中：只填 origin，收藏夹线索为 null；自定义源走映射', () {
      final package = _package(
        sourceKeys: <String>['hitomi'],
        imageFavorites: <VeneraImageFavoriteRow>[
          _imageFavorite(id: 'img-1', title: '图片作品', sourceKey: 'hitomi'),
        ],
      );

      final hit =
          matchVeneraDirectory('图片作品', buildVeneraCoverageIndex(package));
      expect(hit, isNotNull);
      expect(hit!.sourceKey, 'custom_hitomi');
      expect(hit.comicId, 'img-1');
      expect(hit.origin, veneraCoverageOriginImageFavorite);
      expect(hit.favoriteFolder, isNull);
      expect(hit.favoriteTarget, isNull);
      expect(hit.favoriteType, isNull);
      expect(hit.hasFavoriteClue, isFalse);
    });

    test('先到先得：同名条目收藏夹优先于历史（历史不能覆盖 favorite_* 线索）', () {
      final package = _package(
        folders: <VeneraFolder>[
          const VeneraFolder(
            name: '收藏夹',
            order: 0,
            items: <VeneraFavoriteItem>[
              VeneraFavoriteItem(
                id: 'jm-1',
                name: '同名作品',
                author: '收藏作者',
                coverPath: 'https://example.com/a.jpg',
                type: 2,
                tags: <String>['收藏标签'],
              ),
            ],
          ),
        ],
        histories: <VeneraHistoryRow>[
          _history(id: 'jm-999', title: '同名作品', type: 2),
        ],
      );

      final hit =
          matchVeneraDirectory('同名作品', buildVeneraCoverageIndex(package));
      expect(hit, isNotNull);
      expect(hit!.origin, veneraCoverageOriginFolder);
      expect(hit.comicId, 'jm-1', reason: '收藏夹条目先占位，历史不覆盖');
      expect(hit.favoriteFolder, '收藏夹');
      expect(hit.author, '收藏作者');
      expect(hit.tags, <String>['收藏标签']);
    });

    test('来源不可识别的条目被跳过（收藏旧枚举 5 / 历史旧枚举 6）', () {
      final package = _package(
        folders: <VeneraFolder>[
          const VeneraFolder(
            name: '夹',
            order: 0,
            items: <VeneraFavoriteItem>[
              VeneraFavoriteItem(
                id: 'x',
                name: '来源未知收藏',
                author: '',
                coverPath: '',
                type: 5, // 收藏侧旧枚举没有 5 → 未知来源
                tags: <String>[],
              ),
            ],
          ),
        ],
        histories: <VeneraHistoryRow>[
          _history(id: 'y', title: '来源未知历史', type: 6), // 历史侧旧枚举没有 6
        ],
      );

      final index = buildVeneraCoverageIndex(package);
      expect(matchVeneraDirectory('来源未知收藏', index), isNull);
      expect(matchVeneraDirectory('来源未知历史', index), isNull);
    });
  });

  group('既有匹配规则与旧构造兼容', () {
    test('三字段旧构造仍可用：新增字段全部取默认值', () {
      const item = VeneraCoveredItem(sourceKey: 'jm', comicId: '1', title: '标题');
      expect(item.favoriteFolder, isNull);
      expect(item.favoriteTarget, isNull);
      expect(item.favoriteType, isNull);
      expect(item.author, isNull);
      expect(item.tags, isEmpty);
      expect(item.coverPath, isNull);
      expect(item.origin, isNull);
      expect(item.hasFavoriteClue, isFalse);
    });

    test('目录名匹配：精确 + 剥重名后缀 (1)；不做模糊匹配', () {
      final package = _package(
        folders: <VeneraFolder>[
          const VeneraFolder(
            name: '夹',
            order: 0,
            items: <VeneraFavoriteItem>[
              VeneraFavoriteItem(
                id: 'id-1',
                name: '重名作品',
                author: '',
                coverPath: '',
                type: 2,
                tags: <String>[],
              ),
            ],
          ),
        ],
      );
      final index = buildVeneraCoverageIndex(package);

      expect(matchVeneraDirectory('重名作品', index)?.comicId, 'id-1');
      expect(matchVeneraDirectory('重名作品(1)', index)?.comicId, 'id-1');
      expect(matchVeneraDirectory('重名作品 (2)', index)?.comicId, 'id-1');
      expect(matchVeneraDirectory('重名作品 续', index), isNull);
    });

    test('标题转目录名后入索引（先截断 80 再 sanitize）：命中目录名', () {
      final longTitle = '作品${'甲' * 100}';
      final package = _package(
        folders: <VeneraFolder>[
          VeneraFolder(
            name: '夹',
            order: 0,
            items: <VeneraFavoriteItem>[
              VeneraFavoriteItem(
                id: 'long-1',
                name: longTitle,
                author: '',
                coverPath: '',
                type: 2,
                tags: const <String>[],
              ),
            ],
          ),
        ],
      );
      final index = buildVeneraCoverageIndex(package);
      final dirName = veneraDirectoryName(longTitle);
      expect(dirName.length, veneraComicDirectoryMaxLength);
      final hit = matchVeneraDirectory(dirName, index);
      expect(hit, isNotNull);
      expect(hit!.comicId, 'long-1');
      expect(hit.favoriteTarget, 'long-1');
    });
  });
}
