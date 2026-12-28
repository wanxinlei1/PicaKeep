/// 主 tab 内容宿主 [MainPaneHost] 的保活语义。
///
/// 这组用例钉住的是本计划的**核心结构性改动**：切主 tab 不再销毁重建页面。
/// 它同时守住两条不能退让的性质：
///
/// 1. **隐藏页不参与布局**（复用 `ExploreKeepAliveSwitcher`）；
/// 2. **惰性挂载**——没访问过的 tab 不建，首次进入的代价与改动前一致。
library;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/main_pane_host.dart';

class _Counts {
  int builds = 0;
  int layouts = 0;
  int ticks = 0;
  int created = 0;
  int disposed = 0;
}

class _Probe extends StatefulWidget {
  const _Probe({required this.counts, required this.label});
  final _Counts counts;
  final String label;

  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> with SingleTickerProviderStateMixin {
  late final _ticker = createTicker((_) => widget.counts.ticks++);
  int clicks = 0;

  @override
  void initState() {
    super.initState();
    widget.counts.created++;
    _ticker.start();
  }

  @override
  void dispose() {
    widget.counts.disposed++;
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    widget.counts.builds++;
    return _LayoutProbe(
      counts: widget.counts,
      child: TextButton(
        onPressed: () => setState(() => clicks++),
        child: Text('${widget.label}: $clicks'),
      ),
    );
  }
}

class _LayoutProbe extends SingleChildRenderObjectWidget {
  const _LayoutProbe({required this.counts, required super.child});
  final _Counts counts;

  @override
  RenderObject createRenderObject(BuildContext context) => _LayoutBox(counts);

  @override
  void updateRenderObject(BuildContext context, _LayoutBox renderObject) =>
      renderObject.markNeedsLayout();
}

class _LayoutBox extends RenderProxyBox {
  _LayoutBox(this.counts);
  final _Counts counts;

  @override
  void performLayout() {
    counts.layouts++;
    super.performLayout();
  }
}

/// 一个只有 [MainPaneHost] 的最小 MaterialApp；改 `index.value` 即切换 tab。
Widget _host({
  required List<({Object id, Widget page})> tabs,
  required ValueNotifier<int> index,
  bool keepAlive = true,
}) {
  return MaterialApp(
    home: ValueListenableBuilder<int>(
      valueListenable: index,
      builder: (context, active, _) => MainPaneHost(
        tabs: tabs,
        index: active,
        onChange: (next) => index.value = next,
        keepAlive: keepAlive,
      ),
    ),
  );
}

void main() {
  testWidgets('未访问的主 tab 不挂载：只有当前选中项被创建', (tester) async {
    final counts = [_Counts(), _Counts(), _Counts()];
    final index = ValueNotifier<int>(0);
    addTearDown(index.dispose);
    await tester.pumpWidget(_host(
      tabs: [
        (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
        (id: 'fav', page: _Probe(counts: counts[1], label: 'fav')),
        (id: 'explore', page: _Probe(counts: counts[2], label: 'explore')),
      ],
      index: index,
    ));
    await tester.pump(const Duration(milliseconds: 32));

    expect(counts.map((c) => c.created), [1, 0, 0]);
    expect(find.text('explore: 0'), findsNothing);

    // 访问过才挂载 —— 而且只挂这一个，不回头建另外的。
    index.value = 2;
    await tester.pump();
    expect(counts.map((c) => c.created), [1, 0, 1]);
    expect(counts[2].layouts, greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('切主 tab 不销毁：created 恒 1、disposed 恒 0、State 与滚动位置都在',
      (tester) async {
    final counts = [_Counts(), _Counts()];
    final index = ValueNotifier<int>(0);
    addTearDown(index.dispose);
    await tester.pumpWidget(_host(
      tabs: [
        (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
        (id: 'explore', page: _Probe(counts: counts[1], label: 'explore')),
      ],
      index: index,
    ));
    await tester.pump(const Duration(milliseconds: 32));

    // 在第一个 tab 上留下可见的局部状态。
    await tester.tap(find.text('me: 0'));
    await tester.pump();
    expect(find.text('me: 1'), findsOneWidget);

    index.value = 1;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    // 隐藏页：不布局、不 tick（这是 `ExploreKeepAliveSwitcher` 存在的理由）。
    final hiddenLayouts = counts[0].layouts;
    final hiddenTicks = counts[0].ticks;
    await tester.pump(const Duration(milliseconds: 100));
    expect(counts[0].layouts, hiddenLayouts,
        reason: '隐藏的主 tab 不得走 layout');
    expect(counts[0].ticks, hiddenTicks, reason: '隐藏的主 tab 不得继续 tick');

    // 切回来：**没有重建**，局部状态还在。
    index.value = 0;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('me: 1'), findsOneWidget,
        reason: '切走再回来必须保留 State（这正是保活的目的）');
    expect(counts.map((c) => c.created), everyElement(1));
    expect(counts.map((c) => c.disposed), everyElement(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('反复切换不泄漏：已访问的页面始终只有一份实例', (tester) async {
    final counts = [_Counts(), _Counts(), _Counts()];
    final index = ValueNotifier<int>(0);
    addTearDown(index.dispose);
    await tester.pumpWidget(_host(
      tabs: [
        (id: 'a', page: _Probe(counts: counts[0], label: 'a')),
        (id: 'b', page: _Probe(counts: counts[1], label: 'b')),
        (id: 'c', page: _Probe(counts: counts[2], label: 'c')),
      ],
      index: index,
    ));
    await tester.pump(const Duration(milliseconds: 32));

    for (var round = 0; round < 12; round++) {
      index.value = round % 3;
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 250));

    expect(counts.map((c) => c.created), everyElement(1));
    expect(counts.map((c) => c.disposed), everyElement(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('tab 列表变短时丢弃消失 id 的记忆，重新挂载而不是复用错位下标',
      (tester) async {
    final counts = [_Counts(), _Counts(), _Counts()];
    final index = ValueNotifier<int>(2);
    addTearDown(index.dispose);
    late StateSetter outerSetState;
    var tabs = [
      (id: 'a', page: _Probe(counts: counts[0], label: 'a')),
      (id: 'b', page: _Probe(counts: counts[1], label: 'b')),
      (id: 'c', page: _Probe(counts: counts[2], label: 'c')),
    ];
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(builder: (context, setState) {
        outerSetState = setState;
        return ValueListenableBuilder<int>(
          valueListenable: index,
          builder: (context, active, _) => MainPaneHost(
            tabs: tabs,
            index: active,
            onChange: (next) => index.value = next,
          ),
        );
      }),
    ));
    await tester.pump(const Duration(milliseconds: 32));
    expect(counts[2].created, 1);

    // 关掉「服务信息」这类开关：尾部 tab 消失（id 'c' 不再存在），
    // 选中项落到最后一个可见项（id 'b'，下标 1）。
    outerSetState(() {
      tabs = [
        (id: 'a', page: _Probe(counts: counts[0], label: 'a')),
        (id: 'b', page: _Probe(counts: counts[1], label: 'b')),
      ];
      index.value = 1;
    });
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(counts[1].created, 1);
  });

  /// 「关闭」档必须回到改动前的语义：切走就销毁，回来重新创建。
  testWidgets('keepAlive=false：切走即销毁，回来重新创建（档位 0 的定义）',
      (tester) async {
    final counts = [_Counts(), _Counts()];
    final index = ValueNotifier<int>(0);
    addTearDown(index.dispose);
    await tester.pumpWidget(_host(
      tabs: [
        (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
        (id: 'explore', page: _Probe(counts: counts[1], label: 'explore')),
      ],
      index: index,
      keepAlive: false,
    ));
    await tester.pump(const Duration(milliseconds: 32));
    expect(counts[0].created, 1);

    // 切走：第一个 tab 必须被销毁。
    index.value = 1;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(counts[0].disposed, 1, reason: '关闭档：离开的主 tab 必须被销毁');

    // 切回：重新创建（不是复用）。
    index.value = 0;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(counts[0].created, 2, reason: '关闭档：回来必须重新创建');
    expect(tester.takeException(), isNull);
  });

  testWidgets('保活档切到关闭档：已挂载的其它 tab 立即被摘掉', (tester) async {
    final counts = [_Counts(), _Counts()];
    final index = ValueNotifier<int>(0);
    final keepAlive = ValueNotifier<bool>(true);
    addTearDown(index.dispose);
    addTearDown(keepAlive.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ValueListenableBuilder<bool>(
        valueListenable: keepAlive,
        builder: (context, alive, _) => ValueListenableBuilder<int>(
          valueListenable: index,
          builder: (context, active, _) => MainPaneHost(
            tabs: [
              (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
              (id: 'explore', page: _Probe(counts: counts[1], label: 'explore')),
            ],
            index: active,
            onChange: (next) => index.value = next,
            keepAlive: alive,
          ),
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 32));
    index.value = 1;
    await tester.pump();
    index.value = 0;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(counts.map((c) => c.disposed), everyElement(0),
        reason: '前提：保活档下切来切去都不销毁');

    // 用户把档位改成「关闭」。
    keepAlive.value = false;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(counts[1].disposed, 1,
        reason: '改档后，非当前 tab 必须立刻被摘掉（不是等下次切换才生效）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('pageWrapper 每个 tab 各套一层，且不因导航变化重建宿主', (tester) async {
    final counts = [_Counts(), _Counts()];
    final index = ValueNotifier<int>(0);
    addTearDown(index.dispose);
    var wrapped = 0;
    await tester.pumpWidget(MaterialApp(
      home: ValueListenableBuilder<int>(
        valueListenable: index,
        builder: (context, active, _) => MainPaneHost(
          tabs: [
            (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
            (id: 'explore', page: _Probe(counts: counts[1], label: 'explore')),
          ],
          index: active,
          onChange: (next) => index.value = next,
          pageWrapper: (page, paneKey) {
            wrapped++;
            return KeyedSubtree(key: paneKey, child: page);
          },
        ),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 32));

    // 未访问的 tab 不进树 ⇒ 不会被包装。
    expect(wrapped, 1, reason: '第二个 tab 还没被访问，不该进树');
    expect(find.text('explore: 0'), findsNothing);

    index.value = 1;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    // 包装函数按"每次构建每个可见子页"调用，次数不是固定值；关键是**两个 tab
    // 都被包装过**，且 State 没有重建。
    expect(wrapped, greaterThanOrEqualTo(2));
    expect(counts.map((c) => c.created), everyElement(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('开关中间 tab 后，已访问页面的 State 保持且不错位', (tester) async {
    // 初始列表：[me, ai, favorites, explore]，依次访问所有页，停在 explore（下标 3）。
    // 关掉 ai 后列表变 [me, favorites, explore]，explore 现在是下标 2。
    // 验证：explore 页的 State 存活、不是一个新实例。
    final counts = [_Counts(), _Counts(), _Counts(), _Counts()];
    final index = ValueNotifier<int>(3);
    addTearDown(index.dispose);
    late StateSetter outerSetState;
    var tabs = [
      (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
      (id: 'ai', page: _Probe(counts: counts[1], label: 'ai')),
      (id: 'fav', page: _Probe(counts: counts[2], label: 'fav')),
      (id: 'explore', page: _Probe(counts: counts[3], label: 'explore')),
    ];
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(builder: (context, setState) {
        outerSetState = setState;
        return ValueListenableBuilder<int>(
          valueListenable: index,
          builder: (context, active, _) => MainPaneHost(
            tabs: tabs,
            index: active,
            onChange: (next) => index.value = next,
          ),
        );
      }),
    ));
    await tester.pump(const Duration(milliseconds: 32));

    // 先访问 me / fav，让它们都进入保活列表。
    index.value = 0;
    await tester.pump();
    index.value = 2;
    await tester.pump();
    index.value = 3;
    await tester.pump();

    // 在 explore 上留下局部状态。
    await tester.tap(find.text('explore: 0'));
    await tester.pump();
    expect(find.text('explore: 1'), findsOneWidget);

    final exploreCreatedBefore = counts[3].created;

    // 关掉 ai：列表缩短，explore 下标从 3 变 2。
    outerSetState(() {
      tabs = [
        (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
        (id: 'fav', page: _Probe(counts: counts[2], label: 'fav')),
        (id: 'explore', page: _Probe(counts: counts[3], label: 'explore')),
      ];
      index.value = 2;
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(tester.takeException(), isNull);
    // explore 没有重建（created 不增加），State 中的点击计数还在。
    expect(counts[3].created, exploreCreatedBefore,
        reason: '关掉中间 tab 后 explore 的 State 不应重建');
    expect(find.text('explore: 1'), findsOneWidget,
        reason: '关掉中间 tab 后 explore 的局部状态必须保留');
  });

  testWidgets('停在 ai tab 时关掉 ai，正确回落到 me，其他页 State 不受影响',
      (tester) async {
    // 停在 ai（下标 1），关掉 ai 后列表里没有 ai，回落到 me（下标 0）。
    // favorites 如果曾被访问过，仍然存活。
    final counts = [_Counts(), _Counts(), _Counts()];
    final index = ValueNotifier<int>(1);
    addTearDown(index.dispose);
    late StateSetter outerSetState;
    var tabs = [
      (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
      (id: 'ai', page: _Probe(counts: counts[1], label: 'ai')),
      (id: 'fav', page: _Probe(counts: counts[2], label: 'fav')),
    ];
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(builder: (context, setState) {
        outerSetState = setState;
        return ValueListenableBuilder<int>(
          valueListenable: index,
          builder: (context, active, _) => MainPaneHost(
            tabs: tabs,
            index: active,
            onChange: (next) => index.value = next,
          ),
        );
      }),
    ));
    await tester.pump(const Duration(milliseconds: 32));

    // 访问 fav，留下状态。
    index.value = 2;
    await tester.pump();
    await tester.tap(find.text('fav: 0'));
    await tester.pump();
    expect(find.text('fav: 1'), findsOneWidget);

    // 回到 ai。
    index.value = 1;
    await tester.pump();

    final favCreatedBefore = counts[2].created;

    // 关掉 ai：ai id 消失，回落到 me（下标 0）。
    outerSetState(() {
      tabs = [
        (id: 'me', page: _Probe(counts: counts[0], label: 'me')),
        (id: 'fav', page: _Probe(counts: counts[2], label: 'fav')),
      ];
      index.value = 0;
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(tester.takeException(), isNull);
    // me 页现在显示。
    expect(find.text('me: 0'), findsOneWidget);
    // fav 曾被访问，State 未重建。
    expect(counts[2].created, favCreatedBefore,
        reason: '关掉 ai 后 fav 的 State 不应重建');
  });
}
