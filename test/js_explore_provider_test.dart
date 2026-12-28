/// JS 探索适配器测试：四种 venera 页面类型 → 本仓探索契约的映射、
/// 续页游标、错误归类、老索引占位/补探，以及注册进 ExploreRegistry 后的描述符。
///
/// 为什么全部用注入的 fake 调用器：`flutter_qjs` 的原生库在 `flutter test`
/// 环境不可用（`Failed to load dynamic library 'flutter_qjs_plugin.dll'`），
/// 映射逻辑不能只能靠真机验证。JS 表达式生成本身是纯函数，另外单独断言。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_provider.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/explore/providers/js_explore_provider.dart';
import 'package:picakeep/network/base_comic.dart';

const String _jsKey = 'demo';
const String _sourceKey = 'custom_js_demo';

JsExplorePageRecord _page(String title, String type) =>
    JsExplorePageRecord(title: title, type: type);

Map<String, Object?> _comic(String id, String title) => <String, Object?>{
      'id': id,
      'title': title,
      'cover': 'https://cover/$id.jpg',
      'tags': <String>['tag'],
    };

JsExploreProvider _provider({
  List<JsExplorePageRecord> pages = const <JsExplorePageRecord>[],
  JsExploreMethodProbe? methodProbe,
  JsExplorePageInvoker? invoker,
  JsExploreStructureProbe? structureProbe,
}) =>
    JsExploreProvider(
      jsKey: _jsKey,
      sourceKey: _sourceKey,
      sourceName: '自定-演示源',
      pages: pages,
      isLoggedInGetter: () => false,
      contextFingerprintGetter: () => 'fp-demo',
      methodProbe: methodProbe,
      pageInvoker: invoker,
      structureProbe: structureProbe,
    );

ExploreRequest _request({
  String entryId = 'explore_0',
  String? continuation,
  ExploreCategoryTarget? category,
  String? categoryId,
}) =>
    ExploreRequest(
      sessionId: 'session-1',
      sourceKey: _sourceKey,
      entryId: entryId,
      continuation: continuation,
      category: category,
      categoryId: categoryId,
    );

void main() {
  group('multiPartPage（概览：数组形态）', () {    test('每个 part 一个分区，漫画转成 BaseComic', () async {
      final calls = <(int, JsExploreLoadMethod, Object?)>[];
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (index, method, argument) async {
          calls.add((index, method, argument));
          return <Object?>[
            <String, Object?>{
              'title': '推荐',
              'comics': <Object?>[_comic('1', 'A'), _comic('2', 'B')],
            },
            // 空分区不该出现在概览里（只有标题没有内容的分区是噪音）。
            <String, Object?>{
              'title': '空分区',
              'comics': <Object?>[],
            },
          ];
        },
      );
      final result = await provider.loadOverview(_request());
      expect(result.isSuccess, isTrue, reason: '${result.errorOrNull}');
      final sections = result.dataOrNull!.sections;
      expect(sections, hasLength(1));
      expect(sections.single.title, '推荐');
      expect(sections.single.entryId, 'explore_0');
      expect(sections.single.items.map((c) => c.id), <String>['1', '2']);
      expect(sections.single.items.first.title, 'A');
      // JS 漫画统一转成 CustomComic，sourceKey 必须是带 `custom_js_` 前缀的形态
      // （详情页 / 历史 / 收藏都按这个形态归档）。
      expect(
        (sections.single.items.first as CustomComic).sourceKey,
        _sourceKey,
      );
      // 概览类型按契约传 null（非分页类型的 page 参数恒为 null）。
      expect(calls.single.$1, 0);
      expect(calls.single.$2, JsExploreLoadMethod.load);
      expect(calls.single.$3, isNull);
    });

    test('源返回单个 part 对象 / 字典形态也能容错', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <String, Object?>{
          '热播': <Object?>[_comic('1', 'A')],
          '新作': <Object?>[_comic('2', 'B')],
        },
      );
      final result = await provider.loadOverview(_request());
      expect(result.isSuccess, isTrue);
      expect(result.dataOrNull!.sections.map((s) => s.title),
          <String>['热播', '新作']);
    });
  });

  group('singlePageWithMultiPart（概览：字典形态）', () {
    test('字典键作为分区标题', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('主页', 'singlePageWithMultiPart')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <String, Object?>{
          '今日更新': <Object?>[_comic('1', 'A')],
          '注目作品': <Object?>[_comic('2', 'B')],
        },
      );
      final result = await provider.loadOverview(_request());
      expect(result.isSuccess, isTrue);
      final sections = result.dataOrNull!.sections;
      expect(sections.map((s) => s.title), <String>['今日更新', '注目作品']);
      expect(sections.first.items.single.id, '1');
    });
  });

  group('multiPageComicList（列表 + 续页）', () {
    test('load(page)：页码 1-based、maxPage 决定 nextToken', () async {
      final arguments = <Object?>[];
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('最新', 'multiPageComicList')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, argument) async {
          arguments.add(argument);
          final page = argument as int;
          return <String, Object?>{
            'comics': <Object?>[_comic('$page', 'P$page')],
            'maxPage': 3,
          };
        },
      );

      final first = await provider.loadComics(_request());
      expect(first.isSuccess, isTrue, reason: '${first.errorOrNull}');
      expect(first.dataOrNull!.items.single.id, '1');
      expect(first.dataOrNull!.nextToken, '2');
      expect(first.dataOrNull!.totalPages, 3);
      expect(arguments, <Object?>[1]);

      final second = await provider.loadComics(_request(continuation: '2'));
      expect(second.dataOrNull!.nextToken, '3');
      expect(arguments.last, 2);

      final third = await provider.loadComics(_request(continuation: '3'));
      expect(third.dataOrNull!.nextToken, isNull);
      expect(third.dataOrNull!.hasMore, isFalse);
      expect(arguments.last, 3);
    });

    test('maxPage 缺失时按「本页是否为空」推断，不留假分页', () async {
      var page = 0;
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('更新', 'multiPageComicList')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, argument) async {
          page = argument as int;
          return <String, Object?>{
            'comics': page == 1 ? <Object?>[_comic('1', 'A')] : <Object?>[],
          };
        },
      );
      final first = await provider.loadComics(_request());
      expect(first.dataOrNull!.nextToken, '2');
      expect(first.dataOrNull!.totalPages, isNull);
      final second = await provider.loadComics(_request(continuation: '2'));
      expect(second.dataOrNull!.nextToken, isNull, reason: '空页必须终止');
    });

    test('loadNext(next)：首页传 null，续页用站点令牌', () async {
      final arguments = <Object?>[];
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('eh latest', 'multiPageComicList')],
        methodProbe: (_) async => JsExploreLoadMethod.loadNext,
        invoker: (_, method, argument) async {
          arguments.add(argument);
          expect(method, JsExploreLoadMethod.loadNext);
          if (argument == null) {
            return <String, Object?>{
              'comics': <Object?>[_comic('1', 'A')],
              'next': 'https://e-hentai.org/?next=2',
            };
          }
          return <String, Object?>{
            'comics': <Object?>[_comic('2', 'B')],
          };
        },
      );
      final first = await provider.loadComics(_request());
      expect(first.dataOrNull!.nextToken, 'https://e-hentai.org/?next=2');
      final second = await provider.loadComics(
          _request(continuation: 'https://e-hentai.org/?next=2'));
      expect(second.dataOrNull!.nextToken, isNull);
      expect(arguments, <Object?>[null, 'https://e-hentai.org/?next=2']);
    });

    test('非法续页游标 → invalidArgument（不静默回到第一页）', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('最新', 'multiPageComicList')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <String, Object?>{'comics': <Object?>[]},
      );
      final result =
          await provider.loadComics(_request(continuation: 'not-a-number'));
      expect(result.errorOrNull?.code, ExploreErrorCode.invalidArgument);
    });

    test('load 返回非对象 → parse 错误', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('最新', 'multiPageComicList')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <Object?>[],
      );
      final result = await provider.loadComics(_request());
      expect(result.errorOrNull?.code, ExploreErrorCode.parse);
    });
  });

  group('mixed（首页概览 + 同一入口续页）', () {
    test('首页分区 + 裸列表挂「查看更多」，续页从第 2 页开始', () async {
      final arguments = <Object?>[];
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('nhentai', 'mixed')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, argument) async {
          arguments.add(argument);
          if (argument == null) {
            return <String, Object?>{
              'data': <Object?>[
                <String, Object?>{
                  'title': 'Popular Now',
                  'comics': <Object?>[_comic('p1', 'P1')],
                },
                <Object?>[_comic('n1', 'N1')],
              ],
              'maxPage': 3,
            };
          }
          final page = argument as int;
          return <String, Object?>{
            'data': <Object?>[
              <Object?>[_comic('p$page', 'P$page')],
            ],
            'maxPage': 3,
          };
        },
      );

      final overview = await provider.loadOverview(_request());
      expect(overview.isSuccess, isTrue, reason: '${overview.errorOrNull}');
      final sections = overview.dataOrNull!.sections;
      expect(sections, hasLength(2));
      expect(sections[0].title, 'Popular Now');
      // 只有裸列表分区可继续翻页；分区对象来自首页、没有「更多」。
      expect(sections[0].moreEntryId, isNull);
      expect(sections[1].moreEntryId, 'explore_0');
      expect(sections[1].moreTarget?.kind, 'section');
      expect(arguments, <Object?>[null]);

      final list = await provider.loadComics(_request(
        category:
            ExploreCategoryTarget(kind: 'section', value: sections[1].id),
        categoryId: sections[1].id,
      ));
      expect(list.isSuccess, isTrue, reason: '${list.errorOrNull}');
      expect(list.dataOrNull!.items.single.id, 'p2');
      expect(list.dataOrNull!.nextToken, '3');
      expect(arguments.last, 2, reason: '首页已经展示过 page 1，续页从 2 开始');
    });

    test('maxPage 缺失时仍给出「更多」（列表在空页处自然终止）', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('nhentai', 'mixed')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <String, Object?>{
          'data': <Object?>[
            <Object?>[_comic('1', 'A')],
          ],
        },
      );
      final overview = await provider.loadOverview(_request());
      final sections = overview.dataOrNull!.sections;
      expect(sections.single.moreEntryId, 'explore_0');
    });
  });

  group('入口类型与接口不匹配时如实报 unsupported', () {
    test('multiPageComicList 没有概览', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('最新', 'multiPageComicList')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <String, Object?>{'comics': <Object?>[]},
      );
      final result = await provider.loadOverview(_request());
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });

    test('多分区入口走列表接口 → unsupported', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <Object?>[],
      );
      final result = await provider.loadComics(_request());
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });

    test('未知入口 ID → invalidArgument', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, ___) async => <Object?>[],
      );
      final result =
          await provider.loadComics(_request(entryId: 'explore_9'));
      expect(result.errorOrNull?.code, ExploreErrorCode.invalidArgument);
    });

    test('源没有 load/loadNext → unsupported，而不是崩', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
        methodProbe: (_) async => null,
        invoker: (_, __, ___) async => <Object?>[],
      );
      final result = await provider.loadOverview(_request());
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });

    test('分类目录如实失败', () async {
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
      );
      final result = await provider.loadDirectory(_request());
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });
  });

  group('运行期不可用 / 源抛错的安全降级', () {
    test('引擎建不起来（默认调用器 + 未装载）→ 可重试的 network 错误，不抛异常', () async {
      // 测试环境没有 JsSourceStore → 归因层把它判成「启动装载未完成」。
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
      );
      final result = await provider.loadOverview(_request());
      expect(result.errorOrNull?.code, ExploreErrorCode.network);
      // 文案必须说出**病因 + 出路**，不能只有「初始化失败」四个字：
      // 后者既不能定位，也没告诉用户重试有没有意义。
      expect(result.errorOrNull!.message, contains('还没有装载'));
      expect(result.errorOrNull!.message, contains('重启应用'));
    });

    test('源抛 403 → accessDenied；Not logged in → loginRequired；其它 → network',
        () async {
      Future<ExploreResult<ExploreOverview>> run(Object error) => _provider(
            pages: <JsExplorePageRecord>[_page('首页', 'multiPartPage')],
            methodProbe: (_) async => JsExploreLoadMethod.load,
            invoker: (_, __, ___) async => throw error,
          ).loadOverview(_request());

      expect((await run(Exception('Invalid status code: 403'))).errorOrNull?.code,
          ExploreErrorCode.accessDenied);
      expect((await run(Exception('Not logged in'))).errorOrNull?.code,
          ExploreErrorCode.loginRequired);
      expect((await run(StateError('boom'))).errorOrNull?.code,
          ExploreErrorCode.network);
      expect(
        (await run(TypeError())).errorOrNull?.code,
        ExploreErrorCode.parse,
        reason: 'JS 侧 TypeError 说明源解析/执行出错',
      );
    });
  });

  group('老索引（结构未知）的运行期补探', () {
    test('占位入口：补探成功后直接加载，且只补探一次', () async {
      var probes = 0;
      final arguments = <Object?>[];
      final provider = _provider(
        // pages 为空 = 老索引没有 explorePages。
        structureProbe: () async {
          probes++;
          return <JsExplorePageRecord>[
            _page('首页', 'multiPartPage'),
            _page('最新', 'multiPageComicList'),
          ];
        },
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, argument) async {
          arguments.add(argument);
          if (argument == null) {
            // 概览调用（multiPartPage 传 null）。
            return <Object?>[
              <String, Object?>{
                'title': '推荐',
                'comics': <Object?>[_comic('1', 'A')],
              },
            ];
          }
          // 列表调用（multiPageComicList 传页码）。
          return <String, Object?>{
            'comics': <Object?>[_comic('2', 'B')],
          };
        },
      );
      final overview = await provider.loadOverview(_request());
      expect(overview.isSuccess, isTrue, reason: '${overview.errorOrNull}');
      expect(overview.dataOrNull!.sections.single.title, '推荐');
      expect(probes, 1);
      expect(arguments, <Object?>[null]);

      // 第 2 个入口依赖补探出来的页列表。
      final list = await provider.loadComics(_request(entryId: 'explore_1'));
      expect(list.isSuccess, isTrue, reason: '${list.errorOrNull}');
      expect(probes, 1, reason: '补探结果缓存，不能每次加载都重建引擎去问');
    });

    test('补探不到结构 → unsupported 说明，而不是假数据', () async {
      final provider = _provider(
        structureProbe: () async => null,
        methodProbe: (_) async => JsExploreLoadMethod.load,
      );
      final result = await provider.loadOverview(_request());
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });
  });

  group('描述符', () {
    test('每个 explore 页一个 recommend 入口，requiresLogin 为 false', () {
      final provider = _provider(pages: <JsExplorePageRecord>[
        _page('首页', 'multiPartPage'),
        _page('最新', 'multiPageComicList'),
        _page('混合', 'mixed'),
      ]);
      final descriptor = provider.descriptor;
      expect(descriptor.sourceKey, _sourceKey);
      expect(descriptor.name, '自定-演示源');
      expect(descriptor.requiresLogin, isFalse);
      expect(descriptor.entries.map((e) => e.id),
          <String>['explore_0', 'explore_1', 'explore_2']);
      expect(descriptor.entries.map((e) => e.label),
          <String>['首页', '最新', '混合']);
      expect(
        descriptor.entries
            .every((e) => e.kind == ExploreSectionKind.recommend),
        isTrue,
      );
      // 探索页签候选：每个入口都能作为「推荐入口」被选中。
      expect(descriptor.entries.every((e) => e.availableAsTab), isTrue);
    });

    test('未知类型被跳过；标题为空回落到源名', () {
      final provider = _provider(pages: <JsExplorePageRecord>[
        _page('未知', 'someFutureType'),
        _page('', 'multiPartPage'),
      ]);
      final descriptor = provider.descriptor;
      expect(descriptor.entries, hasLength(1));
      expect(descriptor.entries.single.id, 'explore_1');
      expect(descriptor.entries.single.label, '自定-演示源');
    });

    test('结构未知时给一个占位入口（源名）', () {
      final provider = _provider();
      final descriptor = provider.descriptor;
      expect(descriptor.entries, hasLength(1));
      expect(descriptor.entries.single.id, 'explore_0');
      expect(descriptor.entries.single.label, '自定-演示源');
    });

    test('isLoggedIn / contextFingerprint 每次实时读取', () {
      var loggedIn = false;
      var fingerprint = 'a';
      final provider = JsExploreProvider(
        jsKey: _jsKey,
        sourceKey: _sourceKey,
        sourceName: '源',
        pages: const <JsExplorePageRecord>[],
        isLoggedInGetter: () => loggedIn,
        contextFingerprintGetter: () => fingerprint,
      );
      expect(provider.isLoggedIn, isFalse);
      loggedIn = true;
      expect(provider.isLoggedIn, isTrue);
      expect(provider.contextFingerprint, 'a');
      fingerprint = 'b';
      expect(provider.contextFingerprint, 'b');
    });
  });

  group('注册进 ExploreRegistry', () {
    late Map<String, JsSourceRecord> originalIndex;

    setUp(() {
      originalIndex = Map<String, JsSourceRecord>.from(JsSources.index);
      JsSources.index = <String, JsSourceRecord>{};
    });

    tearDown(() {
      JsSources.index = originalIndex;
    });

    JsSourceRecord record(
      String key, {
      List<JsExplorePageRecord>? pages,
      List<String> capabilities = const <String>['explore'],
    }) =>
        JsSourceRecord(
          key: key,
          name: '演示源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          declaredCapabilities: capabilities,
          explorePages: pages,
        );

    test('索引里有探索结构 → 注册为 custom_js_ 源，入口正确', () {
      JsSources.index = <String, JsSourceRecord>{
        'demo': record('demo', pages: <JsExplorePageRecord>[
          _page('首页', 'multiPartPage'),
          _page('最新', 'multiPageComicList'),
        ]),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);

      final sources = registry.listSources();
      expect(sources, hasLength(1));
      expect(sources.single.sourceKey, _sourceKey);
      expect(sources.single.requiresLogin, isFalse);
      expect(sources.single.entries.map((e) => e.label),
          <String>['首页', '最新']);
      // 能在注册表里按 sourceKey 找到 Provider（页面走的就是这条路径）。
      expect(registry.providerOf(_sourceKey), isA<JsExploreProvider>());
      expect(registry.describe(_sourceKey)!.entries, hasLength(2));
    });

    test('明确没有 explore（[]）→ 不注册', () {
      JsSources.index = <String, JsSourceRecord>{
        'demo': record('demo', pages: const <JsExplorePageRecord>[]),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      expect(registry.listSources(), isEmpty);
    });

    test('老索引（null）+ 声明了 explore 能力 → 占位注册', () {
      JsSources.index = <String, JsSourceRecord>{
        'demo': record('demo'),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      final sources = registry.listSources();
      expect(sources, hasLength(1));
      expect(sources.single.entries, hasLength(1));
      expect(sources.single.entries.single.id, 'explore_0');
    });

    test('老索引（null）+ 能力位明确没有 explore → 不注册', () {
      JsSources.index = <String, JsSourceRecord>{
        'demo': record('demo', capabilities: const <String>['search', 'comic']),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      expect(registry.listSources(), isEmpty);
    });

    test('老索引（null）+ 没有能力位（更老的索引）→ 不注册', () {
      // 没有能力位就无法确认「源声明了 explore」；占位注册会给它凭空多一个
      // 打开就报错的空页签。静态升级已经能给有 .js 的源补出结构，这里保守跳过。
      JsSources.index = <String, JsSourceRecord>{
        'demo': record('demo', capabilities: const <String>[]),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      expect(registry.listSources(), isEmpty);
    });

    test('多个 JS 源各自注册；未安装的 key 不受影响', () {
      JsSources.index = <String, JsSourceRecord>{
        'alpha': record('alpha', pages: <JsExplorePageRecord>[
          _page('A', 'multiPartPage'),
        ]),
        'beta': record('beta', pages: <JsExplorePageRecord>[
          _page('B', 'mixed'),
        ]),
        'gamma': record('gamma',
            pages: const <JsExplorePageRecord>[], capabilities: const []),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      expect(
        registry.listSources().map((s) => s.sourceKey),
        <String>['custom_js_alpha', 'custom_js_beta'],
      );
    });

    group('增量同步（运行期导入/卸载）', () {
      test('App 运行期间新装的源，下次 refreshContext 就进注册表', () {
        final registry = ExploreRegistry();
        ExploreBindings.syncJsSources(registry);
        expect(registry.listSources(), isEmpty);

        // 模拟导入：索引里多了一个源（install() 不会重跑）。
        JsSources.index = <String, JsSourceRecord>{
          'fresh': record('fresh', pages: <JsExplorePageRecord>[
            _page('新装源', 'multiPartPage'),
          ]),
        };
        final bindings = ExploreBindings.forTesting(registry);
        final changed = bindings.refreshContext();

        expect(registry.listSources().map((s) => s.sourceKey),
            <String>['custom_js_fresh']);
        expect(changed, contains('custom_js_fresh'),
            reason: '新源没有历史指纹，要按「变化」上报让页面重建 pane');
      });

      test('卸载的源从注册表摘掉', () {
        JsSources.index = <String, JsSourceRecord>{
          'gone': record('gone', pages: <JsExplorePageRecord>[
            _page('将被卸载', 'mixed'),
          ]),
        };
        final registry = ExploreRegistry();
        ExploreBindings.syncJsSources(registry);
        expect(registry.listSources(), hasLength(1));

        JsSources.index = <String, JsSourceRecord>{};
        ExploreBindings.syncJsSources(registry);
        expect(registry.listSources(), isEmpty);
        expect(registry.providerOf('custom_js_gone'), isNull);
      });

      test('形态未变时保持同一 Provider 实例（不打断进行中的请求）', () {
        JsSources.index = <String, JsSourceRecord>{
          'stable': record('stable', pages: <JsExplorePageRecord>[
            _page('稳定', 'multiPageComicList'),
          ]),
        };
        final registry = ExploreRegistry();
        ExploreBindings.syncJsSources(registry);
        final first = registry.providerOf('custom_js_stable');

        ExploreBindings.syncJsSources(registry);
        expect(
          identical(registry.providerOf('custom_js_stable'), first),
          isTrue,
          reason: 'ExploreRegistry._loadForContext 用 identical 判上下文变化',
        );
      });

      test('探索页结构被补探写回后，同步会换成新的描述符', () {
        JsSources.index = <String, JsSourceRecord>{
          'legacy': record('legacy'),
        };
        final registry = ExploreRegistry();
        ExploreBindings.syncJsSources(registry);
        final before = registry.describe('custom_js_legacy')!;
        expect(before.entries, hasLength(1));
        expect(before.entries.single.label, '演示源');

        // 模拟运行期补探把真实结构写回索引（`JsSources.recordExplorePages`）。
        JsSources.index = <String, JsSourceRecord>{
          'legacy': record('legacy', pages: <JsExplorePageRecord>[
            _page('首页', 'multiPartPage'),
            _page('最新', 'multiPageComicList'),
          ]),
        };
        ExploreBindings.syncJsSources(registry);
        final after = registry.describe('custom_js_legacy')!;
        expect(after.entries.map((e) => e.label), <String>['首页', '最新']);
      });

      test('只碰 JS 源前缀，其它源的注册不受影响', () {
        final registry = ExploreRegistry();
        final declarative = _FakeDeclarativeProvider();
        registry.register(declarative);
        JsSources.index = <String, JsSourceRecord>{
          'demo': record('demo', pages: <JsExplorePageRecord>[
            _page('演示', 'multiPartPage'),
          ]),
        };
        ExploreBindings.syncJsSources(registry);
        ExploreBindings.syncJsSources(registry);
        expect(registry.providerKeys, contains('custom_declarative'));
        expect(
          identical(registry.providerOf('custom_declarative'), declarative),
          isTrue,
        );
      });

      test('JS 源 key 含大写（Komiic）时按大小写不敏感索引，且同步幂等', () {
        // 真实源：`komiic.js` 的 key 是 `Komiic`（venera 原样保留）。
        const jsKey = 'Komiic';
        const prefixedKey = 'custom_js_Komiic';
        JsSources.index = <String, JsSourceRecord>{
          jsKey: record(jsKey, pages: <JsExplorePageRecord>[
            _page('首页', 'multiPartPage'),
          ]),
        };
        final registry = ExploreRegistry();
        ExploreBindings.syncJsSources(registry);

        // 页面拿的是描述符里的**原始** key，`providerOf` 必须命中。修复前这里返回
        // null → 探索页 `providerOf(key)!` 抛空 → release 下整页灰屏。
        final provider = registry.providerOf(prefixedKey);
        expect(provider, isA<JsExploreProvider>());
        expect(identical(registry.providerOf('custom_js_komiic'), provider),
            isTrue);
        // 注册进 Provider 的 sourceKey 保留原始大小写：页面展示、ComicSource.find
        // （精确匹配）与快照 ID 都用它，不能被归一化。
        expect(provider!.descriptor.sourceKey, prefixedKey);
        expect(registry.listSources().single.sourceKey, prefixedKey);
        expect(registry.listSourceStates().single.descriptor.sourceKey,
            prefixedKey);

        // 幂等：第二次同步不能换实例。修复前 `providerOf(归一化 key)` 恒 null，
        // 每次都走 register 换新 Provider，在途请求会被 `_loadForContext` 的
        // `identical` 判成「账号或站点已变化」。
        ExploreBindings.syncJsSources(registry);
        expect(identical(registry.providerOf(prefixedKey), provider), isTrue,
            reason: '形态未变时必须保持同一 Provider 实例');
        expect(registry.listSources().single.sourceKey, prefixedKey);
      });

      test('refreshContext 返回原始 sourceKey（结果页拿它与 widget.sourceKey 比较）', () {
        const jsKey = 'Komiic';
        const prefixedKey = 'custom_js_Komiic';
        JsSources.index = <String, JsSourceRecord>{
          jsKey: record(jsKey, pages: <JsExplorePageRecord>[
            _page('首页', 'multiPartPage'),
          ]),
        };
        final registry = ExploreRegistry();
        ExploreBindings.syncJsSources(registry);
        // 无历史指纹：本轮所有已注册源都算「变化」。
        final changed = ExploreBindings.forTesting(registry).refreshContext();
        expect(changed, contains(prefixedKey),
            reason: 'ExploreResultPage._verifyContext 用 '
                'changed.contains(widget.sourceKey)（原始 key）判重载；'
                '这里返回归一化小写会让大写源在账号/站点变化后不重载');
        expect(changed, isNot(contains('custom_js_komiic')));
      });

      test('大写 key 的 JS 源被卸载后，增量同步能把它摘掉', () {
        const jsKey = 'Komiic';
        const prefixedKey = 'custom_js_Komiic';
        JsSources.index = <String, JsSourceRecord>{
          jsKey: record(jsKey, pages: <JsExplorePageRecord>[
            _page('首页', 'multiPartPage'),
          ]),
        };
        final registry = ExploreRegistry();
        ExploreBindings.syncJsSources(registry);
        expect(registry.providerOf(prefixedKey), isNotNull);

        JsSources.index = <String, JsSourceRecord>{};
        ExploreBindings.syncJsSources(registry);
        expect(registry.providerOf(prefixedKey), isNull);
        expect(registry.providerKeys, isEmpty);
      });
    });
  });

  group('经 ExploreRegistry 的完整链路（续页句柄由 Registry 编解码）', () {
    test('multiPageComicList：首屏 → 续页游标回填 → 第 2 页', () async {
      final arguments = <Object?>[];
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('最新', 'multiPageComicList')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, argument) async {
          arguments.add(argument);
          final page = argument as int;
          return <String, Object?>{
            'comics': <Object?>[_comic('$page', 'P$page')],
            'maxPage': 2,
          };
        },
      );
      final registry = ExploreRegistry()..register(provider);
      final session = registry.createSession();
      final first = await registry.loadComics(ExploreRequest(
        sessionId: session,
        sourceKey: _sourceKey,
        entryId: 'explore_0',
      ));
      expect(first.isSuccess, isTrue, reason: '${first.errorOrNull}');
      final token = first.dataOrNull!.nextToken;
      expect(token, isNotNull, reason: 'Registry 应把页码换成不透明续页句柄');
      expect(token, isNot('2'), reason: '页面拿到的不能是裸页码');

      final second = await registry.loadComics(ExploreRequest(
        sessionId: session,
        sourceKey: _sourceKey,
        entryId: 'explore_0',
        continuation: token,
      ));
      expect(second.isSuccess, isTrue, reason: '${second.errorOrNull}');
      expect(second.dataOrNull!.items.single.id, '2');
      // 适配器收到的是 Registry 解出的**游标**（页码），不是句柄本身。
      expect(arguments, <Object?>[1, 2]);
      registry.releaseSession(session);
    });

    test('mixed「查看更多」：带分区目标的续页也能走通并继续翻页', () async {
      final arguments = <Object?>[];
      final provider = _provider(
        pages: <JsExplorePageRecord>[_page('nhentai', 'mixed')],
        methodProbe: (_) async => JsExploreLoadMethod.load,
        invoker: (_, __, argument) async {
          arguments.add(argument);
          if (argument == null) {
            return <String, Object?>{
              'data': <Object?>[
                <Object?>[_comic('n1', 'N1')],
              ],
              'maxPage': 3,
            };
          }
          final page = argument as int;
          return <String, Object?>{
            'data': <Object?>[
              <Object?>[_comic('n$page', 'N$page')],
            ],
            'maxPage': 3,
          };
        },
      );
      final registry = ExploreRegistry()..register(provider);
      final session = registry.createSession();
      const target = ExploreCategoryTarget(
          kind: 'section', value: 'explore_0:mixed_list_0');
      final overview = await registry.loadOverview(ExploreRequest(
        sessionId: session,
        sourceKey: _sourceKey,
        entryId: 'explore_0',
      ));
      final section = overview.dataOrNull!.sections.single;
      expect(section.moreEntryId, 'explore_0');

      final list = await registry.loadComics(ExploreRequest(
        sessionId: session,
        sourceKey: _sourceKey,
        entryId: 'explore_0',
        category: target,
        categoryId: section.id,
      ));
      expect(list.isSuccess, isTrue, reason: '${list.errorOrNull}');
      expect(list.dataOrNull!.items.single.id, 'n2');
      final token = list.dataOrNull!.nextToken;
      expect(token, isNotNull);

      final next = await registry.loadComics(ExploreRequest(
        sessionId: session,
        sourceKey: _sourceKey,
        entryId: 'explore_0',
        category: target,
        categoryId: section.id,
        continuation: token,
      ));
      expect(next.isSuccess, isTrue, reason: '${next.errorOrNull}');
      expect(next.dataOrNull!.items.single.id, 'n3');
      expect(next.dataOrNull!.nextToken, isNull);
      expect(arguments, <Object?>[null, 2, 3]);
      registry.releaseSession(session);
    });

    test('描述符里的每个入口都能被 Registry 校验到（不会「该源没有入口」）', () {
      final provider = _provider(pages: <JsExplorePageRecord>[
        _page('首页', 'multiPartPage'),
        _page('最新', 'multiPageComicList'),
        _page('混合', 'mixed'),
      ]);
      final registry = ExploreRegistry()..register(provider);
      for (final entry in provider.descriptor.entries) {
        final resolved = registry.validate(ExploreRequest(
          sessionId: registry.createSession(),
          sourceKey: _sourceKey,
          entryId: entry.id,
        ));
        expect(resolved.isSuccess, isTrue, reason: '${entry.id}: ${resolved.errorOrNull}');
      }
    });
  });

  group('JS 表达式生成（数组下标调用）', () {
    test('index 走方括号下标，不是点号', () {
      final script = buildJsExplorePageCallScript(
        index: 2,
        method: JsExploreLoadMethod.loadNext,
        argument: 'https://e/x?next=a',
      );
      expect(script, contains('explore[2].loadNext'));
      expect(script, isNot(contains('explore.2')));
      // this 绑到源实例：真实源用箭头函数会忽略它，普通方法也能拿到 this.baseUrl。
      expect(script, contains('.call(globalThis.__jsSource, '));
    });

    test('实参编码：null / 页码 / 含引号的字符串令牌', () {
      expect(
        buildJsExplorePageCallScript(
            index: 0, method: JsExploreLoadMethod.load, argument: null),
        endsWith('.call(globalThis.__jsSource, null)'),
      );
      expect(
        buildJsExplorePageCallScript(
            index: 0, method: JsExploreLoadMethod.load, argument: 3),
        endsWith('.call(globalThis.__jsSource, 3)'),
      );
      final quoted = buildJsExplorePageCallScript(
        index: 1,
        method: JsExploreLoadMethod.loadNext,
        argument: 'https://e/x?a="b"',
      );
      // 字符串用 jsonEncode 转义，拼进 eval 源码不会破语法。
      expect(quoted, contains(r'https://e/x?a=\"b\"'));
    });

    test('方法探测脚本用 typeof 判断，不把函数值读回 Dart', () {
      final script = buildJsExploreMethodProbeScript(1);
      expect(script, contains('explore[1]'));
      expect(script, contains('typeof page.load === "function"'));
      expect(script, contains('typeof page.loadNext === "function"'));
      expect(script, isNot(contains('return page.load')));
    });
  });
}

/// 一个与 JS 无关的 Provider，用来验证「增量同步只碰 `custom_js_` 前缀」。
///
/// 刻意用 `custom_declarative` 这个 key：它与 JS 源共享 `custom_` 但不共享
/// `custom_js_`，正是前缀判断最容易写错的地方。
class _FakeDeclarativeProvider implements ExploreProvider {
  static const ExploreSourceDescriptor _descriptor = ExploreSourceDescriptor(
    sourceKey: 'custom_declarative',
    name: '声明式源',
    entries: <ExploreEntry>[
      ExploreEntry(
        id: 'browse',
        label: '浏览',
        kind: ExploreSectionKind.recommend,
      ),
    ],
  );

  @override
  ExploreSourceDescriptor get descriptor => _descriptor;

  @override
  bool get isLoggedIn => false;

  @override
  String get contextFingerprint => 'fake';

  @override
  Future<ExploreResult<ExploreDirectory>> loadDirectory(
    ExploreRequest request,
  ) async =>
      const ExploreFailure(
          ExploreError(ExploreErrorCode.unsupported, '测试用'));

  @override
  Future<ExploreResult<ExploreOverview>> loadOverview(
    ExploreRequest request,
  ) async =>
      const ExploreFailure(
          ExploreError(ExploreErrorCode.unsupported, '测试用'));

  @override
  Future<ExploreResult<ExploreComicPage>> loadComics(
    ExploreRequest request,
  ) async =>
      const ExploreFailure(
          ExploreError(ExploreErrorCode.unsupported, '测试用'));
}
