// 轮盘「滑动选择」链路测试（2026-12-08）。
//
// 背景（真实事故）：详情页长按收藏弹出了轮盘，但**滑不动、也松不了手**。
// 根因是长按识别器赢下手势竞技场后，后续 move/up 只发给该识别器，不再
// hit-test 到轮盘所在的 Overlay —— 轮盘内部再挂 `Listener` 也收不到。
// 修法：由长按识别器自己把 move/up 转发给轮盘会话
//（`OnlineComicIconAction.onLongPressMove/onLongPressUp`）。
//
// 本文件用**和详情页相同的三段式接线**（start → move → up）来锁住这个行为，
// 不能只测 `session` 直调 —— 那样测不出手势转发这一层。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/radial_action_menu.dart';
import 'package:picakeep/pages/online_comic/online_comic_page_components.dart';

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

/// 宿主：与详情页同构——`OnlineComicIconAction` 三段长按接同一个会话。
class _Harness extends StatefulWidget {
  const _Harness({required this.results});

  final List<RadialActionId?> results;

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  RadialActionMenuSession? _session;

  void _start(Offset globalPosition) {
    final session = startRadialActionMenu(
      context: context,
      globalPosition: globalPosition,
      actions: _actions,
      showItemLabels: true,
    );
    _session = session;
    unawaited(session.completed.then<void>((id) {
      if (identical(_session, session)) _session = null;
      widget.results.add(id);
    }));
  }

  void _move(Offset globalPosition) => _session?.updatePointer(globalPosition);

  void _up() {
    final session = _session;
    if (session == null) return;
    _session = null;
    session.release();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: SizedBox(
          width: 120,
          child: OnlineComicIconAction(
            key: const ValueKey('fav'),
            icon: Icons.bookmark_border,
            label: '收藏',
            onTap: () {},
            onLongPressAt: _start,
            onLongPressMove: _move,
            onLongPressUp: _up,
          ),
        ),
      ),
    );
  }
}

void main() {
  testWidgets('向上滑动后再抬手 → 选中「收藏到本地」', (tester) async {
    final results = <RadialActionId?>[];
    await tester.pumpWidget(MaterialApp(home: _Harness(results: results)));
    await tester.pumpAndSettle();

    final center = tester.getCenter(find.byKey(const ValueKey('fav')));

    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();
    expect(find.text('收藏到本地'), findsWidgets, reason: '轮盘必须已经弹出');

    // 轮盘第一项在正上方；滑出 110dp 越过 24dp 位移阈值。
    await gesture.moveTo(center - const Offset(0, 110));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(results, hasLength(1),
        reason: '抬手必须提交 —— 这正是"滑不动/松不了手"事故的回归点');
    expect(results.single, 'local', reason: '向上滑应选中正上方的「收藏到本地」');
  });

  testWidgets('向下滑动后再抬手 → 选中「取消网络收藏」', (tester) async {
    final results = <RadialActionId?>[];
    await tester.pumpWidget(MaterialApp(home: _Harness(results: results)));
    await tester.pumpAndSettle();

    final center = tester.getCenter(find.byKey(const ValueKey('fav')));
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    await gesture.moveTo(center + const Offset(0, 110));
    await tester.pump(const Duration(milliseconds: 60));
    await gesture.up();
    await tester.pumpAndSettle();

    expect(results.single, 'cancel', reason: '方向式选择：向下对应第二项');
  });

  testWidgets('弹出后不滑动直接抬手 → 保持打开，转点击选择', (tester) async {
    final results = <RadialActionId?>[];
    await tester.pumpWidget(MaterialApp(home: _Harness(results: results)));
    await tester.pumpAndSettle();

    final center = tester.getCenter(find.byKey(const ValueKey('fav')));
    final gesture = await tester.startGesture(center);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pumpAndSettle();

    await gesture.up();
    await tester.pumpAndSettle();

    expect(results, isEmpty, reason: '没滑动就抬手不该提交，轮盘应保持打开');
    expect(find.text('收藏到本地'), findsWidgets, reason: '轮盘仍然开着');

    await tester.tap(find.text('收藏到本地').first);
    await tester.pumpAndSettle();
    expect(results, ['local'], reason: '点击选择必须生效');
  });
}