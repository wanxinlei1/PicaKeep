import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/tag_actions.dart';

void main() {
  test(
      'EH preserves meaningful quotes and splits only the first namespace colon',
      () {
    final quoted = TagActionData.forSource('ehentai', 'artist:a"b:c', '', '译名');
    expect(quoted.rawTag, 'a"b:c');
    expect(quoted.rawNamespace, 'artist');
    expect(quoted.rawQuery, 'artist:a"b:c');
    final simple =
        TagActionData.forSource('ehentai', 'artist:alpha:beta', '', '译名');
    expect(simple.rawTag, 'alpha:beta');
    expect(simple.rawQuery, 'artist:"alpha:beta\$"');
  });
  testWidgets(
      'tag keyboard context menu and Shift F10 show raw actions without search',
      (tester) async {
    var searches = 0;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: TagAction(
                data: const TagActionData(
                    sourceKey: 'fake',
                    rawTag: 'neutral raw',
                    rawQuery: 'neutral raw',
                    displayText: '中性译名'),
                onTap: () => searches++,
                child: const Padding(
                    padding: EdgeInsets.all(24), child: Text('中性译名'))))));
    for (final key in [
      LogicalKeyboardKey.f10,
      LogicalKeyboardKey.contextMenu
    ]) {
      Focus.of(tester.element(find.text('中性译名'))).requestFocus();
      await tester.pump();
      if (key == LogicalKeyboardKey.f10) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.sendKeyEvent(key);
      if (key == LogicalKeyboardKey.f10) {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.pumpAndSettle();
      expect(find.text('复制原文'), findsOneWidget);
      expect(find.text('neutral raw'), findsOneWidget);
      expect(searches, 0);
      Navigator.of(tester.element(find.text('复制原文'))).pop();
      await tester.pumpAndSettle();
    }
    await tester.longPress(find.text('中性译名'));
    await tester.pumpAndSettle();
    expect(find.text('全局屏蔽'), findsOneWidget);
    expect(searches, 0);
    Navigator.of(tester.element(find.text('复制原文'))).pop();
    await tester.pumpAndSettle();
    await tester.tap(find.text('中性译名'));
    expect(searches, 1);
  });
}
