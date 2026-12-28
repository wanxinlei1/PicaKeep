import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/pixiv_detail_session.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_loader;
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

const _folder = 'Explore favorite fixture';
const _workId = '8100246';
const _waterfallBoundary = ValueKey('waterfall-pixiv-boundary');

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

class _Comic extends BaseComic {
  const _Comic(this.id, this.source, this.cover);

  @override
  final String id;
  final String source;
  @override
  final String cover;

  @override
  String get title => '$source explore work';

  @override
  String get subTitle => 'Fixture author';

  @override
  List<String> get tags => const [];

  @override
  String get description => 'Offline fixture';

  @override
  Map<String, dynamic> toJson() => {'kind': 'fixture', 'id': id};
}

Uint8List _solidPng(int color) =>
    Uint8List.fromList(image.encodePng(image.Image(width: 24, height: 32)
      ..clear(image.ColorRgb8(
          color >> 16 & 0xff, color >> 8 & 0xff, color & 0xff))));

Future<ImageInfo> _solidImage(int color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawColor(Color(color), BlendMode.src);
  final picture = recorder.endRecording();
  try {
    return ImageInfo(image: await picture.toImage(24, 32));
  } finally {
    picture.dispose();
  }
}

Future<void> _seedProvider(
    ImageProvider<Object> provider, Future<ImageInfo> imageFuture) async {
  final key = await provider.obtainKey(ImageConfiguration.empty);
  PaintingBinding.instance.imageCache
      .putIfAbsent(key, () => OneFrameImageStreamCompleter(imageFuture));
}

class _DetailHarness extends StatefulWidget {
  const _DetailHarness(
      {super.key, required this.localComic, required this.sources});

  final DownloadedItem localComic;
  final Map<String, ComicSource> sources;

  @override
  State<_DetailHarness> createState() => _DetailHarnessState();
}

class _DetailHarnessState extends State<_DetailHarness> {
  final _scroll = ScrollController();
  late final VoidCallback _refreshApp;
  var rootRefreshes = 0;

  @override
  void initState() {
    super.initState();
    final oldUpdater = App.updater;
    _refreshApp = () {
      if (!mounted) return;
      rootRefreshes++;
      setState(() {});
    };
    App.updater = _refreshApp;
    _oldUpdater = oldUpdater;
  }

  VoidCallback? _oldUpdater;

  Future<void> _openLocalDetail() async {
    final session = PixivDetailSession(
      entries: const [],
      scope: PixivDetailScope.localFavorites,
      localFavoriteFolder: _folder,
    );
    try {
      await App.navigatorKey.currentState!.push<void>(MaterialPageRoute<void>(
        builder: (_) => PixivDetailSessionScope(
          session: session,
          child: LocalComicDetailPage(
            comic: widget.localComic,
            debugLocalItems: const [],
          ),
        ),
      ));
    } finally {
      session.dispose();
    }
  }

  Widget _listCard(String sourceKey, int color) {
    final source = widget.sources[sourceKey]!;
    final comic =
        _Comic(_workId, sourceKey, 'https://fixture.invalid/$sourceKey.png');
    return RepaintBoundary(
      key: ValueKey('list-$sourceKey-boundary'),
      child: SizedBox(
        width: 420,
        child: OnlineComicListItem(
          key: ValueKey('list-$sourceKey'),
          source: source,
          comic: comic,
          onTap: sourceKey == 'pixiv' ? _openLocalDetail : () {},
        ),
      ),
    );
  }

  @override
  void dispose() {
    _scroll.dispose();
    if (App.updater == _refreshApp) App.updater = _oldUpdater;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        navigatorKey: App.navigatorKey,
        home: Scaffold(
          body: SingleChildScrollView(
            controller: _scroll,
            child: Column(children: [
              const SizedBox(height: 180),
              _listCard('pixiv', 0xffe54467),
              _listCard('jm', 0xff32855e),
              _listCard('picacg', 0xff4268c7),
              StreamBuilder<List<FavGroup>>(
                stream: LocalFavoritesManager().allFoldersStream,
                builder: (context, _) => RepaintBoundary(
                  key: _waterfallBoundary,
                  child: SizedBox(
                    width: 180,
                    child: OnlineWaterfallCard(
                      title: 'Pixiv waterfall work',
                      cover: 'https://fixture.invalid/waterfall.png',
                      coverIdentity: CoverIdentity.fromSource('pixiv', _workId),
                      requestCategory: CoverOwnerKind.illustrationExplore,
                      imageHeaders: const {},
                      onTap: () {},
                      onToggleFavorite: () {},
                      isFavorited: LocalFavoritesManager()
                          .isComicFavorited(_workId, FavoriteType.pixiv),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 420),
            ]),
          ),
        ),
      );
}

Future<List<int>> _sampleCover(WidgetTester tester, Key boundaryKey) async {
  final boundary =
      tester.renderObject<RenderRepaintBoundary>(find.byKey(boundaryKey));
  final raw = find.descendant(
      of: find.byKey(boundaryKey), matching: find.byType(RawImage));
  expect(raw, findsOneWidget);
  final imageRect = tester.getRect(raw);
  final origin = tester.getTopLeft(find.byKey(boundaryKey));
  final image = (await tester.runAsync(() => boundary.toImage(pixelRatio: 1)))!;
  try {
    final data = (await tester
        .runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
    final bytes = data.buffer.asUint8List();
    final sampleX = (imageRect.center.dx - origin.dx).round();
    final sampleY = (imageRect.center.dy - origin.dy).round();
    final offset = (sampleY * image.width + sampleX) * 4;
    return bytes.sublist(offset, offset + 4);
  } finally {
    image.dispose();
  }
}

Future<void> _waitFor(WidgetTester tester, bool Function() ready) async {
  for (var round = 0; round < 300 && !ready(); round++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(ready(), isTrue, reason: '等待收藏写入完成');
  await tester.pump();
}

StreamImageProvider _onlineProviderFor(String sourceKey) {
  final identity = CoverIdentity.fromSource(sourceKey, _workId)!;
  return onlineCoverProvider(
    url: 'https://fixture.invalid/$sourceKey/$_workId.png',
    identity: identity,
    requestCategory: sourceKey == 'pixiv'
        ? CoverOwnerKind.illustrationExplore
        : CoverOwnerKind.comicExplore,
  ) as StreamImageProvider;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late PathProviderPlatform savedPaths;
  late Database savedHistoryDb;
  late HistoryManager? savedHistoryManager;
  late List<String> savedSettings;
  late VoidCallback? savedUpdater;
  late Map<String, ComicSource> sources;
  late Map<String, MemoryImage> memoryProviders;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedUpdater = App.updater;
    if (Platform.isWindows) {
      sqlite_loader.open.overrideFor(
        sqlite_loader.OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'),
      );
    }
    configureCoverLifecycleSqlite();
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('explore-favorite-cover-');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
    savedHistoryManager = HistoryManager.cache;
    savedHistoryDb = sqlite3.openInMemory();
    HistoryManager.cache =
        HistoryManager.withDatabasesForTesting(savedHistoryDb);
    await LocalFavoritesManager().init(dataRoots: [root.path]);
    await LocalFavoritesManager().createFolder(_folder);
  });

  setUp(() {
    savedSettings = List<String>.of(appdata.settings);
    appdata.settings[44] = '0';
    appdata.settings[72] = '1';
    App.mainNavigatorKey = null;
    memoryProviders = {
      'pixiv': MemoryImage(_solidPng(0xffe54467)),
      'jm': MemoryImage(_solidPng(0xff32855e)),
      'picacg': MemoryImage(_solidPng(0xff4268c7)),
    };
    sources = {
      for (final key in memoryProviders.keys)
        key: ComicSource.named(
          key: key,
          name: key,
          requiresLogin: false,
          comicPageBuilder: (_) => const SizedBox.shrink(),
          imageProviderBuilder: (_) => memoryProviders[key]!,
        ),
    };
  });

  tearDown(() {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
  });

  tearDownAll(() async {
    App.updater = savedUpdater;
    await LocalFavoritesManager().dispose();
    HistoryManager.cache = savedHistoryManager;
    savedHistoryDb.dispose();
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = savedPaths;
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // A Windows SQLite handle may outlive the widget suite; its temp root is isolated.
    }
  });

  testWidgets('Pixiv 本地收藏新增/取消及详情返回保留多源列表与瀑布流封面', (tester) async {
    tester.view.physicalSize = const Size(420, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final localComic = CustomDownloadedItem(
      id: 'pixiv$_workId',
      comicId: _workId,
      name: 'Local Pixiv work',
      subTitle: 'Fixture author',
      tags: const [],
      sourceKey: 'pixiv',
      sourceName: 'Pixiv',
      cover: '',
      downloadedEps: const [0],
    );
    final waterfallIdentity = CoverIdentity.fromSource('pixiv', _workId)!;
    final waterfallProvider = ResizeImage.resizeIfNeeded(
      235,
      null,
      onlineCoverProvider(
        url: 'https://fixture.invalid/waterfall.png',
        identity: waterfallIdentity,
        requestCategory: CoverOwnerKind.illustrationExplore,
      ),
    );
    final waterfallSeed =
        (await tester.runAsync(() => _solidImage(0xffe54467)))!;
    await _seedProvider(waterfallProvider, Future.value(waterfallSeed));

    final shellKey = GlobalKey<_DetailHarnessState>();
    await tester.pumpWidget(_DetailHarness(
      key: shellKey,
      localComic: localComic,
      sources: sources,
    ));
    await tester.pumpAndSettle();
    final scroll = shellKey.currentState!._scroll;
    scroll.jumpTo(80);
    await tester.pumpAndSettle();

    final listBoundaries = [
      const ValueKey('list-pixiv-boundary'),
      const ValueKey('list-jm-boundary'),
      const ValueKey('list-picacg-boundary'),
    ];
    final beforePixels = <Key, List<int>>{
      for (final key in listBoundaries) key: await _sampleCover(tester, key),
      _waterfallBoundary: await _sampleCover(tester, _waterfallBoundary),
    };
    final beforeRawImages = <Key, ui.Image?>{
      for (final key in [...listBoundaries, _waterfallBoundary])
        key: tester
            .widget<RawImage>(find.descendant(
                of: find.byKey(key), matching: find.byType(RawImage)))
            .image,
    };
    final providerKeysBefore = {
      for (final source in ['pixiv', 'jm', 'picacg'])
        source: _onlineProviderFor(source).key,
    };
    final positionBefore = scroll.offset;
    final versionBefore = App.localDataVersion.value;
    final pixivIdentity = CoverIdentity.fromSource('pixiv', _workId)!;
    final pixivResolutionBefore = App.onlineCoverResolutionKey(pixivIdentity);
    final otherResolutionBefore =
        App.onlineCoverResolutionKey(CoverIdentity.fromSource('jm', _workId)!);

    await tester.tap(find.text('pixiv explore work'));
    await tester.pumpAndSettle();
    expect(find.byType(LocalComicDetailPage), findsOneWidget);

    // Opening and cancelling the local-favorite dialog must not publish a data refresh.
    final updaterBeforeCancel = shellKey.currentState!.rootRefreshes;
    await tester.tap(find.byKey(const ValueKey('pixiv-detail-favorite')));
    await tester.pumpAndSettle();
    expect(find.text(_folder), findsOneWidget);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(
        LocalFavoritesManager()
            .comicExists(_folder, _workId, FavoriteType.pixiv.key),
        isFalse);
    expect(App.localDataVersion.value, versionBefore);
    expect(shellKey.currentState!.rootRefreshes, updaterBeforeCancel);
    App.navigatorKey.currentState!.pop<void>();
    await tester.pumpAndSettle();

    // Commit the same favorite through the production dialog and local detail route.
    await tester.tap(find.text('pixiv explore work'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('pixiv-detail-favorite')));
    await tester.pumpAndSettle();
    await tester.tap(find.text(_folder));
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isTrue);
    await tester.tap(find.text('完成').last);
    await _waitFor(
        tester,
        () =>
            LocalFavoritesManager()
                .comicExists(_folder, _workId, FavoriteType.pixiv.key) &&
            App.localDataVersion.value == versionBefore + 1);
    expect(
        LocalFavoritesManager()
            .comicExists(_folder, _workId, FavoriteType.pixiv.key),
        isTrue);
    expect(App.localDataVersion.value, versionBefore + 1);
    expect(shellKey.currentState!.rootRefreshes, updaterBeforeCancel + 1);
    expect(App.onlineCoverResolutionKey(pixivIdentity), pixivResolutionBefore);
    expect(
        App.onlineCoverResolutionKey(CoverIdentity.fromSource('jm', _workId)!),
        otherResolutionBefore);
    expect(
        LocalFavoritesManager().isComicFavorited(_workId, FavoriteType.pixiv),
        isTrue);
    expect(appdata.settings[72], '1');
    App.navigatorKey.currentState!.pop<void>();
    await tester.pumpAndSettle();
    expect(scroll.offset, positionBefore, reason: '收藏后退出详情应保留 Explore 滚动位置');
    for (final source in providerKeysBefore.keys) {
      expect(_onlineProviderFor(source).key, providerKeysBefore[source],
          reason: '$source 在线封面解析身份应保留');
    }
    expect(
        find.descendant(
            of: find.byKey(listBoundaries[0]),
            matching: find.byIcon(Icons.bookmark_rounded)),
        findsOneWidget,
        reason: 'Pixiv 本地收藏徽标更新');
    expect(
        find.descendant(
            of: find.byKey(listBoundaries[1]),
            matching: find.byIcon(Icons.bookmark_rounded)),
        findsNothing,
        reason: '相同数字 ID 的 JM 作品不得串源显示收藏');
    expect(
        find.descendant(
            of: find.byKey(listBoundaries[2]),
            matching: find.byIcon(Icons.bookmark_rounded)),
        findsNothing,
        reason: '相同数字 ID 的 Picacg 作品不得串源显示收藏');
    expect(
        find.descendant(
            of: find.byKey(_waterfallBoundary),
            matching: find.byIcon(Icons.favorite)),
        findsOneWidget,
        reason: 'Pixiv 瀑布流卡同步收藏状态');

    // The visible list and waterfall image states survive the root updater.
    for (final key in [...listBoundaries, _waterfallBoundary]) {
      expect(await _sampleCover(tester, key), beforePixels[key]);
      expect(
          tester
              .widget<RawImage>(find.descendant(
                  of: find.byKey(key), matching: find.byType(RawImage)))
              .image,
          same(beforeRawImages[key]),
          reason: '$key 已解码封面帧应连续');
    }

    // Removal through the detail's scoped folder action uses the same narrow notification.
    final afterAddVersion = App.localDataVersion.value;
    final updaterAfterAdd = shellKey.currentState!.rootRefreshes;
    await tester.tap(find.text('pixiv explore work'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('pixiv-detail-favorite')));
    await _waitFor(
        tester,
        () =>
            !LocalFavoritesManager()
                .comicExists(_folder, _workId, FavoriteType.pixiv.key) &&
            App.localDataVersion.value == afterAddVersion + 1);
    expect(
        LocalFavoritesManager()
            .comicExists(_folder, _workId, FavoriteType.pixiv.key),
        isFalse);
    expect(App.localDataVersion.value, afterAddVersion + 1);
    expect(shellKey.currentState!.rootRefreshes, updaterAfterAdd + 1);
    expect(App.onlineCoverResolutionKey(pixivIdentity), pixivResolutionBefore);
    for (final key in [...listBoundaries, _waterfallBoundary]) {
      expect(await _sampleCover(tester, key), beforePixels[key]);
    }
    App.navigatorKey.currentState!.pop<void>();
    await tester.pumpAndSettle();
    expect(scroll.offset, positionBefore);

    // A real targeted cover invalidation still creates a fresh provider only for that work.
    final unrelatedBefore = _onlineProviderFor('jm').key;
    App.notifyLocalDataChanged(coverIdentity: pixivIdentity);
    expect(App.onlineCoverResolutionKey(pixivIdentity),
        isNot(pixivResolutionBefore));
    expect(
        App.onlineCoverResolutionKey(CoverIdentity.fromSource('jm', _workId)!),
        otherResolutionBefore);
    expect(_onlineProviderFor('pixiv').key, isNot(providerKeysBefore['pixiv']));
    expect(_onlineProviderFor('jm').key, unrelatedBefore);
    expect(tester.takeException(), isNull);
  });
}
