// 112 号计划 v8 输入区外观对齐：外壳 / 间距 / 圆形发送 / 800ms 自动变高。
//
// 视觉基线：test/ui_preview/ai_chat/preview.dart:638-705（ComposerSwipe →
// ChatWidth → Padding(top:6,bottom:14) → DecoratedBox(surfaceContainer +
// outlineVariant + 圆角 18) → Padding(fromLTRB(4,4,8,4)) → Row[# 20、选图 20、
// 无边框 TextField、IconButton.filled(arrow_upward_rounded)]）。
// v8 预览为基线；2026-12-14 用户四次真机反馈覆盖了：左右各留 12px、
// `#` 点击区左缘在外壳 +4（宽 30）、选图图标位于外壳 +34 且点击区宽 28、
// 输入框左内边距 0（光标在外壳 +62，约在选图图标右缘 +8）、两个图标按钮各抬
// 4px 与发送按钮圆心对齐（预览里外壳左右贴边、左内边距为默认值 12，勿按预览
// 回改）。五次反馈再要求 `#` 图标往右挪 6px：点击区内左内边距 6 → 图标落在
// 外壳 +10，与选图图标间距 10 → 4（点击区仍 30 宽、选图与光标不动）。
//
// 覆盖：
// 1) 外壳：圆角 18 / surfaceContainer / outlineVariant 描边 / 底部留 14 /
//    左右各留 12（2026-12-14 用户要求不贴边）；
// 2) `#` 图标相对外壳左缘 10±1、选图图标 34±1（两图标间距 4±1）；点击区
//    `#` 30×40、选图 28×40（宽 28 为 TextField 让位，高仍 40）；
// 3) 选图图标右缘到输入框左缘 ≤10px；输入框左内边距 0（光标贴近图标）、
//    右内边距 36（113 第 2 轮：为输入框右上角展开按钮让位）；
// 3b) 两个图标与发送按钮垂直居中（图标中心 y 与发送圆心 y 差 ≤1）；
// 4) 发送按钮圆形（宽≈高）且不再有「发送」文字；
// 5) 空输入禁用、有输入可用；
// 6) 输入区普通模式自动变高到约 5.5 行封顶、8 行不再长高（紧凑模式 3 行）；
// 7) 变高 / 变矮（清空 / 真实发送后）都有 800ms 过渡，中途高度介于两端之间。
// 8) 113 第 2 轮展开按钮：在输入框内右上角（距上/右各 2）、28×28 圆形浅底、
//    只在输入≥4 行（含自动换行）时显示；发送按钮右侧不再有 28 宽入口；
//    空输入时与横滑提示互斥（不同时出现）。
//
// 数据真源：真实 AiChatPage + 临时数据目录 + 预置会话；发送用例用
// `chatRequestForTesting` gate 控制，不走网络。

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/components.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

/// 输入框上下内边距之和（`contentPadding.vertical` = 12 + 12），用于把行数换算
/// 成输入区高度；与实现里的 `_kComposerInputVerticalPadding` 对齐。
const double _kInputVerticalPadding = 24.0;

const String _conversationId = 'composer-style-v8';

/// 输入区右侧的横滑提示文案（与 `_buildComposerSwipeHint` 同源）。
const String _kSwipeHintText = '左右滑动切换 tab';

void main() {
  // AiChatPage.initState 走真实文件 I/O；FakeAsync 区里的真实 I/O future 永不
  // 完成，页面会一直停在加载转圈，所以使用 Live 绑定（与输入区横滑用例一致）。
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    tempDir = Directory.systemTemp.createTempSync('ai_composer_style');
    App.dataPath = tempDir.path;
    SharedPreferences.setMockInitialValues({});
    // appdata 是懒初始化的顶层变量：先触发一次，设置控制器才会绑定本轮存储。
    appdata.settings.length;
    await AiConversationStore.save(
      id: _conversationId,
      title: '输入区外观 v8',
      createdAt: DateTime.now(),
      displayMessages: [
        AiChatMessage.user('你好'),
        AiChatMessage.assistant('收到，这是一条用于撑开消息区的回复。'),
      ],
      history: const [],
    );
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    try {
      tempDir.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('v8 外壳：圆角 18、左右留 12、图标位置/点击区、光标贴图标、发送为圆箭头',
      (tester) async {
    await _pumpChatPage(tester);

    // 画布真生效：Live 绑定下 physicalSize 不驱动 MediaQuery，必须验 setSurfaceSize。
    expect(tester.getSize(find.byType(MaterialApp)), const Size(390, 844),
        reason: 'setSurfaceSize(390,844) 必须真的生效');

    // a) 外壳：surfaceContainer 底 + outlineVariant 描边 + 圆角 18 + 底部留 14。
    final shellFinder = _composerShell();
    final shell = tester.widget<DecoratedBox>(shellFinder);
    final decoration = shell.decoration as BoxDecoration;
    final colors = Theme.of(tester.element(shellFinder)).colorScheme;
    expect(
      decoration.borderRadius,
      BorderRadius.circular(18),
      reason: '外壳圆角必须为 v8 预览的 18',
    );
    expect(decoration.color, colors.surfaceContainer);
    expect(decoration.border?.top.color, colors.outlineVariant);
    expect(decoration.border?.top.width, 1);
    expect(tester.getRect(shellFinder).bottom, closeTo(830, 1),
        reason: '外壳底部距屏幕底 14（844-14）');
    expect(decoration.boxShadow, isNull, reason: 'v8 外壳没有上阴影');
    // 2026-12-14 用户二次反馈：输入区左右不贴屏幕边，各留 12px。
    final shellRect = tester.getRect(shellFinder);
    expect(shellRect.left, closeTo(12, 0.5),
        reason: '外壳距屏幕左缘应为规格 12px，实测 ${shellRect.left}');
    expect(shellRect.right, closeTo(390 - 12, 0.5),
        reason: '外壳距屏幕右缘应为规格 12px，实测 ${shellRect.right}');

    // b) 两个左图标的横向位置（相对外壳左缘）：
    // `#` 点击区左缘在外壳 +4、宽 30；2026-12-14 用户五次反馈要求 `#` 图标
    // 「太贴外壳左缘，往右挪一点」，改为点击区内左内边距 6 → 图标落在 +10。
    // 点击区左/右缘（+4/+34）、选图图标 +34、光标 +62 均不变，故两图标
    // 间距由 10 收到 4（预期，不为保 10 去挪选图）。
    final tagIconRect = tester.getRect(_tagIcon());
    final imageIconRect = tester.getRect(_imageIcon());
    final tagIconLeft = tagIconRect.left - shellRect.left;
    final imageIconLeft = imageIconRect.left - shellRect.left;
    expect(tagIconLeft, closeTo(10, 1),
        reason: '`#` 图标相对外壳左缘应为 10，实测 $tagIconLeft');
    expect(imageIconLeft, closeTo(34, 1),
        reason: '选图图标相对外壳左缘应为 34，实测 $imageIconLeft');
    final iconGap = imageIconRect.left - tagIconRect.right;
    expect(iconGap, closeTo(4, 1),
        reason: '`#` 与选图两图标间距应为 4（原 10），实测 $iconGap');
    final tagButtonSize = tester.getSize(_tagButton());
    final imageButtonSize = tester.getSize(_imageButton());
    // `#` 点击区宽 40 → 30（高度仍 40，点击仍可命中）。
    expect(tagButtonSize.width, greaterThanOrEqualTo(30));
    expect(tagButtonSize.height, greaterThanOrEqualTo(40));
    // 选图点击区宽收到 28：给 TextField 让出 12px，高度仍 ≥40。
    expect(imageButtonSize.width, greaterThanOrEqualTo(28));
    expect(imageButtonSize.height, greaterThanOrEqualTo(40));

    // c) 选图图标右缘到 TextField 左缘 ≤10px（左内边距为 0，光标即落在
    // 输入框左缘，因此等价于「光标贴近图标、不重叠」）。
    final imageIconRight = imageIconRect.right;
    final inputRect = tester.getRect(_findInput());
    final inputGap = inputRect.left - imageIconRight;
    expect(inputGap, greaterThanOrEqualTo(0));
    expect(inputGap, lessThanOrEqualTo(10),
        reason: '光标（输入框左缘）距选图图标右缘应 ≤10，实测 $inputGap');

    // c2) 光标起点：TextField 左内边距收到 0（用户要求光标贴近图标）。
    final field = tester.widget<TextField>(_findInput());
    final contentPadding =
        field.decoration!.contentPadding as EdgeInsets?;
    expect(contentPadding?.left, closeTo(0, 0.01),
        reason: '输入框左内边距应为 0，实测 ${contentPadding?.left}');
    // c2b) 113 第 2 轮：右上角展开按钮需要 28 宽 + 右距 2 + 间隙 6 = 36 的
    //      右侧内边距，文字不会钻到按钮底下。
    expect(contentPadding?.right, closeTo(36, 0.01),
        reason: '普通态输入框右内边距应为 36（为右上角展开按钮让位），'
            '实测 ${contentPadding?.right}');

    // c3) 两个图标与发送按钮垂直居中：Row 是 end 对齐，图标按钮 40 高、
    // 发送按钮 48 高；图标各包 bottom:4 后中心与发送圆心同高（差 ≤1px）。
    final sendCenterY = tester.getRect(_findSend()).center.dy;
    final tagIconCenterY = tagIconRect.center.dy;
    final imageIconCenterY = imageIconRect.center.dy;
    expect((tagIconCenterY - sendCenterY).abs(), lessThanOrEqualTo(1),
        reason: '`#` 图标中心 y 应与发送圆心 y 对齐，实测差 '
            '${tagIconCenterY - sendCenterY}');
    expect((imageIconCenterY - sendCenterY).abs(), lessThanOrEqualTo(1),
        reason: '选图图标中心 y 应与发送圆心 y 对齐，实测差 '
            '${imageIconCenterY - sendCenterY}');

    // d) 发送按钮：圆箭头、宽≈高、无「发送」文字。
    final send = _findSend();
    final sendSize = tester.getSize(send);
    expect((sendSize.width - sendSize.height).abs(), lessThanOrEqualTo(1),
        reason: '发送按钮必须接近正方形（圆），实测 $sendSize');
    final sendShape = tester
        .widget<FilledButton>(send)
        .style!
        .shape!
        .resolve(<WidgetState>{});
    expect(sendShape, isA<CircleBorder>(),
        reason: '发送按钮应为圆形（CircleBorder）');
    expect(
        find.descendant(
            of: send, matching: find.byIcon(Icons.arrow_upward_rounded)),
        findsOneWidget);
    expect(find.descendant(of: send, matching: find.text('发送')), findsNothing);

    // e) 空输入禁用、有输入可用（保留原语义）。
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    await tester.enterText(_findInput(), '你好');
    await tester.pump();
    expect(tester.widget<FilledButton>(send).onPressed, isNotNull);

    // f) 113 第 2 轮：展开入口移到输入框内右上角、只在 ≥4 行时显示。
    //    当前输入为 1 行「你好」，不应显示。
    expect(find.byKey(const ValueKey('ai-composer-expand')), findsNothing,
        reason: '1 行输入不应显示展开按钮');
    await tester.enterText(_findInput(), List.filled(4, '展开前四行').join('\n'));
    await tester.pump();
    final expandEntry = find.byKey(const ValueKey('ai-composer-expand'));
    expect(expandEntry, findsOneWidget, reason: '输入 4 行后应显示「展开输入」按钮');
    expect(find.byTooltip('展开输入'), findsOneWidget,
        reason: '展开按钮 tooltip 应为「展开输入」');
    expect(
        find.descendant(
            of: expandEntry, matching: find.byIcon(Icons.open_in_full)),
        findsOneWidget,
        reason: '展开按钮图标应为 Icons.open_in_full');
    final entryRect = tester.getRect(expandEntry);
    expect(entryRect.width, closeTo(28, 0.5),
        reason: '展开按钮宽应为 28，实测 ${entryRect.width}');
    expect(entryRect.height, closeTo(28, 0.5),
        reason: '展开按钮高应为 28，实测 ${entryRect.height}');
    // 圆形浅底：图标按钮自带 surfaceContainerHighest 底 + CircleBorder。
    final expandButton = tester.widget<IconButton>(expandEntry);
    final entryTheme = Theme.of(tester.element(expandEntry));
    expect(
        expandButton.style?.backgroundColor?.resolve(<WidgetState>{}),
        entryTheme.colorScheme.surfaceContainerHighest,
        reason: '展开按钮应为圆形浅底（surfaceContainerHighest）');
    expect(expandButton.style?.shape?.resolve(<WidgetState>{}),
        isA<CircleBorder>(), reason: '展开按钮应为圆形');
    // 位置：叠在输入框内右上角，距输入区上/右各 2。
    final entryInputRect = tester.getRect(_findInput());
    expect(entryRect.left, greaterThanOrEqualTo(entryInputRect.left),
        reason: '展开按钮必须在输入框内（左侧）');
    expect(entryRect.right, lessThanOrEqualTo(entryInputRect.right),
        reason: '展开按钮必须在输入框内（右侧）');
    expect(entryInputRect.right - entryRect.right, closeTo(2, 0.5),
        reason: '展开按钮应距输入区右缘 2px，'
            '实测 ${entryInputRect.right - entryRect.right}');
    expect(entryRect.top - entryInputRect.top, closeTo(2, 0.5),
        reason: '展开按钮应距输入区上缘 2px，'
            '实测 ${entryRect.top - entryInputRect.top}');
    // 不再占用发送按钮右侧空间：与发送按钮不重叠、位于其左侧。
    final sendRectForEntry = tester.getRect(send);
    expect(entryRect.overlaps(sendRectForEntry), isFalse,
        reason: '展开按钮不得与发送按钮重叠');
    expect(entryRect.right, lessThan(sendRectForEntry.left),
        reason: '展开按钮在输入框内，应位于发送按钮左侧');
    // 文字右界（输入区右缘 - 36）落在按钮左侧，不会被盖住。
    expect(entryRect.left,
        greaterThanOrEqualTo(entryInputRect.right - 36 - 0.01),
        reason: '文字右界应落在展开按钮左侧（contentPadding.right = 36）');
    expect(shellRect.right, closeTo(390 - 12, 0.5),
        reason: '撤销右侧入口后外壳右缘仍应距屏幕右缘 12');
    expect(tester.takeException(), isNull);
  });

  testWidgets('展开按钮行数阈值：空输入与 1/2/3 行不显示、4/5 行显示；自动换行也算行',
      (tester) async {
    await _pumpChatPage(tester);
    final input = _findInput();
    Finder entry() => find.byKey(const ValueKey('ai-composer-expand'));

    // 空输入：不显示。
    expect(entry(), findsNothing, reason: '空输入不应显示展开按钮');
    expect(find.byTooltip('展开输入'), findsNothing);

    // 1 / 2 / 3 行：都不显示（逐行断言，避免阈值 off-by-one）。
    for (var lines = 1; lines <= 3; lines++) {
      await tester.enterText(input, List.filled(lines, '第$lines行').join('\n'));
      await tester.pump();
      expect(entry(), findsNothing, reason: '$lines 行时不应显示展开按钮');
      expect(find.byTooltip('展开输入'), findsNothing,
          reason: '$lines 行时不应显示展开按钮 tooltip');
    }

    // 4 行：显示（阈值边界）。
    await tester.enterText(input, List.filled(4, '第4行').join('\n'));
    await tester.pump();
    expect(entry(), findsOneWidget, reason: '4 行时应显示展开按钮');
    expect(find.byTooltip('展开输入'), findsOneWidget);

    // 5 行：仍显示。
    await tester.enterText(input, List.filled(5, '第5行').join('\n'));
    await tester.pump();
    expect(entry(), findsOneWidget, reason: '5 行仍应显示展开按钮');

    // 降回 3 行：隐藏（不是「出现过就一直显示」）。
    await tester.enterText(input, List.filled(3, '第3行').join('\n'));
    await tester.pump();
    expect(entry(), findsNothing, reason: '降回 3 行后应隐藏展开按钮');

    // 自动换行也计入行数：30 个汉字约 3 行（不显示），60 个约 5 行（显示）。
    // 输入框文本可用宽度 ≈ 390-24-12-98-36 = 220px，16px 汉字约 13 字/行。
    await tester.enterText(input, List.filled(30, '汉').join());
    await tester.pump();
    expect(entry(), findsNothing, reason: '自动折成约 3 行时不应显示展开按钮');
    await tester.enterText(input, List.filled(60, '汉').join());
    await tester.pump();
    expect(entry(), findsOneWidget, reason: '自动折成约 5 行时应显示展开按钮');
    expect(tester.takeException(), isNull);
  });

  testWidgets('自动变高：普通模式约 5.5 行封顶，8 行不再长高', (tester) async {
    await _pumpChatPage(tester);
    final input = _findInput();
    final line = _lineHeight(tester);
    final h1 = _animHeight(tester);
    expect(h1, closeTo(line + _kInputVerticalPadding, 1),
        reason: '1 行输入框高度 = 行高 + 上下内边距');

    await tester.enterText(input, List.filled(6, '第X行内容').join('\n'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    final h6 = _animHeight(tester);
    expect(h6 - h1, closeTo(line * 4.5, line * 0.3),
        reason: '6 行文本显示高度应停在 5.5 行（1 行 → 5.5 行 = 4.5 行增量），'
            '实测 h1=$h1 h6=$h6 line=$line');

    await tester.enterText(input, List.filled(8, '第Y行内容').join('\n'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    expect(_animHeight(tester), closeTo(h6, 0.5),
        reason: '超过 5.5 行后高度不再增长，超出部分由输入框内部滚动');
    final field = tester.widget<TextField>(input);
    expect(field.maxLines, 6, reason: '普通模式交给 TextField 自己滚动');
    expect(field.minLines, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('变高有 800ms 过渡：400ms 时高度介于 1 行与 5.5 行之间', (tester) async {
    await _pumpChatPage(tester);
    final input = _findInput();
    final line = _lineHeight(tester);
    final h1 = _animHeight(tester);
    final target = h1 + line * 4.5;

    await tester.enterText(input, List.filled(6, '第X行内容').join('\n'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final mid = _animHeight(tester);
    expect(mid, greaterThan(h1 + 1),
        reason: '400ms 时不能还停在 1 行高度（说明是渐变而非跳变），实测 $mid');
    expect(mid, lessThan(target - 1),
        reason: '400ms 时不能已到目标高度（说明是渐变而非跳变），实测 $mid');

    await tester.pump(const Duration(milliseconds: 500));
    expect(_animHeight(tester), closeTo(target, 1),
        reason: '800ms 后到达 5.5 行高度');
    expect(tester.takeException(), isNull);
  });

  testWidgets('清空输入后变矮同样有 800ms 过渡', (tester) async {
    await _pumpChatPage(tester);
    final input = _findInput();
    final line = _lineHeight(tester);
    final h1 = _animHeight(tester);
    final target = h1 + line * 4.5;

    await tester.enterText(input, List.filled(6, '第X行内容').join('\n'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    expect(_animHeight(tester), closeTo(target, 1));

    await tester.enterText(input, '');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final mid = _animHeight(tester);
    expect(mid, greaterThan(h1 + 1),
        reason: '清空 400ms 后应仍在变矮途中（未回到 1 行），实测 $mid');
    expect(mid, lessThan(target - 1),
        reason: '清空 400ms 后应已开始变矮（低于 5.5 行），实测 $mid');

    await tester.pump(const Duration(milliseconds: 500));
    expect(_animHeight(tester), closeTo(h1, 0.5),
        reason: '800ms 后回到 1 行高度');
    expect(tester.takeException(), isNull);
  });

  testWidgets('真实发送后输入区变矮也是 800ms：加载态重建不丢 AnimatedSize',
      (tester) async {
    // 发送路径需要真实 controller；用 gate 卡住 HTTP，避免网络。
    const id = 'composer-style-send';
    final gate = Completer<LlmResponse>();
    final ctrl = AiConversationController.restoreForTesting({
      'id': id,
      'title': id,
      'version': 2,
      'displayMessages': [AiChatMessage.user('历史消息').toJson()],
      'history': <dynamic>[],
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      return gate.future;
    });
    _cleanUpController(tester, ctrl, gate);
    AiConversationRegistry.instance.cacheForTesting(ctrl);
    await AiConversationStore.saveLastActiveId(id);
    await _pumpChatPage(tester, conversationId: id);

    final input = _findInput();
    final send = _findSend();
    final line = _lineHeight(tester);
    final h1 = _animHeight(tester);
    final target = h1 + line * 4.5;

    await tester.enterText(input, List.filled(6, '待发送正文').join('\n'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    expect(_animHeight(tester), closeTo(target, 1),
        reason: '发送前输入区应已长到 5.5 行');

    expect(send.hitTestable(), findsOneWidget);
    await tester.tap(send);
    await tester.pump();
    // `_send()` 会先 await 提示词设置初始化，再清空输入；有界等待清空发生。
    await _waitUntil(
      tester,
      () => tester.widget<TextField>(input).controller!.text.isEmpty,
      what: '发送清空输入框',
    );
    final shrinkStart = _animHeight(tester);
    expect(shrinkStart, lessThanOrEqualTo(target + 1),
        reason: '输入已清空，高度应从 5.5 行开始回落，实测 $shrinkStart');

    await tester.pump(const Duration(milliseconds: 400));
    final mid = _animHeight(tester);
    expect(mid, greaterThan(h1 + 1),
        reason: '发送后 400ms 应仍在变矮途中，实测 $mid');
    expect(mid, lessThan(shrinkStart - 1),
        reason: '发送后 400ms 必须已经变矮，实测 $mid vs $shrinkStart');

    await tester.pump(const Duration(milliseconds: 500));
    expect(_animHeight(tester), closeTo(h1, 0.5),
        reason: '800ms 后回到 1 行高度（加载态重建不能打断动画）');
    expect(tester.widget<TextField>(input).controller!.text, isEmpty);
    expect(tester.widget<TextField>(input).enabled, isNot(false));
    expect(tester.takeException(), isNull);

    gate.complete(const LlmResponse(content: '完成'));
    await _settle(tester, frames: 10);
  });

  testWidgets('键盘紧凑模式：上限仍是 3 行', (tester) async {
    await _pumpChatPage(tester);
    final input = _findInput();
    final line = _lineHeight(tester);
    final h1 = _animHeight(tester);

    await tester.enterText(input, List.filled(6, '第X行内容').join('\n'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
    expect(_animHeight(tester), closeTo(h1 + line * 4.5, line * 0.3));

    // 键盘弹出：可用高度 844-400=444 < 500 → compactComposer。
    tester.view.viewInsets = const FakeViewPadding(bottom: 400);
    addTearDown(tester.view.reset);
    await tester.pump();
    await tester.pump();
    expect(tester.widget<TextField>(input).maxLines, 3);
    await tester.pump(const Duration(milliseconds: 900));
    expect(_animHeight(tester), closeTo(line * 3 + _kInputVerticalPadding, 1),
        reason: '紧凑模式输入区最高 3 行');
    expect(tester.takeException(), isNull);
  });

  testWidgets('左右滑动提示：无导航桥时不显示', (tester) async {
    // 不注册 AiMainNavBridge：横滑不可用，提示了也切不动，必须不渲染。
    await _pumpChatPage(tester);
    expect(tester.getSize(find.byType(MaterialApp)), const Size(390, 844),
        reason: 'setSurfaceSize(390,844) 必须真的生效');
    expect(find.text(_kSwipeHintText), findsNothing,
        reason: '无桥时横滑不生效，输入区不应出现横滑提示');
    expect(tester.takeException(), isNull);
  });

  testWidgets('左右滑动提示：有桥且空输入时显示、不挡点按、有字即隐藏', (tester) async {
    final bridge = _FakeSwipeHintNavBridge();
    StateController.put<AiMainNavBridge>(bridge);
    addTearDown(() => StateController.remove<AiMainNavBridge>());
    await _pumpChatPage(tester);
    expect(tester.getSize(find.byType(MaterialApp)), const Size(390, 844),
        reason: 'setSurfaceSize(390,844) 必须真的生效');

    // a) 空输入：提示与左侧 hint「输入消息...」并存。
    final hint = find.text(_kSwipeHintText);
    expect(hint, findsOneWidget, reason: '有桥 + 空输入应显示横滑提示');
    expect(find.text('输入消息...'), findsOneWidget,
        reason: 'hint 文案保持不变，二者一左一右并存');

    // b) 样式：labelSmall + onSurfaceVariant@0.6（淡色小字）。
    final hintWidget = tester.widget<Text>(hint);
    final theme = Theme.of(tester.element(hint));
    expect(hintWidget.style?.fontSize, theme.textTheme.labelSmall?.fontSize);
    expect(hintWidget.style?.color,
        theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6));

    // c) 不挡输入：IgnorePointer 让提示不进命中路径。
    expect(hint.hitTestable(), findsNothing,
        reason: '提示必须被 IgnorePointer 包住，不能抢点按 / 长按选字 / 横滑');

    // d) 几何：叠在输入框右缘内侧，右缘到发送按钮左缘留 4–8px、不重叠。
    final hintRect = tester.getRect(hint);
    final inputRect = tester.getRect(_findInput());
    final sendRect = tester.getRect(_findSend());
    expect(hintRect.left, greaterThan(inputRect.left),
        reason: '提示应落在空白输入区右侧，而不是覆盖左侧文字起点');
    expect(hintRect.right, lessThanOrEqualTo(inputRect.right));
    final rightGap = inputRect.right - hintRect.right;
    expect(rightGap, greaterThanOrEqualTo(4),
        reason: '提示右缘距输入区右缘应 ≥4px，实测 $rightGap');
    expect(rightGap, lessThanOrEqualTo(8),
        reason: '提示右缘不应超过输入区右缘 8px，实测 $rightGap');
    expect(hintRect.right, lessThan(sendRect.left),
        reason: '提示右缘 ${hintRect.right} 必须小于发送按钮左缘 ${sendRect.left}');

    // d2) 113 第 2 轮：空输入时展开按钮不显示（只在 ≥4 行显示），所以与横滑
    //     提示不会同时出现，谈不上重叠；这里断言它确实没有渲染。
    expect(find.byKey(const ValueKey('ai-composer-expand')), findsNothing,
        reason: '空输入时展开按钮不得显示（与横滑提示不同时出现）');
    expect(hintRect.overlaps(sendRect), isFalse,
        reason: '横滑提示不得与发送按钮重叠');

    // e) 点按提示所在位置穿透到输入框，不报错。
    await tester.tapAt(hintRect.center);
    await _settle(tester, frames: 4);
    expect(tester.takeException(), isNull);

    // f) 有字即隐藏；清空后恢复。
    await tester.enterText(_findInput(), '你好');
    await tester.pump();
    expect(find.text(_kSwipeHintText), findsNothing,
        reason: '输入框有字后提示必须让位于正文');
    await tester.enterText(_findInput(), '');
    await tester.pump();
    expect(find.text(_kSwipeHintText), findsOneWidget,
        reason: '清空输入后提示应恢复');

    // g) 4 行时：横滑提示让位、展开按钮出现（113 第 2 轮：二者不会同时出现）。
    await tester.enterText(_findInput(), List.filled(4, '四行提示').join('\n'));
    await tester.pump();
    expect(find.text(_kSwipeHintText), findsNothing,
        reason: '多行输入时横滑提示必须隐藏');
    expect(find.byKey(const ValueKey('ai-composer-expand')), findsOneWidget,
        reason: '4 行时展开按钮应显示');
    expect(tester.takeException(), isNull);
  });
}

// ---------------------------------------------------------------------------
// 页面驱动与断言辅助
// ---------------------------------------------------------------------------

/// 手机画布（Live 绑定下必须用 setSurfaceSize，physicalSize 不驱动 MediaQuery）。
Future<void> _usePhoneSurface(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(390, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

/// 有界推帧：AiChatPage 加载期有无限转圈，pumpAndSettle 永不返回。
Future<void> _settle(WidgetTester tester, {int frames = 20}) async {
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
  await _settle(tester);
  expect(find.byKey(const ValueKey('ai-message-input')), findsOneWidget,
      reason: '会话应加载完成并渲染出输入区');
  // 草稿是跨用例持久化的：上一个用例留下的多行草稿会把输入区恢复成 5.5 行，
  // 让「从 1 行开始」的几何断言失真。每个用例先清空并等回落到 1 行同一初始态。
  final input = _findInput();
  if (tester.widget<TextField>(input).controller!.text.isNotEmpty) {
    await tester.enterText(input, '');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 900));
  }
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

Finder _findInput() => find.byKey(const ValueKey('ai-message-input'));

Finder _findSend() => find.byKey(const ValueKey('ai-message-send'));

/// 输入区高度动画的宿主（AnimatedSize 的实际布局高度）。
Finder _animArea() => find.byKey(const ValueKey('ai-composer-autoheight'));

Finder _composerShell() => find
    .descendant(
      of: find.byKey(const ValueKey('ai-composer-swipe')),
      matching: find.byType(DecoratedBox),
    )
    .first;

Finder _tagButton() => find.byWidgetPredicate(
    (w) => w is IconButton && w.tooltip == '提示词标签');

Finder _imageButton() => find.byWidgetPredicate(
    (w) => w is IconButton && w.tooltip == '发送图片');

Finder _tagIcon() =>
    find.descendant(of: _tagButton(), matching: find.byType(Icon));

Finder _imageIcon() =>
    find.descendant(of: _imageButton(), matching: find.byType(Icon));

double _animHeight(WidgetTester tester) => tester.getSize(_animArea()).height;

/// 行高：与实现同源（bodyLarge.fontSize × height，乘 textScaler）。
double _lineHeight(WidgetTester tester) {
  final ctx = tester.element(_findInput());
  final style = Theme.of(ctx).textTheme.bodyLarge;
  final fontSize = style?.fontSize ?? 16;
  final height = style?.height ?? 1.4;
  return MediaQuery.textScalerOf(ctx).scale(fontSize) * height;
}

/// controller / 真实 IO 的有界清理（与生成工作流用例同构）。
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

/// 只提供导航桥身份（让 `navBridge != null` 成立）的假桥；本文件不关注换页
/// 方向，只关心提示的显隐与几何。
class _FakeSwipeHintNavBridge extends AiMainNavBridge {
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
