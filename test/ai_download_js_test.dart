/// 127 号计划 §127.2 E/F（阶段 C）：`download_comic`、`AiDownloadQueue`、
/// `display_result_list` 与展示层接入 JS 自定源的定向测试。
///
/// - 详情取数全部由 `detailFetcher` 注入；JS 运行时用假 `JsEngineHost` 注入
///   `JsSources.runtimes`（不建真引擎、不联网）；
/// - 入队走真实 `OnlineDownloadManager.instance`（全程暂停态，不启动下载）；
/// - 每个用例重置设置 / 源注册表 / 队列 / 运行时，互不串扰。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/ai_sources.dart';
import 'package:picakeep/foundation/ai/tools/display_result_list_tool.dart';
import 'package:picakeep/foundation/ai/tools/download_comic_tool.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/js_comic_identity.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_detail_info.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
const String _sourceName = '绅士漫画';
const String _workId = 'work-7';

/// 可控的假 JS 宿主：`comic.loadInfo` / `comic.loadEp` 能力探测为真（覆盖默认分派
/// 取详情与入队前置）；其余一律 false。`throwOnHasPath=true` 模拟「引擎已释放」
/// （与真实 `JsEngineHost` 未初始化时同形）。
class _FakeJsHost extends JsEngineHost {
  _FakeJsHost(this.jsKey) : super(sourceKey: jsKey);

  final String jsKey;
  bool hasLoadEp = true;
  bool throwOnHasPath = false;

  @override
  bool hasPath(String globalName, String path) {
    if (throwOnHasPath) throw StateError('JS engine not ready');
    if (path == 'comic.loadInfo') return true;
    return path == 'comic.loadEp' && hasLoadEp;
  }

  @override
  Object? callPath(
    String globalName,
    String path, [
    List<Object?> args = const <Object?>[],
  ]) {
    if (path == 'comic.loadInfo') {
      final id = args.isEmpty ? '' : '${args.first}';
      return <String, Object?>{
        'id': id,
        'title': 'JS 测试作品',
        'subtitle': 'JS 作者',
        'chapters': <String, Object?>{'c1': '第1话', 'c2': '第2话'},
      };
    }
    return <String, Object?>{};
  }
}

JsComicDetail _jsDetail({
  String id = _workId,
  String title = 'JS 测试作品',
  String cover = '',
}) =>
    JsComicDetail(
      id: id,
      title: title,
      subTitle: 'JS 作者',
      cover: cover,
      chapters: const <String, String>{'c1': '第1话', 'c2': '第2话'},
    );

OnlineComicDetail _detailFor(String source, String target) => OnlineComicDetail(
      sourceKey: source,
      target: target,
      id: target,
      title: 'JS 测试作品',
      author: 'JS 作者',
      coverUrl: '',
      tags: const <String>['js'],
      chapters: const <OnlineComicChapter>[
        OnlineComicChapter(id: 'c1', name: '第1话'),
        OnlineComicChapter(id: 'c2', name: '第2话'),
      ],
      fetchedAt: DateTime(2026, 12, 27),
    );

/// 记录调用的 detailFetcher；缺省返回带 `JsComicDetail` raw 的成功结果。
class _RecordingFetcher {
  final calls = <({String source, String target})>[];

  OnlineComicDetailFetchResult Function(int index, String source, String target)?
      respond;

  Future<OnlineComicDetailFetchResult> call(String source, String target) async {
    calls.add((source: source, target: target));
    final handler = respond;
    if (handler == null) {
      // 统一入口传入的是 canonical target（JS 源为 `js:custom_js_<key>:<id>`）；
      // 源原始详情里的 id 必须是裸作品 id（与真实分派一致）。
      final comicId = JsComicIdentity.comicIdOfTarget(target);
      return OnlineComicDetailFetchResult.success(
        _detailFor(source, target),
        rawDetail: _jsDetail(id: comicId),
      );
    }
    return handler(calls.length - 1, source, target);
  }
}

AiResultItem _queueItem(String source, String id, {String? title}) =>
    AiResultItem(
      id: id,
      title: title ?? 'title-$id',
      author: 'author',
      coverUrl: '',
      source: source,
      tags: const <String>[],
      availability: const <String, dynamic>{},
    );

Map<String, Object?> _sourceSchemaOf(Map<String, Object?> schema) {
  final properties = (schema['parameters'] as Map)['properties'] as Map;
  if (schema['name'] == 'display_result_list') {
    return ((((properties['items'] as Map)['items'] as Map)['properties']
        as Map)['source'] as Map)
        .cast<String, Object?>();
  }
  return (properties['source'] as Map).cast<String, Object?>();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late List<String> baseSettings;
  late List<ComicSource> savedSources;
  late PathProviderPlatform originalPaths;
  late bool savedRecording;
  late _FakeJsHost host;
  late JsSourceRuntime runtime;
  var serial = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    baseSettings = List<String>.of(appdata.settings);
    savedSources = List<ComicSource>.of(ComicSource.sources);
    originalPaths = PathProviderPlatform.instance;
    savedRecording = LogManager.recordingEnabled;
    workspace = await Directory.systemTemp.createTemp('ai_download_js_');
    final appData = Directory(p.join(workspace.path, 'app'));
    await appData.create(recursive: true);
    final support = Directory(p.join(workspace.path, 'support'));
    await support.create(recursive: true);
    App.dataPath = appData.path;
    PathProviderPlatform.instance = _Paths(support.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    LogManager.recordingEnabled = false;
    // 进入全局暂停并加载队列：`_queueLoaded=true` 后 `persistQueue` 才会等待
    // 全部落盘完成（与 ai_detail_unified_migration_test 同一做法）。
    OnlineDownloadManager.instance.pauseAll();
    await OnlineDownloadManager.instance.loadQueue();
    await OnlineDownloadManager.instance.persistQueue();
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    LogManager.recordingEnabled = savedRecording;
    appdata.settings = List<String>.of(baseSettings);
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    try {
      await closeCoverLifecycleFixture();
    } catch (_) {}
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    serial++;
    appdata.settings = List<String>.of(baseSettings);
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    appdata.settings[22] = p.join(workspace.path, 'download-$serial');
    // 默认：JS 源已安装/启用/选中，能力开关 193 开。
    appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
    appdata.settings[aiJsSourceKeysSettingIndex] = '["$_sourceKey"]';
    ComicSource.sources
      ..clear()
      ..add(ComicSource.named(
        key: _sourceKey,
        name: _sourceName,
        requiresLogin: false,
      ));
    JsSources.index[_jsKey] = JsSourceRecord(
      key: _jsKey,
      name: _sourceName,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );
    host = _FakeJsHost(_jsKey);
    runtime = JsSourceRuntime(
      record: JsSources.index[_jsKey]!,
      host: host,
      store: JsSourceStore(Directory(p.join(workspace.path, 'store-$serial'))),
    );
    JsSources.runtimes[_jsKey] = runtime;
    clearOnlineDetailInfoCache();
    await AiDownloadQueue.instance.clear();
  });

  tearDown(() async {
    OnlineDownloadManager.instance.removeAll(
        OnlineDownloadManager.instance.tasks.map((task) => task.id).toList());
    try {
      await OnlineDownloadManager.instance
          .persistQueue()
          .timeout(const Duration(seconds: 5), onTimeout: () {});
    } catch (_) {}
    OnlineDownloadManager.instance.debugResetSerialChainsForTesting();
    await AiDownloadQueue.instance.clear();
    JsSources.runtimes.remove(_jsKey)?.dispose();
    JsSources.index.remove(_jsKey);
    clearOnlineDetailInfoCache();
  });

  // ── E1：download_comic_tool ───────────────────────────────────────────────

  group('download_comic · JS 自定源', () {
    late _RecordingFetcher fetcher;
    late DownloadComicTool tool;

    setUp(() {
      fetcher = _RecordingFetcher();
      tool = DownloadComicTool(detailFetcher: fetcher.call);
    });

    test('schema enum = 内置 6 源原序 + active JS 源；未激活/未勾选/停用不出现', () {
      List<String> enumOf() =>
          (_sourceSchemaOf(tool.toSchema())['enum'] as List).cast<String>();

      expect(enumOf(), <String>[
        aiSourcePicacg,
        aiSourceJm,
        aiSourceEhentai,
        aiSourceNhentai,
        aiSourcePixiv,
        aiSourceKomiic,
        _sourceKey,
      ], reason: 'active JS 源动态追加在内置 6 源之后');

      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      expect(enumOf(), hasLength(6), reason: '能力开关关闭 → JS 源不进 enum');

      appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
      appdata.settings[aiJsSourceKeysSettingIndex] = '["custom_js_other"]';
      expect(enumOf(), hasLength(6), reason: '未勾选本源 → 不进 enum');

      appdata.settings[aiJsSourceKeysSettingIndex] = '["$_sourceKey"]';
      appdata.settings[comicSourceSettingsIndex] = ComicSourceSettings(
        r18SourcesVisible: true,
        enabled: const <String, bool>{_sourceKey: false},
      ).encode();
      expect(enumOf(), hasLength(6), reason: '源已停用 → 不进 enum');
    });

    test('未激活 JS 源 / 未知源 → unsupported source，不取数、不入队', () async {
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      final inactive =
          await tool.execute({'source': _sourceKey, 'id': _workId});
      expect(inactive.ok, isFalse);
      expect(inactive.message, 'unsupported source');
      final unknown = await tool.execute({'source': 'nope', 'id': _workId});
      expect(unknown.ok, isFalse);
      expect(unknown.message, 'unsupported source');
      expect(fetcher.calls, isEmpty);
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });

    test('active JS 源 → 统一取数（includeRawDetail）→ 取运行时 → enqueueJsSource', () async {
      final result = await tool.execute({'source': _sourceKey, 'id': _workId});

      expect(result.ok, isTrue, reason: result.message);
      expect(result.message, '已加入下载队列');
      expect(fetcher.calls,
          [(source: _sourceKey, target: 'js:$_sourceKey:$_workId')]);
      final expectedTaskId =
          OnlineDownloadManager.jsDownloadId(_sourceKey, _workId);
      expect(result.data, {'taskId': expectedTaskId, 'title': 'JS 测试作品'});

      final tasks = OnlineDownloadManager.instance.tasks;
      expect(tasks, hasLength(1));
      final task = tasks.single;
      expect(task.isJsSource, isTrue);
      expect(task.taskId, expectedTaskId,
          reason: 'taskId 必须与 jsDownloadId 同形（下载记录主键）');
      expect(task.taskTitle, 'JS 测试作品');
      expect(task.sourceKey, _sourceKey);
      expect(task.totalEps, 2, reason: '默认入队全部章节');
      expect(task.requestedChapters, [0, 1]);
    });

    test('raw 缺失 / 非 JsComicDetail → 详情数据异常，无法加入下载队列', () async {
      fetcher.respond = (i, s, t) =>
          OnlineComicDetailFetchResult.success(_detailFor(s, t));
      final missing = await tool.execute({'source': _sourceKey, 'id': _workId});
      expect(missing.ok, isFalse);
      expect(missing.message, '详情数据异常，无法加入下载队列');

      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.success(
          _detailFor(s, t),
          rawDetail: <String, Object?>{'id': _workId});
      final wrong = await tool.execute({'source': _sourceKey, 'id': _workId});
      expect(wrong.ok, isFalse);
      expect(wrong.message, '详情数据异常，无法加入下载队列');
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });

    test('详情取数失败 → 透传 errorMessage，不入队', () async {
      fetcher.respond = (i, s, t) => OnlineComicDetailFetchResult.failure(
          OnlineComicDetailFailureKind.failed,
          errorMessage: 'JS 源请求超时');
      final result = await tool.execute({'source': _sourceKey, 'id': _workId});
      expect(result.ok, isFalse);
      expect(result.message, 'JS 源请求超时');
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });

    test('运行时入队被拒（引擎已释放）→ 透传用户可读原因，不入队', () async {
      host.throwOnHasPath = true;
      final result = await tool.execute({'source': _sourceKey, 'id': _workId});
      expect(result.ok, isFalse);
      expect(result.message, contains('引擎已释放'));
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });

    test('真实 schema 经 constrain 收窄：download_comic enum 含 active JS 源', () {
      final constrained = constrainAiToolSchemasBySources(
        <Map<String, Object?>>[tool.toSchema()],
        const <String>{aiSourcePixiv, _sourceKey},
      );
      expect(
        _sourceSchemaOf(constrained.single)['enum'],
        <String>[aiSourcePixiv, _sourceKey],
      );
    });
  });

  // ── E2：AiDownloadQueue ───────────────────────────────────────────────────

  group('AiDownloadQueue · JS 自定源', () {
    late _RecordingFetcher fetcher;

    setUp(() {
      fetcher = _RecordingFetcher();
    });

    test('addItems 放行合法 JS 源条目（isSupportedAiSource 已认 JS 形态）', () async {
      final skipped =
          await AiDownloadQueue.instance.addItems([_queueItem(_sourceKey, _workId)]);
      expect(skipped, 0);
      expect(AiDownloadQueue.instance.items, hasLength(1));
      expect(AiDownloadQueue.instance.items.single.source, _sourceKey);
    });

    test('未激活 JS 源 → 不支持的来源: …，不取数、不写下载任务', () async {
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      await AiDownloadQueue.instance.addItems([_queueItem(_sourceKey, _workId)]);
      final result = await AiDownloadQueue.instance
          .startDownloadWithReason(AiDownloadQueue.instance.items.single,
              detailFetcher: fetcher.call);
      expect(result.ok, isFalse);
      expect(result.error, '不支持的来源: $_sourceKey');
      expect(fetcher.calls, isEmpty);
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
      expect(AiDownloadQueue.instance.items, hasLength(1));
    });

    test('active JS 源 → 取数 → enqueueJsSource → 条目移除', () async {
      await AiDownloadQueue.instance.addItems([_queueItem(_sourceKey, _workId)]);
      final result = await AiDownloadQueue.instance
          .startDownloadWithReason(AiDownloadQueue.instance.items.single,
              detailFetcher: fetcher.call);
      expect(result.ok, isTrue, reason: result.error);
      expect(result.error, isNull);
      expect(fetcher.calls,
          [(source: _sourceKey, target: 'js:$_sourceKey:$_workId')]);
      expect(AiDownloadQueue.instance.items, isEmpty);

      final tasks = OnlineDownloadManager.instance.tasks;
      expect(tasks, hasLength(1));
      final task = tasks.single;
      expect(task.isJsSource, isTrue);
      expect(task.taskId, OnlineDownloadManager.jsDownloadId(_sourceKey, _workId));
      expect(task.taskTitle, 'JS 测试作品');
      expect(task.sourceKey, _sourceKey);
    });

    test('startAll 串行入队包含 active JS 条目', () async {
      await AiDownloadQueue.instance.addItems([
        _queueItem(_sourceKey, _workId),
      ]);
      final result = await AiDownloadQueue.instance.startAll();
      expect(result.ok, 1);
      expect(result.failed, 0);
      expect(AiDownloadQueue.instance.items, isEmpty);
      expect(OnlineDownloadManager.instance.tasks, hasLength(1));
      expect(OnlineDownloadManager.instance.tasks.single.isJsSource, isTrue);
    });

    test('运行时入队被拒 → 返回原因、保留条目、不写下载任务', () async {
      host.throwOnHasPath = true;
      await AiDownloadQueue.instance.addItems([_queueItem(_sourceKey, _workId)]);
      final result = await AiDownloadQueue.instance
          .startDownloadWithReason(AiDownloadQueue.instance.items.single,
              detailFetcher: fetcher.call);
      expect(result.ok, isFalse);
      expect(result.error, contains('引擎已释放'));
      expect(AiDownloadQueue.instance.items, hasLength(1));
      expect(OnlineDownloadManager.instance.tasks, isEmpty);
    });
  });

  // ── F：display_result_list schema / 展示名 ───────────────────────────────

  group('展示层 · JS 自定源', () {
    test('display_result_list schema：items.properties.source.enum 含 active JS 源', () {
      final schema = const DisplayResultListTool().toSchema();
      final properties = (schema['parameters'] as Map)['properties'] as Map;
      final items = properties['items'] as Map;
      final item = items['items'] as Map;
      final source = (item['properties'] as Map)['source'] as Map;
      expect(
        (source['enum'] as List).cast<String>(),
        <String>[
          aiSourcePicacg,
          aiSourceJm,
          aiSourceEhentai,
          aiSourceNhentai,
          aiSourcePixiv,
          aiSourceKomiic,
          _sourceKey,
        ],
      );

      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      final off = const DisplayResultListTool().toSchema();
      final offSource = ((((off['parameters'] as Map)['properties']
              as Map)['items'] as Map)['items'] as Map)['properties']
          as Map;
      expect((((offSource['source'] as Map)['enum']) as List), hasLength(6),
          reason: '开关关闭 → enum 只保留内置 6 源');
    });

    test('display_result_list.execute：JS 源条目解码后 sourceKey 原样保留', () async {
      final result = await const DisplayResultListTool().execute({
        'items': [
          {
            'id': _workId,
            'title': '绅士作品',
            'source': _sourceKey,
            'tags': ['js'],
          },
        ],
      });
      expect(result.ok, isTrue, reason: result.message);
      final data = result.data! as Map;
      final items = (data['items'] as List).cast<Map>();
      expect(items.single['source'], _sourceKey);
      expect(data['count'], 1);
    });

    test('aiResultSourceLabel：JS 源用注册显示名，内置源/未注册源保持原样', () {
      expect(aiResultSourceLabel(_sourceKey), _sourceName);
      expect(aiResultSourceLabel(aiSourcePixiv), aiSourcePixiv,
          reason: '内置源展示保持既有 key 文案');
      expect(aiResultSourceLabel('custom_js_missing'), 'custom_js_missing',
          reason: '未注册/已卸载的 JS 源回落原 key，不抛错');
    });

    test('aiResultItemToComic：结果条目字段原样映射为 JS 详情页的 BaseComic', () {
      const item = AiResultItem(
        id: _workId,
        title: '绅士作品',
        author: '作者',
        coverUrl: 'https://example.invalid/c.jpg',
        source: _sourceKey,
        tags: <String>['t1'],
        availability: <String, dynamic>{},
      );
      final comic = aiResultItemToComic(item);
      expect(comic.id, _workId);
      expect(comic.title, '绅士作品');
      expect(comic.subTitle, '作者');
      expect(comic.cover, 'https://example.invalid/c.jpg');
      expect(comic.sourceKey, _sourceKey);
    });
  });
}
