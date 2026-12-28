/// 40 号计划 §6.3 / §7.2.2：共享「同意门」组件的倒计时、勾选、对话框返回值
/// 与「长按两次跳过倒计时」测试后门。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/consent_gate.dart';

/// 打开一个持有 [showConsentGateDialog] 的宿主，返回值通过 [onClosed] 回传。
Widget _dialogHost({
  required Duration countdown,
  required void Function(bool?) onClosed,
  bool barrierDismissible = true,
}) {
  return MaterialApp(
    home: Builder(
      builder: (context) => Scaffold(
        body: Center(
          child: ElevatedButton(
            key: const ValueKey('open-consent-gate'),
            onPressed: () async {
              final result = await showConsentGateDialog(
                context: context,
                title: '开启 R18（18+）内置源',
                intro: '开启后，下列内置源会重新出现。',
                notices: const ['须知一', '须知二'],
                ackLabel: '我已阅读并知晓',
                countdown: countdown,
                barrierDismissible: barrierDismissible,
              );
              onClosed(result);
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
}

/// 点开对话框并跑完路由进入动画（不消耗倒计时）。
Future<void> _openDialog(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('open-consent-gate')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(find.byType(AlertDialog), findsOneWidget);
}

/// 关闭对话框并跑完路由退出动画。
Future<void> _settleClose(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

Checkbox _checkbox(WidgetTester tester, Key key) =>
    tester.widget<Checkbox>(find.byKey(key));

/// 长按对话框里「勾选行」指定的**按住**时长。
///
/// 与引导页一致：对话框用 [Listener] 从 pointer down 起算，按住满 2 秒即算
/// 一次有效长按；因此按下后直接 `pump` 目标时长再抬起，不需要额外的长按识别
/// 时间。测试跑在 FakeAsync 上，`pump(duration)` 会推进假时钟并触发 Timer。
Future<void> _holdAckRow(WidgetTester tester, Duration holdDuration) async {
  final row = find.byKey(const ValueKey('consent-gate-ack-row'));
  final gesture = await tester.startGesture(tester.getCenter(row));
  await tester.pump(holdDuration);
  await gesture.up();
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('ConsentGateController', () {
    test('默认倒计时常量与初始状态', () {
      expect(kConsentGateCountdownSeconds, 30);
      final controller = ConsentGateController();
      expect(controller.countdown, const Duration(seconds: 30));
      expect(controller.remainingSeconds, 30);
      expect(controller.countdownDone, isFalse);
      expect(controller.acknowledged, isFalse);
      expect(controller.canConfirm, isFalse);
      controller.dispose();
    });

    testWidgets('30 秒内 canConfirm=false，强行勾选仍被拒绝', (tester) async {
      final controller = ConsentGateController();
      controller.start();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ConsentAckRow(
            controller: controller,
            ackLabel: '我已阅读并知晓',
          ),
        ),
      ));
      await tester.pump();

      expect(find.text('（30s）'), findsOneWidget, reason: '初始化应显示 30 秒');
      final checkbox = tester.widget<Checkbox>(find.byType(Checkbox));
      expect(checkbox.onChanged, isNull, reason: '倒计时结束前复选框必须禁用');

      // UI 禁用之外，控制器本身也必须拒绝（第二道防线）。
      controller.setAcknowledged(true);
      expect(controller.acknowledged, isFalse);
      expect(controller.canConfirm, isFalse);

      await tester.pump(const Duration(seconds: 29));
      expect(controller.remainingSeconds, 1);
      expect(controller.countdownDone, isFalse);
      expect(find.text('（1s）'), findsOneWidget);

      await tester.pump(const Duration(seconds: 1));
      expect(controller.countdownDone, isTrue);
      expect(controller.remainingSeconds, 0);
      expect(find.byKey(const ValueKey('consent-gate-countdown')), findsNothing);

      final enabledCheckbox = tester.widget<Checkbox>(find.byType(Checkbox));
      expect(enabledCheckbox.onChanged, isNotNull);

      controller.setAcknowledged(true);
      expect(controller.acknowledged, isTrue);
      expect(controller.canConfirm, isTrue);

      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });

    testWidgets('start 每次重置倒计时与勾选，stop 清空状态', (tester) async {
      final controller = ConsentGateController(
        countdown: const Duration(seconds: 2),
      );
      controller.start();
      await tester.pump(const Duration(seconds: 2));
      controller.setAcknowledged(true);
      expect(controller.canConfirm, isTrue);

      controller.start();
      expect(controller.remainingSeconds, 2);
      expect(controller.countdownDone, isFalse);
      expect(controller.acknowledged, isFalse);
      expect(controller.canConfirm, isFalse);

      controller.stop();
      expect(controller.remainingSeconds, 2);
      expect(controller.countdownDone, isFalse);
      expect(controller.acknowledged, isFalse);
      controller.dispose();
    });

    testWidgets('dispose 后计时器不再触发，无 pending timer', (tester) async {
      final controller = ConsentGateController(
        countdown: const Duration(seconds: 5),
      );
      controller.start();
      controller.dispose();
      // 若 timer 未取消，这里会因已 dispose 的 ChangeNotifier 继续 notify 而报错。
      await tester.pump(const Duration(seconds: 6));
      expect(tester.takeException(), isNull);
    });

    testWidgets('skipCountdownForTesting（长按跳过后门）立即解锁复选框', (tester) async {
      final controller = ConsentGateController();
      controller.start();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ConsentAckRow(
            controller: controller,
            ackLabel: '我已阅读并知晓',
            checkboxKey: const ValueKey('test-ack'),
          ),
        ),
      ));
      await tester.pump();
      expect(find.text('（30s）'), findsOneWidget);

      controller.skipCountdownForTesting();
      await tester.pump();

      expect(controller.countdownDone, isTrue);
      expect(controller.remainingSeconds, 0);
      expect(find.byKey(const ValueKey('test-ack')), findsOneWidget);
      expect(_checkbox(tester, const ValueKey('test-ack')).onChanged, isNotNull);

      await tester.tap(find.byKey(const ValueKey('test-ack')));
      await tester.pump();
      expect(controller.acknowledged, isTrue);
      expect(controller.canConfirm, isTrue);

      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
  });

  group('showConsentGateDialog', () {
    testWidgets('2 秒内复选框与确认禁用，倒计时结束后勾选才可确认', (tester) async {
      bool? result;
      var externalValue = false;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 2),
        onClosed: (value) {
          result = value;
          if (value == true) externalValue = true;
        },
      ));
      await _openDialog(tester);

      expect(find.text('开启 R18（18+）内置源'), findsOneWidget);
      expect(find.text('（2s）'), findsOneWidget);
      expect(
        _checkbox(tester, const ValueKey('consent-gate-ack')).onChanged,
        isNull,
      );
      final confirmBefore =
          tester.widget<FilledButton>(find.byKey(const ValueKey('consent-gate-confirm')));
      expect(confirmBefore.onPressed, isNull, reason: '倒计时内确认按钮必须禁用');

      await tester.pump(const Duration(seconds: 2));
      expect(find.text('（2s）'), findsNothing);
      final confirmAfterCountdown =
          tester.widget<FilledButton>(find.byKey(const ValueKey('consent-gate-confirm')));
      expect(confirmAfterCountdown.onPressed, isNull,
          reason: '倒计时结束但未勾选时确认仍禁用');

      await tester.tap(find.byKey(const ValueKey('consent-gate-ack')));
      await tester.pump();
      final confirmReady =
          tester.widget<FilledButton>(find.byKey(const ValueKey('consent-gate-confirm')));
      expect(confirmReady.onPressed, isNotNull);

      await tester.tap(find.byKey(const ValueKey('consent-gate-confirm')));
      await _settleClose(tester);
      expect(result, isTrue);
      expect(externalValue, isTrue);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('跳过返回 false，外部值保持不变', (tester) async {
      bool? result;
      var externalValue = false;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 3),
        onClosed: (value) {
          result = value;
          if (value == true) externalValue = true;
        },
      ));
      await _openDialog(tester);

      await tester.tap(find.byKey(const ValueKey('consent-gate-skip')));
      await _settleClose(tester);

      expect(result, isFalse);
      expect(externalValue, isFalse, reason: '跳过绝不能写外部值');
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('系统返回返回 null（调用方按 ?? false 处理）', (tester) async {
      bool? result;
      var externalValue = false;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 3),
        onClosed: (value) {
          result = value;
          if (value == true) externalValue = true;
        },
      ));
      await _openDialog(tester);

      final handled = await tester.binding.handlePopRoute();
      expect(handled, isTrue);
      await _settleClose(tester);

      expect(result, isNull, reason: '系统返回必须返回 null，不能返回 true');
      expect(externalValue, isFalse);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('点击遮罩返回 null（barrierDismissible 默认 true）', (tester) async {
      bool? result;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 3),
        onClosed: (value) => result = value,
      ));
      await _openDialog(tester);

      await tester.tapAt(const Offset(8, 8));
      await _settleClose(tester);

      expect(result, isNull);
      expect(find.byType(AlertDialog), findsNothing);
    });

    testWidgets('barrierDismissible=false 时点遮罩不关闭', (tester) async {
      bool? result;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 3),
        barrierDismissible: false,
        onClosed: (value) => result = value,
      ));
      await _openDialog(tester);

      await tester.tapAt(const Offset(8, 8));
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(result, isNull);

      // 收尾：跳过关闭，避免留下 pending timer。
      await tester.tap(find.byKey(const ValueKey('consent-gate-skip')));
      await _settleClose(tester);
      expect(result, isFalse);
    });

    testWidgets('长按勾选行满 2 秒只记 1 次，不跳过倒计时', (tester) async {
      bool? result;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 10),
        onClosed: (value) => result = value,
      ));
      await _openDialog(tester);

      await _holdAckRow(tester, const Duration(seconds: 2));

      expect(
        find.byKey(const ValueKey('consent-gate-countdown')),
        findsOneWidget,
        reason: '只完成一次有效长按，倒计时不得被跳过',
      );
      expect(
        _checkbox(tester, const ValueKey('consent-gate-ack')).onChanged,
        isNull,
        reason: '倒计时未结束，复选框必须保持禁用',
      );
      expect(
        tester
            .widget<FilledButton>(
                find.byKey(const ValueKey('consent-gate-confirm')))
            .onPressed,
        isNull,
        reason: '倒计时未结束，确认按钮必须保持禁用',
      );
      expect(find.byType(SnackBar), findsNothing, reason: '仅测试用后门，不得有任何提示');
      expect(find.textContaining('长按'), findsNothing);

      // 收尾：跳过关闭，避免留下 pending timer。
      await tester.tap(find.byKey(const ValueKey('consent-gate-skip')));
      await _settleClose(tester);
      expect(result, isFalse);
    });

    testWidgets('长按勾选行不足 2 秒不算有效长按', (tester) async {
      bool? result;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 10),
        onClosed: (value) => result = value,
      ));
      await _openDialog(tester);

      await _holdAckRow(tester, const Duration(milliseconds: 1900));
      await _holdAckRow(tester, const Duration(milliseconds: 1900));

      expect(
        find.byKey(const ValueKey('consent-gate-countdown')),
        findsOneWidget,
        reason: '两次都不满 2 秒，不得跳过倒计时',
      );
      expect(
        _checkbox(tester, const ValueKey('consent-gate-ack')).onChanged,
        isNull,
        reason: '倒计时未结束，复选框必须保持禁用',
      );

      // 收尾：跳过关闭，避免留下 pending timer。
      await tester.tap(find.byKey(const ValueKey('consent-gate-skip')));
      await _settleClose(tester);
      expect(result, isFalse);
    });

    testWidgets('连续两次长按各满 2 秒后跳过倒计时，勾选后可确认', (tester) async {
      bool? result;
      await tester.pumpWidget(_dialogHost(
        countdown: const Duration(seconds: 10),
        onClosed: (value) => result = value,
      ));
      await _openDialog(tester);
      expect(find.byKey(const ValueKey('consent-gate-countdown')), findsOneWidget);

      // 第一次有效长按：只记数，不跳过。
      await _holdAckRow(tester, const Duration(seconds: 2));
      expect(
        find.byKey(const ValueKey('consent-gate-countdown')),
        findsOneWidget,
        reason: '第一次有效长按不得跳过倒计时',
      );

      // 第二次有效长按：倒计时立即归零并解锁复选框。
      await _holdAckRow(tester, const Duration(seconds: 2));
      expect(
        find.byKey(const ValueKey('consent-gate-countdown')),
        findsNothing,
        reason: '第二次有效长按后倒计时必须结束',
      );
      expect(
        _checkbox(tester, const ValueKey('consent-gate-ack')).onChanged,
        isNotNull,
        reason: '跳过后复选框必须可勾选',
      );

      await tester.tap(find.byKey(const ValueKey('consent-gate-ack')));
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(
                find.byKey(const ValueKey('consent-gate-confirm')))
            .onPressed,
        isNotNull,
        reason: '跳过后勾选，确认按钮必须可用',
      );

      await tester.tap(find.byKey(const ValueKey('consent-gate-confirm')));
      await _settleClose(tester);
      expect(result, isTrue);
      expect(find.byType(AlertDialog), findsNothing);
    });
  });
}
