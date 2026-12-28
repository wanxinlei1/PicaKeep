// 111 号计划 A2b：AI 根页「消息区顶部浮动标题胶囊 + 消息区竖向手势联动底栏」
// 的定向验收。
//
// 覆盖：
// 1) 浮动标题在消息区顶部居中、宽 58% 高 28 起、IgnorePointer 不吃点击；
// 2) 竖向滚动方向驱动显隐：向上滚（浏览更新内容，scrollDelta > 0）隐藏，
//    向下滚回历史（scrollDelta < 0）重新显示；
// 3) 拇指拖动把 begin / update / end 三段事件传给导航桥，且 update 的 dy 符号
//    为「向上为负」；无桥时（不注册）整条链路静默降级不报错。
//
// 数据真源：真实 AiChatPage + 真实 AiConversationStore（数据目录指向临时目录），
// 不打网络。桥由本文件内的 _RecordingBridge 提供（真实实现见
// lib/components/ai_main_nav_bridge.dart）。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/components/scrollable_list/scrollable_positioned_list.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

void main() {
  // AiChatPage.initState 走真实文件 I/O；FakeAsync 区里的真实 I/O future 永不
  // 完成，页面会一直停在加载转圈，所以与 ai_chat_message_sidebar_v8_test 一致
  // 使用 LiveTestWidgetsFlutterBinding。
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    tempDir = Directory.systemTemp.createTempSync('ai_chat_floating_title');
    App.dataPath = tempDir.path;
    SharedPreferences.setMockInitialValues({});
    // appdata 是懒初始化的顶层变量：先触发一次，设置控制器才会绑定本轮存储。
    appdata.settings.length;
    await _seedConversation();
    await _seedShortConversation();
    await _seedSingleMessageConversation();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('浮动标题在消息区顶部居中，且 IgnorePointer 不吃点击', (tester) async {
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_titleId);
    await _pumpChatPage(tester);

    final titleFinder = find.byKey(const ValueKey('ai-conversation-title'));
    expect(titleFinder, findsOneWidget,
        reason: '当前会话标题应异步从索引补进浮动胶囊（loadIndex 无同步 API）');
    expect(find.text(_titleTitle), findsOneWidget, reason: '胶囊展示会话标题原文');

    final screenWidth = tester.getSize(find.byType(AppBar)).width;
    expect(screenWidth, closeTo(400, 0.5),
        reason: '画布尺寸未生效时后续几何断言无意义，实测 $screenWidth');
    final titleRect = tester.getRect(titleFinder);

    // 水平居中：v8 预览是 Positioned.fill + Align(topCenter)。
    expect((titleRect.center.dx - screenWidth / 2).abs(), lessThan(1.0),
        reason: '浮动标题应水平居中，实测 dx=${titleRect.center.dx}');
    // 顶部：贴 body（= 消息区）顶部 + 6，而不是浮在屏幕中间。
    final listRect = tester.getRect(find.byType(ScrollablePositionedList));
    expect(titleRect.top - listRect.top, closeTo(6, 1.5),
        reason: 'v8：Positioned.fill(top: 6) 贴消息区顶部，实测 '
            'top=${titleRect.top} listTop=${listRect.top}');
    // 尺寸：宽 58%、最小高 28（单行 labelMedium + 竖 5 padding）。
    expect(titleRect.width, closeTo(screenWidth * .58, 2.0),
        reason: 'v8：widthFactor .58，实测宽 ${titleRect.width}');
    expect(titleRect.height, greaterThanOrEqualTo(28),
        reason: 'v8：minHeight 28，实测高 ${titleRect.height}');

    // IgnorePointer：胶囊不参与命中，点击会穿透到下层消息区。
    expect(titleFinder.hitTestable(), findsNothing,
        reason: '浮动标题只做展示，不得吃点击/滚动手势');
  });

  testWidgets('向上滚隐藏标题、向下滚回历史重新显示', (tester) async {
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_titleId);
    await _pumpChatPage(tester);

    final titleFinder = find.byKey(const ValueKey('ai-conversation-title'));
    expect(titleFinder, findsOneWidget);
    expect(_titleOpacity(tester), 1.0, reason: '进入会话默认可见（v8 进页重置为可见）');

    final position = _listPosition(tester);

    // 1) 手指下滑 = 内容向下滚回历史（scrollDelta < 0）→ 保持可见。
    final beforeHistory = position.pixels;
    await _dragMessageList(tester, const Offset(0, 320));
    expect(position.pixels, lessThan(beforeHistory),
        reason: '手指下滑必须真的把列表拉回历史，否则本条断言无意义');
    expect(_titleOpacity(tester), 1.0,
        reason: '回看历史消息（内容向下滚）时应显示标题胶囊');

    // 2) 手指上滑 = 浏览更新内容（scrollDelta > 0）→ 隐藏标题。
    final beforeForward = position.pixels;
    await _dragMessageList(tester, const Offset(0, -220));
    expect(position.pixels, greaterThan(beforeForward),
        reason: '手指上滑必须真的把列表往新消息方向滚，否则本条断言无意义');
    expect(_titleOpacity(tester), 0.0,
        reason: '向上滚（朝最新消息 / 拉起底栏）时标题应淡出');

    // 3) 再次下滑回历史 → 重新显示。
    await _dragMessageList(tester, const Offset(0, 240));
    expect(_titleOpacity(tester), 1.0,
        reason: '再次向下滚回历史时标题应重新淡入');
  });

  testWidgets('竖向拖动把 begin/update/end 传给导航桥，且 dy 向上为负', (tester) async {
    await _usePhoneSurface(tester, const Size(400, 800));
    final bridge = _RecordingBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());

    await AiConversationStore.saveLastActiveId(_titleId);
    await _pumpChatPage(tester);

    expect(bridge.began, 0, reason: '加载/定位阶段的程序性滚动不得被当成用户手势');
    expect(bridge.updates, isEmpty,
        reason: '程序性 jumpTo/animateTo 的 ScrollUpdate 不得喂给底栏');

    // 手指下滑（内容向下滚，scrollDelta < 0）→ 底栏应收（dy 为正）。
    await _dragMessageList(tester, const Offset(0, 320));
    expect(bridge.began, greaterThan(0), reason: '手指拖动开始必须 beginBottomBarDrag');
    expect(bridge.updates, isNotEmpty, reason: '拖动帧必须把 scrollDelta 回传给桥');
    expect(bridge.ended, bridge.began, reason: '每次 begin 都要有对应 end 收尾');
    expect(bridge.updates.every((dy) => dy.isFinite), isTrue,
        reason: '传给桥的 dy 必须是有限数（桥内有 assert 兜底）');
    expect(bridge.updates.every((dy) => dy > 0), isTrue,
        reason: '下滑（回历史）应把底栏往下收，dy 应为正：${bridge.updates}');

    // 手指上滑（内容向上滚，scrollDelta > 0）→ 底栏升起（dy 为负）。
    bridge.reset();
    await _dragMessageList(tester, const Offset(0, -200));
    expect(bridge.began, greaterThan(0));
    expect(bridge.ended, bridge.began);
    expect(bridge.updates, isNotEmpty);
    expect(bridge.updates.every((dy) => dy < 0), isTrue,
        reason: '上滑应把底栏往上拉，dy 应为负：${bridge.updates}');
  });

  testWidgets('M1：短会话（不可滚动）上下滑动也能驱动底栏跟手与标题显隐', (tester) async {
    await _usePhoneSurface(tester, const Size(400, 800));
    final bridge = _RecordingBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());

    await AiConversationStore.saveLastActiveId(_shortId);
    await _pumpChatPage(tester);

    // 前置：内容不足一屏、列表完全不可滚动（min == max），否则本条测的不是 M1。
    final position = _listPosition(tester);
    expect(position.maxScrollExtent, position.minScrollExtent,
        reason: '短会话应不可滚动，实测 '
            'min=${position.minScrollExtent} max=${position.maxScrollExtent}');
    expect(position.physics.shouldAcceptUserOffset(position), isTrue,
        reason: '物理上应接受用户拖动（Scrollable 的 canDrag 失步是内部状态，'
            '所以页面才需要兜底手势）');
    expect(_titleOpacity(tester), 1.0, reason: '进页默认显示标题');
    expect(bridge.began, 0, reason: '加载期程序性滚动不得 begin');
    expect(bridge.updates, isEmpty, reason: '加载期程序性滚动不得喂位移');

    // 上滑（内容向上、手指上移）→ 底栏升起（dy 为负），标题淡出。
    await _dragMessageList(tester, const Offset(0, -160));
    expect(bridge.began, greaterThan(0),
        reason: '短会话上滑必须 begin 底栏跟手（M1）');
    expect(bridge.updates, isNotEmpty,
        reason: '短会话没有 ScrollUpdate，位移必须由兜底手势喂给桥');
    expect(bridge.updates.every((dy) => dy < 0), isTrue,
        reason: '上滑 dy 应为负：${bridge.updates}');
    expect(
      bridge.updates.fold<double>(0, (a, b) => a + b),
      lessThan(-30),
      reason: '累计位移要足够把底栏拉起（-8 起步、76 行程）：${bridge.updates}',
    );
    expect(bridge.ended, bridge.began,
        reason: '每次 begin 只能有一次 end（ScrollEnd 与 pointer-up 兜底不得重复）');
    expect(_titleOpacity(tester), 0.0, reason: '向上滚时浮动标题应淡出');

    // 下滑（内容向下回历史）→ 底栏下落（dy 为正），标题重新显示。
    bridge.reset();
    await _dragMessageList(tester, const Offset(0, 160));
    expect(bridge.began, greaterThan(0), reason: '短会话下滑也必须 begin');
    expect(bridge.updates, isNotEmpty);
    expect(bridge.updates.every((dy) => dy > 0), isTrue,
        reason: '下滑 dy 应为正：${bridge.updates}');
    expect(bridge.ended, bridge.began);
    expect(_titleOpacity(tester), 1.0, reason: '向下回历史时浮动标题应显示');
  });

  testWidgets('M1：单条消息短会话（maxScrollExtent == 0）上滑同样能唤出底栏',
      (tester) async {
    await _usePhoneSurface(tester, const Size(400, 800));
    final bridge = _RecordingBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());

    await AiConversationStore.saveLastActiveId(_singleId);
    await _pumpChatPage(tester);

    final position = _listPosition(tester);
    expect(position.maxScrollExtent, 0,
        reason: '单条消息会话应完全不可滚动，实测 '
            'min=${position.minScrollExtent} max=${position.maxScrollExtent}');
    expect(_titleOpacity(tester), 1.0);

    // 上滑：没有 ScrollStart / Overscroll 可听，只能由页面兜底手势驱动。
    await _dragMessageList(tester, const Offset(0, -160));
    expect(bridge.began, greaterThan(0), reason: '单条消息会话上滑也必须 begin');
    expect(bridge.updates, isNotEmpty, reason: '必须有位移喂给桥');
    expect(bridge.updates.every((dy) => dy < 0), isTrue,
        reason: '上滑 dy 应为负：${bridge.updates}');
    expect(bridge.ended, bridge.began);
    expect(_titleOpacity(tester), 0.0, reason: '向上滚时浮动标题应淡出');
  });

  testWidgets('M1：滚到滚动边界后继续拖动仍驱动底栏（OverscrollNotification）',
      (tester) async {
    await _usePhoneSurface(tester, const Size(400, 800));
    final bridge = _RecordingBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());

    await AiConversationStore.saveLastActiveId(_titleId);
    await _pumpChatPage(tester);

    // 先大步下滑滚到内容顶部（长会话可滚动，不走兜底手势）。
    await _dragMessageList(tester, const Offset(0, 8000));
    final position = _listPosition(tester);
    expect(position.pixels, closeTo(position.minScrollExtent, 1),
        reason: '前置失败：没有滚到顶部，边界路径未被触发');

    // 已在顶部，再下滑不会产生 ScrollUpdate，只会产生 OverscrollNotification；
    // 缺 Overscroll 分支时底栏在边界完全不动（M1「滚动边界也可唤出」）。
    bridge.reset();
    await _dragMessageList(tester, const Offset(0, 200));
    expect(bridge.began, greaterThan(0), reason: '边界拖动必须 begin');
    expect(bridge.updates, isNotEmpty,
        reason: '只在边界产生的 OverscrollNotification 也必须换算成底栏位移');
    expect(bridge.updates.every((dy) => dy > 0), isTrue,
        reason: '下滑 dy 应为正：${bridge.updates}');
    expect(bridge.ended, bridge.began,
        reason: 'ScrollEnd 与 pointer-up 兜底不得重复 end');
    expect(_titleOpacity(tester), 1.0, reason: '向下回历史时浮动标题应显示');
  });

  testWidgets('M3：滚到顶部时浮动标题不遮挡第一条消息（顶部固定避让）', (tester) async {
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_titleId);
    await _pumpChatPage(tester);

    // 滚到内容顶部：只有在这里「首条消息 + 顶部浮层」才真正同屏。
    await _dragMessageList(tester, const Offset(0, 8000));
    final position = _listPosition(tester);
    expect(position.pixels, closeTo(position.minScrollExtent, 1),
        reason: '前置失败：没有滚到顶部，几何断言无意义');
    final listRect = tester.getRect(find.byType(ScrollablePositionedList));
    final titleRect =
        tester.getRect(find.byKey(const ValueKey('ai-conversation-title')));

    // 首条消息（index 0）的 item 顶边：itemPositions 是消息列表自己的几何真源。
    final list = tester.widget<ScrollablePositionedList>(
        find.byType(ScrollablePositionedList));
    final firstItem = list.itemPositionsNotifier!.itemPositions.value
        .firstWhere((p) => p.index == 0);
    final firstItemTop =
        firstItem.itemLeadingEdge * position.viewportDimension;
    expect(firstItemTop, greaterThanOrEqualTo(34),
        reason: '列表顶部 padding 必须给浮动层留出 ≥34（v8 预览 46），'
            '实测首条消息顶部 $firstItemTop');
    expect(titleRect.bottom - listRect.top, lessThanOrEqualTo(firstItemTop),
        reason: '浮动标题底边(${titleRect.bottom}) 不得压住首条消息顶部'
            '(listTop=${listRect.top} + $firstItemTop)');

    final firstText = find.textContaining('第 0 条用户消息');
    expect(firstText, findsOneWidget, reason: '滚到顶部后首条用户消息应可见');
    expect(tester.getRect(firstText).top, greaterThanOrEqualTo(titleRect.bottom),
        reason: '首条消息文字不得落在浮动标题覆盖区（y=6~34）');
  });

}

// ---------------------------------------------------------------------------
// 预置会话
// ---------------------------------------------------------------------------

const _titleId = 'a2b-floating-title';
const _titleTitle = '浮动标题用例';

const _shortId = 'a2b-short-conversation';
const _shortTitle = '短对话用例';

const _singleId = 'a2b-single-message';
const _singleTitle = '单条消息用例';

/// 只有一条用户消息：内容远不足一屏，列表 extents 恰好为 0..0（M1 审查口径里
/// 的「maxScrollExtent == 0」）。Scrollable 连 overscroll 都不会发，只能靠兜底手势。
Future<void> _seedSingleMessageConversation() async {
  await AiConversationStore.save(
    id: _singleId,
    title: _singleTitle,
    createdAt: DateTime.now(),
    displayMessages: [AiChatMessage.user('只有这一条消息')],
    history: const [],
  );
}

/// 只有两条消息（用户 + 助手），内容不足一屏、列表滚不动——M1 的短对话路径。
Future<void> _seedShortConversation() async {
  await AiConversationStore.save(
    id: _shortId,
    title: _shortTitle,
    createdAt: DateTime.now(),
    displayMessages: [
      AiChatMessage.user('第 0 条用户消息'),
      AiChatMessage.assistant('短对话的助手回复。'),
    ],
    history: const [],
  );
}

/// 25 轮问答（50 条消息）：足够撑出可滚动高度，让「上滑/下滑」都能真的滚动。
Future<void> _seedConversation() async {
  final messages = <AiChatMessage>[];
  for (var i = 0; i < 25; i++) {
    messages.add(AiChatMessage.user('第 $i 条用户消息'));
    messages.add(AiChatMessage.assistant(
      '第 $i 条助手回复：这里放一段稍长的正文，用来把列表撑到可滚动的长度。',
    ));
  }
  await AiConversationStore.save(
    id: _titleId,
    title: _titleTitle,
    createdAt: DateTime.now(),
    displayMessages: messages,
    history: const [],
  );
}

// ---------------------------------------------------------------------------
// 页面驱动与断言辅助
// ---------------------------------------------------------------------------

Future<void> _usePhoneSurface(WidgetTester tester, Size size) async {
  // Live 绑定下 `tester.view.physicalSize` 不会驱动 MediaQuery 重建（实测页面
  // 仍是默认 800×600），必须走 setSurfaceSize；对应断言处再校验画布真生效。
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

/// 有界推帧：AiChatPage 加载期有无限转圈，pumpAndSettle 永不返回。
Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (var i = 0; i < frames; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump();
  }
}

Future<void> _pumpChatPage(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
  await _settle(tester, frames: 16);
  expect(find.byType(ScrollablePositionedList), findsOneWidget,
      reason: '会话应加载完成并渲染出消息列表');
}

/// 从消息列表中心分多步拖动 [fingerDelta]（正 = 手指往下，负 = 手指往上），
/// 每步 pump 一次让 ScrollUpdateNotification 逐帧到达。
Future<void> _dragMessageList(WidgetTester tester, Offset fingerDelta) async {
  final center = tester.getCenter(find.byType(ScrollablePositionedList));
  final gesture = await tester.startGesture(center);
  const steps = 8;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(fingerDelta / steps.toDouble());
    await tester.pump();
  }
  await gesture.up();
  // 让松手后的 ScrollEnd 与 AnimatedOpacity 150ms 动画都走完。
  await tester.pump(const Duration(milliseconds: 200));
}

/// 消息列表当前的滚动位置（像素真源，用于证明拖动真的产生了滚动）。
ScrollPosition _listPosition(WidgetTester tester) {
  final scrollable = find.descendant(
    of: find.byType(ScrollablePositionedList),
    matching: find.byType(Scrollable),
  );
  return tester.state<ScrollableState>(scrollable.first).position;
}

/// 浮动标题当前的目标不透明度（AnimatedOpacity.opacity，不是动画中间值）。
double _titleOpacity(WidgetTester tester) {
  final opacity = find.ancestor(
    of: find.byKey(const ValueKey('ai-conversation-title')),
    matching: find.byType(AnimatedOpacity),
  );
  final widgets = tester.widgetList<AnimatedOpacity>(opacity).toList();
  expect(widgets, isNotEmpty, reason: '浮动标题应由 AnimatedOpacity 包裹（v8 150ms）');
  return widgets.first.opacity;
}

/// 记录底栏跟手三段事件的假桥；不调 super，避免污染内部拖拽状态，
/// 也让「A2b 到底传了什么」成为唯一可观察事实。
class _RecordingBridge extends AiMainNavBridge {
  int began = 0;
  int ended = 0;
  final List<double> updates = <double>[];

  void reset() {
    began = 0;
    ended = 0;
    updates.clear();
  }

  @override
  void beginBottomBarDrag() => began++;

  @override
  void updateBottomBarDrag(double dy) => updates.add(dy);

  @override
  void endBottomBarDrag() => ended++;

  @override
  int get activeIndex => 1;

  @override
  List<PaneItemEntry> get tabs => const <PaneItemEntry>[];

  @override
  bool get isAiActive => true;

  @override
  void selectTab(int index) {}

  @override
  void selectRelativeTab(int delta) {}

  @override
  VoidCallback? get onOnlineSearch => null;

  @override
  VoidCallback? get onSearch => null;

  @override
  VoidCallback? get onSettings => null;
}
