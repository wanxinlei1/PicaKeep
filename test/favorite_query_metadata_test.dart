import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqlite3/open.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/tag_actions.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/network/jm_network/jm_network.dart';
import 'package:picakeep/pages/online_comic/jm_comic_page_v2.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_components.dart';
import 'package:picakeep/pages/settings/favorite_query_display_setting.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

class _FailStore extends InMemorySharedPreferencesStore {
  _FailStore() : super.empty();
  String? failKey;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (failKey == key) {
      failKey = null;
      return false;
    }
    return super.setValue(type, key, value);
  }
}

Future<void> _wait(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 30));
  }
  expect(done(), isTrue);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalPaths = PathProviderPlatform.instance;
  final originalStore = SharedPreferencesStorePlatform.instance;
  final originalAppdata = appdata;
  final sources = List<ComicSource>.of(ComicSource.sources);
  late Directory directory;
  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    directory =
        await Directory.systemTemp.createTemp('favorite_query_metadata_');
    PathProviderPlatform.instance = _Paths(directory.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${directory.path}/app');
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    appdata = Appdata();
    // 18 计划：live/盘面都必须是当前布局（227 + 226 当前章）；否则设置页普通
    // 保存把 226 的空串写回盘，随后的冷读会命中「227 + 空章」阻断态。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    ComicSource.sources.clear();
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(appdata.settings));
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    SharedPreferencesStorePlatform.instance = originalStore;
    appdata = originalAppdata;
    ComicSource.sources
      ..clear()
      ..addAll(sources);
    await directory.delete(recursive: true);
  });

  test(
      'field order formats known facts and legacy fallback without rewriting raw identities',
      () async {
    const raw = 'むらさき*';
    const author = FavoriteQueryMetadata(
        kind: FavoriteQueryKind.author, content: raw, namespace: '作者');
    appdata.favoriteTags = {
      'JMComic:$raw',
      'EHentai:artist:"full:color"',
      'broken'
    };
    final before = List.of(appdata.favoriteTags);
    expect(await QueryCollections.addFavorite('jm', raw, metadata: author),
        isFalse);
    expect(appdata.favoriteTags.toList(), before);
    final query = QueryCollections.favorites.first;
    expect(FavoriteQueryDisplayOrder.typeContentSource.format(query),
        '作者 - むらさき* - jm');
    expect(FavoriteQueryDisplayOrder.contentTypeSource.format(query),
        'むらさき* - 作者 - jm');
    expect(FavoriteQueryDisplayOrder.sourceTypeContent.format(query),
        'jm - 作者 - むらさき*');
    expect(FavoriteQueryDisplayOrder.fromSettings(const []),
        FavoriteQueryDisplayOrder.typeContentSource);
    expect(FavoriteQueryDisplayOrder.fromValue('bad'),
        FavoriteQueryDisplayOrder.typeContentSource);
    expect(
        FavoriteQueryDisplayOrder.typeContentSource
            .format(QueryCollections.favorites[1]),
        '搜索词 - artist:"full:color" - ehentai');
    expect(
        FavoriteQueryDisplayOrder.typeContentSource
            .format(QueryCollections.favorites.last),
        '搜索词 - broken - 未知来源');
    await QueryCollections.addFavorite('jm', ' raw:Case *  ');
    expect(QueryCollections.favorites.last.rawQuery, ' raw:Case *  ');
    expect(appdata.favoriteTags.toList().take(3), before);
  });

  test(
      'metadata reloads and v2 backup merges while v1 preserves typed facts; remove and clear prune atomically',
      () async {
    const raw = 'full:color';
    const facts = FavoriteQueryMetadata(
        kind: FavoriteQueryKind.tag, content: raw, namespace: 'female');
    await QueryCollections.addFavorite('EHentai', 'female:"$raw\$"',
        metadata: facts);
    await QueryCollections.addBlocking('Kept');
    final snapshot = await QueryCollections.exportSnapshot();
    expect(snapshot['version'], 2);
    final loaded = Appdata();
    await loaded.readDeferredData();
    expect(loaded.favoriteQueryMetadata.values.single.namespace, 'female');
    appdata = Appdata();
    SharedPreferences.setMockInitialValues({
      'favoriteTags': ['JMComic:old']
    });
    appdata.favoriteTags = {'JMComic:old'};
    await QueryCollections.importSnapshot(snapshot);
    expect(appdata.favoriteTags.toList(),
        ['JMComic:old', 'ehentai:female:"$raw\$"']);
    expect(QueryCollections.metadataFor('E-Hentai', 'female:"$raw\$"')!.content,
        raw);
    expect(
        FavoriteQueryDisplayOrder.typeContentSource
            .format(QueryCollections.favorites.last),
        '女性 - full:color - ehentai');
    await QueryCollections.importSnapshot({
      'version': 1,
      'favoriteTags': ['jm:new'],
      'blockingKeyword': []
    });
    expect(
        QueryCollections.metadataFor('ehentai', 'female:"$raw\$"'), isNotNull);
    await QueryCollections.removeFavorite('EHentai:female:"$raw\$"');
    final prefs = await SharedPreferences.getInstance();
    expect(
        prefs.getStringList(QueryCollections.metadataPreferenceKey), isEmpty);
    expect(appdata.favoriteQueryMetadata, isEmpty);
    await QueryCollections.removeFavorite(null);
    expect(appdata.favoriteTags, isEmpty);
    expect(prefs.getStringList('favoriteTags'), isEmpty);
  });

  test(
      'failed companion commit rolls back add/remove/import including backend and visible state',
      () async {
    final store = _FailStore();
    SharedPreferencesStorePlatform.instance = store;
    const facts = FavoriteQueryMetadata(
        kind: FavoriteQueryKind.author, content: 'original', namespace: '作者');
    await QueryCollections.addFavorite('jm', 'original', metadata: facts);
    final prefs = await SharedPreferences.getInstance();
    final prior = prefs.getStringList(QueryCollections.metadataPreferenceKey);
    final version = QueryCollections.changes.value;
    for (final action in [
      () => QueryCollections.addFavorite('jm', 'new', metadata: facts),
      () => QueryCollections.removeFavorite('jm:original'),
      () => QueryCollections.importSnapshot({
            'version': 2,
            'favoriteTags': ['ehentai:new'],
            'blockingKeyword': ['new'],
            QueryCollections.metadataPreferenceKey:
                QueryCollections.encodeMetadata({
              QueryCollections.metadataIdentity('ehentai', 'new'): facts
            })
          }),
    ]) {
      store.failKey = 'flutter.${QueryCollections.metadataPreferenceKey}';
      await expectLater(action(), throwsStateError);
      await prefs.reload();
      expect(prefs.getStringList('favoriteTags'), ['jm:original']);
      expect(
          prefs.getStringList(QueryCollections.metadataPreferenceKey), prior);
      expect(appdata.favoriteTags, {'jm:original'});
      expect(appdata.favoriteQueryMetadata.values.single.content, 'original');
      expect(QueryCollections.changes.value, version);
    }
    await expectLater(
        QueryCollections.importSnapshot({
          'version': 2,
          'favoriteTags': ['ehentai:new'],
          'blockingKeyword': [],
          QueryCollections.metadataPreferenceKey: ['malformed']
        }),
        throwsFormatException);
    expect(appdata.favoriteTags, {'jm:original'});
  });

  testWidgets(
      'production JM author tag menu stores raw author facts and actual query unchanged',
      (tester) async {
    const data = JmComicInfo(
        id: '71',
        title: 'Neutral',
        authors: ['むらさき*'],
        description: '',
        likes: 0,
        views: 0,
        comments: 0,
        tags: [],
        works: [],
        actors: [],
        series: {},
        epNames: [],
        isFavourite: false,
        isLiked: false,
        coverUrl: '',
        relatedComics: []);
    final tags = const JmComicPageV2('71').extractTags(data)!;
    await tester.runAsync(() => QueryCollections.addFavorite('jm', 'むらさき*'));
    expect(
        FavoriteQueryDisplayOrder.typeContentSource
            .format(QueryCollections.favorites.single),
        '搜索词 - むらさき* - jm');
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: OnlineComicTagsSection(
                sourceKey: 'jm', tags: tags, onTagTap: (_, __) {}))));
    final action = tester.widget<TagAction>(find.ancestor(
        of: find.text('むらさき*'), matching: find.byType(TagAction)));
    expect(action.data.rawNamespace, '作者');
    await tester.longPress(find.text('むらさき*'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('收藏此标签查询')));
    await _wait(
        tester, () => QueryCollections.metadataFor('jm', 'むらさき*') != null);
    expect(QueryCollections.favorites, hasLength(1));
    expect(QueryCollections.favorites.single.rawQuery, 'むらさき*');
    expect(QueryCollections.metadataFor('jm', 'むらさき*')!.kind,
        FavoriteQueryKind.author);
    expect(
        FavoriteQueryDisplayOrder.typeContentSource
            .format(QueryCollections.favorites.single),
        '作者 - むらさき* - jm');
    final reloaded = Appdata();
    await tester.runAsync(reloaded.readDeferredData);
    expect(reloaded.favoriteQueryMetadata.values.single.namespace, '作者');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  test('EH quote and namespace display metadata never changes executable query',
      () {
    final tag =
        TagActionData.forSource('ehentai', 'artist:raw:"quote"', '', '译名');
    expect(tag.rawQuery, 'artist:raw:"quote"');
    expect(tag.favoriteMetadata.kind, FavoriteQueryKind.author);
    expect(tag.favoriteMetadata.content, 'raw:"quote"');
    final translated =
        TagActionData.forSource('ehentai', 'female:full:color', '', '译名');
    expect(translated.rawQuery, 'female:"full:color\$"');
    expect(translated.favoriteMetadata.typeLabel, '女性');
    expect(translated.favoriteMetadata.content, 'full:color');
  });

  testWidgets(
      'actual field-order setting persists, reloads and failed save rolls back without sorting favorites',
      (tester) async {
    appdata.favoriteTags = {'jm:Z', 'jm:A'};
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: FavoriteQueryDisplayOrderTile())));
    await tester.tap(
        find.byKey(const ValueKey('favorite-query-display-order-setting')));
    await tester.pumpAndSettle();
    expect(find.textContaining('不改变收藏列表顺序'), findsOneWidget);
    await tester.runAsync(() => tester.tap(find
        .byKey(const ValueKey('favorite-query-order-source-type-content'))));
    await _wait(
        tester,
        () =>
            FavoriteQueryDisplayOrder.fromSettings(appdata.settings) ==
            FavoriteQueryDisplayOrder.sourceTypeContent);
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(
        prefs.getStringList('settings')![favoriteQueryDisplayOrderSettingIndex],
        'source-type-content');
    final saved = (await tester
        .runAsync(() => File('${App.dataPath}/settings').readAsString()))!;
    expect(
        (jsonDecode(saved) as List)[favoriteQueryDisplayOrderSettingIndex],
        'source-type-content');
    expect(appdata.favoriteTags.toList(), ['jm:Z', 'jm:A']);
    // 页面保存走进程级共享的协调器队列；先清空路径状态，避免新实例的冷读排在
    // 仍绑在 fake-zone 上的队列尾后：runAsync 里 pump 不推进，会假死）。
    SettingsCommitCoordinator.debugResetAllPathState();
    final loaded = Appdata();
    await tester.runAsync(() => loaded.readSettings(prefs));
    expect(FavoriteQueryDisplayOrder.fromSettings(loaded.settings),
        FavoriteQueryDisplayOrder.sourceTypeContent);
    // 冷读会同时把读者图像管线槽等归一化写回盘；失败保存的对照基线必须取
    // **这次冷读之后**的盘面，而不是更早的字节快照。
    final beforeFailedSave = (await tester
        .runAsync(() => File('${App.dataPath}/settings').readAsString()))!;
    final store = _FailStore()..failKey = 'flutter.settings';
    SharedPreferencesStorePlatform.instance = store;
    await tester.tap(
        find.byKey(const ValueKey('favorite-query-display-order-setting')));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find
        .byKey(const ValueKey('favorite-query-order-content-type-source'))));
    await _wait(tester, () => find.text('显示顺序保存失败，请重试').evaluate().isNotEmpty);
    expect(FavoriteQueryDisplayOrder.fromSettings(appdata.settings),
        FavoriteQueryDisplayOrder.sourceTypeContent);
    expect(
        (await tester
            .runAsync(() => File('${App.dataPath}/settings').readAsString()))!,
        beforeFailedSave);
    expect(appdata.favoriteTags.toList(), ['jm:Z', 'jm:A']);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
