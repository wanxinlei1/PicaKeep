import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/network/base_comic_codec.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/picacg_brief_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';

void main() {
  group('BaseComic serialization roundtrip', () {
    test('JmComicBrief roundtrip', () {
      const original = JmComicBrief(
        id: 'jm-123',
        title: 'JM Title',
        author: 'JM Author',
        tags: ['tag1', 'tag2'],
        coverUrl: 'https://cover.example/jm.jpg',
        desc: 'A description',
      );
      final json = original.toJson();
      expect(json['kind'], 'jm');
      final restored = baseComicFromJson('jm', json) as JmComicBrief;
      expect(restored.id, original.id);
      expect(restored.title, original.title);
      expect(restored.cover, original.cover);
      expect(restored.tags, original.tags);
      expect(restored.author, 'JM Author');
    });

    test('PicacgComicItemBrief roundtrip', () {
      const original = PicacgComicItemBrief(
        id: 'pica-456',
        title: 'Pica Title',
        author: 'Pica Author',
        likes: 999,
        path: 'https://cover.example/pica.jpg',
        tags: ['tagA'],
        pages: 42,
      );
      final json = original.toJson();
      expect(json['kind'], 'picacg');
      final restored =
          baseComicFromJson('picacg', json) as PicacgComicItemBrief;
      expect(restored.id, original.id);
      expect(restored.title, original.title);
      expect(restored.cover, original.cover);
      expect(restored.tags, original.tags);
      expect(restored.pages, 42);
    });

    test('EhGalleryBrief roundtrip', () {
      final original = EhGalleryBrief(
        'EH Title',
        'manga',
        '2026-01-01',
        'uploader1',
        'https://cover.example/eh.jpg',
        4.5,
        'https://e-hentai.org/g/123/abc/',
        ['english', 'full color'],
        pages: 200,
      );
      final json = original.toJson();
      expect(json['kind'], 'eh');
      final restored = baseComicFromJson('eh', json) as EhGalleryBrief;
      expect(restored.id, original.id); // id == link
      expect(restored.title, original.title);
      expect(restored.cover, original.cover);
      expect(restored.tags, original.tags);
      expect(restored.link, 'https://e-hentai.org/g/123/abc/');
    });

    test('NhentaiComicBrief roundtrip', () {
      const original = NhentaiComicBrief(
        'NH Title',
        'https://cover.example/nh.jpg',
        '654321',
        'english',
        ['tag1', 'tag2'],
      );
      final json = original.toJson();
      expect(json['kind'], 'nhentai');
      final restored = baseComicFromJson('nhentai', json) as NhentaiComicBrief;
      expect(restored.id, original.id);
      expect(restored.title, original.title);
      expect(restored.cover, original.cover);
      expect(restored.tags, original.tags);
      expect(restored.lang, 'english');
    });

    test('KomiicComicBrief roundtrip', () {
      const original = KomiicComicBrief(
        id: 'komiic-789',
        title: 'Komiic Title',
        cover: 'https://cover.example/komiic.jpg',
        author: 'Author Name',
        tags: ['action', 'fantasy'],
        status: 'ONGOING',
        year: '2025',
        updateTime: '2026-01-15',
        views: 50000,
        favoriteCount: 1234,
      );
      final json = original.toJson();
      expect(json['kind'], 'komiic');
      final restored = baseComicFromJson('komiic', json) as KomiicComicBrief;
      expect(restored.id, original.id);
      expect(restored.title, original.title);
      expect(restored.cover, original.cover);
      expect(restored.tags, original.tags);
      expect(restored.status, 'ONGOING');
    });

    test('PixivComicBrief roundtrip — runtime fields default to false', () {
      const original = PixivComicBrief(
        id: 'pixiv-111',
        title: 'Pixiv Title',
        cover: 'https://cover.example/pixiv.jpg',
        author: 'Pixiv Author',
        tags: ['tag1'],
        illustType: 0,
        pageCount: 5,
        authorId: 'uid-999',
        authorAvatar: 'https://avatar.example/999.jpg',
        isBookmarked: true,
        bookmarkStateKnown: true,
        canLoadBookmarkState: false,
      );
      final json = original.toJson();
      expect(json['kind'], 'pixiv');
      final restored = baseComicFromJson('pixiv', json) as PixivComicBrief;
      expect(restored.id, original.id);
      expect(restored.title, original.title);
      expect(restored.cover, original.cover);
      expect(restored.tags, original.tags);
      expect(restored.authorId, 'uid-999');
      // 运行态字段恢复后必须是默认值
      expect(restored.bookmarkStateKnown, false);
      expect(restored.isBookmarked, false);
    });

    test('CustomComic roundtrip via custom_ prefix', () {
      const original = CustomComic(
        'Custom Title',
        'Sub',
        'https://cover.example/custom.jpg',
        'custom-id-1',
        ['tag'],
        'desc',
        'custom_mysource',
      );
      final json = original.toJson();
      expect(json['kind'], 'custom_mysource');
      final restored =
          baseComicFromJson('custom_mysource', json) as CustomComic;
      expect(restored.id, original.id);
      expect(restored.title, original.title);
      expect(restored.cover, original.cover);
      expect(restored.tags, original.tags);
      expect(restored.sourceKey, 'custom_mysource');
    });

    test('baseComicFromJson throws ArgumentError for unknown kind', () {
      expect(
        () => baseComicFromJson('unknown_kind', {'kind': 'unknown_kind'}),
        throwsA(isA<ArgumentError>()),
      );
    });
  });
}
