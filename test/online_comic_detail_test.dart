/// 122 号计划 T5：统一详情获取能力（`online_comic_detail.dart` / `online_detail_info.dart`）
/// 的定向测试。
///
/// 不联网：完整入口用注入的 `detailFetcher`；默认分派只走假 JS 运行时（不建真引擎）；
/// 内置源只验证「非法 target 提前返回、不发请求」。缓存 / 单飞 / TTL / 容量用假时钟
/// 或注入 fetcher。120 的 `OnlineDetailInfo` 兼容语义另有 `online_detail_info_test.dart`。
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
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';

const String _ehLink = 'https://e-hentai.org/g/220980/abc123def/';
final DateTime _t0 = DateTime(2026, 12, 21, 10, 0, 0);

// ---------------------------------------------------------------------------
// 测试夹具：OnlineDetailInfo / OnlineComicDetail / FetchResult
// ---------------------------------------------------------------------------

OnlineDetailInfo _info(
  String target, {
  String sourceKey = 'jm',
  List<String> tags = const ['旧标签'],
  String? title,
  String? author,
  String? coverPath,
  String? uploader,
  String? subTitle,
  DateTime? fetchedAt,
}) =>
    OnlineDetailInfo(
      sourceKey: sourceKey,
      target: onlineDetailCanonicalTarget(sourceKey, target) ?? target,
      tags: tags,
      fetchedAt: fetchedAt ?? _t0,
      title: title,
      author: author,
      coverPath: coverPath,
      uploader: uploader,
      subTitle: subTitle,
    );

OnlineComicDetail _detail(
  String target, {
  String sourceKey = 'jm',
  String? id,
  String? title = '新标题',
  String? subTitle,
  String? author = '新作者',
  String? uploader,
  String? coverUrl = 'https://img.example.com/new.jpg',
  String? description = '新简介',
  List<String> tags = const ['新标签'],
  List<OnlineComicChapter> chapters = const <OnlineComicChapter>[
    OnlineComicChapter(id: 'c1', name: '第1话'),
  ],
  int? chapterCount,
  DateTime? fetchedAt,
}) =>
    OnlineComicDetail(
      sourceKey: sourceKey,
      target: onlineDetailCanonicalTarget(sourceKey, target) ?? target,
      id: id ?? target,
      title: title,
      subTitle: subTitle,
      author: author,
      uploader: uploader,
      coverUrl: coverUrl,
      description: description,
      tags: tags,
      chapterCount: chapterCount ?? (chapters.isEmpty ? null : chapters.length),
      chapters: chapters,
      fetchedAt: fetchedAt ?? _t0,
    );

OnlineComicDetailFetchResult _ok(OnlineComicDetail detail, {Object? raw}) =>
    OnlineComicDetailFetchResult.success(detail, rawDetail: raw);

void _expectSameInfo(OnlineDetailInfo actual, OnlineDetailInfo expected,
    {String? reason}) {
  expect(actual.sourceKey, expected.sourceKey, reason: reason);
  expect(actual.target, expected.target, reason: reason);
  expect(actual.title, expected.title, reason: reason);
  expect(actual.author, expected.author, reason: reason);
  expect(actual.coverPath, expected.coverPath, reason: reason);
  expect(actual.uploader, expected.uploader, reason: reason);
  expect(actual.subTitle, expected.subTitle, reason: reason);
  expect(actual.tags, expected.tags, reason: reason);
  expect(actual.fetchedAt, expected.fetchedAt, reason: reason);
}

// ---------------------------------------------------------------------------
// 各源详情夹具（字段依据 AI `_xxxJson` / 120 映射测试）
// ---------------------------------------------------------------------------

JmComicInfo _jmInfo({
  String id = '123',
  String title = 'JM标题',
  List<String> authors = const ['作者A', '作者B'],
  List<String> tags = const ['全量标签1', '全量标签2'],
  List<String> categoryTags = const ['列表分类'],
  String description = 'JM简介',
  int likes = 0,
  int views = 0,
  int comments = 0,
  Map<int, String> series = const <int, String>{},
  List<String> epNames = const <String>[],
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
      categoryTags: categoryTags,
    );

PicacgComicItem _picacgInfo({
  String id = 'p1',
  String title = 'Picacg标题',
  String author = 'Picacg作者',
  String path = 'https://img.example.com/p.jpg',
  List<String> tags = const ['P标签1', 'P标签2'],
  List<String> eps = const <String>[],
  int epsCount = 0,
  int pagesCount = 0,
  String updatedAt = '',
  int likes = 0,
  int comments = 0,
  String detailDescription = '',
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

Gallery _ehGallery({
  String title = 'EH标题',
  String? subTitle = 'EH副标题',
  String uploader = '上传者X',
  String coverPath = 'https://img.example.com/eh.jpg',
  String link = _ehLink,
  Map<String, List<String>> tags = const {
    'artist': ['画师A', '画师B'],
    'female': ['标签1'],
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
  int views = 0,
  int favoriteCount = 0,
  List<KomiicChapter> chapters = const <KomiicChapter>[],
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
  int pageCount = 1,
  int illustType = 0,
  int likeCount = 0,
  int viewCount = 0,
  int commentCount = 0,
  int width = 100,
  int height = 100,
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

const JsComicDetail _jsComicDetail = JsComicDetail(
  id: 'work-1',
  title: 'JS标题',
  subTitle: 'JS副标题',
  cover: 'https://img.example.com/js.jpg',
  description: 'JS简介',
  tags: ['JS标签1', 'JS标签2'],
  tagCategories: {
    '分類': ['JS标签1'],
    '頁數': ['JS标签2'],
  },
  chapters: {'c1': '第1话', 'c2': '第2话', 'c3': '番外'},
  chapterGroups: {
    '正文': ['c1', 'c2'],
    '番外': ['c3'],
  },
  maxPage: 26,
  likesCount: 7,
  commentCount: 3,
  uploader: '上传者',
  updateTime: '2026-12-20',
  uploadTime: '2026-12-19',
  stars: 4.5,
  thumbnails: ['https://img.example.com/t1.jpg', 'https://img.example.com/t2.jpg'],
);

// ---------------------------------------------------------------------------
// JS 假运行时（不建真引擎）
// ---------------------------------------------------------------------------

class _FakeJsHost extends JsEngineHost {
  _FakeJsHost(this.jsKey) : super(sourceKey: jsKey);

  final String jsKey;
  bool hasLoadInfo = true;
  bool throwOnLoadInfo = false;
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
    if (path == 'comic.loadInfo') {
      if (throwOnLoadInfo) throw StateError('loadInfo boom');
      return detail;
    }
    return <String, Object?>{};
  }
}

JsSourceRuntime _fakeJsRuntime(String jsKey, _FakeJsHost host) =>
    JsSourceRuntime(
      record: JsSourceRecord(
        key: jsKey,
        name: '122 统一详情测试源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: host,
      store: JsSourceStore(Directory(
          p.join(Directory.systemTemp.path, 'pk_online_comic_detail_store_$jsKey'))),
    );

void main() {
  setUp(clearOnlineDetailInfoCache);

  // =========================================================================
  // T1 映射
  // =========================================================================
  group('T1 7 源完整映射：字段齐全', () {
    test('picacg：title/author/cover/description/计数/章节/更新时间/likes', () {
      final detail = onlineComicDetailFromPicacg(
        _picacgInfo(
          eps: const ['ep-1', 'ep-2'],
          epsCount: 2,
          pagesCount: 10,
          updatedAt: '2026-12-20T12:00:00Z',
          likes: 5,
          comments: 3,
          detailDescription: 'P 简介',
        ),
        fetchedAt: _t0,
      );
      expect(detail.sourceKey, 'picacg');
      expect(detail.target, 'p1');
      expect(detail.id, 'p1');
      expect(detail.title, 'Picacg标题');
      expect(detail.subTitle, isNull);
      expect(detail.author, 'Picacg作者');
      expect(detail.authors, ['Picacg作者']);
      expect(detail.uploader, isNull);
      expect(detail.coverUrl, 'https://img.example.com/p.jpg');
      expect(detail.description, 'P 简介');
      expect(detail.tags, ['P标签1', 'P标签2']);
      expect(detail.tagCategories, isEmpty);
      expect(detail.pageCount, 10);
      expect(detail.chapterCount, 2);
      expect(detail.chapters.map((c) => c.id).toList(), ['ep-1', 'ep-2']);
      expect(detail.chapters.map((c) => c.name).toList(), ['ep-1', 'ep-2']);
      expect(detail.chapters.every((c) => !c.isBook && c.group == null), isTrue);
      expect(detail.status, isNull);
      expect(detail.year, isNull);
      expect(detail.updateTime, '2026-12-20T12:00:00Z');
      expect(detail.publishTime, isNull);
      expect(detail.stars, isNull);
      expect(detail.likeCount, 5);
      expect(detail.commentCount, 3);
      expect(detail.viewCount, isNull);
      expect(detail.favoriteCount, isNull);
      expect(detail.sourceExtras, isEmpty);
      expect(detail.thumbnails, isNull);
      expect(detail.fetchedAt, _t0);
    });

    test('jm：authors 列表 / author join / 全量 tags / description / 计数 / 章节按 sort 序', () {
      final detail = onlineComicDetailFromJm(
        _jmInfo(
          description: 'JM 简介',
          likes: 11,
          views: 22,
          comments: 33,
          series: const {2: 'c2', 1: 'c1', 3: 'c3'},
          epNames: const ['第一话', '第二话'],
        ),
        target: 'jm123',
        fetchedAt: _t0,
      );
      expect(detail.sourceKey, 'jm');
      expect(detail.target, '123');
      expect(detail.id, '123');
      expect(detail.title, 'JM标题');
      expect(detail.author, '作者A, 作者B');
      expect(detail.authors, ['作者A', '作者B']);
      expect(detail.coverUrl, 'https://cdn.example.com/jm-cover.jpg');
      expect(detail.description, 'JM 简介');
      expect(detail.tags, ['全量标签1', '全量标签2']);
      expect(detail.tags, isNot(contains('列表分类')));
      expect(detail.tagCategories, isEmpty);
      expect(detail.pageCount, isNull);
      expect(detail.chapterCount, 3);
      expect(detail.chapters.map((c) => c.id).toList(), ['c1', 'c2', 'c3']);
      expect(
        detail.chapters.map((c) => c.name).toList(),
        ['第一话', '第二话', '第3章'],
        reason: 'epNames 用完后回退「第 N 章」',
      );
      expect(detail.likeCount, 11);
      expect(detail.viewCount, 22);
      expect(detail.commentCount, 33);
      expect(detail.favoriteCount, isNull);
      expect(detail.updateTime, isNull);
      expect(detail.publishTime, isNull);
      expect(detail.stars, isNull);
      expect(detail.sourceExtras, isEmpty);
      expect(detail.fetchedAt, _t0);
    });

    test('ehentai：id=getGalleryId(link) / 裸值 tags + 原桶 tagCategories / author / stars / pageCount / uploader', () {
      final detail = onlineComicDetailFromEh(
        _ehGallery(
          time: '2026-12-20 08:00',
          stars: 4.5,
          maxPage: '20',
        ),
        fetchedAt: _t0,
      );
      expect(detail.sourceKey, 'ehentai');
      expect(detail.target, _ehLink);
      expect(detail.id, '220980-abc123def');
      expect(detail.title, 'EH标题');
      expect(detail.subTitle, 'EH副标题');
      expect(detail.author, '画师A, 画师B');
      expect(detail.authors, ['画师A', '画师B']);
      expect(detail.uploader, '上传者X');
      expect(detail.coverUrl, 'https://img.example.com/eh.jpg');
      expect(detail.description, isNull);
      expect(detail.tags, ['画师A', '画师B', '标签1']);
      expect(detail.tags.any((t) => t.contains(':')), isFalse,
          reason: '统一 tags 用 flattenDetailTags 裸值（不是 namespace:tag）');
      expect(detail.tagCategories.keys.toList(), ['artist', 'female']);
      expect(detail.tagCategories['artist'], ['画师A', '画师B']);
      expect(detail.tagCategories['female'], ['标签1']);
      expect(detail.pageCount, 20);
      expect(detail.chapterCount, isNull);
      expect(detail.chapters, isEmpty);
      expect(detail.updateTime, '2026-12-20 08:00');
      expect(detail.publishTime, isNull);
      expect(detail.stars, 4.5);
      expect(detail.likeCount, isNull);
      expect(detail.viewCount, isNull);
      expect(detail.commentCount, isNull);
      expect(detail.favoriteCount, isNull);
      expect(detail.sourceExtras, isEmpty);
      expect(detail.fetchedAt, _t0);

      final noSubTitle = onlineComicDetailFromEh(
        _ehGallery(subTitle: '  '),
        fetchedAt: _t0,
      );
      expect(noSubTitle.subTitle, isNull, reason: 'EH subTitle 空白归一为 null');
    });

    test('nhentai：全桶 tags + 原桶 tagCategories / Artists author / pageCount=thumbnails.length', () {
      final detail = onlineComicDetailFromNhentai(
        _nhComic(thumbnails: const ['t1', 't2', 't3']),
        fetchedAt: _t0,
      );
      expect(detail.sourceKey, 'nhentai');
      expect(detail.target, '456');
      expect(detail.id, '456');
      expect(detail.title, 'NH标题');
      expect(detail.subTitle, '副标题');
      expect(detail.author, '画师A, 画师B');
      expect(detail.authors, ['画师A', '画师B']);
      expect(detail.coverUrl, 'https://img.example.com/nh.jpg');
      expect(detail.description, isNull);
      expect(detail.tags, ['画师A', '画师B', '标签1', '标签2', 'english']);
      expect(detail.tagCategories.keys.toList(), ['Artists', 'Tags', 'Languages']);
      expect(detail.tagCategories['Artists'], ['画师A', '画师B']);
      expect(detail.tagCategories['Tags'], ['标签1', '标签2']);
      expect(detail.tagCategories['Languages'], ['english']);
      expect(detail.pageCount, 3);
      expect(detail.chapterCount, isNull);
      expect(detail.chapters, isEmpty);
      expect(detail.updateTime, isNull);
      expect(detail.stars, isNull);
      expect(detail.sourceExtras, isEmpty);
      expect(detail.fetchedAt, _t0);

      final noSubTitle = onlineComicDetailFromNhentai(
        _nhComic(subTitle: '  '),
        fetchedAt: _t0,
      );
      expect(noSubTitle.subTitle, isNull, reason: 'NH subTitle 空白归一为 null');
    });

    test('komiic：authors / chapters{displayName,isBook} / status / year / views / favoriteCount', () {
      final detail = onlineComicDetailFromKomiic(
        _komiicInfo(
          description: 'Komiic简介',
          status: '连载',
          year: '2026',
          updateTime: '2026-12-20',
          views: 100,
          favoriteCount: 9,
          chapters: const [
            KomiicChapter(
                id: 'c1', serial: '1', type: 'chapter', dateUpdated: '2026-12-20'),
            KomiicChapter(
                id: 'b1', serial: '1', type: 'book', dateUpdated: '2026-12-20'),
          ],
        ),
        fetchedAt: _t0,
      );
      expect(detail.sourceKey, 'komiic');
      expect(detail.target, 'k1');
      expect(detail.id, 'k1');
      expect(detail.title, 'Komiic标题');
      expect(detail.author, 'K作者A, K作者B');
      expect(detail.authors, ['K作者A', 'K作者B']);
      expect(detail.coverUrl, 'https://img.example.com/k.jpg');
      expect(detail.description, 'Komiic简介');
      expect(detail.tags, ['K标签1']);
      expect(detail.tagCategories, isEmpty);
      expect(detail.pageCount, isNull, reason: 'Komiic 是章节制，无总页数');
      expect(detail.chapterCount, 2);
      expect(detail.chapters.map((c) => c.id).toList(), ['c1', 'b1']);
      expect(detail.chapters.map((c) => c.name).toList(), ['1', '卷1']);
      expect(detail.chapters.map((c) => c.isBook).toList(), [false, true]);
      expect(detail.chapters.every((c) => c.group == null), isTrue);
      expect(detail.status, '连载');
      expect(detail.year, '2026');
      expect(detail.updateTime, '2026-12-20');
      expect(detail.publishTime, isNull);
      expect(detail.stars, isNull);
      expect(detail.likeCount, isNull);
      expect(detail.viewCount, 100);
      expect(detail.commentCount, isNull);
      expect(detail.favoriteCount, 9);
      expect(detail.sourceExtras, isEmpty);
      expect(detail.fetchedAt, _t0);
    });

    test('pixiv：pageCount / counts / description / updateTime=uploadDate / sourceExtras（isUgoira 由 illustType 推）', () {
      final detail = onlineComicDetailFromPixiv(
        _pixivInfo(
          description: 'Pixiv 简介',
          pageCount: 8,
          illustType: 2,
          likeCount: 12,
          viewCount: 34,
          commentCount: 5,
          width: 1200,
          height: 1600,
          uploadDate: '2026-12-20T00:00:00+09:00',
        ),
        fetchedAt: _t0,
      );
      expect(detail.sourceKey, 'pixiv');
      expect(detail.target, '789');
      expect(detail.id, '789');
      expect(detail.title, 'Pixiv标题');
      expect(detail.author, 'Pixiv作者');
      expect(detail.authors, ['Pixiv作者']);
      expect(detail.coverUrl, 'https://img.example.com/px.jpg');
      expect(detail.description, 'Pixiv 简介');
      expect(detail.tags, ['P标签']);
      expect(detail.tagCategories, isEmpty);
      expect(detail.pageCount, 8);
      expect(detail.chapterCount, isNull);
      expect(detail.chapters, isEmpty);
      expect(detail.updateTime, '2026-12-20T00:00:00+09:00');
      expect(detail.publishTime, isNull);
      expect(detail.stars, isNull);
      expect(detail.likeCount, 12);
      expect(detail.viewCount, 34);
      expect(detail.commentCount, 5);
      expect(detail.favoriteCount, isNull);
      expect(detail.sourceExtras, {
        'authorId': '1',
        'illustType': 2,
        'isUgoira': true,
        'viewCount': 34,
        'width': 1200,
        'height': 1600,
      });
      expect(detail.fetchedAt, _t0);

      final nonUgoira = onlineComicDetailFromPixiv(
        _pixivInfo(illustType: 0, author: '  '),
        fetchedAt: _t0,
      );
      expect(nonUgoira.author, isNull);
      expect(nonUgoira.authors, isEmpty);
      expect(nonUgoira.sourceExtras['isUgoira'], isFalse);
    });

    test('js：subTitle/uploader/author 回退 / tagCategories / chapters(group) / publishTime=uploadTime / stars / thumbnails', () {
      final detail = onlineComicDetailFromJs(
        _jsComicDetail,
        sourceKey: 'custom_js_x',
        fetchedAt: _t0,
      );
      expect(detail.sourceKey, 'custom_js_x');
      expect(detail.target, 'js:custom_js_x:work-1');
      expect(detail.id, 'work-1');
      expect(detail.title, 'JS标题');
      expect(detail.subTitle, 'JS副标题');
      expect(detail.author, '上传者');
      expect(detail.authors, ['上传者']);
      expect(detail.uploader, '上传者');
      expect(detail.coverUrl, 'https://img.example.com/js.jpg');
      expect(detail.description, 'JS简介');
      expect(detail.tags, ['JS标签1', 'JS标签2']);
      expect(detail.tagCategories.keys.toList(), ['分類', '頁數']);
      expect(detail.tagCategories['分類'], ['JS标签1']);
      expect(detail.tagCategories['頁數'], ['JS标签2']);
      expect(detail.pageCount, 26);
      expect(detail.chapterCount, 3);
      expect(detail.chapters.map((c) => c.id).toList(), ['c1', 'c2', 'c3']);
      expect(detail.chapters.map((c) => c.name).toList(), ['第1话', '第2话', '番外']);
      expect(
        detail.chapters.map((c) => c.group).toList(),
        ['正文', '正文', '番外'],
        reason: 'chapterGroups 的组归属写进 OnlineComicChapter.group，chapters 保序',
      );
      expect(detail.chapters.every((c) => !c.isBook), isTrue);
      expect(detail.updateTime, '2026-12-20');
      expect(detail.publishTime, '2026-12-19');
      expect(detail.stars, 4.5);
      expect(detail.likeCount, 7);
      expect(detail.commentCount, 3);
      expect(detail.viewCount, isNull);
      expect(detail.favoriteCount, isNull);
      expect(detail.thumbnails, [
        'https://img.example.com/t1.jpg',
        'https://img.example.com/t2.jpg',
      ]);
      expect(detail.sourceExtras, isEmpty);
      expect(detail.fetchedAt, _t0);

      // uploader 缺失 → author 回退 subTitle；thumbnails 缺失 → null（不是 []）。
      const noUploader = JsComicDetail(
        id: 'w2',
        title: 't',
        subTitle: ' 副标题 ',
      );
      final fallback =
          onlineComicDetailFromJs(noUploader, sourceKey: 'custom_js_x');
      expect(fallback.author, '副标题');
      expect(fallback.authors, ['副标题']);
      expect(fallback.target, 'js:custom_js_x:w2');
      expect(fallback.thumbnails, isNull);
      expect(fallback.publishTime, isNull);
      expect(fallback.tagCategories, isEmpty);

      const neither = JsComicDetail(id: 'w3', title: 't', subTitle: '  ');
      final empty = onlineComicDetailFromJs(neither, sourceKey: 'custom_js_x');
      expect(empty.author, isNull);
      expect(empty.authors, isEmpty);
      expect(empty.subTitle, isNull, reason: 'JS subTitle 空白归一为 null');
    });

    test('不可变：tags / authors / chapters / tagCategories（含内层）/ sourceExtras / thumbnails', () {
      final eh = onlineComicDetailFromEh(_ehGallery(), fetchedAt: _t0);
      expect(() => eh.tags.add('x'), throwsUnsupportedError);
      expect(() => eh.authors.add('x'), throwsUnsupportedError);
      expect(
        () => eh.chapters.add(const OnlineComicChapter(id: 'c', name: 'n')),
        throwsUnsupportedError,
      );
      expect(() => eh.tagCategories['artist']!.add('x'), throwsUnsupportedError);
      expect(() => eh.tagCategories['new'] = <String>['x'], throwsUnsupportedError);

      final px = onlineComicDetailFromPixiv(_pixivInfo(), fetchedAt: _t0);
      expect(() => px.sourceExtras['x'] = 1, throwsUnsupportedError);

      final js = onlineComicDetailFromJs(_jsComicDetail,
          sourceKey: 'custom_js_x', fetchedAt: _t0);
      expect(() => js.tags.add('x'), throwsUnsupportedError);
      expect(() => js.author == null ? null : js.authors.add('x'),
          throwsUnsupportedError);
      expect(
        () => js.chapters.add(const OnlineComicChapter(id: 'c', name: 'n')),
        throwsUnsupportedError,
      );
      expect(() => js.thumbnails!.add('x'), throwsUnsupportedError);
      expect(() => js.tagCategories['分類']!.add('x'), throwsUnsupportedError);

      final jm = onlineComicDetailFromJm(_jmInfo(), fetchedAt: _t0);
      expect(() => jm.authors.add('x'), throwsUnsupportedError);
      final jmAuthors = jm.authors;
      expect(jmAuthors, ['作者A', '作者B']);
    });

    test('S2：映射传 target=点击 id（≠详情 id）时 target 用点击 target、id 保留源侧 id', () {
      final p = onlineComicDetailFromPicacg(_picacgInfo(id: 'p-detail'),
          target: 'p-click');
      expect(p.target, 'p-click');
      expect(p.id, 'p-detail');

      final j = onlineComicDetailFromJm(_jmInfo(id: '456'), target: '123');
      expect(j.target, '123');
      expect(j.id, '456');

      final e = onlineComicDetailFromEh(_ehGallery(link: _ehLink),
          target: 'https://e-hentai.org/g/999999/zzz999aaa/');
      expect(e.target, 'https://e-hentai.org/g/999999/zzz999aaa/');
      expect(e.id, '220980-abc123def');

      final nh = onlineComicDetailFromNhentai(_nhComic(id: '456'), target: '789');
      expect(nh.target, '789');
      expect(nh.id, '456');

      final k = onlineComicDetailFromKomiic(_komiicInfo(id: 'k-detail'),
          target: 'k-click');
      expect(k.target, 'k-click');
      expect(k.id, 'k-detail');

      final px = onlineComicDetailFromPixiv(_pixivInfo(id: '789'), target: '987');
      expect(px.target, '987', reason: '纯数字 target canonical 后仍是 987');
      expect(px.id, '789');

      final js = onlineComicDetailFromJs(
        const JsComicDetail(id: 'detail-other', title: 't', tags: ['x']),
        sourceKey: 'custom_js_x',
        target: 'clicked-7',
      );
      expect(js.target, 'js:custom_js_x:clicked-7');
      expect(js.id, 'detail-other');
    });

    test('toOnlineDetailInfo 投影映射 8 字段（coverPath←coverUrl、tags 共享不可变、fetchedAt）', () {
      final detail = _detail(
        '123',
        title: '标题',
        author: '作者',
        coverUrl: 'https://img.example.com/cover.jpg',
        uploader: '上传者',
        subTitle: '副标题',
        tags: const ['标签A', '标签B'],
      );
      final info = detail.toOnlineDetailInfo();
      expect(info.sourceKey, 'jm');
      expect(info.target, '123');
      expect(info.title, '标题');
      expect(info.author, '作者');
      expect(info.coverPath, 'https://img.example.com/cover.jpg');
      expect(info.uploader, '上传者');
      expect(info.subTitle, '副标题');
      expect(info.tags, ['标签A', '标签B']);
      expect(identical(info.tags, detail.tags), isTrue);
      expect(info.fetchedAt, _t0);
    });

    test('旧映射（120 兼容）与完整映射投影逐字段一致（7 源）', () {
      final cases = <(String, OnlineDetailInfo, OnlineDetailInfo)>[
        (
          'picacg',
          onlineDetailInfoFromPicacg(_picacgInfo(),
              target: 'p-click', fetchedAt: _t0),
          onlineComicDetailFromPicacg(_picacgInfo(),
                  target: 'p-click', fetchedAt: _t0)
              .toOnlineDetailInfo(),
        ),
        (
          'jm',
          onlineDetailInfoFromJm(_jmInfo(), target: 'jm123', fetchedAt: _t0),
          onlineComicDetailFromJm(_jmInfo(), target: 'jm123', fetchedAt: _t0)
              .toOnlineDetailInfo(),
        ),
        (
          'ehentai',
          onlineDetailInfoFromEh(_ehGallery(), fetchedAt: _t0),
          onlineComicDetailFromEh(_ehGallery(), fetchedAt: _t0)
              .toOnlineDetailInfo(),
        ),
        (
          'nhentai',
          onlineDetailInfoFromNhentai(_nhComic(), fetchedAt: _t0),
          onlineComicDetailFromNhentai(_nhComic(), fetchedAt: _t0)
              .toOnlineDetailInfo(),
        ),
        (
          'komiic',
          onlineDetailInfoFromKomiic(_komiicInfo(), fetchedAt: _t0),
          onlineComicDetailFromKomiic(_komiicInfo(), fetchedAt: _t0)
              .toOnlineDetailInfo(),
        ),
        (
          'pixiv',
          onlineDetailInfoFromPixiv(_pixivInfo(), fetchedAt: _t0),
          onlineComicDetailFromPixiv(_pixivInfo(), fetchedAt: _t0)
              .toOnlineDetailInfo(),
        ),
        (
          'js',
          onlineDetailInfoFromJs(_jsComicDetail,
              sourceKey: 'custom_js_x', fetchedAt: _t0),
          onlineComicDetailFromJs(_jsComicDetail,
                  sourceKey: 'custom_js_x', fetchedAt: _t0)
              .toOnlineDetailInfo(),
        ),
      ];
      for (final (name, oldMapping, projected) in cases) {
        _expectSameInfo(projected, oldMapping, reason: name);
      }

      // 旧映射的 120 既有期望值（防止投影把口径改坏）。
      final ehInfo = onlineDetailInfoFromEh(_ehGallery(), fetchedAt: _t0);
      expect(ehInfo.tags, ['画师A', '画师B', '标签1']);
      expect(ehInfo.author, '画师A, 画师B');
      expect(ehInfo.uploader, '上传者X');
      expect(ehInfo.target, _ehLink);
      final nhInfo = onlineDetailInfoFromNhentai(_nhComic(), fetchedAt: _t0);
      expect(nhInfo.tags, ['画师A', '画师B', '标签1', '标签2', 'english']);
      expect(nhInfo.author, '画师A, 画师B');
      final jmInfo = onlineDetailInfoFromJm(_jmInfo(), fetchedAt: _t0);
      expect(jmInfo.author, '作者A, 作者B');
      expect(jmInfo.tags, ['全量标签1', '全量标签2']);
      final jsInfo = onlineDetailInfoFromJs(_jsComicDetail,
          sourceKey: 'custom_js_x', fetchedAt: _t0);
      expect(jsInfo.author, '上传者');
      expect(jsInfo.subTitle, 'JS副标题');
      expect(jsInfo.target, 'js:custom_js_x:work-1');
      final pxInfo = onlineDetailInfoFromPixiv(_pixivInfo(), fetchedAt: _t0);
      expect(pxInfo.author, 'Pixiv作者');
      expect(pxInfo.coverPath, 'https://img.example.com/px.jpg');
      final kInfo = onlineDetailInfoFromKomiic(_komiicInfo(), fetchedAt: _t0);
      expect(kInfo.author, 'K作者A, K作者B');
      final pInfo = onlineDetailInfoFromPicacg(_picacgInfo(), fetchedAt: _t0);
      expect(pInfo.author, 'Picacg作者');
      expect(pInfo.coverPath, 'https://img.example.com/p.jpg');
    });
  });

  // =========================================================================
  // T2 失败分类
  // =========================================================================
  group('T2 失败分类：invalidTarget / unsupportedSource / unsupportedDetail / failed', () {
    test('unsupportedSource：空 / 未知 / 声明式源；不发请求、不缓存、不可重试', () async {
      for (final sourceKey in ['', '   ', 'unknown-source', 'custom_declarative']) {
        var calls = 0;
        final result = await fetchOnlineComicDetail(
          sourceKey: sourceKey,
          target: '1',
          detailFetcher: (_, __) async {
            calls++;
            return _ok(_detail('1'));
          },
        );
        expect(result.failureKind, OnlineComicDetailFailureKind.unsupportedSource,
            reason: 'sourceKey="$sourceKey"');
        expect(result.isSuccess, isFalse);
        expect(result.retryable, isFalse);
        expect(result.errorMessage, '不支持的详情来源');
        expect(result.detail, isNull);
        expect(result.rawDetail, isNull);
        expect(result.fromCache, isFalse);
        expect(calls, 0, reason: '未知源不得发请求');
      }
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('invalidTarget：canonical 为 null（jm-abc / gid-token / 非 pixiv / 空白）；不发请求、不缓存', () async {
      final cases = <(String, String)>[
        ('jm', 'jm-abc'),
        ('ehentai', 'gid-token'),
        ('pixiv', 'not-a-pixiv'),
        ('jm', '   '),
        ('nhentai', 'nhentai-x'),
      ];
      for (final (sourceKey, target) in cases) {
        var calls = 0;
        final result = await fetchOnlineComicDetail(
          sourceKey: sourceKey,
          target: target,
          detailFetcher: (_, __) async {
            calls++;
            return _ok(_detail('1'));
          },
        );
        expect(result.failureKind, OnlineComicDetailFailureKind.invalidTarget,
            reason: '$sourceKey/$target');
        expect(result.retryable, isFalse);
        expect(result.errorMessage, '作品标识无效或缺失');
        expect(result.detail, isNull);
        expect(calls, 0, reason: '非法 target 不得发请求');
      }
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('注入 fetcher 返回的失败结果按分类透传（4 种 kind + retryable 语义）', () async {
      for (final kind in OnlineComicDetailFailureKind.values) {
        final result = await fetchOnlineComicDetail(
          sourceKey: 'jm',
          target: '123',
          detailFetcher: (_, __) async =>
              OnlineComicDetailFetchResult.failure(kind, errorMessage: '自定义失败'),
        );
        expect(result.failureKind, kind);
        expect(result.errorMessage, '自定义失败');
        expect(result.isSuccess, isFalse);
        expect(result.retryable, kind == OnlineComicDetailFailureKind.failed);
        expect(result.fromCache, isFalse);
      }
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('失败结果缺省 errorMessage 用该分类的建议文案', () async {
      final result = await fetchOnlineComicDetail(
        sourceKey: 'jm',
        target: '123',
        detailFetcher: (_, __) async => OnlineComicDetailFetchResult.failure(
            OnlineComicDetailFailureKind.unsupportedDetail),
      );
      expect(result.errorMessage, '该源未提供作品详情接口（comic.loadInfo）');
    });

    test('注入 fetcher 返回 success 但 detail == null → failed（契约违例，可重试）', () async {
      final result = await fetchOnlineComicDetail(
        sourceKey: 'jm',
        target: '123',
        detailFetcher: (_, __) async => const OnlineComicDetailFetchResult(),
      );
      expect(result.failureKind, OnlineComicDetailFailureKind.failed);
      expect(result.retryable, isTrue);
      expect(result.errorMessage, '详情获取结果缺少详情数据');
      expect(result.isSuccess, isFalse);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('注入 fetcher 抛异常（异步 / 同步）→ failed、不抛、不缓存、可重试', () async {
      final asyncFailure = await fetchOnlineComicDetail(
        sourceKey: 'jm',
        target: '123',
        detailFetcher: (_, __) async => throw StateError('async boom'),
      );
      expect(asyncFailure.failureKind, OnlineComicDetailFailureKind.failed);
      expect(asyncFailure.retryable, isTrue);
      expect(asyncFailure.errorMessage, contains('async boom'));

      final syncFailure = await fetchOnlineComicDetail(
        sourceKey: 'jm',
        target: '123',
        detailFetcher: (_, __) => throw StateError('sync boom'),
      );
      expect(syncFailure.failureKind, OnlineComicDetailFailureKind.failed);
      expect(syncFailure.errorMessage, contains('sync boom'));
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('注入 fetcher 收到归一后的 sourceKey 与 canonical target（内置小写 / JS 保留大小写）', () async {
      final received = <(String, String)>[];
      final result = await fetchOnlineComicDetail(
        sourceKey: ' JM ',
        target: 'jm123',
        detailFetcher: (sourceKey, target) async {
          received.add((sourceKey, target));
          return _ok(_detail('123'));
        },
      );
      expect(received, [('jm', '123')]);
      expect(result.detail!.sourceKey, 'jm');
      expect(result.detail!.target, '123');

      final jsReceived = <(String, String)>[];
      await fetchOnlineComicDetail(
        sourceKey: 'custom_js_Wnacg',
        target: 'work-9',
        detailFetcher: (sourceKey, target) async {
          jsReceived.add((sourceKey, target));
          return _ok(_detail('work-9', sourceKey: 'custom_js_Wnacg'));
        },
      );
      expect(jsReceived, [('custom_js_Wnacg', 'js:custom_js_Wnacg:work-9')]);
    });

    test('入口归一：注入 fetcher 返回的 sourceKey/target 与入口不同 → 返回与缓存都用入口身份', () async {
      var calls = 0;
      final odd = OnlineComicDetail(
        sourceKey: 'JM',
        target: 'jm123',
        id: '999',
        title: '错位详情',
        tags: const ['t'],
        fetchedAt: _t0,
      );
      final result = await fetchOnlineComicDetail(
        sourceKey: 'jm',
        target: '123',
        detailFetcher: (_, __) async {
          calls++;
          return _ok(odd, raw: 'RAW');
        },
      );
      expect(calls, 1);
      expect(result.detail!.sourceKey, 'jm');
      expect(result.detail!.target, '123');
      expect(result.detail!.id, '999');
      expect(result.detail!.title, '错位详情');
      expect(result.rawDetail, isNull, reason: '默认不返回 raw');
      final cached = peekOnlineComicDetail(sourceKey: 'jm', target: 'jm123');
      expect(cached, isNotNull);
      expect(cached!.target, '123');
      expect(cached.sourceKey, 'jm');
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123')!.target, '123');
      expect(onlineDetailInfoCacheSize, 1);
    });
  });

  // =========================================================================
  // T2 默认分派（JS 假运行时）
  // =========================================================================
  group('T2 默认分派（JS 假运行时，不建真引擎）', () {
    const jsKey = 'unifieddetail';
    const sourceKey = 'custom_js_$jsKey';
    late _FakeJsHost host;

    Map<String, Object?> jsDetailMap({String id = 'work-1'}) =>
        <String, Object?>{
          'id': id,
          'title': 'JS Book',
          'subTitle': '副標題',
          'cover': 'https://img.example.com/js-cover.jpg',
          'description': 'JS 简介',
          'tags': <String, Object?>{
            '分類': ['漢化', '無修正'],
            '頁數': ['26P'],
          },
          'chapters': <String, Object?>{
            '正文': <String, Object?>{'c1': '第1话', 'c2': '第2话'},
          },
          'uploader': '上傳者甲',
          'updateTime': '2026-12-20',
          'uploadTime': '2026-12-19',
          'stars': 4.5,
          'maxPage': 26,
          'likesCount': 7,
          'commentCount': 3,
          'thumbnails': ['https://img.example.com/t.jpg'],
        };

    setUp(() {
      host = _FakeJsHost(jsKey)..detail = jsDetailMap();
      JsSources.runtimes[jsKey] = _fakeJsRuntime(jsKey, host);
    });

    tearDown(() {
      JsSources.runtimes.remove(jsKey);
      disposeBudget(jsKey);
    });

    test('成功：字段齐全（tags 拍平 + tagCategories 原桶 / chapters group / publishTime）并写完整缓存', () async {
      final result = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
        now: () => _t0,
      );
      expect(result.isSuccess, isTrue, reason: '${result.failureKind} ${result.errorMessage}');
      expect(result.fromCache, isFalse);
      expect(result.failureKind, isNull);
      expect(result.errorMessage, isNull);
      expect(result.rawDetail, isNull, reason: '默认不返回 raw');
      final detail = result.detail!;
      expect(detail.sourceKey, sourceKey);
      expect(detail.target, 'js:$sourceKey:work-1');
      expect(detail.id, 'work-1');
      expect(detail.title, 'JS Book');
      expect(detail.subTitle, '副標題');
      expect(detail.author, '上傳者甲');
      expect(detail.authors, ['上傳者甲']);
      expect(detail.uploader, '上傳者甲');
      expect(detail.coverUrl, 'https://img.example.com/js-cover.jpg');
      expect(detail.description, 'JS 简介');
      expect(detail.tags, ['漢化', '無修正', '26P']);
      expect(detail.tagCategories.keys.toList(), ['分類', '頁數']);
      expect(detail.tagCategories['分類'], ['漢化', '無修正']);
      expect(detail.pageCount, 26);
      expect(detail.chapterCount, 2);
      expect(detail.chapters.map((c) => c.id).toList(), ['c1', 'c2']);
      expect(detail.chapters.map((c) => c.name).toList(), ['第1话', '第2话']);
      expect(detail.chapters.map((c) => c.group).toList(), ['正文', '正文']);
      expect(detail.updateTime, '2026-12-20');
      expect(detail.publishTime, '2026-12-19');
      expect(detail.stars, 4.5);
      expect(detail.likeCount, 7);
      expect(detail.commentCount, 3);
      expect(detail.thumbnails, ['https://img.example.com/t.jpg']);
      expect(detail.fetchedAt, isA<DateTime>());
      expect(host.calls.length, 1, reason: '一次 comic.loadInfo');
      expect(host.calls.single.$1, 'comic.loadInfo');
      expect(host.calls.single.$2, ['work-1']);
      expect(onlineDetailInfoCacheSize, 1);

      // 第二次（裸 id / 包装 target 同 key）→ 完整缓存命中，不再 loadInfo。
      final second = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'js:$sourceKey:work-1',
        now: () => _t0,
      );
      expect(second.fromCache, isTrue);
      expect(second.rawDetail, isNull);
      expect(identical(second.detail, result.detail), isTrue);
      expect(host.calls.length, 1);
    });

    test('includeRawDetail:true → 跳过缓存重新取数，rawDetail 是 JsComicDetail（不入缓存）', () async {
      final first = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
        now: () => _t0,
      );
      expect(first.detail, isNotNull);

      host.detail = {...jsDetailMap(), 'title': 'JS Book 新'};
      final rawResult = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
        includeRawDetail: true,
        now: () => _t0,
      );
      expect(host.calls.length, 2, reason: 'includeRawDetail 必须新取（跳过完整缓存）');
      expect(rawResult.fromCache, isFalse);
      expect(rawResult.detail!.title, 'JS Book 新');
      expect(rawResult.rawDetail, isA<JsComicDetail>());
      expect((rawResult.rawDetail! as JsComicDetail).id, 'work-1');
      expect(rawResult.rawDetail, isNot(same(rawResult.detail)));

      // raw 不入缓存：后续普通 fetch 命中新缓存、rawDetail 为 null。
      final cached = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
        now: () => _t0,
      );
      expect(cached.fromCache, isTrue);
      expect(cached.rawDetail, isNull);
      expect(cached.detail!.title, 'JS Book 新');
      expect(host.calls.length, 2);
    });

    test('JS 未实现 comic.loadInfo → unsupportedDetail（不可重试），不缓存', () async {
      host.hasLoadInfo = false;
      final result = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
      );
      expect(result.failureKind, OnlineComicDetailFailureKind.unsupportedDetail);
      expect(result.retryable, isFalse);
      expect(result.errorMessage, '该源未提供作品详情接口（comic.loadInfo）');
      expect(result.detail, isNull);
      expect(host.calls, isEmpty);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('JS runtime.detail 抛异常 → failed（可重试），不缓存、不抛', () async {
      host.throwOnLoadInfo = true;
      final result = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
      );
      expect(result.failureKind, OnlineComicDetailFailureKind.failed);
      expect(result.retryable, isTrue);
      expect(result.errorMessage, contains('详情获取失败'));
      expect(result.detail, isNull);
      expect(onlineDetailInfoCacheSize, 0);
      // 失败后单飞已清理 → 修好宿主后可重试成功。
      host.throwOnLoadInfo = false;
      final retry = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
      );
      expect(retry.isSuccess, isTrue);
      expect(retry.detail!.title, 'JS Book');
    });

    test('JS 源未安装 / 运行时不可用 → failed + jsRuntimeFailureMessage 文案（可重试）', () async {
      final result = await fetchOnlineComicDetail(
        sourceKey: 'custom_js_unified_missing_122',
        target: '1',
      );
      expect(result.failureKind, OnlineComicDetailFailureKind.failed);
      expect(result.retryable, isTrue);
      expect(result.errorMessage, isNotNull);
      expect(result.errorMessage!.trim(), isNotEmpty);
      expect(result.detail, isNull);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('S2：详情返回 id ≠ 点击 comic.id → 缓存 key 取点击 target，详情 id 不占 key', () async {
      host.detail = jsDetailMap(id: 'detail-other');
      final result = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-7',
      );
      expect(result.isSuccess, isTrue);
      expect(result.detail!.id, 'detail-other');
      expect(result.detail!.target, 'js:$sourceKey:work-7');
      expect(onlineDetailInfoCacheSize, 1);
      expect(
        peekOnlineComicDetail(sourceKey: sourceKey, target: 'work-7'),
        isNotNull,
      );
      expect(
        peekOnlineComicDetail(sourceKey: sourceKey, target: 'detail-other'),
        isNull,
        reason: '详情返回的 id 不占用缓存 key',
      );
      expect(
        peekOnlineDetailInfo(sourceKey: sourceKey, target: 'js:$sourceKey:work-7'),
        isNotNull,
      );
    });

    test('fetchOnlineDetailInfo / peekOnlineDetailInfo / fetchOnlineDetailTags 命中 complete（原实例、0 次 loadInfo）', () async {
      final fetched = await fetchOnlineComicDetail(
        sourceKey: sourceKey,
        target: 'work-1',
      );
      expect(fetched.isSuccess, isTrue);
      expect(host.calls.length, 1);

      final peekedInfo = peekOnlineDetailInfo(
        sourceKey: sourceKey,
        target: 'work-1',
      );
      expect(peekedInfo, isNotNull);
      expect(peekedInfo!.title, 'JS Book');
      expect(peekedInfo.tags, ['漢化', '無修正', '26P']);
      expect(peekedInfo.author, '上傳者甲');
      expect(peekedInfo.uploader, '上傳者甲');
      expect(peekedInfo.subTitle, '副標題');
      expect(peekedInfo.coverPath, 'https://img.example.com/js-cover.jpg');
      expect(peekedInfo.target, 'js:$sourceKey:work-1');
      expect(
        identical(
          peekOnlineDetailInfo(sourceKey: sourceKey, target: 'js:$sourceKey:work-1'),
          peekedInfo,
        ),
        isTrue,
        reason: '裸 id / 包装 target 同 key，返回 entry.info 原实例',
      );

      final info = await fetchOnlineDetailInfo(
        sourceKey: sourceKey,
        target: 'work-1',
        infoFetcher: (_, __) async => throw StateError('不应调用 infoFetcher'),
      );
      expect(identical(info, peekedInfo), isTrue,
          reason: 'fetchOnlineDetailInfo 命中 complete 返回 entry.info 原实例');
      expect(host.calls.length, 1);

      final tags = await fetchOnlineDetailTags(
        sourceKey: sourceKey,
        target: 'work-1',
      );
      expect(tags, ['漢化', '無修正', '26P']);
      expect(host.calls.length, 1, reason: 'complete 缓存命中 → 0 次额外 loadInfo');
    });

    test('fetchOnlineDetailInfo 默认路径（无 infoFetcher）→ 完整入口写 complete，返回 entry.info 原实例', () async {
      final info = await fetchOnlineDetailInfo(
        sourceKey: sourceKey,
        target: 'work-1',
      );
      expect(info, isNotNull);
      expect(info!.title, 'JS Book');
      expect(info.tags, ['漢化', '無修正', '26P']);
      expect(host.calls.length, 1);
      expect(onlineDetailInfoCacheSize, 1);
      expect(
        identical(info, peekOnlineDetailInfo(sourceKey: sourceKey, target: 'work-1')),
        isTrue,
      );
      final detail = peekOnlineComicDetail(sourceKey: sourceKey, target: 'work-1');
      expect(detail, isNotNull);
      expect(detail!.chapters, isNotEmpty);

      final again = await fetchOnlineDetailInfo(
        sourceKey: sourceKey,
        target: 'js:$sourceKey:work-1',
      );
      expect(identical(again, info), isTrue);
      expect(host.calls.length, 1);
    });
  });

  // =========================================================================
  // T2 缓存：complete / partial 两级
  // =========================================================================
  group('T2 缓存：complete / partial 两级', () {
    test('complete 命中 fromCache:true（同实例）；fetchOnlineDetailInfo 命中返回 entry.info 原实例', () async {
      var calls = 0;
      final detail = _detail('123', title: '完整标题', author: '完整作者', tags: const ['完整标签']);
      final first = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: 'jm123', now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(detail); },
      );
      expect(calls, 1);
      expect(first.fromCache, isFalse);
      expect(identical(first.detail, detail), isTrue, reason: 'canonical 一致时原样返回');
      expect(onlineDetailInfoCacheSize, 1);

      final second = await fetchOnlineComicDetail(
        sourceKey: 'JM', target: '123', now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '不应取')); },
      );
      expect(calls, 1, reason: '完整缓存命中不发请求');
      expect(second.fromCache, isTrue);
      expect(second.isSuccess, isTrue);
      expect(identical(second.detail, detail), isTrue);
      expect(second.rawDetail, isNull);

      final info = await fetchOnlineDetailInfo(
        sourceKey: 'jm', target: '123', now: () => _t0,
        infoFetcher: (_, __) async { calls++; return null; },
      );
      expect(calls, 1, reason: 'fetchOnlineDetailInfo 命中 complete 不发请求、不调 infoFetcher');
      expect(info, isNotNull);
      expect(info!.title, '完整标题');
      final peeked = peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123', now: () => _t0);
      expect(identical(info, peeked), isTrue);
      expect(identical(info.tags, detail.tags), isTrue);

      final cachedDetail = peekOnlineComicDetail(sourceKey: 'jm', target: 'jm123', now: () => _t0);
      expect(identical(cachedDetail, detail), isTrue);
    });

    test('partial 不被完整入口命中：putOnlineDetailInfo 写 partial → 完整入口重新取并覆盖为 complete', () async {
      final oldInfo = _info('123', title: '旧 Info', author: '旧作者', coverPath: 'https://old', tags: const ['旧标签']);
      expect(putOnlineDetailInfo(oldInfo, now: _t0), isTrue);
      expect(onlineDetailInfoCacheSize, 1);

      // partial 可被 peekOnlineDetailInfo / fetchOnlineDetailInfo 命中（120 行为，原实例）。
      final peekInfo = peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123', now: () => _t0);
      expect(identical(peekInfo, oldInfo), isTrue);
      final fetchInfo = await fetchOnlineDetailInfo(
        sourceKey: 'jm', target: '123', now: () => _t0,
        infoFetcher: (_, __) async => throw StateError('命中缓存不应调用 infoFetcher'),
      );
      expect(identical(fetchInfo, oldInfo), isTrue);

      // partial 不被完整入口命中（requireComplete 默认 true）。
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0), isNull);
      final partialDetail = peekOnlineComicDetail(
        sourceKey: 'jm', target: '123', requireComplete: false, now: () => _t0,
      );
      expect(partialDetail, isNotNull);
      expect(partialDetail!.id, '123');
      expect(partialDetail.title, '旧 Info');
      expect(partialDetail.author, '旧作者');
      expect(partialDetail.coverUrl, 'https://old');
      expect(partialDetail.tags, ['旧标签']);
      expect(partialDetail.description, isNull);
      expect(partialDetail.chapters, isEmpty);
      expect(partialDetail.chapterCount, isNull);
      expect(partialDetail.fetchedAt, _t0);
      expect(onlineDetailInfoCacheSize, 1, reason: 'requireComplete:false 命中也只读不移出');

      var calls = 0;
      final fresh = _detail('123', title: '新完整', author: '新作者', tags: const ['新标签']);
      final result = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(fresh); },
      );
      expect(calls, 1, reason: 'partial 不算完整命中 → 完整入口重新取数');
      expect(result.isSuccess, isTrue);
      expect(result.fromCache, isFalse);
      expect(onlineDetailInfoCacheSize, 1, reason: 'complete 覆盖同 key partial');

      // 覆盖后：peek complete 是新 detail；Info 也是新投影（不是旧 partial 实例）。
      expect(identical(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0), fresh), isTrue);
      final newInfo = peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: () => _t0);
      expect(identical(newInfo, oldInfo), isFalse);
      expect(newInfo!.title, '新完整');
      expect(
        identical(newInfo, peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123', now: () => _t0)),
        isTrue,
      );
    });

    test('partial 不覆盖 complete（返回 false、条目不变）', () async {
      var calls = 0;
      final completeDetail = _detail('123', title: '完整', tags: const ['完整标签']);
      await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(completeDetail); },
      );
      final completeInfo = peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: () => _t0);
      expect(completeInfo, isNotNull);

      final partial = _info('123', title: '尝试覆盖的 partial', tags: const ['partial 标签']);
      expect(putOnlineDetailInfo(partial, now: _t0), isFalse,
          reason: '有效 complete 不被 partial 覆盖');
      expect(onlineDetailInfoCacheSize, 1);
      expect(identical(peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: () => _t0), completeInfo), isTrue);
      expect(identical(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0), completeDetail), isTrue);
      expect(calls, 1);
    });

    test('complete 覆盖 partial 与 complete（putOnlineComicDetail 同 key 覆盖并刷新 storedAt）', () {
      expect(putOnlineDetailInfo(_info('123', tags: const ['p']), now: _t0), isTrue);
      final first = _detail('123', title: '完整一', tags: const ['一']);
      expect(putOnlineComicDetail(first, now: _t0), isTrue);
      expect(onlineDetailInfoCacheSize, 1);
      expect(identical(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0), first), isTrue);

      final second = _detail('123', title: '完整二', tags: const ['二']);
      final later = _t0.add(const Duration(minutes: 4));
      expect(putOnlineComicDetail(second, now: later), isTrue);
      expect(onlineDetailInfoCacheSize, 1);
      expect(identical(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => later), second), isTrue);
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: () => later)!.title, '完整二');
      // storedAt 被刷新到 later：later+1min 仍命中（若没刷新则 _t0+5min 已过期）。
      final oneMinLater = later.add(const Duration(minutes: 1));
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => oneMinLater), isNotNull);
      // later+5min 过期。
      final expiredAt = later.add(const Duration(minutes: 5));
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => expiredAt), isNull);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('putOnlineComicDetail：空 tags / 未知源 / 不可规范化 target → false 不缓存、不抛', () {
      expect(putOnlineComicDetail(_detail('123', tags: const [])), isFalse);
      expect(putOnlineComicDetail(_detail('1', sourceKey: 'unknown-source', tags: const ['x'])), isFalse);
      expect(putOnlineComicDetail(_detail('1', sourceKey: 'custom_declarative', tags: const ['x'])), isFalse);
      expect(putOnlineComicDetail(_detail('jm-abc', tags: const ['x'])), isFalse);
      expect(putOnlineComicDetail(_detail('gid-token', sourceKey: 'ehentai', tags: const ['x'])), isFalse);
      expect(putOnlineComicDetail(_detail('   ', tags: const ['x'])), isFalse);
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('putOnlineComicDetail：key / 字段身份按入口 canonical 归一（jm123 → 123、sourceKey JM → jm）', () {
      final raw = OnlineComicDetail(
        sourceKey: ' JM ', target: 'jm123', id: '123', title: '标题',
        tags: const ['t'], fetchedAt: _t0,
      );
      expect(putOnlineComicDetail(raw, now: _t0), isTrue);
      final hit = peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0);
      expect(hit, isNotNull);
      expect(hit!.sourceKey, 'jm');
      expect(hit.target, '123');
      expect(hit.id, '123');
      expect(hit.title, '标题');
      expect(hit.tags, ['t']);
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('tags 空成功结果：返回详情、不写缓存、rawDetail 仍可返回；再取仍调 fetcher', () async {
      var calls = 0;
      final empty = _detail('123', title: '无标签', tags: const []);
      final first = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', includeRawDetail: true,
        detailFetcher: (_, __) async { calls++; return _ok(empty, raw: 'RAW'); },
      );
      expect(first.isSuccess, isTrue);
      expect(identical(first.detail, empty), isTrue);
      expect(first.rawDetail, 'RAW');
      expect(onlineDetailInfoCacheSize, 0, reason: '空 tags 不入缓存');
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123'), isNull);
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '123'), isNull);

      final second = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123',
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '第二次', tags: const ['标签'])); },
      );
      expect(calls, 2, reason: '空 tags 未缓存 → 会重新取数');
      expect(second.detail!.title, '第二次');
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('complete 缓存 TTL（假时钟）：4:59 命中；5:00 过期重取并刷新', () async {
      var now = _t0;
      DateTime clock() => now;
      var calls = 0;
      Future<OnlineComicDetailFetchResult> fetcher(String s, String t) async {
        calls++;
        return _ok(_detail('123', title: '第$calls次', tags: ['t$calls']));
      }

      final first = await fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher, now: clock);
      expect(first.fromCache, isFalse);
      expect(calls, 1);

      now = now.add(const Duration(minutes: 4, seconds: 59));
      final hit = await fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher, now: clock);
      expect(hit.fromCache, isTrue);
      expect(identical(hit.detail, first.detail), isTrue);
      expect(calls, 1);

      now = now.add(const Duration(seconds: 1)); // 5:00 → 过期
      final refreshed = await fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher, now: clock);
      expect(calls, 2);
      expect(refreshed.fromCache, isFalse);
      expect(refreshed.detail!.title, '第2次');
      expect(onlineDetailInfoCacheSize, 1);

      // 刷新后重新计时：4:59 仍命中新值。
      now = now.add(const Duration(minutes: 4, seconds: 59));
      final hitAgain = await fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher, now: clock);
      expect(hitAgain.fromCache, isTrue);
      expect(identical(hitAgain.detail, refreshed.detail), isTrue);
      expect(calls, 2);
    });

    test('partial 缓存 TTL 同样 5 分钟；过期后 complete / partial 均可重新写入', () async {
      var now = _t0;
      DateTime clock() => now;
      expect(putOnlineDetailInfo(_info('123', tags: const ['旧']), now: clock()), isTrue);
      now = now.add(const Duration(minutes: 4, seconds: 59));
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: clock)!.tags, ['旧']);
      expect(
        peekOnlineComicDetail(sourceKey: 'jm', target: '123', requireComplete: false, now: clock),
        isNotNull,
      );

      now = now.add(const Duration(seconds: 1)); // 5:00 → 过期
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: clock), isNull);
      expect(onlineDetailInfoCacheSize, 0, reason: '过期懒淘汰');

      final freshComplete = _detail('123', title: '过期前完整', tags: const ['完整']);
      expect(putOnlineComicDetail(freshComplete, now: clock()), isTrue);
      now = now.add(const Duration(minutes: 5));
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: clock), isNull);
      expect(onlineDetailInfoCacheSize, 0);
      // 过期后同 key 可再写 partial（过期 complete 不阻挡）。
      expect(putOnlineDetailInfo(_info('123', title: '过期后 partial', tags: const ['新 partial']), now: clock()), isTrue);
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '123', now: clock)!.title, '过期后 partial');
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('LRU：容量 128；complete 命中移新近；插第 129 个淘汰最久未用', () async {
      for (var i = 0; i < onlineDetailInfoCacheCapacity; i++) {
        expect(putOnlineComicDetail(_detail('$i', tags: ['t$i']), now: _t0), isTrue);
      }
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      // 命中 target '0'（原最旧）→ 移为新近；不发请求。
      var calls = 0;
      final hit = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: 'jm0', now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(_detail('0', tags: const ['miss'])); },
      );
      expect(calls, 0);
      expect(hit.fromCache, isTrue);
      expect(hit.detail!.tags, ['t0']);
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      // 插第 129 个 → 淘汰 '1'（现在最旧）。
      expect(putOnlineComicDetail(_detail('128', tags: const ['t128']), now: _t0), isTrue);
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '0', now: () => _t0), isNotNull, reason: '0 刚被命中');
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '1', now: () => _t0), isNull, reason: '最久未用的 1 被淘汰');
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '1', now: () => _t0), isNull);
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '128', now: () => _t0), isNotNull);
    });

    test('peekOnlineComicDetail(requireComplete:true) 遇 partial 不命中且不移动 LRU', () {
      expect(putOnlineDetailInfo(_info('0', tags: const ['partial']), now: _t0), isTrue);
      for (var i = 1; i < onlineDetailInfoCacheCapacity; i++) {
        expect(putOnlineComicDetail(_detail('$i', tags: ['t$i']), now: _t0), isTrue);
      }
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);

      // partial 遇 requireComplete:true → null，且不得把 '0' 移为新近。
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '0', now: () => _t0), isNull);
      expect(putOnlineComicDetail(_detail('128', tags: const ['t128']), now: _t0), isTrue);
      expect(onlineDetailInfoCacheSize, onlineDetailInfoCacheCapacity);
      expect(
        peekOnlineComicDetail(sourceKey: 'jm', target: '0', requireComplete: false, now: () => _t0),
        isNull,
        reason: '0 仍应是最久未用并被淘汰（若被误移为新近会淘汰 1）',
      );
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '0', now: () => _t0), isNull);
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '1', now: () => _t0), isNotNull);
    });

    test('peekOnlineDetailInfo 命中 partial 时同样返回原实例并移为新近（120 行为）', () {
      expect(putOnlineDetailInfo(_info('0', tags: const ['p0']), now: _t0), isTrue);
      for (var i = 1; i < onlineDetailInfoCacheCapacity; i++) {
        expect(putOnlineDetailInfo(_info('$i', tags: ['p$i']), now: _t0), isTrue);
      }
      final peeked = peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm0', now: () => _t0);
      expect(peeked, isNotNull);
      expect(peeked!.tags, ['p0']);
      expect(putOnlineDetailInfo(_info('128', tags: const ['p128']), now: _t0), isTrue);
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '0', now: () => _t0), isNotNull);
      expect(peekOnlineDetailInfo(sourceKey: 'jm', target: '1', now: () => _t0), isNull);
    });
  });

  // =========================================================================
  // T2 single-flight
  // =========================================================================
  group('T2 single-flight（同 key 并发只取一次）', () {
    test('同 key 3 个并发（包装 / 裸 / 大小写）→ fetcher 1 次、共享同一结果与 detail', () async {
      final completer = Completer<OnlineComicDetailFetchResult>();
      var calls = 0;
      Future<OnlineComicDetailFetchResult> fetcher(String s, String t) {
        calls++;
        return completer.future;
      }

      final f1 = fetchOnlineComicDetail(sourceKey: 'jm', target: 'jm123', detailFetcher: fetcher);
      final f2 = fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher);
      final f3 = fetchOnlineComicDetail(sourceKey: 'JM', target: 'jm123', detailFetcher: fetcher);
      expect(calls, 1);

      final detail = _detail('123', title: '单飞');
      completer.complete(_ok(detail));
      final results = await Future.wait([f1, f2, f3]);
      expect(calls, 1);
      for (final result in results) {
        expect(identical(result, results.first), isTrue);
        expect(identical(result.detail, detail), isTrue);
        expect(result.fromCache, isFalse);
      }
      // 完成后再次 fetch → 缓存命中（0 次新请求）。
      final cached = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123',
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '不应取')); },
      );
      expect(calls, 1);
      expect(cached.fromCache, isTrue);
      expect(identical(cached.detail, detail), isTrue);
    });

    test('失败结果也移除 in-flight → 后续可重试成功', () async {
      var calls = 0;
      final completer = Completer<OnlineComicDetailFetchResult>();
      Future<OnlineComicDetailFetchResult> fetcher(String s, String t) {
        calls++;
        if (calls == 1) return completer.future;
        return Future.value(_ok(_detail('123', title: '重试成功')));
      }

      final first = fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher);
      final second = fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher);
      expect(calls, 1);
      completer.complete(OnlineComicDetailFetchResult.failure(
          OnlineComicDetailFailureKind.failed, errorMessage: 'boom'));
      final r1 = await first;
      final r2 = await second;
      expect(r1.failureKind, OnlineComicDetailFailureKind.failed);
      expect(identical(r1, r2), isTrue);
      expect(onlineDetailInfoCacheSize, 0);
      await Future<void>.delayed(Duration.zero);

      final retry = await fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher);
      expect(calls, 2);
      expect(retry.isSuccess, isTrue);
      expect(retry.detail!.title, '重试成功');
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('不同 key 各自独立；useCache:false 不并入单飞（强制新取）', () async {
      final c1 = Completer<OnlineComicDetailFetchResult>();
      final c2 = Completer<OnlineComicDetailFetchResult>();
      var calls1 = 0;
      var calls2 = 0;
      Future<OnlineComicDetailFetchResult> f1(String s, String t) {
        calls1++;
        return calls1 == 1 ? c1.future : Future.value(_ok(_detail('1', title: '强制刷新')));
      }
      Future<OnlineComicDetailFetchResult> f2(String s, String t) {
        calls2++;
        return c2.future;
      }

      final a = fetchOnlineComicDetail(sourceKey: 'jm', target: '1', detailFetcher: f1);
      final b = fetchOnlineComicDetail(sourceKey: 'jm', target: '2', detailFetcher: f2);
      final forced = await fetchOnlineComicDetail(
          sourceKey: 'jm', target: '1', detailFetcher: f1, useCache: false);
      expect(calls1, 2, reason: 'useCache:false 不与单飞合并');
      expect(calls2, 1);
      expect(forced.detail!.title, '强制刷新');
      expect(forced.fromCache, isFalse);

      c1.complete(_ok(_detail('1', title: '一')));
      c2.complete(_ok(_detail('2', title: '二')));
      expect((await a).detail!.title, '一');
      expect((await b).detail!.title, '二');
    });

    test('includeRawDetail:true 绕过单飞：普通 fetch 挂起时直接新取，不等待、不复用其 Future', () async {
      final c1 = Completer<OnlineComicDetailFetchResult>();
      var calls = 0;
      Future<OnlineComicDetailFetchResult> fetcher(String s, String t) {
        calls++;
        if (calls == 1) return c1.future;
        return Future.value(_ok(_detail('123', title: 'raw 取数'), raw: 'RAW-2'));
      }

      final normal = fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher);
      expect(calls, 1);
      final rawResult = await fetchOnlineComicDetail(
          sourceKey: 'jm', target: '123', includeRawDetail: true, detailFetcher: fetcher);
      expect(calls, 2, reason: 'includeRawDetail 不加入也不等待共享 in-flight');
      expect(rawResult.fromCache, isFalse);
      expect(rawResult.rawDetail, 'RAW-2');
      expect(rawResult.detail!.title, 'raw 取数');

      c1.complete(_ok(_detail('123', title: '普通'), raw: 'RAW-1'));
      final normalResult = await normal;
      expect(normalResult.rawDetail, isNull);
      expect(normalResult.detail!.title, '普通');
      expect(onlineDetailInfoCacheSize, 1, reason: '两次成功同 key 覆盖，仅 1 条');
    });

    test('includeRawDetail:true 先发起时，普通 fetch 也不等待它；raw 不入缓存，后续命中缓存无 raw', () async {
      final c1 = Completer<OnlineComicDetailFetchResult>();
      var calls = 0;
      Future<OnlineComicDetailFetchResult> fetcher(String s, String t) {
        calls++;
        if (calls == 1) return c1.future;
        return Future.value(_ok(_detail('123', title: '普通'), raw: 'RAW-2'));
      }

      final rawFuture = fetchOnlineComicDetail(
          sourceKey: 'jm', target: '123', includeRawDetail: true, detailFetcher: fetcher);
      expect(calls, 1);
      final normal = await fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: fetcher);
      expect(calls, 2, reason: '普通 fetch 不等待 includeRawDetail 的挂起请求');
      expect(normal.fromCache, isFalse);
      expect(normal.rawDetail, isNull);
      expect(normal.detail!.title, '普通');

      c1.complete(_ok(_detail('123', title: 'raw 取数'), raw: 'RAW-1'));
      final rawResult = await rawFuture;
      expect(rawResult.rawDetail, 'RAW-1');
      expect(rawResult.detail!.title, 'raw 取数');

      final hit = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123',
        detailFetcher: (_, __) async => throw StateError('应命中缓存，不应取数'),
      );
      expect(hit.fromCache, isTrue);
      expect(hit.rawDetail, isNull);
      expect(hit.detail!.title, 'raw 取数');
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('clearOnlineDetailInfoCache 同时清缓存与单飞表', () async {
      final c1 = Completer<OnlineComicDetailFetchResult>();
      var calls = 0;
      Future<OnlineComicDetailFetchResult> firstFetcher(String s, String t) {
        calls++;
        return c1.future;
      }
      final first = fetchOnlineComicDetail(sourceKey: 'jm', target: '123', detailFetcher: firstFetcher);
      expect(calls, 1);

      clearOnlineDetailInfoCache();
      final second = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123',
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '清后新取')); },
      );
      expect(calls, 2, reason: 'clear 清单飞表 → 不等待旧挂起 Future');
      expect(second.detail!.title, '清后新取');

      c1.complete(_ok(_detail('123', title: '旧挂起')));
      final firstResult = await first;
      expect(firstResult.detail!.title, '旧挂起');
    });
  });

  // =========================================================================
  // T2 开关：useCache / writeCache / includeRawDetail
  // =========================================================================
  group('T2 开关：useCache / writeCache / includeRawDetail', () {
    test('useCache:false 跳过缓存强制刷新，成功后刷新缓存（complete 覆盖）', () async {
      final old = _detail('123', title: '旧', tags: const ['旧标签']);
      expect(putOnlineComicDetail(old, now: _t0), isTrue);
      var calls = 0;
      final fresh = _detail('123', title: '新', tags: const ['新标签'], chapters: const [
        OnlineComicChapter(id: 'new-ch', name: '新章'),
      ]);
      final result = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', useCache: false, now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(fresh); },
      );
      expect(calls, 1);
      expect(result.fromCache, isFalse);
      expect(result.detail!.title, '新');
      expect(onlineDetailInfoCacheSize, 1);
      final hit = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '不应取')); },
      );
      expect(calls, 1);
      expect(hit.fromCache, isTrue);
      expect(hit.detail!.title, '新');
    });

    test('writeCache:false 不写缓存（也不覆盖已有缓存）；后续仍按缓存状态取数', () async {
      var calls = 0;
      final noCache = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', writeCache: false, now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '不缓存')); },
      );
      expect(noCache.isSuccess, isTrue);
      expect(noCache.fromCache, isFalse);
      expect(onlineDetailInfoCacheSize, 0);

      final second = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '第二次')); },
      );
      expect(calls, 2, reason: '上次 writeCache:false 未写 → 仍需取数');
      expect(second.detail!.title, '第二次');
      expect(onlineDetailInfoCacheSize, 1);

      // 已有缓存 + useCache:false + writeCache:false → 返回新详情但不覆盖缓存。
      final forced = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', useCache: false, writeCache: false, now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '不覆盖旧缓存')); },
      );
      expect(calls, 3);
      expect(forced.detail!.title, '不覆盖旧缓存');
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0)!.title, '第二次');
      expect(onlineDetailInfoCacheSize, 1);
    });

    test('includeRawDetail:false → rawDetail 不返回；includeRawDetail:true → raw 仅本次返回、不读缓存、成功写缓存', () async {
      final raw = Object();
      final plain = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', now: () => _t0,
        detailFetcher: (_, __) async => _ok(_detail('123', title: '普通'), raw: raw),
      );
      expect(plain.isSuccess, isTrue);
      expect(plain.rawDetail, isNull, reason: 'includeRawDetail:false 不保留 raw');
      expect(onlineDetailInfoCacheSize, 1);

      var calls = 0;
      final otherRaw = Object();
      final withRaw = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', includeRawDetail: true, now: () => _t0,
        detailFetcher: (_, __) async { calls++; return _ok(_detail('123', title: '带 raw 新取'), raw: otherRaw); },
      );
      expect(calls, 1, reason: 'includeRawDetail:true 跳过读完整缓存（必须新取）');
      expect(withRaw.fromCache, isFalse);
      expect(identical(withRaw.rawDetail, otherRaw), isTrue);
      expect(withRaw.detail!.title, '带 raw 新取');
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0)!.title, '带 raw 新取',
          reason: '成功后仍写完整缓存（覆盖旧值）');

      final hit = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', now: () => _t0,
        detailFetcher: (_, __) async => throw StateError('应命中缓存'),
      );
      expect(hit.fromCache, isTrue);
      expect(hit.rawDetail, isNull, reason: 'raw 不入缓存，命中缓存时 rawDetail 为 null');
    });

    test('includeRawDetail:true 且 writeCache:false → 不写缓存（raw 仍返回）', () async {
      final raw = Object();
      final result = await fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123', includeRawDetail: true, writeCache: false,
        detailFetcher: (_, __) async => _ok(_detail('123', title: '带 raw 不缓存'), raw: raw),
      );
      expect(result.isSuccess, isTrue);
      expect(identical(result.rawDetail, raw), isTrue);
      expect(result.detail!.title, '带 raw 不缓存');
      expect(onlineDetailInfoCacheSize, 0);
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123'), isNull);
    });
  });

  // =========================================================================
  // T2 超时
  // =========================================================================
  group('T2 超时（15s）', () {
    testWidgets('fetchOnlineComicDetail 15 秒未返回 → failed / 「详情获取超时」 / 不缓存', (tester) async {
      var done = false;
      OnlineComicDetailFetchResult? result;
      final completer = Completer<OnlineComicDetailFetchResult>();
      unawaited(fetchOnlineComicDetail(
        sourceKey: 'jm',
        target: '123',
        detailFetcher: (_, __) => completer.future,
      ).then((value) {
        result = value;
        done = true;
      }));

      await tester.pump(const Duration(seconds: 14));
      expect(done, isFalse, reason: '14 秒时未超时');
      await tester.pump(const Duration(seconds: 2));
      expect(done, isTrue, reason: '超过 15 秒后超时应返回');
      expect(result!.failureKind, OnlineComicDetailFailureKind.failed);
      expect(result!.retryable, isTrue);
      expect(result!.errorMessage, '详情获取超时');
      expect(result!.detail, isNull);
      expect(result!.fromCache, isFalse);
      expect(onlineDetailInfoCacheSize, 0);
    });
  });

  // =========================================================================
  // T3 兼容投影（120 OnlineDetailInfo 语义不变）
  // =========================================================================
  group('T3 兼容投影：120 OnlineDetailInfo 语义不变', () {
    test('120 缓存命中语义：put partial → fetchOnlineDetailInfo 返回原实例（0 次 fetcher）', () async {
      final info = _info('123', title: '缓存标题', author: '缓存作者', coverPath: 'https://cached', tags: const ['缓存A', '缓存B']);
      expect(putOnlineDetailInfo(info, now: _t0), isTrue);
      var calls = 0;
      final got = await fetchOnlineDetailInfo(
        sourceKey: 'jm', target: 'jm123', now: () => _t0,
        infoFetcher: (_, __) async { calls++; return null; },
      );
      expect(calls, 0);
      expect(identical(got, info), isTrue);
      expect(identical(peekOnlineDetailInfo(sourceKey: ' JM ', target: ' 123 ', now: () => _t0), info), isTrue);
    });

    test('legacy 路径（infoFetcher）：原 target 形态、原实例返回、partial 缓存、空 tags 不缓存', () async {
      final received = <(String, String)>[];
      final empty = _info('123', tags: const [], title: '空标签', author: '作者');
      final first = await fetchOnlineDetailInfo(
        sourceKey: ' JM ', target: 'jm123',
        infoFetcher: (sourceKey, target) async {
          received.add((sourceKey, target));
          return empty;
        },
        now: () => _t0,
      );
      expect(received, [('JM', 'jm123')], reason: 'legacy 路径传 trimmed 后原始 target（不 canonical）');
      expect(identical(first, empty), isTrue);
      expect(onlineDetailInfoCacheSize, 0, reason: '空 tags 不缓存');

      final full = _info('123', title: '完整 Info', tags: const ['标签']);
      final second = await fetchOnlineDetailInfo(
        sourceKey: 'jm', target: '123',
        infoFetcher: (_, __) async => full,
        now: () => _t0,
      );
      expect(identical(second, full), isTrue);
      expect(onlineDetailInfoCacheSize, 1);
      // legacy 写 cache 也按 info.target 规范化，命中包装 / 裸 target。
      expect(identical(peekOnlineDetailInfo(sourceKey: 'jm', target: 'jm123', now: () => _t0), full), isTrue);
    });

    test('legacy 单飞与完整入口单飞互不干扰（两表分开）；同 key 并发后 partial 不覆盖 complete', () async {
      final legacyCompleter = Completer<OnlineDetailInfo?>();
      final fullCompleter = Completer<OnlineComicDetailFetchResult>();
      var legacyCalls = 0;
      var fullCalls = 0;
      final legacy = fetchOnlineDetailInfo(
        sourceKey: 'jm', target: '123',
        infoFetcher: (_, __) { legacyCalls++; return legacyCompleter.future; },
      );
      final full = fetchOnlineComicDetail(
        sourceKey: 'jm', target: '123',
        detailFetcher: (_, __) { fullCalls++; return fullCompleter.future; },
      );
      expect(legacyCalls, 1);
      expect(fullCalls, 1, reason: '完整入口不并入 legacy 单飞（两表独立）');

      final detail = _detail('123', title: '完整');
      fullCompleter.complete(_ok(detail));
      final fullResult = await full;
      expect(fullResult.detail!.title, '完整');
      expect(onlineDetailInfoCacheSize, 1);

      final info = _info('123', title: 'legacy', tags: const ['旧']);
      legacyCompleter.complete(info);
      final legacyResult = await legacy;
      expect(identical(legacyResult, info), isTrue);
      // legacy 完成时写 partial：同 key 已有 complete → 不覆盖。
      expect(peekOnlineComicDetail(sourceKey: 'jm', target: '123', now: () => _t0)!.title, '完整');
      expect(onlineDetailInfoCacheSize, 1);
    });
  });
}
