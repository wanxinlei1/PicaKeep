import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/komiic_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/picacg_comic_page_v2.dart';

// 10 号计划：本地收藏中「网络来源条目」的封面与打开链路。
//
// 本文件验证打开目标和标签缓存；封面专有 helper 已删除。
// 封面来源与字节复用改由 history_cover_resolver_test、cover_cache_integration_test 的真实流程覆盖。
//
// 注意：本地命中的分支（打开 LocalComicDetailPage）依赖 LocalLibraryManager /
// DownloadManager 的真实本地库，属真机用例 M03/M03b 覆盖，不在本文件内伪造。

void main() {
  group('U03/U04 各源 id 形态与校验', () {
    test('jm 纯数字可直接请求', () {
      final spec = resolveOnlineTargetSpec('1472970', FavoriteType.jm);
      expect(spec, isNotNull);
      expect(spec!.kind, FavoriteType.jm);
      expect(spec.id, '1472970');
    });

    test('jm 带 jm 前缀也可（历史形态）', () {
      expect(resolveOnlineTargetSpec('jm1472970', FavoriteType.jm)?.id,
          '1472970');
    });

    test('jm 非数字被拦截', () {
      for (final bad in const ['', '   ', 'abc', 'jm', 'jmabc', '12a34']) {
        expect(resolveOnlineTargetSpec(bad, FavoriteType.jm), isNull,
            reason: 'jm target=$bad 应被拦截');
      }
    });

    test('nhentai 纯数字与带前缀都可，非数字被拦截', () {
      expect(resolveOnlineTargetSpec('605366', FavoriteType.nhentai)?.id,
          '605366');
      expect(resolveOnlineTargetSpec('nhentai605366', FavoriteType.nhentai)?.id,
          '605366');
      expect(resolveOnlineTargetSpec('abc', FavoriteType.nhentai), isNull);
    });

    test('picacg 直接用原始值', () {
      expect(resolveOnlineTargetSpec('5f1a2b3c', FavoriteType.picacg)?.id,
          '5f1a2b3c');
    });

    test('ehentai 接受完整画廊链接', () {
      const link = 'https://e-hentai.org/g/2009163/61926e092e/';
      final spec = resolveOnlineTargetSpec(link, FavoriteType.ehentai);
      expect(spec, isNotNull);
      expect(spec!.id, link);
      // 无尾斜杠也应接受
      expect(
        resolveOnlineTargetSpec(
            'https://e-hentai.org/g/2009163/61926e092e', FavoriteType.ehentai),
        isNotNull,
      );
    });

    test('ehentai 的 gid-token 形态被归为链接不可用（U04）', () {
      for (final bad in const [
        '2009163-61926e092e',
        'https://e-hentai.org/favorites.php',
        'https://example.com/g/123/abc/',
        'ftp://e-hentai.org/g/123/abc/',
        'not a url',
      ]) {
        expect(resolveOnlineTargetSpec(bad, FavoriteType.ehentai), isNull,
            reason: 'ehentai target=$bad 应判为不可用');
      }
    });

    test('无网络层的源一律不可用（U06）', () {
      expect(resolveOnlineTargetSpec('123', const FavoriteType(3)), isNull);
      expect(resolveOnlineTargetSpec('123', const FavoriteType(4)), isNull);
      expect(resolveOnlineTargetSpec('123', const FavoriteType(7)), isNull);
    });

    test('Komiic 裸数字 target 可解析（落库 hash 类型也必须命中）', () {
      for (final type in <FavoriteType>[
        FavoriteType.komiic,
        FavoriteType('Komiic'.hashCode),
      ]) {
        final spec = resolveOnlineTargetSpec('123', type);
        expect(spec, isNotNull, reason: 'type=${type.key} 应能解析 Komiic');
        expect(spec!.kind, FavoriteType.komiic);
        expect(spec.id, '123');
      }
    });

    test('Komiic 历史前缀形态可归一，非法 id 仍被拦截', () {
      expect(resolveOnlineTargetSpec('komiic123', FavoriteType.komiic)?.id,
          '123');
      expect(resolveOnlineTargetSpec('Komiic-123', FavoriteType.komiic)?.id,
          '123');
      for (final bad in const ['abc', 'Komiic-', 'komiic', '12a34']) {
        expect(resolveOnlineTargetSpec(bad, FavoriteType.komiic), isNull,
            reason: 'Komiic target=$bad 应被拦截');
      }
    });
  });

  group('FavoriteType 等价判定', () {
    test('Komiic 运行期常量与落库 hashCode 视为同一来源', () {
      expect(
        isSameFavoriteSource(FavoriteType.komiic, FavoriteType('Komiic'.hashCode)),
        isTrue,
      );
      expect(
        isSameFavoriteSource(FavoriteType('Komiic'.hashCode), FavoriteType.komiic),
        isTrue,
      );
      expect(
        isSameFavoriteSource(FavoriteType.komiic, FavoriteType.pixiv),
        isFalse,
      );
    });
  });

  group('U03 在线页构造按源分发', () {
    test('五个内置源各自构造正确页面', () {
      expect(
        buildOnlineComicPage(OnlineTargetSpec(FavoriteType.jm, '1')),
        isA<JmComicPageV2>(),
      );
      expect(
        buildOnlineComicPage(OnlineTargetSpec(FavoriteType.nhentai, '1')),
        isA<NhentaiComicPageV2>(),
      );
      expect(
        buildOnlineComicPage(OnlineTargetSpec(FavoriteType.picacg, 'x')),
        isA<PicacgComicPageV2>(),
      );
      expect(
        buildOnlineComicPage(OnlineTargetSpec(
            FavoriteType.ehentai, 'https://e-hentai.org/g/1/a/')),
        isA<EhentaiComicPageV2>(),
      );
      expect(
        buildOnlineComicPage(OnlineTargetSpec(FavoriteType.komiic, '123')),
        isA<KomiicComicPageV2>(),
      );
    });
  });

  group('U05d 候选 id 形态（"下载后自动转本地"的前提）', () {
    test('jm 纯数字 target 同时产出不带前缀与带前缀两种候选', () {
      final item = FavoriteItem(
        target: '1472970',
        name: 'n',
        coverPath: '',
        author: '',
        type: FavoriteType.jm,
        tags: const [],
      );
      final candidates = item.candidateDownloadIds();
      expect(candidates, contains('1472970'));
      expect(candidates, contains('jm1472970'),
          reason: '本地下载记录的 id 是 jm<id>，缺这一项就无法认领已下载作品');
    });

    test('nhentai 同理', () {
      final item = FavoriteItem(
        target: '605366',
        name: 'n',
        coverPath: '',
        author: '',
        type: FavoriteType.nhentai,
        tags: const [],
      );
      final candidates = item.candidateDownloadIds();
      expect(candidates, contains('nhentai605366'));
    });

    test('ehentai 完整链接可抽出 gid 候选', () {
      final item = FavoriteItem(
        target: 'https://e-hentai.org/g/2009163/61926e092e/',
        name: 'n',
        coverPath: '',
        author: '',
        type: FavoriteType.ehentai,
        tags: const [],
      );
      final candidates = item.candidateDownloadIds();
      expect(candidates, contains('2009163'));
    });

    test('Komiic 收藏产出下载记录形态候选（8 与落库 hash 都命中）', () {
      for (final type in <FavoriteType>[
        FavoriteType.komiic,
        FavoriteType('Komiic'.hashCode),
      ]) {
        final item = FavoriteItem(
          target: '123',
          name: 'n',
          coverPath: '',
          author: '',
          type: type,
          tags: const [],
        );
        final candidates = item.candidateDownloadIds();
        expect(candidates, contains('komiic123'),
            reason: 'type=${type.key} 的下载记录 id 是 komiic<id>');
        expect(candidates, contains('Komiic-123'),
            reason: 'type=${type.key} 的历史前缀形态也要保留');
        expect(candidates, contains('123'));
      }
    });

    test('Komiic 历史前缀 target 归一后仍产出 komiic<id>', () {
      final item = FavoriteItem(
        target: 'Komiic-456',
        name: 'n',
        coverPath: '',
        author: '',
        type: FavoriteType.komiic,
        tags: const [],
      );
      final candidates = item.candidateDownloadIds();
      expect(candidates, contains('komiic456'));
      expect(candidates, contains('Komiic-456'));
    });

    test('其它来源候选不受 Komiic 分支影响', () {
      Set<String> candidatesFor(String target, FavoriteType type) => FavoriteItem(
            target: target,
            name: 'n',
            coverPath: '',
            author: '',
            type: type,
            tags: const [],
          ).candidateDownloadIds().toSet();

      expect(candidatesFor('1472970', FavoriteType.jm),
          containsAll(<String>['1472970', 'jm1472970']));
      expect(candidatesFor('123', const FavoriteType(9)),
          containsAll(<String>['123', 'pixiv123']));
      expect(candidatesFor('abc', FavoriteType.copyManga),
          containsAll(<String>['abc', 'copy_manga-abc']));
      expect(candidatesFor('abc', FavoriteType.hitomi), contains('abc'));
    });
  });

  group('标签翻译缓存（滚动性能主因）', () {
    setUp(clearFavoriteTagTranslationCache);

    test('翻译结果稳定：多次调用一致', () {
      // 缓存不得改变结果（这是本优化的安全底线）。
      const tag = 'sole female';
      final first = translateFavoriteTag(tag);
      for (var i = 0; i < 5; i++) {
        expect(translateFavoriteTag(tag), first);
      }
    });

    test('未命中词典的标签原样返回', () {
      const unknown = 'zzz_不存在的标签_zzz';
      expect(translateFavoriteTag(unknown), unknown);
    });

    test('大小写行为与原实现一致：匹配不敏感、回退保留原样', () {
      // 词典命中时返回译文（与原文大小写无关）；未命中时返回**传入的原串**。
      // 缓存以原串为键，两种大小写各自缓存，互不污染。
      final lower = translateFavoriteTag('sole female');
      final upper = translateFavoriteTag('SOLE FEMALE');
      expect(translateFavoriteTag('sole female'), lower);
      expect(translateFavoriteTag('SOLE FEMALE'), upper);
      if (lower == 'sole female') {
        // 未命中词典：回退保留原样（预期路径）
        expect(upper, 'SOLE FEMALE');
      } else {
        // 命中词典：两种大小写应得到同一译文
        expect(upper, lower);
      }
    });

    test('清缓存后结果不变', () {
      const tag = 'sole male';
      final before = translateFavoriteTag(tag);
      clearFavoriteTagTranslationCache();
      expect(translateFavoriteTag(tag), before);
    });
  });
}
