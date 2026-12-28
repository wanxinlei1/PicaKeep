/// 123 号计划 T3/T4/T5 的工具级验收（§6.1 ②③④ 与 §11 should-fix）：
/// 三处 AI 详情取数收拢到统一入口 `fetchOnlineComicDetail` 之后的行为。
///
/// - `GetComicDetailTool`：detailFetcher 注入 → data 仍等于旧 JSON；默认吃完整
///   缓存；`include_cover + vision 可用` 必带 raw（绕缓存、走封面）；vision 不可用
///   不要求 raw；raw 缺失走 failed 兜底；失败文案映射；旧入参归一；EH query 形态。
/// - `DownloadComicTool`：6 源白名单（JS/未知仍 unsupported）；失败/raw 类型错/
///   缺失文案；6 源真实入队 + taskId/title 公式。
/// - `AiDownloadQueue.startDownload`：6 源白名单（JS/未知仍 unsupported）；失败保留
///   条目；raw 缺失；6 源真实入队后条目移除；旧前缀归一。
///
/// 不联网：详情取数全部由 `detailFetcher` 注入；入队走真实
/// `OnlineDownloadManager.instance`（暂停态、不启动下载），每用例清任务与缓存。
library;

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/built_in/ehentai.dart' as builtin_eh;
import 'package:picakeep/comic_source/built_in/jm.dart' as builtin_jm;
import 'package:picakeep/comic_source/built_in/komiic.dart' as builtin_komiic;
import 'package:picakeep/comic_source/built_in/nhentai.dart' as builtin_nh;
import 'package:picakeep/comic_source/built_in/picacg.dart' as builtin_picacg;
import 'package:picakeep/comic_source/built_in/pixiv.dart' as builtin_pixiv;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_comic_detail_json.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/ai_tool.dart';
import 'package:picakeep/foundation/ai/tools/download_comic_tool.dart';
import 'package:picakeep/foundation/ai/tools/get_comic_detail_tool.dart';
import 'package:picakeep/foundation/ai_cover_loader.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/komiic_network/komiic_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/picacg_network/models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('No real HTTP is allowed in this detail fixture');
}

final DateTime _t0 = DateTime(2026, 12, 21, 10, 0, 0);
const String _ehLink = 'https://e-hentai.org/g/220980/abc123def/';

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder)
      .drawRect(const Rect.fromLTWH(0, 0, 12, 18), Paint()..color = Colors.red);
  final picture = recorder.endRecording();
  final image = await picture.toImage(12, 18);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

// ---------------------------------------------------------------------------
// 源原始对象（rawDetail）夹具：与统一入口成功时默认分派给的 raw 同型。
// ---------------------------------------------------------------------------

PicacgComicItem _picacgRaw({
  String id = 'A',
  String title = 'Neutral cover A',
  List<String> eps = const ['ep1'],
}) =>
    PicacgComicItem(
      id: id,
      title: title,
      author: 'Neutral author',
      likes: 0,
      path: 'https://img.example.com/$id.jpg',
      tags: const ['neutral'],
      creator: const PicacgProfile(
        id: '',
        avatarUrl: '',
        email: '',
        exp: 0,
        level: 0,
        name: '',
        title: '',
      ),
      detailDescription: 'Text detail survives missing image',
      chineseTeam: '',
      categories: const [],
      comments: 0,
      isLiked: false,
      isFavourite: false,
      epsCount: eps.length,
      pagesCount: 1,
      updatedAt: '',
      eps: eps,
      recommendation: const [],
    );

JmComicInfo _jmRaw({
  String id = '123',
  String title = 'JM title',
}) =>
    JmComicInfo(
      id: id,
      title: title,
      authors: const ['作者A', '作者B'],
      description: 'JM简介',
      likes: 1,
      views: 2,
      comments: 3,
      tags: const ['t1'],
      works: const [],
      actors: const [],
      series: const <int, String>{1: 's1'},
      epNames: const <String>['第一话'],
      isFavourite: false,
      isLiked: false,
      coverUrl: 'https://img.example.com/jm.jpg',
      relatedComics: const [],
      categoryTags: const ['列表分类'],
    );

Gallery _ehRaw({
  String title = 'EH title',
  String link = _ehLink,
  String coverPath = 'https://img.example.com/eh.jpg',
  String maxPage = '20',
}) =>
    Gallery(
      title,
      'manga',
      '2026-12-20 08:00',
      'uploader',
      4.5,
      null,
      coverPath,
      const {
        'artist': ['画师A', '画师B'],
        'female': ['标签1'],
      },
      const [],
      null,
      false,
      link,
      maxPage,
      20,
      const [],
      'jpg',
      100,
      '',
    );

NhentaiComic _nhRaw({
  String id = '456',
  String title = 'NH title',
}) =>
    NhentaiComic(
      id,
      title,
      '',
      'https://img.example.com/nh.jpg',
      const {
        'Artists': ['画师A'],
        'Tags': ['标签1'],
      },
      false,
      const ['t1'],
      const [],
      '',
    );

PixivComicInfo _pixivRaw({
  String id = '9001',
  String title = 'Pixiv title',
}) =>
    PixivComicInfo(
      id: id,
      title: title,
      author: '画师P',
      authorId: '1',
      coverUrl: 'https://img.example.com/pixiv.jpg',
      tags: const ['p-tag'],
      description: 'Pixiv desc',
      pageCount: 2,
      illustType: 0,
      likeCount: 1,
      viewCount: 2,
      width: 100,
      height: 200,
      isOriginal: true,
      createDate: '2026-12-20T10:00:00+09:00',
      uploadDate: '2026-12-20T10:00:00+09:00',
      userId: '1',
    );

KomiicComicInfo _komiicRaw({
  String id = '62005',
  String title = 'Komiic title',
}) =>
    KomiicComicInfo(
      id: id,
      title: title,
      coverUrl: 'https://img.example.com/komiic.jpg',
      authors: const ['作者K'],
      tags: const ['k-tag'],
      description: 'Komiic desc',
      status: '',
      year: '',
      updateTime: '',
      views: 0,
      monthViews: 0,
      favoriteCount: 0,
      chapters: const [
        KomiicChapter(id: 'c1', serial: '1', type: 'chapter', dateUpdated: ''),
      ],
      recommendations: const [],
    );

// ---------------------------------------------------------------------------
// 统一详情夹具（由注入 fetcher 返回；target 必须与入口 canonical 一致）。
// ---------------------------------------------------------------------------

OnlineComicDetail _detailFor(String source, String target, {String? title}) {
  switch (source) {
    case 'picacg':
      return OnlineComicDetail(
        sourceKey: 'picacg',
        target: target,
        id: target,
        title: title ?? 'Neutral $target',
        author: 'Neutral author',
        coverUrl: 'https://img.example.com/$target.jpg',
        description: 'Text detail survives missing image',
        tags: const ['neutral'],
        pageCount: 1,
        chapterCount: 1,
        updateTime: '2026-12-20T10:00:00Z',
        likeCount: 0,
        fetchedAt: _t0,
      );
    case 'jm':
      return OnlineComicDetail(
        sourceKey: 'jm',
        target: target,
        id: target,
        title: title ?? 'JM $target',
        author: '作者A, 作者B',
        authors: const ['作者A', '作者B'],
        coverUrl: 'https://img.example.com/jm-$target.jpg',
        description: 'jm desc',
        tags: const ['jm-tag'],
        chapterCount: 1,
        likeCount: 1,
        viewCount: 2,
        commentCount: 3,
        fetchedAt: _t0,
      );
    case 'ehentai':
      return OnlineComicDetail(
        sourceKey: 'ehentai',
        target: target,
        id: '220980-abc123def',
        title: 'EH title',
        author: '画师A, 画师B',
        authors: const ['画师A', '画师B'],
        uploader: 'uploader',
        coverUrl: 'https://img.example.com/eh.jpg',
        tags: const ['画师A', '画师B', '标签1'],
        tagCategories: const {
          'artist': ['画师A', '画师B'],
          'female': ['标签1'],
        },
        pageCount: 20,
        updateTime: '2026-12-20 08:00',
        stars: 4.5,
        fetchedAt: _t0,
      );
    case 'nhentai':
      return OnlineComicDetail(
        sourceKey: 'nhentai',
        target: target,
        id: '456',
        title: 'NH title',
        author: '画师A',
        authors: const ['画师A'],
        coverUrl: 'https://img.example.com/nh.jpg',
        tags: const ['画师A', '标签1'],
        tagCategories: const {
          'Artists': ['画师A'],
          'Tags': ['标签1'],
        },
        pageCount: 1,
        fetchedAt: _t0,
      );
    case 'pixiv':
      return OnlineComicDetail(
        sourceKey: 'pixiv',
        target: target,
        id: target,
        title: 'Pixiv $target',
        author: 'Pixiv author',
        coverUrl: 'https://img.example.com/pixiv-$target.jpg',
        tags: const ['pixiv-tag'],
        pageCount: 2,
        likeCount: 1,
        viewCount: 2,
        commentCount: 3,
        sourceExtras: const {
          'authorId': '1',
          'illustType': 0,
          'isUgoira': false,
          'viewCount': 2,
          'width': 100,
          'height': 200,
        },
        fetchedAt: _t0,
      );
    case 'komiic':
      return OnlineComicDetail(
        sourceKey: 'komiic',
        target: target,
        id: target,
        title: title ?? 'Komiic $target',
        author: '作者K',
        authors: const ['作者K'],
        coverUrl: 'https://img.example.com/komiic-$target.jpg',
        description: 'komiic desc',
        tags: const ['komiic-tag'],
        chapterCount: 1,
        chapters: const [
          OnlineComicChapter(id: 'c1', name: '1'),
        ],
        fetchedAt: _t0,
      );
    default:
      throw StateError('unexpected source $source');
  }
}

/// 记录调用的 detailFetcher；`respond` 可按调用序号/入参返回不同结果。
class _RecordingFetcher {
  final calls = <({String source, String target})>[];

  OnlineComicDetailFetchResult Function(int index, String source, String target)?
      respond;

  Future<OnlineComicDetailFetchResult> call(String source, String target) async {
    calls.add((source: source, target: target));
    final handler = respond;
    if (handler == null) {
      return OnlineComicDetailFetchResult.success(_detailFor(source, target));
    }
    return handler(calls.length - 1, source, target);
  }
}

AiToolExecutionContext _ctx({bool vision = false}) => AiToolExecutionContext(
      operationId: 'ai-unified-migration-op',
      visionEnabled: vision,
      remainingImageSlots: 4,
    );

AiResultItem _queueItem(String source, String id, {String? title}) =>
    AiResultItem(
      id: id,
      title: title ?? 'title-$id',
      author: 'author',
      coverUrl: '',
      source: source,
      tags: const [],
      availability: const {},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final savedSettings = List<String>.of(appdata.settings);
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  final savedHttp = HttpOverrides.current;
  final savedRecording = LogManager.recordingEnabled;
  final originalPaths = PathProviderPlatform.instance;
  late Directory workspace;
  late Uint8List redPng;
  var serial = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('ai_unified_detail_');
    final appData = Directory(p.join(workspace.path, 'app'));
    await appData.create(recursive: true);
    App.dataPath = appData.path;
    final support = Directory(p.join(workspace.path, 'support'));
    await support.create(recursive: true);
    PathProviderPlatform.instance = _Paths(support.path);
    SharedPreferences.setMockInitialValues({});
    redPng = await _png();
    LogManager.recordingEnabled = false;
    // 一次性进入全局暂停并加载队列：让 `_queueLoaded` 为 true，之后每个用例的
    // `removeAll + persistQueue` 才会沿 `_queueSaveTail` 真正等待全部保存完成，
    // 避免 `debugResetSerialChainsForTesting` 之后新旧保存并发重命名同一 tmp。
    OnlineDownloadManager.instance.pauseAll();
    await OnlineDownloadManager.instance.loadQueue();
    await OnlineDownloadManager.instance.persistQueue();
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    LogManager.recordingEnabled = savedRecording;
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    serial++;
    HttpOverrides.global = _Offline();
    appdata.settings[22] = p.join(workspace.path, 'download-$serial');
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    appdata.settings[aiCapabilityGetComicDetailSettingIndex] = '1';
    appdata.settings[aiModelSupportsVisionSettingIndex] = '1';
    appdata.settings[aiAutoDownloadEnabledSettingIndex] = '0';
    ComicSource.sources
      ..clear()
      ..addAll([
        builtin_picacg.picacg,
        builtin_jm.jm,
        builtin_eh.ehentai,
        builtin_nh.nhentai,
        builtin_pixiv.pixiv,
        builtin_komiic.komiic,
      ]);
    clearOnlineDetailInfoCache();
    await AiDownloadQueue.instance.clear();
  });

  tearDown(() async {
    aiCoverByteLoaderForTesting = null;
    OnlineDownloadManager.instance.removeAll(
        OnlineDownloadManager.instance.tasks.map((task) => task.id).toList());
    try {
      await OnlineDownloadManager.instance
          .persistQueue()
          .timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {}
    OnlineDownloadManager.instance.debugResetSerialChainsForTesting();
    await AiDownloadQueue.instance.clear();
    try {
      await closeCoverLifecycleFixture();
    } catch (_) {}
    clearOnlineDetailInfoCache();
    appdata.settings = List<String>.of(savedSettings);
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    HttpOverrides.global = savedHttp;
  });

  group('GetComicDetailTool · 统一入口（detailFetcher 注入）', () {
    late _RecordingFetcher fetcher;
    late GetComicDetailTool tool;

    setUp(() {
      fetcher = _RecordingFetcher();
      tool = GetComicDetailTool(detailFetcher: fetcher.call);
    });

    test('成功路径 data 与旧 JSON 一致 + not_requested；同 id 二次 include_cover:false 命中缓存（0 请求）', () async {
      final first = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'A'}, _ctx());
      expect(first.ok, isTrue, reason: first.message);
      expect(fetcher.calls, [(source: 'picacg', target: 'A')]);
      final data = Map<String, Object?>.from(first.data! as Map);
      expect(data['cover_status'], 'not_requested');
      expect(data['cover_message'], '仅获取详情文本和封面地址，尚未查看实际图片');
      final expected = aiComicDetailJson(_detailFor('picacg', 'A'));
      data
        ..remove('cover_status')
        ..remove('cover_message');
      expect(data, expected);
      expect(first.images, isEmpty);

      final second = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'A'}, _ctx());
      expect(second.ok, isTrue);
      expect(fetcher.calls, hasLength(1),
          reason: '同 id 二次 include_cover:false 命中 5min 完整缓存（0 请求）');
      expect(onlineDetailInfoCacheSize, greaterThan(0));
    });

    test('include_cover + 视觉不可用（context.visionEnabled=false 或设置=0）→ vision_disabled，不取 raw、命中缓存', () async {
      await tool.executeWithContext({'source': 'picacg', 'id': 'B'}, _ctx());
      expect(fetcher.calls, hasLength(1));

      final offByContext = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'B', 'include_cover': true}, _ctx());
      expect(offByContext.ok, isTrue);
      expect((offByContext.data as Map)['cover_status'], 'vision_disabled');
      expect(offByContext.images, isEmpty);
      expect(fetcher.calls, hasLength(1),
          reason: 'vision 不可用不需要 raw，走缓存即可');

      appdata.settings[aiModelSupportsVisionSettingIndex] = '0';
      final offBySetting = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'B', 'include_cover': true},
          _ctx(vision: true));
      expect(offBySetting.ok, isTrue);
      expect((offBySetting.data as Map)['cover_status'], 'vision_disabled');
      expect(fetcher.calls, hasLength(1));
    });

    test('include_cover + 视觉可用：绕缓存带 raw（再次请求）；raw 用于封面 → ready + 图片', () async {
      aiCoverByteLoaderForTesting = (request, abort) async =>
          StreamImageLoadResult(
              stream: Stream.value(redPng),
              expectedTotalBytes: redPng.length);

      await tool.executeWithContext({'source': 'picacg', 'id': 'C'}, _ctx());
      expect(fetcher.calls, hasLength(1));

      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.success(
          _detailFor(s, t),
          rawDetail: _picacgRaw(id: t, title: 'Neutral $t'));
      final covered = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'C', 'include_cover': true},
          _ctx(vision: true));
      expect(covered.ok, isTrue, reason: covered.message);
      expect(fetcher.calls, hasLength(2),
          reason: 'include_cover + vision 可用必须带 raw：绕过完整缓存重新取数');
      final data = Map<String, Object?>.from(covered.data! as Map);
      expect(data['cover_status'], 'ready');
      expect(data['cover_image_id'], 'picacg:C');
      expect(covered.images, hasLength(1));
      expect(covered.images.single.identity, 'picacg:C');
      expect(covered.images.single.caption, contains('Neutral C'));

      final again = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'C'}, _ctx());
      expect(again.ok, isTrue);
      expect(fetcher.calls, hasLength(2),
          reason: '随后 include_cover:false 命中完整缓存');
    });

    test('include_cover + 视觉可用但取数未带 raw（防御兜底）→ failed 文案，文本仍可用', () async {
      final result = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'D', 'include_cover': true},
          _ctx(vision: true));
      expect(result.ok, isTrue);
      final data = Map<String, Object?>.from(result.data! as Map);
      expect(data['cover_status'], 'failed');
      expect(data['cover_message'],
          '封面读取失败、过大或请求已取消；详情文本仍可使用，未发送实际图片');
      expect(data['title'], 'Neutral D');
      expect(result.images, isEmpty);
      expect(fetcher.calls, hasLength(1));
    });

    test('失败映射：failed 透传文案、invalidTarget 用统一文案、unsupportedSource 保旧文案、异常前缀', () async {
      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.failure(
          OnlineComicDetailFailureKind.failed,
          errorMessage: '漫画源已停用');
      final failed =
          await tool.executeWithContext({'source': 'picacg', 'id': 'E'}, _ctx());
      expect(failed.ok, isFalse);
      expect(failed.message, '漫画源已停用');

      fetcher.respond = (i, s, t) =>
          OnlineComicDetailFetchResult.failure(
              OnlineComicDetailFailureKind.invalidTarget);
      final invalid = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'E2'}, _ctx());
      expect(invalid.ok, isFalse);
      expect(invalid.message, '作品标识无效或缺失');

      fetcher.respond = (i, s, t) =>
          OnlineComicDetailFetchResult.failure(
              OnlineComicDetailFailureKind.unsupportedSource);
      final unsupported = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'E3'}, _ctx());
      expect(unsupported.ok, isFalse);
      expect(unsupported.message, 'unsupported source');

      fetcher.respond = (i, s, t) => throw StateError('boom');
      final thrown = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'E4'}, _ctx());
      expect(thrown.ok, isFalse);
      expect(thrown.message, startsWith('详情获取失败：'));
    });

    test('取数前按旧规则归一入参 id（JM123 / jm123 / NH123 / nh123 / Pixiv123）', () async {
      for (final (String source, String id, String target) in [
        ('jm', 'JM123', '123'),
        ('jm', 'jm123', '123'),
        ('nhentai', 'NH123', '123'),
        ('nhentai', 'nh123', '123'),
        ('pixiv', 'Pixiv123', '123'),
      ]) {
        fetcher.calls.clear();
        // 不同大小写写法归一后是同一 canonical key（jm|123 等），每轮清完整缓存，
        // 确保断言的是「取数前归一」而不是缓存命中。
        clearOnlineDetailInfoCache();
        final result = await tool.executeWithContext(
            {'source': source, 'id': id}, _ctx());
        expect(result.ok, isTrue, reason: '$source $id: ${result.message}');
        expect(fetcher.calls, [(source: source, target: target)],
            reason: '$source $id');
      }
    });

    test('前置校验保留：非法 id / URL 不取数；EH text-only 带 query 原样传统一入口；cover 带 query 仍被拒', () async {
      final illegal = await tool.executeWithContext(
          {'source': 'picacg', 'id': 'https://example.com/x'}, _ctx());
      expect(illegal.ok, isFalse);
      expect(illegal.message, '漫画ID不可包含URL或本地路径');
      expect(fetcher.calls, isEmpty);

      const link = 'https://e-hentai.org/g/42/abc/?p=1&nw=1';
      final textOnly = await tool.executeWithContext(
          {'source': 'ehentai', 'id': link}, _ctx());
      expect(textOnly.ok, isTrue, reason: textOnly.message);
      expect(fetcher.calls, [(source: 'ehentai', target: link)]);
      expect((textOnly.data as Map)['cover_status'], 'not_requested');
      expect((textOnly.data as Map)['title'], 'EH title');

      fetcher.calls.clear();
      final cover = await tool.executeWithContext(
          {'source': 'ehentai', 'id': link, 'include_cover': true},
          _ctx(vision: true));
      expect(cover.ok, isFalse);
      expect(cover.message, startsWith('无法查看此来源详情：'));
      expect(fetcher.calls, isEmpty);
    });
  });

  group('DownloadComicTool · 6 源白名单 + 统一入口 raw 入队', () {
    late _RecordingFetcher fetcher;
    late DownloadComicTool tool;

    setUp(() {
      fetcher = _RecordingFetcher();
      tool = DownloadComicTool(detailFetcher: fetcher.call);
    });

    test('白名单外（JS / 未知）→ unsupported source，不取数', () async {
      for (final source in ['custom_js_demo', 'nope']) {
        final result = await tool.execute({'source': source, 'id': '1'});
        expect(result.ok, isFalse, reason: source);
        expect(result.message, 'unsupported source', reason: source);
      }
      expect(fetcher.calls, isEmpty);
    });

    test('id 缺失/空白 → id is required，不取数', () async {
      final missing = await tool.execute({'source': 'jm'});
      expect(missing.message, 'id is required');
      final blank = await tool.execute({'source': 'jm', 'id': '   '});
      expect(blank.message, 'id is required');
      expect(fetcher.calls, isEmpty);
    });

    test('取数失败透传 errorMessage；入参 jm123 归一到 target 123', () async {
      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.failure(
          OnlineComicDetailFailureKind.failed,
          errorMessage: '网络失败');
      final result = await tool.execute({'source': 'jm', 'id': 'jm123'});
      expect(result.ok, isFalse);
      expect(result.message, '网络失败');
      expect(fetcher.calls, [(source: 'jm', target: '123')]);
    });

    test('raw 缺失或错型 → 详情数据异常，无法加入下载队列', () async {
      fetcher.respond = (i, s, t) =>
          OnlineComicDetailFetchResult.success(_detailFor(s, t));
      final missing = await tool.execute({'source': 'picacg', 'id': 'R1'});
      expect(missing.ok, isFalse);
      expect(missing.message, '详情数据异常，无法加入下载队列');

      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.success(
          _detailFor(s, t),
          rawDetail: _jmRaw(id: '999'));
      final wrong = await tool.execute({'source': 'picacg', 'id': 'R2'});
      expect(wrong.ok, isFalse);
      expect(wrong.message, '详情数据异常，无法加入下载队列');
    });

    test('6 源成功入队：taskId/title 沿用各源既有约定；任务进入真实 OnlineDownloadManager', () async {
      fetcher.respond = (i, s, t) {
        switch (s) {
          case 'picacg':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _picacgRaw(id: 'p1', title: 'P title'));
          case 'jm':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _jmRaw(id: '123', title: 'JM title'));
          case 'ehentai':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _ehRaw(title: 'EH title'));
          case 'nhentai':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _nhRaw(id: '456', title: 'NH title'));
          case 'pixiv':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _pixivRaw(id: '9001', title: 'Pixiv title'));
          case 'komiic':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _komiicRaw(id: '62005', title: 'Komiic title'));
          default:
            throw StateError('unexpected source $s');
        }
      };

      final picacg = await tool.execute({'source': 'picacg', 'id': 'p1'});
      expect(picacg.ok, isTrue, reason: picacg.message);
      expect(picacg.message, '已加入下载队列');
      expect(picacg.data, {'taskId': 'p1', 'title': 'P title'});

      final jm = await tool.execute({'source': 'jm', 'id': 'jm123'});
      expect(jm.ok, isTrue, reason: jm.message);
      expect(jm.data, {'taskId': 'jm123', 'title': 'JM title'});

      final eh = await tool.execute({'source': 'ehentai', 'id': _ehLink});
      expect(eh.ok, isTrue, reason: eh.message);
      expect(eh.data, {'taskId': '220980-abc123def', 'title': 'EH title'});

      final nh = await tool.execute({'source': 'nhentai', 'id': 'nhentai456'});
      expect(nh.ok, isTrue, reason: nh.message);
      expect(nh.data, {'taskId': 'nhentai456', 'title': 'NH title'});

      final pixiv = await tool.execute({'source': 'pixiv', 'id': 'Pixiv9001'});
      expect(pixiv.ok, isTrue, reason: pixiv.message);
      expect(pixiv.message, '已加入下载队列');
      expect(pixiv.data, {'taskId': 'pixiv9001', 'title': 'Pixiv title'});

      final komiic = await tool.execute({'source': 'komiic', 'id': '62005'});
      expect(komiic.ok, isTrue, reason: komiic.message);
      expect(komiic.message, '已加入下载队列');
      expect(komiic.data, {'taskId': 'komiic62005', 'title': 'Komiic title'});

      final tasks = OnlineDownloadManager.instance.tasks;
      expect(tasks, hasLength(6));
      expect(
          tasks.map((task) => task.taskId).toSet(),
          {
            'p1',
            'jm123',
            '220980-abc123def',
            'nhentai456',
            'pixiv9001',
            'komiic62005',
          });
    });
  });

  group('AiDownloadQueue.startDownload · 统一入口 raw 入队', () {
    late _RecordingFetcher fetcher;

    setUp(() {
      fetcher = _RecordingFetcher();
    });

    test('升级路径：旧队列里已有的 pixiv / komiic 条目可直接下载成功并移除', () async {
      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.success(
        _detailFor(s, t),
        rawDetail: s == 'pixiv'
            ? _pixivRaw(id: '1', title: 'Pixiv title')
            : _komiicRaw(id: '2', title: 'Komiic title'),
      );
      await AiDownloadQueue.instance
          .addItems([_queueItem('pixiv', '1'), _queueItem('komiic', '2')]);
      expect(AiDownloadQueue.instance.items, hasLength(2));
      for (final item in List<AiResultItem>.of(AiDownloadQueue.instance.items)) {
        final ok = await AiDownloadQueue.instance
            .startDownload(item, detailFetcher: fetcher.call);
        expect(ok, isTrue, reason: item.source);
      }
      expect(AiDownloadQueue.instance.items, isEmpty);
      expect(
          OnlineDownloadManager.instance.tasks.map((t) => t.taskId).toSet(),
          {'pixiv1', 'komiic2'});
      expect(
          fetcher.calls,
          [
            (source: 'pixiv', target: '1'),
            (source: 'komiic', target: '2'),
          ]);
    });

    test('白名单外（JS / 未知）→ false、不取数、不写下载任务', () async {
      final js = await AiDownloadQueue.instance.startDownload(
          _queueItem('custom_js_demo', '3'),
          detailFetcher: fetcher.call);
      expect(js, isFalse);
      final unknown = await AiDownloadQueue.instance.startDownload(
          _queueItem('nope', '4'),
          detailFetcher: fetcher.call);
      expect(unknown, isFalse);
      expect(fetcher.calls, isEmpty);
      expect(AiDownloadQueue.instance.items, isEmpty);
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });

    test('取数失败 → false、保留条目、不写下载任务', () async {
      await AiDownloadQueue.instance.addItems([_queueItem('picacg', 'p1')]);
      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.failure(
          OnlineComicDetailFailureKind.failed,
          errorMessage: '漫画源已停用');
      final ok = await AiDownloadQueue.instance
          .startDownload(AiDownloadQueue.instance.items.single,
              detailFetcher: fetcher.call);
      expect(ok, isFalse);
      expect(fetcher.calls, [(source: 'picacg', target: 'p1')]);
      expect(AiDownloadQueue.instance.items, hasLength(1));
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });

    test('raw 缺失 → false、保留条目、不写下载任务', () async {
      await AiDownloadQueue.instance.addItems([_queueItem('nhentai', '456')]);
      fetcher.respond = (i, s, t) =>
          OnlineComicDetailFetchResult.success(_detailFor(s, t));
      final ok = await AiDownloadQueue.instance
          .startDownload(AiDownloadQueue.instance.items.single,
              detailFetcher: fetcher.call);
      expect(ok, isFalse);
      expect(AiDownloadQueue.instance.items, hasLength(1));
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });

    test('6 源成功入队 → 条目移除并返回 true；旧前缀 JM123 / nh123 归一到 123', () async {
      fetcher.respond = (i, s, t) {
        switch (s) {
          case 'picacg':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _picacgRaw(id: t, title: 'P title'));
          case 'jm':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _jmRaw(id: t, title: 'JM title'));
          case 'ehentai':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _ehRaw(title: 'EH title'));
          case 'nhentai':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _nhRaw(id: t, title: 'NH title'));
          case 'pixiv':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _pixivRaw(id: t, title: 'Pixiv title'));
          case 'komiic':
            return OnlineComicDetailFetchResult.success(_detailFor(s, t),
                rawDetail: _komiicRaw(id: t, title: 'Komiic title'));
          default:
            throw StateError('unexpected source $s');
        }
      };

      final cases = <({String source, String id, String target})>[
        (source: 'picacg', id: 'p1', target: 'p1'),
        (source: 'jm', id: 'JM123', target: '123'),
        (source: 'ehentai', id: _ehLink, target: _ehLink),
        (source: 'nhentai', id: 'nh123', target: '123'),
        (source: 'pixiv', id: 'pixiv90', target: '90'),
        (source: 'komiic', id: '62005', target: '62005'),
      ];
      for (final c in cases) {
        fetcher.calls.clear();
        await AiDownloadQueue.instance.addItems([_queueItem(c.source, c.id)]);
        final ok = await AiDownloadQueue.instance.startDownload(
            AiDownloadQueue.instance.items.single,
            detailFetcher: fetcher.call);
        expect(ok, isTrue, reason: '${c.source}:${c.id}');
        expect(fetcher.calls, [(source: c.source, target: c.target)],
            reason: '${c.source}:${c.id} 统一入口前的归一');
        expect(AiDownloadQueue.instance.items, isEmpty,
            reason: '${c.source}:${c.id} 入队成功后条目移除');
      }

      expect(OnlineDownloadManager.instance.tasks, hasLength(6));
      expect(
          OnlineDownloadManager.instance.tasks.map((t) => t.taskId).toSet(),
          {
            'p1',
            'jm123',
            '220980-abc123def',
            'nhentai123',
            'pixiv90',
            'komiic62005',
          });
    });
  });
}
