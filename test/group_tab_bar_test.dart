import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/semantics.dart' show SemanticsHandle, SemanticsNode;
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/group_tab_bar.dart';

// ─────────────────────────────────────────────────────────────────────────────
// 分组页签条 `GroupTabBar` 的契约测试。
//
// 守三条对外契约：
//
// 1. **两态几何逐像素一致**：常规态（browse）与选目标态（pick）下，同一枚页签的
//    x / width 必须完全相同。这是"宽度唯一真相"（页签宽只由 `_tabWidthOf` 算）
//    的可观测形式；切换状态时分组条若整体跳一下，就是这条被破坏了。
// 2. **宽度口径**：页签宽 = 文字宽 + 32（左右各 16）、首枚 left = 16、组间距 0。
//    用独立 `TextPainter` 复算一遍，防止组件内部改成"按容器内边距二次计算"。
// 3. **语义与回调**：读屏拿到的是「组名 + button + selected」（弃用 `TabBar` 不能
//    连带丢语义）；点击回传的是**稳定 id**，与排列顺序无关。
//
// ## ⚠ 这些用例为什么几乎不用 `pumpAndSettle`
//
// `pick` 且 `targetId == null` 时组件跑的是**永续**呼吸动画
// （`AnimationController.repeat(reverse: true)`），永远到不了静止，
// `pumpAndSettle` 会空转到超时失败。这类状态一律用 `pump(Duration)` 手动推进。
// 只有「已选目标 / 已回常规态」的状态才允许 settle。
// ─────────────────────────────────────────────────────────────────────────────

/// 固定测试数据：三个 2 字组名。
///
/// 刻意都用短名：2 倍字号下三枚页签总宽（约 296）仍小于 390，不会触发横向滚动。
/// 一旦滚动，"两态 x 相同"的判据会被滚动偏移污染，测的就不是宽度算法了。
const List<GroupTabBarItem> _groups = <GroupTabBarItem>[
  GroupTabBarItem(id: 'g-default', label: '默认'),
  GroupTabBarItem(id: 'g-jm', label: '禁漫'),
  GroupTabBarItem(id: 'g-zj', label: '自建'),
];

/// 宽度口径用例的数据：多一枚长组名，检验"长文字也按文字宽 + 32 走"。
const List<GroupTabBarItem> _groupsWithLongLabel = <GroupTabBarItem>[
  GroupTabBarItem(id: 'g-default', label: '默认'),
  GroupTabBarItem(id: 'g-jm', label: '禁漫'),
  GroupTabBarItem(id: 'g-zj', label: '自建'),
  GroupTabBarItem(id: 'g-eh', label: 'E-Hentai'),
];

const String _defaultId = 'g-default';
const String _jmId = 'g-jm';
const String _zjId = 'g-zj';

/// 画布 390×844（与预览、真机同口径），逻辑像素 1:1。
const Size _surface = Size(390, 844);

/// 呼吸框描边宽（组件私有 `_kFrameBorderWidth`）；测试靠它识别呼吸框。
const double _frameBorderWidth = 1.4;

/// 呼吸区间中点 `(0.25 + 0.60) / 2`，即无障碍降级的定格值。
const double _breathMidAlpha = 0.425;

/// 组装被测页面。
///
/// `MediaQuery` 必须包在 `MaterialApp` **里面**：`MaterialApp` 会从 view 自造一份
/// MediaQuery，套在外面会被它覆盖掉（字号与 disableAnimations 都会失效）。
Widget _app({
  required GroupTabBarMode mode,
  String? selectedId = _defaultId,
  String? targetId,
  String? originId,
  ValueChanged<String>? onSelected,
  List<GroupTabBarItem> groups = _groups,
  double textScale = 1,
  bool disableAnimations = false,
}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    home: MediaQuery(
      data: MediaQueryData(
        size: _surface,
        textScaler: TextScaler.linear(textScale),
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: GroupTabBar(
            groups: groups,
            selectedId: selectedId,
            mode: mode,
            onSelected: onSelected ?? (String _) {},
            targetId: targetId,
            originId: originId,
          ),
        ),
      ),
    ),
  );
}

/// pump 首帧 + 一帧 16ms（让首帧 `ensureVisible` 的 post-frame 回调落地）。
///
/// `pick` 且未选目标时**不能**换成 `pumpAndSettle`（见文件头 ⚠）。
Future<void> _pumpBar(WidgetTester tester, Widget widget) async {
  await tester.pumpWidget(widget);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

/// 取某枚页签的测量矩形（组件对外暴露的测量锚点）。
Rect _tabRect(WidgetTester tester, String id) =>
    tester.getRect(find.byKey(GroupTabBar.tabKeyFor(id)));

/// 呼吸框的 finder：本组件里唯一一条宽 1.4 的描边。
Finder _frameFinder(String id) => find.descendant(
      of: find.byKey(GroupTabBar.tabKeyFor(id)),
      matching: find.byWidgetPredicate((Widget widget) {
        if (widget is! DecoratedBox) return false;
        final Decoration decoration = widget.decoration;
        if (decoration is! BoxDecoration) return false;
        final BoxBorder? border = decoration.border;
        return border is Border && border.top.width == _frameBorderWidth;
      }),
    );

/// 读呼吸框描边当前的不透明度（0..1）。
///
/// 相位是组件私有状态，但描边颜色是真实渲染数据 —— 这是"呼吸到底有没有在动"
/// 唯一能稳定观测的量。
double _frameAlpha(WidgetTester tester, String id) {
  final Finder finder = _frameFinder(id);
  expect(finder, findsOneWidget, reason: '选目标态每枚页签应恰好有一个呼吸框');
  final DecoratedBox box = tester.widget<DecoratedBox>(finder);
  final BoxDecoration decoration = box.decoration as BoxDecoration;
  final Border border = decoration.border! as Border;
  return border.top.color.a;
}

void main() {
  testWidgets('选目标时 Tab 可移动焦点，Enter 和空格回传对应组 ID', (tester) async {
    final selected = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: GroupTabBar(
          groups: _groups,
          selectedId: null,
          mode: GroupTabBarMode.pick,
          onSelected: selected.add,
        ),
      ),
    ));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(selected, [_groups[0].id, _groups[1].id]);
  });

  /// 固定画布 390×844，避免默认 800×600 与真实手机差异过大。
  void useMobileSurface(WidgetTester tester) {
    tester.view.physicalSize = _surface;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  // ── 1. 两态几何一致（核心契约）───────────────────────────────────────────
  testWidgets('两态页签几何逐像素一致（1.0 与 2.0 倍字号）', (tester) async {
    useMobileSurface(tester);

    Future<Map<String, Rect>> measure({
      required GroupTabBarMode mode,
      required double textScale,
    }) async {
      await _pumpBar(
        tester,
        _app(
          mode: mode,
          textScale: textScale,
          selectedId: _defaultId,
          // 选目标态的"原分组"取与常规态"当前分组"相同的 id：两态自动滚入视野的
          // 目标因此相同，排除滚动偏移造成的假差异。
          originId: _defaultId,
        ),
      );
      return <String, Rect>{
        for (final GroupTabBarItem group in _groups)
          group.id: _tabRect(tester, group.id),
      };
    }

    for (final double textScale in <double>[1, 2]) {
      final Map<String, Rect> browse = await measure(
        mode: GroupTabBarMode.browse,
        textScale: textScale,
      );
      final Map<String, Rect> pick = await measure(
        mode: GroupTabBarMode.pick,
        textScale: textScale,
      );

      for (final GroupTabBarItem group in _groups) {
        final Rect a = browse[group.id]!;
        final Rect b = pick[group.id]!;
        expect(
          b.left - a.left,
          closeTo(0, 0.001),
          reason: '字号 $textScale 下「${group.label}」两态 Δx 必须为 0，'
              '否则切换状态时整条会横移（browse=${a.left} pick=${b.left}）',
        );
        expect(
          b.width - a.width,
          closeTo(0, 0.001),
          reason: '字号 $textScale 下「${group.label}」两态 Δw 必须为 0，'
              '否则切换状态时页签会变宽/变窄'
              '（browse=${a.width} pick=${b.width}）',
        );
      }
      expect(tester.takeException(), isNull);
    }
  });

  // ── 2. 宽度口径 ──────────────────────────────────────────────────────────
  testWidgets('页签宽 = 文字宽 + 32，首枚 left = 16，相邻间距 0', (tester) async {
    useMobileSurface(tester);
    await _pumpBar(
      tester,
      _app(
        mode: GroupTabBarMode.browse,
        groups: _groupsWithLongLabel,
        selectedId: _defaultId,
      ),
    );

    final List<Rect> rects = <Rect>[
      for (final GroupTabBarItem group in _groupsWithLongLabel)
        _tabRect(tester, group.id),
    ];

    // 首枚页签贴着容器左内边距；末枚不越界（总宽 370 < 390，不该滚动）。
    expect(rects.first.left, closeTo(kGroupTabBarHorizontalPadding, 0.01));
    expect(rects.last.right, lessThanOrEqualTo(_surface.width));

    // 相邻页签间距 = 0：组间距靠页签自身的 16 内边距提供，不另加 gap。
    for (var index = 1; index < rects.length; index++) {
      expect(
        rects[index].left - rects[index - 1].right,
        closeTo(0, 0.01),
        reason: '第 $index 与第 ${index - 1} 枚页签之间不该有额外间距',
      );
    }

    // 用独立 TextPainter 复算"文字宽 + 32"，容差 1px。
    for (var index = 0; index < _groupsWithLongLabel.length; index++) {
      final GroupTabBarItem group = _groupsWithLongLabel[index];
      final Finder labelFinder = find.descendant(
        of: find.byKey(GroupTabBar.tabKeyFor(group.id)),
        matching: find.byType(Text),
      );
      expect(labelFinder, findsOneWidget);
      final Text label = tester.widget<Text>(labelFinder);
      final TextPainter painter = TextPainter(
        text: TextSpan(text: label.data, style: label.style),
        textDirection: TextDirection.ltr,
        // `TextScaler.linear` 是 `const factory`，参数是字面量 1，可以常量折叠。
        // （上面的 `TextPainter` 本身不能 const：`label.data` / `label.style`
        // 都是运行时取值。）
        textScaler: const TextScaler.linear(1),
        maxLines: 1,
      )..layout();
      final double expected = painter.width + kGroupTabLabelPadding * 2;
      painter.dispose();
      expect(
        rects[index].width,
        closeTo(expected, 1),
        reason: '「${group.label}」页签宽应等于文字宽 + 32'
            '（实测 ${rects[index].width}，期望 $expected）',
      );
      // 页签高固定 42。
      expect(rects[index].height, closeTo(kGroupTabBarHeight, 0.01));
    }
  });

  // ── 3. 语义 ──────────────────────────────────────────────────────────────
  testWidgets('语义：组名 + button + selected，两态都不丢读屏语义', (tester) async {
    useMobileSurface(tester);
    // 必须在测试体内显式 dispose：`addTearDown` 排在框架的
    // `_verifySemanticsHandlesWereDisposed` 之后，用它会被判为"句柄泄漏"。
    final SemanticsHandle semantics = tester.ensureSemantics();

    // 常规态。
    await _pumpBar(
      tester,
      _app(mode: GroupTabBarMode.browse, selectedId: _jmId),
    );

    final SemanticsNode selected =
        tester.getSemantics(find.byKey(GroupTabBar.tabKeyFor(_jmId)));
    expect(selected.label, '禁漫', reason: '读屏念的必须是组名，不是空标签');
    expect(selected.flagsCollection.isButton, isTrue);
    expect(
      selected.flagsCollection.isSelected,
      Tristate.isTrue,
      reason: '当前分组必须带 selected 语义',
    );
    expect(
      selected.getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
      reason: '读屏要能触发"切组"这个动作',
    );

    final SemanticsNode unselected =
        tester.getSemantics(find.byKey(GroupTabBar.tabKeyFor(_defaultId)));
    expect(unselected.label, '默认');
    expect(unselected.flagsCollection.isButton, isTrue);
    expect(
      unselected.flagsCollection.isSelected,
      Tristate.isFalse,
      reason: 'hasSelectedState 必须存在且为 false，读屏才会念"未选中"',
    );

    // 选目标态：弃用 TabBar 后不能只剩手势、没有语义。
    await _pumpBar(
      tester,
      _app(
        mode: GroupTabBarMode.pick,
        selectedId: _defaultId,
        targetId: _jmId,
        originId: _defaultId,
      ),
    );
    final SemanticsNode target =
        tester.getSemantics(find.byKey(GroupTabBar.tabKeyFor(_jmId)));
    expect(target.label, '禁漫');
    expect(target.flagsCollection.isButton, isTrue);
    expect(target.flagsCollection.isSelected, Tristate.isTrue);
    expect(
      target.getSemanticsData().hasAction(SemanticsAction.tap),
      isTrue,
      reason: '选目标态点页签 = 选目标，语义上必须有 tap 动作',
    );

    final SemanticsNode other =
        tester.getSemantics(find.byKey(GroupTabBar.tabKeyFor(_zjId)));
    expect(other.label, '自建');
    expect(other.flagsCollection.isSelected, Tristate.isFalse);

    semantics.dispose();
  });

  // ── 4. 点击回传稳定 id（不是下标）──────────────────────────────────────────
  testWidgets('点击回传稳定 id，组顺序颠倒也不漂移', (tester) async {
    useMobileSurface(tester);
    final List<String> received = <String>[];

    // 顺序 A：默认 / 禁漫 / 自建 —— 点第 3 枚。
    await _pumpBar(
      tester,
      _app(
        mode: GroupTabBarMode.browse,
        selectedId: _defaultId,
        onSelected: received.add,
      ),
    );
    await tester.tap(find.byKey(GroupTabBar.tabKeyFor(_zjId)));
    await tester.pumpAndSettle(); // 常规态只有有限长度的涟漪动画
    expect(received, <String>[_zjId], reason: '回传的必须是 id，不是下标 2');

    // 顺序 B：同一批组整体颠倒 —— 点"同一个 id"（此时它是第 1 枚）。
    received.clear();
    await _pumpBar(
      tester,
      _app(
        mode: GroupTabBarMode.browse,
        selectedId: _defaultId,
        groups: _groups.reversed.toList(),
        onSelected: received.add,
      ),
    );
    await tester.tap(find.byKey(GroupTabBar.tabKeyFor(_zjId)));
    await tester.pumpAndSettle();
    expect(
      received,
      <String>[_zjId],
      reason: '组顺序变化后点同一个 id 仍须回传该 id；若用下标会得到别的组',
    );

    // 点当前已选中的页签不下发回调（避免上层白跑一遍"切组 → 重建 pager"）。
    received.clear();
    await tester.tap(find.byKey(GroupTabBar.tabKeyFor(_defaultId)));
    await tester.pumpAndSettle();
    expect(received, isEmpty);
  });

  // ── 5. 无障碍降级 ────────────────────────────────────────────────────────
  testWidgets('关闭动画时选目标态不启动 ticker，描边定格在呼吸区间中点', (tester) async {
    useMobileSurface(tester);

    await _pumpBar(
      tester,
      _app(
        mode: GroupTabBarMode.pick,
        selectedId: _defaultId,
        originId: _defaultId,
        disableAnimations: true,
      ),
    );

    // 各推 2 秒：若降级失效（ticker 仍在跑），相位会走完一个多周期，两次采样必然
    // 不同；降级生效则两次完全相同。
    await tester.pump(const Duration(seconds: 2));
    final double first = _frameAlpha(tester, _jmId);
    await tester.pump(const Duration(seconds: 2));
    final double second = _frameAlpha(tester, _jmId);

    expect(
      second,
      closeTo(first, 1e-6),
      reason: 'disableAnimations 下描边不该继续变化'
          '（first=$first second=$second）',
    );
    expect(
      first,
      closeTo(_breathMidAlpha, 0.01),
      reason: '降级应定格在区间中点，而不是跳到最淡（0.25）或最浓（0.60）',
    );
    expect(
      tester.binding.transientCallbackCount,
      0,
      reason: '降级后不该还有 ticker 在跑',
    );
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '降级后不该再持续排帧（没有永续动画）',
    );
    expect(tester.takeException(), isNull);
  });

  // ── 6. 永续动画 + 一键停止 ───────────────────────────────────────────────
  testWidgets('呼吸态是永续动画：持续排帧，选中目标后立即停止', (tester) async {
    useMobileSurface(tester);

    await _pumpBar(
      tester,
      _app(
        mode: GroupTabBarMode.pick,
        selectedId: _defaultId,
        originId: _defaultId,
      ),
    );

    // 这条同时解释了「为什么该状态必须禁用 pumpAndSettle」：动画在跑 ⇒ 永远有新帧。
    expect(
      tester.binding.hasScheduledFrame,
      isTrue,
      reason: 'pick 且未选目标时呼吸动画应在跑（这也是 pumpAndSettle 会超时的原因）',
    );

    // 相位从 0 起：t≈0 → 下界；+650ms → 中点；再 +650ms → 上界。
    // 容差取 0.02：`_pumpBar` 结束时已过约 16ms，相位不是精确的 0 / 0.5 / 1。
    final double atStart = _frameAlpha(tester, _jmId);
    expect(atStart, closeTo(kGroupTabBarBreathMinAlpha, 0.02));
    await tester.pump(const Duration(milliseconds: 650));
    final double atHalf = _frameAlpha(tester, _jmId);
    expect(atHalf, closeTo(_breathMidAlpha, 0.02));
    expect(atHalf, greaterThan(atStart), reason: '描边应变亮（确实在呼吸）');
    await tester.pump(const Duration(milliseconds: 650));
    expect(
      _frameAlpha(tester, _jmId),
      closeTo(kGroupTabBarBreathMaxAlpha, 0.02),
    );

    // 一键停止：选定目标后所有呼吸立即停止，且不再排帧。
    await tester.pumpWidget(
      _app(
        mode: GroupTabBarMode.pick,
        selectedId: _defaultId,
        originId: _defaultId,
        targetId: _jmId,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(
      _frameAlpha(tester, _jmId),
      closeTo(1, 1e-6),
      reason: '目标组的框应常驻高亮（1.0），不参与呼吸',
    );
    expect(
      _frameAlpha(tester, _zjId),
      closeTo(kGroupTabBarBreathMinAlpha, 1e-6),
      reason: '其余组的框停在呼吸下界（安静但不消失）',
    );
    expect(
      tester.binding.hasScheduledFrame,
      isFalse,
      reason: '选定目标后不该再有永续动画',
    );
    expect(tester.takeException(), isNull);
  });
}
