/// 124.24：下载管理器卡片来源角标文案。
///
/// 旧实现只认内置小写 key，JS 自定源（`custom_js_wnacg` 等）回落 `other` →
/// 显示「其它」。现在：内置 key 文案不变；其它 key 用 `ComicSource.find(key)?.name`；
/// 找不到源才「其它」。
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart' show ComicSource;
import 'package:picakeep/pages/downloading/downloading_page.dart';

void main() {
  group('124.24 下载管理器来源角标 downloadSourceBadgeText', () {
    test('内置源 key → 原显示名（不变）', () {
      expect(downloadSourceBadgeText('jm'), '禁漫');
      expect(downloadSourceBadgeText('picacg'), '哔咔');
      expect(downloadSourceBadgeText('nhentai'), 'NHentai');
      expect(downloadSourceBadgeText('ehentai'), 'E-Hentai');
      expect(downloadSourceBadgeText('pixiv'), 'Pixiv');
    });

    test('未知 key / 空 → 其它', () {
      expect(downloadSourceBadgeText('no_such_source_key'), '其它');
      expect(downloadSourceBadgeText(''), '其它');
    });

    test('JS 自定源 key → 源显示名（绅士漫画），不再是「其它」', () {
      final source = ComicSource.named(
        key: 'custom_js_wnacg',
        name: '绅士漫画',
        data: <String, dynamic>{},
      );
      ComicSource.sources.add(source);
      addTearDown(() => ComicSource.sources.remove(source));
      expect(downloadSourceBadgeText('custom_js_wnacg'), '绅士漫画');
    });
  });
}
