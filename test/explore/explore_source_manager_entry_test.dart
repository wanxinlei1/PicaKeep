// 「排序来源」入口的真实组件测试。
//
// ## 这个入口为什么需要单独的测试文件
//
// 它**不是**一个来源，却必须在视觉上排在所有来源页签之后、并且跟着页签一起
// 横向滚动（用户要的是 venera 分类页「+ 添加」那种位置）。`TabBar` 有一条硬
// 断言 `tabs.length == controller.length`，所以想让入口混进那排滚动内容里，
// 就只能让它占一个 `TabController` 下标 —— 于是：
//
// * 内容区（`PageView`）必须多一页占位；
// * 点它时要先把 controller 弹回真实选中项，否则用户返回后会停在空白页上。
//
// 这两条都是"看不见但会出丑"的行为，所以单独钉住：
//
// 1. 入口**排在最后一个页签之后**、处在同一条滚动内容里（不是钉在屏幕右沿）；
// 2. 点它**只回调一次**，且不改变当前选中的来源、不改变内容页；
// 3. 回调之后 controller 的 `index` 必须落在**真实来源**的下标上（不能停在
//    占位页），否则返回时 `PageView` 会停在空白上；
// 4. `onManageSources == null` 时整个入口不出现，且 `TabController.length`
//    退回「来源数」—— 与加这个入口之前完全一致。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/explore/explore_source_pager.dart';

const List<String> _labels = ['A', 'B', 'C'];

/// 最小宿主：把分页器放进一个 `Scaffold`，只暴露本文件关心的几个回调。
class _Host extends StatelessWidget {
  const _Host({
    required this.onSelected,
    this.onManageSources,
    this.selected = 'a',
  });

  final ValueChanged<String> onSelected;
  final VoidCallback? onManageSources;
  final String selected;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        body: ExploreSourcePager(
          sources: [
            for (final label in _labels)
              ExploreSourceTabData(
                sourceKey: label.toLowerCase(),
                label: label,
              ),
          ],
          selectedKey: selected,
          onSelected: onSelected,
          onManageSources: onManageSources,
          itemBuilder: (_, sourceKey) => Center(child: Text('$sourceKey 行')),
        ),
      ),
    );
  }
}

TabController _controllerOf(WidgetTester tester) =>
    tester.widget<TabBar>(find.byType(TabBar)).controller!;

/// 「排序来源」入口在 `TabBar` 里是最后一个 tab（内容是 `Icons.sort`）。
Finder _managerTab() => find.descendant(
      of: find.byType(TabBar),
      matching: find.byIcon(Icons.sort),
    );

Future<void> _pump(
  WidgetTester tester, {
  ValueChanged<String>? onSelected,
  VoidCallback? onManageSources,
}) async {
  tester.view.physicalSize = const Size(800, 600);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_Host(
    onSelected: onSelected ?? (_) {},
    onManageSources: onManageSources,
  ));
  await tester.pumpAndSettle();
}

void main() {
  group('「排序来源」入口：排在最后、跟着滚动', () {
    testWidgets('出现在 TabBar 里且是最后一个页签', (tester) async {
      await _pump(tester, onManageSources: () {});

      expect(_managerTab(), findsOneWidget);
      final tabs = tester.widget<TabBar>(find.byType(TabBar)).tabs;
      expect(tabs, hasLength(_labels.length + 1),
          reason: '入口占了 TabBar 的一个页签位');
      // 前面的都是来源文字页签，最后一个才是入口（渲染成排序图标）。
      for (var i = 0; i < _labels.length; i++) {
        expect((tabs[i] as Tab).text, _labels[i]);
      }
      expect(tabs.last, isA<Tab>());
      expect((tabs.last as Tab).text, isNull, reason: '入口不用文字，用图标');
    });

    testWidgets('位置在最后一个来源页签之后（不是钉在屏幕右沿）', (tester) async {
      await _pump(tester, onManageSources: () {});

      final lastSourceTab = tester.getRect(find.widgetWithText(Tab, 'C'));
      final entry = tester.getRect(_managerTab());
      expect(entry.left, greaterThanOrEqualTo(lastSourceTab.right - 0.5),
          reason: '入口必须排在最后一个来源页签之后');
    });

    testWidgets('没有回调时整个入口不出现，且 length 退回来源数', (tester) async {
      await _pump(tester);

      expect(_managerTab(), findsNothing);
      expect(_controllerOf(tester).length, _labels.length,
          reason: '不显示入口时不能多占一个下标');
      final tabs = tester.widget<TabBar>(find.byType(TabBar)).tabs;
      expect(tabs, hasLength(_labels.length));
    });
  });

  group('点击入口：只回调一次，且不能把页面停在占位页', () {
    testWidgets('点一次回调一次，且不改写选中来源', (tester) async {
      var manageTaps = 0;
      final selections = <String>[];
      await _pump(
        tester,
        onSelected: selections.add,
        onManageSources: () => manageTaps++,
      );

      await tester.tap(_managerTab());
      await tester.pumpAndSettle();

      expect(manageTaps, 1, reason: '点一次只回调一次');
      expect(selections, isEmpty, reason: '入口不是来源，不得触发来源选择');
      expect(tester.takeException(), isNull);
    });

    testWidgets('回调后 controller 仍停在真实来源下标上（不留空白页）', (tester) async {
      await _pump(tester, onManageSources: () {});

      await tester.tap(_managerTab());
      await tester.pumpAndSettle();

      final controller = _controllerOf(tester);
      expect(controller.index, lessThan(_labels.length),
          reason: 'index 必须落在真实来源上，否则 PageView 停在占位页');
      expect(controller.index, 0, reason: '当前选中是首个来源，应弹回 0');
    });

    testWidgets('从中间来源点入口，返回后仍停在那一个来源', (tester) async {
      // 选中 b（下标 1），点入口后应该弹回 1 而不是 0 或末尾。
      tester.view.physicalSize = const Size(800, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_Host(
        onSelected: (_) {},
        onManageSources: () {},
        selected: 'b',
      ));
      await tester.pumpAndSettle();

      await tester.tap(_managerTab());
      await tester.pumpAndSettle();

      expect(_controllerOf(tester).index, 1,
          reason: '弹回的是"当前选中的来源"，不是首个');
    });
  });

  group('内容区页数与来源数一致（占位页不影响内容）', () {
    testWidgets('来源内容页仍在，占位页不显示来源文案', (tester) async {
      await _pump(tester, onManageSources: () {});

      expect(find.text('a 行'), findsOneWidget);
      // 占位页只在横滑掠过/动画途中出现，首帧不该把占位文案露出来。
      expect(find.byType(SourceManagerPlaceholder), findsNothing);
    });
  });
}
