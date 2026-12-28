// 收藏分组服务的主路径测试：组/夹增删改排、移动、复制、清空、pending 隐藏。
//
// 全部使用**真实 SQLite** 与真实临时根（不 mock store、不 mock 队列）：
// 服务的价值就在跨库协调与恢复，用假实现测不出任何一条不变量。
//
// 隔离方式：每个用例一个 workspace 子目录，`init(dataRoots:, groupRootPath:,
// contextIndexDirectory:)` 显式固定，避免误用 `App` 的真实根。

import 'dart:async';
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
import 'package:picakeep/foundation/local_favorite_groups_store.dart';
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

FavoriteItem _item(
  String id, {
  FavoriteType type = const FavoriteType(2),
  String name = 'Fixture',
  String author = 'Author',
  String time = '2026-01-02 03:04:05',
}) =>
    FavoriteItem(
      target: id,
      name: name,
      coverPath: '',
      author: author,
      type: type,
      tags: const ['tag1'],
    )..time = time;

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
    workspace = await Directory.systemTemp.createTemp('pk06_groups_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
  });

  setUp(() async {
    final base = '${workspace.path}/${serial++}';
    primary = await Directory('$base/primary').create(recursive: true);
    secondary = await Directory('$base/secondary').create(recursive: true);
    groups = await Directory('$base/groups').create(recursive: true);
    contexts = await Directory('$base/contexts').create(recursive: true);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(primary.path);
    await service.debugReset();
    // 顺序与服务契约一致：先固定 sidecar 上下文，再让 manager 打开 legacy 两库。
    // 反过来会让 prepareForManagerInitialization 用 ambient 默认目录先开一次，
    // 测试的隔离目录就失效了。
    await service.init(
      dataRoots: [primary.path],
      groupRootPath: groups.path,
      contextIndexDirectory: contexts.path,
    );
    await manager.init(dataRoots: [primary.path]);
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

  /// 用**同一批真实目录**重新打开（“重启”），盘上的库与 journal 全部保留。
  Future<void> reopen() async {
    LocalFavoriteGroupService.debugSetOperationGate(null);
    await manager.dispose();
    await service.debugReset();
    await service.init(
      dataRoots: [primary.path],
      groupRootPath: groups.path,
      contextIndexDirectory: contexts.path,
    );
    await manager.init(dataRoots: [primary.path]);
  }

  group('组结构', () {
    test('默认组恒存在且不可删；新建/改名/排序可重启恢复', () async {
      expect(service.defaultGroupId, localFavoriteDefaultGroupId);
      final snapshot = service.snapshot;
      expect(snapshot.groups, hasLength(1));
      expect(snapshot.groups.single.isDefault, isTrue);

      final alpha = await service.createGroup('Alpha');
      final beta = await service.createGroup('Beta');
      expect(service.groups.map((g) => g.displayName), ['默认', 'Alpha', 'Beta']);

      await service.renameGroup(alpha, 'Alpha2');
      expect(
          service.groups.map((g) => g.displayName), ['默认', 'Alpha2', 'Beta']);

      await service.reorderGroups([beta, localFavoriteDefaultGroupId, alpha]);
      expect(service.groups.map((g) => g.groupId),
          [beta, localFavoriteDefaultGroupId, alpha]);

      // 默认组保护：业务 API 必须拒绝，不能静默成功。
      await expectLater(
        service.deleteGroup(localFavoriteDefaultGroupId),
        throwsA(isA<LocalFavoriteGroupProtectedException>()),
      );

      // 重启（重开 sidecar）后组与顺序仍在。
      await service.debugReset();
      await service.init(
        dataRoots: [primary.path],
        groupRootPath: groups.path,
        contextIndexDirectory: contexts.path,
      );
      expect(
          service.groups.map((g) => g.displayName), ['Beta', '默认', 'Alpha2']);
    });

    test('组名 NOCASE 唯一，空名被拒绝', () async {
      await service.createGroup('Alpha');
      await expectLater(
        service.createGroup('alpha'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
      await expectLater(
        service.createGroup('   '),
        throwsA(isA<LocalFavoriteGroupNameInvalidException>()),
      );
    });

    test('删组把全部 binding（含休眠根）迁默认组且不删夹', () async {
      // 先在副库建一个夹并绑定到 alpha，再把上下文切回只含主库。
      await manager.init(dataRoots: [secondary.path]);
      await service.debugReset();
      await service.init(
        dataRoots: [secondary.path],
        groupRootPath: groups.path,
        contextIndexDirectory: contexts.path,
      );
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Sleepy', groupId: alpha);
      expect(service.foldersOf(alpha).map((f) => f.folderName), ['Sleepy']);

      // 切回主库（副库变休眠根）。
      await manager.init(dataRoots: [primary.path]);
      await service.debugReset();
      await service.init(
        dataRoots: [primary.path],
        groupRootPath: groups.path,
        contextIndexDirectory: contexts.path,
      );
      await service.createFolder('Awake', groupId: alpha);

      await service.deleteGroup(alpha);
      expect(service.snapshot.groupById(alpha), isNull);
      // 休眠根上的夹仍在物理库里，binding 已迁默认组。
      final db = sqlite3.open('${secondary.path}/local_favorite.db');
      final tables = db
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((row) => row['name'] as String)
          .toList();
      db.dispose();
      expect(tables, contains('Sleepy'));
      expect(service.groupIdOfFolder('Awake'), localFavoriteDefaultGroupId);
    });
  });

  group('夹结构', () {
    test('新建夹默认进默认组；显式 groupId 只影响新夹', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('A');
      await service.createFolder('B', groupId: alpha);
      expect(service.groupIdOfFolder('A'), localFavoriteDefaultGroupId);
      expect(service.groupIdOfFolder('B'), alpha);
      // 已有夹不会被“无 groupId 的新建”重置归属。
      await service.createFolder('C');
      expect(service.groupIdOfFolder('B'), alpha);
    });

    test('重命名保留组归属与组内顺序', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('One', groupId: alpha);
      await service.createFolder('Two', groupId: alpha);
      await service.renameFolder('One', 'OneRenamed');
      expect(service.foldersOf(alpha).map((f) => f.folderName),
          ['OneRenamed', 'Two']);
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      expect(
        db
            .select("SELECT name FROM sqlite_master WHERE type='table'")
            .map((row) => row['name'] as String),
        containsAll(<String>['OneRenamed', 'Two']),
      );
      db.dispose();
    });

    test('删除夹清 binding；重名与不存在都明确报错', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Gone', groupId: alpha);
      await service.deleteFolder('Gone');
      expect(service.hasFolder('Gone'), isFalse);
      expect(service.snapshot.groupById(alpha)?.folderCount, 0);
      await expectLater(
        service.deleteFolder('Gone'),
        throwsA(isA<LocalFavoriteGroupNotFoundException>()),
      );
      await service.createFolder('Keep');
      await expectLater(
        service.createFolder('Keep'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
    });

    test('跨组移动只改归属，不搬物理库、不复制漫画', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Mover');
      await service.addComicAsync('Mover', _item('1'));
      final before = service.getAllComics('Mover').length;
      await service.moveFolders(folders: ['Mover'], targetGroupId: alpha);
      expect(service.groupIdOfFolder('Mover'), alpha);
      expect(service.getAllComics('Mover'), hasLength(before));
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      expect(db.select('SELECT * FROM "Mover"'), hasLength(before));
      db.dispose();
    });

    test('组内夹排序写 folderOrder，不改物理夹', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('X', groupId: alpha);
      await service.createFolder('Y', groupId: alpha);
      expect(service.foldersOf(alpha).map((f) => f.folderName), ['X', 'Y']);
      await service.reorderFolders(alpha, ['Y', 'X']);
      expect(service.foldersOf(alpha).map((f) => f.folderName), ['Y', 'X']);
      await expectLater(
        service.reorderFolders(alpha, ['Y']),
        throwsA(isA<LocalFavoriteGroupOrderException>()),
      );
    });
  });

  group('复制', () {
    test('保元数据/time/顺序，追加目标组末尾，不复制 folder_sync', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src',
          _item('1', name: 'First', author: 'A1', time: '2020-01-01 00:00:00'));
      await service.addComicAsync(
          'Src',
          _item('2',
              name: 'Second', author: 'A2', time: '2021-02-02 00:00:00'));

      final result = await service.copyFolder('Src', targetGroupId: alpha);
      expect(result.folderName, 'Src（副本）');
      expect(result.insertedRows, 2);
      expect(result.reusedExisting, isFalse);
      expect(service.groupIdOfFolder('Src（副本）'), alpha);
      expect(service.foldersOf(alpha).map((f) => f.folderName), ['Src（副本）']);

      final copied = service.getAllComics('Src（副本）');
      expect(copied.map((c) => c.name), ['First', 'Second']);
      expect(copied.map((c) => c.time),
          ['2020-01-01 00:00:00', '2021-02-02 00:00:00']);
      expect(copied.map((c) => c.author), ['A1', 'A2']);

      // 源不变；副本无 folder_sync 记录。
      expect(service.getAllComics('Src'), hasLength(2));
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      expect(
        db.select(
            "SELECT * FROM folder_sync WHERE folder_name = ?", ['Src（副本）']),
        isEmpty,
      );
      db.dispose();
    });

    test('同名副本递增，绝不覆盖已有夹', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      final first = await service.copyFolder('Src', targetGroupId: alpha);
      final second = await service.copyFolder('Src', targetGroupId: alpha);
      expect(first.folderName, 'Src（副本）');
      expect(second.folderName, 'Src（副本2）');
      expect(service.hasFolder('Src'), isTrue);
    });

    test('prepare 前可取消；prepare 后取消无效且继续完成', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));

      final cancelled = LocalFavoriteOperationToken();
      expect(cancelled.cancel(), isTrue);
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, token: cancelled),
        throwsA(isA<LocalFavoriteGroupCancelledException>()),
      );
      expect(service.hasFolder('Src（副本）'), isFalse);

      final token = LocalFavoriteOperationToken();
      final gate = Completer<void>();
      final reached = Completer<void>();
      var gateHits = 0;
      String? preparedOpId;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase == LocalFavoriteGroupJournalPhase.prepared) {
          gateHits++;
          preparedOpId = opId;
          if (!reached.isCompleted) reached.complete();
          await gate.future;
        }
      });
      final future =
          service.copyFolder('Src', targetGroupId: alpha, token: token);
      await reached.future;
      expect(gateHits, 1);
      final preparedJournal =
          await service.storeOrNull!.findJournal(preparedOpId!);
      expect(preparedJournal?.phase, LocalFavoriteGroupJournalPhase.prepared);
      // 已 prepare：取消不再生效。
      expect(token.canCancel, isFalse);
      expect(token.cancel(), isFalse);
      gate.complete();
      final result = await future;
      expect(result.reusedExisting, isFalse);
      expect(service.hasFolder(result.folderName), isTrue);
    });

    test('同一 opId 重试复用既有副本，不造第二份', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      const opId = 'fixed-copy-op';
      final first =
          await service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      final again =
          await service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      expect(again.reusedExisting, isTrue);
      expect(again.folderName, first.folderName);
      final names = service.allFolders.map((f) => f.folderName).toList();
      expect(names.where((name) => name.startsWith('Src（副本')), hasLength(1));
    });

    test('prepared失败后固定opId重试恢复唯一副本并保留收据', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await manager.addComic('Src', _item('1'));
      await manager.addComic('Src', _item('2'));

      const opId = 'prepared-copy-retry';
      var gateHits = 0;
      String? gatedOpId;
      LocalFavoriteGroupService.debugSetOperationGate(
          (actualOpId, phase) async {
        if (actualOpId == opId &&
            phase == LocalFavoriteGroupJournalPhase.prepared) {
          gateHits++;
          gatedOpId = actualOpId;
          throw StateError('fixture crash after prepared');
        }
      });
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1, reason: 'copy prepared gate必须真实命中一次');
      expect(gatedOpId, opId);
      final prepared = await service.storeOrNull!.findJournal(opId);
      expect(prepared?.phase, LocalFavoriteGroupJournalPhase.prepared);
      expect(prepared?.input['source_folder'], 'Src');
      expect(prepared?.input['target_folder'], 'Src（副本）');
      expect(service.pendingOperationIds, contains(opId));
      final beforeRetry = sqlite3.open('${primary.path}/local_favorite.db');
      expect(
        beforeRetry.select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
          ['Src（副本）'],
        ),
        isEmpty,
      );
      beforeRetry.dispose();

      LocalFavoriteGroupService.debugSetOperationGate(null);
      final resumed = await service.copyFolder(
        'Src',
        targetGroupId: alpha,
        opId: opId,
      );
      expect(resumed.folderName, 'Src（副本）');
      expect(resumed.insertedRows, 2);
      expect(service.pendingOperationIds, isEmpty);
      expect(service.groupIdOfFolder('Src（副本）'), alpha);
      expect(manager.getAllComics('Src（副本）'), hasLength(2));
      final committed = await service.storeOrNull!.findJournal(opId);
      expect(committed?.phase, LocalFavoriteGroupJournalPhase.committed);
      final receipt = committed?.receiptJson;
      expect(receipt, isNotNull);

      final retry = await service.copyFolder(
        'Src',
        targetGroupId: alpha,
        opId: opId,
      );
      expect(retry.reusedExisting, isTrue);
      expect(retry.folderName, 'Src（副本）');
      expect(
          (await service.storeOrNull!.findJournal(opId))?.receiptJson, receipt);
      expect(
        service.allFolders
            .map((folder) => folder.folderName)
            .where((name) => name.startsWith('Src（副本')),
        ['Src（副本）'],
      );
    });

    test('gate 抛异常时停在已落库阶段：新夹不可见、结构操作被拒，重启后恢复', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      const opId = 'failing-copy-op';
      var gateHits = 0;
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId &&
            phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          gateHits++;
          throw StateError('fixture: stop before metadata');
        }
      });
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      expect(gateHits, 1);
      expect((await service.storeOrNull!.findJournal(opId))?.phase,
          LocalFavoriteGroupJournalPhase.legacyApplied);
      // 物理表已写入但 metadata 未提交：新夹对 manager 不可见，且相关结构操作被拒。
      expect(service.hasFolder('Src（副本）'), isFalse);
      expect(manager.folderNames, isNot(contains('Src（副本）')));
      expect(service.isRestricted, isTrue);
      await expectLater(
        service.createFolder('Another'),
        throwsA(isA<LocalFavoriteGroupBusyException>()),
      );

      // 重启（同一批真实根）由 journal 续跑，而不是在进程内“重试即完成”。
      await reopen();
      expect(service.isRestricted, isFalse);
      expect(service.hasFolder('Src（副本）'), isTrue);
      expect(service.groupIdOfFolder('Src（副本）'), alpha);

      // 已提交的同 opId：复用既有副本，不再造第二份。
      final again =
          await service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      expect(again.reusedExisting, isTrue);
      expect(again.folderName, 'Src（副本）');
    });
  });

  group('pending 隐藏', () {
    test('物理已提交、metadata 未提交的新夹在全部公开读里不可见', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Src');
      await service.addComicAsync('Src', _item('1'));
      const opId = 'hidden-op';
      var gateHits = 0;
      final blocked = Completer<void>();
      final reached = Completer<void>();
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

      expect(gateHits, 1, reason: '物理提交后metadata前gate必须真实命中');
      expect(service.pendingFolderNames, contains('Src（副本）'));
      expect(service.hasFolder('Src（副本）'), isFalse);
      expect(manager.folderNames, isNot(contains('Src（副本）')));
      expect(manager.visibleFolderNames, isNot(contains('Src（副本）')));
      expect(manager.count('Src（副本）'), 0);
      expect(manager.getAllComics('Src（副本）'), isEmpty);
      expect(manager.comicExists('Src（副本）', '1', FavoriteType.jm.key), isFalse);
      expect(manager.maxValue('Src（副本）'), 0);
      expect(manager.minValue('Src（副本）'), 0);
      expect(manager.search('Src（副本）'), isEmpty);
      expect(manager.isExist('1'), isTrue); // 源夹仍可读
      expect(
          manager.existsMany(['1', 'missing']), {'1': true, 'missing': false});
      expect(manager.isComicFavorited('1', FavoriteType.jm), isTrue);

      blocked.complete();
      await future;
      expect(service.pendingFolderNames, isEmpty);
      expect(manager.folderNames, contains('Src（副本）'));
      expect(manager.count('Src（副本）'), 1);
      expect(manager.getAllComics('Src（副本）'), hasLength(1));
      expect(manager.comicExists('Src（副本）', '1', FavoriteType.jm.key), isTrue);
      // 复制按 0 基重编号 display_order（worker 逐行写入 `values[7] = inserted`），
      // 单行副本的 max/min 都是 0；隐藏期与完成后的期望必须同口径。
      expect(manager.maxValue('Src（副本）'), 0);
      expect(manager.minValue('Src（副本）'), 0);
      expect(manager.isExist('1'), isTrue);
      expect(
          manager.existsMany(['1', 'missing']), {'1': true, 'missing': false});
      expect(manager.isComicFavorited('1', FavoriteType.jm), isTrue);

      await reopen();
      expect(service.pendingFolderNames, isEmpty);
      expect(manager.count('Src（副本）'), 1);
      expect(manager.getAllComics('Src（副本）'), hasLength(1));
      expect(manager.comicExists('Src（副本）', '1', FavoriteType.jm.key), isTrue);
      expect(manager.maxValue('Src（副本）'), 0);
      expect(manager.minValue('Src（副本）'), 0);
      expect(manager.isExist('1'), isTrue);
      expect(
          manager.existsMany(['1', 'missing']), {'1': true, 'missing': false});
      expect(manager.isComicFavorited('1', FavoriteType.jm), isTrue);
    });

    test('pending公开门保留其它夹同target异type来源且不泄露pending徽标/order', () async {
      await service.createFolder('Committed');
      await manager.addComic(
          'Committed', _item('same-id', type: FavoriteType.hitomi));
      expect(manager.isComicFavorited('same-id', FavoriteType.hitomi), isTrue);
      expect(manager.isComicFavorited('same-id', FavoriteType.jm), isFalse);
      expect(manager.isExist('pending-only'), isFalse);

      const opId = 'pending-query-op';
      var gateHits = 0;
      final blocked = Completer<void>();
      final reached = Completer<void>();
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
      final future = service.createFolder('Pending', opId: opId);
      await reached.future;
      expect(gateHits, 1, reason: 'pending读回归必须命中物理提交后的真实gate');

      // 在真实新表中放两行，明确其物理 order 已提交但组metadata尚未提交。
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      db.execute(
        'INSERT INTO "Pending" '
        '(target, name, author, type, tags, cover_path, time, display_order) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        ['pending-only', 'Pending', 'Author', 2, '', '', '2026-01-01', 17],
      );
      db.execute(
        'INSERT INTO "Pending" '
        '(target, name, author, type, tags, cover_path, time, display_order) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        ['same-id', 'Pending JM', 'Author', 2, '', '', '2026-01-01', 23],
      );
      expect(
          db
              .select('SELECT target FROM "Pending" ORDER BY display_order')
              .map((row) => row['target']),
          ['pending-only', 'same-id']);
      db.dispose();
      final journal = await service.storeOrNull!.findJournal(opId);
      expect(journal?.phase, LocalFavoriteGroupJournalPhase.legacyApplied);
      expect(service.pendingFolderNames, contains('Pending'));
      // 强制失效先前的已提交缓存，使下面的false来自pending过滤后的重建。
      manager.notifyFoldersChanged();

      expect(manager.count('Pending'), 0);
      expect(manager.getAllComics('Pending'), isEmpty);
      expect(
          manager.comicExists('Pending', 'pending-only', FavoriteType.jm.key),
          isFalse);
      expect(manager.comicExists('Pending', 'same-id', FavoriteType.jm.key),
          isFalse);
      expect(manager.maxValue('Pending'), 0);
      expect(manager.minValue('Pending'), 0);
      expect(manager.isExist('pending-only'), isFalse);
      expect(manager.existsMany(['pending-only', 'same-id']),
          {'pending-only': false, 'same-id': true});
      expect(
          manager.isComicFavorited('pending-only', FavoriteType.jm), isFalse);
      expect(manager.isComicFavorited('same-id', FavoriteType.jm), isFalse);
      expect(manager.isComicFavorited('same-id', FavoriteType.hitomi), isTrue,
          reason: 'pending同ID不得遮住其它已提交夹/类型来源');
      expect(manager.comicExists('Committed', 'same-id', FavoriteType.jm.key),
          isFalse);
      expect(
          manager.comicExists('Committed', 'same-id', FavoriteType.hitomi.key),
          isTrue);

      blocked.complete();
      await future;
      expect(service.pendingFolderNames, isEmpty);
      expect(manager.count('Pending'), 2);
      expect(manager.getAllComics('Pending').map((item) => item.target),
          ['pending-only', 'same-id']);
      expect(
          manager.comicExists('Pending', 'pending-only', FavoriteType.jm.key),
          isTrue);
      expect(manager.maxValue('Pending'), 23);
      expect(manager.minValue('Pending'), 17);
      expect(manager.isExist('pending-only'), isTrue);
      expect(manager.existsMany(['pending-only', 'same-id']),
          {'pending-only': true, 'same-id': true});
      expect(manager.isComicFavorited('pending-only', FavoriteType.jm), isTrue);
      expect(manager.isComicFavorited('pending-only', FavoriteType.hitomi),
          isFalse);
      expect(manager.isComicFavorited('same-id', FavoriteType.jm), isTrue);
      expect(manager.isComicFavorited('same-id', FavoriteType.hitomi), isTrue);

      await reopen();
      expect(manager.count('Pending'), 2);
      expect(manager.getAllComics('Pending').map((item) => item.target),
          ['pending-only', 'same-id']);
      expect(
          manager.comicExists('Pending', 'pending-only', FavoriteType.jm.key),
          isTrue);
      expect(manager.maxValue('Pending'), 23);
      expect(manager.minValue('Pending'), 17);
      expect(manager.isComicFavorited('pending-only', FavoriteType.jm), isTrue);
      expect(manager.isComicFavorited('pending-only', FavoriteType.hitomi),
          isFalse);
      expect(manager.isComicFavorited('same-id', FavoriteType.jm), isTrue);
      expect(manager.isComicFavorited('same-id', FavoriteType.hitomi), isTrue);
    });
  });

  group('清空语义', () {
    test('clearAll 只清可见根并保留组结构为空组', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('Gone', groupId: alpha);
      await service.addComicAsync('Gone', _item('1'));
      await service.clearAll();
      expect(manager.folderNames, isEmpty);
      expect(service.snapshot.groupById(alpha), isNotNull);
      expect(service.snapshot.groupById(alpha)?.folderCount, 0);
    });

    for (final mode in <String>[
      managedDataSourceModeCurrentOnly,
      managedDataSourceModeCurrentAndOriginal,
    ]) {
      for (final originalExists in <bool>[false, true]) {
        test('clearAll保留空组：$mode，原库存在=$originalExists', () async {
          await manager.dispose();
          await service.debugReset();
          final caseRoot =
              await Directory('${workspace.path}/clear-${serial++}').create();
          final current = await Directory('${caseRoot.path}/current').create();
          final original =
              await Directory('${caseRoot.path}/original').create();
          final groupRoot = await Directory('${caseRoot.path}/groups').create();
          final contextRoot =
              await Directory('${caseRoot.path}/contexts').create();
          final originalDatabasePath =
              '${original.path}${Platform.pathSeparator}local_favorite.db';
          if (originalExists) {
            final originalDb = sqlite3.open(originalDatabasePath);
            originalDb.execute('''
              CREATE TABLE "UntouchedOriginal" (
                target TEXT, name TEXT, author TEXT, type INTEGER, tags TEXT,
                cover_path TEXT, time TEXT, display_order INTEGER,
                PRIMARY KEY (target, type)
              )
            ''');
            originalDb.execute('''
              INSERT INTO "UntouchedOriginal"
                (target, name, author, type, tags, cover_path, time, display_order)
              VALUES ('original-row', 'Original', 'Author', 2, '', '', '2026-01-01', 0)
            ''');
            originalDb.dispose();
          }

          setManagedDataSourceMode(mode);
          setManagedDataRootOverride(current.path);
          final roots = <String>[
            current.path,
            if (mode == managedDataSourceModeCurrentAndOriginal) original.path,
          ];
          await service.init(
            dataRoots: roots,
            groupRootPath: groupRoot.path,
            contextIndexDirectory: contextRoot.path,
          );
          await manager.init(dataRoots: roots);
          final expectedOpenedRoots = <String>[
            current.path,
            if (mode == managedDataSourceModeCurrentAndOriginal &&
                originalExists)
              original.path,
          ];
          expect(
            manager.openedLegacyRoots.map((root) => root.path),
            expectedOpenedRoots,
            reason: 'openedLegacyRoots只列实际打开的物理库',
          );

          final alpha = await service.createGroup('Empty');
          await service.createFolder('CurrentKeep', groupId: alpha);
          if (mode == managedDataSourceModeCurrentAndOriginal &&
              originalExists) {
            await service.createFolder(
              'OriginalKeep',
              target: FavoriteFolderCreateTarget.original,
              groupId: alpha,
            );
          }

          await service.clearAll();

          expect(manager.isStorageReady, isTrue);
          expect(manager.folderNames, isEmpty);
          expect(manager.openedLegacyRoots.map((root) => root.path),
              expectedOpenedRoots);
          expect(service.groups.map((group) => group.groupId),
              containsAll(<String>[localFavoriteDefaultGroupId, alpha]));
          expect(service.snapshot.groupById(alpha)?.folderCount, 0);
          expect(service.allFolders, isEmpty);
          expect(service.isRestricted, isFalse);

          expect(await File(originalDatabasePath).exists(), originalExists);
          if (originalExists) {
            final verifyOriginal = sqlite3.open(originalDatabasePath);
            final originalTables = verifyOriginal
                .select("SELECT name FROM sqlite_master WHERE type='table'")
                .map((row) => row['name'] as String)
                .toSet();
            verifyOriginal.dispose();
            if (mode == managedDataSourceModeCurrentOnly) {
              expect(originalTables, contains('UntouchedOriginal'));
            } else {
              expect(originalTables, isNot(contains('UntouchedOriginal')));
              expect(originalTables, isNot(contains('OriginalKeep')));
            }
          }

          await manager.dispose();
          await service.debugReset();
          setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
        });
      }
    }

    test('clearAppdataContexts 收敛到只剩默认组', () async {
      await service.createGroup('Alpha');
      await service.createFolder('A');
      await service.clearAppdataContexts();
      expect(
          service.groups.map((g) => g.groupId), [localFavoriteDefaultGroupId]);
      // 夹本身属于 legacy 库，应用重置不在这里删；但**组归属必须全部回默认**。
      for (final folder in service.allFolders) {
        expect(folder.groupId, localFavoriteDefaultGroupId);
      }
    });
  });

  group('条目写入', () {
    test('add/update/delete 都返回持久完成 Future 并更新快照', () async {
      await service.createFolder('F');
      expect(await service.addComicAsync('F', _item('1', name: 'Old')),
          LocalFavoriteAddStatus.added);
      expect(await service.addComicAsync('F', _item('1', name: 'Old')),
          LocalFavoriteAddStatus.alreadyPresent);
      expect(service.snapshot.countOf('F'), 1);

      final updated = await service
          .updateComicInfoAsync('F', '1', 2, name: 'New', tags: const ['x']);
      expect(updated, isTrue);
      expect(service.getAllComics('F').single.name, 'New');
      expect(await service.updateComicInfoAsync('F', 'missing', 2, name: 'x'),
          isFalse);

      await service.deleteComicWithTargetAsync('F', '1', 2);
      expect(service.getAllComics('F'), isEmpty);
      expect(service.snapshot.countOf('F'), 0);
    });

    test('批量收藏走同一队列并返回真实计数', () async {
      await service.createFolder('A');
      await service.createFolder('B');
      final result = await service.addComicsToFoldersAsync(
        ['A', 'B'],
        [_item('1'), _item('2')],
      );
      expect(result.addedRelations, 4);
      expect(result.allCompleted, isTrue);
      // 批量写成功后必须同时发布快照：否则多选收藏/平台面板写完，
      // 列表徽标仍读旧的 folderCounts/count（UI 取 snapshot.countOf）。
      expect(service.snapshot.countOf('A'), manager.count('A'));
      expect(service.snapshot.countOf('B'), manager.count('B'));
      expect(service.snapshot.countOf('A'), 2);
      expect(service.snapshot.countOf('B'), 2);
      expect(service.folderCounts['A'], 2);
      expect(service.folderCounts['B'], 2);
    });
  });

  group('快照与事件', () {
    test('结构提交后推一次新快照，revision 单调递增', () async {
      final events = <LocalFavoriteGroupSnapshot>[];
      final subscription = service.snapshots.listen(events.add);
      final before = service.snapshot.revision;
      await service.createGroup('Alpha');
      await Future<void>.delayed(Duration.zero);
      expect(service.snapshot.revision, greaterThan(before));
      expect(events, isNotEmpty);
      expect(events.last.groups.map((g) => g.displayName), contains('Alpha'));
      await subscription.cancel();
    });

    test('folderCounts 预计算与逐夹 count 一致', () async {
      await service.createFolder('A');
      await service.addComicAsync('A', _item('1'));
      await service.addComicAsync('A', _item('2'));
      expect(service.folderCounts['A'], 2);
      expect(service.snapshot.countOf('A'), manager.count('A'));
    });
  });

  group('同步setter忙保护', () {
    test('租约冻结期间直接写 mode/override 被拒，解冻后可写', () async {
      final beforeMode = managedDataSourceMode;
      final beforeOverride = getManagedDataRootOverride();
      final lease = await service.beginManagedDataRootSwitch(
        nextMode: beforeMode,
        updateOverride: false,
        nextOverridePath: null,
      );
      try {
        // 冻结期间：任何“先写新指针再发现旧操作没结束”的旁路都必须失败。
        expect(
          () => setManagedDataSourceMode(managedDataSourceModeOriginalOnly),
          throwsA(isA<ManagedDataSourceWriteBusyException>()),
        );
        expect(
          () => setManagedDataRootOverride('/tmp/blocked-by-lease'),
          throwsA(isA<ManagedDataSourceWriteBusyException>()),
        );
        expect(managedDataSourceMode, beforeMode,
            reason: '被拒的写不得改变 runtime 指针');
        expect(getManagedDataRootOverride(), beforeOverride);
      } finally {
        lease.abort();
      }
      // 解冻后同一写可以成功（拒绝不是永久状态）。
      setManagedDataSourceMode(beforeMode);
      setManagedDataRootOverride(beforeOverride);
      expect(managedDataSourceMode, beforeMode);
      expect(getManagedDataRootOverride(), beforeOverride);
    });

    test('租约提交本身可以写指针，且只在该窗口内授权', () async {
      final beforeOverride = getManagedDataRootOverride();
      var modeSeenInPersist = '';
      await service.requestManagedDataRootSwitch(
        nextMode: managedDataSourceModeCurrentOnly,
        updateOverride: false,
        nextOverridePath: null,
        persistConfiguration: () async {
          // 租约内部已完成指针应用：此时读到的必须是新值。
          modeSeenInPersist = managedDataSourceMode;
        },
      );
      expect(modeSeenInPersist, managedDataSourceModeCurrentOnly);
      expect(getManagedDataRootOverride(), beforeOverride,
          reason: 'updateOverride:false 必须保留当前 override');
      // 窗口结束后不再授权：外部直接写仍可成功（未冻结），但冻结时会被拒。
      expect(
        () => setManagedDataSourceMode(managedDataSourceModeOriginalOnly),
        returnsNormally,
      );
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    });
  });

  group('临时目标store上下文', () {
    test('导出到App.dataPath期间不发布目标sidecar；退出后活动上下文原样恢复', () async {
      // 真实 swap 前提：活动 sidecar 在导出用例自己的 groups 目录，
      // 而导出目标固定为 App.dataPath 下的 `local_favorite_groups.db`。
      await manager.dispose();
      await service.debugReset();
      final caseRoot = await Directory('${workspace.path}/export-${serial++}')
          .create(recursive: true);
      final exportRoot =
          await Directory('${caseRoot.path}/current').create(recursive: true);
      final exportGroups =
          await Directory('${caseRoot.path}/groups').create(recursive: true);
      final exportContexts =
          await Directory('${caseRoot.path}/contexts').create(recursive: true);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      setManagedDataRootOverride(exportRoot.path);
      await service.init(
        dataRoots: <String>[exportRoot.path],
        groupRootPath: exportGroups.path,
        contextIndexDirectory: exportContexts.path,
      );
      await manager.init(dataRoots: <String>[exportRoot.path]);
      await service.createFolder('Keep');
      final activeSidecar = service.context!.sidecarPath;
      expect(activeSidecar,
          p.join(exportGroups.path, localFavoriteGroupsDatabaseFileName),
          reason: '前提：活动sidecar不在导出目标根上');
      final activeRoots = service.context!.rootPaths;
      final activeOrigin = service.snapshot.originId;

      // 导出源必须是 App.dataPath 下真实存在的 legacy 库；目标 sidecar 先按
      // “真机已有本机组库”的情形建出来，这样导出才会真的切换一次临时 store。
      Directory(App.dataPath).createSync(recursive: true);
      final targetLegacy =
          sqlite3.open(p.join(App.dataPath, 'local_favorite.db'));
      targetLegacy.execute('CREATE TABLE "本机夹"(target text, name TEXT, '
          'author TEXT, type int, tags TEXT, cover_path TEXT, time TEXT, '
          'display_order int, primary key (target, type))');
      targetLegacy.dispose();
      final targetSidecar = await LocalFavoriteGroupsStore.open(
        databasePath: p.join(App.dataPath, localFavoriteGroupsDatabaseFileName),
      );
      final targetOrigin = targetSidecar.originId;
      await targetSidecar.close();

      final events = <LocalFavoriteGroupSnapshot>[];
      final subscription = service.snapshots.listen(events.add);
      final bundle = await service.exportCommittedBackup();
      await Future<void>.delayed(Duration.zero);
      await subscription.cancel();

      expect(bundle.hasContext, isTrue, reason: '目标根已有组库，必须配对自己的元数据');
      expect(bundle.originId, targetOrigin,
          reason: '导出的必须是目标根的origin，不是活动上下文的origin');
      expect(bundle.originId, isNot(activeOrigin));
      // 活动上下文整体还原：sidecar/根/origin/可见夹都不被目标根替换。
      expect(service.context?.sidecarPath, activeSidecar);
      expect(service.context?.rootPaths, activeRoots);
      expect(service.snapshot.originId, activeOrigin);
      expect(service.hasFolder('Keep'), isTrue);
      expect(service.isRestricted, isFalse);
      expect(service.storeOrNull?.isClosed, isFalse,
          reason: '退出时只关闭临时 store，绝不关闭活动 store');
      // 期间没有任何事件把目标上下文当成当前上下文推送。
      for (final event in events) {
        expect(event.restricted, isFalse);
        expect(
            event.folders.map((folder) => folder.folderName), contains('Keep'));
      }

      try {
        await File(bundle.databasePath).delete();
      } catch (_) {
        // Windows 句柄未释放不构成本用例失败。
      }
    });
  });

  group('外部冲突', () {
    test('重命名时目标名在另一物理库已存在 → 冲突且不改任何库', () async {
      await service.createFolder('From');
      // 直接建一张同名目标表模拟“另一个写者已占用该名”。
      final db = sqlite3.open('${primary.path}/local_favorite.db');
      db.execute('CREATE TABLE "To"(target text, name TEXT, author TEXT, '
          'type int, tags TEXT, cover_path TEXT, time TEXT, display_order int, '
          'primary key (target, type))');
      db.dispose();
      await expectLater(
        service.renameFolder('From', 'To'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
      // 两名都还在，谁都没被 drop。
      final verify = sqlite3.open('${primary.path}/local_favorite.db');
      final tables = verify
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((row) => row['name'] as String)
          .toList();
      verify.dispose();
      expect(tables, containsAll(<String>['From', 'To']));
    });
  });
}
