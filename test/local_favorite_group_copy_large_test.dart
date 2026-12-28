// 大夹复制专项测试：真实两库、真实 worker isolate、真实临时根。
//
// 本文件只覆盖 F2 `copyFolder` 的六个面（不重复 CRUD 主路径与逐阶段崩溃恢复）：
//
// 1. **两库同名合并**：主库优先、按 `(target, 规范化 type)` 去重、副本与
//    `getAllComics` 合并快照逐字段/逐序一致，副本只落主库、不复制 `folder_sync`；
// 2. **副本 display_order**：合并快照带空洞/重号时，副本必须重编号成 0..n-1 且保序；
// 3. **数千行大夹**：真实 worker 扫描 + 单事务写入 + 进度，主 isolate 的事件循环
//    在扫描/复制期间必须真正推进（有界断言，不设毫秒门槛）；无实体文件、无新历史；
// 4. **副本命名**：`（副本）`/`（副本2）`… 递增、追加目标组末尾、跨全部可见物理库
//    按 SQLite 标识符等价唯一；
// 5. **取消语义**：prepare 之前可取消且零 legacy 修改（入口已取消 / 排队期间 /
//    整夹扫描进行中）；prepare 之后取消无效，持久操作继续完成；
// 6. **提交窗口**：六个窗口必须逐个真的命中；prepared / legacyApplied 注入失败后
//    新夹对 manager 查询与选择器来源不可见，重 init 按 journal 恢复，同 `opId` 复用
//    不产生第二副本，完成后大快照收缩成收据。
//
// 组/夹 CRUD 见 `local_favorite_group_service_test.dart`；每个物理/metadata 提交
// 窗口的崩溃恢复见 `local_favorite_group_recovery_test.dart`。
//
// 隔离方式与既有分组测试一致：每个用例一个 workspace 子目录，`init(dataRoots:,
// groupRootPath:, contextIndexDirectory:)` 显式固定；`App.dataPath` 是 `late final`，
// 只在 `setUpAll` 绑定一次临时根。
//
// ## 已知红（生产缺口，不是测试写错；修好前不得改断言）
//
// 1. **主缺陷，会让本文件绝大多数复制用例以同一原因红**（已上报 F2 core owner）：
//    `copyFolder` 把 `LocalFavoriteLegacyRoot.path`（**根目录**，来自
//    `getManagedDataRoots()`）当成 SQLite **文件**路径传给
//    `spillLocalFavoriteFolderRows` / `applyLocalFavoriteRows`（service 内 L993、
//    L1034；恢复路径 L2174 同病），而 manager 自己是用
//    `managedDataFilePath(root, 'local_favorite.db')` 打开的。`_spillRows` 对打开失败
//    是 `catch (_) { continue; }`，于是 spill 静默为空 → 抛
//    `LocalFavoriteGroupBindingException('源收藏夹没有可复制的内容')`。
//    修法：三处（含恢复路径）改成 `managedDataFilePath(root.path, 'local_favorite.db')`。
// 2. 副本命名用大小写敏感的 Dart `Set.contains` 判重（`_uniqueCopyName`），与 SQLite
//    标识符等价唯一不符 → 「仅大小写不同」用例红。
// 3. 复制路径未重编号 `display_order`（worker `_applyRows` 原样写 spill 里的序号）
//    → 「空洞与重号」用例红。
// 4. `_hitCommitWindow` 只有 `preparePersisted` 一个调用点，其余五个窗口未接线
//    → 「提交窗口逐个命中」用例红。
// 5. spill 之后、`_prepare` 之前缺 cancel 复查（`_markPrepared` 之前只有入口那次
//    `isCancelled`）→ 「整夹扫描期间取消」用例红。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorite_group_worker.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

/// 与 `LocalFavoritesManager._createFolderTable` **完全一致**的夹表 schema。
///
/// 列名、列序与 `primary key (target, type)` 必须逐字对齐：否则 `_checkAndCreate`
/// 会把 fixture 表当成旧 schema 重建，测的就不再是“已存在的大夹”。
void _createFolderTable(Database db, String name) {
  db.execute('''
    CREATE TABLE "$name"(
      target text,
      name TEXT,
      author TEXT,
      type int,
      tags TEXT,
      cover_path TEXT,
      time TEXT,
      display_order int,
      primary key (target, type)
    );
  ''');
}

/// 单个事务批量灌行（fixture 构造，不是被测路径）。
void _insertRows(Database db, String table, List<List<Object?>> rows) {
  final statement = db.prepare(
    'INSERT OR REPLACE INTO "$table" '
    '(target, name, author, type, tags, cover_path, time, display_order) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
  );
  try {
    db.execute('BEGIN');
    for (final row in rows) {
      statement.execute(row);
    }
    db.execute('COMMIT');
  } catch (_) {
    try {
      db.execute('ROLLBACK');
    } catch (_) {
      // 回滚失败不覆盖原始错误。
    }
    rethrow;
  } finally {
    statement.dispose();
  }
}

/// 三千行级别的“真实大夹”行集：字段全部有值，`display_order` 连续且唯一。
///
/// [payload] 给每行 `name` 追加同长度填充，用来把 spill 的真实写盘量放大（大夹
/// 快照不是几十 KB 的小文件）；填充只影响体积，不改变任何断言口径。
List<List<Object?>> _bulkRows(int count, {int payload = 0}) => <List<Object?>>[
      for (var index = 0; index < count; index++)
        <Object?>[
          'bulk$index',
          payload > 0 ? '作品$index·${'x' * payload}' : '作品$index',
          '作者${index % 37}',
          2,
          '标签${index % 5},通用',
          '/covers/$index.jpg',
          '2024-03-04 05:'
              '${(index ~/ 60 % 60).toString().padLeft(2, '0')}:'
              '${(index % 60).toString().padLeft(2, '0')}',
          index,
        ],
    ];

List<String> _tableNames(Database db) => db
    .select("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
    .map((row) => row['name'] as String)
    .toList();

/// 整表八列摘要（按 `display_order, rowid` 取序）。
///
/// 用来一次比对“副本 == 源”的全部字段与顺序，避免逐行 expect 把失败信息淹没。
String _tableDigest(Database db, String table) {
  final rows = db.select(
    'SELECT target, name, author, type, tags, cover_path, time, display_order '
    'FROM "$table" ORDER BY display_order, rowid',
  );
  final buffer = StringBuffer();
  for (final row in rows) {
    buffer.writeln(<Object?>[
      row['target'],
      row['name'],
      row['author'],
      row['type'],
      row['tags'],
      row['cover_path'],
      row['time'],
      row['display_order'],
    ].map((value) => '${value ?? ''}').join('\u0001'));
  }
  return sha256.convert(utf8.encode(buffer.toString())).toString();
}

/// 整个 legacy 库的内容指纹：表名集合 + 每张表的行内容摘要（行序无关）。
///
/// 用于断言“prepare 之前 / prepare 阶段没有任何 legacy 修改”，比逐表 expect 更
/// 不容易漏掉某张表，也比比对文件字节更不依赖 SQLite 的页布局细节。
Map<String, Object?> _legacyFingerprint(String databasePath) {
  final db = sqlite3.open(databasePath, mode: OpenMode.readOnly);
  try {
    final tables = _tableNames(db);
    final result = <String, Object?>{'tables': tables};
    for (final table in tables) {
      final columns = db
          .select('PRAGMA table_info("$table")')
          .map((row) => row['name'] as String)
          .toList();
      final lines = <String>[
        for (final row in db.select('SELECT * FROM "$table"'))
          columns.map((column) => '${row[column] ?? ''}').join('\u0001'),
      ]..sort();
      result[table] = sha256.convert(utf8.encode(lines.join('\n'))).toString();
    }
    return result;
  } finally {
    db.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  configureCoverLifecycleSqlite();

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
    workspace = await Directory.systemTemp.createTemp('pk06_copy_large_');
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
    setManagedDataRootOverride(primary.path);
    LocalFavoriteGroupService.debugSetOperationGate(null);
    LocalFavoriteGroupService.debugSetCommitWindowHook(null);
    await service.debugReset();
  });

  tearDown(() async {
    LocalFavoriteGroupService.debugSetOperationGate(null);
    LocalFavoriteGroupService.debugSetCommitWindowHook(null);
    await manager.dispose();
    await service.debugReset();
    await coverOwnerBindingsSettledForTesting();
    try {
      await (await CoverLifecycleStore.forCurrentRoot()).close();
    } catch (_) {
      // 账本句柄可能从未打开；关闭失败不覆盖用例结论。
    }
  });

  tearDownAll(() async {
    await closeCoverLifecycleFixture();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(savedMode);
    PathProviderPlatform.instance = savedPaths;
    await workspace.delete(recursive: true);
  });

  String primaryDbPath() => p.join(primary.path, 'local_favorite.db');

  String secondaryDbPath() => p.join(secondary.path, 'local_favorite.db');

  String sidecarPath() => p.join(groups.path, 'local_favorite_groups.db');

  File pendingIndexFile() =>
      File(p.join(contexts.path, 'favorite_group_pending_context.json'));

  /// 上下文目录下的 spill 文件（大行快照临时输入）。
  List<String> spillFiles() {
    final directory = Directory(p.join(contexts.path, 'favorite_group_spill'));
    if (!directory.existsSync()) return const <String>[];
    return <String>[
      for (final entity in directory.listSync())
        if (entity is File) entity.path,
    ];
  }

  /// 物理根下的文件清单（相对路径 → 字节数）。
  ///
  /// 排除 SQLite 自身的 `-journal/-wal/-shm` 边车文件：它们是数据库提交机制的一
  /// 部分，不是“复制出来的实体文件”，留着只会让断言随提交时机抖动。
  Map<String, int> fileInventory(String root) {
    final directory = Directory(root);
    if (!directory.existsSync()) return const <String, int>{};
    final result = <String, int>{};
    for (final entity
        in directory.listSync(recursive: true, followLinks: false)) {
      if (entity is! File) continue;
      final relative = p.relative(entity.path, from: root);
      if (relative.endsWith('-journal') ||
          relative.endsWith('-wal') ||
          relative.endsWith('-shm')) {
        continue;
      }
      result[relative] = entity.lengthSync();
    }
    return result;
  }

  /// 直接读组库 journal（真实盘上证据，不是内存状态）。
  Map<String, Object?> journalRow(String opId) {
    final db = sqlite3.open(sidecarPath());
    try {
      final rows = db.select('SELECT * FROM group_ops WHERE op_id = ?', [opId]);
      if (rows.isEmpty) return const <String, Object?>{};
      final row = rows.first;
      return <String, Object?>{
        'phase': row['phase'],
        'input_json': row['input_json'],
        'input_digest': row['input_digest'],
        'legacy_snapshot_json': row['legacy_snapshot_json'],
        'receipt_json': row['receipt_json'],
      };
    } finally {
      db.dispose();
    }
  }

  /// 与生产接线同序：先固定 sidecar 上下文，再让 manager 打开 legacy 两库。
  Future<void> openFresh({List<String>? roots}) async {
    final dataRoots = roots ?? <String>[primary.path];
    await service.init(
      dataRoots: dataRoots,
      groupRootPath: groups.path,
      contextIndexDirectory: contexts.path,
    );
    await manager.init(dataRoots: dataRoots);
  }

  group('两库同名合并复制', () {
    test('主库优先、去重、全字段与顺序一致；副本只落主库且不复制 folder_sync', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Merge');
      _insertRows(legacy, 'Merge', <List<Object?>>[
        <Object?>[
          'm1',
          'PrimaryOne',
          'PA1',
          2,
          'red,blue',
          '/c/1.jpg',
          '2020-01-01 00:00:00',
          0,
        ],
        <Object?>[
          'm2',
          'PrimaryTwo',
          'PA2',
          2,
          'green',
          '/c/2.jpg',
          '2020-01-02 00:00:00',
          1,
        ],
        <Object?>[
          'm5',
          'PixivPrimary',
          'PA5',
          9,
          '',
          '',
          '2020-01-03 00:00:00',
          2,
        ],
      ]);
      legacy.execute('CREATE TABLE folder_sync ('
          'folder_name text primary key, time TEXT, key TEXT, sync_data TEXT)');
      legacy.execute(
        "INSERT INTO folder_sync(folder_name, time, key, sync_data) "
        "VALUES('Merge', '2024-01-01 00:00:00', 'sync-key', 'sync-payload')",
      );
      legacy.dispose();

      final second = sqlite3.open(secondaryDbPath());
      _createFolderTable(second, 'Merge');
      _insertRows(second, 'Merge', <List<Object?>>[
        // 与主库同 (target, type)：字段必须整行输给主库。
        <Object?>[
          'm1',
          'SecondaryOne',
          'SA1',
          2,
          'yellow',
          '/c/s1.jpg',
          '2019-01-01 00:00:00',
          0,
        ],
        // 次库独有行：必须被并入副本。
        <Object?>[
          'm4',
          'SecondaryOnly',
          'SA4',
          2,
          'black',
          '/c/s4.jpg',
          '2019-01-02 00:00:00',
          3,
        ],
        // 同一作品用 pixiv 的历史 hash 型 key 存：规范化后与主库的 type 9 同身份。
        <Object?>[
          'm5',
          'PixivAlias',
          'SA5',
          'pixiv'.hashCode,
          'alias',
          '/c/s5.jpg',
          '2019-01-03 00:00:00',
          4,
        ],
      ]);
      second.dispose();

      await openFresh(roots: <String>[primary.path, secondary.path]);
      final alpha = await service.createGroup('Alpha');

      final source = manager.getAllComics('Merge');
      expect(
          source.map((item) => item.target), <String>['m1', 'm2', 'm5', 'm4'],
          reason: '合并快照：主库优先 + 按 (target, 规范化 type) 去重');

      final result = await service.copyFolder('Merge', targetGroupId: alpha);
      expect(result.folderName, 'Merge（副本）');
      expect(result.insertedRows, 4);
      expect(result.reusedExisting, isFalse);
      expect(service.groupIdOfFolder('Merge（副本）'), alpha);
      expect(service.foldersOf(alpha).single.folderOrder, 0);
      expect(service.snapshot.countOf('Merge（副本）'), 4);

      // 副本 == 源逻辑夹合并快照：目标、顺序、全部字段逐一相等。
      final copy = manager.getAllComics('Merge（副本）');
      expect(
          copy.map((item) => item.target), source.map((item) => item.target));
      expect(copy, hasLength(source.length));
      for (var index = 0; index < source.length; index++) {
        expect(copy[index].name, source[index].name, reason: '第 $index 行 name');
        expect(copy[index].author, source[index].author,
            reason: '第 $index 行 author');
        expect(copy[index].type.key, source[index].type.key,
            reason: '第 $index 行 type');
        expect(copy[index].tags, source[index].tags, reason: '第 $index 行 tags');
        expect(copy[index].coverPath, source[index].coverPath,
            reason: '第 $index 行 cover_path');
        expect(copy[index].time, source[index].time, reason: '第 $index 行 time');
      }
      // 主库优先的直接证据：重复作品的字段与类型都取自主库行。
      expect(copy.first.name, 'PrimaryOne');
      expect(copy.first.author, 'PA1');
      expect(copy.first.tags, <String>['red', 'blue']);
      expect(copy[2].name, 'PixivPrimary');
      expect(copy[2].type.key, 9);

      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(
        verify
            .select('SELECT display_order FROM "Merge（副本）" '
                'ORDER BY display_order, rowid')
            .map((row) => row['display_order']),
        <int>[0, 1, 2, 3],
        reason: '副本 display_order 必须与源合并顺序一致',
      );
      expect(_tableNames(verify), contains('Merge（副本）'));
      expect(
        verify.select('SELECT COUNT(*) AS c FROM "Merge"').first['c'],
        3,
        reason: '源物理夹不得被改动',
      );
      expect(
        verify
            .select('SELECT folder_name FROM folder_sync ORDER BY folder_name')
            .map((row) => row['folder_name'] as String),
        <String>['Merge'],
        reason: '副本不得复制 folder_sync，源的同步绑定必须保留',
      );
      verify.dispose();

      final secondaryVerify =
          sqlite3.open(secondaryDbPath(), mode: OpenMode.readOnly);
      expect(_tableNames(secondaryVerify), isNot(contains('Merge（副本）')),
          reason: '目标物理写入沿 current 语义，只落主库');
      expect(
          secondaryVerify
              .select('SELECT COUNT(*) AS c FROM "Merge"')
              .first['c'],
          3);
      secondaryVerify.dispose();
    });

    // 契约（06 §5.4.2）：副本保源**逻辑顺序**并“生成连续独立 display_order”。
    // 合并快照里的序号来自两个物理库，既可能有空洞（主库 0/4/9），也可能撞车
    // （次库独有行同为 4）。副本必须重新编号成 0..n-1，且与源逻辑顺序一一对应。
    //
    // 本条曾是已知红（worker 的 `_applyRows` 原样写 spill 里的 display_order，副本
    // 继承空洞与重号 0/4/4/9）。生产侧现在在复制路径按源逻辑顺序重编号——worker
    // 全局排序后把 `values[7]` 从 0 连续重编——所以本用例是**绿**的：它守的是
    // "重编号"这件事本身，不是当前实现的镜像。任何把副本 display_order 写回源
    // 空洞/重号的改动都会让它变红。强断言一条未动。
    test('合并快照的源顺序带空洞与重号时，副本 display_order 必须连续且保序', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Gap');
      _insertRows(legacy, 'Gap', <List<Object?>>[
        <Object?>['m1', 'First', 'A', 2, 't', '', '2020-01-01 00:00:00', 0],
        <Object?>['m2', 'Third', 'A', 2, 't', '', '2020-01-02 00:00:00', 4],
        <Object?>['m3', 'Fourth', 'A', 2, 't', '', '2020-01-03 00:00:00', 9],
      ]);
      legacy.dispose();

      final second = sqlite3.open(secondaryDbPath());
      _createFolderTable(second, 'Gap');
      _insertRows(second, 'Gap', <List<Object?>>[
        // 序号与主库 m2 撞车；时间更早，因此逻辑顺序在 m2 之前。
        <Object?>['m4', 'Second', 'B', 2, 't', '', '2019-01-02 00:00:00', 4],
      ]);
      second.dispose();

      await openFresh(roots: <String>[primary.path, secondary.path]);
      final alpha = await service.createGroup('Alpha');

      final source = manager.getAllComics('Gap');
      expect(
          source.map((item) => item.target), <String>['m1', 'm4', 'm2', 'm3'],
          reason: '源逻辑顺序：display_order 升序，同序按 time');

      await service.copyFolder('Gap', targetGroupId: alpha);

      expect(manager.getAllComics('Gap（副本）').map((item) => item.target),
          source.map((item) => item.target),
          reason: '副本必须保源逻辑顺序，而不是按物理行序');

      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(
        verify
            .select('SELECT target, display_order FROM "Gap（副本）" '
                'ORDER BY display_order, rowid')
            .map((row) => '${row['target']}:${row['display_order']}'),
        <String>['m1:0', 'm4:1', 'm2:2', 'm3:3'],
        reason: '副本 display_order 必须连续、唯一并与源逻辑顺序一致',
      );
      verify.dispose();
    });
  });

  group('跨页与 Unicode 排序', () {
    test('pageSize=1 翻页 + 空串/非 ASCII time 仍与 getAllComics 同序，纯摘要不落盘', () async {
      // pageSize 压到 1：每一步都必须翻页完成，证明分页不改变顺序。
      // time 一列刻意混入空串与非 ASCII（emoji 走代理对、BMP 全角），直接按
      // SQLite TEXT BINARY（UTF-8 字节）排会与 Dart `compareTo`（UTF-16 code
      // unit）不同，此处按 UI 口径断言。
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Tie');
      _insertRows(legacy, 'Tie', <List<Object?>>[
        // display_order 全部相同 → 只能靠 time 决定次序。
        <Object?>['a', 'Emoji', 'A', 2, 't', '', '😀', 0],
        <Object?>['b', 'Full', 'A', 2, 't', '', 'Ａ', 0],
        <Object?>['c', 'Empty', 'A', 2, 't', '', '', 0],
        <Object?>['d', 'Iso', 'A', 2, 't', '', '2020-01-01 00:00:00', 0],
      ]);
      legacy.dispose();

      await openFresh();
      final expected =
          manager.getAllComics('Tie').map((item) => item.target).toList();
      // UTF-16 code unit 序：''(空) < '2'(0x32) < 0xD83D(emoji 高代理 55357)
      // < 0xFF21(Ａ 65313)。emoji 走代理对，高位 0xD83D **小于** BMP 全角，
      // 所以它在 Ａ 之前——这也正是 UTF-8 字节序会排错的地方。
      expect(expected, <String>['c', 'd', 'a', 'b'],
          reason: 'String.compareTo 口径：空串最先，代理对高位小于 BMP 全角');

      LocalFavoriteRowSource tieSource() => LocalFavoriteRowSource(
            databasePath: primaryDbPath(),
            tableName: 'Tie',
            storageRootKey: 'k',
            isPrimaryRoot: true,
          );

      final digestOnly = await spillLocalFavoriteFolderRows(
        sources: <LocalFavoriteRowSource>[tieSource()],
        outputPath: null, // 纯摘要：不落任何文件
        pageSize: 1,
      );
      expect(digestOnly.rowCount, 4);
      expect(digestOnly.uniqueRowCount, 4);
      expect(digestOnly.outputPath, isNull);
      expect(digestOnly.digest, hasLength(64));

      final withOutput = await spillLocalFavoriteFolderRows(
        sources: <LocalFavoriteRowSource>[tieSource()],
        outputPath: p.join(primary.path, 'tie_spill.jsonl'),
        pageSize: 1,
      );
      expect(withOutput.digest, digestOnly.digest,
          reason: 'pageSize 与是否落盘都不得改变摘要（分页/纯摘要等价）');

      final lines = File(withOutput.outputPath!)
          .readAsLinesSync()
          .where((line) => line.trim().isNotEmpty)
          .toList();
      final decoded = <List<dynamic>>[
        for (final line in lines) jsonDecode(line) as List<dynamic>,
      ];
      expect(decoded.map((values) => values[0]), <String>['c', 'd', 'a', 'b'],
          reason: 'spill 行序必须与 getAllComics 完全一致');
      expect(decoded.map((values) => values[7]), <int>[0, 1, 2, 3],
          reason: 'display_order 必须连续重编号');
      expect(decoded.map((values) => values[6]),
          <String>['', '2020-01-01 00:00:00', '😀', 'Ａ'],
          reason: '原始 time 列必须原样保留：不 parse、不改写');
    });
  });

  group('数千行大夹复制', () {
    test('真实 worker 扫描/单事务写入、进度单调、事件循环可推进，且无实体文件/无历史', () async {
      const count = 3000;
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, '大夹');
      _insertRows(legacy, '大夹', _bulkRows(count));
      legacy.dispose();

      final history = sqlite3.open(p.join(primary.path, 'history.db'));
      history
          .execute('CREATE TABLE history(target text primary key, title text)');
      history.execute("INSERT INTO history(target, title) VALUES('h1', '已读一')");
      history.execute("INSERT INTO history(target, title) VALUES('h2', '已读二')");
      history.dispose();

      final sentinelCover =
          File(p.join(primary.path, 'covers', 'sentinel.jpg'));
      await sentinelCover.parent.create(recursive: true);
      await sentinelCover.writeAsBytes(<int>[0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
      final sentinelPage =
          File(p.join(primary.path, 'downloads', 'Comic', 'page1.bin'));
      await sentinelPage.parent.create(recursive: true);
      await sentinelPage.writeAsBytes(List<int>.generate(64, (index) => index));

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      // 生产 worker 分支的**前置条件**：有 IOOverrides 时 worker 会退化为同步执行。
      // 本断言与“两条进度之间事件循环推进”共同证明走的不是同步旁路；而复制能成功
      // 本身证明子 isolate 里真的加载到了 sqlite3（否则 worker 会回传 RemoteError）。
      expect(IOOverrides.current, isNull,
          reason: 'IOOverrides 生效时 worker 会同步执行，本用例必须走生产 isolate 分支');

      final inventoryBefore = fileInventory(primary.path);
      final coverBytesBefore = await sentinelCover.readAsBytes();

      final progress = <int>[];
      final totals = <int>{};
      var sourceCountDuringCopy = -1;
      var pendingNameVisibleDuringCopy = true;
      var probeArmed = false;
      var probeDrained = false;
      var eventLoopTurnedBetweenMessages = false;
      var ticks = 0;
      final ticker =
          Timer.periodic(const Duration(milliseconds: 1), (_) => ticks++);

      // 计时器必须在复制结束（成功或失败）后立刻取消，用内联 async 闭包保证类型
      // 收敛，避免“赋值是否必然发生”的分析歧义。
      final result = await () async {
        try {
          return await service.copyFolder(
            '大夹',
            targetGroupId: alpha,
            onProgress: (completed, total) {
              progress.add(completed);
              totals.add(total);
              if (progress.length == 1) {
                // 只读**内存快照**：复制期间 UI 走的就是这条路径，它不能被 worker
                // 的写事务挡住（也避免在主 isolate 上再开一次读连接去抢锁）。
                sourceCountDuringCopy = service.snapshot.countOf('大夹');
                pendingNameVisibleDuringCopy = service.snapshot.folders
                    .any((folder) => folder.folderName == '大夹（副本）');
                probeArmed = true;
                // 微任务在“同一事件循环轮次内”不会被排空；若 worker 被同步执行，
                // 后续回调仍会在同一个同步栈里发生，probe 永远排不空。
                Future<void>.value().then((_) => probeDrained = true);
              } else if (probeArmed && probeDrained) {
                eventLoopTurnedBetweenMessages = true;
              }
            },
          );
        } finally {
          ticker.cancel();
        }
      }();

      expect(result.folderName, '大夹（副本）');
      expect(result.insertedRows, count);
      expect(result.reusedExisting, isFalse);
      expect(progress,
          <int>[for (var index = 1; index <= 15; index++) index * 200],
          reason: '每 200 行一次进度，3000 行共 15 次且单调递增');
      expect(totals, <int>{count});
      expect(eventLoopTurnedBetweenMessages, isTrue,
          reason: '两条进度之间主 isolate 必须真正推进过事件循环（同步执行时不会）');
      expect(ticks, greaterThan(0), reason: '扫描/复制期间事件循环可推进（有界断言，不设毫秒门槛）');
      expect(sourceCountDuringCopy, count, reason: '复制进行中源夹仍可读');
      expect(pendingNameVisibleDuringCopy, isFalse);

      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(_tableDigest(verify, '大夹（副本）'), _tableDigest(verify, '大夹'),
          reason: '副本八列内容与顺序必须与源完全一致');
      expect(verify.select('SELECT COUNT(*) AS c FROM "大夹（副本）"').first['c'],
          count);
      verify.dispose();

      expect(service.snapshot.countOf('大夹（副本）'), count);
      expect(service.hasFolder('大夹（副本）'), isTrue);
      expect(service.groupIdOfFolder('大夹（副本）'), alpha);
      expect(spillFiles(), isEmpty, reason: '提交后大行快照临时输入必须清理');

      // 无实体文件复制：primary 根下的文件集合必须一个不多。
      final inventoryAfter = fileInventory(primary.path);
      expect(inventoryAfter.keys.toSet(), inventoryBefore.keys.toSet(),
          reason: '复制不得新增/复制任何实体文件');
      expect(await sentinelCover.readAsBytes(), coverBytesBefore);
      expect(inventoryAfter[p.join('covers', 'sentinel.jpg')],
          coverBytesBefore.length);

      // 不新造阅读历史。
      final historyAfter = sqlite3.open(p.join(primary.path, 'history.db'),
          mode: OpenMode.readOnly);
      expect(
          historyAfter.select('SELECT COUNT(*) AS c FROM history').first['c'],
          2);
      expect(
        historyAfter
            .select(
                "SELECT COUNT(*) AS c FROM history WHERE target LIKE '%副本%'")
            .first['c'],
        0,
      );
      historyAfter.dispose();

      // 提交后只留小收据：大输入/大快照被清空，receipt 仍带固定目标。
      final journal = journalRow(result.opId);
      expect(journal['phase'], 'committed');
      expect(journal['input_json'], '{}');
      expect(journal['legacy_snapshot_json'], isNull);
      final receipt = journal['receipt_json'] as String;
      expect(receipt.length, lessThan(512), reason: '只保留 op_id/固定目标/结果摘要级收据');
      expect(receipt, contains('target_folder'));
      expect(receipt, contains('大夹（副本）'));
    });
  });

  group('副本命名', () {
    test('连续复制按（副本）/（副本2）/（副本3）递增，追加到目标组末尾', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', <List<Object?>>[
        <Object?>['s1', 'Only', 'A', 2, 't', '', '2021-01-01 00:00:00', 0],
      ]);
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');
      await service.createFolder('First', groupId: alpha);

      final names = <String>[];
      for (var round = 0; round < 3; round++) {
        final result = await service.copyFolder('Src', targetGroupId: alpha);
        expect(result.insertedRows, 1);
        expect(result.reusedExisting, isFalse);
        names.add(result.folderName);
      }
      expect(names, <String>['Src（副本）', 'Src（副本2）', 'Src（副本3）']);

      // 追加到目标组末尾：binding 的 folderOrder 必须是 1/2/3（First 占 0）。
      final orders = <String, int>{
        for (final folder in service.foldersOf(alpha))
          folder.folderName: folder.folderOrder,
      };
      expect(orders, <String, int>{
        'First': 0,
        'Src（副本）': 1,
        'Src（副本2）': 2,
        'Src（副本3）': 3,
      });

      expect(manager.getAllComics('Src'), hasLength(1), reason: '源不变');
      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(
        _tableNames(verify).where((name) => name.startsWith('Src（副本')),
        hasLength(3),
      );
      verify.dispose();
    });

    test('副本名在全部可见物理库内唯一：次库已有同名夹时跳过并保留它', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', <List<Object?>>[
        <Object?>['s1', 'Only', 'A', 2, 't', '', '2021-01-01 00:00:00', 0],
      ]);
      legacy.dispose();

      final second = sqlite3.open(secondaryDbPath());
      _createFolderTable(second, 'Src（副本）');
      _insertRows(second, 'Src（副本）', <List<Object?>>[
        <Object?>['x1', 'External', 'E', 2, 'x', '', '2018-01-01 00:00:00', 0],
        <Object?>[
          'x2',
          'ExternalTwo',
          'E',
          2,
          'x',
          '',
          '2018-01-02 00:00:00',
          1
        ],
      ]);
      second.dispose();

      await openFresh(roots: <String>[primary.path, secondary.path]);
      final alpha = await service.createGroup('Alpha');

      final result = await service.copyFolder('Src', targetGroupId: alpha);
      expect(result.folderName, 'Src（副本2）',
          reason: '次库的 Src（副本）也算占用该名，不得覆盖或合并');

      final secondaryVerify =
          sqlite3.open(secondaryDbPath(), mode: OpenMode.readOnly);
      expect(
        secondaryVerify
            .select('SELECT target FROM "Src（副本）" ORDER BY display_order')
            .map((row) => row['target']),
        <String>['x1', 'x2'],
      );
      secondaryVerify.dispose();

      final primaryVerify =
          sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(_tableNames(primaryVerify), contains('Src（副本2）'));
      expect(_tableNames(primaryVerify), isNot(contains('Src（副本）')));
      primaryVerify.dispose();
    });

    // 契约（06 §5.4.1）：新名必须在**全部可见物理库**内按 SQLite 标识符等价唯一，
    // 绝不覆盖/合并同名夹。SQLite 的标识符比较只折叠 ASCII 大小写，因此
    // `SRC（副本）` 与 `Src（副本）` 是同一张表名。
    //
    // ⚠ 已知当前实现会红（不是测试写错）：`LocalFavoriteGroupService._uniqueCopyName`
    // 用大小写敏感的 Dart `Set.contains` 判重，而 worker 的 `replaceExisting` 会先
    // `DROP TABLE IF EXISTS` 同名表 —— 仅大小写不同的既有夹会被静默 DROP 掉。
    // 该用例必须保持红直到生产侧修复，**不得**改成“当前行为”的镜像断言。
    test('副本名按 SQLite 标识符等价唯一：仅大小写不同的既有夹不得被复用/覆盖', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', <List<Object?>>[
        <Object?>['s1', 'Only', 'A', 2, 't', '', '2021-01-01 00:00:00', 0],
      ]);
      _createFolderTable(legacy, 'SRC（副本）');
      _insertRows(legacy, 'SRC（副本）', <List<Object?>>[
        <Object?>[
          'keep1',
          'UserOwned',
          'U',
          2,
          'k',
          '',
          '2017-01-01 00:00:00',
          0
        ],
      ]);
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      final result = await service.copyFolder('Src', targetGroupId: alpha);

      expect(result.folderName, isNot('Src（副本）'),
          reason: 'SRC（副本）与 Src（副本）在 SQLite 里是同一张表名，不能复用该名');
      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(_tableNames(verify), contains('SRC（副本）'), reason: '既有夹不得被 DROP');
      expect(
        verify
            .select('SELECT target FROM "SRC（副本）"')
            .map((row) => row['target']),
        <String>['keep1'],
      );
      verify.dispose();
    });
  });

  group('取消语义', () {
    test('prepare 前取消：零 legacy 修改、无 journal、无 spill、无 pending', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', <List<Object?>>[
        <Object?>['s1', 'One', 'A', 2, 't', '', '2021-01-01 00:00:00', 0],
        <Object?>['s2', 'Two', 'A', 2, 't', '', '2021-01-02 00:00:00', 1],
        <Object?>['s3', 'Three', 'A', 2, 't', '', '2021-01-03 00:00:00', 2],
      ]);
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      final before = _legacyFingerprint(primaryDbPath());

      final token = LocalFavoriteOperationToken();
      expect(token.cancel(), isTrue);
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, token: token),
        throwsA(isA<LocalFavoriteGroupCancelledException>()),
      );

      expect(_legacyFingerprint(primaryDbPath()), before,
          reason: 'prepare 之前不得有任何 legacy 修改');
      expect(spillFiles(), isEmpty, reason: '取消发生在整夹扫描之前');
      expect(service.pendingFolderNames, isEmpty);
      expect(service.hasFolder('Src（副本）'), isFalse);
      expect(service.isRestricted, isFalse);
      expect(pendingIndexFile().existsSync(), isFalse);

      final sidecar = sqlite3.open(sidecarPath());
      expect(
          sidecar.select('SELECT COUNT(*) AS c FROM group_ops').first['c'], 0,
          reason: 'prepare 之前不得留下 journal');
      sidecar.dispose();

      // 取消不得污染后续正常复制。
      final result = await service.copyFolder('Src', targetGroupId: alpha);
      expect(result.folderName, 'Src（副本）');
      expect(result.insertedRows, 3);
    });

    test('排队期间取消：请求已发出但尚未执行，仍然零 legacy 修改', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', <List<Object?>>[
        <Object?>['s1', 'One', 'A', 2, 't', '', '2021-01-01 00:00:00', 0],
      ]);
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      // 第一个复制占住串行队列；第二个请求已发出、但它的动作还没开始。
      final first = service.copyFolder('Src', targetGroupId: alpha);
      final token = LocalFavoriteOperationToken();
      final second =
          service.copyFolder('Src', targetGroupId: alpha, token: token);
      expect(token.cancel(), isTrue, reason: '动作未开始时 token 仍可取消');
      await expectLater(
          second, throwsA(isA<LocalFavoriteGroupCancelledException>()));

      final created = await first;
      expect(created.folderName, 'Src（副本）');
      // 被取消的请求没有留下任何痕迹：只有一个副本、无 pending、无残留 journal。
      expect(
        service.allFolders
            .map((folder) => folder.folderName)
            .where((name) => name.startsWith('Src（副本')),
        <String>['Src（副本）'],
      );
      expect(service.pendingFolderNames, isEmpty);
      expect(spillFiles(), isEmpty);
      final sidecar = sqlite3.open(sidecarPath());
      expect(
        sidecar.select('SELECT COUNT(*) AS c FROM group_ops').first['c'],
        1,
        reason: '只有成功那次留下（已清理的）journal 记录',
      );
      sidecar.dispose();
    });

    // 契约（06 §5.3.10）：取消只在 durable prepare 之前生效，而 prepare 要等整夹
    // 扫描落盘之后。所以“扫描进行中取消”必须真的不建副本——否则用户看到的是
    // “点了取消、几秒后副本又冒出来”。
    //
    // 时机由文件系统事件给出（不是 sleep、不是轮询猜）：spill 文件一出现就取消，
    // 此时入口那次 `isCancelled` 检查已经过去，journal 还没落。若生产侧在 spill 之后
    // 补了 cancel 复查，本用例通过；**没有**该复查时它会红（副本照样被建出来），此时
    // 不得把断言改成“当前行为”。
    test('整夹扫描期间取消：真不建副本、不落 journal、不留临时快照', () async {
      const count = 3000;
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, '大夹');
      // 给每行加填充，把 spill 写到几 MB 量级：扫描窗口足够长，“取消落在扫描中”
      // 才是真实可达的时序，而不是靠一次微任务运气。
      _insertRows(legacy, '大夹', _bulkRows(count, payload: 400));
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      final before = _legacyFingerprint(primaryDbPath());
      final token = LocalFavoriteOperationToken();
      var finished = false;
      var spillObserved = false;
      var journalAtCancel = -1;

      // 用**文件系统事件**等“整夹快照已开始落盘”：worker 建 spill 文件的那一刻
      // 事件就到，此时 `copyFolder` 开头那次 `isCancelled` 检查已经过去，只有 spill
      // 之后、prepare 之前的复查能拦住它。这样“取消生效”不是靠运气落在入口检查上。
      //
      // 同条件还有一条有界轮询兜底（30s 上限，条件本身是真实可观测的“快照已落盘/
      // 操作已结束”），只防平台事件漏报；它不是用固定 sleep 去赌时序。
      final spillSeen = Completer<void>();
      StreamSubscription<FileSystemEvent>? subscription;
      try {
        subscription = Directory(contexts.path).watch(recursive: true).listen(
          (event) {
            final path = event.path.replaceAll('\\', '/');
            if (!spillSeen.isCompleted &&
                path.contains('favorite_group_spill')) {
              spillSeen.complete();
            }
          },
          // 监听失败不能把用例变成“未处理异步错误”：下面的轮询兜底仍会判定。
          onError: (Object _) {},
        );
      } catch (_) {
        // 平台不支持目录监听时退回纯轮询兜底，不影响下面的判定条件。
        subscription = null;
      }

      final future = service
          .copyFolder('大夹', targetGroupId: alpha, token: token)
          .whenComplete(() => finished = true);

      // 提前挂一个吞错分支：这样“复制在 spill 之前就失败”不会变成未处理异步错误，
      // 而是让下面的等待提前结束、由 spillObserved 给出明确失败原因。
      final settled = future.then<void>((_) {}, onError: (Object _) {});
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      try {
        while (DateTime.now().isBefore(deadline)) {
          if (spillFiles().isNotEmpty || finished) break;
          await Future.any<void>(<Future<void>>[
            spillSeen.future,
            settled,
            Future<void>.delayed(const Duration(milliseconds: 2)),
          ]);
        }
      } finally {
        await subscription?.cancel();
      }
      spillObserved = spillSeen.isCompleted || spillFiles().isNotEmpty;
      final cancelLandedInFlight = !finished;
      journalAtCancel = service.pendingOperationIds.length;
      final cancelAccepted = token.cancel();

      // 先收下结果/异常再断言：这样“取消被忽略、副本照样建出来”会以明确的 reason
      // 报红，而不是只报一句“期望抛异常但没抛”。
      LocalFavoriteCopyResult? copy;
      Object? failure;
      try {
        copy = await future;
      } catch (error) {
        failure = error;
      }

      expect(spillObserved, isTrue, reason: '必须观察到整夹快照已落盘，才谈得上“扫描期间取消”');
      expect(cancelLandedInFlight, isTrue, reason: '取消必须落在操作进行中，而不是排队/收尾之后');
      expect(cancelAccepted, isTrue,
          reason: '此刻还没 durable prepare，token 必须仍然接受取消');
      expect(journalAtCancel, 0, reason: '取消时刻不应已 prepare');
      if (copy != null) {
        fail('整夹扫描期间取消必须真的中止：spill 之后、prepare 之前缺 cancel 复查时，'
            '副本会被照样建出来（用户看到“点了取消又冒出副本”），'
            '实际得到 ${copy.folderName}');
      }
      expect(failure, isA<LocalFavoriteGroupCancelledException>());

      expect(_legacyFingerprint(primaryDbPath()), before,
          reason: 'prepare 之前取消不得有任何 legacy 修改');
      expect(spillFiles(), isEmpty, reason: '取消后必须清理已写出的整夹快照');
      expect(service.pendingFolderNames, isEmpty);
      expect(service.hasFolder('大夹（副本）'), isFalse);
      expect(
        service.allFolders
            .map((folder) => folder.folderName)
            .where((name) => name.startsWith('大夹（副本')),
        isEmpty,
      );

      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(_tableNames(verify), isNot(contains('大夹（副本）')));
      verify.dispose();

      final sidecar = sqlite3.open(sidecarPath());
      expect(
          sidecar.select('SELECT COUNT(*) AS c FROM group_ops').first['c'], 0,
          reason: '取消发生在 prepare 之前，不得留下 journal');
      sidecar.dispose();
    });

    test('prepare 后取消无效：持久操作继续完成，临时大快照提交后清理', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', <List<Object?>>[
        <Object?>['s1', 'One', 'A', 2, 't', '', '2021-01-01 00:00:00', 0],
        <Object?>['s2', 'Two', 'A', 2, 't', '', '2021-01-02 00:00:00', 1],
        <Object?>['s3', 'Three', 'A', 2, 't', '', '2021-01-03 00:00:00', 2],
      ]);
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      const opId = 'copy-after-prepare';
      final blocked = Completer<void>();
      final reached = Completer<void>();
      final gateHits = <String>[];
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op != opId) return;
        gateHits.add(phase.name);
        if (phase == LocalFavoriteGroupJournalPhase.prepared) {
          reached.complete();
          await blocked.future;
        }
      });

      final before = _legacyFingerprint(primaryDbPath());
      final token = LocalFavoriteOperationToken();
      final future = service.copyFolder(
        'Src',
        targetGroupId: alpha,
        opId: opId,
        token: token,
      );
      await reached.future;

      // 已 durable prepare：取消不再生效，且此刻 legacy 仍未被修改。
      expect(token.canCancel, isFalse);
      expect(token.cancel(), isFalse);
      expect(token.isCancelled, isFalse);
      expect(_legacyFingerprint(primaryDbPath()), before,
          reason: 'prepare 阶段只落 journal 与 spill，不碰 legacy');
      expect(spillFiles(), hasLength(1), reason: 'prepare 阶段应持有整夹行快照临时文件');
      expect(service.pendingFolderNames, contains('Src（副本）'));
      expect(service.hasFolder('Src（副本）'), isFalse,
          reason: 'metadata 未提交前新夹不可见');

      blocked.complete();
      final result = await future;
      expect(gateHits.first, 'prepared');
      expect(gateHits, containsAll(<String>['prepared', 'legacyApplied']),
          reason: '两个阶段钩子都必须真的被调用过：注册了钩子但没接在调用点上，'
              '就不能当作“窗口已覆盖”');
      expect(result.folderName, 'Src（副本）');
      expect(result.insertedRows, 3);
      expect(result.reusedExisting, isFalse,
          reason: 'prepare 后取消无效：本次必须真实完成，而不是报已取消');
      expect(spillFiles(), isEmpty, reason: '提交后临时大快照必须清理');
      expect(service.pendingFolderNames, isEmpty);
      expect(service.hasFolder('Src（副本）'), isTrue);

      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(
          verify.select('SELECT COUNT(*) AS c FROM "Src（副本）"').first['c'], 3);
      verify.dispose();
    });
  });

  group('提交窗口失败与 pending 可见性', () {
    // 提交窗口钩子只有**真的接在调用点上**才算窗口。注册了 API 但没在物理提交、
    // metadata 提交、属主同步、收据清理处调用，等于给了个假窗口：故障注入测不到
    // 真实时序，验收也就无从谈起。
    //
    // ⚠ 已知当前实现会红（不是测试写错）：`LocalFavoriteGroupService` 里
    // `_hitCommitWindow` 目前只有 `_prepare` 内的 `preparePersisted` 一处调用点，
    // 其余窗口尚未接线。该用例必须保持红直到生产侧补齐全部调用点，**不得**删窗口
    // 或改成只断言 `preparePersisted`。
    test('复制路径的提交窗口钩子必须逐个真的命中', () async {
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', _bulkRows(40));
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      final windows = <LocalFavoriteCommitWindow>[];
      LocalFavoriteGroupService.debugSetCommitWindowHook(
        (op, window, {rootKey}) async => windows.add(window),
      );
      final result = await service.copyFolder('Src', targetGroupId: alpha);
      LocalFavoriteGroupService.debugSetCommitWindowHook(null);

      expect(result.folderName, 'Src（副本）');
      // 六个窗口必须**全部**命中；允许同一窗口重复出现（多根/多次推进），但顺序
      // 不得回退，且首个是 prepare 落盘、最后一个是收据清理。
      expect(windows.toSet(), LocalFavoriteCommitWindow.values.toSet(),
          reason: '复制必须命中全部提交窗口，缺哪个就说明该窗口没有真实调用点');
      expect(windows.first, LocalFavoriteCommitWindow.preparePersisted);
      expect(windows.last, LocalFavoriteCommitWindow.terminalCleaned,
          reason: '收据清理是最后一步，之后不应再有窗口');
      final order = <LocalFavoriteCommitWindow, int>{
        for (var index = 0;
            index < LocalFavoriteCommitWindow.values.length;
            index++)
          LocalFavoriteCommitWindow.values[index]: index,
      };
      for (var index = 1; index < windows.length; index++) {
        expect(order[windows[index]]!,
            greaterThanOrEqualTo(order[windows[index - 1]]!),
            reason: '窗口顺序不得回退：'
                '${windows[index - 1].name} → ${windows[index].name}');
      }
    });

    test('legacyApplied 后失败：pending 不可见、重 init 恢复、同 opId 复用不造第二副本', () async {
      const count = 300;
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', _bulkRows(count));
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      const opId = 'copy-crash-metadata';
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op == opId &&
            phase == LocalFavoriteGroupJournalPhase.legacyApplied) {
          throw StateError('fixture: 停在 metadata 提交之前');
        }
      });
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      LocalFavoriteGroupService.debugSetOperationGate(null);

      // 物理已提交、metadata 未提交：新夹对 manager 查询与选择器来源都不可见。
      expect(service.pendingFolderNames, contains('Src（副本）'));
      expect(manager.folderNames, isNot(contains('Src（副本）')));
      expect(manager.visibleFolderNames, isNot(contains('Src（副本）')));
      expect(service.hasFolder('Src（副本）'), isFalse);
      expect(
        service.snapshot.folders.map((folder) => folder.folderName),
        isNot(contains('Src（副本）')),
      );
      expect(
        manager.allComics().where((entry) => entry.folder == 'Src（副本）'),
        isEmpty,
        reason: '全库列表/搜索都经夹名单，pending 夹不得出现',
      );
      expect(manager.count('Src'), count, reason: '源夹仍可读，不阻塞其它页面');
      expect(spillFiles(), isEmpty, reason: '物理提交后 spill 已在 worker 内删除');

      // 恢复前不开放相关收藏修改（结构写必须明确拒绝，而不是排队成功）。
      await expectLater(
        service.createFolder('Blocked'),
        throwsA(isA<LocalFavoriteGroupBusyException>()),
      );

      // journal 此刻仍持有大输入（spill 路径与摘要），提交后才收缩成收据。
      final pendingJournal = journalRow(opId);
      expect(pendingJournal['phase'], 'legacyApplied');
      expect(pendingJournal['input_json'], contains('spill_path'));
      expect(pendingJournal['legacy_snapshot_json'], isNotNull);
      expect(pendingIndexFile().existsSync(), isTrue);

      // 进程内重 init = 按盘上 journal 恢复（不清 pending、不预灌目标）。
      await manager.init(dataRoots: <String>[primary.path]);

      final recovered = journalRow(opId);
      expect(recovered['phase'], 'committed');
      expect(recovered['input_json'], '{}');
      expect(recovered['legacy_snapshot_json'], isNull);
      expect((recovered['receipt_json'] as String).length, lessThan(512));
      expect(service.isRestricted, isFalse);
      expect(service.hasFolder('Src（副本）'), isTrue);
      expect(service.groupIdOfFolder('Src（副本）'), alpha);
      expect(manager.getAllComics('Src（副本）'), hasLength(count));
      expect(pendingIndexFile().existsSync(), isFalse);

      // 同 opId 复用：返回既有收据，绝不产生第二副本。
      final again =
          await service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      expect(again.reusedExisting, isTrue);
      expect(again.folderName, 'Src（副本）');
      expect(again.insertedRows, count);
      expect(
        service.allFolders
            .map((folder) => folder.folderName)
            .where((name) => name.startsWith('Src（副本')),
        <String>['Src（副本）'],
      );
    });

    test('prepared 后失败：物理未写、大快照仍在；重 init 由 spill 补完，同 opId 只留一个副本', () async {
      const count = 120;
      final legacy = sqlite3.open(primaryDbPath());
      _createFolderTable(legacy, 'Src');
      _insertRows(legacy, 'Src', _bulkRows(count));
      legacy.dispose();

      await openFresh();
      final alpha = await service.createGroup('Alpha');

      const opId = 'copy-crash-prepared';
      var hits = 0;
      LocalFavoriteGroupService.debugSetOperationGate((op, phase) async {
        if (op != opId || phase != LocalFavoriteGroupJournalPhase.prepared) {
          return;
        }
        hits++;
        throw StateError('fixture: 停在 prepared 之后、物理写入之前');
      });
      await expectLater(
        service.copyFolder('Src', targetGroupId: alpha, opId: opId),
        throwsA(isA<StateError>()),
      );
      LocalFavoriteGroupService.debugSetOperationGate(null);
      expect(hits, 1, reason: 'gate 必须真的命中 prepared 落盘点，未命中不得算窗口已覆盖');

      // 与 legacyApplied 窗口的区别：此刻物理表**还没建**，整夹快照仍在盘上。
      final beforeRecovery =
          sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(_tableNames(beforeRecovery), isNot(contains('Src（副本）')));
      beforeRecovery.dispose();
      expect(spillFiles(), hasLength(1));
      expect(service.pendingFolderNames, contains('Src（副本）'));
      expect(manager.visibleFolderNames, isNot(contains('Src（副本）')));
      expect(journalRow(opId)['phase'], 'prepared');

      // 重 init：恢复读 prepared 输入，由 spill 完成那一次物理事务。
      await manager.init(dataRoots: <String>[primary.path]);
      expect(service.hasFolder('Src（副本）'), isTrue);
      expect(manager.getAllComics('Src（副本）'), hasLength(count));
      expect(journalRow(opId)['phase'], 'committed');
      expect(spillFiles(), isEmpty);

      // 同 opId 复用：返回既有收据，不产生第二副本。
      final again =
          await service.copyFolder('Src', targetGroupId: alpha, opId: opId);
      expect(again.reusedExisting, isTrue);
      expect(again.folderName, 'Src（副本）');
      expect(again.insertedRows, count);
      final verify = sqlite3.open(primaryDbPath(), mode: OpenMode.readOnly);
      expect(
        _tableNames(verify).where((name) => name.startsWith('Src（副本')),
        <String>['Src（副本）'],
      );
      expect(verify.select('SELECT COUNT(*) AS c FROM "Src（副本）"').first['c'],
          count);
      verify.dispose();
    });
  });
}
