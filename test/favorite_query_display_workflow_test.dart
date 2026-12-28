/// Final favorite display consumers. Pages, collections and Browse settings are
/// production widgets. Anonymous source transports return an explicit empty
/// fixture while recording raw source/query/page; no real account/site is used.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_search/online_search_page.dart';
import 'package:picakeep/pages/online_search/online_search_result_page.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

Future<void> _reveal(WidgetTester tester, Finder target) async {
  if (target.evaluate().isEmpty) {
    final scroll = find
        .byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down)
        .last;
    final state = tester.state<ScrollableState>(scroll);
    state.position.jumpTo(state.position.minScrollExtent);
    await tester.pumpAndSettle();
    for (var i = 0; i < 50 && target.evaluate().isEmpty; i++) {
      await tester.drag(scroll, const Offset(0, -160));
      await tester.pumpAndSettle();
    }
  }
  expect(target, findsOneWidget);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  expect(target.hitTestable(), findsOneWidget,
      reason: 'production favorite/setting action must be reachable');
  expect(tester.takeException(), isNull);
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await _reveal(tester, target);
  await tester.runAsync(() async {
    await tester.tap(target);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

Future<void> _wait(WidgetTester tester, bool Function() complete) async {
  for (var i = 0; i < 100 && !complete(); i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  expect(complete(), isTrue, reason: 'real persistence/query must finish');
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
}

Finder _favorite(String stored, {Finder? within}) {
  final key = find.byKey(ValueKey(('search-favorite', stored)));
  return within == null ? key : find.descendant(of: within, matching: key);
}

Future<void> _expectLabel(WidgetTester tester, String stored, String label,
    {Finder? within}) async {
  final row = _favorite(stored, within: within);
  await _reveal(tester, row);
  expect(find.descendant(of: row, matching: find.text(label)), findsOneWidget);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalPaths = PathProviderPlatform.instance;
  final originalAppdata = appdata;
  final originalSources = List<ComicSource>.of(ComicSource.sources);
  late Directory directory;
  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    directory = await Directory.systemTemp.createTemp('favorite_display_ui_');
    PathProviderPlatform.instance = _Paths(directory.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${directory.path}/app');
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    appdata = Appdata();
    // 18 计划：live 的版本章必须与盘面一致，否则普通提交会把 226 的空串写回盘
    // （「227 + 空章」阻断态）。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    appdata.settings[20] = '0';
    appdata.settings[25] = '1';
    // 18 计划真映射：漫画源派生槽旧 171 → 新 221；显示顺序旧 173 → 新 137。
    // 40 计划：本文件验 JM 收藏/搜索主链路，R18 默认关闭会隐藏 jm；默认关闭的
    // 反向断言由专门用例覆盖。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(defaultSearchSource: 'jm', r18SourcesVisible: true)
            .encode();
    appdata.settings[favoriteQueryDisplayOrderSettingIndex] =
        'type-content-source';
    ComicSource.sources.clear();
    setTagTranslationsForTesting({});
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(appdata.settings));
  });
  tearDown(() => resetTagTranslationsForTesting());
  tearDownAll(() async {
    await LogFileService.instance.dispose();
    PathProviderPlatform.instance = originalPaths;
    appdata = originalAppdata;
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    await directory.delete(recursive: true);
  });

  const author = 'むらさき*';
  const tagQuery = 'female:"full:color\$"';
  const legacy = 'bare search:quoted & # 内容';
  final longAuthor = List.filled(6, '長い作者の名前:内容').join();
  for (final viewport in [
    (name: 'phone', size: const Size(360, 800)),
    (name: 'landscape', size: const Size(640, 360)),
    (name: 'desktop', size: const Size(1280, 900))
  ]) {
    for (final brightness in Brightness.values) {
      for (final scale in [1.0, 2.0]) {
        testWidgets(
            '${viewport.name} ${brightness.name} ${scale}x '
            'production favorites fields/main/manage/Browse/raw replay',
            (tester) async {
          tester.view.physicalSize = viewport.size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final requests = <({String source, String raw, int page})>[];
          for (final key in ['jm', 'ehentai']) {
            ComicSource.sources.add(ComicSource.named(
                key: key,
                name: '$key anonymous transport fixture',
                requiresLogin: false,
                searchPageData:
                    SearchPageData(loadPage: (raw, page, option) async {
                  requests.add((source: key, raw: raw, page: page));
                  return const Res<List<BaseComic>>([], subData: 1);
                })));
          }
          await tester.runAsync(() async {
            await QueryCollections.addFavorite('jm', author,
                metadata: const FavoriteQueryMetadata(
                    kind: FavoriteQueryKind.author,
                    content: author,
                    namespace: '作者'));
            await QueryCollections.addFavorite('ehentai', tagQuery,
                metadata: const FavoriteQueryMetadata(
                    kind: FavoriteQueryKind.tag,
                    content: 'full:color',
                    namespace: 'female'));
            await QueryCollections.addFavorite('jm', legacy);
            await QueryCollections.addFavorite('jm', longAuthor,
                metadata: FavoriteQueryMetadata(
                    kind: FavoriteQueryKind.author, content: longAuthor));
            for (var i = 0; i < 10; i++) {
              await QueryCollections.addFavorite('jm', 'fixture-tail-$i');
            }
          });
          final originalOrder = appdata.favoriteTags.toList();
          final navigator = GlobalKey<NavigatorState>();
          await tester.pumpWidget(MaterialApp(
              navigatorKey: navigator,
              theme: ThemeData(brightness: brightness, useMaterial3: true),
              builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!),
              home: const OnlineSearchPage()));
          await tester.pumpAndSettle();
          expect(
              find.ancestor(
                  of: find.byKey(const ValueKey('online-search-input')),
                  matching: find.byType(AppBar)),
              findsOneWidget);
          final prepState = tester.state(find.byType(OnlineSearchPage));
          await _expectLabel(tester, 'jm:$author', '作者 - $author - jm');
          await _expectLabel(
              tester, 'ehentai:$tagQuery', '女性 - full:color - ehentai');
          await _expectLabel(tester, 'jm:$legacy', '搜索词 - $legacy - jm');
          await _expectLabel(tester, 'jm:$longAuthor', '作者 - $longAuthor - jm');
          expect(requests, isEmpty);

          // Preparation has no settings button. Harness navigation opens the
          // real Browse page, including the real selector and persistence; no
          // replica tile or manual notifier call participates in this test.
          for (final order in ['source-type-content', 'content-type-source']) {
            unawaited(navigator.currentState!.push<void>(MaterialPageRoute(
                builder: (_) => Scaffold(
                    body: SettingsPage(
                        initialPage: 0,
                        packageInfoLoader: () async => PackageInfo(
                            appName: 'UI fixture',
                            packageName: 'fixture',
                            version: '1',
                            buildNumber: '1'))))));
            await tester.pumpAndSettle();
            expect(find.text('在线浏览'), findsWidgets);
            await _tap(
                tester,
                find.byKey(
                    const ValueKey('favorite-query-display-order-setting')));
            await _tap(
                tester, find.byKey(ValueKey('favorite-query-order-$order')));
            await _wait(tester, () => appdata.settings[favoriteQueryDisplayOrderSettingIndex] == order);
            navigator.currentState!.popUntil((route) => route.isFirst);
            await tester.pumpAndSettle();
            expect(
                tester.state(find.byType(OnlineSearchPage)), same(prepState));
            await _expectLabel(
                tester,
                'jm:$author',
                order == 'source-type-content'
                    ? 'jm - 作者 - $author'
                    : '$author - 作者 - jm');
            expect(appdata.favoriteTags.toList(), originalOrder,
                reason: 'field order does not reorder or rewrite collections');
            expect(requests, isEmpty);
          }
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getStringList('settings')![favoriteQueryDisplayOrderSettingIndex],
          'content-type-source');
          expect(prefs.getStringList('favoriteTags'), originalOrder);
          await _tap(tester, _favorite('jm:$author'));
          await _wait(tester, () => requests.length == 1);
          expect(requests.single, (source: 'jm', raw: author, page: 1));
          expect(find.byType(OnlineSearchResultPage), findsOneWidget);
          expect(
              tester.widget<TextField>(find.byType(TextField)).controller!.text,
              author);
          await _tap(tester, find.byType(BackButton));
          await _tap(tester, find.text('管理全部收藏'));
          final manager = find.byType(AlertDialog);
          await _expectLabel(
              tester, 'jm:fixture-tail-9', 'fixture-tail-9 - 搜索词 - jm',
              within: manager);
          await _expectLabel(
              tester, 'ehentai:$tagQuery', 'full:color - 女性 - ehentai',
              within: manager);
          await _tap(tester, _favorite('ehentai:$tagQuery', within: manager));
          await _wait(tester, () => requests.length == 2);
          expect(requests.last, (source: 'ehentai', raw: tagQuery, page: 1));
          expect(
              tester.widget<TextField>(find.byType(TextField)).controller!.text,
              tagQuery);
          expect(appdata.favoriteTags.toList(), originalOrder);
          expect(QueryCollections.metadataFor('ehentai', tagQuery)!.content,
              'full:color');
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 50)));
          await tester.pump();
          expect(tester.takeException(), isNull);
        });
      }
    }
  }
}
