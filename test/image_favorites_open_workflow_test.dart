// 045 · 图片收藏本地漫画无法打开 —— Widget 层（点击分发）。
//
// 覆盖：resolver 注入后的 push / SnackBar / 异常兜底 / 错误占位页 / 阅读分发 /
// 页面级 smoke。所有用例都**不真正加载图片**：页面用 Placeholder 或空 urls 的
// 阅读数据替换。

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/pages/image_favorites.dart';
import 'package:picakeep/pages/image_favorites_open.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_loader;
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

ImageFavorite _image() {
  return ImageFavorite(
    'local_album-local_album::/tmp/a',
    '${Directory.systemTemp.path}${Platform.pathSeparator}wf-image-favorite.png',
    '标题 WF',
    1,
    2,
    const <String, dynamic>{
      'sourceKey': 'local_album',
      'downloadId': 'local_album::/tmp/a',
      'eps': <String>[],
    },
  );
}

Widget _host(Widget child) {
  return MaterialApp(
    navigatorKey: App.navigatorKey,
    home: Scaffold(body: child),
  );
}

class _StubReadingData extends ReadingData {
  int loadEpCalls = 0;

  @override
  String get title => 'stub title';

  @override
  String get id => 'stub-id';

  @override
  String get downloadId => 'stub-download';

  @override
  String get sourceKey => 'stub-source';

  @override
  ComicType get comicType => ComicType.other;

  @override
  bool get hasEp => false;

  @override
  Map<String, String>? get eps => null;

  @override
  FavoriteType get favoriteType => FavoriteType.jm;

  @override
  Future<List<String>> loadEp(int ep) async {
    loadEpCalls++;
    return const <String>[];
  }

  @override
  Future<List<String>> loadEpNetwork(int ep) async => const <String>[];

  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) async* {}
}

Future<void> _pumpFrames(WidgetTester tester, {int frames = 30}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Appdata previousAppdata;

  setUpAll(() async {
    if (Platform.isWindows) {
      sqlite_loader.open.overrideFor(
          sqlite_loader.OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    root = Directory.systemTemp.createTempSync('image_fav_wf_');
    App.dataPath = root.path;
    App.cachePath = '${root.path}${Platform.pathSeparator}cache';
    await Directory(App.cachePath).create(recursive: true);
    setManagedDataRootOverride(root.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    previousAppdata = appdata;
    appdata = Appdata();
    await HistoryManager().init();
  });

  tearDownAll(() async {
    HistoryManager().dispose();
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    appdata = previousAppdata;
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  setUp(() {
    App.mainNavigatorKey = null;
    debugImageFavoriteResolver = null;
  });

  tearDown(() {
    debugImageFavoriteResolver = null;
    App.mainNavigatorKey = null;
  });

  testWidgets('W01 点击 tile → push resolver 返回的页面', (tester) async {
    var calls = 0;
    debugImageFavoriteResolver = (image) async {
      calls++;
      return const ImageFavoriteOpenPage(_OpenPlaceholder.new,
          kind: 'local_album');
    };

    await tester.pumpWidget(_host(ImageFavoriteTile(_image(), () {})));
    await tester.tap(find.byType(ImageFavoriteTile));
    await tester.pump();
    await _pumpFrames(tester, frames: 30);

    expect(find.byKey(const Key('opened')), findsOneWidget);
    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('W02 不可用 → SnackBar 且不 push 阅读页', (tester) async {
    var calls = 0;
    debugImageFavoriteResolver = (image) async {
      calls++;
      return const ImageFavoriteOpenUnavailable('本地文件已不存在');
    };

    await tester.pumpWidget(_host(ImageFavoriteTile(_image(), () {})));
    await tester.tap(find.byType(ImageFavoriteTile));
    await _pumpFrames(tester, frames: 10);

    expect(find.text('本地文件已不存在'), findsOneWidget);
    expect(find.byType(ComicReadingPage), findsNothing);
    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('W03 resolver 抛异常 → 打开失败提示且无未捕获异常', (tester) async {
    var calls = 0;
    debugImageFavoriteResolver = (image) async {
      calls++;
      throw StateError('resolver boom');
    };

    await tester.pumpWidget(_host(ImageFavoriteTile(_image(), () {})));
    await tester.tap(find.byType(ImageFavoriteTile));
    await _pumpFrames(tester, frames: 10);

    expect(find.textContaining('打开失败'), findsOneWidget);
    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('W03b 页面 build 抛异常 → 错误占位页（不是 build 阶段 SnackBar）',
      (tester) async {
    var calls = 0;
    debugImageFavoriteResolver = (image) async {
      calls++;
      return ImageFavoriteOpenPage(
        () => throw StateError('build boom'),
        kind: 'local_library',
      );
    };

    await tester.pumpWidget(_host(ImageFavoriteTile(_image(), () {})));
    await tester.tap(find.byType(ImageFavoriteTile));
    await _pumpFrames(tester, frames: 40);

    expect(find.textContaining('打开失败'), findsOneWidget);
    expect(find.text('返回'), findsOneWidget);
    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('W04 阅读分发：push 的页面确实进入阅读数据 loadEp', (tester) async {
    final data = _StubReadingData();
    var calls = 0;
    debugImageFavoriteResolver = (image) async {
      calls++;
      return ImageFavoriteOpenPage(
        () => ComicReadingPage(data, 1, 1),
        kind: 'local_library',
      );
    };

    await tester.pumpWidget(_host(ImageFavoriteTile(_image(), () {})));
    await tester.tap(find.byType(ImageFavoriteTile));
    await _pumpFrames(tester, frames: 40);

    expect(find.byType(ComicReadingPage), findsOneWidget);
    expect(calls, 1);
    expect(data.loadEpCalls, greaterThanOrEqualTo(1));

    // 退出阅读器，释放 StateController/控制器。
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });

  testWidgets('W05 页面级 smoke：ImageFavoritesPage 能渲染 tile', (tester) async {
    final primary = sqlite3.openInMemory();
    final manager = HistoryManager.withDatabasesForTesting(primary);
    final savedCache = HistoryManager.cache;
    HistoryManager.cache = manager;
    appdata.settings[imageFavoritesLibraryViewSettingIndex] = 'local';

    try {
      ImageFavoriteManager.add(ImageFavorite(
        'local_album-local_album::/tmp/w05',
        '${root.path}${Platform.pathSeparator}w05.png',
        'W05 标题',
        1,
        2,
        const <String, dynamic>{
          'sourceKey': 'local_album',
          'downloadId': 'local_album::/tmp/w05',
          'eps': <String>[],
        },
      ));

      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        home: const ImageFavoritesPage(),
      ));
      await _pumpFrames(tester, frames: 10);

      expect(find.byType(ImageFavoriteTile), findsOneWidget);
      expect(find.text('W05 标题'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      HistoryManager.cache = savedCache;
      primary.dispose();
    }
  });
}

class _OpenPlaceholder extends StatelessWidget {
  const _OpenPlaceholder();

  @override
  Widget build(BuildContext context) => const Placeholder(key: Key('opened'));
}
