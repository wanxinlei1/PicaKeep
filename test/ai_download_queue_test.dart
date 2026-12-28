import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/app.dart';

import 'support/cover_lifecycle_fixture.dart';

AiResultItem _item(String source, String id) => AiResultItem(
      id: id,
      title: 'title-$id',
      author: 'author',
      coverUrl: '',
      source: source,
      tags: const [],
      availability: const {},
    );

void main() {
  late Directory tempDir;

  setUpAll(() {
    configureCoverLifecycleSqlite();
    tempDir = Directory.systemTemp.createTempSync('ai_download_queue_test');
    App.dataPath = tempDir.path;
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    tempDir.deleteSync(recursive: true);
  });

  setUp(() async {
    await AiDownloadQueue.instance.clear();
  });

  group('AiDownloadQueue.addItems 过滤非法 source', () {
    test('source 非法或为空的条目不会入队，且计入跳过数', () async {
      final skipped = await AiDownloadQueue.instance.addItems([
        _item('picacg', '1'),
        _item('', '2'),
        _item('not-a-source', '3'),
      ]);

      expect(skipped, 2);
      expect(AiDownloadQueue.instance.items.length, 1);
      expect(AiDownloadQueue.instance.items.single.source, 'picacg');
    });

    test('合法 source 全部正常入队，跳过数为 0', () async {
      final skipped = await AiDownloadQueue.instance.addItems([
        _item('picacg', '1'),
        _item('jm', '2'),
        _item('ehentai', '3'),
        _item('nhentai', '4'),
      ]);

      expect(skipped, 0);
      expect(AiDownloadQueue.instance.items.length, 4);
    });

    test('重复的 source:id 组合会被去重跳过', () async {
      await AiDownloadQueue.instance.addItems([_item('picacg', '1')]);
      final skipped = await AiDownloadQueue.instance.addItems([
        _item('picacg', '1'),
        _item('picacg', '2'),
      ]);

      expect(skipped, 1);
      expect(AiDownloadQueue.instance.items.length, 2);
    });
  });

  group('AiDownloadQueue.removeAll 批量移除', () {
    test('批量移除选中条目，未选中条目保留', () async {
      await AiDownloadQueue.instance.addItems([
        _item('picacg', '1'),
        _item('jm', '2'),
        _item('ehentai', '3'),
      ]);

      await AiDownloadQueue.instance.removeAll([
        _item('picacg', '1'),
        _item('ehentai', '3'),
      ]);

      expect(AiDownloadQueue.instance.items.length, 1);
      expect(AiDownloadQueue.instance.items.single.source, 'jm');
    });

    test('空列表调用不触发保存/通知，队列不变', () async {
      await AiDownloadQueue.instance.addItems([_item('picacg', '1')]);
      await AiDownloadQueue.instance.removeAll([]);
      expect(AiDownloadQueue.instance.items.length, 1);
    });

    test('传入队列中不存在的条目不影响现有条目', () async {
      await AiDownloadQueue.instance.addItems([_item('picacg', '1')]);
      await AiDownloadQueue.instance.removeAll([_item('jm', '999')]);
      expect(AiDownloadQueue.instance.items.length, 1);
    });
  });

  test('保存时复用 AiResultItem.toJson，文件形状保持七个规范字段', () async {
    await AiDownloadQueue.instance.addItems([
      const AiResultItem(
        id: 'persisted-id',
        title: '持久化条目',
        author: '作者',
        coverUrl: '',
        source: 'nhentai',
        tags: ['fixture'],
        availability: {'remoteDownloaded': true},
      ),
    ]);

    final file = File(
      '${tempDir.path}${Platform.pathSeparator}ai_download_queue.json',
    );
    final stored = jsonDecode(await file.readAsString()) as List;
    final item = stored.single as Map;
    expect(
        item.keys,
        containsAll(<String>[
          'id',
          'title',
          'author',
          'coverUrl',
          'source',
          'tags',
          'availability',
        ]));
    expect(item['id'], 'persisted-id');
    expect(item['availability'], {'remoteDownloaded': true});
  });

  group('125 · startDownloadWithReason / startAll 反馈契约', () {
    test('白名单外来源 → ok=false 且带原因；startDownload 仍返回 false', () async {
      final item = _item('custom_js_demo', '1');

      final result =
          await AiDownloadQueue.instance.startDownloadWithReason(item);
      expect(result.ok, isFalse);
      expect(result.error, '不支持的来源: custom_js_demo');

      final ok = await AiDownloadQueue.instance.startDownload(item);
      expect(ok, isFalse);
      expect(AiDownloadQueue.instance.items, isEmpty);
    });

    test('空队列 startAll 返回 (0, 0)', () async {
      final result = await AiDownloadQueue.instance.startAll();
      expect(result.ok, 0);
      expect(result.failed, 0);
    });
  });
}
