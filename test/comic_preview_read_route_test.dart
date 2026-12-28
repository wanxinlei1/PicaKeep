import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/app_page_route.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/pages/online_comic/eh_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationCachePath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _Observer extends NavigatorObserver {
  AppPageRoute<dynamic>? pushed;
  @override
  void didPush(Route route, Route? previous) {
    if (route is AppPageRoute) pushed = route;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final paths = PathProviderPlatform.instance;
  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    root = await Directory.systemTemp.createTemp('pk065_read_');
    PathProviderPlatform.instance = _Paths(root.path);
    await App.init(dataPathOverride: '${root.path}/app');
    await HistoryManager().init();
  });
  tearDownAll(() async {
    HistoryManager().dispose();
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    await root.delete(recursive: true);
  });
  testWidgets(
      'production EH/NH preview route uses exact one-based target and chapter one despite old history',
      (tester) async {
    late BuildContext context;
    final observer = _Observer();
    await tester.pumpWidget(MaterialApp(
        navigatorObservers: [observer],
        home: Builder(builder: (c) {
          context = c;
          return const Scaffold();
        })));
    final gallery = Gallery(
        'Neutral',
        'manga',
        '',
        '',
        0,
        null,
        '',
        {},
        [],
        {},
        false,
        'https://exhentai.org/g/6501/token/',
        '43',
        20,
        [],
        'jpg',
        100,
        null);
    final comic = NhentaiComic(
        '6502',
        'Neutral',
        '',
        '',
        {
          'Pages': ['43']
        },
        false,
        [],
        [],
        '');
    await tester.runAsync(() async {
      await History.ensureForLocalRead(
          target: gallery.link,
          type: HistoryType.ehentai,
          title: 'Old',
          subtitle: '',
          cover: '');
      await const EhentaiComicPageV2('https://exhentai.org/g/6501/token/')
          .readPreviewPage(context, gallery, 41);
    });
    final eh = observer.pushed!.builder(context) as ComicReadingPage;
    expect(eh.initialPage, 41);
    expect(eh.initialEp, 1);
    expect(eh.readingData.id, gallery.link);
    // Inspect construction, then remove route before it can resolve any originals.
    Navigator.of(context).removeRoute(observer.pushed!);
    await tester.runAsync(() async {
      await const NhentaiComicPageV2('6502')
          .readPreviewPage(context, comic, 43);
    });
    final nh = observer.pushed!.builder(context) as ComicReadingPage;
    expect(nh.initialPage, 43);
    expect(nh.initialEp, 1);
    expect(nh.readingData.id, '6502');
    Navigator.of(context).removeRoute(observer.pushed!);
    observer.pushed = null;
    await tester.runAsync(() async {
      await const NhentaiComicPageV2('6502')
          .readPreviewPage(context, comic, 44);
    });
    expect(observer.pushed, isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
