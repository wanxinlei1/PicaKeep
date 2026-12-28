import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';

/// 53 号计划 E3-0：`OperationQueueTargetKeys` 必须真的挂到 item 上，且
/// `revealLazyItem` 能把屏外的懒加载目标滚进视口；未挂 key 时反证 `isBuilt`
/// 恒为 false。
const double _itemHeight = 100;

class _RevealHarness extends StatelessWidget {
  const _RevealHarness({
    required this.keys,
    required this.highlight,
    required this.controller,
    this.count = 60,
    this.duplicateOnly = false,
  });

  final OperationQueueTargetKeys keys;
  final OperationQueueHighlightController highlight;
  final ScrollController controller;
  final int count;

  /// true 时只有 index 0 挂 `dup` 的 GlobalKey，其余项不挂（模拟「重复 id 只给
  /// 第一个 occurrence 挂 key」的页面规则）。
  final bool duplicateOnly;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 300,
            height: 600,
            child: ListView.builder(
              controller: controller,
              itemCount: count,
              itemBuilder: (context, index) {
                if (duplicateOnly && index > 0) {
                  return SizedBox(
                    key: ValueKey('plain-$index'),
                    height: _itemHeight,
                  );
                }
                final targetKey = duplicateOnly ? 'dup' : 'key-$index';
                return OperationQueueItemHighlight(
                  key: keys.keyFor(targetKey),
                  controller: highlight,
                  targetKey: targetKey,
                  radius: 8,
                  inset: EdgeInsets.zero,
                  child: SizedBox(
                    key: ValueKey('child-$index'),
                    height: _itemHeight,
                    child: const ColoredBox(color: Colors.white),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

void main() {
  late ScrollController controller;
  late OperationQueueHighlightController highlight;
  late OperationQueueTargetKeys keys;

  setUp(() {
    controller = ScrollController();
    highlight = OperationQueueHighlightController();
    keys = OperationQueueTargetKeys();
  });

  tearDown(() {
    controller.dispose();
    highlight.dispose();
  });

  Future<void> pumpHarness(
    WidgetTester tester, {
    bool duplicateOnly = false,
    int count = 60,
  }) {
    return tester.pumpWidget(_RevealHarness(
      keys: keys,
      highlight: highlight,
      controller: controller,
      count: count,
      duplicateOnly: duplicateOnly,
    ));
  }

  testWidgets('key 挂到 item 前 isBuilt=false，reveal 后 true 且落在 32% 处',
      (tester) async {
    await pumpHarness(tester);
    expect(keys.isBuilt('key-40'), isFalse,
        reason: '60 项懒加载列表首帧只构建前几项，屏外目标必须未构建');

    final future = revealLazyItem(
      controller: controller,
      index: 40,
      itemCount: 60,
      exactOffset: 40 * _itemHeight,
      targetKey: 'key-40',
      isVisible: () => keys.isBuilt('key-40'),
      contextOf: () => keys.contextFor('key-40'),
    );
    await tester.pumpAndSettle();
    expect(await future, isTrue);
    expect(keys.isBuilt('key-40'), isTrue,
        reason: 'GlobalKey 真的挂到 item 后 isBuilt 才会变 true（M3 断言）');

    final rect = tester.getRect(find.byKey(const ValueKey('child-40')));
    // `Scrollable.ensureVisible` 的 alignment 是「视口剩余空间」的比例：
    // targetOffset = leading - (viewport - itemExtent) * alignment。
    expect(rect.top, closeTo((600 - _itemHeight) * 0.32, 1.0));
    expect(
      controller.offset,
      closeTo(40 * _itemHeight - (600 - _itemHeight) * 0.32, 1.0),
      reason: 'ensureVisible 后精确 offset = 索引 × 项高 - (视口 - 项高) × alignment',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('未挂 key 时 isBuilt 恒为 false，reveal 返回 false 但滚动照常',
      (tester) async {
    await pumpHarness(tester);
    expect(keys.isBuilt('missing'), isFalse);

    final future = revealLazyItem(
      controller: controller,
      index: 55,
      itemCount: 60,
      exactOffset: 55 * _itemHeight,
      targetKey: 'missing',
      isVisible: () => keys.isBuilt('missing'),
      contextOf: () => keys.contextFor('missing'),
    );
    await tester.pumpAndSettle();
    expect(await future, isFalse, reason: '没有挂 GlobalKey 就无法确认目标已构建');
    expect(keys.isBuilt('missing'), isFalse);
    expect(controller.offset, greaterThan(0), reason: '即使确认不了目标，也已按估算发起滚动');
  });

  testWidgets('同一 key 只给第一个 occurrence 挂 GlobalKey 时不抛重复键异常', (tester) async {
    await pumpHarness(tester, duplicateOnly: true, count: 20);
    final dup = keys.keyFor('dup');
    expect(identical(keys.keyFor('dup'), dup), isTrue,
        reason: 'keyFor 对同一 sessionKey 永远返回同一个 GlobalKey');

    keys.keyFor('dup');
    await tester.pump();

    final future = revealLazyItem(
      controller: controller,
      index: 0,
      itemCount: 20,
      exactOffset: 0,
      targetKey: 'dup',
      isVisible: () => keys.isBuilt('dup'),
      contextOf: () => keys.contextFor('dup'),
    );
    await tester.pumpAndSettle();
    expect(await future, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('controller 未 attach 时 revealLazyItem 直接返回 false',
      (tester) async {
    final detached = ScrollController();
    addTearDown(detached.dispose);
    final result = await revealLazyItem(
      controller: detached,
      index: 3,
      itemCount: 10,
      targetKey: 'any',
    );
    expect(result, isFalse);
  });
}
