import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:dio/dio.dart';
import 'package:image/image.dart' as img;
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/pages/online_common/online_waterfall_card.dart';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/foundation/cover_cache.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_trash_store.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'support/cover_lifecycle_fixture.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/work_cover_provider.dart';
import 'package:picakeep/foundation/image_loader/base_image_provider.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/image_pipeline/image_disk_quota.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/eh_network/eh_brief_models.dart';
import 'package:picakeep/network/online_image/online_image_manager.dart';
import 'package:picakeep/pages/online_common/online_comic_list_item.dart';

import 'support/http_image_fixture.dart';
import 'support/image_disk_quota_fixture.dart';

/// 共享 manager 的 Dio 持有同一 HttpClient；按地址把 loopback 交给现有
/// direct transport，其余地址沿用 Flutter 原 mock，避免真实站点请求。
class _LoopbackHttp extends HttpOverrides {
  _LoopbackHttp(this.fallback);
  final HttpOverrides fallback;
  final clients = <_LoopbackClient>[];
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = _LoopbackClient(
        directImageClient(), fallback.createHttpClient(context));
    clients.add(client);
    return client;
  }

  void close() {
    for (final client in clients) {
      client.close(force: true);
    }
  }
}

class _LoopbackClient implements HttpClient {
  _LoopbackClient(this.real, this.fallback);
  final HttpClient real, fallback;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      (url.host == '127.0.0.1' ? real : fallback).openUrl(method, url);
  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);
  @override
  bool get autoUncompress => real.autoUncompress;
  @override
  set autoUncompress(bool value) {
    real.autoUncompress = value;
    fallback.autoUncompress = value;
  }

  @override
  Duration? get connectionTimeout => real.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) {
    real.connectionTimeout = value;
  }

  @override
  Duration get idleTimeout => real.idleTimeout;
  @override
  set idleTimeout(Duration value) {
    real.idleTimeout = value;
  }

  @override
  int? get maxConnectionsPerHost => real.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? value) {
    real.maxConnectionsPerHost = value;
  }

  @override
  String? get userAgent => real.userAgent;
  @override
  set userAgent(String? value) {
    real.userAgent = value;
  }

  @override
  set findProxy(String Function(Uri)? value) {
    real.findProxy = value;
  }

  @override
  void close({bool force = false}) {
    real.close(force: force);
    fallback.close(force: force);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HttpClient.${invocation.memberName}');
}

/// 046 + 06：provider选择、真实headers与逐卡重建连续性。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final savedSettings = List<String>.of(appdata.settings);
  final savedHttp = HttpOverrides.current!;
  final savedMode = managedDataSourceMode;
  final savedQuota = ImageDiskQuota.overrideForTesting;
  late Directory cacheRoot;
  late _LoopbackHttp transport;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    configureCoverLifecycleSqlite();
    cacheRoot = await Directory.systemTemp.createTemp('online_cover_046_');
    await App.init(
        dataPathOverride: p.join(cacheRoot.path, 'app'),
        cachePathOverride: p.join(cacheRoot.path, 'cache'));
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
    setManagedDataRootOverride(App.dataPath);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.settings[22] = p.join(cacheRoot.path, 'downloads');
    await Directory(appdata.settings[22]).create();
    await HistoryManager().init();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoritesManager().init(dataRoots: [App.dataPath]);
    transport = _LoopbackHttp(savedHttp);
    HttpOverrides.global = transport;
  });

  tearDownAll(() async {
    await flushWorkCoverPreparation();
    await CoverCache.instance.flush();
    HistoryManager().dispose();
    // 注册的收尾不依赖测试通过；先排空/关 sidecar，再关 legacy 句柄。
    await LocalFavoritesManager().settleQueue();
    await LocalFavoriteGroupService.instance.dispose();
    await LocalFavoritesManager().dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    LocalTrashStore.instance.dispose();
    transport.close();
    await ImageDiskQuota.overrideForTesting?.drain();
    await closeCoverLifecycleFixture();
    HttpOverrides.global = savedHttp;
    ImageDiskQuota.overrideForTesting = savedQuota;
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    await cacheRoot.delete(recursive: true);
  });

  setUp(() {
    CoverObservation.setEnabled(false);
    CoverObservation.clear();
    appdata.settings[22] = p.join(cacheRoot.path, 'downloads');
    appdata.settings[managedDataSourceModeSettingIndex] =
        managedDataSourceModeCurrentOnly;
    appdata.blockingKeyword.clear();
    appdata.settings[44] = '0';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    LogManager.clear();
    clearOnlineCoverProviderCache();
    BaseImageProvider.clearCache();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    // 每条用例必须拿到一个全新的配额串行链。
    //
    // `ImageDiskQuota._serial` 是实例级串行队列，`_pendingOperations` 只在被排队
    // 的那次操作真正跑完时才回落。封面发布末尾会顺带触发一次目录维护
    // （`OnlineImageCache` 发布后 `ImageDiskQuota.shared.refresh()`），它读真实磁盘。
    // 用例结束时若那次真实 IO 还没回到本用例的 zone，收尾的 `complete` 永不执行，
    // 队列从此卡死 —— 之后所有 `admitPublication` 都排在永不到来的前序操作后面，
    // 封面拿不到字节，也就没有帧。这正是"前两个分支通过、后两个分支在首帧失败"的
    // 成因，属于跨用例 fixture 串扰，不是产品回退。每条用例换新实例即可隔离。
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
  });

  tearDown(() {
    CoverObservation.setEnabled(false);
    CoverObservation.clear();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    LogManager.clear();
    clearOnlineCoverProviderCache();
    BaseImageProvider.clearCache();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    // 同上：丢弃本用例可能残留的配额命令，避免 tearDownAll 的 `drain()` 去等
    // 一条已经失去 zone 的前序真实 IO。
    installTaskDiskQuota(() => [App.dataPath, App.cachePath]);
  });

  BaseComic comic(String url, {String id = 'fixture-1'}) => CustomComic(
        'title-$id',
        'author-$id',
        url,
        id,
        const <String>[],
        'description-$id',
        'fixture',
      );

  ComicSource sourceFor(
    String key, {
    ImageHeadersBuilder? headersBuilder,
    ImageProvider Function(String url)? providerBuilder,
  }) =>
      ComicSource.named(
        key: key,
        name: key,
        comicPageBuilder: (_) => const SizedBox.shrink(),
        imageHeadersBuilder: headersBuilder,
        imageProviderBuilder: providerBuilder,
      );

  Widget host(Widget child) => MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: 420, height: 420, child: child),
          ),
        ),
      );

  Future<void> pumpCard(
      WidgetTester tester, ComicSource source, BaseComic item) async {
    await tester.pumpWidget(host(OnlineComicListItem(
      source: source,
      comic: item,
      onTap: () {},
    )));
    await tester.pump();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(tester.takeException(), isNull);
  }

  ImageProvider<Object> renderedProvider(WidgetTester tester) =>
      tester.widget<Image>(find.byType(Image).first).image;

  /// 诊断用：逐卡报出 RawImage 是否存在、是否已有帧。
  ///
  /// 只在失败信息里使用；不改变任何断言或等待条件。
  /// `Finder` 本身不是 Element，取渲染对象必须走 `tester.renderObject<T>(finder)`
  /// （同一写法本文件 `capture()` 内已在用，127 轮编译通过）。
  String frameStates(WidgetTester tester, Iterable<String> ids) {
    final parts = <String>[];
    for (final id in ids) {
      final parent = find.byKey(ValueKey(id));
      final raws = find.descendant(
          of: parent, matching: find.byType(RawImage, skipOffstage: false));
      if (raws.evaluate().isEmpty) {
        parts.add('$id:no-raw');
        continue;
      }
      final render = tester.renderObject<RenderImage>(raws.first);
      parts.add('$id:${render.image == null ? 'no-frame' : 'frame'}');
    }
    return '{${parts.join(', ')}}';
  }

  test('header值中的分隔符不会与另一组请求头共用图片身份', () {
    const url = 'https://fixture.invalid/separator.jpg';
    final single =
        onlineCoverProvider(url: url, headers: const {'Cookie': 'x&Referer=y'});
    final split = onlineCoverProvider(
        url: url, headers: const {'Cookie': 'x', 'Referer': 'y'});
    expect(single, isNot(split));
    expect((single as StreamImageProvider).imageKey,
        isNot((split as StreamImageProvider).imageKey));
    expect(
        split,
        same(onlineCoverProvider(
            url: url, headers: const {'Referer': 'y', 'Cookie': 'x'})),
        reason: '同一组请求头的插入顺序不改变身份');
  });

  testWidgets('D1 imageProviderBuilder wins and headers builder is not called',
      (tester) async {
    var headerCalls = 0;
    final marker = MemoryImage(syntheticHttpPng());
    final source = sourceFor(
      'fixture-builder',
      providerBuilder: (_) => marker,
      headersBuilder: (_) {
        headerCalls++;
        return const <String, String>{'X-Fixture': 'must-not-run'};
      },
    );

    await pumpCard(
        tester, source, comic('https://fixture.invalid/builder.jpg'));

    expect(renderedProvider(tester), same(marker));
    expect(headerCalls, 0, reason: 'builder 分支优先时不应先调用 headers builder');
    await unmount(tester);
  });

  testWidgets(
      'D1 builder throw falls back without crashing and logs OnlineCoverBuilder',
      (tester) async {
    var headerCalls = 0;
    final source = sourceFor(
      'fixture-throw',
      providerBuilder: (_) => throw StateError('builder rejected'),
      headersBuilder: (_) {
        headerCalls++;
        return const <String, String>{'User-Agent': 'fixture'};
      },
    );
    final item = comic('https://fixture.invalid/throw.jpg');

    await pumpCard(tester, source, item);

    expect(tester.takeException(), isNull,
        reason: '同步 throw 必须被 helper 吞掉，不能崩掉列表 build');
    final provider = renderedProvider(tester);
    expect(provider, isA<StreamImageProvider>());
    expect(
        provider,
        same(onlineComicCoverProvider(
            source: sourceFor('fixture-throw'),
            comic: item,
            headers: const {'User-Agent': 'fixture'})));
    expect(
        provider,
        isNot(onlineComicCoverProvider(
            source: sourceFor('fixture-throw'),
            comic: item,
            headers: const {'User-Agent': 'another-account'})));
    expect(headerCalls, 1);

    final log = LogManager.logs
        .singleWhere((entry) => entry.title == 'OnlineCoverBuilder');
    expect(log.level, LogLevel.warning);
    expect(log.content, contains('source=fixture-throw'));
    expect(log.content, contains('url=https://fixture.invalid/throw.jpg'));
    expect(log.content, contains('type=StateError'));
    await unmount(tester);
  });

  testWidgets('EH list provider carries its imageHeadersBuilder headers',
      (tester) async {
    const headers = <String, String>{
      'Cookie': 'ipb_member_id=fixture',
      'User-Agent': 'eh-fixture-ua',
      'Referer': 'https://e-hentai.org/',
    };
    final source = sourceFor(
      'ehentai',
      headersBuilder: (_) => headers,
    );
    final item = comic('https://ehgt.org/t/eh-cover.jpg');
    final expected =
        onlineComicCoverProvider(source: source, comic: item, headers: headers);

    await pumpCard(tester, source, item);

    expect(renderedProvider(tester), same(expected),
        reason: '列表卡片必须把同一组 headers 交给共享作品入口');
    await unmount(tester);
  });

  testWidgets('NH list provider carries its Referer', (tester) async {
    const headers = <String, String>{'Referer': 'https://nhentai.net/'};
    final source = sourceFor(
      'nhentai',
      headersBuilder: (_) => headers,
    );
    final item = comic('https://t.nhentai.net/galleries/1/cover.jpg');
    final expected =
        onlineComicCoverProvider(source: source, comic: item, headers: headers);

    await pumpCard(tester, source, item);

    expect(renderedProvider(tester), same(expected));
    await unmount(tester);
  });

  testWidgets('empty headers still use the shared work cover pipeline',
      (tester) async {
    final source = sourceFor('fixture-plain');
    final item = comic('https://fixture.invalid/plain.jpg');

    await pumpCard(tester, source, item);

    final provider = renderedProvider(tester);
    expect(provider, isA<WorkCoverProvider>());
    expect((provider as StreamImageProvider).imageKey, contains(item.cover));
    await unmount(tester);
  });

  testWidgets('EH brief cover is normalized before the provider is built',
      (tester) async {
    final item = EhGalleryBrief(
      'title',
      'Doujinshi',
      '2026-01-01',
      'uploader',
      'https://s.exhentai.org/t/1.jpg',
      4.5,
      'https://e-hentai.org/g/1/abcdef/',
      const <String>[],
    );
    final source = sourceFor('ehentai');

    await pumpCard(tester, source, item);

    final provider = renderedProvider(tester);
    expect(provider, isA<WorkCoverProvider>());
    expect((provider as StreamImageProvider).imageKey,
        contains('https://ehgt.org/t/1.jpg'));
    expect(item.coverPath, 'https://s.exhentai.org/t/1.jpg',
        reason: '只在 getter 归一，模型原值必须保留');
    await unmount(tester);
  });

  testWidgets('one build calls the headers builder exactly once',
      (tester) async {
    var headerCalls = 0;
    final source = sourceFor(
      'fixture-count',
      headersBuilder: (_) {
        headerCalls++;
        return const <String, String>{'X-Fixture': 'count'};
      },
    );

    await tester.pumpWidget(host(OnlineComicListItem(
      source: source,
      comic: comic('https://fixture.invalid/count.jpg'),
      onTap: () {},
    )));
    await tester.pumpAndSettle();

    expect(headerCalls, 1, reason: 'helper 只能在单次 build 里调用一次 headers builder');
    await unmount(tester);
  });

  test('EH headers reach the OnlineImageManager request', () async {
    final fixture = await HttpImageFixture.start(
        (_, __) => HttpImageReply(syntheticHttpPng()));
    addTearDown(fixture.close);
    final dio = directImageDio();
    addTearDown(() => dio.close(force: true));
    final manager = OnlineImageManager.forTesting(dio);
    const headers = <String, String>{
      'Cookie': 'ipb_member_id=fixture',
      'User-Agent': 'eh-fixture-ua',
      'Referer': 'https://e-hentai.org/',
    };

    final result =
        await manager.getImage(fixture.url('/cover.png'), headers: headers);
    expect(await result.stream.expand((chunk) => chunk).toList(),
        syntheticHttpPng());

    final request = fixture.requestHeaders.single.toLowerCase();
    expect(request, contains('cookie: ipb_member_id=fixture'));
    expect(request, contains('user-agent: eh-fixture-ua'));
    expect(request, contains('referer: https://e-hentai.org/'));
  });

  // 06 S0b：仅覆盖实际执行的共享键、自定义builder与throw fallback。
  // Pixiv完整产品链与声明式runtime仍未验证，不用skip占位计入通过数。
  group('06 逐卡重建连续性', () {
    final pixels = <String, List<int>>{
      'red': [211, 47, 47, 255],
      'blue': [25, 118, 210, 255]
    };
    Uint8List png(String id) => img.encodePng(img.Image(width: 24, height: 32)
      ..clear(
          img.ColorRgba8(pixels[id]![0], pixels[id]![1], pixels[id]![2], 255)));

    /// 地址最后一段的颜色名整段匹配，不能用子串匹配。
    ///
    /// `shared-key-blue.png` 含有 "red"（sha-**red**-key）：旧 `contains('red')`
    /// 会把蓝卡路由成红图，于是 SDK key 相等与逐卡颜色两条断言一起失败 ——
    /// 那是 fixture 路由错误，不是产品串色。
    String colorOfUrl(Uri uri) =>
        uri.pathSegments.last.split('.').first.split('-').last;

    // 纯 fixture 接缝：作品封面在网络兜底时读 `workCoverImageManagerForTesting`
    // （lib/foundation/work_cover_resolver.dart:326-334 与 CoverCache.loadNetwork
    // 的 manager 参数）。默认实例的 `HttpClient()` 在 widget 测试里会被 binding
    // 的 mock 固定成 400/空体，directImageDio 则显式 runWithHttpOverrides 走真实
    // loopback，只连本测试绑定在 127.0.0.1 的受控 server，不出网。
    late Dio imageDio;
    late OnlineImageManager imageManager;
    OnlineImageManager? previousImageManager;
    setUp(() {
      previousImageManager = workCoverImageManagerForTesting;
      imageDio = directImageDio();
      imageManager = OnlineImageManager.forTesting(imageDio);
      workCoverImageManagerForTesting = imageManager;
    });
    tearDown(() {
      workCoverImageManagerForTesting = previousImageManager;
      imageDio.close(force: true);
    });

    /// 发布成功后 `OnlineImageCache._putStream` 会为 fresh lease 起一个 5 秒 TTL
    /// 计时器（lib/network/online_image/online_image_cache.dart:286-287）。它属于
    /// 产品既有 TTL，不是失败计时器；全部采样结束后按同一 TTL 让 fake clock 到期
    /// 排空即可，既不改 warm 首帧的采样位置，也不额外多 pump。
    Future<void> drainFreshLeaseTtl(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
    }

    Rect visibleRect(RenderImage render, Rect screen) {
      if (!render.attached || !render.hasSize || render.size.isEmpty) {
        return Rect.zero;
      }
      var rect = MatrixUtils.transformRect(
              render.getTransformTo(null), Offset.zero & render.size)
          .intersect(screen);
      RenderObject child = render;
      for (RenderObject? parent = child.parent;
          parent != null;
          child = parent, parent = parent.parent) {
        if (parent is RenderOffstage && parent.offstage) return Rect.zero;
        final clip = parent.describeApproximatePaintClip(child);
        if (clip != null) {
          rect = rect.intersect(
              MatrixUtils.transformRect(parent.getTransformTo(null), clip));
        }
      }
      return rect;
    }

    for (final branch in [
      'shared-key',
      'custom-builder',
      'ehentai',
      'builder-throw'
    ]) {
      testWidgets('$branch：两卡warm资格贯穿重建首提交帧与后续帧', (tester) async {
        CoverObservation.setEnabled(true);
        // 旧 `uri.path.contains('red')` 会把 shared-key 的蓝卡路由成红图；改为按
        // 地址最后一段的颜色名整段判定，两卡永远拿到自己那一色。
        String colorOf(Uri uri) => colorOfUrl(uri);
        final fixture = await HttpImageFixture.start(
            (uri, _) => HttpImageReply(png(colorOf(uri))));
        addTearDown(fixture.close);
        const headers = {
          'Cookie': 'account-fixture',
          'Referer': 'https://fixture.invalid/'
        };
        final source = sourceFor(
            branch == 'ehentai' ? 'ehentai' : 'fixture-$branch',
            headersBuilder: (_) => headers,
            providerBuilder: branch == 'custom-builder'
                ? (url) => StreamImageProvider(
                    () async => Stream<List<int>>.value(
                        png(url.contains('red') ? 'red' : 'blue')),
                    'custom::$url')
                : branch == 'builder-throw'
                    ? (_) => throw StateError('fixture fallback')
                    : null);
        final items = {
          for (final id in pixels.keys)
            id: comic(fixture.url('/$branch-$id.png'), id: id)
        };
        final boundary = GlobalKey();
        final warmKeys = <String, Object>{};
        final warmProviders = <String, ImageProvider<Object>>{};
        var warmed = false;
        var tick = 0;
        // [ds-o] 判定性诊断：只观测，不改采样预算、不改任何断言。
        // 目的：(1) 这条 fallback 前置链在本用例环境里到底耗时多少；
        // (2) provider 到底有没有被 resolve —— 用 ImageCache 的
        //     pending/keepAlive/live 判定。`RawImage` 在 Image.build 里总会存在
        //     （image 可为 null），所以"RawImage 存在"证明不了 resolve 过。
        final diag = Stopwatch()..start();
        final statusByCard = <String, String>{};
        var firstRequestTick = -1;
        void dsO(String message) =>
            debugPrint('[ds-o] ${diag.elapsedMilliseconds}ms $message');
        dsO('case-start branch=$branch cards=${items.keys.toList()}');
        Future<void> build() => tester.pumpWidget(RepaintBoundary(
            key: boundary,
            child: host(Column(children: [
              for (final entry in items.entries)
                OnlineComicListItem(
                    key: ValueKey(entry.key),
                    source: source,
                    comic: entry.value,
                    onTap: () {}),
            ]))));
        Future<bool> capture() async {
          final root =
              tester.renderObject<RenderRepaintBoundary>(find.byKey(boundary));
          final shot =
              (await tester.runAsync(() => root.toImage(pixelRatio: 1)))!;
          final data = (await tester.runAsync(
              () => shot.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
          final width = shot.width;
          shot.dispose();
          var allReady = true;
          for (final entry in items.entries) {
            final parent = find.byKey(ValueKey(entry.key));
            final imageFinder =
                find.descendant(of: parent, matching: find.byType(Image)).first;
            final provider = tester.widget<Image>(imageFinder).image;
            final rawFinder =
                find.descendant(of: parent, matching: find.byType(RawImage));
            final raw = rawFinder.evaluate().isEmpty
                ? null
                : tester.renderObject<RenderImage>(rawFinder.first);
            final screen = Offset.zero &
                (tester.view.physicalSize / tester.view.devicePixelRatio);
            final rect = raw == null ? Rect.zero : visibleRect(raw, screen);
            expect(rect.width, greaterThan(12), reason: '卡片必须实际在viewport中');
            expect(rect.height, greaterThan(12));
            final ready = raw?.image != null;
            allReady &= ready;
            List<int>? pixel;
            if (ready) {
              final bytes = (await tester.runAsync(() =>
                  raw!.image!.toByteData(format: ui.ImageByteFormat.rawRgba)))!;
              pixel = bytes.buffer.asUint8List().take(4).toList();
            }
            final key = (await tester.runAsync(() => provider.obtainKey(
                createLocalImageConfiguration(tester.element(imageFinder)))))!;
            final status =
                PaintingBinding.instance.imageCache.statusForKey(key);
            // [ds-o] 每帧记录：这一卡是否被 resolve（pending 表示已发起、
            // 尚未完成；live/keepAlive 表示已进缓存）。这三者全 false 说明
            // provider 从未被 load —— 即 (i)，而不是 (iii)。
            statusByCard[entry.key] =
                'pending=${status.pending} keepAlive=${status.keepAlive} '
                'live=${status.live}';
            if (firstRequestTick < 0 && fixture.requests.isNotEmpty) {
              firstRequestTick = tick;
              dsO('first-request tick=$tick '
                  'path=${fixture.requests.first.path}');
            }
            final point = root.globalToLocal(rect.center);
            final offset = (point.dy.floor() * width + point.dx.floor()) * 4;
            final painted =
                data.buffer.asUint8List().sublist(offset, offset + 4);
            if (warmed || ready) {
              expect(ready, isTrue,
                  reason: '[$branch/${entry.key}] warm后第$tick帧退占位');
              expect(pixel, pixels[entry.key], reason: '作品ID必须对应正确颜色');
              expect(painted, pixels[entry.key], reason: '屏幕像素必须真正显示目标封面');
            }
            if (warmed) {
              expect(key, warmKeys[entry.key],
                  reason: '比较真实SDK key equality，不用摘要替代');
              expect(provider, warmProviders[entry.key]);
              expect(status.live || status.keepAlive, isTrue);
            } else if (ready) {
              warmKeys[entry.key] = key;
              warmProviders[entry.key] = provider;
            }
          }
          tick++;
          return allReady;
        }

        // [ds-o] prepareCatalog 判定性探针（进入 provider load 之前）。
        //
        // `work_cover_resolver.dart` 有两个【文件级静态】：
        //   L24 `Object? _catalogVersion;`
        //   L25 `Future<(Object, StackTrace)?>? _catalogPreparation;`
        // 而 `flushWorkCoverPreparation()`（L28-32）的实现就是
        //   `while (_catalogPreparation != null) await _catalogPreparation;`
        // 所以：它【很快返回】⇒ 静态残留已排空；它【超时】⇒ 残留的目录准备
        // 任务永不完成，后续 `resolveWorkCover` 的 `await _prepareCatalog`
        // 就永远排在其后 —— 这正是 builder-throw 永久 pending 的机理。
        //
        // 这一句同时充当"排空"：把跨用例残留的目录准备在本用例内结算掉，
        // 使 provider 有机会真正走到网络。不改断言、不改采样预算。
        Future<String> drainPrepareCatalog() async {
          final watch = Stopwatch()..start();
          try {
            await tester.runAsync(() => flushWorkCoverPreparation()
                .timeout(const Duration(seconds: 5), onTimeout: () {}));
            return '${watch.elapsedMilliseconds}ms';
          } catch (error) {
            return '${watch.elapsedMilliseconds}ms(threw ${error.runtimeType})';
          }
        }

        dsO('prepareCatalog before-build took ${await drainPrepareCatalog()}');
        // [ds-o] A 路/B 路判定探针（`work_cover_resolver.dart:324-338`）：
        //   identity == null  ⇒ A 路 `getImage(...)`
        //   identity != null  ⇒ B 路 `CoverCache.instance.loadNetwork(...)`
        // `identity` 由 `CoverIdentity.fromSource(source.key, comic.id)`
        // （`online_comic_list_item.dart:171-172`）纯函数算出，这里原样复现，
        // 四分支都打印，供横向对照 —— 不是零信息探针。
        final probeSource =
            sourceFor(branch == 'ehentai' ? 'ehentai' : 'fixture-$branch');
        for (final entry in items.entries) {
          final identity =
              CoverIdentity.fromSource(probeSource.key, entry.value.id);
          dsO('path-probe card=${entry.key} id=${entry.value.id} '
              'source=${probeSource.key} '
              'identity=${identity == null ? 'null->A(getImage)' : '${identity.key}->B(loadNetwork)'} '
              'url=${entry.value.cover}');
        }
        await build();
        var ready = await capture();
        for (var i = 0; i < 240 && !ready; i++) {
          await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)));
          await tester.pump(const Duration(milliseconds: 16));
          ready = await capture();
        }
        dsO('prepareCatalog after-loop took ${await drainPrepareCatalog()}');
        // [ds-o] 判定性诊断：**纯观测**，不改采样预算、不改断言。
        // 注意：这里刻意**不调用** CoverCache.initialize() / hasRetained()。
        // 那两个 API 会真的打开账本，而"账本在采样期间从未打开"正是待验证的
        // 假设之一；在本用例里预热它会给紧随其后的 waterfall 用例伪造通过。
        //
        // 判别依据（三者足以区分 (i)/(iii)）：
        //  - resolve-state 全 false  ⇒ provider 从未被 load ⇒ (i)
        //  - pending=true 且 requests=0 ⇒ 已 load、卡在联网前 ⇒ (iii)
        //  - first-request 的 elapsed  ⇒ 这条前置链实际吃了多少预算
        final loopEndedMs = diag.elapsedMilliseconds;
        dsO('loop-end ticks=$tick totalElapsed=${loopEndedMs}ms '
            'ready=$ready requests=${fixture.requests.length} '
            'firstRequestTick=$firstRequestTick '
            'budgetPerLoop=5ms×240=1200ms');
        dsO('resolve-state $statusByCard');
        // 失败时把每张卡的真实状态带出来：只报 "Expected: true" 无法区分
        // "网络没到"、"配额排队"、"解码没出帧"三种成因，下一轮仍只能猜。
        expect(ready, isTrue,
            reason: '两张真实封面必须先出帧，不能仅any成功；'
                'items=${items.keys.toList()} '
                'requests=${fixture.requests.map((u) => u.path).toList()} '
                '有帧=${frameStates(tester, items.keys)} '
                'quotaPending=${ImageDiskQuota.shared.pendingOperations} '
                'quotaStage=${ImageDiskQuota.shared.operationStage} '
                'quotaRejected=${ImageDiskQuota.shared.lastRejection} '
                'logs=${LogManager.logs.reversed.map((l) => '${l.title}:${l.content}').take(6).toList()}');
        warmed = true;
        expect(warmKeys['red'], isNot(warmKeys['blue']));
        CoverObservation.beginAction('online-rebuild-$branch');
        await build();
        await capture(); // pumpWidget自己已提交一帧；立即采，不额外pump吞窗口。
        for (var i = 0; i < 16; i++) {
          await tester.pump(const Duration(milliseconds: 16));
          await capture();
        }
        final expectedBranch =
            branch == 'custom-builder' ? branch : 'shared-key';
        final events = CoverObservation.events
            .where((e) => e.action == 'online-list' && e.phase == 'provider')
            .toList();
        expect(events, isNotEmpty);
        expect(
            events.map((e) => e.versions).every((v) =>
                branch == 'custom-builder'
                    ? v == 'unknown'
                    : v != null && v != 'unknown'),
            isTrue);
        expect(events.map((e) => e.detail).toSet(), {expectedBranch},
            reason: 'throw后必须报告实际fallback分支');
        for (final item in items.values) {
          final id =
              CoverObservation.digest(onlineCoverObservationId(source, item));
          expect(events.any((e) => e.subject == id), isTrue);
          expect(
              CoverObservation.events.any((e) =>
                  e.action == 'tile' && e.phase == 'frame' && e.subject == id),
              isTrue);
        }
        if (branch == 'custom-builder') {
          expect(fixture.requests, isEmpty);
        } else {
          expect(fixture.requests, hasLength(2), reason: '两卡初载各一次，重建不重新传输');
          for (final request in fixture.requestHeaders) {
            expect(request.toLowerCase(), contains('cookie: account-fixture'));
            expect(request.toLowerCase(),
                contains('referer: https://fixture.invalid/'));
          }
        }
        expect(CoverObservation.events.join('\n'), isNot(contains('http')));
        await unmount(tester);
        // 采样已全部结束，此时才推进既有 TTL 排空发布后的 fresh lease。
        await drainFreshLeaseTtl(tester);
      });
    }

    testWidgets('waterfall同版本两卡、同卡不同decode尺寸保持可区分的归因', (tester) async {
      CoverObservation.setEnabled(true);
      final fixture = await HttpImageFixture.start((uri, _) =>
          HttpImageReply(png(uri.path.contains('red') ? 'red' : 'blue')));
      addTearDown(fixture.close);
      final identities = [
        CoverIdentity.fromSource('jm', '1001')!,
        CoverIdentity.fromSource('jm', '1002')!
      ];
      Widget card(int index, double width) => SizedBox(
          width: width,
          child: OnlineWaterfallCard(
              title: '',
              cover: fixture.url(index == 1 ? '/blue.png' : '/red.png'),
              coverIdentity: identities[index == 1 ? 1 : 0],
              imageHeaders: const {},
              onTap: () {}));
      await tester.pumpWidget(host(Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [card(0, 100), card(1, 100), card(2, 150)])));
      final images = find.descendant(
          of: find.byType(OnlineWaterfallCard), matching: find.byType(Image));
      bool framesReady() {
        final raw = find.descendant(
            of: find.byType(OnlineWaterfallCard),
            matching: find.byType(RawImage));
        return raw.evaluate().length == 3 &&
            raw
                .evaluate()
                .every((e) => (e.renderObject as RenderImage).image != null);
      }

      for (var i = 0; i < 240 && !framesReady(); i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      // 失败必须在原地报出"封面没出帧"，不能让随后的 `hasLength(3)` /
      // `frames` 空列表把根因伪装成"归因错误"。
      expect(framesReady(), isTrue, reason: '三张真实封面必须先各自出帧，否则后面的归因断言无从谈起');
      final providers =
          tester.widgetList<Image>(images).map((w) => w.image).toList();
      expect(providers, hasLength(3));
      final keys = <Object>[];
      for (final provider in providers) {
        keys.add(await provider.obtainKey(const ImageConfiguration()));
      }
      expect(keys[0], isNot(keys[1]));
      expect(keys[0], isNot(keys[2]));
      expect(CoverObservation.sourceDigest(providers[0]),
          CoverObservation.sourceDigest(providers[2]));
      expect(CoverObservation.sourceDigest(providers[0]),
          isNot(CoverObservation.sourceDigest(providers[1])));
      expect(CoverObservation.displayDigest(providers[0]),
          isNot(CoverObservation.displayDigest(providers[2])));
      final frames = CoverObservation.events
          .where((e) => e.action == 'online-waterfall' && e.phase == 'frame')
          .toList();
      expect(frames, hasLength(3));
      expect(frames.map((e) => e.subject).toSet(),
          identities.map((id) => CoverObservation.digest(id.key)).toSet());
      expect(frames.map((e) => e.displayKey).toSet(), hasLength(3));
      final raws = find
          .descendant(
              of: find.byType(OnlineWaterfallCard),
              matching: find.byType(RawImage))
          .evaluate()
          .toList();
      for (var i = 0; i < 3; i++) {
        final data = (await tester.runAsync(() =>
            (raws[i].renderObject as RenderImage)
                .image!
                .toByteData(format: ui.ImageByteFormat.rawRgba)))!;
        expect(data.buffer.asUint8List().take(4).toList(),
            pixels[i == 1 ? 'blue' : 'red']);
      }
      await unmount(tester);
      // 三张封面同样各自发布过一次；按同一 5 秒 TTL 排空 fresh lease 计时器。
      await drainFreshLeaseTtl(tester);
    });
  });
}
