import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/components/local_search/local_search_selection.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/pages/local_search_page.dart';

class _SelectionDownloadedItem extends DownloadedItem {
  _SelectionDownloadedItem(this.id, this.name);

  @override
  final String id;

  @override
  final String name;

  @override
  DownloadType get type => DownloadType.ehentai;

  @override
  String get subTitle => 'Author';

  @override
  List<String> get eps => const ['1'];

  @override
  List<int> get downloadedEps => const [1];

  @override
  double? comicSize = 12.0;

  @override
  List<String> get tags => const ['female:fox girl'];

  @override
  Map<String, dynamic> toJson() =>
      <String, dynamic>{'id': id, 'name': name, 'tags': tags};

  @override
  Widget createReadingPage({int? ep, int? page}) => const SizedBox.shrink();
}

class _NoCoverResolver extends LocalSearchCoverResolver {
  @override
  ImageProvider<Object>? providerFor(LocalSearchResult result) => null;

  @override
  void dispose() {}
}

class _StaticSource extends LocalSearchDataSource {
  _StaticSource(this.results);

  final List<LocalSearchResult> results;
  int searchCalls = 0;

  @override
  Future<List<String>> collectChips(LocalSearchType scope) async => const [];

  @override
  Future<List<LocalSearchResult>> search(
    String keyword,
    LocalSearchType scope, {
    List<String> aliases = const [],
  }) async {
    searchCalls++;
    return results;
  }
}

LocalSearchResult _downloadResult(String title) => LocalSearchResult(
      title: title,
      author: 'Author',
      sourceLabel: '本地',
      tags: const [],
      downloadItem: _SelectionDownloadedItem('download-$title', title),
    );

FavoriteItemWithFolderInfo _favoriteInfo(String title) =>
    FavoriteItemWithFolderInfo(
      FavoriteItem(
        target: 'pixiv-$title',
        name: title,
        coverPath: '',
        author: 'Author',
        type: FavoriteType.pixiv,
        tags: const [],
      ),
      'Test folder',
    );

LocalSearchResult _favoriteResult(
  String title, {
  DownloadedItem? localItem,
}) =>
    LocalSearchResult(
      title: title,
      author: 'Author',
      sourceLabel: 'Pixiv · 收藏',
      tags: const [],
      favoriteItem: _favoriteInfo(title),
      localItem: localItem,
    );

Future<void> _openPage(
  WidgetTester tester, {
  required List<LocalSearchResult> results,
}) async {
  tester.view.physicalSize = const Size(400, 850);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(colorSchemeSeed: Colors.purple),
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [
        Locale('zh', 'CN'),
        Locale('zh', 'TW'),
        Locale('en', 'US'),
      ],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: LocalSearchPage(
        searchType: LocalSearchType.all,
        initialKeyword: 'fixture',
        dataSource: _StaticSource(results),
        coverResolver: _NoCoverResolver(),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 10));
}

Future<void> _enterSelectionByLongPress(WidgetTester tester, int index) async {
  await tester.longPress(find.byType(DownloadedComicTile).at(index));
  await tester.pump();
}

Future<void> _openMoreMenu(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('local-search-selection-more')));
  await tester.pumpAndSettle();
}

PopupMenuItem<dynamic> _menuItem(WidgetTester tester, String key) =>
    tester.widget<PopupMenuItem<dynamic>>(find.byKey(ValueKey(key)));

void main() {
  group('LocalSearchSelectionActions 来源分派', () {
    test('纯已下载：不给批量下载，可添加收藏与删除', () {
      final item = _SelectionDownloadedItem('download-a', 'A');
      final actions = LocalSearchSelectionActions.fromSelection(
        results: [
          LocalSearchResult(
            title: 'A',
            author: 'Author',
            sourceLabel: '本地',
            downloadItem: item,
          ),
        ],
        selected: [true],
      );

      expect(actions.canBatchDownload, isFalse);
      expect(actions.canAddToLocalFavorites, isTrue);
      expect(actions.canDelete, isTrue);
      expect(actions.downloadsForFavorite.single, same(item));
      expect(actions.downloadableFavorites, isEmpty);
    });

    test('纯收藏：可批量下载，不给添加至本地收藏与删除', () {
      final actions = LocalSearchSelectionActions.fromSelection(
        results: [_favoriteResult('B')],
        selected: [true],
      );

      expect(actions.canBatchDownload, isTrue);
      expect(actions.canAddToLocalFavorites, isFalse);
      expect(actions.canDelete, isFalse);
      expect(actions.downloadsForFavorite, isEmpty);
      expect(actions.downloadableFavorites.single.title, 'B');
    });

    test('混合选择只取交集：下载项进收藏，收藏项进批量下载', () {
      final download = _SelectionDownloadedItem('download-c', 'C');
      final actions = LocalSearchSelectionActions.fromSelection(
        results: [
          LocalSearchResult(
            title: 'C',
            author: 'Author',
            sourceLabel: '本地',
            downloadItem: download,
          ),
          _favoriteResult('D'),
        ],
        selected: [true, true],
      );

      expect(actions.canAddToLocalFavorites, isTrue);
      expect(actions.canBatchDownload, isTrue);
      expect(actions.downloadsForFavorite.single, same(download));
      expect(
        actions.downloadableFavorites.map((result) => result.title),
        ['D'],
      );
    });

    test('收藏命中本地副本算 both：可删除/导出，但不重复批量下载', () {
      final local = _SelectionDownloadedItem('local-e', 'E');
      final result = _favoriteResult('E', localItem: local);
      final actions = LocalSearchSelectionActions.fromSelection(
        results: [result],
        selected: [true],
      );

      expect(localSearchResultKindOf(result), LocalSearchResultKind.both);
      expect(actions.canDelete, isTrue);
      expect(actions.canExport, isTrue);
      expect(actions.canBatchDownload, isFalse);
      expect(actions.canAddToLocalFavorites, isFalse);
    });
  });

  group('LocalSearchPage 多选交互', () {
    testWidgets('长按进入多选并选中该项', (tester) async {
      await _openPage(
        tester,
        results: [_downloadResult('A'), _favoriteResult('B')],
      );

      await _enterSelectionByLongPress(tester, 0);

      expect(find.text('已选择 1 个项目'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-search-selection-close')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('local-search-delete-fab')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('local-search-favorite-fab')),
        findsOneWidget,
      );

      await tester
          .tap(find.byKey(const ValueKey('local-search-selection-close')));
      await tester.pump();
      expect(find.text('已选择 1 个项目'), findsNothing);
      expect(find.byType(TextField), findsOneWidget);
    });

    testWidgets('桌面右键同样进入多选', (tester) async {
      await _openPage(tester, results: [_downloadResult('A')]);

      final center = tester.getCenter(find.byType(DownloadedComicTile).first);
      await tester.tapAt(
        center,
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();

      expect(find.text('已选择 1 个项目'), findsOneWidget);
    });

    testWidgets('全选后计数等于结果数', (tester) async {
      await _openPage(
        tester,
        results: [
          _downloadResult('A'),
          _favoriteResult('B'),
          _downloadResult('C'),
        ],
      );
      await _enterSelectionByLongPress(tester, 0);
      await _openMoreMenu(tester);

      await tester
          .tap(find.byKey(const ValueKey('local-search-menu-select-all')));
      await tester.pumpAndSettle();

      expect(find.text('已选择 3 个项目'), findsOneWidget);
    });

    testWidgets('纯已下载：批量下载置灰，快捷收藏可用', (tester) async {
      await _openPage(
        tester,
        results: [_downloadResult('A'), _downloadResult('B')],
      );
      await _enterSelectionByLongPress(tester, 0);
      await _openMoreMenu(tester);
      await tester
          .tap(find.byKey(const ValueKey('local-search-menu-select-all')));
      await tester.pumpAndSettle();
      await _openMoreMenu(tester);

      expect(
        _menuItem(tester, 'local-search-menu-batch-download').enabled,
        isFalse,
      );
      expect(
        _menuItem(tester, 'local-search-menu-add-favorite').enabled,
        isTrue,
      );
      expect(
        _menuItem(tester, 'local-search-menu-view-detail').enabled,
        isFalse,
      );
      expect(
        _menuItem(tester, 'local-search-menu-select-all').enabled,
        isTrue,
      );

      // 关掉菜单后看顶栏快捷收藏与 FAB 的可用性。
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      final quick = tester.widget<IconButton>(
        find.byKey(const ValueKey('local-search-appbar-favorite')),
      );
      expect(quick.onPressed, isNotNull);
      final fab = tester.widget<FloatingActionButton>(
        find.byKey(const ValueKey('local-search-favorite-fab')),
      );
      expect(fab.onPressed, isNotNull);
    });

    testWidgets('纯收藏：添加至本地收藏置灰，批量下载可用', (tester) async {
      await _openPage(
        tester,
        results: [_favoriteResult('A'), _favoriteResult('B')],
      );
      await _enterSelectionByLongPress(tester, 0);
      await _openMoreMenu(tester);

      expect(
        _menuItem(tester, 'local-search-menu-batch-download').enabled,
        isTrue,
      );
      expect(
        _menuItem(tester, 'local-search-menu-add-favorite').enabled,
        isFalse,
      );
      expect(
        _menuItem(tester, 'local-search-menu-share-plaza').enabled,
        isTrue,
      );
      expect(
        _menuItem(tester, 'local-search-menu-export').enabled,
        isTrue,
      );

      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      final quick = tester.widget<IconButton>(
        find.byKey(const ValueKey('local-search-appbar-favorite')),
      );
      expect(quick.onPressed, isNull);
      final fab = tester.widget<FloatingActionButton>(
        find.byKey(const ValueKey('local-search-favorite-fab')),
      );
      expect(fab.onPressed, isNull);
    });

    testWidgets('混合选择：两个操作都可用且只取各自来源', (tester) async {
      await _openPage(
        tester,
        results: [_downloadResult('A'), _favoriteResult('B')],
      );
      await _enterSelectionByLongPress(tester, 0);
      await _openMoreMenu(tester);
      await tester
          .tap(find.byKey(const ValueKey('local-search-menu-select-all')));
      await tester.pumpAndSettle();
      expect(find.text('已选择 2 个项目'), findsOneWidget);
      await _openMoreMenu(tester);

      expect(
        _menuItem(tester, 'local-search-menu-batch-download').enabled,
        isTrue,
      );
      expect(
        _menuItem(tester, 'local-search-menu-add-favorite').enabled,
        isTrue,
      );
    });

    testWidgets('退出多选清空选择，重新进入不残留', (tester) async {
      await _openPage(
        tester,
        results: [_downloadResult('A'), _favoriteResult('B')],
      );
      await _enterSelectionByLongPress(tester, 0);
      await _openMoreMenu(tester);
      await tester
          .tap(find.byKey(const ValueKey('local-search-menu-select-all')));
      await tester.pumpAndSettle();
      expect(find.text('已选择 2 个项目'), findsOneWidget);

      await tester
          .tap(find.byKey(const ValueKey('local-search-selection-close')));
      await tester.pump();
      expect(find.text('已选择 2 个项目'), findsNothing);

      await _enterSelectionByLongPress(tester, 1);
      expect(find.text('已选择 1 个项目'), findsOneWidget);
    });
  });
}
