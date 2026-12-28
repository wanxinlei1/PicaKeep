/// 077 复查 must-fix 2：M1 入口的“后台运行 → 任务完成 → 汇总一次”顺序。
///
/// 这条顺序在旧实现里恒不成立（`future.then` 先置 true，之后 `!futureCompleted`
/// 永远为 false），但不会抛异常、也不会报错 —— 用户只是再也看不到结果汇总。
/// 所以必须用测试钉住“对话框先关、future 后完成”时的汇总次数。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/pixiv_download_migration.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

PixivMigrationResult _result({int moved = 0, int skipped = 0}) =>
    PixivMigrationResult(
      movedEntries: moved,
      skippedEntries: skipped,
      failures: const <String>[],
    );

void main() {
  testWidgets('后台运行关闭对话框 → future 完成 → 汇总一次', (tester) async {
    final gate = Completer<PixivMigrationResult>();
    var started = 0;
    addTearDown(() {
      if (!gate.isCompleted) gate.complete(_result());
    });

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => runMigrationDialogFlow(
              context: context,
              from: 'a',
              to: 'b',
              startTask: () {
                started++;
                return gate.future;
              },
            ),
            child: const Text('开始'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('开始'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byType(PixivMigrationDialog), findsOneWidget);

    // 「后台运行」= 只关 UI，任务继续。
    await tester.tap(find.widgetWithText(TextButton, '后台运行'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(PixivMigrationDialog), findsNothing);

    // 对话框已关，future 才完成 → 必须有一次汇总。
    gate.complete(_result(moved: 2, skipped: 1));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(started, 1, reason: 'startTask 只能启动一次');
    expect(find.textContaining('迁移结束：已移动 2 项'), findsOneWidget,
        reason: '后台运行后任务完成必须汇总，否则用户看不到结果');
  });

  testWidgets('对话框一直开着直到任务完成 → 不额外弹汇总', (tester) async {
    var started = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => runMigrationDialogFlow(
              context: context,
              from: 'a',
              to: 'b',
              startTask: () async {
                started++;
                return _result(moved: 3);
              },
            ),
            child: const Text('开始'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('开始'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    // 任务已完成 → 对话框切结果态，用户自己点「完成」。
    expect(find.text('迁移完成'), findsOneWidget);
    await tester.tap(find.text('完成'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(started, 1);
    expect(find.textContaining('迁移结束：'), findsNothing,
        reason: '对话框开到完成态时结果已可见，不再重复弹汇总');
  });
}
