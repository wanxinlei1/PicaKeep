// 「没有『全部收藏』档的多文件夹源：首屏直接进收藏夹列表」——网络收藏页行为回归。
//
// ## 背景（2026-12-12，用户报「网络收藏，绅士的没能加载出收藏」）
//
// 多文件夹源的「全部」那一档由 `FavoriteData.allFavoritesId` 表达。此前 JS 源对
// 静态表（`comic_source/js_source/favorite_data.dart` 的
// `jsKnownAllFavoritesFolderIds`）里查不到的源（komiic / wnacg）兜底空串 `''`：
// 网络收藏页据此在收藏夹列表最前面插一条假「全部」，用户点它就把空串当 folder
// 发给源——wnacg 直接拼出 `...-c-.html.html` → 404，正是用户看到的那条报错。
//
// 修正后 `allFavoritesId` 为 null（venera 语义：null = 源没有「全部」这一档）：
// - 页面不再插假「全部」，首屏就是收藏夹列表；
// - 夹表为空时显示「暂无收藏夹」，不转圈也不报错；
// - 「多夹源既没有夹列表、也没有『全部』」这一退化形态给明确错误（防御分支），
//   不会因为 `_currentFolderId` 留在 null 而一直转圈。
//
// 本文件只验证「页面怎么消费 allFavoritesId」，不依赖 JS 引擎：用假 FavoriteData
// 直接构造源，与 `network_favorites_login_required_test.dart` 同一套夹具。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationCachePath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

// 夹表/漫画列表都由夹具返回，但仍禁止任何真实网络逃逸。
class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

class _OfflineClient implements HttpClient {
  @override
  set autoUncompress(bool value) {}
  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      throw const SocketException('Offline fixture');
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network call: ${invocation.memberName}');
}

/// 多收藏夹源夹具：`folders == null` 表示源没声明 `loadFolders`。
class _FolderSource {
  _FolderSource({
    required this.allFavoritesId,
    this.folders,
    this.folderError,
  }) {
    source = ComicSource.named(
      key: 'wnacg',
      name: '测试多夹源',
      data: <String, dynamic>{'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: 'wnacg',
        title: '平台收藏',
        multiFolder: true,
        allFavoritesId: allFavoritesId,
        loadFolders: folders == null && folderError == null
            ? null
            : () async {
                folderLoads++;
                final error = folderError;
                if (error != null) return error;
                return Res<Map<String, String>>(folders!);
              },
        loadComic: (page, [folder]) async {
          comicLoads.add((page, folder));
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
      ),
    );
  }

  /// null = 源没有「全部」这一档（venera 语义，JS 源 komiic / wnacg 即此形态）。
  final String? allFavoritesId;

  /// 夹表；null = 源没声明 loadFolders。
  final Map<String, String>? folders;

  /// 非 null 时 `loadFolders` 返回这条错误（用于登录归因）。
  final Res<Map<String, String>>? folderError;

  late final ComicSource source;
  int folderLoads = 0;

  /// 每次 `loadComic` 的 `(page, folder)`；folder 用来钉住「没拿空串去请求」。
  final List<(int, String?)> comicLoads = <(int, String?)>[];
}

void main() {
  late Directory temp;
  late List<String> settings;
  late List<ComicSource> sources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('pk-network-folder-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
  });

  tearDownAll(() async {
    HistoryManager().dispose();
    LocalFavoritesManager().dispose();
    PathProviderPlatform.instance = paths;
    await temp.delete(recursive: true);
  });

  setUp(() {
    settings = List.of(appdata.settings);
    sources = List.of(ComicSource.sources);
    appdata.settings[comicTileDisplayConfigSettingIndex] = '';
    HttpOverrides.global = _OfflineHttp();
  });

  tearDown(() {
    HttpOverrides.global = savedHttp;
    appdata.settings
      ..clear()
      ..addAll(settings);
    ComicSource.sources
      ..clear()
      ..addAll(sources);
  });

  Future<void> pumpWidgetWithSource(
    WidgetTester tester,
    ComicSource source,
  ) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    ComicSource.sources
      ..clear()
      ..add(source);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NetworkFavoriteWidget(source: source, onExitSource: () {}),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('allFavoritesId 为 null：首屏是收藏夹列表，不插「全部」、不请求漫画',
      (tester) async {
    final fixture = _FolderSource(
      allFavoritesId: null, // komiic / wnacg 修正后的形态
      folders: const <String, String>{'15': '默认夹', '22': '第二夹'},
    );
    await pumpWidgetWithSource(tester, fixture.source);

    // 夹列表直接可见。
    expect(find.text('默认夹'), findsOneWidget);
    expect(find.text('第二夹'), findsOneWidget);
    // 关键：没有假「全部」。
    expect(find.text('全部'), findsNothing);
    // 首屏没有发任何「全部收藏」请求（尤其不能拿空串请求）。
    expect(fixture.comicLoads, isEmpty);
    expect(tester.takeException(), isNull);

    // 点进真实夹：folder 是真实 id，不是空串 / null。
    await tester.tap(find.text('默认夹'));
    await tester.pumpAndSettle();
    expect(fixture.comicLoads, <(int, String?)>[(1, '15')]);
  });

  testWidgets('夹表为空 → 「暂无收藏夹」，不转圈也不报错', (tester) async {
    final fixture = _FolderSource(
      allFavoritesId: null,
      folders: const <String, String>{},
    );
    await pumpWidgetWithSource(tester, fixture.source);

    expect(find.text('暂无收藏夹'), findsOneWidget);
    expect(find.text('刷新'), findsOneWidget);
    // 不能停在 loading（夹表阶段的转圈是 `_loadingFolders == true` / `_folders == null`）。
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('有「全部」档（allFavoritesId 非空）：夹列表保留「全部」且点进去用该 id',
      (tester) async {
    final fixture = _FolderSource(
      allFavoritesId: '-1', // ehentai 形态：源里写死的「全部」id
      folders: const <String, String>{'3': '夹 3'},
    );
    await pumpWidgetWithSource(tester, fixture.source);

    expect(find.text('全部'), findsOneWidget);
    expect(find.text('夹 3'), findsOneWidget);

    await tester.tap(find.text('全部'));
    await tester.pumpAndSettle();
    expect(fixture.comicLoads, <(int, String?)>[(1, '-1')]);
  });

  testWidgets('多夹源既没有夹列表、也没有「全部」→ 明确错误，不是一直转圈',
      (tester) async {
    final fixture = _FolderSource(
      allFavoritesId: null,
      folders: null, // 源没声明 loadFolders
    );
    await pumpWidgetWithSource(tester, fixture.source);

    expect(find.text('该源未提供收藏夹列表'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(fixture.comicLoads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('夹列表 loginRequired → 「需要登录」+「去登录」（无全部档的源同样适用）',
      (tester) async {
    final fixture = _FolderSource(
      allFavoritesId: null,
      folders: null,
      folderError: const Res<Map<String, String>>.error(
        'Login expired: Invalid Status Code: 401.',
        errorCode: ResErrorCode.loginRequired,
        statusCode: 401,
      ),
    );
    await pumpWidgetWithSource(tester, fixture.source);

    expect(find.textContaining('需要登录'), findsOneWidget);
    expect(find.byKey(const ValueKey('network-favorites-folders-login')),
        findsOneWidget);
    expect(find.text('去登录'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
