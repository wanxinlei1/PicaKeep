import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/local_favorites_sort_sheet.dart';
import 'package:picakeep/foundation/local_favorites_sort.dart';

void main() {
  Future<void> openSheet(
    WidgetTester tester, {
    required LocalFavoritesSort current,
    required void Function(LocalFavoritesSort?) onResult,
  }) async {
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () async {
                final picked = await showLocalFavoritesSortSheet(
                  context,
                  current: current,
                );
                onResult(picked);
              },
              child: const Text('打开排序'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开排序'));
    await tester.pumpAndSettle();
  }

  testWidgets('7 个选项齐全，当前选中项打勾', (tester) async {
    await openSheet(
      tester,
      current: LocalFavoritesSort.nameAsc,
      onResult: (_) {},
    );

    for (final sort in LocalFavoritesSort.values) {
      expect(
        find.byKey(ValueKey<String>('local-favorites-sort-${sort.name}')),
        findsOneWidget,
      );
      expect(find.text(localFavoritesSortLabel(sort)), findsOneWidget);
    }
    // 只有当前选中项带勾。
    expect(find.byIcon(Icons.check), findsOneWidget);
    final selectedTile = tester.widget<ListTile>(
      find.byKey(const ValueKey<String>('local-favorites-sort-nameAsc')),
    );
    expect(selectedTile.selected, isTrue);
    final otherTile = tester.widget<ListTile>(
      find.byKey(const ValueKey<String>('local-favorites-sort-nameDesc')),
    );
    expect(otherTile.selected, isFalse);
  });

  testWidgets('点选一项 → 关闭底部表并返回该项', (tester) async {
    LocalFavoritesSort? picked;
    await openSheet(
      tester,
      current: LocalFavoritesSort.defaultOrder,
      onResult: (value) => picked = value,
    );

    await tester.ensureVisible(find.text('加入时间 新→旧'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('加入时间 新→旧'));
    await tester.pumpAndSettle();
    expect(picked, LocalFavoritesSort.timeNewestFirst);
    expect(find.text('打开排序'), findsOneWidget, reason: '底部表应已关闭');
  });

  testWidgets('默认选中「默认」；点「已下载优先」返回对应枚举', (tester) async {
    LocalFavoritesSort? picked;
    await openSheet(
      tester,
      current: LocalFavoritesSort.defaultOrder,
      onResult: (value) => picked = value,
    );
    final defaultTile = tester.widget<ListTile>(
      find.byKey(const ValueKey<String>('local-favorites-sort-defaultOrder')),
    );
    expect(defaultTile.selected, isTrue);

    await tester.ensureVisible(find.text('已下载优先'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('已下载优先'));
    await tester.pumpAndSettle();
    expect(picked, LocalFavoritesSort.downloadedFirst);
  });
}
