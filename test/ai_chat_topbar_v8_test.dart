// 111 号计划 v8：AI 根页顶栏补丁的定向验收（执行子代理 2）。
//
// 覆盖：
// 1) 无导航桥（独立预览 / 只挂 AiChatPage）：顶栏保留侧栏与清空对话，不渲染
//    小 Tab 与三个 Hub 入口；
// 2) 有导航桥：小 Tab 按 tabs 渲染、右侧「在线搜索 / 搜索 / 设置」三入口渲染且
//    可点，侧栏按钮不与第一个 Tab 重叠，点第 3 个 Tab 回写 selectTab(2)。
//
// 数据真源：真实 AiChatPage + 临时数据目录，不打网络。桥由本文件内的
// _FakeBridge 提供（真实实现见 lib/components/ai_main_nav_bridge.dart）。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/components.dart';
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
    tempDir = Directory.systemTemp.createTempSync('ai_chat_topbar_v8');
    App.dataPath = tempDir.path;
    SharedPreferences.setMockInitialValues({});
    // appdata 是懒初始化的顶层变量：先触发一次，设置控制器才会绑定本轮存储。
    appdata.settings.length;
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    tempDir.deleteSync(recursive: true);
  });

  testWidgets('无桥：保留侧栏与清空入口，不渲染小 Tab 和 Hub 入口', (tester) async {
    await _pumpChatPage(tester);

    expect(find.byTooltip('打开侧栏'), findsOneWidget);
    expect(find.byTooltip('清空对话'), findsOneWidget);
    expect(_appBarIcon(Icons.travel_explore), findsNothing);
    expect(_appBarIcon(Icons.chat), findsNothing);
  });

  testWidgets('有桥：小 Tab 与三入口渲染，侧栏不重叠，点 Tab 回写 selectTab',
      (tester) async {
    final bridge = _FakeBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());

    await _pumpChatPage(tester);

    expect(_appBarIcon(Icons.chat), findsNWidgets(4));
    expect(_appBarTooltip('在线搜索').hitTestable(), findsOneWidget);
    expect(_appBarTooltip('搜索').hitTestable(), findsOneWidget);
    expect(_appBarTooltip('设置').hitTestable(), findsOneWidget);

    final sidebarRight = tester.getRect(find.byTooltip('打开侧栏')).right;
    final firstTabLeft = tester.getRect(_appBarIcon(Icons.chat).first).left;
    expect(sidebarRight, lessThan(firstTabLeft),
        reason: '侧栏菜单与第一个小 Tab 不应重叠');

    await tester.tap(_appBarIcon(Icons.chat).at(2));
    await tester.pump();
    expect(bridge.selected, <int>[2]);
  });

  // 窄屏防溢出回归：4 个小 Tab + 三个 Hub 入口 + 清空按钮在 320 起各档宽度下
  // 都不能让 AppBar 的 title Row 溢出（修复前 390 溢出 18px、360 溢出 48px）。
  // M4：同时断言小 Tab 图标不被压扁——旧实现每格 margin: all(6)，320 宽 4 tab
  // 每格 20 时图标只剩 8px 宽、5 tab 每格 16 时只剩 4px，属于「不溢出但假绿」。
  testWidgets('窄屏：5 档尺寸下顶栏不溢出、三入口可点且小 Tab 图标不变形', (tester) async {
    final bridge = _FakeBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    addTearDown(() => tester.binding.setSurfaceSize(null));

    const sizes = <Size>[
      Size(320, 680),
      Size(360, 800),
      Size(390, 844),
      Size(412, 915),
      Size(430, 932),
    ];
    for (final size in sizes) {
      final tag = '${size.width.toInt()}x${size.height.toInt()}';
      await tester.binding.setSurfaceSize(size);
      // AiChatPage 加载期有无限转圈，pumpAndSettle 永不返回，用有界推帧。
      await _pumpChatPage(tester);
      // 先确认画布尺寸真的生效，否则「不溢出」会是假绿。
      expect(tester.getSize(find.byType(AppBar)).width, size.width,
          reason: '$tag 画布尺寸未生效，本条断言无意义');
      expect(_appBarTooltip('在线搜索').hitTestable(), findsOneWidget,
          reason: '$tag 下「在线搜索」入口应可点');
      expect(_appBarTooltip('搜索').hitTestable(), findsOneWidget,
          reason: '$tag 下「搜索」入口应可点');
      expect(_appBarTooltip('设置').hitTestable(), findsOneWidget,
          reason: '$tag 下「设置」入口应可点');
      // M4：图标几何必须是正方形且不被格子压缩（旧实现最窄处只有 4px 宽）。
      final tabIcons = _appBarIcon(Icons.chat);
      expect(tabIcons, findsNWidgets(4), reason: '$tag 下应有 4 个小 Tab 图标');
      for (var i = 0; i < 4; i++) {
        final rect = tester.getRect(tabIcons.at(i));
        expect(rect.width, greaterThanOrEqualTo(17),
            reason: '$tag 第 $i 个 Tab 图标被压扁：$rect');
        expect(rect.height, greaterThanOrEqualTo(17),
            reason: '$tag 第 $i 个 Tab 图标高度异常：$rect');
        expect((rect.width - rect.height).abs(), lessThan(0.5),
            reason: '$tag 第 $i 个 Tab 图标必须保持正方形：$rect');
      }
      // 溢出会被 FlutterError.onError 记录为待取异常。
      expect(tester.takeException(), isNull, reason: '$tag 下顶栏不应溢出');
    }
  });

  // M4 专项：真实手机 5 个主 Tab（我 / AI / 收藏 / 探索 / 服务信息）在 320 宽
  // 下每格只有 16px，是旧实现图标被压成扁片的最坏场景。这里必须仍保持 18/19
  // 的原始图标尺寸（允许相邻图标轻微重叠，但不允许非等比压缩）。
  testWidgets('M4：320 宽 5 个 Tab 时图标不被压扁且仍可点', (tester) async {
    final bridge = _FakeBridge(tabCount: 5);
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.binding.setSurfaceSize(const Size(320, 680));
    await _pumpChatPage(tester);
    expect(tester.getSize(find.byType(AppBar)).width, 320,
        reason: '画布尺寸未生效，本条断言无意义');

    final tabIcons = _appBarIcon(Icons.chat);
    expect(tabIcons, findsNWidgets(5), reason: '5 个 Tab 图标都应渲染');
    for (var i = 0; i < 5; i++) {
      final rect = tester.getRect(tabIcons.at(i));
      expect(rect.width, greaterThanOrEqualTo(17),
          reason: '第 $i 个 Tab 图标宽度被压扁：$rect');
      expect(rect.height, greaterThanOrEqualTo(17),
          reason: '第 $i 个 Tab 图标高度异常：$rect');
      expect((rect.width - rect.height).abs(), lessThan(0.5),
          reason: '第 $i 个 Tab 图标必须保持正方形，不得非等比压缩：$rect');
    }
    // 点击区仍是整格：点第 5 个 Tab 必须回写 selectTab(4)。
    await tester.tap(tabIcons.at(4));
    await tester.pump();
    expect(bridge.selected, <int>[4]);
    expect(tester.takeException(), isNull, reason: '5 Tab 窄屏不得溢出');
  });
}

/// 只在 AppBar 里找图标：页面正文可能也有同名图标，避免误匹配。
Finder _appBarIcon(IconData icon) => find.descendant(
      of: find.byType(AppBar),
      matching: find.byIcon(icon),
    );

/// 只在 AppBar 里找 tooltip：正文的入口也可能用「搜索 / 设置」这类文案。
Finder _appBarTooltip(String message) => find.descendant(
      of: find.byType(AppBar),
      matching: find.byTooltip(message),
    );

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
}

class _FakeBridge extends AiMainNavBridge {
  _FakeBridge({this.tabCount = 4});

  /// 可见主 Tab 数（真实 MainPage 在手机上是 5 个：我 / AI / 收藏 / 探索 / 服务信息）。
  final int tabCount;

  final List<int> selected = <int>[];

  @override
  int get activeIndex => 1;

  @override
  List<PaneItemEntry> get tabs => List<PaneItemEntry>.generate(
        tabCount,
        (i) => PaneItemEntry(
            label: 'Tab$i', icon: Icons.chat, activeIcon: Icons.chat),
      );

  @override
  bool get isAiActive => true;

  @override
  void selectTab(int index) => selected.add(index);

  @override
  void selectRelativeTab(int delta) {}

  @override
  VoidCallback? get onOnlineSearch => () {};

  @override
  VoidCallback? get onSearch => () {};

  @override
  VoidCallback? get onSettings => () {};
}
