/// 118 号计划 §7 步骤 6 A：在线条目 → 本地收藏 `FavoriteItem` 的统一构造矩阵。
///
/// 锁定「所有在线 → 本地构造方共用的唯一口径」：
/// - 内置 6 源按 FavoriteType 真枚举（picacg 0 / ehentai 1 / jm 2 / nhentai 6 /
///   komiic 8 / pixiv 9），target 保持 `comic.id.trim()` 原样；
/// - JS 源（`custom_js_<key>`）：target = `js:custom_js_<key>:<id>`，type =
///   **原始** `source.key.hashCode`（大小写敏感，不因 toLowerCase 改变哈希）；
/// - 声明式/未知源与空 id 返回可读原因，不猜来源、不回落 picacg；
/// - 批量构造按 `(type.key, target)` 去重并汇总跳过原因。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/online_common/online_comic_favorite_item.dart';

ComicSource _source(String key) =>
    ComicSource.named(key: key, name: '测试源-$key');

CustomComic _comic({
  String id = '123',
  String title = '标题',
  String subTitle = '副标题',
  String cover = 'https://example.invalid/c.png',
  List<String> tags = const ['tag-a'],
  String description = '简介',
  String sourceKey = 'custom_js_demo',
}) =>
    CustomComic(title, subTitle, cover, id, tags, description, sourceKey);

void main() {
  group('内置 6 源：FavoriteType 真枚举 + target 原样', () {
    test('picacg → type 0，target 为 trim 后的作品 id', () {
      final source = _source('picacg');
      expect(onlineFavoriteTypeForSource(source.key)?.key, 0);
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: ' 507f1f77bcf86cd799439011 ', title: 'P 作品'),
      );
      expect(build.isReady, isTrue);
      expect(build.reason, isNull);
      final item = build.item!;
      expect(item.type.key, 0);
      expect(item.target, '507f1f77bcf86cd799439011');
      expect(item.name, 'P 作品');
      expect(item.author, '副标题');
      expect(item.tags, ['tag-a']);
      expect(item.coverPath, 'https://example.invalid/c.png');
    });

    test('ehentai → type 1，target 为完整画廊链接，author 取 artist: 标签', () {
      final source = _source('ehentai');
      expect(onlineFavoriteTypeForSource(source.key)?.key, 1);
      const link = 'https://e-hentai.org/g/1234567/abcdef1234/';
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(
          id: link,
          title: 'EH 作品',
          subTitle: '上传者不是作者',
          tags: const ['artist:foo', 'other:x'],
        ),
      );
      final item = build.item!;
      expect(item.type.key, 1);
      expect(item.target, link);
      expect(item.author, 'foo');
      expect(item.tags, ['artist:foo', 'other:x']);
    });

    test('jm → type 2，target 为数字串 id', () {
      final source = _source('jm');
      expect(onlineFavoriteTypeForSource(source.key)?.key, 2);
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: '1466163', subTitle: '作者A，作者B'),
      );
      final item = build.item!;
      expect(item.type.key, 2);
      expect(item.target, '1466163');
      expect(item.author, '作者A, 作者B');
      expect(item.name, '标题');
    });

    test('nhentai → type 6，author 维持既有口径（空）', () {
      final source = _source('nhentai');
      expect(onlineFavoriteTypeForSource(source.key)?.key, 6);
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(
          id: '123456',
          subTitle: '上传者不是作者',
          tags: const ['tag-a', 'tag-b'],
        ),
      );
      final item = build.item!;
      expect(item.type.key, 6);
      expect(item.target, '123456');
      // 既有单条转存口径：NH 只传 flatTags，不传 categorizedTags → 作者为空。
      expect(item.author, isEmpty);
      expect(item.tags, ['tag-a', 'tag-b']);
    });

    test('komiic → type 8，target 为作品 id', () {
      final source = _source('komiic');
      expect(onlineFavoriteTypeForSource(source.key)?.key, 8);
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: '98765', title: 'K 作品'),
      );
      final item = build.item!;
      expect(item.type.key, 8);
      expect(item.target, '98765');
      expect(item.name, 'K 作品');
    });

    test('pixiv → type 9，target 为作品 id', () {
      final source = _source('pixiv');
      expect(onlineFavoriteTypeForSource(source.key)?.key, 9);
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: '1', title: 'Pixiv 作品', subTitle: '作者P'),
      );
      final item = build.item!;
      expect(item.type.key, 9);
      expect(item.target, '1');
      expect(item.author, '作者P');
    });

    test('内置源 key 大小写不敏感匹配，但 JS 保持原始大小写', () {
      expect(onlineFavoriteTypeForSource('JM')?.key, 2);
      expect(onlineFavoriteTypeForSource('Pixiv')?.key, 9);
      expect(onlineFavoriteTypeForSource('EHENTAI')?.key, 1);
    });
  });

  group('JS 源：js: 包装 + 原始 key 哈希', () {
    test('custom_js_demo → type 哈希 + js:custom_js_demo:<id>', () {
      final source = _source('custom_js_demo');
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: 'abc', title: 'JS 作品', subTitle: '上传者X'),
      );
      final item = build.item!;
      expect(item.type.key, 'custom_js_demo'.hashCode);
      expect(item.type.key, isNot(0));
      expect(item.target, 'js:custom_js_demo:abc');
      expect(item.target, isNot('abc'));
      expect(item.name, 'JS 作品');
      expect(item.author, '上传者X');
    });

    test('作品 id 可含冒号/URL，包装后 parseTarget 能还原完整 id', () {
      final source = _source('custom_js_demo');
      const id = 'https://site.invalid/g/1:2';
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: id),
      );
      final item = build.item!;
      expect(item.target, 'js:custom_js_demo:$id');
      final parsed = JsComicIdentity.parseTarget(item.target);
      expect(parsed, isNotNull);
      expect(parsed!.sourceKey, 'custom_js_demo');
      expect(parsed.comicId, id);
    });

    test('custom_js_Komiic 的 type 是原始 key 哈希，不是内置 komiic(8)', () {
      final source = _source('custom_js_Komiic');
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: '77', sourceKey: 'custom_js_Komiic'),
      );
      final item = build.item!;
      expect(item.type.key, 'custom_js_Komiic'.hashCode);
      expect(item.type.key, isNot(8));
      expect(item.type.key, isNot('custom_js_komiic'.hashCode));
      expect(item.target, 'js:custom_js_Komiic:77');
    });

    test('大小写不同的 JS key：type 不同、target 各自携带原 key', () {
      final upper = buildOnlineFavoriteItem(
        source: _source('custom_js_Demo'),
        comic: _comic(id: '9', sourceKey: 'custom_js_Demo'),
      );
      final lower = buildOnlineFavoriteItem(
        source: _source('custom_js_demo'),
        comic: _comic(id: '9', sourceKey: 'custom_js_demo'),
      );
      expect(upper.item!.type.key, 'custom_js_Demo'.hashCode);
      expect(lower.item!.type.key, 'custom_js_demo'.hashCode);
      expect(upper.item!.type.key, isNot(lower.item!.type.key));
      expect(upper.item!.target, 'js:custom_js_Demo:9');
      expect(lower.item!.target, 'js:custom_js_demo:9');
    });

    test('空 id 的 JS 条目被拒绝（reason=作品缺少可用的收藏标识）', () {
      for (final id in ['', '   ']) {
        final build = buildOnlineFavoriteItem(
          source: _source('custom_js_demo'),
          comic: _comic(id: id),
        );
        expect(build.isReady, isFalse);
        expect(build.item, isNull);
        expect(build.reason, '作品缺少可用的收藏标识');
      }
    });
  });

  group('不支持的来源：返回可读原因，不猜来源', () {
    test('声明式源（custom_declarative）→ unsupported + 原因', () {
      final source = _source('custom_declarative');
      expect(onlineFavoriteTypeForSource(source.key), isNull);
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(id: '123', sourceKey: 'custom_declarative'),
      );
      expect(build.isReady, isFalse);
      expect(build.item, isNull);
      expect(build.reason, '该来源暂不支持收藏到本地');
    });

    test('未知 key 与空前缀的 custom_js_ 都不支持', () {
      expect(onlineFavoriteTypeForSource('custom_unknown'), isNull);
      expect(onlineFavoriteTypeForSource('custom_js_'), isNull);
      final build = buildOnlineFavoriteItem(
        source: _source('custom_unknown'),
        comic: _comic(id: '1'),
      );
      expect(build.item, isNull);
      expect(build.reason, '该来源暂不支持收藏到本地');
    });

    test('内置源空 id / 纯空白 id 被拒绝', () {
      for (final sourceKey in ['picacg', 'jm', 'ehentai', 'nhentai', 'komiic', 'pixiv']) {
        for (final id in ['', '   ']) {
          final build = buildOnlineFavoriteItem(
            source: _source(sourceKey),
            comic: _comic(id: id),
          );
          expect(build.item, isNull, reason: '$sourceKey 空 id 必须拒绝');
          expect(build.reason, '作品缺少可用的收藏标识');
        }
      }
    });
  });

  group('buildOnlineFavoriteItems：去重 + 跳过汇总', () {
    test('同一 (type,target) 传两次（同对象/同 id 不同对象）只保留一条', () {
      final source = _source('jm');
      final first = _comic(id: '1');
      final second = _comic(id: '1', title: '标题2');
      final result = buildOnlineFavoriteItems(
        source: source,
        comics: [first, second, first],
      );
      expect(result.items.length, 1);
      expect(result.skipReasons, isEmpty);
      expect(result.items.single.target, '1');
    });

    test('声明式源全部跳过：items 空、每条原因都是「该来源暂不支持收藏到本地」', () {
      final result = buildOnlineFavoriteItems(
        source: _source('custom_declarative'),
        comics: [_comic(id: '1'), _comic(id: '2')],
      );
      expect(result.items, isEmpty);
      expect(result.skipReasons.length, 2);
      expect(
        result.skipReasons,
        everyElement('该来源暂不支持收藏到本地'),
      );
    });

    test('有效条目 + 空 id 混入：只收有效条目，跳过原因如实汇总', () {
      final source = _source('jm');
      final result = buildOnlineFavoriteItems(
        source: source,
        comics: [
          _comic(id: '1'),
          _comic(id: '   ', title: '坏条目'),
          _comic(id: '2'),
        ],
      );
      expect(result.items.map((item) => item.target).toList(), ['1', '2']);
      expect(result.skipReasons.length, 1);
      expect(result.skipReasons.single, '作品缺少可用的收藏标识');
    });

    test('空列表 → items 空、skipReasons 空', () {
      final result = buildOnlineFavoriteItems(
        source: _source('jm'),
        comics: const <BaseComic>[],
      );
      expect(result.items, isEmpty);
      expect(result.skipReasons, isEmpty);
    });

    test('JS 同 id 重复只保留一条（去重键是新 type + js: target）', () {
      final source = _source('custom_js_demo');
      final result = buildOnlineFavoriteItems(
        source: source,
        comics: [
          _comic(id: 'abc', sourceKey: 'custom_js_demo'),
          _comic(id: 'abc', sourceKey: 'custom_js_demo'),
          _comic(id: 'def', sourceKey: 'custom_js_demo'),
        ],
      );
      expect(result.items.length, 2);
      expect(result.items.map((item) => item.target).toList(), [
        'js:custom_js_demo:abc',
        'js:custom_js_demo:def',
      ]);
    });
  });

  group('字段口径：author / NH cover 归一', () {
    test('default（含 JS）author 取 subTitle；空 subTitle → 空串', () {
      final withAuthor = buildOnlineFavoriteItem(
        source: _source('custom_js_demo'),
        comic: _comic(id: 'a', subTitle: '上传者X'),
      );
      expect(withAuthor.item!.author, '上传者X');

      final emptyAuthor = buildOnlineFavoriteItem(
        source: _source('custom_js_demo'),
        comic: _comic(id: 'a', subTitle: ''),
      );
      expect(emptyAuthor.item!.author, '');
    });

    test('NH 协议相对封面与重复扩展名在构造时被归一', () {
      final source = _source('nhentai');
      final build = buildOnlineFavoriteItem(
        source: source,
        comic: _comic(
          id: '42',
          cover: '//t1.nhentai.net/galleries/42/cover.webp.webp',
        ),
      );
      expect(
        build.item!.coverPath,
        'https://t1.nhentai.net/galleries/42/cover.webp',
      );
    });

    test('非 NH 站点封面保持原样', () {
      final build = buildOnlineFavoriteItem(
        source: _source('jm'),
        comic: _comic(id: '1', cover: 'https://cdn.invalid/1.webp.webp'),
      );
      expect(build.item!.coverPath, 'https://cdn.invalid/1.webp.webp');
    });

    test('OnlineFavoriteItemBuild.ready / unsupported 的 isReady 语义', () {
      final ready = OnlineFavoriteItemBuild.ready(FavoriteItem(
        target: '1',
        name: 'n',
        coverPath: '',
        author: '',
        type: const FavoriteType(2),
        tags: [],
      ));
      const unsupported = OnlineFavoriteItemBuild.unsupported('原因');
      expect(ready.isReady, isTrue);
      expect(ready.reason, isNull);
      expect(unsupported.isReady, isFalse);
      expect(unsupported.item, isNull);
      expect(unsupported.reason, '原因');
    });
  });
}
