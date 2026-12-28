// JS 源下载（第 91 号任务）的回归测试。
//
// 覆盖「入队 → 队列持久化 → 重启恢复 → 续传执行 → 落库 → 已下载回读」整条链路：
// JS 源下载之所以需要专门一条链路，是因为它既不是内置源（没有 DownloadType），
// 也不是声明式源（没有 installationId/revision），一旦任何一段的「作品标识」
// 形态不一致，症状都是**静默**的：详情页一直显示未下载、已下载列表点进去读不到。
//
// 另外覆盖**单本漫画（无章节）**：`chapters` 为空按「整本只有一章」处理
// （`totalEps = 1`、chapterId 为空串交给源退化）。它是真机反馈
// 「绅士的阅读和下载都不行」的那个形态，不能当「没有可下载的章节」拒绝。
//
// 全程离线：`OnlineDownloadManager.forTesting` 注入章节图片列表与文件写入器，
// 不建 JS 引擎（`flutter_qjs` 的原生库在测试环境不可用，也不需要 —— 引擎能力
// 已由 JS 源自己的测试覆盖）。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_enqueue_receipt.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_download_manager.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/reader/comic_reading_page.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

/// 缺 `comic.loadEp` 的宿主：`hasPath` 一律 false（能力探测直接判缺）。
class _NoLoadEpHost extends JsEngineHost {
  _NoLoadEpHost() : super(sourceKey: _jsKey);

  @override
  bool hasPath(String globalName, String path) => false;
}

const String _jsKey = 'jstest';
const String _sourceKey = 'custom_js_jstest';
const String _sourceName = 'JS测试源';

/// 两章作品；章节标题故意用 venera 的「隐藏链接」Markdown 形态，
/// 用来验证落库/阅读器里的章节名已剥掉 URL。
JsComicDetail _book({String cover = 'https://offline.invalid/cover.jpg'}) =>
    JsComicDetail(
      id: 'work-7',
      title: 'JS Book',
      subTitle: '作者甲',
      cover: cover,
      tags: const ['tag-a'],
      chapters: const {
        'c1': '[第1话](https://example.invalid/c1?onClick)',
        'c2': '[第2话](https://example.invalid/c2?onClick)',
      },
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  late Directory root;
  late OnlineDownloadManager manager;
  final reads = <(String, int, String)>[];
  final writes = <String>[];
  final managers = <OnlineDownloadManager>[];
  final originalPaths = PathProviderPlatform.instance;
  final savedSettings = List<String>.of(appdata.settings);
  final savedRecording = LogManager.recordingEnabled;

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    workspace = await Directory.systemTemp.createTemp('js_download_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'app'));
    LogManager.recordingEnabled = false;
  });

  Future<Res<List<String>>> loader(
      String source, String comicId, int index, String chapterId) async {
    reads.add((source, index, chapterId));
    return Res(List.generate(
        2,
        (page) =>
            'https://offline.invalid/$source/$chapterId/${page + 1}.jpg'));
  }

  Future<void> writer(String source, String url, File target,
      Map<String, String> headers) async {
    writes.add(target.path);
    await target.writeAsBytes(utf8.encode(url), flush: true);
  }

  OnlineDownloadManager makeManager() {
    final value = OnlineDownloadManager.forTesting(
      downloadRoot: root.path,
      chapterLoader: loader,
      chapterFileWriter: writer,
    );
    managers.add(value);
    return value;
  }

  setUp(() async {
    root = await Directory(p.join(
            workspace.path, 'case-${DateTime.now().microsecondsSinceEpoch}'))
        .create();
    reads.clear();
    writes.clear();
    managers.clear();
    appdata.settings[22] = root.path;
    JsSources.index[_jsKey] =
        JsSourceRecord(
      key: _jsKey,
      name: _sourceName,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );
    manager = makeManager();
  });

  tearDown(() async {
    JsSources.index.remove(_jsKey);
    for (final value in managers) {
      value.pauseAll();
      value.removeAll(value.tasks.map((task) => task.id).toList());
      await value.persistQueue();
      value.version.dispose();
    }
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    PathProviderPlatform.instance = originalPaths;
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    LogManager.recordingEnabled = savedRecording;
    // Windows 上任务收尾的异步落盘/数据库句柄可能尚未释放（errno=145 目录非空）；
    // 有界重试，仍失败则留给系统临时目录清理——不把 OS 句柄时序当作用例失败。
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        await workspace.delete(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 4) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<void> waitUntil(bool Function() done) async {
    if (done()) return;
    final complete = Completer<void>();
    void changed() {
      if (done() && !complete.isCompleted) complete.complete();
    }

    for (final value in managers) {
      value.version.addListener(changed);
    }
    try {
      await complete.future.timeout(const Duration(seconds: 10));
    } finally {
      for (final value in managers) {
        value.version.removeListener(changed);
      }
    }
  }

  Future<void> waitTask(OnlineDownloadTask task) =>
      waitUntil(() => task.completed || task.error != null);

  Future<Map<String, dynamic>> record(String id) async {
    final db = sqlite3.open(p.join(root.path, 'download.db'));
    try {
      return Map<String, dynamic>.from(jsonDecode(
          db.select('select json from download where id=?', [id]).single['json']
              as String));
    } finally {
      db.dispose();
    }
  }

  test('章节显示名：剥掉隐藏链接、空标题退序号，且与详情页/落库同一函数', () {
    expect(stripJsHiddenLinks('[第1话](https://example.invalid/c1?onClick)'),
        '第1话');
    // 方括号只是「点击跳转」这类动作文案时，前面的正文要保留、动作文案也保留。
    expect(stripJsHiddenLinks('第2话[点击跳转](https://example.invalid/c2)'),
        '第2话点击跳转');
    // 多段链接都要剥掉地址，只留显示文本。
    expect(
        stripJsHiddenLinks('[上](https://a.invalid) · [下](https://b.invalid)'),
        '上 · 下');
    // 格式不完整时原样返回，不能吞内容。
    expect(stripJsHiddenLinks('第3话[未闭合'), '第3话[未闭合');
    expect(stripJsHiddenLinks('第4话'), '第4话');
    expect(jsChapterDisplayName('', 3), '第 3 话');
    expect(jsChapterDisplayName('[第一话](https://x.invalid)', 1), '第一话');
  });

  test('入队→持久化→重启续传→落库→已下载列表回读', () async {
    manager.pauseAll();
    final detail = _book();
    final recordId = OnlineDownloadManager.jsDownloadId(_sourceKey, detail.id);
    final result = await manager.enqueueJsSourceForTesting(
        detail,
        sourceKey: _sourceKey,
        sourceName: _sourceName,
        coverHeaders: {
          'Referer': 'https://example.invalid/',
          'Cookie': 'session=secret',
        },
        chapterIndexes: [0, 1]);
    expect(result.errorMessage, isNull, reason: '入队应成功');
    expect(result.subData, isA<DownloadEnqueueReceipt>());

    final task = manager.tasks.single;
    expect(task.isJsSource, isTrue);
    expect(task.taskTitle, 'JS Book');
    // 队列任务 id 必须与已下载记录 id 同形，否则「已下载」判定永远命不中。
    expect(task.taskId, recordId);
    expect(task.paused, isTrue);
    // 入队时预取的封面头要能立刻给队列页用（同步 getter）。
    expect(task.taskCoverHeaders['Referer'], 'https://example.invalid/');

    await manager.persistQueue();
    final queue = jsonDecode(await File(p.join(root.path, 'download_queue.json'))
        .readAsString()) as List;
    expect(queue.single['taskType'], 'js-v1');
    expect(queue.single['sourceKey'], _sourceKey);
    expect(queue.single['sourceName'], _sourceName);
    // 章节顺序是下载序号的定义，序列化必须保持。
    expect((queue.single['detail'] as Map)['chapters'].keys.toList(),
        ['c1', 'c2']);
    // 封面头只有展示必需的会落盘，凭据一律不写进队列文件。
    expect(queue.single['coverHeaders'], {'Referer': 'https://example.invalid/'});

    final restored = makeManager();
    await restored.loadQueue(strict: true);
    final restoredTask = restored.tasks.single;
    expect(restoredTask.paused, isTrue, reason: '重启后停在暂停态等用户继续');
    expect(restoredTask.error, isNull);
    expect(restoredTask.isJsSource, isTrue);
    expect(restoredTask.jsDetail.chapters.keys.toList(), ['c1', 'c2']);
    expect(restoredTask.taskId, recordId);
    expect(restoredTask.taskCoverHeaders, {'Referer': 'https://example.invalid/'});

    writes.clear();
    restored.retry(restoredTask.id);
    await waitTask(restoredTask);
    expect(restoredTask.error, isNull);
    expect(restoredTask.completed, isTrue);
    expect(restoredTask.completedChapters, {0, 1});
    // 章节 id 必须来自源给的 id（不是序号），且按快照顺序逐章取图。
    expect(reads, [
      (_sourceKey, 0, 'c1'),
      (_sourceKey, 1, 'c2'),
    ]);

    for (final relative in [
      'cover.jpg',
      '1/1.jpg',
      '1/2.jpg',
      '2/1.jpg',
      '2/2.jpg',
    ]) {
      expect(File(p.join(root.path, 'JS Book', relative)).existsSync(), isTrue,
          reason: '缺少文件 $relative');
    }

    final saved = await record(recordId);
    expect(saved['sourceKey'], _sourceKey);
    expect(saved['sourceName'], _sourceName);
    expect(saved['comicId'], 'work-7');
    expect(saved['id'], recordId);
    // 章节名已剥掉隐藏链接；URL 不该出现在任何展示字段里。
    expect(saved['chapters'], {'1': '第1话', '2': '第2话'});
    expect(saved['downloadedEps'], [0, 1]);
    expect(saved['installationId'], isNull,
        reason: 'JS 源没有安装实例概念，不能写 installationId');

    // 章节状态按候选 id 反查：已下载章必须识别出来（否则详情页会重复入队）。
    final statuses = await restored.chapterStatuses(
        sourceKey: _sourceKey, candidateIds: [recordId], chapterCount: 2);
    expect(statuses[0], ChapterDownloadStatus.downloaded);
    expect(statuses[1], ChapterDownloadStatus.downloaded);

    // 已下载列表回读：走 CustomDownloadedItem → OnlineDownloadedCustom 现成路径。
    final items = await restored.loadCompletedDownloads();
    final custom = items
        .whereType<OnlineDownloadedCustom>()
        .singleWhere((item) => item.id == recordId);
    expect(custom.sourceKey, _sourceKey);
    expect(custom.sourceName, _sourceName);
    expect(custom.comicId, 'work-7');
    expect(custom.downloadedEps, [0, 1]);
    expect(custom.localCoverPath, isNotNull,
        reason: '封面必须落在作品目录下的 cover.*，否则列表没封面');

    // 打开阅读：用真实的 createReadingPage 路径，确认本地页文件能被列出来。
    final page = custom.createReadingPage(ep: 1, page: 1) as ComicReadingPage;
    expect(page.readingData.eps?['1'], '第1话');
    final urls = await page.readingData.loadEp(1);
    expect(urls, hasLength(2));
    for (final url in urls) {
      expect(File(url).existsSync(), isTrue);
    }
    final bytes = await page.readingData
        .loadImage(1, 1, urls.first)
        .expand((chunk) => chunk)
        .toList();
    expect(utf8.decode(bytes), contains('offline.invalid'));
  });

  test('入队前校验：源未安装 / 引擎不可用都明确报错且不落队列', () async {
    manager.pauseAll();
    final detail = _book();
    final runtimeRecord = JsSourceRecord(
      key: _jsKey,
      name: _sourceName,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );
    final runtime = JsSourceRuntime(
      record: runtimeRecord,
      // 故意不 init：模拟「页面长驻期间源被卸载/引擎已释放」。
      host: JsEngineHost(sourceKey: _jsKey),
      store: JsSourceStore(Directory(p.join(root.path, 'store'))),
    );
    JsSources.index.remove(_jsKey);
    final notInstalled = await manager.enqueueJsSource(runtime, detail);
    expect(notInstalled.errorMessage ?? '', contains('未安装'));
    expect(manager.tasks, isEmpty);

    JsSources.index[_jsKey] = runtimeRecord;
    final noEngine = await manager.enqueueJsSource(runtime, detail);
    expect(noEngine.errorMessage ?? '', contains('引擎'));
    expect(manager.tasks, isEmpty);
    expect(File(p.join(root.path, 'download_queue.json')).existsSync(), isFalse,
        reason: '被拒绝的入队不应写队列文件');
  });

  test('单本漫画（无章节）：按 1 章入队、空 chapterId 取图、落库与回读闭环',
      () async {
    // 用户真机反馈「绅士的阅读和下载都不行」的那类作品：wnacg 单本不建
    // chapter 表（`chapters` 为 undefined），解析成空 Map。空章节**不是**不可
    // 下载，而是「整本只有一章」：chapterId 用空串交给源退化成整本
    // （wnacg `loadEp`：`epId || comicId`）。
    manager.pauseAll();
    // 带上封面：顺带覆盖「单本的封面 onImageLoad 也吃空 chapterId」这条路径。
    const detail = JsComicDetail(
      id: 'single-27',
      title: 'JS 单本',
      cover: 'https://offline.invalid/cover.jpg',
    );
    final recordId = OnlineDownloadManager.jsDownloadId(_sourceKey, detail.id);
    final result = await manager.enqueueJsSourceForTesting(
      detail,
      sourceKey: _sourceKey,
      sourceName: _sourceName,
      chapterIndexes: [0],
    );
    expect(result.errorMessage, isNull, reason: '单本必须能入队');
    final task = manager.tasks.single;
    expect(task.totalEps, 1, reason: '单本按 1 章入队（0 章会让入队被判非法）');
    expect(task.requestedChapters, [0]);
    expect(task.isJsSource, isTrue);

    await manager.persistQueue();
    final queue = jsonDecode(await File(p.join(root.path, 'download_queue.json'))
        .readAsString()) as List;
    expect(queue.single['chapterIndexes'], [0]);
    expect((queue.single['detail'] as Map)['chapters'], isEmpty);

    // 重启恢复：totalEps 必须仍是 1（旧实现按 chapters.length=0 恢复会让任务
    // 永远跑不起来 —— `normalizeChapterIndexes` 直接判「没有可下载章节」）。
    final restored = makeManager();
    await restored.loadQueue(strict: true);
    final restoredTask = restored.tasks.single;
    expect(restoredTask.totalEps, 1);
    expect(restoredTask.requestedChapters, [0]);

    reads.clear();
    restored.retry(restoredTask.id);
    await waitTask(restoredTask);
    expect(restoredTask.error, isNull, reason: '单本下载不得报错');
    expect(restoredTask.completed, isTrue);
    expect(restoredTask.completedChapters, {0});
    // 关键断言：单本取图用的是**空 chapterId**（整本），且只调一次。
    expect(reads, [(_sourceKey, 0, '')]);
    for (final relative in ['cover.jpg', '1/1.jpg', '1/2.jpg']) {
      expect(File(p.join(root.path, 'JS 单本', relative)).existsSync(), isTrue,
          reason: '缺少文件 $relative');
    }

    // 落库：唯一那一章的名字是「全部」（与本地库单章产物口径一致）。
    final saved = await record(recordId);
    expect(saved['chapters'], {'1': '全部'});
    expect(saved['downloadedEps'], [0]);
    expect(saved['comicId'], 'single-27');

    // 章节状态反查：单本的第 0 章必须识别为已下载（否则详情页会重复入队）。
    final statuses = await restored.chapterStatuses(
        sourceKey: _sourceKey, candidateIds: [recordId], chapterCount: 1);
    expect(statuses[0], ChapterDownloadStatus.downloaded);

    // 已下载回读：ep=0（「整本」）与 ep=1 都必须能列出同一批页。
    final items = await restored.loadCompletedDownloads();
    final custom =
        items.whereType<OnlineDownloadedCustom>().singleWhere((i) => i.id == recordId);
    expect(custom.eps, ['全部']);
    final page = custom.createReadingPage(ep: 0, page: 1) as ComicReadingPage;
    final urls = await page.readingData.loadEp(0);
    expect(urls, hasLength(2));
    for (final url in urls) {
      expect(File(url).existsSync(), isTrue);
    }
    expect(await page.readingData.loadEp(1), hasLength(2),
        reason: 'ep=1 也走「唯一子目录」的回退，能列出同一批页');
  });

  test('真越界仍被拦住：单本只能选第 0 章、多章选超范围章报错且不落队列',
      () async {
    manager.pauseAll();
    // 单本：只有 0 号章，选 1 号必须被拒（不能悄悄下成别的）。
    final single = await manager.enqueueJsSourceForTesting(
      const JsComicDetail(id: 'single-x', title: 'JS 单本 X'),
      sourceKey: _sourceKey,
      sourceName: _sourceName,
      chapterIndexes: [1],
    );
    expect(single.errorMessage ?? '', contains('超出范围'));
    expect(manager.tasks, isEmpty);

    // 多章：越界同样被拒（回归保护：越界判定没有被「单本放行」带松）。
    final multi = await manager.enqueueJsSourceForTesting(
      _book(),
      sourceKey: _sourceKey,
      sourceName: _sourceName,
      chapterIndexes: [5],
    );
    expect(multi.errorMessage ?? '', contains('超出范围'));
    expect(manager.tasks, isEmpty);
  });

  test('失败章节重试只补缺失页，已完成章节与已落盘页都不重下', () async {
    manager.pauseAll();
    final result = await manager.enqueueJsSourceForTesting(_book(),
        sourceKey: _sourceKey, sourceName: _sourceName);
    expect(result.errorMessage, isNull);
    await manager.persistQueue();

    // 重启后的执行体：第 2 章第 2 页第一次写入失败，模拟网络抖动。
    var failOnce = true;
    final retryManager = OnlineDownloadManager.forTesting(
      downloadRoot: root.path,
      chapterLoader: loader,
      chapterFileWriter: (source, url, target, headers) async {
        writes.add(target.path);
        if (failOnce &&
            p.basename(target.path) == '2.jpg' &&
            p.basename(p.dirname(target.path)) == '2') {
          failOnce = false;
          throw StateError('offline stop');
        }
        await target.writeAsBytes(utf8.encode(url), flush: true);
      },
    );
    managers.add(retryManager);
    await retryManager.loadQueue(strict: true);
    final task = retryManager.tasks.single;
    retryManager.retry(task.id);
    await waitTask(task);
    expect(task.completed, isFalse);
    expect(task.error, contains('第2章'));
    // 第 1 章已提交，第 2 章第 1 页已落盘（只是在内存里还没提交章节）。
    expect(task.completedChapters, {0});
    expect(File(p.join(root.path, 'JS Book', '2', '1.jpg')).existsSync(), isTrue);

    reads.clear();
    writes.clear();
    retryManager.retry(task.id);
    await waitTask(task);
    expect(task.error, isNull);
    expect(task.completed, isTrue);
    expect(task.completedChapters, {0, 1});
    expect(reads, [(_sourceKey, 1, 'c2')],
        reason: '已提交的第 1 章不得重新拉取图片列表');
    expect(writes, [p.join(root.path, 'JS Book', '2', '2.jpg')],
        reason: '只补缺失的那一页，已落盘的 2/1.jpg 直接复用');
  });

  test('多章 JS：chapterStatuses 识别已下载章；大写 jsKey 按 toLowerCase 命中、大小写候选不互串',
      () async {
    manager.pauseAll();
    final detail = _book();
    final recordId = OnlineDownloadManager.jsDownloadId(_sourceKey, 'work-7');
    final result = await manager.enqueueJsSourceForTesting(
      detail,
      sourceKey: _sourceKey,
      sourceName: _sourceName,
      chapterIndexes: [0, 1],
    );
    expect(result.error, isFalse, reason: '${result.errorMessage}');
    final task = manager.tasks.single;
    manager.retry(task.id);
    await waitTask(task);
    expect(task.error, isNull, reason: '${task.error}');
    expect(task.completed, isTrue);

    // 同一作品、不同大小写的 sourceKey：候选 id 是原始 key 的哈希，不同。
    final upperRecordId =
        OnlineDownloadManager.jsDownloadId('custom_js_Jstest', detail.id);
    expect(upperRecordId, isNot(recordId),
        reason: 'js_<sha256> 用原始 sourceKey 哈希，大小写不同必须不同');

    // sourceKey 走 _chapterSourceMatches 的 toLowerCase 比较：大写 key 仍能命中记录。
    final matched = await manager.chapterStatuses(
      sourceKey: 'custom_js_Jstest',
      candidateIds: [recordId],
      chapterCount: 2,
    );
    expect(matched, {
      0: ChapterDownloadStatus.downloaded,
      1: ChapterDownloadStatus.downloaded,
    }, reason: '多章 JS 的两个已下载章都必须被 chapterStatuses 认出来');

    // 换成大写 key 算出的候选 id（不同哈希）→ 查不到记录、任务也不匹配 → 空 map。
    final crossed = await manager.chapterStatuses(
      sourceKey: 'custom_js_Jstest',
      candidateIds: [upperRecordId],
      chapterCount: 2,
    );
    expect(crossed, isEmpty, reason: '大小写不同的候选 id 不得互相误命中');
  });

  test('缺 comic.loadEp 的源入队：文案不变且不落队列', () async {
    manager.pauseAll();
    final record = JsSourceRecord(
      key: _jsKey,
      name: _sourceName,
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    );
    JsSources.index[_jsKey] = record;
    final runtime = JsSourceRuntime(
      record: record,
      host: _NoLoadEpHost(),
      store: JsSourceStore(Directory(p.join(root.path, 'store'))),
    );
    final result = await manager.enqueueJsSource(runtime, _book());
    expect(result.error, isTrue);
    expect(result.errorMessage, '该源没有章节图片接口（comic.loadEp），无法下载',
        reason: '共享 helper 的文案必须与 enqueueJsSource 原文逐字一致');
    expect(manager.tasks, isEmpty);
    expect(File(p.join(root.path, 'download_queue.json')).existsSync(), isFalse,
        reason: '被拒绝的入队不应写队列文件');
  });
}
