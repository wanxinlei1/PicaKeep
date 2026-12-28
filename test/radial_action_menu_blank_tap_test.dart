// 轮盘：点击空白必须收回（返回 null），且不得被算作点中某一项。
//
// 用户 2026-12-08：「那个长按轮盘操作除了滑动和点击这两个操作以外，
// 点击其他空白的地方就自己收回来呗，别直接算作点击了。」
//
// 覆盖两类空白：
// 1. 轮盘方块**内部**的非选项区域（选项之间、环内、环外四角）—— 曾经依赖
//    穿透到外层 scrim，真机不稳；现在由轮盘 Stack 最底层的 opaque 层兜住。
// 2. 轮盘方块**外部**的页面空白 —— 由外层 scrim 收起。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/radial_action_menu.dart';

const List<RadialAction> _actions = <RadialAction>[
  RadialAction(
    id: 'local',
    label: '收藏到本地',
    icon: Icons.bookmark_add_outlined,
    emphasized: true,
  ),
  RadialAction(
    id: 'cancel',
    label: '取消网络收藏',
    icon: Icons.bookmark_remove_outlined,
    danger: true,
  ),
];

/// 打开轮盘并进入「点选一项」状态（长按 → 抬手不滑动），返回环心坐标。
Future<Offset> _openAwaitingTap(
  WidgetTester tester,
  List<RadialActionId?> results,
) async {
  RadialActionMenuSession? session;
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Center(
        child: Builder(
          builder: (context) => GestureDetector(
            key: const ValueKey('probe'),
            onLongPressStart: (d) {
              session = startRadialActionMenu(
                context: context,
                globalPosition: d.globalPosition,
                actions: _actions,
                showItemLabels: true,
              );
              unawaited(session!.completed.then(results.add));
            },
            onLongPressUp: () => session?.release(),
            child: const SizedBox(
              width: 120,
              height: 56,
              child: ColoredBox(color: Colors.black12),
            ),
          ),
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();

  final center = tester.getCenter(find.byKey(const ValueKey('probe')));
  final gesture = await tester.startGesture(center);
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pumpAndSettle();
  await gesture.up();
  await tester.pumpAndSettle();
  expect(find.text('点选一项'), findsOneWidget,
      reason: '长按后抬手不滑动，轮盘应保持打开等待点击');
  return center;
}

void main() {
  // 环半径默认 96、选项尺寸 56、标签在按钮下方；以下偏移都刻意避开
  // 「圆按钮」与「标签文字」这两块**合法**热区。
  const blanks = <String, Offset>{
    '正右方 96（无选项方向）': Offset(96, 0),
    '正左方 96（无选项方向）': Offset(-96, 0),
    '右上方 45° 环内': Offset(68, -68),
    '环内右下 45°': Offset(68, 68),
    '环外四角（距中心 140,0）': Offset(140, 0),
  };

  for (final entry in blanks.entries) {
    testWidgets('点轮盘内空白「${entry.key}」→ 收回且结果为 null', (tester) async {
      final results = <RadialActionId?>[];
      final center = await _openAwaitingTap(tester, results);

      await tester.tapAt(center + entry.value);
      await tester.pumpAndSettle();

      expect(results, hasLength(1), reason: '点空白必须结束会话（不能"点了没反应"）');
      expect(results.single, isNull, reason: '点空白必须是收回（null），不得算作点中某一项');
      expect(find.text('点选一项'), findsNothing, reason: '轮盘必须已收回');
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('点轮盘外部页面空白 → 同样收回', (tester) async {
    final results = <RadialActionId?>[];
    await _openAwaitingTap(tester, results);

    await tester.tapAt(const Offset(6, 6));
    await tester.pumpAndSettle();

    expect(results, hasLength(1));
    expect(results.single, isNull);
    expect(find.text('点选一项'), findsNothing);
  });

  testWidgets('空白收回不得穿透到下层页面', (tester) async {
    final results = <RadialActionId?>[];
    var underlyingTaps = 0;
    RadialActionMenuSession? session;

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: Builder(
            builder: (context) => GestureDetector(
              key: const ValueKey('probe'),
              behavior: HitTestBehavior.opaque,
              onTap: () => underlyingTaps++,
              onLongPressStart: (d) {
                session = startRadialActionMenu(
                  context: context,
                  globalPosition: d.globalPosition,
                  actions: _actions,
                  showItemLabels: true,
                );
                unawaited(session!.completed.then(results.add));
              },
              onLongPressUp: () => session?.release(),
              child: const SizedBox(
                width: 600,
                height: 600,
                child: ColoredBox(color: Colors.black12),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final center = tester.getCenter(find.byKey(const ValueKey('probe')));
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('点选一项'), findsOneWidget);

    final tapsBefore = underlyingTaps;
    await tester.tapAt(center + const Offset(96, 0));
    await tester.pumpAndSettle();

    expect(results, hasLength(1));
    expect(results.single, isNull);
    expect(underlyingTaps, tapsBefore,
        reason: '收回用的这次点击不得穿透到下层（会造成页面被误点）');
  });

  // ── 回归：进入"点选一项"后再收到 release，绝不能再执行动作 ──────────────
  //
  // 真实事故（2026-12-09 真机日志）：
  // ```
  // releaseByPointer highlighted=1 engaged=true awaitingTap=true
  // dismiss result=cancel-platform       ← 用户只想点空白，却取消了网络收藏
  // ```
  // 第一次抬手进入 `_awaitingTap` 后，宿主的长按手势仍可能再送一次 release
  //（`onLongPressCancel` 也接到 `session.release()`），而 `_highlighted` /
  // `_engaged` 是上一轮按住时留下的状态 ⇒ 那次 release 按残留高亮项执行了动作。
  // 用户看到的就是"手指离开了，点空白还是有选择操作"。
  testWidgets('进入"点选一项"后再收到 release → 只收起，不执行任何动作',
      (tester) async {
    final results = <RadialActionId?>[];
    RadialActionMenuSession? session;
    var moveCalls = 0;

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: Builder(
            builder: (context) => GestureDetector(
              key: const ValueKey('probe'),
              onLongPressStart: (d) {
                session = startRadialActionMenu(
                  context: context,
                  globalPosition: d.globalPosition,
                  actions: _actions,
                  showItemLabels: true,
                );
                unawaited(session!.completed.then(results.add));
              },
              onLongPressMoveUpdate: (d) {
                moveCalls++;
                session?.updatePointer(d.globalPosition);
              },
              onLongPressUp: () => session?.release(),
              child: const SizedBox(
                width: 120,
                height: 56,
                child: ColoredBox(color: Colors.black12),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final center = tester.getCenter(find.byKey(const ValueKey('probe')));

    // 阶段 1：长按 → 抬手（不滑动）⇒ 进入"点选一项"。
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('点选一项'), findsOneWidget);
    expect(moveCalls, 0, reason: '这一轮不该有 move');

    // 阶段 2：模拟宿主把残留手势数据再喂进来 —— 先塞一个指针位置（会把
    // `_highlighted` 点亮），再送一次 `release()`。这就是真机上"点空白却执行
    // 了取消网络收藏"的复现路径。
    session!.updatePointer(center + const Offset(0, 96)); // 指向下方选项
    await tester.pump();

    // 进入点选阶段后指针不应再改变高亮：中心盘仍是"点选一项"。
    expect(find.text('点选一项'), findsOneWidget,
        reason: '点选阶段指针变化不得点亮任何选项');

    session!.release();
    await tester.pumpAndSettle();

    expect(results, hasLength(1));
    expect(results.single, isNull,
        reason: '点选阶段再收到 release 必须只收起（null），'
            '不得按残留高亮执行 cancel-platform');
    expect(find.text('点选一项'), findsNothing);
  });

  testWidgets('选项本体仍然可点（空白兜底层不得盖住选项）', (tester) async {
    final results = <RadialActionId?>[];
    final center = await _openAwaitingTap(tester, results);

    // 第一个选项在正上方、环半径 96 处。
    await tester.tapAt(center + const Offset(0, -96));
    await tester.pumpAndSettle();

    expect(results, hasLength(1));
    expect(results.single, 'local', reason: '点中选项必须执行该选项');
  });

  // ── 「按住不放」与「手指已离开」是两套判定，不能互相污染 ──────────────────
  //
  // 用户 2026-12-08 明确区分：
  // > 「在滑动时也就是**按住一直没离开屏幕**时可以正常的**全屏判定**，但是如果是
  // > **手指离开过**的长按触发后就是除了点击选项以外的空白的地方就收起」
  //
  // 所以那个"空白 = 收回"的兜底层**只能作用于点击**，绝不能干预按住拖动时的
  // 方向判定（拖动是全屏的：滑到轮盘外、滑到没有选项的方向，都要能选中最近的项）。

  testWidgets('按住拖动：滑到**没有选项的方向**仍然选中最近项（全屏判定）',
      (tester) async {
    final results = <RadialActionId?>[];
    final center = await _openAwaitingTap(tester, results);

    // 重新走一次"按住不放"的路径：这次抬手前先滑动。
    await tester.tapAt(center); // 先关掉当前轮盘
    await tester.pumpAndSettle();

    RadialActionMenuSession? session;
    late Offset probeCenter;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Center(
          child: Builder(
            builder: (context) => GestureDetector(
              key: const ValueKey('probe2'),
              onLongPressStart: (d) {
                session = startRadialActionMenu(
                  context: context,
                  globalPosition: d.globalPosition,
                  actions: _actions,
                  showItemLabels: true,
                );
                unawaited(session!.completed.then(results.add));
              },
              onLongPressMoveUpdate: (d) =>
                  session?.updatePointer(d.globalPosition),
              onLongPressUp: () => session?.release(),
              child: const SizedBox(
                width: 120,
                height: 56,
                child: ColoredBox(color: Colors.black12),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    probeCenter = tester.getCenter(find.byKey(const ValueKey('probe2')));
    results.clear();

    final gesture = await tester.startGesture(probeCenter);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    // 滑到**正右方**（没有选项占这个方向）并且滑到环外 150dp。
    await gesture.moveTo(probeCenter + const Offset(150, 0));
    await tester.pump(const Duration(milliseconds: 80));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(results, hasLength(1), reason: '按住滑动松手必须提交');
    expect(results.single, isNotNull,
        reason: '按住拖动是全屏方向判定 —— 滑到没有选项的方向也必须选中最近项，'
            '不能被"空白 = 收回"的逻辑吃掉（那个逻辑只属于抬手后的点击）');
  });
}