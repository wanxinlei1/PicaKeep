import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_spec.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';

import 'support/image_disk_quota_fixture.dart';
import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

class _RealHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..idleTimeout = Duration.zero;
}

void main() {
  setUp(CoverMotionPageHost.debugClearPlayedMemory);
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedHttp = HttpOverrides.current;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  late Directory workspace;
  late HttpServer server;
  late String base;
  final requests = <String, int>{};
  final responseGates = <String, Completer<void>>{};
  final accountRequests = <String>[];
  final requestCookies = <String, List<String>>{};
  final imageBytes = img.encodePng(img.Image(width: 20, height: 40)
    ..clear(img.ColorRgba8(42, 167, 102, 255)));

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('pixiv_scroll_cache_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    HttpOverrides.global = _RealHttp();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      requests.update(request.uri.path, (count) => count + 1,
          ifAbsent: () => 1);
      final responseGate = responseGates[request.uri.path];
      if (responseGate != null) await responseGate.future;
      requestCookies
          .putIfAbsent(request.uri.path, () => [])
          .add(request.headers.value('cookie') ?? '');
      request.response.persistentConnection = false;
      if (request.uri.path.contains('missing')) {
        request.response.statusCode = 404;
      } else {
        final cookie = request.headers.value('cookie') ?? '';
        if (request.uri.path == '/account.png') accountRequests.add(cookie);
        final bytes = request.uri.path == '/account.png' && cookie == 'second'
            ? img.encodePng(img.Image(width: 30, height: 60)
              ..clear(img.ColorRgba8(205, 49, 77, 255)))
            : imageBytes;
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
      }
      await request.response.close();
    });
  });

  setUp(() {
    appdata.settings[44] = '1';
    appdata.settings[50] = 'en';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.settings[illustWaterfallColumnsSettingIndex] = '2';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    requests.clear();
    responseGates.clear();
    accountRequests.clear();
    requestCookies.clear();
    clearOnlineCoverProviderCache();
    clearOnlineWaterfallCoverRenditions();
  });

  tearDown(() {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    clearOnlineCoverProviderCache();
    clearOnlineWaterfallCoverRenditions();
  });

  tearDownAll(() async {
    await flushWorkCoverPreparation();
    await CoverCache.instance.flush();
    // dispose 会发布归属快照；先等所有生产者结束，再最后关闭账本。
    HistoryManager().dispose();
    LocalFavoritesManager().dispose();
    LocalTrashStore.instance.dispose();
    await synchronizeNetworkFavoriteCoverOwners(dataRoot: App.dataPath);
    await server.close(force: true);
    await ImageDiskQuota.shared.drain();
    await closeCoverLifecycleFixture();
    HttpOverrides.global = savedHttp;
    ImageDiskQuota.overrideForTesting = savedQuota;
    PathProviderPlatform.instance = savedPaths;
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    await workspace.delete(recursive: true);
  });

  Future<void> waitFor(WidgetTester tester, bool Function() condition) async {
    for (var i = 0; i < 180 && !condition(); i++) {
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await tester.pump(const Duration(milliseconds: 20));
      });
    }
    expect(condition(), isTrue,
        reason: 'requests=$requests; '
            'failed=${find.byIcon(Icons.image_not_supported_outlined).evaluate().length}; '
            'ratios=${tester.widgetList<OnlineWaterfallCard>(find.byType(OnlineWaterfallCard)).map((card) => '${card.title}=${card.aspectRatio}').toList()}');
  }

  bool hasPixels(WidgetTester tester, Finder parent) {
    final raw = find.descendant(of: parent, matching: find.byType(RawImage));
    return raw.evaluate().isNotEmpty &&
        tester.widget<RawImage>(raw.first).image != null;
  }

  testWidgets('屏外销毁后使用已成功兜底，热图立即显示，解码回收后从磁盘恢复', (tester) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    const firstKey = ValueKey('scroll-first-cover');
    final first = find.byKey(firstKey);
    final readyProviders = <ImageProvider<Object>>[];
    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              controller: scroll,
              slivers: [
                SliverMasonryGrid.count(
                  crossAxisCount: 2,
                  childCount: 40,
                  itemBuilder: (_, index) => OnlineWaterfallCard(
                    key: index == 0 ? firstKey : ValueKey(index),
                    title: '作品$index',
                    cover: index == 0 ? '$base/missing-primary.png' : '',
                    fallbackCover: '$base/scroll-success.png',
                    imageHeaders: const {'Referer': 'https://www.pixiv.net/'},
                    width: 20,
                    height: 40,
                    onCoverReady: readyProviders.add,
                    onTap: () {},
                  ),
                ),
              ],
            ),
          ),
        )));
    await waitFor(tester, () => hasPixels(tester, first));
    expect(requests['/missing-primary.png'], 1);
    expect(requests['/scroll-success.png'], 1);
    final originalElement = tester.element(first);
    final readyKey =
        await readyProviders.last.obtainKey(ImageConfiguration.empty);
    expect(PaintingBinding.instance.imageCache.statusForKey(readyKey).keepAlive,
        isTrue);

    scroll.jumpTo(2200);
    await tester.pump();
    expect(first, findsNothing, reason: '离屏卡片确实销毁，不靠 keepAlive 保留全列表');
    scroll.jumpTo(0);
    await tester.pump();
    expect(tester.element(first), isNot(same(originalElement)));
    expect(hasPixels(tester, first), isTrue,
        reason: '已解码的成功兜底应同步命中，不能重试失败主地址造成闪占位');
    expect(
        find.descendant(of: first, matching: find.byIcon(Icons.image_outlined)),
        findsNothing);
    expect(requests, {'/missing-primary.png': 1, '/scroll-success.png': 1});

    scroll.jumpTo(2200);
    await tester.pump();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    clearOnlineCoverProviderCache();
    expect(PaintingBinding.instance.imageCache.statusForKey(readyKey).keepAlive,
        isFalse);
    scroll.jumpTo(0);
    await tester.pump();
    await waitFor(tester, () => hasPixels(tester, first));
    expect(requests, {'/missing-primary.png': 1, '/scroll-success.png': 1},
        reason: '解码和原始字节均已清空，磁盘命中仍不应重新请求失败主图或成功图');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('慢图真实首帧发生在 sliver 重建后仍播放 R1', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const path = '/delayed-cover.png';
    final responseGate = Completer<void>();
    responseGates[path] = responseGate;
    addTearDown(() {
      responseGates.remove(path);
      if (!responseGate.isCompleted) responseGate.complete();
    });

    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final readyProviders = <ImageProvider<Object>>[];
    const cardKey = ValueKey('delayed-motion-cover');
    const settings = CoverMotionSettings(
      waterfall: CoverMotionStyleSettings(
        entrance: CoverMotionEntranceChoice.v1,
        ready: LoadTransitionVariant.r1Fade,
        durationMs: 1200,
      ),
    );

    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: CoverMotionPageHost(
              itemScopeKey: 'delayed-cover-reentry',
              settings: settings,
              suppressInitialEntrance: true,
              child: CustomScrollView(
                controller: scroll,
                slivers: [
                  SliverMasonryGrid.count(
                    crossAxisCount: 2,
                    childCount: 40,
                    itemBuilder: (_, index) => OnlineWaterfallCard(
                      key: index == 0 ? cardKey : ValueKey(index),
                      coverIdentity: index == 0
                          ? CoverIdentity.fromSource('pixiv', '990001')
                          : null,
                      title: '慢图$index',
                      cover: index == 0 ? '$base$path' : '',
                      imageHeaders: const {'Referer': 'https://www.pixiv.net/'},
                      width: 20,
                      height: 40,
                      onCoverReady: readyProviders.add,
                      onTap: () {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        )));

    await waitFor(tester, () => (requests[path] ?? 0) > 0);
    await tester.pump(const Duration(milliseconds: 240));
    final card = find.byKey(cardKey);
    expect(hasPixels(tester, card), isFalse, reason: '真实图片仍在服务端挂起');

    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(card, findsNothing, reason: '首张卡片的 sliver element 已卸载');

    scroll.jumpTo(0);
    await tester.pump();
    expect(card, findsOneWidget);
    expect(find.descendant(of: card, matching: find.byType(RawImage)),
        findsNothing,
        reason: '重挂载时慢图仍未返回，尚无可复用帧');

    responseGates.remove(path);
    responseGate.complete();
    await waitFor(tester, () => readyProviders.isNotEmpty);
    expect(hasPixels(tester, card), isTrue);
    await tester.pump(const Duration(milliseconds: 1));
    final overlay = find.descendant(
        of: card, matching: find.byType(CoverMotionReadyOverlay));
    final imageOpacity =
        find.descendant(of: overlay, matching: find.byType(Opacity));
    expect(overlay, findsOneWidget);
    expect(tester.widget<Opacity>(imageOpacity.first).opacity, lessThan(1),
        reason: '作品此前只完成卡片入场，慢图首帧仍应播放 R1');
    await tester.pump(const Duration(milliseconds: 100));
    final progress = tester.widget<Opacity>(imageOpacity.first).opacity;
    expect(progress, greaterThan(0));
    expect(progress, lessThan(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('候选换源保留已显示帧，热缓存滚回不重播', (tester) async {
    tester.view.physicalSize = const Size(420, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final scroll = ScrollController();
    final revision = ValueNotifier<int>(0);
    addTearDown(scroll.dispose);
    addTearDown(revision.dispose);
    final readyProviders = <ImageProvider<Object>>[];
    const targetKey = ValueKey('downloaded-motion-target');
    const neighborKey = ValueKey('downloaded-motion-neighbor');
    final targetIdentity = CoverIdentity.fromSource('pixiv', '990002')!;
    final neighborIdentity = CoverIdentity.fromSource('pixiv', '990003')!;
    final oldUrl = '$base/download-before.png';
    final downloadedUrl = '$base/download-after.png';
    final neighborUrl = '$base/download-neighbor.png';
    var downloaded = false;
    final responseGate = Completer<void>();
    responseGates['/download-after.png'] = responseGate;
    addTearDown(() {
      responseGates.remove('/download-after.png');
      if (!responseGate.isCompleted) responseGate.complete();
    });
    const settings = CoverMotionSettings(
      waterfall: CoverMotionStyleSettings(
        entrance: CoverMotionEntranceChoice.v1,
        ready: LoadTransitionVariant.r1Fade,
        durationMs: 360,
        v4DurationMs: 200,
        v4StaggerStepMs: 20,
        v4RiseDp: 8,
      ),
    );

    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: CoverMotionPageHost(
              itemScopeKey: 'download-cover-reentry',
              settings: settings,
              suppressInitialEntrance: false,
              child: ValueListenableBuilder<int>(
                valueListenable: revision,
                builder: (context, _, __) => CustomScrollView(
                  controller: scroll,
                  slivers: [
                    SliverMasonryGrid.count(
                      crossAxisCount: 2,
                      childCount: 40,
                      itemBuilder: (_, index) {
                        if (index == 0 || index == 1) {
                          final isTarget = index == 0;
                          final identity =
                              isTarget ? targetIdentity : neighborIdentity;
                          final url = isTarget ? oldUrl : neighborUrl;
                          return OnlineWaterfallCard(
                            key: isTarget ? targetKey : neighborKey,
                            coverIdentity: identity,
                            title: isTarget ? '下载作品' : '邻卡作品',
                            cover: url,
                            coverCandidatesBuilder: isTarget
                                ? (_) => [downloaded ? downloadedUrl : oldUrl]
                                : null,
                            imageHeaders: const {
                              'Referer': 'https://www.pixiv.net/'
                            },
                            width: 20,
                            height: 40,
                            onCoverReady: readyProviders.add,
                            onTap: () {},
                          );
                        }
                        return OnlineWaterfallCard(
                          key: ValueKey('download-motion-$index'),
                          title: '作品$index',
                          cover: '',
                          imageHeaders: const {},
                          onTap: () {},
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        )));

    await waitFor(tester, () => readyProviders.length >= 2);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 500));
    final target = find.byKey(targetKey);
    final neighbor = find.byKey(neighborKey);
    double readyOpacity(Finder card) {
      final overlay = find.descendant(
          of: card, matching: find.byType(CoverMotionReadyOverlay));
      final opacity =
          find.descendant(of: overlay, matching: find.byType(Opacity));
      return tester.widget<Opacity>(opacity.first).opacity;
    }

    Object? decodedImage(Finder card) => tester
        .widgetList<RawImage>(
            find.descendant(of: card, matching: find.byType(RawImage)))
        .map((raw) => raw.image)
        .whereType<Object>()
        .firstOrNull;
    ImageProvider<Object> imageProvider(Finder card) => tester
        .widgetList<Image>(
            find.descendant(of: card, matching: find.byType(Image)))
        .first
        .image;

    final originalTargetPixels = decodedImage(target);
    final originalNeighborPixels = decodedImage(neighbor);
    final originalTargetProvider = imageProvider(target);
    expect(originalTargetPixels, isNotNull);
    expect(originalNeighborPixels, isNotNull);
    expect(readyOpacity(target), 1);
    expect(readyOpacity(neighbor), 1);

    downloaded = true;
    App.invalidateOnlineCoverResolution(targetIdentity);
    revision.value++;
    await waitFor(tester, () => (requests['/download-after.png'] ?? 0) > 0);
    await tester.pump();
    expect(imageProvider(target), isNot(same(originalTargetProvider)));
    expect(decodedImage(target), same(originalTargetPixels),
        reason: '新候选尚未出帧时，真实旧 RawImage 仍连续显示');
    expect(decodedImage(neighbor), same(originalNeighborPixels),
        reason: '邻卡随页面重建保持原有已显示图片');
    expect(readyOpacity(target), 1);
    expect(readyOpacity(neighbor), 1);

    responseGates.remove('/download-after.png');
    responseGate.complete();
    await waitFor(
        tester,
        () =>
            decodedImage(target) != null &&
            decodedImage(target) != originalTargetPixels);
    expect(readyOpacity(target), 1, reason: '同作品的新候选直接替换，不重播 R1');

    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pump();
    expect(target, findsNothing);
    expect(neighbor, findsNothing);
    scroll.jumpTo(0);
    await tester.pump();
    await waitFor(tester,
        () => decodedImage(target) != null && decodedImage(neighbor) != null);
    await tester.pump();
    expect(readyOpacity(target), 1, reason: '目标作品热缓存滚回不重播');
    expect(readyOpacity(neighbor), 1, reason: '邻卡热缓存滚回不重播');
    expect(requests['/download-before.png'], 1);
    expect(requests['/download-after.png'], 1);
    expect(requests['/download-neighbor.png'], 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('同地址不同鉴权头的真实图片与磁盘缓存互相隔离', (tester) async {
    Future<void> show(String cookie) =>
        tester.runAsync(() => tester.pumpWidget(MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 160,
                  child: OnlineWaterfallCard(
                    title: '账号封面',
                    cover: '$base/account.png',
                    imageHeaders: {'Cookie': cookie},
                    width: 20,
                    height: 40,
                    onTap: () {},
                  ),
                ),
              ),
            )));
    bool hasWidth(int width) {
      final raw = find.byType(RawImage);
      return raw.evaluate().isNotEmpty &&
          tester.widget<RawImage>(raw.first).image?.width == width;
    }

    await show('first');
    await waitFor(tester, () => hasWidth(20));
    await show('second');
    await waitFor(tester, () => hasWidth(30));
    expect(accountRequests, ['first', 'second']);
    await tester.pumpWidget(const SizedBox());
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    clearOnlineCoverProviderCache();
    await show('first');
    await waitFor(tester, () => hasWidth(20));
    expect(requests['/account.png'], 2,
        reason: '清空内存后仍应读取first账号自己的磁盘封面，不复用second或再次联网');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  test('创建provider后修改原请求头不会改变延迟加载的真实请求身份', () async {
    final headers = <String, String>{'Cookie': 'first'};
    final url = '$base/header-snapshot.png';
    final frozen =
        onlineCoverProvider(url: url, headers: headers) as StreamImageProvider;
    headers['Cookie'] = 'second';
    final first = await frozen.loadWithProgress!();
    expect(await first.stream.expand((chunk) => chunk).toList(), imageBytes);
    expect(requestCookies['/header-snapshot.png'], ['first']);

    final updated =
        onlineCoverProvider(url: url, headers: headers) as StreamImageProvider;
    expect(updated, isNot(frozen));
    final second = await updated.loadWithProgress!();
    expect(await second.stream.expand((chunk) => chunk).toList(), imageBytes);
    expect(requestCookies['/header-snapshot.png'], ['first', 'second']);
  });

  testWidgets('缺尺寸收藏翻过128张后返回仍保留真实比例与原缓存地址', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final items = <BaseComic>[
      for (var i = 0; i < 132; i++)
        PixivComicBrief(
          id: '$i',
          title: '收藏$i',
          cover: '$base/dimensions-$i.png',
          author: '',
          tags: const [],
          illustType: pixivIllustTypeIllust,
          pageCount: 1,
        ),
    ];
    var loads = 0;
    final source = ComicSource.named(
      key: 'pixiv',
      name: 'Pixiv',
      data: {'token': 'fixture', 'userId': '99'},
      imageHeadersBuilder: (_) => const {'Referer': 'https://www.pixiv.net/'},
      favoriteData: FavoriteData(
        key: 'pixiv',
        title: '收藏',
        loadComic: (page, [folder]) async {
          loads++;
          return Res<List<BaseComic>>(items, subData: 1);
        },
      ),
    );
    ComicSource.sources
      ..clear()
      ..add(source);
    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: NetworkFavoriteWidget(source: source, onExitSource: () {}),
          ),
        )));
    final first = find.byKey(const ValueKey('pixiv-favorite-item-0'));
    OnlineWaterfallCard firstCard() => tester.widget<OnlineWaterfallCard>(
        find.descendant(of: first, matching: find.byType(OnlineWaterfallCard)));
    await waitFor(tester,
        () => first.evaluate().isNotEmpty && firstCard().aspectRatio == .5);
    final scroll = tester
        .widget<CustomScrollView>(
            find.byKey(const ValueKey('pixiv-network-favorites-waterfall')))
        .controller!;
    final last = find.byKey(const ValueKey('pixiv-favorite-item-131'));
    for (var step = 0; step < 90 && last.evaluate().isEmpty; step++) {
      scroll.jumpTo(
          (scroll.offset + 500).clamp(0, scroll.position.maxScrollExtent));
      await tester.runAsync(() async {
        await tester.pump(const Duration(milliseconds: 20));
      });
      await waitFor(
          tester,
          () => tester
              .widgetList<OnlineWaterfallCard>(find.byType(OnlineWaterfallCard))
              .every((card) => card.aspectRatio == .5));
    }
    await waitFor(
        tester,
        () =>
            requests.length >= 132 &&
            tester
                .widgetList<OnlineWaterfallCard>(
                    find.byType(OnlineWaterfallCard))
                .every((card) => card.aspectRatio == .5));
    expect(first, findsNothing);
    scroll.jumpTo(0);
    await tester.pump();
    expect(firstCard().aspectRatio, .5,
        reason: '尺寸是列表资料，不能被128条图片缓存口径淘汰后永久退回3:4');
    expect(loads, 1, reason: '滚动不重载收藏列表');
    expect(requests['/dimensions-0.png'], 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('页内132张失败主图回退后，像素回收再返回仍只读成功候选磁盘', (tester) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final renditions = <String, String>{};
    const firstKey = ValueKey('session-fallback-0');
    final first = find.byKey(firstKey);
    await tester.runAsync(() => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              controller: scroll,
              slivers: [
                SliverMasonryGrid.count(
                  crossAxisCount: 2,
                  childCount: 132,
                  itemBuilder: (_, index) => OnlineWaterfallCard(
                    key: ValueKey('session-fallback-$index'),
                    coverIdentity:
                        CoverIdentity.fromSource('pixiv', '${300000 + index}'),
                    title: '回退作品$index',
                    cover: '$base/missing-session-$index.png',
                    fallbackCover: '$base/success-session-$index.png',
                    coverRenditions: renditions,
                    imageHeaders: const {'Referer': 'https://www.pixiv.net/'},
                    width: 20,
                    height: 40,
                    onTap: () {},
                  ),
                ),
              ],
            ),
          ),
        )));
    bool visibleReady() => find
        .byType(OnlineWaterfallCard)
        .evaluate()
        .every((element) => hasPixels(tester, find.byWidget(element.widget)));
    await waitFor(tester, () => hasPixels(tester, first));
    final firstProvider = tester
        .widgetList<Image>(
            find.descendant(of: first, matching: find.byType(Image)))
        .last
        .image;
    final firstCacheKey =
        await firstProvider.obtainKey(ImageConfiguration.empty);
    final last = find.byKey(const ValueKey('session-fallback-131'));
    for (var step = 0; step < 160 && last.evaluate().isEmpty; step++) {
      scroll.jumpTo(
          (scroll.offset + 500).clamp(0, scroll.position.maxScrollExtent));
      await tester
          .runAsync(() => tester.pump(const Duration(milliseconds: 20)));
      await waitFor(tester, visibleReady);
    }
    await waitFor(tester, () => hasPixels(tester, last));
    expect(first, findsNothing);
    expect(renditions.length, 132, reason: '成功候选是当前列表资料，不受全局128项实例/地址记录上限淘汰');
    expect(requests['/missing-session-0.png'], 1);
    expect(requests['/success-session-0.png'], 1);

    // 明确移除解码像素和provider实例，保留真实磁盘与当前列表的成功候选记录。
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    BaseImageProvider.clearCache();
    clearOnlineCoverProviderCache();
    expect(
        PaintingBinding.instance.imageCache
            .statusForKey(firstCacheKey)
            .keepAlive,
        isFalse);
    scroll.jumpTo(0);
    await tester.pump();
    await waitFor(tester, () => hasPixels(tester, first));
    expect(requests['/missing-session-0.png'], 1,
        reason: '不能忘记已成功回退的地址后，再次HTTP尝试已失败的主图');
    expect(requests['/success-session-0.png'], 1, reason: '像素已回收时成功候选仍由既有磁盘恢复');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('网络收藏成功候选记录随刷新和账号切换重置，退休帧不能写回新列表', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var loads = 0;
    final source = ComicSource.named(
      key: 'pixiv',
      name: 'Pixiv',
      data: {'token': 'first', 'userId': '99'},
      favoriteData: FavoriteData(
        key: 'pixiv',
        title: '收藏',
        loadComic: (page, [folder]) async {
          loads++;
          return Res<List<BaseComic>>([
            PixivComicBrief(
              id: '440000',
              title: '列表候选',
              cover: '$base/scope-success.png',
              author: '',
              tags: const [],
              illustType: pixivIllustTypeIllust,
              pageCount: 1,
              width: 20,
              height: 40,
            ),
          ], subData: 1);
        },
      ),
    );
    ComicSource.sources
      ..clear()
      ..add(source);
    Future<void> show() => tester.runAsync(() => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: NetworkFavoriteWidget(source: source, onExitSource: () {}),
          ),
        )));
    await show();
    final card = find.byType(OnlineWaterfallCard);
    await waitFor(tester, () => hasPixels(tester, card));
    final firstRecords =
        tester.widget<OnlineWaterfallCard>(card).coverRenditions!;
    firstRecords['retired'] = 'old-success';
    final refresh =
        tester.widget<RefreshIndicator>(find.byType(RefreshIndicator));
    await tester.runAsync(refresh.onRefresh);
    await tester.pump();
    await waitFor(tester, () => hasPixels(tester, card));
    final refreshed = tester.widget<OnlineWaterfallCard>(card).coverRenditions!;
    expect(refreshed, isNot(same(firstRecords)));
    expect(refreshed, isEmpty);
    firstRecords['late-frame'] = 'old-success';
    expect(refreshed, isEmpty, reason: '刷新前的迟到帧只能写入已退休的Map');
    refreshed['retired-account'] = 'first-account-success';

    source.data['token'] = 'second';
    source.data['userId'] = '100';
    await show();
    await tester.pump();
    await waitFor(tester, () => hasPixels(tester, card));
    final secondAccount =
        tester.widget<OnlineWaterfallCard>(card).coverRenditions!;
    expect(secondAccount, isNot(same(refreshed)));
    expect(secondAccount, isEmpty);
    expect(loads, 2, reason: '候选记录账号隔离不额外拉取收藏接口');
    secondAccount['dispose'] = 'second-account-success';
    await tester.pumpWidget(const SizedBox());
    expect(secondAccount, isEmpty, reason: '离页释放轻量候选记录');
    expect(tester.takeException(), isNull);
  });
}
