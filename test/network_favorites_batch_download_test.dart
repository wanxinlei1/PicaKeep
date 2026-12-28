import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/favorite_data.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/foundation/cover_network_favorite_owners.dart'
    show synchronizeNetworkFavoriteCoverOwners;
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/jm_network/jm_models.dart';
import 'package:picakeep/network/pixiv_network/pixiv_models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/network_favorites_page.dart';
import 'support/cover_lifecycle_fixture.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.path);
  final String path;

  @override
  Future<String?> getApplicationCachePath() async => path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}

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

class _BatchFixture {
  _BatchFixture({required this.items, this.sourceKey = 'jm'}) {
    source = ComicSource.named(
      key: sourceKey,
      name: '批量下载测试源',
      data: {'token': 'offline-account'},
      favoriteData: FavoriteData(
        key: sourceKey,
        title: '平台收藏',
        loadComic: (page, [folder]) async =>
            Res<List<BaseComic>>(List<BaseComic>.of(items), subData: 1),
      ),
    );
  }

  final List<BaseComic> items;
  final String sourceKey;
  late final ComicSource source;
  final enqueued = <String>[];
  final enqueueResults = <String, Res<bool>>{};
  final cancelIds = <String>{};
  String? pendingComicId;
  Completer<BatchDownloadEntry?>? pendingEntry;

  BatchDownloadEntry _entry(BaseComic comic, String key) => BatchDownloadEntry(
        key: key,
        title: comic.title,
        enqueue: () async {
          enqueued.add(comic.id);
          return enqueueResults[comic.id] ?? const Res(true);
        },
      );

  Future<BatchDownloadEntry?> _buildEntry(
    BuildContext context,
    ComicSource source,
    BaseComic comic,
    String? folderId,
    String key,
  ) async {
    if (cancelIds.contains(comic.id)) return null;
    if (comic.id == pendingComicId) return pendingEntry!.future;
    return _entry(comic, key);
  }
}

JmComicBrief _comic(String id) => JmComicBrief(
      id: id,
      title: '批量作品$id',
      author: '作者$id',
      coverUrl: 'https://offline.invalid/$id.png',
      tags: const [],
    );

PixivComicBrief _pixiv(String id) => PixivComicBrief(
      id: id,
      title: '瀑布作品$id',
      cover: 'https://offline.invalid/$id.jpg',
      author: '作者$id',
      tags: const [],
      illustType: pixivIllustTypeIllust,
      pageCount: 1,
      width: 800,
      height: 1200,
    );
Future<GlobalKey<NavigatorState>> _pumpFixture(
    WidgetTester tester, _BatchFixture fixture) async {
  tester.view.physicalSize = const Size(430, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  ComicSource.sources
    ..clear()
    ..add(fixture.source);
  final navigator = GlobalKey<NavigatorState>();
  await tester.pumpWidget(MaterialApp(
    navigatorKey: navigator,
    home: Scaffold(
      body: NetworkFavoriteWidget(
        source: fixture.source,
        onExitSource: () {},
        batchEntryBuilder: fixture._buildEntry,
      ),
    ),
  ));
  await tester.pumpAndSettle();
  return navigator;
}

void main() {
  late Directory temp;
  late List<String> settings;
  late List<ComicSource> sources;
  final paths = PathProviderPlatform.instance;
  final savedHttp = HttpOverrides.current;

  setUpAll(() async {
    temp = await Directory.systemTemp.createTemp('pk-network-batch-');
    PathProviderPlatform.instance = _Paths(temp.path);
    await App.init(dataPathOverride: temp.path);
  });

  tearDownAll(() async {
    HistoryManager().dispose();
    await LocalFavoritesManager().dispose();
    await synchronizeNetworkFavoriteCoverOwners(dataRoot: App.dataPath);
    final ledger = File('${App.dataPath}/cover_lifecycle/ledger.db');
    if (await ledger.exists()) await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = paths;
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  setUp(() {
    settings = List<String>.of(appdata.settings);
    if (appdata.settings.length <= comicTileDisplayConfigSettingIndex) {
      appdata.settings.addAll(List<String>.filled(32, ''));
    }
    sources = List<ComicSource>.of(ComicSource.sources);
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

  testWidgets('列表长按直接进入多选，点选后统一提交且保留更多操作', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1'), _comic('2')]);
    await _pumpFixture(tester, fixture);

    final first = find.byType(DownloadedComicTile).at(0);
    final second = find.byType(DownloadedComicTile).at(1);
    await tester.longPress(first);
    await tester.pumpAndSettle();

    expect(find.text('已选 1 项'), findsOneWidget);
    expect(find.text('多选下载'), findsNothing, reason: '长按应直接进入选择态，不再先弹原操作菜单');
    expect(
        find.byKey(const ValueKey('network-favorite-more:jm::1')), findsNothing,
        reason: '卡片不再显示遮挡封面的圆形菜单按钮');

    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);

    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '下载'));
    await tester.pumpAndSettle();
    expect(fixture.enqueued, ['2']);
    expect(find.text('已加入下载队列 1 项'), findsOneWidget);
    expect(find.text('已选 1 项'), findsNothing);

    await tester.tap(first, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('转存本地'), findsOneWidget);
    expect(find.text('取消收藏'), findsNothing);
  });

  testWidgets('准备失败作品留在会话，其他作品仍可统一提交', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1'), _comic('2')]);
    fixture.cancelIds.add('1');
    await _pumpFixture(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget, reason: '失败项保留在会话中，可重试并显示失败状态');

    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '下载'));
    await tester.pump();
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
    await tester.pumpAndSettle();
    expect(fixture.enqueued, ['2']);
  });

  testWidgets('后台读取时仍可继续选和提交，提交等待准备完成', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1'), _comic('2')]);
    await _pumpFixture(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    fixture
      ..pendingComicId = '2'
      ..pendingEntry = Completer<BatchDownloadEntry?>();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('已选 2 项'), findsOneWidget, reason: '首项详情未完成时第二项仍可立即选中');

    await tester.tap(find.widgetWithText(FilledButton, '下载'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(fixture.enqueued, ['1'], reason: '准备完成的前序作品可先入队，提交等待慢请求再继续');
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '下载'))
          .onPressed,
      isNull,
      reason: '提交期间按钮置灰并等待准备中的作品',
    );

    fixture.pendingEntry!.complete(fixture._entry(_comic('2'), 'jm::2'));
    await tester.pumpAndSettle();
    expect(fixture.enqueued, ['1', '2']);
    expect(find.text('已选 2 项'), findsNothing);
  });

  testWidgets('路由遮挡期间丢弃迟到选择，并保留先前已暂存项', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1'), _comic('2')]);
    final navigator = await _pumpFixture(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    fixture
      ..pendingComicId = '2'
      ..pendingEntry = Completer<BatchDownloadEntry?>();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.pump();

    navigator.currentState!.push(MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('遮挡页')),
    ));
    await tester.pumpAndSettle();
    fixture.pendingEntry!.complete(fixture._entry(_comic('2'), 'jm::2'));
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();

    expect(find.text('已选 1 项'), findsOneWidget,
        reason: '迟到详情不得暂存；遮挡前已暂存的作品继续保留');
    await tester.tap(find.widgetWithText(FilledButton, '下载'));
    await tester.pumpAndSettle();
    expect(fixture.enqueued, ['1']);
  });

  testWidgets('当前来源账号代际变化会清除暂存，其他来源通知不会', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1')]);
    await _pumpFixture(tester, fixture);
    await tester.longPress(find.byType(DownloadedComicTile));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    ComicSource.notifyAvailabilityChanged('unrelated');
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    fixture.source.data['token'] = 'new-account';
    ComicSource.notifyAvailabilityChanged(fixture.source.key);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsNothing);
  });

  testWidgets('提交回执分别提示新增、已存在和失败作品', (tester) async {
    final fixture = _BatchFixture(
      items: [_comic('added'), _comic('existing'), _comic('failed')],
    )..enqueueResults.addAll({
        'added': const Res(true,
            subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.added)),
        'existing': const Res(true,
            subData: DownloadEnqueueReceipt(DownloadEnqueueStatus.existing)),
        'failed': const Res.error('离线队列失败'),
      });
    await _pumpFixture(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile).at(0));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DownloadedComicTile).at(1));
    await tester.tap(find.byType(DownloadedComicTile).at(2));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '下载'));
    await tester.pumpAndSettle();

    expect(
      find.text('新增 1 项，已存在 1 项，失败 1 项：离线队列失败'),
      findsOneWidget,
    );
    expect(find.text('已选 1 项'), findsOneWidget,
        reason: '失败项保留在当前会话，成功与已存在项从待提交列表移除');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Pixiv 瀑布流长按进入多选，点选切换并显示统一操作栏', (tester) async {
    final fixture = _BatchFixture(
      sourceKey: 'pixiv',
      items: [_pixiv('1'), _pixiv('2')],
    );
    await _pumpFixture(tester, fixture);

    expect(find.byType(OnlineWaterfallCard), findsNWidgets(2));
    await tester.longPress(find.byType(OnlineWaterfallCard).first);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.tap(find.byType(OnlineWaterfallCard).at(1));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    expect(find.byKey(const ValueKey('network-favorite-more:pixiv::1')),
        findsNothing);
    await tester.tap(
      find.byType(OnlineWaterfallCard).first,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('转存本地'), findsOneWidget, reason: '移除圆形按钮后仍可用桌面右键打开原菜单');
    expect(tester.takeException(), isNull);
  });
  testWidgets('触屏/返回在多选态先取消会话，再按页面层级收起', (tester) async {
    final fixture = _BatchFixture(items: [_comic('1')]);
    await _pumpFixture(tester, fixture);

    await tester.longPress(find.byType(DownloadedComicTile));
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('已选 1 项'), findsNothing);
    expect(find.byType(DownloadedComicTile), findsOneWidget,
        reason: '取消多选不应把漫画列表误收起');

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(DownloadedComicTile), findsOneWidget,
        reason: '单文件夹源没有第二级文件夹，返回由父级处理');
    expect(tester.takeException(), isNull);
  });
}
