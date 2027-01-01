// 「添加作品」独立选择页 smoke：默认已下载、收藏视图（无排序 / 搜索收藏夹 /
// 文件夹内容搜索）、跨来源选择角标与清单抽屉。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pages/editor_pick_items_page.dart';
import 'tokens.dart';
import 'widgets/share_item_tile.dart';

const Set<String> _presetTitles = <String>{
  '猫与旧书店',
  '雨夜慢车',
  '纸上花园',
};

Finder _k(String key) => find.byKey(ValueKey<String>(key));

String _textOf(WidgetTester tester, String key) {
  final Finder f = _k(key);
  expect(f, findsOneWidget);
  final Widget w = tester.widget(f);
  if (w is Text) return w.data ?? w.textSpan!.toPlainText();
  fail('$key 不是 Text');
}

Future<void> _pumpPicker(WidgetTester tester) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildSharePlazaTheme(Brightness.light),
      home: const EditorPickItemsPage(existingTitles: _presetTitles),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  final Finder f = _k(key);
  expect(f, findsOneWidget, reason: '应存在 $key');
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Future<void> _tapInList(
  WidgetTester tester,
  String key, {
  required Finder scrollable,
}) async {
  final Finder f = _k(key);
  if (f.evaluate().isEmpty) {
    await tester.scrollUntilVisible(f, 240, scrollable: scrollable);
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Future<void> _enterSearch(
  WidgetTester tester,
  String key,
  String text,
) async {
  final Finder field = find.descendant(
    of: _k(key),
    matching: find.byType(TextField),
  );
  expect(field, findsOneWidget);
  await tester.enterText(field, text);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('收藏视图：工具栏无排序、收藏夹 tabs/grid、搜索收藏夹、进文件夹与搜索作品', (
    WidgetTester tester,
  ) async {
    await _pumpPicker(tester);
    // 默认在已下载；打开悬浮组件 → 收藏。
    expect(_k('editor-pick-downloaded-list'), findsOneWidget);
    await _tap(tester, 'editor-pick-selector-fab');
    expect(_k('editor-pick-selector-downloaded'), findsOneWidget);
    expect(_k('editor-pick-selector-favorites'), findsOneWidget);
    expect(_k('editor-pick-selector-list'), findsOneWidget);
    await _tap(tester, 'editor-pick-selector-favorites');

    // 只保留工具栏（搜索 / 档位，无排序、无新建 / 更新信息）+ tabs + 收藏夹网格。
    expect(_k('editor-pick-fav-toolbar'), findsOneWidget);
    expect(find.text('搜索'), findsOneWidget);
    expect(find.text('档位'), findsOneWidget);
    expect(find.text('新建'), findsNothing);
    expect(find.text('更新信息'), findsNothing);
    expect(_k('editor-pick-fav-new'), findsNothing);
    expect(_k('editor-pick-fav-refresh'), findsNothing);
    expect(find.text('排序'), findsNothing);
    expect(_k('editor-pick-fav-tab-default'), findsOneWidget);
    expect(_k('editor-pick-fav-tab-author'), findsOneWidget);
    expect(_k('editor-pick-fav-tab-collection'), findsOneWidget);
    expect(_k('editor-pick-folder-default-短篇'), findsOneWidget);
    expect(_k('editor-pick-folder-default-画集'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('editor-pick-folder-default-画集'),
        matching: find.text('2'),
      ),
      findsOneWidget,
    );

    // 搜索收藏夹：展开输入框，按名称过滤当前 tab 的收藏夹。
    await _tap(tester, 'editor-pick-fav-search-toggle');
    expect(_k('editor-pick-fav-search-field'), findsOneWidget);
    await _enterSearch(tester, 'editor-pick-fav-search-field', '画集');
    expect(_k('editor-pick-folder-default-画集'), findsOneWidget);
    expect(_k('editor-pick-folder-default-短篇'), findsNothing);
    // 搜到的收藏夹结果可进入，里面的作品随后可加入。
    await _tap(tester, 'editor-pick-folder-default-画集');
    expect(_textOf(tester, 'editor-pick-folder-title'), '画集');
    await _tap(tester, 'editor-pick-folder-back');
    expect(_k('editor-pick-fav-search-field'), findsOneWidget);
    await _enterSearch(tester, 'editor-pick-fav-search-field', '不存在的夹');
    expect(find.text('没有找到相关收藏夹。'), findsOneWidget);
    await _enterSearch(tester, 'editor-pick-fav-search-field', '');
    await _tap(tester, 'editor-pick-fav-search-toggle');
    expect(_k('editor-pick-fav-search-field'), findsNothing);

    // tabs 切换：作者 / 合集收藏。
    await _tap(tester, 'editor-pick-fav-tab-author');
    expect(_k('editor-pick-folder-author-林见鹿'), findsOneWidget);
    expect(_k('editor-pick-folder-default-短篇'), findsNothing);
    await _tap(tester, 'editor-pick-fav-tab-collection');
    expect(_k('editor-pick-folder-collection-周末书单'), findsOneWidget);
    expect(_k('editor-pick-folder-collection-夜色与月光'), findsOneWidget);
    await _tap(tester, 'editor-pick-fav-tab-default');

    // 进入画集文件夹：纸上花园已加入不可选；窗台上的盆栽可选。
    await _tap(tester, 'editor-pick-folder-default-画集');
    expect(_textOf(tester, 'editor-pick-folder-title'), '画集');
    expect(_k('editor-pick-folder-item-纸上花园'), findsOneWidget);
    expect(_k('editor-pick-folder-item-窗台上的盆栽'), findsOneWidget);
    expect(
      find.descendant(
        of: _k('editor-pick-folder-item-纸上花园'),
        matching: find.text('已加入'),
      ),
      findsOneWidget,
    );
    await _tap(tester, 'editor-pick-folder-item-窗台上的盆栽');
    expect(_textOf(tester, 'editor-pick-selection'), '已选 1 部');

    // 文件夹内搜索（同样无排序）。
    await _tap(tester, 'editor-pick-folder-search-toggle');
    expect(_k('editor-pick-folder-search-field'), findsOneWidget);
    await _enterSearch(tester, 'editor-pick-folder-search-field', '窗台');
    expect(_k('editor-pick-folder-item-窗台上的盆栽'), findsOneWidget);
    expect(_k('editor-pick-folder-item-纸上花园'), findsNothing);
    // 搜索结果本身可直接添加 / 取消：仍带选择圈，计数同步。
    await _tap(tester, 'editor-pick-folder-item-窗台上的盆栽');
    expect(_textOf(tester, 'editor-pick-selection'), '点选想加入的作品');
    await _tap(tester, 'editor-pick-folder-item-窗台上的盆栽');
    expect(_textOf(tester, 'editor-pick-selection'), '已选 1 部');
    await _enterSearch(tester, 'editor-pick-folder-search-field', '不存在的作品');
    expect(find.text('没有找到匹配的作品。'), findsOneWidget);
    await _enterSearch(tester, 'editor-pick-folder-search-field', '');
    await _tap(tester, 'editor-pick-folder-back');
    expect(_k('editor-pick-folder-default-画集'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('跨来源选择：已下载 / 收藏各自角标、收起显示总数、清单抽屉只显示已选项', (
    WidgetTester tester,
  ) async {
    await _pumpPicker(tester);
    // 一个都没选：0 角标不显示（FAB 与收起态都不显示）。
    expect(_k('editor-pick-count-fab'), findsNothing);
    await _tap(tester, 'editor-pick-selector-fab');
    expect(_k('editor-pick-count-downloaded'), findsNothing);
    expect(_k('editor-pick-count-favorites'), findsNothing);
    expect(_k('editor-pick-count-list'), findsNothing);
    await _tap(tester, 'editor-pick-selector-fab');
    final Finder downloadedScrollable = find
        .descendant(
          of: _k('editor-pick-downloaded-list'),
          matching: find.byType(Scrollable),
        )
        .first;
    await _tapInList(
      tester,
      'editor-pick-downloaded-item-晚班车第七节车厢',
      scrollable: downloadedScrollable,
    );
    expect(_textOf(tester, 'editor-pick-selection'), '已选 1 部');
    expect(
      find.descendant(
        of: _k('editor-pick-count-fab'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );

    await _tap(tester, 'editor-pick-selector-fab');
    expect(
      find.descendant(
        of: _k('editor-pick-count-downloaded'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    expect(
      _k('editor-pick-count-favorites'),
      findsNothing,
    );
    await _tap(tester, 'editor-pick-selector-favorites');
    await _tap(tester, 'editor-pick-folder-default-短篇');
    final Finder folderScrollable = find
        .descendant(
          of: _k('editor-pick-folder-list'),
          matching: find.byType(Scrollable),
        )
        .first;
    await _tapInList(
      tester,
      'editor-pick-folder-item-夏日汽水',
      scrollable: folderScrollable,
    );
    await _tapInList(
      tester,
      'editor-pick-folder-item-月亮背面',
      scrollable: folderScrollable,
    );
    expect(_textOf(tester, 'editor-pick-selection'), '已选 3 部');
    expect(
      find.descendant(
        of: _k('editor-pick-count-fab'),
        matching: find.text('3'),
      ),
      findsOneWidget,
    );

    // 展开：已下载 1 / 收藏 2 / 清单 3。
    await _tap(tester, 'editor-pick-selector-fab');
    expect(
      find.descendant(
        of: _k('editor-pick-count-downloaded'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _k('editor-pick-count-favorites'),
        matching: find.text('2'),
      ),
      findsOneWidget,
    );
    expect(_k('editor-pick-count-list'), findsNothing);

    // 清单抽屉只显示选中的 3 条；移除夏日汽水后列表 / 角标同步。
    await _tap(tester, 'editor-pick-selector-list');
    final Finder sheet = _k('editor-pick-selected-sheet');
    expect(sheet, findsOneWidget);
    expect(_textOf(tester, 'editor-pick-selected-count'), '已选 3 部');
    for (final String title in <String>['晚班车第七节车厢', '夏日汽水', '月亮背面']) {
      expect(
        find.descendant(of: sheet, matching: find.text(title)),
        findsOneWidget,
      );
    }
    for (final String title in <String>['猫与旧书店', '纸上花园', '雨夜慢车']) {
      expect(
        find.descendant(of: sheet, matching: find.text(title)),
        findsNothing,
      );
    }
    await _tap(tester, 'editor-pick-selected-remove-夏日汽水');
    expect(_textOf(tester, 'editor-pick-selected-count'), '已选 2 部');
    expect(
      find.descendant(of: sheet, matching: find.text('夏日汽水')),
      findsNothing,
    );
    await _tap(tester, 'editor-pick-selected-done');
    expect(_k('editor-pick-selected-sheet'), findsNothing);
    expect(_textOf(tester, 'editor-pick-selection'), '已选 2 部');

    await _tap(tester, 'editor-pick-selector-fab');
    expect(
      find.descendant(
        of: _k('editor-pick-count-downloaded'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _k('editor-pick-count-favorites'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    expect(_k('editor-pick-count-list'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('已下载页搜索：过滤后结果仍可直接点选 / 取消，清空或收起后恢复', (
    WidgetTester tester,
  ) async {
    await _pumpPicker(tester);
    expect(_k('editor-pick-downloaded-search-field'), findsNothing);
    await _tap(tester, 'editor-pick-downloaded-search-toggle');
    expect(_k('editor-pick-downloaded-search-field'), findsOneWidget);
    await _enterSearch(tester, 'editor-pick-downloaded-search-field', '晚班');
    expect(_k('editor-pick-downloaded-item-晚班车第七节车厢'), findsOneWidget);
    expect(_k('editor-pick-downloaded-item-猫与旧书店'), findsNothing);
    expect(_k('editor-pick-downloaded-item-雨夜慢车'), findsNothing);

    // 搜索结果仍是可选条目：点选 → 角标 / 已选同步。
    await _tap(tester, 'editor-pick-downloaded-item-晚班车第七节车厢');
    expect(_textOf(tester, 'editor-pick-selection'), '已选 1 部');
    // 选中样式走整卡高亮（ShareItemTile.selected），条目内不再叠勾选圆圈。
    final Finder selectedTile = find.descendant(
      of: _k('editor-pick-downloaded-item-晚班车第七节车厢'),
      matching: find.byType(ShareItemTile),
    );
    expect(tester.widget<ShareItemTile>(selectedTile).selected, isTrue);
    expect(
      tester.widget<ShareItemTile>(selectedTile).selectionSelected,
      isTrue,
    );
    expect(
      find.descendant(
        of: _k('editor-pick-downloaded-item-晚班车第七节车厢'),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: _k('editor-pick-count-fab'),
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    // 再点取消。
    await _tap(tester, 'editor-pick-downloaded-item-晚班车第七节车厢');
    expect(_textOf(tester, 'editor-pick-selection'), '点选想加入的作品');
    expect(tester.widget<ShareItemTile>(selectedTile).selected, isFalse);
    // 无结果状态。
    await _enterSearch(tester, 'editor-pick-downloaded-search-field', '不存在的作品');
    expect(find.text('没有找到匹配的作品。'), findsOneWidget);
    await _enterSearch(tester, 'editor-pick-downloaded-search-field', '');
    // 收起搜索清空过滤，完整已下载列表回来。
    await _tap(tester, 'editor-pick-downloaded-search-toggle');
    expect(_k('editor-pick-downloaded-search-field'), findsNothing);
    expect(_k('editor-pick-downloaded-item-猫与旧书店'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('悬浮来源组件：常态 0.5 / 展开与按住 1.0（120ms）；点外收起；展开收起有动效', (
    WidgetTester tester,
  ) async {
    await _pumpPicker(tester);
    AnimatedOpacity opacityWidget() => tester.widget<AnimatedOpacity>(
          _k('editor-pick-selector-opacity'),
        );
    expect(_k('editor-pick-selector-opacity'), findsOneWidget);
    expect(opacityWidget().opacity, 0.5);
    expect(
      opacityWidget().duration,
      const Duration(milliseconds: 120),
    );

    // 展开：目标透明度 1.0；存在 AnimatedSize + AnimatedSwitcher（180ms）动效。
    await tester.tap(_k('editor-pick-selector-fab'));
    await tester.pump();
    expect(opacityWidget().opacity, 1.0);
    final Finder selector = _k('editor-pick-selector-opacity');
    final Finder switcher = find.descendant(
      of: selector,
      matching: find.byType(AnimatedSwitcher),
    );
    expect(switcher, findsOneWidget);
    expect(
      tester.widget<AnimatedSwitcher>(switcher).duration,
      const Duration(milliseconds: 180),
    );
    final Finder sizeAnim = find.descendant(
      of: selector,
      matching: find.byType(AnimatedSize),
    );
    expect(sizeAnim, findsOneWidget);
    expect(
      tester.widget<AnimatedSize>(sizeAnim).duration,
      const Duration(milliseconds: 180),
    );
    expect(_k('editor-pick-selector-options'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(opacityWidget().opacity, 1.0);

    // 点击外部：自动收起（选项经动画消失），透明度回落到常态 0.5。
    await tester.tap(_k('editor-pick-title'));
    await tester.pumpAndSettle();
    expect(_k('editor-pick-selector-options'), findsNothing);
    expect(opacityWidget().opacity, 0.5);

    // 按住 FAB：临时到 1.0；取消按压后回到常态 0.5（不触发展开）。
    final TestGesture press = await tester.startGesture(
      tester.getCenter(_k('editor-pick-selector-fab')),
    );
    await tester.pump();
    expect(opacityWidget().opacity, 1.0);
    await press.cancel();
    await tester.pumpAndSettle();
    expect(_k('editor-pick-selector-options'), findsNothing);
    expect(opacityWidget().opacity, 0.5);
    expect(tester.takeException(), isNull);
  });

  testWidgets('收藏夹内容保留排序：默认 / 标题 / 作者可切换，排序后仍可多选', (
    WidgetTester tester,
  ) async {
    await _pumpPicker(tester);
    await _tap(tester, 'editor-pick-selector-fab');
    await _tap(tester, 'editor-pick-selector-favorites');
    // 收藏夹首页工具栏仍只留搜索 / 档位，不显示排序。
    expect(find.text('排序'), findsNothing);
    await _tap(tester, 'editor-pick-folder-default-短篇');
    expect(_k('editor-pick-folder-sort-toggle'), findsOneWidget);
    expect(find.text('排序'), findsOneWidget);

    // 默认顺序：猫与旧书店在夏日汽水前。
    final Finder cat = _k('editor-pick-folder-item-猫与旧书店');
    final Finder summer = _k('editor-pick-folder-item-夏日汽水');
    expect(cat, findsOneWidget);
    expect(summer, findsOneWidget);
    expect(tester.getTopLeft(cat).dy, lessThan(tester.getTopLeft(summer).dy));

    // 排序 sheet：默认顺序 / 标题 / 作者 / 来源。
    await _tap(tester, 'editor-pick-folder-sort-toggle');
    expect(_k('editor-pick-folder-sort-sheet'), findsOneWidget);
    expect(_k('editor-pick-folder-sort-default'), findsOneWidget);
    expect(_k('editor-pick-folder-sort-title'), findsOneWidget);
    expect(_k('editor-pick-folder-sort-author'), findsOneWidget);
    expect(_k('editor-pick-folder-sort-source'), findsOneWidget);
    await _tap(tester, 'editor-pick-folder-sort-title');
    expect(_k('editor-pick-folder-sort-sheet'), findsNothing);

    // 按标题后：午后的面包店排到前面（不再是默认顺序）。
    final Finder lunch = _k('editor-pick-folder-item-午后的面包店');
    expect(lunch, findsOneWidget);
    expect(tester.getTopLeft(lunch).dy, lessThan(tester.getTopLeft(summer).dy));
    // 排序后的结果照常可点选。
    await _tap(tester, 'editor-pick-folder-item-午后的面包店');
    expect(_textOf(tester, 'editor-pick-selection'), '已选 1 部');

    // 可切到作者排序。
    await _tap(tester, 'editor-pick-folder-sort-toggle');
    await _tap(tester, 'editor-pick-folder-sort-author');
    expect(_k('editor-pick-folder-sort-sheet'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
