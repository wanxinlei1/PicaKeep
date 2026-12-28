// 111 号计划 A 组（执行子代理 A1）：AI 聊天消息渲染与会话侧栏 v8 接线的定向验收。
//
// 覆盖：
// 1) 助手正文去掉 secondaryContainer 外层气泡，按 v8 全宽排版；
// 2) 工具调用/结果提示行：整行可点、默认折叠、展开保留原始 JSON 与原始结果入口；
// 3) 会话侧栏 v8 外壳：标题/关闭/搜索/加号排布、搜索过滤真实列表、余额不支持时隐藏；
// 4) 跟手开合：开 32% / 收 24% 阈值、抽屉宽 min(312, 0.86×宽)、遮罩 0.42×reveal；
// 5) 遮罩点击与系统返回（Navigator.pop / local history）只关侧栏、不离开页面；
// 6) M2 手势边界：触摸从正文 / 用户气泡右滑能开栏，鼠标拖选让位，结果卡横滑优先；
// 7) M5 拖动取消不残留 LocalHistoryEntry（否则系统返回被"关闭没打开的侧栏"吞掉）。
//
// 数据真源：真实 AiChatPage + 真实 AiConversationStore（数据目录指向临时目录），
// 不打网络。侧栏余额在未配置 provider 时走 unsupported 分支（ok/error 两态由
// test/ai_balance_client_test.dart 覆盖 client 层）。

import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/scrollable_list/scrollable_positioned_list.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

void main() {
  // AiChatPage.initState 走真实文件 I/O；FakeAsync 区里的真实 I/O future 永不
  // 完成，页面会一直停在加载转圈，所以本文件与 ai_chat_scroll_position_test 一致
  // 使用 LiveTestWidgetsFlutterBinding。
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    tempDir = Directory.systemTemp.createTempSync('ai_chat_v8_ui');
    App.dataPath = tempDir.path;
    SharedPreferences.setMockInitialValues({});
    // appdata 是懒初始化的顶层变量：先触发一次，AiPromptTagSettingsController
    // 才会绑定到本轮的 settings 存储。
    appdata.settings.length;
    await _seedConversations();
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('AI 助手正文不再包 secondaryContainer 气泡，改为 v8 全宽排版', (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_bubbleId);
    await _pumpChatPage(tester);

    final markdown = find.byType(MarkdownBody);
    expect(markdown, findsOneWidget, reason: '助手消息应渲染 Markdown 正文');
    final scheme = Theme.of(tester.element(markdown)).colorScheme;

    var bubbleAncestors = 0;
    for (final container in tester.widgetList<Container>(
      find.ancestor(of: markdown, matching: find.byType(Container)),
    )) {
      final decoration = container.decoration;
      if (decoration is BoxDecoration &&
          decoration.color == scheme.secondaryContainer) {
        bubbleAncestors++;
      }
    }
    expect(bubbleAncestors, 0,
        reason: '旧实现把助手正文包在 secondaryContainer 气泡里，v8 要求裸排版');

    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    final bodyWidth = tester.getSize(markdown).width;
    expect(bodyWidth, greaterThan(screenWidth * 0.78),
        reason: '旧实现正文宽度被限制在 70% 屏宽气泡内，v8 应按容器全宽排版');
  });

  testWidgets('工具调用提示行整行可点折叠，展开后保留原始 JSON', (tester) async {
    await tester.pumpWidget(_host(
      const AiToolResultCard(
        toolName: 'search_local_library',
        toolArgs: {'query': '冬日'},
        isResult: false,
      ),
    ));
    await tester.pump();

    final row = find.textContaining('search_local_library');
    expect(row, findsOneWidget, reason: '提示行要显示 label · summary 单行文本');
    expect(row.hitTestable(), findsOneWidget, reason: '提示行整行可点，命中区覆盖文本');
    expect(find.textContaining('"query"'), findsNothing, reason: '默认折叠，不显示原始 JSON');
    final chevron = tester.widget<Icon>(find.byIcon(Icons.expand_more));
    expect(chevron.size, 18, reason: 'v8 折叠箭头 18px');

    // v8 关键行为：点整行即可展开（旧实现只有 trailing 按钮可点）。
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.expand_less), findsOneWidget);
    expect(find.textContaining('"query"'), findsOneWidget,
        reason: '展开必须仍能看到原始参数 JSON（不得用样式换功能）');
  });

  testWidgets('工具结果卡保留「查看 N 条原始结果」入口（默认可见）', (tester) async {
    await tester.pumpWidget(_host(
      AiToolResultCard(
        toolName: 'display_result_list',
        resultText: '工具执行成功',
        resultData: {
          'items': List<Map<String, dynamic>>.generate(
            12,
            (index) => {'id': '$index', 'title': '结果 $index', 'source': 'jm'},
          ),
        },
        isResult: true,
      ),
    ));
    await tester.pump();

    expect(find.text('查看 12 条原始结果'), findsOneWidget,
        reason: '原始结果入口不得因改提示行样式而丢失');
    await tester.tap(find.text('查看 12 条原始结果'));
    await tester.pumpAndSettle();
    expect(find.text('工具结果 (12条)'), findsOneWidget);
  });

  testWidgets('侧栏按 v8 排布并过滤真实会话列表，余额不支持时隐藏', (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_bubbleId);
    await _pumpChatPage(tester);
    await _openSidebar(tester);

    final close = find.byTooltip('关闭侧栏');
    final title = find.text('PicaKeep AI');
    expect(title, findsOneWidget, reason: 'v8 侧栏标题是 PicaKeep AI');
    expect(close, findsOneWidget, reason: 'v8 侧栏右上有关闭按钮');
    expect(close.hitTestable(), findsOneWidget);
    expect(tester.getCenter(close).dy, closeTo(tester.getCenter(title).dy, 1),
        reason: '标题与关闭按钮同一行');
    expect(tester.getCenter(close).dx, greaterThan(tester.getCenter(title).dx),
        reason: '关闭按钮在标题右侧（余额位置由 unsupported 态隐藏）');

    final search = find.widgetWithText(TextField, '搜索对话');
    final create = find.byTooltip('新对话');
    expect(search, findsOneWidget, reason: 'v8 侧栏是圆角填充搜索框');
    expect(create, findsOneWidget, reason: 'v8 侧栏右侧是单个加号新建按钮');
    expect(search.hitTestable(), findsOneWidget);
    expect(create.hitTestable(), findsOneWidget);
    expect(tester.getRect(search).right,
        lessThan(tester.getRect(create).left),
        reason: '加号在搜索框右侧');
    expect(tester.getCenter(search).dy, closeTo(tester.getCenter(create).dy, 1),
        reason: '搜索框与加号同一行');

    // 未配置 provider → unsupported，余额隐藏且不把关闭按钮挤出屏幕。
    expect(find.textContaining('¥'), findsNothing,
        reason: '不提供余额接口的服务商必须整块隐藏余额');
    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    expect(tester.getRect(close).right,
        lessThanOrEqualTo(screenWidth + 0.01),
        reason: '关闭按钮不得被挤出屏幕');

    // 真实列表 + 搜索过滤（不写存储）。
    expect(find.widgetWithText(ListTile, _readTitle), findsOneWidget);
    expect(find.widgetWithText(ListTile, _favTitle), findsOneWidget);
    await tester.enterText(search, '阅读');
    await tester.pump();
    expect(find.widgetWithText(ListTile, _readTitle), findsOneWidget,
        reason: '搜索应过滤出标题命中的真实会话');
    expect(find.widgetWithText(ListTile, _favTitle), findsNothing,
        reason: '不命中的会话应被过滤掉');
    await tester.enterText(search, '');
    await tester.pump();
    expect(find.widgetWithText(ListTile, _favTitle), findsOneWidget,
        reason: '清空搜索应恢复完整列表');

    // 关闭按钮可关栏。
    await tester.tap(close);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing, reason: '关闭按钮应收起侧栏');
  });

  testWidgets('消息区右滑跟手开栏：开 32% / 收 24% 阈值、抽屉宽 min(312, 0.86×宽)、遮罩 0.42×reveal',
      (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    // 用短会话（只有一条短消息）：消息区下方留大片空白，供"从空白起手"的
    // 跟手拖动，不与正文/结果卡的选区边界冲突。
    await AiConversationStore.saveLastActiveId(_readId);
    await _pumpChatPage(tester);

    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    final drawerWidth = math.min(312.0, screenWidth * 0.86);

    // 短拖 20% 栏宽 → 低于 32% 开栏阈值，松手回弹。
    await _dragMessageArea(tester, drawerWidth * 0.2);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing,
        reason: '开栏阈值 0.32 栏宽，短拖应回弹');

    // 拖 40% → 越过阈值，松手补齐。
    await _dragMessageArea(tester, drawerWidth * 0.4);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsOneWidget,
        reason: '越过 0.32 栏宽阈值应吸附打开');
    expect(tester.getSize(find.byType(Drawer)).width,
        closeTo(drawerWidth, 0.5),
        reason: 'v8 抽屉宽 = min(312, 0.86×宽)');

    // 遮罩透明度 = 0.42 × reveal（这里 reveal 已到 1）。
    final scrims = tester
        .widgetList<ColoredBox>(find.byType(ColoredBox))
        .where((box) => (box.color.a - 0.42).abs() < 0.01)
        .toList();
    expect(scrims, isNotEmpty, reason: 'v8 遮罩使用 0.42×reveal 的 scrim 透明度');

    // 从侧栏左拖 24% 以内 → 高于 0.76 收栏阈值，回弹（仍打开）。
    await _dragDrawer(tester, -drawerWidth * 0.15);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsOneWidget,
        reason: '收回阈值 0.76（即拖 24% 以内）应回弹保持打开');

    // 左拖 30% → 低于 0.76，关闭。
    await _dragDrawer(tester, -drawerWidth * 0.3);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing,
        reason: '左拖超过 24% 栏宽应关闭侧栏');
  });

  testWidgets('M2：手机触摸从正文右滑能开侧栏，鼠标在正文上拖选则不打开', (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_bubbleId);
    await _pumpChatPage(tester);

    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    final drawerWidth = math.min(312.0, screenWidth * 0.86);
    final body = tester.getCenter(find.byType(MarkdownBody).first);

    // 触摸：正文上的横拖必须交给开栏手势。修复前正文边界对触摸也一律让位，
    // 助手正文去气泡后占满消息区，手机上几乎无处起手右滑开侧栏。
    // 用细步移动模拟真机逐帧指针事件：开栏阈值（≤12dp）必须早于选区横拖阈值
    // （kTouchSlop）认领，粗步移动会把同一事件里先到的选区识别器让赢。
    await _dragFrom(tester, body, drawerWidth * 0.5,
        kind: PointerDeviceKind.touch, steps: 96);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsOneWidget,
        reason: '触摸从正文右滑应打开侧栏（mouseOnly 边界只对鼠标让位）');

    // 复位：点遮罩关栏。
    await tester.tapAt(Offset(screenWidth - 20, 300));
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing, reason: '点遮罩应关栏复位');

    // 鼠标：在正文上拖是选字，开栏手势必须让位，且不抛异常。
    await _dragFrom(tester, body, drawerWidth * 0.5,
        kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing,
        reason: '鼠标在正文上拖动应让给选区，不得被右滑开栏截获');
    expect(tester.takeException(), isNull, reason: '鼠标拖选不应报错');
  });

  testWidgets('M2：触摸从用户气泡右滑同样能开侧栏', (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_bubbleId);
    await _pumpChatPage(tester);

    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    final drawerWidth = math.min(312.0, screenWidth * 0.86);
    final userBubble = find.byType(SelectableText);
    expect(userBubble, findsOneWidget, reason: '用户气泡正文用 SelectableText 渲染');
    await _dragFrom(tester, tester.getCenter(userBubble), drawerWidth * 0.5,
        kind: PointerDeviceKind.touch, steps: 96);
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsOneWidget,
        reason: '触摸从用户气泡右滑应打开侧栏（mouseOnly 边界只对鼠标让位）');
  });

  testWidgets('结果卡上起手的横拖不打开侧栏（卡片横滑优先）', (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_bubbleId);
    await _pumpChatPage(tester);

    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    final drawerWidth = math.min(312.0, screenWidth * 0.86);
    final resultCard = find.byType(AiResultListEntryCard);
    expect(resultCard, findsOneWidget);
    await _dragFrom(tester, tester.getCenter(resultCard), drawerWidth * 0.5,
        kind: PointerDeviceKind.touch, steps: 96);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing,
        reason: '结果卡（非 mouseOnly 边界）对所有指针让位，横滑不得被开栏抢走');
  });

  testWidgets('M5：拖动取消不残留 LocalHistoryEntry，系统返回直接离开 AI 页',
      (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_readId);
    await _pumpPushedChatPage(tester);

    final route = ModalRoute.of(tester.element(find.byType(AiChatPage)))!;
    expect(route.willHandlePopInternally, isFalse, reason: '初始没有侧栏历史条目');

    // 起手右拖越过开栏识别阈值（onStart 已登记历史条目），再拖回 0，最后取消：
    // 侧栏一分未开，条目必须摘掉，否则下一次返回键会被"关闭没打开的侧栏"吞掉。
    final gesture = await tester.startGesture(const Offset(60, 420));
    await gesture.moveBy(const Offset(24, 0));
    await tester.pump();
    expect(route.willHandlePopInternally, isTrue,
        reason: '识别器一旦启动就登记了侧栏历史条目（为系统返回接住做准备）');

    await gesture.moveBy(const Offset(-24, 0));
    await tester.pump();
    await gesture.cancel();
    await tester.pump();

    expect(route.willHandlePopInternally, isFalse,
        reason: '取消时必须摘掉历史条目，value == 0 也不能留');

    // 最直接的回声：系统返回应 pop 掉 AI 页面本身，而不是只关侧栏。
    await tester.binding.handlePopRoute();
    await _settle(tester, frames: 16);
    expect(find.byType(AiChatPage), findsNothing,
        reason: '取消后的系统返回不得被残留侧栏条目吃掉');
  });

  testWidgets('遮罩点击与系统返回只关侧栏，不离开页面', (tester) async {
    _usePhoneSurface(tester, const Size(400, 800));
    await AiConversationStore.saveLastActiveId(_bubbleId);
    await _pumpChatPage(tester);

    final screenWidth =
        tester.view.physicalSize.width / tester.view.devicePixelRatio;
    await _openSidebar(tester);
    // 点遮罩（屏幕右侧余下区域）。
    await tester.tapAt(Offset(screenWidth - 20, 300));
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing, reason: '点遮罩应关闭侧栏');

    // 系统返回路径：基线 ai_chat_generation_workflow_test 用
    // Navigator.pop(find.byType(Drawer)) 关栏，替换 Drawer 后必须保留。
    await _openSidebar(tester);
    Navigator.of(tester.element(find.byType(Drawer))).pop();
    // 动画 ticker 的 elapsed 从下一帧起算：先推一帧立基准，再推完 220ms 收栏。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 260));
    expect(find.text('PicaKeep AI'), findsNothing, reason: '系统返回的 pop 应只关侧栏');
    expect(find.byType(AiChatPage), findsOneWidget, reason: '关栏不得离开 AI 页面');
  });
}

// ---------------------------------------------------------------------------
// 预置会话
// ---------------------------------------------------------------------------

const _bubbleId = 'v8-ui-bubble';
const _bubbleTitle = '气泡用例';
const _readId = 'v8-ui-read';
const _readTitle = '阅读设置';
const _favId = 'v8-ui-fav';
const _favTitle = '收藏整理';
const _otherId = 'v8-ui-other';
const _otherTitle = '其他会话';

Future<void> _seedConversations() async {
  await AiConversationStore.save(
    id: _bubbleId,
    title: _bubbleTitle,
    createdAt: DateTime.now(),
    displayMessages: [
      AiChatMessage.user('看看我的收藏'),
      AiChatMessage.assistant('# 结论\n\n本地收藏共 **3** 部，先看这几部。'),
      // 结果卡（横向滚动）：它的起手不得被右滑开栏抢走（验收：卡片手势不拉侧栏）。
      AiChatMessage.resultList(items: const [
        {'id': '1', 'title': '示例结果一', 'source': 'jm'},
        {'id': '2', 'title': '示例结果二', 'source': 'jm'},
      ]),
    ],
    history: const [],
  );
  for (final (id, title) in [
    (_readId, _readTitle),
    (_favId, _favTitle),
    (_otherId, _otherTitle),
  ]) {
    await AiConversationStore.save(
      id: id,
      title: title,
      createdAt: DateTime.now(),
      displayMessages: [AiChatMessage.assistant('$title 的正文')],
      history: const [],
    );
  }
}

// ---------------------------------------------------------------------------
// 页面驱动
// ---------------------------------------------------------------------------

Widget _host(Widget child) => MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: Scaffold(body: child),
    );

void _usePhoneSurface(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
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
  await _settle(tester, frames: 14);
  expect(find.byType(ScrollablePositionedList), findsOneWidget,
      reason: '会话应加载完成并渲染出消息列表');
}

/// 把 AiChatPage 压到第二个路由：只有非首路由，系统返回才会真的 pop 页面，
/// 从而能区分"返回键被侧栏历史条目吞掉"与"页面本身退出"。
Future<void> _pumpPushedChatPage(WidgetTester tester) async {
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
  expect(find.byType(ScrollablePositionedList), findsOneWidget,
      reason: '会话应加载完成并渲染出消息列表');
  expect(find.byType(AiChatPage), findsOneWidget);
}

Future<void> _openSidebar(WidgetTester tester) async {
  await tester.tap(find.byIcon(Icons.menu));
  await tester.pump(const Duration(milliseconds: 260));
  await _settle(tester, frames: 8);
  expect(find.text('PicaKeep AI'), findsOneWidget, reason: '侧栏应打开');
}

/// 从消息区空白处起手向右慢拖 [distance]（不松手时逐帧跟手）。
Future<void> _dragMessageArea(WidgetTester tester, double distance) async {
  final gesture = await tester.startGesture(const Offset(60, 420));
  const steps = 6;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(Offset(distance / steps, 0));
    await tester.pump();
  }
  await gesture.up();
}

/// 从侧栏内部起手向左慢拖 [distance]（负值）。
Future<void> _dragDrawer(WidgetTester tester, double distance) async {
  final gesture = await tester.startGesture(const Offset(200, 400));
  const steps = 6;
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(Offset(distance / steps, 0));
    await tester.pump();
  }
  await gesture.up();
}

/// 从任意全局坐标起手向右慢拖 [distance]。
///
/// [steps] 可以调细：正文上同时存在选区横拖识别器（kTouchSlop 认领）与开栏
/// 识别器（≤12dp 认领），真机的指针移动是逐帧小增量，开栏先认领；测试里用粗
/// 步会把这个"先到先得"的时序压平成同一事件，逼出相反的竞技结果。
Future<void> _dragFrom(
    WidgetTester tester, Offset start, double distance,
    {PointerDeviceKind kind = PointerDeviceKind.touch, int steps = 6}) async {
  final gesture = await tester.startGesture(start, kind: kind);
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(Offset(distance / steps, 0));
    await tester.pump();
  }
  await gesture.up();
}
