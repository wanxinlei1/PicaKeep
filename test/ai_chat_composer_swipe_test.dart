// 111 号计划 A2c：AI 根页「输入区整行横滑换主 Tab」的定向验收。
//
// 覆盖：
// 1) 左滑 ≥52px → 桥收到 selectRelativeTab(+1)；右滑 ≥52px → (-1)；
// 2) 短拖 20px 不触发（未达 v8 的 52 / 24+420 阈值）；
// 3) 竖向拖动不触发换页，且消息列表照常滚动；
// 4) 点按「发送图片」触发选图回调、不触发换页；输入框聚焦输入与长按不被吃；
// 5) 无导航桥时手势层不启用：滑动不崩溃、不触发，页面仍可输入。
//
// 数据真源：真实 AiChatPage + 临时数据目录 + 预置会话，不打网络。桥与选图器由
// 本文件内的 fake 提供（真实桥见 lib/components/ai_main_nav_bridge.dart，真实
// 手势层见 lib/pages/ai/ai_chat_page.dart 的 _AiComposerSwipe）。

import 'dart:io';

import 'package:file_picker/file_picker.dart';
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
  // 完成，页面会一直停在加载转圈，所以与既有 A 组用例一致使用 Live 绑定。
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    tempDir = Directory.systemTemp.createTempSync('ai_chat_composer_swipe');
    App.dataPath = tempDir.path;
    SharedPreferences.setMockInitialValues({});
    // appdata 是懒初始化的顶层变量：先触发一次，设置控制器才会绑定本轮存储。
    appdata.settings.length;
    await _seedConversation();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('左滑 ≥52px 请求右邻 Tab，右滑 ≥52px 请求左邻 Tab 且不误触按钮', (tester) async {
    final bridge = _RecordingNavBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    final picker = _installNullPicker();
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_conversationId);
    await _pumpChatPage(tester);

    final input = find.byKey(const ValueKey('ai-message-input'));
    expect(input.hitTestable(), findsOneWidget, reason: '输入区应加载完成且可交互');

    // 左滑（delta < 0）→ 右邻 Tab（AI 之后是收藏，+1）。
    await _drag(tester, input, const Offset(-85, 1));
    await _settle(tester, frames: 6);
    expect(bridge.relativeDeltas, <int>[1],
        reason: '左滑 85px 应请求右邻 Tab：${bridge.relativeDeltas}');

    // 右滑（delta > 0）→ 左邻 Tab（AI 之前是我，-1）。
    bridge.relativeDeltas.clear();
    final imageButton = find.byTooltip('发送图片');
    expect(imageButton.hitTestable(), findsOneWidget);
    await _drag(tester, imageButton, const Offset(85, 0));
    await _settle(tester, frames: 6);
    expect(bridge.relativeDeltas, <int>[-1],
        reason: '右滑 85px 应请求左邻 Tab：${bridge.relativeDeltas}');
    expect(picker.calls, 0, reason: '横滑换页不得顺带触发「发送图片」的点击');
    expect(tester.takeException(), isNull);
  });

  testWidgets('短拖 20px 不触发换页', (tester) async {
    final bridge = _RecordingNavBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_conversationId);
    await _pumpChatPage(tester);

    final input = find.byKey(const ValueKey('ai-message-input'));
    expect(input.hitTestable(), findsOneWidget);
    await _drag(tester, input, const Offset(-20, 1));
    await _settle(tester, frames: 6);
    expect(bridge.relativeDeltas, isEmpty,
        reason: '未达 v8 阈值（52px / 24px+420）不得换页：${bridge.relativeDeltas}');
    expect(tester.takeException(), isNull);
  });

  testWidgets('竖向拖动不触发换页，消息列表照常滚动', (tester) async {
    final bridge = _RecordingNavBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_conversationId);
    await _pumpChatPage(tester);

    // 在输入区竖向拖 60px：dx 为 0，识别器不应认领。
    final input = find.byKey(const ValueKey('ai-message-input'));
    await _drag(tester, input, const Offset(0, 60));
    await _settle(tester, frames: 4);
    expect(bridge.relativeDeltas, isEmpty, reason: '竖向拖动不得换页');

    // 消息列表的竖向滚动仍必须正常工作（手势层只包输入区，不影响列表）。
    final position = _listPosition(tester);
    final before = position.pixels;
    await _dragMessageList(tester, const Offset(0, 320));
    expect(position.pixels, lessThan(before),
        reason: '手指下滑必须真的把列表拉回历史，否则本条断言无意义');
    expect(bridge.relativeDeltas, isEmpty, reason: '列表竖向滚动不得触发换页');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点按发送图片触发选图回调、不换页；输入与长按不被吃', (tester) async {
    final bridge = _RecordingNavBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    final picker = _installNullPicker();
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_conversationId);
    await _pumpChatPage(tester);

    // 点按仍走按钮自己的 onPressed（手势层只认「横向位移」，不抢点按）。
    await tester.tap(find.byTooltip('发送图片'));
    await _settle(tester, frames: 6);
    expect(picker.calls, 1, reason: '点按「发送图片」应触发一次选图');
    expect(bridge.relativeDeltas, isEmpty, reason: '点按按钮不得换页');
    expect(tester.takeException(), isNull);

    // 提示词按钮同样保持原生点按语义：点开面板，再用面板自带的遮罩关掉。
    await tester.tap(find.byTooltip('提示词标签'));
    await _settle(tester, frames: 6);
    expect(find.text('长期生效'), findsOneWidget, reason: '点按「提示词标签」应打开提示词面板');
    expect(bridge.relativeDeltas, isEmpty, reason: '点按提示词按钮不得换页');
    await tester.tapAt(const Offset(20, 20));
    await _settle(tester, frames: 6);
    expect(find.text('长期生效'), findsNothing, reason: '点面板外遮罩应关闭提示词面板，恢复输入区可点');
    expect(tester.takeException(), isNull);

    // 输入框聚焦输入不受手势层影响。
    final input = find.byKey(const ValueKey('ai-message-input'));
    await tester.enterText(input, '横滑层外仍可输入');
    await tester.pump();
    expect(find.text('横滑层外仍可输入'), findsOneWidget, reason: '输入框应能正常聚焦并显示输入文字');

    // 静止长按（选字）不应被横滑识别器认领。
    await tester.longPress(input);
    await _settle(tester, frames: 4);
    expect(bridge.relativeDeltas, isEmpty, reason: '长按选字不得触发换页');
    expect(tester.takeException(), isNull);
  });

  testWidgets('无导航桥时横滑不崩溃、不触发，输入仍可用', (tester) async {
    // 不注册 AiMainNavBridge：独立预览 / 只挂 AiChatPage 的降级路径。
    await _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_conversationId);
    await _pumpChatPage(tester);

    final input = find.byKey(const ValueKey('ai-message-input'));
    expect(input.hitTestable(), findsOneWidget);
    await _drag(tester, input, const Offset(-85, 1));
    await _drag(tester, input, const Offset(85, 1));
    await _settle(tester, frames: 6);
    expect(tester.takeException(), isNull, reason: '无桥时手势层不启用，滑动应静默无事发生');

    await tester.enterText(input, '无桥仍可输入');
    await tester.pump();
    expect(find.text('无桥仍可输入'), findsOneWidget, reason: '降级后输入区必须保持原生可用');
  });
}

// ---------------------------------------------------------------------------
// 预置会话
// ---------------------------------------------------------------------------

const _conversationId = 'a2c-composer-swipe';

/// 20 轮问答（40 条消息）：撑出可滚动高度，让列表竖滑断言有意义。
Future<void> _seedConversation() async {
  final messages = <AiChatMessage>[];
  for (var i = 0; i < 20; i++) {
    messages.add(AiChatMessage.user('第 $i 条用户消息'));
    messages.add(AiChatMessage.assistant(
      '第 $i 条助手回复：这里放一段稍长的正文，用来把列表撑到可滚动的长度。',
    ));
  }
  await AiConversationStore.save(
    id: _conversationId,
    title: '输入区横滑用例',
    createdAt: DateTime.now(),
    displayMessages: messages,
    history: const [],
  );
}

// ---------------------------------------------------------------------------
// 页面驱动与断言辅助
// ---------------------------------------------------------------------------

Future<void> _usePhoneSurface(WidgetTester tester, Size size) async {
  // Live 绑定下 `tester.view.physicalSize` 不驱动 MediaQuery 重建，走
  // setSurfaceSize 并在断言处校验画布真生效（与 ai_chat_floating_title_test 一致）。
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
  await _settle(tester, frames: 20);
  expect(find.byKey(const ValueKey('ai-message-input')), findsOneWidget,
      reason: '会话应加载完成并渲染出输入区');
}

/// 一次完整的指针拖动（按下 → 分步移动 → 抬起）。
///
/// 与 `tester.drag` 等价但显式分步，确保横滑识别器能逐帧看到位移累积。
Future<void> _drag(WidgetTester tester, Finder target, Offset delta) async {
  final gesture = await tester.startGesture(tester.getCenter(target));
  const steps = 6;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(delta / steps.toDouble());
    await tester.pump(const Duration(milliseconds: 16));
  }
  await gesture.up();
  await tester.pump();
}

/// 从消息列表中心分多步竖向拖动（正 = 手指往下 = 内容滚回历史）。
Future<void> _dragMessageList(WidgetTester tester, Offset fingerDelta) async {
  final center = tester.getCenter(find.byType(ScrollablePositionedList));
  final gesture = await tester.startGesture(center);
  const steps = 8;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(fingerDelta / steps.toDouble());
    await tester.pump();
  }
  await gesture.up();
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

/// 什么都不选的假选图器：只记录「点按是否真的走到了按钮回调」。
class _NullPicker extends FilePicker {
  int calls = 0;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    calls++;
    return null;
  }
}

_NullPicker _installNullPicker() {
  FilePicker? previous;
  try {
    previous = FilePicker.platform;
  } catch (_) {
    // 测试进程里插件未注册，`platform` 是未初始化的 late 字段；直接替换即可。
  }
  final picker = _NullPicker();
  FilePicker.platform = picker;
  addTearDown(() {
    if (previous != null) FilePicker.platform = previous;
  });
  return picker;
}

/// 记录换页方向的假桥；只关心 `selectRelativeTab` 到底被请求了几次、方向如何。
class _RecordingNavBridge extends AiMainNavBridge {
  final List<int> relativeDeltas = <int>[];

  @override
  int get activeIndex => 1;

  @override
  List<PaneItemEntry> get tabs => const <PaneItemEntry>[];

  @override
  bool get isAiActive => true;

  @override
  void selectTab(int index) {}

  @override
  void selectRelativeTab(int delta) => relativeDeltas.add(delta);

  @override
  VoidCallback? get onOnlineSearch => null;

  @override
  VoidCallback? get onSearch => null;

  @override
  VoidCallback? get onSettings => null;
}
