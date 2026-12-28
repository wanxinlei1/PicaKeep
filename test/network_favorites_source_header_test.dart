import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart'
    show pixivDownloadDirSettingIndex;
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/main_favorites_page.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

void main() {
  final groupService = LocalFavoriteGroupService.instance;
  final favoritesManager = LocalFavoritesManager();
  final originalPaths = PathProviderPlatform.instance;
  final originalSettings = List<String>.of(appdata.settings);
  final originalSources = List<ComicSource>.of(ComicSource.sources);
  final originalMode = managedDataSourceMode;
  late Directory workspace;
  late Directory dataRoot;
  late ComicSource source;

  Future<void> waitFor(WidgetTester tester, Finder finder) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      if (finder.hitTestable().evaluate().isNotEmpty) return;
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(finder.hitTestable(), findsOneWidget);
  }

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'),
      );
    }
    workspace = await Directory.systemTemp.createTemp('pk-network-header-');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
  });

  setUp(() async {
    dataRoot = await Directory(p.join(
      workspace.path,
      'case-${DateTime.now().microsecondsSinceEpoch}',
    )).create();
    appdata.settings[22] = p.join(dataRoot.path, 'downloads');
    appdata.settings[44] = '0,1.0';
    appdata.settings[52] = '0';
    appdata.settings[androidRootModeSettingIndex] = '0';
    appdata.settings[androidShizukuModeSettingIndex] = '0';
    appdata.settings[favoritesLibraryViewSettingIndex] = 'local';
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    setManagedDataRootOverride(dataRoot.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await favoritesManager.init(dataRoots: [dataRoot.path]);
    await groupService.init(
      dataRoots: [dataRoot.path],
      groupRootPath: p.join(dataRoot.path, 'groups'),
      contextIndexDirectory: p.join(dataRoot.path, 'pending-context'),
    );
    await groupService.ensureReady();

    source = ComicSource.named(
      key: 'offline-favorite-header',
      name: '离线收藏源',
      data: const {'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: 'offline-favorite-header',
        title: '平台收藏',
        multiFolder: true,
        allFavoritesId: 'all',
        loadFolders: () async => const Res({'folder-1': '离线收藏夹'}),
        loadComic: (page, [folder]) async =>
            const Res<List<BaseComic>>([], subData: 1),
      ),
    );
    ComicSource.sources
      ..clear()
      ..add(source);
    MainFavoritesPage.debugResetSession();
  });

  tearDown(() async {
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    await groupService.dispose();
    favoritesManager.dispose();
    await closeCoverLifecycleFixture();
    await groupService.debugReset();
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(originalMode);
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // SQLite may still hold a handle until the test binding finishes teardown.
    }
  });

  testWidgets('来源标题触屏和鼠标点击都能折回来源列表并再次展开', (tester) async {
    tester.view.physicalSize = const Size(420, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: const Scaffold(body: MainFavoritesPage()),
    ));

    final sourceTile = find.text('平台收藏');
    await waitFor(tester, sourceTile);
    await tester.tap(sourceTile);
    await tester.pump();

    final sourceHeader = find.text('平台收藏');
    await waitFor(tester, sourceHeader);
    await waitFor(tester, find.text('离线收藏夹'));
    expect(find.byIcon(Icons.keyboard_arrow_down), findsOneWidget,
        reason: '来源内容展开时顶栏应显示可折回的箭头');

    await tester.tap(sourceHeader.hitTestable());
    await tester.pumpAndSettle();
    expect(find.byType(NetworkFavoriteWidget), findsNothing);
    expect(sourceTile.hitTestable(), findsOneWidget,
        reason: '触屏点来源标题应回到来源选择列表');
    expect(find.byIcon(Icons.keyboard_arrow_up), findsNothing,
        reason: '回到来源列表后没有可折叠的第二态，不显示箭头');

    await tester.tap(sourceTile.hitTestable());
    await tester.pump();
    await waitFor(tester, sourceHeader);
    await waitFor(tester, find.text('离线收藏夹'));

    final location = tester.getCenter(sourceHeader.hitTestable());
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: location);
    await mouse.down(location);
    await mouse.up();
    await mouse.removePointer();
    await tester.pumpAndSettle();

    expect(find.byType(NetworkFavoriteWidget), findsNothing);
    expect(sourceTile.hitTestable(), findsOneWidget, reason: '鼠标点来源标题应走同一折叠路径');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
