// 收藏分组服务的恢复与生命周期测试：故障注入到每个物理/metadata 提交窗口，
// 再用**同一个真实根**重新打开，验证按 journal 幂等恢复而不是“补默认”。
//
// 关键约定（不要为了好写而破坏）：
// - 恢复读的是**盘上的 journal**，不是内存状态。因此“模拟崩溃”= 关掉服务与 manager
//   后重新 open 同一批真实目录；绝不通过清空 pending 来伪装恢复成功。
// - 冲突必须暴露（两名同存、行数不符、外部改动），不得 drop 或覆盖任何一张表。
// - dispose/重 init 不能在飞句柄上执行：必须先把队列排空。

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;

  @override
  Future<String?> getApplicationCachePath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

FavoriteItem _item(String id, {String name = 'Fixture'}) => FavoriteItem(
      target: id,
      name: name,
      coverPath: '',
      author: 'Author',
      type: const FavoriteType(2),
      tags: const <String>[],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'),
  );

  final service = LocalFavoriteGroupService.instance;
  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;
  final savedMode = managedDataSourceMode;

  late Directory workspace;
  late Directory primary;
  late Directory secondary;
  late Directory groups;
  late Directory contexts;
  var serial = 0;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk06_recovery_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  tearDown(() async {
    LocalFavoriteGroupService.debugSetOperationGate(null);
    await manager.dispose();
    await service.debugReset();
    await coverOwnerBindingsSettledForTesting();
    try {
      await (await CoverLifecycleStore.forCurrentRoot()).close();
    } catch (_) {}
  });

  tearDownAll(() async {
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  /// 用**同一批真实目录**打开服务与 manager（这就是“重启”）。
  Future<void> openFresh({List<String>? roots}) async {
    final dataRoots = roots ?? <String>[primary.path];
    // 先固定 sidecar 上下文，再让 manager 打开 legacy 两库：否则 manager 的
    // prepareForManagerInitialization 会先按 ambient 目录开一次服务，测试的
    // 隔离目录就失效了。这也是生产接线顺序（I 在 readSettings 后先 ensureReady）。
    await service.init(
      dataRoots: dataRoots,
      groupRootPath: groups.path,
      contextIndexDirectory: contexts.path,
    );
    await manager.init(dataRoots: dataRoots);
  }

  setUp(() async {
    final base = '${workspace.path}/${serial++}';
    primary = await Directory('$base/primary').create(recursive: true);
    secondary = await Directory('$base/secondary').create(recursive: true);
    groups = await Directory('$base/groups').create(recursive: true);
    contexts = await Directory('$base/contexts').create(recursive: true);
    setManagedDataRootOverride(primary.path);
    await openFresh();
  });

  /// 模拟进程重启：关掉句柄与内存状态，但**保留盘上的库与 journal**。
  Future<void> restart({List<String>? roots}) async {
    LocalFavoriteGroupService.debugSetOperationGate(null);
    LocalFavoriteGroupService.debugSetCommitWindowHook(null);
    await manager.dispose();
    await service.debugReset();
    await openFresh(roots: roots);
  }

  String journalPhase(String opId) {
    final db = sqlite3.open('${groups.path}/local_favorite_groups.db');
    try {
      final rows =
          db.select('SELECT phase FROM group_ops WHERE op_id = ?', [opId]);
      return rows.isEmpty ? '' : rows.first['phase'] as String;
    } finally {
      db.dispose();
    }
  }

  Future<String?> journalReceipt(String opId) async =>
      (await service.storeOrNull?.findJournal(opId))?.receiptJson;

  String? bindingGroup(String folder, {String? rootPath}) {
    final db = sqlite3.open('${groups.path}/local_favorite_groups.db',
        mode: OpenMode.readOnly);
    try {
      final rows = db.select(
        'SELECT group_id FROM bindings '
        'WHERE storage_root_key = ? AND folder_name = ?',
        [favoriteGroupStorageRootKey(rootPath ?? primary.path), folder],
      );
      return rows.isEmpty ? null : rows.single['group_id'] as String;
    } finally {
      db.dispose();
    }
  }

  List<String> legacyTables({String? rootPath}) {
    final db = sqlite3.open('${rootPath ?? primary.path}/local_favorite.db');
    try {
      return db
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((row) => row['name'] as String)
          .toList();
    } finally {
      db.dispose();
    }
  }

  /// 直接在某个根里建一张同名物理夹表（模拟外部写者/真实第二根）。
  void createPhysicalFolder(String rootPath, String folder) {
    final db = sqlite3.open('$rootPath/local_favorite.db');
    try {
      db.execute('CREATE TABLE "$folder"(target text, name TEXT, author TEXT, '
          'type int, tags TEXT, cover_path TEXT, time TEXT, display_order int, '
          'primary key (target, type))');
    } finally {
      db.dispose();
    }
  }

  /// 提前挂上错误监听：被测 Future 可能在断言前完成，避免 unhandled async error
  /// 污染测试 zone。
  Future<Object?> guard(Future<void> future) =>
      future.then<Object?>((_) => null, onError: (Object error) => error);

  group('物理 commit 后 metadata 前崩溃', () {
    test('复制：重启后按 journal 补完 metadata，不产生第二副本', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      await service.addComicAsync('Src', _item('2'));

      const opId = 'crash-copy';
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId &&
            phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          gateHits++;
          throw StateError('fixture crash after physical commit');
        }
      });
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: 'copy legacyApplied gate必须真实命中一次');
      expect(legacyTables(), contains('Src（副本）'));
      expect(journalPhase(opId), 'legacyApplied');
      expect(service.hasFolder('Src（副本）'), isFalse);

      await restart();

      expect(journalPhase(opId), 'committed');
      expect(service.hasFolder('Src（副本）'), isTrue);
      expect(service.groupIdOfFolder('Src（副本）'), alpha);
      expect(service.getAllComics('Src（副本）'), hasLength(2));
      expect(service.isRestricted, isFalse);
      final recoveredReceipt = await journalReceipt(opId);
      expect(recoveredReceipt, isNotNull);

      final retry = await service.copyFolder(
        'Src',
        targetGroupId: alpha,
        opId: opId,
      );
      expect(retry.reusedExisting, isTrue);
      expect(retry.folderName, 'Src（副本）');
      expect(await journalReceipt(opId), recoveredReceipt);
      // 只补了一次：没有“副本2”。
      expect(
        service.allFolders
            .map((f) => f.folderName)
            .where((name) => name.startsWith('Src（副本')),
        ['Src（副本）'],
      );
    });

    test('新建夹：物理表已建、metadata 未提交 → 重启补 binding', () async {
      final alpha = await service.createGroup('Alpha');
      const opId = 'crash-create';
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId &&
            phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          gateHits++;
          throw StateError('fixture crash after create');
        }
      });
      await expectLater(
        service.createFolder('Fresh', groupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: 'create legacyApplied gate必须真实命中一次');
      expect(legacyTables(), contains('Fresh'));
      expect(service.hasFolder('Fresh'), isFalse);

      await restart();
      expect(service.hasFolder('Fresh'), isTrue);
      expect(service.groupIdOfFolder('Fresh'), alpha);
    });

    test('新建夹：prepare 后物理表未建 → 重启完成夹与归属并保留收据', () async {
      final alpha = await service.createGroup('Alpha');
      const opId = 'crash-before-physical';
      var gateHits = 0;
      String? gatedOpId;
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId && phase == LocalFavoriteGroupJournalPhase.prepared) {
          gateHits++;
          gatedOpId = op;
          throw StateError('fixture crash after prepare');
        }
      });
      await expectLater(
        service.createFolder('Fresh', groupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: 'prepared gate必须真实命中一次');
      expect(gatedOpId, opId);
      expect(journalPhase(opId), 'prepared');
      expect(legacyTables(), isNot(contains('Fresh')));

      await restart();

      expect(journalPhase(opId), 'committed');
      expect(legacyTables().where((table) => table == 'Fresh'), hasLength(1));
      expect(service.hasFolder('Fresh'), isTrue);
      expect(manager.folderNames, contains('Fresh'));
      expect(service.groupIdOfFolder('Fresh'), alpha);
      expect(service.isRestricted, isFalse);
      final recoveredReceipt = await journalReceipt(opId);
      expect(recoveredReceipt, isNotNull);

      // 再次重开同一sidecar必须保留同一提交收据，不重复创建物理夹。
      await restart();
      expect(journalPhase(opId), 'committed');
      expect(await journalReceipt(opId), recoveredReceipt);
      expect(legacyTables().where((table) => table == 'Fresh'), hasLength(1));
      expect(service.groupIdOfFolder('Fresh'), alpha);
    });

    test('重命名：物理已改名、metadata 未提交 → 重启补 binding 并保组归属', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Old', groupId: alpha);
      await service.addComicAsync('Old', _item('1'));
      String? opId;
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate(
          (actualOpId, phase) async {
        if (phase == LocalFavoriteGroupJournalPhase.legacyApplied &&
            gateHits == 0) {
          gateHits++;
          opId = actualOpId;
          throw StateError('fixture crash after rename');
        }
      });
      await expectLater(
        service.renameFolder('Old', 'New'),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: '改名legacyApplied gate必须真实命中一次');
      final actualOpId = opId!;
      expect(actualOpId, isNotEmpty);
      expect(journalPhase(actualOpId), 'legacyApplied');
      expect(legacyTables(), contains('New'));
      expect(legacyTables(), isNot(contains('Old')));
      expect(bindingGroup('Old'), alpha);
      expect(bindingGroup('New'), isNull);

      await restart();
      expect(journalPhase(actualOpId), 'committed');
      expect(service.hasFolder('New'), isTrue);
      expect(service.hasFolder('Old'), isFalse);
      expect(service.groupIdOfFolder('New'), alpha);
      expect(service.getAllComics('New'), hasLength(1));
    });

    test('删除：物理已删、metadata 未提交 → 重启清 binding', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Doomed', groupId: alpha);
      String? opId;
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate(
          (actualOpId, phase) async {
        if (phase == LocalFavoriteGroupJournalPhase.legacyApplied &&
            gateHits == 0) {
          gateHits++;
          opId = actualOpId;
          throw StateError('fixture crash after delete');
        }
      });
      await expectLater(
        service.deleteFolder('Doomed'),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: '删除legacyApplied gate必须真实命中一次');
      final actualOpId = opId!;
      expect(actualOpId, isNotEmpty);
      expect(journalPhase(actualOpId), 'legacyApplied');
      expect(legacyTables(), isNot(contains('Doomed')));
      expect(bindingGroup('Doomed'), alpha);

      await restart();
      expect(journalPhase(actualOpId), 'committed');
      expect(service.hasFolder('Doomed'), isFalse);
      expect(service.snapshot.groupById(alpha)?.folderCount, 0);
      expect(service.isRestricted, isFalse);
    });
  });

  group('双物理根：提交窗口逐根命中', () {
    test('双opened根第一根physicalCommitted故障：第二根未写、journal未legacyApplied，重启完成',
        () async {
      // 两根都真的存在同名逻辑夹：rename 会对每个打开的根各做一次物理提交。
      createPhysicalFolder(primary.path, 'Merge');
      createPhysicalFolder(secondary.path, 'Merge');
      await restart(roots: <String>[primary.path, secondary.path]);
      expect(manager.openedLegacyRoots, hasLength(2), reason: '前提：两个物理根都真实打开');
      await service.createGroup('Alpha');
      await service.ensureReady();
      expect(service.hasFolder('Merge'), isTrue);

      String? opId;
      final started = Completer<void>();
      final release = Completer<void>();
      final primaryKey = favoriteGroupStorageRootKey(primary.path);
      var hits = 0;
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (hitOp, window, {rootKey}) async {
          if (window == LocalFavoriteCommitWindow.preparePersisted) {
            opId = hitOp;
            return;
          }
          if (window != LocalFavoriteCommitWindow.physicalCommitted) return;
          hits++;
          if (rootKey == primaryKey) {
            if (!started.isCompleted) started.complete();
            await release.future;
            throw StateError('fixture: 第一根物理已提交后故障');
          }
        },
      );

      final pending = service.renameFolder('Merge', 'MergeRenamed');
      final hit = await started.future
          .then((_) => true)
          .timeout(const Duration(seconds: 15), onTimeout: () => false);
      expect(hit, isTrue, reason: '第一根physicalCommitted必须真实命中');
      // 等 gate 真的停住后第一根已经改名，第二根还没动。
      expect(opId, isNotNull);
      final actualOp = opId!;
      expect(hits, 1);
      expect(legacyTables(), contains('MergeRenamed'));
      expect(legacyTables(rootPath: secondary.path), contains('Merge'));
      expect(legacyTables(rootPath: secondary.path),
          isNot(contains('MergeRenamed')));
      expect(journalPhase(actualOp), 'prepared',
          reason: '第二根未提交前 journal 不得推进到 legacyApplied');

      release.complete();
      final error = await guard(pending);
      LocalFavoriteGroupService.debugSetCommitWindowHook(null);
      expect(error, isA<StateError>());
      expect(journalPhase(actualOp), 'prepared');
      expect(legacyTables(), contains('MergeRenamed'));
      expect(legacyTables(rootPath: secondary.path),
          isNot(contains('MergeRenamed')));
      expect(bindingGroup('Merge', rootPath: primary.path), isNull);

      await restart(roots: <String>[primary.path, secondary.path]);

      // 重启后按 journal 完成第二根并补 binding，两根都不留第二个夹。
      expect(journalPhase(actualOp), 'committed');
      for (final root in <String>[primary.path, secondary.path]) {
        final tables = legacyTables(rootPath: root);
        expect(tables.where((name) => name == 'MergeRenamed'), hasLength(1),
            reason: '根 $root 必须只有一个改名后的夹');
        expect(tables, isNot(contains('Merge')));
      }
      expect(service.hasFolder('MergeRenamed'), isTrue);
      expect(service.hasFolder('Merge'), isFalse);
      expect(service.isRestricted, isFalse);
      expect(
          service.groupIdOfFolder('MergeRenamed'), localFavoriteDefaultGroupId);
      final renamed = service.groups
          .where((group) => group.displayName == 'Alpha')
          .toList();
      expect(renamed, hasLength(1));
      expect(
          service.snapshot.groupById(renamed.single.groupId)?.folderCount, 0);
    });
  });

  group('冲突必须暴露', () {
    test('重命名两名同存：报冲突、不 drop 任何表、保持受限可重试', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('A', groupId: alpha);
      await service.addComicAsync('A', _item('1'));

      String? opId;
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate(
          (actualOpId, phase) async {
        if (phase == LocalFavoriteGroupJournalPhase.prepared && gateHits == 0) {
          gateHits++;
          opId = actualOpId;
          throw StateError('fixture stop before physical');
        }
      });
      await expectLater(
        service.renameFolder('A', 'B'),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: '重命名prepared gate必须真实命中一次');
      final actualOpId = opId!;
      expect(actualOpId, isNotEmpty);
      LocalFavoriteGroupService.debugSetOperationGate(null);

      // 外部写者（原应用/用户）在中断期间建了同名目标表：两名同存。
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      db.execute('CREATE TABLE "B"(target text, name TEXT, author TEXT, '
          'type int, tags TEXT, cover_path TEXT, time TEXT, display_order int, '
          'primary key (target, type))');
      db.dispose();

      await restart();
      // 恢复不能猜：两名都保留，操作保持受限。
      expect(legacyTables(), containsAll(<String>['A', 'B']));
      expect(service.isRestricted, isTrue);
      expect(service.restrictionReason, isNotNull);
      expect(journalPhase(actualOpId), isNot('committed'));

      // 冲突解除后，再次重启让恢复重跑同一 opId 并完成。
      final clean = sqlite3.open('${primary.path}/local_favorite.db');
      clean.execute('DROP TABLE "B"');
      clean.dispose();
      await restart();
      expect(journalPhase(actualOpId), 'committed');
      expect(service.isRestricted, isFalse);
      expect(service.hasFolder('B'), isTrue);
      expect(service.hasFolder('A'), isFalse);
      expect(service.groupIdOfFolder('B'), alpha);
      expect(service.getAllComics('B'), hasLength(1));
    });

    test('复制行数不符：报冲突且不覆盖目标表', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      await service.addComicAsync('Src', _item('2'));

      const opId = 'conflict-copy-rows';
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId &&
            phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          gateHits++;
          throw StateError('fixture crash after copy');
        }
      });
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: '冲突复制gate必须真实命中一次');
      LocalFavoriteGroupService.debugSetOperationGate(null);

      // 外部删掉一行，使物理内容与 journal 记录不一致。
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      db.execute('DELETE FROM "Src（副本）" WHERE target = ?', ['1']);
      db.dispose();

      await restart();
      expect(service.isRestricted, isTrue);
      // 目标表没有被 drop/重建：仍是外部改过的那一行。
      final verify = sqlite3.open('${primary.path}/local_favorite.db');
      final rows = verify.select('SELECT target FROM "Src（副本）"');
      verify.dispose();
      expect(rows, hasLength(1));
      expect(rows.single['target'], '2');
      expect(service.hasFolder('Src（副本）'), isFalse);
    });
  });

  group('terminal 窗口与重复收据', () {
    test('metadataCommitted 后故障：重启不重放物理写，收据与目标库稳定', () async {
      await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      await service.addComicAsync('Src', _item('2'));

      const opId = 'crash-after-metadata';
      final started = Completer<void>();
      final release = Completer<void>();
      var hits = 0;
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (hitOp, window, {rootKey}) async {
          if (hitOp != opId) return;
          if (window != LocalFavoriteCommitWindow.metadataCommitted) return;
          hits++;
          if (!started.isCompleted) started.complete();
          await release.future;
          throw StateError('fixture: metadata 已提交后故障');
        },
      );

      final alpha = service.groups.firstWhere((g) => g.displayName == 'Alpha');
      final pending =
          service.copyFolder('Src', targetGroupId: alpha.groupId, opId: opId);
      final hit = await started.future
          .then((_) => true)
          .timeout(const Duration(seconds: 15), onTimeout: () => false);
      expect(hit, isTrue, reason: 'metadataCommitted 窗口必须真实命中');
      expect(hits, 1);

      // 真实状态：journal 已经 committed、binding 已在组库、物理表已写入。
      expect(journalPhase(opId), 'committed');
      expect(bindingGroup('Src（副本）'), alpha.groupId);
      final rowsDb = sqlite3.open('${primary.path}/local_favorite.db',
          mode: OpenMode.readOnly);
      final rowsBefore = rowsDb
          .select('SELECT target FROM "Src（副本）" ORDER BY target')
          .map((row) => row['target'] as String)
          .toList();
      rowsDb.dispose();
      expect(rowsBefore, <String>['1', '2']);
      final receiptBefore = await journalReceipt(opId);
      expect(receiptBefore, isNotNull);
      // 收据已确立的情况下，故障点之后的重启只能做终态清理；这里先记下
      // 物理行集合与收据，重启后逐字对比。

      release.complete();
      final error = await guard(pending);
      LocalFavoriteGroupService.debugSetCommitWindowHook(null);
      expect(error, isA<StateError>());

      await restart();

      // 重启只做终态清理（收据已确立），不重放物理写入：行集合与收据都不变。
      expect(journalPhase(opId), 'committed');
      final db = sqlite3.open('${primary.path}/local_favorite.db',
          mode: OpenMode.readOnly);
      final rowsAfter = db
          .select('SELECT target FROM "Src（副本）" ORDER BY target')
          .map((row) => row['target'] as String)
          .toList();
      db.dispose();
      expect(rowsAfter, rowsBefore, reason: '恢复不得重放物理写或造第二份行');
      expect(await journalReceipt(opId), receiptBefore,
          reason: '已确立的提交收据必须逐字稳定');
      expect(service.hasFolder('Src（副本）'), isTrue);
      expect(service.groupIdOfFolder('Src（副本）'), alpha.groupId);
      expect(service.isRestricted, isFalse);
      expect(
        service.allFolders
            .map((folder) => folder.folderName)
            .where((name) => name.startsWith('Src（副本')),
        <String>['Src（副本）'],
      );
    });

    test('terminalCleaned observer 抛错：操作仍报成功且收据已确立', () async {
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      final alpha = await service.createGroup('Alpha');

      const opId = 'observer-throws';
      var hits = 0;
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (hitOp, window, {rootKey}) async {
          if (hitOp != opId) return;
          if (window != LocalFavoriteCommitWindow.terminalCleaned) return;
          hits++;
          throw StateError('fixture: terminal observer 抛错');
        },
      );

      final result =
          await service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      LocalFavoriteGroupService.debugSetCommitWindowHook(null);

      expect(hits, 1, reason: 'terminalCleaned 窗口必须真实命中一次');
      expect(result.folderName, 'Src（副本）');
      expect(result.insertedRows, 1);
      expect(result.reusedExisting, isFalse);
      expect(service.hasFolder('Src（副本）'), isTrue);
      expect(service.groupIdOfFolder('Src（副本）'), alpha);
      expect(journalPhase(opId), 'committed');
      expect(await journalReceipt(opId), isNotNull);
      expect(service.isRestricted, isFalse);
      expect(legacyTables().where((name) => name == 'Src（副本）'), hasLength(1));

      // 观察者失败不得撤销提交：再重启也不会变成失败或产生副本。
      await restart();
      expect(journalPhase(opId), 'committed');
      expect(
        service.allFolders
            .map((folder) => folder.folderName)
            .where((name) => name.startsWith('Src（副本')),
        <String>['Src（副本）'],
      );
      expect(service.isRestricted, isFalse);
    });
  });

  group('恢复先于 schema 修补', () {
    test('pending恢复先于schema修补：prepare新夹后重启先落legacy再迁移旧表', () async {
      // 造一张“老版本”夹表：缺 display_order、主键顺序不同。它在恢复/修补期间
      // 都必须原样保留，不能被当成“已删除夹”或补默认归属。
      final legacy = sqlite3.open('${primary.path}/local_favorite.db');
      legacy.execute('CREATE TABLE "Ancient"(target text, name TEXT, '
          'author TEXT, type int, tags TEXT, cover_path TEXT, time TEXT)');
      legacy.execute(
        'INSERT INTO "Ancient"(target, name, author, type, tags, cover_path, time) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        ['9001', 'OldRow', 'OldAuthor', 2, 't', '', '2019-01-01 00:00:00'],
      );
      legacy.dispose();

      // 留一条“prepare 已落盘、物理表未建”的pending：重启必须先按journal完成新夹，
      // 再对 Ancient 执行 schema 修补。
      const opId = 'pre-schema-pending';
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId && phase == LocalFavoriteGroupJournalPhase.prepared) {
          gateHits++;
          throw StateError('fixture stop after prepare');
        }
      });
      await expectLater(
        service.createFolder('Fresh', opId: opId),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: 'pre-schema prepared gate必须真实命中一次');
      LocalFavoriteGroupService.debugSetOperationGate(null);
      expect(journalPhase(opId), 'prepared');
      expect(legacyTables(), contains('Ancient'));
      expect(legacyTables(), isNot(contains('Fresh')));

      await restart();

      // pre-schema恢复先完成；Fresh按prepare输入落盘并进入默认组。
      expect(journalPhase(opId), 'committed');
      expect(service.hasFolder('Fresh'), isTrue);
      expect(service.groupIdOfFolder('Fresh'), localFavoriteDefaultGroupId);
      expect(service.isRestricted, isFalse);

      // 老表完成schema修补后仍可读，行数据未丢；未绑定夹按默认组解释。
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      final rows = db.select('SELECT target, name FROM "Ancient"');
      db.dispose();
      expect(rows, hasLength(1));
      expect(rows.single['name'], 'OldRow');
      expect(service.hasFolder('Ancient'), isTrue);
      expect(service.groupIdOfFolder('Ancient'), localFavoriteDefaultGroupId);
    });
  });

  group('生命周期', () {
    test('dispose 在飞操作上先 settle，不截断已提交结果', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));

      // 用 gate 确认复制**已经进入队列并 prepare 落盘**，再请求关闭：这样
      // “dispose 排在已入队操作之后”是确定事实，而不是靠时序碰运气。
      const opId = 'dispose-inflight';
      var gateHits = 0;
      final prepared = Completer<void>();
      final release = Completer<void>();
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId && phase == LocalFavoriteGroupJournalPhase.prepared) {
          gateHits++;
          prepared.complete();
          await release.future;
        }
      });
      final future =
          service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      await prepared.future;
      expect(gateHits, 1, reason: 'dispose用prepared gate必须真实命中一次');

      // 请求关闭：必须等队列排空而不是在飞句柄上 dispose。
      final disposed = manager.dispose();
      release.complete();
      final result = await future;
      await disposed;
      expect(result.folderName, 'Src（副本）');

      final db = sqlite3.open('${primary.path}/local_favorite.db');
      expect(db.select('SELECT * FROM "Src（副本）"'), hasLength(1));
      db.dispose();
    });

    test('重 init 后服务重读同一 sidecar，组与归属不丢', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Keep', groupId: alpha);
      await manager.init(dataRoots: [primary.path]);
      await service.ensureReady();
      expect(service.snapshot.groupById(alpha)?.displayName, 'Alpha');
      expect(service.groupIdOfFolder('Keep'), alpha);
    });

    test('切根请求先等在飞操作 settle，之后才写配置', () async {
      // 本用例断言的契约是“切根后上下文仍指向**同一个** sidecar”。sidecar 的解析
      // 根是受管 data root（切根时会按新的受管根重解析），因此这里必须让本用例的
      // groupRootPath 与受管 primary root 对齐；否则等于人为把 sidecar 放到第三个
      // 目录，切根后必然换库，测的就不再是“同一 sidecar”这条契约。
      await manager.dispose();
      await service.debugReset();
      await service.init(
        dataRoots: <String>[primary.path],
        groupRootPath: primary.path,
        contextIndexDirectory: contexts.path,
      );
      await manager.init(dataRoots: <String>[primary.path]);

      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src', groupId: alpha);
      await service.addComicAsync('Src', _item('1'));

      const opId = 'switch-blocking';
      var gateHits = 0;
      final blocked = Completer<void>();
      final reached = Completer<void>();
      // 失败路径也必须放行 gate，否则 tearDown 会卡在未完成的在飞操作上。
      addTearDown(() {
        if (!blocked.isCompleted) blocked.complete();
      });
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId &&
            phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          gateHits++;
          reached.complete();
          await blocked.future;
        }
      });
      final copyFuture =
          service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      await reached.future;
      expect(gateHits, 1, reason: '切根等待用legacyApplied gate必须命中一次');

      var persisted = false;
      var switchDone = false;
      final switchFuture = service
          .requestManagedDataRootSwitch(
            nextMode: managedDataSourceModeCurrentOnly,
            nextOverridePath: primary.path,
            persistConfiguration: () async {
              persisted = true;
            },
          )
          .whenComplete(() => switchDone = true);

      // 在飞操作还没 settle：切换必须**停在这里**，绝不能先把新配置写下去。
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(persisted, isFalse);
      expect(switchDone, isFalse);

      blocked.complete();
      final copy = await copyFuture;
      await switchFuture;
      expect(copy.folderName, 'Src（副本）');
      expect(persisted, isTrue);
      expect(switchDone, isTrue);
      // 切换后上下文仍指向同一 sidecar，组与归属不丢。
      expect(service.isReady, isTrue);
      expect(service.snapshot.groupById(alpha)?.displayName, 'Alpha');
      expect(service.hasFolder('Src（副本）'), isTrue);
    });
  });

  group('pending 索引', () {
    test('prepare 写索引、提交后清除；旧 sidecar 路径可从索引定位', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      const opId = 'index-op';
      var gateHits = 0;
      final blocked = Completer<void>();
      final reached = Completer<void>();
      // 失败路径也要放行 gate，避免 tearDown 卡在未完成的在飞操作上。
      addTearDown(() {
        if (!blocked.isCompleted) blocked.complete();
      });
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId &&
            phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          gateHits++;
          reached.complete();
          await blocked.future;
        }
      });
      final future =
          service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      await reached.future;
      expect(gateHits, 1, reason: 'pending索引gate必须真实命中一次');

      final indexFile =
          File('${contexts.path}/favorite_group_pending_context.json');
      expect(await indexFile.exists(), isTrue);
      final text = await indexFile.readAsString();
      expect(text, contains(opId));
      // 索引里存的是 JSON 转义后的路径（Windows 反斜杠被写成 `\\`），
      // 直接拿原始路径做子串匹配在 Windows 上必然失败；解出来再规范化比较。
      final decoded = jsonDecode(text) as Map<String, dynamic>;
      final entries = (decoded['entries'] as List).cast<Map<String, dynamic>>();
      expect(entries, isNotEmpty);
      final sidecarPath = entries
          .map((entry) => entry['sidecar_path'] as String)
          .firstWhere((path) => path.contains('local_favorite_groups.db'));
      expect(
        p.normalize(p.absolute(sidecarPath)),
        p.normalize(
            p.absolute(p.join(groups.path, 'local_favorite_groups.db'))),
        reason: '索引必须记录本次 sidecar 的真实绝对路径',
      );

      blocked.complete();
      await future;
      expect(await indexFile.exists(), isFalse);
    });
  });

  group('旧版遗留：prepare 后名称冲突的记录在升级后可解除', () {
    test('创建夹的旧 prepared 撞上大小写同名对象：放弃该操作、保留已有数据并解除受限',
        () async {
      await service.createFolder('Keep');
      await service.addComicAsync('Keep', _item('keep-1'));

      String? opId;
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (op, window, {rootKey}) async {
          if (window == LocalFavoriteCommitWindow.preparePersisted) {
            opId = op;
            throw StateError('fixture: prepare 后中断（旧版本在此处被同名表拒绝）');
          }
        },
      );
      await expectLater(
        service.createFolder('a'),
        throwsA(isA<StateError>()),
      );
      LocalFavoriteGroupService.debugSetCommitWindowHook(null);
      expect(opId, isNotNull);
      final journalId = opId!;
      expect(journalPhase(journalId), 'prepared');
      expect(legacyTables(), isNot(contains('a')));

      // 旧版本留下的现场：同库已有一个大小写不同的同名对象。
      createPhysicalFolder(primary.path, 'A');
      await restart();

      expect(service.isRestricted, isFalse,
          reason: '旧 prepared 的名称冲突应被识别并放弃，而不是永久受限');
      expect(service.pendingOperationIds, isEmpty);
      expect(journalPhase(journalId), 'committed');
      expect(legacyTables().where((name) => name == 'A'), hasLength(1));
      expect(legacyTables(), isNot(contains('a')));
      expect(service.hasFolder('a'), isFalse);
      expect(service.hasFolder('Keep'), isTrue);
      expect(service.getAllComics('Keep'), hasLength(1));

      // 解除后普通结构写重新可用。
      await service.createFolder('B');
      expect(service.hasFolder('B'), isTrue);
    });

    test('重命名的旧 prepared 撞上大小写同名对象：两张表都保留、解除受限后可继续写',
        () async {
      await service.createFolder('Keep');
      await service.addComicAsync('Keep', _item('keep-1'));
      await service.createFolder('Beta');

      String? opId;
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (op, window, {rootKey}) async {
          if (window == LocalFavoriteCommitWindow.preparePersisted) {
            opId = op;
            throw StateError('fixture: prepare 后中断（旧版本在此处被同名表拒绝）');
          }
        },
      );
      await expectLater(
        service.renameFolder('Beta', 'Gamma'),
        throwsA(isA<StateError>()),
      );
      LocalFavoriteGroupService.debugSetCommitWindowHook(null);
      expect(opId, isNotNull);
      final journalId = opId!;
      expect(journalPhase(journalId), 'prepared');
      expect(legacyTables(), contains('Beta'));

      // 旧版本留下的现场：目标名已被一个大小写不同的对象占用。
      createPhysicalFolder(primary.path, 'GAMMA');
      await restart();

      expect(service.isRestricted, isFalse,
          reason: '旧 prepared 的名称冲突应被识别并放弃，而不是永久受限');
      expect(service.pendingOperationIds, isEmpty);
      expect(journalPhase(journalId), 'committed');
      expect(legacyTables(), containsAll(<String>['Beta', 'GAMMA', 'Keep']));
      expect(legacyTables(), isNot(contains('Gamma')));
      expect(service.hasFolder('Beta'), isTrue);
      expect(service.hasFolder('Gamma'), isFalse);
      expect(service.getAllComics('Keep'), hasLength(1));

      await service.renameFolder('Beta', 'Delta');
      expect(service.hasFolder('Delta'), isTrue);
      expect(service.hasFolder('Beta'), isFalse);
    });
  });
}
