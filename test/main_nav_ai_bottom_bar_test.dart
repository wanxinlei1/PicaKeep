/// AI 根页底栏折叠与过渡动画的定向测试（111 计划 §3「手机 AI 根页底栏」、
/// §4 步骤 3、§5 导航验收段）。
///
/// ## 断言口径
/// 用户明确「参考样式始终以预览文件为准」，所以动画参数只对照
/// `test/ui_preview/ai_chat/preview.dart` 的定稿实现：
/// * 反向收起 1200ms `easeInOutCubic`、正向升起 240ms `easeOutCubic`
///   （`preview.dart:67-71,198-213`）；
/// * 跟手 -8px 起步、行程分母 76、松手按 0.24 吸附
///   （`preview.dart:233-263`）；
/// * 裁剪照 `ClipRect + Align(heightFactor)`（`preview.dart:284-294`）。
///
/// 断言几何（底栏容器 `getTopLeft`、页面底边 `getRect`）+ `hitTestable()`，
/// 不只看「widget 存在」。标题胶囊的显隐由 A 组消息区负责，本文件只测导航壳
/// 的底栏部分（「下滑标题出现」不在 B 范围内，见回写）。
///
/// 为什么直接 pump [NaviPane] 而不是整页 `MainPage`：`MainPage` 会初始化导航
/// key、StateController、账号与网络底座，在 widget 测试里不可隔离；底栏折叠
/// 完全由 [NaviPane] + 导航桥决定（同 `test/main_nav_ai_bridge_test.dart`）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/foundation/state_controller.dart';

/// 与 `MainPage._tabs` 一致的五项声明（顺序 / 文案一致）。
final List<PaneItemEntry> _paneItems = <PaneItemEntry>[
  PaneItemEntry(
    label: '我',
    icon: Icons.person_outline,
    activeIcon: Icons.person,
  ),
  PaneItemEntry(
    label: 'AI',
    icon: Icons.smart_toy_outlined,
    activeIcon: Icons.smart_toy,
  ),
  PaneItemEntry(
    label: '收藏',
    icon: Icons.local_activity_outlined,
    activeIcon: Icons.local_activity,
  ),
  PaneItemEntry(
    label: '探索',
    icon: Icons.explore_outlined,
    activeIcon: Icons.explore,
  ),
  PaneItemEntry(
    label: '服务信息',
    icon: Icons.router_outlined,
    activeIcon: Icons.router,
  ),
];

/// AI 在 `_paneItems` 里的下标（与正式 `MainPage` 开启 AI 后一致）。
const int _aiIndex = 1;

const Size _phoneSize = Size(390, 844);

const double _statusBarHeight = 24.0;

/// 手机窄屏底栏高度（`_kBottomBarHeight`；测试 MediaQuery 的
/// `padding.bottom == 0`，所以 `bottomBarHeight` 也是 58）。
const double _bottomBarHeight = 58.0;

const ValueKey<String> _bottomBarKey = ValueKey('navi-bottom-bar');

const ValueKey<String> _pageBottomKey = ValueKey('page-bottom');

/// 底栏完全露出时容器顶边（屏幕高 - 底栏高）。
final double _shownBarTop = _phoneSize.height - _bottomBarHeight;

/// 导航桥 + 可驱动的选中态 / AI 态夹具。
///
/// 用 `ValueNotifier` 模拟正式 `MainPage._activeTab` 与 `_isAiActive`：桥的
/// 读值必须是闭包实时的（111 §4.1 冻结契约），所以必须能在这里改值。
class _Harness {
  _Harness() {
    bridge = AiMainNavBridge.create(
      activeIndex: () => activeIndex.value,
      tabs: () => _paneItems,
      isAiActive: () => aiActive.value,
      selectTab: _select,
      onOnlineSearch: () {},
      onSearch: () {},
      onSettings: () {},
    );
    StateController.put(bridge);
  }

  final ValueNotifier<int> activeIndex = ValueNotifier<int>(0);

  final ValueNotifier<bool> aiActive = ValueNotifier<bool>(false);

  late final AiMainNavBridge bridge;

  /// 导航壳 `onPageChange`（用户点底栏）触发的切页记录。
  final List<int> tapped = <int>[];

  void dispose() {
    bridge.dispose();
    activeIndex.dispose();
    aiActive.dispose();
  }

  /// 导航壳点底栏 → 正式链路会再走一次 `_selectMainTab`。
  void onPageChangeFromShell(int index) {
    tapped.add(index);
    _select(index);
  }

  /// 模拟 `MainPage._selectMainTab`：更新真源后调桥的导航变化通知点。
  void _select(int index) {
    if (index == activeIndex.value) return;
    activeIndex.value = index;
    aiActive.value = index == _aiIndex;
    bridge.update();
  }
}

Widget _paneWidget({
  required NaviObserver observer,
  void Function(int index)? onPageChange,
  double keyboardInset = 0,
}) {
  return MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(
        size: _phoneSize,
        padding: const EdgeInsets.only(top: _statusBarHeight),
        viewInsets: EdgeInsets.only(bottom: keyboardInset),
      ),
      child: NaviPane(
        observer: observer,
        paneItems: _paneItems,
        paneActions: const <PaneActionEntry>[],
        onPageChange: onPageChange,
        pageBuilder: (index) => Stack(
          fit: StackFit.expand,
          children: [
            // 页面底部标记：它的底边 == 导航壳给内容区预留的底边，用来断言
            // 底栏折叠时内容区确实延伸到原底栏区域。
            Align(
              alignment: Alignment.bottomCenter,
              child: Container(
                key: _pageBottomKey,
                height: 4,
                color: Colors.red,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

Future<_Harness> _pumpPane(
  WidgetTester tester, {
  required bool aiActive,
  int activeIndex = 0,
}) async {
  tester.view.physicalSize = _phoneSize;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final harness = _Harness();
  harness.activeIndex.value = activeIndex;
  harness.aiActive.value = aiActive;
  addTearDown(harness.dispose);

  await tester.pumpWidget(_paneWidget(
    observer: NaviObserver(),
    onPageChange: harness.onPageChangeFromShell,
  ));
  await tester.pumpAndSettle();
  return harness;
}

Future<void> _pumpWithoutBridge(
  WidgetTester tester, {
  double keyboardInset = 0,
}) async {
  tester.view.physicalSize = _phoneSize;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(_paneWidget(
    observer: NaviObserver(),
    keyboardInset: keyboardInset,
  ));
  await tester.pumpAndSettle();
}

Finder get _bottomBarFinder => find.byKey(_bottomBarKey);

double _barTop(WidgetTester tester) =>
    tester.getTopLeft(_bottomBarFinder).dy;

double _pageBottom(WidgetTester tester) =>
    tester.getRect(find.byKey(_pageBottomKey)).bottom;

void main() {
  test('128：AI 小导航排除广场，服务信息回传原下标，动态变化后不越界', () {
    final entries = [..._paneItems]..insert(4, PaneItemEntry(
        label: '广场', icon: Icons.public_outlined,
        activeIcon: Icons.public, visibleInAi: false));
    int? selected;
    final bridge = AiMainNavBridge.create(
      activeIndex: () => 1,
      tabs: () => entries,
      isAiActive: () => true,
      selectTab: (index) => selected = index,
      onOnlineSearch: () {},
      onSearch: () {},
      onSettings: () {},
    );
    addTearDown(bridge.dispose);
    final compact = bridge.compactTabs;
    expect(compact.tabs, _paneItems);
    expect(compact.activeIndex, 1);
    compact.onTap(3);
    expect(selected, 3);
    compact.onTap(4);
    expect(selected, 5);
    // 动态移除尾项后复用旧 onTap 不越界且按实时列表映射。
    entries.removeLast();
    selected = null;
    compact.onTap(4);
    expect(selected, isNull);
    compact.onTap(3);
    expect(selected, 3);
  });

  testWidgets('128：服务信息停在末位，动态显示广场时不被旧入口数量截断',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = _phoneSize;
    addTearDown(tester.view.reset);
    final harness = _Harness();
    addTearDown(harness.dispose);
    final observer = NaviObserver();
    Future<void> render(List<PaneItemEntry> items) async {
      await tester.pumpWidget(MaterialApp(home: NaviPane(
        observer: observer,
        paneItems: items,
        paneActions: const [],
        pageBuilder: (i) => Text('page $i'),
      )));
      await tester.pumpAndSettle();
    }
    harness.activeIndex.value = 4;
    await render(_paneItems);
    harness.activeIndex.value = 5;
    harness.bridge.update();
    await render([..._paneItems]..insert(4, PaneItemEntry(
        label: '广场', icon: Icons.public_outlined, activeIcon: Icons.public)));
    expect(find.text('page 5'), findsOneWidget);
    expect(find.byIcon(Icons.router).hitTestable(), findsWidgets);
  });

  testWidgets('128：六入口 320dp + 2 倍字号，合并后只隐藏另一项，重按单独回调',
      (tester) async {
    const size = Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final entries = [..._paneItems]..insert(4, PaneItemEntry(
        label: '广场', icon: Icons.public_outlined,
        activeIcon: Icons.public, visibleInAi: false));
    final observer = NaviObserver();
    final events = <int>[];
    Future<void> render(int? hidden) async {
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(size: size, textScaler: TextScaler.linear(2)),
          child: NaviPane(
            observer: observer,
            paneItems: entries,
            paneActions: const [],
            pageBuilder: (i) => Center(child: Text('page $i')),
            hiddenBottomPage: hidden,
            onPageChange: events.add,
            onBottomReselect: (i) => events.add(-i),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }
    await render(null);
    for (final item in entries) {
      expect(find.byTooltip(item.label), findsOneWidget);
    }
    await tester.tap(find.byIcon(Icons.public_outlined).hitTestable().first);
    await tester.pumpAndSettle();
    await render(3);
    expect(find.byTooltip('探索'), findsNothing);
    expect(find.byTooltip('广场'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.public).hitTestable().first);
    await tester.tap(find.byIcon(Icons.router_outlined).hitTestable().first);
    await tester.pumpAndSettle();
    expect(events, [4, -4, 5]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI 根页默认收起：无底栏、内容延伸到原底栏区域、不拦截触摸',
      (tester) async {
    final harness = await _pumpPane(
      tester,
      aiActive: true,
      activeIndex: _aiIndex,
    );

    expect(_bottomBarFinder, findsNothing, reason: '进 AI 默认无底栏占位');
    expect(_pageBottom(tester), closeTo(_phoneSize.height, 0.01),
        reason: '底栏收起时内容区应延伸到原底栏区域');
    expect(find.byIcon(Icons.smart_toy).hitTestable(), findsNothing,
        reason: '底栏完全收起时 Tab 不可见也不可点');

    // 原底栏区域（屏幕底部 30px）点击：不应被底栏拦截，也不该触发切页。
    await tester.tapAt(Offset(_phoneSize.width / 2, _phoneSize.height - 20));
    await tester.pump();
    expect(harness.tapped, isEmpty, reason: '完全收起后不得拦截内容区触摸');
    expect(harness.activeIndex.value, _aiIndex);
    expect(tester.takeException(), isNull);
  });

  testWidgets('非 AI 页：底栏几何与旧行为一致，底栏拖拽 API 不生效', (tester) async {
    final harness = await _pumpPane(tester, aiActive: false, activeIndex: 0);

    expect(_bottomBarFinder, findsOneWidget);
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01));
    expect(_pageBottom(tester), closeTo(_shownBarTop, 0.01));
    expect(find.byIcon(Icons.person).hitTestable(), findsWidgets,
        reason: '选中的「我」Tab 应可命中');

    // 非 AI 页底栏常驻：拖拽 API 不应把它拉走，内容预留也不变。
    harness.bridge.beginBottomBarDrag();
    harness.bridge.updateBottomBarDrag(-60);
    await tester.pump();
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01),
        reason: '非 AI 页不接受底栏折叠手势');
    expect(_pageBottom(tester), closeTo(_shownBarTop, 0.01));

    harness.bridge.endBottomBarDrag();
    await tester.pumpAndSettle();
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('无桥（独立预览 / 只挂 NaviPane）：底栏与内容预留保持旧行为',
      (tester) async {
    await _pumpWithoutBridge(tester);

    expect(_bottomBarFinder, findsOneWidget);
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01));
    expect(_pageBottom(tester), closeTo(_shownBarTop, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI 页上滑跟手：松手前已有可测位移，松手后 240ms 补齐', (tester) async {
    final harness = await _pumpPane(
      tester,
      aiActive: true,
      activeIndex: _aiIndex,
    );
    expect(_bottomBarFinder, findsNothing);

    harness.bridge.beginBottomBarDrag();
    harness.bridge.updateBottomBarDrag(-38);
    await tester.pump();
    expect(_bottomBarFinder, findsOneWidget,
        reason: '手指没松开，底栏就应按跟手进度先露出一部分');
    final firstTop = _barTop(tester);
    expect(firstTop,
        closeTo(_phoneSize.height - 38 / 76 * _bottomBarHeight, 0.5),
        reason: '跟手位移 = -38/76 的行程');
    expect(_pageBottom(tester),
        closeTo(_phoneSize.height - 38 / 76 * _bottomBarHeight, 0.5),
        reason: '内容区底部预留必须跟随实际呈现高度');

    harness.bridge.updateBottomBarDrag(-16);
    await tester.pump();
    final secondTop = _barTop(tester);
    expect(secondTop, lessThan(firstTop),
        reason: '继续上滑，底栏应继续升起（松手前已有连续位移）');
    expect(find.byIcon(Icons.smart_toy).hitTestable(), findsWidgets,
        reason: '跟手露出足够高度后，选中的 AI Tab 应可点');

    harness.bridge.endBottomBarDrag();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    final midTop = _barTop(tester);
    expect(midTop, lessThan(secondTop),
        reason: '松手后应继续缓动补齐（240ms easeOutCubic）');
    await tester.pumpAndSettle();
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01));
    expect(_pageBottom(tester), closeTo(_shownBarTop, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('松手低于 0.24 吸附收起（1200ms 非线性）', (tester) async {
    // 15/76 ≈ 0.197 < 0.24 ⇒ 收起。
    final harness = await _pumpPane(
      tester,
      aiActive: true,
      activeIndex: _aiIndex,
    );
    harness.bridge.beginBottomBarDrag();
    harness.bridge.updateBottomBarDrag(-15);
    await tester.pump();
    expect(_bottomBarFinder, findsOneWidget);
    harness.bridge.endBottomBarDrag();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(_bottomBarFinder, findsOneWidget,
        reason: '1200ms 收起动画中底栏应仍可见');
    expect(_barTop(tester), greaterThan(_shownBarTop),
        reason: '收起过程中底栏应向下移动');
    await tester.pump(const Duration(milliseconds: 601));
    expect(_bottomBarFinder, findsNothing,
        reason: '低于 0.24 松手应收起（1200ms 后完全收起）');
    expect(_pageBottom(tester), closeTo(_phoneSize.height, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('松手高于 0.24 吸附升起（240ms easeOutCubic）', (tester) async {
    // 20/76 ≈ 0.263 > 0.24 ⇒ 升起补齐。
    final harness = await _pumpPane(
      tester,
      aiActive: true,
      activeIndex: _aiIndex,
    );
    harness.bridge.beginBottomBarDrag();
    harness.bridge.updateBottomBarDrag(-20);
    await tester.pump();
    expect(_bottomBarFinder, findsOneWidget);
    final draggedTop = _barTop(tester);
    harness.bridge.endBottomBarDrag();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    final midTop = _barTop(tester);
    expect(midTop, lessThan(draggedTop), reason: '松手后应继续向上补齐');
    await tester.pump(const Duration(milliseconds: 130));
    expect(_bottomBarFinder, findsOneWidget);
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01),
        reason: '高于 0.24 松手应补齐露出（240ms easeOutCubic）');
    expect(_pageBottom(tester), closeTo(_shownBarTop, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('下滑收起：动画中仍露出的 Tab 可点并切到正确 Tab', (tester) async {
    final harness = await _pumpPane(
      tester,
      aiActive: true,
      activeIndex: _aiIndex,
    );
    // 先上滑拉起并补齐，形成「底栏已完全露出」的起点。
    harness.bridge.beginBottomBarDrag();
    harness.bridge.updateBottomBarDrag(-38);
    harness.bridge.endBottomBarDrag();
    await tester.pumpAndSettle();
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01));

    // 已显示时下滑：累计超过 18px 后不跟手，按预览走 1200ms 非线性收起。
    harness.bridge.beginBottomBarDrag();
    harness.bridge.updateBottomBarDrag(20);
    harness.bridge.endBottomBarDrag();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(_bottomBarFinder, findsOneWidget,
        reason: '1200ms 收起动画中底栏仍可见');
    expect(_barTop(tester), greaterThan(_shownBarTop),
        reason: '收起动画中底栏应向下移动');
    expect(find.byIcon(Icons.local_activity_outlined).hitTestable(),
        findsWidgets, reason: '动画中仍露出的 Tab 必须可点');

    await tester.tap(find.byIcon(Icons.local_activity_outlined).hitTestable().first);
    await tester.pump();
    expect(harness.tapped, contains(2), reason: '点击底栏应回传正确下标');
    expect(harness.activeIndex.value, 2);
    await tester.pumpAndSettle();
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01),
        reason: '切到非 AI 页后底栏应升起补齐');
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI→其他页：从收起状态 240ms 升起，不是瞬移', (tester) async {
    final harness = await _pumpPane(
      tester,
      aiActive: true,
      activeIndex: _aiIndex,
    );
    expect(_bottomBarFinder, findsNothing);

    harness._select(0); // 模拟 A 组小 Tab / 横滑走桥切页
    await tester.pump();
    expect(_bottomBarFinder, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 120));
    final midTop = _barTop(tester);
    expect(midTop, greaterThan(_shownBarTop),
        reason: '240ms 升起动画中底栏还没到最终位置');
    expect(midTop, lessThan(_phoneSize.height));
    await tester.pumpAndSettle();
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01));
    expect(tester.takeException(), isNull);
  });

  testWidgets('返回 AI：1200ms 非线性收起，完全收起后内容区不再预留', (tester) async {
    final harness = await _pumpPane(tester, aiActive: false, activeIndex: 0);
    expect(_barTop(tester), closeTo(_shownBarTop, 0.01));

    harness._select(_aiIndex);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(_bottomBarFinder, findsOneWidget,
        reason: '1200ms 收起过程中底栏仍应可见（不是瞬移）');
    expect(_barTop(tester), greaterThan(_shownBarTop));
    await tester.pump(const Duration(milliseconds: 601));
    expect(_bottomBarFinder, findsNothing);
    expect(_pageBottom(tester), closeTo(_phoneSize.height, 0.01),
        reason: '完全收起后内容区应延伸到原底栏区域');
    expect(tester.takeException(), isNull);
  });

  testWidgets('底栏选中态以桥 activeIndex 为准（收口 currentPage 不同步）',
      (tester) async {
    final harness = await _pumpPane(tester, aiActive: false, activeIndex: 0);
    expect(find.byIcon(Icons.person).hitTestable(), findsWidgets,
        reason: '初始选中「我」应显示 activeIcon');
    expect(harness.tapped, isEmpty);

    // A 组小 Tab 通过桥切页，不经过 NaviPane 的 onPageChange；导航壳必须从
    // 桥的 activeIndex 同步选中态，否则底栏高亮会停在旧 Tab。
    harness._select(3);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.explore).hitTestable(), findsWidgets,
        reason: '底栏选中态应跟随桥的 activeIndex 变为探索');
    expect(find.byIcon(Icons.person_outline).hitTestable(), findsWidgets,
        reason: '「我」应回到未选中图标');
    expect(harness.tapped, isEmpty,
        reason: '桥发起的切页不应再回调导航壳 onPageChange');
    expect(tester.takeException(), isNull);
  });

  testWidgets('键盘弹出：底栏滑出屏幕且不拦截，内容底部预留归零（旧语义不变）',
      (tester) async {
    await _pumpWithoutBridge(tester, keyboardInset: 300);

    expect(_bottomBarFinder, findsOneWidget, reason: '底栏仍在树中，只是滑出屏幕');
    expect(tester.getTopLeft(_bottomBarFinder).dy, closeTo(_phoneSize.height, 0.01),
        reason: '键盘把底栏推出屏幕');
    expect(find.byIcon(Icons.person).hitTestable(), findsNothing);
    expect(_pageBottom(tester), closeTo(_phoneSize.height, 0.01),
        reason: '键盘期间内容区不再预留底栏高度');
    expect(tester.takeException(), isNull);
  });
}
