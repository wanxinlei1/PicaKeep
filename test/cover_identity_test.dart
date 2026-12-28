import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/declarative_identity.dart';

void main() {
  test('相同数字在不同来源中保持独立', () {
    expect(CoverIdentity.fromSource('jm', '123'),
        isNot(CoverIdentity.fromSource('pixiv', '123')));
    expect(CoverIdentity.fromSource('', '123'), isNull);
    expect(CoverIdentity.fromSource('other', '123'), isNull);
    expect(CoverIdentity.fromSource('current_download', '123'), isNull);
  });

  test('已知下载前缀与在线 ID 得到相同身份', () {
    for (final (source, prefixed) in [
      ('jm', 'jm123'),
      ('nhentai', 'nhentai123'),
      ('pixiv', 'Pixiv123'),
      ('Komiic', 'komiic123'),
      ('komiic', 'Komiic-123'),
      ('hitomi', 'hitomi123'),
      ('htmanga', 'Ht123'),
    ]) {
      expect(CoverIdentity.fromSource(source, prefixed),
          CoverIdentity.fromSource(source, '123'));
    }
    expect(CoverIdentity.fromSource('copy_manga', 'copy_manga-work-123'),
        CoverIdentity.fromSource('copy_manga', 'work-123'));
    expect(
        CoverIdentity.fromSource('copy_manga', 'work-copy_manga-123')?.workId,
        'work-copy_manga-123');
    expect(CoverIdentity.fromSource('nh', '123'),
        CoverIdentity.fromSource('nhentai', '123'));
  });

  test('Pixiv 只从本站作品链接归一化', () {
    final identity = CoverIdentity.fromSource('pixiv', '123');
    expect(
        CoverIdentity.fromSource(
            'pixiv', 'https://www.pixiv.net/en/artworks/123#1'),
        identity);
    expect(
        CoverIdentity.fromSource('pixiv', 'https://example.com/artworks/123'),
        isNull);
    expect(CoverIdentity.fromSource('pixiv', '/artworks/123'), isNull);
    expect(CoverIdentity.fromSource('pixiv', 'file:///artworks/123'), isNull);
  });

  test('EH 链接与下载 ID 共用身份，保留 token 差异', () {
    final identity = CoverIdentity.fromSource('ehentai', '123-abcd');
    expect(CoverIdentity.fromSource('eh', 'https://e-hentai.org/g/123/abcd/'),
        identity);
    expect(
        CoverIdentity.fromSource('ehentai', 'https://exhentai.org/g/123/abcd/'),
        identity);
    expect(CoverIdentity.fromSource('ehentai', '123-other'), isNot(identity));
    expect(CoverIdentity.fromSource('ehentai', '123'), isNull);
    expect(
        CoverIdentity.fromSource('ehentai', 'https://example.com/g/123/abcd/'),
        isNull);
  });

  test('声明式安装实例隔离，引用与显式实例一致', () {
    final first = CoverIdentity.fromSource(
        'custom_demo', declarativeReference('install-1', 'work:123'));
    expect(
        first,
        CoverIdentity.fromSource('custom_demo', 'work:123',
            installationId: 'install-1'));
    expect(
        first,
        isNot(CoverIdentity.fromSource('custom_demo', 'work:123',
            installationId: 'install-2')));
    expect(
        CoverIdentity.fromSource(
            'custom_demo', declarativeReference('install-1', 'work:123'),
            installationId: 'install-2'),
        isNull);
    expect(CoverIdentity.fromSource('custom_demo', 'declarative::123'), isNull);
  });

  test('分隔符不会让源、实例与 ID 的不同组合发生碰撞', () {
    expect(CoverIdentity.fromSource('custom:part', 'item'),
        isNot(CoverIdentity.fromSource('custom', 'part:item')));
    expect(
        CoverIdentity.fromSource('custom', 'item',
            installationId: 'install:part'),
        isNot(CoverIdentity.fromSource('custom', 'part:item',
            installationId: 'install')));
    expect(CoverIdentity.fromSource('custom', 'work')?.key, isNotEmpty);
  });

  test('未知源保留其不透明 ID，拒绝路径、URL 与空身份', () {
    final identity = CoverIdentity.fromSource('custom_demo', 'work:123');
    expect(identity?.sourceKey, 'custom_demo');
    expect(identity?.workId, 'work:123');
    for (final raw in [
      '',
      'C:\\books\\cover.jpg',
      'C:cover.jpg',
      '/books/cover.jpg',
      '../cover.jpg',
      'books/cover.jpg',
      'file:///cover.jpg',
      'https://example.com/123',
      'content:123',
      'archive:123',
      'bad\nvalue',
    ]) {
      expect(CoverIdentity.fromSource('custom_demo', raw), isNull, reason: raw);
    }
  });

  test('本地 UUID 显式创建并规范化，不依赖来源路径', () {
    const uuid = '5DB22F61-84A4-4AB4-BAF2-C615C8FCAC17';
    final identity = CoverIdentity.local(uuid);
    expect(identity, CoverIdentity.local(uuid.toLowerCase()));
    expect(identity.isLocal, isTrue);
    expect(identity.hashCode, CoverIdentity.local(uuid).hashCode);
    expect(() => CoverIdentity.local('/books/comic'), throwsArgumentError);
    expect(CoverIdentity.fromSource('local', uuid), isNull);
  });
}
