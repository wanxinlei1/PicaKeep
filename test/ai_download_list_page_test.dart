/// 125 号计划 P1：AI 下载清单页的失败/批量统计反馈接线。
///
/// 通过页面新增的 `startDownload` / `startAll` 测试注入控制入队结果，不联网；
/// 待下载列表用真实的 [AiDownloadQueue.instance]（addItems 写入临时数据根）。
/// 真实入队（详情取数、6 源 switch、成功后移除条目）由
/// `ai_detail_unified_migration_test.dart` 覆盖。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:picakeep/pages/ai/ai_download_list_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => root;
}

AiResultItem _item(String source, String id, {String? title}) => AiResultItem(
      id: id,
      title: title ?? 'title-$id',
      author: 'author',
      coverUrl: '',
      source: source,
      tags: const [],
      availability: const {},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late PathProviderPlatform savedPaths;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    savedPaths = PathProviderPlatform.instance;
    workspace =
        await Directory.systemTemp.createTemp('ai_download_list_page_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues({});
    App.dataPath = '${workspace.path}${Platform.pathSeparator}app';
    await Directory(App.dataPath).create(recursive: true);
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = savedPaths;
    try {
      await closeCoverLifecycleFixture();
    } catch (_) {}
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    await AiDownloadQueue.instance.clear();
  });

  tearDown(() async {
    await AiDownloadQueue.instance.clear();
  });

  Future<void> pumpPage(
    WidgetTester tester, {
    Future<({bool ok, String? error})> Function(AiResultItem item)?
        startDownload,
    Future<({int ok, int failed})> Function()? startAll,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: AiDownloadListPage(
          startDownload: startDownload,
          startAll: startAll,
        ),
      ),
    );
    // 列表条目的 `AiResultCover` 会解析本地封面（目录扫描 / SQLite，真实 IO）。
    // testWidgets 默认的 FakeAsync 不会推进真实 IO；不把这些 Future 跑完，
    // tearDownAll 的 closeCoverLifecycleFixture 会一直等待目录准备。
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    await tester.runAsync(flushWorkCoverPreparation);
    await tester.pump();
  }

  /// 队列写入会真实落盘（`_save`）；testWidgets 的 FakeAsync 不推进真实 IO，
  /// 必须在 runAsync 里执行，否则 `addItems` 的 Future 永不完成。
  Future<void> enqueue(WidgetTester tester, List<AiResultItem> items) async {
    await tester.runAsync(() => AiDownloadQueue.instance.addItems(items));
  }

  testWidgets('单条下载失败 → SnackBar 显示「下载失败：<原因>」，条目仍留在待下载列表',
      (tester) async {
    await enqueue(tester, [_item('pixiv', '9001', title: 'Pixiv 作品')]);
    final calls = <AiResultItem>[];
    await pumpPage(
      tester,
      startDownload: (item) async {
        calls.add(item);
        return (ok: false, error: '网络连接失败');
      },
    );

    expect(find.text('Pixiv 作品'), findsOneWidget);
    await tester.tap(find.text('下载'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(calls, hasLength(1));
    expect(calls.single.source, 'pixiv');
    expect(find.text('下载失败：网络连接失败'), findsOneWidget);
    expect(AiDownloadQueue.instance.items, hasLength(1),
        reason: '页面只负责反馈，不自行移除队列条目');
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('单条下载成功 → SnackBar 显示「已加入下载队列」', (tester) async {
    await enqueue(tester, [_item('komiic', '62005', title: 'Komiic 作品')]);
    await pumpPage(
      tester,
      startDownload: (_) async => (ok: true, error: null),
    );

    await tester.tap(find.text('下载'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('已加入下载队列'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('全部开始部分失败 → SnackBar 显示成功/失败统计', (tester) async {
    await enqueue(tester, [
      _item('pixiv', '9001', title: 'Pixiv 作品'),
      _item('komiic', '62005', title: 'Komiic 作品'),
    ]);
    await pumpPage(tester, startAll: () async => (ok: 1, failed: 1));

    await tester.tap(find.byTooltip('全部开始下载'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('已开始 1 项，1 项失败'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('全部开始成功 → SnackBar 显示「已开始 N 项下载」', (tester) async {
    await enqueue(tester, [
      _item('pixiv', '9001', title: 'Pixiv 作品'),
      _item('komiic', '62005', title: 'Komiic 作品'),
    ]);
    await pumpPage(tester, startAll: () async => (ok: 2, failed: 0));

    await tester.tap(find.byTooltip('全部开始下载'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('已开始 2 项下载'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('全部开始重入返回 (0, 0) → 不弹空统计提示', (tester) async {
    await enqueue(tester, [_item('pixiv', '9001', title: 'Pixiv 作品')]);
    await pumpPage(tester, startAll: () async => (ok: 0, failed: 0));

    await tester.tap(find.byTooltip('全部开始下载'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('JS 自定源条目显示注册源名（绅士漫画），不把 custom_js_<key> 原样贴出',
      (tester) async {
    // 127 号计划 §127.2 F：来源标走 `aiResultSourceLabel`（ComicSource.find 显示名）。
    final savedSources = List<ComicSource>.of(ComicSource.sources);
    addTearDown(() {
      ComicSource.sources
        ..clear()
        ..addAll(savedSources);
    });
    ComicSource.sources.add(ComicSource.named(
      key: 'custom_js_wnacg',
      name: '绅士漫画',
      requiresLogin: false,
    ));
    await enqueue(tester, [
      _item('custom_js_wnacg', '226885', title: '绅士作品'),
    ]);
    await pumpPage(tester, startDownload: (_) async => (ok: true, error: null));

    expect(find.text('绅士作品'), findsOneWidget);
    expect(find.text('绅士漫画'), findsOneWidget);
    expect(find.text('custom_js_wnacg'), findsNothing);
  });
}
