/// 2026-12-19 真机反馈修复（复审补测）：本地搜索页多选「收藏到本地」改用
/// 与本地收藏「复制到收藏夹」同一底部面板（`showLocalFolderCopySheet`）。
///
/// 这里只补**本轮改动**的页面级正向断言（原 `local_search_*` 3 文件 60 条不含
/// 收藏提交链）：
/// 1. 点快捷收藏 → 打开底部面板（BottomSheet + Checkbox + 新建收藏夹入口），
///    不再是旧 `AlertDialog`；选夹提交 → 真实写库、`allCompleted` 退出选择态；
/// 2. 取消（点遮罩）→ 不写库、不退出选择态。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/pages/local_search_page.dart';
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

class _SelectionDownloadedItem extends DownloadedItem {
  _SelectionDownloadedItem(this.id, this.name);

  @override
  final String id;

  @override
  final String name;

  @override
  DownloadType get type => DownloadType.ehentai;

  @override
  String get subTitle => 'Author';

  @override
  List<String> get eps => const ['1'];

  @override
  List<int> get downloadedEps => const [1];

  @override
  double? comicSize = 12.0;

  @override
  List<String> get tags => const ['female:fox girl'];

  /// 给一个非空封面路径：`_favoriteCoverPathFor` 会直接采用它，不触发
  /// `DownloadManager().getCover()`（后者依赖 `DownloadManager.init()` 的下载
  /// 路径；本测试只关心收藏面板，不初始化下载管理器）。
  @override
  String? get localCoverPath => '/offline/cover-$id.png';

  @override
  Map<String, dynamic> toJson() =>
      <String, dynamic>{'id': id, 'name': name, 'tags': tags};

  @override
  Widget createReadingPage({int? ep, int? page}) => const SizedBox.shrink();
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

LocalSearchResult _downloadResult(String title) => LocalSearchResult(
      title: title,
      author: 'Author',
      sourceLabel: '本地',
      tags: const [],
      downloadItem: _SelectionDownloadedItem('download-$title', title),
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
  late Directory root;
  var serial = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk-local-search-localfav-');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  setUp(() async {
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
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  /// 写入/打开面板走真实异步：借 `runAsync` 推进真实事件循环，再有界 pump。
  Future<void> until(WidgetTester tester, bool Function() ready,
      {int maxRounds = 300, String? reason}) async {
    for (var i = 0; i < maxRounds && !ready(); i++) {
      await tester
          .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason ?? '等待条件未达成');
    await tester.pump();
  }

  Future<void> tapFavoriteAndWaitSheet(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('local-search-appbar-favorite')));
    await until(tester, () => find.byType(BottomSheet).evaluate().isNotEmpty,
        reason: '点快捷收藏必须打开与本地收藏「复制到收藏夹」同一底部面板');
    await tester.pumpAndSettle();
  }

  testWidgets('多选收藏：打开新底部面板（Checkbox + 新建夹入口）→ 写库并退出选择态',
      (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    await _openPage(tester, results: [_downloadResult('A'), _downloadResult('B')]);
    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pump();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pump();
    expect(find.text('已选择 2 个项目'), findsOneWidget);

    await tapFavoriteAndWaitSheet(tester);
    expect(find.byType(AlertDialog), findsNothing, reason: '旧单选圆圈对话框不再使用');
    expect(find.text('收藏到本地'), findsOneWidget);
    expect(find.text('分享到广场'), findsOneWidget);
    expect(find.byType(Checkbox), findsWidgets,
        reason: '文件夹行尾 Checkbox（多选目标）');
    expect(find.text('新收藏夹名称'), findsOneWidget, reason: '可新建收藏夹');
    expect(find.text('添加到 0 个收藏夹'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('copy-target-A')));
    await tester.pumpAndSettle();
    expect(find.text('添加到 1 个收藏夹'), findsOneWidget);
    await tester.tap(find.text('添加到 1 个收藏夹'));
    await until(tester, () => find.byType(BottomSheet).evaluate().isEmpty,
        reason: '提交必须真实落盘后才关闭面板');
    await tester.pumpAndSettle();

    final saved = manager.getAllComics('A');
    expect(saved.length, 2, reason: '2 本已下载条目收藏进 A');
    expect(find.text('已选择 2 个项目'), findsNothing,
        reason: 'allCompleted 后退出多选态');
    expect(find.text('已添加 2 本到「A」'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('取消（点遮罩）：不写库、不退出选择态，可再次打开', (tester) async {
    await tester.runAsync(() => manager.createFolder('A'));
    await _openPage(tester, results: [_downloadResult('A')]);
    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pump();
    expect(find.text('已选择 1 个项目'), findsOneWidget);

    await tapFavoriteAndWaitSheet(tester);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(find.byType(BottomSheet), findsNothing);
    expect(manager.getAllComics('A'), isEmpty, reason: '取消不得写库');
    expect(find.text('已选择 1 个项目'), findsOneWidget, reason: '取消不改选择态');

    // 快照仍在：再次打开仍能选夹提交。
    await tapFavoriteAndWaitSheet(tester);
    await tester.tap(find.byKey(const ValueKey<String>('copy-target-A')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加到 1 个收藏夹'));
    await until(tester, () => find.byType(BottomSheet).evaluate().isEmpty,
        reason: '提交必须真实落盘后才关闭面板');
    await tester.pumpAndSettle();
    expect(manager.getAllComics('A').length, 1);
    expect(find.text('已选择 1 个项目'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
