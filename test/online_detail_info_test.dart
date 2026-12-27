/// 120 §13 P0-1：统一详情全信息入口 `online_detail_info.dart` 的定向测试。
///
/// 不联网：缓存 / 单飞 / TTL / 容量 / 映射函数都用注入的 `infoFetcher` 或纯构造；
/// 默认取数的「非法 target 不发请求」「未知源返回 null」只验证提前返回行为；
/// `fetchOnlineDetailTags` 的默认路径用假 JS 运行时（不建引擎）验证空 tags 语义。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';

const String _ehLink = 'https://e-hentai.org/g/220980/abc123def/';

OnlineDetailInfo _dto(
  String target, {
  String sourceKey = 'jm',
  List<String> tags = const ['详情标签'],
  String? title,
  String? author,
  String? coverPath,
}) =>
    OnlineDetailInfo(
      sourceKey: sourceKey,
      target: onlineDetailCanonicalTarget(sourceKey, target) ?? target,
      tags: tags,
      fetchedAt: DateTime(2026, 12, 20, 12),
      title: title,
      author: author,
      coverPath: coverPath,
    );

JmComicInfo _jmInfo({
  String id = '123',
  String title = 'JM标题',
  List<String> authors = const ['作者A', '作者B'],
  List<String> tags = const ['全量标签1', '全量标签2'],
  List<String> categoryTags = const ['列表分类'],
  String coverUrl = 'https://cdn.example.com/jm-cover.jpg',
}) =>
    JmComicInfo(
      id: id,
      title: title,
      authors: authors,
      description: '',
      likes: 0,
      views: 0,
      comments: 0,
      tags: tags,
      works: const [],
      actors: const [],
      series: const {},
      epNames: const [],
      isFavourite: false,
      isLiked: false,
      coverUrl: coverUrl,
      relatedComics: const [],
      categoryTags: categoryTags,
    );

PicacgComicItem _picacgInfo({
  String id = 'p1',
  String title = 'Picacg标题',
  String author = 'Picacg作者',
  String path = 'https://img.example.com/p.jpg',
  List<String> tags = const ['P标签1', 'P标签2'],
}) =>
    PicacgComicItem(
      id: id,
      title: title,
      author: author,
      likes: 0,
      path: path,
      tags: tags,
      creator: const PicacgProfile(
        id: '',
        avatarUrl: '',
        email: '',
        exp: 0,
        level: 0,
        name: '',
        title: '',
      ),
      detailDescription: '',
      chineseTeam: '',
      categories: const [],
      comments: 0,
      isLiked: false,
      isFavourite: false,
      epsCount: 0,
      pagesCount: 0,
      updatedAt: '',
      eps: const [],
      recommendation: const [],
    );

Gallery _ehGallery({
  String title = 'EH标题',
  String uploader = '上传者X',
  String coverPath = 'https://img.example.com/eh.jpg',
  String link = _ehLink,
  Map<String, List<String>> tags = const {
    'artist': ['画师A', '画师B'],
    'female': ['标签1'],
  },
}) =>
    Gallery(
      title,
      'manga',
      '',
      uploader,
      0,
      null,
      coverPath,
      tags,
      const [],
      null,
      false,
      link,
      '99',
      20,
      const [],
      'jpg',
      100,
      'EH副标题',
    );

NhentaiComic _nhComic({
  String id = '456',
  String title = 'NH标题',
  String cover = 'https://img.example.com/nh.jpg',
  Map<String, List<String>> tags = const {
    'Artists': ['画师A', '画师B'],
    'Tags': ['标签1', '标签2'],
    'Languages': ['english'],
  },
}) =>
    NhentaiComic(id, title, '副标题', cover, tags, false, const [], const [], '');

KomiicComicInfo _komiicInfo({
  String id = 'k1',
  String title = 'Komiic标题',
  String coverUrl = 'https://img.example.com/k.jpg',
  List<String> authors = const ['K作者A', 'K作者B'],
  List<String> tags = const ['K标签1'],
}) =>
    KomiicComicInfo(
      id: id,
      title: title,
      coverUrl: coverUrl,
      authors: authors,
      tags: tags,
      description: '',
      status: '',
      year: '',
      updateTime: '',
      views: 0,
      monthViews: 0,
      favoriteCount: 0,
      chapters: const [],
      recommendations: const [],
    );

PixivComicInfo _pixivInfo({
  String id = '789',
  String title = 'Pixiv标题',
  String author = 'Pixiv作者',
  String coverUrl = 'https://img.example.com/px.jpg',
  List<String> tags = const ['P标签'],
}) =>
    PixivComicInfo(
      id: id,
      title: title,
      author: author,
      authorId: '1',
      coverUrl: coverUrl,
      tags: tags,
      description: '',
      pageCount: 1,
      illustType: 0,
      likeCount: 0,
      viewCount: 0,
      width: 1,
      height: 1,
      isOriginal: false,
      createDate: '',
      uploadDate: '',
      userId: '1',
    );

class _FakeJsHost extends JsEngineHost {
  _FakeJsHost(this.jsKey) : super(sourceKey: jsKey);

  final String jsKey;
  Map<String, Object?> detail = const <String, Object?>{};
  final calls = <(String, List<Object?>)>[];

  @override
  bool hasPath(String globalName, String path) {
    if (path == 'comic.loadInfo') return true;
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

JsSourceRuntime _fakeJsRuntime(String jsKey, _FakeJsHost host) =>
    JsSourceRuntime(
      record: JsSourceRecord(
        key: jsKey,
        name: 'detail-info 测试源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: host,
      store: JsSourceStore(Directory(
          p.join(Directory.systemTemp.path, 'pk_online_detail_info_store_$jsKey'))),
    );

void main() {
  setUp(clearOnlineDetailInfoCache);

  group('onlineDetailCanonicalTarget：内置 6 源 target 规范化', () {
    test('jm / nhentai / pixiv：历史前缀与裸数字同口径', () {
      expect(onlineDetailCanonicalTarget('jm', 'jm123'), '123');
      expect(onlineDetailCanonicalTarget('jm', '123'), '123');
      expect(onlineDetailCanonicalTarget('jm', ' 123 '), '123');
      expect(onlineDetailCanonicalTarget('nhentai', 'nhentai456'), '456');
      expect(onlineDetailCanonicalTarget('nhentai', '456'), '456');
      expect(onlineDetailCanonicalTarget('pixiv', 'pixiv789'), '789');
      expect(onlineDetailCanonicalTarget('pixiv', '789'), '789');
      expect(
        onlineDetailCanonicalTarget(
            'pixiv', 'https://www.pixiv.net/en/artworks/789#1'),
        '789',
      );
    });

    test('ehentai：完整画廊链接原样；gid-token/非法 → null', () {
      expect(onlineDetailCanonicalTarget('ehentai', _ehLink), _ehLink);
      expect(onlineDetailCanonicalTarget('ehentai', '220980-abc123def'), isNull);
      expect(onlineDetailCanonicalTarget('ehentai', 'gid-token'), isNull);
      expect(
        onlineDetailCanonicalTarget('ehentai', 'https://example.com/g/1/abc'),
        isNull,
      );
    });

    test('picacg / komiic 原样 trim；空 target → null；sourceKey 大小写不敏感', () {
      expect(onlineDetailCanonicalTarget('picacg', ' abc '), 'abc');
      expect(onlineDetailCanonicalTarget('komiic', '12345'), '12345');
      expect(onlineDetailCanonicalTarget('picacg', '   '), isNull);
      expect(onlineDetailCanonicalTarget('JM', 'jm123'), '123');
      expect(onlineDetailCanonicalTarget('', '123'), isNull);
    });
  });

  group('onlineDetailCacheKey：sourceKey 段小写 + canonical target', () {
    test('jm 包装/裸 id 同 key；pixiv 链接同 key；canonical null → null', () {
      expect(onlineDetailCacheKey('jm', 'jm123'), 'jm|123');
      expect(onlineDetailCacheKey('jm', '123'), 'jm|123');
      expect(onlineDetailCacheKey('JM', 'jm123'), 'jm|123');
      expect(onlineDetailCacheKey('pixiv', 'pixiv789'), 'pixiv|789');
      expect(
        onlineDetailCacheKey(
            'pixiv', 'https://www.pixiv.net/en/artworks/789#1'),
        'pixiv|789',
      );
      expect(onlineDetailCacheKey('ehentai', '220980-abc'), isNull);
      expect(onlineDetailCacheKey('jm', '   '), isNull);
    });

    test('JS：包装 target 与裸 id 同 canonical 与 key；保留 jsKey 大小写、source 段小写', () {
      expect(
        onlineDetailCanonicalTarget('custom_js_x', 'js:custom_js_x:123'),
        'js:custom_js_x:123',
      );
      expect(onlineDetailCanonicalTarget('custom_js_x', '123'),
          'js:custom_js_x:123');
      expect(
        onlineDetailCacheKey('custom_js_x', 'js:custom_js_x:123'),
        'custom_js_x|js:custom_js_x:123',
      );
      expect(
        onlineDetailCacheKey('custom_js_x', '123'),
        'custom_js_x|js:custom_js_x:123',
      );
      // sourceKey 段小写，但 JS canonical target 保留传入 sourceKey 原大小写。
      expect(onlineDetailCanonicalTarget('custom_js_Wnacg', '9'),
          'js:custom_js_Wnacg:9');
      expect(onlineDetailCacheKey('custom_js_Wnacg', '9'),
          'custom_js_wnacg|js:custom_js_Wnacg:9');
      expect(onlineDetailCacheKey('custom_js_Wnacg', 'js:custom_js_Wnacg:9'),
          'custom_js_wnacg|js:custom_js_Wnacg:9');
    });

    test('JS：含冒号的作品 id 保留；空 id → null', () {
      const urlId = 'https://example.com/a:b?x=1:2';
      final canonical =
          onlineDetailCanonicalTarget('custom_js_x', 'js:custom_js_x:$urlId');
      expect(canonical, 'js:custom_js_x:$urlId');
      expect(onlineDetailCanonicalTarget('custom_js_x', urlId),
          'js:custom_js_x:$urlId');
      expect(onlineDetailCanonicalTarget('custom_js_x', '  '), isNull);
    });

    test('JS：残缺包装（js:custom_js_x: / 无冒号）显式拒绝 → null（N3 决策）', () {
      // `comicIdOfTarget` 对残缺包装会原样返回；canonical 不能把它再包一层
      // （否则会拼出 `js:custom_js_x:js:custom_js_x:` 这样的双包装 key）。
      expect(onlineDetailCanonicalTarget('custom_js_x', 'js:custom_js_x:'),
          isNull);
      expect(onlineDetailCanonicalTarget('custom_js_x', 'js:custom_js_x'),
          isNull);
      expect(onlineDetailCacheKey('custom_js_x', 'js:custom_js_x:'), isNull);
      expect(onlineDetailCacheKey('custom_js_x', 'js:custom_js_x'), isNull);
    });

    test('未知源：canonical 原样 trim、key 为 unknown|raw（但不入缓存）', () {
      expect(onlineDetailCanonicalTarget('unknown-source', ' raw '), 'raw');
      expect(onlineDetailCacheKey('unknown-source', ' raw '),
          'unknown-source|raw');
      expect(onlineDetailCacheKey('', 'raw'), isNull);
    });
  });

  group('putOnlineDetailInfo / fetchOnlineDetailInfo：缓存读写', () {
    test('put 非空 tags → 入缓存；fetch 命中（fetcher 0 次）且 size 正确', () async {
      var calls = 0;
      final info = _dto('123', tags: ['缓存A', '缓存B'], title: '标题');
      expect(putOnlineDetailInfo(info), isTrue);
      expect(onlineDetailInfoCacheSize, 1);

      final got = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: 'jm123',
        infoFetcher: (_, __) async {
          calls++;
          return null;
        },
      );
      expect(identical(got, info), isTrue);
      expect(calls, 0);
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('put 空 tags → false 不缓存；fetch 不因此返回空 DTO', () async {
      expect(putOnlineDetailInfo(_dto('123', tags: const [])), isFalse);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('put 未知源 → false 不缓存（只接受内置 6 源或 JS 源）', () async {
      expect(
        putOnlineDetailInfo(
            _dto('1', sourceKey: 'unknown-source', tags: const ['x'])),
        isFalse,
      );
      expect(
        putOnlineDetailInfo(
            _dto('1', sourceKey: 'custom_declarative', tags: const ['x'])),
        isFalse,
      );
      expect(onlineDetailInfoCacheSize, 0);

      // JS 源可入缓存。
      expect(
        putOnlineDetailInfo(
            _dto('9', sourceKey: 'custom_js_x', tags: const ['x'])),
        isTrue,
      );
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('put 目标不可规范化（canonical null）→ false 不缓存', () async {
      final bad = OnlineDetailInfo(
        sourceKey: 'jm',
        target: 'jm-abc',
        tags: const ['x'],
        fetchedAt: DateTime(2026, 12, 20),
      );
      expect(putOnlineDetailInfo(bad), isFalse);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('fetcher 返回 null → fetch 返回 null、不缓存、第二次仍调 fetcher', () async {
      var calls = 0;
      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls++;
        expect(sourceKey, 'jm');
        expect(target, 'jm123');
        return null;
      }

      expect(
        await fetchOnlineDetailInfo(
            sourceKey: 'jm', target: 'jm123', infoFetcher: fetcher),
        isNull,
      );
      expect(onlineDetailInfoCacheSize, 0);
      expect(
        await fetchOnlineDetailInfo(
            sourceKey: 'jm', target: 'jm123', infoFetcher: fetcher),
        isNull,
      );
      expect(calls, 2);
    });

    test('空 tags 的 DTO（非 null）→ 返回该 DTO、不缓存、第二次仍调 fetcher', () async {
      var calls = 0;
      final empty = _dto('123', tags: const [], title: '只有标题', author: '只有作者');
      Future<OnlineDetailInfo?> fetcher(String sourceKey, String target) async {
        calls++;
        return empty;
      }

      final first = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher);
      expect(identical(first, empty), isTrue);
      expect(first!.tags, isEmpty);
      expect(first.title, '只有标题');
      expect(onlineDetailInfoCacheSize, 0);

      final second = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: 'jm123', infoFetcher: fetcher);
      expect(identical(second, empty), isTrue);
      expect(calls, 2);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('fetcher 抛异常 → null、不抛、不缓存', () async {
      var calls = 0;
      final result = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) async {
          calls++;
          throw StateError('boom');
        },
      );
      expect(result, isNull);
      expect(calls, 1);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('fetcher 同步抛异常 → null、不抛', () async {
      final result = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) => throw StateError('sync boom'),
      );
      expect(result, isNull);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('未知源默认取数 → null（不缓存）', () async {
      expect(
        await fetchOnlineDetailInfo(
            sourceKey: 'unknown-source', target: '1'),
        isNull,
      );
      expect(
        await fetchOnlineDetailInfo(
            sourceKey: 'custom_declarative', target: '1'),
        isNull,
      );
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('非法 target 默认取数 → null 且不发起网络请求（canonical null 提前返回）', () async {
      expect(await fetchOnlineDetailInfo(sourceKey: 'jm', target: 'jm-abc'),
          isNull);
      expect(await fetchOnlineDetailInfo(sourceKey: 'ehentai', target: 'gid-token'),
          isNull);
      expect(
          await fetchOnlineDetailInfo(sourceKey: 'pixiv', target: 'not-a-pixiv'),
          isNull);
      expect(onlineDetailInfoCacheSize, 0);
    });
  });

  group('peekOnlineDetailInfo：只读统一详情缓存（120 §13 G4-S1）', () {
    test('命中（包装/裸 target 同 key、返回同一 DTO）；未命中/非法 target → null，不写缓存', () {
      final stored = _dto('123', tags: const ['缓存A', '缓存B'], title: '缓存标题');
      expect(putOnlineDetailInfo(stored), isTrue);

      expect(
        identical(
            peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123'), stored),
        isTrue,
      );
      expect(
        identical(peekOnlineDetailInfo(sourceKey: ' JM ', target: ' 123 '),
            stored),
        isTrue,
        reason: '与 fetch 同 key 规范化：source 小写、jm 前缀/空白归一',
      );
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '999'), isNull);
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm-abc'), isNull,
          reason: 'canonical 非法 → null');
      expect(peekOnlineDetailInfo(sourceKey: '', target: '123'), isNull);
      expect(onlineDetailInfoCacheSize, 1, reason: '未命中不写缓存');
    });

    test('不取数：JS 假运行时下 peek 未命中不调 comic.loadInfo；put 后裸 id/包装同 key 命中', () {
      const jsKey = 'peekjs';
      const sourceKey = 'custom_js_$jsKey';
      final host = _FakeJsHost(jsKey)
        ..detail = const <String, Object?>{'id': 'work-1', 'title': 'x'};
      JsSources.runtimes[jsKey] = _fakeJsRuntime(jsKey, host);
      addTearDown(() {
        JsSources.runtimes.remove(jsKey);
        disposeBudget(jsKey);
      });

      expect(
        peekOnlineDetailInfo(sourceKey: sourceKey, target: 'work-1'),
        isNull,
      );
      expect(
        peekOnlineDetailInfo(
            sourceKey: sourceKey, target: 'js:$sourceKey:work-1'),
        isNull,
      );
      expect(host.calls, isEmpty, reason: 'peek 只读缓存，未命中也不取数');
      expect(onlineDetailInfoCacheSize, 0);

      final jsInfo = OnlineDetailInfo(
        sourceKey: sourceKey,
        target: 'js:$sourceKey:work-1',
        tags: const ['js 缓存'],
        fetchedAt: DateTime(2026, 12, 20, 12),
      );
      expect(putOnlineDetailInfo(jsInfo), isTrue);
      expect(
        identical(
            peekOnlineDetailInfo(sourceKey: sourceKey, target: 'work-1'),
            jsInfo),
        isTrue,
      );
      expect(host.calls, isEmpty, reason: '缓存命中同样不调 comic.loadInfo');
    });

    test('TTL（假时钟）：4:59 命中；5:00 → null 并懒淘汰；后续 fetch 重新取数 1 次并刷新', () async {
      var now = DateTime(2026, 12, 20, 12, 0, 0);
      DateTime clock() => now;
      final stored = _dto('123', tags: const ['旧']);
      expect(putOnlineDetailInfo(stored, now: clock()), isTrue);

      now = now.add(const Duration(minutes: 4, seconds: 59));
      expect(
        identical(
            peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123', now: clock),
            stored),
        isTrue,
      );
      expect(onlineDetailInfoCacheSize, 1);

      now = now.add(const Duration(seconds: 1)); // 5:00 → 过期
      expect(
        peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: clock),
        isNull,
      );
      expect(onlineDetailInfoCacheSize, 0, reason: '过期条目被懒淘汰');

      var calls = 0;
      final fresh = _dto('123', tags: const ['新']);
      final got = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) async {
          calls++;
          return fresh;
        },
        now: clock,
      );
      expect(calls, 1);
      expect(identical(got, fresh), isTrue);
      expect(onlineDetailInfoCacheSize, 1);
      expect(
        identical(
            peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123', now: clock),
            fresh),
        isTrue,
      );
    });

    test('不触发/不等待 in-flight：取数完成前 peek 为 null，完成后命中且不再取数', () async {
      final completer = Completer<OnlineDetailInfo?>();
      var calls = 0;
      final pending = fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) {
          calls++;
          return completer.future;
        },
      );
      expect(calls, 1);
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123'), isNull,
          reason: '进行中尚未写缓存；peek 不等待、也不另发请求');
      expect(calls, 1);
      expect(onlineDetailInfoCacheSize, 0);

      final fetched = _dto('123', tags: const ['单飞结果']);
      completer.complete(fetched);
      expect(identical(await pending, fetched), isTrue);
      expect(calls, 1);
      expect(
        identical(peekOnlineDetailInfo(sourceKey: 'jm', target: '123'),
            fetched),
        isTrue,
      );
      expect(calls, 1);
    });

    test('命中同样按 LRU 移为新近：满 128 后插入第 129 个，淘汰的不是刚 peek 的旧项', () {
      for (var i = 0; i < onlineDetailInfoCacheCapacity; i++) {
        expect(putOnlineDetailInfo(_dto('$i', tags: ['t$i'])), isTrue);
      }
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm0'), isNotNull);
      expect(putOnlineDetailInfo(_dto('128', tags: const ['t128'])), isTrue);
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '0'), isNotNull,
          reason: '刚命中的 0 被移为新近，不被淘汰');
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '1'), isNull,
          reason: '最久未用的 1 被淘汰');
    });
  });

  group('TTL 5 分钟（假时钟）', () {
    test('4:59 命中（fetcher 0 次）；5:00 过期重新取数并刷新', () async {
      var now = DateTime(2026, 12, 20, 12, 0, 0);
      DateTime clock() => now;
      final stored = _dto('123', tags: const ['旧']);
      expect(putOnlineDetailInfo(stored, now: clock()), isTrue);

      var calls = 0;
      Future<OnlineDetailInfo?> fetcher(String s, String t) async {
        calls++;
        return _dto('123', tags: const ['新']);
      }

      now = now.add(const Duration(minutes: 4, seconds: 59));
      final hit = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher, now: clock);
      expect(identical(hit, stored), isTrue);
      expect(calls, 0);

      now = now.add(const Duration(seconds: 1)); // 5:00 → 过期
      final refreshed = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher, now: clock);
      expect(calls, 1);
      expect(refreshed!.tags, ['新']);
      expect(onlineDetailInfoCacheSize, 1);

      // 刷新后重新计时：4:59 后仍命中新值。
      now = now.add(const Duration(minutes: 4, seconds: 59));
      final hitAgain = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher, now: clock);
      expect(calls, 1);
      expect(hitAgain!.tags, ['新']);
    });

    test('useCache: false 跳过缓存强制取数；成功后刷新缓存', () async {
      final stored = _dto('123', tags: const ['旧']);
      putOnlineDetailInfo(stored);
      var calls = 0;
      final fresh = _dto('123', tags: const ['新']);
      Future<OnlineDetailInfo?> fetcher(String s, String t) async {
        calls++;
        return fresh;
      }

      final forced = await fetchOnlineDetailInfo(
          sourceKey: 'jm',
          target: '123',
          infoFetcher: fetcher,
          useCache: false);
      expect(calls, 1);
      expect(identical(forced, fresh), isTrue);

      final cached = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher);
      expect(calls, 1, reason: 'useCache:false 成功后仍写缓存，后续命中');
      expect(identical(cached, fresh), isTrue);
    });

    test('过期后读取失败 → 不留旧值；强制刷新得空 tags DTO → 保留旧缓存并返回该 DTO', () async {
      var now = DateTime(2026, 12, 20, 12, 0, 0);
      DateTime clock() => now;
      final stored = _dto('123', tags: const ['旧']);
      putOnlineDetailInfo(stored, now: clock());
      now = now.add(const Duration(minutes: 5));

      // 过期后：先失败 → null，缓存里旧值已被移除。
      expect(
        await fetchOnlineDetailInfo(
          sourceKey: 'jm',
          target: '123',
          infoFetcher: (_, __) async => null,
          now: clock,
        ),
        isNull,
      );
      expect(onlineDetailInfoCacheSize, 0);
      expect(
        await fetchOnlineDetailInfo(
          sourceKey: 'jm',
          target: '123',
          infoFetcher: (_, __) async => null,
          now: clock,
        ),
        isNull,
      );

      // 重新写入有效缓存，再用 useCache:false 强刷得到空 tags DTO：
      // 返回该 DTO，但不覆盖已有缓存。
      final fresh = _dto('123', tags: const ['新'], title: '新标题');
      putOnlineDetailInfo(fresh, now: clock());
      final emptyDto = _dto('123', tags: const [], title: '空标签');
      final forced = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) async => emptyDto,
        useCache: false,
        now: clock,
      );
      expect(identical(forced, emptyDto), isTrue);
      final stillCached = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) async => null,
        now: clock,
      );
      expect(identical(stillCached, fresh), isTrue);
    });
  });

  group('容量 128 LRU', () {
    test('插满 128 → 命中最早一个移为新近 → 插第 129 个淘汰第二早；覆写同 key 不增', () async {
      for (var i = 0; i < onlineDetailInfoCacheCapacity; i++) {
        expect(
          putOnlineDetailInfo(_dto('$i', tags: ['t$i'])),
          isTrue,
        );
      }
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      // 命中 target '0'（原最旧）→ LRU 移到最新。
      var probeCalls = 0;
      final touched = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '0',
        infoFetcher: (_, __) async {
          probeCalls++;
          return _dto('0', tags: const ['miss']);
        },
      );
      expect(probeCalls, 0);
      expect(touched!.tags, ['t0']);
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      // 覆写同 key 不增容量。
      expect(putOnlineDetailInfo(_dto('0', tags: const ['t0-new'])), isTrue);
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      // 插第 129 个 → 最久未用的 '1' 被淘汰。
      expect(putOnlineDetailInfo(_dto('128', tags: const ['t128'])), isTrue);
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      // '1' 未命中 → 调 fetcher。
      var missCalls = 0;
      final miss = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '1',
        infoFetcher: (_, __) async {
          missCalls++;
          return _dto('1', tags: const ['miss']);
        },
      );
      expect(missCalls, 1);
      expect(miss!.tags, ['miss']);

      // '0' 仍命中（被刷新过且覆写）。
      var hitCalls = 0;
      final stillThere = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: 'jm0',
        infoFetcher: (_, __) async {
          hitCalls++;
          return null;
        },
      );
      expect(hitCalls, 0);
      expect(stillThere!.tags, ['t0-new']);
    });
  });

  group('single-flight（同 key 并发只取一次）', () {
    test('同 key 3 个并发 → fetcher 1 次；完成后再次 fetch 命中缓存', () async {
      final completer = Completer<OnlineDetailInfo?>();
      var calls = 0;
      Future<OnlineDetailInfo?> fetcher(String s, String t) {
        calls++;
        return completer.future;
      }

      final f1 = fetchOnlineDetailInfo(
          sourceKey: 'jm', target: 'jm123', infoFetcher: fetcher);
      final f2 = fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher);
      final f3 = fetchOnlineDetailInfo(
          sourceKey: 'JM', target: 'jm123', infoFetcher: fetcher);
      expect(calls, 1);

      final info = _dto('123', tags: const ['单飞']);
      completer.complete(info);
      final results = await Future.wait([f1, f2, f3]);
      expect(calls, 1);
      for (final result in results) {
        expect(identical(result, info), isTrue);
      }

      final cached = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher);
      expect(calls, 1);
      expect(identical(cached, info), isTrue);
    });

    test('失败也移除 in-flight → 后续可重试', () async {
      var calls = 0;
      final completer = Completer<OnlineDetailInfo?>();
      Future<OnlineDetailInfo?> fetcher(String s, String t) {
        calls++;
        if (calls == 1) return completer.future;
        return Future.value(_dto('123', tags: const ['重试成功']));
      }

      final first = fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher);
      final second = fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher);
      completer.complete(null);
      expect(await first, isNull);
      expect(await second, isNull);
      expect(calls, 1);
      await Future<void>.delayed(Duration.zero);

      final retry = await fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '123', infoFetcher: fetcher);
      expect(calls, 2);
      expect(retry!.tags, ['重试成功']);
    });

    test('不同 key 各自独立；useCache:false 不并入单飞', () async {
      final c1 = Completer<OnlineDetailInfo?>();
      final c2 = Completer<OnlineDetailInfo?>();
      var calls1 = 0;
      var calls2 = 0;
      Future<OnlineDetailInfo?> f1(String s, String t) {
        calls1++;
        return c1.future;
      }

      Future<OnlineDetailInfo?> f2(String s, String t) {
        calls2++;
        return c2.future;
      }

      final a = fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '1', infoFetcher: f1);
      final b = fetchOnlineDetailInfo(
          sourceKey: 'jm', target: '2', infoFetcher: f2);
      final forced = fetchOnlineDetailInfo(
          sourceKey: 'jm',
          target: '1',
          infoFetcher: f1,
          useCache: false);
      expect(calls1, 2, reason: 'useCache:false 不与单飞合并');
      expect(calls2, 1);

      c1.complete(_dto('1', tags: const ['一']));
      c2.complete(_dto('2', tags: const ['二']));
      expect((await a)!.tags, ['一']);
      expect((await b)!.tags, ['二']);
      expect((await forced)!.tags, ['一']);
    });
  });

  group('超时', () {
    testWidgets('fetchOnlineDetailInfo 15 秒 → null 且不缓存', (tester) async {
      var done = false;
      OnlineDetailInfo? result;
      final completer = Completer<OnlineDetailInfo?>();
      unawaited(fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) => completer.future,
      ).then((value) {
        result = value;
        done = true;
      }));

      await tester.pump(const Duration(seconds: 14));
      expect(done, isFalse, reason: '14 秒时未超时');
      await tester.pump(const Duration(seconds: 2));
      expect(done, isTrue, reason: '超过 15 秒后超时应返回');
      expect(result, isNull);
      expect(onlineDetailInfoCacheSize, 0);
    });
  });

  group('7 个逐源映射函数：全字段与 author 口径', () {
    test('jm：authors.join(", ") / 全量 tags（非 categoryTags）/ coverUrl', () {
      final info = onlineDetailInfoFromJm(_jmInfo());
      expect(info.sourceKey, 'jm');
      expect(info.target, '123');
      expect(info.title, 'JM标题');
      expect(info.author, '作者A, 作者B');
      expect(info.coverPath, 'https://cdn.example.com/jm-cover.jpg');
      expect(info.tags, ['全量标签1', '全量标签2']);
      expect(info.tags, isNot(contains('列表分类')));
      expect(info.fetchedAt, isNotNull);
    });

    test('jm：空 authors → null；target 覆盖与 fetchedAt 注入', () {
      final at = DateTime(2026, 12, 20, 9);
      final info = onlineDetailInfoFromJm(
        _jmInfo(authors: const [], id: '456', title: '  '),
        target: 'jm456',
        fetchedAt: at,
      );
      expect(info.author, isNull);
      expect(info.title, isNull);
      expect(info.target, '456');
      expect(info.fetchedAt, at);
    });

    test('nhentai：Artists 桶 author / 全桶 tags / cover', () {
      final info = onlineDetailInfoFromNhentai(_nhComic());
      expect(info.sourceKey, 'nhentai');
      expect(info.target, '456');
      expect(info.author, '画师A, 画师B');
      expect(info.tags, ['画师A', '画师B', '标签1', '标签2', 'english']);
      expect(info.coverPath, 'https://img.example.com/nh.jpg');
      expect(info.title, 'NH标题');
    });

    test('ehentai：author 用 toBrief().tags 的 artist 命名空间 / tags 用 Gallery.tags 裸值 / uploader', () {
      final info = onlineDetailInfoFromEh(_ehGallery());
      expect(info.sourceKey, 'ehentai');
      expect(info.target, _ehLink);
      expect(info.title, 'EH标题');
      expect(info.author, '画师A, 画师B');
      expect(info.coverPath, 'https://img.example.com/eh.jpg');
      // Gallery.tags 的 value 是裸值：不出现 `artist:` / `female:` 前缀。
      expect(info.tags, ['画师A', '画师B', '标签1']);
      expect(info.tags.any((t) => t.contains(':')), isFalse);
      expect(info.uploader, '上传者X');
    });

    test('ehentai：无 artist 命名空间 → author null（不拿 uploader 冒充）', () {
      final info = onlineDetailInfoFromEh(_ehGallery(tags: const {
        'female': ['只有标签'],
      }));
      expect(info.author, isNull);
      expect(info.tags, ['只有标签']);
    });

    test('picacg：author / tags / cover=path', () {
      final info = onlineDetailInfoFromPicacg(_picacgInfo());
      expect(info.sourceKey, 'picacg');
      expect(info.target, 'p1');
      expect(info.title, 'Picacg标题');
      expect(info.author, 'Picacg作者');
      expect(info.coverPath, 'https://img.example.com/p.jpg');
      expect(info.tags, ['P标签1', 'P标签2']);
    });

    test('komiic：authors.join(", ") / coverUrl / tags', () {
      final info = onlineDetailInfoFromKomiic(_komiicInfo());
      expect(info.sourceKey, 'komiic');
      expect(info.target, 'k1');
      expect(info.author, 'K作者A, K作者B');
      expect(info.coverPath, 'https://img.example.com/k.jpg');
      expect(info.tags, ['K标签1']);
      expect(info.title, 'Komiic标题');
    });

    test('pixiv：author 空 → null / 非空原样 / coverUrl / tags', () {
      final info = onlineDetailInfoFromPixiv(_pixivInfo());
      expect(info.sourceKey, 'pixiv');
      expect(info.target, '789');
      expect(info.author, 'Pixiv作者');
      expect(info.coverPath, 'https://img.example.com/px.jpg');
      expect(info.tags, ['P标签']);

      final noAuthor = onlineDetailInfoFromPixiv(_pixivInfo(author: '  '));
      expect(noAuthor.author, isNull);
    });

    test('JS：author=(uploader ?? subTitle).trim() / tags 原样 / target=js:custom_js_<key>:<id>', () {
      const detail = JsComicDetail(
        id: 'work-1',
        title: 'JS标题',
        subTitle: '副标题',
        cover: 'https://img.example.com/js.jpg',
        tags: ['JS标签1', 'JS标签2'],
        uploader: '上传者',
      );
      final info = onlineDetailInfoFromJs(detail, sourceKey: 'custom_js_x');
      expect(info.sourceKey, 'custom_js_x');
      expect(info.target, 'js:custom_js_x:work-1');
      expect(info.title, 'JS标题');
      expect(info.author, '上传者');
      expect(info.uploader, '上传者');
      expect(info.subTitle, '副标题');
      expect(info.coverPath, 'https://img.example.com/js.jpg');
      expect(info.tags, ['JS标签1', 'JS标签2']);

      // uploader 缺失 → 回退 subTitle；都空 → null。
      const noUploader = JsComicDetail(id: 'w2', title: 't', subTitle: ' 副标题 ');
      expect(
        onlineDetailInfoFromJs(noUploader, sourceKey: 'custom_js_x').author,
        '副标题',
      );
      const neither = JsComicDetail(id: 'w3', title: 't', subTitle: '  ');
      expect(
        onlineDetailInfoFromJs(neither, sourceKey: 'custom_js_x').author,
        isNull,
      );
    });

    test('JS：包装 target 与裸 id 同为 canonical；保留 sourceKey 大小写', () {
      const detail = JsComicDetail(id: 'work-7', title: 't', tags: ['x']);
      final a = onlineDetailInfoFromJs(detail,
          sourceKey: 'custom_js_Wnacg', target: 'js:custom_js_Wnacg:work-7');
      final b = onlineDetailInfoFromJs(detail,
          sourceKey: 'custom_js_Wnacg', target: 'work-7');
      expect(a.target, 'js:custom_js_Wnacg:work-7');
      expect(b.target, 'js:custom_js_Wnacg:work-7');
      expect(a.sourceKey, 'custom_js_Wnacg');
    });

    test('S2：映射传 target=点击 id（≠详情 id/link）→ DTO.target 与缓存 key 用点击 target', () {
      const clickedEhLink = 'https://e-hentai.org/g/999999/zzz999aaa/';
      final entries = <(String, OnlineDetailInfo, String, String)>[
        (
          'picacg',
          onlineDetailInfoFromPicacg(_picacgInfo(id: 'p-detail'),
              target: 'p-click'),
          'p-click',
          'p-detail',
        ),
        (
          'jm',
          onlineDetailInfoFromJm(_jmInfo(id: '456'), target: '123'),
          'jm123',
          '456',
        ),
        (
          'ehentai',
          onlineDetailInfoFromEh(_ehGallery(link: _ehLink),
              target: clickedEhLink),
          clickedEhLink,
          _ehLink,
        ),
        (
          'nhentai',
          onlineDetailInfoFromNhentai(_nhComic(id: '456'), target: '789'),
          '789',
          '456',
        ),
        (
          'komiic',
          onlineDetailInfoFromKomiic(_komiicInfo(id: 'k-detail'),
              target: 'k-click'),
          'k-click',
          'k-detail',
        ),
        (
          'pixiv',
          onlineDetailInfoFromPixiv(_pixivInfo(id: '789'), target: '987'),
          'pixiv987',
          '789',
        ),
        (
          'custom_js_x',
          onlineDetailInfoFromJs(
              const JsComicDetail(id: 'detail-other', title: 't', tags: ['x']),
              sourceKey: 'custom_js_x',
              target: 'clicked-7'),
          'clicked-7',
          'detail-other',
        ),
      ];
      for (final (sourceKey, info, clickedTarget, detailTarget) in entries) {
        expect(putOnlineDetailInfo(info), isTrue,
            reason: '$sourceKey 应可入缓存');
        expect(
          identical(
              peekOnlineDetailInfo(
                  sourceKey: sourceKey, target: clickedTarget),
              info),
          isTrue,
          reason: '$sourceKey：缓存 key 取点击 target（不是详情返回的 id/link）',
        );
        expect(
          peekOnlineDetailInfo(sourceKey: sourceKey, target: detailTarget),
          isNull,
          reason: '$sourceKey：详情返回的 id/link 不占用缓存 key',
        );
      }
    });
  });

  group('fetchOnlineDetailTags 委托统一入口', () {
    test('先 put 后 fetchOnlineDetailTags（无 fetcher）→ 返回缓存 tags、不触网', () async {
      expect(
        putOnlineDetailInfo(
            _dto('123', tags: const ['缓存标签A', '缓存标签B'], title: '标题')),
        isTrue,
      );
      final tags = await fetchOnlineDetailTags(sourceKey: 'jm', target: 'jm123');
      expect(tags, ['缓存标签A', '缓存标签B']);
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('fetcher != null 直通：返回 fake tags、不读不写缓存', () async {
      putOnlineDetailInfo(_dto('123', tags: const ['缓存']));
      final tags = await fetchOnlineDetailTags(
        sourceKey: 'jm',
        target: '123',
        fetcher: (_, __) async => ['直通'],
      );
      expect(tags, ['直通']);

      var calls = 0;
      final cached = await fetchOnlineDetailInfo(
        sourceKey: 'jm',
        target: '123',
        infoFetcher: (_, __) async {
          calls++;
          return null;
        },
      );
      expect(calls, 0, reason: 'fetcher 直通不改缓存');
      expect(cached!.tags, ['缓存']);
    });

    test('JS 默认路径：详情成功但 tags 空 → 返回 []（不是 null）且不缓存；再取仍重试', () async {
      const jsKey = 'detailinfo';
      const sourceKey = 'custom_js_$jsKey';
      final host = _FakeJsHost(jsKey)
        ..detail = const <String, Object?>{
          'id': 'work-empty',
          'title': '无标签作品',
          'tags': <String, Object?>{},
        };
      JsSources.runtimes[jsKey] = _fakeJsRuntime(jsKey, host);
      addTearDown(() {
        JsSources.runtimes.remove(jsKey);
        disposeBudget(jsKey);
      });

      final first = await fetchOnlineDetailTags(
        sourceKey: sourceKey,
        target: 'js:$sourceKey:work-empty',
      );
      expect(first, isNotNull);
      expect(first, isEmpty);
      expect(onlineDetailInfoCacheSize, 0, reason: '空 tags 不入缓存');
      expect(host.calls.length, 1);
      expect(host.calls.single.$1, 'comic.loadInfo');
      expect(host.calls.single.$2, ['work-empty']);

      final second = await fetchOnlineDetailTags(
        sourceKey: sourceKey,
        target: 'work-empty',
      );
      expect(second, isEmpty);
      expect(host.calls.length, 2, reason: '空 tags 未缓存 → 再取仍会调详情');
      expect(onlineDetailInfoCacheSize, 0);
    });
  });
}
