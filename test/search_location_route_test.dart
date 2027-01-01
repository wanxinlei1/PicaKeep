/// 129：真实搜索页、真实临时收藏库和夹内容页之间的路由回归。
/// 搜索命中与下载副本由测试提供，不读取个人库或联网。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/pages/download_page.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/local_search_page.dart';
import 'package:picakeep/pages/search_location.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationCachePath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _NoCoverResolver extends LocalSearchCoverResolver {
  @override
  ImageProvider<Object>? providerFor(LocalSearchResult result) => null;

  @override
  void dispose() {}
}

class _StaticSource extends LocalSearchDataSource {
  _StaticSource(this.results);

  final List<LocalSearchResult> results;

  @override
  Future<List<String>> collectChips(LocalSearchType scope) async => const [];

  @override
  Future<List<LocalSearchResult>> search(
    String keyword,
    LocalSearchType scope, {
    List<String> aliases = const [],
  }) async {
    return results;
  }
}

FavoriteItem _comic(String id) => FavoriteItem(
      target: id,
      name: 'fixture $id',
      coverPath: '',
      author: '',
      type: FavoriteType.jm,
      tags: const [],
    );

LocalSearchResult _match(String id, {bool both = false}) => LocalSearchResult(
      title: 'fixture $id',
      author: 'Author',
      sourceLabel: '示例来源',
      favoriteItem: FavoriteItemWithFolderInfo(_comic(id), '甲'),
      localItem: both
          ? CustomDownloadedItem(
              downloadedEps: const [1],
              id: 'jm$id',
              name: 'fixture $id',
              subTitle: 'Author',
              tags: const [],
              sourceKey: 'jm',
              sourceName: 'JM',
              cover: p.join(appdata.settings[22], 'cover.png'),
              comicId: id,
            )
          : null,
    );

Future<void> _openPage(
  WidgetTester tester, {
  required List<LocalSearchResult> results,
}) async {
  tester.view.physicalSize = const Size(400, 850);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [
        Locale('zh', 'CN'),
        Locale('zh', 'TW'),
        Locale('en', 'US'),
      ],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: LocalSearchPage(
        searchType: LocalSearchType.all,
        initialKeyword: 'fixture',
        dataSource: _StaticSource(results),
        coverResolver: _NoCoverResolver(),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 10));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );

  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;
  late Directory workspace;
  late List<String> originalSettings;
  late Directory root;
  var serial = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk-location129-');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    originalSettings = List.of(appdata.settings);
    appdata.settings[22] =
        (await Directory(p.join(workspace.path, 'dl')).create()).path;
    await File(p.join(appdata.settings[22], 'cover.png'))
        .writeAsBytes(image.encodePng(image.Image(width: 3, height: 2)));
    root = await Directory('${workspace.path}/${serial++}').create();
    setManagedDataRootOverride(root.path);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
  });

  tearDown(() async {
    resetTagTranslationsForTesting();
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } on FileSystemException {
      // Windows 进程仍可能持有 App.init 初始化的本次临时库。
    }
  });

  /// 写入/打开面板走真实异步：借 `runAsync` 推进真实事件循环，再有界 pump。
  Future<void> until(WidgetTester tester, bool Function() ready,
      {int maxRounds = 300, String? reason}) async {
    for (var i = 0; i < maxRounds && !ready(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    await tester.pump();
  }

  Future<void> ready(WidgetTester tester, String folder) async {
    await until(tester, () {
      final page = find.byType(LocalFavoritesFolder);
      if (page.evaluate().length != 1) return false;
      final current = tester.widget<LocalFavoritesFolder>(page);
      return current.folderName == folder && current.location?.busy == false;
    }, reason: '目标夹应完成滚动并消费本次请求');
    await tester.pumpAndSettle();
  }

  testWidgets('129：混合落点先消歧，跨夹循环不叠路由，返回保留搜索多选', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('甲');
      await manager.createFolder('乙');
      await manager.addComicsToFolders(['甲', '乙'], [_comic('1001')]);
      await manager.addComic('甲', _comic('1002'));
    });
    await _openPage(tester,
        results: [_match('1001', both: true), _match('1002')]);
    final search = tester.state(find.byType(LocalSearchPage));
    final tiles = find.byType(DownloadedComicTile);
    // 反向选择，仍按结果顺序从 1001 开始。
    await tester.longPress(tiles.at(1));
    await tester.pump();
    await tester.tap(tiles.first);
    await tester.pumpAndSettle();
    expect(find.text('已选择 2 个项目'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down).last);
    await tester.pumpAndSettle();
    expect(find.text('已下载列表'), findsOneWidget);
    await tester.tap(find.text('收藏夹列表'));
    await tester.pumpAndSettle();
    expect(find.text('甲'), findsOneWidget);
    await tester.tap(find.text('乙'));
    await ready(tester, '乙');
    expect(find.text('1/2'), findsOneWidget);
    final first =
        tester.widget<LocalFavoritesFolder>(find.byType(LocalFavoritesFolder));
    expect(first.location!.current.target, '1001');
    // 冷启动简繁表可能在进入夹页后才就绪，主动广播以固定时序。
    tagTranslationChanges.value++;
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await ready(tester, '甲');
    expect(find.text('2/2'), findsOneWidget);
    expect(first.location!.current.target, '1002');
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await ready(tester, '乙');
    expect(first.location!.current.target, '1001');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(LocalFavoritesFolder), findsNothing);
    expect(find.byType(SearchLocationLauncher), findsOneWidget);
    expect(tester.state(find.byType(LocalSearchPage)), same(search));
    expect(find.text('已选择 2 个项目'), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down).last);
    await ready(tester, '甲');
    expect(find.text('2/2'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester
        .tap(find.byKey(const ValueKey('local-search-selection-close')));
    await tester.pumpAndSettle();
    expect(find.text('fixture'), findsOneWidget);
    expect(
        tester.widget<DownloadedComicTile>(tiles.first).name, 'fixture 1001');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：单目标取消消歧不跳页，改选已失效结果可继续操作', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('甲');
      await manager.addComic('甲', _comic('2001'));
    });
    await _openPage(tester,
        results: [_match('2001', both: true), _match('2002')]);
    final tiles = find.byType(DownloadedComicTile);
    await tester.longPress(tiles.first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.my_location));
    await tester.pumpAndSettle();
    expect(find.text('已下载列表'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(LocalFavoritesFolder), findsNothing);
    expect(find.text('已选择 1 个项目'), findsOneWidget);

    await tester.tap(tiles.at(1));
    await tester.tap(tiles.first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.my_location));
    await tester.pumpAndSettle();
    expect(find.text('没有可定位的作品'), findsOneWidget);
    expect(find.byType(LocalFavoritesFolder), findsNothing);

    await tester.tap(tiles.first);
    await tester.tap(tiles.at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.my_location));
    await tester.pumpAndSettle();
    await tester.tap(find.text('收藏夹列表'));
    await ready(tester, '甲');
    expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('已选择 1 个项目'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：选下载副本后可切到收藏夹，单次返回搜索保留选择', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('甲');
      await manager.addComicsToFolders(['甲'], [_comic('3001'), _comic('3002')]);
    });
    final first = _match('3001', both: true);
    await _openPage(tester, results: [first, _match('3002')]);
    final tiles = find.byType(DownloadedComicTile);
    await tester.longPress(tiles.first);
    await tester.pump();
    await tester.tap(tiles.at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('已下载列表'));
    await tester.pump();
    final books = <DownloadedItem>[first.localItem!];
    StateController.find<DownloadPageLogic>()
      ..baseComics = books
      ..comics = books.toList()
      ..loading = false
      ..selected = [false]
      ..update();
    for (var i = 0; i < 14; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final download = tester.widget<DownloadPage>(find.byType(DownloadPage));
    expect(download.location!.current.downloadId, 'jm3001');
    expect(download.location!.busy, isFalse);
    expect(find.byKey(const ValueKey('download-card-jm3001')).hitTestable(),
        findsOneWidget);
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await ready(tester, '甲');
    expect(download.location!.current.target, '3002');
    expect(find.text('2/2'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(DownloadPage), findsNothing);
    expect(find.text('已选择 2 个项目'), findsOneWidget);
    expect(find.text('2/2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    // 夹页第一次等待真实 I/O 时会启动下载库的异步扫描，释放其 20 秒超时定时器。
    await tester.pump(const Duration(seconds: 21));
    expect(tester.takeException(), isNull);
  });
}
