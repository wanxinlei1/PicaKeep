/// venera 匹配队列数据层（89 §14.3 / §14.6 T6.1）的单测。
///
/// 覆盖：建库幂等 / 空库读取不建库 / 根隔离 / 状态机 / 计数 / 忽略与恢复 /
/// 失败只写错误不改档 / 回放失败标记 / 元数据键值 / 损坏降级。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/venera_match_store.dart';

const String _rootA = r'D:\venera_root_a';
const String _rootB = r'D:\venera_root_b';

/// 直接往匹配表写一条基线行（模拟 sync 的结果）。
Future<void> _seedBaseline(
  VeneraMatchStore store, {
  required String rootPath,
  required String entryId,
  required String directoryName,
  required bool covered,
  String? sourceKey,
  String? comicId,
  String? title,
  String? favoriteFolder,
  String? favoriteTarget,
  int? favoriteType,
}) async {
  await store.withWriteTransaction((Database db) {
    db.execute(
      'INSERT OR REPLACE INTO $veneraMatchEntriesTable('
      'root_path, entry_id, directory_name, baseline_covered, '
      'baseline_source_key, baseline_comic_id, baseline_title, '
      'favorite_folder, favorite_target, favorite_type, state, updated_at'
      ') VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        normalizeVeneraMatchRoot(rootPath),
        entryId,
        directoryName,
        covered ? 1 : 0,
        sourceKey,
        comicId,
        title,
        favoriteFolder,
        favoriteTarget,
        favoriteType,
        covered ? VeneraMatchState.covered.name : VeneraMatchState.uncovered.name,
        0,
      ],
    );
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 生产 / 测试都直接走 package:sqlite3；Windows 上必须把原生库指到仓库自带 DLL。
  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory workspace;
  late String dbPath;
  late VeneraMatchStore store;
  var tick = 0;

  setUp(() async {
    workspace = await Directory.systemTemp.createTemp('pk_venera_match_store_');
    dbPath = p.join(workspace.path, 'data', VeneraMatchStore.fileName);
    tick = 0;
    store = VeneraMatchStore(
      dbPath: dbPath,
      now: () => DateTime.fromMillisecondsSinceEpoch(1700000000000 + tick++),
    );
  });

  tearDown(() async {
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 SQLite 句柄偶尔延迟释放；残留交给系统临时目录清理。
    }
  });

  group('建库与空态', () {
    test('库不存在：读取按空数据，且不建库文件', () async {
      expect(File(dbPath).existsSync(), isFalse);

      final counts = await store.counts(rootPath: _rootA);
      expect(counts, <VeneraMatchState, int>{
        VeneraMatchState.covered: 0,
        VeneraMatchState.uncovered: 0,
        VeneraMatchState.matched: 0,
        VeneraMatchState.ignored: 0,
      });
      expect(await store.listEntries(rootPath: _rootA), isEmpty);
      expect(
        await store.entry(rootPath: _rootA, entryId: 'venera_1'),
        isNull,
      );
      expect(await store.totalCount(rootPath: _rootA), 0);
      expect(await store.readMetaValue('last_sync_at'), isNull);
      expect(
        File(dbPath).existsSync(),
        isFalse,
        reason: '只读路径不能顺手建库',
      );
    });

    test('ensureSchema 幂等：首次建库建表，重复调用不报错', () async {
      await store.ensureSchema();
      expect(File(dbPath).existsSync(), isTrue);
      await store.ensureSchema();
      await store.ensureSchema();

      // 直接核对表与索引存在。
      final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      try {
        final tables = db
            .select(
              "SELECT name FROM sqlite_master WHERE type = 'table' "
              'AND name IN (?, ?)',
              <Object?>[
                veneraMatchEntriesTable,
                veneraMatchMetaTable,
              ],
            )
            .map((row) => row['name'])
            .toSet();
        expect(tables, <String>{
          veneraMatchEntriesTable,
          veneraMatchMetaTable,
        });
        final index = db.select(
          "SELECT name FROM sqlite_master WHERE type = 'index' "
          "AND name = 'idx_venera_match_state'",
        );
        expect(index, isNotEmpty);
      } finally {
        db.dispose();
      }
    });

    test('根路径规范化：尾分隔符 / 空白不影响主键', () async {
      expect(normalizeVeneraMatchRoot('  $_rootA${Platform.pathSeparator}  '),
          normalizeVeneraMatchRoot(_rootA));
      expect(normalizeVeneraMatchRoot('   '), isEmpty);

      await _seedBaseline(
        store,
        rootPath: '$_rootA${Platform.pathSeparator}',
        entryId: 'venera_a',
        directoryName: '作品 A',
        covered: true,
      );
      final rows = await store.listEntries(rootPath: _rootA);
      expect(rows, hasLength(1));
      expect(rows.single.rootPath, normalizeVeneraMatchRoot(_rootA));
    });
  });

  group('按根 / 按档查询与计数', () {
    test('根隔离：两个根各自的行、计数、列表互不串', () async {
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_a1', directoryName: 'A1', covered: true);
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_a2', directoryName: 'A2', covered: false);
      await _seedBaseline(store,
          rootPath: _rootB, entryId: 'venera_b1', directoryName: 'B1', covered: true);
      await store.writeMetaValue('last_sync_root', normalizeVeneraMatchRoot(_rootA));

      final countsA = await store.counts(rootPath: _rootA);
      expect(countsA[VeneraMatchState.covered], 1);
      expect(countsA[VeneraMatchState.uncovered], 1);
      expect(countsA[VeneraMatchState.matched], 0);
      expect(countsA[VeneraMatchState.ignored], 0);

      final countsB = await store.counts(rootPath: _rootB);
      expect(countsB[VeneraMatchState.covered], 1);
      expect(countsB[VeneraMatchState.uncovered], 0);

      final allA = await store.listEntries(rootPath: _rootA);
      expect(allA.map((entry) => entry.entryId), <String>['venera_a1', 'venera_a2']);
      final onlyUncoveredA =
          await store.listEntries(rootPath: _rootA, state: VeneraMatchState.uncovered);
      expect(onlyUncoveredA.map((entry) => entry.entryId), <String>['venera_a2']);

      expect(
        await store.entry(rootPath: _rootA, entryId: 'venera_a1'),
        isNotNull,
      );
      expect(
        await store.entry(rootPath: _rootB, entryId: 'venera_a1'),
        isNull,
        reason: '同一个 entry_id 在不同根下是不同行',
      );
    });

    test('基线行字段完整读回（含收藏夹线索）', () async {
      await _seedBaseline(
        store,
        rootPath: _rootA,
        entryId: 'venera_x',
        directoryName: '作品 X',
        covered: true,
        sourceKey: 'custom_hitomi',
        comicId: '12345',
        title: '作品 X 原始标题',
        favoriteFolder: '我的收藏',
        favoriteTarget: 'fav-1',
        favoriteType: 123456,
      );

      final entry = await store.entry(rootPath: _rootA, entryId: 'venera_x');
      expect(entry, isNotNull);
      expect(entry!.baselineCovered, isTrue);
      expect(entry.baselineSourceKey, 'custom_hitomi');
      expect(entry.baselineComicId, '12345');
      expect(entry.baselineTitle, '作品 X 原始标题');
      expect(entry.favoriteFolder, '我的收藏');
      expect(entry.favoriteTarget, 'fav-1');
      expect(entry.favoriteType, 123456);
      expect(entry.state, VeneraMatchState.covered);
      expect(entry.hasFavoriteClue, isTrue);
      expect(entry.isPending, isTrue);
    });

    test('列表按目录名排序（忽略大小写），entry_id 兜底', () async {
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_c', directoryName: 'beta', covered: false);
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_a', directoryName: 'Alpha', covered: false);
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_b', directoryName: 'gamma', covered: false);

      final rows = await store.listEntries(rootPath: _rootA);
      expect(rows.map((entry) => entry.directoryName), <String>['Alpha', 'beta', 'gamma']);
    });
  });

  group('状态机', () {
    test('covered → matched（覆盖档）：写匹配字段、清错误、尝试 +1', () async {
      await _seedBaseline(store,
          rootPath: _rootA,
          entryId: 'venera_1',
          directoryName: '作品 1',
          covered: true,
          sourceKey: 'jm',
          comicId: '350234');
      // 先记一次失败，验证成功会清掉错误。
      await store.recordFailure(
        rootPath: _rootA,
        entryId: 'venera_1',
        outcome: VeneraMatchOutcome.failed,
        message: '超时',
      );

      final meta = const VeneraMatchMeta(
        title: '作品 1',
        author: '作者',
        cover: 'https://example.com/c.jpg',
        tags: <String>['标签A', '标签B'],
        pageCount: 24,
        sourceName: '禁漫天堂',
      ).encode();

      final ok = await store.markMatched(
        rootPath: _rootA,
        entryId: 'venera_1',
        matchedSourceKey: 'jm',
        matchedTarget: '350234',
        matchedComicId: '350234',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: meta,
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );
      expect(ok, isTrue);

      final entry = (await store.entry(rootPath: _rootA, entryId: 'venera_1'))!;
      expect(entry.state, VeneraMatchState.matched);
      expect(entry.matchedSourceKey, 'jm');
      expect(entry.matchedTarget, '350234');
      expect(entry.matchedComicId, '350234');
      expect(entry.matchVia, VeneraMatchVia.covered);
      expect(entry.similarity, isNull);
      expect(entry.favoriteWriteState, VeneraFavoriteWriteState.updated);
      expect(entry.lastErrorKind, isNull);
      expect(entry.lastErrorMessage, isNull);
      expect(entry.matchedAt, isNotNull);
      expect(entry.attemptCount, 2, reason: '一次失败尝试 + 一次成功尝试');
      expect(entry.hasReplayInput, isTrue);
      expect(entry.matchedMeta?.title, '作品 1');
      expect(entry.matchedMeta?.tags, <String>['标签A', '标签B']);

      final counts = await store.counts(rootPath: _rootA);
      expect(counts[VeneraMatchState.matched], 1);
      expect(counts[VeneraMatchState.covered], 0);
      expect(counts[VeneraMatchState.uncovered], 0);
    });

    test('uncovered → matched（自动 / 手动）：similarity 与 matchVia 落表', () async {
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_auto', directoryName: '自动作品', covered: false);
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_manual', directoryName: '手动作品', covered: false);

      await store.markMatched(
        rootPath: _rootA,
        entryId: 'venera_auto',
        matchedSourceKey: 'nhentai',
        matchedTarget: '123456',
        matchedComicId: '123456',
        matchVia: VeneraMatchVia.auto,
        similarity: 0.92,
        matchedMetaJson: const VeneraMatchMeta(title: '自动作品').encode(),
      );
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'venera_manual',
        matchedSourceKey: 'jm',
        matchedTarget: '999',
        matchedComicId: '999',
        matchVia: VeneraMatchVia.manual,
        matchedMetaJson: const VeneraMatchMeta(title: '手动作品').encode(),
      );

      final auto = (await store.entry(rootPath: _rootA, entryId: 'venera_auto'))!;
      expect(auto.matchVia, VeneraMatchVia.auto);
      expect(auto.similarity, 0.92);
      expect(auto.state, VeneraMatchState.matched);

      final manual =
          (await store.entry(rootPath: _rootA, entryId: 'venera_manual'))!;
      expect(manual.matchVia, VeneraMatchVia.manual);
      expect(manual.similarity, isNull);
      expect(manual.state, VeneraMatchState.matched);
    });

    test('失败只写错误与尝试次数，不改档位', () async {
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_f', directoryName: '失败作品', covered: true);

      final first = await store.recordFailure(
        rootPath: _rootA,
        entryId: 'venera_f',
        outcome: VeneraMatchOutcome.failed,
        message: '详情获取超时',
      );
      expect(first, isTrue);
      await store.recordFailure(
        rootPath: _rootA,
        entryId: 'venera_f',
        outcome: VeneraMatchOutcome.failed,
        message: '详情获取超时',
      );
      await store.recordFailure(
        rootPath: _rootA,
        entryId: 'venera_f',
        outcome: VeneraMatchOutcome.writeFailed,
        message: '数据库被占用',
      );

      final entry = (await store.entry(rootPath: _rootA, entryId: 'venera_f'))!;
      expect(entry.state, VeneraMatchState.covered, reason: '失败不改档位');
      expect(entry.lastErrorKind, VeneraMatchOutcome.writeFailed);
      expect(entry.lastErrorMessage, '数据库被占用');
      expect(entry.attemptCount, 3);
      expect(entry.matchedAt, isNull);
      expect(entry.hasReplayInput, isFalse);
    });

    test('对已匹配 / 已忽略行记录失败无效；成功 / 取消不是错误', () async {
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_m', directoryName: '已匹配', covered: true);
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'venera_m',
        matchedSourceKey: 'jm',
        matchedTarget: '1',
        matchedComicId: '1',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: const VeneraMatchMeta(title: '已匹配').encode(),
      );

      expect(
        await store.recordFailure(
          rootPath: _rootA,
          entryId: 'venera_m',
          outcome: VeneraMatchOutcome.failed,
          message: '不应写入',
        ),
        isFalse,
      );
      final after = (await store.entry(rootPath: _rootA, entryId: 'venera_m'))!;
      expect(after.state, VeneraMatchState.matched);
      expect(after.lastErrorKind, isNull);
      expect(after.attemptCount, 1);

      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_u', directoryName: '待匹配', covered: false);
      expect(
        await store.recordFailure(
          rootPath: _rootA,
          entryId: 'venera_u',
          outcome: VeneraMatchOutcome.success,
        ),
        isFalse,
        reason: '成功不是错误',
      );
      expect(
        await store.recordFailure(
          rootPath: _rootA,
          entryId: 'venera_u',
          outcome: VeneraMatchOutcome.cancelled,
        ),
        isFalse,
        reason: '取消不写错误',
      );
      final untouched = (await store.entry(rootPath: _rootA, entryId: 'venera_u'))!;
      expect(untouched.lastErrorKind, isNull);
      expect(untouched.attemptCount, 0);
    });

    test('markMatched 行不存在 → false', () async {
      expect(
        await store.markMatched(
          rootPath: _rootA,
          entryId: 'venera_missing',
          matchedSourceKey: 'jm',
          matchedTarget: '1',
          matchedComicId: '1',
          matchVia: VeneraMatchVia.covered,
          matchedMetaJson: '{}',
        ),
        isFalse,
      );
    });

    test('重新匹配：matched → 基线档，清匹配字段 / 元数据 / 错误 / 尝试计数', () async {
      await _seedBaseline(store,
          rootPath: _rootA,
          entryId: 'venera_r',
          directoryName: '重新匹配',
          covered: false);
      await store.recordFailure(
        rootPath: _rootA,
        entryId: 'venera_r',
        outcome: VeneraMatchOutcome.failed,
        message: '失败',
      );
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'venera_r',
        matchedSourceKey: 'picacg',
        matchedTarget: 'aaa',
        matchedComicId: 'aaa',
        matchVia: VeneraMatchVia.auto,
        similarity: 0.88,
        matchedMetaJson: const VeneraMatchMeta(title: '重新匹配').encode(),
        favoriteWriteState: VeneraFavoriteWriteState.missing,
      );

      expect(
        await store.resetToBaseline(rootPath: _rootA, entryId: 'venera_r'),
        isTrue,
      );
      final entry = (await store.entry(rootPath: _rootA, entryId: 'venera_r'))!;
      expect(entry.state, VeneraMatchState.uncovered, reason: '回 baseline_covered 对应的档');
      expect(entry.matchedSourceKey, isNull);
      expect(entry.matchedTarget, isNull);
      expect(entry.matchedComicId, isNull);
      expect(entry.matchVia, isNull);
      expect(entry.similarity, isNull);
      expect(entry.matchedMetaJson, isNull);
      expect(entry.favoriteWriteState, isNull);
      expect(entry.lastErrorKind, isNull);
      expect(entry.matchedAt, isNull);
      expect(entry.attemptCount, 0);
      expect(entry.baselineCovered, isFalse, reason: '基线快照不变');
      expect(entry.baselineSourceKey, isNull);

      final counts = await store.counts(rootPath: _rootA);
      expect(counts[VeneraMatchState.uncovered], 1);
      expect(counts[VeneraMatchState.matched], 0);
    });
  });

  group('ignored 与恢复', () {
    test('covered 行 → ignored：不计三档，清匹配字段；恢复回原档', () async {
      await _seedBaseline(store,
          rootPath: _rootA,
          entryId: 'venera_i',
          directoryName: '忽略作品',
          covered: true,
          sourceKey: 'jm',
          comicId: '1');
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'venera_i',
        matchedSourceKey: 'jm',
        matchedTarget: '1',
        matchedComicId: '1',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: const VeneraMatchMeta(title: '忽略作品').encode(),
        favoriteWriteState: VeneraFavoriteWriteState.updated,
      );

      expect(await store.markIgnored(rootPath: _rootA, entryId: 'venera_i'), isTrue);
      final ignored = (await store.entry(rootPath: _rootA, entryId: 'venera_i'))!;
      expect(ignored.state, VeneraMatchState.ignored);
      expect(ignored.matchedSourceKey, isNull);
      expect(ignored.matchedTarget, isNull);
      expect(ignored.matchedMetaJson, isNull);
      expect(ignored.favoriteWriteState, isNull);
      expect(ignored.matchedAt, isNull);
      expect(ignored.attemptCount, 0);

      final counts = await store.counts(rootPath: _rootA);
      expect(counts[VeneraMatchState.covered], 0);
      expect(counts[VeneraMatchState.matched], 0);
      expect(counts[VeneraMatchState.ignored], 1);

      final ignoredList =
          await store.listEntries(rootPath: _rootA, state: VeneraMatchState.ignored);
      expect(ignoredList.map((entry) => entry.entryId), <String>['venera_i']);
      expect(await store.totalCount(rootPath: _rootA), 1);

      expect(
        await store.restoreIgnored(rootPath: _rootA, entryId: 'venera_i'),
        isTrue,
      );
      final restored = (await store.entry(rootPath: _rootA, entryId: 'venera_i'))!;
      expect(restored.state, VeneraMatchState.covered);
      expect(restored.attemptCount, 0);
      expect(restored.lastErrorKind, isNull);
      expect(restored.matchedMetaJson, isNull);
    });

    test('uncovered 行 → ignored → 恢复回 uncovered；非 ignored 行恢复返回 false', () async {
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_iu', directoryName: '未覆盖忽略', covered: false);

      expect(
        await store.restoreIgnored(rootPath: _rootA, entryId: 'venera_iu'),
        isFalse,
        reason: '不在 ignored 档不应恢复',
      );

      await store.markIgnored(rootPath: _rootA, entryId: 'venera_iu');
      await store.restoreIgnored(rootPath: _rootA, entryId: 'venera_iu');
      final restored = (await store.entry(rootPath: _rootA, entryId: 'venera_iu'))!;
      expect(restored.state, VeneraMatchState.uncovered);
    });
  });

  group('回放失败标记', () {
    test('markReplayFailed 保留 matched 与匹配字段；clearReplayError 只清回放错误', () async {
      await _seedBaseline(store,
          rootPath: _rootA, entryId: 'venera_p', directoryName: '回放作品', covered: true);
      await store.markMatched(
        rootPath: _rootA,
        entryId: 'venera_p',
        matchedSourceKey: 'jm',
        matchedTarget: '1',
        matchedComicId: '1',
        matchVia: VeneraMatchVia.covered,
        matchedMetaJson: const VeneraMatchMeta(title: '回放作品').encode(),
      );

      expect(
        await store.markReplayFailed(
          rootPath: _rootA,
          entryId: 'venera_p',
          message: '数据库被占用',
        ),
        isTrue,
      );
      final failed = (await store.entry(rootPath: _rootA, entryId: 'venera_p'))!;
      expect(failed.state, VeneraMatchState.matched);
      expect(failed.lastErrorKind, VeneraMatchOutcome.replayFailed);
      expect(failed.lastErrorMessage, '数据库被占用');
      expect(failed.matchedSourceKey, 'jm', reason: '回放失败不改匹配字段');
      expect(failed.matchedMetaJson, isNotNull);

      final counts = await store.counts(rootPath: _rootA);
      expect(counts[VeneraMatchState.matched], 1, reason: '回放失败仍计入已匹配');

      expect(
        await store.clearReplayError(rootPath: _rootA, entryId: 'venera_p'),
        isTrue,
      );
      final cleared = (await store.entry(rootPath: _rootA, entryId: 'venera_p'))!;
      expect(cleared.lastErrorKind, isNull);
      expect(cleared.lastErrorMessage, isNull);
      expect(cleared.state, VeneraMatchState.matched);
    });
  });

  group('元数据键值', () {
    test('写后读回；覆盖写；不存在返回 null；空 key 忽略', () async {
      expect(await store.readMetaValue('last_sync_root'), isNull);
      await store.writeMetaValue('last_sync_root', _rootA);
      await store.writeMetaValue('last_sync_at', '1700000000000');
      expect(await store.readMetaValue('last_sync_root'), _rootA);
      expect(await store.readMetaValue('last_sync_at'), '1700000000000');

      await store.writeMetaValue('last_sync_root', _rootB);
      expect(await store.readMetaValue('last_sync_root'), _rootB);

      await store.writeMetaValue('   ', 'x');
      expect(await store.readMetaValue('   '), isNull);
    });
  });

  group('损坏降级', () {
    test('库文件是垃圾字节：读 / 写方法抛异常，由页面提示错误 + 重试', () async {
      await File(dbPath).parent.create(recursive: true);
      await File(dbPath).writeAsBytes(<int>[0x00, 0x01, 0x02, 0x03, 0x04, 0x05]);

      await expectLater(store.counts(rootPath: _rootA), throwsA(anything));
      await expectLater(store.listEntries(rootPath: _rootA), throwsA(anything));
      await expectLater(
        store.entry(rootPath: _rootA, entryId: 'x'),
        throwsA(anything),
      );
      await expectLater(store.ensureSchema(), throwsA(anything));
    });

    test('库文件已是 SQLite 但没有匹配表：读取按空，不崩', () async {
      await Directory(p.dirname(dbPath)).create(recursive: true);
      final db = sqlite3.open(dbPath);
      try {
        db.execute('CREATE TABLE unrelated (id INTEGER PRIMARY KEY)');
      } finally {
        db.dispose();
      }

      expect((await store.counts(rootPath: _rootA)).values.every((n) => n == 0), isTrue);
      expect(await store.listEntries(rootPath: _rootA), isEmpty);
      expect(await store.entry(rootPath: _rootA, entryId: 'x'), isNull);
    });
  });

  group('模型契约', () {
    test('VeneraMatchMeta 编解码 round-trip；坏 JSON / 空串 → null', () {
      const meta = VeneraMatchMeta(
        title: '标题',
        author: '作者',
        cover: 'https://example.com/a.jpg',
        tags: <String>['a', 'b'],
        uploader: '上传者',
        subTitle: '副标题',
        pageCount: 32,
        sourceName: '来源名',
      );
      final parsed = VeneraMatchMeta.tryParse(meta.encode());
      expect(parsed, isNotNull);
      expect(parsed!.title, '标题');
      expect(parsed.author, '作者');
      expect(parsed.cover, 'https://example.com/a.jpg');
      expect(parsed.tags, <String>['a', 'b']);
      expect(parsed.uploader, '上传者');
      expect(parsed.subTitle, '副标题');
      expect(parsed.pageCount, 32);
      expect(parsed.sourceName, '来源名');

      expect(VeneraMatchMeta.tryParse(null), isNull);
      expect(VeneraMatchMeta.tryParse('   '), isNull);
      expect(VeneraMatchMeta.tryParse('not json'), isNull);
      expect(VeneraMatchMeta.tryParse('[1,2]'), isNull);
      expect(VeneraMatchMeta.tryParse('{}')!.tags, isEmpty);
    });

    test('VeneraMatchOutcome：只有 failed / writeFailed 可重试；成功 / 取消 / 跳过不是错误', () {
      expect(VeneraMatchOutcome.failed.retryable, isTrue);
      expect(VeneraMatchOutcome.writeFailed.retryable, isTrue);
      for (final outcome in <VeneraMatchOutcome>[
        VeneraMatchOutcome.success,
        VeneraMatchOutcome.invalidTarget,
        VeneraMatchOutcome.unsupportedSource,
        VeneraMatchOutcome.unsupportedDetail,
        VeneraMatchOutcome.noMatch,
        VeneraMatchOutcome.noSearchableSource,
        VeneraMatchOutcome.cancelled,
        VeneraMatchOutcome.replayFailed,
        VeneraMatchOutcome.skipped,
      ]) {
        expect(outcome.retryable, isFalse, reason: '$outcome 不应重试');
      }
      for (final outcome in <VeneraMatchOutcome>[
        VeneraMatchOutcome.success,
        VeneraMatchOutcome.cancelled,
        VeneraMatchOutcome.skipped,
      ]) {
        expect(outcome.isError, isFalse, reason: '$outcome 不是错误');
      }
      for (final outcome in <VeneraMatchOutcome>[
        VeneraMatchOutcome.failed,
        VeneraMatchOutcome.invalidTarget,
        VeneraMatchOutcome.unsupportedSource,
        VeneraMatchOutcome.unsupportedDetail,
        VeneraMatchOutcome.writeFailed,
        VeneraMatchOutcome.noMatch,
        VeneraMatchOutcome.noSearchableSource,
        VeneraMatchOutcome.replayFailed,
      ]) {
        expect(outcome.isError, isTrue, reason: '$outcome 应写 last_error_kind');
      }
    });

    test('VeneraMatchState / Via / FavoriteWriteState / Outcome 反查容错', () {
      expect(VeneraMatchState.tryParse('covered'), VeneraMatchState.covered);
      expect(VeneraMatchState.tryParse('unknown'), isNull);
      expect(VeneraMatchState.tryParse(null), isNull);
      expect(VeneraMatchVia.tryParse('auto'), VeneraMatchVia.auto);
      expect(VeneraMatchVia.tryParse('x'), isNull);
      expect(VeneraFavoriteWriteState.tryParse('missing'),
          VeneraFavoriteWriteState.missing);
      expect(VeneraFavoriteWriteState.tryParse(''), isNull);
      expect(VeneraMatchOutcome.tryParse('replayFailed'),
          VeneraMatchOutcome.replayFailed);
      expect(VeneraMatchOutcome.tryParse('nope'), isNull);
    });
  });
}
