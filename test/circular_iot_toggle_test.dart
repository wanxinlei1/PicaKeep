// 「I/O 圆形开关」`CircularIotToggle` 的 widget 测试。
//
// 只测行为契约：几何 Rect、回调、语义、降动效、拖拽阈值、禁用态合成。
// 项目规约：全仓 0 处 matchesGoldenFile，这里也不引入 golden。
// 同理也不用 RepaintBoundary.toImage —— 实测在本项目测试环境会直接挂住，
// 因此"底盘半径契约"这类只能靠像素证伪的点没有被测试覆盖，详见对应用例注释。
//
// 2026-12-09 从 `test/ui_preview/ios_switch/ios_switch_test.dart` 搬来：组件本体
// 已进 `lib/components/circular_iot_toggle.dart`，所以测试也跟着进 `test/` 根目录，
// 与正式组件同处置。搬迁只改 import 与注释，用例与断言一条没动；同目录那份
// 原文件保留下来，内容是 `export` 本文件，避免同一套用例维护两份。
//
// 运行：flutter test test/circular_iot_toggle_test.dart
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';

/// 把受控组件包成一个能自己切换状态的宿主，模拟真实页面用法。
class _Host extends StatefulWidget {
  const _Host({
    this.initial = false,
    this.enabled = true,
    this.size = CircularIotToggleSize.regular,
    this.disableDrag = false,
    this.disablePulse = true,
    this.onChanged,
    this.disableAnimations = false,
  });

  final bool initial;
  final bool enabled;
  final double size;
  final bool disableDrag;
  final bool disablePulse;
  final ValueChanged<bool>? onChanged;
  final bool disableAnimations;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  late bool value = widget.initial;

  @override
  Widget build(BuildContext context) {
    final content = Center(
      child: CircularIotToggle(
        value: value,
        size: widget.size,
        enableDrag: !widget.disableDrag,
        enablePressPulse: !widget.disablePulse,
        enableHaptics: false,
        semanticLabel: '测试开关',
        onChanged: widget.enabled
            ? (next) {
                setState(() => value = next);
                widget.onChanged?.call(next);
              }
            : null,
      ),
    );
    return MaterialApp(
      theme: ThemeData(useMaterial3: true),
      home: MediaQuery(
        data: MediaQueryData(disableAnimations: widget.disableAnimations),
        child: Scaffold(body: content),
      ),
    );
  }
}

Future<void> _pumpHost(WidgetTester tester, _Host host) async {
  await tester.pumpWidget(host);
  await tester.pumpAndSettle();
}

/// 纵向拖拽一次：按下 → 分步移动 → 抬起。
///
/// 用真实的触摸指针事件而不是 `tester.drag`：组件用 Listener 读指针，
/// 这样测到的是真实指针路径，和桌面鼠标、手机触摸走同一条代码。
///
/// 注意：`startGesture` 必须先 `pump()` 一次，让 PointerDownEvent 真正送达；
/// 否则同一帧内连发 down/up 时，事件会被派发器合并成一次没有移动的按下，
/// 拖拽测试就会退化成点击。
Future<void> _dragY(WidgetTester tester, double dy, {int steps = 8}) async {
  final center = tester.getCenter(find.byType(CircularIotToggle));
  final gesture = await tester.startGesture(center);
  await tester.pump();
  for (var i = 0; i < steps; i++) {
    await gesture.moveBy(Offset(0, dy / steps));
    await tester.pump(const Duration(milliseconds: 16));
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

void main() {
  group('几何与热区', () {
    testWidgets('视觉 44 档位外层热区不小于 48，且居中', (tester) async {
      await _pumpHost(tester, const _Host(size: CircularIotToggleSize.compact));
      final box = tester.getRect(find.byType(CircularIotToggle));
      expect(box.width, greaterThanOrEqualTo(48));
      expect(box.height, greaterThanOrEqualTo(48));
      expect(box.width, box.height);
      expect(
        box.center.dx,
        closeTo(tester.getRect(find.byType(Scaffold)).center.dx, 0.5),
      );
    });

    testWidgets('大档位热区随视觉尺寸放大，不被截断', (tester) async {
      await _pumpHost(tester, const _Host(size: CircularIotToggleSize.display));
      final box = tester.getRect(find.byType(CircularIotToggle));
      expect(box.width, greaterThanOrEqualTo(96));
      expect(box.height, greaterThanOrEqualTo(96));
    });

    testWidgets('绘制画布尺寸正确（底盘半径契约未覆盖，见注释）', (tester) async {
      // 用户截图标注过的 bug：底盘半径曾是 1.0R，而外环只有 0.72R，
      // 于是外环外面多出一整圈灰底。实现已把底盘、柔光、外环统一收敛到
      // `_outerRingRadius()`（0.72R）这一个函数。
      //
      // ⚠️ 未覆盖：本用例**不**验证「底盘半径 ≤ 外环半径」这条契约本身。
      // 原因是测试引擎里 `RepaintBoundary.toImage()` 会直接挂住（已实测）：
      // 既拿不到像素，就无法用「外环外的像素是否透明」来证伪。
      // 也就是说：如果以后有人把 `_paintDisc` 的半径改回 `radius`，
      // 这条用例仍会通过——这个风险由代码层面的单一函数约束兜底，不由测试兜底。
      //
      // 本用例只做它能可靠做的事：断言自绘画布尺寸严格等于视觉尺寸，
      // 没有额外的放大画布（这曾是"底盘有机会外溢"的一个必要条件）。
      await _pumpHost(tester, const _Host(size: 96));
      final paints = tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byType(CircularIotToggle),
          matching: find.byType(CustomPaint),
        ),
      );
      // CustomPaint 未显式给 size 时 size 为 Size.zero（表示由父级约束决定）。
      final sized = paints
          .map((p) => p.size)
          .where((s) => s != Size.zero)
          .toList();
      expect(sized, isNotEmpty, reason: '应当存在带显式尺寸的 CustomPaint');
      expect(sized.first, const Size(96, 96));
    });


    testWidgets('尺寸完全自定义：任意 60dp 也按 60 渲染', (tester) async {
      await _pumpHost(tester, const _Host(size: 60));
      final box = tester.getRect(find.byType(CircularIotToggle));
      // 热区取 max(自定义尺寸, 48)，60 > 48 所以应当正好是 60。
      expect(box.width, 60);
      expect(box.height, 60);
      // 视觉层（CustomPaint）也必须是 60，而不是被热区撑到别的值：
      // 热区与视觉解耦，任何一边不同步都会让 44 档位看起来"变大"。
      final paintRect = tester.getRect(
        find.descendant(
          of: find.byType(CircularIotToggle),
          matching: find.byType(CustomPaint),
        ),
      );
      expect(paintRect.width, 60);
      expect(paintRect.height, 60);
      expect(paintRect.center, box.center);
    });
  });

  group('点击切换', () {
    testWidgets('每次点击都回调一次且取反', (tester) async {
      final calls = <bool>[];
      await _pumpHost(tester, _Host(onChanged: calls.add));

      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byType(CircularIotToggle));
        await tester.pumpAndSettle();
      }

      expect(calls, <bool>[true, false, true]);
    });

    testWidgets('快速连点 5 次不丢事件，也不卡在中间态', (tester) async {
      final calls = <bool>[];
      await _pumpHost(tester, _Host(onChanged: calls.add));
      for (var i = 0; i < 5; i++) {
        await tester.tap(find.byType(CircularIotToggle));
        await tester.pump(const Duration(milliseconds: 40));
      }
      await tester.pumpAndSettle();
      expect(calls.length, 5);
      expect(calls.last, isTrue);
      // 收敛后必须回到可交互的终态：再点一次仍能触发。
      await tester.tap(find.byType(CircularIotToggle));
      await tester.pumpAndSettle();
      expect(calls.length, 6);
    });

    testWidgets('禁用态（onChanged 为 null）不响应点击', (tester) async {
      final calls = <bool>[];
      await _pumpHost(tester, _Host(enabled: false, onChanged: calls.add));
      await tester.tap(find.byType(CircularIotToggle), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
    });

    testWidgets('禁用态视觉真的褪色到 38%（真断言，非恒等探针）', (tester) async {
      // 历史教训：前两版实现分别是
      //   a) saveLayer 后立刻 restore + Paint.color  —— 空操作；
      //   b) 内部 ColorFilter.mode，源色是常量而非原像素 —— 语义错。
      // 现在改为外层 Opacity，这是 Flutter 标准合成，行为可被真实断言。
      //
      // 断言的是**渲染树里真实存在的 Opacity 组件**及其值，不是任何平行常量：
      // 一旦有人把 Opacity 删掉或改了数值，这条用例必然失败。
      await _pumpHost(tester, const _Host());
      final enabledOpacity = tester.widget<Opacity>(
        find.descendant(
          of: find.byType(CircularIotToggle),
          matching: find.byType(Opacity),
        ),
      );
      expect(enabledOpacity.opacity, 1.0, reason: '启用态应完全不透明');

      await _pumpHost(tester, const _Host(enabled: false));
      final disabledOpacity = tester.widget<Opacity>(
        find.descendant(
          of: find.byType(CircularIotToggle),
          matching: find.byType(Opacity),
        ),
      );
      expect(
        disabledOpacity.opacity,
        0.38,
        reason: '禁用态必须以 0.38 合成（iOS disabled alpha）',
      );

      // 再证它是"真能被渲染"的：Opacity 必须包住自绘层本身，
      // 而不是包了个空盒子——否则不透明度设了也没用。
      final paintFound = find.descendant(
        of: find.byWidget(disabledOpacity),
        matching: find.byType(CustomPaint),
      );
      expect(
        paintFound,
        findsWidgets,
        reason: 'Opacity 必须包裹实际绘制的 CustomPaint',
      );
    });
  });

  group('动效与降动效', () {
    testWidgets('正常模式下切换是渐进的（中间帧不立刻到终态）', (tester) async {
      await _pumpHost(tester, const _Host(disablePulse: true));
      expect(painterProgress(tester), 0);

      await tester.tap(find.byType(CircularIotToggle));
      await tester.pump(); // 触发 setState + 起动画
      await tester.pump(const Duration(milliseconds: 80));
      final mid = painterProgress(tester);
      expect(mid, greaterThan(0));
      expect(mid, lessThan(1));

      await tester.pumpAndSettle();
      expect(painterProgress(tester), 1);
    });

    testWidgets('disableAnimations 时一帧到终态', (tester) async {
      await _pumpHost(
        tester,
        const _Host(disablePulse: true, disableAnimations: true),
      );
      await tester.tap(find.byType(CircularIotToggle));
      await tester.pump();
      expect(painterProgress(tester), 1);
    });
  });

  group('语义', () {
    testWidgets('语义节点自报 toggled 与 label，并随状态更新', (tester) async {
      final handle = tester.ensureSemantics();
      await _pumpHost(tester, const _Host());
      expect(
        tester.getSemantics(find.byType(CircularIotToggle)),
        matchesSemantics(
          label: '测试开关',
          hasToggledState: true,
          isToggled: false,
          isButton: true,
          isEnabled: true,
          hasEnabledState: true,
          hasTapAction: true,
          isFocusable: true,
          hasFocusAction: true,
        ),
      );

      await tester.tap(find.byType(CircularIotToggle));
      await tester.pumpAndSettle();
      expect(
        tester.getSemantics(find.byType(CircularIotToggle)),
        matchesSemantics(
          label: '测试开关',
          hasToggledState: true,
          isToggled: true,
          isButton: true,
          isEnabled: true,
          hasEnabledState: true,
          hasTapAction: true,
          isFocusable: true,
          hasFocusAction: true,
        ),
      );
      handle.dispose();
    });
  });

  group('平台无障碍开关（第二条降动效判据）', () {
    testWidgets('accessibilityFeatures.disableAnimations 生效时一帧到终态',
        (tester) async {
      // MediaQuery 那条路径已由上面的用例覆盖；这里单独验证平台级开关。
      // 两者是**并列**判据，任何一条命中都必须降级，否则真机上关掉
      // "减弱动态效果"后动画照样播。
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(() {
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
      });

      await _pumpHost(tester, const _Host(disablePulse: true));
      await tester.tap(find.byType(CircularIotToggle));
      await tester.pump();
      expect(
        painterProgress(tester),
        1,
        reason: '平台关了动效时应当直接落到终态，而不是从 0 渐入',
      );
    });

    testWidgets('平台开关关闭时动画仍是渐进的（对照组）', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: false);
      addTearDown(() {
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
      });

      await _pumpHost(tester, const _Host(disablePulse: true));
      await tester.tap(find.byType(CircularIotToggle));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(painterProgress(tester), lessThan(1));
    });
  });

  group('拖拽阈值', () {
    testWidgets('下拖一小段（低于 40°）回弹，不切换', (tester) async {
      final calls = <bool>[];
      await _pumpHost(tester, _Host(disablePulse: true, onChanged: calls.add));
      // 56dp 视觉尺寸下 2/3 ≈ 37.3dp 对应 120°，12dp ≈ 38°，在 40° 阈值内。
      await _dragY(tester, 12);
      expect(calls, isEmpty);
      expect(painterProgress(tester), 0);
    });

    testWidgets('下拖够远（超过 80°）吸附关', (tester) async {
      final calls = <bool>[];
      await _pumpHost(
        tester,
        _Host(initial: true, disablePulse: true, onChanged: calls.add),
      );
      await _dragY(tester, 40);
      expect(calls, <bool>[false]);
      expect(painterProgress(tester), 0);
    });

    testWidgets('上拖够远吸附开', (tester) async {
      final calls = <bool>[];
      await _pumpHost(tester, _Host(disablePulse: true, onChanged: calls.add));
      await _dragY(tester, -40);
      expect(calls, <bool>[true]);
      expect(painterProgress(tester), 1);
    });

    testWidgets('关闭拖拽时按住上拖不切换', (tester) async {
      final calls = <bool>[];
      await _pumpHost(
        tester,
        _Host(disableDrag: true, disablePulse: true, onChanged: calls.add),
      );
      await _dragY(tester, -60);
      expect(calls, isEmpty);
    });

    testWidgets('拖拽过程带动画倾斜，松手后回到正中', (tester) async {
      await _pumpHost(tester, const _Host(disablePulse: true));
      final center = tester.getCenter(find.byType(CircularIotToggle));
      final gesture = await tester.startGesture(center);
      await gesture.moveBy(const Offset(0, -20));
      await tester.pump();
      expect(painterTilt(tester), isNot(0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(painterTilt(tester), 0);
    });

    testWidgets('倾斜角有 120° 上限，拖再远也不超过', (tester) async {
      await _pumpHost(tester, const _Host(disablePulse: true));
      final center = tester.getCenter(find.byType(CircularIotToggle));
      final gesture = await tester.startGesture(center);
      await tester.pump();
      // 拖 400dp，远超 2/3 直径（≈37dp）对应的满量程。
      for (var i = 0; i < 20; i++) {
        await gesture.moveBy(const Offset(0, 20));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final tiltDegrees = painterTilt(tester).abs() * 180 / math.pi;
      expect(tiltDegrees, lessThanOrEqualTo(120.001));
      expect(tiltDegrees, greaterThan(110), reason: '应当接近但不超过上限');
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('中间地带（33%~66%）：方向反弹不掉状态', (tester) async {
      // 40°≈33% 与 80°≈67% 之间是"灰区"：按松手方向判定。
      // 往上拖 25dp（≈62%）应判为开；往下拖同距离应判为关。
      final calls = <bool>[];
      await _pumpHost(tester, _Host(disablePulse: true, onChanged: calls.add));
      await _dragY(tester, -25);
      expect(calls, <bool>[true], reason: '中间地带向上拖 → 开');

      await _dragY(tester, 25);
      expect(calls, <bool>[true, false], reason: '中间地带向下拖 → 关');
      expect(painterProgress(tester), 0);
    });
  });
}

/// 从渲染树里取组件内部的画笔，读出当前投影值（0=关 / 1=开）。
///
/// 画笔类是私有实现细节，测试刻意不 import 它：用 dynamic 读公开字段，
/// 这样画笔重命名或重构时测试仍只看行为契约。
dynamic _painterOf(WidgetTester tester) {
  final matches = find
      .descendant(
        of: find.byType(CircularIotToggle),
        matching: find.byWidgetPredicate((w) => w is CustomPaint),
      )
      .evaluate();
  for (final element in matches) {
    final widget = element.widget as CustomPaint;
    final painter = widget.painter;
    if (painter == null) continue;
    final dynamic dynamicPainter = painter;
    final dynamic value = dynamicPainter.progress;
    if (value is double) return dynamicPainter;
  }
  fail('没有在组件内部找到带 progress 的 CustomPaint 画笔');
}

double painterProgress(WidgetTester tester) =>
    (_painterOf(tester) as dynamic).progress as double;

double painterTilt(WidgetTester tester) =>
    (_painterOf(tester) as dynamic).tilt as double;
