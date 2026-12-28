import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';

class _ToastFixture {
  _ToastFixture({this.brightness = Brightness.light});

  final Brightness brightness;
  final controller = OperationQueueToastController();

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(375, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(brightness: brightness, useMaterial3: true),
      home: Material(
        child: MediaQuery(
          data: const MediaQueryData(size: Size(375, 720)),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: AnimatedBuilder(
              animation: controller,
              builder: (context, _) {
                return OperationQueueLightToast(
                  text: controller.text,
                  status: controller.status,
                  visible: controller.visible,
                  onTap: controller.dismiss,
                );
              },
            ),
          ),
        ),
      ),
    ));
  }
}

void main() {
  testWidgets('show 后可见，2.6s 自动隐藏', (tester) async {
    final fixture = _ToastFixture();
    addTearDown(fixture.controller.dispose);
    await fixture.pump(tester);
    expect(fixture.controller.visible, isFalse);

    fixture.controller.show('读取作品信息失败：网络超时', OperationQueueStatus.failed);
    await tester.pump();
    expect(fixture.controller.visible, isTrue);
    expect(find.text('读取作品信息失败：网络超时'), findsOneWidget);
    expect(tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity,
        1);

    await tester.pump(const Duration(milliseconds: 2599));
    expect(fixture.controller.visible, isTrue);
    await tester.pump(const Duration(milliseconds: 1));
    expect(fixture.controller.visible, isFalse);
    await tester.pump(const Duration(milliseconds: 180));
    expect(tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity,
        0);
  });

  testWidgets('重复 show 覆盖并重置计时；点击提前收起', (tester) async {
    final fixture = _ToastFixture();
    addTearDown(fixture.controller.dispose);
    await fixture.pump(tester);

    fixture.controller.show('第一条', OperationQueueStatus.waiting);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    fixture.controller.show('第二条', OperationQueueStatus.completed);
    await tester.pump();
    expect(find.text('第二条'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(fixture.controller.visible, isTrue);
    await tester.pump(const Duration(milliseconds: 600));
    expect(fixture.controller.visible, isFalse);

    fixture.controller.show('点我收起', OperationQueueStatus.failed);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('operation-queue-light-toast')));
    await tester.pump();
    expect(fixture.controller.visible, isFalse);
  });

  testWidgets('180ms 淡入 + 上滑，文案 maxLines 2', (tester) async {
    final fixture = _ToastFixture();
    addTearDown(fixture.controller.dispose);
    await fixture.pump(tester);
    fixture.controller.show(
      '这是一条很长的失败原因，用来验证两行省略号与上滑入场，不应该挡住下面的队列胶囊。',
      OperationQueueStatus.failed,
    );
    await tester.pump();
    final animatedOpacity =
        tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity));
    expect(animatedOpacity.duration, const Duration(milliseconds: 180));
    final animatedSlide =
        tester.widget<AnimatedSlide>(find.byType(AnimatedSlide));
    expect(animatedSlide.duration, const Duration(milliseconds: 180));
    expect(animatedSlide.offset, Offset.zero);
    final text = tester.widget<Text>(
        find.byKey(const ValueKey('operation-queue-light-toast-text')));
    expect(text.maxLines, 2);
    expect(text.overflow, TextOverflow.ellipsis);
    await tester.pump(const Duration(milliseconds: 180));
    expect(tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity,
        1);
    fixture.controller.dismiss();
    await tester.pump();
  });

  testWidgets('隐藏时 IgnorePointer 与 ExcludeSemantics 生效', (tester) async {
    final fixture = _ToastFixture();
    addTearDown(fixture.controller.dispose);
    await fixture.pump(tester);
    final toast = find.byKey(const ValueKey('operation-queue-light-toast'));
    final ignore = tester.widget<IgnorePointer>(
        find.ancestor(of: toast, matching: find.byType(IgnorePointer)).first);
    final exclude = tester.widget<ExcludeSemantics>(find
        .ancestor(of: toast, matching: find.byType(ExcludeSemantics))
        .first);
    expect(ignore.ignoring, isTrue);
    expect(exclude.excluding, isTrue);

    fixture.controller.show('失败', OperationQueueStatus.failed);
    await tester.pump();
    final ignoreVisible = tester.widget<IgnorePointer>(
        find.ancestor(of: toast, matching: find.byType(IgnorePointer)).first);
    final excludeVisible = tester.widget<ExcludeSemantics>(find
        .ancestor(of: toast, matching: find.byType(ExcludeSemantics))
        .first);
    expect(ignoreVisible.ignoring, isFalse);
    expect(excludeVisible.excluding, isFalse);
    fixture.controller.dismiss();
    await tester.pump();
  });

  testWidgets('深色使用 inverseSurface 底板', (tester) async {
    final fixture = _ToastFixture(brightness: Brightness.dark);
    addTearDown(fixture.controller.dispose);
    await fixture.pump(tester);
    fixture.controller.show('失败', OperationQueueStatus.failed);
    await tester.pump();
    final material = tester.widget<Material>(
        find.byKey(const ValueKey('operation-queue-light-toast')));
    final scheme = ThemeData(
      brightness: Brightness.dark,
      useMaterial3: true,
    ).colorScheme;
    expect(material.color, scheme.inverseSurface);
    fixture.controller.dismiss();
    await tester.pump();
  });
}
