/// 123 号计划 T2：AI 详情 JSON 适配层（`lib/foundation/ai/ai_comic_detail_json.dart`）
/// 单测。
///
/// 冻结 122 统一入口之前 `get_comic_detail_tool` 六个 `_xxxJson` 的契约：key 集合
/// 与顺序、字段值/类型、author/tags 形态、缺省回退；并覆盖
/// `normalizeAiDetailId` 矩阵、`flattenEhTags` 搬家后的 export 可见性、未知来源、
/// 可变副本与下载白名单。不联网。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/ai/ai_comic_detail_json.dart';
import 'package:picakeep/foundation/ai/tools/get_comic_detail_tool.dart' as tool;
import 'package:picakeep/foundation/download_author_resolver.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';

const String _ehLink = 'https://e-hentai.org/g/220980/abc123def/';
final DateTime _t0 = DateTime(2026, 12, 21, 10, 0, 0);

// ---------------------------------------------------------------------------
// 各源详情夹具（字段尽量给具体值，便于断言逐字段保真）
// ---------------------------------------------------------------------------

PicacgComicItem _picacgInfo({
  String id = 'p1',
  String title = 'Picacg标题',
  String author = 'Picacg作者',
  String path = 'https://img.example.com/p.jpg',
  List<String> tags = const ['P标签1', 'P标签2'],
  List<String> eps = const ['ep1', 'ep2'],
  int epsCount = 2,
  int pagesCount = 30,
  String updatedAt = '2026-12-20T10:00:00Z',
  int likes = 7,
  int comments = 3,
  String detailDescription = 'Picacg简介',
}) =>
    PicacgComicItem(
      id: id,
      title: title,
      author: author,
      likes: likes,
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
      detailDescription: detailDescription,
      chineseTeam: '',
      categories: const [],
      comments: comments,
      isLiked: false,
      isFavourite: false,
      epsCount: epsCount,
      pagesCount: pagesCount,
      updatedAt: updatedAt,
      eps: eps,
      recommendation: const [],
    );

JmComicInfo _jmInfo({
  String id = '123',
  String title = 'JM标题',
  List<String> authors = const ['作者A', '作者B'],
  List<String> tags = const ['全量标签1', '全量标签2'],
  String description = 'JM简介',
  int likes = 11,
  int views = 22,
  int comments = 33,
  Map<int, String> series = const <int, String>{1: 's1', 2: 's2'},
  List<String> epNames = const <String>['第一话', '第二话'],
  String coverUrl = 'https://cdn.example.com/jm-cover.jpg',
}) =>
    JmComicInfo(
      id: id,
      title: title,
      authors: authors,
      description: description,
      likes: likes,
      views: views,
      comments: comments,
      tags: tags,
      works: const [],
      actors: const [],
      series: series,
      epNames: epNames,
      isFavourite: false,
      isLiked: false,
      coverUrl: coverUrl,
      relatedComics: const [],
      categoryTags: const ['列表分类'],
    );

Gallery _ehGallery({
  String title = 'EH标题',
  String subTitle = 'EH副标题',
  String uploader = '上传者X',
  String coverPath = 'https://img.example.com/eh.jpg',
  String link = _ehLink,
  Map<String, List<String>> tags = const {
    'artist': ['画师A', '画师B'],
    'female': ['标签1', '标签2'],
  },
  String time = '2026-12-20 08:00',
  double stars = 4.5,
  String maxPage = '20',
}) =>
    Gallery(
      title,
      'manga',
      time,
      uploader,
      stars,
      null,
      coverPath,
      tags,
      const [],
      null,
      false,
      link,
      maxPage,
      20,
      const [],
      'jpg',
      100,
      subTitle,
    );

NhentaiComic _nhComic({
  String id = '456',
  String title = 'NH标题',
  String subTitle = '副标题',
  String cover = 'https://img.example.com/nh.jpg',
  Map<String, List<String>> tags = const {
    'Artists': ['画师A', '画师B'],
    'Tags': ['标签1', '标签2'],
    'Languages': ['english'],
  },
  List<String> thumbnails = const ['t1', 't2'],
}) =>
    NhentaiComic(
      id,
      title,
      subTitle,
      cover,
      tags,
      false,
      thumbnails,
      const [],
      '',
    );

KomiicComicInfo _komiicInfo({
  String id = 'k1',
  String title = 'Komiic标题',
  String coverUrl = 'https://img.example.com/k.jpg',
  List<String> authors = const ['K作者A', 'K作者B'],
  List<String> tags = const ['K标签1'],
  String description = 'Komiic简介',
  String status = '连载',
  String year = '2026',
  String updateTime = '2026-12-20',
  int views = 44,
  int favoriteCount = 55,
  List<KomiicChapter> chapters = const <KomiicChapter>[
    KomiicChapter(id: 'c1', serial: '1', type: 'chapter', dateUpdated: ''),
    KomiicChapter(id: 'b1', serial: '1', type: 'book', dateUpdated: ''),
  ],
}) =>
    KomiicComicInfo(
      id: id,
      title: title,
      coverUrl: coverUrl,
      authors: authors,
      tags: tags,
      description: description,
      status: status,
      year: year,
      updateTime: updateTime,
      views: views,
      monthViews: 0,
      favoriteCount: favoriteCount,
      chapters: chapters,
      recommendations: const [],
    );

PixivComicInfo _pixivInfo({
  String id = '789',
  String title = 'Pixiv标题',
  String author = 'Pixiv作者',
  String authorId = '1',
  String coverUrl = 'https://img.example.com/px.jpg',
  List<String> tags = const ['P标签'],
  String description = 'Pixiv简介',
  int pageCount = 4,
  int illustType = 2,
  int likeCount = 5,
  int viewCount = 6,
  int commentCount = 7,
  int width = 1200,
  int height = 1600,
  String uploadDate = '2026-12-20T00:00:00+09:00',
}) =>
    PixivComicInfo(
      id: id,
      title: title,
      author: author,
      authorId: authorId,
      coverUrl: coverUrl,
      tags: tags,
      description: description,
      pageCount: pageCount,
      illustType: illustType,
      likeCount: likeCount,
      viewCount: viewCount,
      width: width,
      height: height,
      isOriginal: false,
      createDate: '',
      uploadDate: uploadDate,
      userId: authorId,
      commentCount: commentCount,
    );

void main() {
  group('aiComicDetailJson · 6 源旧 JSON 形状（键集合 / 顺序 / 值 / 类型）', () {
    test('picacg：11 键，author 为字符串、tags 为原样列表', () {
      final detail = onlineComicDetailFromPicacg(_picacgInfo(), fetchedAt: _t0);
      final json = aiComicDetailJson(detail);
      expect(json.keys.toList(), [
        'source',
        'id',
        'title',
        'author',
        'coverUrl',
        'tags',
        'description',
        'pageCount',
        'chapterCount',
        'updateTime',
        'likeCount',
      ]);
      expect(json, {
        'source': 'picacg',
        'id': 'p1',
        'title': 'Picacg标题',
        'author': 'Picacg作者',
        'coverUrl': 'https://img.example.com/p.jpg',
        'tags': ['P标签1', 'P标签2'],
        'description': 'Picacg简介',
        'pageCount': 30,
        'chapterCount': 2,
        'updateTime': '2026-12-20T10:00:00Z',
        'likeCount': 7,
      });
      expect(json['tags'], isA<List<String>>());
    });

    test('jm：11 键，author 是 " / " 分隔串（不是统一 author 的 ", "）', () {
      final detail = onlineComicDetailFromJm(_jmInfo(), fetchedAt: _t0);
      // 统一 author 是 ', ' 口径，适配层必须从 authors 重建旧 ' / ' 形态。
      expect(detail.author, '作者A, 作者B');
      final json = aiComicDetailJson(detail);
      expect(json.keys.toList(), [
        'source',
        'id',
        'title',
        'author',
        'coverUrl',
        'tags',
        'description',
        'chapterCount',
        'likeCount',
        'views',
        'comments',
      ]);
      expect(json, {
        'source': 'jm',
        'id': '123',
        'title': 'JM标题',
        'author': '作者A / 作者B',
        'coverUrl': 'https://cdn.example.com/jm-cover.jpg',
        'tags': ['全量标签1', '全量标签2'],
        'description': 'JM简介',
        'chapterCount': 2,
        'likeCount': 11,
        'views': 22,
        'comments': 33,
      });
    });

    test('jm：authors 为空时 author 为 ""', () {
      final json = aiComicDetailJson(
          onlineComicDetailFromJm(_jmInfo(authors: const []), fetchedAt: _t0));
      expect(json['author'], '');
    });

    test('ehentai：10 键，author 是 List<String>、tags 是 namespace:tag（桶序）', () {
      final info = _ehGallery();
      final detail = onlineComicDetailFromEh(info, fetchedAt: _t0);
      final json = aiComicDetailJson(detail);
      expect(json.keys.toList(), [
        'source',
        'id',
        'title',
        'author',
        'uploader',
        'coverUrl',
        'tags',
        'pageCount',
        'updateTime',
        'stars',
      ]);
      // 与旧 _ehJson 同函数同输入：resolveEhAuthorsFromFlatTags(toBrief().tags)
      expect(json['author'], resolveEhAuthorsFromFlatTags(info.toBrief().tags));
      expect(json['author'], ['画师A', '画师B']);
      expect(json['author'], isA<List<String>>());
      expect(json['tags'], [
        'artist:画师A',
        'artist:画师B',
        'female:标签1',
        'female:标签2',
      ]);
      expect(json['tags'], isA<List<String>>());
      expect(json, {
        'source': 'ehentai',
        'id': '220980-abc123def',
        'title': 'EH标题',
        'author': ['画师A', '画师B'],
        'uploader': '上传者X',
        'coverUrl': 'https://img.example.com/eh.jpg',
        'tags': [
          'artist:画师A',
          'artist:画师B',
          'female:标签1',
          'female:标签2',
        ],
        'pageCount': 20,
        'updateTime': '2026-12-20 08:00',
        'stars': 4.5,
      });
      // 没有 chapterCount / chapters（旧 EH JSON 无此二键）。
      expect(json.containsKey('chapterCount'), isFalse);
      expect(json.containsKey('chapters'), isFalse);
    });

    test('nhentai：7 键，author 是 List<String>、tags 是 namespace:tag（全桶）', () {
      final info = _nhComic();
      final detail = onlineComicDetailFromNhentai(info, fetchedAt: _t0);
      final json = aiComicDetailJson(detail);
      expect(json.keys.toList(), [
        'source',
        'id',
        'title',
        'coverUrl',
        'author',
        'tags',
        'pageCount',
      ]);
      expect(json['author'], resolveNhentaiAuthors(info.tags));
      expect(json['author'], ['画师A', '画师B']);
      expect(json['author'], isA<List<String>>());
      expect(json['tags'], [
        'Artists:画师A',
        'Artists:画师B',
        'Tags:标签1',
        'Tags:标签2',
        'Languages:english',
      ]);
      expect(json, {
        'source': 'nhentai',
        'id': '456',
        'title': 'NH标题',
        'coverUrl': 'https://img.example.com/nh.jpg',
        'author': ['画师A', '画师B'],
        'tags': [
          'Artists:画师A',
          'Artists:画师B',
          'Tags:标签1',
          'Tags:标签2',
          'Languages:english',
        ],
        'pageCount': 2,
      });
      expect(json.containsKey('chapterCount'), isFalse);
    });

    test('pixiv：16 键，sourceExtras → authorId/illustType/isUgoira/viewCount/width/height', () {
      final detail = onlineComicDetailFromPixiv(_pixivInfo(), fetchedAt: _t0);
      final json = aiComicDetailJson(detail);
      expect(json.keys.toList(), [
        'source',
        'id',
        'title',
        'author',
        'authorId',
        'coverUrl',
        'tags',
        'description',
        'pageCount',
        'illustType',
        'isUgoira',
        'likeCount',
        'viewCount',
        'width',
        'height',
        'updateTime',
      ]);
      expect(json, {
        'source': 'pixiv',
        'id': '789',
        'title': 'Pixiv标题',
        'author': 'Pixiv作者',
        'authorId': '1',
        'coverUrl': 'https://img.example.com/px.jpg',
        'tags': ['P标签'],
        'description': 'Pixiv简介',
        'pageCount': 4,
        'illustType': 2,
        'isUgoira': true,
        'likeCount': 5,
        'viewCount': 6,
        'width': 1200,
        'height': 1600,
        'updateTime': '2026-12-20T00:00:00+09:00',
      });
      expect(json['illustType'], isA<int>());
      expect(json['isUgoira'], isA<bool>());
      expect(json['authorId'], isA<String>());
      expect(json.containsKey('chapterCount'), isFalse);
    });

    test('komiic：14 键，author 用 ", " join、chapters 为旧形状（name=displayName）', () {
      final detail = onlineComicDetailFromKomiic(_komiicInfo(), fetchedAt: _t0);
      final json = aiComicDetailJson(detail);
      expect(json.keys.toList(), [
        'source',
        'id',
        'title',
        'author',
        'coverUrl',
        'tags',
        'description',
        'status',
        'year',
        'chapterCount',
        'chapters',
        'views',
        'favoriteCount',
        'updateTime',
      ]);
      expect(json, {
        'source': 'komiic',
        'id': 'k1',
        'title': 'Komiic标题',
        'author': 'K作者A, K作者B',
        'coverUrl': 'https://img.example.com/k.jpg',
        'tags': ['K标签1'],
        'description': 'Komiic简介',
        'status': '连载',
        'year': '2026',
        'chapterCount': 2,
        'chapters': [
          {'id': 'c1', 'name': '1', 'isBook': false},
          {'id': 'b1', 'name': '卷1', 'isBook': true},
        ],
        'views': 44,
        'favoriteCount': 55,
        'updateTime': '2026-12-20',
      });
      expect((json['chapters'] as List).first, isA<Map<String, Object?>>());
    });
  });

  group('aiComicDetailJson · 缺省回退（D4）与已知偏差（D-11）', () {
    OnlineComicDetail bare(String sourceKey,
            {Map<String, Object?> extras = const {},
            List<OnlineComicChapter> chapters = const []}) =>
        OnlineComicDetail(
          sourceKey: sourceKey,
          target: 't',
          id: 't',
          tags: const ['tag'],
          chapters: chapters,
          sourceExtras: extras,
          fetchedAt: _t0,
        );

    test('picacg：null 字段回旧默认 ""/0', () {
      final json = aiComicDetailJson(bare('picacg'));
      expect(json, {
        'source': 'picacg',
        'id': 't',
        'title': '',
        'author': '',
        'coverUrl': '',
        'tags': ['tag'],
        'description': '',
        'pageCount': 0,
        'chapterCount': 0,
        'updateTime': '',
        'likeCount': 0,
      });
    });

    test('jm：null 字段回旧默认 ""/0', () {
      final json = aiComicDetailJson(bare('jm'));
      expect(json, {
        'source': 'jm',
        'id': 't',
        'title': '',
        'author': '',
        'coverUrl': '',
        'tags': ['tag'],
        'description': '',
        'chapterCount': 0,
        'likeCount': 0,
        'views': 0,
        'comments': 0,
      });
    });

    test('ehentai：null 字段回旧默认 ""/[]/0，但 pageCount 保留 null（旧 int.tryParse 可 null）', () {
      final json = aiComicDetailJson(bare('ehentai'));
      expect(json, {
        'source': 'ehentai',
        'id': 't',
        'title': '',
        'author': <String>[],
        'uploader': '',
        'coverUrl': '',
        'tags': <String>[],
        'pageCount': null,
        'updateTime': '',
        'stars': 0,
      });
      expect(json.containsKey('pageCount'), isTrue);
      expect(json['pageCount'], isNull);
      // 旧 stars 非空 double → ?? 0；0 是 int 还是 double 不影响 JSON 深度相等。
    });

    test('nhentai：null 字段回旧默认 ""/[]/0，pageCount null → 0', () {
      final json = aiComicDetailJson(bare('nhentai'));
      expect(json, {
        'source': 'nhentai',
        'id': 't',
        'title': '',
        'coverUrl': '',
        'author': <String>[],
        'tags': <String>[],
        'pageCount': 0,
      });
    });

    test('komiic：null 字段回旧默认；chapterCount null 时回退 chapters.length', () {
      final json = aiComicDetailJson(bare(
        'komiic',
        chapters: const [OnlineComicChapter(id: 'c1', name: '第1话')],
      ));
      expect(json, {
        'source': 'komiic',
        'id': 't',
        'title': '',
        'author': '',
        'coverUrl': '',
        'tags': ['tag'],
        'description': '',
        'status': '',
        'year': '',
        'chapterCount': 1,
        'chapters': [
          {'id': 'c1', 'name': '第1话', 'isBook': false},
        ],
        'views': 0,
        'favoriteCount': 0,
        'updateTime': '',
      });
    });

    test('pixiv：sourceExtras 缺键不抛 → authorId "" / illustType 0 / isUgoira false / width/height 0', () {
      final json = aiComicDetailJson(bare('pixiv'));
      expect(json, {
        'source': 'pixiv',
        'id': 't',
        'title': '',
        'author': '',
        'authorId': '',
        'coverUrl': '',
        'tags': ['tag'],
        'description': '',
        'pageCount': 0,
        'illustType': 0,
        'isUgoira': false,
        'likeCount': 0,
        'viewCount': 0,
        'width': 0,
        'height': 0,
        'updateTime': '',
      });
    });

    test('pixiv：缺 isUgoira 时回退 illustType == 2；显式 isUgoira 优先；错类型不抛', () {
      expect(
          aiComicDetailJson(bare('pixiv', extras: const {'illustType': 2}))[
              'isUgoira'],
          isTrue);
      expect(
          aiComicDetailJson(bare('pixiv',
                  extras: const {'illustType': 0, 'isUgoira': true}))[
              'isUgoira'],
          isTrue);
      // _extra<T> 用 `is T` 容错：错类型回默认，不硬转抛错。
      final bad = aiComicDetailJson(bare('pixiv',
          extras: const {
            'authorId': 5,
            'illustType': '2',
            'isUgoira': 'yes',
            'width': '10',
            'height': 3.5,
          }));
      expect(bad['authorId'], '');
      expect(bad['illustType'], 0);
      expect(bad['isUgoira'], isFalse);
      expect(bad['width'], 0);
      expect(bad['height'], 0);
    });

    test('纯空白串 → 旧缺省（已知偏差 D-11，不是 100% 保真）', () {
      // 统一映射把纯空白串归一成 null（_nonBlankOrNull）；旧 JSON 会原样保留
      // '  '，适配层无法还原，只能回旧默认 ''。这条把口径钉死。
      final detail = onlineComicDetailFromPicacg(_picacgInfo(
        title: '   ',
        author: ' ',
        path: '  ',
        detailDescription: '  ',
        updatedAt: '  ',
      ));
      expect(detail.title, isNull);
      final json = aiComicDetailJson(detail);
      expect(json['title'], '');
      expect(json['author'], '');
      expect(json['coverUrl'], '');
      expect(json['description'], '');
      expect(json['updateTime'], '');
    });

    test('适配器不修改统一模型的不可变列表：返回的 tags/author 是可变副本', () {
      final detail = onlineComicDetailFromPicacg(_picacgInfo(), fetchedAt: _t0);
      final json = aiComicDetailJson(detail);
      (json['tags'] as List<String>).add('新增');
      json['cover_image_id'] = 'picacg:p1';
      expect(detail.tags, ['P标签1', 'P标签2']);
      expect(json['cover_image_id'], 'picacg:p1');

      final eh = onlineComicDetailFromEh(_ehGallery(), fetchedAt: _t0);
      final ehJson = aiComicDetailJson(eh);
      (ehJson['author'] as List<String>).add('新人');
      expect(eh.authors, ['画师A', '画师B']);
    });
  });

  group('aiComicDetailJson · JS 源走 JS 形状；未知来源仍抛 StateError（127）', () {
    test('JS 源返回 JS 详情 JSON（127 起不再抛）', () {
      final js = OnlineComicDetail(
        sourceKey: 'custom_js_foo',
        target: 'js:custom_js_foo:1',
        id: '1',
        fetchedAt: _t0,
      );
      final json = aiComicDetailJson(js);
      expect(json['source'], 'custom_js_foo');
      expect(json['id'], '1');
      expect(json['title'], '');
      expect(json['tags'], <String>[]);
      expect(json['chapters'], <Object?>[]);
      expect(json['pageCount'], 0);
    });
    test('未知来源仍抛 StateError', () {
      final unknown =
          OnlineComicDetail(sourceKey: 'nope', target: 't', id: 't', fetchedAt: _t0);
      expect(() => aiComicDetailJson(unknown), throwsStateError);
    });
  });

  group('normalizeAiDetailId 矩阵（D-13）', () {
    test('jm：剥 ^jm（大小写不敏感），其余原样', () {
      expect(normalizeAiDetailId('jm', 'jm123'), '123');
      expect(normalizeAiDetailId('jm', 'JM123'), '123');
      expect(normalizeAiDetailId('jm', 'Jm123'), '123');
      expect(normalizeAiDetailId('jm', '123'), '123');
      expect(normalizeAiDetailId('jm', '  jm123  '), '123');
      expect(normalizeAiDetailId('jm', 'jm'), '');
      // 非数字不再二次校验：留给统一入口 invalidTarget（旧代码同样直接请求）。
      expect(normalizeAiDetailId('jm', 'abc'), 'abc');
      expect(normalizeAiDetailId('jm', 'jjm123'), 'jjm123');
    });

    test('nhentai：剥 ^nhentai 再剥 ^nh（均大小写不敏感）', () {
      expect(normalizeAiDetailId('nhentai', 'nhentai123'), '123');
      expect(normalizeAiDetailId('nhentai', 'Nhentai123'), '123');
      expect(normalizeAiDetailId('nhentai', 'NHENTAI123'), '123');
      expect(normalizeAiDetailId('nhentai', 'nh123'), '123');
      expect(normalizeAiDetailId('nhentai', 'NH123'), '123');
      expect(normalizeAiDetailId('nhentai', '123'), '123');
      expect(normalizeAiDetailId('nhentai', 'nhentai'), '');
      expect(normalizeAiDetailId('nhentai', 'nh'), '');
      expect(normalizeAiDetailId('nhentai', 'NHTEST'), 'TEST');
    });

    test('pixiv：剥 ^pixiv（大小写不敏感）；链接不剥（P0 不扩链接→id）', () {
      expect(normalizeAiDetailId('pixiv', 'pixiv123'), '123');
      expect(normalizeAiDetailId('pixiv', 'Pixiv123'), '123');
      expect(normalizeAiDetailId('pixiv', 'PIXIV123'), '123');
      expect(normalizeAiDetailId('pixiv', '123'), '123');
      expect(normalizeAiDetailId('pixiv', 'pixiv'), '');
      const link = 'https://www.pixiv.net/artworks/123';
      expect(normalizeAiDetailId('pixiv', link), link);
    });

    test('picacg / komiic：只 trim 不剥前缀；EH 完整链接原样；空串保持空串', () {
      expect(normalizeAiDetailId('picacg', 'p123'), 'p123');
      expect(normalizeAiDetailId('picacg', '  p123  '), 'p123');
      expect(normalizeAiDetailId('komiic', 'k123'), 'k123');
      expect(normalizeAiDetailId('komiic', 'jm123'), 'jm123');
      expect(normalizeAiDetailId('ehentai', _ehLink), _ehLink);
      // EH 带 query 的 text-only 链接也不剥（P0 保持旧输入形态）。
      const ehQuery = 'https://e-hentai.org/g/42/abc/?p=1&nw=1';
      expect(normalizeAiDetailId('ehentai', ehQuery), ehQuery);
      expect(normalizeAiDetailId('jm', ''), '');
      expect(normalizeAiDetailId('nhentai', '   '), '');
      expect(normalizeAiDetailId('pixiv', ''), '');
      expect(normalizeAiDetailId('picacg', ''), '');
      // 未知 source：不剥，仅 trim（由调用方/统一入口判 unsupported）。
      expect(normalizeAiDetailId('unknown', '  jm123 '), 'jm123');
    });
  });

  group('flattenEhTags 搬家后仍可从旧 import 路径使用', () {
    test('从 get_comic_detail_tool.dart import 的 flattenEhTags 仍按 namespace:tag 拍平', () {
      expect(
        tool.flattenEhTags(const {
          'female': ['big breasts'],
          'male': ['glasses'],
        }),
        ['female:big breasts', 'male:glasses'],
      );
      expect(tool.flattenEhTags(const {}), isEmpty);
      expect(
        tool.flattenEhTags(const {
          'artist': ['a', 'b', 'c'],
        }),
        ['artist:a', 'artist:b', 'artist:c'],
      );
      // 与适配层本体同一实现（export 只是转出，不是第二份定义）。
      expect(flattenEhTags(const {'artist': ['x']}), tool.flattenEhTags(const {'artist': ['x']}));
    });
  });

  group('aiDownloadableSources（T1 决定放适配层，供下载两处共用）', () {
    test('6 个内置源都可下载；JS 源仍不支持', () {
      expect(aiDownloadableSources, {
        'picacg',
        'jm',
        'ehentai',
        'nhentai',
        'pixiv',
        'komiic',
      });
      expect(aiDownloadableSources.contains('custom_js_foo'), isFalse);
    });
  });
}
