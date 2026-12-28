// AnimatedSegmentedControl 组件测试。
//
// 覆盖计划 19 §6.1.8 的 ①–⑧ 与 S4 补充的 ⑨–⑪；另加样式内核固定值回归
// （§6.1.2 十条），确保扩展 orientation / disabledOpacity / 语义时没有改坏
// 动效页基准的视觉与动画。手感 scope 上提在 main.dart，不在本文件覆盖。
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/animated_segmented_control.dart';

const List<AnimatedSegment<int>> _threeSegments = <AnimatedSegment<int>>[
  AnimatedSegment<int>(value: 0, label: '一档'),
  AnimatedSegment<int>(value: 1, label: '二档'),
  AnimatedSegment<int>(value: 2, label: '三档'),
];

const ValueKey<String> _controlKey = ValueKey<String>('segmented-control');

/// 测试侧保存的选中单值 + 组件回调记录。
class _SelectionController {
  _SelectionController(this.value);

  int value;
  final List<int> changes = <int>[];
}

/// 受控宿主：模拟真实调用方「组件回调 → setState → 传入新 selected」。
class _ControlHarness extends StatefulWidget {
  const _ControlHarness({
    required this.controller,
    this.segments = _threeSegments,
    this.enabled = true,
    this.orientation = Axis.horizontal,
    this.width = 320,
    this.height = 34,
    this.fontSize = 12,
    this.padding = 3,
    this.disabledOpacity = 0.5,
    this.disableAnimations = false,
    this.theme,
  });

  final _SelectionController controller;
  final List<AnimatedSegment<int>> segments;
  final bool enabled;
  final Axis orientation;
  final double width;
  final double height;
  final double fontSize;
  final double padding;
  final double disabledOpacity;
  final bool disableAnimations;
  final ThemeData? theme;

  @override
  State<_ControlHarness> createState() => _ControlHarnessState();
}

class _ControlHarnessState extends State<_ControlHarness> {
  void _handleChanged(int value) {
    widget.controller.changes.add(value);
    setState(() => widget.controller.value = value);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: widget.theme,
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: widget.disableAnimations,
              ),
              child: SizedBox(
                width: widget.width,
                child: AnimatedSegmentedControl<int>(
                  key: _controlKey,
                  segments: widget.segments,
                  selected: widget.controller.value,
                  onChanged: widget.enabled ? _handleChanged : null,
                  orientation: widget.orientation,
                  height: widget.height,
                  fontSize: widget.fontSize,
                  padding: widget.padding,
                  disabledOpacity: widget.disabledOpacity,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Rect _controlRect(WidgetTester tester) =>
    tester.getRect(find.byKey(_controlKey));

Rect _indicatorRect(WidgetTester tester) =>
    tester.getRect(find.byKey(segmentedControlIndicatorKey));

double _indicatorLeft(WidgetTester tester) =>
    _indicatorRect(tester).left - _controlRect(tester).left;

double _indicatorTop(WidgetTester tester) =>
    _indicatorRect(tester).top - _controlRect(tester).top;

/// 横排第 [index] 档滑块的左边缘（相对控件）。
double _horizontalTargetLeft(
  int index, {
  double width = 320,
  int count = 3,
  double padding = 3,
}) =>
    padding + (width - padding * 2) / count * index;

/// 竖排第 [index] 档滑块的上边缘（相对控件）。
double _verticalTargetTop(
  int index, {
  double height = 34,
  double padding = 3,
}) =>
    padding + height * index;

void main() {
  testWidgets('①渲染全部档位文字', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(_ControlHarness(controller: controller));

    expect(find.byType(AnimatedSegmentedControl<int>), findsOneWidget);
    expect(find.text('一档'), findsOneWidget);
    expect(find.text('二档'), findsOneWidget);
    expect(find.text('三档'), findsOneWidget);
    expect(_controlRect(tester).height, 34);
  });

  testWidgets('②点未选中档位 → onChanged 收到该单值', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(_ControlHarness(controller: controller));

    await tester.tap(find.text('三档'));
    await tester.pumpAndSettle();

    expect(controller.changes, <int>[2]);
    expect(controller.value, 2);
    expect(_indicatorLeft(tester), closeTo(_horizontalTargetLeft(2), 0.5));
  });

  testWidgets('③点已选中档位 → 不回调', (tester) async {
    final controller = _SelectionController(1);
    await tester.pumpWidget(_ControlHarness(controller: controller));

    await tester.tap(find.text('二档'));
    await tester.pumpAndSettle();
    // 原位置点按两次也不应产生回调。
    await tester.tap(find.text('二档'));
    await tester.pumpAndSettle();

    expect(controller.changes, isEmpty);
    expect(_indicatorLeft(tester), closeTo(_horizontalTargetLeft(1), 0.5));
  });

  testWidgets('④onChanged 为 null → 无回调 + 语义 enabled=false', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final controller = _SelectionController(0);
      await tester.pumpWidget(
        _ControlHarness(controller: controller, enabled: false),
      );

      final node = tester.getSemantics(find.text('一档'));
      expect(node.flagsCollection.isEnabled, Tristate.isFalse);
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isFalse);

      await tester.tap(find.text('二档'));
      await tester.pumpAndSettle();
      expect(controller.changes, isEmpty);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('⑤selected 变化后弹簧滑动并收敛到目标位置', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(_ControlHarness(controller: controller));
    expect(_indicatorLeft(tester), closeTo(3, 0.01));

    await tester.tap(find.text('二档'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    // 一帧后仍在途中（弹簧不是固定时长直跳），但已经离开起点。
    final mid = _indicatorLeft(tester);
    expect(mid, greaterThan(3));
    expect(mid, lessThan(_horizontalTargetLeft(1)));

    await tester.pumpAndSettle();
    expect(_indicatorLeft(tester), closeTo(_horizontalTargetLeft(1), 0.5));
  });

  testWidgets('⑥reduce-motion → 一帧到终态', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(
      _ControlHarness(controller: controller, disableAnimations: true),
    );

    await tester.tap(find.text('三档'));
    await tester.pump();

    expect(_indicatorLeft(tester), closeTo(_horizontalTargetLeft(2), 0.01));
  });

  testWidgets('⑦Axis.vertical → 点击命中与滑块几何正确', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(
      _ControlHarness(controller: controller, orientation: Axis.vertical),
    );

    expect(_controlRect(tester).height, closeTo(3 * 34 + 2 * 3, 0.01));
    final indicator = _indicatorRect(tester);
    expect(indicator.top - _controlRect(tester).top, closeTo(3, 0.01));
    expect(indicator.height, 34);
    expect(indicator.width, closeTo(320 - 2 * 3, 0.01));

    await tester.tap(find.text('二档'));
    await tester.pumpAndSettle();
    expect(controller.changes, <int>[1]);
    expect(_indicatorTop(tester), closeTo(_verticalTargetTop(1), 0.5));
  });

  testWidgets('⑧边界：空列表 → SizedBox.shrink()', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(
      _ControlHarness(controller: controller, segments: const []),
    );

    // SizedBox.shrink 的高度为 0；宽度受父 SizedBox(320) 的紧约束撑满，属既有
    // 布局契约（组件不提供 intrinsic width）。
    expect(tester.getSize(find.byKey(_controlKey)).height, 0);
    expect(find.byKey(segmentedControlIndicatorKey), findsNothing);
    expect(find.byType(Text), findsNothing);
  });

  testWidgets('⑧边界：单档位 → 滑块铺满轨道且点已选中不回调', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(
      _ControlHarness(
        controller: controller,
        segments: const <AnimatedSegment<int>>[
          AnimatedSegment<int>(value: 0, label: '唯一'),
        ],
        width: 200,
      ),
    );

    final indicator = _indicatorRect(tester);
    expect(indicator.left - _controlRect(tester).left, closeTo(3, 0.01));
    expect(indicator.width, closeTo(200 - 2 * 3, 0.01));

    await tester.tap(find.text('唯一'));
    await tester.pumpAndSettle();
    expect(controller.changes, isEmpty);
  });

  testWidgets('⑧边界：selected 不在档位中 → 回退首档', (tester) async {
    final controller = _SelectionController(99);
    await tester.pumpWidget(_ControlHarness(controller: controller));

    expect(_indicatorLeft(tester), closeTo(3, 0.01));
  });

  testWidgets('⑨竖排总高公式 + 横竖切换经 didUpdateWidget 跳终态', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(_ControlHarness(controller: controller));
    expect(_controlRect(tester).height, 34);

    // 先让横排弹簧处于中途，再切竖排（同时 selected 已变）：方向变化必须直接
    // 落到目标几何位置，不能继续滑一个横排的目标。
    await tester.tap(find.text('三档'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 24));

    await tester.pumpWidget(
      _ControlHarness(controller: controller, orientation: Axis.vertical),
    );
    await tester.pump();

    expect(_controlRect(tester).height, closeTo(3 * 34 + 2 * 3, 0.01));
    expect(_indicatorRect(tester).height, closeTo(34, 0.01));
    expect(_indicatorTop(tester), closeTo(_verticalTargetTop(2), 0.01));
  });

  testWidgets('⑨补充：档位数变化直接落位，不播弹簧', (tester) async {
    final controller = _SelectionController(2);
    await tester.pumpWidget(_ControlHarness(controller: controller));

    await tester.tap(find.text('一档'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));

    await tester.pumpWidget(
      _ControlHarness(
        controller: controller,
        segments: const <AnimatedSegment<int>>[
          AnimatedSegment<int>(value: 0, label: '一档'),
          AnimatedSegment<int>(value: 1, label: '二档'),
        ],
      ),
    );
    await tester.pump();

    expect(
      _indicatorLeft(tester),
      closeTo(_horizontalTargetLeft(0, count: 2), 0.01),
    );
  });

  testWidgets('⑩语义组：container + button/selected/label/互斥组/tap action',
      (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final controller = _SelectionController(1);
      await tester.pumpWidget(_ControlHarness(controller: controller));

      // 整组是一个语义容器节点（三个档位是它的子节点）。
      final group = tester.getSemantics(find.byKey(_controlKey));
      expect(group.childrenCount, 3);
      final groupWidget = tester.widget<Semantics>(
        find
            .descendant(
              of: find.byKey(_controlKey),
              matching: find.byType(Semantics),
            )
            .first,
      );
      expect(groupWidget.container, isTrue);

      final selected = tester.getSemantics(find.text('二档'));
      expect(selected.label, contains('二档'));
      expect(selected.flagsCollection.isButton, isTrue);
      expect(selected.flagsCollection.isSelected, Tristate.isTrue);
      expect(selected.flagsCollection.isEnabled, Tristate.isTrue);
      expect(selected.flagsCollection.isInMutuallyExclusiveGroup, isTrue);
      expect(
          selected.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

      final unselected = tester.getSemantics(find.text('一档'));
      expect(unselected.flagsCollection.isSelected, Tristate.isFalse);
      expect(unselected.flagsCollection.isInMutuallyExclusiveGroup, isTrue);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('⑪禁用默认视觉：透明度 0.5，启用时不加透明度层', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(
      _ControlHarness(controller: controller, enabled: false),
    );
    final opacityFinder = find.descendant(
      of: find.byKey(_controlKey),
      matching: find.byType(Opacity),
    );
    expect(tester.widget<Opacity>(opacityFinder.first).opacity, 0.5);

    await tester.pumpWidget(
      _ControlHarness(
        controller: controller,
        enabled: false,
        disabledOpacity: 0.3,
      ),
    );
    expect(tester.widget<Opacity>(opacityFinder.first).opacity, 0.3);

    // opacity 调到 0 时语义节点也要保留（否则读屏读不到禁用的这组选项）。
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        _ControlHarness(
          controller: controller,
          enabled: false,
          disabledOpacity: 0,
        ),
      );
      expect(tester.getSemantics(find.byKey(_controlKey)).childrenCount, 3);
    } finally {
      semantics.dispose();
    }

    await tester.pumpWidget(_ControlHarness(controller: controller));
    expect(opacityFinder, findsNothing);
  });

  testWidgets('样式内核固定值：轨道/滑块/文字保持动效页基准', (tester) async {
    final controller = _SelectionController(1);
    await tester.pumpWidget(_ControlHarness(controller: controller));

    final colors =
        Theme.of(tester.element(find.byKey(_controlKey))).colorScheme;
    final control = _controlRect(tester);
    expect(control.height, 34);

    final trackFinder = find.descendant(
      of: find.byKey(_controlKey),
      matching: find.byType(DecoratedBox),
    );
    final trackDecoration = tester
        .widget<DecoratedBox>(trackFinder.first)
        .decoration as BoxDecoration;
    expect(trackDecoration.color, colors.surfaceContainerHighest);
    expect(trackDecoration.borderRadius, BorderRadius.circular(11));
    final border = trackDecoration.border! as Border;
    expect(border.top.width, 1);
    expect(border.top.color, colors.outlineVariant);

    final indicatorDecoration = tester
        .widget<DecoratedBox>(find.byKey(segmentedControlIndicatorKey))
        .decoration as BoxDecoration;
    expect(indicatorDecoration.color, colors.primary);
    expect(indicatorDecoration.borderRadius, BorderRadius.circular(8));

    final indicator = _indicatorRect(tester);
    expect(
        indicator.left - control.left, closeTo(_horizontalTargetLeft(1), 0.01));
    expect(indicator.top - control.top, closeTo(3, 0.01));
    expect(indicator.height, 28);
    expect(indicator.width, closeTo((320 - 2 * 3) / 3, 0.01));

    final selectedText = tester.widget<Text>(find.text('二档'));
    expect(selectedText.style!.fontSize, 12);
    expect(selectedText.style!.height, 1.1);
    expect(selectedText.style!.fontWeight, FontWeight.w600);
    expect(selectedText.style!.color, colors.onPrimary);
    expect(selectedText.maxLines, 1);
    expect(selectedText.overflow, TextOverflow.ellipsis);

    final unselectedText = tester.widget<Text>(find.text('一档'));
    expect(unselectedText.style!.fontWeight, FontWeight.w500);
    expect(unselectedText.style!.color, colors.onSurfaceVariant);
  });

  testWidgets('可调尺寸参数生效：height/fontSize/padding 不被写死', (tester) async {
    final controller = _SelectionController(0);
    await tester.pumpWidget(
      _ControlHarness(
        controller: controller,
        height: 40,
        fontSize: 13,
        padding: 4,
      ),
    );

    expect(_controlRect(tester).height, 40);
    final indicator = _indicatorRect(tester);
    expect(indicator.top - _controlRect(tester).top, closeTo(4, 0.01));
    expect(indicator.height, 32);
    expect(tester.widget<Text>(find.text('一档')).style!.fontSize, 13);
  });

  testWidgets('深色主题下颜色全部取自 ColorScheme（无硬编码色）', (tester) async {
    final theme = ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: Colors.teal,
        brightness: Brightness.dark,
      ),
      useMaterial3: true,
    );
    final controller = _SelectionController(0);
    await tester.pumpWidget(
      _ControlHarness(controller: controller, theme: theme),
    );

    final colors =
        Theme.of(tester.element(find.byKey(_controlKey))).colorScheme;
    expect(colors.brightness, Brightness.dark);
    final indicatorDecoration = tester
        .widget<DecoratedBox>(find.byKey(segmentedControlIndicatorKey))
        .decoration as BoxDecoration;
    expect(indicatorDecoration.color, colors.primary);
    final trackFinder = find.descendant(
      of: find.byKey(_controlKey),
      matching: find.byType(DecoratedBox),
    );
    final trackDecoration = tester
        .widget<DecoratedBox>(trackFinder.first)
        .decoration as BoxDecoration;
    expect(trackDecoration.color, colors.surfaceContainerHighest);
  });
}
