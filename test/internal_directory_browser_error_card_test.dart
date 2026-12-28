import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

const _rawError = 'PathAccessException: Directory listing failed, path = '
    "'/storage/emulated/' (OS Error: Permission denied, errno = 13)";

Widget _wrap(Widget child) {
  return MaterialApp(home: Scaffold(body: SingleChildScrollView(child: child)));
}

void main() {
  testWidgets('普通模式权限拒绝显示“去授权”并触发回调', (tester) async {
    var grantTaps = 0;
    var refreshTaps = 0;
    await tester.pumpWidget(
      _wrap(
        DirectoryReadErrorCard(
          message: '没有权限或该目录不允许访问',
          permissionDenied: true,
          mode: DirectoryReadErrorMode.normal,
          rawError: _rawError,
          onRefresh: () => refreshTaps++,
          onGrantAccess: () => grantTaps++,
        ),
      ),
    );

    expect(find.text('目录读取失败'), findsOneWidget);
    expect(find.textContaining('没有权限或该目录不允许访问'), findsOneWidget);
    expect(find.text('去授权'), findsOneWidget);
    expect(find.text('刷新'), findsOneWidget);

    await tester.tap(find.text('去授权'));
    await tester.pump();
    expect(grantTaps, 1);
    expect(refreshTaps, 0);
  });

  testWidgets('Shizuku 模式显示“检查 Shizuku 授权”', (tester) async {
    await tester.pumpWidget(
      _wrap(
        DirectoryReadErrorCard(
          message: '读取失败',
          permissionDenied: true,
          mode: DirectoryReadErrorMode.shizuku,
          onRefresh: () {},
          onGrantAccess: () {},
        ),
      ),
    );

    expect(find.text('检查 Shizuku 授权'), findsOneWidget);
    expect(find.text('去授权'), findsNothing);
  });

  testWidgets('Root 模式显示“检查 Root 授权”', (tester) async {
    await tester.pumpWidget(
      _wrap(
        DirectoryReadErrorCard(
          message: '读取失败',
          permissionDenied: true,
          mode: DirectoryReadErrorMode.root,
          onRefresh: () {},
          onGrantAccess: () {},
        ),
      ),
    );

    expect(find.text('检查 Root 授权'), findsOneWidget);
  });

  testWidgets('非权限错误只显示“刷新”', (tester) async {
    await tester.pumpWidget(
      _wrap(
        DirectoryReadErrorCard(
          message: '目录不存在',
          permissionDenied: false,
          mode: DirectoryReadErrorMode.normal,
          onRefresh: () {},
          onGrantAccess: () {},
        ),
      ),
    );

    expect(find.text('刷新'), findsOneWidget);
    expect(find.text('去授权'), findsNothing);
  });

  testWidgets('原始异常保留为可选中文本，标题不是异常原文', (tester) async {
    await tester.pumpWidget(
      _wrap(
        DirectoryReadErrorCard(
          message: '没有权限或该目录不允许访问',
          permissionDenied: true,
          mode: DirectoryReadErrorMode.normal,
          rawError: _rawError,
          onRefresh: () {},
          onGrantAccess: () {},
        ),
      ),
    );

    final selectable = tester.widget<SelectableText>(
      find.byType(SelectableText).first,
    );
    expect(selectable.data, contains('Permission denied'));
    expect(selectable.data, contains('errno = 13'));
    // 原始异常只能出现在可选中文本里，不能变成卡片标题/正文。
    final plainTexts = tester
        .widgetList<Text>(find.byType(Text))
        .map((text) => text.data ?? text.textSpan?.toPlainText() ?? '')
        .toList(growable: false);
    expect(plainTexts, isNot(contains(_rawError)));
    expect(plainTexts, contains('目录读取失败'));
  });
}
