// 分享清单广场 · 发现筛选 smoke：来源 tabs / 热门-Comiket-作者-分类分区 / 固定词表。
//
// 口径：筛清单；来源=含该来源可见条目；Comiket / 分类只吃主题标签；作者按作者实体 +
// 别名解析（片假名 / 罗马音示例别名）匹配；描述标签只展示不参与筛选；
// 清单标签总数 ≤12、主题 ≤5，主题不满时描述可补到 12。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'mock_data.dart';
import 'models.dart';
import 'plaza_discovery.dart';
import 'preview.dart';
import 'widgets/share_list_card.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

Future<void> _pumpApp(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(const SharePlazaPreviewApp());
  await tester.pumpAndSettle();
}

Finder _feed() => _k('feed-allAges');

String _firstCardId(WidgetTester tester) =>
    tester.widgetList<ShareListCard>(find.byType(ShareListCard)).first.list.id;

const List<String> _allSources = <String>[
  'jm',
  'picacg',
  'eh',
  'nh',
  'komiic',
];

void main() {
  test('固定词表：清单标签合规；来源 / Comiket / 分类有种子；作者别名可解析', () {
    for (final ShareList list in SharePlazaMock.lists) {
      expect(
        list.tags.every(kPlazaTagNames.contains),
        isTrue,
        reason: '${list.id} 的清单标签必须来自固定词表',
      );
      expect(list.tags.length, lessThanOrEqualTo(kPlazaListTagLimit));
      expect(
        plazaThemeTagCount(list.tags),
        lessThanOrEqualTo(kPlazaThemeTagLimit),
        reason: '${list.id} 主题标签不得超过 5 个',
      );
    }

    // 6 个来源在默认全年龄和自己档都有内容（Picacg/禁漫/NHentai 已补安全条目）。
    for (final String sourceKey in _allSources) {
      expect(
        plazaListsForDiscovery(
          ShareShelf.allAges,
          PlazaDiscoveryFilter(sourceKey: sourceKey),
        ),
        isNotEmpty,
        reason: '全年龄档 $sourceKey 应有清单',
      );
      expect(
        plazaListsForDiscovery(
          ShareShelf.r18,
          PlazaDiscoveryFilter(sourceKey: sourceKey),
        ),
        isNotEmpty,
        reason: 'R18 档 $sourceKey 应有清单',
      );
    }

    // Comiket 场次有内容。
    for (final String event in <String>['C109', 'C108']) {
      expect(
        plazaListsForDiscovery(
          ShareShelf.allAges,
          PlazaDiscoveryFilter(section: PlazaSection.cxx, eventTag: event),
        ),
        isNotEmpty,
        reason: '全年龄档 $event 应有清单',
      );
    }

    // 分类只吃主题标签：真实主题有结果，描述标签不参与。
    expect(isPlazaThemeTag('悬疑'), isTrue);
    expect(isPlazaThemeTag('治愈'), isFalse);
    expect(isPlazaThemeTag('雨天'), isFalse);
    expect(
      plazaListsForDiscovery(
        ShareShelf.allAges,
        const PlazaDiscoveryFilter(
          section: PlazaSection.category,
          categoryTag: '悬疑',
        ),
      ),
      isNotEmpty,
    );
    expect(
      plazaListsForDiscovery(
        ShareShelf.allAges,
        const PlazaDiscoveryFilter(
          section: PlazaSection.category,
          categoryTag: '治愈',
        ),
      ),
      isEmpty,
      reason: '描述标签不能用于分类筛选',
    );

    // 作者别名：罗马音 / 片假名 / 繁体都能归到同一作者。
    expect(resolvePlazaAuthor('Lin Jianlu'), '林见鹿');
    expect(resolvePlazaAuthor('リン・ジェンルー'), '林见鹿');
    expect(resolvePlazaAuthor('林見鹿'), '林见鹿');
    expect(resolvePlazaAuthor('Unknown Author'), 'Unknown Author');
    final List<PlazaAuthorChoice> authors = plazaAuthorChoices(
      ShareShelf.allAges,
    );
    final PlazaAuthorChoice lin = authors.firstWhere(
      (PlazaAuthorChoice c) => c.name == '林见鹿',
    );
    expect(lin.aliases, contains('Lin Jianlu'));
    expect(plazaAuthorMatchesQuery(lin, 'lin'), isTrue);
    expect(plazaAuthorMatchesQuery(lin, 'リン'), isTrue);
    expect(plazaAuthorMatchesQuery(lin, 'not-a-name'), isFalse);
    expect(
      plazaListsForDiscovery(
        ShareShelf.allAges,
        const PlazaDiscoveryFilter(
          section: PlazaSection.author,
          authorName: '林见鹿',
        ),
      ).map((ShareList l) => l.id),
      contains('rainy-rereads'),
    );
    // 画师分区的热门 / 最新 / 随机推荐都是「任意画师」：不限定某位画师，
    // 随机推荐也不会缩成单个画师的清单。
    const Set<String> allAgesIds = <String>{
      'rainy-rereads',
      'late-night-pages',
      'after-work-light',
      'book-fair-eight',
      'goodbye-letters',
      'city-corners',
      'train-stories',
    };
    final Set<String> allAgesIdSet = SharePlazaMock.visibleOn(
      ShareShelf.allAges,
    ).map((ShareList l) => l.id).toSet();
    expect(allAgesIdSet, allAgesIds);
    for (final PlazaAuthorAction action in <PlazaAuthorAction>[
      PlazaAuthorAction.hot,
      PlazaAuthorAction.latest,
      PlazaAuthorAction.random,
    ]) {
      final Set<String> ids = plazaListsForDiscovery(
        ShareShelf.allAges,
        PlazaDiscoveryFilter(
          section: PlazaSection.author,
          authorAction: action,
          authorRandomSeed: 3,
        ),
      ).map((ShareList l) => l.id).toSet();
      expect(ids, allAgesIds, reason: '任意画师模式 $action 应保留全部清单');
    }

    // 上限：主题最多 5；总数最多 12；主题不满时描述补到 12。
    const List<String> sixThemes = <String>[
      '纯爱',
      '后宫',
      '人外',
      '年上',
      '年下',
      '日常甜宠',
    ];
    const List<String> descriptives = <String>[
      '治愈',
      '慢阅读',
      '周末',
      '雨天',
      '安静',
      '轻松',
      '深夜',
      '失眠',
    ];
    final List<String> capped = sanitizePlazaListTags(
      <String>[...sixThemes, ...descriptives],
    );
    expect(capped.length, kPlazaListTagLimit);
    expect(plazaThemeTagCount(capped), kPlazaThemeTagLimit);
    expect(capped, isNot(contains('日常甜宠')), reason: '第 6 个主题标签应被截掉');
    final List<String> fourThemes = sanitizePlazaListTags(
      <String>['纯爱', '后宫', '人外', '年上', ...descriptives],
    );
    expect(fourThemes.length, kPlazaListTagLimit);
    expect(plazaThemeTagCount(fourThemes), 4);
    expect(capped.where((String t) => t == 'C109'), isEmpty);
  });

  testWidgets('发现栏只剩 热门/Comiket/画师/分类 一行；来源 tabs 已去掉', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    expect(_k('plaza-discovery-bar'), findsOneWidget);
    // 来源 tabs 行整体移除（模型里的来源字段保留，但 UI 不再露出）。
    expect(_k('plaza-source-tabs'), findsNothing);
    expect(_k('plaza-source-all'), findsNothing);
    expect(_k('plaza-source-jm'), findsNothing);
    expect(find.text('全部'), findsNothing);
    for (final String key in <String>[
      'plaza-section-hot',
      'plaza-section-cxx',
      'plaza-section-author',
      'plaza-section-category',
    ]) {
      expect(_k(key), findsOneWidget);
    }
    expect(find.text('Comiket'), findsOneWidget);
    expect(find.text('画师'), findsOneWidget);
    expect(_k('plaza-section-selector'), findsOneWidget);
    // 默认最新：第一张清单 rainy-rereads。
    expect(_k('share-card-allAges-rainy-rereads'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Comiket 分区与组合筛选空态：C109 / C108 场次；空组合可一键清除', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await tester.tap(_k('plaza-section-cxx'));
    await tester.pumpAndSettle();
    expect(_k('plaza-cxx-row'), findsNothing);
    // 默认 C109：late-night-pages / book-fair-eight / goodbye-letters。
    expect(_k('share-card-allAges-late-night-pages'), findsOneWidget);
    expect(_k('share-card-allAges-rainy-rereads'), findsNothing);
    expect(
      find.descendant(
        of: _k('plaza-section-selector'),
        matching: find.text('C109'),
      ),
      findsOneWidget,
    );
    await tester.tap(_k('plaza-section-selector'));
    await tester.pumpAndSettle();
    expect(_k('plaza-cxx-C109'), findsOneWidget);
    expect(_k('plaza-cxx-C108'), findsOneWidget);
    expect(_k('plaza-cxx-C110'), findsOneWidget);
    // 当前默认 C109，已勾选态在菜单里；先选 C108。
    await tester.tap(_k('plaza-cxx-C108'));
    await tester.pumpAndSettle();
    // C108：rainy-rereads / city-corners。
    expect(_k('share-card-allAges-rainy-rereads'), findsOneWidget);
    expect(_k('share-card-allAges-late-night-pages'), findsNothing);

    // C[输入]：非法输入就地报错；输入 c999 规范成 C999，无命中 → 筛选空态。
    await tester.tap(_k('plaza-section-selector'));
    await tester.pumpAndSettle();
    expect(_k('plaza-cxx-input'), findsOneWidget);
    await tester.tap(_k('plaza-cxx-input'));
    await tester.pumpAndSettle();
    expect(_k('plaza-cxx-input-dialog'), findsOneWidget);
    await tester.tap(_k('plaza-cxx-input-confirm'));
    await tester.pump();
    expect(find.text('场次格式如 C110 或 110'), findsOneWidget);
    expect(_k('plaza-cxx-input-dialog'), findsOneWidget);
    await tester.enterText(_k('plaza-cxx-input-field'), 'c999');
    await tester.pump();
    await tester.tap(_k('plaza-cxx-input-confirm'));
    await tester.pumpAndSettle();
    expect(_k('plaza-cxx-input-dialog'), findsNothing);
    expect(
      find.descendant(
        of: _k('plaza-section-selector'),
        matching: find.text('C999'),
      ),
      findsOneWidget,
    );
    expect(_k('plaza-filter-empty'), findsOneWidget);
    expect(find.text('没有符合条件的清单'), findsOneWidget);
    expect(_k('plaza-filter-clear'), findsOneWidget);

    await tester.tap(_k('plaza-filter-clear'));
    await tester.pumpAndSettle();
    expect(_k('plaza-filter-empty'), findsNothing);
    expect(_k('plaza-discovery-bar'), findsOneWidget);
    expect(_k('share-card-allAges-rainy-rereads'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分类分区：只列主题标签（XP / 题材 / 形式）并筛清单；描述标签不进面板', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await tester.tap(_k('plaza-section-category'));
    await tester.pumpAndSettle();
    expect(_k('plaza-category-sheet'), findsOneWidget);
    // 纯爱（XP 主题）在全年龄档有 1 份清单；应出现在分类面板。
    final Finder pureLove = _k('plaza-category-tag-纯爱');
    expect(pureLove, findsOneWidget);
    expect(
      find.descendant(of: pureLove, matching: find.textContaining('1')),
      findsOneWidget,
    );
    // 描述标签不在分类面板里。
    expect(_k('plaza-category-tag-治愈'), findsNothing);
    expect(_k('plaza-category-tag-深夜'), findsNothing);

    await tester.tap(pureLove);
    await tester.pumpAndSettle();
    expect(_k('plaza-category-sheet'), findsNothing);
    expect(_k('plaza-category-picker'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('plaza-category-picker'),
        matching: find.text('分类 · 纯爱'),
      ),
      findsOneWidget,
    );
    expect(_k('share-card-allAges-goodbye-letters'), findsOneWidget);
    expect(_k('share-card-allAges-rainy-rereads'), findsNothing);

    // 清除入口现在在分类选择面板里（右上「分类 · 纯爱」→ 面板 → 清除分类）。
    await tester.tap(_k('plaza-category-picker'));
    await tester.pumpAndSettle();
    expect(_k('plaza-category-sheet'), findsOneWidget);
    await tester.tap(_k('plaza-category-clear'));
    await tester.pumpAndSettle();
    expect(_k('plaza-category-sheet'), findsNothing);
    expect(_k('plaza-category-picker'), findsNothing);
    expect(_k('share-card-allAges-rainy-rereads'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('画师下拉：热门 / 随机推荐 / 最新直接切任意画师模式；仅输入开搜索面板', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    await tester.tap(_k('plaza-section-author'));
    await tester.pumpAndSettle();
    // 选作者分区不弹输入面板；默认是「热门」任意作者模式。
    expect(_k('plaza-author-sheet'), findsNothing);
    expect(_k('plaza-author-picker'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('plaza-author-picker'),
        matching: find.text('热门'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ShareListCard), findsWidgets);

    await tester.tap(_k('plaza-author-picker'));
    await tester.pumpAndSettle();
    for (final String key in <String>[
      'plaza-author-hot',
      'plaza-author-random',
      'plaza-author-latest',
      'plaza-author-input',
    ]) {
      expect(_k(key), findsOneWidget, reason: '作者下拉应有 ');
    }

    // 最新：直接切到按作者最新活跃排序的清单，不弹任何输入面板。
    await tester.tap(_k('plaza-author-latest'));
    await tester.pumpAndSettle();
    expect(_k('plaza-author-sheet'), findsNothing);
    expect(
      find.descendant(
        of: _k('plaza-author-picker'),
        matching: find.text('最新'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ShareListCard), findsWidgets);

    // 热门：任意热门作者，直接出清单。
    await tester.tap(_k('plaza-author-picker'));
    await tester.pumpAndSettle();
    await tester.tap(_k('plaza-author-hot'));
    await tester.pumpAndSettle();
    expect(_k('plaza-author-sheet'), findsNothing);
    expect(
      find.descendant(
        of: _k('plaza-author-picker'),
        matching: find.text('热门'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ShareListCard), findsWidgets);

    // 随机推荐：直接抽一位作者筛清单，也不弹输入面板。
    await tester.tap(_k('plaza-author-picker'));
    await tester.pumpAndSettle();
    await tester.tap(_k('plaza-author-random'));
    await tester.pumpAndSettle();
    expect(_k('plaza-author-sheet'), findsNothing);
    expect(
      find.descendant(
        of: _k('plaza-author-picker'),
        matching: find.text('随机推荐'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ShareListCard), findsWidgets);

    // 只有「输入作者…」才打开可搜索的作者面板：罗马音 / 片假名都能找到林见鹿。
    await tester.tap(_k('plaza-author-picker'));
    await tester.pumpAndSettle();
    await tester.tap(_k('plaza-author-input'));
    await tester.pumpAndSettle();
    expect(_k('plaza-author-sheet'), findsOneWidget);
    expect(find.text('输入画师'), findsOneWidget);
    expect(_k('plaza-author-search'), findsOneWidget);

    await tester.enterText(_k('plaza-author-search'), 'Lin Jianlu');
    await tester.pumpAndSettle();
    expect(_k('plaza-author-option-林见鹿'), findsOneWidget);
    expect(_k('plaza-author-option-南屿'), findsNothing);
    await tester.enterText(_k('plaza-author-search'), 'リン');
    await tester.pumpAndSettle();
    expect(_k('plaza-author-option-林见鹿'), findsOneWidget);

    await tester.tap(_k('plaza-author-option-林见鹿'));
    await tester.pumpAndSettle();
    expect(_k('plaza-author-sheet'), findsNothing);
    expect(_k('plaza-author-picker'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('plaza-author-picker'),
        matching: find.text('画师 · 林见鹿'),
      ),
      findsOneWidget,
    );
    expect(_k('share-card-allAges-rainy-rereads'), findsOneWidget);
    expect(_k('share-card-allAges-late-night-pages'), findsNothing);

    // 清除具体作者 → 回到作者-热门任意作者模式（仍在作者分区）。
    await tester.tap(_k('plaza-author-picker'));
    await tester.pumpAndSettle();
    await tester.tap(_k('plaza-author-input'));
    await tester.pumpAndSettle();
    expect(_k('plaza-author-sheet'), findsOneWidget);
    await tester.tap(_k('plaza-author-clear'));
    await tester.pumpAndSettle();
    expect(_k('plaza-author-sheet'), findsNothing);
    expect(_k('plaza-author-picker'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('plaza-author-picker'),
        matching: find.text('热门'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ShareListCard), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('热门右侧下拉：最新 / 月 / 随机推荐；切分区后各自选择仍保留', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    expect(_firstCardId(tester), 'rainy-rereads');
    expect(
      find.descendant(
        of: _k('plaza-section-selector'),
        matching: find.text('最新'),
      ),
      findsOneWidget,
    );

    await tester.tap(_k('plaza-section-selector'));
    await tester.pumpAndSettle();
    expect(_k('plaza-hot-latest'), findsOneWidget);
    expect(_k('plaza-hot-month'), findsOneWidget);
    expect(_k('plaza-hot-random'), findsOneWidget);
    await tester.tap(_k('plaza-hot-month'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _k('plaza-section-selector'),
        matching: find.text('月'),
      ),
      findsOneWidget,
    );
    expect(_firstCardId(tester), 'book-fair-eight');

    // 切到 Comiket：右侧下拉变成场次（C109），不再是热门范围。
    await tester.tap(_k('plaza-section-cxx'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _k('plaza-section-selector'),
        matching: find.text('C109'),
      ),
      findsOneWidget,
    );
    // 切回热门：之前选的「月」仍保留。
    await tester.tap(_k('plaza-section-hot'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _k('plaza-section-selector'),
        matching: find.text('月'),
      ),
      findsOneWidget,
    );
    expect(_firstCardId(tester), 'book-fair-eight');

    // 随机推荐：重新洗牌（种子 +1）；可重复点，标签仍是「随机推荐」。
    await tester.tap(_k('plaza-section-selector'));
    await tester.pumpAndSettle();
    await tester.tap(_k('plaza-hot-random'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _k('plaza-section-selector'),
        matching: find.text('随机推荐'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ShareListCard), findsWidgets);

    // 换回最新：按更新时间排，第一张回到 rainy-rereads。
    await tester.tap(_k('plaza-section-selector'));
    await tester.pumpAndSettle();
    await tester.tap(_k('plaza-hot-latest'));
    await tester.pumpAndSettle();
    expect(_firstCardId(tester), 'rainy-rereads');
    expect(tester.takeException(), isNull);
  });

  testWidgets('发现栏随纵向滚动收起、向上滚回来（不占固定空位）', (
    WidgetTester tester,
  ) async {
    await _pumpApp(tester);
    expect(_k('plaza-discovery-bar'), findsOneWidget);

    await tester.drag(_feed(), const Offset(0, -380));
    await tester.pumpAndSettle();
    expect(
      _k('plaza-discovery-bar'),
      findsNothing,
      reason: '向下滚后发现栏应收起',
    );

    await tester.drag(_feed(), const Offset(0, 220));
    await tester.pumpAndSettle();
    expect(
      _k('plaza-discovery-bar'),
      findsOneWidget,
      reason: '向上滚后发现栏应回来',
    );
    expect(tester.takeException(), isNull);
  });
}
