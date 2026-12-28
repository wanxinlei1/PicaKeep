/// 065 · `ComicSelectionFrame` 的**契约测试**（三页共用的选中框组件）。
///
/// 这里守的是四条硬契约：
/// 1. `frameKey` 的 `DecoratedBox` 与卡片 Rect **完全相等**（框贴卡边，不含
///    margin）——所以它必须挂内层而不是根 `Padding`；
/// 2. 选中/未选中**几何完全一致**（`border` 常驻、只 lerp 颜色），因此不会像
///    `Container(decoration:)` 那样在选中时把内容挤窄 1.2/边；
/// 3. `frameKey` **常驻**：未选中时仍在树里，只是颜色透明 —— 禁止用
///    `findsNothing` 判断"没选中"；
/// 4. 装饰参数与 `docs/UI设计规范-选中框与进度条.md` §1 一致：
///    `1.2 @ primary 75%`、`fill primary 14%`、无渐变、无阴影。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/comic_selection_frame.dart';

const _frameKey = ValueKey('test-frame');
const _cardKey = ValueKey('test-card');

Widget _host({
  required bool selected,
  double radius = kComicSelectionFrameRadius,
  EdgeInsetsGeometry margin = kComicSelectionFrameMargin,
  bool disableAnimations = false,
  Size cardSize = const Size(200, 160),
}) {
  return MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.purple),
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Scaffold(
        body: Center(
          child: ComicSelectionFrame(
            key: const ValueKey('test-frame-root'),
            frameKey: _frameKey,
            selected: selected,
            radius: radius,
            margin: margin,
            child: SizedBox.fromSize(
              key: _cardKey,
              size: cardSize,
              child: const ColoredBox(color: Colors.white),
            ),
          ),
        ),
      ),
    ),
  );
}

BoxDecoration _decorationOf(WidgetTester tester) {
  final box = tester.widget<DecoratedBox>(find.byKey(_frameKey));
  return box.decoration as BoxDecoration;
}

void main() {
  testWidgets('选中态：装饰参数符合设计规范，且框与卡片 Rect 相等', (tester) async {
    await tester.pumpWidget(_host(selected: true));
    await tester.pumpAndSettle();

    final decoration = _decorationOf(tester);

    // 1.2 @ primary 75%
    expect(decoration.border, isNotNull);
    final border = decoration.border! as Border;
    expect(border.top.width, kComicSelectionFrameBorderWidth);
    expect(border.top.width, 1.2);
    expect(border.top.color.a,
        moreOrLessEquals(kComicSelectionFrameBorderAlpha, epsilon: 0.001));

    // fill primary 14%
    expect(decoration.color, isNotNull);
    expect(decoration.color!.a,
        moreOrLessEquals(kComicSelectionFrameFillAlpha, epsilon: 0.001));

    // radius 16（默认 = 已下载/管理器卡片圆角）
    expect(decoration.borderRadius, BorderRadius.circular(16));

    // 无渐变 / 无阴影（用户要的"干净"就是这两条）
    expect(decoration.gradient, isNull,
        reason: '选中框不得带渐变；已下载旧实现的 .14→.28 渐变已废弃');
    expect(decoration.boxShadow, isNull, reason: '选中框不得带阴影');

    // 框贴卡边：装饰层（frameKey）与卡片 Rect 完全相等。
    final frameRect = tester.getRect(find.byKey(_frameKey));
    final cardRect = tester.getRect(find.byKey(_cardKey));
    expect(frameRect, cardRect,
        reason: 'frameKey 必须挂在 DecoratedBox 上（不含 margin），'
            '挂到根 Padding 会多出 8 横 / 4 竖');

    // margin 在框**外**：根 Padding 比框大 8 横 / 4 竖。
    final rootRect =
        tester.getRect(find.byKey(const ValueKey('test-frame-root')));
    expect(rootRect.width, moreOrLessEquals(cardRect.width + 8, epsilon: 0.01));
    expect(
        rootRect.height, moreOrLessEquals(cardRect.height + 4, epsilon: 0.01));
    expect(rootRect.center, cardRect.center, reason: 'margin 必须是对称外扩');

    expect(tester.takeException(), isNull);
  });

  testWidgets('未选中态：frameKey 仍在树里，颜色透明且几何不变', (tester) async {
    await tester.pumpWidget(_host(selected: false));
    await tester.pumpAndSettle();

    // R13：Key 常驻 —— 不能写 findsNothing。
    expect(find.byKey(_frameKey), findsOneWidget,
        reason: '未选中时装饰层也必须留在树里，否则几何断言不稳定');

    final decoration = _decorationOf(tester);
    expect(decoration.color!.a, 0, reason: '未选中：填充透明（不是没有填充）');
    final border = decoration.border! as Border;
    expect(border.top.color.a, 0, reason: '未选中：描边透明（不是没有描边）');
    expect(border.top.width, kComicSelectionFrameBorderWidth,
        reason: '描边宽度必须常驻 —— border: null → 非 null 会让 tween 失败并跳布局');
    expect(decoration.borderRadius, BorderRadius.circular(16));
    expect(decoration.gradient, isNull);
    expect(decoration.boxShadow, isNull);

    // 几何：与选中态逐像素一致。
    expect(tester.getRect(find.byKey(_frameKey)),
        tester.getRect(find.byKey(_cardKey)));
    expect(
      tester.getSize(find.byKey(_cardKey)),
      const Size(200, 160),
      reason: '子组件尺寸不得被 decoration 影响（Container 的 1.2 padding 坑）',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('选中/取消切换：只 lerp 颜色，卡片 Rect 全程不变', (tester) async {
    // 从选中态起步，取消选中，观察过渡中间帧。
    await tester.pumpWidget(_host(selected: true));
    await tester.pumpAndSettle();
    final before = tester.getRect(find.byKey(_cardKey));

    await tester.pumpWidget(_host(selected: false));
    await tester.pump(const Duration(milliseconds: 80));

    final mid = _decorationOf(tester);
    expect(mid.color!.a, greaterThan(0.0), reason: '过渡中应有中间透明度');
    expect(mid.color!.a, lessThan(kComicSelectionFrameFillAlpha),
        reason: '过渡中透明度必须小于终态 .14');
    expect(tester.getRect(find.byKey(_cardKey)), before,
        reason: '过渡中卡片 Rect 不得变化');

    await tester.pumpAndSettle();
    expect(_decorationOf(tester).color!.a, 0);
    expect(tester.getRect(find.byKey(_cardKey)), before);
    expect(tester.takeException(), isNull);
  });

  testWidgets('系统减弱动画时立即切到终态', (tester) async {
    await tester.pumpWidget(_host(selected: false, disableAnimations: true));
    await tester.pumpAndSettle();

    await tester.pumpWidget(_host(selected: true, disableAnimations: true));
    // 不推进 160ms，只 pump 一帧就应该已是终态。
    await tester.pump();
    expect(_decorationOf(tester).color!.a,
        moreOrLessEquals(kComicSelectionFrameFillAlpha, epsilon: 0.001),
        reason: 'disableAnimations 打开时必须用 Duration.zero');
    expect(tester.takeException(), isNull);
  });

  testWidgets('radius 显式 12（收藏夹卡片圆角）与自定义 margin', (tester) async {
    await tester.pumpWidget(_host(
      selected: true,
      radius: 12,
      margin: EdgeInsets.zero,
    ));
    await tester.pumpAndSettle();

    expect(_decorationOf(tester).borderRadius, BorderRadius.circular(12));
    final rootRect =
        tester.getRect(find.byKey(const ValueKey('test-frame-root')));
    expect(rootRect, tester.getRect(find.byKey(_cardKey)),
        reason: 'margin 为 0 时根节点与卡片 Rect 相等');
  });
}
