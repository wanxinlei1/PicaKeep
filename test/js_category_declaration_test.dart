/// venera `category` / `categoryComics` 的纯解析测试。
///
/// 为什么必须覆盖这些点：
/// - 静态解析（老索引升级）只认字面量；表达式/动态 loader 必须**标记未知**而不是
///   猜一个空分类，否则升级后用户的分类页会永久空着；
/// - `categoryParams[i]` / `groupParam` / 新式 `target.attributes.param` 三种
///   param 来源都要对，错一个就会拿错请求值去站点查「分类」；
/// - `itemType: "search"` 要能识别，页面据此进入搜索而不是分类加载；
/// - optionList 的「值-文本」按**第一个** `-` 切分，且空值（`"-全部"`）是合法的
///   默认值 —— 丢掉它默认榜期/默认排序会错位；
/// - 探针脚本绝不能读 `load` / `loader` 函数本体（`_JSFunction` 无法序列化，
///   读回来会让整个源装不上）。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/category_declaration.dart';
import 'package:picakeep/comic_source/js_source/models.dart';

void main() {
  group('parseCategoryDeclarationFromSource：三态与结构', () {
    test('没有 category 声明 → none（明确没有，不是未知）', () {
      const text = '''
class Demo extends ComicSource {
  explore = [];
}
''';
      final declaration = parseCategoryDeclarationFromSource(text);
      expect(declaration, isNotNull);
      expect(declaration!.producesEntries, isFalse);
      expect(declaration.parts, isEmpty);
    });

    test('函数里的局部变量 `category = ...` 不会被当成类字段', () {
      const text = '''
class Demo extends ComicSource {
  search = {
    load: async (category) => {
      category = category.replaceAll(" ", "-");
      return {};
    },
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text);
      expect(declaration, isNotNull);
      expect(declaration!.parts, isEmpty);
    });

    test('fixed 分组 + categoryParams：label/category/param 三者正确', () {
      const text = r'''
class Demo extends ComicSource {
  category = {
    title: "演示站",
    parts: [
      {
        name: "类型",
        type: "fixed",
        categories: ["全部", "恋爱", "纯爱"],
        categoryParams: ["all", "lianai", "chunai"],
        itemType: "category",
      },
    ],
    enableRankingPage: true,
  };

  categoryComics = {
    load: async (category, param, options, page) => ({ comics: [], maxPage: 1 }),
    optionList: [
      { label: "地区", options: ["-全部", "cn-国漫", "jp-日本"] },
      { options: ["-全部", "serial-连载中"], default: "-全部" },
    ],
    ranking: {
      options: ["-最新发布", "update-最新更新"],
      load: async (option, page) => ({ comics: [], maxPage: 1 }),
    },
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      expect(declaration.title, '演示站');
      expect(declaration.parts, hasLength(1));
      final part = declaration.parts.single;
      expect(part.name, '类型');
      expect(part.type, JsCategoryPart.typeFixed);
      expect(part.itemType, JsCategoryPart.itemTypeCategory);
      expect(part.items, hasLength(3));
      expect(part.items[0].label, '全部');
      expect(part.items[0].category, '全部');
      expect(part.items[0].param, 'all');
      expect(part.items[2].label, '纯爱');
      expect(part.items[2].param, 'chunai');
      expect(declaration.hasRankingLoad, isTrue);
      expect(declaration.enableRankingPage, isTrue);
      expect(declaration.hasRanking, isTrue);
      expect(declaration.rankingOptions.map((o) => o.value),
          <String>['', 'update']);
      expect(declaration.rankingOptions.first.label, '最新发布');
      expect(declaration.optionGroups, hasLength(2));
      expect(declaration.optionGroups.first.options.map((o) => o.value),
          <String>['', 'cn', 'jp']);
      expect(declaration.optionGroups.first.options.first.label, '全部');
      expect(declaration.optionGroups[1].defaultValue, '-全部');
      expect(declaration.needsProbe, isFalse);
    });

    test('itemType=search 的分组被识别；randomNumber 保留', () {
      const text = '''
class Demo extends ComicSource {
  category = {
    parts: [
      {
        name: "标签",
        type: "random",
        randomNumber: 20,
        categories: ["A", "B", "C"],
        itemType: "search",
      },
    ],
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      final part = declaration.parts.single;
      expect(part.isSearchType, isTrue);
      expect(part.isRandom, isTrue);
      expect(part.randomNumber, 20);
      expect(part.items, hasLength(3));
      expect(part.items.first.param, isNull);
    });

    test('categoryParams 缺失 → param 为 null；groupParam 作为兜底', () {
      const text = '''
class Demo extends ComicSource {
  category = {
    parts: [
      { name: "语言", type: "fixed", categories: ["Chinese"], groupParam: "language" },
      { name: "类型", type: "fixed", categories: ["恋爱"] },
    ],
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      expect(declaration.parts[0].items.single.param, 'language');
      expect(declaration.parts[1].items.single.param, isNull);
    });

    test('新式对象条目：target.attributes 里的 category/param 被取出', () {
      const text = '''
class Demo extends ComicSource {
  category = {
    parts: [
      {
        name: "热门TAG",
        type: "fixed",
        categories: [
          { label: "全部", target: { page: "category", attributes: { category: "全部" } } },
          { label: "NTR", target: { page: "category", attributes: { category: "NTR", param: "netorare" } } },
        ],
      },
    ],
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      final items = declaration.parts.single.items;
      expect(items, hasLength(2));
      expect(items[0].label, '全部');
      expect(items[0].category, '全部');
      expect(items[0].param, isNull);
      expect(items[1].label, 'NTR');
      expect(items[1].category, 'NTR');
      expect(items[1].param, 'netorare');
    });

    test('表达式分类（Object.values）→ incomplete + needsProbe，不猜条目', () {
      const text = '''
class Demo extends ComicSource {
  category = {
    parts: [
      {
        name: "类型",
        type: "fixed",
        categories: Object.values(Demo.categoryParamDict),
        categoryParams: Object.values(Demo.categoryParamDict),
      },
    ],
  };
  categoryComics = {
    load: async (category, param, options, page) => ({ comics: [], maxPage: 1 }),
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      final part = declaration.parts.single;
      expect(part.name, '类型');
      expect(part.items, isEmpty, reason: '表达式读不出静态条目，不能猜');
      expect(part.incomplete, isTrue);
      expect(declaration.needsProbe, isTrue);
    });

    test('动态 loader 分组：标记动态、不读 loader，仍可作为可用目录', () {
      const text = '''
class Demo extends ComicSource {
  category = {
    parts: [
      {
        name: "作者",
        type: "dynamic",
        loader: () => [{ label: "某人", target: { keyword: "某人" } }],
      },
    ],
  };
  categoryComics = {
    load: async (category, param, options, page) => ({ comics: [], maxPage: 1 }),
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      final part = declaration.parts.single;
      expect(part.isDynamic, isTrue);
      expect(part.items, isEmpty);
      expect(declaration.hasDirectory, isTrue);
      expect(declaration.producesEntries, isTrue);
      // 读取脚本本身出现 loader 字样不代表执行了它；静态解析只登记「是动态的」。
      expect(declaration.needsProbe, isFalse);
    });

    test('category 存在但没有 categoryComics：标记 needsProbe', () {
      const text = '''
class Demo extends ComicSource {
  category = {
    parts: [{ name: "类型", type: "fixed", categories: ["A"] }],
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      expect(declaration.parts, hasLength(1));
      expect(declaration.needsProbe, isTrue);
    });

    test('load 里带引号的正则不会带偏扫描，后面的 optionList 仍能读出', () {
      // 真实源（ykmh）的 `load` 里有 `/<li class="...">/g` 这种带引号的正则：
      // 不跳过正则，配平扫描会在 `load` 的 `}` 处提前收尾，整段 optionList 丢失
      // —— 结果页就会给源发空 args，而源里 `options[1].split("-")` 会直接抛错。
      const text = r'''
class Demo extends ComicSource {
  category = {
    parts: [{ name: "主题", type: "fixed", categories: ["A"] }],
  };
  categoryComics = {
    load: async (category, param, options, page) => {
      let sort = options[1].split("-")[0];
      const pattern = /<li class="list-comic" data-key="(\d+)">/g;
      let match;
      while ((match = pattern.exec("")) !== null) { sort += match[1]; }
      return { comics: [], maxPage: 1 };
    },
    optionList: [
      { options: ["update-更新时间", "click-点击量"] },
      { options: ["0-降序", "1-升序"] },
    ],
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      expect(declaration.optionGroups, hasLength(2));
      expect(declaration.optionGroups[0].options.map((o) => o.value),
          <String>['update', 'click']);
      expect(declaration.optionGroups[1].options.map((o) => o.value),
          <String>['0', '1']);
    });

    test('category 段之后的 search 段不会被当成分类内容', () {
      const text = '''
class Demo extends ComicSource {
  category = {
    parts: [{ name: "类型", type: "fixed", categories: ["恋爱"] }],
  };
  search = {
    load: async (keyword, options, page) => ({ comics: [], maxPage: 1 }),
    optionList: [{ options: ["mr-最新"] }],
  };
}
''';
      final declaration = parseCategoryDeclarationFromSource(text)!;
      expect(declaration.parts.single.items.single.category, '恋爱');
      // search 的 optionList 不能被当成 categoryComics.optionList。
      expect(declaration.optionGroups, isEmpty);
    });
  });

  group('探针脚本：不读函数本体', () {
    test('安装期脚本不调用 loader、不出现 .call', () {
      final script = buildCategoryProbeScript();
      expect(script, isNot(contains('loader.call')));
      expect(script, isNot(contains('categoryComics.load')));
      expect(script, isNot(contains('JSON.stringify')));
    });

    test('运行期脚本会 await 动态 loader', () {
      final script = buildCategoryRuntimeProbeScript();
      expect(script, contains('loader.call'));
      expect(script, contains('await'));
      expect(script, startsWith('(async () => {'));
    });

    test('两个脚本都从 globalThis.__jsSource 读结构', () {
      for (final script in <String>[
        buildCategoryProbeScript(),
        buildCategoryRuntimeProbeScript(),
      ]) {
        expect(script, contains('globalThis.__jsSource'));
        expect(script, contains('categoryComics'));
      }
    });
  });

  group('categoryOptionGroupsFromRaw 与选项编码', () {
    List<JsCategoryOptionGroup> groupsOf() {
      final groups = categoryOptionGroupsFromRaw(<Object?>[
        <String, Object?>{
          'label': '地区',
          'options': <String>['-全部', 'cn-国漫', 'jp-日本'],
        },
        <String, Object?>{
          'type': 'multi-select',
          'options': <String>['-全部', 'a-甲', 'b-乙'],
        },
        <String, Object?>{
          'type': 'dropdown',
          'options': <String>['-全部', 'x-X'],
          'default': '',
        },
      ]);
      return groups;
    }

    test('原始结构 → 组：类型缺省 select，「值-文本」按第一个 - 切', () {
      final groups = groupsOf();
      expect(groups, hasLength(3));
      expect(groups[0].type, JsCategoryOptionGroup.selectType);
      expect(groups[0].options.map((o) => o.value), <String>['', 'cn', 'jp']);
      expect(groups[0].options[1].label, '国漫');
      expect(groups[1].type, JsCategoryOptionGroup.multiSelectType);
      expect(groups[2].type, JsCategoryOptionGroup.dropdownType);
    });

    test('默认 args：select 取第一值、multi 编 JSON 数组、dropdown 不限为 null', () {
      final groups = groupsOf();
      final args = encodeCategoryLoadOptions(groups, null);
      expect(args, hasLength(3));
      expect(args[0], '');
      expect(args[1], '[]');
      expect(args[2], isNull);
    });

    test('用户选中第一组 → 只覆盖 group0，其余组保持默认', () {
      final groups = groupsOf();
      final args = encodeCategoryLoadOptions(groups, 'jp');
      expect(args[0], 'jp');
      expect(args[1], '[]');
      expect(args[2], isNull);
    });

    test('未知/非法选中值不覆盖（回落默认，不把错值发给源）', () {
      final groups = groupsOf();
      expect(encodeCategoryLoadOptions(groups, 'nope')[0], '');
    });

    test('没有选项组 → 空数组（源侧 options[0] 是 undefined，不是 [] 的表象）', () {
      expect(encodeCategoryLoadOptions(const <JsCategoryOptionGroup>[], 'x'),
          isEmpty);
    });

    test('多选组声明了默认值 → 编成 JSON 数组字符串', () {
      final groups = categoryOptionGroupsFromRaw(<Object?>[
        <String, Object?>{
          'type': 'multi-select',
          'options': <String>['1-甲', '2-乙', '3-丙'],
          'default': <String>['1', '3'],
        },
      ]);
      expect(encodeCategoryLoadOptions(groups, null).single,
          '["1","3"]');
    });
  });

  group('JsCategoryDeclaration 持久化形态', () {
    test('动态分组条目写回时清空，动态标记保留', () {
      const declaration = JsCategoryDeclaration(
        parts: <JsCategoryPart>[
          JsCategoryPart(
            name: '作者',
            isDynamic: true,
            items: <JsCategoryItem>[
              JsCategoryItem(label: '某人', category: '某人'),
            ],
          ),
        ],
      );
      final persisted = declaration.persistedForm();
      expect(persisted.needsProbe, isFalse);
      expect(persisted.parts.single.isDynamic, isTrue);
      expect(persisted.parts.single.items, isEmpty);
    });

    test('JSON 往返：字段与选项保持', () {
      const declaration = JsCategoryDeclaration(
        title: 't',
        enableRankingPage: true,
        parts: <JsCategoryPart>[
          JsCategoryPart(
            name: '类型',
            type: JsCategoryPart.typeRandom,
            randomNumber: 5,
            itemType: JsCategoryPart.itemTypeSearch,
            items: <JsCategoryItem>[
              JsCategoryItem(label: 'A', category: 'A', param: 'a'),
            ],
          ),
        ],
        optionGroups: <JsCategoryOptionGroup>[
          JsCategoryOptionGroup(
            label: '排序',
            type: JsCategoryOptionGroup.dropdownType,
            options: <JsCategoryOptionValue>[
              JsCategoryOptionValue(value: '', label: '默认'),
            ],
          ),
        ],
        rankingOptions: <JsCategoryOptionValue>[
          JsCategoryOptionValue(value: '', label: '全部'),
        ],
        hasRankingLoad: true,
      );
      final parsed = JsCategoryDeclaration.tryParse(declaration.toJson())!;
      expect(parsed.title, 't');
      expect(parsed.enableRankingPage, isTrue);
      expect(parsed.hasRanking, isTrue);
      final part = parsed.parts.single;
      expect(part.isRandom, isTrue);
      expect(part.randomNumber, 5);
      expect(part.isSearchType, isTrue);
      expect(part.items.single.param, 'a');
      expect(parsed.optionGroups.single.type,
          JsCategoryOptionGroup.dropdownType);
      expect(parsed.rankingOptions.single.value, '');
    });

    test('坏结构按未知处理（parts 不是数组 → needsProbe）', () {
      final parsed = JsCategoryDeclaration.tryParse(<String, Object?>{
        'parts': 'oops',
        'enableRankingPage': true,
      });
      expect(parsed, isNotNull);
      expect(parsed!.needsProbe, isTrue);
    });

    test('probe 返回值：空对象 → 明确没有；非对象 → null（未知）', () {
      final none = JsCategoryDeclaration.fromProbe(<String, Object?>{});
      expect(none, isNotNull);
      expect(none!.producesEntries, isFalse);
      expect(JsCategoryDeclaration.fromProbe(null), isNull);
    });
  });
}
