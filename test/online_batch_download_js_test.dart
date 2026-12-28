// 在线 JS 源批量下载「准备下载计划」的定向测试（116 号计划 P0 步骤 5-A）。
//
// 走真实 `prepareOnlineBatchDownloadPlan` → JS 分支 → `_chapterPlan` → 真实入队；
// JS 引擎用假宿主（`flutter_qjs` 原生库在 flutter test 不可用），下载管理器用
// `OnlineDownloadManager.forTesting`（离线章节图 + 文件写入器），不放真实网络。
//
// 覆盖：章节名公开口径、多章/单章/单本、缺 loadInfo / 缺 loadEp、未安装、
// 停用 / 引擎已释放 / 准备期间来源变化、single-flight（并发同 key 只 acquire
// 一次、失败可重试、不同 key 并行）、已下载单本跳过、多章部分已下载选章。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/dispatch.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/batch_download_session.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/foundation/online_detail_tags.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/online_comic/chapter_download_selection.dart';
import 'package:picakeep/pages/online_common/batch_download_entry_resolver.dart';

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
const String _key = 'custom_js_jstest:work-7';

/// 可控的假 JS 宿主：`hasPath` / `callPath` 由用例决定。
class _FakeJsHost extends JsEngineHost {
  _FakeJsHost(this.jsKey) : super(sourceKey: jsKey);

  final String jsKey;
  bool hasLoadInfo = true;
  bool hasLoadEp = true;

  /// true = 模拟引擎已释放（`hasPath` 抛错，对齐真实 `JsEngineHost` 未初始化时）。
  bool throwOnHasPath = false;

  /// comicId → `comic.loadInfo` 返回的原始 Map；缺省返回单本。
  final Map<String, Map<String, dynamic>> details = {};

  final calls = <(String, List<Object?>)>[];

  int get loadInfoCallCount =>
      calls.where((entry) => entry.$1 == 'comic.loadInfo').length;

  @override
  bool hasPath(String globalName, String path) {
    if (throwOnHasPath) throw StateError('JS engine not ready');
    if (path == 'comic.loadInfo') return hasLoadInfo;
    if (path == 'comic.loadEp') return hasLoadEp;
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
      final detail = details[id];
      if (detail != null) return detail;
      return <String, Object?>{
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

CustomComic _comic(
  String id, {
  String title = 'JS Book',
  String sourceKey = _sourceKey,
}) =>
    CustomComic(title, '作者', '', id, const <String>[], '', sourceKey);

JsSourceRuntime _runtime(_FakeJsHost host, Directory workspace) =>
    JsSourceRuntime(
      record: JsSourceRecord(
        key: host.jsKey,
        name: _sourceName,
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      ),
      host: host,
      store: JsSourceStore(Directory(p.join(workspace.path, 'store-${host.jsKey}'))),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late Directory root;
  late ComicSource source;
  late _FakeJsHost host;
  late JsSourceRuntime runtime;
  late OnlineDownloadManager manager;
  final managers = <OnlineDownloadManager>[];
  final originalPaths = PathProviderPlatform.instance;
  final savedRecording = LogManager.recordingEnabled;
  late List<ComicSource> savedSources;
  late List<String> baseSettings;

  // 120 §13：JS 准备成功会把详情写入统一详情缓存（进程内全局）→ 每个用例前清空，
  // 避免跨用例命中缓存导致 `comic.loadInfo` 计数 / 结果断言串扰。
  setUp(clearOnlineDetailInfoCache);

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('js_batch_online_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
    baseSettings = List<String>.of(appdata.settings);
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    appdata.settings
      ..clear()
      ..addAll(baseSettings);
    LogManager.recordingEnabled = savedRecording;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用；不影响结论。
    }
  });

  Future<Res<List<String>>> loader(
      String sourceKey, String comicId, int index, String chapterId) async {
    return Res(List<String>.generate(
        2, (page) => 'https://offline.invalid/$sourceKey/$chapterId/${page + 1}.jpg'));
  }

  Future<void> writer(String sourceKey, String url, File target,
      Map<String, String> headers) async {
    await target.writeAsBytes(utf8.encode(url), flush: true);
  }

  OnlineDownloadManager makeManager() {
    final value = OnlineDownloadManager.forTesting(
      downloadRoot: root.path,
      chapterLoader: loader,
      chapterFileWriter: writer,
    );
    managers.add(value);
    value.pauseAll();
    return value;
  }

  setUp(() async {
    savedSources = List<ComicSource>.of(ComicSource.sources);
    // 设置（尤其 enabled map）在用例间不共享：停用用例写进去的 key 不能泄漏。
    appdata.settings
      ..clear()
      ..addAll(baseSettings);
    root = await Directory(
            p.join(workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    appdata.settings[22] = root.path;
    source = ComicSource.named(
        key: _sourceKey, name: _sourceName, requiresLogin: false);
    ComicSource.sources.add(source);
    JsSources.index[_jsKey] = JsSourceRecord(
      key: _jsKey,
      name: _sourceName,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );
    host = _FakeJsHost(_jsKey)..details['work-7'] = _multiDetail();
    runtime = _runtime(host, workspace);
    JsSources.runtimes[_jsKey] = runtime;
    manager = makeManager();
  });

  tearDown(() async {
    for (final value in managers) {
      value.pauseAll();
      value.removeAll(value.tasks.map((task) => task.id).toList());
      // 不在这里 await persistQueue()：`_queueSaveTail` 的续体挂在 testWidgets 的
      // fake-async zone 上，zone 结束后 `.then` 不会再执行（会挂死 tearDown）。
      // 队列落盘已在测试体内由 awaitFuture 驱动完成。
      value.version.dispose();
    }
    managers.clear();
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    JsSources.index.remove(_jsKey);
    JsSources.runtimes.remove(_jsKey);
    disposeBudget(_jsKey);
    JsSources.resetStoreForTesting();
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // Windows 偶发临时目录占用。
    }
  });

  Future<BatchDownloadPlan?> prepare({
    String comicId = 'work-7',
    String title = 'JS Book',
    String key = _key,
    bool Function()? isCurrent,
    Future<JsRuntimeOutcome> Function(String jsKey)? acquirer,
  }) =>
      prepareOnlineBatchDownloadPlan(
        source: source,
        comic: _comic(comicId, title: title),
        key: key,
        isCurrent: isCurrent ?? () => true,
        downloadManager: manager,
        jsRuntimeAcquirer: acquirer,
      );

  Future<void> waitUntil(bool Function() done, {int seconds = 10}) async {
    if (done()) return;
    final complete = Completer<void>();
    void changed() {
      if (done() && !complete.isCompleted) complete.complete();
    }

    for (final value in managers) {
      value.version.addListener(changed);
    }
    try {
      await complete.future.timeout(Duration(seconds: seconds));
    } finally {
      for (final value in managers) {
        value.version.removeListener(changed);
      }
    }
  }

  Future<BuildContext> pumpHost(WidgetTester tester) async {
    // 选章器以 85% 屏高展示；默认 800x600 视口下第 2 章会在屏外。
    tester.view.physicalSize = const Size(900, 1500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () {},
            child: const Text('host'),
          ),
        ),
      ),
    ));
    await tester.pump();
    return tester.element(find.text('host'));
  }

  /// 在 testWidgets 的 fake-async 区里驱动真实异步（文件 IO/队列落盘）到完成。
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
    for (var i = 0; i < 500 && !done; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done, isTrue, reason: reason);
    if (failure != null) {
      Error.throwWithStackTrace(failure!, failureStack ?? StackTrace.current);
    }
    return value;
  }

  Future<void> drainUi(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  }

  group('章节名公开口径', () {
    test('jsDownloadChapterNames：单本=全部、多章剥隐藏链接/空标题退序号、单章一名', () {
      expect(OnlineDownloadManager.jsDownloadChapterNames(
          const JsComicDetail(id: 'x', title: 't')), ['全部']);
      final multi = OnlineDownloadManager.jsDownloadChapterNames(
          const JsComicDetail(id: 'x', title: 't', chapters: {
        'c1': '[第1话](https://example.invalid/c1?onClick)',
        'c2': '',
        'c3': '第3话',
      }));
      expect(multi, ['第1话', '第 2 话', '第3话']);
      expect(
          OnlineDownloadManager.jsDownloadChapterNames(
              const JsComicDetail(id: 'x', title: 't', chapters: {'only': '单章'})),
          ['单章']);
      expect(() => multi.add('x'), throwsUnsupportedError,
          reason: '公开列表不可被调用方改写');
    });
  });

  group('多章 / 单章 / 单本', () {
    testWidgets('多章：准备成功不提前弹选章器；点下载后弹选章器、选第 2 章入队',
        (tester) async {
      final plan = await prepare();
      expect(plan, isNotNull);
      expect(plan!.key, _key);
      expect(plan.title, 'JS Book');
      expect(find.byType(ChapterDownloadSelection), findsNothing,
          reason: '准备阶段不得提前弹选章器');

      final context = await pumpHost(tester);
      final entryFuture = plan.selectForEnqueue(context, () => true);
      for (var i = 0;
          i < 200 && find.byType(ChapterDownloadSelection).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.byType(ChapterDownloadSelection), findsOneWidget,
          reason: '点下载后应弹出选章器');
      // 先等 sheet 滑入动画结束，否则章节格子还在屏外、tap 不会命中。
      await tester.pumpAndSettle();
      // 章节名与落库同口径：隐藏链接剥掉后只剩显示文本。
      expect(find.text('第1话'), findsWidgets);
      expect(find.text('第2话'), findsWidgets);
      expect(find.textContaining('example.invalid'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('chapter-download-1')));
      await tester.pump();
      // deferred 模式只暂存选择，确认按钮文案是「暂存所选（N）」。
      await tester.tap(find.text('暂存所选（1）'));
      await tester.pumpAndSettle();

      final entry = await awaitFuture(tester, entryFuture);
      expect(entry, isNotNull);
      expect(entry!.key, _key);

      final result = await awaitFuture(tester, entry.enqueue());
      expect(result.error, isFalse, reason: '${result.errorMessage}');
      final task = manager.tasks.single;
      expect(task.taskId, OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-7'));
      expect(task.isJsSource, isTrue);
      expect(task.sourceKey, _sourceKey);
      expect(task.requestedChapters, [1], reason: '只入队选中的第 2 章');
      expect(task.totalEps, 2);

      await drainUi(tester);
    });

    testWidgets('单本（无章节）：不弹选章器，直接入队 1 章', (tester) async {
      host.details['work-7'] = <String, dynamic>{
        'id': 'work-7',
        'title': 'JS 单本',
        'chapters': <String, Object>{},
      };
      final plan = await prepare(title: 'JS 单本');
      expect(plan, isNotNull);
      expect(plan!.title, 'JS 单本');

      final context = await pumpHost(tester);
      final entry = await awaitFuture(
          tester, plan.selectForEnqueue(context, () => true));
      expect(entry, isNotNull);
      expect(find.byType(ChapterDownloadSelection), findsNothing,
          reason: '单本只有一章，不应弹选章器');

      final result = await awaitFuture(tester, entry!.enqueue());
      expect(result.error, isFalse, reason: '${result.errorMessage}');
      final task = manager.tasks.single;
      expect(task.taskId, OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-7'));
      expect(task.requestedChapters, [0]);
      expect(task.totalEps, 1);
      expect(task.isJsSource, isTrue);

      await drainUi(tester);
    });

    testWidgets('单章：不弹选章器，直接入队第 0 章', (tester) async {
      host.details['work-7'] = <String, dynamic>{
        'id': 'work-7',
        'title': 'JS 单章',
        'chapters': <String, Object>{'only': '第1话'},
      };
      final plan = await prepare(title: 'JS 单章');
      expect(plan, isNotNull);

      final context = await pumpHost(tester);
      final entry = await awaitFuture(
          tester, plan!.selectForEnqueue(context, () => true));
      expect(entry, isNotNull);
      expect(find.byType(ChapterDownloadSelection), findsNothing);

      final result = await awaitFuture(tester, entry!.enqueue());
      expect(result.error, isFalse, reason: '${result.errorMessage}');
      final task = manager.tasks.single;
      expect(task.requestedChapters, [0]);
      expect(task.totalEps, 1);

      await drainUi(tester);
    });

    test('detail.id 为空：准备阶段抛可读错误、不入队', () async {
      host.details['work-7'] = <String, dynamic>{
        'id': '   ',
        'title': '脏数据',
        'chapters': <String, Object>{},
      };
      Object? error;
      try {
        await prepare();
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      expect(error.toString(), contains('作品标识为空'));
      expect(manager.tasks, isEmpty);
    });
  });

  group('能力与来源状态：专用文案、不先发 loadInfo', () {
    test('缺 comic.loadInfo：准备阶段抛可读错误、不调 loadInfo、不入队', () async {
      host.hasLoadInfo = false;
      Object? error;
      try {
        await prepare();
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      final message = error.toString();
      expect(message, contains('comic.loadInfo'));
      expect(message, contains('作品详情'));
      expect(host.calls, isEmpty, reason: 'detail 只做 hasPath 判定，不应有 callPath 调用');
      expect(manager.tasks, isEmpty);
    });

    test('缺 comic.loadEp：准备阶段抛可读错误、不调 loadInfo、不入队', () async {
      host.hasLoadEp = false;
      Object? error;
      try {
        await prepare();
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      expect(error.toString(), contains('comic.loadEp'));
      expect(error.toString(), contains('该源没有章节图片接口（comic.loadEp），无法下载'));
      expect(host.calls, isEmpty,
          reason: 'helper 必须在 detail 之前生效：不能先发 loadInfo 请求');
      expect(host.loadInfoCallCount, 0);
      expect(manager.tasks, isEmpty);
    });

    test('未安装 / 运行时不可用：文案来自 jsRuntimeFailureMessage，不是旧的不支持提示',
        () async {
      // 模拟生产已装载索引（空索引）而该源未安装：`unusableReason` 给「未安装」。
      await JsSources.load(dataPath: workspace, initJs: '// 测试用 init.js');
      final missing = ComicSource.named(
          key: 'custom_js_missing', name: '未安装源', requiresLogin: false);
      ComicSource.sources.add(missing);
      Object? error;
      try {
        await prepareOnlineBatchDownloadPlan(
          source: missing,
          comic: _comic('work-7', sourceKey: 'custom_js_missing'),
          key: 'custom_js_missing:work-7',
          isCurrent: () => true,
          downloadManager: manager,
        );
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      final message = error.toString();
      expect(message, contains('未安装'));
      expect(message, isNot(contains('该来源暂不支持批量下载')));
      expect(host.calls, isEmpty);
      expect(manager.tasks, isEmpty);
    });

    test('源停用：抛停用专用文案（不是通用 StateError）、不调 loadInfo、不入队', () async {
      final settings = ComicSourceSettings.fromSettings(appdata.settings)
        ..enabled[_sourceKey] = false;
      settings.writeTo(appdata.settings);
      expect(source.isEnabled, isFalse);

      Object? error;
      try {
        await prepare();
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      final message = error.toString();
      expect(message, contains('JS 源已停用，请先在来源设置里启用'));
      expect(message, isNot(contains('账号或来源已改变')));
      expect(error, isNot(isA<StateError>()));
      expect(host.calls, isEmpty, reason: '停用判定在 detail 之前，不应发 loadInfo');
      expect(manager.tasks, isEmpty);
    });

    test('引擎已释放：抛专用文案、不调 loadInfo、不入队', () async {
      host.throwOnHasPath = true;
      Object? error;
      try {
        await prepare();
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      final message = error.toString();
      expect(message, contains('JS 源引擎已释放，请重开详情页后重试'));
      expect(host.calls, isEmpty,
          reason: 'helper 的 try/catch 必须捕获 hasPath 的抛错，且不得先走 detail');
      expect(host.loadInfoCallCount, 0);
      expect(manager.tasks, isEmpty);
    });

    testWidgets('准备期间来源代际/token 变化：点下载时跳过，不入队', (tester) async {
      final plan = await prepare();
      expect(plan, isNotNull);
      source.data['token'] = 'new-account';
      ComicSource.notifyAvailabilityChanged(_sourceKey);

      final context = await pumpHost(tester);
      final entry = await awaitFuture(
          tester, plan!.selectForEnqueue(context, () => true));
      expect(entry, isNull);
      expect(manager.tasks, isEmpty);
      await drainUi(tester);
    });

    test('isCurrent=false：准备直接返回 null，不调 detail、不抛错', () async {
      final plan = await prepare(isCurrent: () => false);
      expect(plan, isNull);
      expect(host.calls, isEmpty);
      expect(manager.tasks, isEmpty);
    });
  });

  group('single-flight（jsRuntimeAcquirer seam）', () {
    testWidgets('并发同 jsKey：只调用一次 acquire；两本各自准备成功且各自入队',
        (tester) async {
      host.details['work-a'] = <String, dynamic>{
        'id': 'work-a',
        'title': 'JS A',
        'chapters': <String, Object>{},
      };
      host.details['work-b'] = <String, dynamic>{
        'id': 'work-b',
        'title': 'JS B',
        'chapters': <String, Object>{},
      };
      var acquireCalls = 0;
      final gate = Completer<JsRuntimeOutcome>();
      Future<JsRuntimeOutcome> fakeAcquire(String jsKey) {
        acquireCalls++;
        return gate.future;
      }

      final first = prepareOnlineBatchDownloadPlan(
        source: source,
        comic: _comic('work-a', title: 'JS A'),
        key: 'custom_js_jstest:work-a',
        isCurrent: () => true,
        downloadManager: manager,
        jsRuntimeAcquirer: fakeAcquire,
      );
      final second = prepareOnlineBatchDownloadPlan(
        source: source,
        comic: _comic('work-b', title: 'JS B'),
        key: 'custom_js_jstest:work-b',
        isCurrent: () => true,
        downloadManager: manager,
        jsRuntimeAcquirer: fakeAcquire,
      );
      await tester.pump();
      expect(acquireCalls, 1,
          reason: '并发同 key 必须合并为一次 acquire（无 single-flight 时这里是 2）');

      gate.complete(JsRuntimeReady(runtime));
      final plans = await Future.wait([first, second]);
      expect(plans[0], isNotNull);
      expect(plans[1], isNotNull);
      expect(plans[0]!.title, 'JS A');
      expect(plans[1]!.title, 'JS B');
      expect(host.loadInfoCallCount, 2,
          reason: 'detail 不合并：每本各自读一次作品详情');
      expect(host.calls.where((c) => c.$1 == 'comic.loadInfo').map((c) => c.$2.single),
          ['work-a', 'work-b']);

      final context = await pumpHost(tester);
      for (var i = 0; i < 2; i++) {
        final entry = await awaitFuture(
            tester, plans[i]!.selectForEnqueue(context, () => true));
        expect(entry, isNotNull);
        final result = await awaitFuture(tester, entry!.enqueue());
        expect(result.error, isFalse, reason: '${result.errorMessage}');
      }
      expect(manager.tasks, hasLength(2));
      expect(manager.tasks.map((task) => task.taskId).toSet(), {
        OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-a'),
        OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-b'),
      });

      await drainUi(tester);
    });

    test('single-flight 失败不缓存：首次失败后再选可重试成功', () async {
      var acquireCalls = 0;
      Future<JsRuntimeOutcome> fakeAcquire(String jsKey) async {
        acquireCalls++;
        if (acquireCalls == 1) {
          return const JsRuntimeUnavailable('该 JS 源未安装（测试用）');
        }
        return JsRuntimeReady(runtime);
      }

      Object? error;
      try {
        await prepare(acquirer: fakeAcquire);
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      expect(error.toString(), contains('未安装'));
      expect(acquireCalls, 1);

      final plan = await prepare(acquirer: fakeAcquire);
      expect(plan, isNotNull, reason: '失败不得缓存：第二次重选应重新 acquire 并成功');
      expect(acquireCalls, 2);
      expect(plan!.title, 'JS Book');
    });

    testWidgets('不同 jsKey 并行：互不阻塞、各自 acquire 一次', (tester) async {
      const jsKeyB = 'jstb';
      const sourceKeyB = 'custom_js_jstb';
      final sourceB = ComicSource.named(
          key: sourceKeyB, name: 'JS测试源B', requiresLogin: false);
      ComicSource.sources.add(sourceB);
      final hostB = _FakeJsHost(jsKeyB)
        ..details['work-b'] = <String, dynamic>{
          'id': 'work-b',
          'title': 'JS B',
          'chapters': <String, Object>{},
        };
      final runtimeB = _runtime(hostB, workspace);
      JsSources.index[jsKeyB] = JsSourceRecord(
        key: jsKeyB,
        name: 'JS测试源B',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      );
      JsSources.runtimes[jsKeyB] = runtimeB;
      addTearDown(() {
        JsSources.index.remove(jsKeyB);
        JsSources.runtimes.remove(jsKeyB);
        disposeBudget(jsKeyB);
      });

      final gates = <String, Completer<JsRuntimeOutcome>>{};
      final acquiredKeys = <String>[];
      Future<JsRuntimeOutcome> fakeAcquire(String jsKey) {
        acquiredKeys.add(jsKey);
        return (gates[jsKey] ??= Completer<JsRuntimeOutcome>()).future;
      }

      final planA = prepareOnlineBatchDownloadPlan(
        source: source,
        comic: _comic('work-a'),
        key: 'custom_js_jstest:work-a',
        isCurrent: () => true,
        downloadManager: manager,
        jsRuntimeAcquirer: fakeAcquire,
      );
      final planB = prepareOnlineBatchDownloadPlan(
        source: sourceB,
        comic: _comic('work-b', title: 'JS B', sourceKey: sourceKeyB),
        key: 'custom_js_jstb:work-b',
        isCurrent: () => true,
        downloadManager: manager,
        jsRuntimeAcquirer: fakeAcquire,
      );
      await tester.pump();
      expect(acquiredKeys, ['jstest', 'jstb'],
          reason: '不同 key 应各自发起 acquire，不共用同一个 in-flight');

      // 只完成 B：B 必须先完成，证明没有串行等待 A。
      gates['jstb']!.complete(JsRuntimeReady(runtimeB));
      final b = await planB.timeout(const Duration(seconds: 2));
      expect(b, isNotNull);
      expect(b!.title, 'JS B');
      expect(gates['jstest']!.isCompleted, isFalse);

      gates['jstest']!.complete(JsRuntimeReady(runtime));
      final a = await planA.timeout(const Duration(seconds: 2));
      expect(a, isNotNull);
      expect(a!.title, 'JS Book');
    });
  });

  group('已下载 / 已排队状态', () {
    testWidgets('已下载单本：点下载提示已存在并跳过，不新增任务、不产生失败',
        (tester) async {
      host.details['work-7'] = <String, dynamic>{
        'id': 'work-7',
        'title': 'JS 单本',
        'chapters': <String, Object>{},
      };
      // 先真实入队并下载完成，落一条已下载记录（download.db）。
      final seed = await tester.runAsync(() async {
        final res = await manager.enqueueJsSourceForTesting(
          const JsComicDetail(id: 'work-7', title: 'JS 单本'),
          sourceKey: _sourceKey,
          sourceName: _sourceName,
          chapterIndexes: [0],
        );
        final task = manager.tasks.single;
        manager.retry(task.id);
        await waitUntil(() => task.completed || task.error != null);
        return (res, task);
      });
      expect(seed!.$1.error, isFalse);
      expect(seed.$2.error, isNull, reason: '${seed.$2.error}');
      expect(seed.$2.completed, isTrue);
      final seededTaskId = seed.$2.id;

      final plan = await prepare(title: 'JS 单本');
      expect(plan, isNotNull);
      final context = await pumpHost(tester);
      final entry = await awaitFuture(
          tester, plan!.selectForEnqueue(context, () => true));
      expect(entry, isNull, reason: '唯一一章已下载 → 可下载章节为空，应提示已存在并跳过');
      expect(manager.tasks, hasLength(1));
      expect(manager.tasks.single.id, seededTaskId);
      expect(tester.takeException(), isNull);

      await drainUi(tester);
    });

    testWidgets('多章部分已下载：已下载章不可选，只入队未下载章', (tester) async {
      // 先真实落库第 0 章（只请求 [0]），再新建管理器模拟重启后状态。
      final seed = await tester.runAsync(() async {
        final res = await manager.enqueueJsSourceForTesting(
          const JsComicDetail(
            id: 'work-7',
            title: 'JS Book',
            chapters: {'c1': '第1话', 'c2': '第2话'},
          ),
          sourceKey: _sourceKey,
          sourceName: _sourceName,
          chapterIndexes: [0],
        );
        final task = manager.tasks.single;
        manager.retry(task.id);
        await waitUntil(() => task.completed || task.error != null);
        return (res, task);
      });
      expect(seed!.$1.error, isFalse);
      expect(seed.$2.error, isNull, reason: '${seed.$2.error}');
      expect(seed.$2.completed, isTrue);

      // 清空旧管理器的队列并确保落盘，再新建一个指向同一 root 的测试管理器
      // （重启语义：新管理器只从 download.db 读到已下载的第 0 章，队列为空）。
      manager.pauseAll();
      manager.removeAll(manager.tasks.map((task) => task.id).toList());
      await awaitFuture(tester, manager.persistQueue(),
          reason: '清空旧队列应落盘完成');

      manager = OnlineDownloadManager.forTesting(
        downloadRoot: root.path,
        chapterLoader: loader,
        chapterFileWriter: writer,
      );
      managers.add(manager);
      await tester.runAsync(() => manager.loadQueue(strict: true));
      manager.pauseAll();

      final statuses = await tester.runAsync(() => manager.chapterStatuses(
            sourceKey: _sourceKey,
            candidateIds: [
              OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-7')
            ],
            chapterCount: 2,
          ));
      expect(statuses, {0: ChapterDownloadStatus.downloaded});

      final plan = await prepare();
      expect(plan, isNotNull);
      final context = await pumpHost(tester);
      final entryFuture = plan!.selectForEnqueue(context, () => true);
      for (var i = 0;
          i < 200 && find.byType(ChapterDownloadSelection).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.byType(ChapterDownloadSelection), findsOneWidget);
      // 等 sheet 滑入动画结束，章节格子才落到屏内可点。
      await tester.pumpAndSettle();

      final chapterOne =
          tester.widget<Semantics>(find.byKey(const ValueKey('chapter-download-1')));
      expect(chapterOne.properties.selected, isNot(true));
      await tester.tap(find.byKey(const ValueKey('chapter-download-0')));
      await tester.pump();
      expect(
          tester
              .widget<Semantics>(find.byKey(const ValueKey('chapter-download-0')))
              .properties
              .selected,
          isNot(true),
          reason: '已下载章不可选');
      await tester.tap(find.byKey(const ValueKey('chapter-download-1')));
      await tester.pump();
      expect(find.text('暂存所选（1）'), findsOneWidget);
      await tester.tap(find.text('暂存所选（1）'));
      await tester.pumpAndSettle();

      final entry = await awaitFuture(tester, entryFuture);
      expect(entry, isNotNull);
      final result = await awaitFuture(tester, entry!.enqueue());
      expect(result.error, isFalse, reason: '${result.errorMessage}');
      final receipt = result.subData;
      if (receipt is DownloadEnqueueReceipt) {
        expect(receipt.status, anyOf(DownloadEnqueueStatus.added,
            DownloadEnqueueStatus.supplemented));
      }
      final task = manager.tasks.single;
      expect(task.requestedChapters, [1], reason: '只入队未下载的第 2 章');
      expect(task.totalEps, 2);

      await drainUi(tester);
    });
  });

  group('下载准备写统一详情缓存（120 §13 T5）', () {
    test('JS 准备成功写缓存：随后收藏 tags / 统一入口命中，0 额外 comic.loadInfo', () async {
      host.details['work-7'] = <String, dynamic>{
        ..._multiDetail(),
        'tags': <String, Object?>{
          '標籤': ['漢化', '無修正'],
        },
        'uploader': '上傳者甲',
        'subTitle': '副標題',
        'cover': 'https://example.invalid/cover.jpg',
      };
      expect(onlineDetailInfoCacheSize, 0);

      final plan = await prepare();
      expect(plan, isNotNull);
      expect(onlineDetailInfoCacheSize, 1);
      final loadInfoCallsAfterPrepare = host.loadInfoCallCount;
      expect(loadInfoCallsAfterPrepare, 1, reason: '准备阶段只取一次详情');

      // 随后「收藏到本地」后台补全（无 fetcher）经统一入口命中缓存 → 0 请求。
      final tags = await fetchOnlineDetailTags(
        sourceKey: _sourceKey,
        target: 'js:$_sourceKey:work-7',
      );
      expect(tags, ['漢化', '無修正']);
      expect(host.loadInfoCallCount, loadInfoCallsAfterPrepare,
          reason: '命中缓存不应再调 comic.loadInfo');

      final info = await fetchOnlineDetailInfo(
        sourceKey: _sourceKey,
        target: 'work-7',
      );
      expect(info, isNotNull);
      expect(info!.sourceKey, _sourceKey);
      expect(info.target, 'js:$_sourceKey:work-7');
      expect(info.title, 'JS Book');
      expect(info.tags, ['漢化', '無修正']);
      expect(info.author, '上傳者甲');
      expect(info.uploader, '上傳者甲');
      expect(info.subTitle, '副標題');
      expect(info.coverPath, 'https://example.invalid/cover.jpg');
      expect(host.loadInfoCallCount, loadInfoCallsAfterPrepare,
          reason: '包装 target 与裸 id 归一为同一缓存 key');
    });

    test('JS 准备失败（detail null）→ 不写缓存', () async {
      host.hasLoadInfo = false;
      Object? error;
      try {
        await prepare();
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      expect(onlineDetailInfoCacheSize, 0);
      expect(host.loadInfoCallCount, 0);
    });

    test('JS 准备失败（空 id 抛错）→ 不写缓存', () async {
      host.details['work-7'] = <String, dynamic>{
        'id': '   ',
        'title': '脏数据',
        'chapters': <String, Object>{},
      };
      Object? error;
      try {
        await prepare();
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull);
      expect(error.toString(), contains('作品标识为空'));
      expect(onlineDetailInfoCacheSize, 0);
    });

    test('S2：详情返回 id ≠ 点击 comic.id → 缓存 key 仍取点击 target（后续收藏命中 0 次 loadInfo）',
        () async {
      host.details['work-7'] = <String, dynamic>{
        ..._multiDetail(id: 'detail-other'),
        'tags': <String, Object?>{
          '標籤': ['漢化', '同人'],
        },
        'uploader': '上傳者乙',
      };
      // 点击/收藏的 target 是 comic.id（'work-7'）；详情返回的 id 故意不同。
      final plan = await prepare();
      expect(plan, isNotNull);
      expect(onlineDetailInfoCacheSize, 1);
      final callsAfterPrepare = host.loadInfoCallCount;
      expect(callsAfterPrepare, 1, reason: '准备阶段取 1 次详情');

      final info = await fetchOnlineDetailInfo(
        sourceKey: _sourceKey,
        target: 'work-7',
      );
      expect(info, isNotNull, reason: '缓存 key 取点击 comic.id，不是详情返回 id');
      expect(info!.target, 'js:$_sourceKey:work-7');
      expect(info.title, 'JS Book');
      expect(info.author, '上傳者乙');
      expect(info.tags, ['漢化', '同人']);
      expect(host.loadInfoCallCount, callsAfterPrepare,
          reason: '收藏 / 更新信息经统一入口命中缓存 → 0 次额外 comic.loadInfo');

      final tags = await fetchOnlineDetailTags(
          sourceKey: _sourceKey, target: 'js:$_sourceKey:work-7');
      expect(tags, ['漢化', '同人']);
      expect(host.loadInfoCallCount, callsAfterPrepare);

      expect(
        peekOnlineDetailInfo(sourceKey: _sourceKey, target: 'detail-other'),
        isNull,
        reason: '详情返回的 id 不占用缓存 key',
      );
      expect(
        onlineDetailCacheKey(_sourceKey, 'work-7'),
        onlineDetailCacheKey(_sourceKey, 'js:$_sourceKey:work-7'),
      );
    });
  });
}
