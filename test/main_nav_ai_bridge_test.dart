/// AI 主 Tab 导航桥与「AI 根页顶栏单层化」的定向测试。
///
/// 覆盖 111 计划 §4.1 冻结契约与 §3「手机 AI 根页顶栏」：
/// * 桥的注册 / 查找 / 注销生命周期；
/// * `activeIndex` / `tabs` / `isAiActive` 是闭包实时读，不是构造期快照；
/// * `selectTab` / `selectRelativeTab` 转发注入回调，相邻切页越界不循环；
/// * AI 根页：全局 `buildTop` 不渲染、页容器顶部预留归零、安全区留给页面自己；
/// * 非 AI 页 / 无桥场景：几何与旧行为一致（这是「默认行为不变」的底线）；
/// * 底栏拖拽 API 可被 A 组调用：上滑跟手出现、松手补齐，页面顶部预留不变。
///
/// 为什么直接 pump [NaviPane] 而不是整页 `MainPage`：`MainPage` 会初始化
/// 导航 key、StateController、账号与网络底座，在 widget 测试里不可隔离；
/// 而「顶栏是否渲染、页容器 top 预留多少」完全由 [NaviPane] 按桥的
/// `isAiActive` 决定，直接测它更准（同 `test/explore/main_nav_narrow_test.dart`）。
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

/// 手机竖屏逻辑尺寸（< `changePoint` 600，导航壳 `controller.value == 0`）。
const Size _phoneSize = Size(390, 844);

/// 宽屏逻辑尺寸（> `changePoint2` 1300，导航壳 `controller.value == 3`）。
const Size _wideSize = Size(1440, 900);

const double _statusBarHeight = 24;

const Key _pageTopLeftKey = ValueKey('page-top-left');

class _PaneHarness {
  _PaneHarness({required this.bridge, required this.pagePaddingTop});

  final AiMainNavBridge? bridge;

  /// 页面内容实际拿到的 `MediaQuery.padding.top`。
  ///
  /// 非 AI 页由导航壳在外层扣掉顶栏 + 安全区后 `removeTop: true`，页面应拿到 0；
  /// AI 页不再由导航壳预留顶栏，安全区必须原样交给页面自己的 AppBar，否则
  /// 会出现「状态栏下双重留白」或「内容钻到状态栏底下」。
  final double pagePaddingTop;
}

AiMainNavBridge _buildBridge({
  required int Function() activeIndex,
  required List<PaneItemEntry> Function() tabs,
  required bool Function() isAiActive,
  bool Function()? hidesMainTopBar,
  bool Function()? isPlazaActive,
  required void Function(int index) selectTab,
}) {
  return AiMainNavBridge.create(
    activeIndex: activeIndex,
    tabs: tabs,
    isAiActive: isAiActive,
    hidesMainTopBar: hidesMainTopBar,
    isPlazaActive: isPlazaActive,
    selectTab: selectTab,
    onOnlineSearch: () {},
    onSearch: () {},
    onSettings: () {},
  );
}

/// 挂一个只依赖 [NaviPane] 的最小页面。
Future<_PaneHarness> _pumpPane(
  WidgetTester tester, {
  required bool withBridge,
  required bool aiActive,
  bool? hidesMainTopBar,
  bool plazaActive = false,
  Size size = _phoneSize,
}) async {
  final observer = NaviObserver();
  var pagePaddingTop = -1.0;
  final bridge = withBridge
      ? _buildBridge(
          activeIndex: () => 0,
          tabs: () => _paneItems,
          isAiActive: () => aiActive,
          hidesMainTopBar:
              hidesMainTopBar == null ? null : () => hidesMainTopBar,
          isPlazaActive: () => plazaActive,
          selectTab: (_) {},
        )
      : null;
  if (bridge != null) {
    StateController.put(bridge);
    addTearDown(bridge.dispose);
  }

  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: size,
          padding: const EdgeInsets.only(top: _statusBarHeight),
        ),
        child: NaviPane(
          observer: observer,
          paneItems: _paneItems,
          paneActions: const <PaneActionEntry>[],
          pageBuilder: (index) => Builder(
            builder: (context) {
              pagePaddingTop = MediaQuery.of(context).padding.top;
              return Align(
                alignment: Alignment.topLeft,
                child: Container(
                  key: _pageTopLeftKey,
                  width: 10,
                  height: 10,
                  color: Colors.red,
                ),
              );
            },
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return _PaneHarness(bridge: bridge, pagePaddingTop: pagePaddingTop);
}

double _pageTop(WidgetTester tester) =>
    tester.getTopLeft(find.byKey(_pageTopLeftKey)).dy;

void main() {
  test('桥生命周期：put 后可查、dispose 后消失', () {
    final bridge = _buildBridge(
      activeIndex: () => 0,
      tabs: () => _paneItems,
      isAiActive: () => false,
      selectTab: (_) {},
    );
    StateController.put(bridge);
    expect(StateController.findOrNull<AiMainNavBridge>(), same(bridge));
    expect(StateController.find<AiMainNavBridge>(), same(bridge));

    bridge.dispose();
    expect(StateController.findOrNull<AiMainNavBridge>(), isNull);
  });

  test('读值是闭包实时读取，不是构造期快照', () {
    var index = 0;
    var aiActive = false;
    var tabs = _paneItems;
    final bridge = _buildBridge(
      activeIndex: () => index,
      tabs: () => tabs,
      isAiActive: () => aiActive,
      selectTab: (_) {},
    );
    StateController.put(bridge);
    addTearDown(bridge.dispose);

    expect(bridge.activeIndex, 0);
    expect(bridge.isAiActive, isFalse);
    expect(bridge.tabs.length, 5);

    index = 1;
    aiActive = true;
    tabs = _paneItems.sublist(0, 2);

    expect(bridge.activeIndex, 1);
    expect(bridge.isAiActive, isTrue);
    expect(bridge.tabs.length, 2);
    expect(bridge.tabs[1].label, 'AI');
  });

  test('selectTab 转发注入回调；selectRelativeTab 越界不循环', () {
    var index = 1;
    final called = <int>[];
    final bridge = _buildBridge(
      activeIndex: () => index,
      tabs: () => _paneItems,
      isAiActive: () => false,
      selectTab: (next) {
        called.add(next);
        index = next;
      },
    );
    StateController.put(bridge);
    addTearDown(bridge.dispose);

    bridge.selectTab(3);
    expect(called, <int>[3]);

    index = 1;
    bridge.selectRelativeTab(-1);
    expect(called, <int>[3, 0]);

    called.clear();
    index = 0;
    bridge.selectRelativeTab(-1); // 左侧越界：忽略
    index = 4;
    bridge.selectRelativeTab(1); // 右侧越界：忽略
    expect(called, isEmpty, reason: '越界切页必须直接忽略，不能循环到另一端');

    index = 0;
    bridge.selectRelativeTab(2);
    expect(called, <int>[2]);
  });

  testWidgets('没有桥（独立预览 / 只挂 NaviPane）时完全按旧行为渲染', (tester) async {
    final harness = await _pumpPane(
      tester,
      withBridge: false,
      aiActive: false,
    );

    // 全局顶栏照旧渲染：标题是当前主 Tab 的 label（底栏 / 侧栏在手机窄屏
    // 不渲染文字，所以这里命中的只能是全局顶栏）。
    expect(find.text('我'), findsOneWidget);
    expect(tester.getTopLeft(find.text('我')).dy, lessThan(48));

    // 页容器顶部预留 = 顶栏 48 + 安全区 24，安全区由外层提供、内层被 removeTop。
    expect(_pageTop(tester), 48 + _statusBarHeight);
    expect(harness.pagePaddingTop, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('非 AI 页：即使桥存在也不改变顶栏与内容预留（默认行为不变）', (tester) async {
    final harness = await _pumpPane(
      tester,
      withBridge: true,
      aiActive: false,
    );

    expect(find.text('我'), findsOneWidget);
    expect(tester.getTopLeft(find.text('我')).dy, lessThan(48));
    expect(_pageTop(tester), 48 + _statusBarHeight);
    expect(harness.pagePaddingTop, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI 根页：全局顶栏不渲染，内容顶部预留归零，安全区留给页面自己', (tester) async {
    final harness = await _pumpPane(
      tester,
      withBridge: true,
      aiActive: true,
    );

    // 单层顶栏：全局 buildTop 必须整个不渲染（AI 页自己的 AppBar 才是唯一顶栏）。
    expect(find.text('我'), findsNothing, reason: 'AI 根页不得再渲染导航壳的全局顶栏标题');
    expect(find.text('AI'), findsNothing);

    // 页容器不再为 48dp 顶栏预留，内容从屏幕顶端开始。
    expect(_pageTop(tester), 0);

    // 安全区不再被导航壳吞掉：AI 页自己的 AppBar / Scaffold 会读到它。
    expect(harness.pagePaddingTop, _statusBarHeight,
        reason: 'AI 页需拿到状态栏高度，由页面自身承担安全区，避免双重留白或遗漏');

    // B2：AI 根页底栏默认收起（进 AI 不重播，也不拦截内容区触摸）。
    expect(find.byKey(const ValueKey('navi-bottom-bar')), findsNothing,
        reason: 'AI 根页默认无底栏占位');
    expect(find.byIcon(Icons.person).hitTestable(), findsNothing,
        reason: 'AI 根页默认无底栏，选中 Tab 图标不应可命中');
    expect(tester.takeException(), isNull);
  });

  testWidgets('宽屏侧栏形态：AI 页与非 AI 页的顶栏 / 内容预留都保持旧行为', (tester) async {
    final ai = await _pumpPane(
      tester,
      withBridge: true,
      aiActive: true,
      size: _wideSize,
    );
    // 宽屏本来就不渲染顶部 buildTop（value==3），AI 页判定不得把它改坏。
    expect(_pageTop(tester), _statusBarHeight);
    expect(ai.pagePaddingTop, 0);

    final normal = await _pumpPane(
      tester,
      withBridge: true,
      aiActive: false,
      size: _wideSize,
    );
    expect(_pageTop(tester), _statusBarHeight);
    expect(normal.pagePaddingTop, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('底栏拖拽 API：上滑跟手出现、松手补齐、不崩溃，页面顶部预留不变',
      (tester) async {
    final harness = await _pumpPane(
      tester,
      withBridge: true,
      aiActive: true,
    );
    final bridge = harness.bridge!;
    final before = _pageTop(tester);
    expect(find.byKey(const ValueKey('navi-bottom-bar')), findsNothing);

    bridge.beginBottomBarDrag();
    bridge.updateBottomBarDrag(-12);
    bridge.updateBottomBarDrag(-8);
    await tester.pump();
    // 越过 -8px 起步距离后跟手：底栏已出现，且页面顶部预留不受影响
    // （底栏折叠只改内容区底部预留，不改顶部）。
    expect(find.byKey(const ValueKey('navi-bottom-bar')), findsOneWidget,
        reason: '上滑越过 -8px 后底栏应跟手露出');
    expect(_pageTop(tester), before, reason: '底栏折叠不得改动页容器顶部预留');

    bridge.endBottomBarDrag();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('navi-bottom-bar')), findsOneWidget,
        reason: '松手后按进度吸附补齐，底栏应完全露出');

    // 未 begin 就 update / 重复 end 也必须安全（A 组手势可能被打断）。
    bridge.updateBottomBarDrag(-100);
    bridge.endBottomBarDrag();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('广场根页：隐藏全局顶栏且保留常驻底栏', (tester) async {
    final harness = await _pumpPane(
      tester,
      withBridge: true,
      aiActive: false,
      hidesMainTopBar: true,
      plazaActive: true,
    );
    expect(find.text('我'), findsNothing);
    expect(_pageTop(tester), 0);
    expect(harness.pagePaddingTop, _statusBarHeight);
    expect(find.byKey(const ValueKey('navi-bottom-bar')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
