/// 用户数据导入 / 导出的契约测试。
///
/// 覆盖四层：
///
/// 1. **备份范围不变量**：所有 mode/override 下都只对 `App.dataPath/
///    local_favorite.db` 这一份物理库与匹配的分组元数据做备份。
/// 2. **SQLite 一致快照**：WAL 中已提交未 checkpoint 的行必须进快照；产物单文件、
///    无伴生文件；非 SQLite / 被锁 / IO 错误明确失败，**不**降级成裸拷字节。
/// 3. **单事务合并**：整包单事务、失败整体回滚、重复合并幂等、动态夹表补建、
///    列交集、`INSERT OR REPLACE` 以包为准。
/// 4. **设置导入**：95 前缀 + 高号白名单（含 174）恢复；132/137/180 与其余高号槽
///    保本机；未知高版本 / 非法映射预校验失败；旧新同名夹保本机组、新夹归默认/包内组。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_local_owners.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/local_favorite_groups_transfer.dart';
import 'package:picakeep/foundation/local_library_settings.dart'
    show
        originalDownloadDirSettingIndex,
        localComicPathsSettingIndex,
        decodeLocalComicPathList;
import 'package:picakeep/foundation/pixiv_download_naming.dart'
    show pixivDownloadDirSettingIndex;
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:picakeep/foundation/user_data_transfer_sqlite.dart';
import 'package:picakeep/foundation/work_cover_resolver.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;

  Future<String> directory(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => directory('cache');
  @override
  Future<String?> getApplicationSupportPath() => directory('support');
}

/// 造一个 .picadata 包。默认 `appdata` 是**数组格式**（本应用 / 旧版 PicaKeep
/// 的导出形态：`settings` 文件原样打包）。
///
/// 注意：旧注释称这里"贴近原项目导出"，但原项目 PicaComic 的 `appdata` 是
/// **JSON 对象**（`{settings, firstUse, blockingKeywords, favoriteTags}`，
/// 见上游 `PicaComic/lib/base.dart:243-248`）。真实对象格式用
/// [buildOriginalProjectPackage]，本函数保持数组构造不变（旧包用例依赖它）。
Uint8List buildPackage({
  List<String>? settings,
  List<int>? appdataBytes,
  Map<String, List<int>> extraFiles = const <String, List<int>>{},
}) {
  final archive = Archive();
  void add(String name, List<int> bytes) =>
      archive.addFile(ArchiveFile(name, bytes.length, bytes));

  add('appdata',
      appdataBytes ?? utf8.encode(jsonEncode(settings ?? <String>['1', 'dd'])));
  for (final e in extraFiles.entries) {
    add(e.key, e.value);
  }
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

/// 造一份**真实原项目对象格式**的 appdata 字节。
///
/// 形状照抄上游 `PicaComic/lib/base.dart:243-248` 的 `toJson()`：
/// `{settings, firstUse, blockingKeywords, favoriteTags}`。
///
/// `blockingKeywords` / `favoriteTags` 声明为 `Object?` 是为了让用例能构造
/// "字段格式不合法"的包；正常调用方传 `List<String>`。
Uint8List buildOriginalProjectAppdata({
  List<String> settings = const <String>['1', 'dd'],
  List<String> firstUse = const <String>['0', '0', '0', '0'],
  Object? blockingKeywords = const <String>[],
  Object? favoriteTags = const <String>[],
}) =>
    utf8.encode(jsonEncode(<String, Object?>{
      'settings': settings,
      'firstUse': firstUse,
      'blockingKeywords': blockingKeywords,
      'favoriteTags': favoriteTags,
    }));

/// 造一个**真实原项目对象格式**的 .picadata 包（`appdata` 是对象而非数组）。
Uint8List buildOriginalProjectPackage({
  List<String> settings = const <String>['1', 'dd'],
  List<String> firstUse = const <String>['0', '0', '0', '0'],
  Object? blockingKeywords = const <String>[],
  Object? favoriteTags = const <String>[],
  Map<String, List<int>> extraFiles = const <String, List<int>>{},
}) =>
    buildPackage(
      appdataBytes: buildOriginalProjectAppdata(
        settings: settings,
        firstUse: firstUse,
        blockingKeywords: blockingKeywords,
        favoriteTags: favoriteTags,
      ),
      extraFiles: extraFiles,
    );

/// 建一个 sqlite 库，返回字节。
Uint8List buildDb(void Function(Database db) fill, {bool wal = false}) {
  final temp = File(
    p.join(Directory.systemTemp.path,
        'pk_udt_${DateTime.now().microsecondsSinceEpoch}.db'),
  );
  final db = sqlite3.open(temp.path);
  try {
    if (wal) db.execute('PRAGMA journal_mode = WAL');
    fill(db);
  } finally {
    db.dispose();
  }
  final bytes = temp.readAsBytesSync();
  temp.deleteSync();
  return bytes;
}

/// 收藏夹表的标准建表语句（与 `_createFolderTable` 逐列一致）。
const String folderTableSql = 'CREATE TABLE "%s"('
    'target text, name TEXT, author TEXT, type int, tags TEXT, '
    'cover_path TEXT, time TEXT, display_order int, primary key (target, type))';

String folderTable(String name) => folderTableSql.replaceFirst('%s', name);

/// 当前布局默认数组夹具：227 项 + 226 盖当前版本章 `'1'`。
///
/// 18 计划后**不能**直接把 `Appdata().settings` 写盘：它的 226 是空串，冷读 / 协调
/// 器判读会命中「227 + 空章」阻断态（计划 §6.2 表第 7 行），而且一次永久阻断会
/// 通过进程级 PathState 波及同文件后续用例。
List<String> currentLayoutDefaults() {
  final values = List<String>.of(Appdata().settings);
  values[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;
  return values;
}

/// 本机当前布局夹具：227 项（可增长），前 181 项填 [fill]、其余空串。
///
/// **必须 growable**：`ComicSourceSettings.writeTo` 会写新 221 槽；`filled(181)`
/// 这种固定长度列表会抛 `Cannot add to a fixed-length list`。
List<String> localLayoutFixture(String fill) {
  final values = List<String>.filled(kSettingsSlotCount, '', growable: true);
  for (var i = 0; i < 181; i++) {
    values[i] = fill;
  }
  return values;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
    ),
  );

  late Directory workspace;
  late String dataPath;

  /// 收敛所有会持有 `App.dataPath` 下文件句柄的生产单例。
  ///
  /// ## 为什么必须要它
  ///
  /// 本文件全部用例共用同一个 `App.dataPath`（`late final`，无法换根），而
  /// `setUp` 会 `delete(recursive: true)` 整个目录。上一例只要留下任何活句柄，
  /// 删除就撞 Windows `errno 32`，于是**后续每个用例都崩在 setUp**——B64 的
  /// 71/71 失败全是这一个原因，零断言失败。
  ///
  /// ## 顺序不能乱
  ///
  /// 1. **先等尾部任务**：`cover_owner_bindings` 的 `_publicationTail` 是后台链，
  ///    若先 close 再等它，它会在关闭之后重新打开 store。
  /// 2. **再清服务层**：F2 的 `debugReset()` 会关掉它自己的 `_store`。
  /// 3. **再清 manager**：`LocalFavoritesManager.dispose()` 关主库/次库句柄，
  ///    并通过 `onManagerDisposed` 通知 F2 标记受限。
  /// 4. **最后关 cover 账本**：它按 `App.dataPath` 缓存，必须在前面都清完之后关。
  ///
  /// 每步都独立捕获，避免"前一步失败导致后面句柄泄漏"；但**任何一步真的失败都会
  /// 记录下来并在最后抛出**，绝不静默吞掉——否则下一例的 setUp 崩溃依旧，却查不到
  /// 根因。
  Future<void> closeAllDataPathHandles() async {
    final failures = <String>[];

    Future<void> step(String label, Future<void> Function() action) async {
      try {
        await action();
      } catch (error) {
        failures.add('$label：$error');
      }
    }

    // 1. 尾部任务先排空，否则后续 close 会被它们重新打开。
    await step('flushWorkCoverPreparation', flushWorkCoverPreparation);
    await step(
        'flushLocalCoverOwnerPublications', flushLocalCoverOwnerPublications);
    await step('coverOwnerBindingsSettledForTesting',
        coverOwnerBindingsSettledForTesting);

    // 2. F2：关闭组服务自己的 store 与上下文。
    //
    // 必须用 `debugReset()` 而不是 `dispose()`：`dispose()` 会把 `_disposed` 置为
    // true，而 `init()` 在 `_disposed` 时直接返回 "收藏分组服务已关闭"（L519），
    // 后续用例就再也起不来了。`debugReset()` 同样会 close 掉 `_store`，但会把
    // `_disposed` 复位，让下一例能重新 init —— 这才是测试夹具需要的语义。
    await step('LocalFavoriteGroupService.debugReset',
        () => LocalFavoriteGroupService.instance.debugReset());

    // 3. manager：主库/次库句柄。
    final manager = LocalFavoritesManager.cache;
    if (manager != null && manager.hasOpenHandles) {
      await step('LocalFavoritesManager.dispose', manager.dispose);
    }

    // 4. 历史库句柄（若本文件或其后代路径打开过）。
    final historyManager = HistoryManager.cache;
    if (historyManager != null) {
      await step('HistoryManager.dispose', () async {
        historyManager.dispose();
        HistoryManager.cache = null;
      });
    }

    // 5. cover 账本：按 dataPath 缓存，最后关。
    //
    // 只在账本**确实存在**时才去取：`forCurrentRoot()` 本身会**打开**（并在缺失时
    // 创建）账本，对一个从未用过 cover 的用例来说那是凭空多出一个句柄和目录。
    final ledgerPath = p.join(dataPath, 'cover_lifecycle', 'ledger.db');
    if (await File(ledgerPath).exists()) {
      await step('CoverLifecycleStore.close', () async {
        await (await CoverLifecycleStore.forCurrentRoot()).close();
      });
    }

    if (failures.isNotEmpty) {
      throw StateError('数据根句柄收敛失败，后续用例删除目录会撞 errno 32：'
          '${failures.join('；')}');
    }
  }

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_udt_');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
    dataPath = App.dataPath;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    // 18 计划：布局迁移的永久阻断是**进程级**状态（按 PathState 缓存），一个用例
    // 踩到「227 + 空章」等阻断后，后续用例的所有提交都会继承 notRetryable 阻断。
    // 每个用例都从干净协调器状态开始，失败只留在失败的那一例。
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata.favoriteTags = {};
    appdata.blockingKeyword = [];
    UserDataTransfer.resetIntegrationHooks();
    // managed 模式/override 每个用例都归零，避免跨用例串状态。
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(null);
    final dir = Directory(dataPath);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);
  });

  tearDown(() async {
    UserDataTransfer.resetIntegrationHooks();
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    setManagedDataRootOverride(null);
    // 必须在这里收敛，下一例的 setUp 才能安全删除共享 dataPath。
    // 异常**不吞**：tearDown 失败要让它自己可见。
    await closeAllDataPathHandles();
  });

  Future<void> writeFile(String relative, Object content) async {
    final file = File(p.join(dataPath, relative));
    await file.parent.create(recursive: true);
    await file.writeAsString(content is String ? content : jsonEncode(content));
  }

  Future<Map<String, dynamic>> readJson(String relative) async {
    final raw = await File(p.join(dataPath, relative)).readAsString();
    final decoded = jsonDecode(raw);
    return (decoded as Map).map((k, v) => MapEntry(k.toString(), v));
  }

  List<String> readSettings() =>
      (jsonDecode(File(p.join(dataPath, 'settings')).readAsStringSync())
              as List)
          .map((e) => e.toString())
          .toList();

  Set<String> zipNames(Uint8List bytes) =>
      ZipDecoder().decodeBytes(bytes).files.map((f) => f.name).toSet();

  // ── 备份范围不变量 ───────────────────────────────────────────────────────

  group('备份范围只含 App.dataPath 单库', () {
    test('currentOnly：只导 App.dataPath 的 local_favorite.db', () async {
      await writeFile('settings', List<String>.filled(121, 'v'));
      final bytes = buildDb((db) {
        db.execute(folderTable('百合'));
        db.execute("INSERT INTO \"百合\" VALUES "
            "('c1','本子','作者',0,'','','2026',0)");
      });
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(bytes);

      final out = p.join(workspace.path, 'scope.picadata');
      final result = await UserDataTransfer.export(outFile: out);
      expect(result.ok, isTrue, reason: result.message);

      final entries = await _decode(out);
      expect(entries.keys, contains('local_favorite.db'));
      final db = sqlite3.open(
        _materialize(entries['local_favorite.db']!, workspace),
        mode: OpenMode.readOnly,
      );
      try {
        expect(db.select('select count(*) c from "百合"').first['c'], 1);
      } finally {
        db.dispose();
      }
    });

    test('originalOnly / override 都改变不了备份来源与目标', () async {
      // 布置一个"原应用次库"和一个 override 根，各放一份可识别内容。
      final originalRoot = p.join(workspace.path, 'original_root');
      final overrideRoot = p.join(workspace.path, 'override_root');
      for (final root in <String>[originalRoot, overrideRoot]) {
        await Directory(root).create(recursive: true);
        final bytes = buildDb((db) {
          db.execute(folderTable('来自别处'));
          db.execute("INSERT INTO \"来自别处\" VALUES "
              "('x','不该被导出','', 0,'','','2026',0)");
        });
        await File(p.join(root, 'local_favorite.db')).writeAsBytes(bytes);
      }
      final ownBytes = buildDb((db) {
        db.execute(folderTable('本机夹'));
        db.execute("INSERT INTO \"本机夹\" VALUES "
            "('own','应被导出','', 0,'','','2026',0)");
      });
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(ownBytes);
      await writeFile('settings', List<String>.filled(121, 'v'));

      for (final mode in <String>[
        managedDataSourceModeCurrentAndOriginal,
        managedDataSourceModeOriginalOnly,
      ]) {
        setManagedDataSourceMode(mode);
        setManagedDataRootOverride(overrideRoot);
        final out = p.join(workspace.path, 'scope_$mode.picadata');
        final result = await UserDataTransfer.export(outFile: out);
        expect(result.ok, isTrue, reason: result.message);
        final entries = await _decode(out);
        final db = sqlite3.open(
          _materialize(entries['local_favorite.db']!, workspace),
          mode: OpenMode.readOnly,
        );
        try {
          final tables = db
              .select("select name from sqlite_master where type='table'")
              .map((r) => r['name'])
              .toList();
          expect(tables, contains('本机夹'),
              reason: 'mode=$mode 时也必须导出 App.dataPath 那份');
          expect(tables, isNot(contains('来自别处')),
              reason: 'mode=$mode 时不得换成原库/override 根');
        } finally {
          db.dispose();
        }
      }
    });

    test('无匹配分组元数据时明确降级并提示，不拿 ambient 侧顶替', () async {
      await writeFile('settings', List<String>.filled(121, 'v'));
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(
        buildDb((db) => db.execute(folderTable('百合'))),
      );
      // 注册一个"没有匹配上下文"的 provider。
      var askedRoot = '';
      UserDataTransfer.favoriteGroupsSnapshotProvider = ({
        required String dataRootPath,
        required String legacyDatabasePath,
      }) async {
        askedRoot = dataRootPath;
        return null;
      };

      final out = p.join(workspace.path, 'no_meta.picadata');
      final result = await UserDataTransfer.export(outFile: out);
      expect(result.ok, isTrue, reason: result.message);
      expect(askedRoot, Directory(dataPath).absolute.path);
      final entries = await _decode(out);
      expect(entries.keys, isNot(contains(kFavoriteGroupsPortableEntryName)));
      expect(
        result.details.any((line) => line.contains('无匹配的收藏分组元数据')),
        isTrue,
      );
    });

    test('有匹配元数据时写入 portable JSON 且含空组', () async {
      await writeFile('settings', List<String>.filled(121, 'v'));
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(
        buildDb((db) {
          db.execute(folderTable('百合'));
        }),
      );
      UserDataTransfer.favoriteGroupsSnapshotProvider = ({
        required String dataRootPath,
        required String legacyDatabasePath,
      }) async =>
          FavoriteGroupsPortableSnapshot(
            originId: 'origin-export',
            groups: const <FavoriteGroupPortableEntry>[
              FavoriteGroupPortableEntry(
                  groupId: 'default',
                  displayName: '默认组',
                  groupOrder: 0,
                  isDefault: true),
              FavoriteGroupPortableEntry(
                  groupId: 'g-empty',
                  displayName: '空组',
                  groupOrder: 1,
                  isDefault: false),
            ],
            folders: const <FavoriteFolderPortableEntry>[
              FavoriteFolderPortableEntry(
                  folderName: '百合',
                  entryToken: '百合',
                  groupId: 'default',
                  folderOrder: 0),
            ],
          );

      final out = p.join(workspace.path, 'with_meta.picadata');
      final result = await UserDataTransfer.export(outFile: out);
      expect(result.ok, isTrue, reason: result.message);
      final entries = await _decode(out);
      final meta = FavoriteGroupsPortableSnapshot.decode(
        entries[kFavoriteGroupsPortableEntryName]!,
        knownLegacyFolderNames: const <String>{'百合'},
      );
      expect(meta.originId, 'origin-export');
      expect(meta.groups.map((g) => g.groupId).toList(),
          <String>['default', 'g-empty']);
      expect(meta.folders.single.groupId, 'default');
    });

    test('存在的分组元数据超 4 MiB 时明确拒绝导出', () async {
      await File(p.join(dataPath, 'local_favorite.db'))
          .writeAsBytes(buildDb((db) => db.execute(folderTable('百合'))));
      UserDataTransfer.favoriteGroupsSnapshotProvider = ({
        required String dataRootPath,
        required String legacyDatabasePath,
      }) async =>
          FavoriteGroupsPortableSnapshot(
            originId: 'oversized',
            groups: <FavoriteGroupPortableEntry>[
              FavoriteGroupPortableEntry(
                  groupId: 'default',
                  displayName: 'A' * (kFavoriteGroupsPortableMaxBytes + 1),
                  groupOrder: 0,
                  isDefault: true),
            ],
            folders: const <FavoriteFolderPortableEntry>[],
          );
      final out = p.join(workspace.path, 'oversized_groups.picadata');
      final result = await UserDataTransfer.export(outFile: out);
      expect(result.ok, isFalse);
      expect(result.message, contains('超过 4 MiB'));
      expect(File(out).existsSync(), isFalse,
          reason: '存在但不可导出的分组不能被悄悄去掉后发布旧格式包');
    });

    test('分组元数据协调冲突时导出明确失败，不静默降级', () async {
      await writeFile('settings', List<String>.filled(121, 'v'));
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(
        buildDb((db) => db.execute(folderTable('百合'))),
      );
      UserDataTransfer.favoriteGroupsSnapshotProvider = ({
        required String dataRootPath,
        required String legacyDatabasePath,
      }) async {
        throw StateError('pending 尚未 settle');
      };
      final out = p.join(workspace.path, 'conflict.picadata');
      final result = await UserDataTransfer.export(outFile: out);
      expect(result.ok, isFalse);
      expect(result.message, contains('pending 尚未 settle'));
      expect(File(out).existsSync(), isFalse);
    });
  });

  // ── SQLite 一致快照 ─────────────────────────────────────────────────────

  group('SQLite 一致快照', () {
    test('WAL 中已提交未 checkpoint 的行也进快照，产物单文件', () async {
      final sourcePath = p.join(workspace.path, 'wal_live.db');
      final live = sqlite3.open(sourcePath);
      addTearDown(live.dispose);
      live.execute('PRAGMA journal_mode = WAL');
      live.execute('PRAGMA wal_autocheckpoint = 0');
      live.execute(folderTable('百合'));
      live.execute('INSERT INTO "百合" VALUES '
          "('c1','第一本','作者',0,'','','2026',0)");
      expect(File('$sourcePath-wal').existsSync(), isTrue,
          reason: '需要造出"只在 WAL 里"的数据');

      final destination = p.join(workspace.path, 'wal_snap.db');
      final result = await createSqliteConsistentSnapshot(
        sourcePath: sourcePath,
        destinationPath: destination,
      );
      expect(result.byteLength, greaterThan(0));
      expect(File('$destination-wal').existsSync(), isFalse);
      expect(File('$destination-shm').existsSync(), isFalse);
      expect(File('$destination-journal').existsSync(), isFalse);

      final check = sqlite3.open(destination, mode: OpenMode.readOnly);
      try {
        expect(check.select('select count(*) c from "百合"').first['c'], 1);
        expect(check.select('PRAGMA quick_check').first.values.first, 'ok');
      } finally {
        check.dispose();
      }
    });

    test('快照之后提交的行不出现在快照里', () async {
      final sourcePath = p.join(workspace.path, 'snap_seq.db');
      final live = sqlite3.open(sourcePath);
      addTearDown(live.dispose);
      live.execute('PRAGMA journal_mode = WAL');
      live.execute('PRAGMA wal_autocheckpoint = 0');
      live.execute('CREATE TABLE t (id int primary key)');
      live.execute('INSERT INTO t VALUES (1)');

      final destination = p.join(workspace.path, 'snap_seq_out.db');
      await createSqliteConsistentSnapshot(
        sourcePath: sourcePath,
        destinationPath: destination,
      );
      live.execute('INSERT INTO t VALUES (2)');

      final check = sqlite3.open(destination, mode: OpenMode.readOnly);
      try {
        expect(
          check.select('select id from t order by id').map((r) => r['id']),
          <int>[1],
        );
      } finally {
        check.dispose();
      }
    });

    test('非 SQLite 源明确失败，不产快照也不改原文件', () async {
      final sourcePath = p.join(workspace.path, 'not_a.db');
      File(sourcePath).writeAsStringSync('definitely not a database');
      final destination = p.join(workspace.path, 'not_a_snap.db');

      await expectLater(
        createSqliteConsistentSnapshot(
          sourcePath: sourcePath,
          destinationPath: destination,
        ),
        throwsA(isA<SqliteNotADatabaseException>()),
      );
      expect(File(destination).existsSync(), isFalse);
      expect(File(sourcePath).readAsStringSync(), 'definitely not a database');
    });

    test('0 字节源按空库快照处理', () async {
      final sourcePath = p.join(workspace.path, 'zero.db');
      File(sourcePath).writeAsBytesSync(<int>[]);
      final destination = p.join(workspace.path, 'zero_snap.db');
      final result = await createSqliteConsistentSnapshot(
        sourcePath: sourcePath,
        destinationPath: destination,
      );
      expect(result.mode, SqliteSnapshotMode.emptyDatabase);
    });

    test('SQLite 输入写入或 flush 失败清掉本次临时文件并保目标', () async {
      for (final point in <String>['afterOpen', 'beforeFlush']) {
        final freshTarget = p.join(workspace.path, 'write_failure_$point.db');
        var freshFaultReached = false;
        await expectLater(
          writeVerifiedSqliteDatabase(
            destinationPath: freshTarget,
            bytes: buildDb((db) => db.execute('CREATE TABLE t (id integer)')),
            debugIoHook: (path, actualPoint) async {
              if (actualPoint == point) {
                freshFaultReached = true;
                expect(File(path).existsSync(), isTrue);
                throw FileSystemException('injected $point', path);
              }
            },
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(freshFaultReached, isTrue);
        expect(File(freshTarget).existsSync(), isFalse);
        expect(File('$freshTarget.staging').existsSync(), isFalse);

        final existingTarget =
            p.join(workspace.path, 'merge_failure_$point.db');
        final original = buildDb((db) {
          db.execute('CREATE TABLE t (id integer primary key, v text)');
          db.execute("INSERT INTO t VALUES (1, 'local')");
        });
        await File(existingTarget).writeAsBytes(original);
        await expectLater(
          mergeSqliteDatabases(
            targetPath: existingTarget,
            sourceBytes:
                buildDb((db) => db.execute('CREATE TABLE t (id integer)')),
            debugIoHook: (path, actualPoint) async {
              if (actualPoint == point) {
                throw FileSystemException('injected $point', path);
              }
            },
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await File(existingTarget).readAsBytes(), original);
        expect(
            File('$existingTarget.__picakeep_import__').existsSync(), isFalse);
      }
    });

    test('目标为空直接写入时也校验包内库', () async {
      final target = p.join(workspace.path, 'fresh_target.db');
      await expectLater(
        writeVerifiedSqliteDatabase(
          destinationPath: target,
          bytes: Uint8List.fromList(utf8.encode('broken package')),
        ),
        throwsA(isA<SqliteNotADatabaseException>()),
      );
      expect(File(target).existsSync(), isFalse);
      expect(File('$target.staging').existsSync(), isFalse);
    });
  });

  // ── 临时输入所有权与清理重试 ─────────────────────────────────────────────
  //
  // 固定槽（`__picakeep_import__` / `.staging`）一旦被 finally 删除失败卡住，
  // 同一 op 就再也进不来；更不能靠"字节与这次相同"来认领，因为下一次导入的是
  // 另一个包。这里验证 owner sidecar 协议：**与 payload 无关的自有残留可回收
  // 并续跑**、**外来同名/证据缺失仍拒绝**、**COMMIT 之后清理失败不改判业务且
  // 证据保留**、**可只收尾不重放**。

  group('临时输入所有权与清理重试', () {
    Uint8List sourceBytes() =>
        buildDb((db) => db.execute('CREATE TABLE t (id integer)'));

    Future<Uint8List> readFileBytes(String path) => File(path).readAsBytes();

    String ownerOf(String slot) => '$slot$kSqliteTempInputOwnerSuffix';

    /// 固定槽及其 owner 证据都已清干净（收尾完整）。
    void expectSlotFullyCleaned(String slot) {
      expect(File(slot).existsSync(), isFalse);
      expect(File('$slot$kSqliteTempInputScratchSuffix').existsSync(), isFalse);
      expect(File(ownerOf(slot)).existsSync(), isFalse);
      expect(
          File('${ownerOf(slot)}$kSqliteTempInputScratchSuffix').existsSync(),
          isFalse);
    }

    test('merge：COMMIT 后删除失败保留文件与 owner；解除故障后换包也能续跑', () async {
      final target = p.join(workspace.path, 'merge_retry.db');
      final original = buildDb((db) {
        db.execute('CREATE TABLE t (id integer primary key, v text)');
        db.execute("INSERT INTO t VALUES (1, 'local')");
      });
      await File(target).writeAsBytes(original);
      Uint8List incoming(String tag) => buildDb((db) {
            db.execute('CREATE TABLE t (id integer primary key, v text)');
            db.execute("INSERT INTO t VALUES (1, '$tag')");
          });
      final firstBytes = incoming('package');
      final slot = sqliteTempInputPath(SqliteTempInputRole.mergeSource, target);
      var blockDelete = true;

      Future<void> hook(String path, String point) async {
        if (blockDelete && point == 'beforeDelete' && path == slot) {
          throw FileSystemException('injected delete failure', path);
        }
      }

      await expectLater(
        mergeSqliteDatabases(
          targetPath: target,
          sourceBytes: firstBytes,
          debugIoHook: hook,
        ),
        throwsA(isA<SqliteInputCleanupException>()
            .having((e) => e.committed, 'committed', isTrue)
            .having((e) => e.path, 'path', slot)
            .having((e) => e.role, 'role', SqliteTempInputRole.mergeSource)),
        reason: '已 COMMIT 的合并不能因为收尾失败被报成业务失败',
      );
      expect(File(slot).existsSync(), isTrue, reason: '删除失败必须真的留下文件');
      expect(File(ownerOf(slot)).existsSync(), isTrue,
          reason: 'committed 后清理失败必须保留 owner 证据，否则残留再也无法证明归属');
      final committed = sqlite3.open(target, mode: OpenMode.readOnly);
      try {
        expect(committed.select('SELECT v FROM t WHERE id = 1').single['v'],
            'package');
      } finally {
        committed.dispose();
      }

      blockDelete = false;
      // 换一个**不同字节**的包继续导入：归属靠 owner，不靠字节相等。
      final secondBytes = incoming('package-2');
      await mergeSqliteDatabases(targetPath: target, sourceBytes: secondBytes);
      expectSlotFullyCleaned(slot);
      final after = sqlite3.open(target, mode: OpenMode.readOnly);
      try {
        expect(after.select('SELECT v FROM t WHERE id = 1').single['v'],
            'package-2');
        expect(after.select('SELECT count(*) AS c FROM t').single['c'], 1,
            reason: '收尾后重新合并不产生重复行');
      } finally {
        after.dispose();
      }
    });

    test('merge：写入/flush 失败不动目标也不留 scratch，重试成功', () async {
      for (final point in <String>['afterOpen', 'beforeFlush']) {
        final target = p.join(workspace.path, 'merge_write_$point.db');
        final original = buildDb((db) {
          db.execute('CREATE TABLE t (id integer primary key, v text)');
          db.execute("INSERT INTO t VALUES (1, 'local')");
        });
        await File(target).writeAsBytes(original);
        final incoming = buildDb((db) {
          db.execute('CREATE TABLE t (id integer primary key, v text)');
          db.execute("INSERT INTO t VALUES (1, 'package')");
        });
        final slot =
            sqliteTempInputPath(SqliteTempInputRole.mergeSource, target);
        var fail = true;

        await expectLater(
          mergeSqliteDatabases(
            targetPath: target,
            sourceBytes: incoming,
            debugIoHook: (path, actualPoint) async {
              if (fail && actualPoint == point) {
                throw FileSystemException('injected $actualPoint', path);
              }
            },
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await readFileBytes(target), original, reason: '输入都没写完，目标库必须原样');
        expectSlotFullyCleaned(slot);

        fail = false;
        await mergeSqliteDatabases(
          targetPath: target,
          sourceBytes: incoming,
        );
        expectSlotFullyCleaned(slot);
        final db = sqlite3.open(target, mode: OpenMode.readOnly);
        try {
          expect(
              db.select('SELECT v FROM t WHERE id = 1').single['v'], 'package');
        } finally {
          db.dispose();
        }
      }
    });

    test('merge：主文件已删、伴生与 owner 残留时仍能收敛', () async {
      final target = p.join(workspace.path, 'merge_sidecar.db');
      await File(target).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE t (id integer primary key, v text)');
      }));
      final incoming = buildDb((db) {
        db.execute('CREATE TABLE t (id integer primary key, v text)');
        db.execute("INSERT INTO t VALUES (1, 'package')");
      });
      final slot = sqliteTempInputPath(SqliteTempInputRole.mergeSource, target);
      // 模拟"上一轮清理删掉主文件、伴生文件删除失败"的收尾中断：
      // owner 仍是那份字节的合法证据，只是主文件已经不在。
      await File(ownerOf(slot)).writeAsString(
        jsonEncode(SqliteTempInputOwnership(
          role: SqliteTempInputRole.mergeSource,
          slotPath: p.normalize(p.absolute(slot)),
          targetPath: p.normalize(p.absolute(target)),
          payloadSha256: sha256.convert(incoming).toString(),
        ).toJson()),
        flush: true,
      );
      await File('$slot-wal').writeAsBytes(<int>[0, 1, 2]);

      await mergeSqliteDatabases(targetPath: target, sourceBytes: incoming);
      expectSlotFullyCleaned(slot);
      expect(File('$slot-wal').existsSync(), isFalse);
      final db = sqlite3.open(target, mode: OpenMode.readOnly);
      try {
        expect(
            db.select('SELECT v FROM t WHERE id = 1').single['v'], 'package');
      } finally {
        db.dispose();
      }
    });

    test('merge：外来同名残留（无 owner）拒绝覆盖且不删原文件', () async {
      final target = p.join(workspace.path, 'merge_foreign.db');
      await File(target).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE t (id integer primary key)');
      }));
      final slot = sqliteTempInputPath(SqliteTempInputRole.mergeSource, target);
      final foreign = Uint8List.fromList(utf8.encode('not mine at all'));
      await File(slot).writeAsBytes(foreign);

      await expectLater(
        mergeSqliteDatabases(
          targetPath: target,
          sourceBytes: sourceBytes(),
        ),
        throwsA(isA<UserDataSqliteException>()),
      );
      expect(await readFileBytes(slot), foreign, reason: '外来文件必须原样保留');
      expect(File(ownerOf(slot)).existsSync(), isFalse, reason: '不能给外来文件补证据');
    });

    test('merge：owner 与槽字节不符时拒绝覆盖且不删', () async {
      final target = p.join(workspace.path, 'merge_mismatch.db');
      await File(target).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE t (id integer primary key)');
      }));
      final slot = sqliteTempInputPath(SqliteTempInputRole.mergeSource, target);
      final stray = Uint8List.fromList(utf8.encode('stray bytes'));
      await File(slot).writeAsBytes(stray);
      await File(ownerOf(slot)).writeAsString(
        jsonEncode(SqliteTempInputOwnership(
          role: SqliteTempInputRole.mergeSource,
          slotPath: p.normalize(p.absolute(slot)),
          targetPath: p.normalize(p.absolute(target)),
          payloadSha256: sha256.convert(<int>[1, 2, 3]).toString(),
        ).toJson()),
        flush: true,
      );

      await expectLater(
        mergeSqliteDatabases(
          targetPath: target,
          sourceBytes: sourceBytes(),
        ),
        throwsA(isA<UserDataSqliteException>()),
      );
      expect(await readFileBytes(slot), stray);
      expect(File(ownerOf(slot)).existsSync(), isTrue, reason: '不符的证据也不能删');
    });

    test('writeVerified：发布前失败留下的 staging 在解除故障后同 op 成功且不重复', () async {
      final destination = p.join(workspace.path, 'verified_retry.db');
      final bytes = buildDb((db) {
        db.execute('CREATE TABLE t (id integer primary key)');
        db.execute('INSERT INTO t VALUES (7)');
      });
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.verifiedStaging,
        destination,
      );
      var failPublish = true;
      var blockCleanup = true;

      Future<void> hook(String path, String point) async {
        if (path != slot) return;
        if (failPublish && point == 'beforePublish') {
          throw FileSystemException('injected publish failure', path);
        }
        if (blockCleanup && point == 'beforeDelete') {
          throw FileSystemException('injected delete failure', path);
        }
      }

      await expectLater(
        writeVerifiedSqliteDatabase(
          destinationPath: destination,
          bytes: bytes,
          debugIoHook: hook,
        ),
        throwsA(isA<SqliteInputCleanupException>()
            .having((e) => e.committed, 'committed', isFalse)
            .having((e) => e.path, 'path', slot)),
        reason: '未发布就失败时不能声称已提交',
      );
      expect(File(destination).existsSync(), isFalse);
      expect(await readFileBytes(slot), bytes, reason: '删除失败必须真的留下文件');

      // 解除故障后同一 op 重试：自有残留被回收，目标被发布且只发布一次。
      failPublish = false;
      blockCleanup = false;
      await writeVerifiedSqliteDatabase(
        destinationPath: destination,
        bytes: bytes,
        debugIoHook: hook,
      );
      expectSlotFullyCleaned(slot);
      final landed = sqlite3.open(destination, mode: OpenMode.readOnly);
      try {
        expect(landed.select('SELECT count(*) AS c FROM t').single['c'], 1);
      } finally {
        landed.dispose();
      }
      final landedBytes = await readFileBytes(destination);
      // 已发布后再收尾是幂等空操作，不改目标字节。
      await discardOwnedSqliteTempInput(
        role: SqliteTempInputRole.verifiedStaging,
        basePath: destination,
      );
      expect(await readFileBytes(destination), landedBytes);
      expectSlotFullyCleaned(slot);
    });

    test('writeVerified：owner 缺失或损坏时拒绝删除他人的固定槽文件', () async {
      final destination = p.join(workspace.path, 'verified_foreign.db');
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.verifiedStaging,
        destination,
      );
      final foreign = Uint8List.fromList(utf8.encode('someone else'));
      await File(slot).writeAsBytes(foreign);

      await expectLater(
        discardOwnedSqliteTempInput(
          role: SqliteTempInputRole.verifiedStaging,
          basePath: destination,
        ),
        throwsA(isA<UserDataSqliteException>()),
        reason: '没有 owner 证据就不能删',
      );
      expect(await readFileBytes(slot), foreign);

      // 损坏的 owner 同样不算证据。
      await File(ownerOf(slot)).writeAsString('{broken', flush: true);
      await expectLater(
        discardOwnedSqliteTempInput(
          role: SqliteTempInputRole.verifiedStaging,
          basePath: destination,
        ),
        throwsA(isA<UserDataSqliteException>()),
      );
      expect(await readFileBytes(slot), foreign);
      expect(File(ownerOf(slot)).existsSync(), isTrue);
    });

    test('writeVerified：owner 已写但 payload 未发布的残留可回收', () async {
      final destination = p.join(workspace.path, 'verified_owner_only.db');
      final bytes = buildDb((db) => db.execute('CREATE TABLE t (id integer)'));
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.verifiedStaging,
        destination,
      );
      await File(ownerOf(slot)).writeAsString(
        jsonEncode(SqliteTempInputOwnership(
          role: SqliteTempInputRole.verifiedStaging,
          slotPath: p.normalize(p.absolute(slot)),
          targetPath: p.normalize(p.absolute(destination)),
          payloadSha256: sha256.convert(bytes).toString(),
        ).toJson()),
        flush: true,
      );

      await writeVerifiedSqliteDatabase(
        destinationPath: destination,
        bytes: bytes,
      );
      expect(File(destination).existsSync(), isTrue);
      expectSlotFullyCleaned(slot);
    });

    test('writeVerified：写入失败留下的 scratch 下次自动回收并重试成功', () async {
      final destination = p.join(workspace.path, 'verified_scratch.db');
      final bytes = buildDb((db) => db.execute('CREATE TABLE t (id integer)'));
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.verifiedStaging,
        destination,
      );
      await File('$slot$kSqliteTempInputScratchSuffix')
          .writeAsBytes(<int>[1, 2, 3]);

      await writeVerifiedSqliteDatabase(
        destinationPath: destination,
        bytes: bytes,
      );
      expect(File(destination).existsSync(), isTrue);
      expectSlotFullyCleaned(slot);
    });

    test('0 字节固定槽不能自动认作自有', () async {
      final target = p.join(workspace.path, 'merge_zero.db');
      await File(target).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE t (id integer primary key)');
      }));
      final slot = sqliteTempInputPath(SqliteTempInputRole.mergeSource, target);
      await File(slot).writeAsBytes(<int>[]);

      await expectLater(
        mergeSqliteDatabases(targetPath: target, sourceBytes: sourceBytes()),
        throwsA(isA<UserDataSqliteException>()),
      );
      expect(File(slot).existsSync(), isTrue, reason: '空文件可能是别人的占位，不能凭 0 字节认领');
    });

    test('导入历史库：清理失败仍报成功并给 warning，下一包不同字节也能继续', () async {
      await File(p.join(dataPath, 'history.db')).writeAsBytes(buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
        db.execute("INSERT INTO history VALUES ('t1','旧')");
      }));
      Uint8List packageHistory(String title) => buildDb((db) {
            db.execute(
                'CREATE TABLE history (target text primary key, title text)');
            db.execute("INSERT INTO history VALUES ('t2','$title')");
          });
      final firstPkg = p.join(workspace.path, 'history_cleanup_a.picadata');
      await File(firstPkg).writeAsBytes(buildPackage(extraFiles: {
        'history.db': packageHistory('包A'),
      }));
      final secondPkg = p.join(workspace.path, 'history_cleanup_b.picadata');
      await File(secondPkg).writeAsBytes(buildPackage(extraFiles: {
        'history.db': packageHistory('包B'),
      }));
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.mergeSource,
        p.join(dataPath, 'history.db'),
      );
      var blockDelete = true;
      UserDataTransfer.debugSqliteIoHook = (path, point) async {
        if (blockDelete && point == 'beforeDelete' && path == slot) {
          throw FileSystemException('injected delete failure', path);
        }
      };

      final first = await UserDataTransfer.import(firstPkg);
      expect(first.ok, isTrue, reason: first.message);
      expect(first.warnings.any((w) => w.contains('临时输入清理待重试')), isTrue,
          reason: '清理失败必须可发现，不能静默吞掉');
      expect(File(slot).existsSync(), isTrue);
      expect(File(ownerOf(slot)).existsSync(), isTrue,
          reason: 'committed 后清理失败必须留下可重试的 owner 证据');

      // 解除故障后用**另一个包**继续：预检按 owner 回收，不比较本次字节。
      blockDelete = false;
      final second = await UserDataTransfer.import(secondPkg);
      expect(second.ok, isTrue, reason: second.message);
      expect(
        second.details.any((line) => line.contains('已回收上次导入的临时 SQLite 输入')),
        isTrue,
        reason: '生产路径必须真的调用回收，而不是只定义 helper',
      );
      expectSlotFullyCleaned(slot);
      final merged =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        expect(
            merged.select('SELECT count(*) AS c FROM history').single['c'], 2,
            reason: '两个包各一条，不因收尾重试产生重复');
        expect(
            merged
                .select("SELECT title FROM history WHERE target='t2'")
                .single['title'],
            '包B');
      } finally {
        merged.dispose();
      }
    });

    // ── MUST-1（round5 修正）：预检的 IO 故障 ≠ 证据无效 ──────────────────
    //
    // 真实故障源：owner 被 AV/索引器占用、权限不足、路径瞬断、被截断成非法
    // UTF-8。这些让只读探测抛异常，是 `unreadable`（真伪未知）：既不删原文件，
    // 也不能让有效包失败，而是**改用一次性 nonce 文件完成业务**。
    // 与之相对，owner 内容能读出来但**非法/不符**是 `blocked`（明确不可信）：
    // 保守硬失败，绝不绕行——否则等于替用户隐藏冲突。
    // 环境恢复后修复证据，下一次预检收敛。

    test('预检 unreadable：owner 非 UTF-8 时有效包真实完成合并，原文件保留', () async {
      await File(p.join(dataPath, 'history.db')).writeAsBytes(buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
        db.execute("INSERT INTO history VALUES ('t1','旧')");
      }));
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.mergeSource,
        p.join(dataPath, 'history.db'),
      );
      // 非法 UTF-8 字节：readAsString 会抛 FileSystemException，而不是解码失败。
      await File(ownerOf(slot))
          .writeAsBytes(<int>[0xFF, 0xFE, 0xFD, 0x00, 0xC3]);
      await File(slot).writeAsBytes(<int>[1, 2, 3]);

      final pkg = p.join(workspace.path, 'owner_bad_utf8.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'history.db': buildDb((db) {
          db.execute(
              'CREATE TABLE history (target text primary key, title text)');
          db.execute("INSERT INTO history VALUES ('t2','包')");
        }),
      }));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue,
          reason: '预检读不了 owner 只影响回收，不能改判有效包失败：${result.message}');
      expect(result.warnings, isNotEmpty, reason: '必须可发现，不能静默跳过');
      expect(
        result.warnings.any((w) => w.contains(slot)),
        isTrue,
        reason: 'warning 必须带上那个暂不可读的槽路径，否则用户无从排查',
      );
      // 证据与槽都原样保留：不可读 ≠ 可以删。
      expect(await readFileBytes(ownerOf(slot)),
          <int>[0xFF, 0xFE, 0xFD, 0x00, 0xC3]);
      expect(await readFileBytes(slot), <int>[1, 2, 3]);
      final merged =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        expect(
            merged.select('SELECT count(*) AS c FROM history').single['c'], 2,
            reason: '业务必须真的做完（旧行保留 + 包内新行落地），而不是被预检连坐');
        expect(
            merged
                .select("SELECT title FROM history WHERE target='t1'")
                .single['title'],
            '旧');
        expect(
            merged
                .select("SELECT title FROM history WHERE target='t2'")
                .single['title'],
            '包');
      } finally {
        merged.dispose();
      }

      // 环境恢复后把 owner 修成合法证据 → 下一次预检收敛清空。
      final bytes = await readFileBytes(slot);
      await File(ownerOf(slot)).writeAsString(
        jsonEncode(SqliteTempInputOwnership(
          role: SqliteTempInputRole.mergeSource,
          slotPath: p.normalize(p.absolute(slot)),
          targetPath: p.normalize(p.absolute(p.join(dataPath, 'history.db'))),
          payloadSha256: sha256.convert(bytes).toString(),
        ).toJson()),
        flush: true,
      );
      final recovered = await UserDataTransfer.import(pkg);
      expect(recovered.ok, isTrue, reason: recovered.message);
      expectSlotFullyCleaned(slot);
    });

    test('预检 blocked：owner 内容非法时保守硬失败，绝不绕行', () async {
      final original = buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
        db.execute("INSERT INTO history VALUES ('t1','旧')");
      });
      await File(p.join(dataPath, 'history.db')).writeAsBytes(original);
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.mergeSource,
        p.join(dataPath, 'history.db'),
      );
      // 可读但非法：这是"明确的坏证据"，不是 IO 故障。
      await File(ownerOf(slot)).writeAsString('{}', flush: true);
      await File(slot).writeAsBytes(<int>[9, 9, 9]);

      final pkg = p.join(workspace.path, 'owner_invalid.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'history.db': buildDb((db) {
          db.execute(
              'CREATE TABLE history (target text primary key, title text)');
          db.execute("INSERT INTO history VALUES ('t2','包')");
        }),
      }));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse, reason: '证据明确不可信时必须硬失败，不能绕过固定槽假装成功');
      expect(await readFileBytes(slot), <int>[9, 9, 9], reason: '外来/坏证据一律不删');
      expect(File(ownerOf(slot)).existsSync(), isTrue);
      // 目标库未被改写：业务确实没有发生。
      final untouched =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        expect(
            untouched.select('SELECT count(*) AS c FROM history').single['c'],
            1);
      } finally {
        untouched.dispose();
      }
    });

    // ── MUST-2：并发导入必须在固定槽互斥内 ────────────────────────────────
    //
    // 两个导入并发时，A 的预检可能落在 B 的"owner 已发布、payload 未 rename"
    // 窗口：A 看到合法 owner + 无 payload → 判定可回收 → 删掉 B 的证据 → B 的
    // rename 失败、留下无 owner 的永久 blocked 槽。这是结构性的，只能靠互斥排除。

    test('并发：一个导入卡在发布窗口时，另一个不能删它未发布的证据', () async {
      await File(p.join(dataPath, 'history.db')).writeAsBytes(buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
      }));
      final pkgA = p.join(workspace.path, 'concurrent_a.picadata');
      await File(pkgA).writeAsBytes(buildPackage(extraFiles: {
        'history.db': buildDb((db) {
          db.execute(
              'CREATE TABLE history (target text primary key, title text)');
          db.execute("INSERT INTO history VALUES ('a','A')");
        }),
      }));
      final pkgB = p.join(workspace.path, 'concurrent_b.picadata');
      await File(pkgB).writeAsBytes(buildPackage(extraFiles: {
        'history.db': buildDb((db) {
          db.execute(
              'CREATE TABLE history (target text primary key, title text)');
          db.execute("INSERT INTO history VALUES ('b','B')");
        }),
      }));

      // 真实 barrier：让 A 停在"payload `.wip` 已写满、正要 flush"这个窗口——
      // 此刻预检会把它判成"只剩本层 scratch"（可回收）。若没有互斥，B 的预检
      // 就会删掉 A 的 `.wip`，A 随后的 rename 直接失败。
      final entered = Completer<void>();
      final release = Completer<void>();
      var armed = true;
      UserDataTransfer.debugSqliteIoHook = (path, point) async {
        if (!armed || point != 'beforeFlush') return;
        // 只卡 payload 的 scratch，不卡 owner 的 scratch。
        if (!path.endsWith(kSqliteTempInputScratchSuffix)) return;
        if (path.contains(kSqliteTempInputOwnerSuffix)) return;
        armed = false;
        entered.complete();
        await release.future;
      };

      final futureA = UserDataTransfer.import(pkgA);
      await entered.future;

      final slot = sqliteTempInputPath(
        SqliteTempInputRole.mergeSource,
        p.join(dataPath, 'history.db'),
      );
      final scratch = '$slot$kSqliteTempInputScratchSuffix';
      expect(File(scratch).existsSync(), isTrue,
          reason: 'A 已经把 `.wip` 落盘，正处于可被误判为残留的窗口');

      // A 此刻正持锁：B 必须等待，而不是进来把 A 的 `.wip` 当残留删掉。
      final futureB = UserDataTransfer.import(pkgB);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(File(scratch).existsSync(), isTrue,
          reason: 'B 不得在 A 的写入窗口内删掉 A 的 scratch');

      release.complete();
      final results = await Future.wait(<Future<UserDataTransferResult>>[
        futureA,
        futureB,
      ]);
      for (final result in results) {
        expect(result.ok, isTrue, reason: '并发导入都不能因为对方而失败：${result.message}');
      }
      expectSlotFullyCleaned(slot);

      final merged =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        final targets = merged
            .select("SELECT target FROM history ORDER BY target")
            .map((row) => row['target'] as String)
            .toList();
        expect(targets, <String>['a', 'b'], reason: '两个包的业务都必须真实落地且不互相破坏');
      } finally {
        merged.dispose();
      }
    });

    // ── nonce 旁路自身的写入失败：不得顺手删掉固定槽残留 ──────────────────
    //
    // `_writeNonceSqliteInput` 可能因 ENOSPC/AV/权限/路径失败。此时赋值不会发生，
    // 若 finally 用的是"先塞固定槽路径占位"的变量，就会把刚判定为 unreadable、
    // 本该原样保留的残留删掉 —— 既失败又丢证据。这里用真实 IO 故障点验证。

    test('nonce 写失败：固定槽与 owner 字节原样保留，下一次可重试成功', () async {
      await File(p.join(dataPath, 'history.db')).writeAsBytes(buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
        db.execute("INSERT INTO history VALUES ('t1','旧')");
      }));
      final slot = sqliteTempInputPath(
        SqliteTempInputRole.mergeSource,
        p.join(dataPath, 'history.db'),
      );
      // 制造 unreadable：owner 是非 UTF-8 字节，探测会抛 FileSystemException。
      final ownerBytes = <int>[0xFF, 0xFE, 0xFD, 0x00, 0xC3];
      final slotBytes = <int>[7, 7, 7, 7];
      await File(ownerOf(slot)).writeAsBytes(ownerBytes);
      await File(slot).writeAsBytes(slotBytes);
      // 伴生文件也要一起验证"不被 finally 碰"。
      await File('$slot-wal').writeAsBytes(<int>[1, 2]);
      await File('$slot-journal').writeAsBytes(<int>[3, 4]);

      final pkg = p.join(workspace.path, 'nonce_write_fail.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'history.db': buildDb((db) {
          db.execute(
              'CREATE TABLE history (target text primary key, title text)');
          db.execute("INSERT INTO history VALUES ('t2','包')");
        }),
      }));

      var failNonce = true;
      UserDataTransfer.debugSqliteIoHook = (path, point) async {
        // nonce 文件的路径含本层保留前缀；在它 flush 前注入失败。
        if (failNonce &&
            point == 'beforeFlush' &&
            p.basename(path).startsWith('.picakeep_nonce_')) {
          throw FileSystemException('injected nonce write failure', path);
        }
      };

      final failed = await UserDataTransfer.import(pkg);
      expect(failed.ok, isFalse, reason: 'nonce 写不出来时业务确实没做成，必须如实失败');

      // 关键断言：unreadable 残留与伴生文件一个字节都不能少。
      expect(await readFileBytes(slot), slotBytes,
          reason: '固定槽残留必须原样保留，绝不能被 nonce 分支的 finally 删掉');
      expect(await readFileBytes(ownerOf(slot)), ownerBytes,
          reason: 'owner 证据同理');
      expect(await readFileBytes('$slot-wal'), <int>[1, 2]);
      expect(await readFileBytes('$slot-journal'), <int>[3, 4]);
      // 也不该留下半截 nonce 文件（写失败时 _writeScratch 会自己清理）。
      final stray = Directory(dataPath)
          .listSync()
          .whereType<File>()
          .where((f) => p.basename(f.path).startsWith('.picakeep_nonce_'))
          .toList();
      expect(stray, isEmpty, reason: '写失败的 nonce scratch 不应残留');

      // 解除故障后重试：这次 nonce 写得出来，业务必须真实完成。
      failNonce = false;
      final retried = await UserDataTransfer.import(pkg);
      expect(retried.ok, isTrue, reason: retried.message);
      // 固定槽仍是原来的 unreadable 残留（业务走 nonce 旁路完成）。
      expect(await readFileBytes(slot), slotBytes);
      expect(await readFileBytes(ownerOf(slot)), ownerBytes);
      final merged =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        expect(
            merged.select('SELECT count(*) AS c FROM history').single['c'], 2,
            reason: '重试那次必须真实合并出两行');
      } finally {
        merged.dispose();
      }
    });
  });

  // ── 单事务合并 ──────────────────────────────────────────────────────────

  group('单事务合并', () {
    test('主键冲突以包为准、本机独有保留', () async {
      await File(p.join(dataPath, 'history.db')).writeAsBytes(buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
        db.execute("INSERT INTO history VALUES ('t1','本地旧')");
        db.execute("INSERT INTO history VALUES ('t2','仅本地')");
      }));
      final pkg = p.join(workspace.path, 'merge.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'history.db': buildDb((db) {
          db.execute(
              'CREATE TABLE history (target text primary key, title text)');
          db.execute("INSERT INTO history VALUES ('t1','导入新')");
          db.execute("INSERT INTO history VALUES ('t3','仅导入')");
        }),
      }));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      final db =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        final map = <String, String>{
          for (final row in db.select('select target, title from history'))
            row['target'] as String: row['title'] as String,
        };
        expect(map['t1'], '导入新');
        expect(map['t2'], '仅本地');
        expect(map['t3'], '仅导入');
      } finally {
        db.dispose();
      }
    });

    test('中途失败整包回滚，不留"一半的表"', () async {
      final targetPath = p.join(workspace.path, 'rollback.db');
      File(targetPath).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE a (id int primary key, v text '
            'CHECK (length(v) > 0))');
        db.execute("INSERT INTO a VALUES (1,'本地')");
      }));
      final bytes = buildDb((db) {
        // b 先被创建并搬运；随后 a 的空值触发目标 CHECK，使两表一起回滚。
        db.execute('CREATE TABLE b (id int primary key, v text)');
        db.execute("INSERT INTO b VALUES (1,'包里')");
        db.execute('CREATE TABLE a (id int primary key, v text)');
        db.execute("INSERT INTO a VALUES (1,'')");
      });

      await expectLater(
        mergeSqliteDatabases(targetPath: targetPath, sourceBytes: bytes),
        throwsA(isA<UserDataSqliteException>()),
      );

      final db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
      try {
        expect(db.select('select v from a where id = 1').first['v'], '本地',
            reason: '第一张表的修改必须随第二张表失败一起回滚');
        expect(
          db
              .select("select name from sqlite_master where type='table'")
              .map((r) => r['name']),
          isNot(contains('b')),
        );
      } finally {
        db.dispose();
      }
    });

    test('重复合并同一份包结果相同（幂等）', () async {
      final targetPath = p.join(workspace.path, 'idem.db');
      File(targetPath).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE "夹"(target text, type int, name text, '
            'primary key (target, type))');
        db.execute("INSERT INTO \"夹\" VALUES ('c0',0,'本机')");
      }));
      final bytes = buildDb((db) {
        db.execute('CREATE TABLE "夹"(target text, type int, name text, '
            'primary key (target, type))');
        db.execute("INSERT INTO \"夹\" VALUES ('c1',0,'从包来')");
      });

      List<(String, int, String)> snapshot() {
        final db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
        try {
          return db
              .select('select target, type, name from "夹" order by target')
              .map((r) => (
                    r['target'] as String,
                    r['type'] as int,
                    r['name'] as String
                  ))
              .toList();
        } finally {
          db.dispose();
        }
      }

      await mergeSqliteDatabases(targetPath: targetPath, sourceBytes: bytes);
      final first = snapshot();
      await mergeSqliteDatabases(targetPath: targetPath, sourceBytes: bytes);
      expect(snapshot(), first);
      expect(first.length, 2);
    });

    test('表与列标识符逐字保留，空白夹及索引独立合并', () async {
      final targetPath = p.join(workspace.path, 'literal_identifiers.db');
      await File(targetPath).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE "百合" (id integer primary key, value text)');
        db.execute("INSERT INTO \"百合\" VALUES (1, 'plain')");
      }));
      final source = buildDb((db) {
        db.execute(
            'CREATE TABLE " 百合 " (id integer primary key, " value " text)');
        db.execute("INSERT INTO \" 百合 \" VALUES (2, 'spaced')");
        db.execute('CREATE INDEX " 空白索引 " ON " 百合 " (" value ")');
      });
      await mergeSqliteDatabases(
          targetPath: targetPath, sourceBytes: source, batchSize: 1);
      final db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
      try {
        expect(db.select('SELECT value FROM "百合"').single['value'], 'plain');
        expect(db.select('SELECT " value " FROM " 百合 "').single[' value '],
            'spaced');
        expect(
            db
                .select("SELECT name FROM sqlite_master WHERE type='index'")
                .map((row) => row['name']),
            contains(' 空白索引 '));
      } finally {
        db.dispose();
      }
    });

    test('WITHOUT ROWID 表与索引补建', () async {
      final targetPath = p.join(workspace.path, 'misc.db');
      File(targetPath).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE existing (id int primary key, v text)');
      }));
      final bytes = buildDb((db) {
        db.execute(
            'CREATE TABLE wr (k text primary key, v text) WITHOUT ROWID');
        db.execute("INSERT INTO wr VALUES ('a','1'),('b','2')");
        db.execute('CREATE TABLE fresh (id int primary key, v text)');
        db.execute('CREATE INDEX fresh_v ON fresh (v)');
        db.execute('CREATE TABLE existing (id int primary key, v text)');
        db.execute('CREATE INDEX existing_v ON existing (v)');
      });
      await mergeSqliteDatabases(targetPath: targetPath, sourceBytes: bytes);

      final db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
      try {
        expect(db.select('select count(*) c from wr').first['c'], 2);
        final indexes = db
            .select("select name from sqlite_master where type='index'")
            .map((r) => r['name'])
            .toList();
        expect(indexes, contains('fresh_v'));
        expect(indexes, isNot(contains('existing_v')));
      } finally {
        db.dispose();
      }
    });

    test('rowid 全范围分批合并，失败整包回滚后可重试', () async {
      final targetPath = p.join(workspace.path, 'rowid_edges.db');
      File(targetPath).writeAsBytes(buildDb((db) {
        db.execute('CREATE TABLE records (id integer primary key, value text)');
        db.execute("INSERT INTO records VALUES (7, 'local')");
      }));
      final edgeRows = <int>[-9223372036854775808, -2, 0, 1];
      final bytes = buildDb((db) {
        db.execute('CREATE TABLE records (id integer primary key, value text)');
        for (final rowid in edgeRows) {
          db.execute('INSERT INTO records VALUES (?, ?)',
              <Object?>[rowid, 'package:$rowid']);
        }
      });
      List<int> readIds() {
        final db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
        try {
          return db
              .select('SELECT id FROM records ORDER BY id')
              .map((row) => row['id'] as int)
              .toList();
        } finally {
          db.dispose();
        }
      }

      await expectLater(
        mergeSqliteDatabases(
          targetPath: targetPath,
          sourceBytes: bytes,
          batchSize: 1,
          onProgress: (copied, table) {
            if (copied == 2) {
              throw StateError('interrupt after negative rowids');
            }
          },
        ),
        throwsA(isA<StateError>()),
      );
      expect(readIds(), <int>[7], reason: '批次异常必须回滚之前搬入的负 rowid');

      await mergeSqliteDatabases(
        targetPath: targetPath,
        sourceBytes: bytes,
        batchSize: 1,
      );
      expect(readIds(), <int>[-9223372036854775808, -2, 0, 1, 7]);
      await mergeSqliteDatabases(
        targetPath: targetPath,
        sourceBytes: bytes,
        batchSize: 1,
      );
      expect(readIds(), <int>[-9223372036854775808, -2, 0, 1, 7],
          reason: '同输入重试必须幂等且保留本机行');
    });

    test('分批搬运时进度随行数推进', () async {
      final targetPath = p.join(workspace.path, 'batch.db');
      final bytes = buildDb((db) {
        db.execute('CREATE TABLE big (id int primary key, v text)');
        for (var i = 0; i < 25; i++) {
          db.execute("INSERT INTO big VALUES (?, 'v$i')", <Object?>[i]);
        }
      });
      final progress = <int>[];
      await mergeSqliteDatabases(
        targetPath: targetPath,
        sourceBytes: bytes,
        batchSize: 10,
        onProgress: (rows, table) => progress.add(rows),
      );
      expect(progress.length, greaterThanOrEqualTo(3));
      expect(progress, orderedEquals(List<int>.from(progress)..sort()));
      final db = sqlite3.open(targetPath, mode: OpenMode.readOnly);
      try {
        expect(db.select('select count(*) c from big').first['c'], 25);
      } finally {
        db.dispose();
      }
    });
  });

  // ── 导出 ────────────────────────────────────────────────────────────────

  test('查询收藏和屏蔽词备份导入后重读且不覆盖既有查询', () async {
    final displaySettings = currentLayoutDefaults();
    displaySettings[favoriteQueryDisplayOrderSettingIndex] =
        FavoriteQueryDisplayOrder.sourceTypeContent.value;
    await writeFile('settings', displaySettings);
    await QueryCollections.addFavorite('EHentai', 'artist:"sample:full color"',
        metadata: const FavoriteQueryMetadata(
            kind: FavoriteQueryKind.author,
            content: 'sample:full color',
            namespace: 'artist'));
    await QueryCollections.addBlocking('CaseSensitive');
    final out = p.join(workspace.path, 'queries.picadata');
    expect((await UserDataTransfer.export(outFile: out)).ok, isTrue);
    SharedPreferences.setMockInitialValues({
      'favoriteTags': ['unknown:kept'],
      'blockingKeyword': ['existing']
    });
    appdata.favoriteTags = {'unknown:kept'};
    appdata.blockingKeyword = ['existing'];
    expect((await UserDataTransfer.import(out)).ok, isTrue);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    expect(prefs.getStringList('favoriteTags'),
        ['unknown:kept', 'ehentai:artist:"sample:full color"']);
    expect(
        prefs.getStringList('blockingKeyword'), ['existing', 'CaseSensitive']);
    expect(appdata.favoriteTags, prefs.getStringList('favoriteTags')!.toSet());
    expect(
        QueryCollections.metadataFor('ehentai', 'artist:"sample:full color"')!
            .kind,
        FavoriteQueryKind.author);
    final restored = Appdata();
    await restored.readSettings(prefs);
    expect(FavoriteQueryDisplayOrder.fromSettings(restored.settings),
        FavoriteQueryDisplayOrder.sourceTypeContent);
    await restored.readDeferredData();
    expect(restored.favoriteQueryMetadata.values.single.content,
        'sample:full color');
  });

  group('导出', () {
    group('备份凭据保护', () {
      const extension = 'settings_without_credentials.v2.json';

      for (final fault in ['缺标记', '标记不符', '版本不符', '前缀不符', '损坏', '缺扩展']) {
        test('扩展设置$fault 时只导入公共前缀', () async {
          final local = currentLayoutDefaults()
            ..[3] = '0'
            ..[aiApiKeySettingIndex] = 'local-synthetic-key'
            ..[aiBaseUrlSettingIndex] = 'https://local.invalid'
            ..[aiOcrConfigSettingIndex] = '{"apiKey":"local-ocr"}'
            ..[aiMaxToolRoundsSettingIndex] = '5';
          await writeFile('settings', local);
          await appdata.readSettings(await SharedPreferences.getInstance());
          final outgoing = currentLayoutDefaults()
            ..[3] = '1'
            ..[aiBaseUrlSettingIndex] = 'https://other.invalid'
            ..[aiMaxToolRoundsSettingIndex] = '20';
          final prefix = outgoing.take(95).toList();
          if (fault == '前缀不符') outgoing[3] = '0';
          if (fault == '版本不符') outgoing[226] = 'unknown';
          final file = p.join(workspace.path, 'partial.picadata');
          await File(file).writeAsBytes(buildPackage(
            settings: prefix,
            extraFiles: {
              if (fault != '缺标记')
                'ai_credentials_omitted.v1': utf8.encode(fault == '标记不符' ? '0' : '1'),
              if (fault != '缺扩展')
                extension: utf8.encode(fault == '损坏'
                    ? 'private-broken-value'
                    : jsonEncode(outgoing)),
            },
          ));
          final result = await UserDataTransfer.import(file);
          expect(result.ok, isTrue, reason: result.message);
          expect(result.warnings.join(), isNot(contains('private-broken-value')));
          if (fault != '缺扩展') {
            expect(result.warnings.join(), contains('仅恢复基础设置'));
          }
          for (final values in [readSettings(), appdata.settings]) {
            expect(values[3], '1');
            expect(values[aiBaseUrlSettingIndex], 'https://local.invalid');
            expect(values[aiApiKeySettingIndex], 'local-synthetic-key');
            expect(values[aiOcrConfigSettingIndex], '{"apiKey":"local-ocr"}');
            expect(values[aiMaxToolRoundsSettingIndex], '5');
          }
        });
      }

      test('导入去密钥备份时保留本机密钥及其对应地址', () async {
        final source = currentLayoutDefaults()
          ..[aiBaseUrlSettingIndex] = 'https://new.example'
          ..[aiApiKeySettingIndex] = 'private-source'
          ..[aiOcrConfigSettingIndex] =
              '{"baseUrl":"https://new.example/ocr","apiKey":"private-ocr"}'
          ..[aiMaxToolRoundsSettingIndex] = '20';
        await writeFile('settings', source);
        final out = p.join(workspace.path, 'transfer.picadata');
        final exported = await UserDataTransfer.export(outFile: out);
        expect(exported.ok, isTrue, reason: exported.message);

        final local = currentLayoutDefaults()
          ..[aiBaseUrlSettingIndex] = 'https://local.example'
          ..[aiApiKeySettingIndex] = 'local-key'
          ..[aiOcrConfigSettingIndex] =
              '{"baseUrl":"https://local.example/ocr","apiKey":"local-ocr"}'
          ..[aiMaxToolRoundsSettingIndex] = '5';
        await writeFile('settings', local);
        await appdata.readSettings(await SharedPreferences.getInstance());
        final result = await UserDataTransfer.import(out);
        expect(result.ok, isTrue, reason: result.message);
        for (final saved in [readSettings(), appdata.settings]) {
          expect(saved[aiBaseUrlSettingIndex], 'https://local.example');
          expect(saved[aiApiKeySettingIndex], 'local-key');
          expect(saved[aiOcrConfigSettingIndex], local[aiOcrConfigSettingIndex]);
          expect(saved[aiMaxToolRoundsSettingIndex], '20');
        }
      });

      for (final spec in [
        (185, '', 129, 144),
        (186, '', 129, 144),
        (227, 'a1', 129, 144),
        (227, '1', 175, 179),
        (231, '2', 175, 179),
        (232, '3', 175, 179),
        (233, '4', 175, 179),
      ]) {
        final (length, version, key, ocr) = spec;
        test('布局 $length/$version 只清除副本中的凭据', () async {
          final settings = List<String>.filled(length, '');
          if (version.isNotEmpty) settings[226] = version;
          settings[key] = 'private-ai-value';
          settings[key + 1] = '保留模型';
          settings[ocr] = jsonEncode({
            'apiKey': 'private-ocr-value',
            'authHeader': 'private-header',
            'extraBody': {'token': 'private-nested-token'},
            'enabled': true,
            'modelId': '保留识别模型',
            'baseUrl': 'https://example.org/ocr',
          });
          await writeFile('settings', settings);
          final original = File(p.join(dataPath, 'settings'));
          final before = await original.readAsBytes();
          final out = p.join(workspace.path, 'safe-$length-$version.picadata');
          final result = await UserDataTransfer.export(outFile: out);
          expect(result.ok, isTrue, reason: result.message);
          expect(await original.readAsBytes(), before);
          final entries = await _decode(out);
          expect(entries.containsKey('settings'), isFalse);
          expect(entries.containsKey('ai_credentials_omitted.v1'), isTrue);
          final legacy = utf8.decode(entries['appdata']!);
          expect(jsonDecode(legacy), settings.take(95).toList());
          expect(legacy, isNot(contains('private-')));
          final raw = utf8.decode(entries[extension]!);
          expect(raw, isNot(contains('private-')));
          final saved = jsonDecode(raw) as List;
          expect(saved, hasLength(length));
          if (version.isNotEmpty) expect(saved[226], version);
          expect(saved[key], isEmpty);
          expect(saved[key + 1], '保留模型');
          expect(jsonDecode(saved[ocr] as String), {
            'enabled': true,
            'modelId': '保留识别模型',
            'baseUrl': 'https://example.org/ocr',
          });
        });
      }

      test('带凭据的地址不进入备份', () async {
        final settings = currentLayoutDefaults()
          ..[174] = 'https://user:private-value@example.org'
          ..[179] = '{"baseUrl":"https://example.org/?key=private-query"}';
        await writeFile('settings', settings);
        final out = p.join(workspace.path, 'url.picadata');
        final result = await UserDataTransfer.export(outFile: out);
        expect(result.ok, isTrue, reason: result.message);
        final entries = await _decode(out);
        expect(utf8.decode(entries['appdata']!), isNot(contains('private-')));
        expect(utf8.decode(entries[extension]!), isNot(contains('private-')));
      });

      test('损坏的设置和未知版本不泄露原文，不覆盖现有备份', () async {
        final out = p.join(workspace.path, 'existing.picadata');
        await File(out).writeAsString('原备份');
        for (final value in <Object>[
          'private-broken-json',
          currentLayoutDefaults()..[226] = 'private-unknown-version',
          currentLayoutDefaults()..[179] = '{"apiKey":"private-truncated',
          currentLayoutDefaults()..[179] = '["private-array"]',
        ]) {
          await writeFile('settings', value);
          final result = await UserDataTransfer.export(outFile: out);
          expect(result.ok, isFalse);
          expect([result.message, ...result.details, ...result.warnings].join(),
              isNot(contains('private-')));
          expect(await File(out).readAsString(), '原备份');
        }
      });
    });

    test('settings 改名成 appdata（原项目才认）', () async {
      await writeFile('settings', ['1', 'dd', 'x']);
      final out = p.join(workspace.path, 'out.picadata');

      final result = await UserDataTransfer.export(outFile: out);

      expect(result.ok, isTrue, reason: result.message);
      final names = zipNames(await File(out).readAsBytes());
      expect(names, contains('appdata'));
      expect(names, isNot(contains('settings')));
      expect(names, isNot(contains('settings_without_credentials.v2.json')));
      final entries = await _decode(out);
      expect(jsonDecode(utf8.decode(entries['appdata']!)), ['1', 'dd', 'x']);
    });

    test('带上各源数据与独立 cookie 库，且不含下载与日志', () async {
      await writeFile('settings', ['1']);
      await writeFile('history.db', 'H');
      await writeFile('comic_source/jm.data', {'token': 'logged_in'});
      await writeFile('comic_source/eh_cookies.db', 'C');
      await writeFile('download/download.db', 'D');
      await writeFile('logs/run.txt', 'L');
      final out = p.join(workspace.path, 'out2.picadata');

      await UserDataTransfer.export(outFile: out);

      final names = zipNames(await File(out).readAsBytes());
      expect(names, contains('history.db'));
      expect(names, contains('comic_source/jm.data'));
      expect(names, contains('comic_source/eh_cookies.db'));
      expect(names.any((n) => n.contains('download.db')), isFalse);
      expect(names.any((n) => n.startsWith('logs/')), isFalse);
    });

    test('local_favorite.db 缺失时跳过且不写分组元数据', () async {
      await writeFile('settings', ['1']);
      final out = p.join(workspace.path, 'no_fav.picadata');
      final result = await UserDataTransfer.export(outFile: out);
      expect(result.ok, isTrue, reason: result.message);
      final names = zipNames(await File(out).readAsBytes());
      expect(names, isNot(contains('local_favorite.db')));
      expect(names, isNot(contains(kFavoriteGroupsPortableEntryName)));
    });
  });

  test(
      'source settings explicit imports round-trip new values and re-migrate legacy',
      () async {
    // 本机 / 导出包都必须是当前布局（227 + '1'）：旧长度盘会被先迁移，或导出时
    // 被协调器补齐成「227 + 空章」包（再导入会被判成未知布局拒绝）。
    final exported = currentLayoutDefaults();
    final config = ComicSourceSettings(defaultSearchSource: 'jm', enabled: {
      'ehentai': false
    }, pageOrder: {
      'favorites': ['jm', 'picacg']
    }, automaticCheckIn: {
      'jm': true
    });
    config.writeTo(exported);
    await writeFile('settings', exported);
    final package = p.join(workspace.path, 'roundtrip.picadata');
    expect((await UserDataTransfer.export(outFile: package)).ok, isTrue);
    await writeFile('settings', currentLayoutDefaults());
    expect((await UserDataTransfer.import(package)).ok, isTrue);
    var restored = ComicSourceSettings.fromSettings(readSettings());
    expect(restored.defaultSearchSource, 'jm');
    expect(restored.isEnabled('ehentai'), isFalse);
    expect(restored.automaticCheckIn['jm'], isTrue);
    // 226 是版本章：导入 patch 结构上永远不含它，round-trip 后必须保持 '1'
    // （旧用例用「超出数组长度的哨兵」验证同一意图，新布局里它就是 226）。
    expect(readSettings()[kSettingsLayoutVersionSlot],
        kCurrentSettingsLayoutVersion,
        reason: '版本章不得随导入改变');
    final legacy = List<String>.filled(95, '');
    legacy[82] = '111110';
    legacy[63] = 'picacg';
    final legacyPackage = p.join(workspace.path, 'legacy.picadata');
    await File(legacyPackage).writeAsBytes(buildPackage(settings: legacy));
    expect((await UserDataTransfer.import(legacyPackage)).ok, isTrue);
    restored = ComicSourceSettings.fromSettings(readSettings());
    expect(restored.defaultSearchSource, 'picacg');
    expect(restored.isEnabled('ehentai'), isTrue);
    expect(restored.isEnabled('nhentai'), isFalse);
    expect(restored.automaticCheckIn, isEmpty);
  });

  // ── 导入：settings ──────────────────────────────────────────────────────

  test(
      'same-version JM encoding round-trip restores mode while legacy import preserves it',
      () async {
    final current = currentLayoutDefaults();
    current[jmDownloadImageEncodingSettingIndex] =
        JmDownloadImageEncoding.legacyJpeg.value;
    await writeFile('settings', current);
    final pkg = p.join(workspace.path, 'jm-encoding.picadata');
    expect((await UserDataTransfer.export(outFile: pkg)).ok, isTrue);
    current[jmDownloadImageEncodingSettingIndex] =
        JmDownloadImageEncoding.losslessPng.value;
    await writeFile('settings', current);
    expect((await UserDataTransfer.import(pkg)).ok, isTrue);
    expect(readSettings()[jmDownloadImageEncodingSettingIndex],
        JmDownloadImageEncoding.legacyJpeg.value);
    // Explicit PNG must also survive a same-version restore.
    current[jmDownloadImageEncodingSettingIndex] =
        JmDownloadImageEncoding.losslessPng.value;
    await writeFile('settings', current);
    final pngPackage = p.join(workspace.path, 'jm-encoding-png.picadata');
    expect((await UserDataTransfer.export(outFile: pngPackage)).ok, isTrue);
    current[jmDownloadImageEncodingSettingIndex] =
        JmDownloadImageEncoding.legacyJpeg.value;
    await writeFile('settings', current);
    expect((await UserDataTransfer.import(pngPackage)).ok, isTrue);
    expect(readSettings()[jmDownloadImageEncodingSettingIndex],
        JmDownloadImageEncoding.losslessPng.value);
    // An older package without the slot cannot reset a valid saved choice.
    final shortPackage = p.join(workspace.path, 'jm-legacy.picadata');
    await File(shortPackage)
        .writeAsBytes(buildPackage(settings: List<String>.filled(95, '')));
    final targetPng = currentLayoutDefaults();
    targetPng[jmDownloadImageEncodingSettingIndex] =
        JmDownloadImageEncoding.losslessPng.value;
    await writeFile('settings', targetPng);
    expect((await UserDataTransfer.import(shortPackage)).ok, isTrue);
    expect(readSettings()[jmDownloadImageEncodingSettingIndex],
        JmDownloadImageEncoding.losslessPng.value);
    final targetJpeg = currentLayoutDefaults();
    targetJpeg[jmDownloadImageEncodingSettingIndex] =
        JmDownloadImageEncoding.legacyJpeg.value;
    await writeFile('settings', targetJpeg);
    expect((await UserDataTransfer.import(shortPackage)).ok, isTrue);
    expect(readSettings()[jmDownloadImageEncodingSettingIndex],
        JmDownloadImageEncoding.legacyJpeg.value);
  });

  test(
      'short legacy backup preserves missing source fields and later disabled sources',
      () async {
    // 本机当前布局夹具（227 + '1'）：旧长度盘会被先迁移，或导出时被补齐成
    // 「227 + 空章」包（再导入会被判成未知布局拒绝）。
    final current = currentLayoutDefaults();
    ComicSourceSettings(defaultSearchSource: 'jm', enabled: {
      'ehentai': false,
      'custom_sample': false,
      'pixiv': false
    }, pageOrder: {
      'favorites': ['jm', 'picacg'],
      'explore': ['jm/jm.home']
    }, pageVisibility: {
      'favorites/ehentai': false
    }, automaticCheckIn: {
      'jm': true
    }).writeTo(current);
    await writeFile('settings', current);
    final pkg = p.join(workspace.path, 'short.picadata');
    await File(pkg).writeAsBytes(buildPackage(settings: ['1', 'dd']));
    expect((await UserDataTransfer.import(pkg)).ok, isTrue);
    var restored = ComicSourceSettings.fromSettings(readSettings());
    expect(restored.defaultSearchSource, 'jm');
    expect(restored.isEnabled('ehentai'), isFalse);
    expect(restored.isEnabled('custom_sample'), isFalse);
    expect(restored.isEnabled('pixiv'), isFalse);
    expect(restored.pageOrder['favorites'], ['jm', 'picacg']);
    expect(restored.pageVisibility['favorites/ehentai'], isFalse);
    expect(restored.automaticCheckIn['jm'], isTrue);
    final full = List<String>.filled(95, '');
    full[82] = '111111';
    await File(pkg).writeAsBytes(buildPackage(settings: full));
    expect((await UserDataTransfer.import(pkg)).ok, isTrue);
    restored = ComicSourceSettings.fromSettings(readSettings());
    expect(restored.isEnabled('ehentai'), isTrue);
    expect(restored.isEnabled('custom_sample'), isFalse);
    expect(restored.isEnabled('pixiv'), isFalse);
  });

  group('导入 settings', () {
    test('只覆盖原项目含义一致的前 95 项，保留本应用新增项', () async {
      // 本机当前布局盘（227 + '1'）：95/100/120 都是导入不会触碰的高号槽。
      final current = currentLayoutDefaults()
        ..[95] = 'old'
        ..[100] = 'KEEP-101'
        ..[120] = 'KEEP-121';
      await writeFile('settings', current);

      final imported = List<String>.filled(95, 'new');
      final pkg = p.join(workspace.path, 's.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      final result = await UserDataTransfer.import(pkg);

      expect(result.ok, isTrue, reason: result.message);
      final settings = readSettings();
      expect(settings.length, kSettingsSlotCount);
      expect(settings[0], 'new');
      expect(settings[94], 'new');
      expect(settings[95], 'old');
      expect(settings[100], 'KEEP-101');
      expect(settings[120], 'KEEP-121');
    });

    test('包里有更多项时也只取前 95 项', () async {
      final local = currentLayoutDefaults()..[95] = 'old';
      await writeFile('settings', local);
      final imported = List<String>.generate(121, (i) => 'v$i');
      final pkg = p.join(workspace.path, 's2.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      await UserDataTransfer.import(pkg);

      final settings = readSettings();
      expect(settings[94], 'v94');
      expect(settings[95], 'old', reason: '第 96 项起应保持本应用原值');
    });

    test('旧 181 包：标签族经受保护提交恢复、AI 槽按旧索引归一化、非 AI 高号槽保本机',
        () async {
      // 本机：当前布局 233+'4'；标签族与 AI 普通槽写非默认合法值，非 AI 高号写哨兵。
      final current = currentLayoutDefaults()
        ..[aiPromptTemplatesSettingIndex] =
            '[{"name":"本机标签","prompt":"本机提示词"}]'
        ..[aiPromptTagsLongTermSettingIndex] = '0'
        ..[aiPromptTemplatesInitializedSettingIndex] = '1'
        ..[aiPromptTagDefaultsMigrationSettingIndex] = '1'
        ..[exploreCachePolicySettingIndex] = '2'
        ..[aiCapabilityReadAppLogsSettingIndex] = '1'
        ..[historyOpenModeSettingIndex] = '1'
        ..[jmRecombineMemorySettingIndex] =
            JmRecombineMemoryLimit.mib192.value
        ..[aiChineseReasoningSettingIndex] = '0'
        ..[aiProviderTemplateSettingIndex] = 'openai_compat'
        ..[aiBaseUrlSettingIndex] = 'https://local.example/v1'
        ..[aiApiKeySettingIndex] = 'local-api-key'
        ..[aiModelIdSettingIndex] = 'local-model'
        ..[aiModelParamsSettingIndex] = '{"temperature":0.9}'
        ..[aiOcrConfigSettingIndex] = '{"enabled":true,"apiKey":"local-ocr-key"}'
        ..[aiMaxToolRoundsSettingIndex] = '20'
        ..[aiIndexBarMaxTicksSettingIndex] = '24'
        ..[aiToolRunFoldSettingIndex] = '0'
        ..[aiCapabilityJsSourceSettingIndex] = '1'
        ..[aiJsSourceKeysSettingIndex] = '["custom_js_local"]'
        ..[aiAutoDownloadEnabledSettingIndex] = '1';
      await writeFile('settings', current);

      // 旧布局 181 项包：值写在旧索引位置，导入侧按真映射生成新布局视图。
      final imported = List<String>.filled(181, 'pkg');
      imported[121] = '1'; // 旧 121 → 新 161（能力：在线搜索）
      imported[122] = '1'; // 旧 122 → 新 162（能力：下载漫画）
      imported[127] = 'deepseek'; // 旧 127 → 新 173
      imported[128] = 'https://pkg.example/v1'; // 旧 128 → 新 174
      imported[129] = 'pkg-api-key'; // 旧 129 → 新 175
      imported[130] = 'pkg-model'; // 旧 130 → 新 176
      imported[131] = '{"temperature":0.3}'; // 旧 131 → 新 177
      imported[132] = '[{"name":"包内标签","prompt":"包内提示词"}]'; // 旧 132 → 新 180
      imported[136] = '1'; // 旧 136 → 新 181（长期生效）
      imported[137] = '0'; // 旧 137 → 新 182
      imported[138] = '12'; // 旧 138 → 新 184
      imported[142] = '8'; // 旧 142 → 新 186
      imported[143] = '1'; // 旧 143 → 新 178（视觉）
      imported[144] = '{"enabled":true,"type":"vision","baseUrl":"https://pkg-ocr",'
          '"apiKey":"pkg-ocr-key","modelId":"ocr-model"}'; // 旧 144 → 新 179
      imported[174] = '1'; // 旧 174 → 新 191
      imported[175] = '1'; // 旧 175 → 新 143（非白名单：保本机）
      imported[176] = '0'; // 旧 176 → 新 172（AI 槽：按包恢复）
      imported[178] = '0'; // 旧 178 → 新 140（非白名单：保本机）
      imported[179] = JmRecombineMemoryLimit.mib256.value; // 旧 179 → 新 131
      imported[180] = '1'; // 旧 180 → 新 183（迁移版本）
      final pkg = p.join(workspace.path, 'protected.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      final settings = readSettings();

      // 标签族：合法模板 → 四槽经 commitPromptTagPatch 按包恢复。
      expect(settings[aiPromptTemplatesSettingIndex],
          '[{"name":"包内标签","prompt":"包内提示词"}]');
      expect(settings[aiPromptTagsLongTermSettingIndex], '1');
      expect(settings[aiPromptTemplatesInitializedSettingIndex], '0');
      expect(settings[aiPromptTagDefaultsMigrationSettingIndex], '1');
      // AI 普通槽：可解析的按包归一化；非法值保留本机的规则见后续专项用例。
      expect(settings[aiProviderTemplateSettingIndex], 'deepseek');
      expect(settings[aiBaseUrlSettingIndex], 'https://pkg.example/v1');
      expect(settings[aiApiKeySettingIndex], 'pkg-api-key');
      expect(settings[aiModelIdSettingIndex], 'pkg-model');
      expect(settings[aiModelParamsSettingIndex], '{"temperature":0.3}');
      expect(settings[aiOcrConfigSettingIndex], contains('"apiKey":"pkg-ocr-key"'));
      expect(settings[aiMaxToolRoundsSettingIndex], '12');
      expect(settings[aiIndexBarMaxTicksSettingIndex], '8');
      expect(settings[aiCapabilitySearchOnlineSettingIndex], '1');
      expect(settings[aiCapabilityDownloadComicSettingIndex], '1');
      expect(settings[aiCapabilityReadAppLogsSettingIndex], '0',
          reason: '旧 176 → 新 172：包内旧值按包恢复');
      expect(settings[aiChineseReasoningSettingIndex], '1',
          reason: '旧 174 → 新 191：包内旧值按包恢复');
      // 旧包没有旧索引来源：192/193/194 必须保本机（不得冲成默认）。
      expect(settings[aiToolRunFoldSettingIndex], '0');
      expect(settings[aiCapabilityJsSourceSettingIndex], '1');
      expect(settings[aiJsSourceKeysSettingIndex], '["custom_js_local"]');
      // 非 AI 高号槽保持本机。
      expect(settings[exploreCachePolicySettingIndex], '2');
      expect(settings[historyOpenModeSettingIndex], '1');
      expect(settings[jmRecombineMemorySettingIndex],
          JmRecombineMemoryLimit.mib192.value);
      // 前缀仍按包覆盖。
      expect(settings[0], 'pkg');
      // details：AI 已恢复 + API Key 敏感提醒。
      expect(result.details.any((line) => line.contains('AI 设置：从包恢复 32 项')),
          isTrue,
          reason: 'AI 恢复项数 = 28 个普通 AI 槽 + 4 个标签族槽：${result.details}');
      expect(
          result.details.any((line) =>
              line.contains('API Key') && line.contains('妥善保管数据包')),
          isTrue);
    });

    test('旧包没有白名单 191（旧 174）时保留本机值', () async {
      final current = currentLayoutDefaults()
        ..[aiChineseReasoningSettingIndex] = '1';
      await writeFile('settings', current);
      final pkg = p.join(workspace.path, 'no174.picadata');
      await File(pkg)
          .writeAsBytes(buildPackage(settings: List<String>.filled(95, 'pkg')));
      expect((await UserDataTransfer.import(pkg)).ok, isTrue);
      expect(readSettings()[aiChineseReasoningSettingIndex], '1');
    });

    test('包内白名单 191（旧 174）为非法值时归一化而不是照抄', () async {
      await writeFile('settings', currentLayoutDefaults());
      // 旧布局 181 项包：旧 174 → 新 191。
      final imported = List<String>.filled(181, '');
      imported[174] = 'not-a-bool';
      final pkg = p.join(workspace.path, 'bad174.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));
      expect((await UserDataTransfer.import(pkg)).ok, isTrue);
      expect(readSettings()[aiChineseReasoningSettingIndex],
          normalizeAiChineseReasoningEnabled('not-a-bool'));
    });

    test('导入设置走真实 appdata.settingsCommit + commitPromptTagPatch：前缀覆盖、'
        '标签族与 AI 槽恢复、非 AI 高号槽保本机', () async {
      final local = currentLayoutDefaults()
        ..[aiPromptTemplatesSettingIndex] =
            '[{"name":"本机标签","prompt":"本机提示词"}]'
        ..[aiPromptTemplatesInitializedSettingIndex] = '1'
        ..[aiPromptTagDefaultsMigrationSettingIndex] = '1'
        ..[exploreCachePolicySettingIndex] = '2'
        ..[aiCapabilityReadAppLogsSettingIndex] = '1'
        ..[aiChineseReasoningSettingIndex] = '0'
        ..[aiProviderTemplateSettingIndex] = 'openai_compat'
        ..[aiBaseUrlSettingIndex] = 'https://local.example/v1'
        ..[aiApiKeySettingIndex] = 'local-api-key'
        ..[aiModelIdSettingIndex] = 'local-model';
      await writeFile('settings', local);
      // 真实协调器：冷读基线要与盘面一致，否则它会按"本次改动"重写整份数组。
      await appdata.readSettings(await SharedPreferences.getInstance());
      expect(appdata.settings[aiPromptTemplatesSettingIndex],
          local[aiPromptTemplatesSettingIndex],
          reason: '前置：live 已是本机标签模板');

      // 旧布局 181 项包：旧 127..132/136..144/174..180 由真映射落到新布局。
      final imported = List<String>.filled(181, 'pkg');
      imported[127] = 'deepseek';
      imported[128] = 'https://pkg.example/v1';
      imported[129] = 'pkg-api-key';
      imported[130] = 'pkg-model';
      imported[132] = '[{"name":"包内标签","prompt":"包内提示词"}]';
      imported[136] = '1';
      imported[137] = '0';
      imported[174] = '1';
      imported[176] = '0';
      imported[175] = '1';
      imported[178] = '0';
      imported[179] = JmRecombineMemoryLimit.mib256.value;
      imported[180] = '1';
      final pkg = p.join(workspace.path, 'protected.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      // 盘面权威与 live 都必须是新值：普通 patch + 受保护标签族提交都发布成功。
      for (final source in <List<String>>[readSettings(), appdata.settings]) {
        expect(source[aiPromptTemplatesSettingIndex],
            '[{"name":"包内标签","prompt":"包内提示词"}]');
        expect(source[aiPromptTagsLongTermSettingIndex], '1');
        expect(source[aiPromptTemplatesInitializedSettingIndex], '0');
        expect(source[aiPromptTagDefaultsMigrationSettingIndex], '1');
        expect(source[aiProviderTemplateSettingIndex], 'deepseek');
        expect(source[aiBaseUrlSettingIndex], 'https://pkg.example/v1');
        expect(source[aiApiKeySettingIndex], 'pkg-api-key');
        expect(source[aiModelIdSettingIndex], 'pkg-model');
        expect(source[aiChineseReasoningSettingIndex], '1');
        expect(source[aiCapabilityReadAppLogsSettingIndex], '0');
        // 非 AI 高号槽保本机。
        expect(source[exploreCachePolicySettingIndex], '2');
        // 前缀按包覆盖。
        expect(source[0], 'pkg');
        // 新 221（旧 171）不是 raw 导入：它必须是合法的派生 JSON。
        expect(source[comicSourceSettingsIndex], isNotEmpty);
        expect(() => jsonDecode(source[comicSourceSettingsIndex]),
            returnsNormally);
      }
    });

    test('旧短包（2 项）对 63/67/68/77/82/95 全无权威，全部保本机', () async {
      // 本机：当前布局 227 项，221（旧 171）写入完整来源配置。
      final local = currentLayoutDefaults();
      ComicSourceSettings(
        defaultSearchSource: 'jm',
        enabled: {'ehentai': false, 'custom_sample': false, 'pixiv': false},
        pageOrder: {
          'favorites': ['jm', 'picacg'],
        },
        pageVisibility: {'favorites/ehentai': false},
        automaticCheckIn: {'jm': true},
      ).writeTo(local);
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      final pkg = p.join(workspace.path, 'legacy_short.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: ['1', 'dd']));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      final restored = ComicSourceSettings.fromSettings(readSettings());
      expect(restored.isEnabled('ehentai'), isFalse, reason: '缺 82 保本机');
      expect(restored.defaultSearchSource, 'jm', reason: '缺 63 保本机');
      expect(restored.pageOrder['favorites'], ['jm', 'picacg'],
          reason: '缺 68 保本机');
      expect(restored.pageVisibility['favorites/ehentai'], isFalse);
      expect(restored.automaticCheckIn['jm'], isTrue, reason: '不足 95 保本机');
      expect(restored.isEnabled('custom_sample'), isFalse);
      expect(restored.isEnabled('pixiv'), isFalse);
    });

    test('完整旧包（95 项）：前缀有权威，后来源仍保本机', () async {
      // 本机：当前布局 227 项，221（旧 171）写入完整来源配置。
      final local = currentLayoutDefaults();
      ComicSourceSettings(
        defaultSearchSource: 'jm',
        // 后来源（不在 82 位掩码的 4 个有效位里）显式设为 false：若旧包导入
        // 真的会重写它们，这里就会变回 true；反之保持 false 才有鉴别力。
        enabled: {'custom_sample': false, 'pixiv': false},
        pageOrder: {
          'favorites': ['jm', 'picacg'],
        },
        automaticCheckIn: {'jm': true},
      ).writeTo(local);
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      // 前置：本机排序确实非空，否则"被包清除"这条断言没有鉴别力。
      final before = ComicSourceSettings.fromSettings(local);
      expect(before.pageOrder['favorites'], ['jm', 'picacg'],
          reason: '前置条件：本机原排序必须是非空的两个来源');

      final legacy = List<String>.filled(95, '');
      legacy[82] = '111110'; // Eh 开、NH 关
      legacy[63] = 'picacg';
      final pkg = p.join(workspace.path, 'legacy_95.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: legacy));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      final restored = ComicSourceSettings.fromSettings(readSettings());
      expect(restored.isEnabled('ehentai'), isTrue, reason: '82 以包为准');
      expect(restored.isEnabled('nhentai'), isFalse);
      expect(restored.defaultSearchSource, 'picacg', reason: '63 以包为准');
      // 后来源（不在 82 的 4 个有效位内）保持本机 false，不被旧包改写；
      // 而 82 覆盖的 ehentai/nhentai 确实按包变了 —— 两者对照才说明"只有包内
      // 权威位被写"。
      expect(restored.isEnabled('custom_sample'), isFalse);
      expect(restored.isEnabled('pixiv'), isFalse);
      // 完整旧包对 67/68/77 与 automaticCheckIn 仍有权威。
      //
      // `fromSettings` 的 else 分支对 `category`/`favorites` **每项都构造 key**
      // （`read(68).split(',').where(...).toList()`），所以 95 项包里 68 为空串时
      // 得到的是"**有 key、空 list**"，而不是缺 key。原来的 `isNull` 断言把
      // "缺 key" 和 "空 list" 混为一谈，是 representation 错误。
      final favoritesOrder = restored.pageOrder['favorites'];
      expect(favoritesOrder, isNotNull,
          reason: 'else 分支必然构造 category/favorites 两个 key，空 legacy 不等于缺 key');
      expect(favoritesOrder, isEmpty,
          reason: '95 项包对 68 有权威，本机原来的 [jm, picacg] 排序必须被清空');
      expect(restored.automaticCheckIn, isEmpty);
    });

    test('现代长包：包内旧 171 参与解析，旧 172/173/174 raw 值生效', () async {
      final local = currentLayoutDefaults();
      local[jmDownloadImageEncodingSettingIndex] =
          JmDownloadImageEncoding.legacyJpeg.value;
      local[favoriteQueryDisplayOrderSettingIndex] =
          FavoriteQueryDisplayOrder.typeContentSource.value;
      local[aiChineseReasoningSettingIndex] = '0';
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      // 旧布局 181 项长包：旧 171 是漫画源派生槽（真映射 → 新 221），旧
      // 172/173/174 映射到新 108/137/191。旧索引用反向表取，不在夹具里手写
      // 第二份映射真相。
      final legacyComicSourceSlot =
          oldIndexOfNewSettingSlot(comicSourceSettingsIndex)!;
      expect(legacyComicSourceSlot, 171);
      final package = List<String>.filled(181, '');
      package[legacyComicSourceSlot] = ComicSourceSettings(
        defaultSearchSource: 'jm',
        enabled: {'ehentai': false},
        pageOrder: {
          'favorites': ['jm', 'ehentai'],
        },
        automaticCheckIn: {'jm': true},
      ).encode();
      package[172] = JmDownloadImageEncoding.losslessPng.value;
      package[173] = FavoriteQueryDisplayOrder.sourceTypeContent.value;
      package[174] = '1';
      final pkg = p.join(workspace.path, 'modern_long.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: package));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      final settings = readSettings();
      final restored = ComicSourceSettings.fromSettings(settings);
      expect(restored.defaultSearchSource, 'jm');
      expect(restored.isEnabled('ehentai'), isFalse);
      expect(restored.pageOrder['favorites'], ['jm', 'ehentai']);
      expect(restored.automaticCheckIn['jm'], isTrue);
      expect(settings[jmDownloadImageEncodingSettingIndex],
          JmDownloadImageEncoding.losslessPng.value);
      expect(settings[favoriteQueryDisplayOrderSettingIndex],
          FavoriteQueryDisplayOrder.sourceTypeContent.value);
      expect(settings[aiChineseReasoningSettingIndex], '1');
    });

    test('数组格式包：22/13/90/91 保留本机，其它前缀照常覆盖', () async {
      // 本机：当前布局 227 + '1'（旧长度的本机盘会先被迁移，断言对象变成迁移产物）。
      final local = currentLayoutDefaults()
        ..[0] = 'local-0'
        ..[downloadDirectorySettingIndex] = '/local/download'
        ..[requireAuthOnResumeSettingIndex] = '0'
        ..[originalDownloadDirSettingIndex] = '/local/original'
        ..[localComicPathsSettingIndex] = '["/local/comics"]';
      await writeFile('settings', local);
      // 真实协调器：冷读基线要与盘面一致，否则它会按"本次改动"重写整份数组。
      await appdata.readSettings(await SharedPreferences.getInstance());

      final imported = List<String>.filled(95, 'pkg');
      imported[0] = 'pkg-0';
      imported[downloadDirectorySettingIndex] = '/backup/download';
      imported[requireAuthOnResumeSettingIndex] = '1';
      imported[originalDownloadDirSettingIndex] = '';
      imported[localComicPathsSettingIndex] = '[]';
      final pkg = p.join(workspace.path, 'array_protected.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      final settings = readSettings();
      // 其它前缀照常按包覆盖 —— 证明不是整体跳过。
      expect(settings[0], 'pkg-0');
      expect(settings[5], 'pkg');
      // 受保护槽保留本机值（对齐原项目 readDataFromJson 的"还原本机值"动作）。
      expect(settings[downloadDirectorySettingIndex], '/local/download');
      expect(settings[requireAuthOnResumeSettingIndex], '0');
      expect(settings[originalDownloadDirSettingIndex], '/local/original',
          reason: '90 原应用下载目录：包内旧空值不得覆盖本机选择');
      expect(decodeLocalComicPathList(settings[localComicPathsSettingIndex]),
          ['/local/comics'],
          reason: '91 本地漫画路径列表：导入只合并数据，不接管本机扫描路径');
      // 数组分支文案仍以原文开头，并明确提示受保护槽保本机。
      expect(result.details.any((line) => line.contains('设置（覆盖前')), isTrue);
      expect(
          result.details.any((line) =>
              line.contains('下载目录、原应用下载目录、本地漫画路径与强制登录保留本机值')),
          isTrue);
    });

    test('导入后冷启动重读：22/90/91 仍是本机值，146 未被导入', () async {
      // 本机：当前布局 227 + '1'；146 是新布局的 Pixiv 下载目录槽（旧 152）。
      final local = currentLayoutDefaults()
        ..[downloadDirectorySettingIndex] = '/local/download'
        ..[originalDownloadDirSettingIndex] = '/local/original'
        ..[localComicPathsSettingIndex] = '["/local/comics"]'
        ..[pixivDownloadDirSettingIndex] = '/local/pixiv';
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      // 95 项包放不下高号白名单槽：结构上 146 不会被导入。
      final imported = List<String>.filled(95, 'pkg');
      imported[downloadDirectorySettingIndex] = '/backup/download';
      imported[originalDownloadDirSettingIndex] = '';
      imported[localComicPathsSettingIndex] = '[]';
      final pkg = p.join(workspace.path, 'cold_reload.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: imported));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      // ① 直接读盘：22/90/91 保持本机，152 也没被写。
      final settings = readSettings();
      expect(settings[downloadDirectorySettingIndex], '/local/download');
      expect(settings[originalDownloadDirSettingIndex], '/local/original');
      expect(decodeLocalComicPathList(settings[localComicPathsSettingIndex]),
          ['/local/comics']);
      expect(settings[pixivDownloadDirSettingIndex], '/local/pixiv');

      // ② 模拟进程冷启动：丢掉协调器的队列/基线记忆，再从盘面重读。
      //    只断言内存不算过 —— 冷读以盘面为准（base.dart 的 readSettings）。
      SettingsCommitCoordinator.debugResetAllPathState();
      await appdata.readSettings(await SharedPreferences.getInstance());
      expect(appdata.settings[downloadDirectorySettingIndex],
          '/local/download');
      expect(
          appdata.settings[originalDownloadDirSettingIndex], '/local/original');
      expect(
          decodeLocalComicPathList(
              appdata.settings[localComicPathsSettingIndex]),
          ['/local/comics']);
      expect(appdata.settings[pixivDownloadDirSettingIndex], '/local/pixiv');

      // 负向锁：146 由 ">前 95 项" 的结构保证不导入，不得再被塞进白名单/保护集合。
      expect(
          kUserDataImportableHighSettings
              .containsKey(pixivDownloadDirSettingIndex),
          isFalse,
          reason: '146 不在导入前缀内，收进白名单会变成"导入可写"');
      expect(
          kUserDataImportProtectedSettings
              .containsKey(pixivDownloadDirSettingIndex),
          isFalse,
          reason: '146 结构上不导入，加入保护集合只是计数噪音');
    });

    test('短包（2 项）不含 90/91：导入后 22/90/91 保持本机', () async {
      final local = currentLayoutDefaults()
        ..[downloadDirectorySettingIndex] = '/local/download'
        ..[originalDownloadDirSettingIndex] = '/local/original'
        ..[localComicPathsSettingIndex] = '["/local/comics"]';
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      final pkg = p.join(workspace.path, 'short_paths.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: ['1', 'dd']));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      // 包内根本没有这些下标：保护逻辑不得顺手把缺失槽写成默认值。
      final settings = readSettings();
      expect(settings[downloadDirectorySettingIndex], '/local/download');
      expect(settings[originalDownloadDirSettingIndex], '/local/original');
      expect(decodeLocalComicPathList(settings[localComicPathsSettingIndex]),
          ['/local/comics']);
    });
  });

  // ── 导入：原项目对象格式 appdata ─────────────────────────────────────────
  //
  // 原项目 PicaComic 导出的 `appdata` 是对象
  // `{settings, firstUse, blockingKeywords, favoriteTags}`（上游
  // `PicaComic/lib/base.dart:243-248`）。产品决策：设置不导入（两边槽位含义
  // 不完全对应），屏蔽词与收藏标签并入 QueryCollections。

  group('导入原项目对象格式 appdata', () {
    test('对象格式包：跳过设置，屏蔽词与收藏标签并入 QueryCollections', () async {
      final local = List<String>.filled(121, 'local');
      local[0] = 'local-0';
      local[downloadDirectorySettingIndex] = '/local/download';
      local[requireAuthOnResumeSettingIndex] = '0';
      await writeFile('settings', local);

      final packageSettings = List<String>.filled(95, 'pkg');
      packageSettings[downloadDirectorySettingIndex] = '/backup/download';
      packageSettings[requireAuthOnResumeSettingIndex] = '1';
      final pkg = p.join(workspace.path, 'original.picadata');
      await File(pkg).writeAsBytes(buildOriginalProjectPackage(
        settings: packageSettings,
        blockingKeywords: <String>['屏蔽词A', '屏蔽词B', '屏蔽词B'],
        favoriteTags: <String>[
          'Picacg:tags:百合',
          'EHentai:tags:巨乳',
          'HtComic:绅士',
          'Nhentai:Artist:"foo bar"',
        ],
      ));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);

      // 设置：产品决策不导入，且不再出现技术性的"内容不是数组"。
      expect(
          result.details
              .any((line) => line.contains('原项目设置与本项目槽位不完全对应，不导入')),
          isTrue);
      expect(result.details.any((line) => line.contains('跳过 设置（内容不是数组）')),
          isFalse);
      final settings = readSettings();
      expect(settings[0], 'local-0');
      expect(settings[downloadDirectorySettingIndex], '/local/download');
      expect(settings[requireAuthOnResumeSettingIndex], '0');

      // 屏蔽词：按项合并、去重；只有对象格式包才有这一项。
      expect(appdata.blockingKeyword, containsAll(<String>['屏蔽词A', '屏蔽词B']));
      expect(appdata.blockingKeyword.length, 2);
      expect(result.details.any((line) => line.contains('屏蔽词 2 条')), isTrue);

      // 收藏标签：来源显示名映射到本应用 canonical key，rawQuery 逐字保留。
      final storedFavorites = <String>[
        'picacg:tags:百合',
        'ehentai:tags:巨乳',
        'htmanga:绅士',
        'nhentai:Artist:"foo bar"',
      ];
      expect(appdata.favoriteTags, containsAll(storedFavorites));
      expect(appdata.favoriteTags.length, 4);
      expect(result.details.any((line) => line.contains('收藏标签 4 个')), isTrue);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      expect(prefs.getStringList('favoriteTags'), containsAll(storedFavorites));
      expect(prefs.getStringList('blockingKeyword'),
          containsAll(<String>['屏蔽词A', '屏蔽词B']));
    });

    test('重复导入幂等：屏蔽词与收藏标签不产生重复项', () async {
      final pkg = p.join(workspace.path, 'original_twice.picadata');
      await File(pkg).writeAsBytes(buildOriginalProjectPackage(
        blockingKeywords: <String>['屏蔽词A', '屏蔽词B'],
        favoriteTags: <String>['Picacg:tags:百合', 'HtComic:绅士'],
      ));

      final first = await UserDataTransfer.import(pkg);
      expect(first.ok, isTrue, reason: first.message);
      expect(appdata.blockingKeyword.length, 2);
      expect(appdata.favoriteTags.length, 2);

      final second = await UserDataTransfer.import(pkg);
      expect(second.ok, isTrue, reason: second.message);
      expect(appdata.blockingKeyword.length, 2, reason: '重复导入不得追加重复屏蔽词');
      expect(appdata.favoriteTags.length, 2, reason: '重复导入不得追加重复收藏标签');
      expect(second.details.any((line) => line.contains('本次新增 0 条')), isTrue);
      expect(second.details.any((line) => line.contains('本次新增 0 个')), isTrue);
    });

    test('对象格式字段不合法：只记 warning，导入仍成功', () async {
      final pkg = p.join(workspace.path, 'original_bad_fields.picadata');
      await File(pkg).writeAsBytes(buildOriginalProjectPackage(
        settings: List<String>.filled(95, 'pkg'),
        blockingKeywords: '不是数组',
        favoriteTags: <Object>['没有冒号', 'Picacg:', 'Picacg:tags:有效', 42],
      ));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      expect(result.warnings.any((line) => line.contains('屏蔽词')), isTrue);
      expect(result.warnings.any((line) => line.contains('收藏标签：跳过 3 项')), isTrue);
      expect(appdata.blockingKeyword, isEmpty);
      expect(appdata.favoriteTags, <String>{'picacg:tags:有效'});
      expect(result.details.any((line) => line.contains('收藏标签 1 个')), isTrue);
      expect(result.details.any((line) => line.startsWith('屏蔽词')), isFalse,
          reason: '屏蔽词字段整体不合法时只警告，不当成 0 条合并');
    });

    test('非数组也非对象的 appdata 维持原提示', () async {
      final pkg = p.join(workspace.path, 'appdata_string.picadata');
      await File(pkg)
          .writeAsBytes(buildPackage(appdataBytes: utf8.encode('"just-text"')));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      expect(result.details, contains('跳过 设置（内容不是数组）'));
    });
  });

  // ── 导入：分组元数据预校验 ──────────────────────────────────────────────

  group('导入分组元数据', () {
    Uint8List favDb(List<String> folders) => buildDb((db) {
          for (final folder in folders) {
            db.execute(folderTable(folder));
          }
          db.execute('CREATE TABLE folder_order ('
              'folder_name text primary key, order_value int)');
        });

    FavoriteGroupsPortableSnapshot emptyGroups() =>
        FavoriteGroupsPortableSnapshot(
          originId: 'preflight',
          groups: const <FavoriteGroupPortableEntry>[
            FavoriteGroupPortableEntry(
                groupId: 'default',
                displayName: '默认组',
                groupOrder: 0,
                isDefault: true),
          ],
          folders: const <FavoriteFolderPortableEntry>[],
        );

    Future<void> expectInvalidGroupedPackageHasNoEffects(
      String name, {
      Uint8List? favoriteBytes,
      Uint8List? groupsBytes,
    }) async {
      final localSettings = List<String>.filled(181, 'local');
      await writeFile('settings', localSettings);
      await writeFile('comic_source/jm.data', {'token': 'local'});
      final localHistory = buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
        db.execute("INSERT INTO history VALUES ('local','keep')");
      });
      await File(p.join(dataPath, 'history.db')).writeAsBytes(localHistory);
      final packageHistory = buildDb((db) {
        db.execute(
            'CREATE TABLE history (target text primary key, title text)');
        db.execute("INSERT INTO history VALUES ('package','must not merge')");
      });
      final beforeSettings =
          await File(p.join(dataPath, 'settings')).readAsBytes();
      final beforeAccount =
          await File(p.join(dataPath, 'comic_source/jm.data')).readAsBytes();
      final beforeHistory =
          await File(p.join(dataPath, 'history.db')).readAsBytes();
      final extra = <String, List<int>>{
        if (favoriteBytes != null) 'local_favorite.db': favoriteBytes,
        'history.db': packageHistory,
        'comic_source/jm.data': utf8.encode('{"id":"package"}'),
        kFavoriteGroupsPortableEntryName: groupsBytes ?? emptyGroups().encode(),
      };
      final pkg = p.join(workspace.path, '$name.picadata');
      await File(pkg).writeAsBytes(buildPackage(
        settings: List<String>.filled(181, 'package'),
        extraFiles: extra,
      ));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse, reason: result.message);
      expect(await File(p.join(dataPath, 'settings')).readAsBytes(),
          beforeSettings,
          reason: '分组输入预校验失败必须先于 settings commit');
      expect(await File(p.join(dataPath, 'comic_source/jm.data')).readAsBytes(),
          beforeAccount,
          reason: '分组输入预校验失败必须先于账号写入');
      expect(await File(p.join(dataPath, 'history.db')).readAsBytes(),
          beforeHistory,
          reason: '分组输入预校验失败必须先于 history merge');
      expect(File(p.join(dataPath, 'local_favorite.db')).existsSync(), isFalse,
          reason: '预校验失败不得直接写入收藏库');
    }

    test('有 groups 元数据但缺 local_favorite.db 时零变更失败', () async {
      await expectInvalidGroupedPackageHasNoEffects('groups_without_favorite');
    });

    test('有 groups 元数据但收藏 SQLite 损坏时零变更失败', () async {
      await expectInvalidGroupedPackageHasNoEffects(
        'groups_corrupt_favorite',
        favoriteBytes: Uint8List.fromList(utf8.encode('not a SQLite database')),
      );
    });

    test('A 与外侧空白 A 组名冲突在任何数据修改前拒绝', () async {
      final duplicate = FavoriteGroupsPortableSnapshot(
        originId: 'trim-duplicate',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'default',
              displayName: 'A',
              groupOrder: 0,
              isDefault: true),
          FavoriteGroupPortableEntry(
              groupId: 'other',
              displayName: ' A ',
              groupOrder: 1,
              isDefault: false),
        ],
        folders: const <FavoriteFolderPortableEntry>[],
      );
      await expectInvalidGroupedPackageHasNoEffects('trim_group_duplicate',
          favoriteBytes: favDb(<String>['百合']),
          groupsBytes: duplicate.encode());
    });

    test('未知高版本预校验失败，不动 legacy 库', () async {
      await File(p.join(dataPath, 'local_favorite.db'))
          .writeAsBytes(favDb(<String>['百合']));
      final snapshot = FavoriteGroupsPortableSnapshot(
        originId: 'o1',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'default',
              displayName: '默认组',
              groupOrder: 0,
              isDefault: true),
        ],
        folders: const <FavoriteFolderPortableEntry>[],
      );
      final json = snapshot.toJson();
      json['format_version'] = kFavoriteGroupsPortableFormatVersion + 5;
      final pkg = p.join(workspace.path, 'high_version.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'local_favorite.db': favDb(<String>['百合']),
        kFavoriteGroupsPortableEntryName: utf8.encode(jsonEncode(json)),
      }));

      final before =
          File(p.join(dataPath, 'local_favorite.db')).readAsBytesSync();
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse);
      expect(result.message, contains('高于'));
      expect(
          File(p.join(dataPath, 'local_favorite.db')).readAsBytesSync(), before,
          reason: '预校验失败必须在动库之前');
    });

    test('source token 悬空预校验失败（夹不在包内库里）', () async {
      final snapshot = FavoriteGroupsPortableSnapshot(
        originId: 'o1',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'default',
              displayName: '默认组',
              groupOrder: 0,
              isDefault: true),
        ],
        folders: const <FavoriteFolderPortableEntry>[
          FavoriteFolderPortableEntry(
              folderName: '已删除的夹',
              entryToken: '已删除的夹',
              groupId: 'default',
              folderOrder: 0),
        ],
      );
      final pkg = p.join(workspace.path, 'dangling.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'local_favorite.db': favDb(<String>['百合']),
        kFavoriteGroupsPortableEntryName: snapshot.encode(),
      }));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse);
      expect(result.message, contains('source token 悬空'));
    });

    test('百合与外侧空白夹在 grouped 编码及回调 merge 中独立往返', () async {
      final legacy = buildDb((db) {
        db.execute(folderTable('百合'));
        db.execute(folderTable(' 百合 '));
        db.execute("INSERT INTO \"百合\" VALUES ('plain','P','',0,'','','',0)");
        db.execute(
            "INSERT INTO \" 百合 \" VALUES ('spaced','S','',0,'','','',0)");
      });
      final snapshot = FavoriteGroupsPortableSnapshot(
        originId: 'literal-roundtrip',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'default',
              displayName: '默认组',
              groupOrder: 0,
              isDefault: true),
          FavoriteGroupPortableEntry(
              groupId: 'other',
              displayName: '另组',
              groupOrder: 1,
              isDefault: false),
        ],
        folders: const <FavoriteFolderPortableEntry>[
          FavoriteFolderPortableEntry(
              folderName: '百合', groupId: 'default', folderOrder: 0),
          FavoriteFolderPortableEntry(
              folderName: ' 百合 ', groupId: 'other', folderOrder: 0),
        ],
      );
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(legacy);
      UserDataTransfer.favoriteGroupsSnapshotProvider = ({
        required String dataRootPath,
        required String legacyDatabasePath,
      }) async =>
          snapshot;
      final pkg = p.join(workspace.path, 'literal_grouped_roundtrip.picadata');
      expect((await UserDataTransfer.export(outFile: pkg)).ok, isTrue);
      final entries = await _decode(pkg);
      final encodedSnapshot = FavoriteGroupsPortableSnapshot.decode(
          entries[kFavoriteGroupsPortableEntryName]!,
          knownLegacyFolderNames: <String>{'百合', ' 百合 '});
      expect(encodedSnapshot.folders.map((folder) => folder.folderName),
          <String>['百合', ' 百合 ']);
      await Directory(dataPath).delete(recursive: true);
      await Directory(dataPath).create(recursive: true);
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        expect(await File(inputs.targetLegacyDatabasePath).exists(), isFalse);
        expect(inputs.snapshot.folders.map((folder) => folder.groupId),
            <String>['default', 'other']);
        onDurableOwnership?.call();
        await mergeSqliteDatabases(
            targetPath: inputs.targetLegacyDatabasePath,
            sourceBytes: inputs.packageLegacyBytes!);
        return const FavoriteGroupsCommitOutcome(committedGroupCount: 2);
      };
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      final restored = sqlite3.open(p.join(dataPath, 'local_favorite.db'),
          mode: OpenMode.readOnly);
      try {
        expect(restored.select('SELECT target FROM "百合"').single['target'],
            'plain');
        expect(restored.select('SELECT target FROM " 百合 "').single['target'],
            'spaced');
      } finally {
        restored.dispose();
      }
    });

    test('分组提交回调失败时拒绝，不提前写空目标收藏库', () async {
      final importDir = p.join(workspace.path, 'no_owner_vault');
      UserDataTransfer.favoriteGroupsImportDirectoryOverride = importDir;
      var committerCalls = 0;
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        committerCalls++;
        throw StateError('模拟分组服务提交失败');
      };
      final snapshot = FavoriteGroupsPortableSnapshot(
        originId: 'o1',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'default',
              displayName: '默认组',
              groupOrder: 0,
              isDefault: true),
        ],
        folders: const <FavoriteFolderPortableEntry>[
          FavoriteFolderPortableEntry(
              folderName: '百合',
              entryToken: '百合',
              groupId: 'default',
              folderOrder: 0),
        ],
      );
      final pkg = p.join(workspace.path, 'no_committer.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'local_favorite.db': favDb(<String>['百合']),
        kFavoriteGroupsPortableEntryName: snapshot.encode(),
      }));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse);
      expect(committerCalls, 1);
      expect(result.message, contains('模拟分组服务提交失败'));
      expect(File(p.join(dataPath, 'local_favorite.db')).existsSync(), isFalse);
      expect(Directory(importDir).listSync(), isEmpty,
          reason: 'committer 未通知 durable 接管，T 仍负责清理其输入');
    });

    test('真实 F2 入口在 durable 接管前拒绝：T 仍清理自己 staged 的输入', () async {
      // 构造"服务已关闭"的真实前提：`dispose()` 把 `_disposed` 置 true。
      //
      // 之后的调用链是（符号级）：
      //   runImportOperation L2392 `manager.ensureReady()`
      //     → `_ensureReadyAfterLease` L665 `waitForContextLease()`（`_frozen` 为
      //       false，立即返回）
      //     → `init()`，而 `init()` **在 `_disposed` 时直接 return**（L749）
      //   于是 `_storageReady` 保持 false；
      //   L2396 置 `_frozen = true`；
      //   L2404-2407 的守卫 `!_frozen || !manager.isStorageReady || ...` 命中
      //   `!isStorageReady`，抛 `LocalFavoriteGroupBusyException('收藏数据源已变化，
      //   导入已取消')`。
      //
      // 所以稳定可观察的拒绝原因是 **group_busy（数据源未就绪）**，不是
      // `LocalFavoriteGroupUnavailableException('收藏分组服务已关闭')`：
      // `_disposed` 的 unavailable 文案只在 `_requireReadyForWrite()` 与
      // `init()` 自身抛出，而 `runImportOperation` **没有**调用
      // `_requireReadyForWrite`。旧断言期待服务关闭文案，是与实现不符的
      // representation 错误。
      final service = LocalFavoriteGroupService.instance;
      await service.debugReset();
      await service.dispose();
      addTearDown(service.debugReset);
      final importDir = p.join(workspace.path, 'real_ready_failure_vault');
      UserDataTransfer.favoriteGroupsImportDirectoryOverride = importDir;
      final pkg = p.join(workspace.path, 'real_ready_failure.picadata');
      await File(pkg).writeAsBytes(buildPackage(
        settings: <String>['1', 'dd'],
        extraFiles: <String, List<int>>{
          'local_favorite.db': favDb(<String>['包内夹']),
          kFavoriteGroupsPortableEntryName: emptyGroups().encode(),
        },
      ));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse, reason: '数据源未就绪时必须如实失败，不能假装成功');
      // 明确的领域拒绝：busy（数据源未就绪）。既不是任意错误，也不接受"服务已关闭"
      // 这类当前实现不会产生的文案。
      expect(result.message, contains('group_busy'),
          reason: '真实 F2 入口在未就绪时以 group_busy 拒绝');
      expect(result.message, contains('收藏数据源已变化'),
          reason: '具体拒绝点是 L2404-2407 的 isStorageReady 守卫');
      expect(result.message, contains('retryable'),
          reason: 'busy 是 retryable，属于可重试契约');
      expect(result.message, isNot(contains('服务已关闭')),
          reason: 'runImportOperation 不走 _requireReadyForWrite，不会产生该文案');

      // T 的 cleanup owner 合同：输入曾真实 stage 过，但 F2 未 durable 接管，
      // 所以必须由 T 自己清空，且不得留下半成品目标库。
      expect(result.details.any((line) => line.contains('已保存不可变输入')), isTrue,
          reason: '故障发生在 T 已 stage、F2 未接管之间');
      expect(Directory(importDir).listSync(), isEmpty,
          reason: 'F2 未通知 durable 接管，T 仍负责清理其输入');
      expect(File(p.join(dataPath, 'local_favorite.db')).existsSync(), isFalse,
          reason: '预检/提交都未通过，不得留下目标收藏库');
    });

    test('已提交后 T 清理失败仍成功，只清理引用即可收敛', () async {
      final importDir = p.join(workspace.path, 'committed_cleanup_vault');
      UserDataTransfer.favoriteGroupsImportDirectoryOverride = importDir;
      var blockCleanup = true;
      UserDataTransfer.favoriteGroupsImportInputStoreFactory = (directory) =>
          FavoriteGroupsImportInputStore(directory,
              debugIoHook: (path, point) async {
            if (blockCleanup &&
                point == 'beforeDelete' &&
                path.endsWith('.legacy.db')) {
              throw FileSystemException('post-commit cleanup failed', path);
            }
          });
      var merges = 0;
      String? committedOpId;
      final receipt =
          File(p.join(workspace.path, 'simulated_f2_cleanup_receipt.json'));
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        committedOpId = inputs.opId;
        await receipt.writeAsString(
            jsonEncode(<String, Object?>{
              'op_id': inputs.opId,
              'transferred_input_directory': transferredInputDirectoryPath,
            }),
            flush: true);
        onDurableOwnership?.call();
        await mergeSqliteDatabases(
            targetPath: inputs.targetLegacyDatabasePath,
            sourceBytes: inputs.packageLegacyBytes!);
        merges++;
        return const FavoriteGroupsCommitOutcome(committedGroupCount: 1);
      };
      final pkg = p.join(workspace.path, 'committed_cleanup.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: <String, List<int>>{
        'local_favorite.db': favDb(<String>['包内夹']),
        kFavoriteGroupsPortableEntryName: emptyGroups().encode(),
      }));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: '清理失败不能撤销已确定的业务提交');
      expect(
          result.warnings.any((warning) =>
              warning.contains(committedOpId!) && warning.contains('输入清理待重试')),
          isTrue);
      final retainedStore = FavoriteGroupsImportInputStore(importDir);
      expect(await retainedStore.read(committedOpId!), isNotNull);
      blockCleanup = false;
      // 模拟 F2 读取已有终态收据后只清理已登记的目录，不再次导入。
      final cleanupReference = jsonDecode(await receipt.readAsString()) as Map;
      await FavoriteGroupsImportInputStore(
              cleanupReference['transferred_input_directory'] as String)
          .discard(cleanupReference['op_id'] as String);
      await receipt.delete();
      expect(await retainedStore.read(committedOpId!), isNull);
      expect(merges, 1);
      expect(Directory(importDir).listSync(), isEmpty);
    });

    test('接入后：prepare 落盘输入 → 模拟 F2 合并并提交 → 清理输入', () async {
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(
        favDb(<String>['本机夹']),
      );
      final snapshot = FavoriteGroupsPortableSnapshot(
        originId: 'origin-import',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'pkg-default',
              displayName: '包内默认',
              groupOrder: 0,
              isDefault: true),
          FavoriteGroupPortableEntry(
              groupId: 'pkg-empty',
              displayName: '空组',
              groupOrder: 1,
              isDefault: false),
        ],
        folders: const <FavoriteFolderPortableEntry>[
          FavoriteFolderPortableEntry(
              folderName: '包内夹',
              entryToken: '包内夹',
              groupId: 'pkg-empty',
              folderOrder: 0),
        ],
      );
      final importDir = p.join(workspace.path, 'input_vault');
      UserDataTransfer.favoriteGroupsImportDirectoryOverride = importDir;

      FavoriteGroupsImportInputs? handed;
      var packageFolderPresentBeforeCommit = false;
      var immutableInputReadable = false;
      var inputContainsPackageFolder = false;
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        handed = inputs;

        final targetBeforeCommit = sqlite3.open(
          inputs.targetLegacyDatabasePath,
          mode: OpenMode.readOnly,
        );
        try {
          final targetTables = targetBeforeCommit
              .select("select name from sqlite_master where type='table'")
              .map((row) => row['name'])
              .toList();
          packageFolderPresentBeforeCommit = targetTables.contains('包内夹');
        } finally {
          targetBeforeCommit.dispose();
        }

        final immutableInputs = Directory(importDir)
            .listSync()
            .whereType<File>()
            .where((file) => file.path.endsWith('.legacy.db'))
            .toList();
        if (immutableInputs.length == 1) {
          final source = sqlite3.open(
            immutableInputs.single.path,
            mode: OpenMode.readOnly,
          );
          try {
            final sourceTables = source
                .select("select name from sqlite_master where type='table'")
                .map((row) => row['name'])
                .toList();
            immutableInputReadable = true;
            inputContainsPackageFolder = sourceTables.contains('包内夹');
          } finally {
            source.dispose();
          }
        }

        expect(transferredInputDirectoryPath, importDir);
        onDurableOwnership?.call();
        // 模拟 F2 在提交回调中完成 legacy 合并后再成功返回。
        final targetAfterMerge = sqlite3.open(inputs.targetLegacyDatabasePath);
        try {
          targetAfterMerge.execute(folderTable('包内夹'));
        } finally {
          targetAfterMerge.dispose();
        }
        return const FavoriteGroupsCommitOutcome(
          warnings: <String>['组「空组」已建立'],
          defaultGroupNameChanged: true,
          committedGroupCount: 2,
        );
      };

      final pkg = p.join(workspace.path, 'with_commit.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'local_favorite.db': buildDb((db) {
          db.execute(folderTable('本机夹'));
          db.execute(folderTable('包内夹'));
          db.execute('CREATE TABLE folder_order ('
              'folder_name text primary key, order_value int)');
        }),
        kFavoriteGroupsPortableEntryName: snapshot.encode(),
      }));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      expect(handed, isNotNull);
      expect(handed!.snapshot.originId, 'origin-import');
      expect(handed!.snapshot.groups.length, 2);
      expect(handed!.targetRootPath, Directory(dataPath).absolute.path);
      expect(
        packageFolderPresentBeforeCommit,
        isFalse,
        reason: 'F2 回调开始时目标库尚未合并包内夹',
      );
      expect(
        immutableInputReadable,
        isTrue,
        reason: 'F2 回调开始时 durable legacy 输入应可读',
      );
      expect(
        inputContainsPackageFolder,
        isTrue,
        reason: '不可变输入应包含包内夹',
      );
      final committedDb = sqlite3.open(
        handed!.targetLegacyDatabasePath,
        mode: OpenMode.readOnly,
      );
      try {
        final committedTables = committedDb
            .select("select name from sqlite_master where type='table'")
            .map((row) => row['name'])
            .toList();
        expect(committedTables, containsAll(<String>['本机夹', '包内夹']));
      } finally {
        committedDb.dispose();
      }
      expect(result.warnings, contains('组「空组」已建立'));
      expect(
        result.details.any((line) => line.contains('默认组采用了备份包内的名称')),
        isTrue,
      );
      // 输入副本已在终态清理。
      expect(Directory(importDir).existsSync(), isTrue);
      expect(
        Directory(importDir)
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.legacy.db')),
        isEmpty,
      );
    });

    test('prepare 后导入失败且未交 F2 时清理 T 输入', () async {
      // 18 计划 §6.2 ⑤ 起，「设置内容损坏」只跳过设置并告警、不再中断导入，
      // 所以这里改用 prepare 之后、交给 F2 之前的另一条真实失败路径：
      // `query_collections.json` 版本非法会抛 FormatException（查询收藏导入在
      // `_commitGroups` 之前）。用例意图不变：未被 F2 接管的 T 输入必须清理。
      final importDir = p.join(workspace.path, 'input_vault_before_handoff');
      UserDataTransfer.favoriteGroupsImportDirectoryOverride = importDir;
      var called = false;
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        called = true;
        return const FavoriteGroupsCommitOutcome();
      };
      final pkg = p.join(workspace.path, 'bad_query_after_prepare.picadata');
      await File(pkg).writeAsBytes(buildPackage(
        extraFiles: <String, List<int>>{
          'local_favorite.db': favDb(<String>['包内夹']),
          kFavoriteGroupsPortableEntryName: emptyGroups().encode(),
          'query_collections.json':
              utf8.encode(jsonEncode(<String, Object?>{'version': 9})),
        },
      ));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse);
      expect(called, isFalse, reason: '导入失败时尚未把输入交给 F2');
      expect(result.details.any((line) => line.contains('已保存不可变输入')), isTrue,
          reason: '必须实际经过 prepare，才能验证其后失败清理');
      expect(Directory(importDir).existsSync(), isTrue);
      expect(Directory(importDir).listSync(), isEmpty,
          reason: '未被 F2 接管的 T 输入不可成为无索引整库孤儿');
      expect(File(p.join(dataPath, 'local_favorite.db')).existsSync(), isFalse);
    });

    test('提交阶段抛错时保留输入副本以便重放，且报失败', () async {
      await File(p.join(dataPath, 'local_favorite.db'))
          .writeAsBytes(favDb(<String>['本机夹']));
      final importDir = p.join(workspace.path, 'input_vault_fail');
      UserDataTransfer.favoriteGroupsImportDirectoryOverride = importDir;
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        onDurableOwnership?.call();
        throw StateError('组库被占用');
      };
      final snapshot = FavoriteGroupsPortableSnapshot(
        originId: 'origin-fail',
        groups: const <FavoriteGroupPortableEntry>[
          FavoriteGroupPortableEntry(
              groupId: 'default',
              displayName: '默认组',
              groupOrder: 0,
              isDefault: true),
        ],
        folders: const <FavoriteFolderPortableEntry>[],
      );
      final pkg = p.join(workspace.path, 'commit_fail.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'local_favorite.db': favDb(<String>['包内夹']),
        kFavoriteGroupsPortableEntryName: snapshot.encode(),
      }));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isFalse);
      expect(result.message, contains('组库被占用'));
      final remaining = Directory(importDir)
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toList();
      expect(remaining.where((n) => n.endsWith('.legacy.db')).length, 1,
          reason: '失败必须保留不可变输入供重放');
    });

    test('旧包（无分组元数据）导入后不写任何组元数据', () async {
      final importDir = p.join(workspace.path, 'input_vault_legacy');
      UserDataTransfer.favoriteGroupsImportDirectoryOverride = importDir;
      var called = false;
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        called = true;
        return const FavoriteGroupsCommitOutcome();
      };
      final pkg = p.join(workspace.path, 'legacy_only.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'local_favorite.db': favDb(<String>['新夹']),
      }));
      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      expect(called, isFalse);
      expect(Directory(importDir).existsSync(), isFalse);
      expect(
        result.details.any((line) => line.contains('备份包不含分组信息')),
        isTrue,
      );
    });
  });

  // ── 导入：账号字段适配 / cookie 分发 ────────────────────────────────────

  group('导入账号数据', () {
    test('jm 的 id 转成 uid 并补 token 标记', () async {
      final pkg = p.join(workspace.path, 'jm.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'comic_source/jm.data': utf8.encode(jsonEncode({
          'account': ['user', 'pass'],
          'name': '某用户',
          'id': '999888',
        })),
      }));

      await UserDataTransfer.import(pkg);

      final jm = await readJson('comic_source/jm.data');
      expect(jm['uid'], '999888', reason: 'id 必须改名成 uid');
      expect(jm['token'], 'logged_in', reason: '缺 token 会被判成未登录');
      expect(jm['account'], ['user', 'pass']);
      expect(jm['name'], '某用户');
    });

    test('nhentai 补 token 与 name 占位', () async {
      final pkg = p.join(workspace.path, 'nh.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'comic_source/nhentai.data': utf8.encode('{"account":"ok"}'),
      }));

      await UserDataTransfer.import(pkg);

      final nh = await readJson('comic_source/nhentai.data');
      expect(nh['token'], 'logged_in');
      expect(nh['name'], 'Nhentai');
    });

    test('Komiic 的文件名从大写 K 改成小写内置源名', () async {
      final pkg = p.join(workspace.path, 'km.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'comic_source/Komiic.data':
            utf8.encode('{"token":"t1","account":["a","b"]}'),
      }));

      await UserDataTransfer.import(pkg);

      expect(await File(p.join(dataPath, 'comic_source/komiic.data')).exists(),
          isTrue);
      final km = await readJson('comic_source/komiic.data');
      expect(km['token'], 't1');
    });

    test('结构一致的源原样保留', () async {
      final pkg = p.join(workspace.path, 'pc.picadata');
      await File(pkg).writeAsBytes(buildPackage(extraFiles: {
        'comic_source/picacg.data': utf8.encode(
          '{"token":"tok","user":{"id":1},"account":["a","b"]}',
        ),
      }));

      await UserDataTransfer.import(pkg);

      final pc = await readJson('comic_source/picacg.data');
      expect(pc['token'], 'tok');
      expect(pc['account'], ['a', 'b']);
    });
  });

  group('导入 cookie', () {
    test('一份 cookies.db 分发到四个库', () async {
      final cookieBytes = utf8.encode('COOKIE-DB-BYTES');
      final pkg = p.join(workspace.path, 'ck.picadata');
      await File(pkg)
          .writeAsBytes(buildPackage(extraFiles: {'cookies.db': cookieBytes}));

      await UserDataTransfer.import(pkg);

      for (final relative in <String>[
        'comic_source/eh_cookies.db',
        'comic_source/jm_cookies.db',
        'comic_source/komiic/cookies.db',
        'cookies.db',
      ]) {
        final file = File(p.join(dataPath, relative));
        expect(await file.exists(), isTrue, reason: '缺少 $relative');
        expect(await file.readAsBytes(), cookieBytes, reason: '$relative 内容不符');
      }
    });
  });

  group('导入数据库', () {
    test('目标为空时写入并校验包内库', () async {
      final historyBytes = buildDb((db) {
        db.execute('CREATE TABLE history ('
            'target text primary key, title text, subtitle text, cover text, '
            'time int, type int, ep int, page int, readEpisode text, '
            'max_page int)');
        db.execute("INSERT INTO history VALUES "
            "('t1','标题','副标题','',1,0,1,1,'',NULL)");
      });
      final pkg = p.join(workspace.path, 'h1.picadata');
      await File(pkg)
          .writeAsBytes(buildPackage(extraFiles: {'history.db': historyBytes}));

      await UserDataTransfer.import(pkg);

      final db =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      final count =
          db.select('select count(*) c from history').first['c'] as int;
      db.dispose();
      expect(count, 1);
    });

    test('包内库里没有用户表时目标为空则不伪造成功', () async {
      final emptyDb = buildDb((db) {
        db.execute('CREATE TABLE temp_only (id int)');
        db.execute('DROP TABLE temp_only');
      });
      final pkg = p.join(workspace.path, 'empty_table.picadata');
      await File(pkg)
          .writeAsBytes(buildPackage(extraFiles: {'history.db': emptyDb}));
      final result = await UserDataTransfer.import(pkg);
      // 目标为空 → 直接写入这条路径仍会成功（库本身合法），但内容为空。
      expect(result.ok, isTrue, reason: result.message);
      final db =
          sqlite3.open(p.join(dataPath, 'history.db'), mode: OpenMode.readOnly);
      try {
        expect(
          db
              .select("select name from sqlite_master where type='table'")
              .where((r) => !(r['name'] as String).startsWith('sqlite_')),
          isEmpty,
        );
      } finally {
        db.dispose();
      }
    });
  });

  // ── 往返 ────────────────────────────────────────────────────────────────

  group('导出后再导入', () {
    test('账号数据与设置能原样往返', () async {
      await writeFile('settings', List<String>.generate(121, (i) => 'v$i'));
      await writeFile('comic_source/picacg.data', {
        'token': 'tok',
        'account': ['a', 'b'],
      });
      final out = p.join(workspace.path, 'round.picadata');
      expect((await UserDataTransfer.export(outFile: out)).ok, isTrue);

      await Directory(dataPath).delete(recursive: true);
      await Directory(dataPath).create(recursive: true);

      final result = await UserDataTransfer.import(out);
      expect(result.ok, isTrue, reason: result.message);
      final pc = await readJson('comic_source/picacg.data');
      expect(pc['token'], 'tok');
      expect(readSettings().first, 'v0');
    });

    test('收藏包元数据编码与模拟 committer 内 SQLite 恢复往返', () async {
      await writeFile('settings', List<String>.filled(121, 'v'));
      // 本机：一个默认组 + 一个空组 + 两个夹（夹序 0/3）。
      final favorites = buildDb((db) {
        db.execute(folderTable('百合'));
        db.execute(folderTable('短篇'));
        db.execute("INSERT INTO \"百合\" VALUES "
            "('c1','本子','作者',0,'tag','cover','2026-01-01 00:00:00',0)");
        db.execute("INSERT INTO \"短篇\" VALUES "
            "('c2','短本','作者',0,'','','2026-01-02 00:00:00',3)");
        db.execute('CREATE TABLE folder_order ('
            'folder_name text primary key, order_value int)');
        db.execute("INSERT INTO folder_order VALUES ('百合',0),('短篇',1)");
      });
      await File(p.join(dataPath, 'local_favorite.db')).writeAsBytes(favorites);
      UserDataTransfer.favoriteGroupsSnapshotProvider = ({
        required String dataRootPath,
        required String legacyDatabasePath,
      }) async =>
          FavoriteGroupsPortableSnapshot(
            originId: 'origin-roundtrip',
            groups: const <FavoriteGroupPortableEntry>[
              FavoriteGroupPortableEntry(
                  groupId: 'default',
                  displayName: '默认组',
                  groupOrder: 0,
                  isDefault: true),
              FavoriteGroupPortableEntry(
                  groupId: 'g-empty',
                  displayName: '空组',
                  groupOrder: 2,
                  isDefault: false),
            ],
            folders: const <FavoriteFolderPortableEntry>[
              FavoriteFolderPortableEntry(
                  folderName: '百合',
                  entryToken: '百合',
                  groupId: 'default',
                  folderOrder: 0),
              FavoriteFolderPortableEntry(
                  folderName: '短篇',
                  entryToken: '短篇',
                  groupId: 'default',
                  folderOrder: 3),
            ],
          );

      final out = p.join(workspace.path, 'fav_round.picadata');
      expect((await UserDataTransfer.export(outFile: out)).ok, isTrue);

      final entries = await _decode(out);
      final meta = FavoriteGroupsPortableSnapshot.decode(
        entries[kFavoriteGroupsPortableEntryName]!,
        knownLegacyFolderNames: const <String>{'百合', '短篇'},
      );
      // 空组、组序、夹序都在包内。
      expect(meta.groups.length, 2);
      expect(meta.groups[1].groupId, 'g-empty');
      expect(meta.groups[1].groupOrder, 2);
      expect(meta.folders.map((f) => f.folderOrder).toList(), <int>[0, 3]);

      // 清空后导入同一份包：夹与夹序完整还原。
      await Directory(dataPath).delete(recursive: true);
      await Directory(dataPath).create(recursive: true);
      UserDataTransfer.favoriteGroupsImportDirectoryOverride =
          p.join(workspace.path, 'vault_round');
      var committerEntered = false;
      var targetExistedBeforeCommit = true;
      UserDataTransfer.favoriteGroupsImportCommitter = ({
        required String dataRootPath,
        required FavoriteGroupsImportInputs inputs,
        void Function()? onDurableOwnership,
        String? transferredInputDirectoryPath,
      }) async {
        committerEntered = true;
        targetExistedBeforeCommit =
            await File(inputs.targetLegacyDatabasePath).exists();
        expect(targetExistedBeforeCommit, isFalse,
            reason: 'T 必须把 legacy merge 留在 durable committer 内');
        onDurableOwnership?.call();
        await mergeSqliteDatabases(
          targetPath: inputs.targetLegacyDatabasePath,
          sourceBytes: inputs.packageLegacyBytes!,
        );
        return const FavoriteGroupsCommitOutcome(committedGroupCount: 2);
      };

      final result = await UserDataTransfer.import(out);
      expect(result.ok, isTrue, reason: result.message);
      expect(committerEntered, isTrue);
      expect(targetExistedBeforeCommit, isFalse);
      final db = sqlite3.open(p.join(dataPath, 'local_favorite.db'),
          mode: OpenMode.readOnly);
      try {
        final rows = db.select(
            'select target, display_order from "短篇" order by display_order');
        expect(rows.single['target'], 'c2');
        expect(rows.single['display_order'], 3);
        expect(
          db
              .select('select folder_name, order_value from folder_order '
                  'order by order_value')
              .map((r) => r['folder_name']),
          <String>['百合', '短篇'],
        );
      } finally {
        db.dispose();
      }
    });
  });

  // ── 导入 AI 设置（2026-12-30）────────────────────────────────────────────
  //
  // 背景：导出侧一直把 settings 全量原样打成 appdata，AI 槽其实一直在包里；
  // 缺的是导入侧——此前高号白名单不含 AI，导入后 AI 设置不恢复。本组锁定：
  // 1. 当前 233+'4' 包：AI 普通槽（160..179、184..194）逐槽归一化恢复；
  // 2. 标签族 180/181/182/183 经受保护的 commitPromptTagPatch 恢复（不进普通 patch）；
  // 3. 旧包：有旧索引来源的 AI 槽按旧索引映射恢复；192/193/194 无旧索引来源
  //    （231/232 旧当前布局里还是预留空串）→ 一律保本机，不得冲成默认；
  // 4. 坏值：坏 JSON/非法模板保留本机；脏开关/非法档位归一到安全值。
  group('导入 AI 设置（userData.picadata）', () {
    test('当前 233 包：AI 普通槽与标签族全量恢复，盘与 live 一致，details/导出有敏感提醒',
        () async {
      final local = currentLayoutDefaults()
        ..[showAiTabSettingIndex] = '0'
        ..[aiProviderTemplateSettingIndex] = 'openai_compat'
        ..[aiBaseUrlSettingIndex] = 'https://local.example/v1'
        ..[aiApiKeySettingIndex] = 'local-api-key'
        ..[aiModelIdSettingIndex] = 'local-model'
        ..[aiModelParamsSettingIndex] = '{"temperature":0.9}'
        ..[aiOcrConfigSettingIndex] = '{"enabled":true,"apiKey":"local-ocr-key"}'
        ..[aiMaxToolRoundsSettingIndex] = '20'
        ..[aiIndexBarMaxTicksSettingIndex] = '24'
        ..[aiToolRunFoldSettingIndex] = '0'
        ..[aiCapabilityJsSourceSettingIndex] = '0'
        ..[aiJsSourceKeysSettingIndex] = '["custom_js_local"]'
        ..[aiPromptTemplatesSettingIndex] =
            '[{"name":"本机标签","prompt":"本机提示词"}]'
        ..[aiPromptTagsLongTermSettingIndex] = '0';
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      final pkgSettings = currentLayoutDefaults()
        ..[showAiTabSettingIndex] = '1'
        ..[aiCapabilitySearchOnlineSettingIndex] = '1'
        ..[aiCapabilityDownloadComicSettingIndex] = '1'
        ..[aiCapabilityQueryLocalLibrarySettingIndex] = '1'
        ..[aiCapabilityGetComicDetailSettingIndex] = '1'
        ..[aiCapabilitySearchByImageSettingIndex] = '1'
        ..[aiCapabilityReadAppLogsSettingIndex] = '1'
        ..[aiProviderTemplateSettingIndex] = 'deepseek'
        ..[aiBaseUrlSettingIndex] = 'https://api.example/v1'
        ..[aiApiKeySettingIndex] = 'pkg-api-key'
        ..[aiModelIdSettingIndex] = 'deepseek-v4-flash'
        ..[aiModelParamsSettingIndex] = '{"temperature":0.3,"top_p":0.9}'
        ..[aiModelSupportsVisionSettingIndex] = '1'
        ..[aiOcrConfigSettingIndex] = '{"enabled":true,"type":"vision",'
            '"baseUrl":"https://ocr.example","apiKey":"pkg-ocr-key","modelId":"ocr-model"}'
        ..[aiMaxToolRoundsSettingIndex] = '12'
        ..[aiIndexUserOnlySettingIndex] = '0'
        ..[aiIndexBarMaxTicksSettingIndex] = '8'
        ..[aiThinkingEnabledSettingIndex] = '0'
        ..[aiShowReasoningSettingIndex] = '0'
        ..[aiPersistentCardDismissedSettingIndex] = '1'
        ..[aiAutoDownloadEnabledSettingIndex] = '1'
        ..[aiChineseReasoningSettingIndex] = '1'
        ..[aiToolRunFoldSettingIndex] = '0'
        ..[aiCapabilityJsSourceSettingIndex] = '1'
        // 故意倒序 + 重复 + 非法元素：导入归一化后按 sort 规范编码。
        ..[aiJsSourceKeysSettingIndex] =
            '["custom_js_b","custom_js_a","custom_js_a","jm",""]'
        ..[aiPromptTemplatesSettingIndex] =
            '[{"name":"包内标签","prompt":"包内提示词"}]'
        ..[aiPromptTagsLongTermSettingIndex] = '1'
        ..[aiPromptTemplatesInitializedSettingIndex] = '1'
        ..[aiPromptTagDefaultsMigrationSettingIndex] = '1';
      final pkg = p.join(workspace.path, 'ai_current.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: pkgSettings));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(result.warnings.where((w) => w.contains('AI ')), isEmpty,
          reason: '当前包 AI 值全部合法 → 不应有 AI 警告：${result.warnings}');

      for (final source in <List<String>>[readSettings(), appdata.settings]) {
        expect(source[showAiTabSettingIndex], '1');
        expect(source[aiCapabilitySearchOnlineSettingIndex], '1');
        expect(source[aiCapabilityDownloadComicSettingIndex], '1');
        expect(source[aiCapabilityQueryLocalLibrarySettingIndex], '1');
        expect(source[aiCapabilityGetComicDetailSettingIndex], '1');
        expect(source[aiCapabilitySearchByImageSettingIndex], '1');
        expect(source[aiCapabilityReadAppLogsSettingIndex], '1');
        expect(source[aiProviderTemplateSettingIndex], 'deepseek');
        expect(source[aiBaseUrlSettingIndex], 'https://api.example/v1');
        expect(source[aiApiKeySettingIndex], 'pkg-api-key');
        expect(source[aiModelIdSettingIndex], 'deepseek-v4-flash');
        expect(source[aiModelParamsSettingIndex], '{"temperature":0.3,"top_p":0.9}');
        expect(source[aiModelSupportsVisionSettingIndex], '1');
        expect(source[aiOcrConfigSettingIndex], contains('pkg-ocr-key'));
        expect(source[aiMaxToolRoundsSettingIndex], '12');
        expect(source[aiIndexUserOnlySettingIndex], '0');
        expect(source[aiIndexBarMaxTicksSettingIndex], '8');
        expect(source[aiThinkingEnabledSettingIndex], '0');
        expect(source[aiShowReasoningSettingIndex], '0');
        expect(source[aiPersistentCardDismissedSettingIndex], '1');
        expect(source[aiAutoDownloadEnabledSettingIndex], '1');
        expect(source[aiChineseReasoningSettingIndex], '1');
        expect(source[aiToolRunFoldSettingIndex], '0');
        expect(source[aiCapabilityJsSourceSettingIndex], '1');
        expect(source[aiJsSourceKeysSettingIndex], '["custom_js_a","custom_js_b"]',
            reason: '194 规范化：过滤非 JS 源形态、去重、排序后编码');
        expect(source[aiPromptTemplatesSettingIndex],
            '[{"name":"包内标签","prompt":"包内提示词"}]');
        expect(source[aiPromptTagsLongTermSettingIndex], '1');
        expect(source[aiPromptTemplatesInitializedSettingIndex], '1');
        expect(source[aiPromptTagDefaultsMigrationSettingIndex], '1');
      }
      expect(
        result.details.any((line) => line.contains('覆盖前 91 项与 41 个同版本高号项')),
        isTrue,
        reason: '当前包覆盖 37 个普通高号项 + 4 个标签族槽：${result.details}',
      );
      expect(
        result.details.any((line) => line.contains('AI 设置：从包恢复 35 项')),
        isTrue,
        reason: 'AI 恢复 = 31 个普通 AI 槽 + 4 个标签族槽：${result.details}',
      );
      expect(
        result.details.any((line) =>
            line.contains('API Key') && line.contains('妥善保管数据包')),
        isTrue,
        reason: '导入详情必须提醒 API Key/OCR 凭据敏感',
      );

      // 导出侧：仅写入去凭据的设置副本，并提醒保护其他敏感信息。
      final exportPath = p.join(workspace.path, 'ai_export.picadata');
      final exported = await UserDataTransfer.export(outFile: exportPath);
      expect(exported.ok, isTrue, reason: exported.message);
      expect(
        exported.details.any((line) =>
            line.contains('appdata') &&
            line.contains('AI 设置') &&
            line.contains('API Key') &&
            line.contains('妥善保管数据包')),
        isTrue,
        reason: '导出详情必须说明 AI 设置已排除 API Key：${exported.details}',
      );
      // 保留提示词标签，AI 与 OCR 凭据不进包。
      final entries = await _decode(exportPath);
      expect(jsonDecode(utf8.decode(entries['appdata']!)), hasLength(95));
      final extra = entries['settings_without_credentials.v2.json']!;
      final exportedSettings = (jsonDecode(utf8.decode(extra)) as List).cast<String>();
      expect(exportedSettings[aiApiKeySettingIndex], isEmpty);
      expect(exportedSettings[aiOcrConfigSettingIndex], isNot(contains('pkg-ocr-key')));
      expect(exportedSettings[aiPromptTemplatesSettingIndex],
          '[{"name":"包内标签","prompt":"包内提示词"}]');
    });

    test('227+1 旧最终包：AI 普通槽按包恢复、192/193/194 保留本机（不得冲成默认）',
        () async {
      final local = currentLayoutDefaults()
        ..[showAiTabSettingIndex] = '1'
        ..[aiCapabilitySearchOnlineSettingIndex] = '1'
        ..[aiProviderTemplateSettingIndex] = 'deepseek'
        ..[aiBaseUrlSettingIndex] = 'https://local.example/v1'
        ..[aiApiKeySettingIndex] = 'local-api-key'
        ..[aiModelIdSettingIndex] = 'local-model'
        ..[aiModelParamsSettingIndex] = '{"temperature":0.9}'
        ..[aiModelSupportsVisionSettingIndex] = '1'
        ..[aiOcrConfigSettingIndex] = '{"enabled":true,"apiKey":"local-ocr"}'
        ..[aiMaxToolRoundsSettingIndex] = '20'
        ..[aiIndexUserOnlySettingIndex] = '0'
        ..[aiIndexBarMaxTicksSettingIndex] = '24'
        ..[aiThinkingEnabledSettingIndex] = '1'
        ..[aiShowReasoningSettingIndex] = '1'
        ..[aiPersistentCardDismissedSettingIndex] = '1'
        ..[aiAutoDownloadEnabledSettingIndex] = '1'
        ..[aiChineseReasoningSettingIndex] = '0'
        ..[aiToolRunFoldSettingIndex] = '0'
        ..[aiCapabilityJsSourceSettingIndex] = '1'
        ..[aiJsSourceKeysSettingIndex] = '["custom_js_local"]'
        ..[aiPromptTemplatesSettingIndex] =
            '[{"name":"本机标签","prompt":"本机提示词"}]'
        ..[aiPromptTagsLongTermSettingIndex] = '0'
        ..[aiPromptTemplatesInitializedSettingIndex] = '1'
        ..[aiPromptTagDefaultsMigrationSettingIndex] = '1';
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      final pkgSettings = List<String>.of(
          currentLayoutDefaults().take(kSettingsLayoutPreviousSlotCount))
        ..[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionV1
        ..[showAiTabSettingIndex] = '0'
        ..[aiCapabilitySearchOnlineSettingIndex] = '1'
        ..[aiProviderTemplateSettingIndex] = 'openai'
        ..[aiBaseUrlSettingIndex] = 'https://pkg.example/v1'
        ..[aiApiKeySettingIndex] = 'pkg-api-key'
        ..[aiModelIdSettingIndex] = 'pkg-model'
        ..[aiModelParamsSettingIndex] = '{"temperature":0.3}'
        ..[aiModelSupportsVisionSettingIndex] = '0'
        ..[aiOcrConfigSettingIndex] = '{"enabled":true,"apiKey":"pkg-ocr"}'
        ..[aiMaxToolRoundsSettingIndex] = '8'
        ..[aiIndexUserOnlySettingIndex] = '1'
        ..[aiIndexBarMaxTicksSettingIndex] = '4'
        ..[aiThinkingEnabledSettingIndex] = '0'
        ..[aiShowReasoningSettingIndex] = '0'
        ..[aiPersistentCardDismissedSettingIndex] = '0'
        ..[aiAutoDownloadEnabledSettingIndex] = '0'
        ..[aiChineseReasoningSettingIndex] = '1'
        ..[aiPromptTemplatesSettingIndex] =
            '[{"name":"旧包标签","prompt":"旧包提示词"}]'
        ..[aiPromptTagsLongTermSettingIndex] = '1'
        ..[aiPromptTemplatesInitializedSettingIndex] = '0'
        ..[aiPromptTagDefaultsMigrationSettingIndex] = '1';
      // 192/193/194 在旧最终包里没有旧索引来源（covers=false），值为 base 默认。
      final pkg = p.join(workspace.path, 'ai_old227.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: pkgSettings));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      final settings = readSettings();
      expect(settings[showAiTabSettingIndex], '0');
      expect(settings[aiProviderTemplateSettingIndex], 'openai');
      expect(settings[aiBaseUrlSettingIndex], 'https://pkg.example/v1');
      expect(settings[aiApiKeySettingIndex], 'pkg-api-key');
      expect(settings[aiModelIdSettingIndex], 'pkg-model');
      expect(settings[aiModelParamsSettingIndex], '{"temperature":0.3}');
      expect(settings[aiOcrConfigSettingIndex], contains('pkg-ocr'));
      expect(settings[aiMaxToolRoundsSettingIndex], '8');
      expect(settings[aiIndexUserOnlySettingIndex], '1');
      expect(settings[aiIndexBarMaxTicksSettingIndex], '4');
      expect(settings[aiChineseReasoningSettingIndex], '1');
      expect(settings[aiPromptTemplatesSettingIndex],
          '[{"name":"旧包标签","prompt":"旧包提示词"}]');
      expect(settings[aiPromptTagsLongTermSettingIndex], '1');
      expect(settings[aiPromptTemplatesInitializedSettingIndex], '0');
      expect(settings[aiPromptTagDefaultsMigrationSettingIndex], '1');
      // 192/193/194：旧最终包无旧索引来源 → 保本机（不是 base 默认）。
      expect(settings[aiToolRunFoldSettingIndex],
          local[aiToolRunFoldSettingIndex]);
      expect(settings[aiCapabilityJsSourceSettingIndex],
          local[aiCapabilityJsSourceSettingIndex]);
      expect(settings[aiJsSourceKeysSettingIndex],
          local[aiJsSourceKeysSettingIndex]);
    });

    test('232+3 旧当前布局包：192/193/194 的预留空串保留本机，160..191 按包恢复',
        () async {
      final local = currentLayoutDefaults()
        ..[showAiTabSettingIndex] = '1'
        ..[aiProviderTemplateSettingIndex] = 'deepseek'
        ..[aiBaseUrlSettingIndex] = 'https://local.example/v1'
        ..[aiApiKeySettingIndex] = 'local-api-key'
        ..[aiModelIdSettingIndex] = 'local-model'
        ..[aiMaxToolRoundsSettingIndex] = '20'
        ..[aiIndexBarMaxTicksSettingIndex] = '24'
        ..[aiToolRunFoldSettingIndex] = '0'
        ..[aiCapabilityJsSourceSettingIndex] = '1'
        ..[aiJsSourceKeysSettingIndex] = '["custom_js_local"]';
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      final pkgSettings = currentLayoutDefaults()
          .take(kSettingsLayoutV3SlotCount)
          .toList()
        ..[kSettingsLayoutVersionSlot] = kSettingsLayoutVersionV3
        ..[showAiTabSettingIndex] = '0'
        ..[aiProviderTemplateSettingIndex] = 'openai'
        ..[aiBaseUrlSettingIndex] = 'https://pkg.example/v1'
        ..[aiApiKeySettingIndex] = 'pkg-api-key'
        ..[aiModelIdSettingIndex] = 'pkg-model'
        ..[aiMaxToolRoundsSettingIndex] = '8'
        ..[aiIndexBarMaxTicksSettingIndex] = '4'
        // 232 布局时这三槽还没转正：盘上是预留空串（不是用户设置）。
        ..[aiToolRunFoldSettingIndex] = ''
        ..[aiCapabilityJsSourceSettingIndex] = ''
        ..[aiJsSourceKeysSettingIndex] = '';
      final pkg = p.join(workspace.path, 'ai_old232.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: pkgSettings));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: result.message);
      final settings = readSettings();
      expect(settings[showAiTabSettingIndex], '0');
      expect(settings[aiProviderTemplateSettingIndex], 'openai');
      expect(settings[aiBaseUrlSettingIndex], 'https://pkg.example/v1');
      expect(settings[aiMaxToolRoundsSettingIndex], '8');
      expect(settings[aiIndexBarMaxTicksSettingIndex], '4');
      // 预留空串不是「用户关掉/清空」：192/193/194 保留本机。
      expect(settings[aiToolRunFoldSettingIndex], '0',
          reason: '232 旧包 192 是空串 → 保留本机折叠开关（不得归一成默认开）');
      expect(settings[aiCapabilityJsSourceSettingIndex], '1',
          reason: '232 旧包 193 是空串 → 保留本机 JS 自定源开关');
      expect(settings[aiJsSourceKeysSettingIndex], '["custom_js_local"]',
          reason: '232 旧包 194 是空串 → 保留本机已选 JS 源');
    });

    test('坏值防御：坏 JSON/非法模板保留本机，脏开关与非法档位归一到安全值', () async {
      final local = currentLayoutDefaults()
        ..[aiProviderTemplateSettingIndex] = 'deepseek'
        ..[aiBaseUrlSettingIndex] = 'https://local.example/v1'
        ..[aiApiKeySettingIndex] = 'local-api-key'
        ..[aiModelIdSettingIndex] = 'local-model'
        ..[aiModelParamsSettingIndex] = '{"temperature":0.9}'
        ..[aiOcrConfigSettingIndex] = '{"enabled":true,"apiKey":"local-ocr"}'
        ..[aiToolRunFoldSettingIndex] = '0'
        ..[aiCapabilityJsSourceSettingIndex] = '1'
        ..[aiJsSourceKeysSettingIndex] = '["custom_js_local"]'
        ..[aiPromptTemplatesSettingIndex] =
            '[{"name":"本机标签","prompt":"本机提示词"}]'
        ..[aiPromptTagsLongTermSettingIndex] = '1'
        ..[aiPromptTemplatesInitializedSettingIndex] = '1'
        ..[aiPromptTagDefaultsMigrationSettingIndex] = '1';
      await writeFile('settings', local);
      await appdata.readSettings(await SharedPreferences.getInstance());

      final pkgSettings = currentLayoutDefaults()
        ..[aiProviderTemplateSettingIndex] = 'unknown_template'
        ..[aiBaseUrlSettingIndex] = 'https://pkg.example/v1'
        ..[aiApiKeySettingIndex] = ''
        ..[aiModelIdSettingIndex] = 'pkg-model'
        ..[aiModelParamsSettingIndex] = '{broken'
        ..[aiOcrConfigSettingIndex] = '[1,2,3]'
        ..[aiMaxToolRoundsSettingIndex] = '999'
        ..[aiIndexBarMaxTicksSettingIndex] = '-3'
        ..[aiCapabilitySearchOnlineSettingIndex] = 'yes'
        ..[aiAutoDownloadEnabledSettingIndex] = '1'
        ..[aiToolRunFoldSettingIndex] = ''
        ..[aiCapabilityJsSourceSettingIndex] = ''
        ..[aiJsSourceKeysSettingIndex] = 'not-json'
        ..[aiPromptTemplatesSettingIndex] = 'not-json'
        ..[aiPromptTagsLongTermSettingIndex] = '0'
        ..[aiPromptTemplatesInitializedSettingIndex] = '0'
        ..[aiPromptTagDefaultsMigrationSettingIndex] = '0';
      final pkg = p.join(workspace.path, 'ai_bad.picadata');
      await File(pkg).writeAsBytes(buildPackage(settings: pkgSettings));

      final result = await UserDataTransfer.import(pkg);
      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      final settings = readSettings();
      // 坏 JSON / 非法枚举 → 保留本机（不把有效配置清空、不让下拉拿到非法值）。
      expect(settings[aiProviderTemplateSettingIndex], 'deepseek');
      expect(settings[aiModelParamsSettingIndex], '{"temperature":0.9}');
      expect(settings[aiOcrConfigSettingIndex],
          '{"enabled":true,"apiKey":"local-ocr"}');
      expect(settings[aiToolRunFoldSettingIndex], '0');
      expect(settings[aiCapabilityJsSourceSettingIndex], '1');
      expect(settings[aiJsSourceKeysSettingIndex], '["custom_js_local"]');
      // 模板非法 → 标签族四槽都保留本机（不能只写 182/183 把初始化标记成已完成）。
      expect(settings[aiPromptTemplatesSettingIndex],
          '[{"name":"本机标签","prompt":"本机提示词"}]');
      expect(settings[aiPromptTagsLongTermSettingIndex], '1');
      expect(settings[aiPromptTemplatesInitializedSettingIndex], '1');
      expect(settings[aiPromptTagDefaultsMigrationSettingIndex], '1');
      // 字符串槽：空串是合法「未配置」→ 按包覆盖。
      expect(settings[aiBaseUrlSettingIndex], 'https://pkg.example/v1');
      expect(settings[aiApiKeySettingIndex], '');
      expect(settings[aiModelIdSettingIndex], 'pkg-model');
      // 开关脏值 → '0'；非法档位 → 默认 5/6；合法开关值原样。
      expect(settings[aiCapabilitySearchOnlineSettingIndex], '0');
      expect(settings[aiAutoDownloadEnabledSettingIndex], '1');
      expect(settings[aiMaxToolRoundsSettingIndex], '5');
      expect(settings[aiIndexBarMaxTicksSettingIndex], '6');
      // 警告必须逐项可见。
      for (final fragment in <String>[
        'AI 设置槽 173',
        'AI 设置槽 177',
        'AI 设置槽 179',
        'AI 设置槽 194',
        'AI 提示词标签的包内模板 JSON 无法解析',
      ]) {
        expect(result.warnings.any((line) => line.contains(fragment)), isTrue,
            reason: '缺少 warning「$fragment」：${result.warnings}');
      }
    });

    test('AI 归一化纯函数：开关/档位/模板与 194 规范化边界', () {
      expect(normalizeAiImportedSettingValue(showAiTabSettingIndex, 'yes'), '0');
      expect(normalizeAiImportedSettingValue(showAiTabSettingIndex, '1'), '1');
      expect(
          normalizeAiImportedSettingValue(
              aiCapabilityReadAppLogsSettingIndex, 'x'),
          '0');
      expect(normalizeAiImportedSettingValue(aiToolRunFoldSettingIndex, ''), '1');
      expect(normalizeAiImportedSettingValue(aiToolRunFoldSettingIndex, '0'), '0');
      expect(
          normalizeAiImportedSettingValue(
              aiProviderTemplateSettingIndex, 'deepseek'),
          'deepseek');
      expect(normalizeAiImportedSettingValue(aiProviderTemplateSettingIndex, ''), '');
      expect(normalizeAiImportedSettingValue(aiProviderTemplateSettingIndex, 'nope'),
          isNull);
      expect(normalizeAiImportedSettingValue(aiModelParamsSettingIndex, '{"a":1}'),
          '{"a":1}');
      expect(normalizeAiImportedSettingValue(aiModelParamsSettingIndex, '[]'), isNull);
      expect(normalizeAiImportedSettingValue(aiModelParamsSettingIndex, ''), isNull);
      expect(normalizeAiImportedSettingValue(aiOcrConfigSettingIndex, '{broken'),
          isNull);
      expect(normalizeAiImportedSettingValue(aiMaxToolRoundsSettingIndex, '0'), '0');
      expect(normalizeAiImportedSettingValue(aiMaxToolRoundsSettingIndex, '20'), '20');
      expect(normalizeAiImportedSettingValue(aiMaxToolRoundsSettingIndex, '3'), '5');
      expect(normalizeAiImportedSettingValue(aiIndexBarMaxTicksSettingIndex, '0'),
          '0');
      expect(normalizeAiImportedSettingValue(aiIndexBarMaxTicksSettingIndex, '24'),
          '24');
      expect(normalizeAiImportedSettingValue(aiIndexBarMaxTicksSettingIndex, '7'),
          '6');
      expect(normalizeAiImportedSettingValue(aiJsSourceKeysSettingIndex, '[]'), isNull,
          reason: '194 由 normalizeAiImportedJsSourceKeysJson 处理，不在槽归一化里');
      expect(normalizeAiImportedSettingValue(1234, '1'), isNull);
      expect(
          normalizeAiImportedSettingValue(aiPromptTemplatesSettingIndex, '[]'),
          isNull,
          reason: '180 模板由 transfer 用 decodeAiPromptTags 校验并整族提交');

      expect(
        normalizeAiImportedJsSourceKeysJson(
            '["custom_js_b","custom_js_a","custom_js_a","jm","custom_jm","",'
            '" custom_js_c "]'),
        '["custom_js_a","custom_js_b","custom_js_c"]',
      );
      expect(normalizeAiImportedJsSourceKeysJson('[]'), '[]');
      expect(normalizeAiImportedJsSourceKeysJson('[1,2]'), '[]');
      expect(normalizeAiImportedJsSourceKeysJson('not-json'), isNull);
      expect(normalizeAiImportedJsSourceKeysJson('{"a":1}'), isNull);
      expect(normalizeAiImportedJsSourceKeysJson(''), isNull);

      expect(isImportableAiPromptTemplatesJson('[]'), isTrue);
      expect(isImportableAiPromptTemplatesJson(''), isTrue);
      expect(isImportableAiPromptTemplatesJson('[{"name":"a","prompt":"b"}]'),
          isTrue);
      expect(
          isImportableAiPromptTemplatesJson('{"tags":[{"name":"a","prompt":"b"}]}'),
          isTrue);
      expect(isImportableAiPromptTemplatesJson('not-json'), isFalse);
      expect(isImportableAiPromptTemplatesJson('[{"name":"a"}]'), isFalse);
      expect(
          isImportableAiPromptTemplatesJson(
              '[{"name":"a","prompt":"b"},{"name":"a","prompt":"c"}]'),
          isFalse,
          reason: '重名标签被 decodeAiPromptTags 校验拒绝 → 整族保留本机');
    });
  });
}

/// 记录型设置端口：真实模拟 I 协调器的**合并语义**，但只落在内存里。
///
/// 为什么不用 mock 的 `Future.value()`：`normalizeMerged` 的整个价值就在于
/// "基线是合并后的数组"。如果端口不真的合并，测出来的短包回落/并发保留全是假的。
/// 解包为 名字 → 字节。
Future<Map<String, Uint8List>> _decode(String path) async {
  final archive = ZipDecoder().decodeBytes(await File(path).readAsBytes());
  return <String, Uint8List>{
    for (final item in archive)
      if (item.isFile) item.name: Uint8List.fromList(item.content as List<int>),
  };
}

/// 把包内某份字节落到临时文件，返回可打开的路径。
String _materialize(Uint8List bytes, Directory workspace) {
  final file = File(p.join(workspace.path,
      'materialized_${DateTime.now().microsecondsSinceEpoch}.db'));
  file.writeAsBytesSync(bytes);
  return file.path;
}
