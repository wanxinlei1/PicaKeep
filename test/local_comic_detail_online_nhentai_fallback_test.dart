// 124 §124.12：本地详情「在线详情」——首选内置 NHentai 但内置走不通时改用同站
// JS 源 nhentai；内置可用时仍走内置。
//
// 用户 2026-12-26 真机：内置 NH 未登录 → `nhentai.net/g/<id>/` 被 Cloudflare
// challenge 拦下（403）；同一时间已登录的 JS 源 nhentai 的 API 200。候选链只按
// 设置判断（内置启用 + R18 可见 → 首选内置），于是点「在线详情」直接进内置
// NH 详情页 → 403 报错，没有降级到 JS 源。
//
// 这里验证 `resolveLocalDetailOnlineOpenWithCheck`：
// - 首选是内置 NH 且同站 JS 源可用 → 先探测内置详情接口；成功仍开内置；
// - 探测失败（CF 403）→ 改开 JS 源、带非 R18 文案的降级提示；
// - 无同站 JS 源可降级（未装 / 停用）→ 不探测、原样开内置（错误由内置页展示）；
// - 首选已是 JS（R18 隐藏 / JS 优先设置）→ 不探测、保持既有 R18 提示 / 无提示；
// - 只对首选 `nhentai` 生效，非 NH 源不探测。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:picakeep/pages/online_comic/nhentai_comic_page_v2.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 假 JS 源详情页占位：记录拿到的作品 id。
///
/// 带 Scaffold 是为了让降级提示（SnackBar，由 MaterialApp 根 ScaffoldMessenger
/// 管理）在新路由上真的能显示——与真实 JS 详情页（自带 Scaffold）一致。
class _StubPage extends StatelessWidget {
  const _StubPage(this.comicId);

  final String comicId;

  @override
  Widget build(BuildContext context) =>
      Scaffold(body: Center(child: Text(comicId)));
}

ComicSource _fakeJsSource(String jsKey, {String? name}) => ComicSource.named(
      key: 'custom_js_$jsKey',
      name: name ?? jsKey,
      requiresLogin: false,
      comicPageBuilder: (comic) => _StubPage(comic.id),
    );

/// 写回后的下载记录（`type=other`、`sourceKey` 为站点锚点）；默认 NH。
CustomDownloadedItem _writebackItem({
  String sourceKey = 'nhentai',
  String comicId = '687575',
}) =>
    CustomDownloadedItem(
      id: 'venera_0123456789abcdef',
      name: '作品',
      subTitle: '',
      tags: const <String>[],
      sourceKey: sourceKey,
      sourceName: sourceKey,
      cover: '',
      comicId: comicId,
      downloadedEps: const <int>[],
      chapters: null,
    );

OnlineComicDetailFetchResult _ok(String sourceKey, String target) =>
    OnlineComicDetailFetchResult.success(
      OnlineComicDetail(
        sourceKey: sourceKey,
        target: target,
        id: target,
        fetchedAt: DateTime.utc(2026, 12, 26),
      ),
    );

/// 真机内置 NH 未登录时的失败形态：Cloudflare challenge 403（统一详情入口
/// 把 `NhentaiNetwork().getComicInfo` 的 `Res.error` 归成 failed + 原始文案）。
OnlineComicDetailFetchResult _cf403() => OnlineComicDetailFetchResult.failure(
      OnlineComicDetailFailureKind.failed,
      errorMessage: 'NH 返回 Cloudflare 人机验证页',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Appdata savedAppdata;
  late List<ComicSource> savedSources;
  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late bool savedRecording;

  void configure({
    bool r18Visible = true,
    Map<String, bool> enabled = const <String, bool>{},
    SourceOpenPriority priority = SourceOpenPriority.builtInFirst,
  }) {
    appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
      enabled: Map<String, bool>.of(enabled),
      r18SourcesVisible: r18Visible,
    ).encode();
    appdata.settings[sourceOpenPrioritySettingIndex] = priority.storageValue;
  }

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('pk124_nh_online_');
    savedPaths = PathProviderPlatform.instance;
    savedRecording = LogManager.recordingEnabled;
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = savedPaths;
    LogManager.recordingEnabled = savedRecording;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响结论。
    }
  });

  setUp(() {
    savedAppdata = appdata;
    savedSources = List<ComicSource>.of(ComicSource.sources);
    appdata = Appdata();
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    appdata = savedAppdata;
  });

  group('resolveLocalDetailOnlineOpenWithCheck · 内置 NH → 同站 JS nhentai', () {
    test('内置 NH 探测成功 → 仍开内置页（NhentaiComicPageV2），不提示', () async {
      configure();
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        _writebackItem(),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _ok(sourceKey, target);
        },
      );

      expect(calls, <(String, String)>[('nhentai', '687575')]);
      expect(result.sourceKey, 'nhentai', reason: '内置能用仍走内置');
      expect(result.page, isA<NhentaiComicPageV2>());
      expect((result.page as NhentaiComicPageV2).comicId, '687575');
      expect(result.notice, isNull);
    });

    test('内置 NH 探测失败（未登录 → CF 403 challenge）→ 改开 JS 源并给出非 R18 提示',
        () async {
      configure();
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        _writebackItem(),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _cf403();
        },
      );

      expect(calls, <(String, String)>[('nhentai', '687575')],
          reason: '只探测内置一次；失败后不再探测 JS（直接开 JS 页）');
      expect(result.sourceKey, 'custom_js_nhentai');
      expect(result.page, isA<_StubPage>());
      expect((result.page as _StubPage).comicId, '687575');
      final notice = result.notice ?? '';
      expect(notice, contains('内置源「Nhentai」当前不可用'));
      expect(notice, contains('未登录或被 Cloudflare 站点验证拦截'));
      expect(notice, contains('已改用 JS 源「nhentai」打开'));
      expect(notice, isNot(contains('R18')),
          reason: '这不是 R18 可见性问题，不能套 R18 文案把用户引去开 R18 开关');
    });

    test('内置 NH 下载条目（DownloadType.nhentai）同样：探测失败 → JS 源', () async {
      configure();
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        NhentaiDownloadedComic(comicID: '123456', title: 'NH'),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _cf403();
        },
      );

      expect(calls, <(String, String)>[('nhentai', '123456')]);
      expect(result.sourceKey, 'custom_js_nhentai');
      expect((result.page as _StubPage).comicId, '123456');
      expect(result.notice, contains('已改用 JS 源「nhentai」打开'));
    });

    test('同站 JS 源未安装 → 不探测、原样开内置（错误仍由内置页展示）', () async {
      configure();
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        _writebackItem(),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _cf403();
        },
      );

      expect(calls, isEmpty, reason: '没有同站 JS 源可降级 → 不做额外探测');
      expect(result.sourceKey, 'nhentai');
      expect(result.page, isA<NhentaiComicPageV2>());
      expect(result.notice, isNull);
    });

    test('同站 JS 源已停用 → 不探测、原样开内置', () async {
      configure(enabled: const <String, bool>{'custom_js_nhentai': false});
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        _writebackItem(),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _cf403();
        },
      );

      expect(calls, isEmpty);
      expect(result.sourceKey, 'nhentai');
      expect(result.page, isA<NhentaiComicPageV2>());
    });

    test('R18 隐藏 → 保持既有 R18 降级：选 JS、带 R18 提示、不探测', () async {
      configure(r18Visible: false);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        _writebackItem(),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _ok(sourceKey, target);
        },
      );

      expect(calls, isEmpty, reason: '首选已是 JS，不做内置探测');
      expect(result.sourceKey, 'custom_js_nhentai');
      expect(result.notice, contains('R18 开关未打开'));
      expect(result.notice, isNot(contains('Cloudflare')));
    });

    test('JS 优先设置 → 直接选 JS、不探测、无提示', () async {
      configure(priority: SourceOpenPriority.jsFirst);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        _writebackItem(),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _ok(sourceKey, target);
        },
      );

      expect(calls, isEmpty);
      expect(result.sourceKey, 'custom_js_nhentai');
      expect(result.notice, isNull);
    });

    test('非 NH 源（JM）首选内置 → 不探测；即使同站 JS 源可用也不改道', () async {
      configure();
      ComicSource.sources.add(_fakeJsSource('jm', name: 'JM JS'));
      final calls = <(String, String)>[];

      final result = await resolveLocalDetailOnlineOpenWithCheck(
        _writebackItem(sourceKey: 'jm', comicId: '1228705'),
        detailFetcher: (sourceKey, target) async {
          calls.add((sourceKey, target));
          return _cf403();
        },
      );

      expect(calls, isEmpty);
      expect(result.sourceKey, 'jm');
      expect(result.notice, isNull);
    });
  });

  group('本地详情页「在线详情」widget（注入 fetcher，不联网）', () {
    testWidgets('点击在线详情：内置 NH 探测 403 → 打开 JS 源页并显示降级提示', (tester) async {
      configure(r18Visible: true);
      ComicSource.sources.add(_fakeJsSource('nhentai', name: 'nhentai'));
      // 注：testWidgets 的闭包里 `<(String, String)>[]` 会被 CFE 当成比较表达式
      // 解析失败；这里用 'sourceKey|target' 字符串记录调用。
      final calls = <String>[];

      tester.view.physicalSize = const Size(430, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey,
        home: LocalComicDetailPage(
          comic: _writebackItem(),
          debugLocalItems: const <DownloadedItem>[],
          debugFavoriteTagsLoader: (_) async => const <String>[],
          debugOnlineComicDetailFetcher: (sourceKey, target) async {
            calls.add('$sourceKey|$target');
            return _cf403();
          },
        ),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('在线详情'), findsOneWidget);
      await tester.tap(find.text('在线详情'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));

      expect(calls, <String>['nhentai|687575']);
      expect(find.byType(_StubPage), findsOneWidget,
          reason: '应打开同站 JS 源 nhentai 的详情页，而不是内置 NH 页');
      expect(find.byType(NhentaiComicPageV2), findsNothing);
      expect(find.textContaining('已改用 JS 源「nhentai」打开'), findsOneWidget);
    });
  });
}
