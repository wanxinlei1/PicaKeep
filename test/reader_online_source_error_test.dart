// 64 号计划 P1-1：在线源阅读页抓图失败复用统一中文映射。
//
// `ReadingData.loadEpNetwork` 失败抛 `OnlineComicLoadException`，阅读页 catch 后
// 用 `sourceKey` + 异常元信息构造 `describeOnlineSourceError`，错误视图必须显示
// 中文标题/正文 + 重试，原始英文（或网络层 hint）只进诊断详情与日志，不裸奔。

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart' as sqlite_loader;

import 'support/cover_lifecycle_fixture.dart';

/// nhentai 在线阅读数据桩：`loadEpNetwork` 直接抛出指定异常。
class _ThrowingNhentaiReadingData extends ReadingData {
  _ThrowingNhentaiReadingData(this.error);

  final Object error;
  int loadCalls = 0;

  @override
  String get title => '在线失败作品';

  @override
  String get id => '12345';

  @override
  String get downloadId => 'nhentai12345';

  @override
  String get sourceKey => 'nhentai';

  @override
  ComicType get comicType => ComicType.nhentai;

  @override
  bool get hasEp => false;

  @override
  Map<String, String>? get eps => null;

  @override
  FavoriteType get favoriteType => FavoriteType.nhentai;

  @override
  Future<List<String>> loadEpNetwork(int ep) async {
    loadCalls++;
    throw error;
  }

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
    root = Directory.systemTemp.createTempSync('reader_online_error_');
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
      theme:
          ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.blue)),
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

  testWidgets('401 登录失败 → 中文「需要登录」+ 重试，不裸显英文', (tester) async {
    final data = _ThrowingNhentaiReadingData(
      const OnlineComicLoadException(
        message: 'Login expired: Invalid Status Code: 401.',
        errorCode: ResErrorCode.loginRequired,
        statusCode: 401,
      ),
    );

    final logic = await pumpReader(tester, data);

    expect(find.textContaining('需要登录'), findsOneWidget);
    expect(find.textContaining('请重新登录后再打开'), findsOneWidget);
    expect(find.textContaining('Login expired'), findsNothing);
    expect(find.textContaining('Invalid Status Code'), findsNothing);
    expect(find.textContaining('需要登录已失效'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('未知错误'), findsNothing);
    expect(logic.errorMessage, contains('需要登录'));
    expect(logic.urls, isEmpty);
    expect(tester.takeException(), isNull);

    await closeReader(tester);
  });

  testWidgets('年龄门 hint → 中文「需要年龄确认」，不把 hint 原文当正文', (tester) async {
    final data = _ThrowingNhentaiReadingData(
      const OnlineComicLoadException(
        message: OnlineSourceErrorHints.nhentaiAgeGate,
        errorCode: ResErrorCode.parse,
        statusCode: 200,
      ),
    );

    final logic = await pumpReader(tester, data);

    expect(find.textContaining('需要年龄确认'), findsOneWidget);
    expect(find.textContaining('age_verified'), findsNothing);
    expect(find.text('重试'), findsOneWidget);
    expect(logic.errorMessage, contains('需要年龄确认'));
    expect(tester.takeException(), isNull);

    await closeReader(tester);
  });
}
