// 广场预览底栏「收藏」tab → 收藏去向交互示意页（非正式收藏页）入口测试。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'preview.dart';

Finder _k(String value) => find.byKey(ValueKey<String>(value));

void main() {
  testWidgets('广场底栏「收藏」→ 收藏去向示意页（自动打开两档面板）→ 返回广场', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const SharePlazaPreviewApp());
    await tester.pumpAndSettle();
    expect(_k('plaza-discovery-bar'), findsOneWidget);

    // 底栏第三个「收藏」tab：打开展示页（不是正式收藏页）。
    await tester.tap(find.byTooltip('收藏'));
    await tester.pumpAndSettle();
    expect(_k('favorite-destination-page'), findsOneWidget);
    expect(_k('favorite-destination-back'), findsOneWidget);
    expect(_k('share-dest-tab-local'), findsOneWidget);
    expect(_k('share-dest-tab-plaza'), findsOneWidget);

    // 关闭两档面板，页面顶栏仍可返回广场。
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(_k('share-dest-tab-local'), findsNothing);
    expect(_k('favorite-destination-page'), findsOneWidget);
    await tester.tap(_k('favorite-destination-back'));
    await tester.pumpAndSettle();
    expect(_k('favorite-destination-page'), findsNothing);
    expect(_k('plaza-discovery-bar'), findsOneWidget);

    // 其它未接入的 tab 仍是原占位提示（AI / 我 / 探索不受影响）。
    await tester.tap(find.byTooltip('探索'));
    await tester.pumpAndSettle();
    expect(find.text('预览占位：「探索」页面尚未接入'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
