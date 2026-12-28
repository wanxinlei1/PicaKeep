import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_motion/cover_motion_entrance.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_pipeline/cover_decode_target.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'support/http_image_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);

  final String path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

class _OfflineClient implements HttpClient {
  @override
  set autoUncompress(bool value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      throw const SocketException('Offline cover fixture');

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network call: ${invocation.memberName}');
}

String _workId(String key, {bool neighbor = false}) => switch (key) {
      'jm' => neighbor ? '54322' : '54321',
      'nhentai' => neighbor ? '65432' : '65431',
      'ehentai' => neighbor ? '65432-b' : '65431-a',
      'komiic' => neighbor ? '76542' : '76541',
      _ => neighbor ? 'neighbor-work' : 'same-work',
    };

List<BaseComic> _comics(String key) => [
      JmComicBrief(
        id: _workId(key),
        title: 'Same work',
        author: 'Author',
        tags: const [],
        coverUrl: 'https://offline.invalid/same-work.png',
      ),
      JmComicBrief(
        id: _workId(key, neighbor: true),
        title: 'Neighbor work',
        author: 'Neighbor',
        tags: const [],
        coverUrl: 'https://offline.invalid/neighbor-work.png',
      ),
    ];

ComicSource _source(String key,
        {List<BaseComic>? comics, VoidCallback? onLoad}) =>
    ComicSource.named(
      key: key,
      name: key,
      data: {'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: key,
        title: 'Favorites',
        loadComic: (page, [folder]) async {
          onLoad?.call();
          return Res<List<BaseComic>>(comics ?? _comics(key), subData: 1);
        },
      ),
    );

void main() {
  late Directory temp;
  late List<String> originalSettings;
  late List<ComicSource> originalSources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    temp =
        await Directory.systemTemp.createTemp('pk-network-favorite-gapless-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
    configureCoverLifecycleSqlite();
  });

  tearDownAll(() async {
    await flushWorkCoverPreparation();
    await CoverCache.instance.flush();
    await LocalFavoritesManager().settleQueue();
    HistoryManager().dispose();
    LocalFavoritesManager().dispose();
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    await temp.delete(recursive: true);
  });

  setUp(() {
    originalSettings = List<String>.of(appdata.settings);
    originalSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings[44] = '1';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    HttpOverrides.global = _OfflineHttp();
  });

  tearDown(() {
    HttpOverrides.global = savedHttp;
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  for (final sourceKey in ['jm', 'picacg', 'ehentai', 'nhentai', 'komiic']) {
    testWidgets('$sourceKey favorites isolate a downloaded cover refresh',
        (tester) async {
      tester.view.physicalSize = const Size(430, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final source = _source(sourceKey);
      ComicSource.sources
        ..clear()
        ..add(source);

      await tester.pumpWidget(MaterialApp(
        navigatorObservers: [NaviObserver()],
        home: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: App.localDataVersion,
            builder: (context, _, __) => NetworkFavoriteWidget(
              source: source,
              onExitSource: () {},
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      Finder tile(String title) => find.byWidgetPredicate(
          (widget) => widget is DownloadedComicTile && widget.name == title);
      String providerKey(String title) =>
          (tester.widget<DownloadedComicTile>(tile(title)).imageProvider!
                  as StreamImageProvider)
              .key;

      expect(find.byType(DownloadedComicTile), findsNWidgets(2));
      final oldTargetKey = providerKey('Same work');
      final oldNeighborKey = providerKey('Neighbor work');
      for (final title in ['Same work', 'Neighbor work']) {
        final card = tester.widget<DownloadedComicTile>(tile(title));
        expect(card.optimizeCoverDecode, isTrue);
        expect(card.gaplessCoverPlayback, isTrue);
      }

      App.notifyLocalDataChanged(
        coverIdentity: CoverIdentity.fromSource(sourceKey, _workId(sourceKey)),
      );
      await tester.pumpAndSettle();

      expect(providerKey('Same work'), isNot(oldTargetKey));
      expect(providerKey('Neighbor work'), oldNeighborKey,
          reason: 'a download invalidates only the matching work cover');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('JM 收藏下载通知在离屏重建和屏内更新时保持封面帧', (tester) async {
    tester.view.physicalSize = const Size(430, 360);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final red = img.encodePng(img.Image(width: 24, height: 32)
      ..clear(img.ColorRgba8(210, 35, 45, 255)));
    final blue = img.encodePng(img.Image(width: 24, height: 32)
      ..clear(img.ColorRgba8(35, 90, 215, 255)));
    final extra = img.encodePng(img.Image(width: 24, height: 32)
      ..clear(img.ColorRgba8(35, 155, 85, 255)));
    final fixture = await HttpImageFixture.start((uri, _) => HttpImageReply(
          switch (uri.path) {
            '/target.png' => red,
            '/neighbor.png' => blue,
            _ => extra,
          },
        ));
    final previousQuota = ImageDiskQuota.overrideForTesting;
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    addTearDown(() => ImageDiskQuota.overrideForTesting = previousQuota);
    final previousImageManager = workCoverImageManagerForTesting;
    final imageDio = directImageDio();
    workCoverImageManagerForTesting = OnlineImageManager.forTesting(imageDio);
    addTearDown(() {
      workCoverImageManagerForTesting = previousImageManager;
      imageDio.close(force: true);
    });
    addTearDown(fixture.close);

    final previousMotion = appdata.settings[coverMotionEnabledSettingIndex];
    appdata.settings[coverMotionEnabledSettingIndex] = '1';
    addTearDown(() => appdata.settings[coverMotionEnabledSettingIndex] = previousMotion);

    var favoriteLoads = 0;
    final comics = <BaseComic>[
      JmComicBrief(
        id: '54321',
        title: 'Same work',
        author: 'Author',
        tags: const [],
        coverUrl: fixture.url('/target.png'),
      ),
      JmComicBrief(
        id: '54322',
        title: 'Neighbor work',
        author: 'Neighbor',
        tags: const [],
        coverUrl: fixture.url('/neighbor.png'),
      ),
      for (var index = 0; index < 10; index++)
        JmComicBrief(
          id: '${60000 + index}',
          title: 'Extra $index',
          author: 'Extra author $index',
          tags: const [],
          coverUrl: fixture.url('/extra-$index.png'),
        ),
    ];
    final source = _source(
      'jm',
      comics: comics,
      onLoad: () => favoriteLoads++,
    );
    ComicSource.sources
      ..clear()
      ..add(source);

    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [NaviObserver()],
      home: Scaffold(
        body: ValueListenableBuilder<int>(
          valueListenable: App.localDataVersion,
          builder: (context, _, __) => NetworkFavoriteWidget(
            source: source,
            onExitSource: () {},
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    Finder tile(String title) => find.byWidgetPredicate(
        (widget) => widget is DownloadedComicTile && widget.name == title);
    Finder imageOf(Finder target) =>
        find.descendant(of: target, matching: find.byType(RawImage)).first;
    RenderImage? coverRender(Finder target) {
      final images =
          find.descendant(of: target, matching: find.byType(RawImage));
      for (final element in images.evaluate()) {
        final renderObject = element.renderObject;
        if (renderObject is RenderImage && renderObject.image != null) {
          return renderObject;
        }
      }
      return null;
    }

    bool bothFramesReady() =>
        coverRender(tile('Same work')) != null &&
        coverRender(tile('Neighbor work')) != null;
    String frameDiagnostics(Finder target) {
      final images =
          find.descendant(of: target, matching: find.byType(RawImage));
      return 'tiles=${target.evaluate().length} raw=${images.evaluate().map((element) {
        final object = element.renderObject;
        return '${object.runtimeType}:${object is RenderImage ? object.image?.width : null}';
      }).toList()}';
    }

    expect(tile('Same work'), findsOneWidget);
    expect(tile('Neighbor work'), findsOneWidget);
    for (var attempt = 0; attempt < 600 && !bothFramesReady(); attempt++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    final asyncException = tester.takeException();
    expect(bothFramesReady(), isTrue,
        reason: 'JM 收藏宿主需要先显示目标和邻卡的真实封面帧；'
            'requests=${fixture.requests.map((uri) => uri.path).toList()} '
            'target=${frameDiagnostics(tile('Same work'))} '
            'neighbor=${frameDiagnostics(tile('Neighbor work'))} '
            'exception=$asyncException '
            'logs=${LogManager.logs.reversed.take(8).map((log) => log.content).toList()}');
    await tester.pumpAndSettle();

    Future<List<int>> centerPixel(Finder target) async {
      final frame = coverRender(target)!.image!;
      final bytes = (await tester
          .runAsync(() => frame.toByteData(format: ImageByteFormat.rawRgba)))!;
      final pixelOffset =
          ((frame.height ~/ 2) * frame.width + frame.width ~/ 2) * 4;
      return bytes.buffer
          .asUint8List(bytes.offsetInBytes, bytes.lengthInBytes)
          .sublist(pixelOffset, pixelOffset + 4);
    }

    List<double> visibleCoverOpacities(Finder target) {
      final image = imageOf(target);
      final opacities =
          find.ancestor(of: image, matching: find.byType(Opacity));
      return opacities
          .evaluate()
          .map((element) => (element.widget as Opacity).opacity)
          .toList(growable: false);
    }

    double visibleCoverOpacity(Finder target) =>
        visibleCoverOpacities(target).fold<double>(1, (a, b) => a * b);

    double readyTransitionOpacity(Finder target) {
      final overlay = find.descendant(
        of: target,
        matching: find.byType(CoverMotionReadyOverlay),
      );
      final opacity = find.descendant(
        of: overlay,
        matching: find.byType(Opacity),
      );
      return tester.widget<Opacity>(opacity.first).opacity;
    }

    bool previouslySeen(Finder target) =>
        CoverMotionCardActivity.maybeOf(tester.element(target))
            ?.previouslySeen ??
        false;

    Set<String> currentPlayedIds(Finder target) =>
        CoverMotionScope.maybeOf(tester.element(target))?.playedIds ??
        const <String>{};

    StreamImageProvider coverProvider(Finder target) =>
        tester.widget<DownloadedComicTile>(target).imageProvider!
            as StreamImageProvider;

    ImageProvider<Object> displayProvider(Finder target) => tester
        .widget<Image>(
          find.descendant(of: target, matching: find.byType(Image)).first,
        )
        .image;

    Future<String> cacheState(Finder target) async {
      final workProvider = coverProvider(target);
      final display = displayProvider(target);
      const configuration = ImageConfiguration();
      final key = await display.obtainKey(configuration);
      final status = tester.binding.imageCache.statusForKey(key);
      final synchronousKey = display is CoverDecodeTarget
          ? display.synchronousCacheKeyForStatus(configuration)
          : null;
      final synchronousStatus = synchronousKey == null
          ? null
          : tester.binding.imageCache.statusForKey(synchronousKey);
      final displayIdentity = key is CoverDecodeKey
          ? 'CoverDecodeKey(providerKey=${key.providerKey is StreamImageProvider ? (key.providerKey as StreamImageProvider).imageKey : key.providerKey}, '
              'width=${key.width}, height=${key.height}, fit=${key.fit}, '
              'maximumEdge=${key.maximumEdge}, maximumPixels=${key.maximumPixels})'
          : '${key.runtimeType}:$key';
      return 'workKey=${workProvider.imageKey} '
          'displayProvider=${display.runtimeType} '
          'sourceProvider=${display is CoverDecodeTarget ? display.imageProvider.runtimeType : display.runtimeType} '
          'synchronousStatus=${synchronousStatus == null ? 'unknown' : 'keepAlive=${synchronousStatus.keepAlive},live=${synchronousStatus.live},pending=${synchronousStatus.pending}'} '
          'displayKey=$displayIdentity cacheKey=$key '
          'keepAlive=${status.keepAlive} live=${status.live} '
          'pending=${status.pending}';
    }

    ValueGetter<bool?> attachSyncProbe(Finder target) {
      final stream =
          displayProvider(target).resolve(const ImageConfiguration());
      bool? synchronous;
      late ImageStreamListener listener;
      listener = ImageStreamListener((_, wasSynchronous) {
        synchronous = wasSynchronous;
        stream.removeListener(listener);
      });
      stream.addListener(listener);
      return () => synchronous;
    }

    expect(await centerPixel(tile('Same work')), [210, 35, 45, 255]);
    expect(await centerPixel(tile('Neighbor work')), [35, 90, 215, 255]);
    expect(favoriteLoads, 1);
    final initialTargetKey = coverProvider(tile('Same work'));
    final initialNeighborKey = coverProvider(tile('Neighbor work'));
    final initialTargetKeyText = initialTargetKey.imageKey;
    final initialNeighborKeyText = initialNeighborKey.imageKey;
    final initialTargetCacheState = await cacheState(tile('Same work'));
    final initialNeighborCacheState = await cacheState(tile('Neighbor work'));
    final initialTargetRequests =
        fixture.requests.where((uri) => uri.path == '/target.png').length;
    final initialNeighborRequests =
        fixture.requests.where((uri) => uri.path == '/neighbor.png').length;
    expect(initialTargetRequests, 1);
    expect(initialNeighborRequests, 1);

    final scope = CoverMotionScope.maybeOf(tester.element(tile('Same work')))!;
    expect(scope.playedIds, contains('Same work|Author'));
    final grid = find.byType(GridView);
    final gridScrollable =
        find.descendant(of: grid, matching: find.byType(Scrollable)).first;
    final scrollPosition =
        tester.state<ScrollableState>(gridScrollable).position;
    expect(scrollPosition.maxScrollExtent, greaterThan(0));

    // Leave and remount once without a download to separate page-cache loss
    // from target-specific provider invalidation.
    scrollPosition.jumpTo(scrollPosition.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(tile('Same work'), findsNothing, reason: '目标卡片必须离屏销毁后再验证重建');
    expect(tile('Neighbor work'), findsNothing);
    scrollPosition.jumpTo(0);
    await tester.pump();
    final noDownloadTargetSync = attachSyncProbe(tile('Same work'));
    final noDownloadNeighborSync = attachSyncProbe(tile('Neighbor work'));
    for (var attempt = 0;
        attempt < 600 &&
            (!bothFramesReady() ||
                noDownloadTargetSync() == null ||
                noDownloadNeighborSync() == null);
        attempt++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(bothFramesReady(), isTrue, reason: '无下载对照滚回后应恢复两张图片');
    final noDownloadTargetOpacities = visibleCoverOpacities(tile('Same work'));
    final noDownloadNeighborOpacities =
        visibleCoverOpacities(tile('Neighbor work'));
    final noDownloadTargetCacheState = await cacheState(tile('Same work'));
    final noDownloadNeighborCacheState =
        await cacheState(tile('Neighbor work'));
    expect(readyTransitionOpacity(tile('Same work')), 1,
        reason: 'hot target remount must not replay R5');
    expect(readyTransitionOpacity(tile('Neighbor work')), 1,
        reason: 'hot neighbor remount must not replay R5');
    expect(coverProvider(tile('Same work')).imageKey, initialTargetKeyText);
    expect(
        coverProvider(tile('Neighbor work')).imageKey, initialNeighborKeyText);
    expect(
      fixture.requests.where((uri) => uri.path == '/target.png').length,
      initialTargetRequests,
    );
    expect(
      fixture.requests.where((uri) => uri.path == '/neighbor.png').length,
      initialNeighborRequests,
    );
    scrollPosition.jumpTo(scrollPosition.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(tile('Same work'), findsNothing);
    expect(tile('Neighbor work'), findsNothing);

    App.notifyLocalDataChanged(
      refreshApp: false,
      coverIdentity: CoverIdentity.fromSource('jm', '54321'),
    );
    await tester.pumpAndSettle();
    expect(favoriteLoads, 1, reason: '下载通知不应重新请求 JM 收藏列表');

    scrollPosition.jumpTo(0);
    await tester.pump();
    final downloadedTargetSync = attachSyncProbe(tile('Same work'));
    final downloadedNeighborSync = attachSyncProbe(tile('Neighbor work'));
    for (var attempt = 0;
        attempt < 600 &&
            (!bothFramesReady() ||
                downloadedTargetSync() == null ||
                downloadedNeighborSync() == null);
        attempt++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(bothFramesReady(), isTrue, reason: '下载通知后回到 JM 收藏页应复用目标和邻卡的已解码封面');
    await tester.pump(const Duration(milliseconds: 16));
    final downloadedTargetKey = coverProvider(tile('Same work'));
    final downloadedNeighborKey = coverProvider(tile('Neighbor work'));
    final downloadedTargetCacheState = await cacheState(tile('Same work'));
    final downloadedNeighborCacheState =
        await cacheState(tile('Neighbor work'));
    final downloadedTargetOpacities = visibleCoverOpacities(tile('Same work'));
    final downloadedNeighborOpacities =
        visibleCoverOpacities(tile('Neighbor work'));
    expect(readyTransitionOpacity(tile('Same work')), 1,
        reason: 'downloaded target remount must not replay R5');
    expect(readyTransitionOpacity(tile('Neighbor work')), 1,
        reason: 'downloaded neighbor remount must not replay R5');
    expect(await centerPixel(tile('Same work')), [210, 35, 45, 255]);
    expect(await centerPixel(tile('Neighbor work')), [35, 90, 215, 255]);
    final reentryTargetOpacities = visibleCoverOpacities(tile('Same work'));
    final reentryNeighborOpacities =
        visibleCoverOpacities(tile('Neighbor work'));
    expect(
      CoverMotionScope.maybeOf(tester.element(tile('Same work')))?.playedIds,
      contains('Same work|Author'),
      reason: '整卡入场记录在离屏重建后仍应保留',
    );
    await tester.pumpAndSettle();
    expect(
      fixture.requests.where((uri) => uri.path == '/target.png').length,
      initialTargetRequests,
      reason: '滚动离屏、下载通知和返回不应重复请求目标封面',
    );
    expect(
      fixture.requests.where((uri) => uri.path == '/neighbor.png').length,
      initialNeighborRequests,
      reason: '下载通知不应重复请求邻卡封面',
    );
    expect(favoriteLoads, 1);

    App.notifyLocalDataChanged(
      refreshApp: false,
      coverIdentity: CoverIdentity.fromSource('jm', '54321'),
    );
    await tester.pump();
    expect(await centerPixel(tile('Same work')), [210, 35, 45, 255],
        reason: '卡片停留在屏内时，下载通知期间仍显示旧帧');
    expect(await centerPixel(tile('Neighbor work')), [35, 90, 215, 255]);
    expect(visibleCoverOpacity(tile('Same work')), 1);
    expect(visibleCoverOpacity(tile('Neighbor work')), 1);
    expect(
      fixture.requests.where((uri) => uri.path == '/target.png').length,
      initialTargetRequests,
    );
    expect(
      fixture.requests.where((uri) => uri.path == '/neighbor.png').length,
      initialNeighborRequests,
    );
    expect(favoriteLoads, 1);
    expect(tester.takeException(), isNull);
    expect(downloadedTargetKey.imageKey, isNot(initialTargetKeyText),
        reason: '目标的 WorkCover/ImageCache key 应体现下载完成后的解析版本');
    expect(downloadedNeighborKey.imageKey, initialNeighborKeyText,
        reason: '邻卡 WorkCover/ImageCache key 不应随目标下载变化');
    // Diagnostic payload deliberately records the target-vs-neighbor and
    // no-download-vs-download transition for the shared overlay repair.
    // ignore: avoid_print
    print('JM cover remount: '
        'initialTarget={$initialTargetCacheState}; '
        'initialNeighbor={$initialNeighborCacheState}; '
        'noDownloadTarget={$noDownloadTargetCacheState, '
        'opacity=$noDownloadTargetOpacities, previouslySeen=${previouslySeen(tile('Same work'))}, played=${currentPlayedIds(tile('Same work'))}, synchronous=${noDownloadTargetSync()}}; '
        'noDownloadNeighbor={$noDownloadNeighborCacheState, '
        'opacity=$noDownloadNeighborOpacities, previouslySeen=${previouslySeen(tile('Neighbor work'))}, played=${currentPlayedIds(tile('Neighbor work'))}, synchronous=${noDownloadNeighborSync()}}; '
        'downloadTarget={$downloadedTargetCacheState, '
        'opacity=$downloadedTargetOpacities, previouslySeen=${previouslySeen(tile('Same work'))}, played=${currentPlayedIds(tile('Same work'))}, synchronous=${downloadedTargetSync()}}; '
        'downloadNeighbor={$downloadedNeighborCacheState, '
        'opacity=$downloadedNeighborOpacities, previouslySeen=${previouslySeen(tile('Neighbor work'))}, played=${currentPlayedIds(tile('Neighbor work'))}, synchronous=${downloadedNeighborSync()}}; '
        'targetKeyChanged=${downloadedTargetKey.imageKey != initialTargetKeyText}; '
        'neighborKeyChanged=${downloadedNeighborKey.imageKey != initialNeighborKeyText}; '
        'remountTarget=$reentryTargetOpacities; remountNeighbor=$reentryNeighborOpacities');
    await tester.pump(const Duration(seconds: 6));
  });
}
