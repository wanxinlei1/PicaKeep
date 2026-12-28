/// 26 号计划 E 组 · `BatchDownloadSelectionMarker` 的**选中视觉契约测试**。
///
/// 只守 3 条核心断言（外加 2 条顺带的几何 / 无障碍回归）：
///
/// 1. **覆盖层常驻**：未选中时 `coverKey` 的 `DecoratedBox` 仍在树里，只把颜色
///    置透明；白勾角标（`Icons.check`）已物理删除；
/// 2. **选中态装饰与已下载页同源**：`Border.all(width: 1.2)` @ primary 75% +
///    填充 primary 14%；数值取自 `comic_selection_frame.dart` 常量，测试里不再
///    另写一套，避免规格漂移；
/// 3. **取消选中归零但描边宽度常驻**：填充 / 描边 alpha 归零、`border.top.width`
///    仍为 1.2 —— 这是「`selected` 真的传进装饰」的关键证据；若实现改成靠 Key
///    增删或 `border: null ↔ 非 null` 切换，这条必挂。
///
/// 覆盖层是 `Positioned.fill` + `DecoratedBox`（纯绘制节点、不参与布局），所以
/// 附带断言：选中前后卡片 / marker Rect 完全不变，覆盖层 Rect = 卡片 Rect 按
/// `inset` 内收。测试名里带 ①②③④ 便于和计划条目对照。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/batch_download_controls.dart';
import 'package:picakeep/components/comic_selection_frame.dart';

const _markerKey = ValueKey('visual-test-marker');
const _cardKey = ValueKey('visual-test-card');
const _cardSize = Size(120, 160);
const _inset = EdgeInsets.all(2);
const _radius = 12.0;

Widget _host({required bool selected}) {
  return MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.purple),
    home: Scaffold(
      body: Center(
        child: BatchDownloadSelectionMarker(
          key: _markerKey,
          selected: selected,
          radius: _radius,
          inset: _inset,
          coverKey: kBatchDownloadSelectionCoverKey,
          child: SizedBox.fromSize(
            key: _cardKey,
            size: _cardSize,
            child: const ColoredBox(color: Colors.white),
          ),
        ),
      ),
    ),
  );
}

/// 读覆盖层的 `BoxDecoration`：覆盖层常驻，`coverKey` 在任何状态下都唯一。
BoxDecoration _decorationOf(WidgetTester tester) {
  final box = tester.widget<DecoratedBox>(
    find.byKey(kBatchDownloadSelectionCoverKey),
  );
  return box.decoration as BoxDecoration;
}

/// 读描边并确认它是常驻的 `Border.all`（不是 null / 其他 Border 类型）。
Border _borderOf(BoxDecoration decoration) {
  expect(decoration.border, isNotNull, reason: '覆盖层必须常驻 Border');
  expect(decoration.border, isA<Border>(), reason: '描边必须是 Border.all');
  return decoration.border! as Border;
}

/// 覆盖层应等于卡片矩形按 [_inset] 内收（`Positioned.fill` + `Padding` 的几何）。
Rect _insetRect(Rect rect) {
  return Rect.fromLTRB(
    rect.left + _inset.left,
    rect.top + _inset.top,
    rect.right - _inset.right,
    rect.bottom - _inset.bottom,
  );
}

/// marker 根 `Semantics` 暴露的 `selected` 标志；`false` 也可能是「标志未设置」。
bool? _semanticsSelected(WidgetTester tester) {
  final node = tester.getSemantics(find.byKey(_markerKey));
  return node.getSemanticsData().flagsCollection.isSelected.toBoolOrNull();
}

void main() {
  testWidgets('① 未选中：覆盖层常驻、白勾已删除、几何零变化', (tester) async {
    await tester.pumpWidget(_host(selected: false));
    await tester.pumpAndSettle();

    // 覆盖层常驻：未选中也在树里（只把颜色置透明）。
    expect(find.byKey(kBatchDownloadSelectionCoverKey), findsOneWidget,
        reason: '覆盖层必须常驻（只把颜色置透明）；未选中就 findsNothing 是语义错的');
    expect(find.byKey(_markerKey), findsOneWidget);

    // 白勾角标已删除：任何状态下都不得再渲染 Icons.check。
    expect(find.byIcon(Icons.check), findsNothing,
        reason: '26 号 E1：白勾角标已改成描边覆盖层，Icons.check 应物理删除');

    final decoration = _decorationOf(tester);
    expect(decoration.color, isNotNull);
    expect(decoration.color!.a, 0, reason: '未选中：填充透明（不是没有填充）');
    final border = _borderOf(decoration);
    expect(border.top.color.a, 0, reason: '未选中：描边透明（不是没有描边）');
    expect(border.top.width, kComicSelectionFrameBorderWidth,
        reason: '描边宽度必须常驻 1.2；border: null ↔ 非 null 会让 tween 失败并跳布局');
    expect(decoration.borderRadius, BorderRadius.circular(_radius));
    expect(decoration.gradient, isNull, reason: '覆盖层不得带渐变');
    expect(decoration.boxShadow, isNull, reason: '覆盖层不得带阴影');

    // 覆盖层不参与布局：marker 与卡片同 Rect，框恰好按 inset 内收。
    final cardRect = tester.getRect(find.byKey(_cardKey));
    expect(cardRect.size, _cardSize);
    expect(tester.getRect(find.byKey(_markerKey)), cardRect,
        reason: 'marker 根是 Stack：覆盖层不得改变卡片 / marker 尺寸');
    expect(tester.getRect(find.byKey(kBatchDownloadSelectionCoverKey)),
        _insetRect(cardRect),
        reason: 'DecoratedBox Rect 应等于卡片 Rect 按 inset(2) 内收');

    expect(tester.takeException(), isNull);
  });

  testWidgets('② 选中：1.2 @ 75% 描边 + 14% 填充（常量与已下载页同源）',
      (tester) async {
    await tester.pumpWidget(_host(selected: false));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_host(selected: true));
    await tester.pumpAndSettle();

    expect(find.byKey(kBatchDownloadSelectionCoverKey), findsOneWidget);
    expect(find.byIcon(Icons.check), findsNothing);

    final decoration = _decorationOf(tester);
    final border = _borderOf(decoration);

    // 描边：四边同规格 1.2 @ primary 75%（取共享常量，不在这里另写一套颜色）。
    for (final side in <BorderSide>[
      border.top,
      border.right,
      border.bottom,
      border.left,
    ]) {
      expect(side.width, kComicSelectionFrameBorderWidth,
          reason: '选中描边宽度必须等于共享常量');
      expect(side.width, 1.2, reason: '设计规范 §1：描边 1.2');
      expect(side.color.a,
          moreOrLessEquals(kComicSelectionFrameBorderAlpha, epsilon: 0.001),
          reason: '设计规范 §1：描边 primary 75%');
    }

    // 填充：primary 14%。
    expect(decoration.color, isNotNull);
    expect(
        decoration.color!.a,
        moreOrLessEquals(kComicSelectionFrameFillAlpha, epsilon: 0.001),
        reason: '设计规范 §1：填充 primary 14%');
    expect(decoration.color!.a, moreOrLessEquals(0.14, epsilon: 0.001));

    // 圆角与未选中态一致（只 lerp 颜色），且无渐变 / 阴影。
    expect(decoration.borderRadius, BorderRadius.circular(_radius));
    expect(decoration.gradient, isNull);
    expect(decoration.boxShadow, isNull);

    expect(tester.takeException(), isNull);
  });

  testWidgets('③ 取消选中：颜色归零但描边宽度仍常驻 1.2', (tester) async {
    await tester.pumpWidget(_host(selected: false));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_host(selected: true));
    await tester.pumpAndSettle();

    // 前置：确认已进入选中终态（不是过渡中间帧）。
    final selectedDecoration = _decorationOf(tester);
    expect(selectedDecoration.color!.a,
        moreOrLessEquals(kComicSelectionFrameFillAlpha, epsilon: 0.001),
        reason: '前置：选中态填充 alpha 应为 0.14');
    expect(_borderOf(selectedDecoration).top.color.a,
        moreOrLessEquals(kComicSelectionFrameBorderAlpha, epsilon: 0.001),
        reason: '前置：选中态描边 alpha 应为 0.75');
    final cardRectBefore = tester.getRect(find.byKey(_cardKey));

    // 取消选中：只把颜色 lerp 回透明。
    await tester.pumpWidget(_host(selected: false));
    await tester.pumpAndSettle();

    final idleDecoration = _decorationOf(tester);
    expect(idleDecoration.color!.a, moreOrLessEquals(0.0, epsilon: 0.0001),
        reason: '取消选中后填充 alpha 必须归零（证明 selected 真的传进装饰）');
    final idleBorder = _borderOf(idleDecoration);
    expect(idleBorder.top.color.a, moreOrLessEquals(0.0, epsilon: 0.0001),
        reason: '取消选中后描边 alpha 必须归零');
    expect(idleBorder.top.width, kComicSelectionFrameBorderWidth,
        reason: '关键证据：取消选中只归零颜色，描边宽度仍是 1.2 而不是 null / 0');

    // Key 常驻 + 布局零变化贯穿整个选中 / 取消过程。
    expect(find.byKey(kBatchDownloadSelectionCoverKey), findsOneWidget,
        reason: '覆盖层必须常驻到取消后');
    expect(tester.getRect(find.byKey(_cardKey)), cardRectBefore,
        reason: '选中 / 取消不得改变卡片 Rect（覆盖层不参与布局）');
    expect(tester.getRect(find.byKey(_markerKey)), cardRectBefore);

    expect(tester.takeException(), isNull);
  });

  // 附加上限：不阻塞前 3 条；语义层允许「未选中 = 标志未设置」。
  testWidgets('④ 附加：Semantics.selected 随选中状态切换', (tester) async {
    final semantics = tester.ensureSemantics();

    await tester.pumpWidget(_host(selected: false));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_host(selected: true));
    await tester.pumpAndSettle();
    expect(_semanticsSelected(tester), isTrue,
        reason: '25 号 must-fix：选中态必须向无障碍暴露 selected=true');

    await tester.pumpWidget(_host(selected: false));
    await tester.pumpAndSettle();
    expect(_semanticsSelected(tester), isNot(isTrue),
        reason: '取消选中后不得继续声明 selected=true（false 或未设置都合规）');

    // 必须在测试体内 dispose：框架在 teardown 之前就校验 SemanticsHandle。
    semantics.dispose();
  });
}