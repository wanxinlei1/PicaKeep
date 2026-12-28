import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/eh_network/eh_site.dart';

/// 046 P0：EH 列表封面 URL 归一（D2）。
///
/// 只覆盖 `EhGalleryBrief.cover` 与服务它的共享纯函数；详情/下载/AI/预览的
/// 既有 `replaceFirst` 不在本计划，本文件不触碰。
void main() {
  group('normalizeEhCoverUrl', () {
    test('s.exhentai.org with https becomes ehgt.org', () {
      expect(normalizeEhCoverUrl('https://s.exhentai.org/t/1.jpg'),
          'https://ehgt.org/t/1.jpg');
    });

    test('scheme-relative //s.exhentai.org becomes https ehgt.org', () {
      expect(normalizeEhCoverUrl('//s.exhentai.org/t/1.jpg'),
          'https://ehgt.org/t/1.jpg');
    });

    test('host comparison is case-insensitive', () {
      expect(normalizeEhCoverUrl('https://S.ExHentai.Org/t/1.jpg'),
          'https://ehgt.org/t/1.jpg');
    });

    test('http s.exhentai.org is upgraded to https', () {
      expect(normalizeEhCoverUrl('http://s.exhentai.org/t/1.jpg'),
          'https://ehgt.org/t/1.jpg');
    });

    test('query string is preserved', () {
      expect(normalizeEhCoverUrl('https://s.exhentai.org/t/1.jpg?x=1'),
          'https://ehgt.org/t/1.jpg?x=1');
    });

    test('port, fragment and userInfo are preserved', () {
      expect(
          normalizeEhCoverUrl('https://user@s.exhentai.org:8443/t/1.jpg#frag'),
          'https://user@ehgt.org:8443/t/1.jpg#frag');
    });

    test('scheme-relative //ehgt.org gets https', () {
      expect(normalizeEhCoverUrl('//ehgt.org/t/1.jpg'),
          'https://ehgt.org/t/1.jpg');
    });

    test('plain http ehgt.org is upgraded to https', () {
      expect(normalizeEhCoverUrl('http://ehgt.org/t/1.jpg'),
          'https://ehgt.org/t/1.jpg');
    });

    test('unrelated host containing the name in its path is untouched', () {
      expect(normalizeEhCoverUrl('https://example.com/s.exhentai.org.jpg'),
          'https://example.com/s.exhentai.org.jpg');
    });

    test('empty and relative paths are returned trimmed', () {
      expect(normalizeEhCoverUrl(''), '');
      expect(normalizeEhCoverUrl('  https://ehgt.org/t/1.jpg  '),
          'https://ehgt.org/t/1.jpg');
      expect(normalizeEhCoverUrl('/relative/path.jpg'), '/relative/path.jpg');
    });
  });

  group('EhGalleryBrief.cover', () {
    EhGalleryBrief brief(String coverPath) => EhGalleryBrief(
          'title',
          'Doujinshi',
          '2026-01-01',
          'uploader',
          coverPath,
          4.5,
          'https://e-hentai.org/g/1/abcdef/',
          const <String>[],
        );

    test('normalizes cover but preserves coverPath and toJson', () {
      final item = brief('https://s.exhentai.org/t/1.jpg');

      expect(item.cover, 'https://ehgt.org/t/1.jpg');
      expect(item.coverPath, 'https://s.exhentai.org/t/1.jpg');
      expect(item.toJson()['coverPath'], 'https://s.exhentai.org/t/1.jpg');
    });

    test('fromJson keeps the raw coverPath while cover is normalized', () {
      final item = EhGalleryBrief.fromJson(<String, dynamic>{
        'title': 'title',
        'type': 'Doujinshi',
        'time': '2026-01-01',
        'uploader': 'uploader',
        'coverPath': '//s.exhentai.org/t/1.jpg',
        'link': 'https://e-hentai.org/g/1/abcdef/',
        'tags': <String>[],
      });

      expect(item.coverPath, '//s.exhentai.org/t/1.jpg');
      expect(item.cover, 'https://ehgt.org/t/1.jpg');
      expect(item.toJson()['coverPath'], '//s.exhentai.org/t/1.jpg');
    });

    test('already-normalized ehgt.org cover remains unchanged', () {
      final item = brief('https://ehgt.org/t/1.jpg');

      expect(item.cover, 'https://ehgt.org/t/1.jpg');
      expect(item.coverPath, 'https://ehgt.org/t/1.jpg');
    });
  });
}
