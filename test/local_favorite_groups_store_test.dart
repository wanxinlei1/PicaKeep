/// 收藏分组的独立 sidecar 存储：真实 SQLite 定向测试。
///
/// 覆盖范围（对应 F1 验收）：
/// 1. 真实重开：组/绑定/映射/顺序/journal 全部跨进程重开可见，`origin_id` 稳定；
/// 2. 默认组保护：固定 ID、不可删、可改名/排序，且 schema 层只允许一个默认组；
/// 3. 组名 NOCASE 唯一：大小写差异视为重名，默认组同名同样拒绝；
/// 4. 排序归一：非法/重复/缺失序号收敛为连续 `0..n-1`，组序与夹序互不影响；
/// 5. 根区分：同一夹名在不同物理根上是不同 binding，休眠根不被误清；
/// 6. 删组全绑定迁移：跨根（含休眠根）binding 与导入映射一起迁回默认组；
/// 7. 映射稳定复用：`(origin_id, source_group_id)` 重复登记不产生第二条；
/// 8. journal 原语：prepare 幂等/冲突、阶段只前进、未提交拒绝 terminal 清理、
///    同事务组合写入提交与回滚、已提交收据清理后仍保留幂等摘要；
/// 9. 错误契约：`retryable`/`opId` 语义、忙锁翻译为 `group_busy`。
///
/// 这里只测 store 自身；legacy 库与跨库协议归 F2，不在本文件伪造。
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_groups_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    if (Platform.isWindows) {
      // 生产代码用 `package:sqlite3` 直接开库；Windows 测试机必须先把原生库指向
      // 仓库自带的 `windows/sqlite3.dll`（与既有迁移/封面测试同一套做法）。
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
  });

  late Directory root;
  late Directory otherRoot;
  late LocalFavoriteGroupsStore store;

  String sidecar([Directory? directory]) =>
      p.join((directory ?? root).path, localFavoriteGroupsDatabaseFileName);

  Future<LocalFavoriteGroupsStore> reopen() =>
      LocalFavoriteGroupsStore.open(databasePath: sidecar());

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pk_fav_groups_');
    otherRoot = await Directory.systemTemp.createTemp('pk_fav_groups_other_');
    store = await LocalFavoriteGroupsStore.open(databasePath: sidecar());
  });

  tearDown(() async {
    await store.close();
    if (await root.exists()) await root.delete(recursive: true);
    if (await otherRoot.exists()) await otherRoot.delete(recursive: true);
  });

  String rootKeyA() => favoriteGroupStorageRootKey(root.path);
  String rootKeyB() => favoriteGroupStorageRootKey(otherRoot.path);

  group('打开与稳定身份', () {
    test('新建库自带唯一默认组，且 origin_id 在重开后保持不变', () async {
      final groups = store.listGroups();
      expect(groups, hasLength(1));
      expect(groups.single.groupId, localFavoriteDefaultGroupId);
      expect(groups.single.isDefault, isTrue);
      expect(groups.single.displayName, localFavoriteDefaultGroupName);
      expect(store.originId, isNotEmpty);

      final firstOrigin = store.originId;
      await store.close();
      store = await reopen();
      expect(store.originId, firstOrigin);
      expect(store.listGroups().single.groupId, localFavoriteDefaultGroupId);
    });

    test('显式 origin_id 冲突时拒绝覆盖既有身份', () async {
      final origin = store.originId;
      await store.close();
      await expectLater(
        LocalFavoriteGroupsStore.open(
            databasePath: sidecar(), originId: '$origin-other'),
        throwsA(isA<LocalFavoriteGroupStorageException>()
            .having((e) => e.code, 'code', 'store_origin_mismatch')),
      );
      store = await reopen();
      expect(store.originId, origin);
    });

    test('已存在的零字节文件可新建组库并持久保存默认组与新组', () async {
      final file = await File(sidecar(otherRoot)).create();
      expect(await file.exists(), isTrue);
      expect(await file.length(), 0);
      final fresh = await LocalFavoriteGroupsStore.open(databasePath: file.path);
      final origin = fresh.originId;
      try {
        expect(origin, isNotEmpty);
        expect(fresh.listGroups(), hasLength(1));
        expect(fresh.listGroups().single.groupId, localFavoriteDefaultGroupId);
        expect(fresh.listGroups().single.isDefault, isTrue);
        await fresh.createGroup('零字节新库', groupId: 'grp_zero_file');
      } finally {
        await fresh.close();
      }
      expect(await file.length(), greaterThan(0));

      final reopened =
          await LocalFavoriteGroupsStore.open(databasePath: file.path);
      try {
        expect(reopened.originId, origin);
        expect(reopened.findGroup('grp_zero_file')!.displayName, '零字节新库');
        expect(reopened.listGroups().where((g) => g.isDefault).single.groupId,
            localFavoriteDefaultGroupId);
      } finally {
        await reopened.close();
      }
    });

    test('origin_id 冲突使 schema 补建、顺序归一与默认组修复整体回滚', () async {
      final origin = store.originId;
      final group = await store.createGroup('已有组');
      await store.bindFolder(
        storageRootKey: rootKeyA(),
        folderName: '已有夹',
        groupId: group.groupId,
      );
      await store.close();

      List<List<Object?>> rows(Database db, String sql) => [
            for (final row in db.select(sql)) row.values.toList(growable: false),
          ];
      Map<String, Object?> persistedState(Database db) => {
            'userVersion': db.userVersion,
            'schema': rows(db,
                "SELECT type, name, tbl_name, sql FROM sqlite_master "
                "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"),
            'meta': rows(db, 'SELECT * FROM meta ORDER BY key'),
            'groups': rows(db, 'SELECT * FROM groups ORDER BY group_id'),
            'bindings': rows(db,
                'SELECT * FROM bindings ORDER BY storage_root_key, folder_name'),
            'mappings': rows(db,
                'SELECT * FROM import_mappings ORDER BY origin_id, source_group_id'),
          };

      late Map<String, Object?> before;
      final db = sqlite3.open(sidecar());
      try {
        // 真实旧库状态：缺 journal 表与默认组，保留跳号顺序；拒绝身份覆盖时
        // 连带的初始化修复也不得持久化。只比较数据库结果，不调用内部辅助方法。
        db.execute('DROP TABLE group_ops');
        db.execute('DELETE FROM groups WHERE group_id = ?',
            [localFavoriteDefaultGroupId]);
        db.execute('UPDATE groups SET group_order = 17 WHERE group_id = ?',
            [group.groupId]);
        db.execute('UPDATE bindings SET folder_order = 8');
        db.userVersion = 0;
        before = persistedState(db);
      } finally {
        db.dispose();
      }

      await expectLater(
        LocalFavoriteGroupsStore.open(
                databasePath: sidecar(), originId: '$origin-other')
            .then((opened) async {
          await opened.close();
          return opened;
        }),
        throwsA(isA<LocalFavoriteGroupStorageException>()
            .having((e) => e.code, 'code', 'store_origin_mismatch')),
      );
      final after = sqlite3.open(sidecar(), mode: OpenMode.readOnly);
      try {
        expect(persistedState(after), before);
        expect(after.userVersion, 0);
        expect(after.select("SELECT name FROM sqlite_master "
            "WHERE type = 'table' AND name = 'group_ops'"), isEmpty);
        expect(after.select('SELECT group_id FROM groups WHERE group_id = ?',
            [localFavoriteDefaultGroupId]), isEmpty);
        expect(after.select('SELECT group_order FROM groups').single['group_order'],
            17);
        expect(after.select('SELECT folder_order FROM bindings').single['folder_order'],
            8);
      } finally {
        after.dispose();
      }
    });

    test('打开后写满结构，真实重开后组/绑定/映射/顺序原样恢复', () async {
      final second = await store.createGroup('第二组');
      await store.renameGroup(localFavoriteDefaultGroupId, '改名默认');
      await store.bindFolder(
        storageRootKey: rootKeyA(),
        folderName: 'A',
        groupId: second.groupId,
        folderOrder: 0,
        incarnation: 'inc-1',
        evidence: 'created',
      );
      await store.bindFolder(
        storageRootKey: rootKeyA(),
        folderName: 'B',
        groupId: second.groupId,
        folderOrder: 1,
      );
      await store.upsertImportMapping(
        originId: 'pkg-origin',
        sourceGroupId: 'src-g1',
        targetGroupId: second.groupId,
      );
      final before = store.committedSnapshot;

      await store.close();
      store = await reopen();
      final after = store.committedSnapshot;

      expect(after.groups.map((g) => g.groupId).toList(),
          before.groups.map((g) => g.groupId).toList());
      expect(after.groupById(localFavoriteDefaultGroupId)!.displayName, '改名默认');
      expect(after.bindings, before.bindings);
      expect(
          after.bindingsForRoot(rootKeyA()).map((b) => b.folderName).toList(),
          ['A', 'B']);
      expect(after.bindingsForRoot(rootKeyA()).first.incarnation, 'inc-1');
      expect(after.mappings, before.mappings);
      expect(after.mappingFor('pkg-origin', 'src-g1')!.targetGroupId,
          second.groupId);
    });

    test('关闭后所有写入与读取都返回 group_unavailable（可重试）', () async {
      await store.close();
      await expectLater(
        store.createGroup('x'),
        throwsA(isA<LocalFavoriteGroupUnavailableException>()
            .having((e) => e.code, 'code', 'group_unavailable')
            .having((e) => e.retryable, 'retryable', isTrue)),
      );
      expect(() => store.committedSnapshot,
          throwsA(isA<LocalFavoriteGroupUnavailableException>()));
    });
  });

  group('默认组保护', () {
    test('默认组不可删除，业务错误码稳定', () async {
      await expectLater(
        store.deleteGroup(localFavoriteDefaultGroupId),
        throwsA(isA<LocalFavoriteGroupProtectedException>()
            .having((e) => e.code, 'code', 'group_protected')),
      );
      expect(store.listGroups(), hasLength(1));
    });

    test('默认组可改名，且改名后仍不可删', () async {
      final renamed =
          await store.renameGroup(localFavoriteDefaultGroupId, '我的默认');
      expect(renamed.displayName, '我的默认');
      expect(renamed.isDefault, isTrue);
      await expectLater(store.deleteGroup(localFavoriteDefaultGroupId),
          throwsA(isA<LocalFavoriteGroupProtectedException>()));
    });

    test('默认组可参与重排，但对象身份与 isDefault 不变', () async {
      final second = await store.createGroup('第二组');
      final reordered = await store
          .reorderGroups([second.groupId, localFavoriteDefaultGroupId]);
      expect(reordered.map((g) => g.groupId).toList(),
          [second.groupId, localFavoriteDefaultGroupId]);
      expect(reordered.map((g) => g.groupOrder).toList(), [0, 1]);
      expect(
          reordered
              .firstWhere((g) => g.groupId == localFavoriteDefaultGroupId)
              .isDefault,
          isTrue);
    });

    test('外部把默认标记挪走后，重开自愈回固定 ID', () async {
      final second = await store.createGroup('第二组');
      await store.close();
      final db = sqlite3.open(sidecar());
      db.execute('UPDATE groups SET is_default = 0 WHERE group_id = ?',
          [localFavoriteDefaultGroupId]);
      db.execute('UPDATE groups SET is_default = 1 WHERE group_id = ?',
          [second.groupId]);
      db.dispose();

      store = await reopen();
      expect(store.listGroups().where((g) => g.isDefault), hasLength(1));
      expect(store.listGroups().singleWhere((g) => g.isDefault).groupId,
          localFavoriteDefaultGroupId);
    });
  });

  group('组名校验', () {
    test('trim 后为空的名字被拒绝（含默认组改名）', () async {
      await expectLater(
        store.createGroup('   '),
        throwsA(isA<LocalFavoriteGroupNameInvalidException>()
            .having((e) => e.code, 'code', 'group_name_invalid')),
      );
      await expectLater(
        store.renameGroup(localFavoriteDefaultGroupId, ' \t '),
        throwsA(isA<LocalFavoriteGroupNameInvalidException>()),
      );
    });

    test('大小写不同视为重名（SQLite NOCASE）', () async {
      await store.createGroup('Reading');
      await expectLater(
        store.createGroup('reading'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
      await expectLater(
        store.createGroup('READING'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
    });

    test('非 ASCII É/é 在 SQLite NOCASE 下不同，快照与重开不混淆', () async {
      final upper = await store.createGroup('É');
      final lower = await store.createGroup('é');
      expect(upper.groupId, isNot(lower.groupId));
      expect(store.committedSnapshot.groupByName('É')!.groupId, upper.groupId);
      expect(store.committedSnapshot.groupByName('é')!.groupId, lower.groupId);
      expect(store.listGroups().map((g) => g.displayName).toList(),
          [localFavoriteDefaultGroupName, 'É', 'é']);

      // SQLite NOCASE 仅折叠 ASCII；上述两名可并存，ASCII 同名仍需冲突。
      final ascii = await store.createGroup('Reading');
      await expectLater(
        store.createGroup('reading'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
      await expectLater(
        store.renameGroup(lower.groupId, 'READING'),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );

      await store.close();
      store = await reopen();
      expect(store.findGroup(upper.groupId)!.displayName, 'É');
      expect(store.findGroup(lower.groupId)!.displayName, 'é');
      expect(store.committedSnapshot.groupByName('É')!.groupId, upper.groupId);
      expect(store.committedSnapshot.groupByName('é')!.groupId, lower.groupId);
      expect(store.committedSnapshot.groupByName('rEaDiNg')!.groupId,
          ascii.groupId);
      expect(store.listGroups(), hasLength(4));
    });

    test('默认组名称同样参与 NOCASE 唯一校验', () async {
      await expectLater(
        store.createGroup(localFavoriteDefaultGroupName.toUpperCase()),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
      final second = await store.createGroup('第二组');
      await expectLater(
        store.renameGroup(second.groupId, localFavoriteDefaultGroupName),
        throwsA(isA<LocalFavoriteGroupNameConflictException>()),
      );
    });

    test('名字首尾空白被 trim 后再比较与保存', () async {
      final created = await store.createGroup('  旅行  ');
      expect(created.displayName, '旅行');
      await expectLater(store.createGroup('旅行 '),
          throwsA(isA<LocalFavoriteGroupNameConflictException>()));
    });

    test('外部写入制造重名后，下一次写入必须被唯一索引挡住', () async {
      await store.createGroup('Alpha');
      await store.close();
      final db = sqlite3.open(sidecar());
      try {
        expect(
          () => db.execute(
              "INSERT INTO groups(group_id, display_name, group_order, is_default, "
              "created_at, updated_at) VALUES('grp_dup', 'alpha', 9, 0, 0, 0)"),
          throwsA(anything),
        );
      } finally {
        db.dispose();
      }
      store = await reopen();
      expect(store.listGroups().where((g) => g.displayName == 'Alpha'),
          hasLength(1));
    });
  });

  group('排序归一', () {
    test('组序归一为连续 0..n-1，且顺序不被字典序打乱', () async {
      final a = await store.createGroup('A');
      final b = await store.createGroup('B');
      final c = await store.createGroup('C');
      expect([a.groupOrder, b.groupOrder, c.groupOrder], [1, 2, 3]);

      final reordered = await store.reorderGroups(
          [c.groupId, a.groupId, b.groupId, localFavoriteDefaultGroupId]);
      expect(reordered.map((g) => g.displayName).toList(),
          ['C', 'A', 'B', localFavoriteDefaultGroupName]);
      expect(reordered.map((g) => g.groupOrder).toList(), [0, 1, 2, 3]);
    });

    test('排序输入不完整或重复时拒绝，且不改动既有顺序', () async {
      final a = await store.createGroup('A');
      await store.createGroup('B');
      await expectLater(
        store.reorderGroups([a.groupId]),
        throwsA(isA<LocalFavoriteGroupOrderException>()),
      );
      await expectLater(
        store.reorderGroups([a.groupId, a.groupId]),
        throwsA(isA<LocalFavoriteGroupOrderException>()),
      );
      expect(store.listGroups().first.groupId, localFavoriteDefaultGroupId);
      await expectLater(
        store.reorderGroups(
            [a.groupId, localFavoriteDefaultGroupId, 'grp_missing']),
        throwsA(isA<LocalFavoriteGroupOrderException>()),
      );
    });

    test('外部写入负序/跳号后，重开归一为连续夹序且组内相对顺序不变', () async {
      final group = await store.createGroup('组');
      await store.bindFolders([
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: 'one',
            groupId: group.groupId,
            folderOrder: 5),
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: 'two',
            groupId: group.groupId,
            folderOrder: 9),
      ]);
      await store.close();
      final db = sqlite3.open(sidecar());
      db.execute(
          "UPDATE bindings SET folder_order = -3 WHERE folder_name = 'one'");
      db.execute("UPDATE groups SET group_order = 42 WHERE group_id = ?",
          [group.groupId]);
      db.dispose();

      store = await reopen();
      expect(store.listGroups().map((g) => g.groupOrder).toList(), [0, 1]);
      expect(
        store
            .listBindingsForGroup(group.groupId)
            .map((b) => (b.folderName, b.folderOrder))
            .toList(),
        [('one', 0), ('two', 1)],
      );
    });
  });

  group('bindFolder 槽位与重绑', () {
    test('同组 A0/B1/C2 显式把 A 移到 slot2 后为 B,C,A，重开不变', () async {
      final group = await store.createGroup('组');
      const names = ['A', 'B', 'C'];
      for (var index = 0; index < names.length; index++) {
        await store.bindFolder(
          storageRootKey: rootKeyA(),
          folderName: names[index],
          groupId: group.groupId,
          folderOrder: index,
        );
      }
      expect(
        store.listBindingsForGroup(group.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        [('A', 0), ('B', 1), ('C', 2)],
      );

      final moved = await store.bindFolder(
        storageRootKey: rootKeyA(),
        folderName: 'A',
        groupId: group.groupId,
        folderOrder: 2,
      );
      expect(moved.folderOrder, 2);
      const expected = [('B', 0), ('C', 1), ('A', 2)];
      expect(
        store.listBindingsForGroup(group.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expected,
      );

      await store.close();
      store = await reopen();
      expect(
        store.listBindingsForGroup(group.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expected,
      );
    });

    test('同组重复 bind 不传 order 保原位且不挤其它夹，重开不变', () async {
      final group = await store.createGroup('组');
      const names = ['A', 'B', 'C'];
      for (var index = 0; index < names.length; index++) {
        await store.bindFolder(
          storageRootKey: rootKeyA(),
          folderName: names[index],
          groupId: group.groupId,
          folderOrder: index,
        );
      }
      const expected = [('A', 0), ('B', 1), ('C', 2)];
      expect(
        store.listBindingsForGroup(group.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expected,
      );

      for (var repeat = 0; repeat < 2; repeat++) {
        final rebound = await store.bindFolder(
          storageRootKey: rootKeyA(),
          folderName: 'B',
          groupId: group.groupId,
        );
        expect(rebound.folderOrder, 1);
        expect(
          store.listBindingsForGroup(group.groupId)
              .map((b) => (b.folderName, b.folderOrder)).toList(),
          expected,
        );
      }

      await store.close();
      store = await reopen();
      expect(
        store.listBindingsForGroup(group.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expected,
      );
    });

    test('跨组 D 移到目标 slot0 后源组与目标组夹序均连续，重开相同', () async {
      final source = await store.createGroup('源组');
      final target = await store.createGroup('目标组');
      const sourceNames = ['A', 'D', 'E'];
      const targetNames = ['B', 'C'];
      await store.bindFolders([
        for (var index = 0; index < sourceNames.length; index++)
          LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: sourceNames[index],
            groupId: source.groupId,
            folderOrder: index,
          ),
        for (var index = 0; index < targetNames.length; index++)
          LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: targetNames[index],
            groupId: target.groupId,
            folderOrder: index,
          ),
      ]);
      expect(
        store.listBindingsForGroup(source.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        [('A', 0), ('D', 1), ('E', 2)],
      );
      expect(
        store.listBindingsForGroup(target.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        [('B', 0), ('C', 1)],
      );

      final moved = await store.bindFolder(
        storageRootKey: rootKeyA(),
        folderName: 'D',
        groupId: target.groupId,
        folderOrder: 0,
      );
      expect(moved.groupId, target.groupId);
      expect(moved.folderOrder, 0);
      const expectedSource = [('A', 0), ('E', 1)];
      const expectedTarget = [('D', 0), ('B', 1), ('C', 2)];
      expect(
        store.listBindingsForGroup(source.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expectedSource,
      );
      expect(
        store.listBindingsForGroup(target.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expectedTarget,
      );

      await store.close();
      store = await reopen();
      expect(store.resolveGroupIdForFolder(rootKeyA(), 'D'), target.groupId);
      expect(
        store.listBindingsForGroup(source.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expectedSource,
      );
      expect(
        store.listBindingsForGroup(target.groupId)
            .map((b) => (b.folderName, b.folderOrder)).toList(),
        expectedTarget,
      );
    });
  });

  group('根区分与休眠根', () {
    test('同名夹在不同物理根上是不同 binding', () async {
      final group = await store.createGroup('组');
      await store.bindFolder(
          storageRootKey: rootKeyA(), folderName: '同名', groupId: group.groupId);
      expect(store.resolveGroupIdForFolder(rootKeyA(), '同名'), group.groupId);
      expect(store.resolveGroupIdForFolder(rootKeyB(), '同名'),
          localFavoriteDefaultGroupId);

      await store.bindFolder(
          storageRootKey: rootKeyB(),
          folderName: '同名',
          groupId: localFavoriteDefaultGroupId);
      expect(store.resolveGroupIdForFolder(rootKeyB(), '同名'),
          localFavoriteDefaultGroupId);
      expect(store.resolveGroupIdForFolder(rootKeyA(), '同名'), group.groupId);
    });

    test('根 key 与路径写法无关：不同分隔符/相对写法收敛为同一身份', () {
      expect(
          favoriteGroupStorageRootKey(root.path),
          favoriteGroupStorageRootKey(
              '${root.path}${Platform.pathSeparator}.'));
      expect(
          favoriteGroupStorageRootKey(root.path),
          favoriteGroupStorageRootKey(
              '${root.path}${Platform.pathSeparator}${Platform.pathSeparator}'));
    });

    test('只清理传入根的缺失夹，休眠根 binding 原样保留', () async {
      final group = await store.createGroup('组');
      await store.bindFolders([
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: 'exists',
            groupId: group.groupId,
            folderOrder: 0),
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: 'gone',
            groupId: group.groupId,
            folderOrder: 1),
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyB(),
            folderName: 'dormant',
            groupId: group.groupId,
            folderOrder: 0),
      ]);

      final removed = await store.pruneMissingBindings(
          storageRootKey: rootKeyA(), existingFolderNames: ['exists']);
      expect(removed.map((b) => b.folderName).toList(), ['gone']);
      expect(store.listBindingsForRoot(rootKeyA()).map((b) => b.folderName),
          ['exists']);
      expect(store.listBindingsForRoot(rootKeyB()).map((b) => b.folderName),
          ['dormant']);
      expect(store.listBindingsForGroup(group.groupId).map((b) => b.folderName),
          containsAll(['exists', 'dormant']));
    });

    test('保留元数据表名与 sqlite_ 前缀不能作为夹登记', () async {
      final group = await store.createGroup('组');
      for (final name in [
        'folder_sync',
        'folder_order',
        'folder_meta',
        'sqlite_sequence',
        '   '
      ]) {
        await expectLater(
          store.bindFolder(
              storageRootKey: rootKeyA(),
              folderName: name,
              groupId: group.groupId),
          throwsA(isA<LocalFavoriteGroupBindingException>()),
          reason: name,
        );
      }
    });

    test('未登记过 binding 的夹按默认组解释，且不会因读取而建 binding', () async {
      expect(store.resolveGroupIdForFolder(rootKeyA(), '从未登记'),
          localFavoriteDefaultGroupId);
      expect(store.listBindings(), isEmpty);
    });
  });

  group('删组与迁移', () {
    test('删除空组不产生迁移，剩余组序连续且重开后仍已删除', () async {
      final empty = await store.createGroup('空组');
      final keep = await store.createGroup('保留');

      final deletion = await store.deleteGroup(empty.groupId);
      expect(deletion.groupId, empty.groupId);
      expect(deletion.migratedBindingCount, 0);
      expect(deletion.migratedMappingCount, 0);
      expect(deletion.affectedRootKeys, isEmpty);
      expect(store.findGroup(empty.groupId), isNull);
      expect(
        store.listGroups().map((g) => (g.groupId, g.groupOrder)).toList(),
        [(localFavoriteDefaultGroupId, 0), (keep.groupId, 1)],
      );
      expect(store.listBindings(), isEmpty);
      expect(store.listImportMappings(), isEmpty);

      await store.close();
      store = await reopen();
      expect(store.findGroup(empty.groupId), isNull);
      expect(
        store.listGroups().map((g) => (g.groupId, g.groupOrder)).toList(),
        [(localFavoriteDefaultGroupId, 0), (keep.groupId, 1)],
      );
      expect(store.listBindings(), isEmpty);
      expect(store.listImportMappings(), isEmpty);
    });
    test('删组把全部 binding（含休眠根）与映射迁回默认组并保相对顺序', () async {
      final group = await store.createGroup('待删');
      await store.bindFolders([
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: 'a1',
            groupId: group.groupId,
            folderOrder: 0),
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: 'a2',
            groupId: group.groupId,
            folderOrder: 1),
        LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyB(),
            folderName: 'b1',
            groupId: group.groupId,
            folderOrder: 0),
      ]);
      await store.upsertImportMappings([
        LocalFavoriteImportMappingSpec(
            originId: 'pkg',
            sourceGroupId: 'src',
            targetGroupId: group.groupId),
      ]);

      final deletion = await store.deleteGroup(group.groupId);
      expect(deletion.migratedBindingCount, 3);
      expect(deletion.migratedMappingCount, 1);
      expect(deletion.affectedRootKeys.toSet(), {rootKeyA(), rootKeyB()});
      expect(store.findGroup(group.groupId), isNull);
      expect(store.resolveGroupIdForFolder(rootKeyA(), 'a1'),
          localFavoriteDefaultGroupId);
      expect(store.resolveGroupIdForFolder(rootKeyB(), 'b1'),
          localFavoriteDefaultGroupId);
      expect(
        store.listBindingsForRoot(rootKeyA()).map((b) => b.folderName).toList(),
        ['a1', 'a2'],
      );
      expect(
        store
            .listBindingsForRoot(rootKeyA())
            .map((b) => b.folderOrder)
            .toList(),
        [0, 1],
      );
      expect(store.listImportMappings().single.targetGroupId,
          localFavoriteDefaultGroupId);

      await store.close();
      store = await reopen();
      expect(store.listBindings(), hasLength(3));
      expect(store.listImportMappings().single.targetGroupId,
          localFavoriteDefaultGroupId);
    });

    test('删组不动其它组的 binding，也不产生 dangling group_id', () async {
      final keep = await store.createGroup('保留');
      final drop = await store.createGroup('删除');
      await store.bindFolder(
          storageRootKey: rootKeyA(),
          folderName: 'keep',
          groupId: keep.groupId);
      await store.bindFolder(
          storageRootKey: rootKeyA(),
          folderName: 'drop',
          groupId: drop.groupId);

      await store.deleteGroup(drop.groupId);
      expect(store.resolveGroupIdForFolder(rootKeyA(), 'keep'), keep.groupId);
      expect(store.resolveGroupIdForFolder(rootKeyA(), 'drop'),
          localFavoriteDefaultGroupId);
      final known = store.listGroups().map((g) => g.groupId).toSet();
      expect(
          store.listBindings().every((b) => known.contains(b.groupId)), isTrue);
    });
  });

  group('导入映射', () {
    test('同一 (origin, source) 重复登记复用一条并按最新目标更新', () async {
      final first = await store.createGroup('一');
      final second = await store.createGroup('二');
      await store.upsertImportMapping(
          originId: 'pkg', sourceGroupId: 'g1', targetGroupId: first.groupId);
      await store.upsertImportMapping(
          originId: 'pkg', sourceGroupId: 'g1', targetGroupId: second.groupId);
      expect(store.listImportMappings(), hasLength(1));
      expect(store.listImportMappings().single.targetGroupId, second.groupId);
    });

    test('同 ID 改名仍命中同一映射；不同 ID 同名各自登记', () async {
      final first = await store.createGroup('出行');
      await store.upsertImportMapping(
          originId: 'pkg',
          sourceGroupId: 'src-g1',
          targetGroupId: first.groupId);

      await store.renameGroup(first.groupId, '出行改名');
      expect(store.committedSnapshot.mappingFor('pkg', 'src-g1')!.targetGroupId,
          first.groupId);

      final second = await store.createGroup('出行改名（导入）');
      await store.upsertImportMapping(
          originId: 'pkg',
          sourceGroupId: 'src-g2',
          targetGroupId: second.groupId);
      expect(store.listImportMappings(), hasLength(2));
      expect(
          store
              .listImportMappings()
              .map((m) => (m.sourceGroupId, m.targetGroupId))
              .toList(),
          [('src-g1', first.groupId), ('src-g2', second.groupId)]);
    });

    test('映射的目标组被删后改指默认组，不留悬空引用', () async {
      final group = await store.createGroup('包内组');
      await store.upsertImportMapping(
          originId: 'pkg', sourceGroupId: 'src', targetGroupId: group.groupId);
      await store.deleteGroup(group.groupId);
      final mapping = store.listImportMappings().single;
      expect(mapping.targetGroupId, localFavoriteDefaultGroupId);
      expect(mapping.originId, 'pkg');
      expect(mapping.sourceGroupId, 'src');
    });

    test('同一批映射内重复键直接拒绝，且不落半批数据', () async {
      final group = await store.createGroup('组');
      await expectLater(
        store.upsertImportMappings([
          LocalFavoriteImportMappingSpec(
              originId: 'pkg',
              sourceGroupId: 's',
              targetGroupId: group.groupId),
          LocalFavoriteImportMappingSpec(
              originId: 'pkg',
              sourceGroupId: 's',
              targetGroupId: group.groupId),
        ]),
        throwsA(isA<LocalFavoriteGroupBindingException>()),
      );
      expect(store.listImportMappings(), isEmpty);
    });
  });

  group('journal 状态恢复原语', () {
    test('prepare 幂等、同 op_id 不同输入拒绝，重开后记录仍在', () async {
      final entry = await store.prepareJournal(
          opId: 'op-1', kind: 'rename_folder', input: {'old': 'A', 'new': 'B'});
      expect(entry.phase, LocalFavoriteGroupJournalPhase.prepared);
      expect(entry.inputDigest, isNotEmpty);
      expect(entry.isPending, isTrue);

      final again = await store.prepareJournal(
          opId: 'op-1', kind: 'rename_folder', input: {'new': 'B', 'old': 'A'});
      expect(again.createdAtMillis, entry.createdAtMillis);
      expect(again.inputDigest, entry.inputDigest);

      await expectLater(
        store.prepareJournal(
            opId: 'op-1',
            kind: 'rename_folder',
            input: {'old': 'A', 'new': 'C'}),
        throwsA(isA<LocalFavoriteGroupJournalException>()
            .having((e) => e.code, 'code', 'group_journal_conflict')),
      );
      await expectLater(
        store.prepareJournal(
            opId: 'op-1',
            kind: 'delete_folder',
            input: {'old': 'A', 'new': 'B'}),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );

      await store.close();
      store = await reopen();
      final recovered = await store.findJournal('op-1');
      expect(recovered, isNotNull);
      expect(recovered!.phase, LocalFavoriteGroupJournalPhase.prepared);
      expect(recovered.input['new'], 'B');
      expect((await store.listPendingJournals()).single.opId, 'op-1');
    });

    test('阶段只前进，回退与已提交再推进都被拒绝', () async {
      await store.prepareJournal(opId: 'op-2', kind: 'copy_folder', input: {});
      await store.advanceJournal(
          'op-2', LocalFavoriteGroupJournalPhase.legacyApplied,
          legacySnapshotJson: '{"rows":2}');
      await expectLater(
        store.advanceJournal('op-2', LocalFavoriteGroupJournalPhase.prepared),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );
      await store.advanceJournal(
          'op-2', LocalFavoriteGroupJournalPhase.committed,
          receipt: {'result': 'ok'});
      await expectLater(
        store.advanceJournal(
            'op-2', LocalFavoriteGroupJournalPhase.metadataCommitted),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );
      expect(await store.listPendingJournals(), isEmpty);
    });

    test('未 committed 的 journal 拒绝 terminal 清理，已提交后可清理且保留摘要', () async {
      await store.prepareJournal(
          opId: 'op-3',
          kind: 'import_package',
          input: {'origin': 'pkg'},
          legacySnapshotJson: '{"big":"snapshot"}');
      await expectLater(
        store.finalizeJournal('op-3'),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );

      await store.advanceJournal(
          'op-3', LocalFavoriteGroupJournalPhase.committed,
          receipt: {'imported': 3});
      final finalized = await store.finalizeJournal('op-3');
      expect(finalized.inputJson, '{}');
      expect(finalized.legacySnapshotJson, isNull);
      expect(finalized.receipt!['imported'], 3);
      expect(finalized.inputDigest, isNotEmpty);

      final second = await store.finalizeJournal('op-3');
      expect(second.receipt!['imported'], 3);
    });

    test('同 phase receipt/snapshot 冲突拒绝，首次补快照与前进更新合法', () async {
      const snapshotA = '{"rows":["A"]}';
      const snapshotB = '{"rows":["B"]}';
      final prepared = await store.prepareJournal(
          opId: 'op-same-phase', kind: 'copy_folder', input: {});
      final revisionBefore = store.committedSnapshot.revision;
      expect(prepared.legacySnapshotJson, isNull);
      final filled = await store.advanceJournal(
        'op-same-phase',
        LocalFavoriteGroupJournalPhase.prepared,
        legacySnapshotJson: snapshotA,
      );
      expect(filled.phase, LocalFavoriteGroupJournalPhase.prepared);
      expect(filled.legacySnapshotJson, snapshotA);
      expect(filled.receipt, isNull);
      expect(await store.findJournal('op-same-phase'), filled);
      expect(store.committedSnapshot.revision, revisionBefore);

      final before = await store.advanceJournal(
        'op-same-phase',
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {'copied': 1},
      );
      expect(before.legacySnapshotJson, snapshotA);
      await expectLater(
        store.advanceJournal(
          'op-same-phase',
          LocalFavoriteGroupJournalPhase.legacyApplied,
          receipt: {'copied': 2},
        ),
        throwsA(isA<LocalFavoriteGroupJournalException>()
            .having((e) => e.opId, 'opId', 'op-same-phase')),
      );
      expect(await store.findJournal('op-same-phase'), before);
      await expectLater(
        store.advanceJournal(
          'op-same-phase',
          LocalFavoriteGroupJournalPhase.legacyApplied,
          receipt: {'copied': 1},
          legacySnapshotJson: snapshotB,
        ),
        throwsA(isA<LocalFavoriteGroupJournalException>()
            .having((e) => e.code, 'code', 'group_journal_conflict')
            .having((e) => e.opId, 'opId', 'op-same-phase')),
      );
      expect(await store.findJournal('op-same-phase'), before,
          reason: '快照、收据及创建/更新时间戳均不得改变');
      expect(store.committedSnapshot.revision, revisionBefore);

      final repeated = await store.advanceJournal(
        'op-same-phase',
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {'copied': 1},
        legacySnapshotJson: snapshotA,
      );
      expect(repeated.receipt, {'copied': 1});
      expect(repeated, before);
      expect(store.committedSnapshot.revision, revisionBefore);

      final advanced = await store.advanceJournal(
        'op-same-phase',
        LocalFavoriteGroupJournalPhase.metadataCommitted,
        legacySnapshotJson: snapshotB,
      );
      expect(advanced.phase, LocalFavoriteGroupJournalPhase.metadataCommitted);
      expect(advanced.legacySnapshotJson, snapshotB);
      expect(advanced.receipt, {'copied': 1});
      expect(store.committedSnapshot.revision, revisionBefore);
      await store.close();
      store = await reopen();
      expect(await store.findJournal('op-same-phase'), advanced);
    });

    test('terminal 冲突 receipt 与大快照修改拒绝，finalize 也不能覆盖收据',
        () async {
      await store.prepareJournal(
        opId: 'op-terminal-receipt',
        kind: 'copy_folder',
        input: {},
        legacySnapshotJson: '{"rows":1}',
      );
      final before = await store.advanceJournal(
        'op-terminal-receipt',
        LocalFavoriteGroupJournalPhase.committed,
        receipt: {'copied': 1},
      );
      await expectLater(
        store.advanceJournal(
          'op-terminal-receipt',
          LocalFavoriteGroupJournalPhase.committed,
          receipt: {'copied': 2},
        ),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );
      expect(await store.findJournal('op-terminal-receipt'), before);
      await expectLater(
        store.advanceJournal(
          'op-terminal-receipt',
          LocalFavoriteGroupJournalPhase.committed,
          legacySnapshotJson: '{"rows":2}',
        ),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );
      expect(await store.findJournal('op-terminal-receipt'), before);
      await expectLater(
        store.finalizeJournal('op-terminal-receipt', receipt: {'copied': 2}),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );
      expect(await store.findJournal('op-terminal-receipt'), before);

      await store.close();
      store = await reopen();
      expect(await store.findJournal('op-terminal-receipt'), before);
    });

    test('前进 phase 允许在既有 receipt 上补充提交信息并持久化', () async {
      await store.prepareJournal(
          opId: 'op-receipt-forward', kind: 'copy_folder', input: {});
      await store.advanceJournal(
        'op-receipt-forward',
        LocalFavoriteGroupJournalPhase.legacyApplied,
        receipt: {'copied': 1},
      );
      final metadata = await store.advanceJournal(
        'op-receipt-forward',
        LocalFavoriteGroupJournalPhase.metadataCommitted,
        receipt: {'copied': 1, 'mapped': 1},
      );
      expect(metadata.receipt, {'copied': 1, 'mapped': 1});
      final committed = await store.advanceJournal(
        'op-receipt-forward',
        LocalFavoriteGroupJournalPhase.committed,
        receipt: {'copied': 1, 'mapped': 1, 'result': 'ok'},
      );
      expect(committed.receipt, {'copied': 1, 'mapped': 1, 'result': 'ok'});
      await store.close();
      store = await reopen();
      expect(await store.findJournal('op-receipt-forward'), committed);
    });

    for (final viaFinalize in [false, true]) {
      test('terminal 空 receipt 可由 ${viaFinalize ? 'finalize' : 'advance'} 补齐',
          () async {
        const opId = 'op-fill-terminal-receipt';
        await store.prepareJournal(opId: opId, kind: 'copy_folder', input: {});
        final terminal = await store.advanceJournal(
            opId, LocalFavoriteGroupJournalPhase.committed);
        expect(terminal.receipt, isNull);
        expect(terminal.legacySnapshotJson, isNull);
        final revisionBefore = store.committedSnapshot.revision;
        await expectLater(
          store.advanceJournal(
            opId,
            LocalFavoriteGroupJournalPhase.committed,
            legacySnapshotJson: '{"rows":["A"]}',
          ),
          throwsA(isA<LocalFavoriteGroupJournalException>()
              .having((e) => e.code, 'code', 'group_journal_conflict')
              .having((e) => e.opId, 'opId', opId)),
        );
        expect(await store.findJournal(opId), terminal);
        expect(store.committedSnapshot.revision, revisionBefore);

        final filled = viaFinalize
            ? await store.finalizeJournal(opId, receipt: {'result': 'ok'})
            : await store.advanceJournal(
                opId,
                LocalFavoriteGroupJournalPhase.committed,
                receipt: {'result': 'ok'},
              );
        expect(filled.phase, LocalFavoriteGroupJournalPhase.committed);
        expect(filled.receipt, {'result': 'ok'});
        await store.close();
        store = await reopen();
        expect(await store.findJournal(opId), filled);
      });
    }

    test('仅 journal prepare、全部 phase 与 finalize 不改变结构快照 revision',
        () async {
      final before = store.committedSnapshot;
      await store.prepareJournal(
          opId: 'op-revision', kind: 'copy_folder', input: {'folder': 'A'});
      expect(store.committedSnapshot.revision, before.revision);
      await store.prepareJournal(
          opId: 'op-revision', kind: 'copy_folder', input: {'folder': 'A'});
      expect(store.committedSnapshot.revision, before.revision);
      for (final phase in [
        LocalFavoriteGroupJournalPhase.prepared,
        LocalFavoriteGroupJournalPhase.legacyApplied,
        LocalFavoriteGroupJournalPhase.metadataCommitted,
        LocalFavoriteGroupJournalPhase.committed,
      ]) {
        await store.advanceJournal('op-revision', phase);
        expect(store.committedSnapshot.revision, before.revision,
            reason: phase.name);
        expect(store.committedSnapshot.groups, before.groups);
        expect(store.committedSnapshot.bindings, before.bindings);
        expect(store.committedSnapshot.mappings, before.mappings);
      }
      await store.finalizeJournal('op-revision');
      expect(store.committedSnapshot.revision, before.revision);
      await store.finalizeJournal('op-revision');
      expect(store.committedSnapshot.revision, before.revision);
    });

    test('未知 op 的推进与清理都明确失败', () async {
      await expectLater(
        store.advanceJournal(
            'nope', LocalFavoriteGroupJournalPhase.legacyApplied),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );
      await expectLater(store.finalizeJournal('nope'),
          throwsA(isA<LocalFavoriteGroupJournalException>()));
      await expectLater(
          store.prepareJournal(opId: '  ', kind: 'x', input: const {}),
          throwsA(isA<LocalFavoriteGroupJournalException>()));
    });
  });

  group('同事务组合写入', () {
    test('bindings + 顺序 + 映射 + journal committed 在同一事务提交', () async {
      await store.prepareJournal(
          opId: 'op-combo', kind: 'copy_folder', input: {'target': '副本'});

      final outcome = await store.runInTransaction((tx) {
        final group = tx.createGroup('副本组');
        tx.bindFolder(
            storageRootKey: rootKeyA(),
            folderName: '源',
            groupId: group.groupId,
            folderOrder: 0);
        tx.bindFolder(
            storageRootKey: rootKeyA(),
            folderName: '副本',
            groupId: group.groupId,
            folderOrder: 1);
        tx.reorderFolders(
            storageRootKey: rootKeyA(),
            groupId: group.groupId,
            orderedFolderNames: ['副本', '源']);
        tx.upsertImportMapping(
            originId: 'pkg', sourceGroupId: 'g', targetGroupId: group.groupId);
        tx.advanceJournal('op-combo', LocalFavoriteGroupJournalPhase.committed,
            receipt: {'copied': 1});
        return group;
      });

      expect(store.resolveGroupIdForFolder(rootKeyA(), '副本'), outcome.groupId);
      expect(
        store.listBindingsForRoot(rootKeyA()).map((b) => b.folderName).toList(),
        ['副本', '源'],
      );
      expect(store.listImportMappings(), hasLength(1));
      final journal = await store.findJournal('op-combo');
      expect(journal!.phase, LocalFavoriteGroupJournalPhase.committed);
      expect(journal.receipt!['copied'], 1);
    });

    test('回调抛异常时组库整体回滚，journal 也不前移，快照不变', () async {
      await store.prepareJournal(
          opId: 'op-roll', kind: 'move_folder', input: {'folder': 'A'});
      final revisionBefore = store.committedSnapshot.revision;
      final groupCountBefore = store.listGroups().length;

      await expectLater(
        store.runInTransaction((tx) {
          final group = tx.createGroup('临时组');
          tx.bindFolder(
              storageRootKey: rootKeyA(),
              folderName: 'A',
              groupId: group.groupId);
          tx.advanceJournal(
              'op-roll', LocalFavoriteGroupJournalPhase.committed);
          throw StateError('legacy 提交失败');
        }),
        throwsA(isA<StateError>()),
      );

      expect(store.listGroups(), hasLength(groupCountBefore));
      expect(store.listBindings(), isEmpty);
      expect(store.committedSnapshot.revision, revisionBefore);
      final journal = await store.findJournal('op-roll');
      expect(journal!.phase, LocalFavoriteGroupJournalPhase.prepared);
    });

    test('结构操作携带 journal 参数时，同事务推进阶段（默认 metadataCommitted）', () async {
      await store.prepareJournal(
          opId: 'op-bind', kind: 'delete_group', input: {'group': '待删'});
      final group = await store.createGroup('待删');
      await store.bindFolder(
        storageRootKey: rootKeyA(),
        folderName: 'x',
        groupId: group.groupId,
      );

      await store.deleteGroup(group.groupId,
          journal: const LocalFavoriteGroupJournalCommit(
              opId: 'op-bind', receipt: {'migrated': 1}));
      final journal = await store.findJournal('op-bind');
      expect(journal!.phase, LocalFavoriteGroupJournalPhase.metadataCommitted);
      expect(journal.receipt!['migrated'], 1);
      expect(await store.listPendingJournals(), hasLength(1));

      // 组库已落盘但尚未确立提交决定：此时不允许清理大快照。
      await expectLater(store.finalizeJournal('op-bind'),
          throwsA(isA<LocalFavoriteGroupJournalException>()));

      await store.advanceJournal(
          'op-bind', LocalFavoriteGroupJournalPhase.committed);
      expect((await store.findJournal('op-bind'))!.phase,
          LocalFavoriteGroupJournalPhase.committed);
      expect((await store.finalizeJournal('op-bind')).inputJson, '{}');
    });

    test('committed journal 拒绝结构重放，清理并重开后仍拒绝且状态不变', () async {
      final group = await store.createGroup('提交前');
      const commit = LocalFavoriteGroupJournalCommit(
        opId: 'op-no-replay',
        phase: LocalFavoriteGroupJournalPhase.committed,
        receipt: {'result': 'ok'},
      );
      await store.prepareJournal(
        opId: commit.opId,
        kind: 'rename_group',
        input: {'group': group.groupId, 'name': '已提交'},
      );
      await store.renameGroup(group.groupId, '已提交', journal: commit);

      for (var replay = 0; replay < 2; replay++) {
        final before = store.committedSnapshot;
        final journalBefore = await store.findJournal(commit.opId);
        await expectLater(
          store.renameGroup(group.groupId, '重放不应覆盖', journal: commit),
          throwsA(isA<LocalFavoriteGroupJournalException>()
              .having((e) => e.code, 'code', 'group_journal_conflict')
              .having((e) => e.opId, 'opId', commit.opId)),
        );
        final after = store.committedSnapshot;
        expect(after.groups, before.groups);
        expect(after.bindings, before.bindings);
        expect(after.mappings, before.mappings);
        expect(after.revision, before.revision);
        expect(await store.findJournal(commit.opId), journalBefore);
        expect(store.findGroup(group.groupId)!.displayName, '已提交');

        if (replay == 0) {
          await store.finalizeJournal(commit.opId);
          await store.close();
          store = await reopen();
        }
      }
    });

    for (final (viaPrepare, replayFirst) in [
      (false, true),
      (false, false),
      (true, true),
      (true, false),
    ]) {
      test('旧 terminal ${viaPrepare ? 'prepare' : 'advance'} '
          '${replayFirst ? '先命中再写结构' : '先写结构再命中'}整体拒绝并回滚', () async {
        const opId = 'op-old-terminal-tx';
        await store.prepareJournal(opId: opId, kind: 'copy_folder', input: {});
        final journalBefore = await store.advanceJournal(
          opId,
          LocalFavoriteGroupJournalPhase.committed,
          receipt: {'result': 'ok'},
        );
        final before = store.committedSnapshot;

        await expectLater(
          store.runInTransaction((tx) {
            void replayTerminal() {
              if (viaPrepare) {
                tx.prepareJournal(opId: opId, kind: 'copy_folder', input: {});
              } else {
                tx.advanceJournal(
                  opId,
                  LocalFavoriteGroupJournalPhase.committed,
                  receipt: {'result': 'ok'},
                );
              }
            }

            if (replayFirst) replayTerminal();
            final group = tx.createGroup('不得落盘', groupId: 'grp_tx_replay');
            tx.bindFolder(
              storageRootKey: rootKeyA(),
              folderName: '不得落盘夹',
              groupId: group.groupId,
            );
            tx.upsertImportMapping(
              originId: 'replay-pkg',
              sourceGroupId: 'source-group',
              targetGroupId: group.groupId,
            );
            if (!replayFirst) replayTerminal();
          }),
          throwsA(isA<LocalFavoriteGroupJournalException>()
              .having((e) => e.code, 'code', 'group_journal_conflict')
              .having((e) => e.opId, 'opId', opId)),
        );

        expect(store.listGroups(), before.groups);
        expect(store.listBindings(), before.bindings);
        expect(store.listImportMappings(), before.mappings);
        final after = store.committedSnapshot;
        expect(after.groups, before.groups);
        expect(after.bindings, before.bindings);
        expect(after.mappings, before.mappings);
        expect(after.revision, before.revision);
        expect(await store.findJournal(opId), journalBefore);

        await store.close();
        store = await reopen();
        expect(store.findGroup('grp_tx_replay'), isNull);
        expect(store.listGroups(), before.groups);
        expect(store.listBindings(), before.bindings);
        expect(store.listImportMappings(), before.mappings);
        expect(await store.findJournal(opId), journalBefore);
      });
    }

    test('同事务新 op 重复 terminal/prepare 合法，重开后纯 prepare 复用收据', () async {
      const opId = 'op-new-terminal-tx';
      final revisionBefore = store.committedSnapshot.revision;
      final outcome = await store.runInTransaction((tx) {
        tx.prepareJournal(opId: opId, kind: 'copy_folder', input: {'folder': '新夹'});
        final group = tx.createGroup('首次提交组');
        tx.bindFolder(
          storageRootKey: rootKeyA(),
          folderName: '新夹',
          groupId: group.groupId,
        );
        tx.advanceJournal(
          opId,
          LocalFavoriteGroupJournalPhase.metadataCommitted,
          receipt: {'copied': 1},
        );
        final committed = tx.advanceJournal(
          opId,
          LocalFavoriteGroupJournalPhase.committed,
          receipt: {'copied': 1, 'result': 'ok'},
        );
        final repeated = tx.advanceJournal(
          opId,
          LocalFavoriteGroupJournalPhase.committed,
          receipt: {'copied': 1, 'result': 'ok'},
        );
        final preparedAgain = tx.prepareJournal(
            opId: opId, kind: 'copy_folder', input: {'folder': '新夹'});
        return (
          group: group,
          committed: committed,
          repeated: repeated,
          preparedAgain: preparedAgain,
        );
      });

      expect(outcome.repeated, outcome.committed);
      expect(outcome.preparedAgain, outcome.committed);
      expect(store.committedSnapshot.revision, revisionBefore + 1);
      expect(store.findGroup(outcome.group.groupId)!.displayName, '首次提交组');
      expect(store.resolveGroupIdForFolder(rootKeyA(), '新夹'), outcome.group.groupId);
      expect(await store.findJournal(opId), outcome.committed);
      expect(outcome.committed.phase, LocalFavoriteGroupJournalPhase.committed);
      expect(outcome.committed.receipt, {'copied': 1, 'result': 'ok'});
      expect(await store.listPendingJournals(), isEmpty);

      await store.close();
      store = await reopen();
      expect(store.findGroup(outcome.group.groupId)!.displayName, '首次提交组');
      expect(store.resolveGroupIdForFolder(rootKeyA(), '新夹'), outcome.group.groupId);
      expect(await store.findJournal(opId), outcome.committed);

      final beforeRead = store.committedSnapshot;
      final preparedOnly = await store.runInTransaction((tx) => tx.prepareJournal(
          opId: opId, kind: 'copy_folder', input: {'folder': '新夹'}));
      expect(preparedOnly, outcome.committed);
      expect(preparedOnly.receipt, {'copied': 1, 'result': 'ok'});
      expect(store.listGroups(), beforeRead.groups);
      expect(store.listBindings(), beforeRead.bindings);
      expect(store.listImportMappings(), beforeRead.mappings);
      final afterRead = store.committedSnapshot;
      expect(afterRead.groups, beforeRead.groups);
      expect(afterRead.bindings, beforeRead.bindings);
      expect(afterRead.mappings, beforeRead.mappings);
      expect(afterRead.revision, beforeRead.revision);
      expect(await store.findJournal(opId), outcome.committed);
    });

    test('携带不存在的 op_id 时结构操作回滚', () async {
      final before = store.listGroups().length;
      await expectLater(
        store.createGroup('不该存在',
            journal: const LocalFavoriteGroupJournalCommit(opId: 'missing-op')),
        throwsA(isA<LocalFavoriteGroupJournalException>()),
      );
      expect(store.listGroups(), hasLength(before));
    });
  });

  group('事务与关闭生命周期', () {
    test('异步事务回调被拒绝，await 前后均不能落盘且延迟异常不泄漏', () async {
      final resume = Completer<void>();
      final attempted = Completer<void>();
      Object? delayedError;
      final before = store.committedSnapshot;
      final operation = store.runInTransaction((tx) async {
        tx.createGroup('await 前写入', groupId: 'grp_async_before');
        await resume.future;
        try {
          tx.createGroup('await 后写入', groupId: 'grp_async_after');
        } catch (error) {
          delayedError = error;
          // 保留未被调用方接管的异步失败：store 必须消费被拒绝回调的 Future。
          rethrow;
        } finally {
          attempted.complete();
        }
      });

      try {
        await expectLater(operation, throwsA(isA<StateError>()));
      } finally {
        resume.complete();
        await attempted.future.timeout(const Duration(seconds: 2));
        // 让迟到 Future 的错误完成派发；泄漏为 unhandled 时测试必须失败。
        await Future<void>.delayed(Duration.zero);
      }
      expect(
        delayedError,
        isA<LocalFavoriteGroupUnavailableException>()
            .having((e) => e.code, 'code', 'group_unavailable')
            .having((e) => e.retryable, 'retryable', isTrue),
      );
      expect(store.findGroup('grp_async_before'), isNull);
      expect(store.findGroup('grp_async_after'), isNull);
      expect(store.committedSnapshot.groups, before.groups);
      expect(store.committedSnapshot.revision, before.revision);

      await store.close();
      store = await reopen();
      expect(store.findGroup('grp_async_before'), isNull);
      expect(store.findGroup('grp_async_after'), isNull);
      final next = await store.createGroup('队列仍可写');
      expect(next.displayName, '队列仍可写');
    });

    test('保留的事务句柄在回调结束后拒绝结构与 journal 写入', () async {
      late LocalFavoriteGroupsTransaction retained;
      await store.runInTransaction((tx) {
        retained = tx;
        tx.createGroup('正常提交', groupId: 'grp_committed_tx');
      });
      final before = store.committedSnapshot;

      expect(
        () => retained.createGroup('越界写入', groupId: 'grp_stale_tx'),
        throwsA(isA<LocalFavoriteGroupUnavailableException>()
            .having((e) => e.code, 'code', 'group_unavailable')
            .having((e) => e.retryable, 'retryable', isTrue)),
      );
      expect(
        () => retained.prepareJournal(
            opId: 'op-stale-tx', kind: 'rename_group', input: {}),
        throwsA(isA<LocalFavoriteGroupUnavailableException>()
            .having((e) => e.code, 'code', 'group_unavailable')
            .having((e) => e.retryable, 'retryable', isTrue)),
      );
      expect(store.findGroup('grp_stale_tx'), isNull);
      expect(await store.findJournal('op-stale-tx'), isNull);
      expect(store.committedSnapshot.groups, before.groups);
      expect(store.committedSnapshot.revision, before.revision);

      await store.close();
      store = await reopen();
      expect(store.findGroup('grp_committed_tx')!.displayName, '正常提交');
      expect(store.findGroup('grp_stale_tx'), isNull);
      expect(await store.findJournal('op-stale-tx'), isNull);
    });

    test('同一轮并发两次 close 均完成，已提交数据重开可见', () async {
      final group = await store.createGroup('关闭前已提交');
      final first = store.close();
      final second = store.close();
      await Future.wait([first, second]).timeout(const Duration(seconds: 2));
      expect(store.isClosed, isTrue);

      store = await reopen();
      expect(store.findGroup(group.groupId)!.displayName, '关闭前已提交');
    });

    test('close 立即拒绝新写但排空关闭前已入队写入', () async {
      final queued = store.createGroup('关闭前入队', groupId: 'grp_before_close');
      final closing = store.close();
      final rejected = expectLater(
        store.createGroup('关闭后新写', groupId: 'grp_after_close'),
        throwsA(isA<LocalFavoriteGroupUnavailableException>()
            .having((e) => e.code, 'code', 'group_unavailable')
            .having((e) => e.retryable, 'retryable', isTrue)),
      );
      await Future.wait<void>([
        queued.then<void>((group) {
          expect(group.groupId, 'grp_before_close');
        }),
        closing,
        rejected,
      ]).timeout(const Duration(seconds: 2));
      expect(store.isClosed, isTrue);

      store = await reopen();
      expect(store.findGroup('grp_before_close')!.displayName, '关闭前入队');
      expect(store.findGroup('grp_after_close'), isNull);
    });
  });

  group('批量导入应用', () {
    test('批量跨组移动后源组与目标组夹序均连续，重开不变', () async {
      final source = await store.createGroup('批量源组');
      final target = await store.createGroup('批量目标组');
      const sourceNames = ['A', 'D', 'E'];
      const targetNames = ['B', 'C'];
      await store.bindFolders([
        for (var index = 0; index < sourceNames.length; index++)
          LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: sourceNames[index],
            groupId: source.groupId,
            folderOrder: index,
          ),
        for (var index = 0; index < targetNames.length; index++)
          LocalFavoriteGroupBindingSpec(
            storageRootKey: rootKeyA(),
            folderName: targetNames[index],
            groupId: target.groupId,
            folderOrder: index,
          ),
      ]);

      await store.applyBatch(bindings: [
        LocalFavoriteGroupBindingSpec(
          storageRootKey: rootKeyA(),
          folderName: 'D',
          groupId: target.groupId,
          folderOrder: 2,
        ),
      ]);
      const expectedSource = [('A', 0), ('E', 1)];
      const expectedTarget = [('B', 0), ('C', 1), ('D', 2)];
      expect(
        store
            .listBindingsForGroup(source.groupId)
            .map((b) => (b.folderName, b.folderOrder))
            .toList(),
        expectedSource,
      );
      expect(
        store
            .listBindingsForGroup(target.groupId)
            .map((b) => (b.folderName, b.folderOrder))
            .toList(),
        expectedTarget,
      );

      await store.close();
      store = await reopen();
      expect(store.resolveGroupIdForFolder(rootKeyA(), 'D'), target.groupId);
      expect(
        store
            .listBindingsForGroup(source.groupId)
            .map((b) => (b.folderName, b.folderOrder))
            .toList(),
        expectedSource,
      );
      expect(
        store
            .listBindingsForGroup(target.groupId)
            .map((b) => (b.folderName, b.folderOrder))
            .toList(),
        expectedTarget,
      );
    });

    test('applyBatch 幂等 upsert 且不隐式删除既有组与 binding', () async {
      final existing = await store.createGroup('已有组');
      await store.bindFolder(
          storageRootKey: rootKeyA(),
          folderName: '已有夹',
          groupId: existing.groupId);

      final outcome = await store.applyBatch(
        groups: [
          const LocalFavoriteGroupSpec(
              groupId: 'grp_imported', displayName: '导入组', groupOrder: 5),
        ],
        bindings: [
          LocalFavoriteGroupBindingSpec(
              storageRootKey: rootKeyB(),
              folderName: '导入夹',
              groupId: 'grp_imported',
              folderOrder: 0,
              evidence: 'imported'),
        ],
        mappings: [
          const LocalFavoriteImportMappingSpec(
              originId: 'pkg',
              sourceGroupId: 'g1',
              targetGroupId: 'grp_imported'),
        ],
      );

      expect(outcome.groups.map((g) => g.groupId), contains(existing.groupId));
      expect(outcome.groups.map((g) => g.groupId), contains('grp_imported'));
      expect(
          store.resolveGroupIdForFolder(rootKeyA(), '已有夹'), existing.groupId);
      expect(store.resolveGroupIdForFolder(rootKeyB(), '导入夹'), 'grp_imported');
      expect(store.listImportMappings().single.targetGroupId, 'grp_imported');

      await store.applyBatch(groups: [
        const LocalFavoriteGroupSpec(
            groupId: 'grp_imported', displayName: '导入组改名', groupOrder: 1),
      ]);
      expect(store.findGroup('grp_imported')!.displayName, '导入组改名');
      expect(store.listImportMappings(), hasLength(1));
    });

    test('applyBatch 拒绝把非默认 ID 标成默认组', () async {
      await expectLater(
        store.applyBatch(groups: const [
          LocalFavoriteGroupSpec(
              groupId: 'grp_x',
              displayName: '伪默认',
              groupOrder: 1,
              isDefault: true),
        ]),
        throwsA(isA<LocalFavoriteGroupProtectedException>()),
      );
    });

    test('全新导入可用包内默认名覆盖本机默认组，但不改固定 ID', () async {
      await store.applyBatch(groups: const [
        LocalFavoriteGroupSpec(
            groupId: localFavoriteDefaultGroupId,
            displayName: '收藏',
            groupOrder: 0,
            isDefault: true),
      ]);
      final defaultGroup = store.findGroup(localFavoriteDefaultGroupId)!;
      expect(defaultGroup.displayName, '收藏');
      expect(defaultGroup.isDefault, isTrue);
    });
  });

  group('schema 与真实库', () {
    test('user_version 落盘为 1，表结构包含 groups/bindings/import_mappings/group_ops',
        () async {
      await store.createGroup('x');
      await store.close();
      final db = sqlite3.open(sidecar());
      try {
        expect(db.userVersion, localFavoriteGroupsSchemaVersion);
        final tables = db
            .select("SELECT name FROM sqlite_master WHERE type = 'table'")
            .map((row) => row['name'] as String)
            .toSet();
        expect(
            tables,
            containsAll(
                ['groups', 'bindings', 'import_mappings', 'group_ops']));
        final origin =
            db.select("SELECT value FROM meta WHERE key = 'origin_id'");
        expect(origin.single['value'], store.originId);
      } finally {
        db.dispose();
      }
      store = await reopen();
    });

    test('高版本库拒绝打开后保持原 DELETE journal_mode 与原数据', () async {
      final path = sidecar(otherRoot);
      final db = sqlite3.open(path);
      try {
        db.execute('PRAGMA journal_mode = DELETE');
        db.execute('CREATE TABLE sentinel (value TEXT NOT NULL)');
        db.execute("INSERT INTO sentinel VALUES ('preserved')");
        db.userVersion = localFavoriteGroupsSchemaVersion + 1;
        expect(db.select('PRAGMA journal_mode').single['journal_mode'],
            'delete');
      } finally {
        db.dispose();
      }

      await expectLater(
        LocalFavoriteGroupsStore.open(databasePath: path).then((opened) async {
          await opened.close();
          return opened;
        }),
        throwsA(isA<LocalFavoriteGroupStorageException>()
            .having((e) => e.code, 'code', 'store_schema_unsupported')
            .having((e) => e.retryable, 'retryable', isFalse)),
      );
      final after = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(after.select('PRAGMA journal_mode').single['journal_mode'],
            'delete');
        expect(after.userVersion, localFavoriteGroupsSchemaVersion + 1);
        expect(after.select('SELECT value FROM sentinel').single['value'],
            'preserved');
      } finally {
        after.dispose();
      }
    });

    test('高版本库拒绝打开，不静默降级', () async {
      await store.close();
      final db = sqlite3.open(sidecar());
      db.userVersion = localFavoriteGroupsSchemaVersion + 1;
      db.dispose();

      await expectLater(
        LocalFavoriteGroupsStore.open(databasePath: sidecar()),
        throwsA(isA<LocalFavoriteGroupStorageException>()
            .having((e) => e.code, 'code', 'store_schema_unsupported')
            .having((e) => e.retryable, 'retryable', isFalse)),
      );
      store =
          await LocalFavoriteGroupsStore.open(databasePath: sidecar(otherRoot));
    });
  });

  group('错误契约', () {
    test('journal 冲突携带 opId，且默认不可重试', () async {
      await store.prepareJournal(opId: 'op-err', kind: 'rename_group', input: {
        'old': 'A',
        'new': 'B',
      });
      // 先前进一个阶段，再回退才构成真实的协议冲突。
      await store.advanceJournal(
          'op-err', LocalFavoriteGroupJournalPhase.legacyApplied);
      try {
        await store.advanceJournal(
            'op-err', LocalFavoriteGroupJournalPhase.prepared);
        fail('应当抛出 journal 冲突');
      } on LocalFavoriteGroupException catch (error) {
        expect(error.code, 'group_journal_conflict');
        expect(error.retryable, isFalse);
        expect(error.opId, 'op-err');
        expect(error.message, isNotEmpty);
      }

      try {
        await store.advanceJournal(
            'op-err', LocalFavoriteGroupJournalPhase.metadataCommitted);
      } on LocalFavoriteGroupException catch (error) {
        fail('阶段前进不应失败：${error.code}');
      }
    });

    test('业务类失败默认不可重试；busy/unavailable/cancelled 才可重试', () {
      expect(const LocalFavoriteGroupNameConflictException('重名').retryable,
          isFalse);
      expect(
          const LocalFavoriteGroupProtectedException('默认组').retryable, isFalse);
      expect(
          const LocalFavoriteGroupNotFoundException('不存在').retryable, isFalse);
      expect(const LocalFavoriteGroupBusyException('忙').retryable, isTrue);
      expect(const LocalFavoriteGroupUnavailableException('不可用').retryable,
          isTrue);
      expect(
          const LocalFavoriteGroupCancelledException('已取消').retryable, isTrue);
      expect(const LocalFavoriteGroupBusyException('忙').code, 'group_busy');
      expect(const LocalFavoriteGroupUnavailableException('不可用').code,
          'group_unavailable');
      expect(const LocalFavoriteGroupCancelledException('已取消').code,
          'group_cancelled');
    });

    test('open 遇真实 SQLite 排他锁返回可重试 group_busy，释放后可重开', () async {
      final origin = store.originId;
      await store.close();
      final blocker = sqlite3.open(sidecar());
      var locked = false;
      try {
        // DELETE 模式的 EXCLUSIVE 锁同时阻止新连接读 schema，覆盖 open 路径。
        blocker.execute('PRAGMA journal_mode = DELETE');
        blocker.execute('BEGIN EXCLUSIVE');
        locked = true;
        await expectLater(
          LocalFavoriteGroupsStore.open(databasePath: sidecar())
              .then((opened) async {
            await opened.close();
            return opened;
          }),
          throwsA(isA<LocalFavoriteGroupBusyException>()
              .having((e) => e.code, 'code', 'group_busy')
              .having((e) => e.retryable, 'retryable', isTrue)),
        );
      } finally {
        if (locked) blocker.execute('ROLLBACK');
        blocker.dispose();
      }

      store = await reopen();
      expect(store.originId, origin);
      final created = await store.createGroup('释放开库锁后');
      expect(created.displayName, '释放开库锁后');
    });

    test('真实写锁占用时返回 group_busy 而不是裸 SQLite 异常', () async {
      // 第二个连接持有写事务；store 的 BEGIN IMMEDIATE 会在 busy_timeout 后失败。
      // 本用例刻意承担约 5 秒等待，用于证明“忙”被翻译成可重试领域错误。
      final blocker = sqlite3.open(sidecar());
      blocker.execute('BEGIN EXCLUSIVE');
      try {
        await expectLater(
          store.createGroup('锁内创建'),
          throwsA(isA<LocalFavoriteGroupBusyException>()
              .having((e) => e.code, 'code', 'group_busy')
              .having((e) => e.retryable, 'retryable', isTrue)),
        );
      } finally {
        blocker.execute('ROLLBACK');
        blocker.dispose();
      }
      // 释放锁后同一 store 仍可正常写入（队列未被污染）。
      final created = await store.createGroup('锁后创建');
      expect(created.displayName, '锁后创建');
    });
  });
}
