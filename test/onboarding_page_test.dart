import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/library_view_selector.dart';
import 'package:picakeep/foundation/onboarding_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/pages/auth_page.dart';
import 'package:picakeep/pages/main_page.dart';
import 'package:picakeep/pages/onboarding/onboarding_page.dart';

Widget _app({
  Future<void> Function(Map<int, String>)? writeCompletion,
  VoidCallback? onFinished,
  Future<void> Function()? quitApplication,
  double textScale = 1,
}) {
  return MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.blue, useMaterial3: true),
    builder: (context, child) {
      return MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: TextScaler.linear(textScale),
        ),
        child: child!,
      );
    },
    home: OnboardingPage(
      writeCompletion: writeCompletion,
      onFinished: onFinished,
      quitApplication: quitApplication,
    ),
  );
}

typedef _PatchWriter = Future<void> Function(Map<int, String> patch);

/// 记录写完即成功的假落盘实现。
_PatchWriter _recordingWriter(List<Map<int, String>> sink) {
  return (patch) async {
    sink.add(Map<int, String>.of(patch));
  };
}

const _nextKey = ValueKey('onboarding-next');
const _backKey = ValueKey('onboarding-back');
const _finishKey = ValueKey('onboarding-finish');
const _ackKey = ValueKey('onboarding-notice-ack');
const _ackRowKey = ValueKey('onboarding-notice-ack-row');
const _countdownKey = ValueKey('onboarding-notice-countdown');

ValueKey<String> _optionKey(int settingIndex, String value) =>
    ValueKey<String>('onboarding-option-$settingIndex-$value');

/// 点一次「继续」并等页面切换动画结束。
///
/// 进入「使用须知」后倒计时**不会**被这段时间吃掉：切换动画约 220ms，而第一
/// 次 tick 在 1s 后（`pumpAndSettle` 在动画结束、无新帧时就会返回）。
Future<void> _next(WidgetTester tester) async {
  await tester.tap(find.byKey(_nextKey));
  await tester.pumpAndSettle();
}

Future<void> _back(WidgetTester tester) async {
  await tester.tap(find.byKey(_backKey));
  await tester.pumpAndSettle();
}

/// 滚到目标控件再操作（引导页在大字号 / 小屏下是可滚动的）。
Future<void> _ensureVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

/// 长按「复选框所在行」指定的**按住**时长。
///
/// 页面用 [Listener] 从 pointer down 开始计时，按住满 2 秒即算一次有效长按；
/// 因此这里按下后直接 `pump` 目标时长再抬起，不需要额外的长按识别时间。
Future<void> _holdAckRow(WidgetTester tester, Duration holdDuration) async {
  final row = find.byKey(_ackRowKey);
  await _ensureVisible(tester, row);
  final gesture = await tester.startGesture(tester.getCenter(row));
  await tester.pump(holdDuration);
  await gesture.up();
  await tester.pump();
}

/// 两次有效长按（每次按住 ≥2 秒）跳过倒计时——页面自带的测试后门。
Future<void> _skipNoticeCountdown(WidgetTester tester) async {
  await _holdAckRow(tester, const Duration(seconds: 2));
  await _holdAckRow(tester, const Duration(seconds: 2));
}

Future<void> _acknowledge(WidgetTester tester) async {
  final ack = find.byKey(_ackKey);
  await _ensureVisible(tester, ack);
  await tester.tap(ack);
  await tester.pump();
}

/// welcome → notice →（跳过倒计时 + 勾选 + 继续）→ appearance。
Future<void> _toAppearance(WidgetTester tester) async {
  await _next(tester);
  expect(find.text('使用须知'), findsOneWidget);
  await _skipNoticeCountdown(tester);
  await _acknowledge(tester);
  await _next(tester);
}

Future<void> _toComicsList(WidgetTester tester) async {
  await _toAppearance(tester);
  await _next(tester);
}

Future<void> _toFinish(WidgetTester tester) async {
  await _toComicsList(tester);
  await _next(tester);
}

/// 点一个选项行（先滚到可见，避免大字号/小屏下点空）。
Future<void> _selectOption(
  WidgetTester tester,
  int settingIndex,
  String value,
) async {
  final option = find.byKey(_optionKey(settingIndex, value));
  await _ensureVisible(tester, option);
  await tester.tap(option);
  await tester.pumpAndSettle();
}

const _themeEntryKey = ValueKey('onboarding-theme-entry');
const _themeValueKey = ValueKey('onboarding-theme-value');
const _themePanelKey = ValueKey('onboarding-theme-panel');

// ── 外观页双列 / 底部指示点的结构 key ──────────────────────────────────────
const _indicatorKey = ValueKey('onboarding-step-indicator');
const _appearanceGridKey = ValueKey('onboarding-appearance-grid');
const _appearanceSingleColumnKey =
    ValueKey('onboarding-appearance-single-column');
const _appearanceLeftColumnKey =
    ValueKey('onboarding-appearance-column-left');
const _appearanceRightColumnKey =
    ValueKey('onboarding-appearance-column-right');

ValueKey<String> _appearancePanelKey(int settingIndex) =>
    ValueKey<String>('onboarding-appearance-panel-$settingIndex');

/// 打开主题弹窗并选中一档（主题是「一行入口 + 弹窗」，不再内联 13 行）。
Future<void> _selectTheme(WidgetTester tester, String value) async {
  await _ensureVisible(tester, find.byKey(_themeEntryKey));
  await tester.tap(find.byKey(_themeEntryKey));
  await tester.pumpAndSettle();
  expect(find.byType(Dialog), findsOneWidget, reason: '点入口应弹出主题面板');
  final option = find.byKey(_optionKey(27, value));
  await tester.ensureVisible(option);
  await tester.pumpAndSettle();
  await tester.tap(option);
  await tester.pumpAndSettle();
  expect(find.byType(Dialog), findsNothing, reason: '选完应关闭面板');
}

/// 主题入口副标题当前显示的档位文案（`dynamic` / `red` …）。
String _themeEntryValue(WidgetTester tester) {
  return tester.widget<Text>(find.byKey(_themeValueKey)).data!;
}

/// 选项行是否处于选中态。
///
/// 选中态有两种渲染：主题弹窗（以及单列回退时）复用共享 `LibraryViewSelectorTile`，
/// 尾部有 `check_circle_rounded`；外观页双列的紧凑行按用户要求去掉了尾部勾
/// （勾会占掉 28px、让 4 字档位名折行），选中只靠 `secondaryContainer` 铺底 +
/// 图标块变浅表达，所以这里两种都认。
bool _isSelected(WidgetTester tester, int settingIndex, String value) {
  final option = find.byKey(_optionKey(settingIndex, value));
  if (find
      .descendant(of: option, matching: find.byIcon(Icons.check_circle_rounded))
      .evaluate()
      .isNotEmpty) {
    return true;
  }
  final colors = Theme.of(tester.element(option)).colorScheme;
  return find
      .descendant(
        of: option,
        matching: find.byWidgetPredicate((widget) {
          if (widget is! Container) return false;
          final decoration = widget.decoration;
          return decoration is BoxDecoration &&
              decoration.color == colors.secondaryContainer;
        }),
      )
      .evaluate()
      .isNotEmpty;
}

bool _nextEnabled(WidgetTester tester) {
  final button = tester.widget<FilledButton>(find.byKey(_nextKey));
  return button.onPressed != null;
}

Checkbox _ackCheckbox(WidgetTester tester) =>
    tester.widget<Checkbox>(find.byKey(_ackKey));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('首屏是欢迎步：五个指示点、无跳过按钮、首步没有返回', (tester) async {
    final patches = <Map<int, String>>[];
    await tester.pumpWidget(_app(writeCompletion: _recordingWriter(patches)));
    await tester.pumpAndSettle();

    expect(find.text('欢迎使用 PicaKeep'), findsOneWidget);
    expect(find.text('继续'), findsOneWidget);
    expect(find.text('跳过'), findsNothing, reason: 'A3：不做跳过按钮');
    expect(find.byKey(_backKey), findsNothing);
    for (var i = 0; i < 5; i++) {
      expect(find.byKey(ValueKey('onboarding-step-dot-$i')), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('步骤指示点：在底部「返回 / 继续」行正中间水平居中', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();

    final screenWidth = tester.getSize(find.byType(Scaffold)).width;
    final indicator = find.byKey(_indicatorKey);
    expect(indicator, findsOneWidget);

    // 首步没有「返回」，只有右侧「继续」——指示点仍在屏幕水平中心。
    expect(
      tester.getCenter(indicator).dx,
      moreOrLessEquals(screenWidth / 2, epsilon: 0.5),
      reason: '指示点要以整行中心为锚点，不能随按钮宽度偏移',
    );
    expect(
      tester.getCenter(indicator).dy,
      moreOrLessEquals(tester.getCenter(find.byKey(_nextKey)).dy, epsilon: 1),
      reason: '指示点应与返回/继续在同一行（底部栏中间那一带）',
    );

    // 第 2 步出现「返回」，左右按钮宽度不同，指示点仍在屏幕水平中心。
    await _next(tester);
    expect(find.byKey(_backKey), findsOneWidget);
    expect(
      tester.getCenter(indicator).dx,
      moreOrLessEquals(screenWidth / 2, epsilon: 0.5),
    );
    expect(
      tester.getCenter(indicator).dy,
      moreOrLessEquals(tester.getCenter(find.byKey(_backKey)).dy, epsilon: 1),
    );
    expect(
      tester.getCenter(indicator).dy,
      moreOrLessEquals(tester.getCenter(find.byKey(_nextKey)).dy, epsilon: 1),
    );
    expect(tester.takeException(), isNull);

    // 离开「使用须知」取消倒计时（避免测试尾残留 pending timer）。
    await _back(tester);
  });

  testWidgets('五步顺序：欢迎 → 使用须知 → 外观 → 漫画列表 → 完成', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();

    await _next(tester);
    expect(find.text('使用须知'), findsOneWidget);
    expect(find.byKey(_backKey), findsOneWidget);

    await _back(tester);
    expect(find.text('欢迎使用 PicaKeep'), findsOneWidget);

    await _toAppearance(tester);
    expect(find.text('外观'), findsOneWidget);

    await _next(tester);
    expect(find.text('漫画列表显示方式'), findsOneWidget);

    await _next(tester);
    expect(find.text('准备就绪'), findsOneWidget);
    expect(find.byKey(_finishKey), findsOneWidget);
    expect(find.byKey(_nextKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('使用须知：倒计时期间复选框与「继续」都禁用，30 秒结束后才能勾选', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();

    await _next(tester);
    expect(find.text('使用须知'), findsOneWidget);
    expect(
      find.textContaining('使用在线源时，内容由对应源站提供'),
      findsOneWidget,
      reason: '第 7 条必须覆盖在线源的账号/内容边界（用户第二轮补充）',
    );

    // 初始：复选框禁用且未勾选、「继续」禁用、显示 30s。
    expect(_ackCheckbox(tester).onChanged, isNull);
    expect(_ackCheckbox(tester).value, isFalse);
    expect(_nextEnabled(tester), isFalse, reason: '未勾选时「继续」禁用');
    expect(find.byKey(_countdownKey), findsOneWidget);
    expect(find.text('（30s）'), findsOneWidget);

    // 倒计时期间点复选框无效。
    await _ensureVisible(tester, find.byKey(_ackKey));
    await tester.tap(find.byKey(_ackKey));
    await tester.pump();
    expect(_ackCheckbox(tester).value, isFalse);

    // 推进 31 秒：倒计时结束。
    await tester.pump(const Duration(seconds: 31));
    await tester.pump();
    expect(find.byKey(_countdownKey), findsNothing);
    expect(_ackCheckbox(tester).onChanged, isNotNull);

    // 未勾选时「继续」仍禁用。
    expect(_nextEnabled(tester), isFalse);

    // 勾选后才能继续。
    await tester.tap(find.byKey(_ackKey));
    await tester.pump();
    expect(_ackCheckbox(tester).value, isTrue);
    expect(_nextEnabled(tester), isTrue);

    await _next(tester);
    expect(find.text('外观'), findsOneWidget);
  });

  testWidgets('使用须知：离开再进入，倒计时与勾选状态从头开始', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _next(tester);

    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(find.text('（25s）'), findsOneWidget);

    await _back(tester);
    expect(find.text('欢迎使用 PicaKeep'), findsOneWidget);

    await _next(tester);
    expect(find.text('（30s）'), findsOneWidget, reason: '重新进入必须重新计时');
    expect(_ackCheckbox(tester).onChanged, isNull);
    expect(_ackCheckbox(tester).value, isFalse);

    // 离开该步以取消计时器（避免测试尾残留 pending timer）。
    await _back(tester);
  });

  testWidgets('使用须知：长按两次（每次按住 ≥2 秒）跳过倒计时；不足两次不算；全程无提示', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _next(tester);

    // 只按满一次：不跳过。
    await _holdAckRow(tester, const Duration(seconds: 2));
    expect(find.byKey(_countdownKey), findsOneWidget);
    expect(_nextEnabled(tester), isFalse);

    // 按住 1.9 秒就松手：不算有效长按。
    await _holdAckRow(tester, const Duration(milliseconds: 1900));
    expect(find.byKey(_countdownKey), findsOneWidget);

    // 第二次有效长按（恰好按满 2 秒）：倒计时立即归零并解锁。
    await _holdAckRow(tester, const Duration(seconds: 2));
    expect(find.byKey(_countdownKey), findsNothing);
    expect(_ackCheckbox(tester).onChanged, isNotNull);
    expect(find.byType(SnackBar), findsNothing, reason: '仅测试用后门，不得有任何提示');
    expect(find.textContaining('长按'), findsNothing);
    expect(find.textContaining('跳过'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('使用须知：两次按住 1.9 秒都不算有效长按，倒计时仍在', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _next(tester);

    await _holdAckRow(tester, const Duration(milliseconds: 1900));
    await _holdAckRow(tester, const Duration(milliseconds: 1900));

    expect(find.byKey(_countdownKey), findsOneWidget);
    expect(_ackCheckbox(tester).onChanged, isNull, reason: '未满 2 秒不得解锁复选框');
    expect(_nextEnabled(tester), isFalse);
    expect(tester.takeException(), isNull);

    // 离开该步以取消倒计时计时器（避免测试尾残留 pending timer）。
    await _back(tester);
  });

  testWidgets('外观页：主题为一行入口，其余 4 项为双列，默认按当前设置预选',
      (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _toAppearance(tester);

    expect(find.text('外观'), findsOneWidget);
    for (final title in <String>[
      '主题选择',
      '深色模式',
      '纯黑色模式',
      '卡片显示模式',
      '字号',
    ]) {
      expect(find.text(title), findsOneWidget, reason: '缺少「$title」设置项');
    }

    // 默认值：主题 dynamic(0)、深色跟随系统(0)、纯黑关(0)、卡片详细(0)、字号标准(2)、
    // 列表连续(0)。主题不再是内联选项行，当前档位显示在入口副标题上。
    expect(_themeEntryValue(tester), 'dynamic');
    expect(_isSelected(tester, 32, '0'), isTrue);
    expect(_isSelected(tester, 84, '0'), isTrue);
    expect(_isSelected(tester, 44, '0'), isTrue);
    expect(_isSelected(tester, 207, '2'), isTrue);

    // 主题 13 档不再直接摊在页面上（13 行选项会占掉大半页，必须点入口才展开）。
    for (var i = 0; i < 13; i++) {
      expect(find.byKey(_optionKey(27, '$i')), findsNothing);
    }
    // 默认窗口走双列；12 行档位都还在（深色 3 + 纯黑 2 + 卡片显示 2 + 字号 5）。
    expect(find.byKey(_appearanceGridKey), findsOneWidget);
    for (final option in <List<String>>[
      <String>['32', '0'],
      <String>['32', '1'],
      <String>['32', '2'],
      <String>['84', '0'],
      <String>['84', '1'],
      <String>['44', '0'],
      <String>['44', '1'],
      <String>['207', '0'],
      <String>['207', '1'],
      <String>['207', '2'],
      <String>['207', '3'],
      <String>['207', '4'],
    ]) {
      expect(
        find.byKey(_optionKey(int.parse(option[0]), option[1])),
        findsOneWidget,
        reason: '双列应展示 ${option[0]} 的第 ${option[1]} 档',
      );
    }
    // 双列使用去掉尾部勾的紧凑行（勾占 28px，会让「跟随系统」这类 4 字档位名
    // 折行），因此外观页不再复用带勾的 LibraryViewSelectorTile；
    // 单列回退用例见 320dp + 2 倍字号那条。
    expect(
      find.byWidgetPredicate((widget) => widget is LibraryViewSelectorTile),
      findsNothing,
      reason: '双列紧凑行去掉尾部勾，避免勾占位让 4 字档位名折行',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('外观页：4 项分两列独立流动（左：深色/卡片显示，右：纯黑/字号），主题保持整行',
      (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _toAppearance(tester);

    final darkMode = find.byKey(_appearancePanelKey(32));
    final pureBlack = find.byKey(_appearancePanelKey(84));
    final displayMode = find.byKey(_appearancePanelKey(44));
    final textScale = find.byKey(_appearancePanelKey(207));
    for (final panel in <Finder>[darkMode, pureBlack, displayMode, textScale]) {
      expect(panel, findsOneWidget);
    }

    // 结构：Row(crossAxisAlignment.start) > [Expanded(Column 左列), 间距,
    // Expanded(Column 右列)]，两列内部都 stretch。
    final grid = tester.widget<Row>(find.byKey(_appearanceGridKey));
    expect(grid.crossAxisAlignment, CrossAxisAlignment.start);
    expect(
      tester
          .widget<Column>(find.byKey(_appearanceLeftColumnKey))
          .crossAxisAlignment,
      CrossAxisAlignment.stretch,
    );
    expect(
      tester
          .widget<Column>(find.byKey(_appearanceRightColumnKey))
          .crossAxisAlignment,
      CrossAxisAlignment.stretch,
    );

    // 左列：深色模式 → 卡片显示模式；右列：纯黑色模式 → 字号。
    expect(
      find.descendant(
        of: find.byKey(_appearanceLeftColumnKey),
        matching: darkMode,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_appearanceLeftColumnKey),
        matching: displayMode,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_appearanceRightColumnKey),
        matching: pureBlack,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_appearanceRightColumnKey),
        matching: textScale,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_appearanceRightColumnKey),
        matching: darkMode,
      ),
      findsNothing,
      reason: '深色模式属于左列，不应被放进右列',
    );

    // 两列等宽、列顶对齐；列内第 2 个面板在第 1 个下方（不再按行对齐）。
    final darkRect = tester.getRect(darkMode);
    final pureBlackRect = tester.getRect(pureBlack);
    final displayRect = tester.getRect(displayMode);
    final textScaleRect = tester.getRect(textScale);
    expect(
      darkRect.width,
      moreOrLessEquals(pureBlackRect.width, epsilon: 0.5),
      reason: '两列必须等宽',
    );
    expect(
      darkRect.top,
      moreOrLessEquals(pureBlackRect.top, epsilon: 0.5),
      reason: '两列顶边对齐',
    );
    expect(
      displayRect.top,
      greaterThan(darkRect.bottom),
      reason: '左列第 2 个面板应在第 1 个下方',
    );

    // 瀑布流核心：字号紧贴纯黑面板下方，只隔面板间距（12px），而不是等左列
    // 卡片显示模式排完再一起开始。
    expect(
      textScaleRect.top - pureBlackRect.bottom,
      moreOrLessEquals(12, epsilon: 0.5),
      reason: '字号应紧贴纯黑面板下方，只留 12px 面板间距',
    );
    expect(
      textScaleRect.top,
      lessThan(displayRect.top),
      reason: '纯黑档位比深色少一行，右列第 2 个面板应高于左列第 2 个',
    );

    // 主题仍是整行入口：宽度 = 两列 + 列间距，且位于两列上方。
    final themeRect = tester.getRect(find.byKey(_themePanelKey));
    expect(
      themeRect.width,
      moreOrLessEquals(darkRect.width * 2 + 12, epsilon: 0.5),
      reason: '主题选择保持整行入口，不参与双列',
    );
    expect(themeRect.bottom, lessThan(darkRect.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('外观页：深色模式「禁用」隐藏纯黑时，右列只剩字号、不崩',
      (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _toAppearance(tester);

    await _selectOption(tester, 32, '1'); // 禁用
    expect(find.text('纯黑色模式'), findsNothing);
    expect(find.byKey(_appearancePanelKey(84)), findsNothing);
    expect(tester.takeException(), isNull);

    final darkMode = find.byKey(_appearancePanelKey(32));
    final displayMode = find.byKey(_appearancePanelKey(44));
    final textScale = find.byKey(_appearancePanelKey(207));
    final darkRect = tester.getRect(darkMode);
    final displayRect = tester.getRect(displayMode);
    final textScaleRect = tester.getRect(textScale);
    // 左列仍是「深色 → 卡片显示」，两列等宽。
    expect(
      find.descendant(
        of: find.byKey(_appearanceLeftColumnKey),
        matching: darkMode,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_appearanceLeftColumnKey),
        matching: displayMode,
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(_appearanceRightColumnKey),
        matching: textScale,
      ),
      findsOneWidget,
    );
    expect(
      darkRect.width,
      moreOrLessEquals(displayRect.width, epsilon: 0.5),
      reason: '两列必须等宽',
    );
    expect(
      textScaleRect.width,
      moreOrLessEquals(darkRect.width, epsilon: 0.5),
      reason: '右列与左列等宽',
    );
    // 右列只剩字号：从列顶开始，不留空位，也不与左列面板错位重叠。
    expect(
      textScaleRect.top,
      moreOrLessEquals(darkRect.top, epsilon: 0.5),
      reason: '纯黑隐藏后右列只剩字号，应从列顶开始',
    );
    expect(displayRect.top, greaterThan(darkRect.bottom));
    expect(tester.takeException(), isNull);

    // 回到「跟随系统」：纯黑重新出现在右列字号上方，字号仍紧跟纯黑。
    await _selectOption(tester, 32, '0');
    expect(find.byKey(_appearancePanelKey(84)), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(_appearanceRightColumnKey),
        matching: find.byKey(_appearancePanelKey(84)),
      ),
      findsOneWidget,
      reason: '纯黑恢复后应回到右列',
    );
    final restoredDarkRect = tester.getRect(darkMode);
    final pureBlackRect = tester.getRect(find.byKey(_appearancePanelKey(84)));
    expect(
      pureBlackRect.top,
      moreOrLessEquals(restoredDarkRect.top, epsilon: 0.5),
      reason: '两列顶边仍对齐',
    );
    expect(
      tester.getRect(textScale).top - pureBlackRect.bottom,
      moreOrLessEquals(12, epsilon: 0.5),
      reason: '字号应紧贴恢复显示的纯黑面板下方',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('外观页：320dp + 2 倍字号回退单列，复用带勾选项行且不溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _app(
        writeCompletion: _recordingWriter(<Map<int, String>>[]),
        textScale: 2,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await _toAppearance(tester);
    expect(find.text('外观'), findsOneWidget);

    // 320dp 扣掉内外边距只剩 240px 可用宽度 < 276，且 2 倍字号下 4 字档位名放不
    // 进半宽格子 → 回退单列；单列沿用带尾部勾的现成选项行（12 行）。
    expect(find.byKey(_appearanceSingleColumnKey), findsOneWidget);
    expect(find.byKey(_appearanceGridKey), findsNothing);
    expect(
      find.byWidgetPredicate((widget) => widget is LibraryViewSelectorTile),
      findsNWidgets(12),
      reason: '单列回退仍复用带勾的行（深色 3 + 纯黑 2 + 卡片显示 2 + 字号 5）',
    );
    for (final title in <String>['深色模式', '纯黑色模式', '卡片显示模式', '字号']) {
      expect(find.text(title), findsOneWidget);
    }
    // 单列顺序必须是：深色模式 → 纯黑色模式 → 卡片显示模式 → 字号。
    final darkTop = tester.getTopLeft(find.byKey(_optionKey(32, '0'))).dy;
    final pureBlackTop = tester.getTopLeft(find.byKey(_optionKey(84, '0'))).dy;
    final displayTop = tester.getTopLeft(find.byKey(_optionKey(44, '0'))).dy;
    final textScaleTop = tester.getTopLeft(find.byKey(_optionKey(207, '2'))).dy;
    expect(darkTop, lessThan(pureBlackTop), reason: '单列第 1 项应是深色模式');
    expect(pureBlackTop, lessThan(displayTop), reason: '纯黑色模式应紧随深色模式');
    expect(displayTop, lessThan(textScaleTop), reason: '字号应在卡片显示模式之后');
    // 滚到页面底部并点一次选项，确认大字号下不抛溢出。
    await _selectOption(tester, 207, '4');
    expect(_isSelected(tester, 207, '4'), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('外观页：点主题入口弹出 13 档面板，选一档后关闭且副标题更新', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _toAppearance(tester);

    await tester.tap(find.byKey(_themeEntryKey));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(
      find.descendant(of: find.byType(Dialog), matching: find.text('主题选择')),
      findsOneWidget,
      reason: '弹窗自带「主题选择」标题行',
    );
    for (var i = 0; i < 13; i++) {
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.byKey(_optionKey(27, '$i')),
        ),
        findsOneWidget,
        reason: '弹窗里应有第 $i 档主题',
      );
    }
    // 当前档位在弹窗内有选中态（check_circle_rounded）。
    expect(_isSelected(tester, 27, '0'), isTrue);
    expect(_themeEntryValue(tester), 'dynamic');

    await tester.tap(find.byKey(_optionKey(27, '2'))); // pink
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsNothing, reason: '选中后应关闭弹窗');
    expect(_themeEntryValue(tester), 'pink', reason: '入口副标题应显示新档位');
    expect(tester.takeException(), isNull);
  });

  testWidgets('外观页：选择只进草稿（appdata 不变），完成时按 27/32/84/44/207 一次提交', (tester) async {
    final patches = <Map<int, String>>[];
    final original = <int, String>{
      27: appdata.settings[27],
      32: appdata.settings[32],
      84: appdata.settings[84],
      44: appdata.settings[44],
      207: appdata.settings[207],
      25: appdata.settings[25],
    };
    await tester.pumpWidget(_app(
      writeCompletion: _recordingWriter(patches),
      onFinished: () {},
    ));
    await tester.pumpAndSettle();
    await _toAppearance(tester);

    await _selectTheme(tester, '2'); // pink
    expect(_themeEntryValue(tester), 'pink');
    await _selectOption(tester, 32, '2'); // 启用
    await _selectOption(tester, 84, '1'); // 开启纯黑
    await _selectOption(tester, 44, '1'); // 简略
    await _selectOption(tester, 207, '4'); // 特大

    for (final entry in <List<String>>[
      <String>['32', '2'],
      <String>['84', '1'],
      <String>['44', '1'],
      <String>['207', '4'],
    ]) {
      expect(
        _isSelected(tester, int.parse(entry[0]), entry[1]),
        isTrue,
        reason: '${entry[0]} 应显示为 ${entry[1]}',
      );
    }
    expect(appdata.settings[27], original[27], reason: '只改草稿，不直写 appdata');
    expect(appdata.settings[32], original[32]);
    expect(appdata.settings[84], original[84]);
    expect(appdata.settings[44], original[44]);
    expect(appdata.settings[207], original[207]);

    // 漫画列表页选择「分页」。
    await _next(tester);
    expect(find.text('漫画列表显示方式'), findsOneWidget);
    await _selectOption(tester, 25, '1');
    expect(_isSelected(tester, 25, '1'), isTrue);
    expect(appdata.settings[25], original[25], reason: '只改草稿，不直写 appdata');

    await _next(tester);
    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();

    expect(patches, hasLength(1));
    final patch = patches.single;
    expect(patch[kOnboardingCompletedSettingIndex], kOnboardingCompletedValue);
    expect(patch[kOnboardingThemeSettingIndex], '2');
    expect(patch[kOnboardingDarkModeSettingIndex], '2');
    expect(patch[kOnboardingPureBlackSettingIndex], '1');
    // settings[44] 是复合值：只换显示模式，卡片大小分量必须保留（默认 1.0）。
    expect(patch[kOnboardingComicTileDisplayModeSettingIndex], '1,1.0');
    expect(patch[kOnboardingAppTextScaleSettingIndex], '4');
    expect(patch[kOnboardingComicsListModeSettingIndex], '1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('外观页：显示模式写入 settings[44] 时保留卡片大小分量（复合值）', (tester) async {
    final patches = <Map<int, String>>[];
    final original = appdata.settings[44];
    // settings[44] = '<显示模式>,<卡片大小>'：卡片大小由设置页「漫画块大小」滑块
    // 维护。引导只换显示模式，不能把 1.25 重置成默认 1.0。
    appdata.settings[44] = '0,1.25';
    addTearDown(() => appdata.settings[44] = original);

    await tester.pumpWidget(_app(
      writeCompletion: _recordingWriter(patches),
      onFinished: () {},
    ));
    await tester.pumpAndSettle();
    await _toAppearance(tester);
    expect(_isSelected(tester, 44, '0'), isTrue);

    await _selectOption(tester, 44, '1');
    await _next(tester);
    await _next(tester);
    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();

    expect(patches.single[kOnboardingComicTileDisplayModeSettingIndex],
        '1,1.25');
    expect(tester.takeException(), isNull);
  });

  testWidgets('外观页：深色模式选「禁用」时隐藏纯黑色模式，回到跟随系统再出现', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _toAppearance(tester);

    await _selectOption(tester, 32, '1'); // 禁用
    expect(
      find.text('纯黑色模式'),
      findsNothing,
      reason: '禁用深色时纯黑没有效果，与原项目一致地不显示',
    );

    await _selectOption(tester, 32, '0'); // 跟随系统
    expect(find.text('纯黑色模式'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('漫画列表页：连续 / 分页两档，选择写入 settings[25]', (tester) async {
    final patches = <Map<int, String>>[];
    await tester.pumpWidget(_app(
      writeCompletion: _recordingWriter(patches),
      onFinished: () {},
    ));
    await tester.pumpAndSettle();
    await _toComicsList(tester);

    expect(find.text('漫画列表显示方式'), findsOneWidget);
    expect(_isSelected(tester, 25, '0'), isTrue);
    expect(_isSelected(tester, 25, '1'), isFalse);

    await _selectOption(tester, 25, '1');
    expect(_isSelected(tester, 25, '1'), isTrue);
    expect(_isSelected(tester, 25, '0'), isFalse);

    await _next(tester);
    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();
    expect(patches.single[kOnboardingComicsListModeSettingIndex], '1');
    expect(patches.single[kOnboardingCompletedSettingIndex], '1');
  });

  testWidgets('一路默认值也能完成：补丁只含完成标记', (tester) async {
    final patches = <Map<int, String>>[];
    var finished = false;
    await tester.pumpWidget(_app(
      writeCompletion: _recordingWriter(patches),
      onFinished: () => finished = true,
    ));
    await tester.pumpAndSettle();

    await _toFinish(tester);
    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();

    expect(patches, hasLength(1));
    expect(patches.single, <int, String>{
      kOnboardingCompletedSettingIndex: kOnboardingCompletedValue,
    });
    expect(finished, isTrue);
  });

  testWidgets('落盘失败：提示保存失败并留在本页，重试成功后才导航', (tester) async {
    var shouldFail = true;
    var finished = false;
    Map<int, String>? lastPatch;
    await tester.pumpWidget(_app(
      writeCompletion: (patch) async {
        lastPatch = Map<int, String>.of(patch);
        if (shouldFail) {
          throw SettingsCommitException('设置保存失败：磁盘已满（测试）');
        }
      },
      onFinished: () => finished = true,
    ));
    await tester.pumpAndSettle();

    await _toFinish(tester);
    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();

    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(find.byKey(const ValueKey('onboarding-save-error')), findsOneWidget);
    expect(finished, isFalse, reason: '失败不得假装完成并导航');
    expect(find.text('准备就绪'), findsOneWidget, reason: '应留在最后一步');

    shouldFail = false;
    await tester.tap(find.byKey(_finishKey));
    await tester.pumpAndSettle();
    expect(finished, isTrue);
    expect(lastPatch![kOnboardingCompletedSettingIndex], '1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('完成成功后才导航（落盘未完成前不跳）', (tester) async {
    final pending = Completer<void>();
    var finished = false;
    await tester.pumpWidget(_app(
      writeCompletion: (patch) => pending.future,
      onFinished: () => finished = true,
    ));
    await tester.pumpAndSettle();
    await _toFinish(tester);

    await tester.tap(find.byKey(_finishKey));
    await tester.pump();
    expect(finished, isFalse);

    pending.complete();
    await tester.pumpAndSettle();
    expect(finished, isTrue);
  });

  testWidgets('首步系统返回：先确认退出；取消留在引导，确认才执行退出', (tester) async {
    var quitCount = 0;
    await tester.pumpWidget(_app(
      writeCompletion: _recordingWriter(<Map<int, String>>[]),
      quitApplication: () async => quitCount++,
    ));
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('退出应用？'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('onboarding-quit-cancel')));
    await tester.pumpAndSettle();
    expect(find.text('退出应用？'), findsNothing);
    expect(find.text('欢迎使用 PicaKeep'), findsOneWidget);
    expect(quitCount, 0);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('onboarding-quit-confirm')));
    await tester.pumpAndSettle();
    expect(quitCount, 1);
  });

  testWidgets('非首步系统返回只回上一步，不弹退出确认', (tester) async {
    await tester.pumpWidget(
      _app(writeCompletion: _recordingWriter(<Map<int, String>>[])),
    );
    await tester.pumpAndSettle();
    await _next(tester);
    expect(find.text('使用须知'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('退出应用？'), findsNothing);
    expect(find.text('欢迎使用 PicaKeep'), findsOneWidget);
  });

  for (final size in <Size>[
    const Size(320, 568),
    const Size(375, 812),
    const Size(812, 375),
  ]) {
    testWidgets('$size + 1.8x 大字号：五步都能走完且无溢出', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_app(
        writeCompletion: _recordingWriter(<Map<int, String>>[]),
        textScale: 1.8,
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 使用须知：等满 30 秒再勾选（大字号下勾选框在滚动区底部）。
      await _next(tester);
      expect(find.text('使用须知'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 31));
      await tester.pump();
      await _ensureVisible(tester, find.byKey(_ackKey));
      await tester.tap(find.byKey(_ackKey));
      await tester.pump();
      expect(tester.takeException(), isNull);

      await _next(tester);
      expect(find.text('外观'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _next(tester);
      expect(find.text('漫画列表显示方式'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await _next(tester);
      expect(find.text('准备就绪'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  group('首启门（页面层 startupHome）', () {
    late String originalAppLock;
    late String originalCompleted;

    setUp(() {
      originalAppLock = appdata.settings[kStartupAppLockSettingIndex];
      originalCompleted = appdata.settings[kOnboardingCompletedSettingIndex];
    });

    tearDown(() {
      appdata.settings[kStartupAppLockSettingIndex] = originalAppLock;
      appdata.settings[kOnboardingCompletedSettingIndex] = originalCompleted;
    });

    test('锁关 × 未引导/已引导', () {
      appdata.settings[kStartupAppLockSettingIndex] = '0';

      appdata.settings[kOnboardingCompletedSettingIndex] = '0';
      expect(startupHome(), isA<OnboardingPage>());

      appdata.settings[kOnboardingCompletedSettingIndex] = '1';
      expect(startupHome(), isA<MainPage>());
    });

    test('锁开：首帧先到 AuthPage，首解后补判引导（不落回 AuthPage）', () {
      appdata.settings[kStartupAppLockSettingIndex] = '1';

      appdata.settings[kOnboardingCompletedSettingIndex] = '0';
      expect(startupHome(), isA<AuthPage>());
      expect(startupHome(appLockSatisfied: true), isA<OnboardingPage>());

      appdata.settings[kOnboardingCompletedSettingIndex] = '1';
      expect(startupHome(), isA<AuthPage>());
      expect(startupHome(appLockSatisfied: true), isA<MainPage>());
    });
  });
}