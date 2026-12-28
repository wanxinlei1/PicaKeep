// 本地收藏夹内容页（`ComicsPageView`）JS 收藏多选下载的页面级测试（116 号计划
// P0 步骤 5-B）。与在线 JS 测试（`online_batch_download_js_test.dart`）互补：
// 这里走真实页面路径 `_prepareLocalBatchComic` → `resolveJsFavoriteBatchTarget`
// → `prepareOnlineBatchDownloadPlan` 的真实 JS 分支 → 真实 UI（长按多选、更多操作
// 面板「下载选中」、延迟选章器）→ `OnlineDownloadManager.instance` 入队。
//
// JS 引擎用假宿主；页面走真实 `OnlineDownloadManager.instance`，下载根由
// `appdata.settings[22]` 指向临时目录；需要预置已下载记录时用 `forTesting`
// 管理器写同一根下的 download.db，页面用 `instance` 读回（真实落库语义）。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/operation_queue_feedback/operation_queue_feedback.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/favorites/local_favorites.dart';
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart';
import 'package:shared_preferences/shared_preferences.dart';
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

Map<String, dynamic> _multiDetail({
  String id = 'work-7',
  String title = 'JS Book',
}) =>
    <String, dynamic>{
      'id': id,
      'title': title,
      'chapters': <String, Object>{
        'c1': '[第1话](https://example.invalid/c1?onClick)',
        'c2': '[第2话](https://example.invalid/c2?onClick)',
      },
    };

FavoriteItem _fav(
  String target, {
  String name = 'JS 收藏',
  String key = 'jstest',
}) =>
    FavoriteItem(
      target: target,
      name: name,
      coverPath: '',
      author: '作者',
      type: FavoriteType('custom_js_$key'.hashCode),
      tags: const <String>[],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
    );
  }

  final manager = LocalFavoritesManager();
  final oldPaths = PathProviderPlatform.instance;
  late Directory workspace;
  late Directory root;
  late Directory downloadRoot;
  late List<String> settings;
  late ComicSource jsSource;
  late _FakeJsHost host;
  late JsSourceRuntime runtime;
  late OnlineDownloadManager downloadManager;
  var serial = 0;
  final originalRecording = LogManager.recordingEnabled;

  Future<Res<List<String>>> loader(
      String sourceKey, String comicId, int index, String chapterId) async {
    return Res(List<String>.generate(
        2, (page) => 'https://offline.invalid/$sourceKey/$chapterId/${page + 1}.jpg'));
  }

  Future<void> writer(String sourceKey, String url, File target,
      Map<String, String> headers) async {
    await target.writeAsBytes(utf8.encode(url), flush: true);
  }

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace =
        await Directory.systemTemp.createTemp('pk_js_batch_workspace_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = oldPaths;
    LogManager.recordingEnabled = originalRecording;
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响结论。
    }
  });

  /// 真实装载一份只含 jstest 的 JS 安装索引，并注册源运行时与假宿主。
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
    SharedPreferences.setMockInitialValues(<String, Object>{});
    settings = List<String>.of(appdata.settings);
    appdata.settings[227] = '1';
    appdata.settings[228] = '1';
    appdata.settings[comicTileDisplayConfigSettingIndex] = '{}';
    appdata.settings[pixivDownloadDirSettingIndex] = '';

    final suffix = serial++;
    root = await Directory(p.join(workspace.path, 'case-$suffix')).create();
    downloadRoot =
        await Directory(p.join(workspace.path, 'dl-$suffix')).create();
    appdata.settings[22] = downloadRoot.path;

    setManagedDataRootOverride(root.path);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: [root.path],
      groupRootPath: p.join(root.path, 'groups'),
      contextIndexDirectory: p.join(root.path, 'pending-context'),
    );
    await manager.init(dataRoots: [root.path]);
    await manager.createFolder('t');

    await installJsSource();
    downloadManager = OnlineDownloadManager.forTesting(
      downloadRoot: downloadRoot.path,
      chapterLoader: loader,
      chapterFileWriter: writer,
    )..pauseAll();
    OnlineDownloadManager.instance.pauseAll();
  });

  tearDown(() async {
    // 真机/页面走 `OnlineDownloadManager.instance`：同步清任务，避免污染下一用例。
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
    // 关键：`_chapterEnqueueTail`/`_queueSaveTail` 绑定创建时的 Zone。上个用例的
    // fake-async Zone 已结束，不在这里（真实 Zone）复位的话，本处之后的下一个
    // 用例 `.then` 到旧 Zone 的 Future 上，入队会永久排队（见 116 回写）。
    OnlineDownloadManager.instance.debugResetSerialChainsForTesting();
    downloadManager.pauseAll();
    downloadManager.removeAll(downloadManager.tasks.map((t) => t.id).toList());
    try {
      // 有界等待：`_queueSaveTail` 可能仍挂在 testWidgets 的 fake-async zone 上，
      // 不能用无超时的 await 让 tearDown 永久挂起。
      await downloadManager
          .persistQueue()
          .timeout(const Duration(seconds: 3), onTimeout: () {});
    } catch (_) {
      // 同上。
    }
    downloadManager.version.dispose();

    await LocalFavoriteGroupService.instance.dispose();
    await manager.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    if (await File(p.join(App.dataPath, 'cover_lifecycle', 'ledger.db'))
        .exists()) {
      await closeCoverLifecycleFixture();
    }
    setManagedDataRootOverride(null);
    ComicSource.sources.removeWhere((s) => s.key.startsWith('custom_js_'));
    JsSources.index.remove(_jsKey);
    JsSources.runtimes.remove(_jsKey);
    JsSources.resetStoreForTesting();
    disposeBudget(_jsKey);
    appdata.settings
      ..clear()
      ..addAll(settings);
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } catch (_) {
      // 临时目录占用不掩蔽用例结论。
    }
    try {
      if (await downloadRoot.exists()) await downloadRoot.delete(recursive: true);
    } catch (_) {
      // 同上。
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

  /// 在 testWidgets 的 fake-async 区里驱动真实异步（队列落盘/DB 读取）到完成。
  Future<T> awaitFuture<T>(WidgetTester tester, Future<T> future,
      {String reason = 'Future 未在预期时间内完成'}) async {
    var done = false;
    late T value;
    Object? failure;
    StackTrace? failureStack;
    future.then((v) {
      value = v;
      done = true;
    }, onError: (Object e, StackTrace s) {
      failure = e;
      failureStack = s;
      done = true;
    });
    for (var i = 0; i < 800 && !done; i++) {
      await flush(tester);
    }
    expect(done, isTrue, reason: reason);
    if (failure != null) {
      Error.throwWithStackTrace(failure!, failureStack ?? StackTrace.current);
    }
    return value;
  }

  List<OperationQueueTask> queueTasks(WidgetTester tester) {
    final capsules = find.byType(OperationQueueCapsule);
    if (capsules.evaluate().isEmpty) return const <OperationQueueTask>[];
    return tester.widget<OperationQueueCapsule>(capsules.first).tasks;
  }

  bool hasTask(WidgetTester tester, OperationQueueStatus status) =>
      queueTasks(tester).any((task) => task.status == status);

  Future<void> pumpPage(WidgetTester tester, List<FavoriteItem> selected) async {
    // 页面走 `OnlineDownloadManager.instance`（生产单例，无法注入 forTesting
    // 队列加载器）。先在 testWidgets 自己的 fake-async 区里用 pump 循环完成一次
    // 章节状态查询（dummy 候选、不改变任何状态）：让实例的首次队列加载 /
    // `_chapterRecords` 初始化在这里走完。否则它留到点击「下载选中」后的提交链
    // 里首次触发，与 UI 交互争夺同一 fake-async 区，入队链推进极慢（实测 800
    // 轮循环仍等不到任务）。
    await awaitFuture(
      tester,
      OnlineDownloadManager.instance.chapterStatuses(
        sourceKey: _sourceKey,
        candidateIds: const <String>['warmup-none'],
        chapterCount: 1,
      ),
      reason: '预热的章节状态查询应完成',
    );
    tester.view.physicalSize = const ui.Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ComicsPageView(folder: 't', selectedComics: selected),
        bottomNavigationBar: const SizedBox(
          key: ValueKey('fixture-bottom-navigation-bar'),
          height: 56,
          child: ColoredBox(color: Colors.black12),
        ),
      ),
    ));
    await tester.pump();
  }

  Future<void> drainPage(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 4));
  }

  /// 点「更多操作」面板 → 「下载选中」。
  Future<void> tapDownloadSelected(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载选中'));
    // 点击后提交链里有真实异步（章节状态读库）与进行中的反馈动画：不能
    // pumpAndSettle（会等不静止超时），改用固定 pump 让菜单收起、提交启动。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  Future<void> waitPicker(WidgetTester tester) async {
    await until(
        tester,
        () => find.byType(ChapterDownloadSelection).evaluate().isNotEmpty,
        '多章应弹出延迟选章器');
    // 等 sheet 滑入动画结束，章节格子才落到屏内可点（同样不用 pumpAndSettle：
    // 提交链里可能还有持续动画）。
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 通过 `forTesting` 管理器真实入队并下载完成，落一条 download.db 记录。
  Future<OnlineDownloadTask> seedDownload(
    WidgetTester tester,
    JsComicDetail detail, {
    List<int>? chapters,
  }) async {
    final res = await awaitFuture(
      tester,
      downloadManager.enqueueJsSourceForTesting(
        detail,
        sourceKey: _sourceKey,
        sourceName: _sourceName,
        chapterIndexes: chapters,
      ),
      reason: '预置下载应成功入队',
    );
    expect(res.error, isFalse, reason: '${res.errorMessage}');
    final task = downloadManager.tasks.single;
    downloadManager.retry(task.id);
    await until(
        tester, () => task.completed || task.error != null, '预置下载应完成');
    expect(task.error, isNull, reason: '${task.error}');
    expect(task.completed, isTrue);
    downloadManager.pauseAll();
    // 下载完成标记可能早于收尾落盘/落库的落定：再推进几轮，避免残留 fake-zone
    // 续体拖到 tearDown。
    await flush(tester, 5);
    return task;
  }

  group('页面级：多章 JS 收藏长按多选下载', () {
    testWidgets('长按→准备成功→下载选中→选章器→选第 2 章入队', (tester) async {
      final fav = _fav('js:custom_js_jstest:work-7', name: 'JS多章收藏');
      await tester.runAsync(() => manager.addComic('t', fav));
      final selected = <FavoriteItem>[];
      await pumpPage(tester, selected);
      await until(tester, () => find.text('JS多章收藏').evaluate().isNotEmpty,
          '本地收藏条目应渲染');

      await tester.longPress(find.text('JS多章收藏'));
      await tester.pump();
      await until(
          tester,
          () => hasTask(tester, OperationQueueStatus.completed),
          'JS 多章准备应成功（操作队列出现完成项，而不是失败项）');
      expect(find.textContaining('读取作品信息失败'), findsNothing);
      expect(hasTask(tester, OperationQueueStatus.failed), isFalse);

      await tapDownloadSelected(tester);
      await waitPicker(tester);
      // 章节名与详情/落库同口径：隐藏链接被剥掉。
      expect(find.text('第1话'), findsWidgets);
      expect(find.text('第2话'), findsWidgets);
      expect(find.textContaining('example.invalid'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('chapter-download-1')));
      await tester.pump();
      await tester.tap(find.text('暂存所选（1）'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await until(
          tester,
          () => OnlineDownloadManager.instance.tasks.isNotEmpty,
          '确认选章后应入队 JS 任务');
      // 任务在 `_saveQueue` 之前就写入 `_tasks`；继续驱动几轮，等收尾落盘与
      // `_chapterEnqueueTail` 串行链完成（否则实例的 tail 会挂在已结束的
      // fake-async zone 上，后续用例的入队永远排不上）。
      await flush(tester, 30);

      final task = OnlineDownloadManager.instance.tasks.single;
      expect(task.isJsSource, isTrue);
      expect(task.taskId, OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-7'));
      expect(task.sourceKey, _sourceKey);
      expect(task.requestedChapters, [1], reason: '只入队选中的第 2 章');
      expect(task.totalEps, 2);

      await drainPage(tester);
    });

    testWidgets('单本 JS 收藏：不弹选章器，直接入队 1 章', (tester) async {
      host.details['single-1'] = <String, dynamic>{
        'id': 'single-1',
        'title': 'JS 单本',
        'chapters': <String, Object>{},
      };
      final fav = _fav('js:custom_js_jstest:single-1', name: 'JS单本收藏');
      await tester.runAsync(() => manager.addComic('t', fav));
      final selected = <FavoriteItem>[];
      await pumpPage(tester, selected);
      await until(tester, () => find.text('JS单本收藏').evaluate().isNotEmpty,
          '本地收藏条目应渲染');

      await tester.longPress(find.text('JS单本收藏'));
      await tester.pump();
      await until(
          tester,
          () => hasTask(tester, OperationQueueStatus.completed),
          'JS 单本准备应成功');

      await tapDownloadSelected(tester);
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

      await drainPage(tester);
    });
  });

  group('页面级：失败文案与已下载状态', () {
    testWidgets('未安装 JS 源：失败项文案含「JS 源未安装或已移除」，不是旧的不支持提示',
        (tester) async {
      final fav = FavoriteItem(
        target: 'js:custom_js_missing:work-9',
        name: 'JS未装收藏',
        coverPath: '',
        author: '',
        type: FavoriteType('custom_js_missing'.hashCode),
        tags: const <String>[],
      );
      await tester.runAsync(() => manager.addComic('t', fav));
      final selected = <FavoriteItem>[];
      await pumpPage(tester, selected);
      await until(tester, () => find.text('JS未装收藏').evaluate().isNotEmpty,
          '本地收藏条目应渲染');

      await tester.longPress(find.text('JS未装收藏'));
      await tester.pump();
      await until(
          tester,
          () => hasTask(tester, OperationQueueStatus.failed),
          '未安装 JS 源应在准备阶段失败并投影为常驻失败项');

      final failed = queueTasks(tester)
          .firstWhere((task) => task.status == OperationQueueStatus.failed);
      final detail = failed.detail ?? '';
      expect(detail, contains('JS 源未安装或已移除'));
      expect(detail, contains('读取作品信息失败'));
      expect(detail, isNot(contains('该来源暂不支持批量下载')));
      expect(OnlineDownloadManager.instance.tasks, isEmpty);

      await drainPage(tester);
    });

    testWidgets('停用 JS 源：失败项文案含「JS 源已停用」', (tester) async {
      final fav = _fav('js:custom_js_jstest:work-7', name: 'JS停用收藏');
      await tester.runAsync(() => manager.addComic('t', fav));
      final updated = ComicSourceSettings.fromSettings(appdata.settings)
        ..enabled[_sourceKey] = false;
      updated.writeTo(appdata.settings);
      expect(jsSource.isEnabled, isFalse);

      final selected = <FavoriteItem>[];
      await pumpPage(tester, selected);
      await until(tester, () => find.text('JS停用收藏').evaluate().isNotEmpty,
          '本地收藏条目应渲染');

      await tester.longPress(find.text('JS停用收藏'));
      await tester.pump();
      await until(
          tester,
          () => hasTask(tester, OperationQueueStatus.failed),
          '停用 JS 源应在准备阶段失败');

      final failed = queueTasks(tester)
          .firstWhere((task) => task.status == OperationQueueStatus.failed);
      final detail = failed.detail ?? '';
      expect(detail, contains('JS 源已停用，请先在来源设置里启用'));
      expect(detail, isNot(contains('该来源暂不支持批量下载')));
      expect(OnlineDownloadManager.instance.tasks, isEmpty);

      await drainPage(tester);
    });

    testWidgets('已下载单本 JS 收藏：点下载提示已存在/跳过，不新增任务、无失败项',
        (tester) async {
      host.details['single-1'] = <String, dynamic>{
        'id': 'single-1',
        'title': 'JS 单本',
        'chapters': <String, Object>{},
      };
      // 预置一条已下载单本记录（同一 root 的 download.db）。
      await seedDownload(
        tester,
        const JsComicDetail(id: 'single-1', title: 'JS 单本'),
        chapters: [0],
      );

      final fav = _fav('js:custom_js_jstest:single-1', name: 'JS已下收藏');
      await tester.runAsync(() => manager.addComic('t', fav));
      final selected = <FavoriteItem>[];
      await pumpPage(tester, selected);
      await until(tester, () => find.text('JS已下收藏').evaluate().isNotEmpty,
          '本地收藏条目应渲染');

      await tester.longPress(find.text('JS已下收藏'));
      await tester.pump();
      await until(
          tester,
          () => hasTask(tester, OperationQueueStatus.completed),
          '已下载 JS 收藏的准备本身仍应成功（已下载判定在点下载时）');

      await tapDownloadSelected(tester);
      await until(
          tester,
          () => queueTasks(tester).any((task) =>
              (task.detail ?? '').contains('已下载或已在下载队列中')) ||
              find
                  .textContaining('已下载或已在下载队列中')
                  .evaluate()
                  .isNotEmpty,
          '单本已下载应提示已存在并跳过');
      expect(find.byType(ChapterDownloadSelection), findsNothing);
      expect(OnlineDownloadManager.instance.tasks, isEmpty,
          reason: '页面走 instance：点下载未新增任何任务');
      expect(downloadManager.tasks, hasLength(1),
          reason: '预置的已下载记录仍在，未被替换或删除');
      expect(
          queueTasks(tester)
              .any((task) => task.status == OperationQueueStatus.failed),
          isFalse,
          reason: '已存在跳过不应产生失败项');

      await drainPage(tester);
    });

    testWidgets('多章部分已下载：已下载章不可选，只入队未下载章', (tester) async {
      // 预置多章的第 0 章已下载。
      await seedDownload(
        tester,
        const JsComicDetail(
          id: 'work-7',
          title: 'JS Book',
          chapters: {'c1': '第1话', 'c2': '第2话'},
        ),
        chapters: [0],
      );

      final fav = _fav('js:custom_js_jstest:work-7', name: 'JS部分已下收藏');
      await tester.runAsync(() => manager.addComic('t', fav));
      final selected = <FavoriteItem>[];
      await pumpPage(tester, selected);
      await until(
          tester,
          () => find.text('JS部分已下收藏').evaluate().isNotEmpty,
          '本地收藏条目应渲染');

      await tester.longPress(find.text('JS部分已下收藏'));
      await tester.pump();
      await until(
          tester,
          () => hasTask(tester, OperationQueueStatus.completed),
          '部分已下载 JS 收藏准备应成功');

      await tapDownloadSelected(tester);
      await waitPicker(tester);

      // 已下载章不可选；点击也不改变选中状态。
      final chapterZeroBefore = tester
          .widget<Semantics>(find.byKey(const ValueKey('chapter-download-0')));
      expect(chapterZeroBefore.properties.selected, isNot(true));
      await tester.tap(find.byKey(const ValueKey('chapter-download-0')));
      await tester.pump();
      expect(
          tester
              .widget<Semantics>(
                  find.byKey(const ValueKey('chapter-download-0')))
              .properties
              .selected,
          isNot(true),
          reason: '已下载章不可选');
      expect(find.text('暂存所选（0）'), findsOneWidget);
      expect(find.text('已下载'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('chapter-download-1')));
      await tester.pump();
      expect(find.text('暂存所选（1）'), findsOneWidget);
      await tester.tap(find.text('暂存所选（1）'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await until(
          tester,
          () => OnlineDownloadManager.instance.tasks.any((task) =>
              task.isJsSource && task.requestedChapters.contains(1)),
          '确认选章后应入队未下载的第 2 章');
      await flush(tester, 30);

      final task = OnlineDownloadManager.instance.tasks.single;
      expect(task.taskId, OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-7'));
      expect(task.requestedChapters, [1], reason: '只入队未下载的第 2 章');
      expect(task.totalEps, 2);

      await drainPage(tester);
    });
  });

  group('页面级：取消选章器', () {
    testWidgets('取消选章器：保留作品选择与计划，不产生任务；再次下载仍可重新选章',
        (tester) async {
      final fav = _fav('js:custom_js_jstest:work-7', name: 'JS取消收藏');
      await tester.runAsync(() => manager.addComic('t', fav));
      final selected = <FavoriteItem>[];
      await pumpPage(tester, selected);
      await until(tester, () => find.text('JS取消收藏').evaluate().isNotEmpty,
          '本地收藏条目应渲染');

      await tester.longPress(find.text('JS取消收藏'));
      await tester.pump();
      await until(
          tester,
          () => hasTask(tester, OperationQueueStatus.completed),
          '准备应成功');

      await tapDownloadSelected(tester);
      await waitPicker(tester);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(ChapterDownloadSelection), findsNothing);
      expect(OnlineDownloadManager.instance.tasks, isEmpty,
          reason: '取消选章器不得入队');
      // 选择态仍在：多选工具栏的「更多」按钮还在。
      expect(find.byIcon(Icons.more_horiz), findsOneWidget);

      // 再次点下载：同一作品被保留，仍可重新打开选章器。
      await tapDownloadSelected(tester);
      await waitPicker(tester);
      expect(find.byType(ChapterDownloadSelection), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(OnlineDownloadManager.instance.tasks, isEmpty);

      await drainPage(tester);
    });
  });

  group('resolveJsFavoriteBatchTarget 纯测（真实索引装载）', () {
    test('包装 target 与裸 target + type 反查都能识别为 JS 批量目标', () async {
      final wrapped = resolveJsFavoriteBatchTarget(
          _fav('js:custom_js_jstest:work-7'));
      expect(wrapped, isNotNull);
      expect(wrapped!.sourceKey, _sourceKey);
      expect(wrapped.comicId, 'work-7');

      final bare = resolveJsFavoriteBatchTarget(_fav('work-7'));
      expect(bare, isNotNull);
      expect(bare!.sourceKey, _sourceKey);
      expect(bare.comicId, 'work-7');

      // 内置源与非 JS 收藏不走 JS 分流。
      expect(
          resolveJsFavoriteBatchTarget(FavoriteItem(
            target: 'work-7',
            name: 'JM',
            coverPath: '',
            author: '',
            type: FavoriteType.jm,
            tags: const <String>[],
          )),
          isNull);
    });
  });
}
