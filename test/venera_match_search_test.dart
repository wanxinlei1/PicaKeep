/// venera 反向搜索纯函数（89 §14.4.3 / §14.6 T7.3）的单测。
///
/// 覆盖：候选源语言排序（日 / 英 / 中）、相似度取高（原题与 strip 后）、
/// 0.85 阈值边界、同分取先出现者、空候选。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/comic_source/comic_source.dart'
    show ComicSource, SearchOptionGroup, SearchPageData, SearchQuery;
import 'package:picakeep/comic_source/js_source/search_option_list.dart'
    show buildJsSearchArguments;
import 'package:picakeep/foundation/venera_match_search.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';

class _FakeComic extends BaseComic {
  const _FakeComic({required this.title, required this.id});

  @override
  final String title;
  @override
  final String id;

  @override
  String get subTitle => '';
  @override
  String get cover => '';
  @override
  List<String> get tags => const <String>[];
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'id': id, 'title': title};
}

void main() {
  group('veneraSearchCandidateSourceKeys（语言候选序）', () {
    test('日文（含平假名 / 片假名）：picacg、jm 在先', () {
      expect(
        veneraSearchCandidateSourceKeys('彼女の恋'),
        <String>['picacg', 'jm', 'ehentai', 'nhentai'],
      );
      expect(
        veneraSearchCandidateSourceKeys('カタカナ'),
        <String>['picacg', 'jm', 'ehentai', 'nhentai'],
      );
    });

    test('英文（拉丁字母为主且无 CJK）：ehentai、nhentai 在先', () {
      expect(
        veneraSearchCandidateSourceKeys('Some English Title'),
        <String>['ehentai', 'nhentai', 'picacg', 'jm'],
      );
    });

    test('中文 / 混合 / 纯数字：jm、picacg 在先', () {
      expect(
        veneraSearchCandidateSourceKeys('作品甲'),
        <String>['jm', 'picacg', 'ehentai', 'nhentai'],
      );
      expect(
        veneraSearchCandidateSourceKeys('作品甲 English'),
        <String>['jm', 'picacg', 'ehentai', 'nhentai'],
      );
      expect(
        veneraSearchCandidateSourceKeys('12345'),
        <String>['jm', 'picacg', 'ehentai', 'nhentai'],
      );
      expect(
        veneraSearchCandidateSourceKeys(''),
        <String>['jm', 'picacg', 'ehentai', 'nhentai'],
      );
    });

    test('四个内置源：顺序只是先后，集合恒为四源', () {
      for (final title in <String>['彼女の恋', 'English', '作品甲', '123']) {
        final order = veneraSearchCandidateSourceKeys(title);
        expect(order.toSet(), <String>{'picacg', 'jm', 'ehentai', 'nhentai'});
        expect(order, hasLength(4));
      }
    });
  });

  group('相似度与阈值', () {
    test('候选原题带噪音：strip 后取高（原题低分也能命中）', () {
      // 原题 '[DL版]作品甲' 归一化后多了 dl版 前缀，原题相似度低；strip 后 1.0。
      expect(veneraSearchTitleScore('作品甲', '作品甲'), 1.0);
      expect(veneraSearchTitleScore('作品甲', '【汉化组】作品甲 [DL版]'), 1.0);
      final rawOnly = veneraSearchTitleScore('作品甲', '作品甲 (仮)');
      expect(rawOnly, 1.0, reason: 'stripTitleNoise 结尾字符 (仮) 会被剥');
    });

    test('0.85 边界：恰好 0.85 采纳；0.80 不采纳', () {
      const stripped = 'aaaaaaaaaaaaaaaaaaaa'; // 20 个 a
      const atThreshold = 'aaaaaaaaaaaaaaaaabbb'; // 17 a + 3 b → 距离 3 → 0.85
      const below = 'aaaaaaaaaaaaaaaaabbbb'; // 16 a + 4 b → 距离 4 → 0.80

      final hit = pickVeneraSearchCandidate(stripped, const <BaseComic>[
        _FakeComic(title: atThreshold, id: 'at'),
      ]);
      expect(hit, isNotNull);
      expect(hit!.comic.id, 'at');
      expect(hit.similarity, closeTo(0.85, 1e-9));

      final miss = pickVeneraSearchCandidate(stripped, const <BaseComic>[
        _FakeComic(title: below, id: 'below'),
      ]);
      expect(miss, isNull, reason: '0.80 < 0.85 不采纳');
    });

    test('阈值可配置', () {
      const stripped = 'aaaaaaaaaaaaaaaaaaaa';
      const below = 'aaaaaaaaaaaaaaaaabbbb'; // 0.80
      expect(
        pickVeneraSearchCandidate(
          stripped,
          const <BaseComic>[_FakeComic(title: below, id: 'below')],
          threshold: 0.80,
        ),
        isNotNull,
      );
    });
  });

  group('pickVeneraSearchCandidate（最高分候选）', () {
    test('取最高分；空候选 → null', () {
      final match = pickVeneraSearchCandidate('作品甲', const <BaseComic>[
        _FakeComic(title: '完全不同的名字', id: 'bad'),
        _FakeComic(title: '作品甲', id: 'good'),
        _FakeComic(title: '作品甲2', id: 'ok'),
      ]);
      expect(match, isNotNull);
      expect(match!.comic.id, 'good');
      expect(match.similarity, 1.0);

      expect(pickVeneraSearchCandidate('作品甲', const <BaseComic>[]), isNull);
    });

    test('同分取先出现者（不因后出现同分而替换）', () {
      final match = pickVeneraSearchCandidate('作品甲', const <BaseComic>[
        _FakeComic(title: '作品甲', id: 'first'),
        _FakeComic(title: '作品甲', id: 'second'),
      ]);
      expect(match, isNotNull);
      expect(match!.comic.id, 'first');
    });

    test('候选 strip 后取高：带噪音的候选也能胜过原题略近的候选', () {
      final match = pickVeneraSearchCandidate('作品甲', const <BaseComic>[
        _FakeComic(title: '作品甲二', id: 'near-raw'),
        _FakeComic(title: '【汉化组】作品甲 [DL版]', id: 'stripped-exact'),
      ]);
      expect(match, isNotNull);
      expect(match!.comic.id, 'stripped-exact');
      expect(match.similarity, 1.0);
    });

    test('124.20 全量打分：短词分对所有候选都 1.0 并列 → 用「去掉 (N) 标号」的整串标题分高低', () {
      const dir = '[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化](2)';
      expect(
        veneraSearchScoreTitle(dir),
        '[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化]',
        reason: '只去掉尾部 (2) 标号，别的都保留',
      );
      expect(veneraSearchScoreTitle('普通标题'), '普通标题');
      expect(veneraSearchScoreTitle('title (2)'), 'title');
      expect(veneraSearchScoreTitle('title (2) '), 'title');
      expect(veneraSearchScoreTitle('title(1)'), 'title');
      expect(veneraSearchScoreTitle('title (3)'), 'title');
      expect(veneraSearchScoreTitle('title (12)'), 'title');
      expect(veneraSearchScoreTitle('(2)'), '(2)', reason: '去成空 → 原样返回');
      expect(veneraSearchScoreTitle('title（1）'), 'title（1）',
          reason: '全角括号不认（venera 的重复后缀是半角 (N)）');

      const correct = '[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化]';
      const other = '[別サークル] たんプリまんが (名探偵プリキュア!) [別組]';
      final stripped = stripVeneraTitleForSearch(dir);
      expect(stripped, 'たんプリまんが');
      // 短词分：两个候选都 1.0（strip 后都成了「たんプリまんが」）→ 并列，只能取先出现的。
      expect(veneraSearchTitleScore(stripped, correct), 1.0);
      expect(veneraSearchTitleScore(stripped, other), 1.0);
      // 全量分：正确候选 1.0，另一个 0.52 → 分得开、选对。
      final fullTitle = veneraSearchScoreTitle(dir);
      expect(veneraSearchFullTitleScore(fullTitle, correct), 1.0);
      expect(veneraSearchFullTitleScore(fullTitle, other), lessThan(0.85));

      final hit = pickVeneraSearchCandidate(
        stripped,
        const <BaseComic>[
          _FakeComic(title: other, id: 'wrong'),
          _FakeComic(title: correct, id: 'ok'),
        ],
        fullTitle: fullTitle,
      );
      expect(hit, isNotNull);
      expect(hit!.comic.id, 'ok');
      expect(hit.similarity, 1.0);
      // 不传 fullTitle → 短词分并列取先出现（other）→ 旧行为不变。
      final legacy = pickVeneraSearchCandidate(
        stripped,
        const <BaseComic>[
          _FakeComic(title: other, id: 'wrong'),
          _FakeComic(title: correct, id: 'ok'),
        ],
      );
      expect(legacy!.comic.id, 'wrong');
    });
  });

  group('stripVeneraTitleForSearch', () {
    test('去噪；空串 / 纯噪音 → 空（调用方据此返回 noMatch，不搜索）', () {
      expect(stripVeneraTitleForSearch('【汉化组】作品甲 (C101) [DL版]'), '作品甲');
      expect(stripVeneraTitleForSearch(''), isEmpty);
      expect(stripVeneraTitleForSearch('[DL版]'), isEmpty);
      expect(stripVeneraTitleForSearch('   '), isEmpty);
    });
  });

  group('覆盖档兜底候选源（124.19：只用对应源）', () {
    test('JS 对应源：只返回该 JS 源，不夹带内置 4 源 / 其它 JS 源', () {
      expect(
        veneraSearchCandidateSourceKeys(
          'たんプリまんが',
          detailSourceKey: 'custom_js_wnacg',
        ),
        <String>['custom_js_wnacg'],
      );
    });

    test('内置对应源：只返回该内置源，不按语言顺序扩成四源', () {
      // 英文标题本来 ehentai / nhentai 在先；对应源是 picacg 时不能带出其它源。
      expect(
        veneraSearchCandidateSourceKeys(
          'Some English Title',
          detailSourceKey: 'picacg',
        ),
        <String>['picacg'],
      );
      expect(
        veneraSearchCandidateSourceKeys(
          'English Title',
          detailSourceKey: ' ehentai ',
        ),
        <String>['ehentai'],
      );
    });

    test('显式空串（没有对应源）→ 空列表，不退回内置 4 源乱搜', () {
      expect(
        veneraSearchCandidateSourceKeys('作品甲', detailSourceKey: ''),
        isEmpty,
      );
      expect(
        veneraSearchCandidateSourceKeys('作品甲', detailSourceKey: '   '),
        isEmpty,
      );
    });

    test('不传 detailSourceKey（未覆盖档）→ 仍是原内置 4 源语言序', () {
      expect(
        veneraSearchCandidateSourceKeys('たんプリまんが'),
        <String>['picacg', 'jm', 'ehentai', 'nhentai'],
      );
      expect(
        veneraSearchCandidateSourceKeys('Some English Title'),
        <String>['ehentai', 'nhentai', 'picacg', 'jm'],
      );
    });
  });

  group('JS 源搜索（124.19）', () {
    // 假 JS 源：与 `comic_source.dart` 注册真实 JS 源同构——optionGroups +
    // createSession，用 buildJsSearchArguments 把 query.jsOptions 拼成实参。
    const groups = <SearchOptionGroup>[
      SearchOptionGroup(
        label: '排序',
        type: SearchOptionGroup.selectType,
        options: <String, String>{'newest': '最新', 'hot': '热门'},
        defaultValue: 'newest',
      ),
      SearchOptionGroup(
        label: '分类',
        type: SearchOptionGroup.multiSelectType,
        options: <String, String>{'a': 'A', 'b': 'B'},
        defaultValue: <String>['a'],
      ),
      SearchOptionGroup(
        label: '语言',
        type: SearchOptionGroup.dropdownType,
        options: <String, String>{'-<none>': '不限', 'chinese': '中文'},
      ),
    ];

    test('veneraSearchFirstPage 给 JS 源：走 createSession，jsOptions 留空即源默认选项',
        () async {
      SearchQuery? captured;
      final pages = <int>[];
      final source = ComicSource.named(
        key: 'custom_js_wnacg',
        name: '绅士',
        requiresLogin: false,
        searchPageData: SearchPageData(
          loadPage: (keyword, page, option) async =>
              const Res<List<BaseComic>>(<BaseComic>[]),
          optionGroups: groups,
          defaultOption: '',
          createSession: (query) {
            captured = query;
            return (page, {bool refresh = false}) async {
              pages.add(page);
              final args = buildJsSearchArguments(groups, query.jsOptions);
              return Res<List<BaseComic>>(<BaseComic>[
                _FakeComic(
                  title: '${query.effectiveKeyword}|'
                      '${args!.map((e) => '$e').join('|')}',
                  id: '1',
                ),
              ]);
            };
          },
        ),
      );

      final result = await veneraSearchFirstPage(source, 'たんプリまんが');
      expect(result.error, isFalse);
      expect(pages, <int>[1]);
      expect(captured, isNotNull);
      expect(captured!.sourceKey, 'custom_js_wnacg');
      expect(captured!.inputKeyword, 'たんプリまんが');
      expect(captured!.effectiveKeyword, 'たんプリまんが');
      expect(captured!.jsOptions, isEmpty, reason: '不硬造 jsOptions；空 Map 走源声明默认值');
      expect(captured!.option, '');
      // 空 jsOptions → buildJsSearchArguments 逐组回落源默认：select 默认 'newest'、
      // multi-select 默认 ['a'] 的 JSON 串、dropdown 没有默认 → null。
      expect(
        buildJsSearchArguments(groups, captured!.jsOptions),
        <Object?>['newest', '["a"]', null],
      );
      expect(
        result.dataOrNull?.single.title,
        'たんプリまんが|newest|["a"]|null',
      );
    });

    test('veneraSearchSourceUsable 对 JS 源成立（已启用 + searchPageData + 不需登录）', () {
      final source = ComicSource.named(
        key: 'custom_js_wnacg',
        name: '绅士',
        requiresLogin: false,
        searchPageData: SearchPageData(
          loadPage: (keyword, page, option) async =>
              const Res<List<BaseComic>>(<BaseComic>[]),
        ),
      );
      expect(veneraSearchSourceUsable(source), isTrue);
    });
  });
}
