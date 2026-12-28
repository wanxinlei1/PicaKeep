// 045 · 阅读器空页列表的明确文案。
//
// 覆盖两种空页来源：
//  - 本地路径阅读数据（downloadId 以 local_ 开头）→ 本地文件提示；
//  - 在线阅读桩（downloadId 非 local_）→ 在线页面提示。
// 断言不再显示「未知错误」，且 errorMessage 已被具体文案填充。

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_loader;

import 'support/cover_lifecycle_fixture.dart';

class _OnlineEmptyReadingData extends ReadingData {
  @override
  String get title => '在线空页';

  @override
  String get id => 'jm-1';

  @override
  String get downloadId => 'jm1';

  @override
  String get sourceKey => 'jm';

  @override
  ComicType get comicType => ComicType.jm;

  @override
  bool get hasEp => false;

  @override
  Map<String, String>? get eps => null;

  @override
  FavoriteType get favoriteType => FavoriteType.jm;

  @override
  Future<List<String>> loadEpNetwork(int ep) async => const <String>[];

  @override
  Stream<List<int>> loadImageNetwork(int ep, int page, String url) async* {}
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() condition,
    {int limit = 200}) async {
  for (var i = 0; i < limit; i++) {
    if (condition()) return;
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(condition(), isTrue);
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
    root = Directory.systemTemp.createTempSync('reader_empty_ep_');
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

  Future<ComicReadingPageLogic> pumpReader(
      WidgetTester tester, ReadingData data) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: ComicReadingPage(data, 1, 1),
      theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue)),
    ));
    final logic = StateController.find<ComicReadingPageLogic>();
    await _pumpUntil(tester, () => !logic.isLoading);
    await tester.pump();
    return logic;
  }

  Future<void> closeReader(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  }

  testWidgets('本地路径阅读数据空页 → 本地文件提示，不再「未知错误」', (tester) async {
    final data = LocalPathReadingData(
      title: '本地空页',
      id: 'local_album::x',
      downloadId: 'local_album::x',
      sourceKey: 'local_album',
      directoryPath: '',
      hasEp: false,
      comicType: ComicType.other,
      episodeFiles: const <int, List<String>>{},
      downloadedEpisodeIndexes: const <int>[],
    );

    final logic = await pumpReader(tester, data);

    expect(find.text('未知错误'), findsNothing);
    expect(
      find.textContaining('本地文件可能已被移动或删除'),
      findsOneWidget,
    );
    expect(logic.errorMessage, isNotNull);
    expect(logic.errorMessage, contains('本地'));
    expect(tester.takeException(), isNull);

    await closeReader(tester);
  });

  testWidgets('在线阅读桩空页 → 在线页面提示，不再「未知错误」', (tester) async {
    final data = _OnlineEmptyReadingData();

    final logic = await pumpReader(tester, data);

    expect(find.text('未知错误'), findsNothing);
    expect(
      find.textContaining('在线页面可能已下架或不可用'),
      findsOneWidget,
    );
    expect(logic.errorMessage, isNotNull);
    expect(logic.errorMessage, contains('在线'));
    expect(tester.takeException(), isNull);

    await closeReader(tester);
  });
}
