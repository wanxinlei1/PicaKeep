import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat, SemanticsAction;

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/comic_source/built_in/ehentai.dart';
import 'package:picakeep/comic_source/built_in/jm.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/eh_network/eh_list_parsing.dart';
import 'package:picakeep/pages/online_search/online_search_page.dart';
import 'package:picakeep/pages/online_search/online_search_logic.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/eh_site_filter_preference.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart'
    show OnlineBatchDownloadEntryBuilder;
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/blocked_comic_placeholder.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/pages/explore/explore_common.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';

import 'support/http_image_fixture.dart';
import 'support/cover_lifecycle_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  测试替身:路径、图片 HTTP、假源、假漫画
// ─────────────────────────────────────────────────────────────────────────────

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

/// 1x1 透明 PNG:让结果页封面走完整解码路径,而不是依赖网络失败。
final Uint8List _transparentPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==',
);

class _FakeHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _FakeHttpClient();
}

class _FakeHttpClient implements HttpClient {
  @override
  bool autoUncompress = true;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _FakeHttpRequest(url);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClient.${invocation.memberName}');
}

class _FakeHttpRequest implements HttpClientRequest {
  _FakeHttpRequest(this.uri);

  @override
  final Uri uri;

  @override
  final HttpHeaders headers = _FakeHttpHeaders();

  @override
  Future<HttpClientResponse> close() async => _FakeHttpResponse();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClientRequest.${invocation.memberName}');
}

class _FakeHttpHeaders implements HttpHeaders {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeHttpResponse implements HttpClientResponse {
  @override
  int get statusCode => HttpStatus.ok;

  @override
  int get contentLength => _transparentPng.length;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return Stream<List<int>>.value(_transparentPng).listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClientResponse.${invocation.memberName}');
}

class _FakeComic extends BaseComic {
  _FakeComic(this.id,
      {String? title, List<String>? tags, String? author, String? coverUrl})
      : _title = title ?? 'comic-$id',
        _tags = tags ?? const <String>[],
        _author = author ?? 'author-$id',
        _coverUrl = coverUrl ?? 'https://example.invalid/$id.jpg';

  @override
  final String id;
  final String _title;
  final List<String> _tags;
  final String _author;
  String _coverUrl;

  @override
  String get title => _title;

  @override
  String get subTitle => _author;

  @override
  String get cover => _coverUrl;

  set cover(String value) => _coverUrl = value;

  @override
  List<String> get tags => _tags;

  @override
  String get description => 'desc-$id';

  @override
  Map<String, dynamic> toJson() => {'kind': 'fake', 'id': id};
}

typedef _Req = ({String source, String keyword, int page, String option});

/// 记录每一次 loadPage 调用,并允许测试控制完成顺序。
class _Handle {
  _Handle(this.key);

  final String key;
  final List<_Req> requests = <_Req>[];
  final List<Completer<Res<List<BaseComic>>>> pending =
      <Completer<Res<List<BaseComic>>>>[];

  /// 返回 Future 的应答器:同步 throw 与 `Future.error` 是两条不同路径,
  /// 都由测试显式构造。
  Future<Res<List<BaseComic>>> Function(
      String keyword, int page, String option)? responder;

  int detailBuilds = 0;
  int headerBuilds = 0;

  Future<Res<List<BaseComic>>> load(
    String keyword,
    int page,
    String option,
  ) {
    requests.add((source: key, keyword: keyword, page: page, option: option));
    final respond = responder;
    if (respond != null) {
      return respond(keyword, page, option);
    }
    final completer = Completer<Res<List<BaseComic>>>();
    pending.add(completer);
    return completer.future;
  }

  void complete(int index, Res<List<BaseComic>> res) {
    pending[index].complete(res);
  }

  void fail(int index, Object error) {
    pending[index].completeError(error);
  }
}

ComicSource _buildSource({
  required String key,
  required String name,
  required _Handle handle,
  String defaultOption = 'a1',
  List<SearchOption> options = const <SearchOption>[],
  bool loggedIn = true,
  String? detailLabel,
  ImageHeadersBuilder? headersBuilder,
  ImageProvider Function(String url)? coverBuilder,
}) {
  return ComicSource.named(
    key: key,
    name: name,
    data: <String, dynamic>{if (loggedIn) 'token': 'test-token'},
    searchPageData: SearchPageData(
      defaultOption: defaultOption,
      searchOptions: options,
      loadPage: (keyword, page, option) => handle.load(keyword, page, option),
    ),
    comicPageBuilder: (comic) {
      handle.detailBuilds++;
      return Scaffold(
        body: Text('${detailLabel ?? 'detail'}-${comic.id}'),
      );
    },
    imageHeadersBuilder: headersBuilder == null
        ? null
        : (comic) {
            handle.headerBuilds++;
            return headersBuilder(comic);
          },
    imageProviderBuilder: coverBuilder,
  );
}

const List<SearchOption> _twoOptions = <SearchOption>[
  SearchOption(label: 'A1', value: 'a1'),
  SearchOption(label: 'A2', value: 'a2'),
];

const List<SearchOption> _betaOptions = <SearchOption>[
  SearchOption(label: 'B1', value: 'b1'),
  SearchOption(label: 'B2', value: 'b2'),
];

// ─────────────────────────────────────────────────────────────────────────────
//  测试环境
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late List<ComicSource> originalSources;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;
  final HttpOverrides? originalHttpOverrides = HttpOverrides.current;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_search_page_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    HttpOverrides.global = _FakeHttpOverrides();
  });

  tearDownAll(() async {
    await flushWorkCoverPreparation();
    await CoverCache.instance.flush();
    await LocalFavoritesManager().settleQueue();
    await LocalFavoriteGroupService.instance.dispose();
    await LocalFavoritesManager().dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    LocalTrashStore.instance.dispose();
    await ImageDiskQuota.overrideForTesting?.drain();
    await closeCoverLifecycleFixture();
    await LogFileService.instance.dispose();
    HttpOverrides.global = originalHttpOverrides;
    PathProviderPlatform.instance = originalPaths;
    // 本文件的封面/搜索封面用 Image.file / 在线图片 provider，widget 测试结束时
    // `ui.Image`/`ImmutableBuffer` 可能还挂在引擎侧；Windows 上会锁住
    // `cache/online_images/**`，让 workspace 递归删除撞 errno 32。先释放图片缓存，
    // 与其它封面测试的 tearDown 同一做法；只清缓存，不跳过删除。
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    if (await workspace.exists()) {
      for (var attempt = 0; attempt < 4; attempt++) {
        try {
          await workspace.delete(recursive: true);
          break;
        } on FileSystemException {
          if (attempt == 3) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setTagTranslationsForTesting(<String, Map<String, String>>{}, ready: true);
    originalSources = List<ComicSource>.of(ComicSource.sources);
    appdata.searchHistory.clear();
    appdata.blockingKeyword.clear();
    appdata.settings[25] = '0';
    appdata.settings[64] = '0';
    appdata.settings[83] = '0';
    // 40 计划：本文件的切源/契约用例使用 key='ehentai' 的假源；R18 默认关闭
    // 会把它从源选择中过滤掉。这里统一开启四源可见，默认隐藏由
    // `r18_source_visibility_pages_test.dart`（新文件）覆盖。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    resetTagTranslationsForTesting();
    appdata.searchHistory.clear();
  });

  void useSources(List<ComicSource> sources) {
    ComicSource.sources
      ..clear()
      ..addAll(sources);
  }

  /// 直接读内置声明,不依赖 ComicSource.init() 是否已经跑过。
  ComicSource builtInSource(String key) =>
      ComicSource.builtIn.firstWhere((source) => source.key == key);

  Future<void> pumpPage(
    WidgetTester tester,
    ComicSource source, {
    String keyword = 'kw',
    String option = '',
    Size? size,
    OnlineBatchDownloadEntryBuilder? batchDownloadEntryBuilder,
  }) async {
    if (size != null) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
    }
    await tester.pumpWidget(
      MaterialApp(
        home: OnlineSearchResultPage(
          source: source,
          keyword: keyword,
          option: option,
          batchDownloadEntryBuilder: batchDownloadEntryBuilder,
        ),
      ),
    );
    await tester.pump();
  }

  /// 弹窗/菜单动画用受控 pump:页面可能长期处于 loading(无限转圈),
  /// 不能使用 pumpAndSettle。
  Future<void> settleDialog(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> openSourceDialog(WidgetTester tester, {bool wide = true}) async {
    if (wide) {
      await tester.tap(find.byTooltip('切换源'));
    } else {
      await tester.tap(find.byTooltip('更多'));
      await settleDialog(tester);
      await tester.tap(find.text('切换源').last);
    }
    await settleDialog(tester);
  }

  Future<void> openOptionDialog(WidgetTester tester, {bool wide = true}) async {
    if (wide) {
      await tester.tap(find.byTooltip('搜索选项'));
    } else {
      await tester.tap(find.byTooltip('更多'));
      await settleDialog(tester);
      await tester.tap(find.text('搜索选项').last);
    }
    await settleDialog(tester);
  }

  FilledButton confirmButton(WidgetTester tester) =>
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, '确认'));

  Res<List<BaseComic>> ok(List<BaseComic> items, {dynamic subData}) =>
      Res<List<BaseComic>>(items, subData: subData);

  /// 028:搜索结果页已无「继续加载」按钮,首屏不足一屏会自动续页。凡是用例
  /// 只想验证“第 1 页已到、不要多请求”,就必须让第 1 页本身可滚动。
  /// 8 条 × 164dp = 1312dp 内容,默认 800dp 视图(400×800/400×900)下
  /// `maxScrollExtent > 0`,自动续页不触发。首条 id 仍是 `1`,标题 `comic-1`。
  List<BaseComic> scrollablePage(int page) =>
      List<BaseComic>.generate(8, (i) => _FakeComic('$page-$i'));

  // ───────────────────────────────────────────────────────────────────────────
  testWidgets('普通搜索结果保留稳定条目 key 并启用封面旧帧连续性', (tester) async {
    final handle = _Handle('alpha');
    final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
    useSources(<ComicSource>[source]);

    await pumpPage(tester, source);
    handle.complete(0, ok(scrollablePage(1)));
    await tester.pump();

    final itemFinder = find.byKey(const ValueKey('online-search-alpha-1-0'));
    expect(itemFinder, findsOneWidget);
    final tile = tester.widget<DownloadedComicTile>(find.descendant(
      of: itemFinder,
      matching: find.byType(DownloadedComicTile),
    ));
    expect(tile.gaplessCoverPlayback, isTrue);
  });

  testWidgets('连续搜索续页保留同一查询的入场历史', (tester) async {
    final handle = _Handle('alpha');
    configureCoverLifecycleSqlite();
    final previousMotion = appdata.settings[coverMotionEnabledSettingIndex];
    appdata.settings[coverMotionEnabledSettingIndex] = '1';
    addTearDown(() => appdata.settings[coverMotionEnabledSettingIndex] = previousMotion);
    final source = _buildSource(
      key: 'alpha',
      name: 'Alpha',
      handle: handle,
      coverBuilder: (_) => MemoryImage(_transparentPng),
    );
    useSources(<ComicSource>[source]);

    await pumpPage(tester, source, size: const Size(400, 800));
    handle.complete(0, ok(scrollablePage(1), subData: 2));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));

    final hostFinder = find.byType(CoverMotionPageHost);
    final firstCard = find.byKey(const ValueKey('online-search-alpha-1-0'));
    expect(firstCard, findsOneWidget);
    double entranceOpacity(Finder card) {
      final opacities = find.ancestor(of: card, matching: find.byType(Opacity));
      return opacities.evaluate().isEmpty
          ? 1
          : tester.widget<Opacity>(opacities.first).opacity;
    }

    final firstScope = CoverMotionScope.maybeOf(tester.element(firstCard))!;
    final firstPlayedIds = Set<String>.of(firstScope.playedIds);
    expect(firstPlayedIds, isNotEmpty, reason: '首屏卡片完成入场后应记录在搜索宿主中');
    expect(entranceOpacity(firstCard), 1);
    final firstPageScope =
        tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey;
    expect(handle.requests.map((request) => request.page), [1]);

    await tester.drag(find.byType(ListView).first, const Offset(0, -2000));
    await tester.pump();
    expect(handle.requests.map((request) => request.page), [1, 2]);

    handle.complete(1, ok(scrollablePage(2), subData: 2));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));

    final extendedScope =
        tester.widget<CoverMotionPageHost>(hostFinder).itemScopeKey;
    expect(extendedScope, firstPageScope, reason: '连续续页新增条目不应清空已播放卡片的历史');
    final nextPageCard = find.byKey(const ValueKey('online-search-alpha-2-0'));
    expect(nextPageCard, findsOneWidget);
    expect(
      CoverMotionScope.maybeOf(tester.element(nextPageCard))!.playedIds,
      containsAll(firstPlayedIds),
    );

    await tester.drag(find.byType(ListView).first, const Offset(0, 2000));
    await tester.pump();
    await tester.pump();
    expect(firstCard, findsOneWidget);
    expect(entranceOpacity(firstCard), 1, reason: '续页后滚回已播卡片时应保持入场终态');
  });

  testWidgets('生产搜索列表在本地数据通知期间保留邻卡帧和目标旧帧', (tester) async {
    final red = img.encodePng(img.Image(width: 24, height: 32)
      ..clear(img.ColorRgba8(210, 35, 45, 255)));
    final blue = img.encodePng(img.Image(width: 24, height: 32)
      ..clear(img.ColorRgba8(35, 90, 215, 255)));
    final fixture = await HttpImageFixture.start((uri, _) {
      if (uri.path == '/target-old.png') return HttpImageReply(red);
      return HttpImageReply(blue);
    });
    final previousImageManager = workCoverImageManagerForTesting;
    final previousQuota = ImageDiskQuota.overrideForTesting;
    configureCoverLifecycleSqlite();
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    addTearDown(() => ImageDiskQuota.overrideForTesting = previousQuota);
    addTearDown(fixture.close);
    final imageDio = directImageDio();
    workCoverImageManagerForTesting = OnlineImageManager.forTesting(imageDio);
    addTearDown(() {
      workCoverImageManagerForTesting = previousImageManager;
      imageDio.close(force: true);
    });

    final previousMotion = appdata.settings[coverMotionEnabledSettingIndex];
    appdata.settings[coverMotionEnabledSettingIndex] = '0';
    addTearDown(() => appdata.settings[coverMotionEnabledSettingIndex] = previousMotion);

    final target = _FakeComic('1-0', coverUrl: fixture.url('/target-old.png'));
    final neighbor = _FakeComic('1-1', coverUrl: fixture.url('/neighbor.png'));
    final handle = _Handle('alpha')
      ..responder = (_, __, ___) async => ok(<BaseComic>[
            target,
            neighbor,
            for (var i = 2; i < 8; i++)
              _FakeComic('1-$i', coverUrl: fixture.url('/other-$i.png')),
          ], subData: 8);
    final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
    useSources(<ComicSource>[source]);

    final rebuildVersion = ValueNotifier<int>(0);
    final previousUpdater = App.updater;
    var appRefreshCalls = 0;
    App.updater = () {
      appRefreshCalls++;
      rebuildVersion.value++;
    };
    addTearDown(() {
      App.updater = previousUpdater;
      rebuildVersion.dispose();
    });

    await tester.pumpWidget(MaterialApp(
      home: ValueListenableBuilder<int>(
        valueListenable: rebuildVersion,
        builder: (context, _, __) => OnlineSearchResultPage(
          source: source,
          keyword: 'kw',
          option: '',
        ),
      ),
    ));
    await tester.pump();

    final targetCard = find.byKey(const ValueKey('online-search-alpha-1-0'));
    final neighborCard = find.byKey(const ValueKey('online-search-alpha-1-1'));
    for (var attempt = 0;
        attempt < 40 &&
            (targetCard.evaluate().isEmpty || neighborCard.evaluate().isEmpty);
        attempt++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(targetCard, findsOneWidget);
    expect(neighborCard, findsOneWidget);
    List<RenderImage> coverRenders() => find
        .byType(RawImage)
        .evaluate()
        .map((element) => element.renderObject)
        .whereType<RenderImage>()
        .toList(growable: false);
    bool hasFrames() {
      final renders = coverRenders();
      return renders.length >= 2 &&
          renders[0].image != null &&
          renders[1].image != null;
    }

    for (var attempt = 0; attempt < 240 && !hasFrames(); attempt++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(
      hasFrames(),
      isTrue,
      reason: '真实搜索卡片必须先有可见封面帧；'
          'requests=${fixture.requests.map((uri) => uri.path).toList()} '
          'logs=${LogManager.logs.reversed.take(5).map((log) => log.content).toList()}',
    );

    Future<List<int>> centerPixel(int index) async {
      final frame = coverRenders()[index].image!;
      final bytes = (await tester
          .runAsync(() => frame.toByteData(format: ImageByteFormat.rawRgba)))!;
      final pixelOffset =
          ((frame.height ~/ 2) * frame.width + (frame.width ~/ 2)) * 4;
      return bytes.buffer
          .asUint8List(bytes.offsetInBytes, bytes.lengthInBytes)
          .sublist(pixelOffset, pixelOffset + 4);
    }

    expect(await centerPixel(0), [210, 35, 45, 255]);
    expect(await centerPixel(1), [35, 90, 215, 255]);

    final list = find.byType(ListView);
    await tester.drag(list, const Offset(0, -70));
    await tester.pump(const Duration(milliseconds: 16));
    final scrollController = tester.widget<ListView>(list).controller!;
    expect(scrollController.position.maxScrollExtent, greaterThan(0));
    expect(scrollController.position.pixels, greaterThan(0));

    final gesture = await tester.startGesture(tester.getCenter(list));
    await gesture.moveBy(const Offset(0, -30));
    await tester.pump(const Duration(milliseconds: 16));

    final requestsBeforeNotification = fixture.requests.length;
    final localVersion = App.localDataVersion.value;
    App.notifyLocalDataChanged(
      refreshApp: false,
      coverIdentity: CoverIdentity.fromSource('alpha', target.id),
    );
    expect(App.localDataVersion.value, localVersion + 1);
    await tester.pump();
    expect(appRefreshCalls, 0, reason: '普通下载提交不应触发根 App.updater 重建整个导航树');
    expect(await centerPixel(0), [210, 35, 45, 255]);
    expect(await centerPixel(1), [35, 90, 215, 255]);
    expect(fixture.requests, hasLength(requestsBeforeNotification),
        reason: '提交通知不得使搜索宿主重新解析当前结果封面');
    expect(scrollController.position.pixels, greaterThan(0),
        reason: '下载完成通知期间列表仍处于滚动位置');
    await gesture.up();
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
  });

  //  A01 初始选项规范化
  // ───────────────────────────────────────────────────────────────────────────

  testWidgets('NH ID 独立于语言描述显示，并尊重显示 ID 开关', (tester) async {
    final original = appdata.settings[comicTileDisplayConfigSettingIndex];
    addTearDown(
        () => appdata.settings[comicTileDisplayConfigSettingIndex] = original);
    final source = ComicSource.named(key: 'nhentai', name: 'NH');
    const comic = NhentaiComicBrief(
        'Sample title', '', '123456', 'English', ['full color']);
    Future<void> render({required bool showId}) async {
      appdata.settings[comicTileDisplayConfigSettingIndex] = jsonEncode({
        'search': {
          'nhentai': {'showId': showId, 'showTags': true, 'tagRows': 2}
        },
      });
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OnlineComicListItem(
        key: ValueKey(showId),
        source: source,
        comic: comic,
      ))));
      await tester.pumpAndSettle();
    }

    await render(showId: true);
    expect(find.text('ID: 123456'), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    expect(find.text('Unknown'), findsNothing);
    await render(showId: false);
    expect(find.text('ID: 123456'), findsNothing);
    expect(find.text('English'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  group('A01 初始选项规范化', () {
    testWidgets('未命中的传入值在首次请求前回落到源默认值', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        defaultOption: 'a2',
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, option: '');

      expect(handle.requests, hasLength(1));
      expect(handle.requests.single.option, 'a2');
    });

    testWidgets('命中的合法非默认值原样保留,且弹窗高亮与首次请求一致', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        defaultOption: 'a2',
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, option: 'a1');
      expect(handle.requests.single.option, 'a1');

      handle.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openOptionDialog(tester);
      final selected = tester.widget<OptionChip>(
        find.widgetWithText(OptionChip, 'A1'),
      );
      expect(selected.selected, isTrue);
      final other = tester.widget<OptionChip>(
        find.widgetWithText(OptionChip, 'A2'),
      );
      expect(other.selected, isFalse);
    });

    testWidgets('源没有声明选项时保留传入值且搜索选项入口禁用', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        defaultOption: 'a1',
        options: const <SearchOption>[],
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, option: 'kept');
      expect(handle.requests.single.option, 'kept');

      final tune = tester.widget<IconButton>(
        find.ancestor(
          of: find.byTooltip('搜索选项'),
          matching: find.byType(IconButton),
        ),
      );
      expect(tune.onPressed, isNull);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A02 空串是合法选项
  // ───────────────────────────────────────────────────────────────────────────

  group('A02 空串选项', () {
    const options = <SearchOption>[
      SearchOption(label: '全部', value: ''),
      SearchOption(label: '同人', value: 'doujinshi'),
    ];

    testWidgets('空串初始值直接提交并请求一次', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        defaultOption: '',
        options: options,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, option: '');
      expect(handle.requests.single.option, '');

      handle.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openOptionDialog(tester);
      final all = tester.widget<OptionChip>(
        find.widgetWithText(OptionChip, '全部'),
      );
      expect(all.selected, isTrue);
    });

    testWidgets('从非空选项切回空串会被当作有效选择并重搜', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        defaultOption: '',
        options: options,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, option: 'doujinshi');
      expect(handle.requests.single.option, 'doujinshi');
      handle.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openOptionDialog(tester);
      await tester.tap(find.text('全部'));
      await settleDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await settleDialog(tester);

      expect(handle.requests, hasLength(2));
      expect(handle.requests.last.option, '');
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A03 响应式顶栏
  // ───────────────────────────────────────────────────────────────────────────

  group('A03 顶栏自适应', () {
    testWidgets('400dp 顶栏只有切源与选项两个图标,399dp 与 360dp 折叠为更多菜单', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, size: const Size(400, 800));
      expect(find.byTooltip('切换源'), findsOneWidget);
      expect(find.byTooltip('搜索选项'), findsOneWidget);
      expect(find.byTooltip('更多'), findsNothing);
      // 撤除页内模式切换与顶栏刷新后(024,对齐上游),宽屏 actions 恰好两个
      // 图标:切源 + 选项。这里锁数量,防止以后又顺手加回第三个入口。
      expect(
        find.descendant(
          of: find.byType(AppBar),
          matching: find.byType(IconButton),
        ),
        findsNWidgets(3), // 切源 + 选项 + 输入框后缀的搜索按钮
      );
      expect(find.byTooltip('刷新搜索'), findsNothing);
      expect(find.byTooltip('切换分页浏览'), findsNothing);
      expect(find.byTooltip('切换连续浏览'), findsNothing);

      tester.view.physicalSize = const Size(399, 800);
      await tester.pump();
      expect(find.byTooltip('更多'), findsOneWidget);
      expect(find.byTooltip('切换源'), findsNothing);

      tester.view.physicalSize = const Size(360, 800);
      await tester.pump();
      expect(find.byTooltip('更多'), findsOneWidget);

      // 窄屏菜单里的两个入口都可达
      await tester.tap(find.byTooltip('更多'));
      await settleDialog(tester);
      expect(find.text('切换源'), findsOneWidget);
      expect(find.text('搜索选项'), findsOneWidget);
      // 菜单只剩这两项:模式与刷新已随 024 撤除。
      expect(find.byType(PopupMenuItem<int>), findsNWidgets(2));
      expect(find.text('刷新搜索'), findsNothing);
      expect(find.text('切换分页浏览'), findsNothing);
      expect(find.text('切换连续浏览'), findsNothing);
    });

    testWidgets('窄屏更多菜单可以打开两个弹窗且不叠开', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, size: const Size(360, 800));
      handle.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openSourceDialog(tester, wide: false);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('切换源'), findsWidgets);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await settleDialog(tester);
      expect(find.byType(AlertDialog), findsNothing);

      await openOptionDialog(tester, wide: false);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('排序'), findsOneWidget);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A04 切换源弹窗内容与禁用规则
  // ───────────────────────────────────────────────────────────────────────────

  group('A04 切换源列表', () {
    testWidgets('按 registry 顺序列出全部源,未登录项置灰且无法提交', (tester) async {
      final alpha = _Handle('alpha');
      final beta = _Handle('beta');
      final gamma = _Handle('gamma');
      final sources = <ComicSource>[
        _buildSource(
          key: 'alpha',
          name: 'Alpha',
          handle: alpha,
          options: _twoOptions,
        ),
        _buildSource(
          key: 'beta',
          name: 'Beta',
          handle: beta,
          options: _betaOptions,
          loggedIn: false,
        ),
        _buildSource(
          key: 'gamma',
          name: 'Gamma',
          handle: gamma,
          options: _twoOptions,
        ),
      ];
      useSources(sources);

      await pumpPage(tester, sources.first, size: const Size(400, 900));
      alpha.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openSourceDialog(tester);

      // 顺序与 registry 一致
      final titles = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byType(RadioListTile<String>),
              matching: find.byType(Text),
            ),
          )
          .map((e) => e.data)
          .whereType<String>()
          .toList();
      expect(
        titles.where((e) => e == 'Alpha' || e == 'Beta' || e == 'Gamma'),
        <String>['Alpha', 'Beta', 'Gamma'],
      );
      expect(find.text('未登录'), findsOneWidget);

      // 未登录项在控件层就是禁用的
      final betaTile = tester.widget<RadioListTile<String>>(
        find.ancestor(
          of: find.text('Beta'),
          matching: find.byType(RadioListTile<String>),
        ),
      );
      expect(betaTile.enabled, isFalse);
      final alphaTile = tester.widget<RadioListTile<String>>(
        find.ancestor(
          of: find.text('Alpha'),
          matching: find.byType(RadioListTile<String>),
        ),
      );
      expect(alphaTile.enabled, isTrue);

      // 点击置灰项不会改变选择:确认后仍停留在原源,不会切到未登录源
      await tester.tap(find.text('Beta'));
      await settleDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await settleDialog(tester);
      expect(beta.requests, isEmpty);
      expect(alpha.requests, hasLength(1));
    });

    testWidgets('全部源都不可用时确认按钮禁用', (tester) async {
      final alpha = _Handle('alpha');
      final beta = _Handle('beta');
      final sources = <ComicSource>[
        _buildSource(
          key: 'alpha',
          name: 'Alpha',
          handle: alpha,
          options: _twoOptions,
          loggedIn: false,
        ),
        _buildSource(
          key: 'beta',
          name: 'Beta',
          handle: beta,
          options: _betaOptions,
          loggedIn: false,
        ),
      ];
      useSources(sources);

      await pumpPage(tester, sources.first, size: const Size(400, 900));
      await tester.pump();

      await openSourceDialog(tester);
      expect(confirmButton(tester).onPressed, isNull);
      expect(find.text('未登录'), findsNWidgets(2));
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A05 取消语义与同值确认
  // ───────────────────────────────────────────────────────────────────────────

  group('A05 取消与同值确认', () {
    late _Handle alpha;
    late _Handle beta;
    late List<ComicSource> sources;

    setUp(() {
      alpha = _Handle('alpha');
      beta = _Handle('beta');
      sources = <ComicSource>[
        _buildSource(
          key: 'alpha',
          name: 'Alpha',
          handle: alpha,
          defaultOption: 'a2',
          options: _twoOptions,
        ),
        _buildSource(
          key: 'beta',
          name: 'Beta',
          handle: beta,
          defaultOption: 'b1',
          options: _betaOptions,
        ),
      ];
      useSources(sources);
    });

    testWidgets('改选后取消不改变配置、不新增请求、不动历史', (tester) async {
      await pumpPage(tester, sources.first, option: 'a1');
      alpha.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openSourceDialog(tester);
      await tester.tap(find.text('Beta'));
      await settleDialog(tester);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await settleDialog(tester);

      expect(alpha.requests, hasLength(1));
      expect(beta.requests, isEmpty);
      expect(appdata.searchHistory, isEmpty);
    });

    testWidgets('点遮罩关闭不改配置', (tester) async {
      await pumpPage(tester, sources.first, option: 'a1');
      alpha.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openSourceDialog(tester);
      await tester.tapAt(const Offset(5, 5));
      await settleDialog(tester);

      expect(find.byType(AlertDialog), findsNothing);
      expect(alpha.requests, hasLength(1));
      expect(beta.requests, isEmpty);
    });

    testWidgets('系统返回关闭不改配置', (tester) async {
      await pumpPage(tester, sources.first, option: 'a1');
      alpha.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openSourceDialog(tester);
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await settleDialog(tester);

      expect(find.byType(AlertDialog), findsNothing);
      expect(alpha.requests, hasLength(1));
    });

    testWidgets('确认当前源不重搜且保留非默认选项', (tester) async {
      await pumpPage(tester, sources.first, option: 'a1');
      alpha.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openSourceDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await settleDialog(tester);

      expect(alpha.requests, hasLength(1));
      await openOptionDialog(tester);
      final selected = tester.widget<OptionChip>(
        find.widgetWithText(OptionChip, 'A1'),
      );
      expect(selected.selected, isTrue);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A06 切源后的请求归属
  // ───────────────────────────────────────────────────────────────────────────

  testWidgets('A06 切源只发一次新请求且使用新源默认值、同一关键词、第一页', (tester) async {
    final alpha = _Handle('alpha');
    final beta = _Handle('beta');
    final sources = <ComicSource>[
      _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: alpha,
        defaultOption: 'a2',
        options: _twoOptions,
      ),
      _buildSource(
        key: 'beta',
        name: 'Beta',
        handle: beta,
        defaultOption: 'b1',
        options: _betaOptions,
      ),
    ];
    useSources(sources);

    await pumpPage(tester, sources.first, keyword: 'blue', option: 'a1');
    alpha.complete(0, ok(scrollablePage(1)));
    await tester.pump();

    await openSourceDialog(tester);
    await tester.tap(find.text('Beta'));
    await settleDialog(tester);
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await settleDialog(tester);

    expect(alpha.requests, hasLength(1));
    expect(beta.requests, hasLength(1));
    expect(beta.requests.single.keyword, 'blue');
    expect(beta.requests.single.page, 1);
    expect(beta.requests.single.option, 'b1');

    // 新源的选项列表与高亮立即可用
    await openOptionDialog(tester);
    final selected = tester.widget<OptionChip>(
      find.widgetWithText(OptionChip, 'B1'),
    );
    expect(selected.selected, isTrue);
    expect(find.widgetWithText(OptionChip, 'A1'), findsNothing);
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A07 选项弹窗回显与取消
  // ───────────────────────────────────────────────────────────────────────────

  testWidgets('A07 改选项后回显新值,取消不改变请求,加载态仍可打开', (tester) async {
    final handle = _Handle('alpha');
    final source = _buildSource(
      key: 'alpha',
      name: 'Alpha',
      handle: handle,
      defaultOption: 'a1',
      options: _twoOptions,
    );
    useSources(<ComicSource>[source]);

    await pumpPage(tester, source, option: 'a1');
    handle.complete(0, ok(scrollablePage(1)));
    await tester.pump();

    // 加载态(请求挂起)也能打开配置入口
    await openOptionDialog(tester);
    await tester.tap(find.text('A2'));
    await settleDialog(tester);
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await settleDialog(tester);
    expect(handle.requests, hasLength(2));
    expect(handle.requests.last.option, 'a2');

    await openOptionDialog(tester);
    final selected = tester.widget<OptionChip>(
      find.widgetWithText(OptionChip, 'A2'),
    );
    expect(selected.selected, isTrue);
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await settleDialog(tester);
    expect(handle.requests, hasLength(2));
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A08 已提交关键词与输入草稿分离
  // ───────────────────────────────────────────────────────────────────────────

  testWidgets('A08 切源使用已提交关键词,草稿保留,只有显式提交才写历史', (tester) async {
    final alpha = _Handle('alpha');
    final beta = _Handle('beta');
    final sources = <ComicSource>[
      _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: alpha,
        options: _twoOptions,
      ),
      _buildSource(
        key: 'beta',
        name: 'Beta',
        handle: beta,
        defaultOption: 'b1',
        options: _betaOptions,
      ),
    ];
    useSources(sources);

    await pumpPage(tester, sources.first, keyword: 'alpha-kw', option: 'a1');
    alpha.complete(0, ok(scrollablePage(1)));
    await tester.pump();

    await tester.enterText(find.byType(TextField), 'draft-kw');
    await tester.pump();

    await openSourceDialog(tester);
    await tester.tap(find.text('Beta'));
    await settleDialog(tester);
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await settleDialog(tester);

    expect(beta.requests.single.keyword, 'alpha-kw');
    expect(appdata.searchHistory, isEmpty);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller?.text,
      'draft-kw',
    );

    // 显式提交草稿:使用新源与新选项,并写入历史
    await tester.tap(
      find
          .descendant(
            of: find.byType(TextField),
            matching: find.byIcon(Icons.search),
          )
          .last,
    );
    await settleDialog(tester);

    expect(beta.requests, hasLength(2));
    expect(beta.requests.last.keyword, 'draft-kw');
    expect(beta.requests.last.option, 'b1');
    expect(appdata.searchHistory, contains('draft-kw'));
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A09 / A10 竞态与异步过期
  // ───────────────────────────────────────────────────────────────────────────

  group('A09 旧请求不得覆盖新查询', () {
    late _Handle alpha;
    late _Handle beta;
    late List<ComicSource> sources;

    setUp(() {
      alpha = _Handle('alpha');
      beta = _Handle('beta');
      sources = <ComicSource>[
        _buildSource(
          key: 'alpha',
          name: 'Alpha',
          handle: alpha,
          options: _twoOptions,
        ),
        _buildSource(
          key: 'beta',
          name: 'Beta',
          handle: beta,
          defaultOption: 'b1',
          options: _betaOptions,
        ),
      ];
      useSources(sources);
    });

    Future<void> switchToBeta(WidgetTester tester) async {
      await openSourceDialog(tester);
      await tester.tap(find.text('Beta'));
      await settleDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await settleDialog(tester);
    }

    testWidgets('新请求仍挂起时旧请求失败不能关闭 loading 或显示旧错误', (tester) async {
      await pumpPage(tester, sources.first);
      await switchToBeta(tester);

      expect(beta.requests, hasLength(1));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      alpha.fail(0, StateError('old-failure'));
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('old-failure'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      beta.complete(0, ok(<BaseComic>[_FakeComic('b1', title: 'beta-item')]));
      await tester.pump();
      expect(find.text('beta-item'), findsOneWidget);
    });

    testWidgets('新请求先完成后旧请求成功也不能覆盖结果', (tester) async {
      await pumpPage(tester, sources.first);
      await switchToBeta(tester);

      beta.complete(0, ok(<BaseComic>[_FakeComic('b1', title: 'beta-item')]));
      await tester.pump();
      expect(find.text('beta-item'), findsOneWidget);

      alpha.complete(0, ok(<BaseComic>[_FakeComic('a1', title: 'alpha-item')]));
      await tester.pump();
      await tester.pump();

      expect(find.text('beta-item'), findsOneWidget);
      expect(find.text('alpha-item'), findsNothing);
    });

    testWidgets('旧请求异步异常不产生未处理错误也不影响新查询', (tester) async {
      await pumpPage(tester, sources.first);
      await switchToBeta(tester);

      alpha.fail(0, StateError('old-async-boom'));
      beta.complete(0, ok(<BaseComic>[_FakeComic('b1', title: 'beta-item')]));
      await tester.pump();
      await tester.pump();

      expect(find.text('beta-item'), findsOneWidget);
      expect(find.textContaining('old-async-boom'), findsNothing);
    });

    testWidgets('旧请求 Res.error 不显示为新错误', (tester) async {
      await pumpPage(tester, sources.first);
      await switchToBeta(tester);

      alpha.complete(0, const Res<List<BaseComic>>.error('old-res-error'));
      await tester.pump();
      expect(find.text('old-res-error'), findsNothing);

      beta.complete(0, ok(<BaseComic>[_FakeComic('b1', title: 'beta-item')]));
      await tester.pump();
      expect(find.text('beta-item'), findsOneWidget);
    });
  });

  testWidgets('A10 A→B→A 后只有最后一次查询的响应被接受', (tester) async {
    final alpha = _Handle('alpha');
    final beta = _Handle('beta');
    final sources = <ComicSource>[
      _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: alpha,
        options: _twoOptions,
      ),
      _buildSource(
        key: 'beta',
        name: 'Beta',
        handle: beta,
        defaultOption: 'b1',
        options: _betaOptions,
      ),
    ];
    useSources(sources);

    await pumpPage(tester, sources.first);
    // A(1) → B(1) → A(2)
    await openSourceDialog(tester);
    await tester.tap(find.text('Beta'));
    await settleDialog(tester);
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await settleDialog(tester);

    await openSourceDialog(tester);
    await tester.tap(find.text('Alpha'));
    await settleDialog(tester);
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await settleDialog(tester);

    expect(alpha.requests, hasLength(2));
    expect(beta.requests, hasLength(1));

    // 最早的 A 响应先回来:必须被丢弃
    alpha.complete(0, ok(<BaseComic>[_FakeComic('a-old', title: 'old')]));
    await tester.pump();
    expect(find.text('old'), findsNothing);

    // 最新的 A 响应胜出
    alpha.complete(1, ok(<BaseComic>[_FakeComic('a-new', title: 'new')]));
    await tester.pump();
    expect(find.text('new'), findsOneWidget);
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A11 分页与滚动复位
  // ───────────────────────────────────────────────────────────────────────────

  testWidgets('A11 翻页后切源会清空旧条目、回到第一页并从顶部开始', (tester) async {
    final alpha = _Handle('alpha');
    final beta = _Handle('beta');
    final sources = <ComicSource>[
      _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: alpha,
        options: _twoOptions,
      ),
      _buildSource(
        key: 'beta',
        name: 'Beta',
        handle: beta,
        defaultOption: 'b1',
        options: _betaOptions,
      ),
    ];
    useSources(sources);

    await pumpPage(tester, sources.first, size: const Size(400, 800));
    alpha.complete(
      0,
      ok(
        List<BaseComic>.generate(12, (i) => _FakeComic('a$i')),
        subData: 5,
      ),
    );
    await tester.pump();

    // 触发加载更多 → 第二页
    await tester.drag(find.byType(ListView), const Offset(0, -3000));
    await tester.pump();
    expect(alpha.requests, hasLength(2));
    expect(alpha.requests.last.page, 2);
    alpha.complete(1, ok(<BaseComic>[_FakeComic('a12')], subData: 5));
    await tester.pump();
    await tester.pump();

    // 切源
    await openSourceDialog(tester);
    await tester.tap(find.text('Beta'));
    await settleDialog(tester);
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await settleDialog(tester);

    expect(find.text('comic-a0'), findsNothing);
    expect(beta.requests.single.page, 1);
    beta.complete(0, ok(<BaseComic>[_FakeComic('b0')], subData: 9));
    await tester.pump();

    final scrollable = tester.widget<ListView>(find.byType(ListView));
    expect(scrollable.controller?.position.pixels, 0);
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A12 失败路径与重试
  // ───────────────────────────────────────────────────────────────────────────

  group('A12 失败与重试', () {
    testWidgets('Res.error 结束 loading、显示错误,重试从第一页重搜', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source);
      handle.complete(0, const Res<List<BaseComic>>.error('boom'));
      await tester.pump();

      expect(find.text('boom'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(handle.requests, hasLength(2));
      expect(handle.requests.last.page, 1);

      handle.complete(1, ok(<BaseComic>[_FakeComic('1')], subData: 1));
      await tester.pump();
      expect(find.text('boom'), findsNothing);
    });

    testWidgets('同步 throw 进入同一错误路径且不产生二次异常', (tester) async {
      final handle = _Handle('alpha');
      handle.responder =
          (keyword, page, option) => throw StateError('sync-boom');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source);
      await tester.pump();

      expect(find.textContaining('sync-boom'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('Future error 进入同一错误路径', (tester) async {
      final handle = _Handle('alpha');
      handle.responder = (keyword, page, option) =>
          Future<Res<List<BaseComic>>>.error(StateError('async-boom'));
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source);
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('async-boom'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });

    testWidgets('加载更多失败保留既有条目与页码,再次触底不再自动重发,显式重试才重发', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);

      await pumpPage(tester, source, size: const Size(400, 800));
      handle.complete(
        0,
        ok(
          List<BaseComic>.generate(12, (i) => _FakeComic('a$i')),
          subData: 6,
        ),
      );
      await tester.pump();

      await tester.drag(find.byType(ListView), const Offset(0, -3000));
      await tester.pump();
      expect(handle.requests.last.page, 2);

      handle.complete(1, const Res<List<BaseComic>>.error('page2-failed'));
      await tester.pump();

      expect(find.text('page2-failed'), findsOneWidget);
      // 既有条目仍在列表里(滚动位置可能让首项离屏,故按列表项计数断言)
      expect(find.byType(OnlineComicListItem), findsWidgets);

      // 失败态下再次触底:不得自动重发(033 的行为变更)。
      final beforeRetry = handle.requests.length;
      await tester.drag(find.byType(ListView), const Offset(0, -3000));
      await tester.pump();
      expect(handle.requests.length, beforeRetry, reason: '续页失败后滚动触底不得自动重发同一页');
      expect(handle.requests.last.page, 2);

      // 显式重试才重发:错误条「重试」走 `_search(loadMore: true, targetPage: _failedPage)`。
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(handle.requests, hasLength(beforeRetry + 1));
      expect(handle.requests.last.page, 2);
    });

    // 028:首屏失败不得再被「继续加载」带进“重试永远打第 2 页”的死路。
    testWidgets('首屏失败无继续加载按钮,重试回第 1 页', (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async => page == 1
            ? const Res<List<BaseComic>>.error('boom')
            : ok(<BaseComic>[_FakeComic('2')], subData: 2);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source);
      await tester.pumpAndSettle();

      expect(find.text('boom'), findsOneWidget);
      expect(find.text('继续加载'), findsNothing);
      expect(handle.requests.map((r) => r.page), [1], reason: '错误态下自动续页必须退出');

      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();

      expect(handle.requests.map((r) => r.page), [1, 1],
          reason: '首屏从未成功,重试只能新建第 1 页请求,不得跳到第 2 页');
      expect(find.text('boom'), findsOneWidget,
          reason: '本用例第 1 页恒失败,重试后仍应停在错误条');
    });

    testWidgets('持续空页时自动续页最多 3 次后停止并提示', (tester) async {
      final requests = <int>[];
      final source = ComicSource.named(
          key: 'fixture',
          name: 'Fixture',
          requiresLogin: false,
          searchPageData: SearchPageData(
              stopsOnEmptyPage: false,
              loadPage: (k, p, o) async {
                requests.add(p);
                return const Res<List<BaseComic>>(<BaseComic>[]);
              }));
      useSources([source]);

      await pumpPage(tester, source);
      await tester.pumpAndSettle();

      expect(requests, [1, 2, 3, 4], reason: '首屏 1 次 + 自动续页上限 3 次,之后不得再发');
      expect(find.text('已自动续页多次仍无可用结果，请调整筛选或重新搜索'), findsOneWidget);
    });

    testWidgets('短列表自动续页直到可滚动', (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async =>
            ok(List.generate(2, (i) => _FakeComic('$page-$i')), subData: 3);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source, size: const Size(400, 800));
      await tester.pumpAndSettle();

      // 每页 2 条、末页 3:4 条仍不足一屏,自动续到第 3 页(6 条)才可滚动。
      expect(handle.requests.map((r) => r.page), [1, 2, 3]);
      expect(find.text('comic-2-0'), findsOneWidget);
      expect(find.text('comic-2-1'), findsOneWidget);
      expect(find.text('comic-3-0'), findsOneWidget);
      expect(find.text('继续加载'), findsNothing);
    });

    testWidgets('短列表到末页即停', (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async =>
            ok(List.generate(2, (i) => _FakeComic('$page-$i')), subData: 2);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source, size: const Size(400, 800));
      await tester.pumpAndSettle();

      expect(handle.requests.map((r) => r.page), [1, 2],
          reason: '_segmentEnd == _maxPage 后自动续页停止');
      expect(find.text('comic-2-1'), findsOneWidget);
    });

    // 028:锁住 `_allowedItems.isEmpty` 分支。隐藏屏蔽作品关闭时列表渲染占位卡、
    // 可滚动,但 `_handleScroll` 在 `_allowedItems.isEmpty` 处早退 —— 只靠滚动
    // 永远到不了第 2 页,必须由自动续页接管。
    testWidgets('全屏蔽但未隐藏时也自动续页', (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async => ok(
            List.generate(
                2, (i) => _FakeComic('$page-$i', title: 'blocked $page-$i')),
            subData: 2);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);
      appdata.settings[83] = '0';
      appdata.blockingKeyword.add('blocked');
      addTearDown(appdata.blockingKeyword.clear);

      await pumpPage(tester, source, size: const Size(400, 800));
      await tester.pumpAndSettle();

      expect(handle.requests.map((r) => r.page), [1, 2],
          reason: '第 1 页全屏蔽且隐藏关闭时,`_allowedItems.isEmpty` 触发自动续页');
      expect(find.byType(BlockedComicPlaceholder), findsWidgets);
      expect(find.text('blocked 2-0'), findsNothing,
          reason: '第 2 页条目同样被屏蔽,渲染为占位卡而不是标题');

      // 解除屏蔽后两个页的条目都应回显(证明第 2 页确实已加载)。
      appdata.blockingKeyword.clear();
      QueryCollections.changes.value++;
      await tester.pumpAndSettle();
      expect(find.text('blocked 2-0'), findsOneWidget);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A13 销毁后无副作用
  // ───────────────────────────────────────────────────────────────────────────

  testWidgets('A13 请求与弹窗未结束即销毁页面不产生异常', (tester) async {
    final handle = _Handle('alpha');
    final source = _buildSource(
      key: 'alpha',
      name: 'Alpha',
      handle: handle,
      options: _twoOptions,
    );
    useSources(<ComicSource>[source]);

    await pumpPage(tester, source);
    await openSourceDialog(tester);
    expect(find.byType(AlertDialog), findsOneWidget);

    // 销毁页面(弹窗随导航栈一起移除)
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump();

    handle.complete(0, ok(scrollablePage(1)));
    await tester.pump();
    await tester.pump();
    // 无 setState after dispose / 未处理异常即通过
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A14 源契约跟随(详情 builder / 封面 headers / 作者)
  // ───────────────────────────────────────────────────────────────────────────

  testWidgets('A14 切源后详情 builder、封面 headers 与作者文本都跟随新源', (tester) async {
    final alpha = _Handle('alpha');
    final eh = _Handle('ehentai');
    final sources = <ComicSource>[
      _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: alpha,
        options: _twoOptions,
        detailLabel: 'alpha-detail',
      ),
      _buildSource(
        key: 'ehentai',
        name: 'E-Hentai',
        handle: eh,
        defaultOption: 'e1',
        options: const <SearchOption>[
          SearchOption(label: 'E1', value: 'e1'),
          SearchOption(label: 'E2', value: 'e2'),
        ],
        detailLabel: 'eh-detail',
        headersBuilder: (comic) => const <String, String>{
          'User-Agent': 'test-agent',
        },
      ),
    ];
    useSources(sources);

    await pumpPage(tester, sources.first, size: const Size(400, 900));
    alpha.complete(
      0,
      ok(<BaseComic>[_FakeComic('a1', title: 'alpha-item')]),
    );
    await tester.pump();
    expect(alpha.headerBuilds, 0);

    // 切到带 headers 的源
    await openSourceDialog(tester);
    await tester.tap(find.text('E-Hentai'));
    await settleDialog(tester);
    await tester.tap(find.widgetWithText(FilledButton, '确认'));
    await settleDialog(tester);

    eh.complete(0, ok(<BaseComic>[_FakeComic('e1', title: 'eh-item')]));
    await tester.pump();
    await tester.pump();

    expect(find.text('eh-item'), findsOneWidget);
    expect(eh.headerBuilds, greaterThan(0));

    // 详情 builder 跟随新源
    await tester.tap(find.text('eh-item'));
    await settleDialog(tester);
    expect(find.text('eh-detail-e1'), findsOneWidget);
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A16 声明合同
  // ───────────────────────────────────────────────────────────────────────────

  group('A16 四源选项声明', () {
    test('JM 恰好七项且顺序、取值与原项目一致', () {
      final jm = builtInSource('jm');
      final data = jm.searchPageData!;
      expect(data.defaultOption, 'mr');
      expect(
        data.searchOptions.map((e) => e.value).toList(),
        <String>['mr', 'mv', 'mv_m', 'mv_w', 'mv_t', 'mp', 'tf'],
      );
      expect(
        data.searchOptions.map((e) => e.label).toList(),
        <String>['最新', '总排行', '月排行', '周排行', '日排行', '最多图片', '最多喜欢'],
      );
    });

    test('每个内置源的默认值都属于自己的选项集', () {
      for (final source in ComicSource.builtIn) {
        final data = source.searchPageData;
        expect(data, isNotNull, reason: '${source.key} 缺少搜索声明');
        final values = data!.searchOptions.map((e) => e.value).toList();
        if (values.isEmpty) {
          // 无排序选项的源（第十八轮的 Komiic：其搜索 GraphQL 不接受排序参数）
          // 必须把默认值留空。这里断言"不留悬空默认值"——
          // 若给它配一个不在选项集里的值，UI 会隐藏排序行，但请求里仍带着
          // 一个用户看不见、也无法更改的隐式参数。
          expect(
            data.defaultOption,
            isEmpty,
            reason: '${source.key} 没有任何选项，默认值必须为空',
          );
          continue;
        }
        expect(
          values,
          contains(data.defaultOption),
          reason: '${source.key} 的默认值不在选项集内',
        );
      }
    });

    test('入口页与结果页读取同一份声明', () {
      final jm = builtInSource('jm');
      expect(
        identical(builtInSource('jm').searchPageData, jm.searchPageData),
        isTrue,
      );
      final values =
          jm.searchPageData!.searchOptions.map((e) => e.value).toList();
      expect(values.length, 7);
      expect(values.toSet().length, 7);
    });

    test('结果页规范化使用声明值', () {
      final jm = builtInSource('jm');
      expect(resolveSearchOptionForSource(jm, ''), 'mr');
      expect(resolveSearchOptionForSource(jm, 'mp'), 'mp');
      final eh = builtInSource('ehentai');
      expect(resolveSearchOptionForSource(eh, ''), '');
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A17 弹窗期间的登录失效与连击
  // ───────────────────────────────────────────────────────────────────────────

  group('A17 失效与连击', () {
    testWidgets('弹窗打开后候选源登录失效则拒绝提交', (tester) async {
      final alpha = _Handle('alpha');
      final beta = _Handle('beta');
      final betaSource = _buildSource(
        key: 'beta',
        name: 'Beta',
        handle: beta,
        defaultOption: 'b1',
        options: _betaOptions,
      );
      final sources = <ComicSource>[
        _buildSource(
          key: 'alpha',
          name: 'Alpha',
          handle: alpha,
          options: _twoOptions,
        ),
        betaSource,
      ];
      useSources(sources);

      await pumpPage(tester, sources.first, size: const Size(400, 900));
      alpha.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      await openSourceDialog(tester);
      // 弹窗已打开:期间登录态失效
      betaSource.data.remove('token');
      await tester.pump();

      await tester.tap(find.text('Beta'));
      await settleDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await settleDialog(tester);

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('该源未登录'), findsOneWidget);
      expect(beta.requests, isEmpty);
      expect(alpha.requests, hasLength(1));
    });

    testWidgets('连击入口不会叠开多个对话框,也不会重复发起请求', (tester) async {
      final alpha = _Handle('alpha');
      final beta = _Handle('beta');
      final sources = <ComicSource>[
        _buildSource(
          key: 'alpha',
          name: 'Alpha',
          handle: alpha,
          options: _twoOptions,
        ),
        _buildSource(
          key: 'beta',
          name: 'Beta',
          handle: beta,
          defaultOption: 'b1',
          options: _betaOptions,
        ),
      ];
      useSources(sources);

      await pumpPage(tester, sources.first, size: const Size(400, 900));
      alpha.complete(0, ok(scrollablePage(1)));
      await tester.pump();

      // 同一帧内连点两次入口
      await tester.tap(find.byTooltip('切换源'), warnIfMissed: false);
      await tester.tap(find.byTooltip('切换源'), warnIfMissed: false);
      await settleDialog(tester);
      expect(find.byType(AlertDialog), findsOneWidget);

      // 连点两次确认也只发一次请求
      await tester.tap(find.text('Beta'));
      await settleDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '确认'),
          warnIfMissed: false);
      await tester.tap(find.widgetWithText(FilledButton, '确认'),
          warnIfMissed: false);
      await settleDialog(tester);

      expect(beta.requests, hasLength(1));
      expect(alpha.requests, hasLength(1));
    });
  });
  group('Round 19 search sessions and preparation', () {
    test(
        'real EH declaration encodes composite filters and isolates two cursors',
        () async {
      final requests = <Uri>[];
      ehSearchRequestForTesting = (address) async {
        final uri = Uri.parse(address);
        requests.add(uri);
        final word = uri.queryParameters['f_search'] ?? '';
        final isNext = uri.queryParameters.containsKey('next');
        final gid = isNext ? '2' : '1';
        final html =
            '<table class="itg gltc"><tr class="gtr0"><td><div class="cn">Manga</div></td><td><div id="posted_1">2020-01-01 00:00</div></td><td><a href="/g/$gid/abcd/"><div class="glink">sample</div></a></td><td>sample uploader</td></tr></table>'
            '${isNext ? '' : '<a id="dnext" href="/?f_search=${Uri.encodeComponent(word)}&amp;next=2">next</a>'}';
        final parsed = parseEhGalleryList(html, responseUri: address);
        return Res(Galleries()
          ..galleries = parsed.galleries
          ..next = parsed.next);
      };
      addTearDown(() => ehSearchRequestForTesting = null);
      final data = ehentai.searchPageData!;
      final a = data.openSession(const SearchQuery(
          sourceKey: 'ehentai',
          inputKeyword: 'sample & + 中文',
          ehFilters: EhSearchFilters(
              categoryMask: 6,
              startPages: 0,
              endPages: 30,
              minStars: 0,
              expunged: true)));
      final b = data.openSession(
          const SearchQuery(sourceKey: 'ehentai', inputKeyword: 'other'));
      expect((await a(1)).error, isFalse);
      expect((await b(1)).error, isFalse);
      expect((await a(2)).error, isFalse);
      expect(requests.last.queryParameters['f_search'], 'sample & + 中文');
      expect(requests.first.queryParameters['f_cats'], '1017');
      expect(requests.first.queryParameters['f_spf'], '0');
      expect(requests.first.queryParameters['f_srdd'], '0');
      expect(requests.first.queryParameters['f_sh'], 'on');
      // 037：默认关闭——首屏与续页都不含三参数。站点给出的 next 链接本就不带，
      // 续页请求必须与它逐字一致。
      for (final param in ['f_sft', 'f_sfu', 'f_sfl']) {
        expect(requests.first.queryParameters.containsKey(param), isFalse);
        expect(requests.last.queryParameters.containsKey(param), isFalse);
      }
      // 续页 URL 与站点给出的 next 逐字一致（只有 f_search + next）。
      expect(requests.last.queryParameters,
          {'f_search': 'sample & + 中文', 'next': '2'});
      // 收藏等其它链路默认不旁路（收藏 loader 未显式开启）。
      expect(ehGalleryLoaderBypassesSiteFiltersByDefaultForTesting(), isFalse);
      expect(appdata.searchHistory, isEmpty);
      final count = requests.length;
      await a(1);
      expect(requests.length, count);
      await a(1, refresh: true);
      expect(requests.length, count + 1);
    });
    test('EH bypass opt-in appends the three params to first and next pages',
        () async {
      final requests = <Uri>[];
      ehSearchRequestForTesting = (address) async {
        final uri = Uri.parse(address);
        requests.add(uri);
        final word = uri.queryParameters['f_search'] ?? '';
        final isNext = uri.queryParameters.containsKey('next');
        final gid = isNext ? '2' : '1';
        final html =
            '<table class="itg gltc"><tr class="gtr0"><td><div class="cn">Manga</div></td><td><div id="posted_1">2020-01-01 00:00</div></td><td><a href="/g/$gid/abcd/"><div class="glink">sample</div></a></td><td>sample uploader</td></tr></table>'
            '${isNext ? '' : '<a id="dnext" href="/?f_search=${Uri.encodeComponent(word)}&amp;next=2">next</a>'}';
        final parsed = parseEhGalleryList(html, responseUri: address);
        return Res(Galleries()
          ..galleries = parsed.galleries
          ..next = parsed.next);
      };
      addTearDown(() => ehSearchRequestForTesting = null);
      // 037：开关打开 = 持久化键为 '1'，查询草稿由它播种。
      ehentai.data[ehSiteFilterBypassDataKey] = '1';
      addTearDown(() => ehentai.data.remove(ehSiteFilterBypassDataKey));
      final data = ehentai.searchPageData!;
      final session = data.openSession(SearchQuery(
          sourceKey: 'ehentai',
          inputKeyword: 'sample',
          bypassSiteFilters: readEhSiteFilterBypass(source: ehentai)));
      expect((await session(1)).error, isFalse);
      expect((await session(2)).error, isFalse);
      expect(requests, hasLength(2));
      // 首屏带三参数；站点 next 链接故意不含，续页由 loader 幂等补齐，
      // 且 next 原值不被改写。
      for (final param in ['f_sft', 'f_sfu', 'f_sfl']) {
        expect(requests.first.queryParameters[param], 'on');
        expect(requests.last.queryParameters[param], 'on');
      }
      expect(requests.last.queryParameters['next'], '2');
    });
    testWidgets(
        'pagination cached previous page and ordinary detail pop issue zero requests',
        (tester) async {
      final handle = _Handle('alpha')
        ..responder =
            (_, page, __) async => ok([_FakeComic('$page')], subData: 3);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);
      appdata.settings[25] = '1';
      await pumpPage(tester, source);
      await tester.pumpAndSettle();
      expect(find.text('comic-1'), findsOneWidget);
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      expect(find.text('comic-2'), findsOneWidget);
      expect(handle.requests.length, 2);
      await tester.tap(find.byTooltip('上一页'));
      await tester.pumpAndSettle();
      expect(find.text('comic-1'), findsOneWidget);
      expect(handle.requests.length, 2);
      await tester.tap(find.text('comic-1'));
      await tester.pumpAndSettle();
      expect(find.text('detail-1'), findsOneWidget);
      Navigator.of(tester.element(find.text('detail-1'))).pop();
      await tester.pumpAndSettle();
      expect(find.text('comic-1'), findsOneWidget);
      expect(handle.requests.length, 2);
    });
    testWidgets('fully hidden page retains real next and auto-continues',
        (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async => ok([
              _FakeComic('$page',
                  title: page == 1 ? 'blocked sample' : 'visible sample')
            ], subData: 2);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);
      appdata.settings[83] = '1';
      appdata.blockingKeyword.add('blocked');
      await pumpPage(tester, source);
      // 首帧可见结果为空 → 自动续页接管,不再有「继续加载」按钮(028)。
      await tester.pumpAndSettle();
      expect(find.text('继续加载'), findsNothing);
      expect(find.text('visible sample'), findsOneWidget);
      expect(handle.requests.map((r) => r.page), [1, 2]);
      appdata.blockingKeyword.clear();
      QueryCollections.changes.value++;
      await tester.pumpAndSettle();
      expect(find.text('blocked sample'), findsOneWidget);
      expect(handle.requests.length, 2);
    });
    testWidgets(
        'preparation uses native FAB, source drafts and confirmed history deletion',
        (tester) async {
      final handle = _Handle('alpha');
      final alpha = _buildSource(
          key: 'alpha', name: 'Alpha', handle: handle, options: _twoOptions);
      final beta = _buildSource(
          key: 'beta',
          name: 'Beta',
          handle: _Handle('beta'),
          options: _betaOptions,
          defaultOption: 'b1');
      useSources([alpha, beta]);
      appdata.searchHistory.addAll(List.generate(10, (i) => 'sample $i'));
      tester.view.physicalSize = const Size(800, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: OnlineSearchPage()));
      await tester.pumpAndSettle();
      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(find.text('在线搜索'), findsNothing);
      expect(find.text('查看更多'), findsOneWidget);
      await tester.tap(find.text('A2'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Beta'));
      await tester.pump(const Duration(milliseconds: 80));
      expect(find.byType(AnimatedSize), findsWidgets);
      await tester.pump(const Duration(milliseconds: 220));
      await tester.tap(find.text('Alpha'));
      await tester.pumpAndSettle();
      expect(
          tester
              .widget<OptionChip>(find.widgetWithText(OptionChip, 'A2'))
              .selected,
          isTrue);
      await tester.longPress(find.text('sample 9'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除此条历史'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(appdata.searchHistory, contains('sample 9'));
      await tester.longPress(find.text('sample 9'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除此条历史'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pumpAndSettle();
      expect(appdata.searchHistory, isNot(contains('sample 9')));
      final persisted =
          (await SharedPreferences.getInstance()).getStringList('search')!;
      expect(persisted, appdata.searchHistory);
    });
    testWidgets(
        'history serial writes retain newest 40 and never write favoriteTags',
        (tester) async {
      final logic = OnlineSearchLogic();
      appdata.favoriteTags = {'alpha:raw:query'};
      await tester.runAsync(() => Future.wait(
          List.generate(45, (i) => logic.addSearchHistory('sample $i'))));
      expect(appdata.searchHistory.length, 40);
      expect(appdata.searchHistory.first, 'sample 5');
      await tester.runAsync(() async {
        await logic.removeSearchHistory('sample 10');
        await logic.clearSearchHistory();
      });
      expect(appdata.favoriteTags, {'alpha:raw:query'});
    });
  });
  testWidgets(
      'Round 19 pagination LRU evicts old raw page but protects current detail return',
      (tester) async {
    final handle = _Handle('alpha')
      ..responder =
          (_, page, __) async => ok([_FakeComic('$page')], subData: 12);
    final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
    useSources([source]);
    appdata.settings[25] = '1';
    await pumpPage(tester, source);
    await tester.pumpAndSettle();
    for (var page = 2; page <= 10; page++) {
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
    }
    expect(handle.requests.length, 10);
    await tester.tap(find.text('comic-10'));
    await tester.pumpAndSettle();
    Navigator.of(tester.element(find.text('detail-10'))).pop();
    await tester.pumpAndSettle();
    expect(handle.requests.length, 10);
    expect(find.text('comic-10'), findsOneWidget);
    for (var page = 9; page >= 3; page--) {
      await tester.tap(find.byTooltip('上一页'));
      await tester.pumpAndSettle();
    }
    expect(handle.requests.length, 10);
    await tester.tap(find.byTooltip('上一页'));
    await tester.pumpAndSettle();
    expect(handle.requests.last.page, 2);
    expect(handle.requests.length, 11);
  });
  testWidgets(
      'Round 19 account token invalidation discards late response and shows unavailable',
      (tester) async {
    final handle = _Handle('alpha');
    final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
    useSources([source]);
    await pumpPage(tester, source);
    source.data.remove('token');
    handle.complete(0, ok([_FakeComic('late')]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('comic-late'), findsNothing);
    // 40 计划 §6.5.2：来源身份加入 isListed 后，统一文案扩展为
    // 「该源已隐藏、停用或登录状态已改变」。
    expect(find.text('该源已隐藏、停用或登录状态已改变'), findsOneWidget);
  });
  testWidgets(
      'Round 19 mode switch keeps visible work and does not fetch cached pages',
      (tester) async {
    final handle = _Handle('alpha')
      ..responder = (_, page, __) async =>
          ok(List.generate(8, (i) => _FakeComic('$page-$i')), subData: 3);
    final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
    useSources([source]);
    await pumpPage(tester, source);
    await tester.pumpAndSettle();
    // 8 条 × 164dp 首屏即可滚动,自动续页不会触发(028);改为显式滚到底
    // 走 `_handleScroll` 的常规续页,拿到第 2 页。
    final list = tester.widget<ListView>(find.byType(ListView));
    list.controller!.jumpTo(list.controller!.position.maxScrollExtent);
    await tester.pumpAndSettle();
    // 每次续页后内容变长,再滚一次到底才会继续推进到第 3 页
    // (原先靠反复点「继续加载」拿到 3 页)。
    list.controller!.jumpTo(list.controller!.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(handle.requests.map((r) => r.page), [1, 2, 3]);
    list.controller!.jumpTo(8 * 164 + 20);
    await tester.pump();
    final requests = handle.requests.length;
    // 页内切换按钮已撤除(024):走设置页的真实通路 —— 写 settings[25] 再
    // 发显示设置通知(设置页 `SelectSetting(settingsIndex: 25)` 的 onChanged)。
    // 断言本体不变:切模式不得重取已缓存页。
    appdata.settings[25] = '1';
    App.notifyDisplaySettingsChanged();
    await tester.pumpAndSettle();
    expect(appdata.settings[25], '1');
    // 分页分支取 `_rawPages[_page]`,而 `_page` 停在切模式前的最后一页(3)。
    // 024 起页内切换按钮已删,设置页通路(`_displayChanged`)只做
    // `_captureAnchor` + `_rebuildItems` + `_restoreAnchor`,**不做**原
    // `_toggleMode` 里"按可见作品反查所属 raw 页"的重算 —— 该能力差是计划
    // 明确记录并留给后续计划的。这里锁住的是它**没有**变的部分:展示的仍是
    // 切换前就已加载的缓存 raw 页,且一次请求都没发。
    // 033 起 `_displayChanged` 以「当前偏移」作锚点兜底(不再回顶):切到分页后
    // 列表从 24 条缩到 8 条,兜底偏移被 clamp 到新上限,视口停在条目 3-1..3-5
    // 一线,3-0 离屏。这里先拉回顶部再断言,锁的仍是「缓存页仍在、未重取」。
    tester.widget<ListView>(find.byType(ListView)).controller!.jumpTo(0);
    await tester.pump();
    expect(find.text('comic-3-0'), findsOneWidget);
    expect(handle.requests.length, requests);
    appdata.settings[25] = '0';
    App.notifyDisplaySettingsChanged();
    await tester.pumpAndSettle();
    expect(appdata.settings[25], '0');
    // 切回连续:raw 页缓存未被清,分段按 rawPages 重新拼回 1..3。
    // 先把列表拉回顶部,再断言第 2 页的条目仍在渲染 —— ListView.builder 是
    // 懒构建的,不拉回顶部就只能看见锚点附近那几个。
    tester.widget<ListView>(find.byType(ListView)).controller!.jumpTo(0);
    await tester.pump();
    expect(find.text('comic-1-0'), findsOneWidget);
    // 分段仍是 1..3:列表项数 = 3 页 × 8 条(没有因为切模式丢 raw 页)。
    final delegate = tester
        .widget<ListView>(find.byType(ListView))
        .childrenDelegate as SliverChildBuilderDelegate;
    expect(delegate.childCount, 24);
    // 第 2 页的条目仍在同一分段里(滚到它所在位置即可见)。
    tester
        .widget<ListView>(find.byType(ListView))
        .controller!
        .jumpTo(8 * 164.0);
    await tester.pump();
    expect(find.text('comic-2-0'), findsOneWidget);
    expect(find.text('当前连续内容从第 2 页开始'), findsNothing,
        reason: 'segment must still start at page 1: no raw page was dropped');
    expect(handle.requests.length, requests);
  });

  testWidgets(
      'Round 19 EH metadata at small width and large text preserves raw tags',
      (tester) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final source = ComicSource.named(key: 'ehentai', name: 'EH');
    final brief = EhGalleryBrief(
        'sample title',
        'Manga',
        '2020-01-01',
        'sample uploader',
        'https://fixture.invalid/cover.png',
        .5,
        'https://e-hentai.org/g/1/abcd/', [
      'artist:sample artist',
      'language:english',
      'language:japanese',
      'female:full color'
    ]);
    final raw = List<String>.from(brief.tags);
    final oldMode = appdata.settings[44];
    appdata.settings[44] = '0';
    addTearDown(() => appdata.settings[44] = oldMode);
    setTagTranslationsForTesting({
      'female': {'full color': '全彩'}
    });
    await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (context) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(2)),
                child: Localizations.override(
                    context: context,
                    locale: const Locale('zh'),
                    child: Scaffold(
                        body: OnlineComicListItem(
                            source: source, comic: brief)))))));
    await tester.pumpAndSettle();
    expect(find.textContaining('上传者: sample uploader'), findsOneWidget);
    expect(find.textContaining('作者: sample artist'), findsOneWidget);
    expect(find.textContaining('评分 0.5 / 5'), findsOneWidget);
    expect(find.textContaining('语言 english, japanese'), findsOneWidget);
    expect(brief.tags, raw);
    expect(tester.takeException(), isNull);
  });
  test('Round 19 EH cursor index expires old pages without sequential refetch',
      () async {
    final requests = <int>[];
    ehSearchRequestForTesting = (address) async {
      final uri = Uri.parse(address);
      final page = int.tryParse(uri.queryParameters['next'] ?? '') ?? 1;
      requests.add(page);
      return Res(Galleries()
        ..galleries = [
          EhGalleryBrief('sample $page', 'Manga', '', '', '', 0,
              'https://e-hentai.org/g/$page/abcd/', [])
        ]
        ..next = 'https://e-hentai.org/?next=${page + 1}');
    };
    addTearDown(() => ehSearchRequestForTesting = null);
    final session = ehentai.searchPageData!.openSession(
        const SearchQuery(sourceKey: 'ehentai', inputKeyword: 'sample'));
    for (var p = 1; p <= 70; p++) {
      expect((await session(p)).error, isFalse);
    }
    final before = requests.length;
    expect((await session(70)).error, isFalse);
    expect(requests.length, before);
    expect((await session(2)).error, isTrue);
    expect(requests.length, before);
    expect((await session(65)).error, isFalse);
    expect(requests.length, before);
  });
  test(
      'Round 19 named namespaces preserve legacy translated blockers and pending gate excludes other sources',
      () {
    final eh = EhGalleryBrief('sample', 'Manga', '', '', '', 0,
        'https://e-hentai.org/g/1/abcd/', ['female:full color']);
    setTagTranslationsForTesting({
      'female': {'full color': '女译'},
      'male': {'full color': '男译'}
    });
    expect(findBlockingKeyword(eh, keywords: ['女译']), '女译');
    expect(findBlockingKeyword(eh, keywords: ['男译']), isNull);
    resetTagTranslationsForTesting();
    appdata.blockingKeyword.add('女译');
    expect(needsBlockingTranslation(eh), isTrue);
    expect(buildExploreBlockingResolver()!(eh), blockingTranslationPending);
    expect(
        needsBlockingTranslation(_FakeComic('generic', tags: ['full color'])),
        isFalse);
  });
  testWidgets(
      'Round 19 failed blocking translation stays image-free and retries local asset only',
      (tester) async {
    resetTagTranslationsForTesting();
    appdata.blockingKeyword.add('女译');
    var assetReads = 0;
    var assetRecovered = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler('flutter/assets', (message) async {
      final path = utf8.decode(message!.buffer.asUint8List());
      if (path != 'assets/tags.json') return null;
      assetReads++;
      if (!assetRecovered) {
        throw PlatformException(code: 'fixture-asset-failed');
      }
      return ByteData.sublistView(Uint8List.fromList(utf8.encode(jsonEncode({
        'female': {'full color': '女译'}
      }))));
    });
    addTearDown(() => messenger.setMockMessageHandler('flutter/assets', null));
    final brief = EhGalleryBrief('sample', 'Manga', '', '', '', 0,
        'https://e-hentai.org/g/1/abcd/', ['female:full color']);
    final handle = _Handle('alpha')
      ..responder = (_, __, ___) async => ok([brief], subData: 1);
    final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
    useSources([source]);
    await pumpPage(tester, source);
    await tester.pumpAndSettle();
    expect(tagTranslationLoadState, TagTranslationLoadState.failed);
    expect(find.byType(TagBlockingPendingPlaceholder), findsOneWidget);
    expect(find.text('标签屏蔽规则加载失败'), findsOneWidget);
    expect(find.text('sample'), findsNothing);
    expect(find.byType(Image), findsNothing);
    expect(handle.requests, hasLength(1));
    final failedReads = assetReads;
    await tester.pump(const Duration(seconds: 1));
    expect(assetReads, failedReads,
        reason: 'failure must wait for explicit retry');
    assetRecovered = true;
    await tester.tap(find.text('重试规则'));
    await tester.pumpAndSettle();
    expect(tagTranslationLoadState, TagTranslationLoadState.ready);
    expect(assetReads, failedReads + 1);
    expect(handle.requests, hasLength(1));
    expect(find.byType(BlockedComicPlaceholder), findsOneWidget);
    expect(find.text('sample'), findsNothing);
    expect(find.byType(Image), findsNothing);
    expect(brief.tags, ['female:full color']);
    expect(tester.takeException(), isNull);
  });
  test(
      'Round 19 actual JM session freezes first total despite short-tail estimate',
      () async {
    jmSearchRequestForTesting = (keyword, option, page) async {
      expect(keyword, 'sample');
      expect(option, 'mv_m');
      return Res(
          List.generate(
              page == 1 ? 20 : 5,
              (i) => JmComicBrief(
                  id: '$page-$i',
                  title: 'sample',
                  author: '',
                  tags: [],
                  coverUrl: '')),
          subData: page == 1 ? 2 : 5);
    };
    addTearDown(() => jmSearchRequestForTesting = null);
    final session = jm.searchPageData!.openSession(const SearchQuery(
        sourceKey: 'jm', inputKeyword: 'sample', option: 'mv_m'));
    expect((await session(1)).subData, 2);
    expect((await session(2)).subData, 2);
  });
  testWidgets('Round 19 remote empty page with real next auto-continues',
      (tester) async {
    final requests = <int>[];
    final source = ComicSource.named(
        key: 'fixture',
        name: 'Fixture',
        requiresLogin: false,
        searchPageData: SearchPageData(
            stopsOnEmptyPage: false,
            loadPage: (k, p, o) async {
              requests.add(p);
              return Res(p == 1 ? <BaseComic>[] : [_FakeComic('2')],
                  subData: p == 2 ? 2 : null);
            }));
    useSources([source]);
    await pumpPage(tester, source);
    await tester.pumpAndSettle();
    // 第 1 页远端空页 + `stopsOnEmptyPage: false` + 仍有 next:
    // 自动续页接管,第 2 页拿到 `subData: 2` 后停止(028)。
    expect(requests, [1, 2]);
    expect(find.text('继续加载'), findsNothing);
    expect(find.text('comic-2'), findsOneWidget);
  });
  testWidgets(
      'Round 19 replacing installed source abandons old transport response',
      (tester) async {
    final oldHandle = _Handle('fixture');
    final first =
        _buildSource(key: 'fixture', name: 'Fixture', handle: oldHandle);
    useSources([first]);
    await pumpPage(tester, first);
    // 028:新传输的第 1 页必须可滚动,否则自动续页会再发第 2 页请求,
    // 而该请求没有应答者会把 `pumpAndSettle` 拖到超时。这里直接由 responder 应答。
    final newHandle = _Handle('fixture')
      ..responder = (_, page, __) async => ok(scrollablePage(page));
    final replacement =
        _buildSource(key: 'fixture', name: 'Fixture v2', handle: newHandle);
    useSources([replacement]);
    ComicSource.notifyAvailabilityChanged('fixture');
    await tester.pump();
    expect(newHandle.requests, isNotEmpty);
    expect(newHandle.requests.first.page, 1);
    oldHandle.complete(0, ok([_FakeComic('old')]));
    await tester.pumpAndSettle();
    expect(find.text('comic-old'), findsNothing);
    expect(find.text('comic-1-0'), findsOneWidget);
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A18 返回重载回归（024 核心）与登录态判废
  //
  //  为什么旧用例测不出这个 bug：既有 pop 回归用的是合成源，返回路径中没有任何
  //  代码去改它的 `data`，身份天然不变 → 必然通过。这里必须**在详情浏览期间主动
  //  改变被比较的状态**，否则用例只是复述实现假设。
  // ───────────────────────────────────────────────────────────────────────────

  group('A18 返回重载与账号摘要判废', () {
    /// 用真实内置 key，才走 `searchSourceLoginDigest` 的账号摘要分支；合成
    /// key（如 `alpha`）落在 default，仍是整份 data 的哈希，测不到修复。
    _Handle handleWithPages({int pages = 3, int perPage = 2}) =>
        _Handle('picacg')
          ..responder = (_, page, __) async => ok(
              List.generate(perPage, (i) => _FakeComic('$page-$i')),
              subData: pages);

    testWidgets('甲 详情期间写非登录字段返回后不重搜、已加载页保留', (tester) async {
      final handle = handleWithPages();
      final source = _buildSource(key: 'picacg', name: 'Pica', handle: handle);
      useSources([source]);

      await pumpPage(tester, source);
      // perPage = 2,两行约 328dp,不足一屏 → 首帧后自动续第 2 页(028)。
      await tester.pumpAndSettle();
      expect(find.text('comic-1-0'), findsOneWidget);
      expect(handle.requests.map((r) => r.page), [1, 2]);
      final requests = handle.requests.length;

      await tester.tap(find.text('comic-1-0'));
      await tester.pumpAndSettle();
      expect(find.text('detail-1-0'), findsOneWidget);
      // 详情浏览期间的"顺手补写"：不是账号字段，账号摘要不该变。
      source.data['someCache'] = 'x';
      Navigator.of(tester.element(find.text('detail-1-0'))).pop();
      await tester.pumpAndSettle();

      expect(handle.requests.length, requests, reason: '非登录字段写入不得判废整个查询会话');
      expect(find.text('comic-1-0'), findsOneWidget);
      expect(find.text('comic-2-0'), findsOneWidget);
      expect(find.text('该源已停用或登录状态已改变'), findsNothing);
    });

    testWidgets('乙 详情期间写登录态字段（换账号）返回后确实重搜且回到第 1 页', (tester) async {
      final handle = handleWithPages();
      final source = _buildSource(key: 'picacg', name: 'Pica', handle: handle);
      useSources([source]);

      await pumpPage(tester, source);
      // 同甲:短列表由自动续页补到第 2 页,不再有「继续加载」(028)。
      await tester.pumpAndSettle();
      expect(handle.requests.map((r) => r.page), [1, 2]);
      final requests = handle.requests.length;

      await tester.tap(find.text('comic-1-0'));
      await tester.pumpAndSettle();
      expect(find.text('detail-1-0'), findsOneWidget);
      // 换账号：token 变了，账号摘要必须随之变化。
      source.data['token'] = 'another-account-token';
      Navigator.of(tester.element(find.text('detail-1-0'))).pop();
      await tester.pumpAndSettle();

      // 028:重搜回第 1 页后,短列表会让自动续页再补页,因此这里只锁
      // “新会话从第 1 页开始”这一段请求序列,不锁精确总数。
      expect(handle.requests.length, greaterThan(requests),
          reason: '真换账号必须判废并重搜，修复不得宽到把这条也放过');
      final afterReauth =
          handle.requests.skip(requests).map((r) => r.page).toList();
      expect(afterReauth.first, 1, reason: '重搜必须从第 1 页开始');
      expect(afterReauth, contains(1));
      expect(handle.requests.last.keyword, 'kw');
      // 旧的 raw 页在重搜时已被清空;当前列表里的 comic-2-0 只可能来自重搜后
      // 自动续页重新请求的第 2 页,与本用例锁定的“会话判废”无冲突。
      expect(find.text('comic-1-0'), findsOneWidget, reason: '重搜后第 1 页条目重新渲染');
    });

    testWidgets('丙 分页模式第 3 页进详情返回仍在第 3 页且 raw 页缓存未被清', (tester) async {
      final handle = handleWithPages(pages: 6);
      final source = _buildSource(key: 'picacg', name: 'Pica', handle: handle);
      useSources([source]);
      appdata.settings[25] = '1';

      await pumpPage(tester, source);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      expect(find.text('comic-3-0'), findsOneWidget);
      expect(handle.requests.map((r) => r.page), [1, 2, 3]);
      final requests = handle.requests.length;

      await tester.tap(find.text('comic-3-0'));
      await tester.pumpAndSettle();
      expect(find.text('detail-3-0'), findsOneWidget);
      source.data['someCache'] = 'x';
      Navigator.of(tester.element(find.text('detail-3-0'))).pop();
      await tester.pumpAndSettle();

      expect(handle.requests.length, requests, reason: '返回不得重搜');
      expect(find.text('comic-3-0'), findsOneWidget, reason: '仍在第 3 页');
      expect(find.text('3 / 6 页'), findsOneWidget);
      // raw 页缓存未被清：回第 2 页是缓存命中，不发请求。
      await tester.tap(find.byTooltip('上一页'));
      await tester.pumpAndSettle();
      expect(find.text('comic-2-0'), findsOneWidget);
      expect(handle.requests.length, requests, reason: '第 2 页缓存仍在，不得重取');
    });

    testWidgets('丁 账号摘要逐项：登录字段变化判废、非登录字段变化不判废', (tester) async {
      final base = <String, dynamic>{
        'token': 't0',
        'user': <String, dynamic>{'id': 'u0', 'name': 'n0'},
      };
      final source = ComicSource.named(
          key: 'picacg', name: 'Pica', data: Map<String, dynamic>.of(base));
      final baseline = searchSourceLoginDigest(source);

      source.data['someCache'] = 'x';
      expect(searchSourceLoginDigest(source), baseline, reason: '非账号字段不得进入身份');
      source.data['user'] = <String, dynamic>{'id': 'u0', 'name': 'renamed'};
      expect(searchSourceLoginDigest(source), baseline, reason: '昵称改写给进来不算换账号');
      source.data['user'] = <String, dynamic>{'id': 'u1', 'name': 'n0'};
      expect(searchSourceLoginDigest(source), isNot(baseline),
          reason: '换账号换了 user.id 必须判废');
      source.data['user'] = <String, dynamic>{'id': 'u1', 'name': 'n0'};
      final afterIdChange = searchSourceLoginDigest(source);
      source.data['token'] = 't1';
      expect(searchSourceLoginDigest(source), isNot(afterIdChange),
          reason: 'token 变化必须判废');
    });

    testWidgets('戊 认不出的源（声明式）保守保留整份 data 哈希口径', (tester) async {
      final source = ComicSource.named(
          key: 'custom-declared',
          name: 'Custom',
          data: <String, dynamic>{'token': 't0'});
      final baseline = searchSourceLoginDigest(source);
      source.data['anything'] = 'x';
      expect(searchSourceLoginDigest(source), isNot(baseline),
          reason: '不知道哪些字段是账号字段时宁可多判废一次，不得闭眼放宽');
    });
  });

  // ---------------------------------------------------------------------------
  //  A19 悬浮搜索按钮（024 唯一新增语义：同词重跑）
  // ---------------------------------------------------------------------------

  group('A19 悬浮搜索按钮', () {
    final submitButton =
        find.byKey(const ValueKey('online-search-result-submit'));

    /// 按 FAB 会走到 `addSearchHistory` → SharedPreferences 的真实异步写，
    /// 所以用受控 runAsync 等它落地，再回到假时钟断言（沿用文件内既有约定，
    /// 仍然**不用** pumpAndSettle）。
    Future<void> tapSubmit(WidgetTester tester) async {
      await tester.runAsync(() async {
        await tester.tap(submitButton);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    testWidgets('存在性：FAB 用专属 key 定位，内含 Icons.search', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source);
      expect(submitButton, findsOneWidget);
      expect(
        find.descendant(of: submitButton, matching: find.byIcon(Icons.search)),
        findsOneWidget,
      );
      // 宽屏下 tooltip 搜索 会命中两个（FAB + 输入框后缀），这正是必须用
      // key 定位的原因 —— 这里把这条坑显式锁住。
      expect(find.byTooltip('搜索'), findsNWidgets(2));
    });

    testWidgets('同词重跑：不碰输入框直接按 FAB 会重发第 1 页且关键词不变', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source);
      expect(handle.requests, hasLength(1));
      expect(handle.requests.single.page, 1);
      expect(handle.requests.single.keyword, 'kw');
      final before = handle.requests.length;

      await tapSubmit(tester);

      expect(handle.requests.length, before + 1,
          reason: '同词重跑是本计划新增的唯一语义，必须真的再发一次请求');
      expect(handle.requests.last.page, 1);
      expect(handle.requests.last.keyword, 'kw');
      expect(handle.requests.last.option, handle.requests.first.option);
    });

    testWidgets('改词提交：输入框草稿优先，请求关键词是草稿词', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source);
      final before = handle.requests.length;
      await tester.enterText(find.byType(TextField), 'draft-fab-kw');
      await tester.pump();

      await tapSubmit(tester);

      expect(handle.requests.length, before + 1);
      expect(handle.requests.last.keyword, 'draft-fab-kw');
      expect(handle.requests.last.page, 1);
      expect(appdata.searchHistory, contains('draft-fab-kw'));
    });

    testWidgets('显隐：向上滚隐藏、向上回滚显示，程序化 jumpTo 不误触发', (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async =>
            ok(List.generate(40, (i) => _FakeComic('$page-$i')), subData: 1);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source, size: const Size(400, 800));
      // 页面可能长期 loading，禁 pumpAndSettle；AnimatedScale 的 150ms 动画用
      // 受控 pump 走完。
      await tester.pump(const Duration(milliseconds: 400));
      double fabScale() => tester
          .widget<AnimatedScale>(find.ancestor(
              of: submitButton, matching: find.byType(AnimatedScale)))
          .scale;
      Future<void> settleFab() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
      }

      expect(fabScale(), 1, reason: '初始可见');

      // 程序化滚动不改 userScrollDirection（保持 idle）→ 不得隐藏。
      tester.widget<ListView>(find.byType(ListView)).controller!.jumpTo(400);
      await settleFab();
      expect(fabScale(), 1, reason: 'jumpTo 是程序化滚动，不该触发显隐');

      // 真实手指向上拖：direction = reverse 且未贴边界 → 隐藏。
      final gesture =
          await tester.startGesture(tester.getCenter(find.byType(ListView)));
      await tester.pump();
      // 第一次 moveBy 会被手势竞技场的 touch slop 吃掉；分两次走，第二次才真正
      // 产生 `applyUserOffset` → `userScrollDirection = reverse`。
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -200));
      await settleFab();
      expect(fabScale(), 0, reason: '向上滚（内容下移）应隐藏 FAB');

      // 反向拖回：direction = forward → 重新显示。
      await gesture.moveBy(const Offset(0, 120));
      await settleFab();
      expect(fabScale(), 1, reason: '向上回滚应显示 FAB');
      await gesture.up();
      await tester.pump();

      // 回顶后（贴 minScrollExtent）即使方向是 reverse 也必须显示。
      tester.widget<ListView>(find.byType(ListView)).controller!.jumpTo(0);
      await settleFab();
      expect(fabScale(), 1);
    });

    testWidgets('可达性：FAB 不与输入框矩形重叠，且可经 Semantics 激活', (tester) async {
      final handle = _Handle('alpha');
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      final semantics = tester.ensureSemantics();
      try {
        await pumpPage(tester, source, size: const Size(400, 800));
        // 页面可能长期 loading，禁 pumpAndSettle；FAB 的位置和语义与请求
        // 是否回来无关，固定 pump 即可。
        await tester.pump(const Duration(milliseconds: 400));

        final fabRect = tester.getRect(submitButton);
        final inputRect = tester.getRect(find.byType(TextField));
        expect(inputRect.overlaps(fabRect), isFalse, reason: 'FAB 不得压住输入框');
        expect(fabRect.width, greaterThanOrEqualTo(48));
        expect(fabRect.height, greaterThanOrEqualTo(48));

        final before = handle.requests.length;
        final node = tester.getSemantics(submitButton);
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
        await tester.runAsync(() async {
          node.owner!.performAction(node.id, SemanticsAction.tap);
          await Future<void>.delayed(const Duration(milliseconds: 60));
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(handle.requests.length, before + 1, reason: '语义点击必须真的触发一次重跑');
      } finally {
        semantics.dispose();
      }
    });
  });

  // ---------------------------------------------------------------------------
  //  A20 设置页改浏览模式后结果页生效（防回归：页内入口撤除后的唯一通路）
  // ---------------------------------------------------------------------------

  group('A20 设置页改模式生效', () {
    Future<void> notifyDisplaySettings(WidgetTester tester) async {
      App.notifyDisplaySettingsChanged();
      await tester.pump();
      await tester.pump();
    }

    testWidgets('分页 → 连续：列表按连续模式重排，且不重取任何页', (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async =>
            ok(List.generate(2, (i) => _FakeComic('$page-$i')), subData: 3);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);
      appdata.settings[25] = '1';

      await pumpPage(tester, source);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      expect(find.text('comic-2-0'), findsOneWidget);
      expect(find.text('comic-1-0'), findsNothing, reason: '分页模式只渲染当前页');
      final requests = handle.requests.map((r) => r.page).toList();
      expect(requests, [1, 2]);

      appdata.settings[25] = '0';
      await notifyDisplaySettings(tester);

      expect(appdata.settings[25], '0');
      // 「不重取」的准确含义：已加载的页**没有被重新请求**。改模式后连续列表在
      // 页 2 结束而总数是 3，滚动监听会按既有规则顺手续第 3 页 —— 那条是连续
      // 模式的正常加载，不是"重搜"，所以这里按页号断言而不是按请求总数。
      final afterSwitch = handle.requests.map((r) => r.page).toList();
      expect(afterSwitch.take(2).toList(), [1, 2],
          reason: '已加载的第 1、2 页不得被重新请求');
      expect(afterSwitch.where((p) => p == 1), hasLength(1));
      expect(afterSwitch.where((p) => p == 2), hasLength(1));

      tester.widget<ListView>(find.byType(ListView)).controller!.jumpTo(0);
      await tester.pump();
      expect(find.text('comic-1-0'), findsOneWidget,
          reason: '连续模式从第 1 页开始渲染，raw 页缓存未被清');
    });

    testWidgets('连续 → 分页：只渲染当前页，raw 页缓存保留、不重取', (tester) async {
      final handle = _Handle('alpha')
        ..responder = (_, page, __) async =>
            ok(List.generate(2, (i) => _FakeComic('$page-$i')), subData: 3);
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);
      appdata.settings[25] = '0';

      await pumpPage(tester, source);
      // 每页 2 条不足一屏 → 第 2 页由自动续页加载(028)。
      await tester.pumpAndSettle();
      expect(find.text('comic-1-0'), findsOneWidget);
      expect(find.text('comic-2-0'), findsOneWidget);
      final requests = handle.requests.length;

      appdata.settings[25] = '1';
      await notifyDisplaySettings(tester);

      expect(appdata.settings[25], '1');
      // 分页模式只渲染 `_rawPages[_page]`；`_page` 停在切模式前的那一页（2）。
      expect(find.text('2 / 3 页'), findsOneWidget);
      expect(find.text('comic-2-0'), findsOneWidget);
      expect(find.text('comic-1-0'), findsNothing, reason: '分页模式只渲染当前页');
      expect(handle.requests.length, requests, reason: '改模式不得重取');
    });
  });

  // ---------------------------------------------------------------------------
  //  A21 续页失败不重发与锚点恢复（033）
  // ---------------------------------------------------------------------------

  group('A21 续页失败不重发与锚点恢复', () {
    // 12 条 × 164dp ≈ 1968dp，视图 800dp，首帧即可滚动（`maxScrollExtent > 0`），
    // 因此不会触发返回/布局后的自动续页；`subData: 1` 让 `_maxPage == 1`，
    // `_handleScroll` 在 `_segmentEnd >= _maxPage` 处直接返回，任何测试内的
    // `jumpTo` 都不会顺带续页，测量对象只有第 1 页。
    // 标题带尾随分号:屏蔽词按 contains 匹配,`item 1;` 不会前缀命中
    // `item 10;`/`item 11;`,保证「只藏一条」的构造成立。
    _Handle buildHandle() => _Handle('alpha')
      ..responder = (_, page, __) async => ok(
          List.generate(12, (i) => _FakeComic('$page-$i', title: 'item $i;')),
          subData: 1);

    testWidgets('D4 显示设置变化后按列表内边距精确恢复位置', (tester) async {
      final handle = buildHandle();
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source, size: const Size(400, 800));
      await tester.pump();
      expect(handle.requests.map((r) => r.page), [1],
          reason: '本用例不应触发续页，测量对象只有第 1 页');

      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      // 880 = 8(padding) + 5×164 + 52：锚在第 6 条(1-5)内部 52dp 处。
      controller.jumpTo(880);
      await tester.pump();

      // 让**锚点之前**的条目被移出可见集合：开启「隐藏屏蔽作品」并屏蔽条目 1
      // (id `1-1`)，它从 `_visibleItems` 消失，锚点 1-5 在重建后从 index 5
      // 前移到 index 4 —— 前置高度少了 164dp。
      // 屏蔽词必须只命中目标条目：`comic-1-1` 会同时前缀命中 `comic-1-10/11`，
      // 因此这里用带尾随分号的唯一标题。
      final oldHide = appdata.settings[83];
      addTearDown(() => appdata.settings[83] = oldHide);
      appdata.settings[83] = '1';
      appdata.blockingKeyword.add('item 1;');
      App.notifyDisplaySettingsChanged();
      await tester.pump();
      await tester.pump();

      expect(find.text('item 1;'), findsNothing,
          reason: '前置条目必须真的被隐藏，否则本用例退化为单次往返');
      // 新实现:8 + 4×164 + 52 = 716。
      // 旧实现在同一序列下也得到 716（捕获少扣 8、恢复少加 8 互相抵消,
      // 锚点 id 与 inset 成对使用）。因此 offset 断言**不能**区分 D4 修复,
      // 它锁的是「按锚点重新定位、且不回顶、不发请求」这三件事。
      expect(controller.offset, moreOrLessEquals(716, epsilon: 0.01));
      expect(find.text('item 5;'), findsOneWidget);
      expect(handle.requests.map((r) => r.page), [1], reason: '锚点恢复不得产生任何网络请求');
    });

    testWidgets('R3 锚点 id 在重建后丢失时保留当前偏移，不回顶', (tester) async {
      final originalHide = appdata.settings[83];
      addTearDown(() => appdata.settings[83] = originalHide);
      appdata.settings[83] = '0'; // 默认不隐藏屏蔽项:占位卡仍参与列表

      final handle = buildHandle();
      final source = _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
      useSources([source]);

      await pumpPage(tester, source, size: const Size(400, 800));
      await tester.pump();
      expect(handle.requests.map((r) => r.page), [1]);

      final controller =
          tester.widget<ListView>(find.byType(ListView)).controller!;
      controller.jumpTo(880);
      await tester.pump();

      // 把「当前锚定的那一条」从 `_visibleItems` 里移除:
      // 开启「隐藏屏蔽作品」并让屏蔽词命中条目 5(id `1-5`)。
      // 捕获时锚点是 (id: 1-5, inset 52);重建后 1-5 不在 `_visibleItems`,
      // `_restoreAnchor` 的循环不会命中 —— 这正是旧实现 `jumpTo(0)` 的那一格。
      appdata.settings[83] = '1';
      appdata.blockingKeyword.add('item 5;');
      App.notifyDisplaySettingsChanged();
      await tester.pump();
      await tester.pump();

      expect(controller.offset, greaterThan(0),
          reason: '锚点丢失时不得 jumpTo(0)（旧实现此处为 0）');
      expect(controller.offset, moreOrLessEquals(880, epsilon: 0.01),
          reason: '兜底应保留用户原偏移，只在列表变短时由 clamp 压到新上限');
      expect(handle.requests.map((r) => r.page), [1],
          reason: '锚点丢失不是重载，不得产生网络请求');
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  //  A22 搜索选项弹窗宽度
  // ───────────────────────────────────────────────────────────────────────────

  group('A22 搜索选项弹窗宽度', () {
    // 038:外宽 = min(600, 屏宽 - 48)。Dialog 的 render object 链顶部是
    // AnimatedPadding,尺寸等于整个遮罩区,量 AlertDialog 本身拿不到对话框
    // 矩形;真正承载对话框的是 Dialog 内部那个 Material,且它是 AlertDialog
    // 子树里最靠前的 Material(按钮内部的 Material 在它之后)。
    double dialogWidth(WidgetTester tester) => tester
        .getSize(find
            .descendant(
                of: find.byType(AlertDialog), matching: find.byType(Material))
            .first)
        .width;

    // 内容盒由 038 加了 ValueKey,量的是 AlertDialog 给的 content 区宽度
    // (不含 M3 的 contentPadding 左右各 24)。
    double contentWidth(WidgetTester tester) => tester
        .getSize(find.byKey(const ValueKey('search-options-content')))
        .width;

    Future<void> openOptionsAt(WidgetTester tester, Size size) async {
      final handle = _Handle('alpha');
      final source = _buildSource(
        key: 'alpha',
        name: 'Alpha',
        handle: handle,
        options: _twoOptions,
      );
      useSources(<ComicSource>[source]);
      await pumpPage(tester, source, size: size);
      handle.complete(0, ok(scrollablePage(1)));
      await tester.pump();
      // 400dp 起顶栏保留图标入口,399dp 及以下折叠进「更多」菜单。
      await openOptionDialog(tester, wide: size.width >= 400);
      expect(find.byType(AlertDialog), findsOneWidget);
    }

    testWidgets('900dp 封顶 600,内容 552,不随屏宽继续放大', (tester) async {
      await openOptionsAt(tester, const Size(900, 900));

      expect(dialogWidth(tester), 600,
          reason: 'constraints.maxWidth 必须硬封顶,否则外宽会涨到 648+');
      expect(contentWidth(tester), 552,
          reason: 'content = 外宽 - contentPadding 24×2');
      expect(tester.takeException(), isNull);
    });

    testWidgets('411dp 自适应为 363,内容 315', (tester) async {
      await openOptionsAt(tester, const Size(411, 900));

      expect(dialogWidth(tester), 363, reason: '411 - 24×2 = 363');
      expect(contentWidth(tester), 315);
      expect(tester.takeException(), isNull);
    });

    testWidgets('360dp 自适应为 312,内容 264,不溢出', (tester) async {
      await openOptionsAt(tester, const Size(360, 900));

      expect(dialogWidth(tester), 312,
          reason: '旧实现此处只有 280(360 - 默认 inset 40×2)');
      expect(contentWidth(tester), 264);
      expect(tester.takeException(), isNull,
          reason: '窄屏下表单 Wrap 折行,不得 RenderFlex overflow');
    });

    testWidgets('320dp 自适应为 272,不溢出', (tester) async {
      await openOptionsAt(tester, const Size(320, 900));

      expect(dialogWidth(tester), 272, reason: '旧实现此处只有 240');
      expect(contentWidth(tester), 224);
      expect(tester.takeException(), isNull);
    });

    group('长按多选下载接入', () {
      testWidgets('桌面右键可选多选下载且保留屏蔽操作', (tester) async {
        configureCoverLifecycleSqlite();
        final handle = _Handle('alpha');
        final source =
            _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
        useSources(<ComicSource>[source]);
        final resolved = <String>[];
        await pumpPage(
          tester,
          source,
          batchDownloadEntryBuilder:
              (context, selectedSource, comic, key) async {
            resolved.add(comic.id);
            return BatchDownloadEntry(
              key: key,
              title: comic.title,
              enqueue: () async => const Res<bool>(true),
            );
          },
        );
        handle.complete(0, ok(scrollablePage(1)));
        await tester.pumpAndSettle();

        await tester.tap(
          find.text('comic-1-0'),
          buttons: kSecondaryMouseButton,
        );
        await settleDialog(tester);
        expect(find.text('多选下载'), findsOneWidget);
        expect(find.text('屏蔽作品关键词'), findsOneWidget);

        await tester.tap(find.text('多选下载'));
        await tester.pumpAndSettle();
        expect(resolved, ['1-0']);
        expect(find.text('已选 1 项'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('详情准备期间可继续多选，最终提交等待全部准备完成', (tester) async {
        configureCoverLifecycleSqlite();
        final handle = _Handle('alpha');
        final source =
            _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
        useSources(<ComicSource>[source]);
        final chapterSelection = Completer<BatchDownloadEntry?>();
        final resolved = <String>[];
        final enqueued = <String>[];
        await pumpPage(
          tester,
          source,
          batchDownloadEntryBuilder:
              (context, selectedSource, comic, key) async {
            resolved.add(comic.id);
            if (comic.id == '1-1') return chapterSelection.future;
            return BatchDownloadEntry(
              key: key,
              title: comic.title,
              enqueue: () async {
                enqueued.add(comic.id);
                return const Res<bool>(true);
              },
            );
          },
        );
        handle.complete(0, ok(scrollablePage(1)));
        await tester.pumpAndSettle();

        await tester.longPress(find.text('comic-1-0'));
        await tester.pumpAndSettle();
        await tester.longPress(find.text('comic-1-1'));
        await tester.pump();
        expect(find.text('已选 2 项'), findsOneWidget,
            reason: '第二项详情仍在准备时也立即登记选择');

        await tester.longPress(find.text('comic-1-2'));
        await tester.pumpAndSettle();
        expect(find.text('已选 3 项'), findsOneWidget, reason: '慢请求不得阻止继续选择其他作品');
        expect(
          resolved,
          ['1-0', '1-1', '1-2'],
          reason: '每个已选作品都进入独立的后台准备流程',
        );

        await tester.tap(find.widgetWithText(FilledButton, '下载'));
        await tester.pump(const Duration(milliseconds: 250));
        // `BatchDownloadSession.enqueueAll` 按选择顺序处理：已就绪的前序项先提交，
        // 遇到仍在准备中的项才停下等待；不是「全部准备完才开始提交」。
        expect(enqueued, ['1-0'], reason: '提交等待尚未完成的详情准备');
        final submittingButton = tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '下载'));
        expect(submittingButton.onPressed, isNull, reason: '提交期间按钮置灰，避免重复提交');

        chapterSelection.complete(BatchDownloadEntry(
          key: 'alpha:1-1',
          title: 'comic-1-1',
          enqueue: () async {
            enqueued.add('1-1');
            return const Res<bool>(true);
          },
        ));
        await tester.pumpAndSettle();
        expect(enqueued, ['1-0', '1-1', '1-2']);
        expect(find.text('已选 3 项'), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('列表长按进入多选，单项取消不清除其他作品，下载按选择顺序提交', (tester) async {
        configureCoverLifecycleSqlite();
        final handle = _Handle('alpha');
        final source =
            _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
        useSources(<ComicSource>[source]);
        final resolved = <String>[];
        final enqueued = <String>[];

        await pumpPage(
          tester,
          source,
          size: const Size(800, 1200),
          batchDownloadEntryBuilder:
              (context, selectedSource, comic, key) async {
            resolved.add(comic.id);
            if (comic.id == '1-1') return null; // 模拟原章节选择器取消此作品。
            return BatchDownloadEntry(
              key: key,
              title: comic.title,
              enqueue: () async {
                enqueued.add(comic.id);
                return const Res<bool>(true);
              },
            );
          },
        );
        handle.complete(0, ok(scrollablePage(1)));
        await tester.pumpAndSettle();

        await tester.longPress(find.text('comic-1-0'));
        await tester.pumpAndSettle();
        expect(find.text('已选 1 项'), findsOneWidget);
        await tester.longPress(find.text('comic-1-1'));
        await tester.pumpAndSettle();
        // 17 号计划 §11：准备返回 null 只标记该作品失败并保留选择，等待重试；
        // 显式反选才移除当前作品，且不影响其他已选项。
        expect(find.text('已选 2 项'), findsOneWidget,
            reason: '准备失败不得自动移除选择');
        await tester.longPress(find.text('comic-1-1'));
        await tester.pumpAndSettle();
        expect(find.text('已选 1 项'), findsOneWidget, reason: '显式反选只移除当前作品');

        await tester.tap(find.text('comic-1-2'));
        await tester.pumpAndSettle();
        expect(find.text('已选 2 项'), findsOneWidget);
        expect(resolved, ['1-0', '1-1', '1-2']);
        expect(enqueued, isEmpty, reason: '暂存阶段不提交队列');

        await tester.tap(find.widgetWithText(FilledButton, '下载'));
        await tester.pumpAndSettle();
        expect(enqueued, ['1-0', '1-2']);
        expect(find.text('已选 2 项'), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('提交新搜索时清理旧查询的多选状态', (tester) async {
        configureCoverLifecycleSqlite();
        final handle = _Handle('alpha');
        final source =
            _buildSource(key: 'alpha', name: 'Alpha', handle: handle);
        useSources(<ComicSource>[source]);
        await pumpPage(
          tester,
          source,
          batchDownloadEntryBuilder:
              (context, selectedSource, comic, key) async => BatchDownloadEntry(
            key: key,
            title: comic.title,
            enqueue: () async => const Res<bool>(true),
          ),
        );
        handle.complete(0, ok(scrollablePage(1)));
        await tester.pumpAndSettle();
        await tester.longPress(find.text('comic-1-0'));
        await tester.pumpAndSettle();
        expect(find.text('已选 1 项'), findsOneWidget);

        await tester.enterText(find.byType(TextField).first, 'new keyword');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pump();
        expect(handle.requests, hasLength(2));
        expect(handle.requests.last.keyword, 'new keyword');
        expect(find.text('已选 1 项'), findsNothing, reason: '新查询不得继承旧作品的选择');
        handle.complete(1, ok(scrollablePage(2)));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });
    });
  });
}
