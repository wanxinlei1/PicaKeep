/// 124 §124.3 单夹搜索：收藏夹展开时打开 `LocalSearchPage(favoriteFolder: ...)`。
///
/// 覆盖：
/// 1. 带 `favoriteFolder` → 只显示该夹的结果（别的夹同关键词结果不出现）；
/// 2. 有「在「xxx」中搜索」提示、不显示「收藏/已下载/全部」范围切换；
/// 3. 请求范围固定为收藏（即使传了 `searchType: all`）；
/// 4. 不带 `favoriteFolder`（未进夹的全局搜索）→ 仍显示全部夹结果、范围切换还在。
library;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/pages/local_search_page.dart';

class _Request {
  _Request(this.keyword, this.scope);
  final String keyword;
  final LocalSearchType scope;
}

class _FolderSource extends LocalSearchDataSource {
  _FolderSource(this.results);

  final List<LocalSearchResult> results;
  final List<_Request> requests = <_Request>[];

  @override
  Future<List<String>> collectChips(LocalSearchType scope) async => const [];

  @override
  Future<List<LocalSearchResult>> search(
    String keyword,
    LocalSearchType scope, {
    List<String> aliases = const [],
  }) async {
    requests.add(_Request(keyword, scope));
    return results;
  }
}

class _NoCoverResolver extends LocalSearchCoverResolver {
  @override
  ImageProvider<Object>? providerFor(LocalSearchResult result) => null;

  @override
  void dispose() {}
}

LocalSearchResult _favorite(String title, String folder) => LocalSearchResult(
      title: title,
      author: '作者',
      sourceLabel: 'Picacg · $folder',
      favoriteItem: FavoriteItemWithFolderInfo(
        FavoriteItem(
          target: 'target-$title',
          name: title,
          coverPath: '',
          author: '作者',
          type: FavoriteType.picacg,
          tags: const <String>[],
        ),
        folder,
      ),
    );

Future<void> _open(
  WidgetTester tester,
  _FolderSource source, {
  String? favoriteFolder,
  LocalSearchType searchType = LocalSearchType.favoritesOnly,
  String initialKeyword = '关键词',
}) async {
  tester.view.physicalSize = const Size(420, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(colorSchemeSeed: Colors.purple),
    locale: const Locale('zh', 'CN'),
    supportedLocales: const <Locale>[
      Locale('zh', 'CN'),
      Locale('zh', 'TW'),
      Locale('en', 'US'),
    ],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: LocalSearchPage(
      searchType: searchType,
      initialKeyword: initialKeyword,
      favoriteFolder: favoriteFolder,
      dataSource: source,
      coverResolver: _NoCoverResolver(),
    ),
  ));
  // initState 的 initialKeyword 在 postFrame 里提交；多 pump 几拍等结果渲染。
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

void main() {
  final results = <LocalSearchResult>[
    _favorite('夹A的作品', '夹A'),
    _favorite('夹B的作品', '夹B'),
  ];

  testWidgets('带 favoriteFolder：只命中当前夹，并提示「在「夹A」中搜索」', (tester) async {
    final source = _FolderSource(results);
    await _open(tester, source, favoriteFolder: '夹A');

    expect(find.text('夹A的作品'), findsOneWidget, reason: '当前夹结果应出现');
    expect(find.text('夹B的作品'), findsNothing, reason: '别的夹结果必须被过滤掉');

    expect(find.text('在「夹A」中搜索'), findsOneWidget);
    // 单夹搜索固定范围：不显示范围切换 chip（避免切去「已下载 / 全部」）。
    expect(
      find.byKey(const ValueKey('local-search-scope-favoritesOnly')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('local-search-scope-downloadsOnly')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('local-search-scope-all')),
      findsNothing,
    );

    expect(source.requests, isNotEmpty);
    for (final request in source.requests) {
      expect(request.scope, LocalSearchType.favoritesOnly);
    }
  });

  testWidgets('传了 searchType: all 也固定为收藏范围（单夹搜索不被范围参数带偏）',
      (tester) async {
    final source = _FolderSource(results);
    await _open(
      tester,
      source,
      favoriteFolder: '夹A',
      searchType: LocalSearchType.all,
    );

    expect(source.requests, isNotEmpty);
    expect(source.requests.first.scope, LocalSearchType.favoritesOnly);
    expect(find.text('在「夹A」中搜索'), findsOneWidget);
    expect(find.text('夹B的作品'), findsNothing);
  });

  testWidgets('不带 favoriteFolder（全局搜索）：全部夹结果都显示，范围切换仍在',
      (tester) async {
    final source = _FolderSource(results);
    await _open(
      tester,
      source,
      searchType: LocalSearchType.favoritesOnly,
    );

    expect(find.text('夹A的作品'), findsOneWidget);
    expect(find.text('夹B的作品'), findsOneWidget);
    expect(find.textContaining('在「'), findsNothing);
    expect(
      find.byKey(const ValueKey('local-search-scope-favoritesOnly')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('local-search-scope-downloadsOnly')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('local-search-scope-all')), findsOneWidget);
  });

  testWidgets('当前夹没有命中时显示空结果，不会把别的夹结果漏出来', (tester) async {
    final source = _FolderSource(<LocalSearchResult>[
      _favorite('夹B的作品', '夹B'),
    ]);
    await _open(tester, source, favoriteFolder: '夹A');

    expect(find.text('夹B的作品'), findsNothing);
    expect(find.text('未找到匹配的漫画'), findsOneWidget);
  });
}
