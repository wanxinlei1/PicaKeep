// 执行子代理 E：Pixiv 下载根合并的历史重映射 / 写屏障 / init 冷启动测试。
//
// 全部数据库、下载根、合并 journal 都在系统临时目录；不读取真实
// `App.dataPath`/用户数据。`App.init` 用 dataPathOverride + 临时
// PathProvider，只用于让真实扫描/ensureHistoryBeforeRead 路径可运行。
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
import 'package:picakeep/base.dart' show appdata;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart'
    show coverOwnerBindingsSettledForTesting;
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/image_favorites.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart'
    show pixivDownloadDirSettingIndex;
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history.dart';
import 'package:picakeep/foundation/pixiv_library_merge_history_barrier.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:picakeep/tools/read_history_helper.dart';
import 'package:picakeep/foundation/venera_import_service.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => p.join(root, 'cache');
}

Directory _workspace = Directory('');
String _savedPixivDir = '';
String _savedDownloadDir = '';
final List<Directory> _tempDirs = <Directory>[];

String _target(String library, String folder, String work) =>
    'local_download::pixiv_folder::$library::$folder::$work';

const String _veneraHistorySchema = '''
CREATE TABLE history (
  id TEXT,
  title TEXT,
  subtitle TEXT,
  cover TEXT,
  time INTEGER,
  type INTEGER,
  ep INTEGER,
  page INTEGER,
  readEpisode TEXT,
  max_page INTEGER,
  chapter_group INTEGER
);
''';

const String _veneraImageFavoriteSchema = '''
CREATE TABLE image_favorites (
  id TEXT,
  title TEXT,
  sub_title TEXT,
  author TEXT,
  tags TEXT,
  translated_tags TEXT,
  time INTEGER,
  max_page INTEGER,
  source_key TEXT,
  image_favorites_ep TEXT,
  other TEXT
);
''';

/// 构造最小 `.venera` 包（仅 history.db，含历史/图片收藏两张 venera 表）。
Uint8List _veneraPackageBytes({
  required List<List<Object?>> historyRows,
  List<List<Object?>> imageFavoriteRows = const <List<Object?>>[],
}) {
  final directory = Directory.systemTemp.createTempSync('pk_merge_e_venera_');
  _tempDirs.add(directory);
  final path = p.join(directory.path, 'history.db');
  final db = sqlite3.open(path);
  try {
    db.execute(_veneraHistorySchema);
    for (final row in historyRows) {
      db.execute(
        'INSERT INTO history (id, title, subtitle, cover, time, type, ep, '
        'page, readEpisode, max_page, chapter_group) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        row,
      );
    }
    db.execute(_veneraImageFavoriteSchema);
    for (final row in imageFavoriteRows) {
      db.execute(
        'INSERT INTO image_favorites (id, title, sub_title, author, tags, '
        'translated_tags, time, max_page, source_key, image_favorites_ep, '
        'other) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        row,
      );
    }
  } finally {
    db.dispose();
  }
  final dbBytes = File(path).readAsBytesSync();
  final archive = Archive();
  archive.addFile(ArchiveFile('history.db', dbBytes.length, dbBytes));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

Future<VeneraImportOutcome> _importVeneraBytes(
  Directory env,
  Uint8List packageBytes,
) {
  final file = File(p.join(env.path, 'sidepath.venera'))
    ..writeAsBytesSync(packageBytes, flush: true);
  return VeneraImportService.import(file.path);
}

String _historyPath(String root) => managedDataFilePath(root, 'history.db');

String _sha256File(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();

Future<Directory> _tempDir(String prefix) async {
  final directory =
      await Directory.systemTemp.createTemp('pk_merge_e_${prefix}_');
  _tempDirs.add(directory);
  return directory;
}

const String _historySchema = '''
CREATE TABLE IF NOT EXISTS history (
  target text primary key,
  title text,
  subtitle text,
  cover text,
  time int,
  type int,
  ep int,
  page int,
  readEpisode text,
  max_page int
);
''';

const String _historySchemaLegacy = '''
CREATE TABLE IF NOT EXISTS history (
  target text primary key,
  title text,
  subtitle text,
  cover text,
  time int,
  type int,
  ep int,
  page int,
  readEpisode text
);
''';

const String _imageFavoritesSchema = '''
CREATE TABLE IF NOT EXISTS image_favorites (
  id TEXT,
  title TEXT NOT NULL,
  cover TEXT NOT NULL,
  ep INTEGER NOT NULL,
  page INTEGER NOT NULL,
  other TEXT NOT NULL,
  PRIMARY KEY (id, ep, page)
);
''';

Database _createHistoryDb(
  String path, {
  bool legacyNoMaxPage = false,
  bool seedSchemas = true,
}) {
  Directory(p.dirname(path)).createSync(recursive: true);
  final db = sqlite3.open(path);
  if (seedSchemas) {
    db.execute(legacyNoMaxPage ? _historySchemaLegacy : _historySchema);
    db.execute(_imageFavoritesSchema);
  }
  return db;
}

History _history(
  String target, {
  int type = 6,
  int time = 1000,
  String title = '',
  String subtitle = '',
  String cover = '',
  int ep = 0,
  int page = 0,
  Set<int> readEpisode = const <int>{},
  int? maxPage,
}) =>
    History(
      HistoryType(type),
      DateTime.fromMillisecondsSinceEpoch(time),
      title,
      subtitle,
      cover,
      ep,
      page,
      target,
      readEpisode,
      maxPage,
    );

void _insertHistory(Database db, History item) {
  db.execute('''
    INSERT INTO history
      (target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
  ''', <Object?>[
    item.target,
    item.title,
    item.subtitle,
    item.cover,
    item.time.millisecondsSinceEpoch,
    item.type.value,
    item.ep,
    item.page,
    item.readEpisode.join(','),
    item.maxPage,
  ]);
}

List<List<Object?>> _dumpHistory(Database db) {
  final rows = db.select('SELECT * FROM history ORDER BY target');
  return <List<Object?>>[for (final row in rows) List<Object?>.of(row.values)];
}

List<List<Object?>> _dumpTable(Database db, String table) {
  final rows = db.select('SELECT * FROM $table ORDER BY 1, 2, 3');
  return <List<Object?>>[for (final row in rows) List<Object?>.of(row.values)];
}

History? _readHistoryRow(Database db, String target) {
  final rows = db.select(
    'SELECT * FROM history WHERE target = ?',
    <Object?>[target],
  );
  if (rows.isEmpty) return null;
  return History.fromRow(rows.first);
}

Future<MergeJournalStore> _writeJournal(
  String dataPath,
  String mergeId, {
  MergeHistoryReport history = const MergeHistoryReport(),
}) async {
  final store = MergeJournalStore.forDataPath(dataPath);
  await store.writeJournal(MergeJournal(
    mergeId: mergeId,
    sourceRoot: p.join(dataPath, 'merge-source'),
    targetRoot: p.join(dataPath, 'merge-target'),
    phase: MergePhase.history,
    targetWritesStarted: true,
    guards: const <String, Object?>{'historyBarrierArmed': true},
    createdAt: 1,
    updatedAt: 1,
    history: history,
  ));
  return store;
}

Future<void> _armWriter(
  String mergeId,
  Map<String, String> mappings, {
  Set<String> blocked = const <String>{},
}) async {
  HistoryWriteBarrier.instance.arm(
    mergeId,
    oldToNewMappings: mappings,
    blockedOldTargets: blocked,
  );
  await HistoryWriteBarrier.instance.acquireMergeWriter();
}

Future<void> _releaseWithAliases(Map<String, String> aliases) async {
  HistoryTargetAliasRegistry.instance.registerAll(aliases);
  await HistoryWriteBarrier.instance.releaseAfterCutoverAndDrain();
}

Future<MergeHistoryApplyResult> _apply(
  MergeJournalStore store,
  String mergeId,
  List<MergeHistoryMapping> mappings, {
  List<String>? roots,
  Set<String> blocked = const <String>{},
  PixivMergeHistoryStageHook? hook,
}) {
  return applyPixivMergeHistory(
    store: store,
    mergeId: mergeId,
    mappings: mappings,
    blockedOldTargets: blocked,
    dataRoots: roots,
    debugOnStage: hook,
  );
}

bool _isCompleted(Future<void> future) {
  var completed = false;
  unawaited(future.then((_) {
    completed = true;
  }, onError: (_) {
    completed = true;
  }));
  return completed;
}

MergeHistoryMapping _mapping(String oldTarget, String newTarget,
        {bool isDuplicate = false}) =>
    MergeHistoryMapping(
      oldTarget: oldTarget,
      newTarget: newTarget,
      isDuplicate: isDuplicate,
    );

Future<void> _disposeHistoryManager() async {
  final manager = HistoryManager.cache;
  if (manager != null) {
    manager.dispose();
  }
  HistoryManager.cache = null;
}

void _resetMergeGlobals() {
  PixivLibraryMergeGate.resetForTest(restoreAllowGuard: true);
  HistoryWriteBarrier.instance.resetForTest();
  HistoryTargetAliasRegistry.instance.resetForTest();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
        ),
      );
    }
    _workspace = await Directory.systemTemp.createTemp('pk_merge_e_root_');
    PathProviderPlatform.instance = _Paths(_workspace.path);
    await App.init(dataPathOverride: p.join(_workspace.path, 'app'));
    _savedPixivDir = appdata.settings[pixivDownloadDirSettingIndex];
    _savedDownloadDir = appdata.settings[22];
  });

  setUp(() async {
    _resetMergeGlobals();
    await _disposeHistoryManager();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[pixivDownloadDirSettingIndex] = _savedPixivDir;
    appdata.settings[22] = _savedDownloadDir;
  });

  tearDown(() async {
    await coverOwnerBindingsSettledForTesting();
    _resetMergeGlobals();
    await _disposeHistoryManager();
    setManagedDataRootOverride(null);
    setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    appdata.settings[pixivDownloadDirSettingIndex] = _savedPixivDir;
    appdata.settings[22] = _savedDownloadDir;
    LocalLibraryManager().invalidateManagedDownloads();
    for (final directory in _tempDirs) {
      try {
        if (directory.existsSync()) {
          await directory.delete(recursive: true);
        }
      } catch (_) {
        // 临时目录尽力清理；失败不掩盖测试结果，也不触碰用户目录。
      }
    }
    _tempDirs.clear();
  });

  tearDownAll(() async {
    _resetMergeGlobals();
    await _disposeHistoryManager();
    PathProviderPlatform.instance = originalPaths;
    try {
      await _workspace.delete(recursive: true);
    } catch (_) {}
  });

  group('核心映射与真实夹具', () {
    test('真实扫描 + ensureHistoryBeforeRead 生成本地复合 target/time 类型，随后按精确映射保留 type',
        () async {
      final env = await _tempDir('real_scan');
      final historyRoot = Directory(p.join(env.path, 'history_root'))
        ..createSync(recursive: true);
      final pixivRoot = p.join(env.path, 'pixiv_root');
      final library = PixivLibrary(pixivRoot);
      await library.initialize();
      final folder = await library.createFolder('源夹');
      final downloadDb = PixivLibrary.openDownloads(folder.path);
      try {
        // 1) 带 sourceKey='pixiv' 的真实下载行（CustomDownloadedItem 的 json）。
        final dir1 = p.join(folder.path, 'work101');
        Directory(dir1).createSync(recursive: true);
        File(p.join(dir1, '1.png')).writeAsBytesSync(<int>[1, 2, 3]);
        downloadDb.execute(
          'INSERT INTO download VALUES(?,?,?,?,?,?,?)',
          <Object?>[
            'pixiv101',
            '作品101',
            '作者101',
            1000,
            'work101',
            1.0,
            jsonEncode(<String, Object?>{
              'id': 'pixiv101',
              'name': '作品101',
              'title': '作品101',
              'author': '作者101',
              'subTitle': '作者101',
              'sourceKey': 'pixiv',
              'sourceName': 'Pixiv',
              'comicId': 'pixiv101',
              'chapters': <String, String>{'1': '第一话'},
              'downloadedEps': <int>[0],
              'tags': <String>[],
            }),
          ],
        );
        // 2) 没有 sourceKey 的旧式 Pixiv 本地行 → ScannedDownloadedComic，type=other(6)。
        final dir2 = p.join(folder.path, 'work102');
        Directory(dir2).createSync(recursive: true);
        File(p.join(dir2, '1.png')).writeAsBytesSync(<int>[4, 5, 6]);
        downloadDb.execute(
          'INSERT INTO download VALUES(?,?,?,?,?,?,?)',
          <Object?>[
            'pixiv102',
            '作品102',
            '作者102',
            1100,
            'work102',
            1.0,
            jsonEncode(<String, Object?>{
              'id': 'pixiv102',
              'title': '作品102',
              'author': '作者102',
              'chapters': <String>['第一话'],
              'downloadedChapters': <int>[0],
            }),
          ],
        );
      } finally {
        downloadDb.dispose();
      }

      appdata.settings[pixivDownloadDirSettingIndex] = pixivRoot;
      final otherDownload = Directory(p.join(env.path, 'other_download'))
        ..createSync(recursive: true);
      appdata.settings[22] = otherDownload.path;
      setManagedDataRootOverride(historyRoot.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();

      final items = await LocalLibraryManager().getManagedDownloads(
        forceRefresh: true,
      );
      final item101 =
          items.singleWhere((item) => item.originalId == 'pixiv101');
      final item102 =
          items.singleWhere((item) => item.originalId == 'pixiv102');
      expect(item101.id, _target(folder.libraryId, folder.id, 'pixiv101'));
      expect(item102.id, _target(folder.libraryId, folder.id, 'pixiv102'));

      await ensureHistoryBeforeRead(item101);
      await ensureHistoryBeforeRead(item102);
      final rows = manager.getAll();
      expect(rows, hasLength(2));
      final row101 = manager.find(item101.id)!;
      expect(row101.target, item101.id);
      // 真实扫描路径对这两种元数据都会先落成本地历史类型；type 8 只来自
      // 在线 Pixiv 裸 illustId（另以兼容种子验证不能按 type 猜）。
      expect(row101.type.value, HistoryType.other.value);
      // 没有 sourceKey 的历史行按真实 ensureHistoryBeforeRead 落为
      // local_work::<uuid>：它不是本次映射对象，必须保持原样。
      final localWorkTarget = rows
          .singleWhere((row) => row.target.startsWith('local_work::'))
          .target;

      // 真实 ensureHistoryBeforeRead + CustomDownloadedItem(sourceKey=pixiv)
      // 写出 sourceKey.hashCode 的本地复合行；再额外种一条 type 8 兼容行。
      final hashType = 'pixiv'.hashCode;
      final hashTarget = _target(folder.libraryId, folder.id, 'pixiv103');
      await ensureHistoryBeforeRead(
        CustomDownloadedItem(
          id: hashTarget,
          name: '作品103',
          subTitle: '作者103',
          tags: const <String>[],
          sourceKey: 'pixiv',
          sourceName: 'Pixiv',
          cover: '',
          comicId: 'pixiv103',
          downloadedEps: const <int>[0],
          chapters: const <String, String>{'1': '第一话'},
        ),
      );
      final hashRow = manager.find(hashTarget)!;
      expect(hashRow.type.value, hashType);
      expect(hashRow.target, hashTarget);
      final type8Target = _target(folder.libraryId, folder.id, 'pixiv104');
      await manager.addHistory(
        _history(
          type8Target,
          type: 8,
          time: 1300,
          title: '作品104',
          readEpisode: const <int>{1},
          maxPage: 3,
        ),
      );
      manager.dispose();

      final newA = _target('dst-lib', 'dst-folder', 'pixiv101');
      final newC = _target('dst-lib', 'dst-folder', 'pixiv103');
      final newD = _target('dst-lib', 'dst-folder', 'pixiv104');
      final mappings = <MergeHistoryMapping>[
        _mapping(item101.id, newA),
        _mapping(hashTarget, newC),
        _mapping(type8Target, newD),
      ];
      final dataPath = p.join(env.path, 'appdata');
      final store = await _writeJournal(dataPath, 'real-scan-map');
      await _armWriter('real-scan-map', <String, String>{
        for (final mapping in mappings) mapping.oldTarget: mapping.newTarget,
      });
      final result = await _apply(store, 'real-scan-map', mappings,
          roots: <String>[historyRoot.path]);
      expect(result.success, isTrue, reason: result.error);

      final db = sqlite3.open(_historyPath(historyRoot.path));
      try {
        expect(_readHistoryRow(db, item101.id), isNull);
        expect(_readHistoryRow(db, hashTarget), isNull);
        expect(_readHistoryRow(db, type8Target), isNull);
        expect(_readHistoryRow(db, newA)!.type.value, HistoryType.other.value);
        expect(_readHistoryRow(db, newC)!.type.value, hashType);
        expect(_readHistoryRow(db, newD)!.type.value, 8);
        expect(_readHistoryRow(db, localWorkTarget), isNotNull);
      } finally {
        db.dispose();
      }
    });

    test('精确映射不按 type 筛选：正文/type8/自定义 hash 均映射，无关联行、其它 DB 不动，审计只读', () async {
      final env = await _tempDir('exact_map');
      final root = Directory(p.join(env.path, 'primary'))
        ..createSync(recursive: true);
      final oldA = _target('lib-old', 'root', 'pixiv1');
      final oldB = _target('lib-old', 'root', 'pixiv2');
      final oldC = _target('lib-old', 'root', 'pixiv3');
      final newA = _target('lib-new', 'f1', 'pixiv1');
      final newB = _target('lib-new', 'f1', 'pixiv2');
      final newC = _target('lib-new', 'f1', 'pixiv3');
      final unmappedOld = _target('lib-old', 'root', 'pixiv9');
      final blockedOld = _target('lib-old', 'root', 'pixiv8');
      final db = _createHistoryDb(_historyPath(root.path));
      _insertHistory(
          db,
          _history(oldA,
              type: 6,
              time: 100,
              title: 'A',
              cover: 'ca',
              ep: 2,
              page: 20,
              readEpisode: const <int>{1, 2}));
      _insertHistory(
          db,
          _history(oldB,
              type: 8, time: 200, title: 'B', readEpisode: const <int>{3}));
      _insertHistory(
          db,
          _history(oldC,
              type: 'pixiv'.hashCode,
              time: 300,
              title: 'C',
              readEpisode: const <int>{4}));
      _insertHistory(
          db, _history(unmappedOld, type: 6, time: 400, title: '未映射旧行'));
      _insertHistory(
          db, _history(blockedOld, type: 6, time: 500, title: '冲突旧行'));
      _insertHistory(
          db, _history('pixiv1234', type: 8, time: 600, title: '在线裸 id'));
      _insertHistory(
          db, _history('local_work::abc', type: 8, time: 700, title: '本地作品'));
      _insertHistory(
          db,
          _history('local_download::other_source::x::pixiv1',
              type: 8, time: 800, title: '其它来源'));
      _insertHistory(
          db,
          _history('local_download::current_download::x',
              type: 8, time: 900, title: 'current'));
      _insertHistory(
          db,
          _history('local_download::pixiv_folder::lib-other::root::pixiv1234',
              type: 6, time: 950, title: '其它 pixiv 库'));
      db.execute(
        'INSERT INTO image_favorites VALUES(?,?,?,?,?,?)',
        <Object?>[oldA, 't', 'c', 1, 1, '{}'],
      );
      db.execute(
        'INSERT INTO image_favorites VALUES(?,?,?,?,?,?)',
        <Object?>[newB, 't', 'c', 1, 1, '{}'],
      );
      final unrelatedSnapshot = _dumpHistory(db);
      final favoriteSnapshot = _dumpTable(db, 'image_favorites');
      db.dispose();

      // 其它库（本地收藏 / 回收站）即使同根也不得被打开写。
      final localFavorite =
          File(managedDataFilePath(root.path, 'local_favorite.db'))
            ..writeAsStringSync('not-touched-favorite-bytes');
      final localTrash = File(managedDataFilePath(root.path, 'local_trash.db'))
        ..writeAsStringSync('not-touched-trash-bytes');

      final mappings = <MergeHistoryMapping>[
        _mapping(oldA, newA),
        _mapping(oldB, newB),
        _mapping(oldC, newC),
      ];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'exact-map');
      await _armWriter('exact-map', <String, String>{
        oldA: newA,
        oldB: newB,
        oldC: newC,
      }, blocked: <String>{
        blockedOld
      });
      final result = await _apply(store, 'exact-map', mappings,
          roots: <String>[root.path], blocked: <String>{blockedOld});
      expect(result.success, isTrue, reason: result.error);
      expect(result.report.mappingCount, 3);
      expect(result.report.aliasMappings, hasLength(3));
      expect(result.aliasMappings, containsPair(oldA, newA));
      expect(
          result.report.mappings.every(
              (m) => m.newTarget.startsWith('local_download::pixiv_folder::')),
          isTrue);

      final after = sqlite3.open(_historyPath(root.path));
      try {
        expect(_readHistoryRow(after, oldA), isNull);
        expect(_readHistoryRow(after, oldB), isNull);
        expect(_readHistoryRow(after, oldC), isNull);
        final rowA = _readHistoryRow(after, newA)!;
        final rowB = _readHistoryRow(after, newB)!;
        final rowC = _readHistoryRow(after, newC)!;
        expect(rowA.type.value, 6);
        expect(rowB.type.value, 8);
        expect(rowC.type.value, 'pixiv'.hashCode);
        expect(rowA.title, 'A');
        expect(rowA.cover, 'ca');
        expect(rowA.readEpisode, <int>{1, 2});
        expect(rowA.ep, 2);
        expect(rowA.page, 20);
        for (final unchanged in <String>[
          unmappedOld,
          blockedOld,
          'pixiv1234',
          'local_work::abc',
          'local_download::other_source::x::pixiv1',
          'local_download::current_download::x',
          'local_download::pixiv_folder::lib-other::root::pixiv1234',
        ]) {
          final before =
              unrelatedSnapshot.firstWhere((row) => row[0] == unchanged);
          final current = _dumpHistory(after).firstWhere(
              (row) => row[0] == unchanged,
              orElse: () => <Object?>[]);
          expect(current, before, reason: '无关行不应被改写：$unchanged');
        }
        expect(_dumpTable(after, 'image_favorites'), favoriteSnapshot);
        expect(result.report.imageFavoritesAudit!.oldTargetRowCount, 1);
        expect(result.report.imageFavoritesAudit!.newTargetRowCount, 1);
        final unmapped = result.report.unmappedOldTargets
            .map((entry) => entry.target)
            .toSet();
        expect(unmapped, containsAll(<String>[unmappedOld, blockedOld]));
        expect(
            unmapped
                .any((t) => !t.startsWith('local_download::pixiv_folder::')),
            isFalse);
        expect(favoriteSnapshot, isNotEmpty);
      } finally {
        after.dispose();
      }
      expect(localFavorite.readAsStringSync(), 'not-touched-favorite-bytes');
      expect(localTrash.readAsStringSync(), 'not-touched-trash-bytes');
    });
  });

  group('按 newTarget 聚合与确定性主行', () {
    test(
        'move/duplicate 主副库聚合：并集 readEpisode、主行 ep/page/maxPage/type、补空元数据、只清旧行',
        () async {
      final env = await _tempDir('merge_rules');
      final primaryRoot = Directory(p.join(env.path, 'primary'))..createSync();
      final secondaryRoot = Directory(p.join(env.path, 'secondary'))
        ..createSync();
      final primaryPath = _historyPath(primaryRoot.path);
      final secondaryPath = _historyPath(secondaryRoot.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final oldB = _target('old-lib', 'root', 'pixiv2');
      final oldC = _target('old-lib', 'root', 'pixiv3');
      final oldD = _target('old-lib', 'root', 'pixiv4');
      final oldX = _target('old-lib', 'root', 'pixiv5');
      final oldY = _target('old-lib', 'root', 'pixiv6');
      final new1 = _target('dst-lib', 'f1', 'pixiv1');
      final new2 = _target('dst-lib', 'f1', 'pixiv2');
      final new3 = _target('dst-lib', 'f1', 'pixiv3');
      final new4 = _target('dst-lib', 'f1', 'pixiv4');
      final new5 = _target('dst-lib', 'f1', 'pixiv5');

      final primary = _createHistoryDb(primaryPath);
      _insertHistory(
          primary,
          _history(oldA,
              type: 6,
              time: 900,
              subtitle: 's1',
              cover: 'c-old1',
              ep: 0,
              page: 0,
              maxPage: 30,
              readEpisode: const <int>{2, 4}));
      _insertHistory(
          primary,
          _history(new1,
              type: 8,
              time: 500,
              title: 'Target1',
              cover: 'c-target',
              ep: 5,
              page: 50,
              maxPage: 100,
              readEpisode: const <int>{1, 2, 3}));
      _insertHistory(
          primary,
          _history(oldD,
              type: 6,
              time: 700,
              title: 'oldD',
              ep: 9,
              page: 90,
              maxPage: 10,
              readEpisode: const <int>{5}));

      final secondary = _createHistoryDb(secondaryPath);
      _insertHistory(
          secondary,
          _history(oldB,
              type: 42,
              time: 900,
              subtitle: 's2',
              cover: 'c-old2',
              ep: 4,
              page: 40,
              maxPage: 20,
              readEpisode: const <int>{2, 4, 7}));
      _insertHistory(
          secondary,
          _history(oldC,
              type: 9,
              time: 100,
              title: 'C',
              cover: 'cC',
              ep: 2,
              page: 3,
              maxPage: 4,
              readEpisode: const <int>{9}));
      _insertHistory(
          secondary,
          _history(new3,
              type: 50,
              time: 800,
              title: 'New3',
              cover: 'c3',
              ep: 1,
              page: 2,
              maxPage: 3,
              readEpisode: const <int>{5, 6}));
      _insertHistory(secondary,
          _history(new4, type: 6, time: 50, title: 'keep-in-secondary'));
      primary.dispose();
      secondary.dispose();

      final mappings = <MergeHistoryMapping>[
        _mapping(oldA, new1),
        _mapping(oldB, new1, isDuplicate: true),
        _mapping(oldC, new2),
        _mapping(oldD, new3),
        _mapping(oldX, new4), // 只有目标行、没有 old 行：整组不动
        _mapping(oldY, new5), // 全无：不动
      ];
      final store = await _writeJournal(p.join(env.path, 'appdata'), 'rules');
      await _armWriter('rules', <String, String>{
        for (final mapping in mappings) mapping.oldTarget: mapping.newTarget,
      });
      final result = await _apply(
        store,
        'rules',
        mappings,
        roots: <String>[primaryRoot.path, secondaryRoot.path],
      );
      expect(result.success, isTrue, reason: result.error);
      expect(result.appliedGroupCount, 3);
      expect(result.report.databaseStates, hasLength(2));
      expect(
        result.report.databaseStates
            .singleWhere((state) => state.dbKey == 'primary')
            .applied,
        isTrue,
      );
      expect(
        result.report.databaseStates
            .singleWhere((state) => state.dbKey == 'secondary-1')
            .applied,
        isTrue,
      );
      expect(result.report.imageFavoritesAudit!.oldTargetRowCount, 0);

      final pdb = sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      final sdb = sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
      try {
        final row1 = _readHistoryRow(pdb, new1)!;
        expect(row1.time.millisecondsSinceEpoch, 900);
        expect(row1.type.value, 42);
        expect(row1.ep, 4);
        expect(row1.page, 40);
        expect(row1.maxPage, 20);
        expect(row1.readEpisode, <int>{1, 2, 3, 4, 7});
        expect(row1.title, 'Target1');
        expect(row1.subtitle, 's2');
        expect(row1.cover, 'c-old2');

        final row2 = _readHistoryRow(pdb, new2)!;
        expect(row2.time.millisecondsSinceEpoch, 100);
        expect(row2.type.value, 9);
        expect(row2.ep, 2);
        expect(row2.page, 3);
        expect(row2.maxPage, 4);
        expect(row2.readEpisode, <int>{9});

        final row3 = _readHistoryRow(pdb, new3)!;
        expect(row3.time.millisecondsSinceEpoch, 800);
        expect(row3.type.value, 50);
        expect(row3.ep, 1);
        expect(row3.page, 2);
        expect(row3.maxPage, 3);
        expect(row3.readEpisode, <int>{5, 6});
        expect(row3.title, 'New3');

        for (final old in <String>[oldA, oldB, oldC, oldD, oldX, oldY]) {
          expect(_readHistoryRow(pdb, old), isNull, reason: 'old 不应留下：$old');
          expect(_readHistoryRow(sdb, old), isNull, reason: '副库 old 不应留下：$old');
        }
        expect(_readHistoryRow(sdb, new1), isNull);
        expect(_readHistoryRow(sdb, new2), isNull);
        expect(_readHistoryRow(sdb, new3), isNull);
        // 没有 old 行的目标行组保持原样（甚至留在副库、不搬到主库）。
        expect(_readHistoryRow(pdb, new4), isNull);
        expect(_readHistoryRow(sdb, new4)!.title, 'keep-in-secondary');
        expect(_readHistoryRow(pdb, new5), isNull);
        expect(_readHistoryRow(sdb, new5), isNull);
        expect(_readHistoryRow(pdb, oldB), isNull);
      } finally {
        pdb.dispose();
        sdb.dispose();
      }
    });

    test(
        '主行 tie-break：time→readEpisode 长度→maxPage 非空→metadata→主库→target；较新 0 页合法完成态不回退',
        () async {
      final env = await _tempDir('tie_break');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final path = _historyPath(root.path);
      final db = _createHistoryDb(path);
      String old(String suffix) => _target('old-lib', 'root', suffix);
      String fresh(String suffix) => _target('new-lib', 'f', suffix);

      // 1) 同 time：readEpisode 多的赢，即使 page 更小。
      _insertHistory(
          db,
          _history(old('pixiv11'),
              time: 1000,
              readEpisode: const <int>{1, 2},
              ep: 5,
              page: 5,
              maxPage: 10));
      _insertHistory(
          db,
          _history(old('pixiv12'),
              time: 1000,
              readEpisode: const <int>{1},
              ep: 9,
              page: 99,
              maxPage: 20));
      // 2) 同 time/len：maxPage 非空赢。
      _insertHistory(
          db,
          _history(old('pixiv21'),
              time: 1000,
              readEpisode: const <int>{1},
              ep: 1,
              page: 2,
              title: 'C'));
      _insertHistory(
          db,
          _history(old('pixiv22'),
              time: 1000,
              readEpisode: const <int>{2},
              ep: 0,
              page: 0,
              maxPage: 12,
              title: 'D'));
      // 3) 同 time/len/maxPage：metadata 多者赢；主行缺的 cover 从下一个候选补。
      _insertHistory(
          db,
          _history(old('pixiv31'),
              time: 1000,
              readEpisode: const <int>{1},
              maxPage: 5,
              cover: 'cE'));
      _insertHistory(
          db,
          _history(old('pixiv32'),
              time: 1000,
              readEpisode: const <int>{2},
              maxPage: 6,
              title: 'F',
              subtitle: 'subF'));
      // 4) 同 time/len/metadata：主库优先。
      _insertHistory(
          db,
          _history(old('pixiv41'),
              time: 1000,
              readEpisode: const <int>{1},
              maxPage: 5,
              title: 'P',
              type: 6));
      // 5) 同库完全并列：target 字符串升序兜底（pixiv51 < pixiv52）。
      _insertHistory(
          db,
          _history(old('pixiv51'),
              time: 1000,
              readEpisode: const <int>{1},
              maxPage: 5,
              title: 'T21',
              type: 6));
      _insertHistory(
          db,
          _history(old('pixiv52'),
              time: 1000,
              readEpisode: const <int>{2},
              maxPage: 5,
              title: 'T22',
              type: 7));
      // 6) 较新但 ep/page=0（合法完成态）不能被旧的大页码行回退。
      _insertHistory(
          db,
          _history(old('pixiv61'),
              time: 2000,
              readEpisode: const <int>{1},
              ep: 0,
              page: 0,
              maxPage: 12,
              title: 'new0'));
      _insertHistory(
          db,
          _history(old('pixiv62'),
              time: 1500,
              readEpisode: const <int>{2},
              ep: 9,
              page: 99,
              maxPage: 50,
              title: 'oldbig'));
      db.dispose();

      // old('pixiv41') 的主库候选 + 副库更“看似大”的候选；
      // old('pixiv51/52') 同一组；其它组各自映射。
      final secondaryPath = _historyPath(p.join(env.path, 'secondary'));
      final sdb = _createHistoryDb(secondaryPath);
      _insertHistory(
          sdb,
          _history(old('pixiv42'),
              time: 1000,
              readEpisode: const <int>{2},
              maxPage: 7,
              title: 'S',
              type: 7));

      final mappings = <MergeHistoryMapping>[
        _mapping(old('pixiv11'), fresh('pixiv11')),
        _mapping(old('pixiv12'), fresh('pixiv11')),
        _mapping(old('pixiv21'), fresh('pixiv21')),
        _mapping(old('pixiv22'), fresh('pixiv21')),
        _mapping(old('pixiv31'), fresh('pixiv31')),
        _mapping(old('pixiv32'), fresh('pixiv31')),
        _mapping(old('pixiv41'), fresh('pixiv41')),
        _mapping(old('pixiv42'), fresh('pixiv41')),
        _mapping(old('pixiv52'), fresh('pixiv51')),
        _mapping(old('pixiv51'), fresh('pixiv51')),
        _mapping(old('pixiv61'), fresh('pixiv61')),
        _mapping(old('pixiv62'), fresh('pixiv61')),
      ];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'tie-break');
      await _armWriter('tie-break', <String, String>{
        for (final mapping in mappings) mapping.oldTarget: mapping.newTarget,
      });
      final result = await _apply(
        store,
        'tie-break',
        mappings,
        roots: <String>[
          root.path,
          Directory(p.join(env.path, 'secondary')).path
        ],
      );
      expect(result.success, isTrue, reason: result.error);

      final check = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        final len = _readHistoryRow(check, fresh('pixiv11'))!;
        expect(len.ep, 5);
        expect(len.page, 5);
        expect(len.maxPage, 10);
        expect(len.readEpisode, <int>{1, 2});

        final maxPage = _readHistoryRow(check, fresh('pixiv21'))!;
        expect(maxPage.title, 'D');
        expect(maxPage.ep, 0);
        expect(maxPage.page, 0);
        expect(maxPage.maxPage, 12);
        expect(maxPage.readEpisode, <int>{1, 2});

        final meta = _readHistoryRow(check, fresh('pixiv31'))!;
        expect(meta.title, 'F');
        expect(meta.subtitle, 'subF');
        expect(meta.cover, 'cE');
        expect(meta.maxPage, 6);
        expect(meta.readEpisode, <int>{1, 2});

        final dbPriority = _readHistoryRow(check, fresh('pixiv41'))!;
        expect(dbPriority.title, 'P');
        expect(dbPriority.type.value, 6);
        expect(dbPriority.maxPage, 5);
        expect(dbPriority.readEpisode, <int>{1, 2});

        final targetOrder = _readHistoryRow(check, fresh('pixiv51'))!;
        expect(targetOrder.title, 'T21');
        expect(targetOrder.type.value, 6);
        expect(targetOrder.maxPage, 5);
        expect(targetOrder.readEpisode, <int>{1, 2});

        final zero = _readHistoryRow(check, fresh('pixiv61'))!;
        expect(zero.ep, 0);
        expect(zero.page, 0);
        expect(zero.maxPage, 12);
        expect(zero.title, 'new0');
        expect(zero.readEpisode, <int>{1, 2});
      } finally {
        check.dispose();
      }
      expect(
          result.report.mainRowSelectionStats['readEpisodeLength'], isNotNull);
      expect(result.report.mainRowSelectionStats['maxPage'], isNotNull);
      expect(result.report.mainRowSelectionStats['metadata'], isNotNull);
      expect(result.report.mainRowSelectionStats['mainDatabasePriority'],
          isNotNull);
      expect(result.report.mainRowSelectionStats['targetOrder'], isNotNull);
      expect(result.report.mainRowSelectionStats['time'], isNotNull);
    });
  });

  group('幂等、备份与失败回滚', () {
    test('成功重跑幂等：DB 行/字节稳定、无新备份、有效备份直接复用', () async {
      final env = await _tempDir('idempotent');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final path = _historyPath(root.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f1', 'pixiv1');
      final db = _createHistoryDb(path);
      _insertHistory(
          db,
          _history(oldA,
              type: 6,
              time: 100,
              title: 'A',
              cover: 'ca',
              ep: 2,
              page: 20,
              maxPage: 30,
              readEpisode: const <int>{1, 2}));
      _insertHistory(
          db, _history('pixiv-online', type: 8, time: 150, title: '在线'));
      db.dispose();

      final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'idempotent');
      await _armWriter('idempotent', <String, String>{oldA: newA});
      final first = await _apply(store, 'idempotent', mappings,
          roots: <String>[root.path]);
      expect(first.success, isTrue, reason: first.error);
      expect(first.report.backups, hasLength(1));
      final backup = first.report.backups.single;
      expect(backup.dbKey, 'primary');
      expect(backup.attempt, 1);
      expect(backup.backupComplete, isTrue);
      expect(backup.reusedBackupFile, isFalse);
      expect(backup.fileName, 'history-primary-r1.db');
      final backupPath = first.activeBackupPathsByDbKey['primary']!;
      expect(p.join(store.historyBackupDirFor('idempotent'), backup.fileName),
          backupPath);
      expect(File(backupPath).existsSync(), isTrue);
      expect(backup.size, File(backupPath).lengthSync());
      expect(backup.sha256, _sha256File(backupPath));
      final backupDb = sqlite3.open(backupPath, mode: OpenMode.readOnly);
      try {
        expect(_readHistoryRow(backupDb, oldA), isNotNull,
            reason: '备份应是合并前快照，可独立只读打开');
        expect(_readHistoryRow(backupDb, newA), isNull);
      } finally {
        backupDb.dispose();
      }

      final snapshot = sqlite3.open(path, mode: OpenMode.readOnly);
      late List<List<Object?>> dumpBefore;
      try {
        dumpBefore = _dumpHistory(snapshot);
        expect(_readHistoryRow(snapshot, newA)!.readEpisode, <int>{1, 2});
        expect(_readHistoryRow(snapshot, oldA), isNull);
      } finally {
        snapshot.dispose();
      }
      final dbHashBefore = _sha256File(path);
      final backupHashBefore = _sha256File(backupPath);

      final second = await _apply(store, 'idempotent', mappings,
          roots: <String>[root.path]);
      expect(second.success, isTrue, reason: second.error);
      expect(second.appliedGroupCount, 0);
      expect(second.report.backups, hasLength(1));
      expect(second.report.backups.single.reusedBackupFile, isTrue);
      expect(second.report.backups.single.fileName, backup.fileName);
      expect(second.report.backups.single.attempt, backup.attempt);
      expect(second.activeBackupPathsByDbKey['primary'], backupPath);
      expect(_sha256File(backupPath), backupHashBefore);
      expect(_sha256File(path), dbHashBefore);

      final after = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(_dumpHistory(after), dumpBefore);
      } finally {
        after.dispose();
      }
      expect(
        store.listHistoryBackups('idempotent'),
        hasLength(1),
        reason: '重跑不得生成同名/新 attempt 备份',
      );
    });

    test('备份成功但主库提交前中断：重试复用有效备份，不重跑 VACUUM，旧表仍未改', () async {
      final env = await _tempDir('reuse_before_commit');
      final primaryRoot = Directory(p.join(env.path, 'primary'))..createSync();
      final secondaryRoot = Directory(p.join(env.path, 'secondary'))
        ..createSync();
      final primaryPath = _historyPath(primaryRoot.path);
      final secondaryPath = _historyPath(secondaryRoot.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final oldB = _target('old-lib', 'root', 'pixiv2');
      final newA = _target('new-lib', 'f', 'pixiv1');
      final newB = _target('new-lib', 'f', 'pixiv2');
      final pdb = _createHistoryDb(primaryPath);
      _insertHistory(pdb,
          _history(oldA, time: 10, title: 'A', readEpisode: const <int>{1}));
      pdb.dispose();
      final sdb = _createHistoryDb(secondaryPath);
      _insertHistory(sdb,
          _history(oldB, time: 20, title: 'B', readEpisode: const <int>{2}));
      sdb.dispose();

      final mappings = <MergeHistoryMapping>[
        _mapping(oldA, newA),
        _mapping(oldB, newB),
      ];
      final roots = <String>[primaryRoot.path, secondaryRoot.path];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'reuse-before');
      await _armWriter('reuse-before', <String, String>{
        oldA: newA,
        oldB: newB,
      });
      final failed = await _apply(
        store,
        'reuse-before',
        mappings,
        roots: roots,
        hook: (stage) {
          if (stage == 'backupsComplete') {
            throw StateError('simulated crash before primary commit');
          }
        },
      );
      expect(failed.success, isFalse);
      expect(failed.failedStage, 'backupsComplete');
      expect(failed.report.backups, hasLength(2));
      expect(failed.report.backups.every((b) => b.backupComplete), isTrue);
      final before = <String, String>{
        for (final backup in failed.report.backups)
          backup.dbKey: failed.activeBackupPathsByDbKey[backup.dbKey]!,
      };
      final hashes = <String, String>{
        for (final entry in before.entries) entry.key: _sha256File(entry.value),
      };

      final mid = sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      try {
        expect(_readHistoryRow(mid, oldA), isNotNull);
        expect(_readHistoryRow(mid, newA), isNull);
      } finally {
        mid.dispose();
      }
      final midSecondary = sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
      try {
        expect(_readHistoryRow(midSecondary, oldB), isNotNull);
        expect(_readHistoryRow(midSecondary, newB), isNull);
      } finally {
        midSecondary.dispose();
      }

      final resumed =
          await _apply(store, 'reuse-before', mappings, roots: roots);
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(resumed.report.backups, hasLength(2));
      expect(resumed.report.backups.every((b) => b.reusedBackupFile), isTrue);
      expect(resumed.report.backups.every((b) => b.backupComplete), isTrue);
      expect(resumed.report.mainRowSelectionStats['candidateRows'], 2);
      for (final entry in before.entries) {
        expect(resumed.activeBackupPathsByDbKey[entry.key], entry.value);
        expect(_sha256File(entry.value), hashes[entry.key]);
      }
      expect(store.listHistoryBackups('reuse-before'), hasLength(2));

      final finalPrimary = sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      final finalSecondary =
          sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
      try {
        expect(_readHistoryRow(finalPrimary, oldA), isNull);
        expect(_readHistoryRow(finalPrimary, oldB), isNull);
        expect(_readHistoryRow(finalPrimary, newA)!.title, 'A');
        expect(_readHistoryRow(finalPrimary, newB)!.title, 'B');
        expect(_readHistoryRow(finalSecondary, newB), isNull);
        expect(_readHistoryRow(finalSecondary, oldB), isNull);
      } finally {
        finalPrimary.dispose();
        finalSecondary.dispose();
      }
    });

    test('主库已提交、副库未处理的恢复窗口：重算收敛幂等、备份复用', () async {
      final env = await _tempDir('reuse_after_primary');
      final primaryRoot = Directory(p.join(env.path, 'primary'))..createSync();
      final secondaryRoot = Directory(p.join(env.path, 'secondary'))
        ..createSync();
      final primaryPath = _historyPath(primaryRoot.path);
      final secondaryPath = _historyPath(secondaryRoot.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final oldB = _target('old-lib', 'root', 'pixiv2');
      final newA = _target('new-lib', 'f', 'pixiv1');
      final newB = _target('new-lib', 'f', 'pixiv2');
      final pdb = _createHistoryDb(primaryPath);
      _insertHistory(
          pdb, _history(oldA, time: 100, readEpisode: const <int>{1}));
      _insertHistory(
          pdb, _history(newA, time: 50, readEpisode: const <int>{9}));
      pdb.dispose();
      final sdb = _createHistoryDb(secondaryPath);
      _insertHistory(
          sdb, _history(oldA, time: 100, readEpisode: const <int>{2}));
      _insertHistory(
          sdb, _history(oldB, time: 200, readEpisode: const <int>{3}));
      _insertHistory(
          sdb, _history(newA, time: 100, readEpisode: const <int>{4}));
      sdb.dispose();

      final mappings = <MergeHistoryMapping>[
        _mapping(oldA, newA),
        _mapping(oldB, newB),
      ];
      final roots = <String>[primaryRoot.path, secondaryRoot.path];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'reuse-after');
      await _armWriter('reuse-after', <String, String>{
        oldA: newA,
        oldB: newB,
      });
      final failed = await _apply(
        store,
        'reuse-after',
        mappings,
        roots: roots,
        hook: (stage) {
          if (stage == 'primaryApplied') {
            throw StateError('simulated crash after primary commit');
          }
        },
      );
      expect(failed.success, isFalse);
      expect(failed.failedStage, 'primary');
      expect(
        failed.report.databaseStates
            .singleWhere((state) => state.dbKey == 'primary')
            .applied,
        isTrue,
      );
      final primaryAfterCrash =
          sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      final secondaryAfterCrash =
          sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
      try {
        final mergedA = _readHistoryRow(primaryAfterCrash, newA)!;
        expect(mergedA.readEpisode, <int>{1, 2, 4, 9});
        expect(mergedA.time.millisecondsSinceEpoch, 100);
        expect(_readHistoryRow(primaryAfterCrash, oldA), isNull);
        expect(_readHistoryRow(primaryAfterCrash, oldB), isNull);
        // 副库尚未处理：oldA/newA/oldB 都还在（重算时必须全量收集）。
        expect(_readHistoryRow(secondaryAfterCrash, oldA), isNotNull);
        expect(_readHistoryRow(secondaryAfterCrash, newA), isNotNull);
        expect(_readHistoryRow(secondaryAfterCrash, oldB), isNotNull);
        expect(_readHistoryRow(secondaryAfterCrash, newB), isNull);
      } finally {
        primaryAfterCrash.dispose();
        secondaryAfterCrash.dispose();
      }

      final resumed =
          await _apply(store, 'reuse-after', mappings, roots: roots);
      expect(resumed.success, isTrue, reason: resumed.error);
      expect(resumed.report.backups.every((b) => b.reusedBackupFile), isTrue);
      final fp = sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      final fs = sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
      try {
        final rowA = _readHistoryRow(fp, newA)!;
        expect(rowA.readEpisode, <int>{1, 2, 4, 9});
        expect(rowA.time.millisecondsSinceEpoch, 100);
        final rowB = _readHistoryRow(fp, newB)!;
        expect(rowB.readEpisode, <int>{3});
        expect(rowB.time.millisecondsSinceEpoch, 200);
        for (final old in <String>[oldA, oldB]) {
          expect(_readHistoryRow(fp, old), isNull);
          expect(_readHistoryRow(fs, old), isNull);
        }
        expect(_readHistoryRow(fs, newA), isNull);
        expect(_readHistoryRow(fs, newB), isNull);
      } finally {
        fp.dispose();
        fs.dispose();
      }
    });

    test('备份缺失或哈希不匹配：新 attempt 另存、旧文件/旧记录保留、最终仍成功', () async {
      Future<void> runCase({required bool deleteFile}) async {
        HistoryWriteBarrier.instance.resetForTest();
        HistoryTargetAliasRegistry.instance.resetForTest();
        final env =
            await _tempDir(deleteFile ? 'backup_missing' : 'backup_mismatch');
        final root = Directory(p.join(env.path, 'primary'))..createSync();
        final path = _historyPath(root.path);
        final oldA = _target('old-lib', 'root', 'pixiv1');
        final newA = _target('new-lib', 'f', 'pixiv1');
        final db = _createHistoryDb(path);
        _insertHistory(
            db, _history(oldA, time: 10, readEpisode: const <int>{1}));
        db.dispose();
        final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
        final store =
            await _writeJournal(p.join(env.path, 'appdata'), 'backup-retry');
        await _armWriter('backup-retry', <String, String>{oldA: newA});
        final first = await _apply(
          store,
          'backup-retry',
          mappings,
          roots: <String>[root.path],
          hook: (stage) {
            if (stage == 'backupsComplete') throw StateError('crash');
          },
        );
        expect(first.success, isFalse);
        final oldBackup = first.report.backups.single;
        final oldPath = first.activeBackupPathsByDbKey['primary']!;
        expect(oldBackup.backupComplete, isTrue);
        expect(File(oldPath).existsSync(), isTrue);
        final oldRecordJson = oldBackup.toJson();
        if (deleteFile) {
          File(oldPath).deleteSync();
        } else {
          // 保留旧备份，但追加一个字节破坏大小/哈希。
          File(oldPath).writeAsBytesSync(
            <int>[...File(oldPath).readAsBytesSync(), 0],
            flush: true,
          );
        }
        final corruptedOrDeletedHash =
            File(oldPath).existsSync() ? _sha256File(oldPath) : null;

        final resumed = await _apply(store, 'backup-retry', mappings,
            roots: <String>[root.path]);
        expect(resumed.success, isTrue, reason: resumed.error);
        expect(resumed.report.backups, hasLength(2));
        final keptOld = resumed.report.backups
            .singleWhere((backup) => backup.fileName == oldBackup.fileName);
        expect(keptOld.toJson(), oldRecordJson, reason: '旧 attempt 记录不覆盖/不删除');
        final newBackup = resumed.report.backups
            .singleWhere((backup) => backup.fileName != oldBackup.fileName);
        expect(newBackup.attempt, greaterThan(oldBackup.attempt));
        final newPath = resumed.activeBackupPathsByDbKey['primary']!;
        expect(newPath, isNot(oldPath));
        expect(
            resumed.report.activeBackupByDbKey['primary'], newBackup.fileName);
        expect(File(newPath).existsSync(), isTrue);
        expect(newBackup.backupComplete, isTrue);
        expect(newBackup.size, File(newPath).lengthSync());
        expect(newBackup.sha256, _sha256File(newPath));
        // 旧文件绝不删除/覆盖：缺失态就是缺失（不复活），损坏态保留修改后的字节。
        if (deleteFile) {
          expect(File(oldPath).existsSync(), isFalse);
        } else {
          expect(File(oldPath).existsSync(), isTrue);
          expect(_sha256File(oldPath), corruptedOrDeletedHash);
        }
        final db2 = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          expect(_readHistoryRow(db2, oldA), isNull);
          expect(_readHistoryRow(db2, newA), isNotNull);
        } finally {
          db2.dispose();
        }
      }

      await runCase(deleteFile: true);
      await runCase(deleteFile: false);
    });

    test('备份失败/不可写：零 history 写入、记录失败、返回失败（D 不得切根）', () async {
      final env = await _tempDir('backup_fail');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final path = _historyPath(root.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      final db = _createHistoryDb(path);
      _insertHistory(db,
          _history(oldA, time: 10, title: 'A', readEpisode: const <int>{1}));
      final before = _dumpHistory(db);
      final bytesBefore = _sha256File(path);
      db.dispose();

      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'backup-fail');
      final blocker = File(store.historyBackupsDirPath)
        ..writeAsStringSync('not-a-directory');
      final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
      await _armWriter('backup-fail', <String, String>{oldA: newA});
      final result = await _apply(store, 'backup-fail', mappings,
          roots: <String>[root.path]);
      expect(result.success, isFalse);
      expect(result.failedStage, 'backup');
      expect(result.error, isNotNull);
      expect(
        result.report.databaseStates
            .singleWhere((state) => state.dbKey == 'primary')
            .state,
        'failed',
      );
      expect(result.report.backups.where((b) => b.backupComplete), isEmpty);
      expect(result.report.backups.last.error, isNotNull);
      expect(result.activeBackupPathsByDbKey, isEmpty);
      expect(File(store.historyBackupsDirPath).readAsStringSync(),
          'not-a-directory');

      final after = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(_dumpHistory(after), before);
        expect(_readHistoryRow(after, newA), isNull);
      } finally {
        after.dispose();
      }
      expect(_sha256File(path), bytesBefore);
      expect(blocker.existsSync(), isTrue);
    });

    test('不可读/非法历史行：计划阶段失败且不写；写入异常回滚且副库不动', () async {
      // a) readEpisode 非法整数
      final env1 = await _tempDir('parse_fail');
      final root1 = Directory(p.join(env1.path, 'primary'))..createSync();
      final path1 = _historyPath(root1.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      final db1 = _createHistoryDb(path1);
      db1.execute('''
        INSERT INTO history(target,title,subtitle,cover,time,type,ep,page,readEpisode,max_page)
        VALUES(?,?,?,?,?,?,?,?,?,?)
      ''', <Object?>[oldA, 'A', '', '', 10, 6, 0, 0, '1,not-a-number', 5]);
      final before1 = _dumpHistory(db1);
      db1.dispose();
      final store1 =
          await _writeJournal(p.join(env1.path, 'appdata'), 'parse-fail');
      await _armWriter('parse-fail', <String, String>{oldA: newA});
      final parsed = await _apply(
          store1, 'parse-fail', <MergeHistoryMapping>[_mapping(oldA, newA)],
          roots: <String>[root1.path]);
      expect(parsed.success, isFalse);
      expect(parsed.failedStage, 'plan');
      expect(parsed.report.anomalies, isNotEmpty);
      final after1 = sqlite3.open(path1, mode: OpenMode.readOnly);
      try {
        expect(_dumpHistory(after1), before1);
      } finally {
        after1.dispose();
      }

      // b) 主库写入触发器失败 → 事务回滚；副库尚未处理，旧行/新目标都不动。
      _resetMergeGlobals();
      final env2 = await _tempDir('write_fail');
      final primaryRoot = Directory(p.join(env2.path, 'primary'))..createSync();
      final secondaryRoot = Directory(p.join(env2.path, 'secondary'))
        ..createSync();
      final primaryPath = _historyPath(primaryRoot.path);
      final secondaryPath = _historyPath(secondaryRoot.path);
      final oldP = _target('old-lib', 'root', 'pixiv11');
      final oldS = _target('old-lib', 'root', 'pixiv12');
      final newP = _target('new-lib', 'f', 'pixiv11');
      final newS = _target('new-lib', 'f', 'pixiv12');
      final pdb = _createHistoryDb(primaryPath);
      _insertHistory(
          pdb, _history(oldP, time: 10, readEpisode: const <int>{1}));
      pdb.execute(
        "CREATE TRIGGER block_new_p BEFORE INSERT ON history "
        "WHEN NEW.target = '$newP' BEGIN SELECT RAISE(ABORT, 'blocked-new'); END;",
      );
      final pBefore = _dumpHistory(pdb);
      pdb.dispose();
      final sdb = _createHistoryDb(secondaryPath);
      _insertHistory(
          sdb, _history(oldS, time: 20, readEpisode: const <int>{2}));
      final sBefore = _dumpHistory(sdb);
      sdb.dispose();
      final mappings2 = <MergeHistoryMapping>[
        _mapping(oldP, newP),
        _mapping(oldS, newS),
      ];
      final store2 =
          await _writeJournal(p.join(env2.path, 'appdata'), 'write-fail');
      await _armWriter('write-fail', <String, String>{oldP: newP, oldS: newS});
      final failed = await _apply(
        store2,
        'write-fail',
        mappings2,
        roots: <String>[primaryRoot.path, secondaryRoot.path],
      );
      expect(failed.success, isFalse);
      expect(failed.failedStage, 'primary');
      expect(failed.report.backups.every((b) => b.backupComplete), isTrue);
      final afterP = sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      final afterS = sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
      try {
        expect(_dumpHistory(afterP), pBefore);
        expect(_dumpHistory(afterS), sBefore);
      } finally {
        afterP.dispose();
        afterS.dispose();
      }
    });
  });

  group('写屏障排队、alias 与旧页面延迟写', () {
    test('writer 持有期 add/save/ensure 排队不丢、删除被拒；释放后旧 target 写 newTarget 且并集不丢',
        () async {
      final env = await _tempDir('queue_writes');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      await manager.addHistory(_history(oldA,
          type: 6,
          time: 100,
          title: '旧页',
          subtitle: '旧副',
          cover: 'old-cover',
          ep: 3,
          page: 30,
          maxPage: 40,
          readEpisode: const <int>{1}));

      final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
      final store = await _writeJournal(p.join(env.path, 'appdata'), 'queue');
      await _armWriter('queue', <String, String>{oldA: newA});
      final applied =
          await _apply(store, 'queue', mappings, roots: <String>[root.path]);
      expect(applied.success, isTrue, reason: applied.error);
      expect(HistoryWriteBarrier.instance.isWriterHeld, isTrue);

      // writer 持有期间：普通异步写进入 FIFO，不立刻执行；普通同步删除直接拒绝。
      final addFuture = manager.addHistory(_history(oldA,
          type: 8,
          time: 10,
          ep: 9,
          page: 90,
          maxPage: 99,
          readEpisode: const <int>{8}));
      final saveFuture = manager.saveReadHistory(
        _history(oldA,
            type: 8,
            time: 10,
            title: '不应覆盖',
            subtitle: '不应覆盖',
            cover: '不应覆盖',
            ep: 0,
            page: 0,
            maxPage: 12,
            readEpisode: const <int>{9}),
        false,
      );
      final ensureFuture = History.ensureForLocalRead(
        target: oldA,
        type: const HistoryType(8),
        title: 'ensure 不应覆盖',
        subtitle: '',
        cover: '',
        ep: 99,
        page: 99,
      );
      await Future<void>.delayed(Duration.zero);
      expect(_isCompleted(addFuture), isFalse);
      expect(_isCompleted(saveFuture), isFalse);
      expect(_isCompleted(ensureFuture), isFalse);
      expect(manager.find(newA)!.ep, 3);
      expect(manager.find(newA)!.readEpisode, <int>{1});
      expect(
        () => manager.remove(oldA),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => manager.removeMany(<String>[oldA]),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => manager.clearHistory(),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => manager.migrateLegacyTarget(
          legacyTarget: oldA,
          newTarget: newA,
          type: const HistoryType(6),
          title: 't',
          subtitle: '',
          cover: '',
        ),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(manager.find(newA), isNotNull, reason: '删除被拒后不得清掉任何行');

      HistoryTargetAliasRegistry.instance.registerAll(applied.aliasMappings);
      await HistoryWriteBarrier.instance
          .releaseAfterCutoverAndDrain()
          .timeout(const Duration(seconds: 5));
      await addFuture.timeout(const Duration(seconds: 5));
      await saveFuture.timeout(const Duration(seconds: 5));
      final ensured = await ensureFuture.timeout(const Duration(seconds: 5));
      expect(ensured.target, newA);

      final row = manager.find(newA)!;
      expect(manager.find(oldA), isNull);
      expect(row.type.value, 6, reason: '既有主行 type 不被旧页 add/ensure 覆盖');
      expect(row.title, '旧页');
      expect(row.subtitle, '旧副');
      expect(row.cover, 'old-cover');
      expect(row.ep, 0);
      expect(row.page, 0);
      expect(row.maxPage, 12);
      expect(row.readEpisode, <int>{1, 8, 9},
          reason: '存储并集 + add + save 的并集都不能丢');
      expect(row.time.millisecondsSinceEpoch, greaterThan(100));

      // 释放后 alias 仍保留到进程结束：删除旧 target 即删除最终 newTarget。
      manager.remove(oldA);
      expect(manager.find(oldA), isNull);
      expect(manager.find(newA), isNull);
      await manager.addHistory(_history(oldA,
          type: 6, time: 20, title: '再次打开', readEpisode: const <int>{10}));
      expect(manager.find(oldA), isNull);
      expect(manager.find(newA)!.readEpisode, <int>{10});
      expect(manager.find(newA)!.title, '再次打开');

      // 非 alias 普通 target 在 idle 时照常读写。
      await manager.addHistory(_history('pixiv-online-77',
          type: 8, time: 20, title: '在线记录', readEpisode: const <int>{1}));
      expect(manager.find('pixiv-online-77')!.title, '在线记录');
    });

    test('切根后旧页面 save/add/ensure：并集累计、最新 0 页、不覆盖既有进度与主行元数据', () async {
      final env = await _tempDir('old_page_write');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      final db = _createHistoryDb(_historyPath(root.path));
      try {
        _insertHistory(
            db,
            _history(oldA,
                type: 6, time: 100, title: '旧', readEpisode: const <int>{1}));
        _insertHistory(
            db,
            _history(newA,
                type: 6,
                time: 500,
                title: 'Target',
                subtitle: 'subT',
                cover: 'coverT',
                ep: 2,
                page: 20,
                maxPage: 30,
                readEpisode: const <int>{1, 2, 3, 4}));
      } finally {
        db.dispose();
      }
      // 重新加载 manager 的连接，确保看到夹具。
      manager.dispose();
      HistoryManager.cache = null;
      final manager2 = HistoryManager();
      await manager2.init();

      final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'old-page');
      await _armWriter('old-page', <String, String>{oldA: newA});
      final applied =
          await _apply(store, 'old-page', mappings, roots: <String>[root.path]);
      expect(applied.success, isTrue, reason: applied.error);
      await _releaseWithAliases(applied.aliasMappings);
      expect(HistoryWriteBarrier.instance.isIdle, isTrue);

      // 旧页面内存里只有 {2,5}；存储的 {1,2,3,4} 不能丢；ep/page=0 是最新完成态。
      await manager2.saveReadHistory(
        _history(oldA,
            type: 8,
            time: 1,
            title: 'old',
            subtitle: 'oldsub',
            cover: 'oldcover',
            ep: 0,
            page: 0,
            maxPage: 8,
            readEpisode: const <int>{2, 5}),
        false,
      );
      var row = manager2.find(newA)!;
      expect(row.readEpisode, <int>{1, 2, 3, 4, 5});
      expect(row.ep, 0);
      expect(row.page, 0);
      expect(row.maxPage, 8);
      expect(row.type.value, 6);
      expect(row.title, 'Target');
      expect(row.subtitle, 'subT');
      expect(row.cover, 'coverT');

      // addHistory 旧页：不覆盖 ep/page/maxPage/type/元数据；readEpisode 并集；
      // 空 metadata 也不得抹掉既有非空值。
      await manager2.addHistory(_history(oldA,
          type: 8,
          time: 1,
          ep: 7,
          page: 70,
          maxPage: 70,
          readEpisode: const <int>{6}));
      row = manager2.find(newA)!;
      expect(row.readEpisode, <int>{1, 2, 3, 4, 5, 6});
      expect(row.ep, 0);
      expect(row.page, 0);
      expect(row.maxPage, 8);
      expect(row.type.value, 6);
      expect(row.title, 'Target');
      expect(row.subtitle, 'subT');
      expect(row.cover, 'coverT');

      final beforeEnsure = manager2.find(newA)!.toMap();
      final ensured = await History.ensureForLocalRead(
        target: oldA,
        type: const HistoryType(8),
        title: 'ensure title',
        subtitle: 'ensure sub',
        cover: 'ensure cover',
        ep: 9,
        page: 99,
      );
      expect(ensured.target, newA);
      expect(manager2.find(newA)!.toMap(), beforeEnsure);
      expect(manager2.find(oldA), isNull);
      expect(manager2.getAll().where((h) => h.target == oldA), isEmpty);
      expect(manager2.getAll().where((h) => h.target == newA), hasLength(1));

      final migrated = manager2.migrateLegacyTarget(
        legacyTarget: oldA,
        newTarget: newA,
        type: const HistoryType(8),
        title: 'migrate',
        subtitle: '',
        cover: '',
      );
      expect(migrated!.target, newA);
      expect(manager2.find(newA)!.toMap(), beforeEnsure,
          reason: 'alias 已解析到同一最终 target 时，migrate 只返回既有行，不改进度');

      // 删除按 alias 到 newTarget；旧行不会成为可删的目标。
      manager2.removeMany(<String>[oldA]);
      expect(manager2.find(newA), isNull);
      expect(manager2.find(oldA), isNull);

      // 目标不存在时 ensureForLocalRead 以最终 newTarget 插入，不在旧 target 建行。
      final recreated = await History.ensureForLocalRead(
        target: oldA,
        type: const HistoryType(8),
        title: '重新建立',
        subtitle: '副标题',
        cover: 'cover',
        ep: 4,
        page: 40,
      );
      expect(recreated.target, newA);
      expect(manager2.find(oldA), isNull);
      final recreatedRow = manager2.find(newA)!;
      expect(recreatedRow.type.value, 8);
      expect(recreatedRow.title, '重新建立');
      expect(recreatedRow.ep, 4);
      expect(recreatedRow.page, 40);
      expect(recreatedRow.readEpisode, isEmpty);
    });

    test('alias 传递 A→B→C（连续两轮合并同进程）：旧页 A/B 的 add/save/delete 都落 C，不复活孤儿',
        () async {
      final env = await _tempDir('two_rounds');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final targetA = _target('lib-a', 'root', 'pixiv1');
      final targetB = _target('lib-b', 'root', 'pixiv1');
      final targetC = _target('lib-c', 'root', 'pixiv1');
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      await manager.addHistory(_history(targetA,
          type: 6,
          time: 100,
          title: 'A',
          ep: 1,
          page: 1,
          maxPage: 1,
          readEpisode: const <int>{1}));

      final store1 =
          await _writeJournal(p.join(env.path, 'appdata1'), 'round-1');
      await _armWriter('round-1', <String, String>{targetA: targetB});
      final r1 = await _apply(
          store1, 'round-1', <MergeHistoryMapping>[_mapping(targetA, targetB)],
          roots: <String>[root.path]);
      expect(r1.success, isTrue, reason: r1.error);
      await _releaseWithAliases(r1.aliasMappings);
      expect(HistoryTargetAliasRegistry.instance.resolve(targetA), targetB);

      final store2 =
          await _writeJournal(p.join(env.path, 'appdata2'), 'round-2');
      await _armWriter('round-2', <String, String>{targetB: targetC});
      final r2 = await _apply(
          store2, 'round-2', <MergeHistoryMapping>[_mapping(targetB, targetC)],
          roots: <String>[root.path]);
      expect(r2.success, isTrue, reason: r2.error);
      await _releaseWithAliases(r2.aliasMappings);
      expect(HistoryTargetAliasRegistry.instance.resolve(targetA), targetC);
      expect(
          HistoryTargetAliasRegistry.instance.directTargetOf(targetA), targetB);
      expect(
          HistoryTargetAliasRegistry.instance.directTargetOf(targetB), targetC);
      expect(manager.find(targetA), isNull);
      expect(manager.find(targetB), isNull);
      expect(manager.find(targetC), isNotNull);

      final addA = manager.addHistory(_history(targetA,
          type: 8,
          time: 1,
          ep: 4,
          page: 40,
          maxPage: 70,
          readEpisode: const <int>{7}));
      final saveB = manager.saveReadHistory(
          _history(targetB,
              type: 8,
              time: 1,
              ep: 0,
              page: 0,
              maxPage: 6,
              readEpisode: const <int>{8}),
          false);
      await addA;
      await saveB;
      var row = manager.find(targetC)!;
      expect(row.readEpisode, <int>{1, 7, 8});
      expect(row.ep, 0);
      expect(row.page, 0);
      expect(row.maxPage, 6);
      expect(manager.find(targetA), isNull);
      expect(manager.find(targetB), isNull);

      final ensured = await History.ensureForLocalRead(
        target: targetA,
        type: const HistoryType(8),
        title: 'ensure',
        subtitle: '',
        cover: '',
        ep: 5,
        page: 50,
      );
      expect(ensured.target, targetC);
      expect(manager.find(targetC)!.ep, 0);

      await manager.addHistory(
          _history(targetB, type: 6, time: 1, readEpisode: const <int>{9}));
      row = manager.find(targetC)!;
      expect(row.readEpisode, <int>{1, 7, 8, 9});
      expect(manager.find(targetA), isNull);
      expect(manager.find(targetB), isNull);

      manager.remove(targetA);
      expect(manager.find(targetC), isNull);
      expect(manager.find(targetA), isNull);
      expect(manager.find(targetB), isNull);
      await manager.addHistory(_history(targetA,
          type: 6, time: 2, title: 'C-again', readEpisode: const <int>{11}));
      expect(manager.find(targetA), isNull);
      expect(manager.find(targetB), isNull);
      expect(manager.find(targetC)!.title, 'C-again');
    });

    test('alias 环与超过最大深度拒绝写入/删除并抛出可读异常；无旧孤儿', () async {
      final env = await _tempDir('alias_bad');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();

      HistoryTargetAliasRegistry.instance.registerAll(<String, String>{
        'alias-cycle-a': 'alias-cycle-b',
        'alias-cycle-b': 'alias-cycle-a',
      });
      await expectLater(
        manager.addHistory(_history('alias-cycle-a',
            type: 6, title: 'cycle', readEpisode: const <int>{1})),
        throwsA(isA<HistoryAliasResolutionException>()
            .having((error) => error.cycle, 'cycle', isTrue)),
      );
      await expectLater(
        manager.saveReadHistory(
            _history('alias-cycle-a',
                ep: 1, page: 1, readEpisode: const <int>{2}),
            false),
        throwsA(isA<HistoryAliasResolutionException>()),
      );
      await expectLater(
        manager.ensureImportAllowed,
        returnsNormally,
      );
      await expectLater(
        () => manager.readDataFromJson(<dynamic>[
          _history('alias-cycle-a', type: 6, title: 'import').toMap(),
        ]),
        throwsA(isA<HistoryAliasResolutionException>()),
      );
      expect(
        () => manager.remove('alias-cycle-a'),
        throwsA(isA<HistoryAliasResolutionException>()),
      );
      expect(manager.getAll(), isEmpty);

      HistoryTargetAliasRegistry.instance.resetForTest();
      const maxDepth = HistoryTargetAliasRegistry.maxChainDepth;
      for (var i = 0; i < maxDepth; i++) {
        HistoryTargetAliasRegistry.instance
            .register('alias-t$i', 'alias-t${i + 1}');
      }
      // 恰好 16 跳仍允许（实际落盘到 alias-t16），再加一跳拒绝。
      await manager.addHistory(_history('alias-t0',
          type: 6, time: 10, title: '16-hops', readEpisode: const <int>{1}));
      expect(manager.find('alias-t16')!.title, '16-hops');
      HistoryTargetAliasRegistry.instance
          .register('alias-t$maxDepth', 'alias-t${maxDepth + 1}');
      await expectLater(
        manager.addHistory(_history('alias-t0',
            type: 6, title: 'too-deep', readEpisode: const <int>{2})),
        throwsA(isA<HistoryAliasResolutionException>()
            .having((error) => error.cycle, 'cycle', isFalse)),
      );
      expect(manager.find('alias-t16')!.readEpisode, <int>{1});
      expect(manager.getRecent().where((h) => h.target.startsWith('alias-t')),
          hasLength(1));
      HistoryTargetAliasRegistry.instance.resetForTest();
      await manager
          .addHistory(_history('non-alias-target', type: 6, title: '正常'));
      expect(manager.find('non-alias-target')!.title, '正常');
    });

    test('冲突/未处理旧 target 拒绝旧写/删；阻断期导入进 FIFO、释放后走 alias', () async {
      final env = await _tempDir('blocked_import');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final blockedOld = _target('old-lib', 'root', 'pixiv2');
      final newA = _target('new-lib', 'f', 'pixiv1');
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      final db = _createHistoryDb(_historyPath(root.path));
      try {
        _insertHistory(db,
            _history(oldA, time: 100, title: 'A', readEpisode: const <int>{1}));
        _insertHistory(
            db,
            _history(blockedOld,
                time: 200, title: '冲突旧行', readEpisode: const <int>{2}));
        _insertHistory(
            db, _history('pixiv-online', type: 8, time: 300, title: '在线'));
      } finally {
        db.dispose();
      }
      manager.dispose();
      HistoryManager.cache = null;
      final manager2 = HistoryManager();
      await manager2.init();

      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'blocked-import');
      await _armWriter('blocked-import', <String, String>{oldA: newA},
          blocked: <String>{blockedOld});
      final applied = await _apply(
        store,
        'blocked-import',
        <MergeHistoryMapping>[_mapping(oldA, newA)],
        roots: <String>[root.path],
        blocked: <String>{blockedOld},
      );
      expect(applied.success, isTrue, reason: applied.error);
      expect(applied.aliasMappings.containsKey(blockedOld), isFalse);
      expect(
        applied.report.unmappedOldTargets.map((entry) => entry.target),
        contains(blockedOld),
      );

      // writer 持锁时导入不拒绝：同步遍历把 addHistory 交给写屏障 FIFO，
      // release 时按 alias 落 newTarget（§10.5 b）。不落旧行、不丢并集。
      expect(manager2.ensureImportAllowed, returnsNormally);
      manager2.readDataFromJson(<dynamic>[
        _history(oldA, time: 1, title: '阻断期导入', readEpisode: const <int>{9})
            .toMap(),
      ]);
      await Future<void>.delayed(Duration.zero);
      expect(manager2.find(newA)!.readEpisode, <int>{1});
      await _releaseWithAliases(applied.aliasMappings);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(manager2.find(oldA), isNull);
      expect(manager2.find(newA)!.readEpisode, <int>{1, 9});
      expect(manager2.find(newA)!.title, 'A');
      expect(manager2.getAll().where((h) => h.title == '阻断期导入'), isEmpty);
      for (final target in <String>[blockedOld]) {
        await expectLater(
          manager2.addHistory(_history(target, readEpisode: const <int>{7})),
          throwsA(isA<HistoryWriteBlocked>()),
        );
        await expectLater(
          manager2.saveReadHistory(_history(target, ep: 1, page: 1), false),
          throwsA(isA<HistoryWriteBlocked>()),
        );
        await expectLater(
          History.ensureForLocalRead(
            target: target,
            type: const HistoryType(6),
            title: 'x',
            subtitle: '',
            cover: '',
          ),
          throwsA(isA<HistoryWriteBlocked>()),
        );
        await expectLater(
          () => manager2.remove(target),
          throwsA(isA<HistoryWriteBlocked>()),
        );
        await expectLater(
          () => manager2.removeMany(<String>[target]),
          throwsA(isA<HistoryWriteBlocked>()),
        );
        await expectLater(
          () => manager2.migrateLegacyTarget(
            legacyTarget: target,
            newTarget: newA,
            type: const HistoryType(6),
            title: 'x',
            subtitle: '',
            cover: '',
          ),
          throwsA(isA<HistoryWriteBlocked>()),
        );
      }
      expect(manager2.find(blockedOld)!.title, '冲突旧行');

      // 合并完成后导入走 alias：旧 target 行不复活，新 target 只补并集/不覆盖主行。
      manager2.readDataFromJson(<dynamic>[
        _history(oldA,
            type: 8,
            time: 1,
            title: '导入标题',
            cover: '导入封面',
            readEpisode: const <int>{12}).toMap(),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final imported = manager2.find(newA)!;
      expect(manager2.find(oldA), isNull);
      expect(imported.readEpisode, <int>{1, 9, 12});
      expect(imported.ep, 0);
      expect(imported.title, 'A');
      expect(manager2.find(blockedOld)!.title, '冲突旧行');
      manager2.remove(oldA);
      expect(manager2.find(newA), isNull);
      expect(manager2.find(blockedOld), isNotNull);
    });

    test('barrier 不可重入：守卫内再次调用公共写入口抛 HistoryWriteBlocked，结束计数归零后可正常写',
        () async {
      final env = await _tempDir('barrier_reentry');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      await expectLater(
        HistoryWriteBarrier.instance.runAsyncWrite<void>(
          'reentry-target',
          (resolvedTarget) async {
            await manager.addHistory(
              _history(resolvedTarget, type: 8, title: 'reentry'),
            );
          },
        ),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(manager.find('reentry-target'), isNull);
      expect(HistoryWriteBarrier.instance.inFlightCount, 0);
      expect(HistoryWriteBarrier.instance.isIdle, isTrue);
      await manager.addHistory(
        _history('reentry-target', type: 8, title: '正常'),
      );
      expect(manager.find('reentry-target')!.title, '正常');
    });
  });

  group('HistoryManager.init 冷启动/并行与升级', () {
    test('冷启动 pending：只读 init 不等合并、不 DDL/reconcile/不建文件，可读可复用且多次调用安全',
        () async {
      final env = await _tempDir('cold_legacy');
      final root = Directory(p.join(env.path, 'history_root'))..createSync();
      final path = _historyPath(root.path);
      final target = _target('old-lib', 'root', 'pixiv1');
      final db = _createHistoryDb(path, legacyNoMaxPage: true);
      try {
        // 旧 schema 故意缺 max_page：冷启动只读不得 ALTER，也不能因此读不了。
        db.execute('''
          INSERT INTO history(target,title,subtitle,cover,time,type,ep,page,readEpisode)
          VALUES(?,?,?,?,?,?,?,?,?)
        ''', <Object?>[target, 'legacy', '', '', 123, 6, 2, 20, '1,3']);
      } finally {
        db.dispose();
      }
      final beforeHash = _sha256File(path);
      final beforeEntries = Directory(root.path)
          .listSync(recursive: true, followLinks: false)
          .map((entity) => p.relative(entity.path, from: root.path))
          .toList()
        ..sort();
      final dataPath = p.join(env.path, 'appdata');
      final store = await _writeJournal(dataPath, 'cold-legacy');
      await PixivLibraryMergeGate.installAtStartup(dataPath: dataPath);
      expect(HistoryWriteBarrier.instance.isMergePending, isTrue);
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);

      final manager = HistoryManager();
      await manager.init().timeout(const Duration(seconds: 3));
      expect(manager.isColdStartReadOnly, isTrue);
      expect(manager.isInitialized, isTrue);
      final row = manager.find(target)!;
      expect(row.title, 'legacy');
      expect(row.readEpisode, <int>{1, 3});
      expect(row.maxPage, isNull);
      expect(manager.getAll(), hasLength(1));

      final schemaDb = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        final names = schemaDb
            .select('PRAGMA table_info(history)')
            .map((row) => row['name'])
            .toSet();
        expect(names.contains('max_page'), isFalse, reason: '冷启动只读路径不得 ALTER');
        expect(
            schemaDb.select('PRAGMA integrity_check').first.values.first, 'ok');
      } finally {
        schemaDb.dispose();
      }
      final handle = manager.database;
      final afterInitEntries = Directory(root.path)
          .listSync(recursive: true, followLinks: false)
          .map((entity) => p.relative(entity.path, from: root.path))
          .toList()
        ..sort();
      expect(afterInitEntries, beforeEntries, reason: '冷启动不得创建目录/库/WAL 文件');
      expect(_sha256File(path), beforeHash, reason: '冷启动只读不得写库或 DDL');

      // 模拟 cover_startup / app_settings(10s timeout) / managed_data_root_resolver
      // 并发或重复 init：都复用同一只读句柄快速返回，绝不等合并结束。
      await Future.wait(<Future<void>>[
        manager.init(),
        manager.init(),
        manager.init(),
      ]).timeout(const Duration(seconds: 3));
      expect(identical(manager.database, handle), isTrue);
      expect(manager.find(target)!.title, 'legacy');
      expect(_sha256File(path), beforeHash);
      expect(
        Directory(root.path)
            .listSync(recursive: true, followLinks: false)
            .map((entity) => p.relative(entity.path, from: root.path))
            .toList()
          ..sort(),
        beforeEntries,
      );

      // merge/journal 活跃时，同步删除/迁移/导入都拒绝且不删旧行。
      expect(
        () => manager.remove(target),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => manager.removeMany(<String>[target]),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => manager.clearHistory(),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => manager.migrateLegacyTarget(
          legacyTarget: target,
          newTarget: _target('new-lib', 'f', 'pixiv1'),
          type: const HistoryType(6),
          title: 'x',
          subtitle: '',
          cover: '',
        ),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => manager.readDataFromJson(<dynamic>[
          _history(target, type: 6, title: 'x').toMap(),
        ]),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(manager.find(target)!.title, 'legacy');
      expect(store.journalPath, isNotEmpty);
    });

    test('冷启动 pending 且无 history.db：不创建文件；journal 清除后后续 init 升级可写', () async {
      final env = await _tempDir('cold_absent');
      final root = Directory(p.join(env.path, 'history_root'))..createSync();
      final path = _historyPath(root.path);
      final dataPath = p.join(env.path, 'appdata');
      final store = await _writeJournal(dataPath, 'cold-absent');
      await PixivLibraryMergeGate.installAtStartup(dataPath: dataPath);
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);

      final manager = HistoryManager();
      await manager.init().timeout(const Duration(seconds: 3));
      expect(manager.isColdStartReadOnly, isTrue);
      expect(File(path).existsSync(), isFalse,
          reason: '冷启动只读不创建不存在的 history.db');
      expect(manager.databases, isEmpty);
      expect(manager.getAll(), isEmpty);
      expect(manager.find('anything'), isNull);
      expect(() => manager.database, throwsA(isA<StateError>()));
      expect(
          () => manager.remove('anything'), throwsA(isA<HistoryWriteBlocked>()),
          reason: 'journal 仍在时删除被 barrier 拒绝');

      // 合并成功/收尾后 journal 被删除（本测试只模拟 barrier 判据变空闲），
      // 下一次普通 init 从冷启动只读态升级为可写并创建缺失的主库。
      File(store.journalPath).deleteSync();
      expect(HistoryWriteBarrier.instance.isMergePending, isFalse);
      // image_favorites 的同步直写也会通过 ensureWritableForDirectWrite
      // 按需升级冷启动只读句柄（无需等下一次 init）。
      ImageFavoriteManager.add(const ImageFavorite(
        'cold-start-fav',
        'cover',
        '冷启动后收藏',
        0,
        0,
        <String, dynamic>{},
      ));
      expect(ImageFavoriteManager.exist('cold-start-fav', 0, 0), isTrue);
      expect(manager.isColdStartReadOnly, isFalse);
      await manager.init().timeout(const Duration(seconds: 3));
      expect(manager.isColdStartReadOnly, isFalse);
      expect(File(path).existsSync(), isTrue);
      await manager
          .addHistory(_history('after-upgrade', type: 6, title: '升级后可写'));
      expect(manager.find('after-upgrade')!.title, '升级后可写');
      manager.remove('after-upgrade');
      expect(manager.find('after-upgrade'), isNull);
    });

    test('普通 init 在飞计入 barrier，writer 等待其完成；持有后 init 复用句柄、不写不 dispose',
        () async {
      final env = await _tempDir('init_wait');
      final root = Directory(p.join(env.path, 'history_root'))..createSync();
      final path = _historyPath(root.path);
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      final initFuture = manager.init();
      expect(HistoryWriteBarrier.instance.inFlightCount, 1,
          reason: '普通 init 必须由 runPreArmOperation 计入在飞');
      HistoryWriteBarrier.instance.arm('init-wait');
      final order = <String>[];
      unawaited(initFuture.then((_) => order.add('init-done')));
      final acquiring = HistoryWriteBarrier.instance.acquireMergeWriter();
      unawaited(acquiring.then((_) => order.add('writer-acquired')));
      expect(HistoryWriteBarrier.instance.isWriterHeld, isFalse);
      await initFuture.timeout(const Duration(seconds: 5));
      await acquiring.timeout(const Duration(seconds: 5));
      expect(order, <String>['init-done', 'writer-acquired'],
          reason: 'writer 不得在屏障前开始的普通 init 完成前取得');
      expect(HistoryWriteBarrier.instance.isWriterHeld, isTrue);
      expect(HistoryWriteBarrier.instance.inFlightCount, 0);

      final handle = manager.database;
      final hash = _sha256File(path);
      await manager.init().timeout(const Duration(seconds: 3));
      await manager.init().timeout(const Duration(seconds: 3));
      expect(identical(manager.database, handle), isTrue,
          reason: 'writer 持有期 init 必须复用既有句柄，不能重开/dispose');
      expect(manager.isColdStartReadOnly, isFalse);
      expect(_sha256File(path), hash,
          reason: 'writer 持有期 init 不得 DDL/写/reconcile');
      final queued = manager.addHistory(_history('before-arm-read', type: 8));
      await Future<void>.delayed(Duration.zero);
      expect(_isCompleted(queued), isFalse);
      expect(_sha256File(path), hash, reason: 'addHistory 在 writer 持有期排队不写');

      await HistoryWriteBarrier.instance
          .releaseAfterCutoverAndDrain()
          .timeout(const Duration(seconds: 5));
      await queued.timeout(const Duration(seconds: 5));
      expect(HistoryWriteBarrier.instance.isIdle, isTrue);
      expect(manager.find('before-arm-read'), isNotNull,
          reason: '排队写应在 release 后正常落库');
    });

    test('冷启动 pending + 后台 init 在飞 + 显式 resume：非互等超时内完成，专用连接写、释放后队列写升级',
        () async {
      final env = await _tempDir('cold_resume');
      final root = Directory(p.join(env.path, 'history_root'))..createSync();
      final path = _historyPath(root.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      final db = _createHistoryDb(path);
      try {
        _insertHistory(
            db,
            _history(oldA,
                type: 6,
                time: 100,
                title: '旧页',
                subtitle: '旧副',
                cover: 'old-cover',
                ep: 1,
                page: 1,
                maxPage: 3,
                readEpisode: const <int>{1}));
      } finally {
        db.dispose();
      }
      final beforeHash = _sha256File(path);
      final beforeEntries = Directory(root.path)
          .listSync(recursive: true, followLinks: false)
          .map((entity) => p.relative(entity.path, from: root.path))
          .toList()
        ..sort();
      final dataPath = p.join(env.path, 'appdata');
      final store = await _writeJournal(dataPath, 'cold-resume');
      await PixivLibraryMergeGate.installAtStartup(dataPath: dataPath);
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);

      // 冷启动 init 先飞起来（不 await），随后用户显式 resume 取 writer。
      final manager = HistoryManager();
      final initFuture = manager.init();
      expect(HistoryWriteBarrier.instance.inFlightCount, 0,
          reason: '冷启动只读 init 不得计入 pre-arm 在飞队列');
      await _armWriter('cold-resume', <String, String>{oldA: newA});
      await initFuture.timeout(const Duration(seconds: 3));
      expect(manager.isColdStartReadOnly, isTrue);
      expect(manager.find(oldA)!.title, '旧页');
      expect(_sha256File(path), beforeHash, reason: '冷启动 init 完成时数据库文件字节不变');
      expect(
        Directory(root.path)
            .listSync(recursive: true, followLinks: false)
            .map((entity) => p.relative(entity.path, from: root.path))
            .toList()
          ..sort(),
        beforeEntries,
      );
      final coldHandle = manager.database;

      final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
      final result = await _apply(
        store,
        'cold-resume',
        mappings,
        roots: <String>[root.path],
      ).timeout(const Duration(seconds: 10));
      expect(result.success, isTrue, reason: result.error);
      expect(HistoryWriteBarrier.instance.isWriterHeld, isTrue);
      // resume 用自己的专用连接写；管理器的冷启动只读句柄仍活着，没被 dispose。
      expect(identical(manager.database, coldHandle), isTrue);
      expect(manager.isColdStartReadOnly, isTrue);
      expect(manager.find(oldA), isNull);
      expect(manager.find(newA)!.title, '旧页');

      // draining 队列写遇到冷启动只读句柄：必须升级/改用可写句柄，不能写只读连接报错。
      final queuedSave = manager.saveReadHistory(
        _history(oldA,
            type: 8,
            time: 1,
            ep: 0,
            page: 0,
            maxPage: 9,
            readEpisode: const <int>{2}),
        false,
      );
      await Future<void>.delayed(Duration.zero);
      expect(_isCompleted(queuedSave), isFalse);

      File(store.journalPath).deleteSync();
      HistoryTargetAliasRegistry.instance.registerAll(result.aliasMappings);
      await HistoryWriteBarrier.instance
          .releaseAfterCutoverAndDrain()
          .timeout(const Duration(seconds: 10));
      await queuedSave.timeout(const Duration(seconds: 10));
      expect(HistoryWriteBarrier.instance.isIdle, isTrue);
      expect(manager.isColdStartReadOnly, isFalse,
          reason: 'draining 队列写应把冷启动只读态升级为可写');
      final row = manager.find(newA)!;
      expect(row.ep, 0);
      expect(row.page, 0);
      expect(row.maxPage, 9);
      expect(row.readEpisode, <int>{1, 2});
      expect(row.title, '旧页');
      expect(manager.find(oldA), isNull);

      await manager.init().timeout(const Duration(seconds: 3));
      await manager
          .addHistory(_history('normal-after-resume', type: 8, title: 'ok'));
      expect(manager.find('normal-after-resume')!.title, 'ok');
      expect(HistoryWriteBarrier.instance.isMergePending, isFalse);
    });
  });

  group('主副库同 target 与顺序确定性', () {
    test('主副库同 target 不同 type：只按 target 聚合，主行 type 保留且副库不留重复', () async {
      final env = await _tempDir('same_target_two_dbs');
      final primaryRoot = Directory(p.join(env.path, 'primary'))..createSync();
      final secondaryRoot = Directory(p.join(env.path, 'secondary'))
        ..createSync();
      final primaryPath = _historyPath(primaryRoot.path);
      final secondaryPath = _historyPath(secondaryRoot.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      final pdb = _createHistoryDb(primaryPath);
      _insertHistory(
          pdb,
          _history(oldA,
              type: 6,
              time: 500,
              title: 'PrimaryMain',
              readEpisode: const <int>{1, 2},
              ep: 3,
              page: 30,
              maxPage: 40));
      pdb.dispose();
      final sdb = _createHistoryDb(secondaryPath);
      _insertHistory(
          sdb,
          _history(oldA,
              type: 8,
              time: 500,
              title: 'SecondaryDup',
              readEpisode: const <int>{2},
              ep: 9,
              page: 90,
              maxPage: 99));
      _insertHistory(
          sdb,
          _history(newA,
              type: 42,
              time: 500,
              title: 'SecondaryTarget',
              readEpisode: const <int>{3},
              ep: 0,
              page: 0,
              maxPage: 1));
      sdb.dispose();

      final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'same-target');
      await _armWriter('same-target', <String, String>{oldA: newA});
      final result = await _apply(
        store,
        'same-target',
        mappings,
        roots: <String>[primaryRoot.path, secondaryRoot.path],
      );
      expect(result.success, isTrue, reason: result.error);
      final afterPrimary = sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      final afterSecondary =
          sqlite3.open(secondaryPath, mode: OpenMode.readOnly);
      try {
        final row = _readHistoryRow(afterPrimary, newA)!;
        expect(row.type.value, 6,
            reason: 'time/len/maxPage/metadata 都并列时主库候选优先');
        expect(row.title, 'PrimaryMain');
        expect(row.ep, 3);
        expect(row.page, 30);
        expect(row.maxPage, 40);
        expect(row.readEpisode, <int>{1, 2, 3});
        expect(_readHistoryRow(afterPrimary, oldA), isNull);
        expect(_readHistoryRow(afterSecondary, oldA), isNull);
        expect(_readHistoryRow(afterSecondary, newA), isNull);
      } finally {
        afterPrimary.dispose();
        afterSecondary.dispose();
      }
    });

    test('副库 history.db 不存在：不创建、不打开，报告 skipped，主库照常完成', () async {
      final env = await _tempDir('no_secondary');
      final primaryRoot = Directory(p.join(env.path, 'primary'))..createSync();
      final secondaryRoot = Directory(p.join(env.path, 'secondary'))
        ..createSync();
      final primaryPath = _historyPath(primaryRoot.path);
      final secondaryPath = _historyPath(secondaryRoot.path);
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      final db = _createHistoryDb(primaryPath);
      _insertHistory(db,
          _history(oldA, time: 10, title: 'A', readEpisode: const <int>{1}));
      db.dispose();

      final mappings = <MergeHistoryMapping>[_mapping(oldA, newA)];
      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'no-secondary');
      await _armWriter('no-secondary', <String, String>{oldA: newA});
      final result = await _apply(
        store,
        'no-secondary',
        mappings,
        roots: <String>[primaryRoot.path, secondaryRoot.path],
      );
      expect(result.success, isTrue, reason: result.error);
      expect(File(secondaryPath).existsSync(), isFalse);
      final secondaryState = result.report.databaseStates
          .singleWhere((state) => state.dbKey == 'secondary-1');
      expect(secondaryState.skipped, isTrue);
      expect(secondaryState.applied, isFalse);
      expect(
          result.report.backups.any((b) => b.dbKey == 'secondary-1'), isFalse);
      expect(result.report.backups.single.dbKey, 'primary');
      final after = sqlite3.open(primaryPath, mode: OpenMode.readOnly);
      try {
        expect(_readHistoryRow(after, newA)!.title, 'A');
        expect(_readHistoryRow(after, oldA), isNull);
      } finally {
        after.dispose();
      }
    });

    test('同输入不同映射顺序：最终数据库行完全相同（确定性分组/主行/target 排序）', () async {
      Future<List<List<Object?>>> runScenario(
        List<MergeHistoryMapping> mappings,
      ) async {
        HistoryWriteBarrier.instance.resetForTest();
        HistoryTargetAliasRegistry.instance.resetForTest();
        final env = await _tempDir('order');
        final root = Directory(p.join(env.path, 'primary'))..createSync();
        final path = _historyPath(root.path);
        final db = _createHistoryDb(path);
        final old1 = _target('old-lib', 'root', 'pixiv1');
        final old2 = _target('old-lib', 'root', 'pixiv2');
        final old3 = _target('old-lib', 'root', 'pixiv3');
        _insertHistory(db,
            _history(old1, time: 100, title: '1', readEpisode: const <int>{1}));
        _insertHistory(db,
            _history(old2, time: 100, title: '2', readEpisode: const <int>{2}));
        _insertHistory(db,
            _history(old3, time: 400, title: '3', readEpisode: const <int>{3}));
        db.dispose();
        final store = await _writeJournal(p.join(env.path, 'appdata'), 'order');
        await _armWriter('order', <String, String>{
          for (final mapping in mappings) mapping.oldTarget: mapping.newTarget,
        });
        final result =
            await _apply(store, 'order', mappings, roots: <String>[root.path]);
        expect(result.success, isTrue, reason: result.error);
        final read = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          return _dumpHistory(read);
        } finally {
          read.dispose();
        }
      }

      final old1 = _target('old-lib', 'root', 'pixiv1');
      final old2 = _target('old-lib', 'root', 'pixiv2');
      final old3 = _target('old-lib', 'root', 'pixiv3');
      final new1 = _target('new-lib', 'f', 'pixiv1');
      final new2 = _target('new-lib', 'f', 'pixiv2');
      final forward = <MergeHistoryMapping>[
        _mapping(old1, new1),
        _mapping(old2, new1),
        _mapping(old3, new2),
      ];
      final reverse = forward.reversed.toList();
      final first = await runScenario(forward);
      final second = await runScenario(reverse);
      expect(first, second);
    });
  });

  group('追补：Venera 与 image_favorites 直接写旁路', () {
    test(
        'armed/writerHeld 期 Venera 历史/图片收藏导入与 ImageFavorite add/delete 均被拒且零写入；释放后成功',
        () async {
      final env = await _tempDir('sidepath_writer');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      const initialFavorite = ImageFavorite(
        'fav-existing',
        'cover-existing',
        '旧图片收藏',
        0,
        0,
        <String, dynamic>{'k': 'v'},
      );
      ImageFavoriteManager.add(initialFavorite);
      final packageBytes = _veneraPackageBytes(
        historyRows: <List<Object?>>[
          <Object?>[
            'venera-new-target',
            'Venera 标题',
            '',
            '',
            5000,
            'venera-sidepath'.hashCode,
            2,
            3,
            '1',
            12,
            0,
          ],
        ],
        imageFavoriteRows: <List<Object?>>[
          <Object?>[
            'venera-img-target',
            '图片标题',
            '',
            '作者',
            '[]',
            '[]',
            1700000000,
            10,
            'venera-sidepath',
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'ep': 2,
                'eid': 'e2',
                'epName': '第2话',
                'maxPage': 10,
                'imageFavorites': <Map<String, Object?>>[
                  <String, Object?>{'page': 1, 'imageKey': 'k1'},
                ],
              },
            ]),
            '{}',
          ],
        ],
      );
      final db = manager.database;
      final historyBefore = _dumpHistory(db);
      final favoritesBefore = _dumpTable(db, 'image_favorites');

      HistoryWriteBarrier.instance.arm('sidepath');
      expect(HistoryWriteBarrier.instance.isArmed, isTrue);
      final armedImport = await _importVeneraBytes(env, packageBytes);
      expect(armedImport.ok, isTrue);
      expect(
        armedImport.warnings.any((warning) =>
            warning.contains('历史 导入失败') &&
            warning.contains('HistoryWriteBlocked')),
        isTrue,
        reason: '${armedImport.warnings}',
      );
      expect(
        armedImport.warnings.any((warning) =>
            warning.contains('图片收藏 导入失败') &&
            warning.contains('HistoryWriteBlocked')),
        isTrue,
        reason: '${armedImport.warnings}',
      );
      expect(_dumpHistory(db), historyBefore);
      expect(_dumpTable(db, 'image_favorites'), favoritesBefore);
      expect(
        () => ImageFavoriteManager.add(
          const ImageFavorite(
              'fav-armed', 'c', 'armed', 0, 0, <String, dynamic>{}),
        ),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => ImageFavoriteManager.delete(initialFavorite),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(_dumpTable(db, 'image_favorites'), favoritesBefore);

      await HistoryWriteBarrier.instance.acquireMergeWriter();
      expect(HistoryWriteBarrier.instance.isWriterHeld, isTrue);
      final heldImport = await _importVeneraBytes(env, packageBytes);
      expect(heldImport.ok, isTrue);
      expect(
        heldImport.warnings
            .where((warning) => warning.contains('导入失败'))
            .every((warning) => warning.contains('HistoryWriteBlocked')),
        isTrue,
      );
      expect(_dumpHistory(db), historyBefore);
      expect(_dumpTable(db, 'image_favorites'), favoritesBefore);
      expect(
        () => ImageFavoriteManager.add(
          const ImageFavorite(
              'fav-held', 'c', 'held', 0, 0, <String, dynamic>{}),
        ),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => ImageFavoriteManager.delete(initialFavorite),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(_dumpTable(db, 'image_favorites'), favoritesBefore);

      await HistoryWriteBarrier.instance
          .releaseAfterCutoverAndDrain()
          .timeout(const Duration(seconds: 5));
      expect(HistoryWriteBarrier.instance.isIdle, isTrue);
      final afterRelease = await _importVeneraBytes(env, packageBytes);
      expect(afterRelease.ok, isTrue,
          reason: afterRelease.warnings.join(' | '));
      expect(
        afterRelease.warnings.where((warning) => warning.contains('导入失败')),
        isEmpty,
        reason: '${afterRelease.warnings}',
      );
      final importedHistory = manager.find('venera-new-target')!;
      expect(importedHistory.title, 'Venera 标题');
      expect(importedHistory.time.millisecondsSinceEpoch, 5000);
      expect(importedHistory.ep, 2);
      expect(importedHistory.page, 3);
      expect(importedHistory.maxPage, 12);
      expect(importedHistory.readEpisode, <int>{1});
      expect(ImageFavoriteManager.exist('venera-img-target', 2, 1), isTrue);

      ImageFavoriteManager.add(
        const ImageFavorite(
            'fav-new', 'c-new', '新图片收藏', 1, 2, <String, dynamic>{'n': 1}),
      );
      expect(ImageFavoriteManager.exist('fav-new', 1, 2), isTrue);
      ImageFavoriteManager.delete(initialFavorite);
      expect(ImageFavoriteManager.exist('fav-existing', 0, 0), isFalse);
    });

    test('合并完成后 Venera 历史导入按 alias 传递到最终 target；image_favorites 不套 alias',
        () async {
      final env = await _tempDir('sidepath_alias');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      final oldA = _target('old-lib', 'root', 'pixiv1');
      final newA = _target('new-lib', 'f', 'pixiv1');
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      await manager.addHistory(_history(oldA,
          type: 6,
          time: 100,
          title: '旧标题',
          ep: 1,
          page: 1,
          maxPage: 3,
          readEpisode: const <int>{1}));

      final store =
          await _writeJournal(p.join(env.path, 'appdata'), 'venera-alias');
      await _armWriter('venera-alias', <String, String>{oldA: newA});
      final applied = await _apply(
        store,
        'venera-alias',
        <MergeHistoryMapping>[_mapping(oldA, newA)],
        roots: <String>[root.path],
      );
      expect(applied.success, isTrue, reason: applied.error);
      await _releaseWithAliases(applied.aliasMappings);
      expect(manager.find(oldA), isNull);
      expect(manager.find(newA), isNotNull);

      final packageBytes = _veneraPackageBytes(
        historyRows: <List<Object?>>[
          <Object?>[
            oldA,
            '来自 Venera 的新标题',
            '',
            '',
            9999,
            'venera-sidepath'.hashCode,
            4,
            44,
            '7',
            30,
            0,
          ],
        ],
        imageFavoriteRows: <List<Object?>>[
          <Object?>[
            'venera-alias-img',
            '图片',
            '',
            '',
            '[]',
            '[]',
            0,
            0,
            'venera-sidepath',
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'ep': 2,
                'imageFavorites': <Map<String, Object?>>[
                  <String, Object?>{'page': 1},
                ],
              },
            ]),
            '{}',
          ],
        ],
      );
      final outcome = await _importVeneraBytes(env, packageBytes);
      expect(outcome.ok, isTrue, reason: outcome.warnings.join(' | '));
      expect(
        outcome.warnings.where((warning) => warning.contains('导入失败')),
        isEmpty,
        reason: '${outcome.warnings}',
      );
      final row = manager.find(newA)!;
      expect(row.title, '来自 Venera 的新标题');
      expect(row.time.millisecondsSinceEpoch, 9999);
      expect(row.type.value, 'venera-sidepath'.hashCode);
      expect(row.ep, 4);
      expect(row.page, 44);
      expect(row.maxPage, 30);
      expect(row.readEpisode, <int>{1, 7});
      expect(manager.find(oldA), isNull,
          reason: 'Venera 导入不得在旧 target 上新建/更新孤儿行');
      expect(manager.getAll().where((h) => h.target == oldA), isEmpty);
      // image_favorites 不参与 §9 的 target alias 映射；导入仍按自己的 id 落库。
      expect(ImageFavoriteManager.exist('venera-alias-img', 2, 1), isTrue);
      expect(
        _dumpTable(manager.database, 'image_favorites')
            .any((row) => row.isNotEmpty && row.first == oldA),
        isFalse,
      );
    });

    test(
        'journal pending（barrier idle）时 Venera 两种导入与 ImageFavorite 写被拒；清除 journal 后恢复',
        () async {
      final env = await _tempDir('sidepath_pending');
      final root = Directory(p.join(env.path, 'primary'))..createSync();
      setManagedDataRootOverride(root.path);
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
      final manager = HistoryManager();
      await manager.init();
      const existingFavorite = ImageFavorite(
        'fav-pending-existing',
        'c',
        '旧',
        0,
        0,
        <String, dynamic>{},
      );
      ImageFavoriteManager.add(existingFavorite);
      final packageBytes = _veneraPackageBytes(
        historyRows: <List<Object?>>[
          <Object?>[
            'venera-pending-target',
            '待写入',
            '',
            '',
            100,
            'venera-sidepath'.hashCode,
            0,
            0,
            null,
            0,
            0,
          ],
        ],
        imageFavoriteRows: <List<Object?>>[
          <Object?>[
            'venera-pending-img',
            '图片',
            '',
            '',
            '[]',
            '[]',
            0,
            0,
            'venera-sidepath',
            jsonEncode(<Map<String, Object?>>[
              <String, Object?>{
                'ep': 1,
                'imageFavorites': <Map<String, Object?>>[
                  <String, Object?>{'page': 1},
                ],
              },
            ]),
            '{}',
          ],
        ],
      );
      final db = manager.database;
      final historyBefore = _dumpHistory(db);
      final favoritesBefore = _dumpTable(db, 'image_favorites');
      final dataPath = p.join(env.path, 'appdata');
      final store = await _writeJournal(dataPath, 'sidepath-pending');
      await PixivLibraryMergeGate.installAtStartup(dataPath: dataPath);
      expect(HistoryWriteBarrier.instance.isIdle, isTrue);
      expect(HistoryWriteBarrier.instance.isMergePending, isTrue);

      final pendingImport = await _importVeneraBytes(env, packageBytes);
      expect(pendingImport.ok, isTrue);
      expect(
        pendingImport.warnings.any((warning) =>
            warning.contains('历史 导入失败') &&
            warning.contains('HistoryWriteBlocked')),
        isTrue,
        reason: '${pendingImport.warnings}',
      );
      expect(
        pendingImport.warnings.any((warning) =>
            warning.contains('图片收藏 导入失败') &&
            warning.contains('HistoryWriteBlocked')),
        isTrue,
        reason: '${pendingImport.warnings}',
      );
      expect(_dumpHistory(db), historyBefore);
      expect(_dumpTable(db, 'image_favorites'), favoritesBefore);
      expect(
        () => ImageFavoriteManager.add(const ImageFavorite(
          'fav-pending-new',
          'c',
          '新',
          0,
          0,
          <String, dynamic>{},
        )),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(
        () => ImageFavoriteManager.delete(existingFavorite),
        throwsA(isA<HistoryWriteBlocked>()),
      );
      expect(_dumpTable(db, 'image_favorites'), favoritesBefore);

      File(store.journalPath).deleteSync();
      expect(HistoryWriteBarrier.instance.isMergePending, isFalse);
      final recovered = await _importVeneraBytes(env, packageBytes);
      expect(recovered.ok, isTrue, reason: recovered.warnings.join(' | '));
      expect(
        recovered.warnings.where((warning) => warning.contains('导入失败')),
        isEmpty,
        reason: '${recovered.warnings}',
      );
      expect(manager.find('venera-pending-target'), isNotNull);
      expect(ImageFavoriteManager.exist('venera-pending-img', 1, 1), isTrue);
      ImageFavoriteManager.add(
        const ImageFavorite(
            'fav-pending-new', 'c', '新', 0, 0, <String, dynamic>{}),
      );
      expect(ImageFavoriteManager.exist('fav-pending-new', 0, 0), isTrue);
      ImageFavoriteManager.delete(existingFavorite);
      expect(ImageFavoriteManager.exist('fav-pending-existing', 0, 0), isFalse);
    });

    test('新导入路径使用 pre-arm：在飞时 writer 等待其完成，不互等', () async {
      final barrier = HistoryWriteBarrier.instance;
      final entered = Completer<void>();
      final release = Completer<void>();
      final preArm = barrier.runPreArmOperation<void>(() async {
        entered.complete();
        await release.future;
      });
      await entered.future.timeout(const Duration(seconds: 3));
      expect(barrier.inFlightCount, 1);
      barrier.arm('sidepath-prearm');
      final order = <String>[];
      unawaited(preArm.then((_) => order.add('pre-arm-done')));
      final acquiring = barrier.acquireMergeWriter();
      unawaited(acquiring.then((_) => order.add('writer-acquired')));
      await Future<void>.delayed(Duration.zero);
      expect(barrier.isWriterHeld, isFalse);
      expect(order, isEmpty);
      release.complete();
      await preArm.timeout(const Duration(seconds: 5));
      await acquiring.timeout(const Duration(seconds: 5));
      expect(order, <String>['pre-arm-done', 'writer-acquired']);
      expect(barrier.isWriterHeld, isTrue);
      await barrier
          .releaseAfterCutoverAndDrain()
          .timeout(const Duration(seconds: 5));
      expect(barrier.isIdle, isTrue);
    });
  });
}
