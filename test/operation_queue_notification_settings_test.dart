import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';

OperationQueueTask _task(int id, {String? text}) => OperationQueueTask(
      id: id,
      text: text ?? '任务 $id',
      status: OperationQueueStatus.waiting,
    );

Widget _hostAbove(Widget child) => MaterialApp(
      home: Material(child: child),
    );

/// 胶囊外包一层固定高度容器，便于断言显隐与几何。
Widget _pumpCapsule({
  required List<OperationQueueTask> tasks,
  bool showCounts = false,
  bool showSingleText = false,
}) {
  return _hostAbove(
    Align(
      alignment: Alignment.bottomCenter,
      child: OperationQueueCapsule(
        tasks: tasks,
        reducedMotion: true,
        onTapTask: (_) {},
        showCounts: showCounts,
        showSingleText: showSingleText,
      ),
    ),
  );
}

void main() {
  group('OperationQueueNotificationSettings.fromSettings', () {
    test('空数组 / 短数组 → 出厂默认（关/关/2000ms/0dp）', () {
      final empty = OperationQueueNotificationSettings.fromSettings(
        const <String>[],
      );
      expect(empty.showCounts, isFalse);
      expect(empty.showSingleText, isFalse);
      expect(empty.completedRetention, const Duration(milliseconds: 2000));
      expect(empty.bottomOffsetExtra, 0);

      final short = OperationQueueNotificationSettings.fromSettings(
        List<String>.filled(227, ''),
      );
      expect(short.completedRetention, const Duration(milliseconds: 2000));
      expect(short.bottomOffsetExtra, 0);
    });

    test('合法值原样解析', () {
      final settings = List<String>.filled(231, '');
      settings[operationQueueShowCountsSettingIndex] = '1';
      settings[operationQueueShowSingleTextSettingIndex] = '1';
      settings[operationQueueCompletedRetentionSettingIndex] = '3000';
      settings[operationQueueBottomOffsetSettingIndex] = '8';
      final parsed = OperationQueueNotificationSettings.fromSettings(settings);
      expect(parsed.showCounts, isTrue);
      expect(parsed.showSingleText, isTrue);
      expect(parsed.completedRetention, const Duration(seconds: 3));
      expect(parsed.bottomOffsetExtra, 8);
    });

    test('脏值 / 白名单外 → 回落默认', () {
      final settings = List<String>.filled(231, '');
      settings[operationQueueShowCountsSettingIndex] = 'true';
      settings[operationQueueShowSingleTextSettingIndex] = '2';
      settings[operationQueueCompletedRetentionSettingIndex] = '9999';
      settings[operationQueueBottomOffsetSettingIndex] = '-4';
      final parsed = OperationQueueNotificationSettings.fromSettings(settings);
      expect(parsed.showCounts, isFalse);
      expect(parsed.showSingleText, isFalse);
      expect(parsed.completedRetention, const Duration(milliseconds: 2000));
      expect(parsed.bottomOffsetExtra, 0);
    });
  });

  group('胶囊四值显隐', () {
    testWidgets('showCounts 控制多条目计数行', (tester) async {
      final tasks = <OperationQueueTask>[_task(1), _task(2)];
      await tester.pumpWidget(_pumpCapsule(tasks: tasks, showCounts: false));
      await tester.pump();
      expect(find.byKey(const ValueKey('operation-queue-counts')),
          findsNothing);

      await tester.pumpWidget(_pumpCapsule(tasks: tasks, showCounts: true));
      await tester.pump();
      expect(
          find.byKey(const ValueKey('operation-queue-counts')), findsOneWidget);
    });

    testWidgets('showSingleText 控制单条文案', (tester) async {
      final tasks = <OperationQueueTask>[_task(1, text: '正在获取信息')];
      await tester.pumpWidget(
          _pumpCapsule(tasks: tasks, showSingleText: false));
      await tester.pump();
      expect(find.byKey(const ValueKey('operation-queue-single-text')),
          findsNothing);
      // 单条模式的图标位没有独立 key（只有多条目队列才有 slot key），
      // 这里断言胶囊仍在、只是不显示文案。
      expect(find.byKey(const ValueKey('operation-queue-capsule')),
          findsOneWidget);

      await tester.pumpWidget(
          _pumpCapsule(tasks: tasks, showSingleText: true));
      await tester.pump();
      expect(find.byKey(const ValueKey('operation-queue-single-text')),
          findsOneWidget);
    });
  });

  group('宿主读取设置', () {
    Future<void> pumpHost(
      WidgetTester tester,
      OperationQueueController controller,
      OperationQueueToastController toast,
      OperationQueueNotificationSettings settings,
    ) async {
      await tester.pumpWidget(MaterialApp(
        home: Material(
          child: SizedBox(
            width: 400,
            height: 800,
            child: OperationQueueFeedbackHost(
              controller: controller,
              toastController: toast,
              notificationSettings: settings,
              onTapTask: (_) {},
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      await tester.pump();
    }

    testWidgets('bottomOffsetExtra 让胶囊整体上移', (tester) async {
      final controller = OperationQueueController();
      final toast = OperationQueueToastController();
      controller.begin(text: '任务');

      await pumpHost(
        tester,
        controller,
        toast,
        const OperationQueueNotificationSettings(),
      );
      final baseBottom = tester
          .getRect(find.byKey(const ValueKey('operation-queue-capsule-surface')))
          .bottom;

      await pumpHost(
        tester,
        controller,
        toast,
        const OperationQueueNotificationSettings(bottomOffsetExtra: 20),
      );
      final movedBottom = tester
          .getRect(find.byKey(const ValueKey('operation-queue-capsule-surface')))
          .bottom;

      expect(movedBottom, lessThan(baseBottom - 15),
          reason: '位置偏移 20dp 应让胶囊底边明显上移');
      controller.dispose();
      toast.dispose();
    });

    testWidgets('completedRetention 控制完成项停留', (tester) async {
      final controller = OperationQueueController();
      final toast = OperationQueueToastController();
      final id = controller.begin(text: '任务');
      await pumpHost(
        tester,
        controller,
        toast,
        const OperationQueueNotificationSettings(
          completedRetention: Duration(milliseconds: 1200),
        ),
      );
      controller.complete(id);
      await tester.pump();
      // 1.2s 之前仍在
      await tester.pump(const Duration(milliseconds: 900));
      expect(find.byKey(const ValueKey('operation-queue-capsule')),
          findsOneWidget);
      // 1.2s + 退场 240ms 之后消失
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('operation-queue-capsule')),
          findsNothing);
      controller.dispose();
      toast.dispose();
    });
  });

  group('OperationQueueFeedbackHostFromApp', () {
    testWidgets('设置变更（App.notifyDisplaySettingsChanged）立即影响显隐',
        (tester) async {
      final original = List<String>.of(appdata.settings);
      addTearDown(() {
        appdata.settings
          ..clear()
          ..addAll(original);
        App.notifyDisplaySettingsChanged();
      });
      appdata.settings[operationQueueShowCountsSettingIndex] = '0';
      appdata.settings[operationQueueShowSingleTextSettingIndex] = '0';
      App.notifyDisplaySettingsChanged();

      final controller = OperationQueueController();
      final toast = OperationQueueToastController();
      controller.begin(text: '任务一');
      controller.begin(text: '任务二');
      addTearDown(() {
        controller.dispose();
        toast.dispose();
      });

      await tester.pumpWidget(MaterialApp(
        home: Material(
          child: SizedBox(
            width: 400,
            height: 800,
            child: OperationQueueFeedbackHostFromApp(
              controller: controller,
              toastController: toast,
              onTapTask: (_) {},
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(find.byKey(const ValueKey('operation-queue-counts')),
          findsNothing,
          reason: '出厂默认计数行关');

      appdata.settings[operationQueueShowCountsSettingIndex] = '1';
      App.notifyDisplaySettingsChanged();
      await tester.pump();
      expect(
          find.byKey(const ValueKey('operation-queue-counts')), findsOneWidget,
          reason: '设置变更后计数行立即出现');
    });
  });
}
