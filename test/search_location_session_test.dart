import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/pages/search_location.dart';

void main() {
  const a = SearchLocationTarget.download('a');
  const b = SearchLocationTarget.favorite('B', 2, 'b');
  const c = SearchLocationTarget.favorite('C', 2, 'b');
  test('倒序起点、去重点击、失效跳过、忽略旧请求、再次闪同一目标', () {
    final session = SearchLocationSession([a, b, c])..step(-1);
    expect(session.current, c);
    final first = session.serial;
    session.step(1);
    expect(session.serial, first);
    session.complete(first, missing: true);
    expect(session.current, b);
    session.complete(first, missing: true);
    expect(session.length, 2);
    session.complete(session.serial);
    session.step(1);
    expect(session.current, a);
    session.complete(session.serial, missing: true);
    expect(session.current, b);
    session.complete(session.serial, missing: true);
    expect(session.length, 0);
    expect(session.busy, isFalse);
  });

  testWidgets('多目标在原位置循环，单条隐藏导航', (tester) async {
    final session = SearchLocationSession([a, b])..step(1);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            floatingActionButton: SearchLocationNavigation(session: session))));
    expect(find.text('1/2'), findsOneWidget);
    session.complete(session.serial);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pump();
    expect(find.text('2/2'), findsOneWidget);
    session.complete(session.serial, missing: true);
    await tester.pump();
    expect(find.byIcon(Icons.keyboard_arrow_down), findsNothing);
  });

  testWidgets('搜索多选入口按有效选择数切换', (tester) async {
    Future<void> show(List<String> ids) => tester.pumpWidget(MaterialApp(
        home: Scaffold(
            floatingActionButton: SearchLocationLauncher(downloadIds: ids))));
    await show([]);
    expect(find.byIcon(Icons.my_location), findsNothing);
    await show(['a']);
    expect(find.byIcon(Icons.my_location), findsOneWidget);
    await show(['b', 'a']);
    expect(find.text('—/2'), findsOneWidget);
    expect(find.byIcon(Icons.my_location), findsNothing);
  });
}
