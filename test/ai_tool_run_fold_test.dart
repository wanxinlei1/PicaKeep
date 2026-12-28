/// 112 号计划：AI 工具与思考折叠显示（P0 归并折叠 + P1 chevron 右移）。
///
/// 覆盖点（对应计划 §7 验收）：
/// - 连续的工具/思考步骤合并成一条折叠行，文案 = 最后一步样式 + ` · 共 N 步`；
/// - 点击折叠行逐条还原（工具行 / 思考行），且每项仍可单独展开；
/// - 只有 1 步时不折叠（门槛）；
/// - 有正文的 assistant 是 run 边界，正文不会被折叠；
/// - 开关关闭（192 = '0'）完全退回逐条显示；
/// - 老盘空串（192 = ''）按开启处理（必须走 getter，不能直接比较槽值）；
/// - 手机 390 宽下，折叠行 chevron 右边缘与工具行 chevron 右边缘对齐（距屏右 ≈11px）。
///
/// 用真实 `AiChatPage` + 真实 `AiConversationStore`（数据目录指向临时目录）跑，
/// 不打网络：只有 send() 会调 LLM，本测试全部走「预置会话文件 → 读取」路径。
/// 画布尺寸必须走 `setSurfaceSize`（Live 绑定下 `tester.view.physicalSize`
/// 实测不会驱动 MediaQuery 重建），断言处再校验画布真的生效。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/components.dart' show NaviObserver;
import 'package:picakeep/components/scrollable_list/scrollable_positioned_list.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:picakeep/pages/explore/explore_route_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

void main() {
  // AiChatPage.initState 自己走真实文件 I/O 加载会话，默认的 FakeAsync 区里
  // 这些 future 永不完成，页面会一直停在加载转圈上；必须用 Live 绑定。
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    tempDir = Directory.systemTemp.createTempSync('ai_tool_run_fold_test');
    App.dataPath = tempDir.path;
    SharedPreferences.setMockInitialValues({});
    // appdata 是懒初始化的顶层变量：先触发一次，后续测试改 settings 才生效。
    appdata.settings.length;
    // 会话文件必须在 testWidgets 之外预置：testWidgets 体内直接 await 文件 I/O
    // 不受 pump 驱动，容易死等。每个用例用独立会话 id，避免阅读位置记忆表
    // （_AiChatPageState 的 static 字段）跨用例污染。
    await _seedFoldedConversation(_foldedCaseId);
    await _seedSingleToolConversation(_singleCaseId);
    await _seedFoldedConversation(_offCaseId);
    await _seedFoldedConversation(_legacyCaseId);
    await _seedSwitchConversation(_switchCaseId);
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  // 两个设置都是全局 appdata.settings，跨 testWidgets 存活；每例复位成默认值，
  // 避免前一个用例改过的设置污染后一个（用例顺序无关）。
  setUp(() {
    appdata.settings[aiToolRunFoldSettingIndex] = '1';
    appdata.settings[aiShowReasoningSettingIndex] = '1';
  });

  testWidgets('连续工具/思考合并成一条折叠行：文案为最后一步样式 + 总步数', (tester) async {
    await AiConversationStore.saveLastActiveId(_foldedCaseId);
    await _pumpChatPage(tester);

    // run = [只有思考的 assistant, toolCall, toolResult, 只有思考的 assistant]，
    // 最后一步是思考 → 文案必须是思考样式 + 总步数。
    expect(find.text('思考过程 · 共 4 步'), findsOneWidget,
        reason: '4 个连续步骤应折叠成 1 条，文案取最后一步样式 + 总步数');
    expect(find.textContaining('共 4 步'), findsOneWidget,
        reason: '同一段 run 只能折叠一次，不允许出现第二条带步数的行');

    // 成员在折叠态不单独渲染，也不显示「查看 N 条原始结果」入口。
    expect(find.textContaining('search_web'), findsNothing,
        reason: '折叠态不展示 run 内的工具行');
    expect(find.text('先用搜索工具查'), findsNothing,
        reason: '折叠态不展示 run 内的思考正文');
    expect(find.textContaining('查看'), findsNothing,
        reason: '折叠态不显示「查看 N 条原始结果」入口（计划 §7 预期取舍）');
  });

  testWidgets('点击折叠行逐条还原；每项仍可单独展开', (tester) async {
    await AiConversationStore.saveLastActiveId(_foldedCaseId);
    await _pumpChatPage(tester);

    await tester.tap(find.text('思考过程 · 共 4 步'));
    await _settle(tester, frames: 8);

    // 逐条还原：2 条思考行 + 2 条工具行。
    expect(find.text('思考过程'), findsNWidgets(2),
        reason: '展开 run 后两个「只有思考」的步骤各自成为一条思考行');
    expect(find.text('search_web · 猫'), findsOneWidget,
        reason: '工具调用行恢复为 AiToolResultCard 的「工具名 · 参数摘要」');
    expect(find.text('search_web · 找到 2 条'), findsOneWidget,
        reason: '工具结果行恢复为 AiToolResultCard 的「工具名 · 结果摘要」');

    // 工具项单独展开：显示原始 JSON。
    await tester.tap(find.text('search_web · 猫'));
    await _settle(tester, frames: 6);
    expect(find.textContaining('"query"'), findsOneWidget,
        reason: '工具行仍可单独展开出原始参数 JSON');

    // 思考项单独展开：显示思考正文（SelectableText）。
    await tester.tap(find.text('思考过程').first);
    await _settle(tester, frames: 6);
    expect(find.widgetWithText(SelectableText, '先用搜索工具查'), findsOneWidget,
        reason: '思考行仍可单独展开出思考正文，与 111 的 AiReasoningSection 行为一致');
  });

  testWidgets('门槛：run 只有 1 步时不折叠', (tester) async {
    await AiConversationStore.saveLastActiveId(_singleCaseId);
    await _pumpChatPage(tester);

    // 注意：浮层标题会显示会话标题（夹具标题里带「步」），必须限定在消息列表内断言。
    expect(
      find.descendant(
        of: find.byType(ScrollablePositionedList),
        matching: find.textContaining('· 共'),
      ),
      findsNothing,
      reason: '只有 1 个工具步骤时不应出现折叠行',
    );
    expect(find.text('image_info · 7'), findsOneWidget,
        reason: '单步工具仍按原样显示为一条工具行');
  });

  testWidgets('正文不参与折叠：有正文的 assistant 始终可见', (tester) async {
    await AiConversationStore.saveLastActiveId(_foldedCaseId);
    await _pumpChatPage(tester);

    expect(find.text('思考过程 · 共 4 步'), findsOneWidget);
    // 折叠行前后的正文都必须可见；正文不是 run 成员。
    // 正文由 MarkdownBody 渲染成 RichText（不是 Text），必须 findRichText: true。
    expect(find.textContaining('好的，我先查一下。', findRichText: true),
        findsOneWidget,
        reason: '折叠行之前的正文必须可见');
    expect(find.textContaining('找到两条结果。', findRichText: true),
        findsOneWidget,
        reason: '折叠行之后的正文必须可见');
    expect(find.textContaining('完成。', findRichText: true), findsOneWidget,
        reason: 'run 边界之后的正文必须可见');
  });

  testWidgets('开关关闭（192=0）：不折叠、逐条显示', (tester) async {
    appdata.settings[aiToolRunFoldSettingIndex] = '0';
    await AiConversationStore.saveLastActiveId(_offCaseId);
    await _pumpChatPage(tester);

    expect(find.textContaining('共 4 步'), findsNothing,
        reason: '开关关闭时必须完全退回现状，不出现折叠行');
    expect(find.text('思考过程'), findsNWidgets(2),
        reason: '两条「只有思考」的消息按原样各自渲染');
    expect(find.text('search_web · 猫'), findsOneWidget,
        reason: '工具调用行按原样显示');
    expect(find.text('search_web · 找到 2 条'), findsOneWidget,
        reason: '工具结果行按原样显示');
  });

  testWidgets('老盘空串（192=空串）：走 getter 归一化为开，折叠生效', (tester) async {
    appdata.settings[aiToolRunFoldSettingIndex] = '';
    await AiConversationStore.saveLastActiveId(_legacyCaseId);
    await _pumpChatPage(tester);

    expect(find.text('思考过程 · 共 4 步'), findsOneWidget,
        reason: '老用户盘上 192 是空串，必须按开启渲染（108 号扩容留下的空预留值）');
  });

  testWidgets('手机 390 宽：折叠行 chevron 右边缘与工具行对齐（距屏右 ≈11px）', (tester) async {
    await _usePhoneSurface(tester, const Size(390, 800));
    await AiConversationStore.saveLastActiveId(_foldedCaseId);
    await _pumpChatPage(tester);

    // 先证明画布真的生效，否则后续几何断言无意义。
    final screenWidth = tester.getSize(find.byType(AppBar)).width;
    expect(screenWidth, closeTo(390, 0.5),
        reason: '画布尺寸未生效时几何断言无意义，实测 $screenWidth');

    final listFinder = find.byType(ScrollablePositionedList);
    // 本会话里恰有两条可折叠/可展开提示行：run 折叠行 + 单步工具行。
    final chevrons = find.descendant(
      of: listFinder,
      matching: find.byIcon(Icons.expand_more),
    );
    expect(chevrons, findsNWidgets(2),
        reason: '应有 1 条折叠行 + 1 条单步工具行，二者箭头都处于收起态');

    final runChevron = tester.getRect(chevrons.at(0));
    final toolChevron = tester.getRect(chevrons.at(1));
    expect((runChevron.right - toolChevron.right).abs(), lessThanOrEqualTo(1.0),
        reason: 'P1 目标：折叠行 chevron 右边缘与工具行对齐，'
            '实测 run=${runChevron.right} tool=${toolChevron.right}');
    expect(screenWidth - runChevron.right, closeTo(11, 1.0),
        reason: '手机口径：提示行 chevron 右边缘应距屏右 11px（列表 8 + 行内 3），'
            '实测 ${screenWidth - runChevron.right}');
    expect(screenWidth - toolChevron.right, closeTo(11, 1.0),
        reason: '工具行既有基线：chevron 右边缘距屏右 11px，'
            '实测 ${screenWidth - toolChevron.right}');
  });

  testWidgets('从设置页返回：折叠开关变化立即生效，并按新 itemCount 重新贴底', (tester) async {
    // AI 页是保活 tab 页，设置页是根导航 push；返回时不会自动 rebuild。这里复刻
    // 真实外壳：MainPage 把 NaviObserver 经 ExploreRouteScope 暴露给 tab 页
    // （main_page.dart:_wrapPage），AiChatPage 用 ExploreRouteRestoreMixin 接住
    // 「重新成为当前路由」的信号补一次 setState。
    final observer = NaviObserver();
    await AiConversationStore.saveLastActiveId(_switchCaseId);
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: <NavigatorObserver>[observer],
      home: ExploreRouteScope(observer: observer, child: const AiChatPage()),
    ));
    await _settle(tester, frames: 20);
    expect(find.byType(ScrollablePositionedList), findsOneWidget);
    expect(find.text('思考过程 · 共 3 步'), findsOneWidget,
        reason: '首次进入（192=1）应为折叠态');
    final scrollController = _messageScrollController(tester)!;
    expect(scrollController.offset,
        closeTo(scrollController.position.maxScrollExtent, 2),
        reason: '首次进入无记忆位置，应贴底');

    // 往上翻到历史，制造一个「旧 itemCount 下的阅读位置」。
    await tester.drag(
        find.byType(ScrollablePositionedList).first, const Offset(0, 420));
    await _settle(tester, frames: 8);
    expect(
        scrollController.offset,
        lessThan(scrollController.position.maxScrollExtent - 100),
        reason: '必须真的离开底部，否则「重新贴底」断言无意义');

    // 设置页保存 → 返回（push 一个页面再 pop）。
    appdata.settings[aiToolRunFoldSettingIndex] = '0';
    final navigator =
        tester.state<NavigatorState>(find.byType(Navigator).first);
    navigator.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('dummy settings page'))));
    await _settle(tester, frames: 6);
    navigator.pop();
    await _settle(tester, frames: 24);

    // 开关变化：折叠行拆开、逐条显示（返回后立即生效，无需手动操作页面）。
    expect(find.textContaining('· 共 3 步'), findsNothing,
        reason: '返回 AI 页后 192=0 必须立即生效，不能等下一次重建');
    expect(find.text('思考过程'), findsOneWidget,
        reason: '拆开后「只有思考」的消息按原样成为一条思考行');

    // 折叠改变 display item 数，旧 index 语义失效：统一重新贴底，避免静默错位。
    final after = _messageScrollController(tester)!;
    expect(after.offset, closeTo(after.position.maxScrollExtent, 2),
        reason: '折叠开关翻转后应按新 itemCount 重新贴底（计划 §8 第 1 条）');

    // 恢复默认，避免影响同文件后续用例（setUp 也会复位，这里只是双保险）。
    appdata.settings[aiToolRunFoldSettingIndex] = '1';
  });

  // -------------------------------------------------------------------------
  // 归并层纯逻辑：流式边界 + 决策 D1/D3 + _ToolGroup 吸收。
  //
  // 流式消息只能由 AiConversationController 产生，页面级测试无法构造；这里用
  // debugToolRunLayoutForTesting（与 build 走同一个归并函数）验证规则本身。
  // -------------------------------------------------------------------------
  group('归并层：流式边界与结构规则', () {
    AiChatMessage reasoningOnly(String text) =>
        AiChatMessage.assistant('', reasoningText: text);
    AiChatMessage toolCall(String name, [Map<String, dynamic>? args]) =>
        AiChatMessage.toolCall(toolName: name, toolArgs: args ?? const {});
    AiChatMessage toolResult(String name) =>
        AiChatMessage.toolResult(toolName: name, ok: true, message: '完成');

    test('流式消息在 run 内 → 不折叠（成员保持逐条）', () {
      final reasoning = reasoningOnly('思考中');
      final call = toolCall('search_web');
      final result = toolResult('search_web');
      final layout = debugToolRunLayoutForTesting(
        <AiChatMessage>[
          AiChatMessage.user('搜一下'),
          AiChatMessage.assistant('好的'),
          reasoning,
          call,
          result,
        ],
        streamingMessage: result,
      );
      expect(layout, <String>[
        'single:user',
        'single:assistant',
        'single:assistant',
        'single:toolCall',
        'single:toolResult',
      ], reason: 'run 内任一成员正在流式时不折叠，保证能看到实时进度');
    });

    test('run 尾部紧邻当前流式 assistant（正文已到达）→ 不折叠', () {
      final call = toolCall('search_web');
      final result = toolResult('search_web');
      final streaming = AiChatMessage.assistant('正文首字已到达');
      final base = <AiChatMessage>[
        AiChatMessage.user('搜一下'),
        AiChatMessage.assistant('好的'),
        call,
        result,
        streaming,
      ];
      // 同一份消息表：流式期间不折叠……
      expect(
        debugToolRunLayoutForTesting(base, streamingMessage: streaming),
        isNot(contains('run:2')),
        reason: '正文首字到达那一帧若折叠，run 会缩成一条让后续行整体上移，'
            '产生可见跳变（计划 §3 P0「补边界缺口」）',
      );
      // ……流式结束后下一次 build 才归并。
      expect(debugToolRunLayoutForTesting(base), contains('run:2'),
          reason: '流式结束后 run 才允许折叠');
    });

    test('resultList 是 run 边界（决策 D1：结果卡不纳入）', () {
      final layout = debugToolRunLayoutForTesting(<AiChatMessage>[
        AiChatMessage.user('搜一下'),
        AiChatMessage.assistant('好的'),
        toolCall('search_web'),
        toolResult('search_web'),
        AiChatMessage.resultList(items: const <Map<String, dynamic>>[]),
        toolCall('image_info'),
        toolResult('image_info'),
        AiChatMessage.assistant('完成'),
      ]);
      expect(layout, <String>[
        'single:user',
        'single:assistant',
        'run:2',
        'single:resultList',
        'run:2',
        'single:assistant',
      ], reason: 'resultList 必须断开 run（不折叠结果展示卡，决策 D1）');
    });

    test('开关开启时不再生成 _ToolGroup（run 吸收，禁止双层折叠）', () {
      final messages = <AiChatMessage>[
        toolCall('search_web'),
        toolResult('search_web'),
        toolCall('search_web'),
        toolResult('search_web'),
      ];
      expect(debugToolRunLayoutForTesting(messages), <String>['run:4'],
          reason: '开关开启时连续同名工具应被 run 吸收，不能再出现 _ToolGroup');
      // 开关关闭时退回旧逻辑：>=4 的同名交替工具仍折叠成 _ToolGroup。
      appdata.settings[aiToolRunFoldSettingIndex] = '0';
      expect(debugToolRunLayoutForTesting(messages),
          <String>['group:search_web:4'],
          reason: '开关关闭必须完全退回 _ToolGroup 旧逻辑');
    });
  });

  testWidgets('侧栏会话条目：三点菜单贴近条目右缘（contentPadding right=0）', (tester) async {
    // 112 号计划后续微调（用户真机反馈「三点菜单右边空太多」）：ListTile 显式
    // contentPadding right=0 后，三点菜单图标右缘距条目右缘应为 12px 以内。
    await _usePhoneSurface(tester, const Size(390, 800));
    await AiConversationStore.saveLastActiveId(_foldedCaseId);
    await _pumpChatPage(tester);

    // 画布生效校验（几何断言的前提）。
    expect(tester.getSize(find.byType(AppBar)).width, closeTo(390, 0.5),
        reason: '画布尺寸未生效时几何断言无意义');

    await tester.tap(find.byIcon(Icons.menu));
    await _settle(tester, frames: 14);
    expect(find.byType(Drawer), findsOneWidget, reason: '点菜单应打开会话侧栏');

    final moreVert = find.byIcon(Icons.more_vert);
    expect(moreVert, findsWidgets, reason: '侧栏会话条目应带三点菜单');
    final iconRect = tester.getRect(moreVert.first);
    final tileRect = tester.getRect(
        find.ancestor(of: moreVert.first, matching: find.byType(ListTile)).first);
    final rightGap = tileRect.right - iconRect.right;
    expect(rightGap, lessThanOrEqualTo(12.0),
        reason: '三点菜单不应离条目右缘太远（用户反馈的关键量），'
            '实测 $rightGap（tile=${tileRect.right} icon=${iconRect.right}）');
    expect(rightGap, closeTo(12, 1.5),
        reason: 'contentPadding right=0 + IconButton 48 布局宽（24 图标左右各 12）'
            '→ 图标右缘距条目右缘 12px，实测 $rightGap');
  });

}

// ---------------------------------------------------------------------------
// 会话夹具
// ---------------------------------------------------------------------------

const _foldedCaseId = 'tool-run-fold-case';
const _foldedCaseTitle = '折叠用例-混合工具与思考';
const _singleCaseId = 'tool-run-fold-single-case';
const _singleCaseTitle = '折叠用例-单步工具';
const _offCaseId = 'tool-run-fold-off-case';
const _legacyCaseId = 'tool-run-fold-legacy-case';
const _switchCaseId = 'tool-run-fold-switch-case';

/// 一段真实工具轮的形状：
/// user → assistant(正文) → [assistant(只有思考) → toolCall → toolResult →
/// assistant(只有思考)] → assistant(正文) → toolCall(单步) → assistant(正文)。
///
/// 中括号内 4 步连续，是唯一的 run；两段正文把 run 与外界隔开。
Future<void> _seedFoldedConversation(String id) async {
  await AiConversationStore.save(
    id: id,
    title: _foldedCaseTitle,
    createdAt: DateTime.now(),
    displayMessages: <AiChatMessage>[
      AiChatMessage.user('帮我搜一下猫'),
      AiChatMessage.assistant('好的，我先查一下。'),
      AiChatMessage.assistant('', reasoningText: '先用搜索工具查'),
      AiChatMessage.toolCall(
        toolName: 'search_web',
        toolArgs: <String, dynamic>{'query': '猫'},
      ),
      AiChatMessage.toolResult(
        toolName: 'search_web',
        ok: true,
        message: '找到 2 条',
      ),
      AiChatMessage.assistant('', reasoningText: '再确认一下结果'),
      AiChatMessage.assistant('找到两条结果。'),
      AiChatMessage.toolCall(
        toolName: 'image_info',
        toolArgs: <String, dynamic>{'id': '7'},
      ),
      AiChatMessage.assistant('完成。'),
    ],
    history: const [],
  );
}

/// 只有 1 个工具步骤：低于折叠门槛（>= 2），必须保持逐条渲染。
Future<void> _seedSingleToolConversation(String id) async {
  await AiConversationStore.save(
    id: id,
    title: _singleCaseTitle,
    createdAt: DateTime.now(),
    displayMessages: <AiChatMessage>[
      AiChatMessage.user('查一下这张图'),
      AiChatMessage.assistant('好的，我来查。'),
      AiChatMessage.toolCall(
        toolName: 'image_info',
        toolArgs: <String, dynamic>{'id': '7'},
      ),
      AiChatMessage.assistant('完成。'),
    ],
    history: const [],
  );
}

/// 长会话 + 末尾一段 3 步 run（最后一步是思考）：
/// 用于验证「开关翻转后立即生效 + 重新贴底」——必须先有可滚动高度。
Future<void> _seedSwitchConversation(String id) async {
  final messages = <AiChatMessage>[];
  for (var i = 0; i < 12; i++) {
    messages.add(AiChatMessage.user('第 $i 条用户消息'));
    messages.add(AiChatMessage.assistant('第 $i 条助手回复，用来把列表撑到可滚动的高度。'));
  }
  messages.addAll(<AiChatMessage>[
    AiChatMessage.toolCall(
      toolName: 'search_web',
      toolArgs: <String, dynamic>{'query': '猫'},
    ),
    AiChatMessage.toolResult(
      toolName: 'search_web',
      ok: true,
      message: '找到 2 条',
    ),
    AiChatMessage.assistant('', reasoningText: '先想一想'),
    AiChatMessage.assistant('最终回复。'),
  ]);
  await AiConversationStore.save(
    id: id,
    title: '折叠用例-切换开关',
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
  // 仍是默认 800×600），必须走 setSurfaceSize；断言处再校验画布真生效。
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
  expect(find.byType(ScrollablePositionedList), findsOneWidget,
      reason: '会话应加载完成并渲染出消息列表');
}

/// 消息列表的 ScrollController（贴底类断言走像素语义，与 15 号计划口径一致）。
ScrollController? _messageScrollController(WidgetTester tester) {
  final found = tester
      .widgetList<ScrollablePositionedList>(find.byType(ScrollablePositionedList));
  if (found.isEmpty) return null;
  final list = found.first;
  return list.scrollController.hasClients ? list.scrollController : null;
}
