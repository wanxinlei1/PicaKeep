// 账号页测试共用的一点点操作：内置源行现在**默认折叠**（2026-12-14 用户要求），
// 要看正文（资料 / 登录 / 退出 / 重登）必须先展开这一行。
//
// ## 为什么单独成一个文件
//
// 账号页有十几个测试文件会用到内置源正文。把「怎么展开一行」只写在一处，页面结构
// 再变时只改这里，而不是十个文件各抄一份点击坐标。
//
// 本文件不叫 `*_test.dart`，不会被 `flutter test` 当成用例文件执行。

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';

/// 点标题行的**空白处**切换内置源行的展开 / 折叠状态。
///
/// ## 为什么点右侧空白，而不是点行中心
///
/// 行中心在部分宽度下正好落在 EH 表里站切换上：那是内层 `GestureDetector`，点它
/// 只切站、不会展开这一行（这是有意的，见 `accounts_page.dart` 的 `_buildTitleRow`）。
/// 右侧空白点只可能命中整行的 `InkWell`，也正是用户原话「空白处可以展开」的落点。
///
/// 点完会 pump 两帧：一帧让 `setState` 生效，一帧把 `AnimatedSize` 的 180ms
/// 过渡推到终态，调用方随后可以直接量高度 / 点正文里的行。
Future<void> toggleAccountsBuiltInRow(
  WidgetTester tester,
  String sourceKey,
) async {
  final title = find.byKey(AccountsPageKeys.title(sourceKey));
  expect(
    title,
    findsOneWidget,
    reason: '内置源行「$sourceKey」的标题行应已构建（源被隐藏或行在视口外都会失败）',
  );
  final rect = tester.getRect(title);
  await tester.tapAt(Offset(rect.right - 12, rect.center.dy));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

/// 展开某个内置源行，并确认正文区真的出现了。
///
/// 已经是展开态时不做任何操作（幂等），方便测试在"可能已展开"的路径上复用。
Future<void> expandAccountsBuiltInRow(
  WidgetTester tester,
  String sourceKey,
) async {
  final body = find.byKey(AccountsPageKeys.body(sourceKey));
  if (body.evaluate().isNotEmpty) return;
  await toggleAccountsBuiltInRow(tester, sourceKey);
  expect(body, findsOneWidget, reason: '展开后「$sourceKey」的正文区应该出现');
}

/// 折叠某个内置源行，并确认正文区真的不再渲染。
Future<void> collapseAccountsBuiltInRow(
  WidgetTester tester,
  String sourceKey,
) async {
  final body = find.byKey(AccountsPageKeys.body(sourceKey));
  if (body.evaluate().isEmpty) return;
  await toggleAccountsBuiltInRow(tester, sourceKey);
  expect(body, findsNothing, reason: '折叠后「$sourceKey」的正文区不应再渲染');
}
