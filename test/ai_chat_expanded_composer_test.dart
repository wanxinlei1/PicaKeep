// 113 号计划：AI 展开输入面板的定向验收。
//
// 113 第 2 轮（2026-12-14 用户真机反馈）：展开入口移到输入框内右上角、只在
// ≥4 行时出现；展开后底部不再套胶囊输入框（面板即编辑区），收起按钮改为
// 圆形浅底向下箭头。因此需要展开的用例先经 [_ensureExpandable] 填 4 行再点
// 展开；入口几何与面板结构由对应用例单独覆盖。
//
// 覆盖（D1–D11 + 计划 §4 验收清单）：
// 1) 展开 / 收起入口与单一编辑器：面板出现、`find.byType(TextField)` 恒为 1、
//    TextField 的 Element 与 controller 跨布局不重建（D1/D5）；
// 2) 800ms 双向过渡：展开后 400ms 高度介于「普通输入区高度」与 body 全高之间
//    （渐变非跳变），1000ms 到终态；收起同理（D7/D11②）；
// 3) 普通 ⇄ 展开往返：文本、光标、选区、composing 都不变（D1/D11③）；
// 4) 待发附件：普通态添加 → 展开仍可见可删；展开态添加 → 收起保留（D10）；
// 5) 手势：展开态在面板上竖拖/横拖不切 Tab、不开侧栏、消息列表不动；
//    普通态横滑换 Tab 仍可用（D6）；
// 6) 返回链：展开态 `handlePopRoute()` 先收面板、不退页；动画中重复返回不退页；
//    提示词弹层优先；无面板时返回照旧退页（D6/D7/D11④）；
// 7) 展开态发送：消息进入列表、文本清空、仍留在展开态、不新增失败（D9）；
// 8) 入口几何：展开按钮在输入框内右上角、28×28、≥4 行才显示、不与发送按钮 /
//    横滑提示重叠（D5 + 第 2 轮）；
// 9) 覆盖式面板：展开期间消息列表视口高度与滚动位置保持不变（D2/D4）；
// 10) 展开面板结构：无普通输入区胶囊外壳、编辑区铺满面板宽度且从顶部起、
//     底部只有操作行、右上角为圆形浅底向下箭头收起（第 2 轮）。
//
// 数据真源：真实 AiChatPage + 临时数据目录 + 预置会话，不打网络。导航桥与选图器
// 由本文件内的 fake 提供（同 `ai_chat_composer_swipe_test.dart` 的装配范式）。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/components/scrollable_list/scrollable_positioned_list.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

const String _conversationId = 'expanded-composer';
const String _sendConversationId = 'expanded-composer-send';

/// 展开主体层的测试键（`ClipRect`，尺寸 = 当前可见高度，随 800ms 动画变化）。
const ValueKey<String> _kExpandedPanelKey = ValueKey('ai-expanded-composer');
const ValueKey<String> _kExpandEntryKey = ValueKey('ai-composer-expand');
const ValueKey<String> _kPanelCloseKey = ValueKey('ai-composer-panel-close');
const ValueKey<String> _kAttachmentsKey = ValueKey('ai-composer-attachments');
const ValueKey<String> _kSwipeLayerKey = ValueKey('ai-composer-swipe');

void main() {
  // AiChatPage.initState 走真实文件 I/O；FakeAsync 区里的真实 I/O future 永不
  // 完成，页面会一直停在加载转圈，所以与既有 A 组用例一致使用 Live 绑定。
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    tempDir = Directory.systemTemp.createTempSync('ai_chat_expanded_composer');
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

  testWidgets('点展开：面板出现、TextField 恒为 1 且 Element/controller 不重建；收起回普通输入区',
      (tester) async {
    await _pumpChatPage(tester);
    expect(find.byType(TextField), findsOneWidget);

    // 113 第 2 轮：展开按钮只在 ≥4 行显示；先填 4 行并等高度过渡走完，再量
    // 普通输入区稳定高度（展开起点必须等于它）。
    await _ensureExpandable(tester);
    final fieldElement = tester.element(find.byType(TextField));
    final controller = tester.widget<TextField>(_findInput()).controller;
    // 展开前记录普通输入区整块高度（= 外壳 + 上下留白），展开瞬间的面板高度
    // 必须等于它：这就是 D1「另一处占位保持普通态外壳等高」的可观察表现。
    final collapsedHeight = tester.getSize(find.byKey(_kSwipeLayerKey)).height;
    expect(_expandedPanel(), findsNothing);

    await _tapExpand(tester);
    // 只推一帧：面板已挂载但动画处于起点。
    expect(_expandedPanel(), findsOneWidget, reason: '点「展开输入」后应出现面板层');
    expect(find.byType(TextField), findsOneWidget,
        reason: 'D1：单一编辑器，任何时刻只挂一个 TextField');
    expect(
        identical(tester.element(find.byType(TextField)), fieldElement), isTrue,
        reason: 'D1：展开只把同一个 TextField Element 重挂到面板，不重建');
    expect(
        identical(
            tester.widget<TextField>(_findInput()).controller, controller),
        isTrue,
        reason: '切布局不得换 controller');
    expect(_panelHeight(tester), closeTo(collapsedHeight, 1),
        reason: '展开起点高度必须等于普通输入区高度（视口不跳），'
            '实测 ${_panelHeight(tester)} vs $collapsedHeight');

    await tester.pump(const Duration(milliseconds: 1000));
    expect(_panelHeight(tester), closeTo(_bodyHeight(tester), 1),
        reason: '800ms 后展开到 body 全高（AppBar 之下、键盘之上）');

    // 点面板右上角收起：动画中面板仍在，结束后才卸载。
    await tester.tap(find.byKey(_kPanelCloseKey));
    await tester.pump();
    expect(_expandedPanel(), findsOneWidget, reason: 'D7：收起动画结束前不得移除面板层');
    await tester.pump(const Duration(milliseconds: 1000));
    await tester.pump();
    expect(_expandedPanel(), findsNothing, reason: '收起动画结束后卸载面板层');
    expect(find.byKey(_kSwipeLayerKey), findsOneWidget, reason: '回到普通输入区');
    expect(find.byType(TextField), findsOneWidget);
    expect(
        identical(tester.element(find.byType(TextField)), fieldElement), isTrue,
        reason: '收起同样只重挂同一个 Element');
    expect(tester.takeException(), isNull);
  });

  testWidgets('800ms 双向过渡：400ms 高度/位置介于两端，1000ms 到终态；收起同理', (tester) async {
    await _pumpChatPage(tester);
    // 113 第 2 轮：先填 4 行稳定输入区高度，再量展开起点/终点。
    await _ensureExpandable(tester);
    final collapsedHeight = tester.getSize(find.byKey(_kSwipeLayerKey)).height;
    final bodyHeight = _bodyHeight(tester);
    final appBarBottom = tester.getRect(find.byType(AppBar)).bottom;
    final collapsedTop = tester.getRect(find.byKey(_kSwipeLayerKey)).top;
    expect(bodyHeight, greaterThan(collapsedHeight + 1));

    await _tapExpand(tester);
    expect(_panelHeight(tester), closeTo(collapsedHeight, 1),
        reason: '展开第一帧仍是普通输入区高度（渐变起点）');

    await tester.pump(const Duration(milliseconds: 400));
    final midHeight = _panelHeight(tester);
    final midTop = tester.getRect(_expandedPanel()).top;
    expect(midHeight, greaterThan(collapsedHeight + 1),
        reason: '400ms 时不能还停在起点（说明是渐变而非跳变），实测 $midHeight');
    expect(midHeight, lessThan(bodyHeight - 1),
        reason: '400ms 时不能已到终态（说明是渐变而非跳变），实测 $midHeight');
    expect(midTop, lessThan(collapsedTop - 1),
        reason: '过渡中面板上缘必须连续上移，实测 $midTop vs $collapsedTop');
    expect(midTop, greaterThan(appBarBottom + 1),
        reason: '过渡中面板上缘还没到 body 顶部，实测 $midTop');

    await tester.pump(const Duration(milliseconds: 500));
    expect(_panelHeight(tester), closeTo(bodyHeight, 1),
        reason: '800ms 后到达 body 全高');
    expect(tester.getRect(_expandedPanel()).top, closeTo(appBarBottom, 1),
        reason: 'D2：面板从 AppBar 下方（body 顶部）开始');
    expect(tester.getRect(_expandedPanel()).bottom, closeTo(844, 1),
        reason: 'D3：面板高度 = body 可用高度，底部贴 body 底');

    // 收起：从终态反向接续，不闪回起点（D7）。
    await tester.tap(find.byKey(_kPanelCloseKey));
    await tester.pump();
    expect(_expandedPanel(), findsOneWidget);
    expect(_panelHeight(tester), closeTo(bodyHeight, 1),
        reason: '收起第一帧不能闪回普通输入区高度');
    await tester.pump(const Duration(milliseconds: 400));
    final closeMidHeight = _panelHeight(tester);
    expect(closeMidHeight, greaterThan(collapsedHeight + 1),
        reason: '收起 400ms 应仍在变矮途中，实测 $closeMidHeight');
    expect(closeMidHeight, lessThan(bodyHeight - 1),
        reason: '收起 400ms 必须已经变矮，实测 $closeMidHeight');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(_expandedPanel(), findsNothing, reason: '收起结束后卸载面板层');
    expect(tester.takeException(), isNull);
  });

  testWidgets('普通 ⇄ 展开往返：文本、光标、选区、composing 都不变', (tester) async {
    await _pumpChatPage(tester);
    final input = _findInput();
    // 113 第 2 轮：展开按钮需要 ≥4 行；把待验证的「你好」放进 4 行文本里。
    const draft = '你好\n第二行\n第三行\n第四行';
    await tester.enterText(input, draft);
    await tester.pump();

    final controller = tester.widget<TextField>(input).controller!;
    controller.value = const TextEditingValue(
      text: draft,
      selection: TextSelection.collapsed(offset: 1),
      composing: TextRange(start: 0, end: 2),
    );
    await tester.pump();
    expect(controller.value.text, draft);

    await _expandAndSettle(tester);
    expect(tester.widget<TextField>(_findInput()).controller!.text, draft,
        reason: '展开后文本必须原样保留');
    expect(controller.selection, const TextSelection.collapsed(offset: 1),
        reason: '展开后光标位置必须原样保留');
    expect(controller.value.composing, const TextRange(start: 0, end: 2),
        reason: '切布局不得清掉输入法 composing（D1）');

    // 展开态继续输入：文本接在原文后（同一 controller 的既有行为）。
    const expandedDraft = '你好世界\n第二行\n第三行\n第四行';
    await tester.enterText(_findInput(), expandedDraft);
    await tester.pump();
    expect(controller.text, expandedDraft);

    await _collapseAndSettle(tester);
    expect(controller.text, expandedDraft, reason: '收起后展开态输入的文字仍在');
    expect(controller.selection,
        const TextSelection.collapsed(offset: expandedDraft.length),
        reason: '收起后 selection offset 与展开态一致，实测 ${controller.selection}');
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('待发附件跨布局：普通态添加 → 展开可见可删；展开添加 → 收起保留', (tester) async {
    final pngA = _writePng(tempDir, 'a.png');
    final pngB = _writePng(tempDir, 'b.png');
    final picker = _installFilePicker(<String>[pngA, pngB]);
    await _pumpChatPage(tester);
    expect(find.byKey(_kAttachmentsKey), findsNothing, reason: '没有待发附件时不占位');

    // 普通态添加附件。
    await tester.tap(find.byTooltip('发送图片'));
    await _settle(tester, frames: 8);
    expect(picker.calls, 1);
    expect(find.byKey(_kAttachmentsKey), findsOneWidget,
        reason: '普通态选图后应出现待发附件行');

    // 展开：附件行随操作栏出现在面板底部，仍可删。
    await _expandAndSettle(tester);
    expect(find.byKey(_kAttachmentsKey), findsOneWidget,
        reason: '展开后草稿附件必须仍可见（D10）');
    // 展开态再添加一张。
    await tester.tap(find.byTooltip('发送图片'));
    await _settle(tester, frames: 8);
    expect(picker.calls, 2);
    final deleteIcons = find.descendant(
      of: find.byKey(_kAttachmentsKey),
      matching: find.byIcon(Icons.close),
    );
    expect(deleteIcons, findsNWidgets(2), reason: '展开态应看到两张待发附件');
    // 展开态删掉一张。
    await tester.tap(deleteIcons.first);
    await tester.pump();
    expect(
      find.descendant(
        of: find.byKey(_kAttachmentsKey),
        matching: find.byIcon(Icons.close),
      ),
      findsOneWidget,
      reason: '展开态删除附件应生效',
    );

    // 收起：剩下的附件保留。
    await _collapseAndSettle(tester);
    expect(find.byKey(_kAttachmentsKey), findsOneWidget,
        reason: '收起后展开态添加的附件必须保留');
    expect(tester.takeException(), isNull);
  });

  testWidgets('手势：展开态竖拖/横拖不切 Tab、不开侧栏、消息列表不动；普通态横滑仍可用', (tester) async {
    final bridge = _RecordingNavBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    await _pumpChatPage(tester);

    // 基线：普通态横滑换 Tab 仍可用（复跑 ai_chat_composer_swipe_test 的语义）。
    await _dragFrom(
        tester, tester.getCenter(_findInput()), const Offset(-85, 1),
        steps: 6);
    await _settle(tester, frames: 6);
    expect(bridge.relativeDeltas, <int>[1],
        reason: '普通态左滑 85px 应仍请求右邻 Tab：${bridge.relativeDeltas}');
    bridge.relativeDeltas.clear();

    await _expandAndSettle(tester);
    final listPosition = _listPosition(tester);
    final listPixels = listPosition.pixels;
    final listRect = tester.getRect(find.byType(ScrollablePositionedList));
    final panelCenter = tester.getCenter(_expandedPanel());

    // 横拖：不得切 Tab，也不得开侧栏。
    await _dragFrom(tester, panelCenter, const Offset(-140, 2), steps: 6);
    await _settle(tester, frames: 6);
    expect(bridge.relativeDeltas, isEmpty,
        reason: '展开态横拖不得换 Tab：${bridge.relativeDeltas}');
    expect(find.byType(Drawer), findsNothing, reason: '展开态横拖不得打开侧栏');

    // 竖拖：同样不得开侧栏，消息列表也不能跟着滚（面板是覆盖层）。
    await _dragFrom(tester, panelCenter, const Offset(0, -180), steps: 8);
    await _settle(tester, frames: 6);
    expect(find.byType(Drawer), findsNothing, reason: '展开态竖拖不得打开侧栏');
    expect(bridge.relativeDeltas, isEmpty);
    expect(listPosition.pixels, closeTo(listPixels, 0.5),
        reason: '面板上的拖动不得滚动背景消息列表');
    expect(tester.getRect(find.byType(ScrollablePositionedList)), listRect,
        reason: 'D4：展开期间消息列表视口保持不变');

    // 收起后横滑恢复。
    await _collapseAndSettle(tester);
    await _dragFrom(
        tester, tester.getCenter(_findInput()), const Offset(-85, 1),
        steps: 6);
    await _settle(tester, frames: 6);
    expect(bridge.relativeDeltas, <int>[1],
        reason: '收起后普通态横滑换 Tab 必须恢复：${bridge.relativeDeltas}');
    expect(tester.takeException(), isNull);
  });

  testWidgets('返回链：展开态先收面板不退页、动画中重复返回不退页；提示词弹层优先', (tester) async {
    await _pumpPushedChatPage(tester);
    await _expandAndSettle(tester);

    // 展开态系统返回：只收面板，不退页。
    final handled = await tester.binding.handlePopRoute();
    await tester.pump();
    expect(handled, isTrue, reason: 'PopScope.canPop=false 时应由页面接住返回');
    expect(find.byType(AiChatPage), findsOneWidget, reason: '展开态返回不得退出 AI 页');
    expect(_expandedPanel(), findsOneWidget, reason: 'D7：收起动画进行中面板层仍在');

    // 动画中重复返回：不得退页。
    final handledAgain = await tester.binding.handlePopRoute();
    await tester.pump();
    expect(handledAgain, isTrue);
    expect(find.byType(AiChatPage), findsOneWidget, reason: '动画中重复返回不得退页');
    await tester.pump(const Duration(milliseconds: 1000));
    await tester.pump();
    expect(_expandedPanel(), findsNothing, reason: '800ms 后面板收起完成');
    expect(find.byType(AiChatPage), findsOneWidget, reason: '收面板不等于退页面');

    // 普通态：提示词弹层优先被返回键收掉，页面不动。
    await tester.tap(find.byTooltip('提示词标签'));
    await _settle(tester, frames: 8);
    expect(find.text('长期生效'), findsOneWidget, reason: '提示词面板应打开');
    final handledPrompt = await tester.binding.handlePopRoute();
    await tester.pump();
    expect(handledPrompt, isTrue);
    expect(find.text('长期生效'), findsNothing, reason: '提示词弹层应先被返回键收掉');
    expect(find.byType(AiChatPage), findsOneWidget);

    // 无弹层时返回照旧退页面。
    await tester.binding.handlePopRoute();
    await _settle(tester, frames: 16);
    expect(find.byType(AiChatPage), findsNothing, reason: '没有弹层/面板时返回应走原页面返回');
    expect(tester.takeException(), isNull);
  });

  testWidgets('返回链组合：展开态 + 提示词弹层同时存在时，一次返回先关弹层、面板仍在，再返回才收面板',
      (tester) async {
    await _pumpPushedChatPage(tester);
    await _expandAndSettle(tester);

    // 展开面板与提示词弹层同时存在（M3：这是 113 返回优先级里唯一没有
    // 组合覆盖的相邻两层）。
    await tester.tap(find.byTooltip('提示词标签'));
    await _settle(tester, frames: 8);
    expect(find.text('长期生效'), findsOneWidget, reason: '展开态点 `#` 应打开提示词弹层');
    expect(_expandedPanel(), findsOneWidget);

    // 第一次返回：只关弹层，面板必须还在，页面也不能退。
    final handledPrompt = await tester.binding.handlePopRoute();
    await tester.pump();
    expect(handledPrompt, isTrue, reason: '弹层打开时返回应由页面/LocalHistoryEntry 接住');
    expect(find.text('长期生效'), findsNothing, reason: 'M3：第一次返回先关提示词弹层');
    expect(_expandedPanel(), findsOneWidget,
        reason: 'M3：一次返回不得连收两层，面板必须仍在');
    expect(find.byType(AiChatPage), findsOneWidget, reason: '关弹层不等于退页面');

    // 第二次返回：这次才收面板。
    final handledPanel = await tester.binding.handlePopRoute();
    await tester.pump();
    expect(handledPanel, isTrue);
    await tester.pump(const Duration(milliseconds: 1000));
    await tester.pump();
    expect(_expandedPanel(), findsNothing, reason: 'M3：第二次返回才收起面板');
    expect(find.byType(AiChatPage), findsOneWidget, reason: '收面板不等于退页面');
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开态发送：消息进列表、文本清空、仍留在展开态', (tester) async {
    final gate = Completer<LlmResponse>();
    final ctrl = AiConversationController.restoreForTesting({
      'id': _sendConversationId,
      'title': _sendConversationId,
      'version': 2,
      'displayMessages': [AiChatMessage.user('历史消息').toJson()],
      'history': <dynamic>[],
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      return gate.future;
    });
    _cleanUpController(tester, ctrl, gate);
    AiConversationRegistry.instance.cacheForTesting(ctrl);
    await AiConversationStore.saveLastActiveId(_sendConversationId);
    await _pumpChatPage(tester, conversationId: _sendConversationId);

    await _expandAndSettle(tester);
    expect(_expandedPanel(), findsOneWidget);

    await tester.enterText(_findInput(), '展开态发送测试');
    await tester.pump();
    expect(_findSend().hitTestable(), findsOneWidget,
        reason: 'D2：面板底部操作栏的发送按钮必须可点');
    await tester.tap(_findSend());
    await tester.pump();
    await _waitUntil(
      tester,
      () => tester.widget<TextField>(_findInput()).controller!.text.isEmpty,
      what: '发送清空输入框',
    );
    expect(find.text('展开态发送测试'), findsWidgets,
        reason: '发送后消息应进入列表（面板背后仍挂着消息区）');
    expect(_expandedPanel(), findsOneWidget, reason: 'D9：发送后默认留在展开态');
    expect(find.byType(TextField), findsOneWidget);
    // 113 第 2 轮：展开态不再有「展开输入」入口；收起只有右上角一个，
    // 底部操作行不再重复放收起按钮。
    expect(find.byTooltip('展开输入'), findsNothing,
        reason: '展开态下不应残留展开入口');
    expect(find.byTooltip('收起输入'), findsOneWidget,
        reason: '展开态收起入口只有右上角圆形向下箭头一个');
    expect(find.byKey(_kExpandEntryKey), findsNothing,
        reason: '面板底部不再重复放收起入口（旧实现复用 ai-composer-expand）');

    // D2「不要漏」：生成中面板里的停止按钮必须可达（同一操作行原位换成暂停）。
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget,
        reason: '生成中面板操作行的发送按钮应变成停止');

    // D9：展开态长按发送 = 立即引导，队列状态行也在面板里可见。
    const steer = '展开态立即引导';
    await tester.enterText(_findInput(), steer);
    await tester.pump();
    await tester.longPress(_findSend());
    await _settle(tester, frames: 8);
    expect(ctrl.queuedMessages, isNotEmpty, reason: '长按应立即引导/入队');
    expect(ctrl.queuedMessages.first.isSteer, isTrue,
        reason: '长按发送的语义仍是「立即引导」，不另开提交分支');
    expect(find.byKey(const ValueKey('ai-queued-status')), findsOneWidget,
        reason: 'D2：队列状态行随布局出现在展开面板里');
    expect(find.text(steer), findsWidgets, reason: '队列状态行应显示这条待发文本');

    gate.complete(const LlmResponse(content: '完成'));
    await _settle(tester, frames: 10);
    expect(tester.takeException(), isNull);
  });

  testWidgets('入口几何：输入框内右上角、28×28 圆形浅底、≥4 行才显示、不与发送/横滑提示重叠', (tester) async {
    // 有桥才显示横滑提示，用它验证「空输入显示提示 ⇄ ≥4 行显示按钮」互斥。
    final bridge = _RecordingNavBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    await _pumpChatPage(tester);

    final entry = find.byKey(_kExpandEntryKey);
    final hint = find.byKey(const ValueKey('ai-composer-swipe-hint'));

    // a) 空输入：展开按钮不显示，横滑提示显示（二者不同时出现）。
    expect(entry, findsNothing, reason: '空输入不显示展开按钮');
    expect(find.byTooltip('展开输入'), findsNothing);
    expect(find.byIcon(Icons.open_in_full), findsNothing);
    expect(hint, findsOneWidget, reason: '空输入 + 有桥时应显示横滑提示');

    // b) 3 行：仍不显示。
    final input = _findInput();
    await tester.enterText(input, List.filled(3, '三行').join('\n'));
    await tester.pump();
    expect(entry, findsNothing, reason: '3 行不显示展开按钮');

    // c) 4 行：显示，位于输入框内右上角。
    await tester.enterText(input, List.filled(4, '四行').join('\n'));
    await tester.pump();
    expect(entry, findsOneWidget, reason: '4 行应显示展开按钮');
    expect(find.byTooltip('展开输入'), findsOneWidget);
    expect(
      find.descendant(of: entry, matching: find.byIcon(Icons.open_in_full)),
      findsOneWidget,
      reason: '入口图标为 open_in_full',
    );
    expect(find.byIcon(Icons.close_fullscreen), findsNothing,
        reason: '旧的 close_fullscreen 双向箭头不再使用');
    final entryRect = tester.getRect(entry);
    expect(entryRect.width, closeTo(28, 0.5),
        reason: '入口宽 28，实测 ${entryRect.width}');
    expect(entryRect.height, closeTo(28, 0.5),
        reason: '入口高 28，实测 ${entryRect.height}');
    final inputRect = tester.getRect(input);
    expect(entryRect.left, greaterThanOrEqualTo(inputRect.left),
        reason: '展开按钮必须在输入框内（左）');
    expect(entryRect.right, lessThanOrEqualTo(inputRect.right),
        reason: '展开按钮必须在输入框内（右）');
    expect(inputRect.right - entryRect.right, closeTo(2, 0.5),
        reason: '展开按钮距输入区右缘应为 2px，'
            '实测 ${inputRect.right - entryRect.right}');
    expect(entryRect.top - inputRect.top, closeTo(2, 0.5),
        reason: '展开按钮距输入区上缘应为 2px，'
            '实测 ${entryRect.top - inputRect.top}');

    // d) 圆形浅底。
    final iconButton = tester.widget<IconButton>(entry);
    final theme = Theme.of(tester.element(entry));
    expect(iconButton.style?.backgroundColor?.resolve(<WidgetState>{}),
        theme.colorScheme.surfaceContainerHighest,
        reason: '展开按钮应为圆形浅底（surfaceContainerHighest）');
    expect(iconButton.style?.shape?.resolve(<WidgetState>{}),
        isA<CircleBorder>(), reason: '展开按钮应为圆形');

    // e) 不与发送按钮重叠、不再占发送按钮右侧位置；横滑提示已让位。
    final sendRect = tester.getRect(_findSend());
    expect(entryRect.overlaps(sendRect), isFalse, reason: '入口不得与发送按钮重叠');
    expect(entryRect.right, lessThan(sendRect.left),
        reason: '入口在输入框内，应位于发送按钮左侧');
    expect(hint, findsNothing, reason: '4 行时横滑提示必须隐藏（与展开按钮不同时出现）');

    // f) 外壳右缘仍在屏幕内 12px 处；入口在外壳/输入框内。
    final shellRect = tester.getRect(
      find
          .descendant(
            of: find.byKey(_kSwipeLayerKey),
            matching: find.byType(DecoratedBox),
          )
          .first,
    );
    expect(shellRect.right, closeTo(390 - 12, 0.5),
        reason: '撤销右侧入口后外壳右缘仍应留 12');
    expect(entryRect.right, lessThanOrEqualTo(shellRect.right),
        reason: '入口必须在外壳内，不能顶出外壳右缘');

    // g) 点按入口真的能展开（4 行文本保留，面板到全高）。
    await tester.tap(entry);
    await tester.pump();
    expect(_expandedPanel(), findsOneWidget, reason: '点展开按钮应挂载面板');
    await tester.pump(const Duration(milliseconds: 1000));
    expect(_panelHeight(tester), closeTo(_bodyHeight(tester), 1),
        reason: '点入口后 800ms 面板铺满 body');
    expect(tester.takeException(), isNull);
  });

  testWidgets('面板结构：无胶囊外壳、编辑区从顶部起并铺满宽度、底部仅操作行、右上角圆形向下箭头', (tester) async {
    await _pumpChatPage(tester);
    await _ensureExpandable(tester);
    final theme = Theme.of(tester.element(_findInput()));

    // 普通输入区胶囊外壳的可识别特征：surfaceContainer 底 + 全圆角 18。
    bool isComposerShell(Widget w) {
      if (w is! DecoratedBox) return false;
      final decoration = w.decoration;
      if (decoration is! BoxDecoration) return false;
      return decoration.color == theme.colorScheme.surfaceContainer &&
          decoration.borderRadius == BorderRadius.circular(18);
    }

    final shellFinder = find.byWidgetPredicate(
      isComposerShell,
      description: '普通输入区胶囊外壳（surfaceContainer + 圆角 18）',
    );
    // 对照：普通态输入区里确实能匹配到该外壳（证明选择器有效）。
    expect(
      find.descendant(
        of: find.byKey(_kSwipeLayerKey),
        matching: shellFinder,
      ),
      findsOneWidget,
      reason: '对照：普通态输入区应有胶囊外壳',
    );

    await _tapExpand(tester);
    await tester.pump(const Duration(milliseconds: 1000));
    await _settle(tester, frames: 4);
    expect(_expandedPanel(), findsOneWidget);

    // 1) 面板内不得再套普通输入区的胶囊外壳；普通区占位也没有外壳。
    expect(
      find.descendant(of: _expandedPanel(), matching: shellFinder),
      findsNothing,
      reason: '展开面板内不得再套普通输入区的 18 圆角胶囊外壳',
    );
    expect(
      find.descendant(
        of: find.byKey(_kSwipeLayerKey),
        matching: shellFinder,
      ),
      findsNothing,
      reason: '展开态普通输入区是等高占位，不应有外壳',
    );

    // 2) 编辑区铺满面板宽度（左右各 16），顶边紧跟 48 高顶栏，内容顶对齐。
    final panelRect = tester.getRect(_expandedPanel());
    final inputRect = tester.getRect(_findInput());
    expect(inputRect.top - panelRect.top, closeTo(48, 1),
        reason: '编辑区顶边应紧跟 48 高顶栏（面板顶 +48），'
            '实测 ${inputRect.top - panelRect.top}');
    expect(inputRect.left - panelRect.left, closeTo(16, 0.5),
        reason: '编辑区左内边距应为 16，实测 ${inputRect.left - panelRect.left}');
    expect(panelRect.right - inputRect.right, closeTo(16, 0.5),
        reason: '编辑区右内边距应为 16（铺满面板宽度），'
            '实测 ${panelRect.right - inputRect.right}');
    final field = tester.widget<TextField>(_findInput());
    expect(field.expands, isTrue, reason: '展开态编辑区纵向铺满');
    expect(field.textAlignVertical, TextAlignVertical.top,
        reason: '编辑内容从顶部起（非垂直居中）');
    final sendRect = tester.getRect(_findSend());
    expect(inputRect.bottom, lessThan(sendRect.top),
        reason: '底部操作行必须在编辑区下方');

    // 3) 底部只有一行操作（#、选图、发送/停止），三者同一水平带、贴面板底；
    //    不再有展开/收起入口。
    final tagRect = tester.getRect(find.byTooltip('提示词标签'));
    final imageRect = tester.getRect(find.byTooltip('发送图片'));
    expect((tagRect.center.dy - sendRect.center.dy).abs(), lessThanOrEqualTo(1),
        reason: '`#` 与发送按钮应在同一操作行（中心 y 对齐），'
            '差 ${tagRect.center.dy - sendRect.center.dy}');
    expect((imageRect.center.dy - sendRect.center.dy).abs(), lessThanOrEqualTo(1),
        reason: '选图与发送按钮应在同一操作行，'
            '差 ${imageRect.center.dy - sendRect.center.dy}');
    expect(panelRect.bottom - sendRect.bottom, closeTo(18, 1),
        reason: '操作行贴面板底（outerPadding.bottom 14 + 行 padding 4 = 18），'
            '实测 ${panelRect.bottom - sendRect.bottom}');
    expect(tagRect.left, greaterThanOrEqualTo(panelRect.left),
        reason: '`#` 操作入口必须在面板内');
    expect(sendRect.right, lessThanOrEqualTo(panelRect.right),
        reason: '发送按钮必须在面板内');
    expect(find.byKey(_kExpandEntryKey), findsNothing,
        reason: '底部操作行不再放展开/收起入口（旧实现复用 ai-composer-expand）');

    // 4) 收起按钮：右上角、圆形浅底、向下箭头、32×32；旧的 close_fullscreen 不再用。
    final close = find.byKey(_kPanelCloseKey);
    expect(close, findsOneWidget);
    expect(find.byTooltip('收起输入'), findsOneWidget);
    expect(
      find.descendant(
          of: close, matching: find.byIcon(Icons.keyboard_arrow_down)),
      findsOneWidget,
      reason: '收起按钮应为向下箭头（QQ 式）',
    );
    expect(find.byIcon(Icons.close_fullscreen), findsNothing,
        reason: '旧的 close_fullscreen 双向箭头不再使用');
    final closeRect = tester.getRect(close);
    expect(closeRect.width, closeTo(32, 0.5),
        reason: '收起按钮点击区 32×32，实测宽 ${closeRect.width}');
    expect(closeRect.height, closeTo(32, 0.5),
        reason: '收起按钮点击区 32×32，实测高 ${closeRect.height}');
    expect(closeRect.right, closeTo(390 - 8, 0.5),
        reason: '收起按钮在面板右上角（右缘距屏幕右 8），实测 ${closeRect.right}');
    expect(closeRect.top - panelRect.top, closeTo(8, 0.5),
        reason: '收起按钮在 48 高顶栏内垂直居中（(48-32)/2 = 8），'
            '实测 ${closeRect.top - panelRect.top}');
    final closeButton = tester.widget<IconButton>(close);
    expect(closeButton.style?.backgroundColor?.resolve(<WidgetState>{}),
        theme.colorScheme.surfaceContainerHighest,
        reason: '收起按钮应为圆形浅底（surfaceContainerHighest）');
    expect(closeButton.style?.shape?.resolve(<WidgetState>{}),
        isA<CircleBorder>(), reason: '收起按钮应为圆形');

    // 5) 收起后普通输入区恢复胶囊外壳。
    await _collapseAndSettle(tester);
    expect(
      find.descendant(
        of: find.byKey(_kSwipeLayerKey),
        matching: shellFinder,
      ),
      findsOneWidget,
      reason: '收起后普通输入区应恢复胶囊外壳',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('覆盖式面板：展开期间消息列表视口高度与滚动位置保持不变', (tester) async {
    await _pumpChatPage(tester);
    // 113 第 2 轮：展开需要 ≥4 行。填 4 行本身会让输入区变高、压缩消息区——
    // 那是普通态的自动变高，不是展开。先填 4 行并等稳定，再记录视口基线。
    await _ensureExpandable(tester);
    final listFinder = find.byType(ScrollablePositionedList);
    final beforeRect = tester.getRect(listFinder);
    final beforePixels = _listPosition(tester).pixels;

    await _tapExpand(tester);
    // 起点（面板刚挂载、动画还没走）视口就必须不变。
    expect(tester.getRect(listFinder), beforeRect,
        reason: 'D1/D4：普通输入区由等高占位替代，面板不得压缩消息视口');
    await tester.pump(const Duration(milliseconds: 1000));
    expect(tester.getRect(listFinder), beforeRect,
        reason: 'D4：展开完成后面板是覆盖层，消息列表视口仍不变');
    expect(_listPosition(tester).pixels, closeTo(beforePixels, 0.5),
        reason: 'D4：展开期间不得 jumpTo / 改变滚动位置');

    await _collapseAndSettle(tester);
    expect(tester.getRect(listFinder), beforeRect,
        reason: '收起后列表视口回到原位置（展开期间也没动过）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开态提示词面板：锚在面板操作行、可开关；收起后普通态仍可用', (tester) async {
    await _pumpChatPage(tester);
    await _expandAndSettle(tester);

    // D10：`_promptTagButtonKey`/`_promptPanelLink` 随操作行搬进面板后，
    // 提示词弹层仍锚在按钮上（按钮在屏幕下半部分，弹层应出现在其上方）。
    await tester.tap(find.byTooltip('提示词标签'));
    await _settle(tester, frames: 8);
    expect(find.text('长期生效'), findsOneWidget, reason: '展开态点 `#` 应能打开提示词面板');
    final promptTextRect = tester.getRect(find.text('长期生效'));
    // 展开态操作行贴底：弹层由 CompositedTransformFollower 锚在 `#` 按钮上方，
    // 所以内容整体位于按钮之上，且不得被面板高度算错顶出屏幕上边界。
    final tagButtonRect = tester.getRect(find.byTooltip('提示词标签'));
    expect(promptTextRect.bottom, lessThan(tagButtonRect.top),
        reason: '提示词弹层应出现在 `#` 按钮上方，实测 text.bottom='
            '${promptTextRect.bottom} button.top=${tagButtonRect.top}');
    expect(promptTextRect.top, greaterThanOrEqualTo(0),
        reason: '提示词弹层不得超出屏幕上边界，实测 top=${promptTextRect.top}');
    expect(promptTextRect.bottom, lessThanOrEqualTo(844),
        reason: '提示词弹层不得超出屏幕下边界');

    // 点弹层外遮罩关闭，面板保持展开。
    await tester.tapAt(const Offset(20, 20));
    await _settle(tester, frames: 6);
    expect(find.text('长期生效'), findsNothing, reason: '点遮罩应关闭提示词面板');
    expect(_expandedPanel(), findsOneWidget, reason: '关弹层不得收起输入面板');

    // 收起回普通态后同一入口仍然可用（锚点随布局一起回到普通输入区）。
    await _collapseAndSettle(tester);
    await tester.tap(find.byTooltip('提示词标签'));
    await _settle(tester, frames: 8);
    expect(find.text('长期生效'), findsOneWidget, reason: '收起后普通态的提示词面板仍应正常打开');
    await tester.tapAt(const Offset(20, 20));
    await _settle(tester, frames: 6);
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开态错误反馈：面板内可见可点，收起后回到消息区横幅', (tester) async {
    await _pumpChatPage(tester);
    // 走公开入口把页面推进错误态：一次发送的附件数超过上限（4）时，
    // `send()` 只置 `error` 并立刻返回 false，不发网络请求。
    final ctrl =
        await AiConversationRegistry.instance.getOrCreate(_conversationId);
    final accepted = await ctrl.send(
      '超过附件上限',
      attachmentPaths: List<String>.filled(5, 'overflow.png'),
    );
    expect(accepted, isFalse, reason: '超限发送应立即拒绝');
    expect(ctrl.error, isNotNull, reason: '超限时应记录错误');
    final message = ctrl.error!;
    await _settle(tester, frames: 4);
    expect(find.text(message), findsOneWidget, reason: '普通态：错误横幅在消息区');

    // 展开：面板不透明覆盖消息区，错误必须由面板自己渲染一份。
    await _expandAndSettle(tester);
    final inPanel = find.descendant(
      of: _expandedPanel(),
      matching: find.text(message),
    );
    expect(inPanel, findsOneWidget, reason: 'M1：展开态面板内必须有错误横幅');
    expect(inPanel.hitTestable(), findsOneWidget,
        reason: 'M1：面板内错误横幅必须真实可见（未被消息区副本或被遮住的层级顶掉）');

    // 收起：面板副本随面板卸载，普通态的横幅回到可见位置。
    await _collapseAndSettle(tester);
    expect(
      find.descendant(of: _expandedPanel(), matching: find.text(message)),
      findsNothing,
      reason: '收起后不应残留面板内的错误横幅',
    );
    expect(find.text(message).hitTestable(), findsOneWidget,
        reason: '收起后错误横幅回到消息区且可见');
    expect(tester.takeException(), isNull);
  });
}

// ---------------------------------------------------------------------------
// 预置会话
// ---------------------------------------------------------------------------

Future<void> _seedConversation() async {
  final messages = <AiChatMessage>[];
  for (var i = 0; i < 12; i++) {
    messages.add(AiChatMessage.user('第 $i 条用于撑开列表的用户消息'));
    messages.add(AiChatMessage.assistant(
      '第 $i 条助手回复：这一段正文用来把消息列表撑到可滚动的长度，便于断言视口。',
    ));
  }
  await AiConversationStore.save(
    id: _conversationId,
    title: '展开输入面板用例',
    createdAt: DateTime.now(),
    displayMessages: messages,
    history: const [],
  );
}

// ---------------------------------------------------------------------------
// 页面驱动与断言辅助
// ---------------------------------------------------------------------------

Future<void> _usePhoneSurface(WidgetTester tester) async {
  // Live 绑定下 `tester.view.physicalSize` 不驱动 MediaQuery 重建，走
  // setSurfaceSize 并在断言处校验画布真生效（与 ai_composer_style_test 一致）。
  await tester.binding.setSurfaceSize(const Size(390, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

/// 有界推帧：AiChatPage 加载期有无限转圈，pumpAndSettle 永不返回。
Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (var i = 0; i < frames; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
    await tester.pump();
  }
}

Future<void> _pumpChatPage(
  WidgetTester tester, {
  String conversationId = _conversationId,
}) async {
  await _usePhoneSurface(tester);
  await AiConversationStore.saveLastActiveId(conversationId);
  await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
  await _settle(tester, frames: 20);
  expect(tester.getSize(find.byType(MaterialApp)), const Size(390, 844),
      reason: 'setSurfaceSize(390,844) 必须真的生效');
  expect(_findInput(), findsOneWidget, reason: '会话应加载完成并渲染出输入区');
  // 草稿是跨用例持久化的（_draftsByConversationId 是页面 State 的 static 字段）：
  // 先清空，避免上一个用例留下的多行草稿把输入区高度带歪。
  if (tester.widget<TextField>(_findInput()).controller!.text.isNotEmpty) {
    await tester.enterText(_findInput(), '');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
  }
}

/// 把 AiChatPage 压到第二个路由：只有非首路由，系统返回才会真的 pop 页面，
/// 从而能区分「返回被面板收掉」与「页面本身退出」。
Future<void> _pumpPushedChatPage(WidgetTester tester) async {
  await _usePhoneSurface(tester);
  await AiConversationStore.saveLastActiveId(_conversationId);
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (context) => Scaffold(
        body: Center(
          child: ElevatedButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const AiChatPage()),
            ),
            child: const Text('进入 AI'),
          ),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('进入 AI'));
  await _settle(tester, frames: 14);
  expect(find.byType(AiChatPage), findsOneWidget);
  expect(_findInput(), findsOneWidget);
}

Finder _findInput() => find.byKey(const ValueKey('ai-message-input'));

Finder _findSend() => find.byKey(const ValueKey('ai-message-send'));

Finder _expandedPanel() => find.byKey(_kExpandedPanelKey);

double _panelHeight(WidgetTester tester) =>
    tester.getSize(_expandedPanel()).height;

/// body 可用高度 = 屏幕高 - AppBar（D3：Scaffold 已避让键盘，测试无键盘）。
double _bodyHeight(WidgetTester tester) =>
    844 - tester.getSize(find.byType(AppBar)).height;

/// 113 第 2 轮：展开按钮只在输入 ≥4 行时出现。不关心草稿文本的用例统一先填
/// 4 行并等几何稳定后再测量或展开；已有 ≥4 行（或已有按钮）时不动现有文本。
///
/// 「稳定」不等于 800ms 高度过渡走完：填 4 行 → 输入区变高 →（800ms 高度过渡）
/// → 每帧重置的 100ms 贴底去抖 → 200ms `animateTo(maxScrollExtent)`，合计约
/// 1100ms。只 pump 900ms 时去抖 timer 刚在这帧触发，贴底动画还没跑，滚动基线
/// 会记到中途值（实测 -602，稳定值 -530），后面对「滚动位置不变」的断言就会
/// 误报。这里分帧多推 600ms（总 1500ms）覆盖整条链路，分帧是为了让动画真的
/// 逐帧推进而不是一次跳过。
Future<void> _ensureExpandable(WidgetTester tester) async {
  if (find.byKey(_kExpandEntryKey).evaluate().isNotEmpty) return;
  await tester.enterText(
      _findInput(), List.filled(4, '展开前四行草稿').join('\n'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 900));
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(find.byKey(_kExpandEntryKey), findsOneWidget,
      reason: '输入 4 行后应出现展开按钮');
}

Future<void> _tapExpand(WidgetTester tester) async {
  await _ensureExpandable(tester);
  final entry = find.byKey(_kExpandEntryKey);
  expect(entry.hitTestable(), findsOneWidget, reason: '展开入口应可点');
  await tester.tap(entry);
  await tester.pump();
}

Future<void> _expandAndSettle(WidgetTester tester) async {
  await _tapExpand(tester);
  await tester.pump(const Duration(milliseconds: 1000));
  expect(_expandedPanel(), findsOneWidget, reason: '展开动画结束后面板应在');
  expect(_panelHeight(tester), closeTo(_bodyHeight(tester), 1),
      reason: '展开动画结束后面板应铺满 body');
  await _settle(tester, frames: 4);
}

Future<void> _collapseAndSettle(WidgetTester tester) async {
  final close = find.byKey(_kPanelCloseKey);
  expect(close.hitTestable(), findsOneWidget, reason: '面板右上角收起按钮应可点');
  await tester.tap(close);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 1000));
  await tester.pump();
  expect(_expandedPanel(), findsNothing, reason: '收起动画结束后面板应卸载');
  await _settle(tester, frames: 4);
}

/// 一次完整的指针拖动（按下 → 分步移动 → 抬起），让手势识别器逐帧看到位移。
Future<void> _dragFrom(
  WidgetTester tester,
  Offset start,
  Offset delta, {
  int steps = 6,
}) async {
  final gesture = await tester.startGesture(start);
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(delta / steps.toDouble());
    await tester.pump(const Duration(milliseconds: 16));
  }
  await gesture.up();
  await tester.pump();
}

ScrollPosition _listPosition(WidgetTester tester) {
  final scrollable = find.descendant(
    of: find.byType(ScrollablePositionedList),
    matching: find.byType(Scrollable),
  );
  return tester.state<ScrollableState>(scrollable.first).position;
}

Future<void> _waitUntil(
  WidgetTester tester,
  bool Function() complete, {
  required String what,
}) async {
  for (var i = 0; i < 120 && !complete(); i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(complete(), isTrue, reason: '$what 必须在有界时间内完成');
}

/// 1×1 透明 PNG，用于让 `Image.file` 能真的解码（避免只走错误分支）。
const String _kOnePixelPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGA'
    'hKmMIQAAAABJRU5ErkJggg==';

String _writePng(Directory dir, String name) {
  final file = File('${dir.path}${Platform.pathSeparator}$name');
  file.writeAsBytesSync(base64Decode(_kOnePixelPngBase64));
  return file.path;
}

/// 记录「点按是否真的走到了选图回调」，并返回预置文件列表。
class _FixedFilePicker extends FilePicker {
  _FixedFilePicker(this.paths);

  final List<String> paths;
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
    final index = calls.clamp(0, paths.length - 1);
    calls++;
    return FilePickerResult(<PlatformFile>[
      PlatformFile(
          name: paths[index].split(Platform.pathSeparator).last,
          size: 1,
          path: paths[index]),
    ]);
  }
}

_FixedFilePicker _installFilePicker(List<String> paths) {
  FilePicker? previous;
  try {
    previous = FilePicker.platform;
  } catch (_) {
    // 测试进程里插件未注册，`platform` 是未初始化的 late 字段；直接替换即可。
  }
  final picker = _FixedFilePicker(paths);
  FilePicker.platform = picker;
  addTearDown(() {
    if (previous != null) FilePicker.platform = previous;
  });
  return picker;
}

/// controller / 真实 IO 的有界清理（与 ai_composer_style_test 同构）。
void _cleanUpController(
  WidgetTester tester,
  AiConversationController ctrl,
  Completer<LlmResponse> gate,
) {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    final settling =
        AiConversationRegistry.instance.removeAndSettle(ctrl.conversationId!);
    var settled = false;
    Object? cleanupError;
    unawaited(settling.then((_) => settled = true, onError: (Object e) {
      cleanupError = e;
      settled = true;
    }));
    if (!gate.isCompleted) {
      gate.complete(const LlmResponse(content: 'fixture cleanup'));
    }
    // 交替推进真实 IO 与 fake-zone 的 pump，两边都不无限等。
    for (var i = 0; i < 120 && !settled; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(cleanupError, isNull);
    expect(settled, isTrue, reason: 'bounded controller/IO cleanup');
  });
}

/// 记录换页方向的假桥（同 ai_chat_composer_swipe_test）。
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
