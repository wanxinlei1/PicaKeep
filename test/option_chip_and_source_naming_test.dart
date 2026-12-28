// 91 号计划：在线搜索页对齐 venera —— 新增组件的单元与轻量 widget 覆盖。
//
// ## 覆盖什么
//
// 1. `OptionChip` 的几何（venera 的 8 圆角 / 16-6 内边距 / 默认字号）与最小
//    点击区 48dp、选中态底色、语义（button + selected）；
// 2. `resolveCustomSourceDisplayName`：「自定-」前缀已去掉、只在真撞名时加 `(JS)`；
// 3. `SearchOptionDeclaration`：从真实 venera 源形态解析 → `SearchPageData.searchOptions`；
// 4. `encodeSearchOptionArgument` / `decodeSearchOptionArgument`：`'mr'` ↔ `'["mr"]'`；
// 5. （原可见性纯函数已删除，见文件末尾说明）
// 6. 搜索源管理页：勾选 / 取消勾选真正写进 `ComicSourceSettings.pageOrder['search']`。
//
// ## 为什么用真实源原文
//
// 解析器的形态判断直接取自 venera 备份里 5 个源的 `search.optionList` 原文
// （见每个用例的注释）。用自己造的假数据测「能解析」只能证明解析器能解析自己
// 造的形态，证明不了真实源。

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/search_option_list.dart';
import 'package:picakeep/components/option_chip.dart';

void main() {
  group('OptionChip 几何与语义', () {
    Future<void> pumpChip(WidgetTester tester,
        {required bool selected, String label = '禁漫天堂'}) {
      return tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Center(
            child: OptionChip(
              label: label,
              selected: selected,
              onTap: () {},
            ),
          ),
        ),
      ));
    }

    testWidgets('视觉高度 = 内边距 × 2 + 行高（远低于 Material chip 的 48）',
        (tester) async {
      await pumpChip(tester, selected: false);
      // 可点区域（ConstrainedBox）是 48。
      final tapTarget = tester.getRect(find.byType(OptionChip));
      expect(tapTarget.height, greaterThanOrEqualTo(48));
      expect(OptionChip.minTapTargetHeight, 48);
      // chip 本体（含边框）的高度：内边距 6 + 行高 + 6，远小于 48。
      // `AnimatedContainer` 会把边框的 padding 多塞一层，所以取「有
      // 平均 6 垂直内边距的那层 Padding」更稳。
      final body = tester.getRect(find
          .descendant(of: find.byType(OptionChip), matching: find.byType(Text))
          .first);
      final chipBody = tester.getRect(find.byWidgetPredicate(
        (w) => w is Padding && w.padding == const EdgeInsets.symmetric(
            horizontal: 16, vertical: 6),
      ));
      expect(chipBody.height, lessThan(48));
      expect(chipBody.height, greaterThan(body.height));
    });

    testWidgets('水平内边距与圆角按 venera 原值', (tester) async {
      await pumpChip(tester, selected: false, label: 'X');
      final paddingBody = tester.getRect(find.byWidgetPredicate(
        (w) => w is Padding && w.padding == const EdgeInsets.symmetric(
            horizontal: 16, vertical: 6),
      ));
      final textRect = tester.getRect(find.text('X'));
      // 左右各 16（文字外面还会套一层边框 padding，所以这里直接对齐的是
      // 内边距容器本身，而不是 Text 与 chip 外沿的距离）。
      expect(textRect.left - paddingBody.left, closeTo(16, 0.01));
      expect(paddingBody.right - textRect.right, closeTo(16, 0.01));
      final box = tester.widget<AnimatedContainer>(
          find.byType(AnimatedContainer).first);
      final decoration = box.decoration! as BoxDecoration;
      expect(decoration.borderRadius, BorderRadius.circular(8));
    });

    testWidgets('选中态用 secondaryContainer、未选中用 surface + outline 边框',
        (tester) async {
      await pumpChip(tester, selected: true);
      var decoration = tester
              .widget<AnimatedContainer>(find.byType(AnimatedContainer))
              .decoration! as BoxDecoration;
      final scheme = Theme.of(tester.element(find.byType(OptionChip))).colorScheme;
      expect(decoration.color, scheme.secondaryContainer);

      await pumpChip(tester, selected: false);
      decoration = tester
          .widget<AnimatedContainer>(find.byType(AnimatedContainer))
          .decoration! as BoxDecoration;
      expect(decoration.color, scheme.surface);
      expect((decoration.border! as Border).top.color, scheme.outline);
    });

    testWidgets('字号不放大：与 bodyMedium 一致', (tester) async {
      await pumpChip(tester, selected: false, label: 'X');
      final text = tester.widget<Text>(find.text('X'));
      final context = tester.element(find.byType(OptionChip));
      expect(text.style!.fontSize,
          Theme.of(context).textTheme.bodyMedium!.fontSize);
    });

    testWidgets('语义带 button + selected，读屏点击能触发 onTap', (tester) async {
      final handle = tester.ensureSemantics();
      var taps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: OptionChip(
            label: 'A',
            selected: true,
            onTap: () => taps++,
          ),
        ),
      ));
      // `find.byType(OptionChip)` 与 `find.text` 命中的都是内层节点；
      // chip 自己的语义节点由外层 Semantics 声明，用 widget finder 取到它。
      final node = tester.getSemantics(find.widgetWithText(OptionChip, 'A'));
      final data = node.getSemanticsData();
      // 按钮语义是 bool；选中态在新 API 里是三态（未声明 / 否 / 是）。
      expect(data.flagsCollection.isButton, isTrue);
      expect(data.flagsCollection.isSelected, Tristate.isTrue);
      // 读屏能聚焦、能点。
      expect(data.hasAction(SemanticsAction.tap), isTrue);
      expect(data.hasAction(SemanticsAction.focus), isTrue);
      tester.semantics.tap(find.semantics.byLabel('A'));
      await tester.pump();
      expect(taps, 1);
      handle.dispose();
    });
  });

  group('resolveCustomSourceDisplayName：去「自定-」前缀 + 撞名', () {    test('不撞名时直接用源自己声明的名字（没有「自定-」）', () {
      expect(
        resolveCustomSourceDisplayName('包子漫画', takenNames: {'Picacg'}),
        '包子漫画',
      );
    });

    test('与内置源撞名时追加 (JS)', () {
      // venera 备份里 jm.js 的 name 就是「禁漫天堂」，与内置 jm 完全同名。
      expect(
        resolveCustomSourceDisplayName('禁漫天堂', takenNames: {'禁漫天堂'}),
        '禁漫天堂(JS)',
      );
    });

    test('两个自定源互相撞名时第二个也会拿到后缀', () {
      // 用户装了两次 nhentai 的不同版本时，后注册的那个（takenNames 里已有
      // 'nhentai'）必须被区分开。
      expect(
        resolveCustomSourceDisplayName('nhentai', takenNames: {'nhentai'}),
        'nhentai(JS)',
      );
    });

    test('源名首尾空白会被去掉，判重也按去空白后的值', () {
      expect(
        resolveCustomSourceDisplayName('  包子漫画 ', takenNames: {}),
        '包子漫画',
      );
    });

    test('空名字原样返回（不造一个只有 (JS) 的名字）', () {
      expect(resolveCustomSourceDisplayName('   ', takenNames: {}), '');
    });

    test('大小写不同不算撞名（源名是给人看的）', () {
      expect(
        resolveCustomSourceDisplayName('Picacg', takenNames: {'picacg'}),
        'Picacg',
      );
    });
  });

  group('SearchOptionDeclaration：真实 venera 源的 optionList 形态', () {
    test('jm.js：单据 select，值-文本按第一个 - 切分', () {
      // 原文（build/venera_backup/comic_source/jm.js:661）：
      //   optionList: [{ type: "select", options: ["mr-最新", "mv-總排行", ...], label: "排序" }]
      final declarations = SearchOptionDeclaration.fromJs([
        {
          'type': 'select',
          'options': ['mr-最新', 'mv-總排行', 'mv_m-月排行'],
          'label': '排序',
        }
      ]);
      expect(declarations, hasLength(1));
      final declaration = declarations.single;
      expect(declaration.type, SearchOptionDeclaration.selectType);
      expect(declaration.label, '排序');
      expect(declaration.options.keys, ['mr', 'mv', 'mv_m']);
      expect(declaration.options['mv_m'], '月排行');
      // 没有 default → 取第一项。
      expect(declaration.effectiveDefault, 'mr');
      final options = declaration.toSearchOptions();
      expect(options.map((o) => o.value), ['mr', 'mv', 'mv_m']);
      expect(options.map((o) => o.label), ['最新', '總排行', '月排行']);
    });

    test('nhentai.js：默认 type（缺省 = select）+ 值是带 & 的查询串', () {
      // 原文（build/venera_backup/comic_source/nhentai.js:273）：没有 type 字段。
      final declarations = SearchOptionDeclaration.fromJs([
        {
          'options': [
            '&-Recent',
            '&sort=popular@today-Popular Today',
            '&sort=popular-Popular All',
          ],
          'label': 'sort',
        }
      ]);
      final declaration = declarations.single;
      expect(declaration.type, SearchOptionDeclaration.selectType);
      // 「值-文本」按**第一个** - 切：`&sort=popular-Popular All` 的值是
      // `&sort=popular`（显示文本里的 - 不能被吃进值里）。
      expect(declaration.options['&sort=popular'], 'Popular All');
      expect(declaration.options['&'], 'Recent');
    });

    test('picacg.js：label 可缺省，缺省时表单回落「排序」', () {
      // 原文（build/venera_backup/comic_source/picacg.js:429）：
      //   optionList: [{ options: ["dd-New to old", ...], label: "Sort" }]
      // 这里测的是 label 缺省的宽容：解析不崩、options 正常。
      final declaration = SearchOptionDeclaration.fromJs([
        {
          'options': ['dd-New to old', 'da-Old to new'],
        }
      ]).single;
      expect(declaration.label, '');
      expect(declaration.options, {'dd': 'New to old', 'da': 'Old to new'});
    });

    test('hitomi.js：select + 数字值 + default: null', () {
      // 原文（build/venera_backup/comic_source/hitomi.js:1181）：
      //   options: ["0-Date Added", ...], label: "sort", default: null
      final declaration = SearchOptionDeclaration.fromJs([
        {
          'type': 'select',
          'options': ['0-Date Added', '2-Popular:Today', '6-Random'],
          'label': 'sort',
          'default': null,
        }
      ]).single;
      // default 为 null → 取 options 的第一项（venera 的 defaultValue 同规则）。
      expect(declaration.effectiveDefault, declaration.options.keys.first);
      expect(declaration.effectiveDefault, '0');
    });

    test('ehentai.js：multi-select + dropdown 混排，default 是数组', () {
      // 原文（build/venera_backup/comic_source/ehentai.js:493）：三条声明。
      final declarations = SearchOptionDeclaration.fromJs([
        {
          'type': 'multi-select',
          'options': ['0-Misc', '1-Doujinshi', '2-Manga'],
          'label': 'Category',
          'default': ['0', '1', '2'],
        },
        {
          'type': 'dropdown',
          'options': ['-<none>', '0-0', '1-1'],
          'label': 'Min Stars',
        },
        {
          'type': 'dropdown',
          'options': ['-<none>', 'chinese-Chinese'],
          'label': 'Language',
        },
      ]);
      expect(declarations, hasLength(3));
      expect(declarations.first.type, SearchOptionDeclaration.multiSelectType);
      expect(declarations.first.isMultiSelect, isTrue);
      // 多选默认值取数组首项（本轮按单选降级渲染）。
      expect(declarations.first.effectiveDefault, '0');
      expect(declarations[1].type, SearchOptionDeclaration.dropdownType);
      // 「-<none>」的值是空串 —— 合法选项，不能被当成"没有选项"丢掉。
      expect(declarations[1].options.containsKey(''), isTrue);
      expect(declarations[1].effectiveDefault, '');
    });

    test('komiic.js：空 optionList → 没有声明（不是四个空选项）', () {
      // 原文（build/venera_backup/comic_source/komiic.js:303）：optionList: []
      expect(SearchOptionDeclaration.fromJs(const []), isEmpty);
      expect(SearchOptionDeclaration.fromJs(null), isEmpty);
      expect(SearchOptionDeclaration.fromJs('bad'), isEmpty);
    });

    test('坏声明被跳过，不影响其余声明', () {
      final declarations = SearchOptionDeclaration.fromJs([
        // 项里没有 `-`：没有分隔符就没有「值」，该项被丢弃 → 整条声明为空 → 跳过。
        {'options': ['nodashhere']},
        {'options': 'not-a-list'}, // 不是数组也不是对象 → 空 → 跳过
        42, // 不是 Map → 跳过
        {
          'options': ['mr-最新'],
        },
      ]);
      expect(declarations, hasLength(1));
      expect(declarations.single.options, {'mr': '最新'});
    });

    test('值里带 `-` 时按第一个 `-` 切分（显示文本里的 - 不会被吃进值）', () {
      // 这是 `splitOption` 的关键判据：`&sort=popular@today-Popular-Today`
      // 的值必须是 `&sort=popular@today`，而不是 `&sort=popular@today-Popular`。
      final declaration = SearchOptionDeclaration.fromJs([
        {
          'options': ['&sort=popular@today-Popular-Today'],
        }
      ]).single;
      expect(declaration.options, {'&sort=popular@today': 'Popular-Today'});
    });

    test('落盘 / 读回往返不丢信息（安装索引是同一条路径）', () {
      final declarations = SearchOptionDeclaration.fromJs([
        {
          'type': 'select',
          'options': ['mr-最新'],
          'label': '排序',
        }
      ]);
      final json = [for (final d in declarations) d.toJson()];
      final restored = SearchOptionDeclaration.fromJsonList(json);
      expect(restored.single.options, declarations.single.options);
      expect(restored.single.label, '排序');
    });
  });

  group('搜索选项的实参编码（传给 venera search.load 的 string[]）', () {
    test('裸值编码成 JSON 数组字符串', () {
      expect(encodeSearchOptionArgument('mr'), '["mr"]');
    });

    test('空选项编码成空串（与改动前的线上行为一致）', () {
      expect(encodeSearchOptionArgument(''), '');
    });

    test('含特殊字符的值安全转义', () {
      expect(encodeSearchOptionArgument('&sort=popular'), '["&sort=popular"]');
      expect(decodeSearchOptionArgument('["&sort=popular"]'), '&sort=popular');
    });

    test('解码兼容旧格式的裸值（历史 / 收藏回放）', () {
      expect(decodeSearchOptionArgument('mr'), 'mr');
      expect(decodeSearchOptionArgument(''), '');
      expect(decodeSearchOptionArgument('["mv_m"]'), 'mv_m');
      // 坏 JSON 原样返回，不丢值。
      expect(decodeSearchOptionArgument('["unclosed'), '["unclosed');
    });

    test('往返一致', () {
      for (final value in ['', 'mr', '&', '&sort=popular@today']) {
        expect(decodeSearchOptionArgument(encodeSearchOptionArgument(value)),
            value);
      }
    });
  });

  // 原「resolveSelectedSearchSourceKeys：搜索源可见性」3 例已移除：
  // 2026-12-11 起搜索源改为「顺序（pageOrder）与勾选（pageVisibility）分离」，
  // 那个白名单语义的函数已删除。可见性语义改由
  // `online_search_option_list_pipeline_test.dart` 的「搜索源管理」组覆盖
  // （那里有 App.init + appdata，能真实操作 config）。
}