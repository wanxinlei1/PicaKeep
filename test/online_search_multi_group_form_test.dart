// 91 号计划：在线搜索页的 JS 源多组选项表单（SearchOptionsForm）真实行为。
//
// ## 为什么直接构造 `SearchOptionsForm`
//
// 本仓把 venera 的 `search.optionList` 解析成 `SearchPageData.optionGroups`
// （多组），再由本表单逐组渲染。这条链路**最后一个用户可见环节**就是表单：
// 如果这里仍然只画第一组、或把标题臆造成「排序」，用户看到的就是「源声明了
// 4 组选项，搜索页却只有一组」—— 这正是本轮要修的 bug。
//
// 解析链路（声明 → optionGroups）已由 `option_chip_and_source_naming_test.dart`
// 与 `online_search_option_list_pipeline_test.dart` 覆盖；这里用**手造的多组
// `SearchPageData`** 只验证表单本身：
//
//   1. 多组是否都画出来（一个标题都不能少）；
//   2. 组标题是否取源自己声明的 label（不臆造成「排序」）；
//   3. 三种 `type`（select / multi-select / dropdown）各自的真实控件形态；
//   4. 空 label 是否回落成「选项」而不是「排序」。
//
// ## 为什么按 `('js-option', 组下标, 组内 key)` 这个 ValueKey 定位 chip
//
// 表单给每颗 chip 的 key 是 `ValueKey(('js-option', index, entry.key))`。用组
// 下标做前缀可以精确数出「某一个组」有几颗 chip，从而证明组与组之间没有串位
// （第 0 组的 chip 不会混进第 3 组）。直接数 `find.byType(OptionChip)` 在多组
// 布局里分不清归属。
//
// 表单本身不依赖 `appdata` / 真实 settings（不读全局默认值），所以这里不需要
// `App.init`，只铺一个 `MaterialApp` 提供 Theme 与 Directionality 即可。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_search/search_options_form.dart';

void main() {
  /// 只带多组选项的搜索页数据。
  ///
  /// `supportsEhFilters` / `supportsLanguage` 保持默认 false —— 否则表单会额外
  /// 画出内置源的「排序 / 语言 / 分类」块，干扰「组标题到底来自源声明还是内置
  /// 文案」的判断。
  ///
  /// [searchOptions] 默认留空；但**真实注册路径里它和 `optionGroups` 是同时
  /// 非空的**（JS 源注册时还会派生一份单值视图给老入口），所以个别用例会显式
  /// 传入。那种情况下表单必须靠 `jsGroups.isEmpty` 与扁平块互斥，不能把派生
  /// 单值再画一遍——否则同一页会多出一个「排序」标题、和源声明的组标题混在
  /// 一起。
  SearchPageData dataWith(
    List<SearchOptionGroup> groups, {
    List<SearchOption> searchOptions = const <SearchOption>[],
    String defaultOption = '',
  }) =>
      SearchPageData(
        loadPage: (_, __, ___) async => const Res(<BaseComic>[]),
        optionGroups: groups,
        searchOptions: searchOptions,
        defaultOption: defaultOption,
      );

  SearchQuery emptyQuery() =>
      SearchQuery(sourceKey: 'custom_js_demo', inputKeyword: 'x');

  SearchOptionGroup selectGroup(String label, Map<String, String> options) =>
      SearchOptionGroup(
        label: label,
        type: SearchOptionGroup.selectType,
        options: options,
      );

  SearchOptionGroup multiGroup(
    String label,
    Map<String, String> options, {
    Object? defaultValue,
  }) =>
      SearchOptionGroup(
        label: label,
        type: SearchOptionGroup.multiSelectType,
        options: options,
        defaultValue: defaultValue,
      );

  SearchOptionGroup dropdownGroup(String label, Map<String, String> options) =>
      SearchOptionGroup(
        label: label,
        type: SearchOptionGroup.dropdownType,
        options: options,
      );

  /// 铺表单并返回「每次 onChanged 收到的草稿」列表，便于断言回调值。
  Future<List<SearchQuery>> pumpForm(
    WidgetTester tester,
    SearchPageData data,
  ) async {
    final changes = <SearchQuery>[];
    await tester.pumpWidget(_FormHost(
      data: data,
      initialQuery: emptyQuery(),
      onChanged: changes.add,
    ));
    return changes;
  }

  group('多组都画出来（本轮核心 bug：以前只画第一组）', () {
    testWidgets('4 组标题一个不少，且 chip 各归各组', (tester) async {
      await pumpForm(
        tester,
        dataWith([
          multiGroup('分类', {'0': 'Misc', '1': 'Doujinshi', '2': 'Manga'}),
          dropdownGroup('最少星星', {'': '<none>', '5': '5'}),
          dropdownGroup('语言', {'': '<none>', 'chinese': 'Chinese'}),
          selectGroup('排序', {'mr': '最新', 'mv': '總排行'}),
        ], searchOptions: const [
          // 真实注册路径同时带着派生单值视图；它不能被再画成一组扁平「排序」。
          SearchOption(label: 'Misc', value: '0'),
          SearchOption(label: 'Doujinshi', value: '1'),
          SearchOption(label: 'Manga', value: '2'),
        ], defaultOption: '0'),
      );

      const titles = ['分类', '最少星星', '语言', '排序'];
      for (final title in titles) {
        expect(find.text(title), findsOneWidget, reason: '组标题「$title」必须渲染出来');
      }
      // 标题按源里声明的顺序自上而下排列，没有被合并或重排。
      final dys = [
        for (final title in titles) tester.getTopLeft(find.text(title)).dy,
      ];
      for (var i = 1; i < dys.length; i++) {
        expect(dys[i], greaterThan(dys[i - 1]), reason: '第 $i 组应在上一组下方');
      }

      // 组内控件的归属：select / multi-select 各画一排 chip，dropdown 不画 chip。
      expect(_chipCountOfGroup(tester, 0), 3, reason: '分类组 3 个选项 = 3 颗 chip');
      expect(_chipCountOfGroup(tester, 1), 0, reason: '最少星星是 dropdown，不画 chip');
      expect(_chipCountOfGroup(tester, 2), 0, reason: '语言是 dropdown，不画 chip');
      expect(_chipCountOfGroup(tester, 3), 2, reason: '排序组 2 个选项 = 2 颗 chip');
      expect(find.byType(DropdownButton<String>), findsNWidgets(2),
          reason: '两个 dropdown 组各一个下拉框');
    });
  });

  group('组标题用源自己声明的 label', () {
    testWidgets('label 为 Category 时显示 Category，绝不出现「排序」', (tester) async {
      await pumpForm(
        tester,
        dataWith([
          // ehentai.js 的第一组原文：label 是 "Category"，不是「排序」。
          selectGroup('Category', {'0': 'Misc', '1': 'Doujinshi'}),
        ], searchOptions: const [
          // 同时带上派生单值视图：扁平块必须因 `optionGroups` 非空而不渲染，
          // 否则页面会多出一个「排序」，恰好就是本轮要修的那个错标题。
          SearchOption(label: 'Misc', value: '0'),
          SearchOption(label: 'Doujinshi', value: '1'),
        ], defaultOption: '0'),
      );

      expect(find.text('Category'), findsOneWidget);
      expect(find.text('排序'), findsNothing,
          reason: '源写的是 Category；把它显示成「排序」会让用户误以为这是排序开关');
      expect(find.text('选项'), findsNothing, reason: '有 label 时不该走空 label 回落');
    });
  });

  group('三种 type 的真实形态', () {
    testWidgets('select → 组内 OptionChip 数量 = options 数量，点选回传裸值', (tester) async {
      final changes = await pumpForm(
        tester,
        dataWith([
          selectGroup('排序', {'mr': '最新', 'mv': '總排行'}),
        ]),
      );

      expect(find.byType(OptionChip), findsNWidgets(2));
      expect(find.byType(DropdownButton<String>), findsNothing);
      expect(find.text('最新'), findsOneWidget);
      expect(find.text('總排行'), findsOneWidget);

      // 没有选择记录时高亮源声明的默认值（没有 default → options 第一项）。
      expect(
        tester
            .widget<OptionChip>(find.byKey(const ValueKey(('js-option', 0, 'mr'))))
            .selected,
        isTrue,
      );

      await tester.tap(find.byKey(const ValueKey(('js-option', 0, 'mv'))));
      await tester.pump();

      expect(changes, hasLength(1));
      expect(changes.single.jsOptions[0], const JsOptionValue.single('mv'),
          reason: 'select 组回传的是裸字符串值');
      // 草稿更新后重建，高亮跟着走。
      expect(
        tester
            .widget<OptionChip>(find.byKey(const ValueKey(('js-option', 0, 'mv'))))
            .selected,
        isTrue,
      );
      expect(
        tester
            .widget<OptionChip>(find.byKey(const ValueKey(('js-option', 0, 'mr'))))
            .selected,
        isFalse,
      );
    });

    testWidgets('multi-select → 点一次加入集合、再点一次移除', (tester) async {
      final changes = await pumpForm(
        tester,
        dataWith([
          multiGroup('分类', {'0': 'Misc', '1': 'Doujinshi', '2': 'Manga'}),
        ]),
      );

      expect(find.byType(OptionChip), findsNWidgets(3));
      const chip = ValueKey(('js-option', 0, '1'));

      await tester.tap(find.byKey(chip));
      await tester.pump();

      expect(changes, hasLength(1));
      expect(changes.last.jsOptions[0], const JsOptionValue.multi(['1']),
          reason: '多选回传的组值是「包含刚点 key 的集合」');
      expect(tester.widget<OptionChip>(find.byKey(chip)).selected, isTrue);

      await tester.tap(find.byKey(chip));
      await tester.pump();

      expect(changes, hasLength(2));
      expect(
        changes.last.jsOptions[0],
        const JsOptionValue.multi(<String>[]),
        reason: '再点一次应从集合里移除该 key（多选允许一个都不选）',
      );
      expect(tester.widget<OptionChip>(find.byKey(chip)).selected, isFalse);
    });

    testWidgets('dropdown → 不出现 OptionChip，出现可展开的 DropdownButton', (tester) async {
      await pumpForm(
        tester,
        dataWith([
          dropdownGroup('最少星星', {'': '<none>', '5': '5'}),
        ]),
      );

      expect(find.byType(OptionChip), findsNothing,
          reason: 'dropdown 组按 venera 用下拉，不是一排 chip');
      final dropdown = find.byType(DropdownButton<String>);
      expect(dropdown, findsOneWidget);
      // 没有选择记录时高亮源声明的默认值（这里是第一个空值项 `<none>`）。
      expect(tester.widget<DropdownButton<String>>(dropdown).value, '');
    });
  });

  group('空 label 的回落', () {
    testWidgets('空 label 回落成「选项」，而不是「排序」', (tester) async {
      await pumpForm(
        tester,
        dataWith([
          // manga_dex.js 的三组都没有 label；回落文案不能凭空说成「排序」。
          selectGroup('', {'mr': '最新'}),
        ]),
      );

      expect(find.text('选项'), findsOneWidget);
      expect(find.text('排序'), findsNothing,
          reason: '源没写 label 时应回落「选项」；回「排序」是臆造');
    });
  });
}

/// 只铺 `SearchOptionsForm` 的宿主：onChanged 后重建，模拟真实页面
/// 「编辑草稿 → 重绘」的循环。
///
/// 表单本身是 Stateless（所有值来自 `query`），所以父级必须持有草稿并重建，
/// 否则「点一次 → 高亮变化 → 再点一次」这条多选路径测不出来。
class _FormHost extends StatefulWidget {
  const _FormHost({
    required this.data,
    required this.initialQuery,
    required this.onChanged,
  });

  final SearchPageData data;
  final SearchQuery initialQuery;
  final ValueChanged<SearchQuery> onChanged;

  @override
  State<_FormHost> createState() => _FormHostState();
}

class _FormHostState extends State<_FormHost> {
  late SearchQuery _query;

  @override
  void initState() {
    super.initState();
    _query = widget.initialQuery;
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: SearchOptionsForm(
              data: widget.data,
              query: _query,
              onChanged: (next) {
                widget.onChanged(next);
                setState(() => _query = next);
              },
            ),
          ),
        ),
      );
}

/// 数「某个下标组」里的 [OptionChip] 数量。
///
/// 依据是表单给 chip 的 key：`ValueKey(('js-option', 组下标, 组内 key))`，
/// 前缀 `'js-option'` 把表单的多组 chip 与内置源（`search-option` /
/// `search-language` / `eh-*`）区分开。
int _chipCountOfGroup(WidgetTester tester, int groupIndex) {
  return tester.widgetList<OptionChip>(find.byType(OptionChip)).where((chip) {
    final key = chip.key;
    if (key is! ValueKey) return false;
    final value = key.value;
    return value is (String, int, String) &&
        value.$1 == 'js-option' &&
        value.$2 == groupIndex;
  }).length;
}
