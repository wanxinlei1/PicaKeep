import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/tools.dart';

void main() {
  testWidgets('取消单项清理不会调用清理动作，确认才执行一次', (tester) async {
    var calls = 0;
    bool? result;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) {
      return Scaffold(
          body: TextButton(
        onPressed: () async {
          result = await confirmCacheCleanup(context,
              title: '清理历史封面',
              description: '保留业务记录和其他分类共享的封面。', onConfirmed: () async {
            calls++;
          });
        },
        child: const Text('打开清理'),
      ));
    })));
    await tester.tap(find.text('打开清理'));
    await tester.pumpAndSettle();
    expect(find.text('保留业务记录和其他分类共享的封面。'), findsOneWidget);
    expect(calls, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(calls, 0);

    await tester.tap(find.text('打开清理'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清理'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(calls, 1);
  });

  testWidgets('关闭确认弹窗等同取消，不调用清理动作', (tester) async {
    var calls = 0;
    bool? result;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) {
      return Scaffold(
          body: TextButton(
        onPressed: () async {
          result = await confirmCacheCleanup(context,
              title: '清除缓存', description: '只清理可回收缓存。', onConfirmed: () async {
            calls++;
          });
        },
        child: const Text('打开清理'),
      ));
    })));
    await tester.tap(find.text('打开清理'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(calls, 0);
  });
}
