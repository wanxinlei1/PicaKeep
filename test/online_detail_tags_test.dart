/// 120 号计划 §6.5：详情全量 tags 取数 / 拍平 / 批量补全的定向测试。
///
/// 覆盖：
/// - `flattenDetailTags` 纯函数：EH 去 namespace、NH 全桶拍平、JM 全量原样、
///   未知形态空、不修改入参；
/// - `resolveDetailTargetId` 纯函数：与 `loadComicInfo` 同口径的 target 规范化
///   （jm/nhentai/pixiv 前缀与链接、EH 链接校验、picacg/komiic 原样、非法 → null）；
/// - 默认分派在调用网络取数前已规范化 target（注入假网络取数，不联网）；
/// - `fetchOnlineDetailTags`：fetcher seam（只替换每源网络取数）、失败/异常/
///   超时 → null、未知源 → null、JS 默认分派（假运行时，不建引擎不联网）；
/// - `enrichOnlineFavoriteItemsWithDetailTags`：列表 tags 空/非空都被详情覆盖、
///   失败/空回退保留原值、取消停止并返回已处理部分、onProgress 次数、同 target
///   只请求一次、异常不外抛。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';

const String _jsKey = 'tagtest';
const String _jsSourceKey = 'custom_js_tagtest';

class _FakeJsHost extends JsEngineHost {
  _FakeJsHost(this.jsKey) : super(sourceKey: jsKey);

  final String jsKey;
  bool hasLoadInfo = true;
  Map<String, Object?> detail = const <String, Object?>{};
  final calls = <(String, List<Object?>)>[];

  @override
  bool hasPath(String globalName, String path) {
    if (path == 'comic.loadInfo') return hasLoadInfo;
    return false;
  }

  @override
  Object? callPath(
    String globalName,
    String path, [
    List<Object?> args = const <Object?>[],
  ]) {
    calls.add((path, List<Object?>.of(args)));
    if (path == 'comic.loadInfo') return detail;
    return <String, Object?>{};
  }
}

FavoriteItem _fav(String target, {List<String> tags = const ['list-tag']}) =>
    FavoriteItem(
      target: target,
      name: '作品-$target',
      coverPath: '',
      author: '',
      type: const FavoriteType(2),
      tags: List<String>.of(tags),
    );

void main() {
  // 120 §13：`fetchOnlineDetailTags` 的默认路径改为委托统一详情入口
  // （`fetchOnlineDetailInfo`），JS 默认分派用例会写/命中进程内缓存 → 每个用例
  // 前清空，避免跨用例串扰（例如前一个成功用例的缓存让后一个 null 用例直接命中）。
  setUp(clearOnlineDetailInfoCache);

  group('flattenDetailTags：详情页收藏口径（不是下载口径）', () {
    test('ehentai：分桶 Map 拍平；value 本身是裸标签（真实形态，不剥 namespace）', () {
      // 真实 `Gallery.tags` 的 value 已是裸标签（`eh_main_network.dart` 解析时
      // 已取 `split(':')[1]`）；namespace 只在桶 key 里，详情页收藏 `tags.values.expand`
      // 拍平即得。这里验证真实形态下不依赖 `_stripEhNamespace`。
      final raw = <String, List<String>>{
        'artist': ['foo'],
        'female': ['big breasts'],
      };
      expect(flattenDetailTags('ehentai', raw), ['foo', 'big breasts']);
      expect(flattenDetailTags('EHENTAI', raw), ['foo', 'big breasts']);
    });

    test('ehentai：仅兼容「value 带 namespace: 前缀」形态的兜底（真实值通常 no-op）', () {
      final raw = <String, List<String>>{
        'artist': ['foo', 'artist:bar'],
        'female': ['big breasts'],
      };
      expect(
        flattenDetailTags('ehentai', raw),
        ['foo', 'bar', 'big breasts'],
      );
      expect(
        flattenDetailTags('ehentai', ['artist:foo', 'other:bar', 'plain']),
        ['foo', 'bar', 'plain'],
      );
    });

    test('nhentai：全桶拍平（不是只取 Tags 桶）', () {
      final raw = <String, List<String>>{
        'Tags': ['big breasts', 'sole female'],
        'Artists': ['artist-x'],
        'Languages': ['english'],
        'Categories': ['manga'],
        'Parodies': ['original'],
        'Groups': ['group-y'],
        'Characters': ['char-z'],
      };
      expect(
        flattenDetailTags('nhentai', raw),
        [
          'big breasts',
          'sole female',
          'artist-x',
          'english',
          'manga',
          'original',
          'group-y',
          'char-z',
        ],
      );
    });

    test('jm：JmComicInfo.tags 全量原样（含页数/分类等非下载口径的元素）', () {
      expect(
        flattenDetailTags('jm', ['26P', '同人誌', '漢化', '100']),
        ['26P', '同人誌', '漢化', '100'],
      );
    });

    test('其它源列表原样复制：不 sanitize、不裁剪、返回新列表', () {
      final input = <String>['tag-a', ' 空格 ', 'tag-a'];
      final output = flattenDetailTags('pixiv', input);
      expect(output, ['tag-a', ' 空格 ', 'tag-a']);
      expect(identical(output, input), isFalse);
      output.add('mutated');
      expect(input, ['tag-a', ' 空格 ', 'tag-a']);
    });

    test('Map 的值为标量 / null 时按原样收集或跳过', () {
      expect(
        flattenDetailTags('komiic', <String, Object?>{
          'a': ['x'],
          'b': null,
          'c': 'y',
        }),
        ['x', 'y'],
      );
    });

    test('null / 数字 / 未知形态 → 空列表', () {
      expect(flattenDetailTags('jm', null), isEmpty);
      expect(flattenDetailTags('jm', 123), isEmpty);
      expect(flattenDetailTags('jm', <String, Object?>{}), isEmpty);
      expect(flattenDetailTags('jm', const <String>[]), isEmpty);
    });
  });

  group('resolveDetailTargetId：与 loadComicInfo 同口径的 target 规范化', () {
    test('jm / nhentai：裸数字与历史前缀形态都提取为纯数字', () {
      expect(resolveDetailTargetId('jm', '123456'), '123456');
      expect(resolveDetailTargetId('jm', 'jm123456'), '123456');
      expect(resolveDetailTargetId('jm', '  jm123456  '), '123456');
      expect(resolveDetailTargetId('JM', 'jm123456'), '123456');
      expect(resolveDetailTargetId('nhentai', '123456'), '123456');
      expect(resolveDetailTargetId('nhentai', 'nhentai123456'), '123456');
      expect(resolveDetailTargetId('NHENTAI', 'nhentai123456'), '123456');
    });

    test('pixiv：裸数字 / pixiv 前缀（大小写不敏感）/ artworks 链接（含语言段与锚点）',
        () {
      expect(resolveDetailTargetId('pixiv', '123'), '123');
      expect(resolveDetailTargetId('pixiv', 'pixiv123'), '123');
      expect(resolveDetailTargetId('pixiv', 'PIXIV123'), '123');
      expect(resolveDetailTargetId('pixiv', 'https://www.pixiv.net/artworks/123'),
          '123');
      expect(
        resolveDetailTargetId(
            'pixiv', 'https://www.pixiv.net/en/artworks/123#1'),
        '123',
      );
      expect(
        resolveDetailTargetId(
            'PIXIV', 'https://www.pixiv.net/en/artworks/123#1'),
        '123',
      );
    });

    test('ehentai：完整画廊链接原样保留；缺域名 / 非白名单 / 非画廊链接 → null', () {
      const link = 'https://e-hentai.org/g/220980/abc123def/';
      expect(resolveDetailTargetId('ehentai', link), link);
      expect(resolveDetailTargetId('EHENTAI', '  $link  '), link);
      expect(resolveDetailTargetId('ehentai', 'exhentai.org/g/1/abc/'), isNull);
      expect(resolveDetailTargetId('ehentai', '220980-abc123def'), isNull);
      expect(resolveDetailTargetId('ehentai', 'https://www.pixiv.net/artworks/123'),
          isNull);
      expect(resolveDetailTargetId('ehentai', 'https://e-hentai.org/'), isNull);
    });

    test('picacg / komiic：原样（仅去首尾空白，与 loadComicInfo 一样不 extract）', () {
      expect(resolveDetailTargetId('picacg', '65bc0e1c'), '65bc0e1c');
      expect(resolveDetailTargetId('komiic', '12345'), '12345');
      expect(resolveDetailTargetId('komiic', '  12345 '), '12345');
    });

    test('非法形态返回 null（调用方不得发请求）；JS / 未知源原样', () {
      expect(resolveDetailTargetId('jm', 'abc'), isNull);
      expect(resolveDetailTargetId('jm', 'jm'), isNull);
      expect(resolveDetailTargetId('jm', 'jm-123'), isNull);
      expect(resolveDetailTargetId('nhentai', '1.5'), isNull);
      expect(resolveDetailTargetId('pixiv', 'not-a-pixiv'), isNull);
      expect(resolveDetailTargetId('pixiv', 'https://www.pixiv.net/users/123'),
          isNull);
      expect(resolveDetailTargetId('jm', '   '), isNull);
      expect(
        resolveDetailTargetId('custom_js_wnacg', 'js:custom_js_wnacg:work-7'),
        'js:custom_js_wnacg:work-7',
      );
      expect(resolveDetailTargetId('unknown', 'raw'), 'raw');
    });
  });

  group('默认分派：内置 6 源在调用网络取数前已规范化 target（不联网）', () {
    test('jm / nhentai / pixiv / ehentai 收到规范化后的 id / 链接；picacg/komiic 原样',
        () async {
      final calls = <(String, String)>[];
      Future<List<String>?> fake(String sourceKey, String target) async {
        calls.add((sourceKey, target));
        return ['详情-$target'];
      }

      expect(
        await fetchOnlineDetailTagsDefaultDispatch(
          sourceKey: 'jm',
          target: 'jm123',
          builtInNetworkFetcher: fake,
        ),
        ['详情-123'],
      );
      await fetchOnlineDetailTagsDefaultDispatch(
        sourceKey: 'nhentai',
        target: 'nhentai456',
        builtInNetworkFetcher: fake,
      );
      await fetchOnlineDetailTagsDefaultDispatch(
        sourceKey: 'pixiv',
        target: 'https://www.pixiv.net/en/artworks/789#1',
        builtInNetworkFetcher: fake,
      );
      await fetchOnlineDetailTagsDefaultDispatch(
        sourceKey: 'ehentai',
        target: 'https://e-hentai.org/g/220980/abc123def/',
        builtInNetworkFetcher: fake,
      );
      await fetchOnlineDetailTagsDefaultDispatch(
        sourceKey: 'picacg',
        target: '65bc0e1c',
        builtInNetworkFetcher: fake,
      );
      await fetchOnlineDetailTagsDefaultDispatch(
        sourceKey: 'komiic',
        target: '12345',
        builtInNetworkFetcher: fake,
      );
      expect(calls, [
        ('jm', '123'),
        ('nhentai', '456'),
        ('pixiv', '789'),
        ('ehentai', 'https://e-hentai.org/g/220980/abc123def/'),
        ('picacg', '65bc0e1c'),
        ('komiic', '12345'),
      ]);
    });

    test('非法 target：规范化失败直接返回 null，不调用网络取数（不发请求）', () async {
      var called = false;
      Future<List<String>?> fake(String sourceKey, String target) async {
        called = true;
        return ['x'];
      }

      expect(
        await fetchOnlineDetailTagsDefaultDispatch(
          sourceKey: 'jm',
          target: 'jm-abc',
          builtInNetworkFetcher: fake,
        ),
        isNull,
      );
      expect(
        await fetchOnlineDetailTagsDefaultDispatch(
          sourceKey: 'nhentai',
          target: 'nhentai-abc',
          builtInNetworkFetcher: fake,
        ),
        isNull,
      );
      expect(
        await fetchOnlineDetailTagsDefaultDispatch(
          sourceKey: 'pixiv',
          target: 'not-a-pixiv',
          builtInNetworkFetcher: fake,
        ),
        isNull,
      );
      expect(
        await fetchOnlineDetailTagsDefaultDispatch(
          sourceKey: 'ehentai',
          target: '220980-abc123def',
          builtInNetworkFetcher: fake,
        ),
        isNull,
      );
      expect(called, isFalse);
    });

    test('fetchOnlineDetailTags 默认分派遇非法 target → null（不触发真实网络）', () async {
      expect(
        await fetchOnlineDetailTags(sourceKey: 'jm', target: 'jm-abc'),
        isNull,
      );
      expect(
        await fetchOnlineDetailTags(sourceKey: 'ehentai', target: 'gid-token'),
        isNull,
      );
      expect(
        await fetchOnlineDetailTags(sourceKey: 'pixiv', target: 'not-a-pixiv'),
        isNull,
      );
    });
  });

  group('fetchOnlineDetailTags：fetcher seam 与失败语义', () {
    test('fetcher 收到 sourceKey + target，返回值原样透传', () async {
      final calls = <(String, String)>[];
      final tags = await fetchOnlineDetailTags(
        sourceKey: 'jm',
        target: '1466163',
        fetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return ['详情A', '详情B'];
        },
      );
      expect(tags, ['详情A', '详情B']);
      expect(calls, [('jm', '1466163')]);
    });

    test('fetcher 返回 null → null；返回空列表 → 空列表（enrich 再判失败）',
        () async {
      expect(
        await fetchOnlineDetailTags(
          sourceKey: 'jm',
          target: '1',
          fetcher: (_, __) async => null,
        ),
        isNull,
      );
      expect(
        await fetchOnlineDetailTags(
          sourceKey: 'jm',
          target: '1',
          fetcher: (_, __) async => const <String>[],
        ),
        isEmpty,
      );
    });

    test('fetcher 抛异常 → null（不外抛）', () async {
      final tags = await fetchOnlineDetailTags(
        sourceKey: 'jm',
        target: '1',
        fetcher: (_, __) async => throw StateError('boom'),
      );
      expect(tags, isNull);
    });

    test('fetcher 同步抛异常 → null（不外抛）', () async {
      final tags = await fetchOnlineDetailTags(
        sourceKey: 'jm',
        target: '1',
        fetcher: (_, __) => throw StateError('sync boom'),
      );
      expect(tags, isNull);
    });

    test('空 sourceKey / 空 target → null，且不调用 fetcher', () async {
      var called = false;
      Future<List<String>?> fetcher(String s, String t) async {
        called = true;
        return ['x'];
      }

      expect(
        await fetchOnlineDetailTags(
            sourceKey: '  ', target: '1', fetcher: fetcher),
        isNull,
      );
      expect(
        await fetchOnlineDetailTags(
            sourceKey: 'jm', target: '  ', fetcher: fetcher),
        isNull,
      );
      expect(called, isFalse);
    });

    test('未知源（无 fetcher，默认分派）→ null', () async {
      expect(
        await fetchOnlineDetailTags(
          sourceKey: 'custom_declarative',
          target: '1',
        ),
        isNull,
      );
      expect(
        await fetchOnlineDetailTags(sourceKey: 'unknown-source', target: '1'),
        isNull,
      );
    });

    test('JS 默认分派：假运行时 detail → 拍平后的 tags（含 Map 分桶）', () async {
      final host = _FakeJsHost(_jsKey)
        ..detail = <String, Object?>{
          'id': 'work-7',
          'title': 'JS 标题',
          'tags': <String, Object?>{
            '頁數': ['26P'],
            '分類': ['同人誌'],
            '標籤': ['漢化', '無修正'],
          },
        };
      final runtime = JsSourceRuntime(
        record: JsSourceRecord(
          key: _jsKey,
          name: 'tags 测试源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
        ),
        host: host,
        store: JsSourceStore(Directory(p.join(
            Directory.systemTemp.path, 'pk_online_detail_tags_store_$_jsKey'))),
      );
      JsSources.runtimes[_jsKey] = runtime;
      addTearDown(() {
        JsSources.runtimes.remove(_jsKey);
        disposeBudget(_jsKey);
      });

      final tags = await fetchOnlineDetailTags(
        sourceKey: _jsSourceKey,
        // 收藏 target 是 `js:custom_js_<key>:<id>` 包装；应剥出裸作品 id。
        target: 'js:$_jsSourceKey:work-7',
      );
      expect(tags, ['26P', '同人誌', '漢化', '無修正']);
      expect(host.calls.single.$1, 'comic.loadInfo');
      expect(host.calls.single.$2, ['work-7']);
    });

    test('JS 默认分派：源未实现 comic.loadInfo → null', () async {
      final host = _FakeJsHost(_jsKey)..hasLoadInfo = false;
      final runtime = JsSourceRuntime(
        record: JsSourceRecord(
          key: _jsKey,
          name: 'tags 测试源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
        ),
        host: host,
        store: JsSourceStore(Directory(p.join(
            Directory.systemTemp.path, 'pk_online_detail_tags_store_$_jsKey'))),
      );
      JsSources.runtimes[_jsKey] = runtime;
      addTearDown(() {
        JsSources.runtimes.remove(_jsKey);
        disposeBudget(_jsKey);
      });

      expect(
        await fetchOnlineDetailTags(
          sourceKey: _jsSourceKey,
          target: 'work-7',
        ),
        isNull,
      );
      expect(host.calls, isEmpty, reason: '没有 loadInfo 时不应发调用');
    });
  });

  // 超时用 testWidgets 自带的 FakeAsync 推进 15s 的 `.timeout`（不直接引用
  // 传递依赖 `fake_async`，见 `migration_notification_controller_test.dart` 约定）。
  testWidgets('fetchOnlineDetailTags：超过 15 秒 → null', (tester) async {
    var done = false;
    List<String>? result;
    final uncompletable = Completer<List<String>?>();
    fetchOnlineDetailTags(
      sourceKey: 'jm',
      target: '1',
      fetcher: (_, __) => uncompletable.future,
    ).then((value) {
      result = value;
      done = true;
    });

    await tester.pump(const Duration(seconds: 14));
    expect(done, isFalse, reason: '14 秒时未超时');
    await tester.pump(const Duration(seconds: 2));
    expect(done, isTrue, reason: '超过 15 秒后超时应返回');
    expect(result, isNull);
  });

  group('enrichOnlineFavoriteItemsWithDetailTags', () {
    test('列表 tags 为空/非空都被详情覆盖（用户拍板：全源一律详情为准）', () async {
      final items = [
        _fav('1', tags: ['列表旧标签']),
        _fav('2', tags: const <String>[]),
      ];
      final calls = <(String, String)>[];
      final progress = <(int, int)>[];
      final result = await enrichOnlineFavoriteItemsWithDetailTags(
        sourceKey: 'jm',
        items: items,
        onProgress: (completed, total) => progress.add((completed, total)),
        fetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return ['详情-$target', '共有的'];
        },
      );

      expect(result.cancelled, isFalse);
      expect(result.detailOk, 2);
      expect(result.detailFailed, 0);
      expect(result.items, items, reason: '返回同一批已处理的条目对象');
      expect(items[0].tags, ['详情-1', '共有的']);
      expect(items[1].tags, ['详情-2', '共有的']);
      expect(calls, [('jm', '1'), ('jm', '2')]);
      expect(progress, [(0, 2), (1, 2), (2, 2)]);
    });

    test('详情失败（null）或返回空 → 保留原 tags，其余条目不回滚', () async {
      final items = [
        _fav('1', tags: ['原1']),
        _fav('2', tags: ['原2']),
        _fav('3', tags: ['原3']),
      ];
      final result = await enrichOnlineFavoriteItemsWithDetailTags(
        sourceKey: 'jm',
        items: items,
        fetcher: (_, target) async {
          switch (target) {
            case '1':
              return null;
            case '2':
              return <String>[];
            default:
              return ['新3'];
          }
        },
      );
      expect(result.detailOk, 1);
      expect(result.detailFailed, 2);
      expect(result.cancelled, isFalse);
      expect(items[0].tags, ['原1']);
      expect(items[1].tags, ['原2']);
      expect(items[2].tags, ['新3']);
    });

    test('fetcher 抛异常 → 该条回退原 tags，不中断后续条目', () async {
      final items = [_fav('1', tags: ['原1']), _fav('2', tags: ['原2'])];
      final result = await enrichOnlineFavoriteItemsWithDetailTags(
        sourceKey: 'jm',
        items: items,
        fetcher: (_, target) async {
          if (target == '1') throw StateError('boom');
          return ['新2'];
        },
      );
      expect(result.detailOk, 1);
      expect(result.detailFailed, 1);
      expect(items[0].tags, ['原1']);
      expect(items[1].tags, ['新2']);
    });

    test('取消：处理完当前条后停止，返回已处理部分且不再请求', () async {
      final items = [_fav('1'), _fav('2'), _fav('3')];
      final calls = <String>[];
      final progress = <(int, int)>[];
      var cancelChecks = 0;
      final result = await enrichOnlineFavoriteItemsWithDetailTags(
        sourceKey: 'jm',
        items: items,
        onProgress: (completed, total) => progress.add((completed, total)),
        // 第 1 次检查（处理第 1 条前）为 false；第 2 次（第 2 条前）为 true。
        isCancelled: () => ++cancelChecks > 1,
        fetcher: (_, target) async {
          calls.add(target);
          return ['详情-$target'];
        },
      );
      expect(result.cancelled, isTrue);
      expect(result.items.map((item) => item.target), ['1']);
      expect(result.detailOk, 1);
      expect(result.detailFailed, 0);
      expect(calls, ['1']);
      expect(items[0].tags, ['详情-1']);
      expect(items[1].tags, ['list-tag'], reason: '未处理的条目保持原 tags');
      expect(progress, [(0, 3), (1, 3)]);
    });

    test('开始前即取消：不发请求、items 为空、onProgress 仅 (0,total)', () async {
      final items = [_fav('1'), _fav('2')];
      final progress = <(int, int)>[];
      var called = false;
      final result = await enrichOnlineFavoriteItemsWithDetailTags(
        sourceKey: 'jm',
        items: items,
        onProgress: (completed, total) => progress.add((completed, total)),
        isCancelled: () => true,
        fetcher: (_, __) async {
          called = true;
          return ['x'];
        },
      );
      expect(called, isFalse);
      expect(result.cancelled, isTrue);
      expect(result.items, isEmpty);
      expect(result.detailOk, 0);
      expect(result.detailFailed, 0);
      expect(progress, [(0, 2)]);
      expect(items[0].tags, ['list-tag']);
    });

    test('同 target 只请求一次（调用方先去重；这里再兜一层）', () async {
      final items = [
        _fav('1', tags: ['a']),
        _fav('1', tags: ['b']),
      ];
      final calls = <String>[];
      final result = await enrichOnlineFavoriteItemsWithDetailTags(
        sourceKey: 'jm',
        items: items,
        fetcher: (_, target) async {
          calls.add(target);
          return ['详情-1'];
        },
      );
      expect(calls, ['1']);
      expect(result.detailOk, 2);
      expect(result.detailFailed, 0);
      expect(items[0].tags, ['详情-1']);
      expect(items[1].tags, ['详情-1']);
    });

    test('空列表：不发请求、进度 (0,0)', () async {
      final progress = <(int, int)>[];
      final result = await enrichOnlineFavoriteItemsWithDetailTags(
        sourceKey: 'jm',
        items: const <FavoriteItem>[],
        onProgress: (completed, total) => progress.add((completed, total)),
        fetcher: (_, __) async => ['x'],
      );
      expect(result.items, isEmpty);
      expect(result.detailOk, 0);
      expect(result.detailFailed, 0);
      expect(result.cancelled, isFalse);
      expect(progress, [(0, 0)]);
    });
  });
}
