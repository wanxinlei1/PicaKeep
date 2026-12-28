/// venera 口径 → 本应用统一下载身份（89 §15.3 / §15.10 T1）的逐源单测。
///
/// 规则必须与本应用原生下载 id 的生成处逐源同形（`online_download_manager.dart`
/// 的 `taskId` / `JsComicIdentity.downloadId`）；JS 的期望值用 crypto 独立算，
/// 不复用被测实现，保证锁的是「公式」而不是自证。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/venera_unified_identity.dart';
import 'package:picakeep/network/eh_network/get_gallery_id.dart';

/// 与 `OnlineDownloadManager.jsDownloadId` 同式：`js_<sha256('sourceKey:comicId')>`。
String _jsDownloadId(String prefixedSourceKey, String comicId) =>
    'js_${sha256.convert(utf8.encode('$prefixedSourceKey:$comicId'))}';

void main() {
  group('unifiedSourceKeyForVeneraSourceKey', () {
    test('内置 6 源：大小写不敏感 → 小写', () {
      expect(unifiedSourceKeyForVeneraSourceKey('picacg'), 'picacg');
      expect(unifiedSourceKeyForVeneraSourceKey('JM'), 'jm');
      expect(unifiedSourceKeyForVeneraSourceKey('ehentai'), 'ehentai');
      expect(unifiedSourceKeyForVeneraSourceKey(' Nhentai '), 'nhentai');
      expect(unifiedSourceKeyForVeneraSourceKey('Pixiv'), 'pixiv');
      expect(unifiedSourceKeyForVeneraSourceKey('Komiic'), 'komiic');
    });

    test('venera 旧口径 custom_<key> → custom_js_<key>，保留 jsKey 原大小写', () {
      expect(
        unifiedSourceKeyForVeneraSourceKey('custom_wnacg'),
        'custom_js_wnacg',
      );
      expect(
        unifiedSourceKeyForVeneraSourceKey(' custom_WnAcg '),
        'custom_js_WnAcg',
      );
      expect(
        unifiedSourceKeyForVeneraSourceKey('custom_hitomi'),
        'custom_js_hitomi',
      );
    });

    test('统一口径 custom_js_<key> → 原样（保留大小写）', () {
      expect(
        unifiedSourceKeyForVeneraSourceKey('custom_js_wnacg'),
        'custom_js_wnacg',
      );
      expect(
        unifiedSourceKeyForVeneraSourceKey('custom_js_WnAcg'),
        'custom_js_WnAcg',
      );
    });

    test('空 / 缺 key / 未知串 → null', () {
      expect(unifiedSourceKeyForVeneraSourceKey(''), isNull);
      expect(unifiedSourceKeyForVeneraSourceKey('   '), isNull);
      expect(unifiedSourceKeyForVeneraSourceKey('custom_'), isNull);
      expect(unifiedSourceKeyForVeneraSourceKey('custom_js_'), isNull);
      expect(unifiedSourceKeyForVeneraSourceKey('hitomi'), isNull);
      expect(unifiedSourceKeyForVeneraSourceKey('htManga'), isNull);
      expect(unifiedSourceKeyForVeneraSourceKey('declarative_x'), isNull);
    });
  });

  group('unifiedDownloadIdFor：内置源', () {
    test('nhentai → nhentai<id>', () {
      expect(unifiedDownloadIdFor('nhentai', '687575'), 'nhentai687575');
      // 历史前缀形态与裸数字等价（复用详情链路数字提取器）。
      expect(unifiedDownloadIdFor('nhentai', 'nhentai687575'), 'nhentai687575');
    });

    test('jm → jm<id>', () {
      expect(unifiedDownloadIdFor('jm', '350234'), 'jm350234');
      expect(unifiedDownloadIdFor('JM', '350234'), 'jm350234');
      expect(unifiedDownloadIdFor('jm', 'jm350234'), 'jm350234');
    });

    test('pixiv → pixiv<id>', () {
      expect(unifiedDownloadIdFor('pixiv', '12345678'), 'pixiv12345678');
      expect(unifiedDownloadIdFor('pixiv', 'pixiv12345678'), 'pixiv12345678');
    });

    test('komiic → komiic<id>（小写前缀；大写 sourceKey 也归一）', () {
      expect(unifiedDownloadIdFor('komiic', '12345'), 'komiic12345');
      expect(unifiedDownloadIdFor('Komiic', '12345'), 'komiic12345');
    });

    test('picacg → 裸 <comicId>（数字 / 24 位 ObjectId 原样）', () {
      expect(unifiedDownloadIdFor('picacg', '123456'), '123456');
      expect(
        unifiedDownloadIdFor('picacg', '6123456789abcdef01234567'),
        '6123456789abcdef01234567',
      );
    });

    test('ehentai：画廊链接 → 与 getGalleryId(link) 同形的 gid-token', () {
      const link = 'https://e-hentai.org/g/1234567/abcdef1234/';
      expect(unifiedDownloadIdFor('ehentai', link), '1234567-abcdef1234');
      expect(unifiedDownloadIdFor('ehentai', link), getGalleryId(link));
      expect(
        unifiedDownloadIdFor('ehentai', 'https://exhentai.org/g/7654321/0a1b2c3d4e/'),
        '7654321-0a1b2c3d4e',
      );
    });

    test('ehentai：gid-token 原样通过', () {
      expect(unifiedDownloadIdFor('ehentai', '1234567-abcdef1234'), '1234567-abcdef1234');
    });
  });

  group('unifiedDownloadIdFor：JS 源', () {
    test('venera 口径 custom_wnacg → custom_js_wnacg 的 jsDownloadId', () {
      const expectedSource = 'custom_js_wnacg';
      const comicId = '651234';
      final expected = _jsDownloadId(expectedSource, comicId);

      expect(unifiedDownloadIdFor('custom_wnacg', comicId), expected);
      expect(unifiedDownloadIdFor('custom_js_wnacg', comicId), expected);
      expect(
        unifiedDownloadIdFor('custom_wnacg', comicId),
        const JsComicIdentity(expectedSource, comicId).downloadId,
      );
    });

    test('jsKey 保留原大小写：custom_WnAcg 与 custom_js_WnAcg 同形、与全小写不同', () {
      final mixed = unifiedDownloadIdFor('custom_WnAcg', '42');
      expect(mixed, _jsDownloadId('custom_js_WnAcg', '42'));
      expect(unifiedDownloadIdFor('custom_js_WnAcg', '42'), mixed);
      expect(mixed, isNot(_jsDownloadId('custom_js_wnacg', '42')));
    });

    test('JS 任意 id：完整 URL（含 / 与冒号）原样参与哈希，不按内置源规则拒绝', () {
      const comicId = 'https://example.com/comics/42?lang=zh#top';
      expect(
        unifiedDownloadIdFor('custom_js_wnacg', comicId),
        _jsDownloadId('custom_js_wnacg', comicId),
      );
      // 两端空白 trim 后参与哈希。
      expect(
        unifiedDownloadIdFor('custom_js_wnacg', '  $comicId  '),
        _jsDownloadId('custom_js_wnacg', comicId),
      );
    });
  });

  group('unifiedDownloadIdFor：不归一（null）', () {
    test('其它源（hitomi / htManga / 未知 / 声明式）→ null', () {
      expect(unifiedDownloadIdFor('hitomi', '123'), isNull);
      expect(unifiedDownloadIdFor('htManga', '123'), isNull);
      expect(unifiedDownloadIdFor('unknown', '123'), isNull);
      expect(unifiedDownloadIdFor('declarative_x', '123'), isNull);
    });

    test('空 sourceKey / 空 comicId / 纯空白 → null', () {
      expect(unifiedDownloadIdFor('', '123'), isNull);
      expect(unifiedDownloadIdFor('   ', '123'), isNull);
      expect(unifiedDownloadIdFor('jm', ''), isNull);
      expect(unifiedDownloadIdFor('jm', '   '), isNull);
      expect(unifiedDownloadIdFor('custom_wnacg', ''), isNull);
      expect(unifiedDownloadIdFor('custom_wnacg', '   '), isNull);
      expect(unifiedDownloadIdFor('ehentai', ''), isNull);
    });

    test('数字型源非数字 / 含 / 或空白 → null', () {
      expect(unifiedDownloadIdFor('jm', 'abc'), isNull);
      expect(unifiedDownloadIdFor('jm', '12/34'), isNull);
      expect(unifiedDownloadIdFor('jm', '12 34'), isNull);
      expect(unifiedDownloadIdFor('nhentai', 'abc'), isNull);
      expect(unifiedDownloadIdFor('nhentai', '12/34'), isNull);
      expect(unifiedDownloadIdFor('pixiv', 'abc'), isNull);
      expect(unifiedDownloadIdFor('pixiv', '12/34'), isNull);
      // 含 `/` 的链接不作为 pixiv 统一 id 的来源（venera 口径是数字）。
      expect(
        unifiedDownloadIdFor('pixiv', 'https://www.pixiv.net/artworks/12345678'),
        isNull,
      );
    });

    test('picacg / komiic 含 / 或空白 → null', () {
      expect(unifiedDownloadIdFor('picacg', 'a/b'), isNull);
      expect(unifiedDownloadIdFor('picacg', 'a b'), isNull);
      expect(unifiedDownloadIdFor('komiic', 'a/b'), isNull);
      expect(unifiedDownloadIdFor('komiic', 'a b'), isNull);
    });

    test('ehentai 非画廊链接 / 非 gid-token → null', () {
      expect(unifiedDownloadIdFor('ehentai', 'not-a-gallery'), isNull);
      expect(unifiedDownloadIdFor('ehentai', '1234567'), isNull);
      expect(unifiedDownloadIdFor('ehentai', 'https://e-hentai.org/g/123/'), isNull);
      // 大写 token 不被 getGalleryId 的正则识别 → 返回原链接（含 `/`）→ 拒绝。
      expect(
        unifiedDownloadIdFor('ehentai', 'https://e-hentai.org/g/123/ABCDEF/'),
        isNull,
      );
    });
  });
}
