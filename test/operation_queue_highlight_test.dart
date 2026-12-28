import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';

Widget _item({
  required OperationQueueHighlightController controller,
  required String key,
  Widget? child,
}) {
  return SizedBox(
    key: ValueKey('item-$key'),
    width: 200,
    height: 100,
    child: OperationQueueItemHighlight(
      controller: controller,
      targetKey: key,
      radius: 12,
      inset: const EdgeInsets.all(2),
      child: child ??
          Container(
            key: ValueKey('item-child-$key'),
            color: Colors.white,
          ),
    ),
  );
}

BoxDecoration _decoration(WidgetTester tester) {
  final container = tester.widget<Container>(
      find.byKey(const ValueKey('operation-queue-highlight-surface')));
  return container.decoration! as BoxDecoration;
}

void main() {
  testWidgets('闪烁 2.4s 两波峰，1200ms 回零，结束移除', (tester) async {
    final controller = OperationQueueHighlightController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Material(
        child: MediaQuery(
          data: const MediaQueryData(),
          child: Center(
            child: _item(controller: controller, key: 'a'),
          ),
        ),
      ),
    ));
    final before = tester.getRect(find.byKey(const ValueKey('item-child-a')));

    controller.flash('a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    var decoration = _decoration(tester);
    expect(decoration.color!.a, closeTo(.20, .05));
    expect(decoration.boxShadow!.single.color.a, closeTo(.30, .05));

    await tester.pump(const Duration(milliseconds: 600));
    decoration = _decoration(tester);
    expect(decoration.color!.a, closeTo(.04, .05));
    expect(decoration.boxShadow!.single.color.a, closeTo(0, .05));

    await tester.pump(const Duration(milliseconds: 600));
    decoration = _decoration(tester);
    expect(decoration.color!.a, closeTo(.20, .05));
    expect(decoration.boxShadow!.single.color.a, closeTo(.30, .05));

    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(const ValueKey('operation-queue-highlight-surface')),
        findsNothing);

    final after = tester.getRect(find.byKey(const ValueKey('item-child-a')));
    expect(after, before);
  });

  testWidgets('reducedMotion 不播闪烁，几何不变', (tester) async {
    final controller = OperationQueueHighlightController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Material(
        child: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: Center(
            child: _item(controller: controller, key: 'a'),
          ),
        ),
      ),
    ));
    final before = tester.getRect(find.byKey(const ValueKey('item-child-a')));
    controller.flash('a');
    await tester.pump();
    expect(find.byKey(const ValueKey('operation-queue-highlight-surface')),
        findsNothing);
    expect(tester.getRect(find.byKey(const ValueKey('item-child-a'))), before);
    expect(tester.binding.transientCallbackCount, 0);
    controller.clear();
    await tester.pump();
  });

  testWidgets('不同 key 交叉点击只保留最新；同一 key 重播', (tester) async {
    final controller = OperationQueueHighlightController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Material(
        child: MediaQuery(
          data: const MediaQueryData(),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _item(
                  controller: controller,
                  key: 'a',
                  child: const ColoredBox(color: Colors.white),
                ),
                _item(
                  controller: controller,
                  key: 'b',
                  child: const ColoredBox(color: Colors.white),
                ),
              ],
            ),
          ),
        ),
      ),
    ));
    controller.flash('a');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('operation-queue-highlight-surface')),
        findsOneWidget);

    controller.flash('b');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('operation-queue-highlight-surface')),
        findsOneWidget);

    controller.flash('b');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    final decoration = _decoration(tester);
    expect(decoration.color!.a, closeTo(.20, .05));
    controller.clear();
    await tester.pump();
  });

  testWidgets('flash 后 3s 才构建的目标不补播', (tester) async {
    final controller = OperationQueueHighlightController();
    addTearDown(controller.dispose);
    var show = false;
    late StateSetter change;
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Material(
        child: MediaQuery(
          data: const MediaQueryData(),
          child: StatefulBuilder(builder: (context, setState) {
            change = setState;
            return Center(
              child: show
                  ? _item(controller: controller, key: 'late')
                  : const SizedBox(width: 200, height: 100),
            );
          }),
        ),
      ),
    ));
    controller.flash('late');
    await tester.pump(const Duration(seconds: 3));
    expect(controller.activeKey, isNull);
    change(() => show = true);
    await tester.pump();
    expect(find.byKey(const ValueKey('operation-queue-highlight-surface')),
        findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
