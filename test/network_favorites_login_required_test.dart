// 64 号计划 P1-2：网络收藏/列表服务端 401 提示统一为可行动中文。
//
// 覆盖：
// - 漫画列表服务端 401（`Res.error(code: loginRequired, status: 401)`）→
//   「需要登录」+「去登录」+「重试」，不显示原始英文；
// - 夹列表服务端 401 → 同一套标题/按钮；
// - 非 401 失败保持服务端原文案、不出现「去登录」（防回归）；
// - 页面前置判断「请先登录该在线源」文案不变（本地 token 为空时仍显示原文）。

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
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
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

// 错误态不加载封面，但仍禁止任何真实网络逃逸。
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

/// 单层（无文件夹）在线源：漫画列表返回指定失败。
class _SingleListSource {
  _SingleListSource({
    required this.rawMessage,
    this.errorCode,
    this.statusCode,
  }) {
    source = ComicSource.named(
      key: 'jm',
      name: '测试 401 源',
      data: {'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: 'jm',
        title: '平台收藏',
        loadComic: (page, [folder]) async {
          loads++;
          return Res<List<BaseComic>>.error(
            rawMessage,
            errorCode: errorCode,
            statusCode: statusCode,
          );
        },
      ),
    );
  }

  final String rawMessage;
  final ResErrorCode? errorCode;
  final int? statusCode;
  late final ComicSource source;
  int loads = 0;
}

/// 多层在线源：夹列表返回指定失败。
class _FolderListSource {
  _FolderListSource() {
    source = ComicSource.named(
      key: 'jm',
      name: '测试 401 多夹源',
      data: {'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: 'jm',
        title: '平台收藏',
        multiFolder: true,
        allFavoritesId: '0',
        loadFolders: () async => const Res<Map<String, String>>.error(
          'Login expired: Invalid Status Code: 401.',
          errorCode: ResErrorCode.loginRequired,
          statusCode: 401,
        ),
        loadComic: (page, [folder]) async => const Res<List<BaseComic>>([]),
      ),
    );
  }

  late final ComicSource source;
}

void main() {
  late Directory temp;
  late List<String> settings;
  late List<ComicSource> sources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('pk-network-401-');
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
      WidgetTester tester, ComicSource source) async {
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

  group('networkFavoriteLoginFailure 构造（可复跑夹具）', () {
    test('401/loginRequired → 中文「需要登录」+ 去登录行动，无网页排查', () {
      final failure = networkFavoriteLoginFailure(
        sourceKey: 'jm',
        res: const Res<List<BaseComic>>.error(
          'Login expired: Invalid Status Code: 401.',
          errorCode: ResErrorCode.loginRequired,
          statusCode: 401,
        ),
      );
      expect(failure, isNotNull);
      expect(failure!.title, '需要登录');
      expect(failure.message, contains('重新登录'));
      expect(failure.message.contains('Login expired'), isFalse);
      expect(failure.actions, contains(OnlineSourceErrorAction.login));
      expect(failure.actions, contains(OnlineSourceErrorAction.retry));
      expect(
        failure.actions.contains(OnlineSourceErrorAction.openWebDiagnostics),
        isFalse,
      );
    });

    test('仅 statusCode 401（无错误码）也识别；非 401 返回 null', () {
      expect(
        networkFavoriteLoginFailure(
          sourceKey: 'jm',
          res: const Res<List<BaseComic>>.error('未登录', statusCode: 401),
        )?.title,
        '需要登录',
      );
      expect(
        networkFavoriteLoginFailure(
          sourceKey: 'jm',
          res: const Res<List<BaseComic>>.error(
            '服务端错误',
            errorCode: ResErrorCode.network,
            statusCode: 500,
          ),
        ),
        isNull,
      );
    });
  });

  testWidgets('漫画列表服务端 401 → 中文「需要登录」+「去登录」+「重试」', (tester) async {
    final fixture = _SingleListSource(
      rawMessage: 'Login expired: Invalid Status Code: 401.',
      errorCode: ResErrorCode.loginRequired,
      statusCode: 401,
    );
    await pumpWidgetWithSource(tester, fixture.source);

    expect(fixture.loads, 1);
    expect(find.textContaining('需要登录'), findsOneWidget);
    expect(find.textContaining('请重新登录后再打开'), findsOneWidget);
    expect(find.textContaining('Login expired'), findsNothing);
    expect(find.byKey(const ValueKey('network-favorites-comics-login')),
        findsOneWidget);
    expect(find.text('去登录'), findsOneWidget);
    expect(find.byKey(const ValueKey('network-favorites-comics-retry')),
        findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    // 本地前置判断的文案不应出现在服务端失败态。
    expect(find.text('请先登录该在线源'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('夹列表服务端 401 → 中文「需要登录」+「去登录」+「重试」', (tester) async {
    final fixture = _FolderListSource();
    await pumpWidgetWithSource(tester, fixture.source);

    expect(find.textContaining('需要登录'), findsOneWidget);
    expect(find.textContaining('Login expired'), findsNothing);
    expect(find.byKey(const ValueKey('network-favorites-folders-login')),
        findsOneWidget);
    expect(find.text('去登录'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('请先登录该在线源'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('非 401 失败保持服务端原文案，不出现「去登录」', (tester) async {
    final fixture = _SingleListSource(
      rawMessage: '服务端暂时不可用',
      errorCode: ResErrorCode.network,
      statusCode: 500,
    );
    await pumpWidgetWithSource(tester, fixture.source);

    expect(find.text('服务端暂时不可用'), findsOneWidget);
    expect(find.text('去登录'), findsNothing);
    expect(
      find.byKey(const ValueKey('network-favorites-comics-login')),
      findsNothing,
    );
    expect(find.text('重试'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
