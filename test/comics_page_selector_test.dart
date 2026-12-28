/// 032 · P1：`ComicsPageSelector` 的渲染与回调契约。
///
/// 这些断言直接对应重构前 `online_search_result_page.dart` 的
/// `_buildPageControls` / `_jumpPage`，任何一条变化都会让搜索结果页回归：
/// 1. EH 口径（`supportsRandomAccess == false`）：只显示 `第 N 页`，不给跳页；
/// 2. `maxPage == null` 不是「只有一页」，所以同样不给总页数、不给跳页；
/// 3. 加载中前后页禁用，翻页请求不得连击；
/// 4. 跳页弹窗对非法页码不做任何事且不关闭，合法页码恰好回调一次。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/comics_page_selector.dart';

Widget _host(Widget child) => MaterialApp(
      home: Scaffold(body: Center(child: child)),
    );

Finder _pageButton(String tooltip) =>
    find.byWidgetPredicate((w) => w is IconButton && w.tooltip == tooltip);

bool _enabled(WidgetTester tester, String tooltip) =>
    tester.widget<IconButton>(_pageButton(tooltip)).onPressed != null;

void main() {
  testWidgets('maxPage == null：显示「第 N 页」且不渲染跳页', (tester) async {
    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 3,
      maxPage: null,
      supportsRandomAccess: true,
    )));

    expect(find.text('第 3 页'), findsOneWidget);
    expect(find.text('跳页'), findsNothing);
    expect(find.textContaining(' / '), findsNothing);
  });

  testWidgets('maxPage != null：显示「N / M 页」与跳页', (tester) async {
    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 2,
      maxPage: 7,
      supportsRandomAccess: true,
    )));

    expect(find.text('2 / 7 页'), findsOneWidget);
    expect(find.widgetWithText(TextButton, '跳页'), findsOneWidget);
  });

  testWidgets('supportsRandomAccess == false：有总页数也不渲染跳页（EH 口径）',
      (tester) async {
    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 2,
      maxPage: 7,
      supportsRandomAccess: false,
    )));

    expect(find.text('2 / 7 页'), findsOneWidget);
    expect(find.text('跳页'), findsNothing);
  });

  testWidgets('loading == true：前后页与跳页全部禁用', (tester) async {
    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 2,
      maxPage: 7,
      supportsRandomAccess: true,
      loading: true,
      onPrevious: _noop,
      onNext: _noop,
      onJump: _noopInt,
    )));

    expect(_enabled(tester, '上一页'), isFalse);
    expect(_enabled(tester, '下一页'), isFalse);
    expect(
        tester
            .widget<TextButton>(find.widgetWithText(TextButton, '跳页'))
            .onPressed,
        isNull);
  });

  testWidgets('边界：第 1 页禁用上一页；末页禁用下一页', (tester) async {
    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 1,
      maxPage: 3,
      onPrevious: _noop,
      onNext: _noop,
    )));

    expect(_enabled(tester, '上一页'), isFalse);
    expect(_enabled(tester, '下一页'), isTrue);

    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 3,
      maxPage: 3,
      onPrevious: _noop,
      onNext: _noop,
    )));
    await tester.pump();

    expect(_enabled(tester, '上一页'), isTrue);
    expect(_enabled(tester, '下一页'), isFalse);
  });

  testWidgets('maxPage == null 时下一页始终可用（未知总页数的源）', (tester) async {
    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 5,
      maxPage: null,
      onPrevious: _noop,
      onNext: _noop,
    )));

    expect(_enabled(tester, '下一页'), isTrue);
    expect(_enabled(tester, '上一页'), isTrue);
  });

  testWidgets('回调为空时按钮禁用而不是隐藏', (tester) async {
    await tester.pumpWidget(_host(const ComicsPageSelector(
      currentPage: 2,
      maxPage: 3,
    )));

    expect(_pageButton('上一页'), findsOneWidget);
    expect(_pageButton('下一页'), findsOneWidget);
    expect(_enabled(tester, '上一页'), isFalse);
    expect(_enabled(tester, '下一页'), isFalse);
  });

  testWidgets('侧栏形态保留 48dp 命中区并套可滚动容器', (tester) async {
    await tester.pumpWidget(_host(const SizedBox(
      width: 72,
      height: 400,
      child: ComicsPageSelector(
        currentPage: 1,
        maxPage: 3,
        side: true,
      ),
    )));

    expect(find.byType(SingleChildScrollView), findsOneWidget);
    for (final tooltip in ['上一页', '下一页']) {
      final size = tester.getSize(_pageButton(tooltip));
      expect(size.width, greaterThanOrEqualTo(48));
      expect(size.height, greaterThanOrEqualTo(48));
    }
  });

  group('跳页弹窗', () {
    Future<List<int>> openDialog(WidgetTester tester) async {
      final jumps = <int>[];
      await tester.pumpWidget(_host(ComicsPageSelector(
        currentPage: 1,
        maxPage: 5,
        supportsRandomAccess: true,
        onJump: jumps.add,
      )));
      await tester.tap(find.widgetWithText(TextButton, '跳页'));
      await tester.pumpAndSettle();
      expect(find.text('跳到页码'), findsOneWidget);
      return jumps;
    }

    testWidgets('合法页码恰好回调一次并关闭弹窗', (tester) async {
      final jumps = await openDialog(tester);
      await tester.enterText(find.byType(TextField), '3');
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(jumps, [3]);
      expect(find.text('跳到页码'), findsNothing);
    });

    testWidgets('输入 0 不关闭也不回调', (tester) async {
      final jumps = await openDialog(tester);
      await tester.enterText(find.byType(TextField), '0');
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(jumps, isEmpty);
      expect(find.text('跳到页码'), findsOneWidget);
    });

    testWidgets('输入 maxPage + 1 不关闭也不回调', (tester) async {
      final jumps = await openDialog(tester);
      await tester.enterText(find.byType(TextField), '6');
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(jumps, isEmpty);
      expect(find.text('跳到页码'), findsOneWidget);
    });

    testWidgets('输入非数字不关闭也不回调', (tester) async {
      final jumps = await openDialog(tester);
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();

      expect(jumps, isEmpty);
      expect(find.text('跳到页码'), findsOneWidget);
    });

    testWidgets('取消不回调', (tester) async {
      final jumps = await openDialog(tester);
      await tester.enterText(find.byType(TextField), '3');
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();

      expect(jumps, isEmpty);
      expect(find.text('跳到页码'), findsNothing);
    });
  });
}

void _noop() {}

void _noopInt(int value) {}
