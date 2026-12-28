// 本地搜索结果页「批量下载」支持 JS 收藏的页面级测试（116 号计划 P1-2）。
//
// 走真实 `LocalSearchPage` 的「长按多选 → 更多 → 批量下载」→ `_batchDownloadSelected`
// → JS 前置分流 → `prepareOnlineBatchDownloadPlan`（真实 JS 分支）→ 延迟选章器
// → `OnlineDownloadManager.instance.enqueueJsSource`。JS 引擎用假宿主；不联网。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_search_cover.dart';
import 'package:picakeep/foundation/local_search_data_source.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/pages/local_search_page.dart';
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart';
import 'package:sqlite3/open.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

const String _jsKey = 'jstest';
const String _sourceKey = 'custom_js_jstest';
const String _sourceName = 'JS测试源';

class _FakeJsHost extends JsEngineHost {
  _FakeJsHost(this.jsKey) : super(sourceKey: jsKey);

  final String jsKey;
  final Map<String, Map<String, dynamic>> details = {};
  final calls = <(String, List<Object?>)>[];

  @override
  bool hasPath(String globalName, String path) {
    if (path == 'comic.loadInfo') return true;
    if (path == 'comic.loadEp') return true;
    return false;
  }

  @override
  Object? callPath(
    String globalName,
    String path, [
    List<Object?> args = const <Object?>[],
  ]) {
    calls.add((path, List<Object?>.of(args)));
    if (path == 'comic.loadInfo') {
      final id = args.isEmpty ? '' : '${args.first}';
      return details[id] ??
          <String, Object?>{
            'id': id,
            'title': 'JS Book',
            'chapters': <String, Object?>{},
          };
    }
    return <String, Object?>{};
  }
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

FavoriteItem _jsFavorite(
  String target, {
  required String name,
  String typeKey = 'custom_js_jstest',
}) =>
    FavoriteItem(
      target: target,
      name: name,
      coverPath: '',
      author: '作者',
      type: FavoriteType(typeKey.hashCode),
      tags: const <String>[],
    );

LocalSearchResult _favoriteResult(String title, FavoriteItem comic) =>
    LocalSearchResult(
      title: title,
      author: '作者',
      sourceLabel: 'JS · 收藏',
      tags: const <String>[],
      favoriteItem: FavoriteItemWithFolderInfo(comic, 'Test folder'),
    );

Map<String, dynamic> _multiDetail() => <String, dynamic>{
      'id': 'work-7',
      'title': 'JS多章',
      'chapters': <String, Object>{
        'c1': '[第1话](https://example.invalid/c1?onClick)',
        'c2': '[第2话](https://example.invalid/c2?onClick)',
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
    );
  }

  late Directory workspace;
  late Directory downloadRoot;
  late List<String> savedSettings;
  late ComicSource jsSource;
  late _FakeJsHost host;
  late JsSourceRuntime runtime;
  var serial = 0;
  final originalPaths = PathProviderPlatform.instance;
  final originalRecording = LogManager.recordingEnabled;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('pk116_local_search_js_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    LogManager.recordingEnabled = originalRecording;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响结论。
    }
  });

  Future<void> installJsSource() async {
    final record = JsSourceRecord(
      key: _jsKey,
      name: _sourceName,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );
    final dir = Directory(p.join(App.dataPath, 'js_sources'));
    await dir.create(recursive: true);
    await File(p.join(dir.path, 'installations.json')).writeAsString(
      jsonEncode(<String, Object?>{
        'version': 1,
        'sources': <String, Object?>{_jsKey: record.toJson()},
      }),
    );
    await JsSources.load(
      dataPath: Directory(App.dataPath),
      initJs: '// 测试用 init.js',
    );
    ComicSourceTypeRegistry.invalidateCaches();
    jsSource = ComicSource.named(
      key: _sourceKey,
      name: _sourceName,
      requiresLogin: false,
    );
    ComicSource.sources.add(jsSource);
    host = _FakeJsHost(_jsKey)..details['work-7'] = _multiDetail();
    runtime = JsSourceRuntime(
      record: record,
      host: host,
      store: JsSourceStore(Directory(p.join(workspace.path, 'store-$_jsKey'))),
    );
    JsSources.runtimes[_jsKey] = runtime;
  }

  setUp(() async {
    savedSettings = List<String>.of(appdata.settings);
    downloadRoot =
        await Directory(p.join(workspace.path, 'dl-${serial++}')).create();
    appdata.settings[22] = downloadRoot.path;
    await installJsSource();
    OnlineDownloadManager.instance.pauseAll();
  });

  tearDown(() async {
    OnlineDownloadManager.instance.pauseAll();
    OnlineDownloadManager.instance
        .removeAll(OnlineDownloadManager.instance.tasks.map((t) => t.id).toList());
    try {
      await OnlineDownloadManager.instance
          .persistQueue()
          .timeout(const Duration(seconds: 3), onTimeout: () {});
    } catch (_) {
      // 队列落盘失败不掩蔽用例结论。
    }
    // `_chapterEnqueueTail`/`_queueSaveTail` 绑定创建时的 Zone：在真实 Zone 复位，
    // 避免下个 fake-async 用例 `.then` 到已结束 Zone 的 Future 上（见 116 回写）。
    OnlineDownloadManager.instance.debugResetSerialChainsForTesting();
    ComicSource.sources.removeWhere((s) => s.key.startsWith('custom_js_'));
    JsSources.index.remove(_jsKey);
    JsSources.runtimes.remove(_jsKey);
    JsSources.resetStoreForTesting();
    disposeBudget(_jsKey);
    ComicSourceTypeRegistry.invalidateCaches();
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    try {
      if (await downloadRoot.exists()) {
        await downloadRoot.delete(recursive: true);
      }
    } catch (_) {
      // 临时目录占用不掩蔽用例结论。
    }
  });

  Future<void> flush(WidgetTester tester, [int count = 1]) async {
    for (var i = 0; i < count; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> until(
      WidgetTester tester, bool Function() ready, String reason) async {
    for (var i = 0; i < 800 && !ready(); i++) {
      await flush(tester);
    }
    expect(ready(), isTrue, reason: reason);
  }

  Future<void> openPage(
      WidgetTester tester, List<LocalSearchResult> results) async {
    tester.view.physicalSize = const ui.Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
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
    ));
    await tester.pump();
    await flush(tester, 3);
  }

  Future<void> enterSelectionAndTapBatchDownload(
      WidgetTester tester, String title) async {
    await tester.longPress(find.text(title));
    await tester.pump();
    await until(tester, () => find.text('已选择 1 个项目').evaluate().isNotEmpty,
        '长按应进入多选态');
    await tester.tap(find.byKey(const ValueKey('local-search-selection-more')));
    await tester.pumpAndSettle();
    await tester.tap(
        find.byKey(const ValueKey('local-search-menu-batch-download')));
    // 提交链里有真实异步与进行中的反馈：不 pumpAndSettle，用固定 pump 启动。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> waitPicker(WidgetTester tester) async {
    await until(
        tester,
        () => find.byType(ChapterDownloadSelection).evaluate().isNotEmpty,
        '多章 JS 收藏应弹出延迟选章器');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> drain(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4));
  }

  group('本地搜索批量下载：JS 失败文案', () {
    testWidgets('未安装 JS 源：SnackBar 汇总含「JS 源未安装或已移除」，不是旧的不支持提示',
        (tester) async {
      final result = _favoriteResult(
        'JS未装',
        _jsFavorite(
          'js:custom_js_missing:work-9',
          name: 'JS未装',
          typeKey: 'custom_js_missing',
        ),
      );
      await openPage(tester, [result]);
      await until(tester, () => find.text('JS未装').evaluate().isNotEmpty,
          '搜索结果应渲染');
      await enterSelectionAndTapBatchDownload(tester, 'JS未装');
      await until(
          tester,
          () => find
              .textContaining('JS 源未安装或已移除')
              .evaluate()
              .isNotEmpty,
          '未安装 JS 源应在失败汇总里给出可读原因');
      expect(find.textContaining('该来源暂不支持批量下载'), findsNothing);
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
      await drain(tester);
    });

    testWidgets('停用 JS 源：SnackBar 汇总含「JS 源已停用」', (tester) async {
      final result = _favoriteResult(
        'JS停用',
        _jsFavorite('js:custom_js_jstest:work-7', name: 'JS停用'),
      );
      final updated = ComicSourceSettings.fromSettings(appdata.settings)
        ..enabled[_sourceKey] = false;
      updated.writeTo(appdata.settings);
      expect(jsSource.isEnabled, isFalse);

      await openPage(tester, [result]);
      await until(tester, () => find.text('JS停用').evaluate().isNotEmpty,
          '搜索结果应渲染');
      await enterSelectionAndTapBatchDownload(tester, 'JS停用');
      await until(
          tester,
          () => find.textContaining('JS 源已停用').evaluate().isNotEmpty,
          '停用 JS 源应在失败汇总里给出可读原因');
      expect(find.textContaining('该来源暂不支持批量下载'), findsNothing);
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
      await drain(tester);
    });
  });

  group('本地搜索批量下载：JS 入队', () {
    testWidgets('多章 JS 收藏：批量下载弹选章器，选第 2 章入队', (tester) async {
      final result = _favoriteResult(
        'JS多章',
        _jsFavorite('js:custom_js_jstest:work-7', name: 'JS多章'),
      );
      await openPage(tester, [result]);
      await until(tester, () => find.text('JS多章').evaluate().isNotEmpty,
          '搜索结果应渲染');
      await enterSelectionAndTapBatchDownload(tester, 'JS多章');
      await waitPicker(tester);
      expect(find.text('第1话'), findsWidgets);
      expect(find.text('第2话'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('chapter-download-1')));
      await tester.pump();
      await tester.tap(find.text('暂存所选（1）'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await until(
          tester,
          () => OnlineDownloadManager.instance.tasks.isNotEmpty,
          '确认选章后应入队 JS 任务');
      await flush(tester, 30);

      final task = OnlineDownloadManager.instance.tasks.single;
      expect(task.isJsSource, isTrue);
      expect(task.taskId, OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-7'));
      expect(task.sourceKey, _sourceKey);
      expect(task.requestedChapters, [1]);
      expect(task.totalEps, 2);
      await drain(tester);
    });

    testWidgets('单本 JS 收藏：批量下载不弹选章器，直接入队 1 章', (tester) async {
      host.details['single-1'] = <String, dynamic>{
        'id': 'single-1',
        'title': 'JS单本',
        'chapters': <String, Object>{},
      };
      final result = _favoriteResult(
        'JS单本',
        _jsFavorite('js:custom_js_jstest:single-1', name: 'JS单本'),
      );
      await openPage(tester, [result]);
      await until(tester, () => find.text('JS单本').evaluate().isNotEmpty,
          '搜索结果应渲染');
      await enterSelectionAndTapBatchDownload(tester, 'JS单本');
      await until(
          tester,
          () => OnlineDownloadManager.instance.tasks.isNotEmpty,
          '单本应直接入队（不弹选章器）');
      await flush(tester, 30);
      expect(find.byType(ChapterDownloadSelection), findsNothing);

      final task = OnlineDownloadManager.instance.tasks.single;
      expect(task.isJsSource, isTrue);
      expect(task.taskId, OnlineDownloadManager.jsDownloadId(_sourceKey, 'single-1'));
      expect(task.requestedChapters, [0]);
      expect(task.totalEps, 1);
      await drain(tester);
    });
  });
}
