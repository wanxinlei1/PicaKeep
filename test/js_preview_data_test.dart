// JS 源的页面预览：数据层（thumbnails 解析 + venera→本仓适配换算）。
//
// 覆盖两块：
//   1. `JsComicDetail.thumbnails` 的解析口径——**null（源没给）与空列表（给了但没
//      内容）语义不同**，不能归一成同一个值；
//   2. `jsThumbnailsToPreviewDocument`——venera 的纯 URL 数组转成
//      `ComicPreviewDocument`：下标 + 1 = 页码、续取时页码接着数、非 http(s) 丢弃、
//      游标空串归一成 null。
//
// `comic.loadThumbnails` 的运行期调用（`JsRuntimeOps.thumbnails`）依赖真引擎
// （`flutter_qjs` 原生库在测试环境不可用），所以只测它的纯函数部分与模型形态，
// 真实调用留给真机验证。

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/preview_adapter.dart';

JsComicDetail _detail(Map<String, Object?> js) => jsDetailFromMap(js);

void main() {
  group('JsComicDetail.thumbnails 解析', () {
    test('源没给 → null（不渲染预览区）', () {
      expect(_detail({'id': 'x', 'title': 't'}).thumbnails, isNull);
    });

    test('给了空数组 → 空列表（渲染「暂无预览」），不是 null', () {
      expect(_detail({'id': 'x', 'title': 't', 'thumbnails': <Object>[]})
          .thumbnails,
          const <String>[]);
    });

    test('正常 URL 列表原样保留顺序', () {
      final thumbnails = _detail({
        'id': 'x',
        'title': 't',
        'thumbnails': [
          'https://img.example.org/1.jpg',
          'https://img.example.org/2.jpg',
        ],
      }).thumbnails;
      expect(thumbnails,
          ['https://img.example.org/1.jpg', 'https://img.example.org/2.jpg']);
    });

    test('非字符串元素被字符串化保留（不做内容过滤，过滤交给适配层）', () {
      final thumbnails = _detail({
        'id': 'x',
        'title': 't',
        'thumbnails': [
          'https://img.example.org/1.jpg',
          42,
          'https://img.example.org/2.jpg',
        ],
      }).thumbnails;
      // `_strList` 的口径是「每个元素 $e」——不在解析期做内容校验，因为
      // 「什么算有效 URL」是适配层（`jsThumbnailsToPreviewDocument`）的事。
      expect(thumbnails, [
        'https://img.example.org/1.jpg',
        '42',
        'https://img.example.org/2.jpg',
      ]);
      // 而适配层会把它丢掉（见下面的 group）。
      final document = jsThumbnailsToPreviewDocument(thumbnails!);
      expect(document.entries.map((e) => e.thumbnail.toString()), [
        'https://img.example.org/1.jpg',
        'https://img.example.org/2.jpg',
      ]);
    });
  });

  group('jsThumbnailsToPreviewDocument', () {
    test('下标 + 1 = 页码，thumbnail 与 target 都是该 URL', () {
      final document = jsThumbnailsToPreviewDocument(const [
        'https://img.example.org/a.jpg',
        'https://img.example.org/b.jpg',
      ]);
      expect(document.entries, hasLength(2));
      expect(document.entries[0].pageNumber, 1);
      expect(document.entries[1].pageNumber, 2);
      expect(document.entries[0].thumbnail,
          Uri.parse('https://img.example.org/a.jpg'));
      expect(document.entries[0].target,
          Uri.parse('https://img.example.org/a.jpg'));
    });

    test('venera 的 thumbnails 没有裁切信息 → crop 恒 null、sharedSheet 恒 false', () {
      final document = jsThumbnailsToPreviewDocument(const [
        'https://img.example.org/a.jpg',
      ]);
      expect(document.entries.single.crop, isNull);
      expect(document.entries.single.sharedSheet, isFalse);
    });

    test('续取时页码接着已取条数往下数（不重新从 1 开始）', () {
      final second = jsThumbnailsToPreviewDocument(
        const ['https://img.example.org/c.jpg', 'https://img.example.org/d.jpg'],
        startIndex: 2,
      );
      expect(second.entries.map((e) => e.pageNumber), [3, 4]);
    });

    test('next 游标原样带上；空串 / null 归一成 null', () {
      expect(
          jsThumbnailsToPreviewDocument(const [], next: '2').next,
          Uri.parse('2'));
      expect(jsThumbnailsToPreviewDocument(const [], next: '').next, isNull);
      expect(jsThumbnailsToPreviewDocument(const [], next: '  ').next, isNull);
      expect(jsThumbnailsToPreviewDocument(const []).next, isNull);
    });

    test('非 http(s) 的 URL 被丢弃，但页码保留原位置（不因丢弃而前移）', () {
      final document = jsThumbnailsToPreviewDocument(const [
        'https://img.example.org/ok.jpg',
        'data:image/png;base64,AAA',
        '/relative/path.jpg',
        '',
        '   ',
        'https://img.example.org/ok2.jpg',
      ]);
      // 两个可用项的原始下标是 0 和 5 → 页码 1 和 6。
      // 不能让它们变成 1、2：源的页序由源决定，丢一个坏 URL 不该让后面的页
      // 编号整体前移（点第 6 张应当打开源的第 6 页）。
      expect(document.entries.map((e) => e.pageNumber), [1, 6]);
      expect(document.entries.map((e) => e.thumbnail.toString()),
          ['https://img.example.org/ok.jpg', 'https://img.example.org/ok2.jpg']);
    });

    test('空批次 → 空 document（不崩）', () {
      final document = jsThumbnailsToPreviewDocument(const []);
      expect(document.entries, isEmpty);
      expect(document.next, isNull);
      expect(document.error, isNull);
    });
  });

  group('JsThumbnailsPage 形态', () {
    test('thumbnails 与 next 都能表达「还有下一页」与「到底了」', () {
      const more = JsThumbnailsPage(
          thumbnails: ['https://img.example.org/a.jpg'], next: '9');
      const end = JsThumbnailsPage(thumbnails: ['https://img.example.org/b.jpg']);
      expect(more.next, '9');
      expect(end.next, isNull);
    });
  });
}