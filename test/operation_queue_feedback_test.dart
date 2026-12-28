import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';

OperationQueueTask _task(
  int id, {
  OperationQueueStatus status = OperationQueueStatus.waiting,
  String? text,
  String? detail,
  bool exiting = false,
  int? settledSequence,
}) {
  return OperationQueueTask(
    id: id,
    text: text ?? '任务 $id',
    status: status,
    detail: detail,
    exiting: exiting,
    settledSequence: settledSequence,
  );
}

class _CapsuleFixture {
  _CapsuleFixture({
    required this.tasks,
    this.reduced = false,
    this.size = const Size(375, 720),
    this.scale = 1,
    this.brightness = Brightness.light,
    this.onTap,
    this.showCounts = false,
    this.showSingleText = false,
  });

  List<OperationQueueTask> tasks;
  final bool reduced;
  final Size size;
  final double scale;
  final Brightness brightness;
  final ValueChanged<OperationQueueTask>? onTap;
  final bool showCounts;
  final bool showSingleText;
  late StateSetter change;

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(brightness: brightness, useMaterial3: true),
      home: Material(
        child: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(scale),
            disableAnimations: reduced,
          ),
          child: StatefulBuilder(builder: (context, setState) {
            change = setState;
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Align(
                alignment: Alignment.bottomCenter,
                child: OperationQueueCapsule(
                  tasks: tasks,
                  reducedMotion: reduced,
                  onTapTask: onTap ?? (_) {},
                  showCounts: showCounts,
                  showSingleText: showSingleText,
                ),
              ),
            );
          }),
        ),
      ),
    ));
  }

  Future<void> update(
      WidgetTester tester, List<OperationQueueTask> next) async {
    change(() => tasks = next);
    await tester.pump();
  }
}

void main() {
  group('OperationQueueController 状态机', () {
    testWidgets('等待永久、完成 2s + 240ms 退场、失败常驻', (tester) async {
      final controller = OperationQueueController();
      final waiting = controller.begin(text: '等待任务');
      final completed = controller.begin(text: '完成任务');
      final failed = controller.begin(text: '失败任务');
      controller.complete(completed);
      controller.fail(failed, detail: '网络错误');

      await tester.pump();
      expect(controller.statusOf(waiting), OperationQueueStatus.waiting);
      expect(controller.statusOf(completed), OperationQueueStatus.completed);
      expect(controller.statusOf(failed), OperationQueueStatus.failed);

      await tester.pump(const Duration(milliseconds: 1999));
      expect(controller.statusOf(completed), OperationQueueStatus.completed);
      await tester.pump(const Duration(milliseconds: 1));
      // 2s 到点只进入退场，模型仍保留。
      expect(controller.statusOf(completed), OperationQueueStatus.completed);
      await tester.pump(const Duration(milliseconds: 239));
      expect(controller.statusOf(completed), OperationQueueStatus.completed);
      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.statusOf(completed), isNull);

      await tester.pump(const Duration(seconds: 30));
      expect(controller.statusOf(waiting), OperationQueueStatus.waiting);
      expect(controller.statusOf(failed), OperationQueueStatus.failed);
      controller.dispose();
    });

    testWidgets('重复/迟到 settle 静默忽略', (tester) async {
      final controller = OperationQueueController();
      final completed = controller.begin(text: '完成');
      expect(controller.complete(completed), isTrue);
      expect(controller.complete(completed), isFalse);
      expect(controller.fail(completed), isFalse);

      final failed = controller.begin(text: '失败');
      expect(controller.fail(failed, detail: '原因'), isTrue);
      expect(controller.complete(failed), isFalse);
      expect(controller.fail(failed), isFalse);

      final dismissed = controller.begin(text: '退场');
      expect(controller.dismiss(dismissed), isTrue);
      expect(controller.complete(dismissed), isFalse);
      expect(controller.dismiss(dismissed), isFalse);
      expect(controller.complete(9999), isFalse);
      controller.dispose();
    });

    testWidgets('dismissAll 逐条退场且互不阻塞', (tester) async {
      final controller = OperationQueueController();
      final a = controller.begin(text: 'A');
      final b = controller.begin(text: 'B');
      controller.complete(b);
      controller.dismissAll();
      expect(controller.statusOf(a), OperationQueueStatus.waiting);
      expect(controller.statusOf(b), OperationQueueStatus.completed);

      await tester.pump(const Duration(milliseconds: 239));
      expect(controller.length, 2);
      await tester.pump(const Duration(milliseconds: 1));
      expect(controller.isEmpty, isTrue);
      controller.dispose();
    });

    testWidgets('dispose 后调用静默且不会复活通知', (tester) async {
      final controller = OperationQueueController();
      final id = controller.begin(text: '等待');
      controller.complete(id);
      controller.dispose();
      expect(controller.statusOf(id), isNull);
      expect(() => controller.begin(text: '迟到'), returnsNormally);
      expect(() => controller.complete(id), returnsNormally);
      expect(() => controller.dismissAll(), returnsNormally);
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('setAnimationsDisabled(true) 后 dismiss 立即移除', (tester) async {
      final controller = OperationQueueController();
      final id = controller.begin(text: '等待');
      controller.setAnimationsDisabled(true);
      expect(controller.dismiss(id), isTrue);
      expect(controller.statusOf(id), isNull);
      controller.dispose();
    });

    test('脱敏规则与 180 字截断', () {
      expect(sanitizeOperationQueueText('Bearer abc.def'), '[已隐藏凭据]');
      expect(sanitizeOperationQueueText('Cookie: x=1'), '[已隐藏凭据]');
      expect(
        sanitizeOperationQueueText('Authorization: Bearer x'),
        '[已隐藏凭据]',
      );
      expect(sanitizeOperationQueueText('password=hunter2'), '[已隐藏凭据]');
      expect(sanitizeOperationQueueText('token: abc'), '[已隐藏凭据]');
      final long = 'a' * 220;
      final sanitized = sanitizeOperationQueueText(long);
      expect(sanitized.length, lessThanOrEqualTo(180));
      expect(sanitized.endsWith('…'), isTrue);
    });
  });

  group('OperationQueueCapsule 视图', () {
    testWidgets('单条显示文案且整条可点', (tester) async {
      OperationQueueTask? tapped;
      final fixture = _CapsuleFixture(
        tasks: [_task(1, text: '正在准备下载')],
        reduced: true,
        onTap: (task) => tapped = task,
        showSingleText: true,
      );
      await fixture.pump(tester);
      expect(find.byKey(const ValueKey('operation-queue-single-text')),
          findsOneWidget);
      expect(
          find.byKey(const ValueKey('operation-queue-counts')), findsNothing);
      await tester
          .tap(find.byKey(const ValueKey('operation-queue-single-text')));
      expect(tapped?.id, 1);
    });

    testWidgets('点胶囊外区域穿透到页面', (tester) async {
      var pageTaps = 0;
      await tester.pumpWidget(MaterialApp(
        home: Material(
          child: Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => pageTaps++,
                  child: const SizedBox.expand(),
                ),
              ),
              Align(
                alignment: Alignment.bottomCenter,
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 40),
                  child: OperationQueueCapsule(
                    tasks: [_task(1, text: '等待')],
                    reducedMotion: true,
                    onTapTask: (_) {},
                    showSingleText: true,
                  ),
                ),
              ),
            ],
          ),
        ),
      ));
      await tester.tapAt(const Offset(20, 20));
      expect(pageTaps, 1);
      await tester
          .tap(find.byKey(const ValueKey('operation-queue-single-text')));
      expect(pageTaps, 1);
    });

    testWidgets('多条显示计数行且胶囊内没有任何按钮', (tester) async {
      final fixture = _CapsuleFixture(
        tasks: [
          _task(1),
          _task(2, status: OperationQueueStatus.completed, settledSequence: 1),
        ],
        reduced: true,
        showCounts: true,
      );
      await fixture.pump(tester);
      expect(find.byKey(const ValueKey('operation-queue-single-text')),
          findsNothing);
      expect(find.text('1 项等待 · 1 项完成 · 0 项失败'), findsOneWidget);
      final capsule = find.byKey(const ValueKey('operation-queue-capsule'));
      expect(
        find.descendant(of: capsule, matching: find.byType(TextButton)),
        findsNothing,
      );
      expect(
        find.descendant(of: capsule, matching: find.byType(ElevatedButton)),
        findsNothing,
      );
      expect(
        find.descendant(of: capsule, matching: find.byType(IconButton)),
        findsNothing,
      );
    });

    for (final width in <double>[320, 375, 812]) {
      testWidgets('宽度 $width 折叠图标位且不溢出', (tester) async {
        final fixture = _CapsuleFixture(
          tasks: List.generate(10, (index) => _task(index + 1)),
          size: Size(width, width == 812 ? 375 : 720),
          scale: 2,
          reduced: true,
          showCounts: true,
        );
        await fixture.pump(tester);
        var visible = 0;
        for (var id = 1; id <= 10; id++) {
          if (find
              .byKey(ValueKey('operation-queue-icon-slot-$id'))
              .evaluate()
              .isNotEmpty) {
            visible++;
          }
        }
        expect(visible, inInclusiveRange(1, 6));
        expect(find.text('＋${10 - visible}'), findsOneWidget);
        expect(find.text('10 项等待 · 0 项完成 · 0 项失败'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('失败项优先占位', (tester) async {
      final fixture = _CapsuleFixture(
        tasks: [
          _task(1, status: OperationQueueStatus.completed),
          _task(2, status: OperationQueueStatus.failed),
          _task(3),
        ],
        reduced: true,
      );
      await fixture.pump(tester);
      final failedLeft = tester
          .getRect(find.byKey(const ValueKey('operation-queue-icon-slot-2')))
          .left;
      final completedLeft = tester
          .getRect(find.byKey(const ValueKey('operation-queue-icon-slot-1')))
          .left;
      expect(failedLeft, lessThan(completedLeft));
    });

    testWidgets('按压高亮为 46×46 圆形', (tester) async {
      final fixture = _CapsuleFixture(
        tasks: [_task(1), _task(2)],
        reduced: true,
      );
      await fixture.pump(tester);
      final highlight =
          find.byKey(const ValueKey('operation-queue-press-highlight-2'));
      expect(tester.getSize(highlight), const Size(46, 46));
      final decoration =
          (tester.widget<Container>(highlight).decoration! as BoxDecoration);
      expect(decoration.shape, BoxShape.circle);

      final gesture = await tester.startGesture(tester.getCenter(
        find.byKey(const ValueKey('operation-queue-icon-2')),
      ));
      await tester.pump(const Duration(milliseconds: 160));
      expect(
        tester
            .widget<AnimatedOpacity>(find
                .ancestor(of: highlight, matching: find.byType(AnimatedOpacity))
                .first)
            .opacity,
        1,
      );
      await gesture.up();
    });

    testWidgets('语义：整颗胶囊一个 liveRegion，每个图标位是按钮', (tester) async {
      final semantics = tester.ensureSemantics();
      final fixture = _CapsuleFixture(
        tasks: [_task(1, text: '任务 A'), _task(2, text: '任务 B')],
        reduced: true,
      );
      await fixture.pump(tester);
      final capsule = tester
          .getSemantics(find.byKey(const ValueKey('operation-queue-capsule')));
      expect(capsule.label, contains('2 项等待 · 0 项完成 · 0 项失败'));
      expect(capsule.getSemanticsData().flagsCollection.isLiveRegion, isTrue);
      for (final id in [1, 2]) {
        final node = tester
            .getSemantics(find.byKey(ValueKey('operation-queue-icon-$id')));
        expect(node.getSemanticsData().flagsCollection.isButton, isTrue);
        expect(node.getSemanticsData().hint, contains('点击定位到对应条目'));
      }
      semantics.dispose();
    });

    testWidgets('reducedMotion 下进场一帧到位', (tester) async {
      final fixture = _CapsuleFixture(
        tasks: [
          _task(1),
          _task(2, status: OperationQueueStatus.completed),
        ],
        reduced: true,
      );
      await fixture.pump(tester);
      final opacity = tester.widget<Opacity>(
          find.byKey(const ValueKey('operation-queue-entrance-opacity-1')));
      expect(opacity.opacity, 1);
      final translate = tester.widget<Transform>(
          find.byKey(const ValueKey('operation-queue-entrance-translation-1')));
      expect(translate.transform.entry(0, 3), 0);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('进场右滑 180ms，等待图标轨道持续旋转', (tester) async {
      final fixture = _CapsuleFixture(tasks: [_task(1)]);
      await fixture.pump(tester);
      final firstTranslate = tester.widget<Transform>(
          find.byKey(const ValueKey('operation-queue-entrance-translation-1')));
      expect(firstTranslate.transform.entry(0, 3), greaterThan(0));
      expect(
        tester
            .widget<Opacity>(find
                .byKey(const ValueKey('operation-queue-entrance-opacity-1')))
            .opacity,
        lessThan(1),
      );

      await tester.pump(const Duration(milliseconds: 90));
      final midTranslate = tester.widget<Transform>(
          find.byKey(const ValueKey('operation-queue-entrance-translation-1')));
      expect(midTranslate.transform.entry(0, 3), greaterThan(0));
      expect(midTranslate.transform.entry(0, 3), lessThan(14));

      await tester.pump(const Duration(milliseconds: 90));
      final settledTranslate = tester.widget<Transform>(
          find.byKey(const ValueKey('operation-queue-entrance-translation-1')));
      expect(settledTranslate.transform.entry(0, 3), 0);

      final orbitBefore = tester.widget<Transform>(
          find.byKey(const ValueKey('operation-queue-orbit-1')));
      final beforeValue = orbitBefore.transform.entry(0, 0);
      await tester.pump(const Duration(milliseconds: 400));
      final orbitAfter = tester.widget<Transform>(
          find.byKey(const ValueKey('operation-queue-orbit-1')));
      expect(
          orbitAfter.transform.entry(0, 0), isNot(closeTo(beforeValue, .001)));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('胶囊宽度受限且深色/浅色底色正确', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final fixture = _CapsuleFixture(
          tasks: List.generate(6, (index) => _task(index + 1)),
          size: const Size(812, 500),
          brightness: brightness,
          reduced: true,
        );
        await fixture.pump(tester);
        final surface =
            find.byKey(const ValueKey('operation-queue-capsule-surface'));
        final size = tester.getSize(surface);
        expect(size.width, lessThanOrEqualTo(420));
        expect(size.height, greaterThanOrEqualTo(48));
        final decoration = tester.widget<AnimatedContainer>(surface).decoration
            as BoxDecoration;
        final expected = ThemeData(
          brightness: brightness,
          useMaterial3: true,
        ).colorScheme;
        expect(
          decoration.color,
          brightness == Brightness.dark
              ? expected.surfaceContainerHigh
              : expected.surfaceContainerLowest,
        );
        await tester.pumpWidget(const SizedBox());
      }
    });
  });

  group('OperationQueueFeedbackHost 宿主', () {
    Future<void> pumpHost(
      WidgetTester tester, {
      required OperationQueueController controller,
      required OperationQueueToastController toast,
      required Widget child,
      double bottomOffset = 12,
      bool includeSafeArea = false,
      EdgeInsets viewPadding = EdgeInsets.zero,
    }) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Material(
          child: MediaQuery(
            data: MediaQueryData(
              size: const Size(390, 844),
              viewPadding: viewPadding,
            ),
            child: child,
          ),
        ),
      ));
    }

    testWidgets('胶囊底边与底栏顶边保持 12dp 间距', (tester) async {
      final controller = OperationQueueController();
      final toast = OperationQueueToastController();
      addTearDown(() {
        controller.dispose();
        toast.dispose();
      });
      await pumpHost(
        tester,
        controller: controller,
        toast: toast,
        child: Column(
          children: [
            Expanded(
              child: OperationQueueFeedbackHost(
                controller: controller,
                toastController: toast,
                bottomOffset: 12,
                child: const SizedBox.expand(),
                onTapTask: (_) {},
              ),
            ),
            Container(
              key: const ValueKey('fake-bottom-bar'),
              height: 64,
              color: Colors.black,
            ),
          ],
        ),
      );
      controller.begin(text: '等待');
      await tester.pump();
      final capsule = tester.getRect(
          find.byKey(const ValueKey('operation-queue-capsule-surface')));
      final bar = tester.getRect(find.byKey(const ValueKey('fake-bottom-bar')));
      expect(bar.top - capsule.bottom, closeTo(12, .01));
    });

    testWidgets('无底栏页面按安全区 + 24dp', (tester) async {
      final controller = OperationQueueController();
      final toast = OperationQueueToastController();
      addTearDown(() {
        controller.dispose();
        toast.dispose();
      });
      await pumpHost(
        tester,
        controller: controller,
        toast: toast,
        viewPadding: const EdgeInsets.only(bottom: 34),
        child: OperationQueueFeedbackHost(
          controller: controller,
          toastController: toast,
          bottomOffset: 24,
          includeSafeArea: true,
          child: const SizedBox.expand(),
          onTapTask: (_) {},
        ),
      );
      controller.begin(text: '等待');
      await tester.pump();
      final capsule = tester.getRect(
          find.byKey(const ValueKey('operation-queue-capsule-surface')));
      expect(capsule.bottom, closeTo(844 - 34 - 24, .01));
    });

    testWidgets('轻提示叠在队列胶囊上方', (tester) async {
      final controller = OperationQueueController();
      final toast = OperationQueueToastController();
      addTearDown(() {
        controller.dispose();
        toast.dispose();
      });
      await pumpHost(
        tester,
        controller: controller,
        toast: toast,
        child: OperationQueueFeedbackHost(
          controller: controller,
          toastController: toast,
          child: const SizedBox.expand(),
          onTapTask: (_) {},
        ),
      );
      controller.begin(text: '等待');
      toast.show('失败原因', OperationQueueStatus.failed);
      await tester.pump();
      final capsule = tester.getRect(
          find.byKey(const ValueKey('operation-queue-capsule-surface')));
      final toastRect = tester
          .getRect(find.byKey(const ValueKey('operation-queue-light-toast')));
      expect(toastRect.bottom, lessThanOrEqualTo(capsule.top - 7));
      toast.dismiss();
      await tester.pump();
    });

    testWidgets('点胶囊外穿透，点胶囊命中回调', (tester) async {
      final controller = OperationQueueController();
      final toast = OperationQueueToastController();
      addTearDown(() {
        controller.dispose();
        toast.dispose();
      });
      var pageTaps = 0;
      OperationQueueTask? tapped;
      await pumpHost(
        tester,
        controller: controller,
        toast: toast,
        child: OperationQueueFeedbackHost(
          controller: controller,
          toastController: toast,
          onTapTask: (task) => tapped = task,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => pageTaps++,
            child: const SizedBox.expand(),
          ),
        ),
      );
      final id = controller.begin(text: '等待', targetKey: 'work-a');
      await tester.pump();

      await tester.tapAt(const Offset(20, 20));
      expect(pageTaps, 1);
      expect(tapped, isNull);

      await tester
          .tap(find.byKey(const ValueKey('operation-queue-capsule-surface')));
      expect(tapped?.id, id);
      expect(tapped?.targetKey, 'work-a');
      expect(pageTaps, 1);
    });
  });
}
