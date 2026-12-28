import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_coordinator.dart';
import 'package:picakeep/foundation/untranslated_tags/untranslated_tag_store.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_models.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/nhentai_network/models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'package:picakeep/pages/online_common/online_card_tag_labels.dart';
import 'package:picakeep/tools/tags_translation.dart';
import 'support/http_image_fixture.dart';
import 'support/cover_lifecycle_fixture.dart';

// ─────────────────────────────────────────────────────────────────────────────
//  071 · EH / NH 网络收藏标签翻译
//
//  两件事必须同时钉住：
//  ① 显示名映射（`onlineCardTagLabels`）只在「中文界面 + EH/NH」生效，
//     其余六种组合（英文界面 / JM / Picacg / Komiic / Pixiv）**逐字原样**；
//  ② 网络收藏页真的接了这条映射，且翻译表 ready 后能自动重画、
//     不会因此联网重拉收藏。
// ─────────────────────────────────────────────────────────────────────────────

/// 只在本文件用的假翻译表：四例用户反馈词 + 去重用的 nakadashi。
const _mockTableZh = <String, Map<String, String>>{
  'parody': {'azur lane': '碧蓝航线'},
  'language': {'chinese': '汉语'},
  'female': {'catgirl': '猫女', 'fox girl': '狐女', 'nakadashi': '中出'},
  'male': {'nakadashi': '中出'},
  'other': {'full color': '全彩'},
};

/// 繁体版只改一个词，用来证明「简→繁走的是另一个资源文件」。
const _mockTableTw = <String, Map<String, String>>{
  'parody': {'azur lane': '碧藍航線'},
  'language': {'chinese': '漢語'},
  'female': {'catgirl': '貓女', 'fox girl': '狐女', 'nakadashi': '中出'},
  'male': {'nakadashi': '中出'},
  'other': {'full color': '全彩'},
};

/// 拦截 `flutter/assets`：`loadTagTranslations()` / `loadTagTranslationsTW()`
/// 在 widget 测试的 fake-async 区域内也必须是"微任务级"完成，否则会卡住。
void _installMockAssets() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMessageHandler('flutter/assets', (message) async {
    final path = utf8.decode(message!.buffer
        .asUint8List(message.offsetInBytes, message.lengthInBytes));
    final table = path.endsWith('tags_tw.json') ? _mockTableTw : _mockTableZh;
    return ByteData.sublistView(
        Uint8List.fromList(utf8.encode(jsonEncode(table))));
  });
  addTearDown(() {
    messenger.setMockMessageHandler('flutter/assets', null);
    resetTagTranslationsForTesting();
  });
}

class _Paths extends PathProviderPlatform {
  _Paths(this.path);

  final String path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

// 封面即使加载失败也不能逃逸到真实网络。
class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

class _OfflineClient implements HttpClient {
  @override
  set autoUncompress(bool value) {}

  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      throw const SocketException('Offline cover fixture');

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network call: ${invocation.memberName}');
}

EhGalleryBrief _eh(String id, List<String> tags) => EhGalleryBrief(
      'E-H 作品 $id',
      'manga',
      '2026-01-01 00:00',
      'uploader-$id',
      'https://offline.invalid/$id.jpg',
      4.5,
      'https://e-hentai.org/g/$id/abcdef1234/',
      tags,
    );

NhentaiComicBrief _nh(String id, List<String> tags) =>
    NhentaiComicBrief('NH 作品 $id', 'https://offline.invalid/nh$id.jpg', id,
        'chinese', tags);

/// 单个假源：`loadComic` 按页返回，调用次数被记录（T12 用）。
class _Source {
  _Source({
    required this.key,
    required List<BaseComic> page1,
    List<BaseComic> page2 = const [],
  }) {
    source = ComicSource.named(
      key: key,
      name: '测试$key',
      // 没有 token 就 `isLoggedIn == false`，页面会显示「请先登录该在线源」。
      data: {'token': 'offline-account'},
      imageProviderBuilder: (_) => MemoryImage(syntheticHttpPng()),
      favoriteData: FavoriteData(
        key: key,
        title: '平台收藏',
        loadComic: (page, [folder]) async {
          loads.add(page);
          if (page == 1) return Res<List<BaseComic>>(page1, subData: 2);
          return Res<List<BaseComic>>(page2, subData: 2);
        },
      ),
    );
  }

  final String key;
  final loads = <int>[];
  late final ComicSource source;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;
  late List<String> originalSettings;
  late List<ComicSource> originalSources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    temp = await Directory.systemTemp.createTemp('pk-071-tag-labels-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
    // 观测链路会写 `untranslated_tags.json`：先把仓库的「已加载」标记立起来，
    // 避免每个用例第一次 observe 时都卡在真实文件读上。
    await UntranslatedTagRepository.instance.load();
  });

  tearDownAll(() async {
    HistoryManager().dispose();
    LocalFavoritesManager().dispose();
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    await temp.delete(recursive: true);
  });

  setUp(() {
    originalSettings = List<String>.of(appdata.settings);
    originalSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings[50] = 'cn';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    HttpOverrides.global = _OfflineHttp();
    resetTagTranslationsForTesting();
  });

  tearDown(() {
    HttpOverrides.global = savedHttp;
    appdata.settings
      ..clear()
      ..addAll(originalSettings);
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
  });

  // ── T1 / T2：纯函数映射与未知值回退 ──────────────────────────────────────
  group('T1/T2 · onlineCardTagLabels 纯函数', () {
    setUp(() {
      // 纯函数不加载表，调用方（页面）负责；这里直接注入。
      setTagTranslationsForTesting(_mockTableZh);
    });

    test('T1 用户反馈四例在中文 EH 下全部译出', () {
      final labels = onlineCardTagLabels(
        sourceKey: 'ehentai',
        rawTags: const [
          'parody:azur lane',
          'language:chinese',
          'female:catgirl',
          'other:full color',
        ],
        locale: const Locale('zh', 'CN'),
      );
      expect(labels, const ['碧蓝航线', '汉语', '猫女', '全彩']);
    });

    test('T2 未知值回退完整原串（含 namespace），NH 未知词原样', () {
      expect(
        onlineCardTagLabels(
          sourceKey: 'ehentai',
          rawTags: const ['female:unmapped-value'],
          locale: const Locale('zh', 'CN'),
        ),
        const ['female:unmapped-value'],
      );
      // NH 不拆冒号：走 `namespace='tags'` → 全表兜底，未命中仍回原文，
      // 且**不得**被臆造成 `tags:some unknown tag`。
      expect(
        onlineCardTagLabels(
          sourceKey: 'nhentai',
          rawTags: const ['some unknown tag'],
          locale: const Locale('zh', 'CN'),
        ),
        const ['some unknown tag'],
      );
    });

    test('T2 纯数字标签直通（既有 displayOnlineTag 契约）', () {
      expect(
        onlineCardTagLabels(
          sourceKey: 'ehentai',
          rawTags: const ['female:123'],
          locale: const Locale('zh', 'CN'),
        ),
        const ['female:123'],
      );
    });
  });

  // ── T3：不翻译时必须逐字原样 ─────────────────────────────────────────────
  test('T3 英文界面与非目标源逐字原样（不 trim / 不去重 / 不去空）', () {
    setTagTranslationsForTesting(_mockTableZh);
    const raw = [' a ', 'a', ''];
    final cases = <({String source, Locale locale})>[
      (source: 'ehentai', locale: const Locale('en')),
      (source: 'nhentai', locale: const Locale('en', 'US')),
      (source: 'jm', locale: const Locale('zh', 'CN')),
      (source: 'picacg', locale: const Locale('zh', 'CN')),
      (source: 'pixiv', locale: const Locale('zh', 'CN')),
    ];
    for (final item in cases) {
      final labels = onlineCardTagLabels(
        sourceKey: item.source,
        rawTags: raw,
        locale: item.locale,
      );
      expect(labels, raw, reason: '${item.source}/${item.locale} 必须逐字原样');
      expect(identical(labels, raw), isFalse, reason: '返回值必须是新列表');
    }
    // 与翻译生效时的对照：同一批数据在 zh+ehentai 下会被 trim 并剔空。
    expect(
      onlineCardTagLabels(
        sourceKey: 'ehentai',
        rawTags: raw,
        locale: const Locale('zh', 'CN'),
      ),
      const ['a'],
    );
  });

  // ── T4：保序去重（按显示文本） + 空串剔除 ────────────────────────────────
  test('T4 保序去重按显示文本、空串剔除、顺序保持', () {
    setTagTranslationsForTesting(_mockTableZh);
    List<String> map(List<String> raw) => onlineCardTagLabels(
          sourceKey: 'ehentai',
          rawTags: raw,
          locale: const Locale('zh', 'CN'),
        );

    // male/female 的 nakadashi 同译「中出」：按原始文本去重挡不住视觉重复。
    expect(map(const ['male:nakadashi', 'female:nakadashi']), const ['中出']);
    expect(map(const ['female:catgirl', 'female:catgirl']), const ['猫女']);
    expect(map(const ['', '  ', ' female:catgirl ']), const ['猫女']);
    expect(
      map(const ['female:catgirl', 'female:fox girl']),
      const ['猫女', '狐女'],
    );
  });

  // ── T5 / T6：表未 ready 回退、ready 后变中文；简繁走不同资源 ─────────────
  group('T5/T6 · 翻译表生命周期', () {
    test('T5 表未 ready 回原文，`loadTagTranslations()` 之后变中文', () async {
      _installMockAssets();
      resetTagTranslationsForTesting();
      const raw = ['parody:azur lane'];
      const zh = Locale('zh', 'CN');

      expect(
        onlineCardTagLabels(sourceKey: 'ehentai', rawTags: raw, locale: zh),
        raw,
      );
      expect(tagTranslationsReady, isFalse);

      await loadTagTranslations();

      expect(tagTranslationsReady, isTrue);
      expect(
        onlineCardTagLabels(sourceKey: 'ehentai', rawTags: raw, locale: zh),
        const ['碧蓝航线'],
      );
    });

    test('T6 繁体走 tags_tw.json，简体走 tags.json', () async {
      _installMockAssets();
      resetTagTranslationsForTesting();
      await Future.wait<void>([loadTagTranslations(), loadTagTranslationsTW()]);

      expect(
        onlineCardTagLabels(
          sourceKey: 'ehentai',
          rawTags: const ['parody:azur lane', 'language:chinese'],
          locale: const Locale('zh', 'CN'),
        ),
        const ['碧蓝航线', '汉语'],
      );
      expect(
        onlineCardTagLabels(
          sourceKey: 'ehentai',
          rawTags: const ['parody:azur lane', 'language:chinese'],
          locale: const Locale('zh', 'TW'),
        ),
        const ['碧藍航線', '漢語'],
      );
    });
  });

  // ── T7：原始值只读 ───────────────────────────────────────────────────────
  test('T7 入参不被修改，返回值不是同一个对象', () {
    setTagTranslationsForTesting(_mockTableZh);
    final raw = <String>['female:catgirl', 'parody:azur lane'];

    final translated = onlineCardTagLabels(
      sourceKey: 'ehentai',
      rawTags: raw,
      locale: const Locale('zh', 'CN'),
    );
    expect(raw, const ['female:catgirl', 'parody:azur lane']);
    expect(raw, hasLength(2));
    expect(identical(translated, raw), isFalse);
    // 翻译生效分支返回 unmodifiable（契约允许，但不要求"恒为"）。
    expect(() => translated.add('x'), throwsUnsupportedError);

    final passthrough = onlineCardTagLabels(
      sourceKey: 'ehentai',
      rawTags: raw,
      locale: const Locale('en'),
    );
    expect(raw, const ['female:catgirl', 'parody:azur lane']);
    expect(identical(passthrough, raw), isFalse);
    expect(() => passthrough.add('x'), returnsNormally);
  });

  // ── T8（前半）：观测构造器 ───────────────────────────────────────────────
  group('T8 · buildNetworkFavoritesTagObservations', () {
    test('EH/NH 产出观测，其它源与类型不匹配一律跳过', () {
      final eh = _eh('1', const ['female:uniq-t8-eh']);
      final nh = _nh('2', const ['uniq-t8-nh']);
      const jm = JmComicBrief(
        id: '422000',
        title: 'JM 作品',
        author: '作者甲',
        coverUrl: 'https://offline.invalid/jm.png',
        tags: ['jm 标签'],
      );

      final ehObs = buildNetworkFavoritesTagObservations(
        sourceKey: 'ehentai',
        items: [eh],
        operationId: 'op-t8-eh',
      );
      expect(ehObs, hasLength(1));
      expect(ehObs.single.source, 'ehentai');
      expect(ehObs.single.context, 'network-favorites');
      expect(ehObs.single.flat, const ['female:uniq-t8-eh']);
      expect(ehObs.single.operationId, 'op-t8-eh');

      final nhObs = buildNetworkFavoritesTagObservations(
        sourceKey: 'nhentai',
        items: [nh],
        operationId: 'op-t8-nh',
      );
      expect(nhObs, hasLength(1));
      expect(nhObs.single.flat, const ['uniq-t8-nh']);

      // 非目标源：一个都不投递。
      expect(
        buildNetworkFavoritesTagObservations(
          sourceKey: 'jm',
          items: [jm],
          operationId: 'op-t8-jm',
        ),
        isEmpty,
      );
      // 目标源但类型不匹配（自定义源 / 误传的扁平条目）：不得污染清单。
      expect(
        buildNetworkFavoritesTagObservations(
          sourceKey: 'ehentai',
          items: [jm],
          operationId: 'op-t8-eh-jm',
        ),
        isEmpty,
      );
      expect(
        buildNetworkFavoritesTagObservations(
          sourceKey: 'nhentai',
          items: [eh],
          operationId: 'op-t8-nh-eh',
        ),
        isEmpty,
      );
      // 空 tags 不产生观测。
      expect(
        buildNetworkFavoritesTagObservations(
          sourceKey: 'ehentai',
          items: [_eh('3', const [])],
          operationId: 'op-t8-empty',
        ),
        isEmpty,
      );
    });
  });

  // ── 页面级：T9 / T10 / T11 / T12 / T8b / T13 ─────────────────────────────
  group('网络收藏页', () {
    /// 交替推进真实 IO 与 fake 微任务：观测链路会写文件，
    /// 纯 `pumpAndSettle()` 不会让真实 IO 完成。
    ///
    /// 每个用例末尾都必须调到"队列确实排空"为止：`UntranslatedTagCoordinator`
    /// 的队列是**进程级单例**，而在 fake-async 区域发起的挂起任务一旦跨过用例
    /// 边界就会永久占住队首（其 Zone 已销毁），把后面所有用例的投递一起堵死。
    /// 这类"整体通过、单独通过、组合失败"的假象极难定位，所以这里统一给足轮次。
    Future<void> settleTagPipeline(WidgetTester tester,
        {int rounds = 300}) async {
      for (var round = 0; round < rounds; round++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 2)));
        await tester.pump();
      }
    }

    Future<void> pumpPage(
      WidgetTester tester,
      _Source fixture, {
      required Locale locale,
    }) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      ComicSource.sources
        ..clear()
        ..add(fixture.source);
      await tester.pumpWidget(MaterialApp(
        // R11：`locale` / `supportedLocales` / `localizationsDelegates`
        // 三件套缺一不可，否则 zh_CN 会回落成 en_US。
        locale: locale,
        supportedLocales: const [
          Locale('zh', 'CN'),
          Locale('zh', 'TW'),
          Locale('en', 'US'),
        ],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        home: Scaffold(
          body: NetworkFavoriteWidget(
            // 每个 fixture 一个 identity key：同一个用例里连续 pump 两个源时，
            // 不加 key 会让 Flutter 复用同一个 State（`didUpdateWidget` 里
            // `source.key` 相同 → 不会重新 `_load`），第二个断言就永远是空 loads。
            key: ObjectKey(fixture),
            source: fixture.source,
            onExitSource: () {},
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    // ⚠️ 观测用例必须**合并成一个 testWidgets 并排在页面组最前**：
    // `UntranslatedTagCoordinator` 的串行队列是进程级单例，首个访问它的用例
    // 决定了队列 future 所属的 fake-async Zone。若该用例结束前队列没排空，
    // 之后任何用例的 `observeBatch` 都会排在一个永不完成的 future 后面
    // （表现为：单独跑绿、组合跑红，且 `pending` 一直是 0）。
    testWidgets('T13 + T8b 观测：显式 loadTagTranslations() 且翻页不重复记账',
        (tester) async {
      _installMockAssets();
      resetTagTranslationsForTesting();
      expect(tagTranslationsReady, isFalse);

      // ── T13：表未 ready 进页面 → 页面自己 load → 未知词必须落盘 ──
      const unknown = 'female:uniq-t13-unknown';
      final first = _Source(key: 'ehentai', page1: [
        _eh('t13', const [unknown, 'female:catgirl']),
      ]);
      await pumpPage(tester, first, locale: const Locale('zh', 'CN'));
      await settleTagPipeline(tester);

      final records = UntranslatedTagRepository.instance.records;
      final record =
          records.where((item) => item.rawTag.contains('uniq-t13-unknown'));
      expect(record, hasLength(1),
          reason: '页面在投递前显式 loadTagTranslations()，表 ready 后才能记账');
      expect(record.single.contexts, contains('network-favorites'));
      expect(
        records.where((item) => item.rawTag.contains('catgirl')).length,
        0,
        reason: '已译出的词不该进待翻译清单',
      );
      expect(UntranslatedTagCoordinator.instance.pendingOperationCount, 0,
          reason: '不得留下被 hold 的观测（State 卸载后无人重放）');

      // ── T8b：翻页只投递本页新增条目 ──
      const dupTag = 'female:uniq-t8b-dup';
      const newTag = 'female:uniq-t8b-new';
      // 12 条让网格可滚动（1200dp / 2 列 × 164dp ≈ 6 行 > 视口 900）。
      final second = _Source(
        key: 'ehentai',
        page1: [
          _eh('t8b-dup', const [dupTag]),
          for (var i = 0; i < 11; i++) _eh('t8b-f$i', const []),
        ],
        page2: [
          _eh('t8b-dup', const [dupTag]),
          _eh('t8b-new', const [newTag]),
        ],
      );
      await pumpPage(tester, second, locale: const Locale('zh', 'CN'));
      await settleTagPipeline(tester);
      expect(second.loads, [1]);

      // 触底 → 第 2 页：重复条目被 `existing.add` 过滤，只有新条目进 `added`。
      await tester.drag(find.byType(GridView), const Offset(0, -4000));
      await tester.pumpAndSettle();
      expect(second.loads, [1, 2]);
      await settleTagPipeline(tester);

      UntranslatedTagRecord? recordFor(String needle) {
        for (final record in UntranslatedTagRepository.instance.records) {
          if (record.rawTag.contains(needle)) return record;
        }
        return null;
      }

      expect(recordFor('uniq-t8b-new'), isNotNull, reason: '第 2 页新条目必须记账');
      expect(recordFor('uniq-t8b-dup')?.encounterCount, 1,
          reason: '第 1 页条目不得因翻页被重复投递');
      expect(tester.takeException(), isNull);
    });

    testWidgets('T9 中文 EH 卡片显示译名且无 namespace 残留', (tester) async {
      _installMockAssets();
      final fixture = _Source(key: 'ehentai', page1: [
        _eh('t9', const [
          'parody:azur lane',
          'language:chinese',
          'female:catgirl',
          'other:full color',
        ]),
      ]);
      await pumpPage(tester, fixture, locale: const Locale('zh', 'CN'));

      expect(find.text('碧蓝航线'), findsOneWidget);
      expect(find.text('汉语'), findsOneWidget);
      expect(find.text('猫女'), findsOneWidget);
      expect(find.text('全彩'), findsOneWidget);
      expect(find.textContaining('parody:'), findsNothing);
      expect(find.textContaining('language:'), findsNothing);
      expect(tester.takeException(), isNull);
      await settleTagPipeline(tester, rounds: 400);
    });

    testWidgets('T9 翻译表晚于首帧 ready 时自动变中文（无需切页）', (tester) async {
      // 构造 W6 的真实时序：进页面时翻译表**尚未就绪**（资产返回空表），
      // 首帧必须是原文；表在之后就绪时必须自动重画，不靠切页 / 下拉刷新。
      //
      // 不用"让资产加载失败"或"挂起资产请求"来构造未就绪：失败路径在 fake-async
      // 里会额外冒出一个与本次改动无关的框架级 ArgumentError，挂起则会让测试结束
      // 时留下跨用例的 pending future，噪声都大于判别力。
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler('flutter/assets', (message) async =>
          ByteData.sublistView(Uint8List.fromList(utf8.encode('{}'))));
      addTearDown(() {
        messenger.setMockMessageHandler('flutter/assets', null);
        resetTagTranslationsForTesting();
      });
      resetTagTranslationsForTesting();

      final fixture = _Source(key: 'ehentai', page1: [
        _eh('t9b', const ['female:catgirl']),
      ]);
      await pumpPage(tester, fixture, locale: const Locale('zh', 'CN'));
      expect(tagTranslationsReady, isTrue, reason: '空表也算 ready');
      expect(find.text('female:catgirl'), findsOneWidget);
      expect(find.text('猫女'), findsNothing);

      // 表在别处就绪：`tagTranslationChanges` 触发纯重建，不需要切页。
      setTagTranslationsForTesting(_mockTableZh);
      // `setTagTranslationsForTesting` 只清缓存、不广播；真实路径是
      // `loadTagTranslations()` 成功后自己 `tagTranslationChanges.value++`。
      tagTranslationChanges.value++;
      await tester.pumpAndSettle();

      expect(find.text('猫女'), findsOneWidget);
      expect(find.text('female:catgirl'), findsNothing);
      expect(fixture.loads, [1], reason: '重建不得引发联网重拉');
      expect(tester.takeException(), isNull);
      await settleTagPipeline(tester);
    });

    testWidgets('T10 英文界面保持原始串，不出现中文', (tester) async {
      _installMockAssets();
      appdata.settings[50] = 'en';
      final fixture = _Source(key: 'ehentai', page1: [
        _eh('t10', const ['parody:azur lane', 'female:catgirl']),
      ]);
      await pumpPage(tester, fixture, locale: const Locale('en', 'US'));

      expect(find.text('parody:azur lane'), findsOneWidget);
      expect(find.text('female:catgirl'), findsOneWidget);
      expect(find.text('碧蓝航线'), findsNothing);
      expect(find.text('猫女'), findsNothing);
      expect(tester.takeException(), isNull);
      await settleTagPipeline(tester);
    });

    testWidgets('T11 JM 卡片标签与改动前逐字相同', (tester) async {
      _installMockAssets();
      final fixture = _Source(key: 'jm', page1: [
        const JmComicBrief(
          id: '422000',
          title: 'JM 作品',
          author: '作者甲',
          coverUrl: 'https://offline.invalid/jm.png',
          tags: ['female:catgirl', 'language:chinese'],
        ),
      ]);
      await pumpPage(tester, fixture, locale: const Locale('zh', 'CN'));

      expect(find.text('female:catgirl'), findsOneWidget);
      expect(find.text('language:chinese'), findsOneWidget);
      expect(find.text('猫女'), findsNothing);
      expect(find.text('汉语'), findsNothing);
      expect(tester.takeException(), isNull);
      await settleTagPipeline(tester);
    });

    testWidgets('T12 翻译表 ready 触发重建但不联网重拉', (tester) async {
      _installMockAssets();
      final fixture = _Source(key: 'ehentai', page1: [
        _eh('t12', const ['female:catgirl']),
      ]);
      await pumpPage(tester, fixture, locale: const Locale('zh', 'CN'));
      expect(fixture.loads, [1]);

      // 模拟"表在另一处 ready"：只动 notifier，不碰数据层。
      tagTranslationChanges.value++;
      await tester.pumpAndSettle();

      expect(fixture.loads, [1], reason: '监听回调里禁止 _load()（067 R11 同型）');
      expect(find.text('猫女'), findsOneWidget);

      // 改「标签行数」设置同理：只重建，不联网。
      appdata.settings[comicTileDisplayConfigSettingIndex] =
          jsonEncode({'online': {'tagRows': 3, 'showTags': true, 'showId': true}});
      App.notifyDisplaySettingsChanged();
      await tester.pumpAndSettle();
      expect(fixture.loads, [1]);
      await settleTagPipeline(tester);
    });
  });
}
