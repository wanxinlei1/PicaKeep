import 'package:flutter/material.dart';
import 'package:flutter_reorderable_grid_view/widgets/reorderable_builder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_sources_reorder_list.dart';

void main() {
  final sources = List.generate(
      48,
      (i) => ComicSource.named(
            key: 'source_$i',
            name: '测试$i',
            favoriteData: FavoriteData(
              key: 'source_fav_$i',
              title: '网络源$i',
              loadComic: (page, [folder]) async => const Res([]),
            ),
            requiresLogin: false,
          ));
  final opened = <ComicSource>[];
  final reordered = <List<String>>[];
  final grid = find.byType(GridView);
  final builder = find.byType(ReorderableBuilder);
  Finder row(int i) => find.byKey(NetworkSourceRow.keyOf('source_$i'));

  Future<void> render(
    WidgetTester tester, {
    required bool expanded,
    bool dragging = false,
    double? height,
    int token = 0,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: SizedBox(
        width: 420,
        height: height ?? (expanded ? 480 : 164),
        child: NetworkSourcesReorderList(
          sources: sources,
          expanded: expanded,
          dragging: dragging,
          flashToken: token,
          onOpenSource: opened.add,
          onReorder: reordered.add,
        ),
      )),
    ));
  }

  setUp(() {
    opened.clear();
    reordered.clear();
  });

  testWidgets('收起只露三行，底部留白不可点击，禁滚禁拖，保留点击与长按提示', (tester) async {
    await render(tester, expanded: false);
    await tester.pumpAndSettle();
    final controller = tester.widget<GridView>(grid).controller!;
    expect(tester.widget<ReorderableBuilder>(builder).enableDraggable, isFalse);
    expect(row(5).hitTestable(), findsOneWidget);
    expect(row(6).hitTestable(), findsNothing);
    final bottom = tester.getBottomLeft(find.byType(NetworkSourcesReorderList));
    await tester.tapAt(bottom + const Offset(60, -1));
    expect(opened, isEmpty);
    await tester.tap(row(0));
    await tester.pumpAndSettle();
    expect(opened.single.key, sources.first.key);
    final press = await tester.startGesture(tester.getCenter(row(0)));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('网络源0'), findsNWidgets(2));
    await press.moveTo(tester.getCenter(row(1)));
    await press.up();
    await tester.drag(row(4), const Offset(0, -120));
    await tester.pumpAndSettle();
    expect(reordered, isEmpty);
    expect(controller.offset, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('下拉过程中沿用同一棵网格，逐行露出，确认展开才启用排序', (tester) async {
    await render(tester, expanded: false);
    await tester.pumpAndSettle();
    final state = tester.state(builder);
    final element = tester.element(grid);
    final first = tester.getRect(row(0));
    await render(tester, expanded: false, dragging: true, height: 218);
    await tester.pumpAndSettle();
    expect(row(7).hitTestable(), findsOneWidget);
    expect(row(8).hitTestable(), findsNothing);
    expect(tester.widget<ReorderableBuilder>(builder).enableDraggable, isFalse);
    await render(tester, expanded: true);
    await tester.pumpAndSettle();
    expect(tester.state(builder), same(state));
    expect(tester.element(grid), same(element));
    expect(tester.getRect(row(0)), first);
    expect(tester.widget<ReorderableBuilder>(builder).enableDraggable, isTrue);
  });

  testWidgets('收回跟手时停止惯性，中途反悔保留原位置，真正收起回顶并停止闪烁', (tester) async {
    await render(tester, expanded: true);
    await tester.pumpAndSettle();
    final controller = tester.widget<GridView>(grid).controller!;
    await tester.fling(grid, const Offset(0, -90), 1400);
    await tester.pump(const Duration(milliseconds: 30));
    expect(controller.position.isScrollingNotifier.value, isTrue);
    await render(tester, expanded: true, dragging: true, height: 325);
    final held = controller.offset;
    expect(held, greaterThan(0));
    await tester.pump(const Duration(milliseconds: 250));
    expect(controller.offset, held);
    expect(tester.widget<ReorderableBuilder>(builder).enableDraggable, isFalse);
    await render(tester, expanded: true);
    await tester.pumpAndSettle();
    expect(controller.offset, held);
    await render(tester, expanded: true, token: 1);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsWidgets);
    await render(tester, expanded: false, token: 1);
    await tester.pump();
    expect(controller.offset, 0);
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing);
    await render(tester, expanded: true, token: 1);
    await tester.pump(const Duration(milliseconds: 600));
    expect(controller.offset, 0);
    expect(row(0).hitTestable(), findsOneWidget);
    expect(find.byKey(kNetworkSourcesFlashSurfaceKey), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
