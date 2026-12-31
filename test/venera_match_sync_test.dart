/// venera 匹配队列基线同步（89 §14.3.5 / §14.6 T6.3）的单测。
///
/// 覆盖：首次新增 / 基线不变保留 matched 与 ignored / 基线变化重置 /
/// 基线变化仍成立（canonical 相同）保留 / manual 保留 / 空 marks 护栏 /
/// 目录+download 都不在时删除 / marks 没有但实际存在时保留 / 幽灵 marks 不建行 /
/// 重导回放（含 replayFailed 后再试）/ 旧数据无可回放重置 / 指纹 / warm-up 保留
/// 收藏夹线索 / 换根隔离 / 根目录被删不删行（rootMissing）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/venera_import_marker.dart';
import 'package:picakeep/foundation/venera_import_matcher.dart';
import 'package:picakeep/foundation/venera_import_staging.dart';
import 'package:picakeep/foundation/venera_match_sync.dart';
import 'package:picakeep/foundation/venera_match_store.dart';
import 'package:picakeep/foundation/venera_match_writer.dart';
import 'package:picakeep/foundation/venera_unified_identity.dart';

/// 让回放必然失败的写回器（模拟 IO / 锁失败）。
class _FailingWriter extends VeneraMatchWriter {
  @override
  VeneraMatchDownloadWriteResult writeDownload({
    required String rootPath,
    required String entryId,
    required VeneraMatchDownloadWriteback writeback,
  }) {
    return const VeneraMatchDownloadWriteResult.failure(
      '模拟写回失败',
      retryable: true,
    );
  }
}

/// 模拟目录可访问，但列举中途失败。已经读到的一部分不能用于删除决策。
class _IncompleteDirectory extends Fake implements Directory {
  @override
  Future<bool> exists() async => true;

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    yield File('partial');
    throw const FileSystemException('目录读取中断');
  }
}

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

  const dirA = '作品甲';
  const dirB = '作品乙';
  /// 未覆盖 / 不归一目录的旧口径主键（`venera_<sha1>`）。
  final rawIdA = VeneraImportStaging.workIdForDirectory(dirA);
  final idB = VeneraImportStaging.workIdForDirectory(dirB);
  /// 作品甲 命中 jm 350234 且标题归一后完全一致 → T2 归一后的统一 id；
  /// `firstSync()`（有覆盖）用它作 entry_id，`firstSyncUncovered()` 用 [rawIdA]。
  final idA = unifiedDownloadIdFor('jm', '350234')!;

  late Directory workspace;
  late String root;
  late VeneraMatchStore store;
  late VeneraMatchWriter writer;
  late VeneraMatchSyncer syncer;
  var clock = 1700000000000;

  Map<String, VeneraMark> readMarks(String rootPath) {
    final db =
        sqlite3.open(p.join(rootPath, 'download.db'), mode: OpenMode.readOnly);
    try {
      final rows = db.select(
        'SELECT id, covered, source_key, comic_id, title '
        'FROM "${VeneraImportStaging.marksTable}"',
      );
      final result = <String, VeneraMark>{};
      for (final row in rows) {
        result[row['id'] as String] = VeneraMark(
          covered: (row['covered'] as int? ?? 0) != 0,
          sourceKey: row['source_key'] as String?,
          comicId: row['comic_id'] as String?,
          title: row['title'] as String?,
        );
      }
      return result;
    } finally {
      db.dispose();
    }
  }

  Map<String, dynamic> readDownloadJson(String rootPath, String entryId) {
    final db =
        sqlite3.open(p.join(rootPath, 'download.db'), mode: OpenMode.readOnly);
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

  void deleteDownloadRow(String rootPath, String entryId) {
    final db = sqlite3.open(p.join(rootPath, 'download.db'));
    try {
      db.execute('DELETE FROM download WHERE id = ?', <Object?>[entryId]);
    } finally {
      db.dispose();
    }
  }

  VeneraCoveredItem coveredA({
    String folder = '我的收藏',
    String target = '350234',
    int typeKey = 2,
  }) {
    return VeneraCoveredItem(
      sourceKey: 'jm',
      comicId: '350234',
      title: dirA,
      favoriteFolder: folder,
      favoriteTarget: target,
      favoriteType: typeKey,
      author: '作者A',
      tags: const <String>['标签1'],
      coverPath: 'https://example.com/cover.jpg',
      origin: veneraCoverageOriginFolder,
    );
  }

  Future<void> writeWorkDir(String name) async {
    await Directory(p.join(root, name)).create(recursive: true);
    await File(p.join(root, name, '1.jpg')).writeAsBytes(<int>[1, 2, 3]);
  }

  Future<Map<String, VeneraMark>> buildStaging({
    Map<String, VeneraCoveredItem> index = const <String, VeneraCoveredItem>{},
  }) async {
    await VeneraImportStaging.build(rootPath: root, coverageIndex: index);
    return readMarks(root);
  }

  const metaA = VeneraMatchMeta(
    title: '作品甲',
    author: '作者A',
    cover: 'https://example.com/c.jpg',
    tags: <String>['T1', 'T2'],
    uploader: '上传者',
    subTitle: '副标题',
    pageCount: 12,
    sourceName: '禁漫天堂',
  );

  /// 首次 staging + sync（甲 covered，乙 uncovered）。
  Future<Map<String, VeneraMark>> firstSync() async {
    await writeWorkDir(dirA);
    await writeWorkDir(dirB);
    final marks = await buildStaging(
      index: <String, VeneraCoveredItem>{dirA: coveredA()},
    );
    final result = await syncer.syncFromStaging(
      rootPath: root,
      coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
      marks: marks,
    );
    expect(result.status, VeneraMatchSyncStatus.synced);
    return marks;
  }

  /// 首次 staging + sync：两个目录都未覆盖（用于「未覆盖档匹配后重导」场景）。
  Future<Map<String, VeneraMark>> firstSyncUncovered() async {
    await writeWorkDir(dirA);
    await writeWorkDir(dirB);
    final marks = await buildStaging();
    final result = await syncer.syncFromStaging(rootPath: root, marks: marks);
    expect(result.status, VeneraMatchSyncStatus.synced);
    return marks;
  }

  setUp(() async {
    workspace =
        await Directory.systemTemp.createTemp('pk_venera_match_sync_');
    root = p.join(workspace.path, 'venera_root');
    await Directory(root).create(recursive: true);
    store = VeneraMatchStore(
      dbPath: p.join(workspace.path, 'data', VeneraMatchStore.fileName),
      now: () => DateTime.fromMillisecondsSinceEpoch(clock),
    );
    writer = VeneraMatchWriter();
    syncer = VeneraMatchSyncer(
      store: store,
      writer: writer,
      now: () => DateTime.fromMillisecondsSinceEpoch(clock + 1),
    );
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 句柄延迟释放；残留交给系统临时目录清理。
    }
  });

  group('首次同步', () {
    test('新增 covered / uncovered 行：基线、目录名、收藏夹线索、meta 指纹', () async {
      final marks = await firstSync();

      expect(marks.containsKey('jm350234'), isTrue,
          reason: 'T2 归一：标题完全一致命中 jm 350234 → marks / entry_id 用统一 id');
      expect(marks.containsKey(rawIdA), isFalse,
          reason: '归一后不再以 venera_<sha1> 为 entry_id');

      final rows = await store.listEntries(rootPath: root);
      expect(rows, hasLength(2));
      final a = rows.firstWhere((row) => row.entryId == idA);
      final b = rows.firstWhere((row) => row.entryId == idB);

      expect(a.directoryName, dirA);
      expect(a.state, VeneraMatchState.covered);
      expect(a.baselineCovered, isTrue);
      expect(a.baselineSourceKey, 'jm');
      expect(a.baselineComicId, '350234');
      expect(a.baselineTitle, dirA);
      expect(a.favoriteFolder, '我的收藏');
      expect(a.favoriteTarget, '350234');
      expect(a.favoriteType, 2);
      expect(a.attemptCount, 0);
      expect(a.matchedAt, isNull);

      expect(b.directoryName, dirB);
      expect(b.state, VeneraMatchState.uncovered);
      expect(b.baselineCovered, isFalse);
      expect(b.baselineSourceKey, isNull);
      expect(b.favoriteFolder, isNull);
      expect(b.hasFavoriteClue, isFalse);

      final counts = await store.counts(rootPath: root);
      expect(counts[VeneraMatchState.covered], 1);
      expect(counts[VeneraMatchState.uncovered], 1);
      expect(counts[VeneraMatchState.matched], 0);

      expect(await store.readMetaValue('last_sync_root'),
          normalizeVeneraMatchRoot(root));
      expect(await store.readMetaValue('last_sync_at'), '${clock + 1}');
      expect(await store.readMetaValue('marks_fingerprint'),
          veneraMarksFingerprint(marks));

      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
      );
      expect(result.added, 0, reason: '第二次同步幂等：无新增');
      expect(result.refreshed, 2);
      expect(result.removed, 0);
      expect(await store.totalCount(rootPath: root), 2);
    });

    test('目录名取 mark.title，空则回退 download.title', () async {
      // 注入 marks：title 为空；download 表里有目录名。
      final marks = <String, VeneraMark>{
        idA: const VeneraMark(covered: true, sourceKey: 'jm', comicId: '1'),
      };
      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
        liveEntryIds: <String>{idA},
        downloadTitles: <String, String>{idA: '下载表里的目录名'},
      );
      expect(result.added, 1);
      final row = (await store.entry(rootPath: root, entryId: idA))!;
      expect(row.directoryName, '下载表里的目录名');
      expect(row.baselineTitle, isNull);
    });
  });

  group('基线不变：保留状态', () {
    test('matched 保留（via/字段都在），只刷新；ignored 也保留', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: metaA.encode(),
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );
      await store.markIgnored(rootPath: root, entryId: idB);

      final before = (await store.entry(rootPath: root, entryId: idA))!;
      final result = await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
        marks: marks,
      );
      expect(result.status, VeneraMatchSyncStatus.synced);
      expect(result.reset, 0);
      expect(result.replayed, 1);
      expect(result.keptMatched, 1);
      expect(result.refreshed, 2);

      final after = (await store.entry(rootPath: root, entryId: idA))!;
      expect(after.state, VeneraMatchState.matched);
      expect(after.matchVia, VeneraMatchVia.covered);
      expect(after.matchedSourceKey, 'jm');
      expect(after.matchedTarget, '350234');
      expect(after.matchedMetaJson, metaA.encode());
      expect(after.matchedAt, before.matchedAt);
      expect(after.favoriteWriteState, VeneraFavoriteWriteState.updated);

      final ignored = (await store.entry(rootPath: root, entryId: idB))!;
      expect(ignored.state, VeneraMatchState.ignored);
      final counts = await store.counts(rootPath: root);
      expect(counts[VeneraMatchState.ignored], 1);
      expect(counts[VeneraMatchState.matched], 1);
      expect(counts[VeneraMatchState.covered], 0);
    });
  });

  group('基线变化', () {
    test('comicId 变了：自动匹配无法推出同一目标 → 重置回 baseline 档、清匹配字段', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: metaA.encode(),
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );

      final changedMarks = <String, VeneraMark>{
        ...marks,
        idA: const VeneraMark(
          covered: true,
          sourceKey: 'jm',
          comicId: '999999',
          title: '作品甲',
        ),
      };
      final result = await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
        marks: changedMarks,
      );
      expect(result.changed, greaterThanOrEqualTo(1));
      expect(result.reset, 1);
      expect(result.keptMatched, 0);

      final row = (await store.entry(rootPath: root, entryId: idA))!;
      expect(row.state, VeneraMatchState.covered);
      expect(row.baselineComicId, '999999');
      expect(row.matchedSourceKey, isNull);
      expect(row.matchedTarget, isNull);
      expect(row.matchedComicId, isNull);
      expect(row.matchVia, isNull);
      expect(row.similarity, isNull);
      expect(row.matchedMetaJson, isNull);
      expect(row.favoriteWriteState, isNull);
      expect(row.lastErrorKind, isNull);
      expect(row.matchedAt, isNull);
      expect(row.attemptCount, 0);
    });

    test('新 marks 变 uncovered：原 covered 的未匹配行切到 uncovered 档并清旧错误', () async {
      final marks = await firstSync();
      await store.recordFailure(
        rootPath: root,
        entryId: idA,
        outcome: VeneraMatchOutcome.failed,
        message: '旧基线下超时',
      );
      final changedMarks = <String, VeneraMark>{
        ...marks,
        idA: const VeneraMark(covered: false, title: '作品甲'),
      };
      await syncer.syncFromStaging(rootPath: root, marks: changedMarks);
      final row = (await store.entry(rootPath: root, entryId: idA))!;
      expect(row.state, VeneraMatchState.uncovered);
      expect(row.baselineCovered, isFalse);
      expect(row.lastErrorKind, isNull);
      expect(row.lastErrorMessage, isNull);
      expect(row.attemptCount, 0);
    });

    test('基线变化但同源且 canonical target 相同（comicId 写法变化）→ 保留 matched', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: metaA.encode(),
      );

      // comicId 从 '350234' 变成历史写法 'jm350234'（canonical 后仍是 350234）。
      final changedMarks = <String, VeneraMark>{
        ...marks,
        idA: const VeneraMark(
          covered: true,
          sourceKey: 'jm',
          comicId: 'jm350234',
          title: '作品甲',
        ),
      };
      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: changedMarks,
      );
      expect(result.changed, 1);
      expect(result.reset, 0);
      expect(result.keptMatched, 1);

      final row = (await store.entry(rootPath: root, entryId: idA))!;
      expect(row.state, VeneraMatchState.matched);
      expect(row.baselineComicId, 'jm350234');
      expect(row.matchedTarget, '350234');
      expect(row.matchVia, VeneraMatchVia.covered);
    });

    test('manual 匹配：基线变化也保留 matched（只更新 baseline）', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'picacg',
        matchedTarget: 'aaa',
        matchedComicId: 'aaa',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: const VeneraMatchMeta(title: '手动指定').encode(),
      );

      final changedMarks = <String, VeneraMark>{
        ...marks,
        idA: const VeneraMark(
          covered: true,
          sourceKey: 'jm',
          comicId: '999999',
          title: '作品甲',
        ),
      };
      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: changedMarks,
      );
      expect(result.reset, 0);
      expect(result.keptMatched, 1);

      final row = (await store.entry(rootPath: root, entryId: idA))!;
      expect(row.state, VeneraMatchState.matched);
      expect(row.matchVia, VeneraMatchVia.manual);
      expect(row.baselineComicId, '999999');
      expect(row.matchedSourceKey, 'picacg');
      expect(row.matchedTarget, 'aaa');
    });
  });

  group('空快照护栏与根缺失', () {
    test('marks 为空 → skippedEmpty：只读不删，行与状态保持', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: metaA.encode(),
      );
      final before = (await store.entry(rootPath: root, entryId: idA))!;
      final fingerprintBefore = await store.readMetaValue('marks_fingerprint');
      expect(fingerprintBefore, isNotNull);

      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: const <String, VeneraMark>{},
      );
      expect(result.status, VeneraMatchSyncStatus.skippedEmpty);
      expect(result.existingCount, 2);
      expect(await store.totalCount(rootPath: root), 2);
      final after = (await store.entry(rootPath: root, entryId: idA))!;
      expect(after.state, VeneraMatchState.matched);
      expect(after.matchedMetaJson, before.matchedMetaJson);
      // 护栏只读：不动 meta（指纹保持上次同步的值）。
      expect(await store.readMetaValue('marks_fingerprint'), fingerprintBefore);
      // 原 marks 参数（非空）仍可用于后续正常同步。
      expect(marks, isNotEmpty);
    });

    test('未配置暂存根 → noRoot', () async {
      final noRootSyncer = VeneraMatchSyncer(
        store: store,
        writer: writer,
        readRoot: () async => null,
      );
      final result = await noRootSyncer.syncFromStaging();
      expect(result.status, VeneraMatchSyncStatus.noRoot);
      expect(await store.totalCount(rootPath: root), 0);
    });

    test('根目录被删 → rootMissing：只读不删，页面可按空态展示', () async {
      await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: metaA.encode(),
      );
      // 只删暂存根（匹配库在 workspace/data 下，不受影响），模拟「用户删掉下载根」。
      await Directory(root).delete(recursive: true);

      final result = await syncer.syncFromStaging(rootPath: root);
      expect(result.status, VeneraMatchSyncStatus.rootMissing);
      expect(result.existingCount, 2);
      expect(await store.totalCount(rootPath: root), 2);
      final row = (await store.entry(rootPath: root, entryId: idA))!;
      expect(row.state, VeneraMatchState.matched);
    });
  });

  group('读取不完整时保护匹配记录', () {
    const marks = <String, VeneraMark>{
      'a': VeneraMark(covered: false, title: '甲'),
      'b': VeneraMark(covered: false, title: '乙'),
    };

    setUp(() async {
      await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
        liveEntryIds: marks.keys.toSet(),
      );
      await store.markIgnored(rootPath: root, entryId: 'b');
    });

    Future<void> checkUnchanged(VeneraMatchSyncResult result) async {
      expect(result.status, VeneraMatchSyncStatus.skippedUnreadable);
      expect(result.existingCount, 2);
      expect(result.removed, 0);
      expect(result.replayed, 0);
      expect(await store.totalCount(rootPath: root), 2);
      final b = await store.entry(rootPath: root, entryId: 'b');
      expect(b?.state, VeneraMatchState.ignored);
    }

    test('数据库缺失时不创建空库，保留本次快照以外的记录', () async {
      await checkUnchanged(await syncer.syncFromStaging(
        rootPath: root,
        marks: {'a': marks['a']!},
      ));
      expect(File(p.join(root, 'download.db')).existsSync(), isFalse);
    });

    test('数据库损坏时即使目录仍可列举也不清理', () async {
      await File(p.join(root, 'download.db')).writeAsString('invalid database');
      await checkUnchanged(await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
      ));
    });

    test('目录列举中断时不清理，完整读到空快照后仍能正常清理', () async {
      final db = sqlite3.open(p.join(root, 'download.db'));
      try {
        db.execute('CREATE TABLE download(id TEXT, title TEXT, directory TEXT)');
      } finally {
        db.dispose();
      }
      final parent = Zone.current;
      final interrupted = await IOOverrides.runZoned(
        () => syncer.syncFromStaging(rootPath: root, marks: marks),
        createDirectory: (path) => path == root
            ? _IncompleteDirectory()
            : parent.run(() => Directory(path)),
      );
      await checkUnchanged(interrupted);
      final complete = await syncer.syncFromStaging(rootPath: root, marks: marks);
      expect(complete.status, VeneraMatchSyncStatus.synced);
      expect(complete.removed, 2);
    });
  });

  group('与实际存在对账', () {
    test('目录 + download 行都不在 → 删行；marks 里残留的幽灵不建行', () async {
      final marks = await firstSync();
      // 删除 乙 的目录与 download 行，再重建 staging（marks 不含 乙）。
      await Directory(p.join(root, dirB)).delete(recursive: true);
      deleteDownloadRow(root, idB);
      final rebuilt = await buildStaging(
        index: <String, VeneraCoveredItem>{dirA: coveredA()},
      );
      expect(
        rebuilt.containsKey(idB),
        isTrue,
        reason: 'staging 是逐条 upsert 不删旧行：乙 的 mark 会残留成幽灵',
      );

      final result = await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
        marks: rebuilt,
      );
      expect(result.removed, 1);
      expect(await store.entry(rootPath: root, entryId: idB), isNull);
      expect(await store.totalCount(rootPath: root), 1);
      // 原 marks 中 乙 仍在：用它同步时 乙 是幽灵 mark（不在目录/download），
      // 也不会把行建回来。
      final ghostRun = await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
      );
      expect(ghostRun.added, 0);
      expect(ghostRun.removed, 0);
      expect(await store.entry(rootPath: root, entryId: idB), isNull);
      expect(await store.totalCount(rootPath: root), 1);
    });

    test('marks 没有但目录/download 还在 → 保留原行与原状态（不动 baseline）', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idB,
        matchedSourceKey: 'picacg',
        matchedTarget: 'b1',
        matchedComicId: 'b1',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: const VeneraMatchMeta(title: '乙').encode(),
      );
      final onlyA = <String, VeneraMark>{idA: marks[idA]!};
      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: onlyA,
      );
      expect(result.removed, 0);
      expect(await store.totalCount(rootPath: root), 2);
      final b = (await store.entry(rootPath: root, entryId: idB))!;
      expect(b.state, VeneraMatchState.matched);
      expect(b.baselineCovered, isFalse, reason: '不在 marks 里也不重写 baseline');
      expect(b.matchVia, VeneraMatchVia.manual);
      expect(result.keptMatched, 1);
    });

    test('注入 liveEntryIds：不在 live 且不在 marks 的行被删；在 live 的保留', () async {
      await firstSync();
      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: const <String, VeneraMark>{},
        liveEntryIds: const <String>{},
      );
      // marks 为空走空快照护栏 → 不删。
      expect(result.status, VeneraMatchSyncStatus.skippedEmpty);
      expect(await store.totalCount(rootPath: root), 2);

      // 给一条非空 marks（甲），live 只有甲 → 乙（不在 marks 且不在 live）被删。
      final marks = <String, VeneraMark>{
        idA: const VeneraMark(covered: true, sourceKey: 'jm', comicId: '1'),
      };
      final removing = await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
        liveEntryIds: <String>{idA},
      );
      expect(removing.removed, 1);
      expect(await store.entry(rootPath: root, entryId: idB), isNull);
      expect(await store.entry(rootPath: root, entryId: idA), isNotNull);
    });
  });

  group('重导回放（§14.13 M1）', () {
    test('staging 重建把 json 洗回初始后，sync 用快照恢复 sourceKey/comicId/元数据（未覆盖档自动匹配）', () async {
      final marks = await firstSyncUncovered();
      await store.markMatched(
        rootPath: root,
        entryId: rawIdA,
        matchedSourceKey: 'nhentai',
        matchedTarget: '123456',
        matchedComicId: '123456',
        matchVia: VeneraMatchVia.auto,
        similarity: 0.92,
        matchedMetaJson: metaA.encode(),
        favoriteWriteState: VeneraFavoriteWriteState.skipped,
      );

      // 重导：staging 重建把 download 行 json 洗回初始值。
      await buildStaging();
      final washed = readDownloadJson(root, rawIdA);
      expect(washed['sourceKey'], 'venera_import');
      expect(washed['comicId'], '');
      expect(washed['tags'], isEmpty);

      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
      );
      expect(result.replayed, 1);
      expect(result.replayFailed, 0);
      expect(result.keptMatched, 1);

      final restored = readDownloadJson(root, rawIdA);
      expect(restored['sourceKey'], 'nhentai');
      expect(restored['comicId'], '123456');
      expect(restored['sourceName'], '禁漫天堂');
      expect(restored['cover'], 'https://example.com/c.jpg');
      expect(restored['tags'], <String>['T1', 'T2']);
      expect(restored['uploader'], '上传者');
      expect(restored['subTitle'], '副标题');
      expect(restored['pageCount'], 12);
      expect(restored['name'], dirA, reason: 'name 仍是目录名');
      expect(restored['id'], rawIdA);

      final row = (await store.entry(rootPath: root, entryId: rawIdA))!;
      expect(row.state, VeneraMatchState.matched);
      expect(row.matchVia, VeneraMatchVia.auto);
      expect(row.matchedSourceKey, 'nhentai');
      expect(row.matchedComicId, '123456');
      expect(row.matchedTarget, '123456');
      expect(row.updatedAt, isNotNull);
      expect(row.lastErrorKind, isNull);
    });

    test('回放失败（writeFailed → replayFailed）：状态仍 matched 且记错误；下次 sync 重试成功', () async {
      final marks = await firstSyncUncovered();
      await store.markMatched(
        rootPath: root,
        entryId: rawIdA,
        matchedSourceKey: 'nhentai',
        matchedTarget: '123456',
        matchedComicId: '123456',
        matchVia: VeneraMatchVia.auto,
        similarity: 0.92,
        matchedMetaJson: metaA.encode(),
      );
      await buildStaging();
      expect(readDownloadJson(root, rawIdA)['sourceKey'], 'venera_import');

      final failingSyncer = VeneraMatchSyncer(
        store: store,
        writer: _FailingWriter(),
        now: () => DateTime.fromMillisecondsSinceEpoch(clock + 2),
      );
      final failed = await failingSyncer.syncFromStaging(
        rootPath: root,
        marks: marks,
      );
      expect(failed.replayFailed, 1);
      expect(failed.replayed, 0);
      expect(failed.keptMatched, 1, reason: '回放失败不改变已匹配');
      expect(failed.warnings, isNotEmpty);

      final rowAfterFail =
          (await store.entry(rootPath: root, entryId: rawIdA))!;
      expect(rowAfterFail.state, VeneraMatchState.matched);
      expect(rowAfterFail.lastErrorKind, VeneraMatchOutcome.replayFailed);
      expect(rowAfterFail.lastErrorMessage, '模拟写回失败');
      expect(rowAfterFail.matchedMetaJson, metaA.encode());
      expect(readDownloadJson(root, rawIdA)['sourceKey'], 'venera_import');

      // 下次 sync 用正常写回器 → 回放成功，清掉 replayFailed 错误。
      final ok = await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
      );
      expect(ok.replayed, 1);
      expect(ok.replayFailed, 0);
      final rowAfterOk = (await store.entry(rootPath: root, entryId: rawIdA))!;
      expect(rowAfterOk.state, VeneraMatchState.matched);
      expect(rowAfterOk.lastErrorKind, isNull);
      expect(rowAfterOk.lastErrorMessage, isNull);
      expect(readDownloadJson(root, rawIdA)['sourceKey'], 'nhentai');
      expect(readDownloadJson(root, rawIdA)['comicId'], '123456');
    });

    test('旧数据无可回放（matched_meta_json 为空）→ 重置回 baseline 档提示重匹配', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: '',
      );

      final result = await syncer.syncFromStaging(
        rootPath: root,
        marks: marks,
      );
      expect(result.reset, 1);
      expect(result.keptMatched, 0);
      final row = (await store.entry(rootPath: root, entryId: idA))!;
      expect(row.state, VeneraMatchState.covered);
      expect(row.matchedSourceKey, isNull);
      expect(row.matchedMetaJson, isNull);
      expect(row.matchedAt, isNull);
    });

    test('回放不重拉网络：只读快照字段，二次 sync 不改变结果', () async {
      final marks = await firstSyncUncovered();
      await store.markMatched(
        rootPath: root,
        entryId: rawIdA,
        matchedSourceKey: 'nhentai',
        matchedTarget: '123456',
        matchedComicId: '123456',
        matchVia: VeneraMatchVia.auto,
        similarity: 0.92,
        matchedMetaJson: metaA.encode(),
      );
      await buildStaging();

      await syncer.syncFromStaging(rootPath: root, marks: marks);
      final first = readDownloadJson(root, rawIdA);
      await syncer.syncFromStaging(rootPath: root, marks: marks);
      final second = readDownloadJson(root, rawIdA);
      expect(second, first);
    });
  });

  group('收藏夹线索刷新', () {
    test('warm-up 不传 coverageIndex：保留旧线索；传入新线索：更新', () async {
      final marks = await firstSync();
      final initial = (await store.entry(rootPath: root, entryId: idA))!;
      expect(initial.favoriteFolder, '我的收藏');

      // warm-up（不传 coverageIndex）→ 保留。
      await syncer.syncFromStaging(rootPath: root, marks: marks);
      final warm = (await store.entry(rootPath: root, entryId: idA))!;
      expect(warm.favoriteFolder, '我的收藏');
      expect(warm.favoriteTarget, '350234');
      expect(warm.favoriteType, 2);

      // 传入新线索 → 更新。
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{
          dirA: coveredA(folder: '新收藏夹', target: 'f-999', typeKey: 2),
        },
        marks: marks,
      );
      final updated = (await store.entry(rootPath: root, entryId: idA))!;
      expect(updated.favoriteFolder, '新收藏夹');
      expect(updated.favoriteTarget, 'f-999');
    });

    test('coverageIndex 命中重名后缀目录（作品甲(1)）也填线索', () async {
      // 有 base 目录「作品甲」（真重名两份）→ 后缀回退命中仍只当线索、不归一
      // （2026-12-26：无 base 的 (N) 唯一跳号目录会视为完全一致而直接归一）。
      await writeWorkDir(dirA);
      await writeWorkDir('$dirA(1)');
      final dupId = VeneraImportStaging.workIdForDirectory('$dirA(1)');
      final marks = await buildStaging(
        index: <String, VeneraCoveredItem>{dirA: coveredA()},
      );
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
        marks: marks,
      );
      final row = (await store.entry(rootPath: root, entryId: dupId))!;
      expect(row.state, VeneraMatchState.covered);
      expect(row.favoriteFolder, '我的收藏');
      expect(row.favoriteTarget, '350234');
    });

    test('exactFavoriteClues=true：只精确命中，「作品甲」线索不误填给「作品甲 (1)」', () async {
      await writeWorkDir(dirA);
      await writeWorkDir('$dirA (1)');
      final dupId = VeneraImportStaging.workIdForDirectory('$dirA (1)');
      // 两目录都建基线（都未覆盖、都无线索）；快照只有「作品甲」有线索。
      final marks = await buildStaging();
      await syncer.syncFromStaging(rootPath: root, marks: marks);
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
        replaceFavoriteClues: true,
        exactFavoriteClues: true,
        marks: marks,
      );
      expect(
        (await store.entry(rootPath: root, entryId: rawIdA))!.favoriteFolder,
        '我的收藏',
      );
      final dup = (await store.entry(rootPath: root, entryId: dupId))!;
      expect(
        dup.favoriteFolder,
        isNull,
        reason: '精确命中：不让「作品甲」的线索落到「作品甲 (1)」',
      );
      expect(dup.hasFavoriteClue, isFalse);
    });

    test('exactFavoriteClues=false（换夹）：手动夹标题「作品甲」仍能命中目录「作品甲 (1)」',
        () async {
      await writeWorkDir(dirA);
      await writeWorkDir('$dirA (1)');
      final dupId = VeneraImportStaging.workIdForDirectory('$dirA (1)');
      final marks = await buildStaging();
      await syncer.syncFromStaging(rootPath: root, marks: marks);
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
        replaceFavoriteClues: true,
        marks: marks, // 默认 exactFavoriteClues=false
      );
      final dup = (await store.entry(rootPath: root, entryId: dupId))!;
      expect(dup.favoriteFolder, '我的收藏', reason: '(1) 回退仍生效');
      expect(dup.favoriteTarget, '350234');
    });

    test('replaceFavoriteClues：先清本根旧线索（含写回状态）再按新索引回填，不动匹配结果', () async {
      final marks = await firstSync();
      // 先给甲、乙都写上线索（模拟导入期全量收藏夹线索）。
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{
          dirA: coveredA(),
          dirB: coveredA(folder: '乙的收藏', target: 'b-1', typeKey: 2),
        },
        marks: marks,
      );
      expect((await store.entry(rootPath: root, entryId: idA))!.favoriteFolder,
          '我的收藏');
      expect((await store.entry(rootPath: root, entryId: idB))!.favoriteFolder,
          '乙的收藏');

      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: metaA.encode(),
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );

      // 换夹：只给甲新线索 → 乙的旧线索必须被清掉（不能残留），甲的写回状态
      // 随旧线索作废，但 matched 结果与档位保留。
      final result = await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{
          dirA: coveredA(folder: '新收藏夹', target: 'f-999', typeKey: 2),
        },
        replaceFavoriteClues: true,
        marks: marks,
      );
      expect(result.status, VeneraMatchSyncStatus.synced);
      expect(result.reset, 0);
      expect(result.keptMatched, 1);

      final afterA = (await store.entry(rootPath: root, entryId: idA))!;
      expect(afterA.favoriteFolder, '新收藏夹');
      expect(afterA.favoriteTarget, 'f-999');
      expect(afterA.favoriteType, 2);
      expect(afterA.favoriteWriteState, isNull, reason: '旧线索作废，写回状态跟着清');
      expect(afterA.state, VeneraMatchState.matched);
      expect(afterA.matchedTarget, '350234');
      expect(afterA.matchVia, VeneraMatchVia.covered);

      final afterB = (await store.entry(rootPath: root, entryId: idB))!;
      expect(afterB.favoriteFolder, isNull);
      expect(afterB.favoriteTarget, isNull);
      expect(afterB.favoriteType, isNull);
      expect(afterB.hasFavoriteClue, isFalse);
      expect(afterB.state, VeneraMatchState.uncovered, reason: '档位不受线索替换影响');
    });

    test('replaceFavoriteClues：marks 外的保留行（对账保留）也按新索引回填线索，不被清空',
        () async {
      final marks = await firstSync();
      // 甲、乙都先有线索（模拟导入期全量收藏夹线索）。
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{
          dirA: coveredA(),
          dirB: coveredA(folder: '乙的收藏', target: 'b-1', typeKey: 2),
        },
        marks: marks,
      );
      expect((await store.entry(rootPath: root, entryId: idB))!.favoriteFolder,
          '乙的收藏');

      // 乙不在 marks 里但目录还在 → 对账保留（stale 保留行）。
      final onlyA = <String, VeneraMark>{idA: marks[idA]!};
      await syncer.syncFromStaging(rootPath: root, marks: onlyA);
      expect(await store.totalCount(rootPath: root), 2);
      expect((await store.entry(rootPath: root, entryId: idB))!.favoriteFolder,
          '乙的收藏');

      // 换夹（replaceFavoriteClues）：新索引给乙一条新线索——marks 外保留行也要
      // 按新索引回填（否则 replace 清全根后它被留在空线索上，验证 must-fix）。
      final result = await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{
          dirB: coveredA(folder: '换夹后收藏', target: 'b-2', typeKey: 2),
        },
        replaceFavoriteClues: true,
        marks: onlyA,
      );
      expect(result.status, VeneraMatchSyncStatus.synced);
      final afterB = (await store.entry(rootPath: root, entryId: idB))!;
      expect(afterB.favoriteFolder, '换夹后收藏',
          reason: 'marks 外保留行也要按新索引回填');
      expect(afterB.favoriteTarget, 'b-2');
      expect(afterB.favoriteType, 2);
      // 甲在 marks 内但新索引没有它 → 旧线索被清掉（replace 语义不变）。
      final afterA = (await store.entry(rootPath: root, entryId: idA))!;
      expect(afterA.favoriteFolder, isNull);
    });

    test('replaceFavoriteClues + 空索引：只清线索，不重置已匹配行', () async {
      final marks = await firstSync();
      await store.markMatched(
        rootPath: root,
        entryId: idA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: metaA.encode(),
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );
      final result = await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: const <String, VeneraCoveredItem>{},
        replaceFavoriteClues: true,
        marks: marks,
      );
      expect(result.status, VeneraMatchSyncStatus.synced);
      expect(result.reset, 0);
      expect(result.keptMatched, 1);
      final after = (await store.entry(rootPath: root, entryId: idA))!;
      expect(after.favoriteFolder, isNull);
      expect(after.favoriteTarget, isNull);
      expect(after.favoriteType, isNull);
      expect(after.favoriteWriteState, isNull);
      expect(after.state, VeneraMatchState.matched);
      expect(after.matchedTarget, '350234');
      expect(after.matchVia, VeneraMatchVia.manual);
    });

    test('默认 replaceFavoriteClues=false：未命中的行仍保留旧线索（旧语义不变）', () async {
      final marks = await firstSync();
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{
          dirA: coveredA(),
          dirB: coveredA(folder: '乙的收藏', target: 'b-1', typeKey: 2),
        },
        marks: marks,
      );
      // 只传甲的索引、不传 replace → 乙的旧线索保留（warm-up / 增量刷新语义）。
      await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{
          dirA: coveredA(folder: '新收藏夹', target: 'f-999', typeKey: 2),
        },
        marks: marks,
      );
      final afterB = (await store.entry(rootPath: root, entryId: idB))!;
      expect(afterB.favoriteFolder, '乙的收藏');
      expect(afterB.favoriteTarget, 'b-1');
    });
  });

  group('指纹与根隔离', () {
    test('指纹只随内容变，不随插入顺序变；marks 变化后变化', () async {
      const mark = VeneraMark(
        covered: true,
        sourceKey: 'jm',
        comicId: '1',
        title: '作品甲',
      );
      const markB = VeneraMark(covered: false, title: '作品乙');
      final fingerprint1 = veneraMarksFingerprint(<String, VeneraMark>{
        'a': mark,
        'b': markB,
      });
      final fingerprint2 = veneraMarksFingerprint(<String, VeneraMark>{
        'b': markB,
        'a': mark,
      });
      expect(fingerprint1, fingerprint2);
      expect(fingerprint1, isNot(veneraMarksFingerprint(<String, VeneraMark>{
        'a': mark,
        'b': const VeneraMark(covered: true, title: '作品乙'),
      })));

      final marks = await firstSync();
      final fp1 = await store.readMetaValue('marks_fingerprint');
      await syncer.syncFromStaging(rootPath: root, marks: marks);
      expect(await store.readMetaValue('marks_fingerprint'), fp1);
      final changed = <String, VeneraMark>{
        ...marks,
        idA: const VeneraMark(
          covered: true,
          sourceKey: 'jm',
          comicId: '222',
          title: '作品甲',
        ),
      };
      await syncer.syncFromStaging(rootPath: root, marks: changed);
      expect(await store.readMetaValue('marks_fingerprint'), isNot(fp1));
    });

    test('换根隔离：另一个根的行与计数互不影响', () async {
      await firstSync();
      final rootB = p.join(workspace.path, 'venera_root_b');
      await Directory(p.join(rootB, '另一个作品')).create(recursive: true);
      final built = await VeneraImportStaging.build(
        rootPath: rootB,
        coverageIndex: const <String, VeneraCoveredItem>{},
      );
      expect(built.total, 1);
      final marksB = readMarks(rootB);
      final resultB = await syncer.syncFromStaging(
        rootPath: rootB,
        marks: marksB,
      );
      expect(resultB.added, 1);
      expect(await store.totalCount(rootPath: root), 2);
      expect(await store.totalCount(rootPath: rootB), 1);
      final countsA = await store.counts(rootPath: root);
      expect(countsA[VeneraMatchState.covered], 1);
      expect(countsA[VeneraMatchState.uncovered], 1);
      final countsB = await store.counts(rootPath: rootB);
      expect(countsB[VeneraMatchState.uncovered], 1);
      expect(countsB[VeneraMatchState.covered], 0);
    });
  });

  group('T2 重导：旧 venera_ 行 / entry 收口（§15.13）', () {
    test('旧 venera_ 基线与 matched entry 在带线索重导后被统一 entry 替换，不残留', () async {
      await writeWorkDir(dirA);
      // 旧版（T2 前）staging：无覆盖 → venera_<sha1> 行与 marks。
      final legacyMarks = await buildStaging();
      expect(legacyMarks.keys, <String>[rawIdA]);
      final legacy =
          await syncer.syncFromStaging(rootPath: root, marks: legacyMarks);
      expect(legacy.added, 1);
      await store.markMatched(
        rootPath: root,
        entryId: rawIdA,
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: metaA.encode(),
      );
      expect(
        (await store.entry(rootPath: root, entryId: rawIdA))!.state,
        VeneraMatchState.matched,
      );

      // T2 带线索重导：staging 已把同目录旧 venera_ 行/marks 换成统一 id。
      final marks = await buildStaging(
        index: <String, VeneraCoveredItem>{dirA: coveredA()},
      );
      expect(marks.keys, <String>[idA]);
      expect(marks.containsKey(rawIdA), isFalse);

      final result = await syncer.syncFromStaging(
        rootPath: root,
        coverageIndex: <String, VeneraCoveredItem>{dirA: coveredA()},
        marks: marks,
      );
      expect(result.added, 1);
      expect(result.removed, 1,
          reason: '旧 venera_ entry 被对账删除（目录扫描不再为已有 download 行的目录补 raw id）');
      expect(await store.entry(rootPath: root, entryId: rawIdA), isNull);
      expect(await store.totalCount(rootPath: root), 1);

      final entry = (await store.entry(rootPath: root, entryId: idA))!;
      expect(entry.directoryName, dirA);
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.baselineSourceKey, 'jm');
      expect(entry.baselineComicId, '350234');
    });

    test('线索消失重导：旧统一 entry 被删、venera_ entry 重新建立', () async {
      await writeWorkDir(dirA);
      final first = await buildStaging(
        index: <String, VeneraCoveredItem>{dirA: coveredA()},
      );
      expect(first.keys, <String>[idA]);
      await syncer.syncFromStaging(rootPath: root, marks: first);
      expect(await store.entry(rootPath: root, entryId: idA), isNotNull);

      final back = await buildStaging();
      expect(back.keys, <String>[rawIdA]);
      final result = await syncer.syncFromStaging(rootPath: root, marks: back);
      expect(result.added, 1);
      expect(result.removed, 1, reason: '旧统一 entry 被对账删除');
      expect(await store.entry(rootPath: root, entryId: idA), isNull);
      expect(await store.entry(rootPath: root, entryId: rawIdA), isNotNull);
      expect(await store.totalCount(rootPath: root), 1);
    });
  });
}
