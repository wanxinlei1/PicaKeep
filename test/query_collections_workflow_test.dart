import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Failure injection must reach the same backend used by the legacy prefs API.
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/info_value_action.dart';
import 'package:picakeep/components/tag_actions.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_common/blocked_comic_placeholder.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';
import 'package:picakeep/pages/online_search/online_search_page.dart';

class _FailingPreferences extends InMemorySharedPreferencesStore {
  _FailingPreferences() : super.empty();
  String? failKey;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == failKey) {
      failKey = null;
      return false;
    }
    return super.setValue(type, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    appdata.favoriteTags = {};
    appdata.blockingKeyword = [];
    appdata.searchHistory = [];
    ComicSource.sources.clear();
    ComicSource.sources.add(ComicSource.named(
        key: 'custom_test',
        name: 'Anonymous fixture',
        requiresLogin: false,
        searchPageData: SearchPageData(
            loadPage: (kw, p, opt) async => const Res<List<BaseComic>>([]))));
  });
  test(
      'legacy identity split at first colon / aliases / unknown entries preserved',
      () async {
    appdata.favoriteTags = {
      'EHentai:artist:"sample:full color"',
      'ehentai:artist:"sample:full color"',
      'unknown:sample',
      'broken'
    };
    expect(QueryCollections.favorites.first.sourceKey, 'ehentai');
    expect(
        QueryCollections.favorites
            .where((query) => query.sourceKey == 'ehentai'),
        hasLength(1));
    expect(QueryCollections.favorites.first.rawQuery,
        'artist:"sample:full color"');
    expect(
        await QueryCollections.addFavorite(
            'ehentai', 'artist:"sample:full color"'),
        isFalse);
    await QueryCollections.addFavorite('custom_test', 'sample:more');
    await QueryCollections.removeFavorite('unknown:sample');
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('favoriteTags'), contains('broken'));
    expect(prefs.getStringList('favoriteTags'),
        contains('custom_test:sample:more'));
    await QueryCollections.removeFavorite('EHentai:artist:"sample:full color"');
    expect(
        appdata.favoriteTags.where(
            (stored) => FavoriteQuery.parse(stored).sourceKey == 'ehentai'),
        isEmpty);
  });
  test(
      'rapid history/favorite/block writes and writeData latest snapshots are serialized',
      () async {
    final futures = [
      QueryCollections.editHistory((v) => v.add('sample')),
      QueryCollections.addFavorite('custom_test', 'raw:value'),
      QueryCollections.addBlocking(' sample ; Another ; sample '),
      appdata.writeHistory()
    ];
    await Future.wait(futures);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('search'), ['sample']);
    expect(prefs.getStringList('favoriteTags'), ['custom_test:raw:value']);
    expect(prefs.getStringList('blockingKeyword'), ['sample', 'Another']);
    await QueryCollections.removeBlocking('sample');
    expect(appdata.blockingKeyword, ['Another']);
  });
  test(
      'failed store commit restores prefs cache, all imported keys and visible state',
      () async {
    final prefs = await SharedPreferences.getInstance();
    final store = _FailingPreferences();
    SharedPreferencesStorePlatform.instance = store;
    await QueryCollections.addFavorite('custom_test', 'old');
    await QueryCollections.addBlocking('kept');
    store.failKey = 'flutter.favoriteTags';
    await expectLater(
        QueryCollections.addFavorite('custom_test', 'new'), throwsStateError);
    expect(appdata.favoriteTags, {'custom_test:old'});
    expect(prefs.getStringList('favoriteTags'), ['custom_test:old']);
    store.failKey = 'flutter.blockingKeyword';
    await expectLater(
        QueryCollections.importSnapshot({
          'version': 1,
          'favoriteTags': ['custom_test:imported'],
          'blockingKeyword': ['imported']
        }),
        throwsStateError);
    await prefs.reload();
    expect(prefs.getStringList('favoriteTags'), ['custom_test:old']);
    expect(prefs.getStringList('blockingKeyword'), ['kept']);
    expect(appdata.blockingKeyword, ['kept']);
  });
  test(
      'global matching remains case sensitive, raw namespace first colon and translation independent of display',
      () {
    const comic = CustomComic('Sample Title', '', '', 'book',
        ['artist:full:color'], 'sample description', 'custom_test');
    expect(findBlockingKeyword(comic, keywords: ['sample']), 'sample');
    expect(findBlockingKeyword(comic, keywords: ['Sample']), 'Sample');
    expect(findBlockingKeyword(comic, keywords: ['SAMPLE']), isNull);
    expect(findBlockingKeyword(comic, keywords: ['full:color']), 'full:color');
    expect(findBlockingKeyword(comic, keywords: ['color']), isNull);
  });
  testWidgets(
      'true tag long press uses raw clipboard; ordinary metadata retains direct copy',
      (tester) async {
    String? copied;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Column(children: [
      TagAction(
          data: const TagActionData(
              sourceKey: 'custom_test',
              rawTag: 'full color',
              rawQuery: 'full color',
              displayText: '译名'),
          onTap: () {},
          child: const Text('译名')),
      const InfoValueAction(
          data: InfoValueData(displayText: 'ID value'), child: Text('ID value'))
    ]))));
    await tester.longPress(find.text('译名'));
    await tester.pumpAndSettle();
    expect(find.text('复制原文'), findsOneWidget);
    await tester.tap(find.text('复制原文'));
    await tester.pumpAndSettle();
    expect(copied, 'full color');
    await tester.longPress(find.text('ID value'));
    await tester.pumpAndSettle();
    expect(copied, 'ID value');
    expect(find.text('全局屏蔽'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
  testWidgets(
      'blocked placeholder exposes no original image/text and add/remove persists',
      (tester) async {
    await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: BlockedComicPlaceholder())));
    expect(find.byType(Image), findsNothing);
    expect(find.text('已屏蔽'), findsOneWidget);
    await tester.runAsync(() async {
      await QueryCollections.addBlocking('neutral');
      await QueryCollections.removeBlocking('neutral');
      expect(
          (await SharedPreferences.getInstance())
              .getStringList('blockingKeyword'),
          isEmpty);
    });
  });
  testWidgets(
      'history collection chooses explicit source without visible extra buttons',
      (tester) async {
    appdata.searchHistory = ['history sample'];
    await tester.pumpWidget(const MaterialApp(home: OnlineSearchPage()));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.byKey(const ValueKey('online-search-input')), 'raw sample');
    expect(find.text('收藏当前搜索词'), findsNothing);
    expect(find.byTooltip('历史操作'), findsNothing);
    expect(appdata.favoriteTags, isEmpty);
    await tester.longPress(find.text('history sample'));
    await tester.pumpAndSettle();
    expect(find.text('收藏到指定源'), findsOneWidget);
    await tester.tap(find.text('收藏到指定源'));
    await tester.pumpAndSettle();
    expect(find.text('收藏搜索词到指定源'), findsOneWidget);
    await tester.tap(find.text('收藏'));
    await tester.pumpAndSettle();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pumpAndSettle();
    expect(appdata.favoriteTags, contains('custom_test:history sample'));
    expect(appdata.searchHistory, ['history sample']);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  });
}
