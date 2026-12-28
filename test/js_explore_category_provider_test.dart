/// JS 源「分类」页签的探索契约测试（venera `category` / `categoryComics`）。
///
/// 覆盖四层，全部走注入的 fake 调用器（`flutter_qjs` 原生库在 `flutter test`
/// 下不可用）：
/// 1. **描述符**：分类声明 → category / search / ranking 入口；页面就是靠
///    `entriesOf(ExploreSectionKind.category)` 画出「分类」页签的（页面零改动）；
/// 2. **目录**：fixed / random / search 分组、route 的 category 与 param 两个值；
/// 3. **加载**：`categoryComics.load(category, param, options, page)` 的四个实参、
///    续页页码、返回结构统一是 `{comics, maxPage}`；
/// 4. **运行期补探**：老索引/表达式结构在首次打开分类页时补一次并写回索引。
library;

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/explore/explore_bindings.dart';
import 'package:picakeep/foundation/explore/explore_models.dart';
import 'package:picakeep/foundation/explore/explore_registry.dart';
import 'package:picakeep/foundation/explore/providers/js_explore_provider.dart';

const String _jsKey = 'demo';
const String _sourceKey = 'custom_js_demo';

Map<String, Object?> _comic(String id) => <String, Object?>{
      'id': id,
      'title': 'T$id',
      'cover': 'https://cover/$id.jpg',
    };

JsCategoryItem _item(String label, {String? param}) =>
    JsCategoryItem(label: label, category: label, param: param);

/// 按真实源写的「值-文本」原始串构造选项组（空值 `"-全部"` 也走同一条解析）。
JsCategoryOptionGroup _selectGroup(
  List<String> rawOptions, {
  String? defaultValue,
}) =>
    JsCategoryOptionGroup(
      options: <JsCategoryOptionValue>[
        for (final raw in rawOptions) JsCategoryOptionValue.tryParse(raw)!,
      ],
      defaultValue: defaultValue,
    );

JsCategoryDeclaration _declaration({
  List<JsCategoryPart>? parts,
  List<JsCategoryOptionGroup> optionGroups = const <JsCategoryOptionGroup>[],
  List<JsCategoryOptionValue> rankingOptions =
      const <JsCategoryOptionValue>[],
  bool enableRankingPage = false,
  bool hasRankingLoad = false,
}) =>
    JsCategoryDeclaration(
      title: '演示分类',
      parts: parts ??
          <JsCategoryPart>[
            JsCategoryPart(
              name: '类型',
              items: <JsCategoryItem>[_item('恋爱', param: 'lianai')],
            ),
          ],
      optionGroups: optionGroups,
      rankingOptions: rankingOptions,
      enableRankingPage: enableRankingPage,
      hasRankingLoad: hasRankingLoad,
    );

JsExploreProvider _provider({
  List<JsExplorePageRecord> pages = const <JsExplorePageRecord>[],
  bool exploreStructureUnknown = false,
  JsCategoryDeclaration? category,
  JsCategoryStructureProbe? categoryProbe,
  JsCategoryComicsInvoker? comicsInvoker,
  JsCategoryRankingInvoker? rankingInvoker,
  JsCategorySearchMethodProbe? searchMethodProbe,
  JsCategorySearchInvoker? searchInvoker,
  JsCategorySearchOptionsProbe? searchOptionsProbe,
  int? randomSeed,
}) =>
    JsExploreProvider(
      jsKey: _jsKey,
      sourceKey: _sourceKey,
      sourceName: '自定-演示源',
      pages: pages,
      exploreStructureUnknown: exploreStructureUnknown,
      category: category,
      isLoggedInGetter: () => false,
      contextFingerprintGetter: () => 'fp',
      categoryStructureProbe: categoryProbe,
      categoryComicsInvoker: comicsInvoker,
      categoryRankingInvoker: rankingInvoker,
      categorySearchMethodProbe: searchMethodProbe,
      categorySearchInvoker: searchInvoker,
      categorySearchOptionsProbe: searchOptionsProbe,
      random: randomSeed == null ? null : math.Random(randomSeed),
    );

ExploreRequest _directoryRequest({String entryId = JsExploreProvider.categoryEntryId}) =>
    ExploreRequest(
      sessionId: 'session-1',
      sourceKey: _sourceKey,
      entryId: entryId,
    );

ExploreRequest _comicsRequest({
  String entryId = JsExploreProvider.categoryEntryId,
  ExploreCategoryTarget? category,
  String? categoryId,
  ExploreOptions options = ExploreOptions.none,
  String? continuation,
}) =>
    ExploreRequest(
      sessionId: 'session-1',
      sourceKey: _sourceKey,
      entryId: entryId,
      category: category,
      categoryId: categoryId,
      options: options,
      continuation: continuation,
    );

void main() {
  group('描述符：分类页签与入口', () {
    test('分类声明 → 原生分类 / 标签搜索 / 榜单三个入口，kind 正确', () {
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(name: '类型', items: <JsCategoryItem>[_item('恋爱')]),
            JsCategoryPart(
              name: '标签',
              itemType: JsCategoryPart.itemTypeSearch,
              items: <JsCategoryItem>[_item('纯爱')],
            ),
          ],
          optionGroups: <JsCategoryOptionGroup>[
            _selectGroup(<String>['-全部', 'cn-国漫']),
          ],
          rankingOptions: <JsCategoryOptionValue>[
            const JsCategoryOptionValue(value: 'day', label: '日榜'),
          ],
          enableRankingPage: true,
          hasRankingLoad: true,
        ),
      );
      final descriptor = provider.descriptor;
      final categoryEntries =
          descriptor.entriesOf(ExploreSectionKind.category);
      expect(categoryEntries.map((e) => e.id), <String>[
        JsExploreProvider.categoryEntryId,
        JsExploreProvider.categorySearchEntryId,
      ]);
      final native = descriptor.entryById(JsExploreProvider.categoryEntryId)!;
      expect(native.label, '分类');
      // 第一组选项透出给结果页的筛选条；空值也是合法选项（站点默认）。
      expect(native.options.map((o) => o.id), <String>['', 'cn']);
      expect(native.defaultOptionIdOrFirst, '');
      expect(descriptor.entryById(JsExploreProvider.categorySearchEntryId)!.options,
          isEmpty);
      final ranking =
          descriptor.entryById(JsExploreProvider.categoryRankingEntryId)!;
      expect(ranking.kind, ExploreSectionKind.ranking);
      expect(ranking.options.single.id, 'day');
    });

    test('多选第一组不暴露为单值选项（页面表达不了多选）', () {
      final provider = _provider(
        category: _declaration(
          optionGroups: <JsCategoryOptionGroup>[
            const JsCategoryOptionGroup(
              type: JsCategoryOptionGroup.multiSelectType,
              options: <JsCategoryOptionValue>[
                JsCategoryOptionValue(value: 'a', label: 'A'),
                JsCategoryOptionValue(value: 'b', label: 'B'),
              ],
            ),
          ],
        ),
      );
      final entry = provider.descriptor.entryById(
          JsExploreProvider.categoryEntryId)!;
      expect(entry.options, isEmpty);
      expect(entry.defaultOptionId, isNull);
    });

    test('没有分类声明 → 不出现分类页签；探索页入口不受影响', () {
      final provider = _provider(
        pages: <JsExplorePageRecord>[
          const JsExplorePageRecord(
              title: '首页', type: JsExplorePageRecord.typeMultiPartPage),
        ],
      );
      expect(provider.descriptor.entriesOf(ExploreSectionKind.category),
          isEmpty);
      expect(provider.descriptor.entries, hasLength(1));
    });

    test('结构未知（老索引）→ 占位分类入口，打开时补探', () {
      final provider = _provider(
        category: JsCategoryDeclaration.unknown,
      );
      final entries =
          provider.descriptor.entriesOf(ExploreSectionKind.category);
      expect(entries, hasLength(1));
      expect(entries.single.id, JsExploreProvider.categoryEntryId);
    });

    test('明确没有分类（none）→ 无分类页签', () {
      final provider = _provider(category: JsCategoryDeclaration.none);
      expect(provider.descriptor.entriesOf(ExploreSectionKind.category),
          isEmpty);
    });

    test('只有 dynamic 分组 → 仍有分类页签（条目运行期算）', () {
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            const JsCategoryPart(name: '作者', isDynamic: true),
          ],
        ),
      );
      expect(provider.descriptor.entriesOf(ExploreSectionKind.category),
          isNotEmpty);
    });
  });

  group('loadDirectory：分组与 route', () {
    test('fixed：每个分组一个组，route.value=category、optionId=param', () async {
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(name: '类型', items: <JsCategoryItem>[
              _item('恋爱', param: 'lianai'),
              _item('纯爱'),
            ]),
          ],
        ),
      );
      final result = await provider.loadDirectory(_directoryRequest());
      expect(result.isSuccess, isTrue, reason: '${result.errorOrNull}');
      final group = result.dataOrNull!.groups.single;
      expect(group.title, '类型');
      expect(group.isSearch, isFalse);
      expect(group.items, hasLength(2));
      expect(group.items[0].label, '恋爱');
      expect(group.items[0].isSearch, isFalse);
      expect(group.items[0].route!.kind, JsExploreProvider.targetKindCategory);
      expect(group.items[0].route!.value, '恋爱');
      expect(group.items[0].route!.optionId, 'lianai');
      expect(group.items[1].route!.optionId, isNull);
    });

    test('search 分组：isSearch 双向标记，route.kind=search', () async {
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(
              name: '标签',
              itemType: JsCategoryPart.itemTypeSearch,
              items: <JsCategoryItem>[_item('纯爱')],
            ),
          ],
        ),
      );
      final result = await provider.loadDirectory(_requestForSearch());
      expect(result.isSuccess, isTrue, reason: '${result.errorOrNull}');
      final group = result.dataOrNull!.groups.single;
      expect(group.isSearch, isTrue);
      final item = group.items.single;
      expect(item.isSearch, isTrue);
      expect(item.route!.kind, JsExploreProvider.targetKindSearch);
      expect(item.route!.value, '纯爱');
    });

    test('random：每次只取 randomNumber 个且都在原条目里', () async {
      final items = <JsCategoryItem>[
        for (var i = 0; i < 8; i++) _item('C$i'),
      ];
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(
              name: '随机',
              type: JsCategoryPart.typeRandom,
              randomNumber: 3,
              items: items,
            ),
          ],
        ),
        randomSeed: 7,
      );
      final result = await provider.loadDirectory(_directoryRequest());
      final group = result.dataOrNull!.groups.single;
      expect(group.items, hasLength(3));
      final all = items.map((i) => i.category).toSet();
      expect(group.items.every((i) => all.contains(i.label)), isTrue);
      // 抽取不应重复。
      expect(group.items.map((i) => i.id).toSet(), hasLength(3));
    });

    test('randomNumber 超过条目数 → 全量（不出现空目录）', () async {
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(
              name: '随机',
              type: JsCategoryPart.typeRandom,
              randomNumber: 99,
              items: <JsCategoryItem>[_item('A'), _item('B')],
            ),
          ],
        ),
      );
      final result = await provider.loadDirectory(_directoryRequest());
      expect(result.dataOrNull!.groups.single.items, hasLength(2));
    });

    test('非分类入口 → unsupported', () async {
      final provider = _provider(category: _declaration());
      final result = await provider.loadDirectory(
          _directoryRequest(entryId: 'explore_0'));
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });

    test('没有分类声明 → unsupported', () async {
      final provider = _provider();
      final result = await provider.loadDirectory(_directoryRequest());
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });
  });

  group('运行期补探', () {
    late Map<String, JsSourceRecord> originalIndex;

    setUp(() {
      originalIndex = Map<String, JsSourceRecord>.from(JsSources.index);
      JsSources.index = <String, JsSourceRecord>{
        _jsKey: JsSourceRecord(
          key: _jsKey,
          name: '演示源',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          declaredCapabilities: const <String>['category'],
        ),
      };
    });

    tearDown(() {
      JsSources.index = originalIndex;
    });

    test('未知结构：首次打开补探一次并写回索引', () async {
      var probes = 0;
      final provider = _provider(
        category: JsCategoryDeclaration.unknown,
        categoryProbe: () async {
          probes++;
          return _declaration(
            parts: <JsCategoryPart>[
              JsCategoryPart(name: '补探分组', items: <JsCategoryItem>[
                _item('恋爱', param: 'lianai'),
              ]),
            ],
          );
        },
      );
      final result = await provider.loadDirectory(_directoryRequest());
      expect(result.isSuccess, isTrue, reason: '${result.errorOrNull}');
      expect(probes, 1);
      expect(result.dataOrNull!.groups.single.title, '补探分组');

      // 补探结果写回索引（异步落盘）：下次冷启动不必再建引擎。
      await pumpEventQueue();
      final stored = JsSources.index[_jsKey]!.category!;
      expect(stored.parts.single.name, '补探分组');
      // 同一会话内再打开：终态，不再补探。
      await provider.loadDirectory(_directoryRequest());
      expect(probes, 1);
    });

    test('并发打开两个分类目录 → 共用同一次补探', () async {
      var probes = 0;
      final provider = _provider(
        category: JsCategoryDeclaration.unknown,
        categoryProbe: () async {
          probes++;
          return _declaration(
            parts: <JsCategoryPart>[
              JsCategoryPart(
                name: '类型',
                items: <JsCategoryItem>[_item('恋爱')],
              ),
              JsCategoryPart(
                name: '标签',
                itemType: JsCategoryPart.itemTypeSearch,
                items: <JsCategoryItem>[_item('纯爱')],
              ),
            ],
          );
        },
      );
      final results = await Future.wait(<Future<dynamic>>[
        provider.loadDirectory(_directoryRequest()),
        provider.loadDirectory(_requestForSearch()),
      ]);
      expect(probes, 1);
      for (final result in results) {
        expect(result.isSuccess, isTrue, reason: '${result.errorOrNull}');
      }
    });

    test('动态 loader 的结果本次会话可用；写回索引时条目被清空', () async {
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            const JsCategoryPart(name: '作者', isDynamic: true),
          ],
        ),
        categoryProbe: () async => _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(name: '作者', isDynamic: true, items: <JsCategoryItem>[
              _item('某人'),
            ]),
          ],
        ),
      );
      final result = await provider.loadDirectory(_directoryRequest());
      expect(result.dataOrNull!.groups.single.items.single.label, '某人');
      await pumpEventQueue();
      final stored = JsSources.index[_jsKey]!.category!;
      expect(stored.parts.single.isDynamic, isTrue);
      expect(stored.parts.single.items, isEmpty);
    });
  });

  group('loadComics：categoryComics.load 的实参与续页', () {
    test('四个实参：category/param/options 默认值/page=1；maxPage → 续页', () async {
      final calls = <List<Object?>>[];
      final provider = _provider(
        category: _declaration(
          optionGroups: <JsCategoryOptionGroup>[
            _selectGroup(<String>['-全部', 'cn-国漫']),
            _selectGroup(<String>['serial-连载']),
          ],
        ),
        comicsInvoker: (category, param, options, page) async {
          calls.add(<Object?>[category, param, options, page]);
          return <String, Object?>{
            'comics': <Object?>[_comic('1'), _comic('2')],
            'maxPage': 3,
          };
        },
      );
      const target = ExploreCategoryTarget(
        kind: JsExploreProvider.targetKindCategory,
        value: '恋爱',
        optionId: 'lianai',
      );
      final result = await provider.loadComics(
        _comicsRequest(category: target, categoryId: 'part_0:恋爱'),
      );
      expect(result.isSuccess, isTrue, reason: '${result.errorOrNull}');
      expect(calls.single[0], '恋爱');
      expect(calls.single[1], 'lianai');
      expect(calls.single[2], <Object?>['', 'serial']);
      expect(calls.single[3], 1);
      final page = result.dataOrNull!;
      expect(page.items.map((c) => c.id), <String>['1', '2']);
      expect(page.categoryId, 'part_0:恋爱');
      expect(page.nextToken, '2');
      expect(page.totalPages, 3);

      // 续页：游标是页码字符串，Registry 会在真实链路里解码后传进来。
      await provider.loadComics(
        _comicsRequest(category: target, continuation: '2'),
      );
      expect(calls.last[3], 2);
    });

    test('用户在第一组选了别的值 → 覆盖 group0，其它组保持默认', () async {
      final calls = <List<Object?>>[];
      final provider = _provider(
        category: _declaration(
          optionGroups: <JsCategoryOptionGroup>[
            _selectGroup(<String>['-全部', 'cn-国漫']),
            _selectGroup(<String>['serial-连载', 'pub-完结']),
          ],
        ),
        comicsInvoker: (category, param, options, page) async {
          calls.add(<Object?>[category, param, options, page]);
          return <String, Object?>{'comics': <Object?>[], 'maxPage': 1};
        },
      );
      await provider.loadComics(
        _comicsRequest(
          category: const ExploreCategoryTarget(
            kind: JsExploreProvider.targetKindCategory,
            value: '恋爱',
          ),
          options: const ExploreOptions(<String>['cn']),
        ),
      );
      expect(calls.single[2], <Object?>['cn', 'serial']);
    });

    test('maxPage 缺省 → 本页非空就继续、空页停止', () async {
      var page2Empty = false;
      final provider = _provider(
        category: _declaration(),
        comicsInvoker: (category, param, options, page) async => <String, Object?>{
          'comics': page2Empty
              ? <Object?>[]
              : <Object?>[_comic('$page')],
        },
      );
      final first = await provider.loadComics(
        _comicsRequest(
          category: const ExploreCategoryTarget(
              kind: JsExploreProvider.targetKindCategory, value: '恋爱'),
        ),
      );
      expect(first.dataOrNull!.nextToken, '2');
      page2Empty = true;
      final second = await provider.loadComics(
        _comicsRequest(
          category: const ExploreCategoryTarget(
              kind: JsExploreProvider.targetKindCategory, value: '恋爱'),
          continuation: '2',
        ),
      );
      expect(second.dataOrNull!.nextToken, isNull);
    });

    test('缺分类目标 → invalidArgument', () async {
      final provider = _provider(category: _declaration());
      final result = await provider.loadComics(_comicsRequest());
      expect(result.errorOrNull?.code, ExploreErrorCode.invalidArgument);
    });

    test('返回不是对象 → parse 错误（不把数组当漫画列表）', () async {
      final provider = _provider(
        category: _declaration(),
        comicsInvoker: (_, __, ___, ____) async => <Object?>[_comic('1')],
      );
      final result = await provider.loadComics(
        _comicsRequest(
          category: const ExploreCategoryTarget(
              kind: JsExploreProvider.targetKindCategory, value: '恋爱'),
        ),
      );
      expect(result.errorOrNull?.code, ExploreErrorCode.parse);
    });

    test('未知目标类型 → unsupported（不猜入口）', () async {
      final provider = _provider(category: _declaration());
      final result = await provider.loadComics(
        _comicsRequest(
          category: const ExploreCategoryTarget(kind: 'mystery', value: 'x'),
        ),
      );
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });
  });

  group('loadComics：itemType=search 走搜索能力', () {
    test('search.load：keyword/options(默认按组)/page 正确；maxPage 续页', () async {
      final calls = <List<Object?>>[];
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(
              name: '标签',
              itemType: JsCategoryPart.itemTypeSearch,
              items: <JsCategoryItem>[_item('纯爱')],
            ),
          ],
        ),
        searchMethodProbe: () async => JsExploreLoadMethod.load,
        searchOptionsProbe: () async => <JsCategoryOptionGroup>[
          _selectGroup(<String>['mr-最新', 'mv-最热']),
        ],
        searchInvoker: (method, keyword, options, argument) async {
          calls.add(<Object?>[method, keyword, options, argument]);
          return <String, Object?>{
            'comics': <Object?>[_comic('1')],
            'maxPage': 2,
          };
        },
      );
      final result = await provider.loadComics(
        _comicsRequest(
          entryId: JsExploreProvider.categorySearchEntryId,
          category: const ExploreCategoryTarget(
              kind: JsExploreProvider.targetKindSearch, value: '纯爱'),
        ),
      );
      expect(result.isSuccess, isTrue, reason: '${result.errorOrNull}');
      expect(calls.single[0], JsExploreLoadMethod.load);
      expect(calls.single[1], '纯爱');
      expect(calls.single[2], <Object?>['mr']);
      expect(calls.single[3], 1);
      expect(result.dataOrNull!.nextToken, '2');
    });

    test('search.loadNext：首页传 null，续页用 next 令牌', () async {
      final arguments = <Object?>[];
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(
              name: '标签',
              itemType: JsCategoryPart.itemTypeSearch,
              items: <JsCategoryItem>[_item('纯爱')],
            ),
          ],
        ),
        searchMethodProbe: () async => JsExploreLoadMethod.loadNext,
        searchOptionsProbe: () async => const <JsCategoryOptionGroup>[],
        searchInvoker: (method, keyword, options, argument) async {
          arguments.add(argument);
          if (argument == null) {
            return <String, Object?>{
              'comics': <Object?>[_comic('1')],
              'next': 'https://site/?next=2',
            };
          }
          return <String, Object?>{
            'comics': <Object?>[_comic('2')],
          };
        },
      );
      const target = ExploreCategoryTarget(
          kind: JsExploreProvider.targetKindSearch, value: '纯爱');
      final first = await provider.loadComics(
        _comicsRequest(
            entryId: JsExploreProvider.categorySearchEntryId, category: target),
      );
      expect(first.dataOrNull!.nextToken, 'https://site/?next=2');
      final second = await provider.loadComics(
        _comicsRequest(
          entryId: JsExploreProvider.categorySearchEntryId,
          category: target,
          continuation: 'https://site/?next=2',
        ),
      );
      expect(second.dataOrNull!.nextToken, isNull);
      expect(arguments, <Object?>[null, 'https://site/?next=2']);
    });

    test('源没有搜索能力 → unsupported（如实降级，不假装可点）', () async {
      final provider = _provider(
        category: _declaration(
          parts: <JsCategoryPart>[
            JsCategoryPart(
              name: '标签',
              itemType: JsCategoryPart.itemTypeSearch,
              items: <JsCategoryItem>[_item('纯爱')],
            ),
          ],
        ),
        searchMethodProbe: () async => null,
      );
      final result = await provider.loadComics(
        _comicsRequest(
          entryId: JsExploreProvider.categorySearchEntryId,
          category: const ExploreCategoryTarget(
              kind: JsExploreProvider.targetKindSearch, value: '纯爱'),
        ),
      );
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });
  });

  group('loadComics：categoryComics.ranking', () {
    test('默认榜期取第一项；显式选项生效；页码从续页解析', () async {
      final calls = <List<Object?>>[];
      final provider = _provider(
        category: _declaration(
          rankingOptions: <JsCategoryOptionValue>[
            const JsCategoryOptionValue(value: '', label: '最新'),
            const JsCategoryOptionValue(value: 'week', label: '周榜'),
          ],
          enableRankingPage: true,
          hasRankingLoad: true,
        ),
        rankingInvoker: (option, page) async {
          calls.add(<Object?>[option, page]);
          return <String, Object?>{
            'comics': <Object?>[_comic('1')],
            'maxPage': 5,
          };
        },
      );
      final first = await provider.loadComics(
        _comicsRequest(entryId: JsExploreProvider.categoryRankingEntryId),
      );
      expect(first.isSuccess, isTrue, reason: '${first.errorOrNull}');
      expect(calls.single, <Object?>['', 1]);
      expect(first.dataOrNull!.nextToken, '2');

      await provider.loadComics(
        _comicsRequest(
          entryId: JsExploreProvider.categoryRankingEntryId,
          options: const ExploreOptions(<String>['week']),
          continuation: '3',
        ),
      );
      expect(calls.last, <Object?>['week', 3]);
    });

    test('没有榜单声明 → unsupported', () async {
      final provider = _provider(category: _declaration());
      final result = await provider.loadComics(
        _comicsRequest(entryId: JsExploreProvider.categoryRankingEntryId),
      );
      expect(result.errorOrNull?.code, ExploreErrorCode.unsupported);
    });
  });

  group('注册进 ExploreRegistry（syncJsSources）', () {
    late Map<String, JsSourceRecord> originalIndex;

    setUp(() {
      originalIndex = Map<String, JsSourceRecord>.from(JsSources.index);
    });

    tearDown(() {
      JsSources.index = originalIndex;
    });

    JsSourceRecord record(
      String key, {
      List<String> capabilities = const <String>['category'],
      List<JsExplorePageRecord>? pages,
      JsCategoryDeclaration? category,
    }) =>
        JsSourceRecord(
          key: key,
          name: '演示源 $key',
          version: '1.0.0',
          minAppVersion: '0.0.0',
          url: '',
          installedAt: DateTime.utc(2026),
          declaredCapabilities: capabilities,
          explorePages: pages,
          category: category,
        );

    test('只有分类、没有 explore 的源也进探索页，且有分类入口', () {
      JsSources.index = <String, JsSourceRecord>{
        _jsKey: record(
          _jsKey,
          category: _declaration(parts: <JsCategoryPart>[
            JsCategoryPart(name: '类型', items: <JsCategoryItem>[_item('恋爱')]),
          ]),
          pages: const <JsExplorePageRecord>[],
        ),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      final descriptor = registry.describe(_sourceKey);
      expect(descriptor, isNotNull);
      expect(descriptor!.entriesOf(ExploreSectionKind.category), isNotEmpty);
      expect(descriptor.entriesOf(ExploreSectionKind.recommend), isEmpty);
    });

    test('老索引无 category 字段但能力位声明 → 占位分类入口', () {
      JsSources.index = <String, JsSourceRecord>{
        _jsKey: record(
          _jsKey,
          capabilities: const <String>['category'],
          pages: const <JsExplorePageRecord>[],
        ),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      final descriptor = registry.describe(_sourceKey)!;
      expect(descriptor.entriesOf(ExploreSectionKind.category).single.id,
          JsExploreProvider.categoryEntryId);
    });

    test('category 明确为 none 且没有 explore → 不注册（不出空页签）', () {
      JsSources.index = <String, JsSourceRecord>{
        _jsKey: record(
          _jsKey,
          capabilities: const <String>['category'],
          pages: const <JsExplorePageRecord>[],
          category: JsCategoryDeclaration.none,
        ),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      expect(registry.describe(_sourceKey), isNull);
    });

    test('分类结构变了 → 换 Provider（签名含 category）；没变则复用实例', () {
      JsSources.index = <String, JsSourceRecord>{
        _jsKey: record(
          _jsKey,
          category: _declaration(),
          pages: const <JsExplorePageRecord>[],
        ),
      };
      final registry = ExploreRegistry();
      ExploreBindings.syncJsSources(registry);
      final first = registry.providerOf(_sourceKey);
      ExploreBindings.syncJsSources(registry);
      expect(identical(registry.providerOf(_sourceKey), first), isTrue,
          reason: '结构未变时换实例会让在途请求被判成上下文变化');

      JsSources.index = <String, JsSourceRecord>{
        _jsKey: record(
          _jsKey,
          category: _declaration(parts: <JsCategoryPart>[
            JsCategoryPart(name: '新的分组', items: <JsCategoryItem>[_item('A')]),
          ]),
          pages: const <JsExplorePageRecord>[],
        ),
      };
      ExploreBindings.syncJsSources(registry);
      expect(identical(registry.providerOf(_sourceKey), first), isFalse);
    });
  });

  group('JS 表达式生成（分类调用）', () {
    test('categoryComics.load：显式 this、四实参、字符串走 jsonEncode', () {
      final script = buildJsCategoryComicsCallScript(
        category: '恋爱"特殊"',
        param: 'lianai',
        options: <Object?>['', 'serial', '[]'],
        page: 2,
      );
      expect(
        script,
        'globalThis.__jsSource.categoryComics.load.call(globalThis.__jsSource, '
        '"恋爱\\"特殊\\"", "lianai", ["", "serial", "[]"], 2)',
      );
    });

    test('param 为 null 时编成 null（不是省略、不是空串）', () {
      final script = buildJsCategoryComicsCallScript(
        category: 'A',
        param: null,
        options: const <Object?>[],
        page: 1,
      );
      expect(script, contains(', null, [], 1)'));
    });

    test('ranking.load 与 search.load / loadNext 的表达式', () {
      expect(
        buildJsCategoryRankingCallScript(option: 'week', page: 3),
        'globalThis.__jsSource.categoryComics.ranking.load'
        '.call(globalThis.__jsSource, "week", 3)',
      );
      expect(
        buildJsCategorySearchCallScript(
          method: JsExploreLoadMethod.load,
          keyword: '纯爱',
          options: <Object?>['mr'],
          argument: 1,
        ),
        'globalThis.__jsSource.search.load'
        '.call(globalThis.__jsSource, "纯爱", ["mr"], 1)',
      );
      expect(
        buildJsCategorySearchCallScript(
          method: JsExploreLoadMethod.loadNext,
          keyword: 'k',
          options: const <Object?>[],
          argument: null,
        ),
        'globalThis.__jsSource.search.loadNext'
        '.call(globalThis.__jsSource, "k", [], null)',
      );
    });

    test('方法探测脚本用 typeof，不把函数值读回 Dart', () {
      final script = buildJsCategorySearchMethodProbeScript();
      expect(script, contains('typeof search.load === "function"'));
      expect(script, contains('typeof search.loadNext === "function"'));
      // 只返回方法名字符串。
      expect(script, contains('return "load"'));
    });
  });

  group('ExploreRegistry 端到端', () {
    test('目录 → 点分类 → 首页 + 续页（续页句柄由 Registry 编解码）', () async {
      final calls = <List<Object?>>[];
      final provider = _provider(
        category: _declaration(
          optionGroups: <JsCategoryOptionGroup>[
            _selectGroup(<String>['-全部', 'cn-国漫']),
          ],
        ),
        comicsInvoker: (category, param, options, page) async {
          calls.add(<Object?>[category, param, page]);
          return <String, Object?>{
            'comics': <Object?>[_comic('$page')],
            'maxPage': 3,
          };
        },
      );
      final registry = ExploreRegistry()..register(provider);
      final sessionId = registry.createSession();

      // 分类页签存在（页面据此渲染 tab）。
      expect(
        registry
            .describe(_sourceKey)!
            .entriesOf(ExploreSectionKind.category)
            .map((e) => e.id),
        <String>[JsExploreProvider.categoryEntryId],
      );

      final directory = await registry.loadDirectory(_directoryRequest());
      expect(directory.isSuccess, isTrue, reason: '${directory.errorOrNull}');
      final item = directory.dataOrNull!.groups.single.items.first;
      expect(item.route, isNotNull);

      final first = await registry.loadComics(ExploreRequest(
        sessionId: sessionId,
        sourceKey: _sourceKey,
        entryId: JsExploreProvider.categoryEntryId,
        category: item.route,
        categoryId: item.id,
      ));
      expect(first.isSuccess, isTrue, reason: '${first.errorOrNull}');
      expect(calls.single[0], '恋爱');
      expect(calls.single[1], 'lianai');
      final token = first.dataOrNull!.nextToken;
      expect(token, isNotNull);

      final second = await registry.loadComics(ExploreRequest(
        sessionId: sessionId,
        sourceKey: _sourceKey,
        entryId: JsExploreProvider.categoryEntryId,
        category: item.route,
        categoryId: item.id,
        continuation: token,
      ));
      expect(second.isSuccess, isTrue, reason: '${second.errorOrNull}');
      expect(calls.last[2], 2);
      registry.releaseSession(sessionId);
    });
  });
}

ExploreRequest _requestForSearch() =>
    _directoryRequest(entryId: JsExploreProvider.categorySearchEntryId);
