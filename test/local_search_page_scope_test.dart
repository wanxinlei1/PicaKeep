import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_core.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/pages/local_search_page.dart';
import 'package:picakeep/tools/tags_translation.dart';

class _Request {
  _Request(this.keyword, this.scope, this.aliases);
  final String keyword;
  final LocalSearchType scope;
  final List<String> aliases;
  final result = Completer<List<LocalSearchResult>>();
}

class _Source extends LocalSearchDataSource {
  final requests = <_Request>[];
  final chipRequests = <LocalSearchType>[];
  final chips = <LocalSearchType, Completer<List<String>>>{};

  @override
  Future<List<String>> collectChips(LocalSearchType scope) {
    chipRequests.add(scope);
    return chips.putIfAbsent(scope, Completer<List<String>>.new).future;
  }

  @override
  Future<List<LocalSearchResult>> search(String keyword, LocalSearchType scope,
      {List<String> aliases = const []}) {
    final request = _Request(keyword, scope, aliases);
    requests.add(request);
    return request.result.future;
  }
}

LocalSearchResult _result(String title) => LocalSearchResult(
      title: title,
      author: 'Fixture',
      sourceLabel: '收藏',
      favoriteItem: FavoriteItemWithFolderInfo(
        FavoriteItem(
          target: title,
          name: title,
          coverPath: '',
          author: 'Fixture',
          type: FavoriteType.pixiv,
          tags: [],
        ),
        'Test folder',
      ),
    );

Future<void> _open(WidgetTester tester, LocalSearchDataSource source,
    {double width = 400,
    double textScale = 1,
    Locale? locale,
    LocalSearchCoverResolver? coverResolver,
    LocalSearchType searchType = LocalSearchType.favoritesOnly,
    String initialKeyword = ''}) async {
  tester.view.physicalSize = Size(width, 850);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.purple),
    // `_displayTags` 用 `Localizations.localeOf(context)` 判语言：要测中文/英文
    // 两条分支，MaterialApp 的 locale + supportedLocales + delegates 三件套
    // 缺一不可，否则 zh 会回落成 en。
    locale: locale,
    supportedLocales: const [
      Locale('zh', 'CN'),
      Locale('zh', 'TW'),
      Locale('en', 'US'),
    ],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: LocalSearchPage(
      searchType: searchType,
      initialKeyword: initialKeyword,
      dataSource: source,
      coverResolver: coverResolver,
    ),
  ));
  await tester.pump();
}

Future<void> _submit(WidgetTester tester, String query) async {
  await tester.enterText(find.byType(TextField), query);
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pump();
}

// ─────────────────────────────────────────────────────────────────────────────
//  V2–V11：列表标签翻译 / 中文与繁体反查 / 表晚到重放
// ─────────────────────────────────────────────────────────────────────────────

/// 与真实表取值一致的测试 fixture（计划 §3.5；不加载 assets 真实表）：
/// - 简体：`parody:chobits` → 人形电脑天使心、`cosplayer:ai lei jiang` → 少女映画
/// - 繁体：`cosplayer:ai lei jiang` → 少女映畫
/// - artist（45 §14 跨字型场景）：`nagase tooru` → `長瀬 徹`（对应 NH 画师）
const _fixtureCn = <String, Map<String, String>>{
  'parody': {'chobits': '人形电脑天使心'},
  'cosplayer': {'ai lei jiang': '少女映画'},
  'female': {'fox girl': '狐女'},
  'artist': {'nagase tooru': '長瀬 徹'},
};
const _fixtureTw = <String, Map<String, String>>{
  'cosplayer': {'ai lei jiang': '少女映畫'},
  // 仅 TW 表存在的词（CN 表没有对应译名）：折叠后繁体输入会先命中 CN 表，
  // 旧用例用「少女映畫→ai lei jiang」已无法证明 TW 表参与；改用它验证 TW 晚到重放。
  'character': {'sakura miku': '櫻初音'},
};

/// 已下载搜索结果的最小 [DownloadedItem] fixture（走 `:217` 注入点与真实过滤）。
class _DownloadedFixture extends DownloadedItem {
  _DownloadedFixture({
    required this.id,
    required this.name,
    required this.tags,
    this.type = DownloadType.ehentai,
  });

  @override
  final DownloadType type;

  @override
  final String id;

  @override
  final String name;

  @override
  final List<String> tags;

  @override
  String get subTitle => '';

  @override
  List<String> get eps => const ['1'];

  @override
  List<int> get downloadedEps => const [1];

  @override
  double? comicSize = 12.0;

  @override
  Map<String, dynamic> toJson() =>
      <String, dynamic>{'id': id, 'name': name, 'tags': tags};

  @override
  Widget createReadingPage({int? ep, int? page}) => const SizedBox.shrink();
}

/// 封面不参与本组用例：返回 null，避免未初始化 `App.dataPath` 的测试环境在
/// build 里触碰真实封面管线（否则会抛 late 初始化错误，与断言目标无关）。
class _NoCoverResolver extends LocalSearchCoverResolver {
  @override
  ImageProvider<Object>? providerFor(LocalSearchResult result) => null;

  @override
  void dispose() {}
}

/// 按 [matchesLocalDownloadedItem] 真实过滤的 mock：断言的不只是「请求带了别名」，
/// 还要作品真的因此命中并渲染出来。
class _FilteringSource extends LocalSearchDataSource {
  _FilteringSource({this.items = const [], this.chips = const []});

  final List<DownloadedItem> items;
  final List<String> chips;
  final requests = <_Request>[];

  @override
  Future<List<String>> collectChips(LocalSearchType scope) async => chips;

  @override
  Future<List<LocalSearchResult>> search(
    String keyword,
    LocalSearchType scope, {
    List<String> aliases = const [],
  }) async {
    requests.add(_Request(keyword, scope, List.of(aliases)));
    return <LocalSearchResult>[
      for (final item in items)
        if (matchesLocalDownloadedItem(item, keyword, aliases: aliases))
          LocalSearchResult(
            title: item.name,
            author: '',
            sourceLabel: item.sourceDisplayName,
            tags: item.tags,
            downloadItem: item,
          ),
    ];
  }
}

/// 固定返回结果的 mock（收藏项注入点用；收藏结果不参与 alias 过滤）。
class _StaticSource extends LocalSearchDataSource {
  _StaticSource(this.results);

  final List<LocalSearchResult> results;
  final requests = <_Request>[];

  @override
  Future<List<String>> collectChips(LocalSearchType scope) async => const [];

  @override
  Future<List<LocalSearchResult>> search(
    String keyword,
    LocalSearchType scope, {
    List<String> aliases = const [],
  }) async {
    requests.add(_Request(keyword, scope, List.of(aliases)));
    return results;
  }
}

/// 首查故意挂起的 mock：构造「搜索在途时翻译表就绪」的窄竞态
/// （此时 `_hasSearched == false`），验证表广播仍会重放。
class _DeferredSource extends LocalSearchDataSource {
  final requests = <_Request>[];

  @override
  Future<List<String>> collectChips(LocalSearchType scope) async => const [];

  @override
  Future<List<LocalSearchResult>> search(
    String keyword,
    LocalSearchType scope, {
    List<String> aliases = const [],
  }) {
    final request = _Request(keyword, scope, List.of(aliases));
    requests.add(request);
    return request.result.future;
  }
}

LocalSearchResult _favoriteResult(
  String title,
  List<String> tags, {
  FavoriteType? type,
}) {
  final favoriteType = type ?? FavoriteType.ehentai;
  return LocalSearchResult(
    title: title,
    author: 'Fixture',
    sourceLabel: '${favoriteType.name} · 收藏',
    tags: tags,
    favoriteItem: FavoriteItemWithFolderInfo(
      FavoriteItem(
        target: 'target-$title',
        name: title,
        coverPath: '',
        author: 'Fixture',
        type: favoriteType,
        tags: tags,
      ),
      'Test folder',
    ),
  );
}

/// V11 用：assets mock 让 `loadTagTranslationsTW()` 在 fake-async 里按微任务级
/// 完成（返回空表），从而构造「TW 尚未注入但页面已完成自身加载」的确定性时序。
void _installEmptyTagAssetsMock() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMessageHandler('flutter/assets', (message) async {
    return ByteData.sublistView(Uint8List.fromList(utf8.encode('{}')));
  });
  addTearDown(() {
    messenger.setMockMessageHandler('flutter/assets', null);
  });
}

/// 注入 fixture 表后再开页：页面自身的 `loadTagTranslations()` 立即返回，
/// 一次 pump 让 `.then` 微任务把 `_tagTranslationsReady` 落到 true。
Future<void> _openReady(
  WidgetTester tester,
  LocalSearchDataSource source, {
  Locale locale = const Locale('zh', 'CN'),
  LocalSearchType searchType = LocalSearchType.downloadsOnly,
  String initialKeyword = '',
}) async {
  await _open(
    tester,
    source,
    locale: locale,
    coverResolver: _NoCoverResolver(),
    searchType: searchType,
    initialKeyword: initialKeyword,
  );
  await tester.pump();
}

void main() {
  testWidgets('changing scope reruns same query and ignores old response',
      (tester) async {
    final source = _Source();
    await _open(tester, source);
    await _submit(tester, 'query');
    await tester.tap(find.byKey(
      const ValueKey('local-search-scope-downloadsOnly'),
    ));
    await tester.pump();
    expect(source.requests.map((e) => e.scope), [
      LocalSearchType.favoritesOnly,
      LocalSearchType.downloadsOnly,
    ]);
    expect(source.requests.last.keyword, 'query');
    source.requests.last.result.complete([_result('Current download')]);
    await tester.pump();
    expect(find.text('Current download'), findsOneWidget);
    source.requests.first.result.complete([_result('Stale favorite')]);
    await tester.pump();
    expect(find.text('Stale favorite'), findsNothing);
    expect(find.text('Current download'), findsOneWidget);
    expect(source.chipRequests, [
      LocalSearchType.favoritesOnly,
      LocalSearchType.downloadsOnly,
    ]);
  });

  testWidgets('clearing input cancels loading and prevents late results',
      (tester) async {
    final source = _Source();
    await _open(tester, source);
    await _submit(tester, 'query');
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    source.requests.single.result.complete([_result('Stale favorite')]);
    await tester.pump();
    expect(find.text('Stale favorite'), findsNothing);
    expect(find.text('输入关键词搜索收藏夹漫画'), findsOneWidget);
  });

  testWidgets('editing pending query drops old results before next submit',
      (tester) async {
    final source = _Source();
    await _open(tester, source);
    await _submit(tester, 'old query');
    await tester.enterText(find.byType(TextField), 'new query');
    source.requests.single.result.complete([_result('Old result')]);
    await tester.pump();
    expect(find.text('Old result'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(source.requests, hasLength(1));
  });

  testWidgets('late suggestions do not cover submitted search results',
      (tester) async {
    final source = _Source();
    await _open(tester, source);
    await _submit(tester, 'query');
    source.requests.single.result.complete([_result('Search result')]);
    await tester.pump();
    source.chips[LocalSearchType.favoritesOnly]!.complete(['query suggestion']);
    await tester.pump();
    expect(find.text('Search result'), findsOneWidget);
    expect(find.text('query suggestion'), findsNothing);
  });

  testWidgets(
      'suggestions follow current scope even when old collection is slow',
      (tester) async {
    final source = _Source();
    await _open(tester, source);
    await tester.tap(find.byKey(
      const ValueKey('local-search-scope-downloadsOnly'),
    ));
    await tester.pump();
    source.chips[LocalSearchType.downloadsOnly]!.complete(['tag downloaded']);
    await tester.pump();
    source.chips[LocalSearchType.favoritesOnly]!.complete(['tag favorite']);
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'tag');
    await tester.pump();
    expect(find.text('tag downloaded'), findsOneWidget);
    expect(find.text('tag favorite'), findsNothing);
  });

  testWidgets('failed search offers retry in the same scope', (tester) async {
    final source = _Source();
    await _open(tester, source);
    await _submit(tester, 'query');
    source.requests.single.result.completeError(StateError('Fixture failure'));
    await tester.pump();
    expect(find.text('读取本地内容失败，请重试'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(source.requests, hasLength(2));
    expect(source.requests.last.scope, LocalSearchType.favoritesOnly);
    source.requests.last.result.complete([]);
    await tester.pump();
    expect(find.text('未找到匹配的漫画'), findsOneWidget);
  });

  testWidgets('scope controls remain usable at 320dp with large text',
      (tester) async {
    await _open(tester, _Source(), width: 320, textScale: 1.6);
    expect(tester.takeException(), isNull);
    for (final scope in LocalSearchType.values) {
      final chip = find.byKey(ValueKey('local-search-scope-${scope.name}'));
      expect(chip, findsOneWidget);
      expect(tester.getSize(chip).height, greaterThanOrEqualTo(48));
    }
  });

  // ── 计划 32（本地搜索标签翻译与中繁反查）的 V2–V11 ──────────────────────
  group('标签翻译与中繁反查', () {
    setUp(() {
      resetTagTranslationsForTesting();
      setTagTranslationsForTesting(_fixtureCn);
    });

    tearDown(resetTagTranslationsForTesting);

    testWidgets('V2 已下载结果标签在注入点翻译（EH + 中文，无 namespace 残留）', (tester) async {
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-1',
          name: 'Chobits work',
          tags: const ['parody:chobits', 'cosplayer:ai lei jiang'],
        ),
      ]);
      await _openReady(tester, source);
      await _submit(tester, 'chobits');
      await tester.pump();

      expect(source.requests.last.keyword, 'chobits');
      expect(find.text('人形电脑天使心'), findsOneWidget);
      expect(find.text('少女映画'), findsOneWidget);
      expect(find.textContaining('parody:'), findsNothing);
      expect(find.textContaining('cosplayer:'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V2b 收藏结果标签同样在注入点翻译（EH 收藏）', (tester) async {
      final source = _StaticSource([
        _favoriteResult('Favorite work', const ['parody:chobits']),
      ]);
      await _openReady(
        tester,
        source,
        searchType: LocalSearchType.favoritesOnly,
      );
      await _submit(tester, 'chobits');
      await tester.pump();

      expect(find.text('人形电脑天使心'), findsOneWidget);
      expect(find.textContaining('parody:'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V3 中文标签名直接回车：自动别名含英文 key 且作品命中', (tester) async {
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-1',
          name: 'Target work',
          tags: const ['cosplayer:ai lei jiang'],
        ),
      ]);
      await _openReady(tester, source);
      await _submit(tester, '少女映画');
      await tester.pump();

      expect(source.requests.last.keyword, '少女映画');
      expect(source.requests.last.aliases, contains('ai lei jiang'));
      expect(find.text('Target work'), findsOneWidget);
    });

    testWidgets('V4 繁体标签名反查：TW 表独有译名命中（setter 注入 tw）', (tester) async {
      // 45 §14 起繁体输入经折叠可先命中 CN 表（如 少女映畫→少女映画），原用例
      // 已不能证明 TW 表参与；改用 TW 独有译名 櫻初音→sakura miku。
      resetTagTranslationsForTesting();
      setTagTranslationsForTesting(_fixtureCn, tw: _fixtureTw);
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-1',
          name: 'Traditional target',
          tags: const ['character:sakura miku'],
        ),
      ]);
      await _openReady(tester, source);
      await _submit(tester, '櫻初音');
      await tester.pump();

      expect(source.requests.last.aliases, contains('sakura miku'));
      expect(find.text('Traditional target'), findsOneWidget);
    });

    testWidgets('V5 作者名不在 artist 表时点击仍为空别名（不被通用标签反查变宽）',
        (tester) async {
      // 45 §14 新契约：作者点击由「显式空别名」改为「只做 artist 命名空间反查」。
      // `少女映画` 只在 cosplayer 表里：通用标签反查能拿到 `ai lei jiang`，但作者
      // 路径不得借它把搜索放宽，因此仍是空别名。
      final source = _FilteringSource(
        items: [
          _DownloadedFixture(
            id: 'eh-1',
            name: 'Author work',
            tags: const ['cosplayer:ai lei jiang'],
          ),
        ],
        chips: const ['作者: 少女映画'],
      );
      await _openReady(tester, source);
      await tester.enterText(find.byType(TextField), '少女');
      await tester.pump();
      expect(find.text('作者: 少女映画'), findsOneWidget);

      await tester.tap(find.text('作者: 少女映画'));
      await tester.pump();

      expect(source.requests.last.keyword, '少女映画');
      expect(source.requests.last.aliases, isEmpty);
      expect(authorAliasesForName('少女映画'), isEmpty,
          reason: 'cosplayer 表的词不属于 artist 命名空间');
      expect(tagAliasesForTag('少女映画'), contains('ai lei jiang'),
          reason: '对照：通用标签反查能命中，说明不是表里没这个词');
    });

    testWidgets('V5b 作者名命中 artist 表时点击带出 artist 别名并同时命中 NH/JM',
        (tester) async {
      // 45 §14 真机场景：NH Artists=['nagase tooru']，JM author='长濑彻'，
      // JM 标题混有 `[長瀬彻]` 与 `(長瀬 徹)`。点作者建议后别名应含 artist key，
      // 且真实过滤结果同时包含 NH 与两类 JM。
      final nh = NhentaiDownloadedComic(
        comicID: 'nh1',
        title: 'Nagase Tooru no Eromanga-teki na Seikatsu',
        tagList: const <String>[],
        categorizedTags: const <String, List<String>>{
          'Artists': <String>['nagase tooru'],
          'Tags': <String>['single female'],
        },
      );
      final jmBracket = DownloadedJmComic(
        comicId: 'jm1',
        name: '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
        author: '长濑彻',
        downloadedChapters: const <int>[1],
      );
      final jmParen = DownloadedJmComic(
        comicId: 'jm2',
        name: '[白杨汉化组] (長瀬 徹) 猫耳としっぽ 2',
        author: '长濑彻',
        downloadedChapters: const <int>[1],
      );
      final source = _FilteringSource(
        items: <DownloadedItem>[nh, jmBracket, jmParen],
        chips: const <String>['作者: 长濑彻', '作者: nagase tooru'],
      );
      await _openReady(tester, source);
      await tester.enterText(find.byType(TextField), '長瀬');
      await tester.pump();

      expect(find.text('作者: 长濑彻'), findsOneWidget);
      expect(find.text('作者: nagase tooru'), findsOneWidget);

      await tester.tap(find.text('作者: 长濑彻'));
      await tester.pump();
      await tester.pump();

      expect(source.requests.last.keyword, '长濑彻');
      expect(source.requests.last.aliases, contains('nagase tooru'),
          reason: '作者名命中 artist 表时应带出 artist 别名，而非空别名');
      expect(find.textContaining('Nagase Tooru'), findsOneWidget,
          reason: 'NH 条目经 artist 别名命中');
      expect(find.textContaining('[長瀬彻]'), findsOneWidget);
      expect(find.textContaining('(長瀬 徹)'), findsOneWidget);

      // 再点英文原文作者（NH 英文模式下画师名）：同样带出 artist 别名并命中两类。
      await tester.enterText(find.byType(TextField), 'nagase');
      await tester.pump();
      expect(find.text('作者: nagase tooru'), findsOneWidget);
      await tester.tap(find.text('作者: nagase tooru'));
      await tester.pump();
      await tester.pump();

      expect(source.requests.last.keyword, 'nagase tooru');
      expect(source.requests.last.aliases, contains('長瀬 徹'),
          reason: '英文作者点击应带出 artist value 别名');
      expect(find.textContaining('Nagase Tooru'), findsOneWidget);
      expect(find.textContaining('[長瀬彻]'), findsOneWidget);
      expect(find.textContaining('(長瀬 徹)'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V5c 表未就绪时点作者，表就绪后重放按最新表重算 artist 别名',
        (tester) async {
      // 页面打开时标签表为空（mock 空 assets）：作者点击拿不到 artist 别名，
      // 只能靠标题/作者字面命中 JM；随后注入 fixture + tagTranslationChanges
      // 广播，页面应按 authorClick 重放 → 重算 authorAliasesForName → 命中 NH+JM。
      _installEmptyTagAssetsMock();
      resetTagTranslationsForTesting();
      var broadcasts = 0;
      void trackChanges() => broadcasts++;
      tagTranslationChanges.addListener(trackChanges);
      addTearDown(() => tagTranslationChanges.removeListener(trackChanges));

      final nh = NhentaiDownloadedComic(
        comicID: 'nh1',
        title: 'Nagase Tooru no Eromanga-teki na Seikatsu',
        tagList: const <String>[],
        categorizedTags: const <String, List<String>>{
          'Artists': <String>['nagase tooru'],
          'Tags': <String>['single female'],
        },
      );
      final jm = DownloadedJmComic(
        comicId: 'jm1',
        name: '[白杨汉化组] [長瀬彻] 猫耳としっぽ',
        author: '长濑彻',
        downloadedChapters: const <int>[1],
      );
      final source = _FilteringSource(
        items: <DownloadedItem>[nh, jm],
        chips: const <String>['作者: 长濑彻', '作者: nagase tooru'],
      );
      await _openReady(tester, source);
      // 等 CN + TW 的空表（mock assets）都加载完并广播，避免注入后被空表覆盖。
      for (var i = 0; i < 10 && broadcasts < 3; i++) {
        await tester.pump();
      }
      expect(broadcasts, greaterThanOrEqualTo(3), reason: 'CN+TW 空表加载应完成');
      expect(tagTranslationsReady, isTrue);

      await tester.enterText(find.byType(TextField), '長瀬');
      await tester.pump();
      // 空表下翻译逆查不出 nagase tooru；仅直配命中「作者: 长濑彻」。
      expect(find.text('作者: 长濑彻'), findsOneWidget);
      expect(find.text('作者: nagase tooru'), findsNothing);

      await tester.tap(find.text('作者: 长濑彻'));
      await tester.pump();
      await tester.pump();
      expect(source.requests.last.keyword, '长濑彻');
      expect(source.requests.last.aliases, isEmpty,
          reason: '表为空时 artist 反查无结果');
      expect(find.textContaining('Nagase Tooru'), findsNothing);
      expect(find.textContaining('[長瀬彻]'), findsOneWidget);

      // 注入标签表 + 广播：重放应重算 artist 别名，NH 出现、别名非空。
      setTagTranslationsForTesting(_fixtureCn, tw: _fixtureTw);
      tagTranslationChanges.value++;
      await tester.pump();
      await tester.pump();
      await tester.pump();

      expect(source.requests.length, greaterThanOrEqualTo(2));
      expect(source.requests.last.keyword, '长濑彻');
      expect(source.requests.last.aliases, contains('nagase tooru'),
          reason: '表晚到后重放必须按最新表重算 authorAliasesForName，不能固化空列表');
      expect(find.textContaining('Nagase Tooru'), findsOneWidget);
      expect(find.textContaining('[長瀬彻]'), findsOneWidget);

      // 切 scope 仍保留作者模式（按最新表重算 artist 别名，不退化为通用反查/空别名）。
      await tester.tap(find.byKey(const ValueKey('local-search-scope-all')));
      await tester.pump();
      await tester.pump();
      expect(source.requests.last.keyword, '长濑彻');
      expect(source.requests.last.aliases, contains('nagase tooru'),
          reason: '切 scope 应保留作者仅 artist 别名语义');
      expect(find.textContaining('Nagase Tooru'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V6 单字输入不产生自动别名（最短 2 字符保护）', (tester) async {
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-1',
          name: 'Short word work',
          tags: const ['cosplayer:ai lei jiang'],
        ),
      ]);
      await _openReady(tester, source);
      await _submit(tester, '女');
      await tester.pump();

      expect(source.requests.last.aliases, isEmpty);
      // 对照：同一张注入表里 2 字以上仍能反查，证明是长度保护而不是表没注入。
      expect(tagAliasesForTag('少女映画'), contains('ai lei jiang'));
      expect(tagAliasesForTag('女'), isEmpty);
    });

    testWidgets('V10 英文界面不翻译，列表标签保持原文', (tester) async {
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-1',
          name: 'English work',
          tags: const ['parody:chobits'],
        ),
      ]);
      await _openReady(tester, source, locale: const Locale('en', 'US'));
      await _submit(tester, 'chobits');
      await tester.pump();

      expect(find.text('parody:chobits'), findsOneWidget);
      expect(find.text('人形电脑天使心'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V10b 非 EH/NH 源（JM）在中文环境仍逐字原样', (tester) async {
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'jm-1',
          name: 'JM work',
          tags: const ['female:fox girl'],
          type: DownloadType.jm,
        ),
      ]);
      await _openReady(tester, source);
      await _submit(tester, 'female');
      await tester.pump();

      expect(find.text('female:fox girl'), findsOneWidget);
      expect(find.text('狐女'), findsNothing);
    });

    testWidgets('V11 TW 表晚到后重放上次搜索（_lastAliases 存 null 而非空别名）', (tester) async {
      _installEmptyTagAssetsMock();
      resetTagTranslationsForTesting();
      // 页面打开时 TW 尚未注入：页面自己的加载读 mock 的空表（微任务级完成）。
      setTagTranslationsForTesting(_fixtureCn, twReady: false);
      var broadcasts = 0;
      void trackChanges() => broadcasts++;
      tagTranslationChanges.addListener(trackChanges);
      addTearDown(() => tagTranslationChanges.removeListener(trackChanges));

      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-1',
          name: 'Late table target',
          tags: const ['character:sakura miku'],
        ),
      ]);
      await _openReady(tester, source);
      await tester.pump();
      // 页面 initState 的 TW 空表加载先落地（广播 1 次），否则它会在下面注入
      // fixture 之后把 TW 覆盖回空表。
      expect(broadcasts, greaterThanOrEqualTo(1), reason: 'TW 空表加载应已完成并广播');

      // 1) TW 表就绪但无此词（櫻初音 仅 TW fixture 有）：反查为空别名，搜索不命中。
      await _submit(tester, '櫻初音');
      await tester.pump();
      expect(source.requests, hasLength(1));
      expect(source.requests.single.aliases, isEmpty);
      expect(find.text('Late table target'), findsNothing);

      // 2) TW fixture 注入 + 真实路径会做的广播：页面按可空 _lastAliases 重放。
      setTagTranslationsForTesting(_fixtureCn, tw: _fixtureTw);
      tagTranslationChanges.value++;
      await tester.pump();
      await tester.pump();

      expect(source.requests.length, greaterThanOrEqualTo(2),
          reason: '表就绪/替换后应重放上次搜索');
      expect(source.requests.last.keyword, '櫻初音');
      expect(source.requests.last.aliases, contains('sakura miku'),
          reason: '若 _lastAliases 存了 effective 空值，重放不会重新推导');
      expect(find.text('Late table target'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V11b 首查在途时表就绪也重放（_hasSearched == false）', (tester) async {
      _installEmptyTagAssetsMock();
      resetTagTranslationsForTesting();
      // TW 尚未注入：页面自己那次加载读 mock 的空表（微任务级完成）。
      setTagTranslationsForTesting(_fixtureCn, twReady: false);
      var broadcasts = 0;
      void trackChanges() => broadcasts++;
      tagTranslationChanges.addListener(trackChanges);
      addTearDown(() => tagTranslationChanges.removeListener(trackChanges));

      final source = _DeferredSource();
      await _openReady(tester, source);
      await tester.pump();
      expect(broadcasts, greaterThanOrEqualTo(1), reason: 'TW 空表加载应已完成并广播');

      // 1) 提交繁体关键词（TW 独有译名），首查保持挂起（_hasSearched 仍为 false）。
      await _submit(tester, '櫻初音');
      await tester.pump();
      expect(source.requests, hasLength(1));
      expect(source.requests.single.aliases, isEmpty);
      expect(find.byType(CircularProgressIndicator), findsOneWidget,
          reason: '首查在途时页面应显示 loading');

      // 2) 首查仍在途时 TW fixture 注入 + 广播：必须补发重放请求。
      setTagTranslationsForTesting(_fixtureCn, tw: _fixtureTw);
      tagTranslationChanges.value++;
      await tester.pump();

      expect(source.requests.length, 2,
          reason: '首查在途时表就绪也必须重放（旧门控含 _hasSearched 会丢弃广播）');
      expect(source.requests.last.keyword, '櫻初音');
      expect(source.requests.last.aliases, contains('sakura miku'));

      // 收尾：完成两个挂起请求（旧请求会因 revision 过期被丢弃）。
      source.requests[0].result.complete(const []);
      source.requests[1].result.complete(const []);
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('V14 建议项三行显示：值 / 译文 / namespace · 分类（32 §12）', (tester) async {
      resetTagTranslationsForTesting();
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'parody': {'blue archive': '蔚蓝档案'},
      });
      final source = _FilteringSource(chips: const ['parody:blue archive']);
      await _openReady(tester, source);
      await tester.enterText(find.byType(TextField), '蔚蓝');
      await tester.pump();

      // 三行：标题只显示值（不带 `namespace:` 前缀）、译文、分类说明。
      expect(find.text('blue archive'), findsOneWidget);
      expect(find.text('蔚蓝档案'), findsOneWidget);
      expect(find.text('parody · 原作'), findsOneWidget);
      expect(find.text('parody:blue archive'), findsNothing);

      // 点击优先用译文作为搜索词（「点了就是翻译的字」），
      // `_search` 再自动按中文反查英文 key 作为别名。
      await tester.tap(find.text('blue archive'));
      await tester.pump();
      expect(source.requests.last.keyword, '蔚蓝档案');
      expect(source.requests.last.aliases, contains('blue archive'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('V14b 建议入口也剥引号：带引号的中文输入仍能出建议', (tester) async {
      resetTagTranslationsForTesting();
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'parody': {'blue archive': '蔚蓝档案'},
      });
      final source = _FilteringSource(chips: const ['parody:blue archive']);
      await _openReady(tester, source);
      // 详情页带入的在线语法可能带引号；建议过滤/翻译逆查必须按剥壳后的词。
      await tester.enterText(find.byType(TextField), '"蔚蓝"');
      await tester.pump();

      expect(find.text('blue archive'), findsOneWidget);
      expect(find.text('蔚蓝档案'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V14c 搜索入口也剥引号：带引号中文仍能自动反查别名', (tester) async {
      resetTagTranslationsForTesting();
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'parody': {'blue archive': '蔚蓝档案'},
      });
      final source = _FilteringSource();
      await _openReady(tester, source);
      await _submit(tester, '"蔚蓝档案"');
      await tester.pump();

      expect(source.requests.last.keyword, '蔚蓝档案');
      expect(source.requests.last.aliases, contains('blue archive'));
      expect(tester.takeException(), isNull);
    });

    testWidgets('V14d 点击标签建议：搜索框与请求都用译文，自动反查英文别名（12.7）',
        (tester) async {
      resetTagTranslationsForTesting();
      setTagTranslationsForTesting(const <String, Map<String, String>>{
        'character': {'mari iochi': '伊落玛丽'},
      });
      final source = _FilteringSource(
        items: [
          _DownloadedFixture(
            id: 'eh-ns-click-1',
            name: 'Mari work',
            tags: const ['character:mari iochi'],
          ),
        ],
        chips: const ['character:mari iochi'],
      );
      await _openReady(tester, source);
      await tester.enterText(find.byType(TextField), '伊落');
      await tester.pump();

      expect(find.text('mari iochi'), findsOneWidget);
      expect(find.text('伊落玛丽'), findsOneWidget);
      expect(find.text('character · 角色'), findsOneWidget);

      await tester.tap(find.text('mari iochi'));
      await tester.pump();

      // 搜索框显示译文，请求关键词也是译文；别名自动反查到英文 key。
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '伊落玛丽',
      );
      expect(source.requests.last.keyword, '伊落玛丽');
      expect(source.requests.last.aliases, contains('mari iochi'));
      // 真实过滤链路：中文 + 别名命中英文标签的作品并渲染。
      expect(find.text('Mari work'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V12b initialKeyword 真实入口：详情页带入引号查询也命中', (tester) async {
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-quote-1',
          name: 'Blue Archive work',
          tags: const ['parody:blue archive'],
        ),
      ]);
      // 与 local_comic_detail_page.dart:2704 相同的入口：构造即可带 initialKeyword。
      await _openReady(
        tester,
        source,
        initialKeyword: 'parody:"blue archive"',
      );
      await tester.pump();
      await tester.pump();

      expect(source.requests, isNotEmpty, reason: 'initialKeyword 应触发首查');
      expect(source.requests.last.keyword, 'parody:blue archive');
      expect(source.requests.last.keyword, isNot(contains('"')));
      expect(find.text('Blue Archive work'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('V12c 切换 scope 时带引号输入按归一化关键词搜索', (tester) async {
      final source = _FilteringSource(items: [
        _DownloadedFixture(
          id: 'eh-quote-2',
          name: 'Scope quote work',
          tags: const ['parody:blue archive'],
        ),
      ]);
      await _openReady(tester, source);
      await tester.enterText(find.byType(TextField), 'parody:"blue archive"');
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('local-search-scope-all')),
      );
      await tester.pump();
      await tester.pump();

      expect(source.requests.last.keyword, 'parody:blue archive');
      expect(source.requests.last.keyword, isNot(contains('"')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('V9 反复进出页面 10 次不出现 setState after dispose', (tester) async {
      for (var i = 0; i < 10; i++) {
        final source = _FilteringSource(items: [
          _DownloadedFixture(
            id: 'eh-$i',
            name: 'Cycle work $i',
            tags: const ['parody:chobits'],
          ),
        ]);
        await _openReady(tester, source);
        await _submit(tester, 'chobits');
        await tester.pump();
        // 表变化回调在页面销毁前后都不得抛 setState after dispose。
        tagTranslationChanges.value++;
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
    });
  });
}
