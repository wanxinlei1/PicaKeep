import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/favorite_fill_glyph.dart';
import 'package:picakeep/pages/icon_motion_lab_page.dart';

void main() {
  Future<void> pumpLab(WidgetTester tester) =>
      tester.pumpWidget(const MaterialApp(home: IconMotionLabPage()));

  testWidgets('时长滑条范围 200–3000ms，初始取线上真实值', (tester) async {
    await pumpLab(tester);

    final slider = tester.widget<Slider>(find.byType(Slider));
    expect(slider.min, 200);
    expect(slider.max, 3000);
    expect(slider.value, favoriteFillDuration.inMilliseconds,
        reason: '初始值必须等于 favoriteFillDuration，否则实验室与线上不同步');
    expect(find.text('380ms'), findsWidgets);
  });

  testWidgets('拖动后显示值跟随，松手重播不抛异常', (tester) async {
    await pumpLab(tester);

    final slider = tester.widget<Slider>(find.byType(Slider));
    slider.onChanged!(1200);
    await tester.pump();
    expect(find.text('1.2s'), findsWidgets);

    slider.onChangeEnd!(1200);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });
}
