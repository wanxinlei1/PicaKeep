/// 44 号计划 S3（P0）定向验收：收藏页提示必须走 Overlay 轻提示。
///
/// ## 覆盖什么
/// 1. 主收藏 tab 的 `ComicsPageView`（**生产上没有 Scaffold**）：
///    `OpenFavoriteComicHelper.notify` 的提示出现在当前页 Overlay，且不产生
///    `SnackBar`（回归「提示串到已下载页」的根通道）。
/// 2. 本地搜索进入的 `LocalFavoritesFolder` 路由（自带 Scaffold）：
///    `notify` 同样走 Overlay、在本路由可见（MF-1 防退化）。
/// 3. 无任何宿主绑定时 `notify` 静默：不抛断言、不向根 `ScaffoldMessenger` 入队。
/// 4. `clearFeedbackContext` 的 `identical` 语义：只清理自己那一个宿主。
///
/// 环境照抄 `test/favorite_export_entries_test.dart`：真实 `LocalFavoritesManager`
/// （隔离临时根 + 真实 sqlite）+ 真实页面。首屏异步统一用 `_until` + `_flush`。
library;

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 未知来源（9999）：页面只做本地展示，不触达任何真实网络。
FavoriteItem _item(String target) => FavoriteItem(
      target: target,
      name: '收藏条目 $target',
      coverPath: '',
      author: '',
      type: const FavoriteType(9999),
      tags: const <String>[],
    );

Future<void> _flush(WidgetTester tester, [int count = 1]) async {
  for (var i = 0; i < count; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump(const Duration(milliseconds: 20));
  }
}

Future<void> _until(
    WidgetTester tester, bool Function() ready, String reason) async {
  for (var i = 0; i < 350 && !ready(); i++) {
    await _flush(tester);
  }
  expect(ready(), isTrue, reason: reason);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
    );
  }

  final manager = LocalFavoritesManager();
  final oldPaths = PathProviderPlatform.instance;
  late Directory workspace;
  late Directory root;
  late Directory downloadRoot;
  late List<String> settings;

  setUpAll(() async {
    workspace =
        await Directory.systemTemp.createTemp('pk44_notify_workspace_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    await ComicSource.init();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = oldPaths;
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } on FileSystemException {
      // ignore: avoid_print
      print('[44-S3] workspace 仍被 App 单例占用，跳过删除：${workspace.path}');
    }
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    settings = List<String>.of(appdata.settings);
    appdata.settings[50] = 'en';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '{}';
    appdata.settings[pixivDownloadDirSettingIndex] = '';
    root = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    downloadRoot = await Directory(p.join(workspace.path, 'dl')).create();
    appdata.settings[22] = downloadRoot.path;
    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await LocalFavoriteGroupService.instance.debugReset();
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('t');
    await manager.addComic('t', _item('1472970'));
  });

  tearDown(() async {
    // 顺序是硬约束：先让组服务 settle 在飞操作并关库，再关 legacy 句柄。
    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    OpenFavoriteComicHelper.feedbackContext = null;
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
    setManagedDataRootOverride(null);
    appdata.settings
      ..clear()
      ..addAll(settings);
    if (await root.exists()) await root.delete(recursive: true);
  });

  testWidgets('收藏 tab（无 Scaffold）notify 走 Overlay 轻提示，不产生 SnackBar',
      (tester) async {
    final selected = <FavoriteItem>[];
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      // 刻意**不套 Scaffold**：生产收藏 tab 就没有 Scaffold（但有 Material 层）。
      home: Material(
        child: ComicsPageView(folder: 't', selectedComics: selected),
      ),
    ));
    await _until(tester,
        () => find.text('收藏条目 1472970').evaluate().isNotEmpty, '收藏条目应真实渲染');

    OpenFavoriteComicHelper.notify('测试提示');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('测试提示'), findsOneWidget,
        reason: '提示必须作为 Overlay 轻提示出现在收藏页');
    expect(find.byType(SnackBar), findsNothing,
        reason: '收藏 tab 无 Scaffold，不能再走 SnackBar 通道');
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('夹详情路由（自带 Scaffold）notify 同样走 Overlay', (tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      home: const LocalFavoritesFolder(folderName: 't'),
    ));
    await _until(tester,
        () => find.text('收藏条目 1472970').evaluate().isNotEmpty, '夹详情条目应真实渲染');

    OpenFavoriteComicHelper.notify('夹内提示');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('夹内提示'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('无宿主绑定：notify 静默，不抛断言、不向根 messenger 入队',
      (tester) async {
    OpenFavoriteComicHelper.feedbackContext = null;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      home: const Scaffold(body: SizedBox()),
    ));

    OpenFavoriteComicHelper.notify('无宿主提示');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('无宿主提示'), findsNothing);
    expect(find.byType(SnackBar), findsNothing,
        reason: '无绑定时必须静默，绝不回退根 ScaffoldMessenger');
    expect(tester.takeException(), isNull);
  });

  testWidgets('clearFeedbackContext 只清理自己绑定的宿主', (tester) async {
    late BuildContext first;
    late BuildContext second;
    await tester.pumpWidget(MaterialApp(
      home: Column(children: [
        Builder(builder: (context) {
          first = context;
          return const SizedBox();
        }),
        Builder(builder: (context) {
          second = context;
          return const SizedBox();
        }),
      ]),
    ));

    OpenFavoriteComicHelper.bindFeedbackContext(first);
    OpenFavoriteComicHelper.bindFeedbackContext(second);
    OpenFavoriteComicHelper.clearFeedbackContext(first);
    expect(OpenFavoriteComicHelper.feedbackContext, same(second),
        reason: 'A 路由清理不能误清 B 路由后绑定的 context');
    OpenFavoriteComicHelper.clearFeedbackContext(second);
    expect(OpenFavoriteComicHelper.feedbackContext, isNull);
  });
}
