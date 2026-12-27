/// venera 匹配执行器（89 §14.4 / §14.6 T7.2–T7.5）的单测。
///
/// 覆盖：覆盖档成功/失败分类/重试次数/停用源/EH 与 JS 写入口径；未覆盖档
/// 反向搜索（空标题、无可用源、失败继续下一源、未达阈值、按序采纳）；
/// 批量调度（同源串行、不同源并发采样、两阶段先提交后 await、取消续跑、
/// retryFailed、重复运行拦截、进度）；手动指定、忽略/恢复、重新匹配。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/online_comic_detail.dart';
import 'package:picakeep/foundation/online_detail_info.dart'
    show clearOnlineDetailInfoCache;
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_match_runner.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';
import 'package:picakeep/network/base_comic.dart';
import 'package:picakeep/network/res.dart';

class _FakeComic extends BaseComic {
  const _FakeComic({required this.title, required this.id});

  @override
  final String title;
  @override
  final String id;
  @override
  String get subTitle => '';
  @override
  String get cover => '';
  @override
  List<String> get tags => const <String>[];
  @override
  String get description => '';
  @override
  Map<String, dynamic> toJson() => <String, dynamic>{'id': id, 'title': title};
}

class _FailingWriter extends VeneraMatchWriter {
  int writeCalls = 0;

  @override
  VeneraMatchDownloadWriteResult writeDownload({
    required String rootPath,
    required String entryId,
    required VeneraMatchDownloadWriteback writeback,
  }) {
    writeCalls++;
    return const VeneraMatchDownloadWriteResult.failure(
      '模拟写回失败',
      retryable: true,
    );
  }
}

OnlineComicDetail _detail({
  String sourceKey = 'jm',
  String target = '101',
  String? id,
  String? title,
  List<String> tags = const <String>['标签A', '标签B'],
  String? author = '作者A',
  String? uploader = '上传者',
  String? subTitle = '副标题',
  int? pageCount = 24,
  String? coverUrl = 'https://example.com/c.jpg',
}) {
  return OnlineComicDetail(
    sourceKey: sourceKey,
    target: target,
    id: id ?? target,
    title: title ?? '作品',
    author: author,
    uploader: uploader,
    subTitle: subTitle,
    pageCount: pageCount,
    coverUrl: coverUrl,
    tags: tags,
    fetchedAt: DateTime.fromMillisecondsSinceEpoch(0),
  );
}

OnlineComicDetailFetchResult _okDetail(OnlineComicDetail detail) =>
    OnlineComicDetailFetchResult.success(detail);

OnlineComicDetailFetchResult _failure(
  OnlineComicDetailFailureKind kind, {
  String? message,
}) =>
    OnlineComicDetailFetchResult.failure(kind, errorMessage: message);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory workspace;
  late String root;
  late VeneraMatchStore store;
  late VeneraMatchWriter writer;
  late VeneraMatchRunner runner;
  var tick = 0;

  Future<void> prepareRoot(List<String> names) async {
    for (final name in names) {
      await Directory(p.join(root, name)).create(recursive: true);
      await File(p.join(root, name, '1.jpg')).writeAsBytes(<int>[1, 2, 3]);
    }
    await VeneraImportStaging.build(
      rootPath: root,
      coverageIndex: const <String, VeneraCoveredItem>{},
    );
  }

  Future<String> addEntry({
    required String name,
    bool covered = true,
    String? sourceKey,
    String? comicId,
    String? favoriteFolder,
    String? favoriteTarget,
    int? favoriteType,
    String? entryId,
  }) async {
    final id = entryId ?? VeneraImportStaging.workIdForDirectory(name);
    await store.insertBaselineEntry(
      rootPath: root,
      entryId: id,
      directoryName: name,
      covered: covered,
      sourceKey: sourceKey,
      comicId: comicId,
      title: name,
      favoriteFolder: favoriteFolder,
      favoriteTarget: favoriteTarget,
      favoriteType: favoriteType,
    );
    return id;
  }

  VeneraMatchRunner makeRunner({
    OnlineComicDetailFetcher? detailFetcher,
    VeneraMatchSearchFetcher? searchFetcher,
    VeneraMatchSearchSourceUsable? searchSourceUsable,
    bool Function(String detailSourceKey)? sourceEnabled,
    bool Function(String prefixedSourceKey)? jsSourceInstalled,
    VeneraMatchWriter? runnerWriter,
    Duration retryBaseDelay = Duration.zero,
    int maxConcurrentSources = 3,
    int retryLimit = 2,
  }) {
    return VeneraMatchRunner(
      store: store,
      writer: runnerWriter ?? writer,
      detailFetcher: detailFetcher,
      searchFetcher: searchFetcher,
      searchSourceUsable: searchSourceUsable ?? (_) => false,
      sourceEnabled: sourceEnabled ?? (_) => true,
      jsSourceInstalled: jsSourceInstalled ?? (_) => true,
      sourceDisplayName: (key) => '源-$key',
      retryBaseDelay: retryBaseDelay,
      maxConcurrentSources: maxConcurrentSources,
      retryLimit: retryLimit,
    );
  }

  Map<String, dynamic> readDownloadJson(String entryId) {
    final db =
        sqlite3.open(p.join(root, 'download.db'), mode: OpenMode.readOnly);
    try {
      final rows = db.select(
        'SELECT json FROM download WHERE id = ? LIMIT 1',
        <Object?>[entryId],
      );
      return jsonDecode(rows.first['json'] as String) as Map<String, dynamic>;
    } finally {
      db.dispose();
    }
  }

  setUp(() async {
    // 统一详情缓存是进程内全局的：每个用例清一次，避免上一条用例的详情被复用
    // （fetchOnlineComicDetail 默认 useCache: true）。
    clearOnlineDetailInfoCache();
    workspace =
        await Directory.systemTemp.createTemp('pk_venera_match_runner_');
    root = p.join(workspace.path, 'venera_root');
    await Directory(root).create(recursive: true);
    tick = 0;
    store = VeneraMatchStore(
      dbPath: p.join(workspace.path, 'data', VeneraMatchStore.fileName),
      now: () => DateTime.fromMillisecondsSinceEpoch(1700000000000 + tick++),
    );
    writer = VeneraMatchWriter(
      favoriteLookup: (_) async => const [],
      favoriteUpdater: ({
        required String folder,
        required String target,
        required int typeKey,
        String? name,
        String? author,
        List<String>? tags,
        String? coverPath,
      }) async =>
          true,
    );
    runner = makeRunner();
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 句柄延迟释放；残留交给系统临时目录清理。
    }
  });

  group('覆盖档执行（T7.2）', () {
    test('成功：拉详情 → 写回 download 行 → matched（via covered）+ meta', () async {
      await prepareRoot(<String>['覆盖作品']);
      final id = await addEntry(
        name: '覆盖作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      final calls = <String>[];
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls.add('$sourceKey|$target');
        return _okDetail(_detail(
          sourceKey: 'jm',
          target: '101',
          id: '101',
          title: '覆盖作品',
          tags: const <String>['标签A', '2', '标签A', '标签B'],
        ));
      });

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      expect(result.errorMessage, isNull);
      expect(calls, <String>['jm|101']);

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.covered);
      expect(entry.matchedSourceKey, 'jm');
      expect(entry.matchedTarget, '101');
      expect(entry.matchedComicId, '101');
      expect(entry.similarity, isNull);
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.skipped);
      expect(entry.attemptCount, 1);
      expect(entry.lastErrorKind, isNull);
      expect(entry.matchedAt, isNotNull);
      expect(entry.matchedMeta?.title, '覆盖作品');
      expect(entry.matchedMeta?.author, '作者A');
      expect(entry.matchedMeta?.tags, <String>['标签A', '标签B']);
      expect(entry.matchedMeta?.sourceName, '源-jm');

      final json = readDownloadJson(id);
      expect(json['sourceKey'], 'jm');
      expect(json['comicId'], '101');
      expect(json['sourceName'], '源-jm');
      expect(json['cover'], 'https://example.com/c.jpg');
      expect(json['tags'], <String>['标签A', '标签B']);
      expect(json['uploader'], '上传者');
      expect(json['subTitle'], '副标题');
      expect(json['pageCount'], 24);
      expect(json['name'], '覆盖作品', reason: 'name 仍是目录名');

      final counts = await store.counts(rootPath: root);
      expect(counts[VeneraMatchState.matched], 1);
      expect(counts[VeneraMatchState.covered], 0);
    });

    test('invalidTarget：不重试、不改档、记录错误（尝试 1 次）', () async {
      await prepareRoot(<String>['错目标作品']);
      final id = await addEntry(
        name: '错目标作品',
        covered: true,
        // picacg 的 target 原样（不抽数字）→ 能走到统一详情的 fetcher；
        // jm 的非法 target 会在入口 canonical 阶段被直接判 invalidTarget。
        sourceKey: 'picacg',
        comicId: 'abc',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _failure(OnlineComicDetailFailureKind.invalidTarget);
      });

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.invalidTarget);
      expect(calls, 1, reason: 'invalidTarget 不重试');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.invalidTarget);
      expect(entry.attemptCount, 1);
      expect(entry.matchedSourceKey, isNull);
    });

    test('unsupportedDetail：不重试', () async {
      await prepareRoot(<String>['无详情作品']);
      final id = await addEntry(
        name: '无详情作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _failure(OnlineComicDetailFailureKind.unsupportedDetail);
      });

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.unsupportedDetail);
      expect(calls, 1);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.unsupportedDetail);
      expect(entry.attemptCount, 1);
    });

    test('failed：重试 2 次（共 3 次尝试），attempt_count = 3，档位不变', () async {
      await prepareRoot(<String>['网络失败作品']);
      final id = await addEntry(
        name: '网络失败作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _failure(
          OnlineComicDetailFailureKind.failed,
          message: '网络抖动 $calls',
        );
      });

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.failed);
      expect(result.errorMessage, '网络抖动 3');
      expect(calls, 3, reason: '首次 + 重试 2 次');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.failed);
      expect(entry.lastErrorMessage, '网络抖动 3');
      expect(entry.attemptCount, 3, reason: '每次尝试 +1（含重试）');
      expect(entry.matchedMetaJson, isNull);
    });

    test('unsupportedSource：sourceKey 归一失败不入队、不重试（尝试 1 次）', () async {
      await prepareRoot(<String>['未知来源作品']);
      final id = await addEntry(
        name: '未知来源作品',
        covered: true,
        sourceKey: 'unknown_source',
        comicId: '101',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _okDetail(_detail());
      });

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.unsupportedSource);
      expect(calls, 0, reason: '归一失败不入队');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.unsupportedSource);
      expect(entry.attemptCount, 1);
    });

    test('custom_<key> 但 JS 源未安装 → unsupportedSource', () async {
      await prepareRoot(<String>['未装JS作品']);
      final id = await addEntry(
        name: '未装JS作品',
        covered: true,
        sourceKey: 'custom_hitomi',
        comicId: 'h-1',
      );
      var calls = 0;
      final r = makeRunner(
        detailFetcher: (sourceKey, target) async {
          calls++;
          return _okDetail(_detail());
        },
        jsSourceInstalled: (_) => false,
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.unsupportedSource);
      expect(calls, 0);
    });

    test('停用源前置拦截：不调统一详情（fetcher 0 次），记 unsupportedSource', () async {
      await prepareRoot(<String>['停用源作品']);
      final id = await addEntry(
        name: '停用源作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var calls = 0;
      final r = makeRunner(
        detailFetcher: (sourceKey, target) async {
          calls++;
          return _okDetail(_detail());
        },
        sourceEnabled: (_) => false,
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.unsupportedSource);
      expect(calls, 0);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.unsupportedSource);
      expect(entry.attemptCount, 1);
    });

    test('writeFailed：写回失败重试 2 次（fetch 3 次），状态不变并记错误', () async {
      await prepareRoot(<String>['写失败作品']);
      final id = await addEntry(
        name: '写失败作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var calls = 0;
      final failing = _FailingWriter();
      final r = makeRunner(
        detailFetcher: (sourceKey, target) async {
          calls++;
          return _okDetail(_detail(target: '101', title: '写失败作品'));
        },
        runnerWriter: failing,
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.writeFailed);
      expect(failing.writeCalls, 3, reason: 'writeFailed 重试 2 次（共写 3 次）');
      expect(
        calls,
        1,
        reason: '详情首次成功后写入 5 分钟缓存；重试命中缓存，不再调 fetcher',
      );

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.writeFailed);
      expect(entry.attemptCount, 3);
      expect(entry.matchedSourceKey, isNull);
    });

    test('JS 覆盖档：custom_hitomi → custom_js_hitomi；下载记录写旧口径 custom_hitomi', () async {
      await prepareRoot(<String>['JS作品']);
      final id = await addEntry(
        name: 'JS作品',
        covered: true,
        sourceKey: 'custom_hitomi',
        comicId: 'h-1',
      );
      final calls = <String>[];
      final r = makeRunner(
        detailFetcher: (sourceKey, target) async {
          calls.add('$sourceKey|$target');
          return _okDetail(_detail(
            sourceKey: 'custom_js_hitomi',
            target: 'js:custom_js_hitomi:h-1',
            id: 'h-1',
            title: 'JS作品',
          ));
        },
        jsSourceInstalled: (key) => key == 'custom_js_hitomi',
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      expect(calls, <String>['custom_js_hitomi|js:custom_js_hitomi:h-1']);

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.matchedSourceKey, 'custom_js_hitomi');
      expect(entry.matchedTarget, 'js:custom_js_hitomi:h-1');
      expect(entry.matchedComicId, 'h-1');

      final json = readDownloadJson(id);
      expect(json['sourceKey'], 'custom_hitomi', reason: '下载记录写旧口径');
      expect(json['comicId'], 'h-1');
    });

    test('EH 覆盖档：matchedComicId = detail.id；下载记录 comicId = 完整画廊链接', () async {
      await prepareRoot(<String>['EH作品']);
      const link = 'https://e-hentai.org/g/12345/abcdef1234/';
      final id = await addEntry(
        name: 'EH作品',
        covered: true,
        sourceKey: 'ehentai',
        comicId: link,
      );
      final calls = <String>[];
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls.add('$sourceKey|$target');
        return _okDetail(_detail(
          sourceKey: 'ehentai',
          target: link,
          id: '12345',
          title: 'EH作品',
          tags: const <String>['artist:作者A', 'elf'],
        ));
      });

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      expect(calls, <String>['ehentai|$link']);

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.matchedSourceKey, 'ehentai');
      expect(entry.matchedTarget, link);
      expect(entry.matchedComicId, '12345');

      final json = readDownloadJson(id);
      expect(json['comicId'], link, reason: 'EH 写完整链接，本地详情页才打得开');
      expect(json['sourceKey'], 'ehentai');
    });

    test('matchEntry 对已匹配 / 已忽略 / 不存在的行 → skipped，不发请求', () async {
      await prepareRoot(<String>['已处理作品', '已忽略作品']);
      final matchedId = await addEntry(
        name: '已处理作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      final ignoredId = await addEntry(
        name: '已忽略作品',
        covered: false,
        sourceKey: 'jm',
        comicId: '102',
      );
      await store.markMatched(
        rootPath: root,
        entryId: matchedId,
        matchedSourceKey: 'jm',
        matchedTarget: '101',
        matchedComicId: '101',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: '{}',
      );
      await store.markIgnored(rootPath: root, entryId: ignoredId);

      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _okDetail(_detail());
      });
      expect(
        (await r.matchEntry(rootPath: root, entryId: matchedId)).outcome,
        VeneraMatchOutcome.skipped,
      );
      expect(
        (await r.matchEntry(rootPath: root, entryId: ignoredId)).outcome,
        VeneraMatchOutcome.skipped,
      );
      expect(
        (await r.matchEntry(rootPath: root, entryId: 'venera_missing')).outcome,
        VeneraMatchOutcome.skipped,
      );
      expect(calls, 0);
    });
  });

  group('未覆盖档反向搜索（T7.3）', () {
    test('命中：搜索 → 取最高分 → 详情 → matched（via auto，similarity 1.0）', () async {
      await prepareRoot(<String>['搜索作品甲']);
      final id = await addEntry(name: '搜索作品甲', covered: false);
      final searchCalls = <String>[];
      final detailCalls = <String>[];
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls.add(sourceKey);
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '搜索作品甲', id: '101'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          detailCalls.add('$sourceKey|$target');
          return _okDetail(_detail(
            sourceKey: 'jm',
            target: '101',
            id: '101',
            title: '搜索作品甲',
          ));
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      // 中文标题：候选序 jm, picacg, ehentai, nhentai —— 全部并发提交（M5）。
      expect(searchCalls.toSet(), <String>{'jm', 'picacg', 'ehentai', 'nhentai'});
      expect(searchCalls, hasLength(4));
      expect(detailCalls, <String>['jm|101']);

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.auto);
      expect(entry.similarity, 1.0);
      expect(entry.matchedSourceKey, 'jm');
      expect(entry.matchedTarget, '101');
      expect(entry.matchedComicId, '101');
      expect(entry.attemptCount, 1);
    });

    test('剥成空（纯噪音）→ noMatch，不搜索', () async {
      await prepareRoot(<String>['[DL版]']);
      final id = await addEntry(name: '[DL版]', covered: false);
      var searchCalls = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls++;
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.noMatch);
      expect(searchCalls, 0, reason: '空标题不搜（titleSimilarity 空对空 1.0 会误配）');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.uncovered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.noMatch);
      expect(entry.attemptCount, 1);
    });

    test('没有可用源 → noSearchableSource，不搜索', () async {
      await prepareRoot(<String>['无可用源作品']);
      final id = await addEntry(name: '无可用源作品', covered: false);
      var searchCalls = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => false,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls++;
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.noSearchableSource);
      expect(searchCalls, 0);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.uncovered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.noSearchableSource);
    });

    test('搜索失败继续下一源：jm 出错，picacg 命中 → 采纳 picacg', () async {
      await prepareRoot(<String>['继续下个源']);
      final id = await addEntry(name: '继续下个源', covered: false);
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return const Res<List<BaseComic>>.error('jm 限流');
          }
          if (sourceKey == 'picacg') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '继续下个源', id: 'pc-1'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async => _okDetail(_detail(
          sourceKey: 'picacg',
          target: 'pc-1',
          id: 'pc-1',
          title: '继续下个源',
        )),
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.matchedSourceKey, 'picacg');
      expect(entry.matchedTarget, 'pc-1');
    });

    test('全部源出错 → failed（不自动重试：搜索 1 轮），可再跑', () async {
      await prepareRoot(<String>['全源出错']);
      final id = await addEntry(name: '全源出错', covered: false);
      var rounds = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          rounds++;
          return const Res<List<BaseComic>>.error('都挂了');
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.failed);
      expect(rounds, 4, reason: '4 个候选源各搜 1 次，不自动重试');
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.uncovered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.failed);
      expect(entry.attemptCount, 1);
    });

    test('有源成功但均未达阈值 → noMatch（不猜）', () async {
      await prepareRoot(<String>['未达阈值作品']);
      final id = await addEntry(name: '未达阈值作品', covered: false);
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '完全不同的名字', id: 'nope'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.noMatch);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.uncovered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.noMatch);
      expect(entry.matchedSourceKey, isNull);
    });

    test('按候选源顺序采纳第一个命中（jm 先命中，即使 ehentai 分更高也取 jm）', () async {
      await prepareRoot(<String>['顺序优先作品']);
      final id = await addEntry(name: '顺序优先作品', covered: false);
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '顺序优先作品', id: '111'),
            ]);
          }
          if (sourceKey == 'ehentai') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(
                title: '顺序优先作品',
                id: 'https://e-hentai.org/g/222333/abcdef1234/',
              ),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async => _okDetail(_detail(
          sourceKey: sourceKey,
          target: target,
          id: target,
          title: '顺序优先作品',
        )),
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.matchedSourceKey, 'jm');
      expect(entry.matchedTarget, '111');
    });

    test('英文标题：ehentai / nhentai 候选在前 → 采纳 ehentai', () async {
      await prepareRoot(<String>['English Title']);
      final id = await addEntry(name: 'English Title', covered: false);
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'ehentai') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(
                title: 'English Title',
                id: 'https://e-hentai.org/g/222333/abcdef1234/',
              ),
            ]);
          }
          if (sourceKey == 'picacg') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: 'English Title', id: 'pc-1'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async => _okDetail(_detail(
          sourceKey: 'ehentai',
          target: target,
          id: '222333',
          title: 'English Title',
        )),
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.matchedSourceKey, 'ehentai');
      expect(entry.matchedTarget, 'https://e-hentai.org/g/222333/abcdef1234/');
    });

    test('搜索命中后详情失败（invalidTarget）→ 落错误、不改档、不重试', () async {
      await prepareRoot(<String>['详情坏目标']);
      final id = await addEntry(name: '详情坏目标', covered: false);
      var detailCalls = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '详情坏目标', id: '830'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          detailCalls++;
          return _failure(OnlineComicDetailFailureKind.invalidTarget);
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.invalidTarget);
      expect(detailCalls, 1);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.uncovered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.invalidTarget);
      expect(entry.attemptCount, 1);
    });
  });

  group('覆盖档详情失败 → 标题反搜兜底（124.13 / 124.19：只用对应源）', () {
    // 用户 12-26 真机目录名：覆盖线索的 target（401354）在站点已删，JS 源
    // `loadInfo` 抛 TypeError「cannot read property 'text' of null」；去噪后
    // 作品名是 `たんプリまんが`，同一作品在对应源仍可搜到。
    // 124.19 用户澄清「不是，只使用对应的源啊，指定源什么的，手动匹配就行了」：
    // 兜底搜索只走该条目的 detailSourceKey（内置小写或 custom_js_<key>），
    // 不再并发搜内置 4 源；对应源搜不到 → 保留原失败，交手动指定。
    const realTitle =
        '[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化](2)';
    const cleanedTitle = 'たんプリまんが';

    test('覆盖档详情失败 → 去噪标题在对应源（jm）反搜命中 → 候选详情 → matched（via auto + similarity）并写回',
        () async {
      await prepareRoot(<String>[realTitle]);
      final id = await addEntry(
        name: realTitle,
        covered: true,
        sourceKey: 'jm',
        comicId: '401354',
      );
      final searchCalls = <String>[];
      final detailCalls = <String>[];
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls.add('$sourceKey|$keyword');
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(
                title: '[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化]',
                id: '9001',
              ),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          detailCalls.add('$sourceKey|$target');
          if (target == '401354') {
            return _failure(
              OnlineComicDetailFailureKind.failed,
              message: '作品不存在或已删除',
            );
          }
          return _okDetail(_detail(
            sourceKey: 'jm',
            target: '9001',
            id: '9001',
            title: cleanedTitle,
          ));
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      expect(result.errorMessage, isNull);
      // 覆盖档详情：首次 + 调度器重试 2 次；随后候选详情 1 次。
      expect(detailCalls, <String>[
        'jm|401354',
        'jm|401354',
        'jm|401354',
        'jm|9001',
      ]);
      // 日文标题（含假名）：124.19 起兜底只搜对应源 jm，不并发内置 4 源（日文序
      // 本来会让 picacg 先命中 / 竞争，这里必须只剩 jm 一次）。
      expect(searchCalls, <String>['jm|$cleanedTitle'],
          reason: '反搜只走对应源，且必须用去噪后的标题');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.auto);
      expect(entry.similarity, 1.0);
      expect(entry.matchedSourceKey, 'jm');
      expect(entry.matchedTarget, '9001');
      expect(entry.matchedComicId, '9001');
      expect(entry.attemptCount, 4, reason: '覆盖详情 3 次失败 + 候选详情 1 次成功');
      expect(entry.lastErrorKind, isNull);
      expect(entry.matchedMeta?.title, cleanedTitle);

      final json = readDownloadJson(id);
      expect(json['sourceKey'], 'jm');
      expect(json['comicId'], '9001');
      expect(json['name'], realTitle, reason: 'name 仍是目录名');
      final counts = await store.counts(rootPath: root);
      expect(counts[VeneraMatchState.matched], 1);
      expect(counts[VeneraMatchState.covered], 0);
    });

    test('对应源搜索也未命中（候选低于阈值）→ 返回原详情失败，不改原错误/计数/档位',
        () async {
      await prepareRoot(<String>['不存在的覆盖作品']);
      final id = await addEntry(
        name: '不存在的覆盖作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '401354',
      );
      var searchCalls = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls++;
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '完全无关的另一部作品', id: '777'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          return _failure(
            OnlineComicDetailFailureKind.failed,
            message: '您要訪問的漫畫不存在！',
          );
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.failed, reason: '不能降级成 noMatch');
      expect(result.errorMessage, '您要訪問的漫畫不存在！');
      expect(searchCalls, 1, reason: '确实尝试了反搜，但只尝试对应源 jm 一次');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.failed);
      expect(entry.lastErrorMessage, '您要訪問的漫畫不存在！');
      expect(entry.attemptCount, 3, reason: '兜底搜索未命中不得覆盖原错误 / 不得多计尝试');
      expect(entry.matchedSourceKey, isNull);
      expect(entry.matchVia, isNull);
    });

    test('对应源搜索命中但候选详情失败 → 返回候选的真实失败分类，不吞成 noMatch', () async {
      await prepareRoot(<String>['候选详情也坏']);
      final id = await addEntry(
        name: '候选详情也坏',
        covered: true,
        sourceKey: 'jm',
        comicId: '401354',
      );
      var detailCalls = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '候选详情也坏', id: '830'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          detailCalls++;
          if (target == '401354') {
            return _failure(
              OnlineComicDetailFailureKind.failed,
              message: '作品不存在',
            );
          }
          return _failure(OnlineComicDetailFailureKind.invalidTarget);
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(detailCalls, 4, reason: '覆盖详情 3 次 + 候选详情 1 次（invalidTarget 不重试）');
      expect(result.outcome, VeneraMatchOutcome.invalidTarget);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.invalidTarget);
      expect(entry.attemptCount, 4);
      expect(entry.matchVia, isNull);
    });

    test('非 failed 分类不兜底：unsupportedDetail / invalidTarget 不触发搜索', () async {
      await prepareRoot(<String>['详情不支持', '坏标识']);
      final unsupportedId = await addEntry(
        name: '详情不支持',
        covered: true,
        sourceKey: 'jm',
        comicId: '11',
      );
      final invalidId = await addEntry(
        name: '坏标识',
        covered: true,
        sourceKey: 'picacg',
        comicId: 'abc',
      );
      var searchCalls = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls++;
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          if (target == '11') {
            return _failure(OnlineComicDetailFailureKind.unsupportedDetail);
          }
          return _failure(OnlineComicDetailFailureKind.invalidTarget);
        },
      );

      final r1 = await r.matchEntry(rootPath: root, entryId: unsupportedId);
      expect(r1.outcome, VeneraMatchOutcome.unsupportedDetail);
      final r2 = await r.matchEntry(rootPath: root, entryId: invalidId);
      expect(r2.outcome, VeneraMatchOutcome.invalidTarget);
      expect(searchCalls, 0, reason: '源不支持详情 / target 非法都不是「线索失效」，不反搜');
      expect(
        (await store.entry(rootPath: root, entryId: unsupportedId))!.attemptCount,
        1,
      );
      expect(
        (await store.entry(rootPath: root, entryId: invalidId))!.attemptCount,
        1,
      );
    });

    test('批量 covered 扫描：失败的覆盖档走兜底命中，正常覆盖档仍 direct covered', () async {
      await prepareRoot(<String>['批量兜底作品', '批量正常覆盖']);
      final fallbackId = await addEntry(
        name: '批量兜底作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '501',
      );
      final okId = await addEntry(
        name: '批量正常覆盖',
        covered: true,
        sourceKey: 'jm',
        comicId: '502',
      );
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm' && keyword == '批量兜底作品') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '批量兜底作品', id: '9501'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          if (target == '501') {
            return _failure(
              OnlineComicDetailFailureKind.failed,
              message: '作品不存在',
            );
          }
          return _okDetail(_detail(
            sourceKey: sourceKey,
            target: target,
            id: target,
            title: target,
          ));
        },
      );

      final report = await r.runBatch(
        rootPath: root,
        scope: VeneraMatchBatchScope.covered,
      );
      expect(report.total, 2);
      expect(report.success, 2);
      expect(report.failed, 0);
      expect(report.notFound, 0);
      expect(report.cancelled, 0);
      final hit = (await store.entry(rootPath: root, entryId: fallbackId))!;
      expect(hit.state, VeneraMatchState.matched);
      expect(hit.matchVia, VeneraMatchVia.auto);
      expect(hit.matchedTarget, '9501');
      expect(hit.similarity, 1.0);
      final normal = (await store.entry(rootPath: root, entryId: okId))!;
      expect(normal.state, VeneraMatchState.matched);
      expect(normal.matchVia, VeneraMatchVia.covered);
      expect(normal.matchedTarget, '502');
      expect(r.isRunning, isFalse);
    });

    test('批量 allUnmatched：覆盖档兜底与未覆盖档搜索同批完成（同源 lane 不死锁）', () async {
      await prepareRoot(<String>['混合覆盖兜底', '混合未覆盖']);
      final coveredId = await addEntry(
        name: '混合覆盖兜底',
        covered: true,
        sourceKey: 'jm',
        comicId: '601',
      );
      final uncoveredId = await addEntry(name: '混合未覆盖', covered: false);
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          // 124.19：覆盖档兜底只搜对应源 jm；未覆盖档仍按内置 4 源搜，picacg 命中。
          // 两条 entry 都会在 jm lane 上排队（覆盖档兜底搜 jm + 未覆盖档的 jm 候选），
          // 用于验证「同源 lane 不嵌套等待」。
          if (sourceKey == 'jm' && keyword == '混合覆盖兜底') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '混合覆盖兜底', id: '9601'),
            ]);
          }
          if (sourceKey == 'picacg' && keyword == '混合未覆盖') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '混合未覆盖', id: '9602'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          if (target == '601') {
            return _failure(
              OnlineComicDetailFailureKind.failed,
              message: '作品不存在',
            );
          }
          return _okDetail(_detail(
            sourceKey: sourceKey,
            target: target,
            id: target,
            title: target,
          ));
        },
      );

      final report = await r.runBatch(rootPath: root);
      expect(report.total, 2);
      expect(report.success, 2, reason: '覆盖档兜底 + 未覆盖档搜索都成功，且无同源 lane 死锁');
      expect(report.failed, 0);
      final coveredEntry = (await store.entry(rootPath: root, entryId: coveredId))!;
      expect(coveredEntry.state, VeneraMatchState.matched);
      expect(coveredEntry.matchVia, VeneraMatchVia.auto);
      expect(coveredEntry.matchedTarget, '9601');
      final uncoveredEntry =
          (await store.entry(rootPath: root, entryId: uncoveredId))!;
      expect(uncoveredEntry.state, VeneraMatchState.matched);
      expect(uncoveredEntry.matchVia, VeneraMatchVia.auto);
      expect(uncoveredEntry.matchedTarget, '9602');
    });

    test('兜底搜索期间取消 → cancelled，保留首次详情失败记录（可重试）', () async {
      await prepareRoot(<String>['撤销作品']);
      final id = await addEntry(
        name: '撤销作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '701',
      );
      var cancelCalled = false;
      late VeneraMatchRunner r;
      r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (!cancelCalled) {
            cancelCalled = true;
            r.cancel();
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async => _failure(
          OnlineComicDetailFailureKind.failed,
          message: '作品不存在',
        ),
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.cancelled);
      expect(cancelCalled, isTrue, reason: '确实进入了兜底搜索');
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.failed);
      expect(entry.lastErrorMessage, '作品不存在');
      expect(entry.attemptCount, 3);
      expect(r.isCancelled, isFalse, reason: '运行结束后标志复位');
      expect(r.isRunning, isFalse);
    });

    test('rematchEntry：重新匹配时详情已删 → 同样反搜兜底，且强制不走详情缓存', () async {
      await prepareRoot(<String>['重匹配兜底']);
      final id = await addEntry(
        name: '重匹配兜底',
        covered: true,
        sourceKey: 'jm',
        comicId: '8801',
      );
      var oldDeleted = false;
      var detailCalls = 0;
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '重匹配兜底', id: '8802'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          detailCalls++;
          if (target == '8801') {
            if (!oldDeleted) {
              return _okDetail(_detail(
                sourceKey: 'jm',
                target: '8801',
                id: '8801',
                title: '重匹配兜底',
              ));
            }
            return _failure(
              OnlineComicDetailFailureKind.failed,
              message: '作品不存在',
            );
          }
          return _okDetail(_detail(
            sourceKey: 'jm',
            target: '8802',
            id: '8802',
            title: '重匹配兜底',
          ));
        },
      );

      final first = await r.matchEntry(rootPath: root, entryId: id);
      expect(first.outcome, VeneraMatchOutcome.success);
      expect(detailCalls, 1);
      expect(
        (await store.entry(rootPath: root, entryId: id))!.matchVia,
        VeneraMatchVia.covered,
      );

      // 旧 target 的详情已有 5 分钟缓存；rematch 强制 useCache:false，
      // 必须重新请求并失败（3 次），再反搜命中新候选（候选详情 1 次）。
      oldDeleted = true;
      final second = await r.rematchEntry(rootPath: root, entryId: id);
      expect(second.outcome, VeneraMatchOutcome.success);
      expect(detailCalls, 5, reason: '首次 1 + 重匹配覆盖详情 3 + 候选详情 1');
      final rematched = (await store.entry(rootPath: root, entryId: id))!;
      expect(rematched.state, VeneraMatchState.matched);
      expect(rematched.matchVia, VeneraMatchVia.auto);
      expect(rematched.matchedTarget, '8802');
      expect(rematched.similarity, 1.0);
      expect(rematched.attemptCount, 4, reason: 'reset 清零后：覆盖失败 3 次 + 候选详情 1 次');
    });

    test('JS 对应源（custom_js_wnacg）详情失败 → 只搜该 JS 源 → 命中 → matched（via auto）',
        () async {
      await prepareRoot(<String>[realTitle]);
      final id = await addEntry(
        name: realTitle,
        covered: true,
        // venera 旧口径 custom_<key> 归一为 detailSourceKey = custom_js_wnacg。
        sourceKey: 'custom_wnacg',
        comicId: '401354',
      );
      const jsSource = 'custom_js_wnacg';
      const oldTarget = 'js:custom_js_wnacg:401354';
      const candidateTarget = 'js:custom_js_wnacg:8801';
      final searchCalls = <String>[];
      final detailCalls = <String>[];
      final r = makeRunner(
        jsSourceInstalled: (key) => key == jsSource,
        // 可用性只对对应 JS 源成立：即使内置 4 源可用，也不得被兜底带上。
        searchSourceUsable: (key) => key == jsSource,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls.add('$sourceKey|$keyword');
          if (sourceKey == jsSource) {
            return const Res<List<BaseComic>>(<BaseComic>[
              _FakeComic(
                title: '[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化]',
                id: '8801',
              ),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          detailCalls.add('$sourceKey|$target');
          if (target == oldTarget) {
            return _failure(
              OnlineComicDetailFailureKind.failed,
              message: "TypeError: cannot read property 'text' of null",
            );
          }
          return _okDetail(_detail(
            sourceKey: jsSource,
            target: candidateTarget,
            id: '8801',
            title: cleanedTitle,
          ));
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      expect(searchCalls, <String>['$jsSource|$cleanedTitle'],
          reason: '只用对应 JS 源反搜，不夹带内置 4 源');
      expect(detailCalls, <String>[
        '$jsSource|$oldTarget',
        '$jsSource|$oldTarget',
        '$jsSource|$oldTarget',
        '$jsSource|$candidateTarget',
      ], reason: '对应 JS 源详情 3 次失败（首次 + 重试 2 次）+ 候选详情 1 次成功');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.auto);
      expect(entry.similarity, 1.0);
      expect(entry.matchedSourceKey, jsSource);
      expect(entry.matchedTarget, candidateTarget);
      expect(entry.matchedComicId, '8801');
      expect(entry.attemptCount, 4);
      expect(entry.lastErrorKind, isNull);
      expect(entry.matchedMeta?.title, cleanedTitle);
    });

    test('JS 对应源（custom_js_wnacg）反搜无结果 / 低于阈值 → 保留原详情失败，交手动指定',
        () async {
      await prepareRoot(<String>[realTitle]);
      final id = await addEntry(
        name: realTitle,
        covered: true,
        sourceKey: 'custom_wnacg',
        comicId: '401354',
      );
      const jsSource = 'custom_js_wnacg';
      final searchCalls = <String>[];
      var detailCalls = 0;
      final r = makeRunner(
        jsSourceInstalled: (key) => key == jsSource,
        searchSourceUsable: (key) => key == jsSource,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls.add('$sourceKey|$keyword');
          if (sourceKey == jsSource) {
            return const Res<List<BaseComic>>(<BaseComic>[
              _FakeComic(title: '完全无关的另一部作品', id: '777'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          detailCalls++;
          return _failure(
            OnlineComicDetailFailureKind.failed,
            message: "TypeError: cannot read property 'text' of null",
          );
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.failed, reason: '不能降级成 noMatch');
      expect(result.errorMessage, "TypeError: cannot read property 'text' of null");
      expect(searchCalls, <String>['$jsSource|$cleanedTitle'],
          reason: '只搜对应 JS 源一次，不夹带内置 4 源');
      expect(detailCalls, 3, reason: '只有原详情重试 3 次，没有候选详情');

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.failed);
      expect(entry.lastErrorMessage, "TypeError: cannot read property 'text' of null");
      expect(entry.attemptCount, 3, reason: '兜底搜索未命中不得覆盖原错误 / 不得多计尝试');
      expect(entry.matchedSourceKey, isNull);
      expect(entry.matchVia, isNull);
    });

    test('对应源不可搜（usable 不通过）→ 不发起搜索，不退回内置 4 源，保留原详情失败',
        () async {
      await prepareRoot(<String>['对应源不可搜作品']);
      final id = await addEntry(
        name: '对应源不可搜作品',
        covered: true,
        sourceKey: 'custom_wnacg',
        comicId: '401354',
      );
      var searchCalls = 0;
      final r = makeRunner(
        jsSourceInstalled: (key) => key == 'custom_js_wnacg',
        searchSourceUsable: (_) => false,
        searchFetcher: (sourceKey, keyword) async {
          searchCalls++;
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async => _failure(
          OnlineComicDetailFailureKind.failed,
          message: '对应源不可用场景的原失败',
        ),
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.failed);
      expect(result.errorMessage, '对应源不可用场景的原失败');
      expect(searchCalls, 0, reason: '对应源不可用就不搜，不退回内置 4 源');
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.failed);
      expect(entry.lastErrorMessage, '对应源不可用场景的原失败');
      expect(entry.attemptCount, 3);
    });

    test('124.20 全量打分：多个候选短词分并列 1.0 时，用去 (2) 的整串标题选出真正同一作品',
        () async {
      await prepareRoot(<String>[realTitle]);
      final id = await addEntry(
        name: realTitle,
        covered: true,
        sourceKey: 'custom_wnacg',
        comicId: '401354',
      );
      const jsSource = 'custom_js_wnacg';
      const oldTarget = 'js:custom_js_wnacg:401354';
      const candidateTarget = 'js:custom_js_wnacg:8801';
      final r = makeRunner(
        jsSourceInstalled: (key) => key == jsSource,
        searchSourceUsable: (key) => key == jsSource,
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == jsSource) {
            // 短词 `たんプリまんが` 搜出很多结果：错的在前（同样含该短词）、
            // 真正同一作品在后。短词分两者都 1.0 → 会选错（先出现的）；
            // 全量分正确候选 1.0、错的 0.52 → 选对。
            return const Res<List<BaseComic>>(<BaseComic>[
              _FakeComic(
                title: '[別サークル] たんプリまんが (名探偵プリキュア!) [別組]',
                id: '9901',
              ),
              _FakeComic(
                title: '[たいらー] たんプリまんが (名探偵プリキュア!) [種付大叔個人漢化]',
                id: '8801',
              ),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          if (target == oldTarget) {
            return _failure(
              OnlineComicDetailFailureKind.failed,
              message: "TypeError: cannot read property 'text' of null",
            );
          }
          return _okDetail(_detail(
            sourceKey: jsSource,
            target: candidateTarget,
            id: '8801',
            title: cleanedTitle,
          ));
        },
      );

      final result = await r.matchEntry(rootPath: root, entryId: id);
      expect(result.outcome, VeneraMatchOutcome.success);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchedComicId, '8801', reason: '全量分选对（错候选在前也不取）');
      expect(entry.similarity, 1.0);
    });
  });

  group('批量调度（T7.4）', () {
    test('匹配全部未匹配：覆盖 + 未覆盖混合成功；摘要与进度计数', () async {
      await prepareRoot(<String>['批量覆盖A', '批量覆盖B', '批量搜索']);
      final idA = await addEntry(
        name: '批量覆盖A',
        covered: true,
        sourceKey: 'jm',
        comicId: '201',
      );
      final idB = await addEntry(
        name: '批量覆盖B',
        covered: true,
        sourceKey: 'picacg',
        comicId: '202',
      );
      final idC = await addEntry(name: '批量搜索', covered: false);

      final r = makeRunner(
        searchSourceUsable: (_) => true,
        detailFetcher: (sourceKey, target) async => _okDetail(_detail(
          sourceKey: sourceKey,
          target: target,
          id: target,
          title: '批量',
        )),
        searchFetcher: (sourceKey, keyword) async {
          if (sourceKey == 'jm') {
            return Res<List<BaseComic>>(<BaseComic>[
              const _FakeComic(title: '批量搜索', id: '555'),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
      );

      final progress = <VeneraMatchProgress>[];
      final report = await r.runBatch(
        rootPath: root,
        scope: VeneraMatchBatchScope.allUnmatched,
        onProgress: progress.add,
      );
      expect(report.total, 3);
      expect(report.success, 3);
      expect(report.notFound, 0);
      expect(report.unsupported, 0);
      expect(report.failed, 0);
      expect(report.cancelled, 0);
      expect(report.completed, 3);
      expect(report.summary, '成功 3 / 未找到 0 / 不支持 0 / 失败 0 / 取消 0');
      expect(progress, isNotEmpty);
      expect(progress.last.completed, 3);
      expect(progress.last.total, 3);
      expect(progress.any((e) => e.stage == VeneraMatchStage.searching), isTrue);
      expect(
        progress.any((e) => e.stage == VeneraMatchStage.fetchingDetails),
        isTrue,
      );

      for (final id in <String>[idA, idB, idC]) {
        final entry = (await store.entry(rootPath: root, entryId: id))!;
        expect(entry.state, VeneraMatchState.matched);
      }
      final counts = await store.counts(rootPath: root);
      expect(counts[VeneraMatchState.matched], 3);
      expect(r.isRunning, isFalse);
    });

    test('同源串行、不同源并发（采样）', () async {
      await prepareRoot(<String>['并发A', '并发B', '并发C']);
      final idA = await addEntry(
        name: '并发A',
        covered: true,
        sourceKey: 'jm',
        comicId: '301',
      );
      final idB = await addEntry(
        name: '并发B',
        covered: true,
        sourceKey: 'jm',
        comicId: '302',
      );
      final idC = await addEntry(
        name: '并发C',
        covered: true,
        sourceKey: 'picacg',
        comicId: '303',
      );

      final activeBySource = <String, int>{};
      final maxBySource = <String, int>{};
      var activeTotal = 0;
      var maxTotal = 0;
      final r = makeRunner(
        maxConcurrentSources: 3,
        detailFetcher: (sourceKey, target) async {
          activeTotal++;
          if (activeTotal > maxTotal) maxTotal = activeTotal;
          final active = (activeBySource[sourceKey] ?? 0) + 1;
          activeBySource[sourceKey] = active;
          if (active > (maxBySource[sourceKey] ?? 0)) {
            maxBySource[sourceKey] = active;
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          activeBySource[sourceKey] = (activeBySource[sourceKey] ?? 1) - 1;
          activeTotal--;
          return _okDetail(_detail(
            sourceKey: sourceKey,
            target: target,
            id: target,
            title: '并发',
          ));
        },
      );

      final report = await r.runBatch(
        rootPath: root,
        scope: VeneraMatchBatchScope.allUnmatched,
      );
      expect(report.success, 3);
      expect(maxBySource['jm'], 1, reason: '同源串行（并发 1）');
      expect(maxBySource['picacg'], 1);
      expect(maxTotal, greaterThanOrEqualTo(2), reason: '不同源并发（D12）');
      for (final id in <String>[idA, idB, idC]) {
        expect((await store.entry(rootPath: root, entryId: id))!.state,
            VeneraMatchState.matched);
      }
    });

    test('批量 failed 重试 2 次（每次尝试 +1，共 3 次）', () async {
      await prepareRoot(<String>['批量失败']);
      final id = await addEntry(
        name: '批量失败',
        covered: true,
        sourceKey: 'jm',
        comicId: '401',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _failure(OnlineComicDetailFailureKind.failed, message: '超时');
      });

      final report = await r.runBatch(rootPath: root);
      expect(report.total, 1);
      expect(report.failed, 1);
      expect(calls, 3);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.attemptCount, 3);
      expect(entry.lastErrorKind, VeneraMatchOutcome.failed);
    });

    test('取消：进行中完成写库、未开始保持原档；可续跑补齐', () async {
      await prepareRoot(<String>['取消A', '取消B', '取消C', '取消D']);
      final ids = <String>[];
      for (var i = 0; i < 4; i++) {
        final name = <String>['取消A', '取消B', '取消C', '取消D'][i];
        ids.add(await addEntry(
          name: name,
          covered: true,
          sourceKey: 'jm',
          comicId: '50$i',
        ));
      }

      final gate = Completer<void>();
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        if (target == '500') {
          await gate.future;
        }
        return _okDetail(_detail(
          sourceKey: sourceKey,
          target: target,
          id: target,
          title: '取消',
        ));
      });

      final running = r.runBatch(rootPath: root);
      // 等第一个任务进入 fetcher 并挂起（同源串行 → 其余 3 条还在排队）。
      for (var i = 0; i < 200 && calls < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(calls, 1);
      expect(r.isRunning, isTrue);
      r.cancel();
      gate.complete();
      final report = await running;
      expect(report.cancelledByUser, isTrue);
      expect(report.success, 1);
      expect(report.cancelled, 3);
      expect(report.total, 4);

      // 第一个（进行中）完成并写库；其余未开始保持 covered、没有尝试记录。
      expect((await store.entry(rootPath: root, entryId: ids[0]))!.state,
          VeneraMatchState.matched);
      for (final id in ids.skip(1)) {
        final entry = (await store.entry(rootPath: root, entryId: id))!;
        expect(entry.state, VeneraMatchState.covered);
        expect(entry.attemptCount, 0, reason: '取消不写错误、不计尝试');
        expect(entry.lastErrorKind, isNull);
      }

      // 续跑：再点一次，只处理剩余 3 条。
      var resumedCalls = 0;
      final r2 = makeRunner(detailFetcher: (sourceKey, target) async {
        resumedCalls++;
        return _okDetail(_detail(
          sourceKey: sourceKey,
          target: target,
          id: target,
          title: '续跑',
        ));
      });
      final resumed = await r2.runBatch(rootPath: root);
      expect(resumed.total, 3);
      expect(resumed.success, 3);
      expect(resumedCalls, 3);
      expect((await store.counts(rootPath: root))[VeneraMatchState.matched], 4);
    });

    test('retryFailed 只重试 failed / writeFailed；noMatch 等不重跑', () async {
      await prepareRoot(<String>['重试A', '重试B', '重试C']);
      final idA = await addEntry(name: '重试A', covered: false);
      final idB = await addEntry(
        name: '重试B',
        covered: true,
        sourceKey: 'jm',
        comicId: '601',
      );
      final idC = await addEntry(
        name: '重试C',
        covered: true,
        sourceKey: 'jm',
        comicId: '602',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: idA,
        outcome: VeneraMatchOutcome.noMatch,
        message: '未找到',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: idB,
        outcome: VeneraMatchOutcome.failed,
        message: '超时',
      );
      await store.recordFailure(
        rootPath: root,
        entryId: idC,
        outcome: VeneraMatchOutcome.writeFailed,
        message: '锁',
      );

      final detailCalls = <String>[];
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        detailCalls.add(target);
        return _okDetail(_detail(
          sourceKey: sourceKey,
          target: target,
          id: target,
          title: '重试',
        ));
      });

      final report = await r.runBatch(
        rootPath: root,
        scope: VeneraMatchBatchScope.retryFailed,
      );
      expect(report.total, 2);
      expect(report.success, 2);
      expect(detailCalls.toSet(), <String>{'601', '602'});
      expect((await store.entry(rootPath: root, entryId: idA))!.state,
          VeneraMatchState.uncovered);
      expect((await store.entry(rootPath: root, entryId: idB))!.state,
          VeneraMatchState.matched);
      expect((await store.entry(rootPath: root, entryId: idC))!.state,
          VeneraMatchState.matched);
    });

    test('运行中重复触发被拦截（StateError）；结束后可再次运行', () async {
      await prepareRoot(<String>['重入A']);
      final id = await addEntry(
        name: '重入A',
        covered: true,
        sourceKey: 'jm',
        comicId: '701',
      );
      final gate = Completer<void>();
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        await gate.future;
        return _okDetail(_detail(sourceKey: sourceKey, target: target, id: target));
      });

      final running = r.runBatch(rootPath: root);
      for (var i = 0; i < 200 && calls < 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(r.isRunning, isTrue);
      await expectLater(r.runBatch(rootPath: root), throwsStateError);
      await expectLater(
        r.matchEntry(rootPath: root, entryId: id),
        throwsStateError,
      );
      gate.complete();
      final report = await running;
      expect(report.success, 1);
      expect(r.isRunning, isFalse);
    });

    test('两阶段：所有搜索完成后再提交详情；同源 lane 不嵌套等待（不会死锁）', () async {
      await prepareRoot(<String>['阶段搜索甲', '阶段搜索乙']);
      final idA = await addEntry(name: '阶段搜索甲', covered: false);
      final idB = await addEntry(name: '阶段搜索乙', covered: false);

      final events = <String>[];
      final r = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          events.add('search-start:$sourceKey:$keyword');
          await Future<void>.delayed(const Duration(milliseconds: 10));
          events.add('search-end:$sourceKey:$keyword');
          if (sourceKey == 'jm') {
            final id = keyword == '阶段搜索甲' ? '9001' : '9002';
            return Res<List<BaseComic>>(<BaseComic>[
              _FakeComic(title: keyword, id: id),
            ]);
          }
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
        detailFetcher: (sourceKey, target) async {
          events.add('detail-start:$sourceKey:$target');
          await Future<void>.delayed(const Duration(milliseconds: 5));
          events.add('detail-end:$sourceKey:$target');
          return _okDetail(_detail(
            sourceKey: sourceKey,
            target: target,
            id: target,
            title: target,
          ));
        },
      );

      final report = await r.runBatch(rootPath: root);
      expect(report.total, 2);
      expect(report.success, 2);

      final firstDetail = events.indexWhere((e) => e.startsWith('detail-start:'));
      final lastSearchEnd = events.lastIndexWhere((e) => e.startsWith('search-end:'));
      expect(firstDetail, greaterThan(lastSearchEnd),
          reason: '阶段 2 的详情任务要在全部搜索完成（await 之后）才提交');
      expect(
        events.where((e) => e.startsWith('detail-start:')).length,
        2,
      );
      expect((await store.entry(rootPath: root, entryId: idA))!.matchedTarget,
          '9001');
      expect((await store.entry(rootPath: root, entryId: idB))!.matchedTarget,
          '9002');
    });

    test('无目标（无未匹配）→ 空报告、不发请求', () async {
      await prepareRoot(<String>['空跑']);
      final id = await addEntry(name: '空跑', covered: true, sourceKey: 'jm', comicId: '1');
      await store.markMatched(
        rootPath: root,
        entryId: id,
        matchedSourceKey: 'jm',
        matchedTarget: '1',
        matchedComicId: '1',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: '{}',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _okDetail(_detail());
      });
      final report = await r.runBatch(rootPath: root);
      expect(report.total, 0);
      expect(report.completed, 0);
      expect(calls, 0);
    });
  });

  group('手动指定 / 忽略 / 恢复 / 重新匹配（T7.5）', () {
    test('manualMatch 成功：via manual 持久化；自动批量不再处理它', () async {
      await prepareRoot(<String>['手动作品', '其他未覆盖']);
      final id = await addEntry(name: '手动作品', covered: false);
      final otherId = await addEntry(name: '其他未覆盖', covered: false);

      final fetcherCalls = <String>[];
      final r = makeRunner(
        detailFetcher: (sourceKey, target) async {
          fetcherCalls.add('$sourceKey|$target');
          return _okDetail(_detail(
            sourceKey: 'picacg',
            target: 'manual-1',
            id: 'manual-1',
            title: '手动作品',
          ));
        },
      );

      final result = await r.manualMatch(
        rootPath: root,
        entryId: id,
        sourceKey: 'picacg',
        target: 'manual-1',
      );
      expect(result.outcome, VeneraMatchOutcome.success);
      expect(fetcherCalls, <String>['picacg|manual-1']);

      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchVia, VeneraMatchVia.manual);
      expect(entry.matchedSourceKey, 'picacg');
      expect(entry.matchedTarget, 'manual-1');
      expect(entry.similarity, isNull);
      expect(entry.matchedMeta?.title, '手动作品');
      expect(readDownloadJson(id)['sourceKey'], 'picacg');

      // 自动批量只处理其他未覆盖，不会覆盖 manual 的结果。
      var batchCalls = 0;
      final r2 = makeRunner(
        searchSourceUsable: (_) => true,
        searchFetcher: (sourceKey, keyword) async {
          batchCalls++;
          return const Res<List<BaseComic>>(<BaseComic>[]);
        },
      );
      final report = await r2.runBatch(
        rootPath: root,
        scope: VeneraMatchBatchScope.uncovered,
      );
      expect(report.total, 1, reason: 'manual 已 matched，不在批量范围');
      final afterManual = (await store.entry(rootPath: root, entryId: id))!;
      expect(afterManual.matchVia, VeneraMatchVia.manual);
      expect(afterManual.matchedTarget, 'manual-1');
      expect((await store.entry(rootPath: root, entryId: otherId))!.state,
          VeneraMatchState.uncovered);
    });

    test('manualMatch 非法 target → invalidTarget，不改 state、不重试', () async {
      await prepareRoot(<String>['手动坏目标']);
      final id = await addEntry(
        name: '手动坏目标',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _okDetail(_detail());
      });

      final result = await r.manualMatch(
        rootPath: root,
        entryId: id,
        sourceKey: 'jm',
        target: 'not-a-number',
      );
      expect(result.outcome, VeneraMatchOutcome.invalidTarget);
      expect(calls, 0, reason: '统一详情入口在 fetcher 之前就判 invalidTarget');
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.invalidTarget);
      expect(entry.attemptCount, 1);
    });

    test('manualMatch 不支持来源（声明式 / 未知）→ unsupportedSource，不改 state', () async {
      await prepareRoot(<String>['手动坏来源']);
      final id = await addEntry(
        name: '手动坏来源',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _okDetail(_detail());
      });

      final result = await r.manualMatch(
        rootPath: root,
        entryId: id,
        sourceKey: 'declarative_xyz',
        target: '1',
      );
      expect(result.outcome, VeneraMatchOutcome.unsupportedSource);
      expect(calls, 0);
      final entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.lastErrorKind, VeneraMatchOutcome.unsupportedSource);
    });

    test('manualMatch 对已匹配行成功 → 覆盖为 manual；失败 → 原 matched 保持不变', () async {
      await prepareRoot(<String>['重指定作品']);
      final id = await addEntry(
        name: '重指定作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var mode = 'first';
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        if (mode == 'first') {
          return _okDetail(_detail(
            sourceKey: 'jm',
            target: '101',
            id: '101',
            title: '重指定作品',
          ));
        }
        if (mode == 'bad') {
          return _failure(OnlineComicDetailFailureKind.invalidTarget);
        }
        return _okDetail(_detail(
          sourceKey: 'picacg',
          target: 'new-1',
          id: 'new-1',
          title: '重指定作品',
        ));
      });

      expect(
        (await r.matchEntry(rootPath: root, entryId: id)).outcome,
        VeneraMatchOutcome.success,
      );
      mode = 'bad';
      final failed = await r.manualMatch(
        rootPath: root,
        entryId: id,
        sourceKey: 'picacg',
        target: 'new-1',
      );
      expect(failed.outcome, VeneraMatchOutcome.invalidTarget);
      final stillOld = (await store.entry(rootPath: root, entryId: id))!;
      expect(stillOld.state, VeneraMatchState.matched);
      expect(stillOld.matchVia, VeneraMatchVia.covered);
      expect(stillOld.matchedSourceKey, 'jm');
      expect(stillOld.matchedTarget, '101');

      mode = 'good';
      final replaced = await r.manualMatch(
        rootPath: root,
        entryId: id,
        sourceKey: 'picacg',
        target: 'new-1',
      );
      expect(replaced.outcome, VeneraMatchOutcome.success);
      final now = (await store.entry(rootPath: root, entryId: id))!;
      expect(now.state, VeneraMatchState.matched);
      expect(now.matchVia, VeneraMatchVia.manual);
      expect(now.matchedSourceKey, 'picacg');
      expect(now.matchedTarget, 'new-1');
    });

    test('ignored：不计三档、批量不处理；恢复回 baseline 档后可再匹配', () async {
      await prepareRoot(<String>['忽略作品']);
      final id = await addEntry(
        name: '忽略作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );

      expect(await runner.ignoreEntry(rootPath: root, entryId: id), isTrue);
      var entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.ignored);
      final counts = await store.counts(rootPath: root);
      expect(counts[VeneraMatchState.ignored], 1);
      expect(counts[VeneraMatchState.covered], 0);
      expect(counts[VeneraMatchState.matched], 0);

      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        return _okDetail(_detail());
      });
      final empty = await r.runBatch(rootPath: root);
      expect(empty.total, 0, reason: 'ignored 不在批量范围');
      expect(calls, 0);

      expect(await r.restoreIgnored(rootPath: root, entryId: id), isTrue);
      entry = (await store.entry(rootPath: root, entryId: id))!;
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.attemptCount, 0);
      expect(entry.lastErrorKind, isNull);

      final report = await r.runBatch(rootPath: root);
      expect(report.total, 1);
      expect(report.success, 1);
    });

    test('rematchEntry：重新执行并改写结果；失败则回 baseline 档 + 记录错误', () async {
      await prepareRoot(<String>['重匹配作品']);
      final id = await addEntry(
        name: '重匹配作品',
        covered: true,
        sourceKey: 'jm',
        comicId: '101',
      );
      var mode = 'ok';
      var calls = 0;
      final r = makeRunner(detailFetcher: (sourceKey, target) async {
        calls++;
        if (mode == 'bad') {
          return _failure(OnlineComicDetailFailureKind.invalidTarget);
        }
        return _okDetail(_detail(
          sourceKey: 'jm',
          target: '101',
          id: '101',
          title: '重匹配作品',
          tags: <String>['标签-$calls'],
        ));
      });

      await r.matchEntry(rootPath: root, entryId: id);
      final first = (await store.entry(rootPath: root, entryId: id))!;
      expect(first.matchedMeta?.tags, <String>['标签-1']);
      expect(first.attemptCount, 1);

      // 重新匹配：reset → 再执行一次 → 拿到新的详情（calls=2）。
      final second = await r.rematchEntry(rootPath: root, entryId: id);
      expect(second.outcome, VeneraMatchOutcome.success);
      final rematched = (await store.entry(rootPath: root, entryId: id))!;
      expect(rematched.state, VeneraMatchState.matched);
      expect(rematched.matchVia, VeneraMatchVia.covered);
      expect(rematched.matchedMeta?.tags, <String>['标签-2']);
      expect(rematched.attemptCount, 1, reason: 'reset 清零后本次成功尝试 +1');
      expect(calls, 2);

      // 失败：回 baseline 档（reset）→ 执行失败 → 停在 covered + 错误。
      mode = 'bad';
      final third = await r.rematchEntry(rootPath: root, entryId: id);
      expect(third.outcome, VeneraMatchOutcome.invalidTarget);
      final failed = (await store.entry(rootPath: root, entryId: id))!;
      expect(failed.state, VeneraMatchState.covered);
      expect(failed.matchedSourceKey, isNull);
      expect(failed.matchedMetaJson, isNull);
      expect(failed.lastErrorKind, VeneraMatchOutcome.invalidTarget);
      expect(failed.attemptCount, 1);
    });
  });
}
