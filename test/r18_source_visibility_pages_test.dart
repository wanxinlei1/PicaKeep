/// 40 号计划 §7.2.7：R18 内置源可见性的页面级代表测试。
///
/// 三个代表页，每个都断言「默认 221=false 时隐藏、221=true 时出现」：
/// 1. 探索页来源页签（fake registry 必须传生产同款 `sourceEnabled`）；
/// 2. 在线搜索页的 ID 直跳 chip 与源选择（自带等价 pump/enterId 夹具）；
/// 3. 设置 → 下载页的「禁漫 (jm) 网络」段。
///
/// 说明：`test/explore/explore_page_test.dart` 的 `installFakeBindings` 与
/// `test/online_search_author_page_test.dart` 的 `pumpSearchPage`/`enterId` 都是
/// 文件内局部 helper，不能跨文件 import；本文件按 §7.2.7 的要求自带等价夹具。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/explore/explore_page.dart';
import 'package:picakeep/pages/online_search/online_search_page.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

// ─────────────────────────────────────────────────────────────────────────────
//  探索页 fake provider / registry 夹具
// ─────────────────────────────────────────────────────────────────────────────

class _FakeExploreProvider implements ExploreProvider {
  _FakeExploreProvider({required this.descriptor, required this.loggedIn});

  @override
  final ExploreSourceDescriptor descriptor;
  final bool loggedIn;

  @override
  bool get isLoggedIn => loggedIn;

  @override
  String get contextFingerprint => 'fp-${descriptor.sourceKey}';

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
    ExploreRequest request,
  ) async =>
      ExploreSuccess<ExploreDirectory>(ExploreDirectory(
        sourceKey: descriptor.sourceKey,
        groups: const <ExploreCategoryGroup>[],
      ));

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
    ExploreRequest request,
  ) async =>
      ExploreSuccess<ExploreOverview>(ExploreOverview(
        sourceKey: descriptor.sourceKey,
        entryId: request.entryId,
        sections: const <ExploreSection>[],
      ));

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
    ExploreRequest request,
  ) async =>
      ExploreSuccess<ExploreComicPage>(ExploreComicPage(
        sourceKey: descriptor.sourceKey,
        entryId: request.entryId,
        items: const <BaseComic>[],
      ));
}

ExploreSourceDescriptor _descriptorFor(String key, String name) {
  return ExploreSourceDescriptor(
    sourceKey: key,
    name: name,
    requiresLogin: true,
    entries: <ExploreEntry>[
      ExploreEntry(
        id: '$key.home',
        label: '$name 主页',
        kind: ExploreSectionKind.recommend,
      ),
    ],
  );
}

/// 注入一个与生产 `ExploreBindings.install` 同款过滤逻辑的 fake registry。
///
/// `sourceEnabled` 必须走 `(key) => isEnabled && isSourceListed`，否则
/// `ExploreRegistry` 在未注入 hook 时默认全显，测不出 R18 隐藏。
void _installFakeExploreBindings() {
  final registry = ExploreRegistry(
    sourceEnabled: (key) {
      final source = ComicSource.find(key);
      return source != null && source.isEnabled && source.isListed;
    },
  );
  const specs = <(String, String)>[
    ('jm', '禁漫'),
    ('ehentai', 'E-Hentai'),
    ('pixiv', 'Pixiv'),
    ('komiic', 'Komiic'),
  ];
  for (final spec in specs) {
    registry.register(_FakeExploreProvider(
      descriptor: _descriptorFor(spec.$1, spec.$2),
      loggedIn: true,
    ));
  }
  ExploreBindings.debugSetInstance(ExploreBindings.forTesting(registry));
}

Widget _exploreApp() => const MaterialApp(home: ExplorePage());

// ─────────────────────────────────────────────────────────────────────────────
//  在线搜索页 fake 源夹具
// ─────────────────────────────────────────────────────────────────────────────

ComicSource _fakeSearchSource(String key, String name) => ComicSource.named(
      key: key,
      name: name,
      data: <String, dynamic>{'token': 'test-token'},
      searchPageData: SearchPageData(
        loadPage: (keyword, page, option) async =>
            const Res<List<BaseComic>>(<BaseComic>[]),
      ),
      comicPageBuilder: (comic) => Scaffold(body: Text('detail-${comic.id}')),
      idMatcher: RegExp(r'^\d+$'),
    );

Future<void> _pumpSearchPage(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: OnlineSearchPage()));
  // 让 initState 里的 tags 懒加载 future 落地（测试已注入 ready 翻译表）。
  await tester.pump();
}

Future<void> _enterId(WidgetTester tester, String text) async {
  await tester.enterText(
    find.byKey(const ValueKey('online-search-input')),
    text,
  );
  await tester.pump();
}

// ─────────────────────────────────────────────────────────────────────────────
//  设置页夹具（下载分页）
// ─────────────────────────────────────────────────────────────────────────────

Future<PackageInfo> _packageInfo() async => PackageInfo(
      appName: 'PicaKeep',
      packageName: 'shiki.picakeep',
      version: 'test',
      buildNumber: '0',
    );

Widget _downloadSettingsPage() {
  return const MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(size: Size(360, 800)),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            child: SettingsPage(
              initialPage: 8,
              packageInfoLoader: _packageInfo,
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late List<ComicSource> originalSources;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_r18_pages_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    if (await workspace.exists()) await workspace.delete(recursive: true);
  });

  setUp(() {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    setTagTranslationsForTesting(<String, Map<String, String>>{}, ready: true);
    originalSources = List<ComicSource>.of(ComicSource.sources);
    ComicSource.sources.clear();
    appdata = Appdata();
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    // 关掉探索快照持久化，避免页面级测试触碰真实缓存存储。
    appdata.settings[143] = '0';
  });

  tearDown(() {
    ExploreBindings.debugSetInstance(null);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    resetTagTranslationsForTesting();
  });

  group('探索来源页签', () {
    setUp(() {
      ComicSource.sources.addAll(<ComicSource>[
        ComicSource.named(
            key: 'jm', name: '禁漫', data: <String, dynamic>{'token': 't'}),
        ComicSource.named(
            key: 'ehentai',
            name: 'E-Hentai',
            data: <String, dynamic>{'token': 't'}),
        ComicSource.named(
            key: 'pixiv', name: 'Pixiv', data: <String, dynamic>{'token': 't'}),
        ComicSource.named(
            key: 'komiic',
            name: 'Komiic',
            data: <String, dynamic>{'token': 't'}),
      ]);
      _installFakeExploreBindings();
    });

    testWidgets('默认关闭：禁漫 / E-Hentai 页签隐藏，Pixiv / Komiic 存在', (tester) async {
      await tester.pumpWidget(_exploreApp());
      await tester.pumpAndSettle();

      expect(find.text('禁漫'), findsNothing);
      expect(find.text('E-Hentai'), findsNothing);
      expect(find.text('Pixiv'), findsOneWidget);
      expect(find.text('Komiic'), findsOneWidget);
      expect(find.text('没有可用的探索源'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('221=true 后禁漫页签出现', (tester) async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();

      await tester.pumpWidget(_exploreApp());
      await tester.pumpAndSettle();

      expect(find.text('禁漫'), findsOneWidget);
      expect(find.text('E-Hentai'), findsOneWidget);
      expect(find.text('Pixiv'), findsOneWidget);
      expect(find.text('Komiic'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('OnlineSearchPage ID chip / 源选择', () {
    setUp(() {
      ComicSource.sources.addAll(<ComicSource>[
        _fakeSearchSource('jm', '禁漫'),
        _fakeSearchSource('nhentai', 'Nhentai'),
        _fakeSearchSource('komiic', 'Komiic'),
      ]);
    });

    testWidgets('默认关闭：禁漫 / Nhentai chip 与源选择不可见，Komiic 可见', (tester) async {
      await _pumpSearchPage(tester);
      await _enterId(tester, '123456');

      expect(find.textContaining('打开漫画: 禁漫'), findsNothing);
      expect(find.textContaining('Nhentai'), findsNothing);
      expect(find.text('打开漫画: Komiic  123456'), findsOneWidget);

      expect(find.widgetWithText(OptionChip, '禁漫'), findsNothing);
      expect(find.widgetWithText(OptionChip, 'Nhentai'), findsNothing);
      expect(find.widgetWithText(OptionChip, 'Komiic'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('221=true 后禁漫 / Nhentai 的 chip 与源选择出现', (tester) async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();

      await _pumpSearchPage(tester);
      await _enterId(tester, '123456');

      expect(find.text('打开漫画: 禁漫  123456'), findsOneWidget);
      expect(find.text('打开漫画: Nhentai  123456'), findsOneWidget);
      expect(find.text('打开漫画: Komiic  123456'), findsOneWidget);

      expect(find.widgetWithText(OptionChip, '禁漫'), findsOneWidget);
      expect(find.widgetWithText(OptionChip, 'Nhentai'), findsOneWidget);
      expect(find.widgetWithText(OptionChip, 'Komiic'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('下载设置 JM 段', () {
    testWidgets('默认关闭：「禁漫 (jm) 网络」段不渲染', (tester) async {
      await tester.pumpWidget(_downloadSettingsPage());
      await tester.pumpAndSettle();

      expect(find.text('禁漫 (jm) 网络'), findsNothing);
      expect(find.text('Pixiv'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('221=true 后：「禁漫 (jm) 网络」段出现', (tester) async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();

      await tester.pumpWidget(_downloadSettingsPage());
      await tester.pumpAndSettle();

      expect(find.text('禁漫 (jm) 网络'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
