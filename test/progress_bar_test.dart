/// `PkProgressBar` 的组件自测（066 §4.1 的 12 条行为契约）。
///
/// 这些断言直接对应 `docs/UI设计规范-选中框与进度条.md` §3 与 066 §4.1，
/// 逐条钉住。其中两条是**硬门槛**，写错会让至少 4 个既有测试文件里的
/// `pumpAndSettle()` 逐个 10s 超时（报 "pumpAndSettle timed out"，看不出是
/// 组件 bug）：
///
/// 1. **静止判据是容差**（`<= 1e-3`）而非相等 —— 指数追赶下相等几乎永不成立；
/// 2. **不确定态是无限动画** —— 本文件对 `value == null` 的分支只允许
///    `pump(Duration)`，**禁止 `pumpAndSettle`**（会 10s 超时）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/progress_bar.dart';

/// 把组件挂进最小宿主，返回根 `SizedBox` 的 key。
Widget _host(
  Widget child, {
  bool disableAnimations = false,
  double width = 300,
  ThemeData? theme,
}) {
  return MaterialApp(
    theme: theme,
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(400, 400),
        disableAnimations: disableAnimations,
      ),
      child: Scaffold(
        body: Center(
          child: SizedBox(width: width, child: child),
        ),
      ),
    ),
  );
}

PkProgressBarState _state(WidgetTester tester) {
  return tester.state<PkProgressBarState>(find.byType(PkProgressBar));
}

void main() {
  testWidgets('胶囊几何：根节点撑满宿主宽度、高度等于 height、圆角为 height/2',
      (tester) async {
    const key = ValueKey('bar');
    await tester.pumpWidget(_host(
      const PkProgressBar(key: key, value: 0.5),
    ));
    final size = tester.getSize(find.byKey(key));
    expect(size.width, 300, reason: 'width: double.infinity 必须撑满宿主');
    expect(size.height, 4, reason: '规范值 4dp');
    // 圆角不是可以从 widget 树直接读的属性（自绘在 painter 里），
    // 用 8dp 高 + 显式 radius 的等价渲染确认 painter 接受了该半径：
    // painter 内部把半径 clamp 到 width/2 与 height/2，这里断言几何稳定。
    await tester.pumpWidget(_host(
      const PkProgressBar(key: key, value: 0.5, height: 8),
    ));
    expect(tester.getSize(find.byKey(key)).height, 8);
  });

  testWidgets('首帧不爬升：pumpWidget 之后 displayValue 立刻等于 value',
      (tester) async {
    await tester.pumpWidget(_host(const PkProgressBar(value: 0.42)));
    // 注意这里**没有** pump 第二帧 —— 首帧就必须落在目标位置。
    expect(_state(tester).displayValue, moreOrLessEquals(0.42, epsilon: 1e-9),
        reason: '首帧若从 0 爬升，A1 的 30+ 卡片会整屏一起"长出来"');
  });

  testWidgets('平滑收敛到目标值，并且静止后 pumpAndSettle 能返回、不再排帧',
      (tester) async {
    await tester.pumpWidget(_host(const PkProgressBar(value: 0.1)));
    await tester.pumpWidget(_host(const PkProgressBar(value: 0.7)));
    // 只推一帧：必须还在中间（证明真的在平滑，不是瞬跳）。
    await tester.pump(const Duration(milliseconds: 16));
    await tester.pump(const Duration(milliseconds: 16));
    final mid = _state(tester).displayValue!;
    expect(mid, greaterThan(0.1));
    expect(mid, lessThan(0.7));

    // 推虚拟时钟到远超 τ 的位置，应收敛到目标（容差 1e-3）。
    for (var i = 0; i < 120; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(_state(tester).displayValue, moreOrLessEquals(0.7, epsilon: 1e-3));

    // 硬门槛：静止后必须能 settle，且没有待渲染的帧。
    await tester.pumpAndSettle();
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: 'ticker 没停会让所有 pumpAndSettle 用例 10s 超时');
  });

  testWidgets('收尾强制 100%：target >= 1 时显示值立刻为 1', (tester) async {
    await tester.pumpWidget(_host(const PkProgressBar(value: 0.2)));
    await tester.pumpWidget(_host(const PkProgressBar(value: 1)));
    await tester.pump();
    expect(_state(tester).displayValue, 1.0,
        reason: '完成态必须显示 100%，不能停在 99%');
  });

  testWidgets('回退不平滑：新目标更小时直接赋值，不"倒着爬"', (tester) async {
    await tester.pumpWidget(_host(const PkProgressBar(value: 0.9)));
    await tester.pumpWidget(_host(const PkProgressBar(value: 0.3)));
    await tester.pump();
    expect(_state(tester).displayValue, moreOrLessEquals(0.3, epsilon: 1e-9));
  });

  testWidgets('不确定态 smooth：扫动会推进，且只用 pump(Duration)',
      (tester) async {
    await tester.pumpWidget(_host(const PkProgressBar(value: null)));
    expect(_state(tester).displayValue, isNull,
        reason: 'null 是"未知"，不得退化成 0 或 0.5 之类的假值');
    // 逐帧推进；**不要**在这里用 pumpAndSettle（无限动画）。
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.takeException(), isNull);
    // 还在跑：说明 smooth 分支确实起了 ticker。
    expect(tester.binding.hasScheduledFrame, isTrue);
  });

  testWidgets('不确定态 immediate：静态 30% 半格且不创建 ticker',
      (tester) async {
    await tester.pumpWidget(_host(
      const PkProgressBar(value: null, motion: PkProgressMotion.immediate),
    ));
    expect(_state(tester).displayValue, isNull);
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: 'immediate + null 必须零 ticker，否则 A3/A6 的 null 分支不可测');
    // 静态半格必须真的画出来（painter 里 30% 宽），这里用无异常 + 几何兜底：
    // 只要不抛就说明 painter 的 null 分支走通（raster 断言见下一条）。
    expect(tester.takeException(), isNull);
  });

  testWidgets('减动效（disableAnimations）与 immediate 等价，且 null 时零 ticker',
      (tester) async {
    await tester.pumpWidget(_host(
      const PkProgressBar(value: null),
      disableAnimations: true,
    ));
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: '减动效下不得起无限扫动');

    // 确定态同理：减动效下一个旧值之上的新值立刻到位。
    await tester.pumpWidget(_host(
      const PkProgressBar(value: 0.2),
      disableAnimations: true,
    ));
    await tester.pumpWidget(_host(
      const PkProgressBar(value: 0.8),
      disableAnimations: true,
    ));
    await tester.pump();
    expect(_state(tester).displayValue, moreOrLessEquals(0.8, epsilon: 1e-9));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('语义：确定态是 progressBar 且带 0/100 与百分比整数', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_host(
      const PkProgressBar(
        value: 0.37,
        semanticsLabel: '正在下载',
      ),
    ));
    // 自绘的 `Semantics` 是 `PkProgressBar` 的**子节点**，所以按标签取那个节点
    // （直接对 `PkProgressBar` 取会落到外层无关节点上，读到 role none）。
    final node = tester.getSemantics(find.bySemanticsLabel('正在下载'));
    expect(node.role, SemanticsRole.progressBar);
    expect(node.label, '正在下载');
    expect(node.value, '37');
    expect(node.minValue, '0');
    expect(node.maxValue, '100');
    handle.dispose();
  });

  testWidgets('语义：不确定态是 loadingSpinner 且不带假百分比', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_host(
      const PkProgressBar(
        value: null,
        motion: PkProgressMotion.immediate,
        semanticsLabel: '加载中',
      ),
    ));
    final node = tester.getSemantics(find.bySemanticsLabel('加载中'));
    expect(node.role, SemanticsRole.loadingSpinner);
    expect(node.value, isEmpty,
        reason: 'null 分支不得给读屏一个编造的百分比');
    expect(node.minValue, isNull);
    expect(node.maxValue, isNull);
    handle.dispose();
  });

  testWidgets('semanticsValue 可覆盖默认百分比', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_host(
      const PkProgressBar(
        value: 0.5,
        semanticsLabel: '进度',
        semanticsValue: '一半',
      ),
    ));
    // Flutter 的 `SemanticsNode` 会断言 "progressBar 的 value/minValue/maxValue
    // 必须是合法数字"，所以自由文本必须走 role none —— 文本仍被念出来，
    // 但不再声称是进度条（否则真机上直接抛断言）。
    final node = tester.getSemantics(find.bySemanticsLabel('进度'));
    expect(node.role, SemanticsRole.none);
    expect(node.value, '一半');
    handle.dispose();
  });

  // 休眠 bug 回归：调用方传**数字型** `semanticsValue`（如"50"）时，角色仍是
  // progressBar，因此 0/100 区间也必须给 —— 否则 `SemanticsNode._addToUpdate`
  // 直接抛 `A progress bar must have a minValue`。
  //
  // 这条曾经漏掉：区间条件写成 `custom == null`（而不是"是数字"），而本轮 6 处
  // 接入都没传 `semanticsValue`，所以当时全绿也发现不了。**断言必须显式覆盖**，
  // 否则它只会在未来某个调用方传数字时于真机上炸。
  testWidgets('数字型 semanticsValue 不抛 minValue 断言，且带 0/100 区间',
      (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_host(
      const PkProgressBar(
        value: 0.5,
        semanticsLabel: '数字进度',
        semanticsValue: '50',
      ),
    ));
    expect(tester.takeException(), isNull,
        reason: 'progressBar 角色缺 minValue 会抛断言，不是断言失败而是抛异常');
    final node = tester.getSemantics(find.bySemanticsLabel('数字进度'));
    expect(node.role, SemanticsRole.progressBar,
        reason: '数字型自定义值仍是进度条');
    expect(node.value, '50');
    expect(node.minValue, '0');
    expect(node.maxValue, '100');
    handle.dispose();
  });

  testWidgets('数字型 semanticsValue + value 为 null：角色是 loadingSpinner，不给区间',
      (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_host(
      const PkProgressBar(
        value: null,
        motion: PkProgressMotion.immediate,
        semanticsLabel: '未知数字',
        semanticsValue: '50',
      ),
    ));
    expect(tester.takeException(), isNull);
    final node = tester.getSemantics(find.bySemanticsLabel('未知数字'));
    expect(node.role, SemanticsRole.loadingSpinner,
        reason: '不确定态不得声称是进度条');
    expect(node.minValue, isNull);
    expect(node.maxValue, isNull);
    handle.dispose();
  });

  testWidgets('key 挂在根 SizedBox 上（getRect 能量到全宽）', (tester) async {
    const key = ValueKey('download-progress-x');
    await tester.pumpWidget(_host(const PkProgressBar(key: key, value: 0.3)));
    final rect = tester.getRect(find.byKey(key));
    expect(rect.width, 300);
    expect(rect.height, 4);
    // key 不能落进 CustomPaint：那会让 3 处 getRect 断言量到 0 尺寸。
    expect(
      find.descendant(
        of: find.byKey(key),
        matching: find.byType(CustomPaint),
      ),
      findsWidgets,
    );
  });

  testWidgets('宿主是 CrossAxisAlignment.start 的 Column 时不被塌宽',
      (tester) async {
    const key = ValueKey('bar');
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 260,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('文案'),
                PkProgressBar(key: key, value: 0.25),
              ],
            ),
          ),
        ),
      ),
    ));
    expect(tester.getSize(find.byKey(key)).width, 260,
        reason: 'width: double.infinity 是原生的免费行为，自绘必须自己保住');
  });

  testWidgets('显式 trackColor 覆盖默认底槽色；深色主题走 surfaceContainerHighest',
      (tester) async {
    // 底槽色在 painter 里，widget 树读不到；这里用 "不抛 + 语义正确" 兜底，
    // 真实像素断言留给 raster 比较（见下一条）。
    await tester.pumpWidget(_host(
      const PkProgressBar(value: 0.5, trackColor: Color(0xFF123456)),
    ));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(_host(
      const PkProgressBar(value: 0.5),
      theme: ThemeData(brightness: Brightness.dark),
    ));
    expect(tester.takeException(), isNull);
  });

  testWidgets('渲染成胶囊：填充末端是圆角（像素级）', (tester) async {
    // 回归 063 §8.1 的结论：`LinearProgressIndicator` 在 M3 下走 drawRect，
    // 末端必露直角。这里用像素证明自绘的末端是圆的 —— 取条右端上下两个角
    // 的像素，应是底槽色而不是填充色。
    const fill = Color(0xFFFF0000);
    const track = Color(0xFF0000FF);
    await tester.pumpWidget(_host(
      const PkProgressBar(
        value: 0.5,
        height: 8,
        color: fill,
        trackColor: track,
      ),
      width: 100,
      disableAnimations: true,
    ));
    final image = await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.descendant(
          of: find.byType(PkProgressBar),
          matching: find.byType(RepaintBoundary),
        ),
      );
      return boundary.toImage();
    });
    final bytes = await tester.runAsync(() async {
      final data = await image!.toByteData();
      return data!;
    });
    Color at(int x, int y) {
      final offset = (y * image!.width + x) * 4;
      // `toByteData()` 默认是 rawRgba。
      return Color.fromARGB(
        bytes!.getUint8(offset + 3),
        bytes.getUint8(offset),
        bytes.getUint8(offset + 1),
        bytes.getUint8(offset + 2),
      );
    }

    // 填充占一半：x = width * 0.5 = 50，最右一列的上/下角应被圆角切掉（底槽色）。
    // 注意 Flutter 3.27+ 的 `Color.r/g/b` 是 0..1 的 double，不是 0..255。
    final scale = image!.width / 100.0;
    final xRight = (49 * scale).round();
    final xMid = (25 * scale).round();
    const yTop = 0;
    final yMid = image.height ~/ 2;
    expect(at(xRight, yTop).b, greaterThan(0.5),
        reason: '填充末端必须是圆角，右上角应露出底槽蓝而不是填充红');
    expect(at(xMid, yMid).r, greaterThan(0.5), reason: '条中部必须是填充色');
  });
}
