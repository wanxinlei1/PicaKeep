import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_model.dart';

void main() {
  group('parseDownloadedItemRecordData 无法识别来源时的兜底', () {
    test('标题含 -、无 sourceKey、有 comicId 的 json 解析为 ScannedDownloadedComic', () {
      // 现场形态（S2 探针 misoya 两条）：AI 生成作品的下载记录 id 直接用了标题，
      // 标题里有 '-' ⇒ 主解析先命中 CustomDownloadedItem 分支，但 json 没有
      // sourceKey 必失败 ⇒ 旧实现在 fallback 里也无人认领 ⇒ 整条记录 unresolved，
      // 恢复屏障永久 partial，删除漫画时每本都真复制封面。
      final json = jsonEncode({
        'comicId': '[misoya]-宫子进里站，早已成习惯-卫衣+浴衣-',
        'title': '[misoya]-宫子进里站，早已成习惯-卫衣+浴衣-',
        'author': 'misoya',
        'description': '',
        'thumbUrl': '',
        'chapters': ['1'],
        'size': 12.5,
        'downloadedChapters': [0],
        'tagList': ['AI Generated'],
        'chineseTeam': '',
        'categories': <String>[],
        'sourceTime': '',
      });
      final parsed = parseDownloadedItemRecordJson(
        '[misoya]-宫子进里站，早已成习惯-卫衣+浴衣-',
        json,
      );
      expect(parsed, isA<ScannedDownloadedComic>());
      final comic = parsed as ScannedDownloadedComic;
      expect(comic.id, contains('宫子'));
      expect(comic.name, contains('宫子'));
      expect(comic.chapters, ['1']);
      expect(comic.downloadedEps, [0]);
    });

    test('真·自定义源（有 sourceKey）仍解析为 CustomDownloadedItem', () {
      // 防回归：sourceKey 是自定义源条目的唯一真源（21 号计划「信数据自带的
      // sourceKey」），新兜底分支不能先于它抢走这类记录。
      final json = jsonEncode({
        'comicSize': 1.5,
        'downloadedEps': [0],
        'chapters': {'1': '第1话'},
        'id': 'custom-pixiv-1',
        'name': '自定义作品',
        'subTitle': '作者',
        'tags': <String>[],
        'sourceKey': 'pixiv',
        'sourceName': 'Pixiv',
        'cover': '',
        'comicId': 'custom-pixiv-1',
      });
      final parsed = parseDownloadedItemRecordJson('custom-pixiv-1', json);
      expect(parsed, isA<CustomDownloadedItem>());
      final item = parsed as CustomDownloadedItem;
      expect(item.sourceKey, 'pixiv');
      expect(item.name, '自定义作品');
    });

    test('Nhentai（comicID 大写）仍解析为 NhentaiDownloadedComic', () {
      // 防回归：fallback 的 comicID（大写）分支在新 comicId（小写）分支之前，
      // Nhentai 记录不会被新兜底抢走。
      final json = jsonEncode({
        'comicID': '177013',
        'title': 'メタモルフォーゼ',
        'size': 3.0,
        'cover': '',
        'tags': ['original'],
        'categorizedTags': {
          'parodies': ['original']
        },
      });
      final parsed = parseDownloadedItemRecordJson('nhentai177013', json);
      expect(parsed, isA<NhentaiDownloadedComic>());
      final item = parsed as NhentaiDownloadedComic;
      expect(item.comicID, '177013');
      expect(item.title, 'メタモルフォーゼ');
    });
  });
}
