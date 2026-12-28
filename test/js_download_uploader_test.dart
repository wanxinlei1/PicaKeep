/// 120 号计划 §6.5：JS 下载记录的「上传者」+ 本地详情页「上传者」行。
///
/// 覆盖：
/// - `CustomDownloadedItem.uploader`：默认 `''`、toJson/fromJson 往返、旧 JSON
///   缺 uploader → `''`、`parseDownloadedItemRecordJson` 还原；
/// - 真实 JS 下载完成落 `download.db` 的记录 `json.uploader` 与 `uploader` 字段；
/// - JS 下载队列落盘 JSON 含 uploader、恢复后任务的 `jsDetail.uploader` 仍在
///   （否则「队列恢复后下载」的 JS 记录会丢上传者）；
/// - `LocalComicDetailPage`：JS 条目显示「上传者」行（仅 `custom_js_` 前缀的
///   `CustomDownloadedItem`）；非 JS 的自定义下载条目（Pixiv/声明式等）不显示；
///   EH 既有「上传者」行不回归。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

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
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/local_comic_detail_page.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart' as sq;

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

const String _jsKey = 'uploader';
const String _sourceKey = 'custom_js_$_jsKey';
const String _sourceName = '上传者测试源';

class _UnusedHost extends JsEngineHost {
  _UnusedHost(this.jsKey) : super(sourceKey: jsKey);
  final String jsKey;

  @override
  bool hasPath(String globalName, String path) => false;

  @override
  Object? callPath(String globalName, String path,
          [List<Object?> args = const <Object?>[]]) =>
      null;
}

CustomDownloadedItem _custom({
  String sourceKey = _sourceKey,
  String uploader = '上传者甲',
}) =>
    CustomDownloadedItem(
      id: 'js_abc',
      name: 'JS 作品',
      subTitle: '副标题',
      tags: const ['tag-a'],
      sourceKey: sourceKey,
      sourceName: 'JS 测试源',
      cover: 'https://x.invalid/c.png',
      comicId: 'work-7',
      downloadedEps: const <int>[0],
      uploader: uploader,
    );

Future<Res<List<String>>> _loader(
    String sourceKey, String comicId, int index, String chapterId) async {
  return Res(<String>[
    'https://offline.invalid/$sourceKey/$chapterId/${index + 1}.jpg',
  ]);
}

Future<void> _writer(String sourceKey, String url, File target,
    Map<String, String> headers) async {
  await target.writeAsBytes(utf8.encode(url), flush: true);
}

OnlineDownloadManager _makeManager(
    String rootPath, List<OnlineDownloadManager> managers) {
  final value = OnlineDownloadManager.forTesting(
    downloadRoot: rootPath,
    chapterLoader: _loader,
    chapterFileWriter: _writer,
  );
  managers.add(value);
  value.pauseAll();
  return value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late Directory root;
  late List<ComicSource> savedSources;
  late List<String> baseSettings;
  late OnlineDownloadManager manager;
  final managers = <OnlineDownloadManager>[];
  final originalPaths = PathProviderPlatform.instance;
  final savedRecording = LogManager.recordingEnabled;
  var serial = 0;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
            '${Directory.current.path}/windows/sqlite3.dll'));
    workspace = await Directory.systemTemp.createTemp('pk-js-uploader-');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
    baseSettings = List<String>.of(appdata.settings);
  });

  tearDownAll(() async {
    // ⚠️ 不调用 `closeCoverLifecycleFixture()`：本文件的 `LocalComicDetailPage`
    // widget 测试会在 FakeAsync 区里排队封面属主发布 / 封面准备工作，tearDownAll
    // （真实区）里 flush 它们会永久等待（实测整份文件在 (tearDownAll) 挂死）。
    // 本文件不验证封面生命周期，账本句柄留给测试进程退出释放。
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

  setUp(() async {
    savedSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings
      ..clear()
      ..addAll(baseSettings);
    root = await Directory(
            p.join(workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}-${serial++}'))
        .create();
    appdata.settings[22] = root.path;
    ComicSource.sources.add(ComicSource.named(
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
    JsSources.runtimes[_jsKey] = JsSourceRuntime(
      record: JsSources.index[_jsKey]!,
      host: _UnusedHost(_jsKey),
      store: JsSourceStore(Directory(p.join(root.path, 'store-$_jsKey'))),
    );
    // 必须在 `setUp`（真实异步区）创建：`testWidgets` 体内是 FakeAsync 区，
    // 在那创建的 manager 会把真实 IO 等待挂进 fake zone，导致 runAsync 永不完成。
    manager = _makeManager(root.path, managers);
  });

  tearDown(() async {
    for (final value in managers) {
      value.pauseAll();
      value.removeAll(value.tasks.map((task) => task.id).toList());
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

  group('CustomDownloadedItem.uploader：序列化往返与旧记录兼容', () {
    test('默认 uploader 为空串；带值构造可读', () {
      final plain = CustomDownloadedItem(
        id: '1',
        name: 'n',
        subTitle: '',
        tags: const <String>[],
        sourceKey: 'pixiv',
        sourceName: 'Pixiv',
        cover: '',
        comicId: '1',
        downloadedEps: const <int>[0],
      );
      expect(plain.uploader, '');
      expect(_custom(uploader: '上传者甲').uploader, '上传者甲');
    });

    test('toJson 写入 uploader；fromJson 往返保持一致', () {
      final item = _custom(uploader: '上传者甲');
      final json = item.toJson();
      expect(json['uploader'], '上传者甲');
      final parsed = CustomDownloadedItem.fromJson(
          Map<String, dynamic>.from(jsonDecode(jsonEncode(json)) as Map));
      expect(parsed.uploader, '上传者甲');
      expect(parsed.sourceKey, _sourceKey);
      expect(parsed.tags, ['tag-a']);
      expect(parsed.name, 'JS 作品');
    });

    test('旧记录 JSON 缺 uploader 键 → 空串，不抛', () {
      final json = _custom(uploader: '上传者甲').toJson()
        ..remove('uploader');
      final parsed = CustomDownloadedItem.fromJson(json);
      expect(parsed.uploader, '');
      expect(parsed.name, 'JS 作品');
    });

    test('parseDownloadedItemRecordJson 经 fromJson 还原 uploader', () {
      final raw = jsonEncode(_custom(uploader: '上传者乙').toJson());
      final parsed = parseDownloadedItemRecordJson('js_abc', raw);
      expect(parsed, isA<CustomDownloadedItem>());
      expect((parsed! as CustomDownloadedItem).uploader, '上传者乙');
    });

    test('OnlineDownloadedCustom 构造与 fromCustomDownloadedItem 都转发 uploader（G4 S7）',
        () {
      final item = _custom(uploader: '上传者丙');
      final wrapped = OnlineDownloadedCustom.fromCustomDownloadedItem(
        item,
        rootPath: 'C:/downloads',
        directoryName: 'js_abc',
      );
      expect(wrapped.uploader, '上传者丙',
          reason: '包装类必须转发 CustomDownloadedItem.uploader，否则已下载列表回读丢上传者');
      expect(wrapped.toJson()['uploader'], '上传者丙',
          reason: '包装后的 toJson 也必须保留 uploader');
      expect(wrapped.sourceKey, _sourceKey);
      expect(wrapped.comicId, 'work-7');

      final direct = OnlineDownloadedCustom(
        rootPath: 'C:/downloads',
        directoryName: 'js_abc',
        downloadedEps: const <int>[0],
        id: 'js_abc',
        name: 'JS 作品',
        subTitle: '',
        tags: const <String>[],
        sourceKey: _sourceKey,
        sourceName: _sourceName,
        cover: '',
        comicId: 'work-7',
        uploader: '直接上传者',
      );
      expect(direct.uploader, '直接上传者');
      expect(OnlineDownloadedCustom(
        rootPath: 'C:/downloads',
        directoryName: 'js_abc',
        downloadedEps: const <int>[0],
        id: 'js_abc',
        name: 'JS 作品',
        subTitle: '',
        tags: const <String>[],
        sourceKey: _sourceKey,
        sourceName: _sourceName,
        cover: '',
        comicId: 'work-7',
      ).uploader, '');
    });
  });

  testWidgets('真实 JS 下载落库：download.db 记录保留上传者', (tester) async {
    final seed = await tester.runAsync(() async {
      final res = await manager.enqueueJsSourceForTesting(
        const JsComicDetail(
          id: 'work-7',
          title: 'JS 单本',
          uploader: '上传者甲',
        ),
        sourceKey: _sourceKey,
        sourceName: _sourceName,
        chapterIndexes: [0],
      );
      final task = manager.tasks.single;
      manager.retry(task.id);
      await _waitUntil(manager, () => task.completed || task.error != null);
      return (res, task);
    });
    expect(seed!.$1.error, isFalse, reason: seed.$1.errorMessageWithoutNull);
    expect(seed.$2.error, isNull);
    expect(seed.$2.completed, isTrue);

    final db = sq.sqlite3.open(p.join(root.path, 'download.db'));
    try {
      final rows = db.select('select id, json from download');
      expect(rows.length, 1);
      final raw = rows.first['json'] as String;
      final map = Map<String, dynamic>.from(jsonDecode(raw) as Map);
      expect(map['uploader'], '上传者甲', reason: '下载记录 JSON 必须写入 uploader');
      final parsed = parseDownloadedItemRecordJson(
          rows.first['id'] as String, raw);
      expect(parsed, isA<CustomDownloadedItem>());
      final custom = parsed as CustomDownloadedItem;
      expect(custom.uploader, '上传者甲');
      expect(custom.sourceKey, _sourceKey);
      expect(custom.name, 'JS 单本');

      // G4 S7：已下载列表回读会经 `fromCustomDownloadedItem` 包装成
      // `OnlineDownloadedCustom`，包装后 uploader 也必须还在。
      final loaded = await tester.runAsync(
          () => manager.loadCompletedDownloads());
      expect(loaded, isNotNull);
      // 真实下载记录的 `id` 由管理器生成（不是测试里的 `js_abc`），按类型取。
      final wrapped = loaded!.whereType<OnlineDownloadedCustom>().toList();
      expect(wrapped, hasLength(1), reason: '真实下载记录应被包装为 OnlineDownloadedCustom');
      expect(wrapped.single.uploader, '上传者甲',
          reason: 'loadCompletedDownloads 包装后仍须保留 uploader');
    } finally {
      db.dispose();
    }
  });

  testWidgets('JS 下载队列 JSON 含 uploader；恢复后 jsDetail.uploader 保留',
      (tester) async {
    final enqueued = await tester.runAsync(() async {
      final res = await manager.enqueueJsSourceForTesting(
        const JsComicDetail(
          id: 'work-7',
          title: 'JS 单本',
          uploader: '上传者乙',
        ),
        sourceKey: _sourceKey,
        sourceName: _sourceName,
        chapterIndexes: [0],
      );
      expect(res.error, isFalse, reason: res.errorMessageWithoutNull);
      await manager.persistQueue();
      return true;
    });
    expect(enqueued, isTrue);

    final queueFile = File(p.join(root.path, 'download_queue.json'));
    expect(queueFile.existsSync(), isTrue);
    final queueJson = jsonDecode(queueFile.readAsStringSync()) as List;
    expect(queueJson.length, 1);
    final first = Map<String, dynamic>.from(queueJson.first as Map);
    expect(first['taskType'], 'js-v1');
    final detail = Map<String, dynamic>.from(first['detail'] as Map);
    expect(detail['uploader'], '上传者乙',
        reason: '队列 JSON 必须保留 uploader，队列恢复后下载记录才不丢上传者');

    // 模拟重启：新管理器从队列文件恢复，任务的详情仍带 uploader。
    final restored = await tester.runAsync(() async {
      final value = _makeManager(root.path, managers);
      await value.loadQueue(strict: true);
      return value;
    });
    expect(restored!.tasks.length, 1);
    final task = restored.tasks.single;
    expect(task.jsDetail.uploader, '上传者乙');
    expect(task.jsDetail.title, 'JS 单本');
  });

  group('LocalComicDetailPage 上传者行（仅 EH 与 JS 源）', () {
    testWidgets('JS（custom_js_ 前缀）CustomDownloadedItem 显示「上传者」行',
        (tester) async {
      final item = _custom(sourceKey: _sourceKey, uploader: '上传者甲');
      await _pumpDetail(tester, item);
      expect(find.text('上传者'), findsOneWidget,
          reason: 'JS 源本地详情页必须有「上传者」行（用户 2026-12-19 确认）');
      expect(find.text('上传者甲'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('旧 JS 下载记录（uploader 为空串）不显示空行', (tester) async {
      final item = _custom(sourceKey: _sourceKey, uploader: '');
      await _pumpDetail(tester, item);
      expect(find.text('上传者'), findsNothing,
          reason: '旧记录 uploader 默认空串 → add() 过滤，不显示空「上传者」行');
      expect(tester.takeException(), isNull);
    });

    testWidgets('非 JS 的自定义下载条目（Pixiv）不显示「上传者」行', (tester) async {
      final item = _custom(sourceKey: 'pixiv', uploader: '不该显示的上传者');
      await _pumpDetail(tester, item);
      expect(find.text('上传者'), findsNothing,
          reason: 'CustomDownloadedItem 也用于 Pixiv/声明式源，必须按 isJsSourceKey 判');
      expect(find.text('不该显示的上传者'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('声明式源的自定义下载条目也不显示「上传者」行', (tester) async {
      final item = _custom(sourceKey: 'custom_decl', uploader: '不该显示的上传者');
      await _pumpDetail(tester, item);
      expect(find.text('上传者'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('EH 既有「上传者」行不回归', (tester) async {
      final gallery = DownloadedGallery(
        galleryTitle: 'EH gallery',
        uploader: 'EH上传者',
        link: 'https://e-hentai.org/g/220980/abc123def/',
        tagList: const ['artist:artist', 'language:english'],
        sourceTime: '7 months ago',
        pageCount: 12,
      );
      await _pumpDetail(tester, gallery);
      expect(find.text('上传者'), findsOneWidget);
      expect(find.text('EH上传者'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

Future<void> _waitUntil(OnlineDownloadManager manager, bool Function() done,
    {int seconds = 15}) async {
  if (done()) return;
  final complete = Completer<void>();
  void changed() {
    if (done() && !complete.isCompleted) complete.complete();
  }

  manager.version.addListener(changed);
  try {
    await complete.future.timeout(Duration(seconds: seconds));
  } finally {
    manager.version.removeListener(changed);
  }
}

Future<void> _pumpDetail(WidgetTester tester, DownloadedItem comic) async {
  await tester.pumpWidget(
    MediaQuery(
      data: const MediaQueryData(size: Size(430, 900)),
      child: MaterialApp(home: LocalComicDetailPage(comic: comic)),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}
