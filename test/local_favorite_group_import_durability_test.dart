// 收藏分组「durable 导入」的持久恢复与端到端口径测试（F3）。
//
// 覆盖范围（对齐 06 §5.3.6～§5.3.11、§5.4.4～§5.4.9）：
//
// 1. 导入目标固定 `App.dataPath`：4 种 ambient 组合（3 种受管模式 × 有无 override）
//    既不改写入目标，也不把匹配 sidecar 换成 ambient 根上的那一份；
// 2. 旧包（无便携元数据）新夹归默认组、同名旧夹保本机组与行数据；新包的空组 /
//    组序 / 夹序在真实单库范围 roundtrip；全新空目标采用包内默认名序，已有自定义
//    默认名与序不被覆盖；
// 3. `(origin_id, source_group_id)` 映射复用、同稳定 ID 改名保本机名、异 ID 同名
//    只加一级「（导入N）」、同包重复导入不产生第二个组；
// 4. `prepared`、物理已提交但 metadata 未提交、metadata 已提交但终态未清理三个
//    窗口中断：**保留盘上文件**重新 open，按 journal 收敛且只完成一次；
// 5. 未知高版本 / 悬空 source token 在动 legacy 之前显式失败；同 op 换输入必须
//    拒绝且已持久化输入逐字节不变；成功后大输入副本被清理、只留小收据；
// 6. commit 窗口钩子必须真的落在提交点上，并与 durable phase 逐点对应——不是
//    「API 存在」就算覆盖。
//
// ## 为什么这样写
//
// 全部使用**真实临时 SQLite + 真实 `LocalFavoriteGroupService` + 真实输入副本
// + 真实 `UserDataTransfer.import` 入口**：不注入 `favoriteGroupsSnapshotProvider`、
// 不注入 `favoriteGroupsImportCommitter`、不 mock 协调器。用替身测不出
// 「prepare 之前零 legacy 修改」「同 op 幂等」「pending 不可见」这类跨连接协议。
//
// 「重启」一律 = 关掉 manager 与组服务的**内存**状态，但保留同一批目录里的
// legacy 库、组库、journal、输入副本与 pending 索引，再重新 open；绝不在重启前
// 删 pending 或清 journal。用例之间的隔离清理不参与用例内的恢复判定。
//
// 本文件按契约断言，不为当前实现放宽：首跑失败的项由 B 记录、Astra 修生产。

import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_context.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorite_groups_transfer.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

/// 只提供 `App.init` 需要的两个目录；业务流程仍全部落在 `App.dataPath` 下。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');

  // 这套 fixture 的 `App.init` dataPath 取 `workspace/data`，必须与默认受管根
  // 一致，才能匹配已打开的 data sidecar。
  @override
  Future<String?> getApplicationSupportPath() async => p.join(root, 'data');
}

FavoriteItem _favoriteItem(String target) => FavoriteItem(
      target: target,
      name: 'Name-$target',
      coverPath: '',
      author: 'Author',
      type: const FavoriteType(2),
      tags: const <String>['tag'],
    );

FavoriteGroupPortableEntry _portableGroup(
  String id,
  String name,
  int order, {
  bool isDefault = false,
}) =>
    FavoriteGroupPortableEntry(
      groupId: id,
      displayName: name,
      groupOrder: order,
      isDefault: isDefault,
    );

FavoriteFolderPortableEntry _portableFolder(
  String name,
  String groupId,
  int order,
) =>
    FavoriteFolderPortableEntry(
      folderName: name,
      groupId: groupId,
      folderOrder: order,
    );

Uint8List _portableBytes({
  required String originId,
  required List<FavoriteGroupPortableEntry> groups,
  required List<FavoriteFolderPortableEntry> folders,
}) =>
    FavoriteGroupsPortableSnapshot(
      originId: originId,
      groups: groups,
      folders: folders,
    ).encode();

/// 统一形状：默认组 + 一个普通组 + 一个空组，两张夹表。
Uint8List _standardPortable(String originId) => _portableBytes(
      originId: originId,
      groups: <FavoriteGroupPortableEntry>[
        _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
        _portableGroup('pkg-b', '百合组', 2),
        _portableGroup('pkg-empty', '空组', 5),
      ],
      folders: <FavoriteFolderPortableEntry>[
        _portableFolder('百合', 'pkg-b', 0),
        _portableFolder('短篇', 'pkg-default', 1),
      ],
    );

/// 造一份「表即夹」的 legacy 库字节（与 `_createFolderTable` 逐列一致）。
Future<Uint8List> _legacyDatabaseBytes(
  Map<String, List<String>> folders,
) async {
  final temp = await Directory.systemTemp.createTemp('pk06_import_db_');
  final path = p.join(temp.path, kFavoriteDatabaseFileName);
  final db = sqlite3.open(path);
  try {
    for (final entry in folders.entries) {
      final table = entry.key.replaceAll('"', '""');
      db.execute(
        'CREATE TABLE "$table"('
        'target text, name TEXT, author TEXT, type int, tags TEXT, '
        'cover_path TEXT, time TEXT, display_order int, '
        'primary key (target, type))',
      );
      for (var index = 0; index < entry.value.length; index++) {
        final target = entry.value[index];
        db.execute(
          'INSERT INTO "$table"('
          'target, name, author, type, tags, cover_path, time, display_order'
          ') VALUES(?, ?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            target,
            'Name-$target',
            'Author',
            2,
            'tag',
            '',
            '2026-01-01 00:00:00',
            index,
          ],
        );
      }
    }
  } finally {
    db.dispose();
  }
  final bytes = await File(path).readAsBytes();
  await temp.delete(recursive: true);
  return bytes;
}

Uint8List _packageBytes({
  required Uint8List legacyDatabase,
  Uint8List? groupsJson,
}) {
  final archive = Archive();
  void add(String name, List<int> bytes) =>
      archive.addFile(ArchiveFile(name, bytes.length, bytes));

  add('appdata', utf8.encode(jsonEncode(<String>['1', 'dd'])));
  add(kFavoriteDatabaseFileName, legacyDatabase);
  if (groupsJson != null) {
    add(kFavoriteGroupsPortableEntryName, groupsJson);
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Uint8List _mutatePortableJson(
  Uint8List bytes,
  void Function(Map<String, Object?> json) mutate,
) {
  final json = (jsonDecode(utf8.decode(bytes)) as Map).cast<String, Object?>();
  mutate(json);
  return Uint8List.fromList(utf8.encode(jsonEncode(json)));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
    ),
  );

  final service = LocalFavoriteGroupService.instance;
  final manager = LocalFavoritesManager();
  final savedPaths = PathProviderPlatform.instance;

  late Directory workspace;
  late String dataPath;
  var packageSerial = 0;

  File pendingIndexFile() =>
      File(p.join(dataPath, localFavoritePendingContextFileName));

  File inputCopy(String opId) => File(
        p.join(dataPath, 'favorite_group_imports', '$opId.legacy.db'),
      );

  FavoriteGroupsImportInputStore importInputStore() =>
      FavoriteGroupsImportInputStore(
        p.join(dataPath, 'favorite_group_imports'),
      );

  Future<void> openContext() => service.init(
        dataRoots: <String>[dataPath],
        groupRootPath: dataPath,
        contextIndexDirectory: dataPath,
      );

  /// 「重启」：保留盘上所有文件，只重置内存与句柄。
  Future<void> restart() async {
    LocalFavoriteGroupService.debugSetOperationGate(null);
    await manager.dispose();
    await service.debugReset();
    await openContext();
    await manager.init(dataRoots: <String>[dataPath]);
  }

  Future<List<String>> tableNamesOf(String path) async {
    if (!await File(path).exists()) return const <String>[];
    final db = sqlite3.open(path);
    try {
      return db
          .select("SELECT name FROM sqlite_master WHERE type = 'table' "
              "AND name NOT LIKE 'sqlite_%'")
          .map((row) => row['name'] as String)
          .toList();
    } finally {
      db.dispose();
    }
  }

  Future<List<String>> legacyTableNames() =>
      tableNamesOf(p.join(dataPath, kFavoriteDatabaseFileName));

  Future<int> legacyRowCount(String folder) async {
    final db = sqlite3.open(p.join(dataPath, kFavoriteDatabaseFileName));
    try {
      final quoted = folder.replaceAll('"', '""');
      return db.select('SELECT COUNT(*) AS c FROM "$quoted"').first['c'] as int;
    } finally {
      db.dispose();
    }
  }

  /// 真实入口：写一个 `.picadata` 再走 `UserDataTransfer.import`。
  Future<UserDataTransferResult> importPackage(
    Uint8List bytes, {
    required String name,
  }) async {
    final dir = Directory(p.join(workspace.path, 'packages'));
    await dir.create(recursive: true);
    final file = File(p.join(dir.path, '${packageSerial++}_$name.picadata'));
    await file.writeAsBytes(bytes, flush: true);
    return UserDataTransfer.import(file.path);
  }

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('pk06_import_durable_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
    dataPath = App.dataPath;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    UserDataTransfer.resetIntegrationHooks();
    LocalFavoriteGroupService.debugSetOperationGate(null);
    LocalFavoriteGroupService.debugSetCommitWindowHook(null);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(null);
    await manager.dispose();
    await service.debugReset();
    final dir = Directory(dataPath);
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
    expect(
      favoriteGroupStorageRootKey(await getCurrentManagedDataRoot()),
      favoriteGroupStorageRootKey(dataPath),
      reason: '测试当前受管根必须与打开的 data sidecar 一致',
    );
    await openContext();
    await manager.init(dataRoots: <String>[dataPath]);
  });

  tearDown(() async {
    LocalFavoriteGroupService.debugSetOperationGate(null);
    LocalFavoriteGroupService.debugSetCommitWindowHook(null);
    await manager.dispose();
    await service.debugReset();
    await coverOwnerBindingsSettledForTesting();
    try {
      await (await CoverLifecycleStore.forCurrentRoot()).close();
    } catch (_) {}
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    UserDataTransfer.resetIntegrationHooks();
  });

  tearDownAll(() async {
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {}
  });

  group('导入目标与包内范围', () {
    test('旧格式包：新夹归默认组，同名旧夹保本机组与行数据', () async {
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('既有', groupId: alpha);
      await service.addComicAsync('既有', _favoriteItem('1'));

      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '既有': <String>['2'],
        '新夹': <String>['3'],
      });
      final result = await importPackage(
        _packageBytes(legacyDatabase: legacy),
        name: 'legacy_only',
      );
      expect(result.ok, isTrue, reason: result.message);

      // 物理层：两张表都已合并，旧夹原有行仍在（合并而非替换）。
      expect(await legacyTableNames(), containsAll(<String>['既有', '新夹']));
      expect(await legacyRowCount('既有'), 2);
      expect(await legacyRowCount('新夹'), 1);
      // 旧包没有分组元数据：不新建组。
      expect(service.groups, hasLength(2));

      await restart();

      expect(service.hasFolder('新夹'), isTrue);
      expect(service.groupIdOfFolder('新夹'), localFavoriteDefaultGroupId);
      expect(service.groupIdOfFolder('既有'), alpha);
      expect(
        service.getAllComics('既有').map((item) => item.target).toSet(),
        <String>{'1', '2'},
      );
    });

    test('新格式包对全新目标：采用包内默认名序，空组/组序/夹序 roundtrip', () async {
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '短篇': <String>['31'],
        '长篇': <String>['32'],
        '百合': <String>['33'],
      });
      final groupsJson = _portableBytes(
        originId: 'origin-fresh',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('pkg-b', '百合组', 2),
          _portableGroup('pkg-empty', '空组', 5),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('短篇', 'pkg-default', 3),
          _portableFolder('长篇', 'pkg-b', 0),
          _portableFolder('百合', 'pkg-b', 1),
        ],
      );
      final result = await importPackage(
        _packageBytes(legacyDatabase: legacy, groupsJson: groupsJson),
        name: 'fresh_new_format',
      );
      expect(result.ok, isTrue, reason: result.message);

      // 导入成功后**直接**读公开快照：`_afterCommitted` 现在按 `targetIsOpen` 发布
      // 快照（同根导入走的正是这条），所以不必重启、也不会读到旧上下文。下面名字、
      // 序、空组、夹序仍逐条判——这里验的是"提交即发布"，不是宽松化断言。
      expect(
        service.groups.map((group) => group.displayName).toList(),
        <String>['包内默认', '百合组', '空组'],
      );
      final defaultGroup =
          service.snapshot.groupById(localFavoriteDefaultGroupId)!;
      expect(defaultGroup.displayName, '包内默认');
      expect(defaultGroup.isDefault, isTrue);
      final lily = service.groups.firstWhere((g) => g.displayName == '百合组');
      final empty = service.groups.firstWhere((g) => g.displayName == '空组');
      expect(service.groupIdOfFolder('短篇'), localFavoriteDefaultGroupId);
      expect(service.groupIdOfFolder('长篇'), lily.groupId);
      expect(service.groupIdOfFolder('百合'), lily.groupId);
      expect(service.snapshot.groupById(empty.groupId)!.folderCount, 0);
      expect(service.snapshot.folderCounts['短篇'], 1);

      // 组内夹序是 durable metadata，不是显示名排序。
      final rootKey = favoriteGroupStorageRootKey(dataPath);
      final bindings = service.storeOrNull!
          .listBindings()
          .where((binding) =>
              binding.storageRootKey == rootKey &&
              binding.groupId == lily.groupId)
          .toList()
        ..sort((a, b) => a.folderOrder.compareTo(b.folderOrder));
      expect(
        bindings.map((binding) => binding.folderName).toList(),
        <String>['长篇', '百合'],
      );

      // 再重启一次仍是同一份名字与顺序（不是只在本次内存里对）。
      await restart();
      expect(
        service.groups.map((group) => group.displayName).toList(),
        <String>['包内默认', '百合组', '空组'],
      );
    });

    test('非全新目标：既有默认名/序与同名夹归属不被包内覆盖', () async {
      final alpha = await service.createGroup('本机组');
      await service.reorderGroups(<String>[alpha, localFavoriteDefaultGroupId]);
      await service.renameGroup(localFavoriteDefaultGroupId, '我的默认');
      await service.createFolder('百合', groupId: alpha);
      await service.addComicAsync('百合', _favoriteItem('41'));

      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['42'],
        '短篇': <String>['43'],
      });
      final groupsJson = _portableBytes(
        originId: 'origin-existing',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 4, isDefault: true),
          _portableGroup('pkg-b', '百合组', 7),
          _portableGroup('pkg-empty', '空组', 9),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('百合', 'pkg-b', 0),
          _portableFolder('短篇', 'pkg-default', 1),
        ],
      );
      final result = await service.runImportOperation(
        opId: 'import-existing-target',
        targetRoot: dataPath,
        sourceDatabase: legacy,
        groupsJson: groupsJson,
      );

      expect(result.adoptedDefaultName, isFalse);
      expect(result.groupMapping['pkg-default'], localFavoriteDefaultGroupId);
      // 同前一个用例：提交后直接读**公开**入口（不是 store 内部表），不需要重启。
      expect(
        service.groups.map((group) => group.displayName).toList(),
        <String>['本机组', '我的默认', '百合组', '空组'],
      );
      final defaultGroup =
          service.snapshot.groupById(localFavoriteDefaultGroupId)!;
      expect(defaultGroup.displayName, '我的默认');
      expect(defaultGroup.groupOrder, 1);
      // 同名旧夹保本机组；包内新夹落包内声明的组。
      expect(service.groupIdOfFolder('百合'), alpha);
      expect(service.groupIdOfFolder('短篇'), localFavoriteDefaultGroupId);
      expect(service.getAllComics('百合'), hasLength(2));
      expect(result.createdGroups, containsAll(<String>['pkg-b', 'pkg-empty']));
    });

    test('ambient 模式/override 不改导入目标，也不改匹配 sidecar', () async {
      final decoy = Directory(p.join(workspace.path, 'decoy_root'));
      await decoy.create(recursive: true);
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['51'],
      });
      final groupsJson = _portableBytes(
        originId: 'origin-ambient',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('pkg-b', '百合组', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('百合', 'pkg-b', 0),
        ],
      );
      final package =
          _packageBytes(legacyDatabase: legacy, groupsJson: groupsJson);

      // 3 种受管模式 × 无/有 override 共四种 ambient 组合。组服务上下文已固定在
      // App.dataPath，导入路径不得再按 ambient 解析根或重新配对 sidecar。
      final combos = <(String, String?)>[
        (managedDataSourceModeCurrentOnly, null),
        (managedDataSourceModeCurrentOnly, decoy.path),
        (managedDataSourceModeCurrentAndOriginal, decoy.path),
        (managedDataSourceModeOriginalOnly, decoy.path),
      ];
      for (var index = 0; index < combos.length; index++) {
        final mode = combos[index].$1;
        final override = combos[index].$2;
        setManagedDataSourceMode(mode);
        setManagedDataRootOverride(override);
        final result = await importPackage(package, name: 'ambient_$index');
        expect(result.ok, isTrue, reason: result.message);

        expect(await legacyTableNames(), contains('百合'));
        // 导入不该改 ambient 配置。
        expect(managedDataSourceMode, mode);
        expect(getManagedDataRootOverride(), override);
        // decoy 根没有写出任何收藏库或 sidecar。
        expect(
          await File(p.join(decoy.path, kFavoriteDatabaseFileName)).exists(),
          isFalse,
        );
        expect(
          await File(p.join(decoy.path, localFavoriteGroupsDatabaseFileName))
              .exists(),
          isFalse,
        );
      }

      // override 指向 decoy 时，显式根导出仍只配对 App.dataPath 的 sidecar。
      final bundle = await service.exportCommittedBackup(dataRoot: dataPath);
      expect(bundle.hasContext, isTrue);
      expect(bundle.groups, contains('百合组'));
      expect(bundle.bindingCount, greaterThanOrEqualTo(1));
      // 导出的是**本机**组库上下文（本机 origin），不是包内 origin。
      expect(bundle.originId, service.snapshot.originId);
      final exported =
          FavoriteGroupsPortableSnapshot.decode(bundle.groupsJson!);
      expect(exported.originId, bundle.originId);
      expect(
        exported.groups.map((entry) => entry.displayName),
        contains('百合组'),
      );
      expect(await tableNamesOf(bundle.databasePath), contains('百合'));
      for (final suffix in const <String>['', '-wal', '-shm', '-journal']) {
        final file = File('${bundle.databasePath}$suffix');
        if (await file.exists()) await file.delete();
      }

      // decoy 是**真实存在**的目录（上面已 create），与 `App.dataPath` 只是根身份
      // 不同；`exportCommittedBackup`（service 2236-2240）在配对 sidecar 之前就按
      // “显式根不是本机收藏库”拒绝，因此这里必须是绑定类失败，而不是“组/夹不存在”，
      // 也不能退化到拿 ambient sidecar 误配。
      await expectLater(
        service.exportCommittedBackup(dataRoot: decoy.path),
        throwsA(
          isA<LocalFavoriteGroupBindingException>().having(
            (error) => error.code,
            'code',
            'group_binding_invalid',
          ),
        ),
      );
    });
  });

  group('阶段中断与重启恢复', () {
    test('prepared 中断：目标尚无包内表；重启后同一 op 只完成一次', () async {
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['61', '62'],
        '短篇': <String>['63'],
      });
      String? stoppedOp;
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase == LocalFavoriteGroupJournalPhase.prepared) {
          stoppedOp = opId;
          throw StateError('fixture: stop at prepared');
        }
      });
      final result = await importPackage(
        _packageBytes(
          legacyDatabase: legacy,
          groupsJson: _standardPortable('origin-prepared'),
        ),
        name: 'prepared_stop',
      );
      expect(result.ok, isFalse);
      expect(stoppedOp, isNotNull);

      // 这正是 T 不再「先 merge legacy 再交给 F2」的判据：prepare 之后目标库里
      // 不应出现任何包内夹表。
      expect(await legacyTableNames(), isNot(contains('百合')));
      expect(await legacyTableNames(), isNot(contains('短篇')));

      // 不可变输入已持久化，且与包内字节逐字节一致。
      expect(await inputCopy(stoppedOp!).readAsBytes(), legacy);
      final journal = await service.storeOrNull!.findJournal(stoppedOp!);
      expect(journal!.phase, LocalFavoriteGroupJournalPhase.prepared);
      expect(journal.input['origin_id'], 'origin-prepared');
      expect(await pendingIndexFile().exists(), isTrue);

      await restart();

      expect(service.pendingOperationIds, isEmpty);
      expect(service.isRestricted, isFalse);
      expect(await legacyTableNames(), containsAll(<String>['百合', '短篇']));
      expect(await legacyRowCount('百合'), 2);
      expect(service.hasFolder('百合'), isTrue);
      final imported = service.groups.firstWhere((g) => g.displayName == '百合组');
      expect(service.groupIdOfFolder('百合'), imported.groupId);
      expect(service.groupIdOfFolder('短篇'), localFavoriteDefaultGroupId);

      final recovered = await service.storeOrNull!.findJournal(stoppedOp!);
      expect(recovered!.phase, LocalFavoriteGroupJournalPhase.committed);
      expect(recovered.input, isEmpty);
      expect(recovered.legacySnapshotJson, isNull);
      expect(await pendingIndexFile().exists(), isFalse);

      // 同 op 再调一次：只返回既有收据，不重做物理写入。
      final retried = await service.runImportOperation(
        opId: stoppedOp!,
        targetRoot: dataPath,
        sourceDatabase: legacy,
        groupsJson: _standardPortable('origin-prepared'),
      );
      expect(retried.reusedExisting, isTrue);
      expect(retried.groupMapping['pkg-b'], imported.groupId);
      expect(await legacyRowCount('百合'), 2);
      expect(
        service.groups.where((g) => g.displayName == '百合组'),
        hasLength(1),
      );
    });

    test('物理已提交、metadata 未提交：public read 不可见，恢复后可见且映射稳定', () async {
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['71', '72'],
        '短篇': <String>['73'],
      });
      String? stoppedOp;
      LocalFavoriteGroupService.debugSetOperationGate((opId, phase) async {
        if (phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          stoppedOp = opId;
          throw StateError('fixture: stop at legacyApplied');
        }
      });
      final result = await importPackage(
        _packageBytes(
          legacyDatabase: legacy,
          groupsJson: _standardPortable('origin-legacy-applied'),
        ),
        name: 'legacy_applied_stop',
      );
      expect(result.ok, isFalse);
      expect(stoppedOp, isNotNull);

      // 物理库已经真的提交（不是「还没写」）。
      expect(await legacyTableNames(), containsAll(<String>['百合', '短篇']));
      expect(await legacyRowCount('百合'), 2);
      final journal = await service.storeOrNull!.findJournal(stoppedOp!);
      expect(journal!.phase, LocalFavoriteGroupJournalPhase.legacyApplied);
      expect(await pendingIndexFile().exists(), isTrue);

      // 06 §5.4.6 / §5.3.7：metadata 提交前，pending 新夹不得出现在任何公开读里。
      // 这里逐个走公开入口（夹列表 / 条目 / 计数 / 搜索 / 收藏徽标 / 服务快照），
      // 而不是只看一个内部集合：漏掉任何一个都会被对应页面直接看到。
      expect(manager.folderNames, isNot(contains('百合')));
      expect(manager.getAllComics('百合'), isEmpty);
      expect(manager.count('百合'), 0);
      expect(manager.search('Name-71'), isEmpty);
      expect(manager.isExist('71'), isFalse);
      expect(service.hasFolder('百合'), isFalse);
      expect(service.isRestricted, isTrue);
      // 相关收藏修改在恢复前必须被拒（读不受影响：上面几条公开读都正常返回）。
      expect(service.pendingOperationIds, contains(stoppedOp));
      await expectLater(
        service.createFolder('中断期间不许建夹'),
        throwsA(isA<LocalFavoriteGroupBusyException>()),
      );
      expect(await legacyTableNames(), isNot(contains('中断期间不许建夹')));

      // prepare 时已持久化的映射计划：恢复必须沿用它，而不是重新决策。
      final plannedTarget = (await importInputStore().read(stoppedOp!))!
          .plan!
          .mappingFor('pkg-b')!
          .targetGroupId;

      await restart();

      expect(service.isRestricted, isFalse);
      expect(service.hasFolder('百合'), isTrue);
      expect(service.groupIdOfFolder('百合'), plannedTarget);
      expect(service.groupIdOfFolder('短篇'), localFavoriteDefaultGroupId);
      expect(manager.folderNames, containsAll(<String>['百合', '短篇']));
      expect(
        manager.getAllComics('百合').map((item) => item.target).toList(),
        <String>['71', '72'],
      );

      final mappings = service.storeOrNull!
          .listImportMappings()
          .where((mapping) => mapping.originId == 'origin-legacy-applied')
          .toList();
      expect(mappings, hasLength(3));
      expect(
        mappings
            .firstWhere((mapping) => mapping.sourceGroupId == 'pkg-b')
            .targetGroupId,
        plannedTarget,
      );
      final recovered = await service.storeOrNull!.findJournal(stoppedOp!);
      expect(recovered!.phase, LocalFavoriteGroupJournalPhase.committed);
      expect(recovered.input, isEmpty);
      expect(await pendingIndexFile().exists(), isFalse);
      expect(
        service.groups.map((group) => group.displayName),
        contains('百合组'),
      );
    });

    test('metadata 已提交、终态清理前中断：重启收敛成小收据并清掉大输入', () async {
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['81'],
        '短篇': <String>['82'],
      });
      const opId = 'import-metadata-window';
      // 必须用 commit 窗口钩子停在这一点上，不能用 `runImportOperation.onStage`：
      // service 2833-2838 对 `onStage(metadataCommitted)` 只记日志，操作随后照常
      // 成功并做终态清理，抛出的错误既不会传出去、现场也已消失。`_hitCommitWindow`
      // 在 2814 是裸 await（事务 2766-2813 之后），异常会原样上抛，现场正好停在
      // “journal 已 committed、`_afterCommitted` 尚未清掉大输入”这一刻。
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (hitOp, window, {rootKey}) async {
          if (hitOp == opId &&
              window == LocalFavoriteCommitWindow.metadataCommitted) {
            throw StateError('fixture: stop after metadata commit');
          }
        },
      );
      addTearDown(
        () => LocalFavoriteGroupService.debugSetCommitWindowHook(null),
      );
      await expectLater(
        service.runImportOperation(
          opId: opId,
          targetRoot: dataPath,
          sourceDatabase: legacy,
          groupsJson: _standardPortable('origin-metadata-window'),
        ),
        throwsA(isA<StateError>()),
      );
      LocalFavoriteGroupService.debugSetCommitWindowHook(null);

      final store = service.storeOrNull!;
      final journal = await store.findJournal(opId);
      // 事务里 metadataCommitted 与 committed 是同一次提交：停在 2814 时已经是
      // committed，receipt 也已写入，终态清理才是后面那步。
      expect(journal!.phase, LocalFavoriteGroupJournalPhase.committed);
      // 导入 prepare（2528-2551）不传 legacySnapshotJson，journal 侧只留 input 与
      // receipt；导入的输入证据在输入仓库（manifest + legacy 副本）里。
      expect(journal.legacySnapshotJson, isNull);
      expect(journal.input, isNotEmpty);
      expect(journal.input['origin_id'], 'origin-metadata-window');
      final recordedSha = journal.input['legacy_sha256'];
      expect(recordedSha, sha256.convert(legacy).toString());

      // 终态清理尚未发生：大输入副本仍完整在盘上，且与包内原库逐字节一致。
      // `read` 自己会重算两份副本摘要并与 manifest 核对，读得通即“未残缺”。
      final persisted = await importInputStore().read(opId);
      expect(persisted, isNotNull);
      expect(persisted!.legacyDatabaseSha256, recordedSha);
      expect(persisted.packageLegacyBytes, legacy);
      expect(await inputCopy(opId).readAsBytes(), legacy);
      expect(
          await File(importInputStore().groupsCopyPath(opId)).exists(), isTrue);
      expect(await pendingIndexFile().exists(), isTrue);

      // 已确立的映射必须逐条与持久化映射表对应（每个 source 恰一条），终态清理
      // 只允许缩掉大输入，不允许改动或重写这份决定。
      final receipt = journal.receipt!;
      final receiptMapping =
          (receipt['mapping'] as Map).cast<String, Object?>();
      expect(receiptMapping, hasLength(3));
      final durableMappings = store
          .listImportMappings()
          .where((mapping) => mapping.originId == 'origin-metadata-window')
          .toList();
      expect(durableMappings, hasLength(3));
      for (final mapping in durableMappings) {
        expect(receiptMapping[mapping.sourceGroupId], mapping.targetGroupId);
      }
      final lily = store.listGroups().firstWhere((g) => g.displayName == '百合组');
      expect(receiptMapping['pkg-b'], lily.groupId);
      final binding = store.listBindings().firstWhere(
            (item) =>
                item.storageRootKey == favoriteGroupStorageRootKey(dataPath) &&
                item.folderName == '百合',
          );
      expect(binding.groupId, lily.groupId);

      await restart();

      // 已 committed 的 op 不在 pending 枚举里，但重启仍必须把它收敛成收据；
      // 收敛只做终态清理，绝不重放物理合并。
      final recovered = await service.storeOrNull!.findJournal(opId);
      expect(recovered!.phase, LocalFavoriteGroupJournalPhase.committed);
      expect(recovered.input, isEmpty);
      expect(recovered.legacySnapshotJson, isNull);
      expect(recovered.receipt, isNotNull);
      expect((recovered.receipt!['mapping'] as Map)['pkg-b'], lily.groupId);
      expect(await importInputStore().read(opId), isNull);
      expect(await inputCopy(opId).exists(), isFalse);
      expect(await pendingIndexFile().exists(), isFalse);

      // 夹、组、行、映射都恰好一份：清理没有把已完成的操作变成第二次写入。
      expect(service.hasFolder('百合'), isTrue);
      expect(service.hasFolder('短篇'), isTrue);
      expect(service.groupIdOfFolder('百合'), lily.groupId);
      expect(service.groupIdOfFolder('短篇'), localFavoriteDefaultGroupId);
      expect(
        manager.getAllComics('百合').map((item) => item.target).toList(),
        <String>['81'],
      );
      expect(await legacyRowCount('百合'), 1);
      expect(
        service.groups.where((g) => g.displayName == '百合组'),
        hasLength(1),
      );
      expect(
        service.storeOrNull!
            .listImportMappings()
            .where((mapping) => mapping.originId == 'origin-metadata-window'),
        hasLength(3),
      );
    });

    test('成功导入清理大输入、只留小收据；同包再导入不复制第二组/第二份', () async {
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '清夹': <String>['91', '92'],
      });
      final groupsJson = _portableBytes(
        originId: 'origin-clean',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('clean-b', '清理组', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('清夹', 'clean-b', 0),
        ],
      );
      const opId = 'import-clean-success';
      final first = await service.runImportOperation(
        opId: opId,
        targetRoot: dataPath,
        sourceDatabase: legacy,
        groupsJson: groupsJson,
      );
      expect(first.reusedExisting, isFalse);

      final store = service.storeOrNull!;
      final entry = await store.findJournal(opId);
      expect(entry!.phase, LocalFavoriteGroupJournalPhase.committed);
      expect(entry.input, isEmpty);
      expect(entry.legacySnapshotJson, isNull);
      expect(entry.receipt, isNotNull);
      expect(
        (entry.receipt!['mapping'] as Map)['clean-b'],
        first.groupMapping['clean-b'],
      );
      // 终态：大输入副本不能留在 pending 目录里（只保 op_id/目标/结果摘要）。
      expect(await importInputStore().read(opId), isNull);
      expect(await inputCopy(opId).exists(), isFalse);

      // 同一份包再导入（新 opId）：映射复用，不复制第二组、不复制第二份夹。
      // 这里**不重启**：映射复用判定读的是持久化的 receipt/盘上映射，而公开快照
      // 在每次导入提交后已由 `_afterCommitted(targetIsOpen)` 发布。
      final second = await service.runImportOperation(
        opId: 'import-clean-success-2',
        targetRoot: dataPath,
        sourceDatabase: legacy,
        groupsJson: groupsJson,
      );
      expect(second.groupMapping['clean-b'], first.groupMapping['clean-b']);
      expect(
        service.groups.where((g) => g.displayName == '清理组'),
        hasLength(1),
      );
      expect(
        service.groups.where((g) => g.displayName.startsWith('清理组（导入')),
        isEmpty,
      );
      expect(await legacyRowCount('清夹'), 2);
    });
  });

  group('commit 窗口与 durable phase 的对应', () {
    test('每个枚举窗口都真的落在提交点上，并与 journal 阶段一致', () async {
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '窗口夹': <String>['95'],
      });
      const opId = 'import-window-observations';
      const folder = '窗口夹';

      // 每次命中都**现场**读盘：窗口名只是标签，阶段与物理事实才算证据。
      final hits = <String, String>{};
      final order = <LocalFavoriteCommitWindow>[];
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (hitOp, window, {rootKey}) async {
          if (hitOp != opId) return;
          order.add(window);
          final store = service.storeOrNull!;
          final journal = await store.findJournal(opId);
          final tableThere = (await legacyTableNames()).contains(folder);
          final boundHere = store.listBindings().any(
                (binding) =>
                    binding.folderName == folder &&
                    binding.storageRootKey ==
                        favoriteGroupStorageRootKey(dataPath),
              );
          hits[window.name] = 'phase=${journal?.phase.name}'
              '|table=$tableThere'
              '|binding=$boundHere'
              '|inputCleared=${journal?.inputJson == '{}'}'
              '|rootKey=${rootKey ?? '-'}';
        },
      );

      final result = await service.runImportOperation(
        opId: opId,
        targetRoot: dataPath,
        sourceDatabase: legacy,
        groupsJson: _portableBytes(
          originId: 'origin-window',
          groups: <FavoriteGroupPortableEntry>[
            _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
            _portableGroup('pkg-b', '百合组', 2),
            _portableGroup('pkg-empty', '空组', 5),
          ],
          folders: <FavoriteFolderPortableEntry>[
            _portableFolder(folder, 'pkg-b', 0),
          ],
        ),
      );
      expect(result.groupMapping, isNotEmpty);

      final missing = LocalFavoriteCommitWindow.values
          .where((window) => !hits.containsKey(window.name))
          .map((window) => window.name)
          .toList();
      expect(
        missing,
        isEmpty,
        reason: '未命中的提交窗口：$missing；实际命中：$hits',
      );

      // 顺序：prepare 在最前，终态清理在最后。
      expect(order.first, LocalFavoriteCommitWindow.preparePersisted,
          reason: '实际顺序：${order.map((w) => w.name).toList()}');
      expect(order.last, LocalFavoriteCommitWindow.terminalCleaned,
          reason: '实际顺序：${order.map((w) => w.name).toList()}');

      // preparePersisted：journal 已落盘、物理库还干净。
      expect(hits['preparePersisted'], contains('phase=prepared'));
      expect(hits['preparePersisted'], contains('table=false'));
      // physicalCommitted：表已在盘上，metadata 仍未提交。
      expect(hits['physicalCommitted'], contains('table=true'));
      expect(hits['physicalCommitted'], contains('binding=false'));
      // legacyApplied：与 durable phase 同名同步。
      expect(hits['legacyApplied'], contains('phase=legacyApplied'));
      // metadataCommitted：binding 已在组库，且不早于该阶段。
      expect(hits['metadataCommitted'], contains('binding=true'));
      expect(hits['metadataCommitted'], isNot(contains('phase=prepared')));
      expect(hits['metadataCommitted'], isNot(contains('phase=legacyApplied')));
      // terminalCleaned：大输入已收缩成收据。
      expect(hits['terminalCleaned'], contains('inputCleared=true'));
    });
  });

  group('映射身份与输入不可变', () {
    test('同 (origin, source_group) 复用；同 ID 改名保本地；异 ID 同名只加一级后缀', () async {
      // 本机已有同名组（不同稳定 ID）：导入必须让名而不是覆盖。
      await service.createGroup('百合组');

      final legacyA = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['101'],
      });
      final groupsA = _portableBytes(
        originId: 'origin-identity',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('A-百合', '百合组', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('百合', 'A-百合', 0),
        ],
      );
      final first = await service.runImportOperation(
        opId: 'identity-a1',
        targetRoot: dataPath,
        sourceDatabase: legacyA,
        groupsJson: groupsA,
      );
      final importedId = first.groupMapping['A-百合']!;
      expect(importedId, isNot('A-百合'));
      // 导入提交即发布快照，直接读公开的组列表/归属，不再靠重启拿新快照。
      expect(
        service.groups.firstWhere((g) => g.groupId == importedId).displayName,
        '百合组（导入）',
      );
      expect(service.groupIdOfFolder('百合'), importedId);
      final groupCountAfterFirst = service.groups.length;

      // 同一份包重复导入：复用既有映射，绝不产生第二个「（导入）」组。
      final again = await service.runImportOperation(
        opId: 'identity-a2',
        targetRoot: dataPath,
        sourceDatabase: legacyA,
        groupsJson: groupsA,
      );
      expect(again.groupMapping['A-百合'], importedId);
      // 同上：直接按本次提交后发布的快照判定组数。
      expect(service.groups, hasLength(groupCountAfterFirst));
      expect(
        service.groups.where((g) => g.displayName.startsWith('百合组（导入')),
        hasLength(1),
      );

      // 同稳定 ID 改名：保本机名/序与映射，不跟着包内改名。
      final groupsA2 = _portableBytes(
        originId: 'origin-identity',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('A-百合', '百合组改名', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('百合', 'A-百合', 0),
        ],
      );
      final renamed = await service.runImportOperation(
        opId: 'identity-a3',
        targetRoot: dataPath,
        sourceDatabase: legacyA,
        groupsJson: groupsA2,
      );
      expect(renamed.groupMapping['A-百合'], importedId);
      // 改名后直接读发布后的快照：本机名/序不变，不跟包内改名。
      expect(
        service.groups.firstWhere((g) => g.groupId == importedId).displayName,
        '百合组（导入）',
      );
      expect(
        service.groups.where((g) => g.displayName == '百合组改名'),
        isEmpty,
      );

      // 异 origin、异 ID、同名：一次性「（导入2）」，重复导入不再加级。
      final legacyB = await _legacyDatabaseBytes(<String, List<String>>{
        '短篇': <String>['102'],
      });
      final groupsB = _portableBytes(
        originId: 'origin-identity-b',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('B-百合', '百合组', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('短篇', 'B-百合', 0),
        ],
      );
      final other = await service.runImportOperation(
        opId: 'identity-b1',
        targetRoot: dataPath,
        sourceDatabase: legacyB,
        groupsJson: groupsB,
      );
      final otherId = other.groupMapping['B-百合']!;
      // 异 ID 同名：直接读发布后的快照判定后缀与归属。
      expect(
        service.groups.firstWhere((g) => g.groupId == otherId).displayName,
        '百合组（导入2）',
      );
      expect(service.groupIdOfFolder('短篇'), otherId);

      final otherAgain = await service.runImportOperation(
        opId: 'identity-b2',
        targetRoot: dataPath,
        sourceDatabase: legacyB,
        groupsJson: groupsB,
      );
      expect(otherAgain.groupMapping['B-百合'], otherId);
      // 再导入同一包：直接读快照，确认两个「（导入）」组都在。
      expect(
        service.groups.where((g) => g.displayName.startsWith('百合组（导入')),
        hasLength(2),
      );
      expect(
        service.groups.where((g) => g.displayName == '百合组（导入3）'),
        isEmpty,
      );

      // 映射表每个 (origin, source_group) 只有一条，目标 ID 与结果一致。
      final mappings = service.storeOrNull!.listImportMappings();
      final mappingA = mappings.where((mapping) =>
          mapping.originId == 'origin-identity' &&
          mapping.sourceGroupId == 'A-百合');
      final mappingB = mappings.where((mapping) =>
          mapping.originId == 'origin-identity-b' &&
          mapping.sourceGroupId == 'B-百合');
      expect(mappingA, hasLength(1));
      expect(mappingB, hasLength(1));
      expect(mappingA.single.targetGroupId, importedId);
      expect(mappingB.single.targetGroupId, otherId);
      expect(importedId, isNot(otherId));
    });

    test('未知高版本与悬空 source token 在动 legacy 前显式失败', () async {
      final legacy = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['111'],
      });
      final valid = _portableBytes(
        originId: 'origin-invalid',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('pkg-b', '百合组', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('百合', 'pkg-b', 0),
        ],
      );

      final highVersion = _mutatePortableJson(valid, (json) {
        json['format_version'] = kFavoriteGroupsPortableFormatVersion + 1;
      });
      final highResult = await importPackage(
        _packageBytes(legacyDatabase: legacy, groupsJson: highVersion),
        name: 'high_version',
      );
      expect(highResult.ok, isFalse);
      expect(await legacyTableNames(), isNot(contains('百合')));
      expect(await service.storeOrNull!.listJournals(), isEmpty);
      expect(service.storeOrNull!.listBindings(), isEmpty);

      final dangling = _portableBytes(
        originId: 'origin-dangling',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('pkg-b', '百合组', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('幽灵', 'pkg-b', 0),
        ],
      );
      final danglingResult = await importPackage(
        _packageBytes(legacyDatabase: legacy, groupsJson: dangling),
        name: 'dangling_token',
      );
      expect(danglingResult.ok, isFalse);
      expect(await legacyTableNames(), isNot(contains('幽灵')));
      expect(await service.storeOrNull!.listJournals(), isEmpty);
    });

    test('同一 op 不同输入必须拒绝，已持久化输入逐字节不变', () async {
      final legacyA = await _legacyDatabaseBytes(<String, List<String>>{
        '百合': <String>['121', '122'],
        '短篇': <String>['123'],
      });
      final groupsA = _standardPortable('origin-immutable');
      const opId = 'import-immutable-input';

      // 先停在 prepared：输入副本已落盘、legacy 尚未改动。
      LocalFavoriteGroupService.debugSetOperationGate((id, phase) async {
        if (id == opId && phase == LocalFavoriteGroupJournalPhase.prepared) {
          throw StateError('fixture: stop before physical');
        }
      });
      await expectLater(
        service.runImportOperation(
          opId: opId,
          targetRoot: dataPath,
          sourceDatabase: legacyA,
          groupsJson: groupsA,
        ),
        throwsA(isA<StateError>()),
      );
      LocalFavoriteGroupService.debugSetOperationGate(null);

      final persisted = await importInputStore().read(opId);
      expect(persisted, isNotNull);
      expect(persisted!.packageLegacyBytes, legacyA);
      expect(persisted.snapshot.originId, 'origin-immutable');

      // 同一个 op 换一份输入：必须显式拒绝，不能静默沿用旧输入。
      final legacyB = await _legacyDatabaseBytes(<String, List<String>>{
        '长篇': <String>['124'],
      });
      final groupsB = _portableBytes(
        originId: 'origin-immutable-b',
        groups: <FavoriteGroupPortableEntry>[
          _portableGroup('pkg-default', '包内默认', 0, isDefault: true),
          _portableGroup('other-b', '另一个组', 1),
        ],
        folders: <FavoriteFolderPortableEntry>[
          _portableFolder('长篇', 'other-b', 0),
        ],
      );
      await expectLater(
        service.runImportOperation(
          opId: opId,
          targetRoot: dataPath,
          sourceDatabase: legacyB,
          groupsJson: groupsB,
        ),
        throwsA(isA<LocalFavoriteGroupException>()),
        reason: '同一 op 换了输入却继续执行，会把第二份包静默并进目标库',
      );
      expect((await importInputStore().read(opId))!.snapshot.originId,
          'origin-immutable');
      expect(await legacyTableNames(), isNot(contains('长篇')));

      // 用原输入继续同一 op：正常完成一次，且不重复写入。
      //
      // 这里 `reusedExisting` 是 **true**，依据是生产代码的既有语义，不是为通过
      // 而放宽：service 对“本次调用读到上一次已落盘的不可变输入”返回 true
      // （2465 `previouslyPrepared = inputs != null`，2602 `reusedExisting:
      // previouslyPrepared`），对“journal 已 committed、本次只回放收据”同样返回
      // true（2438-2456）。本用例第一次调用停在 prepared 的 gate 上，输入副本与
      // prepared journal 都已落盘，所以这一次是**续跑同一个 durable op**，不是新开
      // 一个 op；对照的是“全新开始”的导入必须为 false（见「成功导入清理大输入…」
      // 用例的 `first.reusedExisting`）。该字段没有“仅已提交才为真”的文档或调用
      // 方；`_committedCopyResult`（1556-1584）才是复制路径那个更窄的口径。
      // 「不重复写入」的强断言一条不动，并在后面补上组/映射各有且仅有一份。
      final retried = await service.runImportOperation(
        opId: opId,
        targetRoot: dataPath,
        sourceDatabase: legacyA,
        groupsJson: groupsA,
      );
      expect(retried.reusedExisting, isTrue);
      expect(
        retried.groupMapping.keys,
        containsAll(<String>['pkg-default', 'pkg-b', 'pkg-empty']),
      );
      expect(await legacyRowCount('百合'), 2);
      expect(
        manager.getAllComics('百合').map((item) => item.target).toList(),
        <String>['121', '122'],
      );

      // 续跑不得把同一个 op 写成两份收据，也不得把组/映射写第二遍。
      final store = service.storeOrNull!;
      expect(
        (await store.listJournals())
            .where((journal) => journal.opId == opId)
            .length,
        1,
      );
      final journal = await store.findJournal(opId);
      expect(journal!.phase, LocalFavoriteGroupJournalPhase.committed);
      expect(journal.input, isEmpty);
      final mappings = store
          .listImportMappings()
          .where((mapping) => mapping.originId == 'origin-immutable')
          .toList();
      expect(mappings, hasLength(3));
      expect(
        {for (final mapping in mappings) mapping.sourceGroupId},
        unorderedEquals(<String>['pkg-default', 'pkg-b', 'pkg-empty']),
      );
      for (final name in const <String>['包内默认', '百合组', '空组']) {
        expect(
          store.listGroups().where((group) => group.displayName == name),
          hasLength(1),
          reason: '组「$name」被写成了第二份',
        );
      }
    });
  });
}
