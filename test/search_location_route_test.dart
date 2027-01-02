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
import 'package:picakeep/components/operation_queue_feedback/operation_queue_highlight.dart';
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
  String? favoriteFolder,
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
        searchType: favoriteFolder != null
            ? LocalSearchType.favoritesOnly
            : LocalSearchType.all,
        favoriteFolder: favoriteFolder,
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

  testWidgets('129：目标页打开期间广播不清空搜索多选，且失效后安全退栈无空白页', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('甲');
      await manager.addComic('甲', _comic('4001'));
    });
    await _openPage(tester, results: [_match('4001')]);
    final tiles = find.byType(DownloadedComicTile);
    await tester.longPress(tiles.first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.my_location));
    await ready(tester, '甲');
    // 广播不应清空栈底搜索页的选择；删除前夹页仍正常展示目标条目。
    App.localDataVersion.value++;
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();
    expect(find.text('fixture 4001'), findsOneWidget);

    final session = tester
        .widget<LocalFavoritesFolder>(find.byType(LocalFavoritesFolder))
        .location!;
    await tester.runAsync(() async {
      await manager.deleteComic('甲', _comic('4001'));
    });
    // deleteComicAsync 只发快照与 allFoldersStream，不 bump App.localDataVersion；
    // 删除落库后显式触发一次本地数据广播，让夹页以新 _loadRequest 确定性重读为空。
    App.localDataVersion.value++;
    await until(
      tester,
      () => find.text('暂无漫画').evaluate().isNotEmpty,
      reason: '删除唯一条目后夹页应刷新为空',
    );
    session.step(1);
    await until(
      tester,
      () => find.byType(LocalFavoritesFolder).evaluate().isEmpty,
      reason: '唯一目标被删除后应安全退栈回搜索页',
    );
    await tester.pumpAndSettle();
    expect(find.byType(LocalSearchPage), findsOneWidget);
    expect(find.text('已选择 1 个项目'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 21));
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：Komiic 等价 typeKey 跨夹匹配高亮，空夹仍保留定位导航', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('空夹');
      await manager.createFolder('有书');
      await manager.addComic(
        '有书',
        FavoriteItem(
          target: '9001',
          name: 'Komiic 作品',
          coverPath: '',
          author: '',
          type: FavoriteType.komiic,
          tags: const [],
        ),
      );
    });
    final session = SearchLocationSession([
      SearchLocationTarget.favorite('空夹', 'Komiic'.hashCode, 'missing'),
      SearchLocationTarget.favorite('有书', 'Komiic'.hashCode, '9001'),
      SearchLocationTarget.favorite('空夹', 'Komiic'.hashCode, 'second'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: ListenableBuilder(
            listenable: session,
            builder: (context, _) {
              final folder = session.length > 0 && session.index >= 0
                  ? session.current.folder!
                  : '空夹';
              return LocalFavoritesFolder(
                key: ValueKey(folder),
                folderName: folder,
                location: session,
              );
            },
          ),
        ),
      ),
    );
    // 先直接进入有书夹验证 legacy hash 命中与减弱动画不闪烁。
    session.step(1);
    await until(tester, () => session.length == 2 && !session.busy,
        reason: '空夹缺失项应跳过并定位到有书夹');
    await tester.pumpAndSettle();
    final folder =
        tester.widget<LocalFavoritesFolder>(find.byType(LocalFavoritesFolder));
    expect(folder.folderName, '有书');
    expect(find.byType(SearchLocationNavigation), findsOneWidget);
    final highlights = tester.widgetList<OperationQueueItemHighlight>(
      find.byType(OperationQueueItemHighlight),
    );
    for (final h in highlights) {
      expect(h.controller.activeKey, isNull);
    }
    session.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 21));
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：空夹本身也显示 SearchLocationNavigation', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('空夹A');
      await manager.createFolder('有书B');
    });
    final session = SearchLocationSession(const [
      SearchLocationTarget.favorite('空夹A', 2, 'x1'),
      SearchLocationTarget.favorite('有书B', 2, 'x2'),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: LocalFavoritesFolder(folderName: '空夹A', location: session),
      ),
    );
    await until(
      tester,
      () => find.text('暂无漫画').evaluate().isNotEmpty,
      reason: '空夹加载完成',
    );
    await tester.pumpAndSettle();
    expect(find.byType(SearchLocationNavigation), findsOneWidget);
    session.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 21));
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：单夹搜索遇 both 条目时收藏分支只认当前夹', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('甲');
      await manager.createFolder('乙');
      await manager.addComicsToFolders(['甲', '乙'], [_comic('5001')]);
    });
    await _openPage(
      tester,
      favoriteFolder: '甲',
      results: [_match('5001', both: true)],
    );
    await tester.longPress(find.byType(DownloadedComicTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.my_location));
    await tester.pumpAndSettle();
    expect(find.text('已下载列表'), findsOneWidget);
    expect(find.text('收藏夹列表'), findsOneWidget);
    await tester.tap(find.text('收藏夹列表'));
    await ready(tester, '甲');
    expect(find.text('乙'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 21));
    expect(tester.takeException(), isNull);
  });

  testWidgets('129：嵌套返回栈 D→C→B→A 保留各层现场且隔离外层 n/N', (tester) async {
    await tester.runAsync(() async {
      await manager.createFolder('甲');
      await manager.createFolder('乙');
      await manager.addComicsToFolders(['甲'], [_comic('6001'), _comic('6002')]);
      await manager.addComicsToFolders(['乙'], [_comic('6003')]);
    });
    await _openPage(tester, results: [_match('6001'), _match('6002')]);
    final searchA = tester.state(find.byType(LocalSearchPage));
    final tilesA = find.byType(DownloadedComicTile);
    await tester.longPress(tilesA.first);
    await tester.pump();
    await tester.tap(tilesA.at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_down).last);
    await ready(tester, '甲');
    expect(find.text('1/2'), findsOneWidget);

    // 从目标夹 B 主动打开新的 LocalSearchPage C（通过顶栏搜索按钮）。
    await tester.tap(find.byIcon(Icons.search));
    await tester.pumpAndSettle();
    expect(find.byType(LocalSearchPage), findsOneWidget);
    final searchC = tester.state(find.byType(LocalSearchPage));
    expect(searchC, isNot(same(searchA)));
    await tester.enterText(find.byType(TextField), 'fixture');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await until(
      tester,
      () => find.byType(DownloadedComicTile).evaluate().isNotEmpty,
      reason: '夹内搜索 C 返回结果',
    );
    await tester.pumpAndSettle();
    await tester.longPress(find.byType(DownloadedComicTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.my_location));
    await ready(tester, '甲');

    // D → C（C 保留多选，先退多选再弹 C）→ B → A
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(LocalSearchPage)), same(searchC));
    expect(find.text('已选择 1 个项目'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('已选择 1 个项目'), findsNothing);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(LocalFavoritesFolder), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(LocalSearchPage)), same(searchA));
    expect(find.text('已选择 2 个项目'), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 21));
    expect(tester.takeException(), isNull);
  });
}
