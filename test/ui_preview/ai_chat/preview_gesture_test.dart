import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'preview.dart';

void main() {
  testWidgets('侧栏余额靠近关闭按钮，搜索和新对话同排可用', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: AiChatPreviewPage(onAppearance: () {}),
    ));
    await tester.tap(find.byTooltip('打开侧栏'));
    await tester.pumpAndSettle();

    final balance = tester.getCenter(find.text('¥15.80'));
    final close = tester.getCenter(find.byTooltip('关闭侧栏'));
    expect(balance.dx, lessThan(close.dx));
    expect(balance.dy, close.dy);
    final search = find.widgetWithText(TextField, '搜索对话');
    final create = find.byTooltip('新对话');
    expect(tester.getRect(search).right, lessThan(tester.getRect(create).left));
    expect(
        tester.getCenter(search).dy, closeTo(tester.getCenter(create).dy, 1));

    await tester.enterText(search, '阅读');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '阅读设置'), findsOneWidget);
    expect(find.widgetWithText(ListTile, '收藏整理'), findsNothing);
    await tester.tap(create);
    await tester.pumpAndSettle();
    expect(find.byTooltip('关闭侧栏'), findsNothing);
    expect(find.text('新对话'), findsOneWidget);
  });

  testWidgets('底栏正在收起时，点击仍可见的收藏可以切页', (tester) async {
    await tester.binding.setSurfaceSize(const Size(380, 1050));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: AiChatPreviewPage(onAppearance: () {}),
    ));
    const start = Offset(100, 690);
    await tester.dragFrom(start, const Offset(0, -85));
    await tester.pumpAndSettle();

    final tabs = find.byType(NavigationBar);
    final shownY = tester.getTopLeft(tabs).dy;
    await tester.dragFrom(start, const Offset(0, 85));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.getTopLeft(tabs).dy, greaterThan(shownY));
    final favorites = find.descendant(
      of: tabs,
      matching: find.widgetWithText(NavigationDestination, '收藏'),
    );
    expect(favorites.hitTestable(), findsOneWidget);
    await tester.tap(favorites);
    await tester.pumpAndSettle();
    expect(tester.widget<NavigationBar>(tabs).selectedIndex, 2);
    expect(tester.getTopLeft(tabs).dy, shownY);
  });

  testWidgets('短对话上滑唤出底栏，下滑唤出标题并慢慢收起底栏', (tester) async {
    await tester.binding.setSurfaceSize(const Size(380, 1050));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: AiChatPreviewPage(onAppearance: () {}),
    ));
    final title = find.ancestor(
      of: find.text('找相似作品'),
      matching: find.byType(AnimatedOpacity),
    );
    final tabs = find.byType(NavigationBar);
    const start = Offset(100, 690);
    expect(tester.widget<AnimatedOpacity>(title).opacity, 1);
    expect(tabs, findsNothing);
    for (final tooltip in ['在线搜索', '搜索', '设置']) {
      expect(find.byTooltip(tooltip).hitTestable(), findsOneWidget);
    }
    final finger = await tester.startGesture(start);
    await finger.moveBy(const Offset(0, -38));
    await tester.pump();
    expect(tabs, findsOneWidget, reason: '手指没松开，底栏就应先露出一部分');
    final firstY = tester.getTopLeft(tabs).dy;
    await finger.moveBy(const Offset(0, -16));
    await tester.pump();
    final secondY = tester.getTopLeft(tabs).dy;
    expect(secondY, lessThan(firstY));
    await finger.up();
    await tester.pumpAndSettle();
    expect(tabs.hitTestable(), findsOneWidget);
    expect(tester.widget<AnimatedOpacity>(title).opacity, 0);
    final shownY = tester.getTopLeft(tabs).dy;
    expect(shownY, lessThan(secondY));

    await tester.dragFrom(start, const Offset(0, 85));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(tester.widget<AnimatedOpacity>(title).opacity, 1);
    expect(tabs, findsOneWidget);
    expect(tester.getTopLeft(tabs).dy, greaterThan(shownY));
    await tester.pump(const Duration(milliseconds: 601));
    expect(tabs, findsNothing);
  });

  testWidgets('小 Tab 可点击，其他页显示底栏，返回 AI 保留草稿', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: AiChatPreviewPage(onAppearance: () {}),
    ));
    expect(find.byType(NavigationBar), findsNothing);
    expect(tester.getCenter(find.byTooltip('打开侧栏')).dx,
        lessThan(tester.getCenter(find.byTooltip('切换到我')).dx));
    await tester.enterText(find.byType(TextField), '保留的草稿');
    await tester.tap(find.byTooltip('切换到探索'));
    final bottomTabs = find.byType(NavigationBar);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.widget<NavigationBar>(bottomTabs).selectedIndex, 3);
    final enteringY = tester.getTopLeft(bottomTabs).dy;
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(bottomTabs).dy, lessThan(enteringY));
    expect(tester.widget<NavigationBar>(bottomTabs).selectedIndex, 3);
    await tester
        .tap(find.descendant(of: bottomTabs, matching: find.text('AI')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(bottomTabs, findsOneWidget, reason: '切回 AI 时底栏正在向下收起');
    await tester.pumpAndSettle();
    expect(bottomTabs, findsNothing);
    expect(find.text('保留的草稿'), findsOneWidget);
  });

  testWidgets('输入框与两侧按钮区域支持双向横滑，不误触按钮', (tester) async {
    await tester.binding.setSurfaceSize(const Size(380, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: AiChatPreviewPage(onAppearance: () {}),
    ));
    final input = find.byType(TextField);
    final bottomTabs = find.byType(NavigationBar);
    await tester.timedDrag(
        input, const Offset(-85, 1), const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(tester.widget<NavigationBar>(bottomTabs).selectedIndex, 2);
    await tester
        .tap(find.descendant(of: bottomTabs, matching: find.text('AI')));
    await tester.pumpAndSettle();

    await tester.timedDrag(find.byTooltip('发送图片'), const Offset(85, 0),
        const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(tester.widget<NavigationBar>(bottomTabs).selectedIndex, 0);
    expect(find.text('添加示例封面'), findsNothing);
    await tester
        .tap(find.descendant(of: bottomTabs, matching: find.text('AI')));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('提示词标签'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('仅查本地收藏'));
    await tester.pumpAndSettle();
    expect(find.text('#仅查本地收藏 '), findsOneWidget);
    await tester.tap(find.byTooltip('发送图片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加示例封面'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(InputChip, '示例封面'), findsOneWidget);
  });

  testWidgets('消息定位可打开，离开底部时能滚回最新', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 610));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: AiChatPreviewPage(onAppearance: () {}),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('定位消息'));
    await tester.pumpAndSettle();
    final list = find.byType(BottomSheet);
    expect(list, findsOneWidget);
    await tester
        .tap(find.descendant(of: list, matching: find.byType(ListTile)).first);
    await tester.pumpAndSettle();
    final latest = find.byTooltip('滚到最新消息');
    expect(latest, findsOneWidget);
    await tester.tap(latest);
    await tester.pumpAndSettle();
    expect(latest, findsNothing);
  });

  testWidgets('回复下方空白支持鼠标向右跟手开栏', (tester) async {
    await tester.binding.setSurfaceSize(const Size(420, 920));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      home: AiChatPreviewPage(onAppearance: () {}),
    ));

    final footer = tester.getRect(find.byTooltip('标记回复'));
    final composer = tester.getRect(find.byType(TextField));
    expect(composer.top - footer.bottom, greaterThan(48));
    final start = Offset(56, (composer.top + footer.bottom) / 2);
    final drawer = find.byTooltip('关闭侧栏');
    expect(drawer, findsNothing);

    final mouse =
        await tester.startGesture(start, kind: PointerDeviceKind.mouse);
    await mouse.moveBy(const Offset(32, 1));
    await tester.pump();
    expect(drawer, findsOneWidget, reason: '松手前应已看到侧栏');
    await mouse.moveBy(const Offset(105, 0));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(drawer.hitTestable(), findsOneWidget);
  });

  for (final (area, x) in [('侧栏', 210.0), ('遮罩', 370.0)]) {
    testWidgets('$area向左短拖回弹，慢拖约四分之一宽后收起', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 920));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        home: AiChatPreviewPage(onAppearance: () {}),
      ));
      await tester.tap(find.byTooltip('打开侧栏'));
      await tester.pumpAndSettle();

      final drawer = find.byTooltip('关闭侧栏');
      final start = Offset(x, 360);
      const slow = Duration(milliseconds: 500);
      await tester.timedDragFrom(start, const Offset(-36, 0), slow);
      await tester.pumpAndSettle();
      expect(drawer.hitTestable(), findsOneWidget);

      await tester.timedDragFrom(start, const Offset(-85, 0), slow);
      await tester.pumpAndSettle();
      expect(drawer, findsNothing);
    });
  }
}
