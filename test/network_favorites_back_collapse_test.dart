import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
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

// 封面即使加载失败也不能逃逸到真实网络。
class _OfflineHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

class _OfflineClient implements HttpClient {
  @override
  set autoUncompress(bool value) {}
  @override
  Future<HttpClientRequest> getUrl(Uri url) async =>
      throw const SocketException('Offline cover fixture');
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network call: ${invocation.memberName}');
}

/// 多文件夹在线源（jm）：文件夹列表 → 漫画列表两级。
class _MultiFolderSource {
  _MultiFolderSource() {
    source = ComicSource.named(
      key: 'jm',
      name: '测试多夹源',
      data: {'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: 'jm',
        title: '平台收藏',
        multiFolder: true,
        allFavoritesId: '0',
        loadFolders: () async => const Res({'9': '离线文件夹甲', '8': '离线文件夹乙'}),
        loadComic: (page, [folder]) async {
          loads.add((page, folder));
          return const Res<List<BaseComic>>([_comic], subData: 1);
        },
      ),
    );
  }

  static const _comic = JmComicBrief(
    id: '422000',
    title: '离线多夹作品',
    author: '作者甲',
    coverUrl: 'https://offline.invalid/folder.png',
    tags: [],
  );

  late final ComicSource source;
  final loads = <(int, String?)>[];
}

/// 模拟 `MainFavoritesPage` 持有「当前选中的网络源」这一状态：
/// 选了源才挂 `NetworkFavoriteWidget`，`onExitSource` 清掉选择使其卸载。
class _SourceHost extends StatefulWidget {
  const _SourceHost({required this.source});

  final ComicSource source;

  @override
  State<_SourceHost> createState() => _SourceHostState();
}

class _SourceHostState extends State<_SourceHost> {
  late bool _selected = true;

  @override
  Widget build(BuildContext context) {
    if (!_selected) {
      return const Scaffold(body: Center(child: Text('源列表占位')));
    }
    return Scaffold(
      body: NetworkFavoriteWidget(
        source: widget.source,
        onExitSource: () => setState(() => _selected = false),
      ),
    );
  }
}

void main() {
  late Directory temp;
  late List<String> settings;
  late List<ComicSource> sources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('pk-back-collapse-');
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

  /// 把 NetworkFavoriteWidget 压到栈里，root 放一个占位页，
  /// 这样「收起文件夹」之后的第二次返回才有东西可弹。
  ///
  /// `onExitSource` 用真实的父级语义模拟：清掉「已选中的网络源」使本组件卸载。
  /// 生产里这一步发生在 `MainFavoritesPage._exitNetworkSource`。
  Future<void> pumpStack(WidgetTester tester, _MultiFolderSource fixture) async {
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    ComicSource.sources
      ..clear()
      ..add(fixture.source);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: FilledButton(
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => _SourceHost(source: fixture.source))),
              child: const Text('离线进入收藏'),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('离线进入收藏'));
    await tester.pumpAndSettle();
  }

  testWidgets('展开文件夹后系统返回收起回文件夹列表，不再冒泡到路由',
      (tester) async {
    final fixture = _MultiFolderSource();
    await pumpStack(tester, fixture);

    // 首页是文件夹列表。
    expect(find.text('离线文件夹甲'), findsOneWidget);
    expect(find.text('离线文件夹乙'), findsOneWidget);
    expect(find.byType(DownloadedComicTile), findsNothing);
    expect(fixture.loads, isEmpty);

    // 选中一个文件夹 → 进入漫画列表。
    await tester.tap(find.text('离线文件夹甲'));
    await tester.pumpAndSettle();
    expect(fixture.loads, [(1, '9')]);
    expect(find.byType(DownloadedComicTile), findsOneWidget);
    expect(find.text('离线文件夹甲'), findsOneWidget); // 顶部文件夹栏

    // 系统返回：PopScope 拦截，收起回文件夹列表，路由本身不弹。
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('离线文件夹乙'), findsOneWidget);
    expect(find.byType(DownloadedComicTile), findsNothing);
    expect(tester.takeException(), isNull);

    // 此时已经在文件夹列表：再按一次返回应当退出该源回到源列表，
    // 而不是弹掉路由（main 页的「我」标签会被保留在下面）。
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(NetworkFavoriteWidget), findsNothing,
        reason: '已退出该网络源');
    expect(find.text('源列表占位'), findsOneWidget);
    expect(find.text('离线进入收藏'), findsNothing,
        reason: '路由不该被弹掉，只是退出了源');
    expect(tester.takeException(), isNull);
  });

  testWidgets('源列表层的返回才弹掉路由（此时已无人消费）', (tester) async {
    final fixture = _MultiFolderSource();
    await pumpStack(tester, fixture);
    expect(find.text('离线文件夹甲'), findsOneWidget);

    // 一级：退出该源。
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('源列表占位'), findsOneWidget);

    // 二级：源列表层没有 PopScope 了，返回回到上一层路由。
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('离线进入收藏'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('收起后再进同一文件夹可再次展开，状态干净', (tester) async {
    final fixture = _MultiFolderSource();
    await pumpStack(tester, fixture);

    await tester.tap(find.text('离线文件夹乙'));
    await tester.pumpAndSettle();
    expect(fixture.loads, [(1, '8')]);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(DownloadedComicTile), findsNothing);

    await tester.tap(find.text('离线文件夹甲'));
    await tester.pumpAndSettle();
    expect(fixture.loads, [(1, '8'), (1, '9')]);
    expect(find.byType(DownloadedComicTile), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('离线文件夹乙'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
