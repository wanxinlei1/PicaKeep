// Pixiv 下载根合并：store / journal / report / manifest / 只读 SQLite 校验 /
// 目标登记与源清理原语 / 空间估算的隔离原语测试（A/B 的 B 组第一部分）。
//
// 全部夹具在系统临时目录中创建并在 tearDown 清理；不读真实 App.dataPath、
// 不初始化 PixivLibrary、不调用任何写探针、不跑真实 df/不触碰真实用户数据。
// 完整预检矩阵由后续 D 在本文件续写。

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/pixiv_library_merge.dart';
import 'package:picakeep/foundation/pixiv_library_merge_models.dart';
import 'package:picakeep/foundation/pixiv_library_merge_space.dart';
import 'package:picakeep/foundation/pixiv_library_merge_store.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/merge_temp_directory.dart';

const String _downloadTableSql = '''
CREATE TABLE download (
  id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, time INT,
  directory TEXT, size REAL, json TEXT)''';

const String _foldersTableSql = '''
CREATE TABLE pixiv_folders (
  id TEXT PRIMARY KEY, name TEXT NOT NULL, path TEXT NOT NULL,
  position INT NOT NULL, is_default INT NOT NULL DEFAULT 0,
  state TEXT NOT NULL DEFAULT 'active')''';

const String _operationsTableSql = '''
CREATE TABLE pixiv_operations (
  id TEXT PRIMARY KEY, kind TEXT NOT NULL, payload TEXT NOT NULL,
  stage TEXT NOT NULL, error TEXT)''';

late Directory _sandbox;
var _tempCounter = 0;

String _nextRoot(String label) {
  _tempCounter++;
  return p.join(_sandbox.path, '${label}_$_tempCounter');
}

String _makeLibrary(String label, {String libraryId = 'lib-test'}) {
  final root = _nextRoot(label);
  Directory(root).createSync(recursive: true);
  final db = sqlite3.open(p.join(root, 'download.db'));
  try {
    db.execute(_downloadTableSql);
    db.execute('CREATE TABLE pixiv_library (id TEXT PRIMARY KEY)');
    db.execute(_foldersTableSql);
    db.execute(
      "CREATE UNIQUE INDEX pixiv_active_folder_path "
      "ON pixiv_folders(path) WHERE state='active'",
    );
    db.execute(_operationsTableSql);
    db.execute(
        'INSERT INTO pixiv_library(id) VALUES (?)', <Object?>[libraryId]);
    db.execute(
      "INSERT INTO pixiv_folders(id,name,path,position,is_default) "
      "VALUES ('root','主目录','.',0,1)",
    );
  } finally {
    db.dispose();
  }
  return root;
}

String _rootLibraryId(String root) {
  final db = sqlite3.open(p.join(root, 'download.db'), mode: OpenMode.readOnly);
  try {
    return db.select('SELECT id FROM pixiv_library').single['id'].toString();
  } finally {
    db.dispose();
  }
}

void _insertFolderRow(
  String root, {
  required String id,
  required String name,
  required String path,
  required int position,
  String state = 'active',
  int isDefault = 0,
}) {
  final db = sqlite3.open(p.join(root, 'download.db'));
  try {
    db.execute(
      'INSERT INTO pixiv_folders(id,name,path,position,is_default,state) '
      'VALUES(?,?,?,?,?,?)',
      <Object?>[id, name, path, position, isDefault, state],
    );
  } finally {
    db.dispose();
  }
}

/// 创建活动子 folder（根行 + 目录 + 子库 + identity）；可用于构造正常夹具，
/// 也可通过表格/identity 参数构造缺表/身份不匹配的负例。
String _addFolder(
  String root, {
  required String id,
  required String name,
  required int position,
  bool createDirectory = true,
  bool createDatabaseFile = true,
  bool createDownloadTable = true,
  bool createIdentityTable = true,
  int identityRows = 1,
  String? identityLibraryId,
  String? identityFolderId,
  String state = 'active',
  int isDefault = 0,
  String? pathOverride,
}) {
  _insertFolderRow(
    root,
    id: id,
    name: name,
    path: pathOverride ?? name,
    position: position,
    state: state,
    isDefault: isDefault,
  );
  final dir = Directory(p.join(root, pathOverride ?? name));
  if (!createDirectory) return dir.path;
  dir.createSync(recursive: true);
  if (!createDatabaseFile) return dir.path;
  final db = sqlite3.open(p.join(dir.path, 'download.db'));
  try {
    if (createDownloadTable) db.execute(_downloadTableSql);
    if (createIdentityTable) {
      db.execute(
        'CREATE TABLE pixiv_folder_identity(library_id TEXT, folder_id TEXT)',
      );
      final libraryId = identityLibraryId ?? _rootLibraryId(root);
      for (var i = 0; i < identityRows; i++) {
        db.execute(
          'INSERT INTO pixiv_folder_identity(library_id, folder_id) VALUES(?,?)',
          <Object?>[libraryId, identityFolderId ?? id],
        );
      }
    }
  } finally {
    db.dispose();
  }
  return dir.path;
}

void _insertRow(
  String folderDir, {
  required String id,
  String title = 'title',
  String subtitle = '',
  int? time,
  required String directory,
  num? size,
  String json = '{}',
}) {
  final db = sqlite3.open(p.join(folderDir, 'download.db'));
  try {
    db.execute(
      'INSERT INTO download(id,title,subtitle,time,directory,size,json) '
      'VALUES(?,?,?,?,?,?,?)',
      <Object?>[id, title, subtitle, time, directory, size, json],
    );
  } finally {
    db.dispose();
  }
}

void _insertOperation(
  String root, {
  required String id,
  String kind = 'transfer',
  String payload = '{}',
  String stage = 'prepared',
}) {
  final db = sqlite3.open(p.join(root, 'download.db'));
  try {
    db.execute(
      'INSERT INTO pixiv_operations(id,kind,payload,stage,error) '
      'VALUES(?,?,?,?,NULL)',
      <Object?>[id, kind, payload, stage],
    );
  } finally {
    db.dispose();
  }
}

MergeSourceRowSnapshot _snapshotOf(String folderDir, String id) {
  final db = sqlite3.open(
    p.join(folderDir, 'download.db'),
    mode: OpenMode.readOnly,
  );
  try {
    final rows = db.select('SELECT * FROM download WHERE id=?', <Object?>[id]);
    return MergeSourceRowSnapshot.fromRow(
      Map<String, Object?>.from(rows.single),
    );
  } finally {
    db.dispose();
  }
}

List<String> _treeDigest(String root, {bool skipShm = false}) {
  final entries = <String>[];
  final dir = Directory(root);
  if (!dir.existsSync()) return entries;
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    final rel = p.relative(entity.path, from: root).replaceAll('\\', '/');
    if (entity is Directory) {
      entries.add('D $rel');
    } else if (entity is File) {
      if (skipShm && rel.endsWith('-shm')) continue;
      entries.add('F $rel ${sha256.convert(entity.readAsBytesSync())}');
    } else if (entity is Link) {
      entries.add('L $rel');
    }
  }
  entries.sort();
  return entries;
}

int _rowCount(String folderDir, {String table = 'download'}) {
  final db = sqlite3.open(
    p.join(folderDir, 'download.db'),
    mode: OpenMode.readOnly,
  );
  try {
    return (db.select('SELECT count(*) AS n FROM $table').single['n'] as int);
  } finally {
    db.dispose();
  }
}

Map<String, Object?> _readRow(String folderDir, String id) {
  final db = sqlite3.open(
    p.join(folderDir, 'download.db'),
    mode: OpenMode.readOnly,
  );
  try {
    return Map<String, Object?>.from(
      db.select('SELECT * FROM download WHERE id=?', <Object?>[id]).single,
    );
  } finally {
    db.dispose();
  }
}

MergeJournal _journal(
  String mergeId, {
  MergePhase phase = MergePhase.items,
  bool targetWritesStarted = false,
  bool historyBarrierArmed = false,
  List<MergeItemPlan> items = const <MergeItemPlan>[],
  List<MergeFolderPlan> folders = const <MergeFolderPlan>[],
  MergeHistoryReport history = const MergeHistoryReport(),
  Map<String, Object?> extra = const <String, Object?>{},
}) {
  return MergeJournal(
    mergeId: mergeId,
    createdAt: 1700000000000,
    updatedAt: 1700000000001,
    phase: phase,
    sourceRoot: '/src/library',
    targetRoot: '/dst/library',
    sourceLibraryId: 'lib-src',
    targetLibraryId: 'lib-dst',
    planFingerprint: 'fingerprint-abc',
    targetWritesStarted: targetWritesStarted,
    guards: <String, Object?>{
      'historyBarrierArmed': historyBarrierArmed,
      'customGuard': 'keep-me',
    },
    folders: folders,
    items: items,
    history: history,
    cutover: const <String, Object?>{'locationsDigest': 'loc-digest'},
    locations: const <String, Object?>{
      'roots': <String>['/src/library']
    },
    ownedPaths: const <String, Object?>{
      'ownedProbes': <String>['/dst/library/.pixiv_merge_probe_m'],
    },
    stopRequested: false,
    partial: false,
    reportPath: '/app/pixiv_library_merge/reports/$mergeId.json',
    extra: extra,
  );
}

MergeReport _report(
  String mergeId, {
  int updatedAt = 1000,
  int generatedAt = 900,
  bool partial = false,
  MergePhase phase = MergePhase.reporting,
  List<MergeItemPlan> items = const <MergeItemPlan>[],
  List<MergeRetainedItem> retainedItems = const <MergeRetainedItem>[],
}) {
  return MergeReport(
    mergeId: mergeId,
    generatedAt: generatedAt,
    updatedAt: updatedAt,
    partial: partial,
    phase: phase,
    sourceRoot: '/src/library',
    targetRoot: '/dst/library',
    currentRoot: partial ? '/src/library' : '/dst/library',
    appVersion: '1.0.0+1',
    stopRequested: false,
    targetWritesStarted: true,
    summary: MergeSummary.fromItems(items, moveBytes: 100, copiedBytes: 50),
    items: items,
    retainedItems: retainedItems,
    retainedCounts: MergeRetainedCounts.fromItems(retainedItems),
    folders: const <MergeFolderPlan>[],
    history: const MergeHistoryReport(),
    errors: const <String>[],
    ownedResidualPaths: const <String>[],
    managedFilesExcluded: const <String>[],
  );
}

MergeItemPlan _item(String workId,
    {MergeItemState state = MergeItemState.move}) {
  return MergeItemPlan(
    itemKey: 'root|$workId',
    workId: workId,
    rowId: workId,
    title: '作品 $workId',
    sourceFolderId: 'root',
    sourceName: workId,
    sourcePath: '/src/library/$workId',
    state: state,
    reason: state == MergeItemState.move ? 'moved' : state.wire,
  );
}

MergeRetainedItem _retained(String key) {
  return MergeRetainedItem(
    retainedKey: key,
    side: MergeSide.source,
    kind: MergeRetainedKind.duplicate,
    reason: 'duplicateInTarget',
    sourcePath: '/src/library/$key',
    targetPath: '/dst/library/$key',
    sourceExists: true,
    sourceAccessible: true,
    exportable: true,
  );
}

PixivEntityManifest _singleImageManifest(List<int> bytes) {
  final digest = sha256.convert(bytes).toString();
  return PixivEntityManifest(
    form: PixivForm.singleImage,
    entries: <PixivManifestEntry>[
      PixivManifestEntry(
        path: 'illust.jpg',
        size: bytes.length,
        sha256: digest,
        isDirectory: false,
      ),
    ],
    wholeFileBytes: bytes.length,
    wholeFileSha256: digest,
  );
}

// ---------------------------------------------------------------------------
// D 预检矩阵 helpers（全部只读、注入 dataPath/设置快照，不读真实 App.dataPath）
// ---------------------------------------------------------------------------

String _pfJson(String id, {String? name}) {
  final illust = id.startsWith('pixiv') ? id.substring(5) : id;
  return jsonEncode(<String, Object?>{
    'id': id,
    'comicId': illust,
    'name': name ?? '作品 $id',
    'subTitle': '',
    'tags': <String>[],
    'sourceKey': 'pixiv',
    'sourceName': 'pixiv',
    'cover': '',
    'downloadedEps': <int>[],
    'comicSize': 0.0,
  });
}

Uint8List _pfZip(Map<String, List<int>> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.addFile(ArchiveFile.bytes(entry.key, entry.value));
  }
  return Uint8List.fromList(
    ZipEncoder().encode(archive,
        level: 6, modified: DateTime.utc(2020, 1, 1)),
  );
}

Future<String> _pfWork(
  String folderDir, {
  required String id,
  required String name,
  required String form,
  String content = 'v1',
  int time = 1700000000000,
  Map<String, List<int>>? files,
}) async {
  final path = p.join(folderDir, name);
  final bytes = utf8.encode('$content-$id');
  switch (form) {
    case 'dir':
      Directory(path).createSync(recursive: true);
      final map = files ??
          <String, List<int>>{
            '001.jpg': bytes,
            'cover.jpg': utf8.encode('cover-$content-$id'),
          };
      for (final entry in map.entries) {
        final f = File(p.join(path, entry.key));
        f.parent.createSync(recursive: true);
        f.writeAsBytesSync(entry.value, flush: true);
      }
      break;
    case 'zip':
      File(path)
          .writeAsBytesSync(_pfZip(files ?? <String, List<int>>{'001.jpg': bytes}),
              flush: true);
      break;
    case 'image':
      File(path).writeAsBytesSync(bytes, flush: true);
      break;
  }
  _insertRow(folderDir,
      id: id,
      title: '作品$id',
      directory: name,
      json: _pfJson(id, name: '作品$id'),
      time: time,
      size: bytes.length);
  return path;
}

String _pfData([String label = 'pf_data']) {
  final root = _nextRoot(label);
  Directory(root).createSync(recursive: true);
  return root;
}

PixivLibraryMergeOptions _pfOptions(
  String dataPath,
  String from, {
  PixivMergeSpaceProbe? probe,
  List<String>? ordinaryRoots,
  bool taskRunning = false,
  bool locked = false,
  List<PixivLibraryMergeTaskSnapshot>? tasks,
}) {
  return PixivLibraryMergeOptions(
    dataPath: dataPath,
    readConfiguredPixivRoot: () => from,
    readConfiguredDownloadRoot: () => '',
    ordinaryDownloadRoots: ordinaryRoots ?? <String>[p.join(dataPath, 'download')],
    historyDataRoots: <String>[dataPath],
    appVersion: 'test',
    downloadTasks: tasks ?? const <PixivLibraryMergeTaskSnapshot>[],
    downloadMigrationLocked: locked,
    migrationTaskRunning: taskRunning,
    spaceProbe: probe ?? (_) async => 1 << 40,
  );
}

Future<PixivLibraryMergePreflight> _pfRun(
  String dataPath,
  String from,
  String to, {
  PixivLibraryMergeOptions? options,
}) {
  return preflightPixivLibraryMerge(
    from: from,
    to: to,
    options: options ?? _pfOptions(dataPath, from),
  );
}

List<String> _pfCodes(PixivLibraryMergePreflight pre) =>
    pre.blockers.map((b) => b.code).toList();

void _pfLocations(
  String dataPath, {
  List<String> roots = const <String>[],
  Map<String, String> redirects = const <String, String>{},
  List<String> residualRoots = const <String>[],
}) {
  File(p.join(dataPath, 'pixiv_library_locations.json')).writeAsStringSync(
    jsonEncode(<String, Object?>{
      'roots': roots,
      'redirects': redirects,
      'residualRoots': residualRoots,
    }),
    flush: true,
  );
}

String? _pfTargetName(PixivLibraryMergePreflight pre, String sourceFolderId) {
  for (final folder in pre.folders) {
    if (folder.sourceFolderId == sourceFolderId) return folder.targetName;
  }
  return null;
}

/// 在指定路径创建最小合法 Pixiv 库夹具（供 alias/dataPath 指定位置使用）。
String _pfMakeLibraryAt(String root, {String libraryId = 'lib-test'}) {
  Directory(root).createSync(recursive: true);
  final db = sqlite3.open(p.join(root, 'download.db'));
  try {
    db.execute(_downloadTableSql);
    db.execute('CREATE TABLE pixiv_library (id TEXT PRIMARY KEY)');
    db.execute(_foldersTableSql);
    db.execute(
      "CREATE UNIQUE INDEX pixiv_active_folder_path "
      "ON pixiv_folders(path) WHERE state='active'",
    );
    db.execute(_operationsTableSql);
    db.execute('INSERT INTO pixiv_library(id) VALUES (?)', <Object?>[libraryId]);
    db.execute(
      "INSERT INTO pixiv_folders(id,name,path,position,is_default) "
      "VALUES ('root','主目录','.',0,1)",
    );
  } finally {
    db.dispose();
  }
  return root;
}

final List<String> _pfAliases = <String>[];

/// 创建目录别名：Windows 用 junction（mklink /J，无需管理员），POSIX 用 Link。
/// 测试后 tearDown 先删除别名本身，再删沙箱。
String _pfCreateAlias(String linkPath, String targetPath) {
  Directory(p.dirname(linkPath)).createSync(recursive: true);
  var created = false;
  if (Platform.isWindows) {
    final result = Process.runSync(
      Platform.environment['COMSPEC'] ?? 'cmd.exe',
      <String>['/c', 'mklink', '/J', '"$linkPath"', '"$targetPath"'],
    );
    created = result.exitCode == 0;
  } else {
    Link(linkPath).createSync(targetPath);
    created = true;
  }
  if (!created) {
    Link(linkPath).createSync(targetPath);
  }
  _pfAliases.add(linkPath);
  return linkPath;
}

void main() {
  setUpAll(() {
    if (Platform.isWindows) {
      // 与既有 pixiv_library_test 一致：Windows 测试用仓库 windows/sqlite3.dll。
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
        ),
      );
    }
  });

  setUp(() async {
    _pfAliases.clear();
    _sandbox = await createMergeTempDirectory('pk_merge_preflight_');
    _tempCounter = 0;
  });

  tearDown(() async {
    for (final alias in List<String>.of(_pfAliases)) {
      try {
        if (FileSystemEntity.typeSync(alias, followLinks: false) ==
            FileSystemEntityType.link) {
          await Link(alias).delete();
        }
      } catch (_) {}
    }
    _pfAliases.clear();
    try {
      if (_sandbox.existsSync()) await _sandbox.delete(recursive: true);
    } catch (_) {
      // Windows 上若夹具未关连接，清理失败也不掩盖真正的断言失败。
    }
  });

  group('MergeJournalStore journal', () {
    test('journal 模型/JSON 往返：plan 字段、guards 镜像与未知字段保留', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-roundtrip'));
      const history = MergeHistoryReport(
        backups: <MergeHistoryBackup>[
          MergeHistoryBackup(
            dbKey: 'primary',
            attempt: 1,
            fileName: 'history-primary-r1.db',
            backupComplete: true,
            size: 4096,
            sha256: 'abc',
          ),
        ],
        mappingCount: 1,
        mappings: <MergeHistoryMapping>[
          MergeHistoryMapping(
            oldTarget: 'local_download::pixiv_folder::lib-src::root::pixiv1',
            newTarget: 'local_download::pixiv_folder::lib-dst::root::pixiv1',
            itemKey: 'root|pixiv1',
          ),
        ],
      );
      final folders = <MergeFolderPlan>[
        const MergeFolderPlan(
          sourceFolderId: 'root',
          sourceName: '主目录',
          targetFolderId: 'root',
          targetName: '主目录',
          targetPath: '.',
          targetPosition: 0,
        ),
        const MergeFolderPlan(
          sourceFolderId: 'src-f',
          sourceName: '夹子',
          targetFolderId: 'new-uuid',
          targetName: '夹子（合并）',
          targetPath: '夹子（合并）',
          targetPosition: 3,
          isNew: true,
          createdByMerge: true,
        ),
      ];
      final items = <MergeItemPlan>[
        _item('pixiv1'),
      ];
      final original = _journal(
        'merge-1',
        historyBarrierArmed: true,
        targetWritesStarted: true,
        folders: folders,
        items: items,
        history: history,
        extra: const <String, Object?>{
          'futureField': <String, Object?>{'k': 1}
        },
      );

      await store.writeJournal(original);
      expect(File(store.journalPath).existsSync(), isTrue);
      expect(File(store.journalPartPath).existsSync(), isFalse);

      final decoded =
          jsonDecode(File(store.journalPath).readAsStringSync()) as Map;
      expect(decoded['schemaVersion'], kPixivLibraryMergeJournalSchemaVersion);
      expect(decoded['mergeId'], 'merge-1');
      expect(decoded['phase'], 'items');
      expect(decoded['sourceRoot'], '/src/library');
      expect(decoded['targetRoot'], '/dst/library');
      expect(decoded['targetWritesStarted'], isTrue);
      final guards = decoded['guards'] as Map;
      expect(guards['mergeId'], 'merge-1');
      expect(guards['sourceRoot'], '/src/library');
      expect(guards['targetRoot'], '/dst/library');
      expect(guards['phase'], 'items');
      expect(guards['active'], isTrue);
      expect(guards['targetWritesStarted'], isTrue);
      expect(guards['historyBarrierArmed'], isTrue);
      expect(guards['customGuard'], 'keep-me');
      expect(decoded['futureField'], <String, Object?>{
        'k': 1,
      });

      final result = store.readJournal();
      expect(result.state, MergeJournalReadState.valid);
      expect(result.isValid, isTrue);
      final reread = result.journal!;
      expect(reread.mergeId, 'merge-1');
      expect(reread.phase, MergePhase.items);
      expect(reread.sourceLibraryId, 'lib-src');
      expect(reread.targetLibraryId, 'lib-dst');
      expect(reread.planFingerprint, 'fingerprint-abc');
      expect(reread.createdAt, 1700000000000);
      expect(reread.updatedAt, 1700000000001);
      expect(reread.targetWritesStarted, isTrue);
      expect(reread.historyBarrierArmed, isTrue);
      expect(reread.guards['customGuard'], 'keep-me');
      expect(reread.folders, hasLength(2));
      expect(reread.folders[1].targetFolderId, 'new-uuid');
      expect(reread.items.single.workId, 'pixiv1');
      expect(reread.history.mappings.single.newTarget, contains('lib-dst'));
      expect(reread.history.backups.single.sha256, 'abc');
      expect(reread.extra['futureField'], <String, Object?>{'k': 1});
      expect(
          reread.toJson(), equals(jsonDecode(jsonEncode(original.toJson()))));
      expect(store.readJournalRaw(), equals(decoded));

      final status = store.readJournalStatusOnly();
      expect(status.state, MergeJournalReadState.valid);
      expect(status.exists, isTrue);
      expect(status.mergeId, 'merge-1');
      expect(status.sourceRoot, '/src/library');
      expect(status.targetRoot, '/dst/library');
      expect(status.phase, MergePhase.items);
      expect(status.schemaVersion, 1);
      expect(status.targetWritesStarted, isTrue);
      expect(status.historyBarrierArmed, isTrue);
      expect(status.hasPartFile, isFalse);
    });

    test('updateJournal 原子更新 phase/items 并同步 guards、updatedAt', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-update'));
      await store.writeJournal(
        _journal('merge-update', items: <MergeItemPlan>[_item('pixiv1')]),
      );
      final updated = await store.updateJournal(
        (current) => current.copyWith(
          phase: MergePhase.history,
          targetWritesStarted: true,
          historyBarrierArmed: true,
          items: <MergeItemPlan>[...current.items, _item('pixiv2')],
        ),
        nowMs: 1700000009999,
      );
      expect(updated.phase, MergePhase.history);
      expect(updated.targetWritesStarted, isTrue);
      expect(updated.historyBarrierArmed, isTrue);
      expect(updated.updatedAt, 1700000009999);
      expect(updated.items, hasLength(2));
      final reread = store.readJournal().journal!;
      expect(reread.phase, MergePhase.history);
      expect(reread.targetWritesStarted, isTrue);
      expect(reread.historyBarrierArmed, isTrue);
      expect(reread.items.map((item) => item.workId), <String>[
        'pixiv1',
        'pixiv2',
      ]);
      final raw = store.readJournalRaw()!;
      expect((raw['guards'] as Map)['phase'], 'history');
      expect((raw['guards'] as Map)['targetWritesStarted'], isTrue);
      expect((raw['guards'] as Map)['historyBarrierArmed'], isTrue);
      expect(File(store.journalPartPath).existsSync(), isFalse);
    });

    test('原子写失败不破坏旧 journal；.part 永不会被误读', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-atomic'));
      await store.writeJournal(_journal('merge-atomic'));
      final oldBytes = File(store.journalPath).readAsBytesSync();
      // 用目录占住 .part：写 .part 必然失败，正式 journal 必须保持旧内容。
      Directory(store.journalPartPath).createSync();
      try {
        await expectLater(
          store.writeJournal(
              _journal('merge-atomic', phase: MergePhase.cutover)),
          throwsA(isA<FileSystemException>()),
        );
        final after = store.readJournal();
        expect(after.state, MergeJournalReadState.valid);
        expect(after.journal!.phase, MergePhase.items);
        expect(File(store.journalPath).readAsBytesSync(), equals(oldBytes));
        expect(store.readJournalStatusOnly().phase, MergePhase.items);
      } finally {
        Directory(store.journalPartPath).deleteSync(recursive: true);
      }

      // 崩溃遗留的 .part（垃圾 JSON）不被读成 journal/状态。
      File(store.journalPartPath).writeAsStringSync('{"garbage":');
      final status = store.readJournalStatusOnly();
      expect(status.state, MergeJournalReadState.valid);
      expect(status.hasPartFile, isTrue);
      expect(store.readJournal().journal!.phase, MergePhase.items);
      expect(store.readJournalRaw()!['phase'], 'items');
      expect(await store.cleanupOwnPartFiles(), 1);
      expect(File(store.journalPartPath).existsSync(), isFalse);
      expect(File(store.journalPath).readAsBytesSync(), equals(oldBytes));
    });

    test('只有 .part 没有 journal：状态 missing、清理仅删自有 .part', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-only-part'));
      Directory(store.baseDir).createSync(recursive: true);
      await File(store.journalPartPath).writeAsString('{"schemaVersion":1}');
      final status = store.readJournalStatusOnly();
      expect(status.state, MergeJournalReadState.missing);
      expect(status.exists, isFalse);
      expect(status.hasPartFile, isTrue);
      expect(store.readJournal().state, MergeJournalReadState.missing);
      expect(store.readJournalRaw(), isNull);
      await expectLater(
        store.updateJournal((current) => current),
        throwsA(isA<MergeJournalMissingException>()),
      );
      expect(File(store.journalPath).existsSync(), isFalse);
      expect(await store.cleanupOwnPartFiles(), 1);
      expect(File(store.journalPartPath).existsSync(), isFalse);
      expect(Directory(store.baseDir).listSync(), isEmpty);
    });

    test('损坏 journal：状态可区分、原字节不删不改、update/archive/clear 都拒绝', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-corrupt'));
      Directory(store.baseDir).createSync(recursive: true);
      final corruptBytes = utf8.encode('{"schemaVersion": 1, "mergeId": "x",');
      File(store.journalPath).writeAsBytesSync(corruptBytes);

      final result = store.readJournal();
      expect(result.state, MergeJournalReadState.corrupt);
      expect(result.isValid, isFalse);
      expect(result.exists, isTrue);
      expect(result.journal, isNull);
      expect(result.error, isNotNull);
      final status = store.readJournalStatusOnly();
      expect(status.state, MergeJournalReadState.corrupt);
      expect(status.exists, isTrue);
      expect(status.isCorrupt, isTrue);
      expect(status.blocksWrites, isTrue);
      expect(status.mergeId, isNull);
      expect(
          store.readJournalRaw, throwsA(isA<MergeJournalCorruptException>()));
      await expectLater(
        store.updateJournal((current) => current),
        throwsA(isA<MergeJournalCorruptException>()),
      );
      await expectLater(
        store.writeJournal(_journal('replace-attempt')),
        throwsA(isA<MergeJournalCorruptException>()),
      );
      expect(File(store.journalPath).readAsBytesSync(), equals(corruptBytes));
      await expectLater(
        store.archiveJournal(),
        throwsA(isA<MergeJournalCorruptException>()),
      );
      await expectLater(
        store.clearJournal(mergeId: 'x'),
        throwsA(isA<MergeJournalCorruptException>()),
      );
      expect(File(store.journalPath).readAsBytesSync(), equals(corruptBytes));
      expect(await store.cleanupOwnPartFiles(), 0);
      expect(File(store.journalPath).readAsBytesSync(), equals(corruptBytes));
    });

    test('schema 字段不合规或版本不支持：都不算 valid，损坏文件被保留', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-schema'));
      Directory(store.baseDir).createSync(recursive: true);
      final validMap = _journal('merge-schema').toJson();

      final missingGuards = Map<String, Object?>.from(validMap)
        ..remove('guards');
      File(store.journalPath).writeAsStringSync(jsonEncode(missingGuards));
      var bytes = File(store.journalPath).readAsBytesSync();
      var result = store.readJournal();
      expect(result.state, MergeJournalReadState.corrupt);
      expect(store.readJournalStatusOnly().exists, isTrue);
      expect(store.readJournalStatusOnly().isValid, isFalse);
      expect(File(store.journalPath).readAsBytesSync(), equals(bytes));

      final mismatched = Map<String, Object?>.from(validMap)
        ..['guards'] = <String, Object?>{
          ...(validMap['guards'] as Map).cast<String, Object?>(),
          'sourceRoot': '/other',
        };
      File(store.journalPath).writeAsStringSync(jsonEncode(mismatched));
      bytes = File(store.journalPath).readAsBytesSync();
      result = store.readJournal();
      expect(result.state, MergeJournalReadState.corrupt);
      expect(result.error, contains('guards'));
      expect(File(store.journalPath).readAsBytesSync(), equals(bytes));

      final future = Map<String, Object?>.from(validMap)
        ..['schemaVersion'] = 99;
      File(store.journalPath).writeAsStringSync(jsonEncode(future));
      bytes = File(store.journalPath).readAsBytesSync();
      result = store.readJournal();
      expect(result.state, MergeJournalReadState.unsupportedVersion);
      expect(store.readJournalStatusOnly().state,
          MergeJournalReadState.unsupportedVersion);
      expect(store.readJournalStatusOnly().exists, isTrue);
      expect(store.readJournalStatusOnly().isValid, isFalse);
      await expectLater(
        store.updateJournal((current) => current),
        throwsA(isA<MergeJournalCorruptException>()),
      );
      expect(File(store.journalPath).readAsBytesSync(), equals(bytes));
    });

    test('归档不覆盖旧档、内容相同复用；归档后清除只删活动 journal', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-archive'));
      await store.writeJournal(_journal('merge-archive'));
      final first =
          await store.archiveJournal(expectedMergeId: 'merge-archive');
      expect(
        p.basename(first),
        'merge-archive-journal.json',
      );
      expect(p.dirname(first), store.archiveDirPath);
      expect(
        jsonDecode(File(first).readAsStringSync()),
        equals(jsonDecode(File(store.journalPath).readAsStringSync())),
      );
      expect(await store.archiveJournal(), first);

      await store.updateJournal(
        (current) => current.copyWith(phase: MergePhase.cutover),
      );
      final second = await store.archiveJournal();
      expect(p.basename(second), 'merge-archive-journal-2.json');
      expect(
        (jsonDecode(File(first).readAsStringSync()) as Map)['phase'],
        'items',
      );
      expect(
        (jsonDecode(File(second).readAsStringSync()) as Map)['phase'],
        'cutover',
      );

      await expectLater(
        store.clearJournal(mergeId: 'other-merge'),
        throwsA(isA<MergeStoreConflictException>()),
      );
      expect(File(store.journalPath).existsSync(), isTrue);
      final third =
          await store.archiveAndClearJournal(mergeId: 'merge-archive');
      expect(File(third).existsSync(), isTrue);
      expect(File(store.journalPath).existsSync(), isFalse);
      expect(store.readJournal().state, MergeJournalReadState.missing);
      expect(await store.clearJournal(mergeId: 'merge-archive'), isFalse);
      // 旧归档都还在，未被覆盖/清除。
      expect(File(first).existsSync(), isTrue);
      expect(File(second).existsSync(), isTrue);
      expect(
        (jsonDecode(File(first).readAsStringSync()) as Map)['phase'],
        'items',
      );
    });

    test('已有另一个 mergeId 的合法 journal：writeJournal 拒绝覆盖；同 mergeId 可替换', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('journal-other-id'));
      await store.writeJournal(_journal('merge-first'));
      final bytes = File(store.journalPath).readAsBytesSync();
      await expectLater(
        store.writeJournal(_journal('merge-second')),
        throwsA(isA<MergeStoreConflictException>()),
      );
      expect(File(store.journalPath).readAsBytesSync(), equals(bytes));
      expect(store.readJournal().journal!.mergeId, 'merge-first');
      expect(store.readJournalStatusOnly().mergeId, 'merge-first');

      await store
          .writeJournal(_journal('merge-first', phase: MergePhase.folders));
      expect(store.readJournal().journal!.phase, MergePhase.folders);
      expect(store.readJournalStatusOnly().mergeId, 'merge-first');
    });
  });

  group('MergeJournalStore reports and manifests', () {
    test('报告 schema v2 往返、原子更新同 mergeId、列表按 updatedAt 倒序', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('reports'));
      final first = _report(
        'merge-a',
        updatedAt: 1000,
        partial: true,
        phase: MergePhase.stopped,
        items: <MergeItemPlan>[_item('pixiv1')],
        retainedItems: <MergeRetainedItem>[_retained('pixiv1')],
      );
      await store.writeReport(first);
      final file = File(store.reportPathFor('merge-a'));
      expect(file.existsSync(), isTrue);
      expect(p.dirname(file.path).endsWith('reports'), isTrue);
      expect(File('${file.path}.part').existsSync(), isFalse);
      final decoded = jsonDecode(file.readAsStringSync()) as Map;
      expect(decoded['schemaVersion'], kPixivLibraryMergeReportSchemaVersion);
      expect(decoded['mergeId'], 'merge-a');
      expect(decoded['partial'], isTrue);
      expect(decoded['retainedItems'], hasLength(1));

      final loaded = store.readReport('merge-a')!;
      expect(loaded.updatedAt, 1000);
      expect(loaded.partial, isTrue);
      expect(loaded.phase, MergePhase.stopped);
      expect(loaded.items.single.workId, 'pixiv1');
      expect(loaded.retainedItems.single.retainedKey, 'pixiv1');
      expect(loaded.retainedCounts.retainedTotal, 1);
      expect(loaded.summary.totalCount, 1);
      expect(loaded.currentRoot, '/src/library');

      final finalReport = _report(
        'merge-a',
        updatedAt: 2000,
        generatedAt: 900,
        phase: MergePhase.completed,
        items: <MergeItemPlan>[
          _item('pixiv1', state: MergeItemState.success),
        ],
      );
      await store.writeReport(finalReport);
      expect(store.readReport('merge-a')!.updatedAt, 2000);
      expect(store.readReport('merge-a')!.partial, isFalse);
      expect(store.readReport('merge-a')!.currentRoot, '/dst/library');
      expect(store.readReport('merge-a')!.items.single.state,
          MergeItemState.success);

      await store.writeReport(_report('merge-b', updatedAt: 3000));
      await store.writeReport(_report('merge-c', updatedAt: 500));
      final list = store.listReports();
      expect(list.map((entry) => entry.mergeId), <String>[
        'merge-b',
        'merge-a',
        'merge-c',
      ]);
      expect(list.every((entry) => entry.isValid), isTrue);
      expect(store.readReport('missing-report'), isNull);
      expect(store.readReportRecord('missing-report').isMissing, isTrue);
    });

    test('损坏/版本不符报告：列表仍出条目、readReport 抛、原文件不删且 .part 被忽略', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('reports-corrupt'));
      Directory(store.reportsDirPath).createSync(recursive: true);
      final badJsonFile = File(store.reportPathFor('bad-json'));
      badJsonFile.writeAsStringSync('{"schemaVersion": 2, "mergeId":');
      final badJsonBytes = badJsonFile.readAsBytesSync();
      final badVersionFile = File(store.reportPathFor('bad-version'));
      final badVersion = _report('bad-version').toJson()..['schemaVersion'] = 1;
      badVersionFile.writeAsStringSync(jsonEncode(badVersion));
      final badVersionBytes = badVersionFile.readAsBytesSync();
      final wrongIdFile = File(store.reportPathFor('wrong-id'));
      wrongIdFile.writeAsStringSync(
        jsonEncode(_report('different-id').toJson()),
      );
      final wrongIdBytes = wrongIdFile.readAsBytesSync();
      final partFile = File('${store.reportPathFor('part-only')}.part');
      partFile.writeAsStringSync('{"schemaVersion":2}');
      final strayText = File(p.join(store.reportsDirPath, 'notes.txt'));
      strayText.writeAsStringSync('not a report');

      final list = store.listReports();
      expect(list.map((entry) => entry.mergeId).toSet(),
          <String>{'bad-json', 'bad-version', 'wrong-id'});
      expect(store.listReports().where((entry) => entry.isCorrupt).length, 3);
      expect(list.every((entry) => entry.path.isNotEmpty), isTrue);
      for (final entry in list) {
        expect(entry.isCorrupt, isTrue);
        expect(entry.error, isNotNull);
        expect(entry.report, isNull);
      }
      expect(() => store.readReport('bad-json'),
          throwsA(isA<MergeReportCorruptException>()));
      expect(() => store.readReport('bad-version'),
          throwsA(isA<MergeReportCorruptException>()));
      expect(() => store.readReport('wrong-id'),
          throwsA(isA<MergeReportCorruptException>()));
      expect(store.readReportRecord('bad-json').isCorrupt, isTrue);
      expect(store.readReport('part-only'), isNull);
      expect(badJsonFile.readAsBytesSync(), equals(badJsonBytes));
      expect(badVersionFile.readAsBytesSync(), equals(badVersionBytes));
      expect(wrongIdFile.readAsBytesSync(), equals(wrongIdBytes));
      await store.cleanupOwnPartFiles();
      expect(partFile.existsSync(), isFalse);
      expect(strayText.existsSync(), isTrue);
      expect(badJsonFile.existsSync(), isTrue);
    });

    test('报告归档是副本：不移动 reports/、同内容复用、不覆盖旧档', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('reports-archive'));
      await store.writeReport(_report('merge-r', updatedAt: 1000));
      final archivePath = await store.archiveReport('merge-r');
      expect(p.basename(archivePath), 'merge-r-report.json');
      expect(File(store.reportPathFor('merge-r')).existsSync(), isTrue);
      expect(
        File(archivePath).readAsBytesSync(),
        equals(File(store.reportPathFor('merge-r')).readAsBytesSync()),
      );
      expect(await store.archiveReport('merge-r'), archivePath);
      expect(store.readReport('merge-r')!.mergeId, 'merge-r');
      await expectLater(
        store.archiveReport('missing-report'),
        throwsA(isA<MergeStoreConflictException>()),
      );
      Directory(store.reportsDirPath).createSync(recursive: true);
      File(store.reportPathFor('bad')).writeAsStringSync('{broken');
      await expectLater(
        store.archiveReport('bad'),
        throwsA(isA<MergeReportCorruptException>()),
      );
    });

    test('manifest 路径确定、往返、同内容幂等、不同内容/损坏不覆盖', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('manifests'));
      final manifest = _singleImageManifest(utf8.encode('abc'));
      const itemKey = 'root|pixiv123';
      final path = await store.writeManifest('merge-m', itemKey, manifest);
      expect(
        path,
        store.manifestPathFor('merge-m', itemKey),
      );
      expect(
        p.basename(path),
        '${pixivMergeItemKeyHash(itemKey)}.json',
      );
      expect(p.dirname(path), store.manifestDirFor('merge-m'));
      expect(p.basename(path), matches(RegExp(r'^[0-9a-f]{32}\.json$')));
      expect(pixivMergeItemKeyHash(itemKey), hasLength(32));
      expect(pixivMergeItemKeyHash(itemKey),
          isNot(pixivMergeItemKeyHash('root|pixiv124')));
      expect(File('$path.part').existsSync(), isFalse);
      final reread = store.readManifest('merge-m', itemKey)!;
      expect(reread.form, PixivForm.singleImage);
      expect(reread.canonicalDigest, manifest.canonicalDigest);
      expect(reread.entries.single.sha256, manifest.entries.single.sha256);
      expect(store.readManifest('merge-m', 'missing-key'), isNull);

      final bytes = File(path).readAsBytesSync();
      expect(await store.writeManifest('merge-m', itemKey, manifest), path);
      expect(File(path).readAsBytesSync(), equals(bytes));

      final different = _singleImageManifest(utf8.encode('different'));
      await expectLater(
        store.writeManifest('merge-m', itemKey, different),
        throwsA(isA<MergeStoreConflictException>()),
      );
      expect(File(path).readAsBytesSync(), equals(bytes));

      File(path).writeAsStringSync('{corrupt');
      final corruptBytes = File(path).readAsBytesSync();
      expect(
        () => store.readManifest('merge-m', itemKey),
        throwsA(isA<MergeManifestCorruptException>()),
      );
      await expectLater(
        store.writeManifest('merge-m', itemKey, manifest),
        throwsA(isA<MergeManifestCorruptException>()),
      );
      expect(File(path).readAsBytesSync(), equals(corruptBytes));
    });

    test('历史备份路径/列表/下一 attempt 不创建目录也不覆盖', () async {
      final store = MergeJournalStore(baseDir: _nextRoot('backups'));
      expect(
        store.historyBackupFileNameFor('primary', 1),
        'history-primary-r1.db',
      );
      expect(
        store.historyBackupFileNameFor('secondary-1', 2),
        'history-secondary-1-r2.db',
      );
      expect(
        () => store.historyBackupFileNameFor('bad/key', 1),
        throwsArgumentError,
      );
      expect(
        () => store.historyBackupFileNameFor('primary', 0),
        throwsArgumentError,
      );
      final path = store.historyBackupPathFor('merge-h', 'primary', 1);
      expect(
          path,
          endsWith(
              p.join('history-backups', 'merge-h', 'history-primary-r1.db')));
      expect(store.listHistoryBackups('merge-h'), isEmpty);
      expect(store.nextHistoryBackupAttempt('merge-h', 'primary'), 1);
      expect(Directory(store.historyBackupsDirPath).existsSync(), isFalse);
      expect(Directory(store.baseDir).existsSync(), isFalse);

      final backupDir = Directory(store.historyBackupDirFor('merge-h'))
        ..createSync(recursive: true);
      File(p.join(backupDir.path, 'history-primary-r1.db'))
          .writeAsStringSync('one');
      File(p.join(backupDir.path, 'history-primary-r2.db'))
          .writeAsStringSync('two');
      File(p.join(backupDir.path, 'history-secondary-1-r1.db'))
          .writeAsStringSync('other');
      File(p.join(backupDir.path, 'notes.txt')).writeAsStringSync('ignore');
      expect(store.nextHistoryBackupAttempt('merge-h', 'primary'), 3);
      expect(store.nextHistoryBackupAttempt('merge-h', 'secondary-1'), 2);
      final listed = store.listHistoryBackups('merge-h');
      expect(listed, hasLength(3));
      expect(listed.every((entry) => entry.endsWith('.db')), isTrue);
      expect(listed, contains(path));
      expect(store.listHistoryBackups('missing-merge'), isEmpty);
    });
  });

  group('inspectPixivLibraryReadOnly（只读 SQLite 校验）', () {
    test('合法根+子库：folder/行/operations 读取完整，一棵树字节不变', () {
      final root = _makeLibrary('ro-valid', libraryId: 'lib-ro');
      final f1 = _addFolder(root, id: 'f1', name: '夹子一', position: 1);
      final f2 = _addFolder(root, id: 'f2', name: '夹子二', position: 2);
      _insertRow(
        root,
        id: 'pixiv1',
        title: '根作品',
        subtitle: 'sub-root',
        time: 101,
        directory: 'pixiv1',
        size: 12,
        json: '{"type":"pixiv"}',
      );
      _insertRow(
        f1,
        id: 'pixiv2',
        title: '夹子作品',
        time: 202,
        directory: 'pixiv2',
        size: 34,
        json: '{"json":"keep"}',
      );
      _insertRow(
        f1,
        id: 'local-doc',
        title: '非 Pixiv 行',
        time: 203,
        directory: 'local-doc',
        size: 0,
        json: '',
      );
      _insertRow(
        f2,
        id: 'pixiv3',
        title: '另一个夹子',
        time: 303,
        directory: 'pixiv3',
        size: 56,
        json: '{}',
      );
      _insertOperation(root, id: 'op-done', stage: 'complete');
      _insertOperation(root, id: 'op-trash', stage: 'trashed');
      _insertOperation(root, id: 'op-pending', stage: 'prepared');

      final before = _treeDigest(root);
      final first = inspectPixivLibraryReadOnly(root);
      final second = inspectPixivLibraryReadOnly(root);
      expect(_treeDigest(root), equals(before));
      expect(first.isValid, isTrue);
      expect(first.issues, isEmpty);
      expect(second.isValid, isTrue);
      expect(first.libraryId, 'lib-ro');
      expect(first.root, p.normalize(p.absolute(root)));
      expect(
        first.folders.map((folder) => folder.id).toList(),
        <String>['root', 'f1', 'f2'],
      );

      final rootFolder = first.rootFolder!;
      expect(rootFolder.isRoot, isTrue);
      expect(rootFolder.relativePath, '.');
      expect(rootFolder.absolutePath, first.root);
      expect(rootFolder.isDefault, isTrue);
      expect(rootFolder.rows, hasLength(1));
      final rootRow = rootFolder.rows.single;
      expect(rootRow['id'], 'pixiv1');
      expect(rootRow['title'], '根作品');
      expect(rootRow['subtitle'], 'sub-root');
      expect(rootRow['time'], 101);
      expect(rootRow['directory'], 'pixiv1');
      expect(rootRow['size'], 12);
      expect(rootRow['json'], '{"type":"pixiv"}');

      final folder1 = first.folderById('f1')!;
      expect(folder1.isRoot, isFalse);
      expect(folder1.name, '夹子一');
      expect(folder1.relativePath, '夹子一');
      expect(folder1.absolutePath, p.join(first.root, '夹子一'));
      expect(folder1.position, 1);
      expect(folder1.rows.map((row) => row['id']).toSet(),
          <String>{'pixiv2', 'local-doc'});
      final nonPixiv =
          folder1.rows.where((row) => row['id'] == 'local-doc').single;
      expect(nonPixiv['title'], '非 Pixiv 行');
      expect(nonPixiv['json'], '');
      expect(nonPixiv['directory'], 'local-doc');

      final folder2 = first.folderById('f2')!;
      expect(folder2.rows.single['id'], 'pixiv3');
      expect(folder2.rows.single['time'], 303);
      expect(first.inactiveFolders, isEmpty);
      expect(first.rootWalFilePresent, isFalse);
      expect(first.rootShmFilePresent, isFalse);

      expect(first.operations, hasLength(3));
      expect(
        first.pendingOperations.map((row) => row['id']).toList(),
        <String>['op-pending'],
      );
      expect(second.folderById('f1')!.rows, hasLength(2));
      expect(second.folderById('f1')!.walFilePresent, isFalse);
      expect(second.toSummaryJson()['valid'], isTrue);
    });

    test('根目录/DB 缺失：invalid 且不创建目录或 DB；pixiv_operations 可缺失', () {
      final missingRoot = _nextRoot('ro-missing-root');
      final missingResult = inspectPixivLibraryReadOnly(missingRoot);
      expect(missingResult.isValid, isFalse);
      expect(
        missingResult.issues.map((issue) => issue.code),
        contains(PixivMergeDbIssueCodes.rootMissing),
      );
      expect(Directory(missingRoot).existsSync(), isFalse);

      final emptyRoot = Directory(_nextRoot('ro-missing-db'))..createSync();
      final noDb = inspectPixivLibraryReadOnly(emptyRoot.path);
      expect(noDb.isValid, isFalse);
      expect(
        noDb.issues.map((issue) => issue.code),
        contains(PixivMergeDbIssueCodes.dbMissing),
      );
      expect(emptyRoot.listSync(), isEmpty);

      final root = _makeLibrary('ro-no-operations');
      final db = sqlite3.open(p.join(root, 'download.db'));
      db.execute('DROP TABLE pixiv_operations');
      db.dispose();
      final noOps = inspectPixivLibraryReadOnly(root);
      expect(noOps.isValid, isTrue);
      expect(noOps.operations, isEmpty);
      expect(noOps.pendingOperations, isEmpty);
    });

    test('损坏根库/子库：不崩溃、invalid、原字节不变且带 folderId 定位', () {
      final root = _makeLibrary('ro-corrupt-root');
      final rootDb = File(p.join(root, 'download.db'));
      rootDb.writeAsBytesSync(List<int>.filled(96, 7));
      final rootBytes = rootDb.readAsBytesSync();
      final rootResult = inspectPixivLibraryReadOnly(root);
      expect(rootResult.isValid, isFalse);
      expect(
        rootResult.issues.first.code,
        anyOf(
          PixivMergeDbIssueCodes.dbCorrupt,
          PixivMergeDbIssueCodes.dbOpenFailed,
        ),
      );
      expect(rootDb.readAsBytesSync(), equals(rootBytes));

      final root2 = _makeLibrary('ro-corrupt-sub');
      final sub = _addFolder(root2, id: 'f1', name: '坏夹', position: 1);
      final subDb = File(p.join(sub, 'download.db'));
      subDb.writeAsBytesSync(List<int>.filled(64, 9));
      final subBytes = subDb.readAsBytesSync();
      final before = _treeDigest(root2);
      final subResult = inspectPixivLibraryReadOnly(root2);
      expect(subResult.isValid, isFalse);
      expect(
        subResult.issues.any(
          (issue) =>
              issue.folderId == 'f1' &&
              (issue.code == PixivMergeDbIssueCodes.dbCorrupt ||
                  issue.code == PixivMergeDbIssueCodes.dbOpenFailed),
        ),
        isTrue,
      );
      expect(subDb.readAsBytesSync(), equals(subBytes));
      expect(_treeDigest(root2), equals(before));
      expect(subResult.folderById('f1')!.rows, isEmpty);
    });

    test('缺表/缺列给出稳定 issue code 与表列细节', () {
      final root = _makeLibrary('ro-missing-table1');
      var db = sqlite3.open(p.join(root, 'download.db'));
      db.execute('DROP TABLE download');
      db.dispose();
      var result = inspectPixivLibraryReadOnly(root);
      expect(result.isValid, isFalse);
      expect(
        result.issues.any(
          (issue) =>
              issue.code == PixivMergeDbIssueCodes.tableMissing &&
              issue.message.contains('download'),
        ),
        isTrue,
      );

      final root2 = _makeLibrary('ro-missing-table2');
      db = sqlite3.open(p.join(root2, 'download.db'));
      db.execute('DROP TABLE pixiv_library');
      db.dispose();
      result = inspectPixivLibraryReadOnly(root2);
      expect(result.isValid, isFalse);
      expect(
        result.issues.any(
          (issue) =>
              issue.code == PixivMergeDbIssueCodes.tableMissing &&
              issue.message.contains('pixiv_library'),
        ),
        isTrue,
      );

      final root3 = Directory(_nextRoot('ro-missing-column'))..createSync();
      db = sqlite3.open(p.join(root3.path, 'download.db'));
      try {
        db.execute(
          'CREATE TABLE download (id TEXT PRIMARY KEY, title TEXT, subtitle TEXT, '
          'time INT, directory TEXT, size REAL)',
        );
        db.execute('CREATE TABLE pixiv_library (id TEXT PRIMARY KEY)');
        db.execute(_foldersTableSql);
        db.execute("INSERT INTO pixiv_library(id) VALUES ('lib-col')");
        db.execute(
          "INSERT INTO pixiv_folders(id,name,path,position,is_default) "
          "VALUES ('root','主目录','.',0,1)",
        );
      } finally {
        db.dispose();
      }
      result = inspectPixivLibraryReadOnly(root3.path);
      expect(result.isValid, isFalse);
      expect(
        result.issues.any(
          (issue) =>
              issue.code == PixivMergeDbIssueCodes.columnMissing &&
              issue.message.contains('json'),
        ),
        isTrue,
      );
    });

    test('pixiv_library 行数不唯一或 id 为空：invalid', () {
      final emptyRowsRoot = _makeLibrary('ro-library-no-row');
      var db = sqlite3.open(p.join(emptyRowsRoot, 'download.db'));
      db.execute('DELETE FROM pixiv_library');
      db.dispose();
      var result = inspectPixivLibraryReadOnly(emptyRowsRoot);
      expect(result.isValid, isFalse);
      expect(
        result.issues.map((issue) => issue.code),
        contains(PixivMergeDbIssueCodes.libraryRowCountInvalid),
      );
      expect(result.libraryId, isNull);

      final emptyIdRoot = _makeLibrary('ro-library-empty-id');
      db = sqlite3.open(p.join(emptyIdRoot, 'download.db'));
      db.execute("UPDATE pixiv_library SET id=''");
      db.dispose();
      result = inspectPixivLibraryReadOnly(emptyIdRoot);
      expect(result.isValid, isFalse);
      expect(
        result.issues.map((issue) => issue.code),
        contains(PixivMergeDbIssueCodes.libraryIdEmpty),
      );

      final twoRowsRoot = _makeLibrary('ro-library-two-rows');
      db = sqlite3.open(p.join(twoRowsRoot, 'download.db'));
      db.execute("INSERT INTO pixiv_library(id) VALUES ('second')");
      db.dispose();
      result = inspectPixivLibraryReadOnly(twoRowsRoot);
      expect(result.isValid, isFalse);
      expect(
        result.issues.map((issue) => issue.code),
        contains(PixivMergeDbIssueCodes.libraryRowCountInvalid),
      );
    });

    test('root folder 缺失/path 非点：invalid；inactive folder 阻塞并列在 inactiveFolders',
        () {
      final noRoot = _makeLibrary('ro-no-root-row');
      final db = sqlite3.open(p.join(noRoot, 'download.db'));
      db.execute("DELETE FROM pixiv_folders WHERE id='root'");
      db.dispose();
      var result = inspectPixivLibraryReadOnly(noRoot);
      expect(result.isValid, isFalse);
      expect(
        result.issues.any(
          (issue) => issue.code == PixivMergeDbIssueCodes.rootFolderInvalid,
        ),
        isTrue,
      );
      expect(result.rootFolder, isNull);

      final badPathRoot = _makeLibrary('ro-root-path');
      final db2 = sqlite3.open(p.join(badPathRoot, 'download.db'));
      db2.execute("UPDATE pixiv_folders SET path='elsewhere' WHERE id='root'");
      db2.dispose();
      result = inspectPixivLibraryReadOnly(badPathRoot);
      expect(result.isValid, isFalse);
      expect(
        result.issues.any(
          (issue) => issue.code == PixivMergeDbIssueCodes.rootFolderInvalid,
        ),
        isTrue,
      );

      final inactiveRoot = _makeLibrary('ro-inactive-root');
      final db3 = sqlite3.open(p.join(inactiveRoot, 'download.db'));
      db3.execute("UPDATE pixiv_folders SET state='inactive' WHERE id='root'");
      db3.dispose();
      result = inspectPixivLibraryReadOnly(inactiveRoot);
      expect(result.isValid, isFalse);
      expect(result.inactiveFolders, hasLength(1));
      expect(
        result.issues.any(
          (issue) =>
              issue.code == PixivMergeDbIssueCodes.folderInactive &&
              issue.folderId == 'root',
        ),
        isTrue,
      );
      expect(
        result.issues.any(
          (issue) => issue.code == PixivMergeDbIssueCodes.rootFolderInvalid,
        ),
        isTrue,
      );

      final root = _makeLibrary('ro-inactive-folder');
      _addFolder(root, id: 'live', name: '正常夹', position: 1);
      _addFolder(
        root,
        id: 'gone',
        name: '已删夹',
        position: 2,
        state: 'trashed',
      );
      result = inspectPixivLibraryReadOnly(root);
      expect(result.isValid, isFalse);
      expect(result.inactiveFolders.single['id'], 'gone');
      expect(
        result.issues.any(
          (issue) =>
              issue.code == PixivMergeDbIssueCodes.folderInactive &&
              issue.folderId == 'gone',
        ),
        isTrue,
      );
      expect(
          result.folders.map((folder) => folder.id), isNot(contains('gone')));
      expect(result.folderById('live'), isNotNull);
    });

    test('folder path 非法（../、多段）被拒且不访问越界目标；重复 path 被拒', () {
      final root = _makeLibrary('ro-bad-path');
      _insertFolderRow(
        root,
        id: 'evil',
        name: 'evil',
        path: '../escape',
        position: 1,
      );
      _insertFolderRow(
        root,
        id: 'nested',
        name: 'nested',
        path: 'a/b',
        position: 2,
      );
      final result = inspectPixivLibraryReadOnly(root);
      expect(result.isValid, isFalse);
      expect(
        result.issues
            .where(
              (issue) => issue.code == PixivMergeDbIssueCodes.folderPathInvalid,
            )
            .map((issue) => issue.folderId)
            .toSet(),
        <String>{'evil', 'nested'},
      );
      expect(
        Directory(p.join(p.dirname(root), 'escape')).existsSync(),
        isFalse,
      );
      expect(result.folderById('evil'), isNull);

      final dupRoot = _makeLibrary('ro-dup-path');
      final db = sqlite3.open(p.join(dupRoot, 'download.db'));
      db.execute('DROP INDEX pixiv_active_folder_path');
      db.dispose();
      _addFolder(dupRoot, id: 'dup1', name: '同名夹', position: 1);
      _insertFolderRow(
        dupRoot,
        id: 'dup2',
        name: '同名夹',
        path: '同名夹',
        position: 2,
      );
      final dupResult = inspectPixivLibraryReadOnly(dupRoot);
      expect(dupResult.isValid, isFalse);
      expect(
        dupResult.issues.any(
          (issue) =>
              issue.code == PixivMergeDbIssueCodes.folderPathDuplicate &&
              issue.folderId == 'dup2',
        ),
        isTrue,
      );
    });

    test('子 folder：目录缺失/DB 缺失/缺表/identity 缺行、多行、不匹配均 invalid', () {
      final root = _makeLibrary('ro-sub-errors');
      _addFolder(root, id: 'valid', name: 'valid', position: 1);
      _insertRow(
        p.join(root, 'valid'),
        id: 'pixiv-ok',
        directory: 'pixiv-ok',
      );
      _addFolder(
        root,
        id: 'nodir',
        name: 'nodir',
        position: 2,
        createDirectory: false,
      );
      _addFolder(
        root,
        id: 'nodb',
        name: 'nodb',
        position: 3,
        createDatabaseFile: false,
      );
      _addFolder(
        root,
        id: 'noidentity',
        name: 'noidentity',
        position: 4,
        createIdentityTable: false,
      );
      _addFolder(
        root,
        id: 'nodownload',
        name: 'nodownload',
        position: 5,
        createDownloadTable: false,
      );
      _addFolder(
        root,
        id: 'mismatch',
        name: 'mismatch',
        position: 6,
        identityLibraryId: 'other-library',
      );
      _addFolder(
        root,
        id: 'twoids',
        name: 'twoids',
        position: 7,
        identityRows: 2,
      );

      final result = inspectPixivLibraryReadOnly(root);
      expect(result.isValid, isFalse);
      bool has(String code, String folderId) => result.issues.any(
            (issue) => issue.code == code && issue.folderId == folderId,
          );
      expect(has(PixivMergeDbIssueCodes.folderDirMissing, 'nodir'), isTrue);
      expect(has(PixivMergeDbIssueCodes.dbMissing, 'nodb'), isTrue);
      expect(has(PixivMergeDbIssueCodes.tableMissing, 'noidentity'), isTrue);
      expect(has(PixivMergeDbIssueCodes.tableMissing, 'nodownload'), isTrue);
      expect(has(PixivMergeDbIssueCodes.identityMismatch, 'mismatch'), isTrue);
      expect(
        has(PixivMergeDbIssueCodes.identityRowCountInvalid, 'twoids'),
        isTrue,
      );
      // 正常的 folder 仍可读取（invalid 是整体拒绝，不代表数据被改坏）。
      expect(result.folderById('valid')!.rows.single['id'], 'pixiv-ok');
      expect(has(PixivMergeDbIssueCodes.folderDirMissing, 'valid'), isFalse);
    });

    test('WAL 中已提交行可被只读校验读到；不改写/不删除主库与 WAL 字节', () {
      final root = _makeLibrary('ro-wal', libraryId: 'lib-wal');
      _addFolder(root, id: 'f1', name: 'wal夹', position: 1);
      final writer = sqlite3.open(p.join(root, 'download.db'));
      try {
        writer.select('PRAGMA journal_mode=WAL');
        writer.execute('PRAGMA wal_autocheckpoint=0');
        writer.execute(
          'INSERT INTO download(id,title,subtitle,time,directory,size,json) '
          'VALUES(?,?,?,?,?,?,?)',
          <Object?>['pixiv-wal', '只在 WAL', 'sub', 321, 'pixiv-wal', 45, '{}'],
        );
        final wal = File(p.join(root, 'download.db-wal'));
        expect(wal.existsSync(), isTrue);
        expect(wal.lengthSync(), greaterThan(0));
        final dbBytes = File(p.join(root, 'download.db')).readAsBytesSync();
        final walBytes = wal.readAsBytesSync();

        final result = inspectPixivLibraryReadOnly(root);
        expect(result.isValid, isTrue);
        expect(result.rootWalFilePresent, isTrue);
        final row = result.rootFolder!.rows
            .where((row) => row['id'] == 'pixiv-wal')
            .single;
        expect(row['title'], '只在 WAL');
        expect(row['time'], 321);
        expect(File(p.join(root, 'download.db')).readAsBytesSync(),
            equals(dbBytes));
        expect(wal.readAsBytesSync(), equals(walBytes));
      } finally {
        writer.dispose();
      }
    });
  });

  group('registerMergeTargetDownloadRow（只 INSERT，不覆盖）', () {
    test('成功插入：字段原样+directory 换成目标名、digest 稳定；重复调用幂等', () {
      final root = _makeLibrary('reg-root', libraryId: 'lib-reg');
      final folder = _addFolder(root, id: 'f1', name: '目标夹', position: 1);
      const sourceRow = MergeSourceRowSnapshot(
        id: 'pixiv42',
        title: '作品四十二',
        subtitle: '副标题',
        time: 123456,
        directory: 'source-name',
        size: 55,
        json: '{"raw":true}',
      );
      final result = registerMergeTargetDownloadRow(
        targetFolderPath: folder,
        sourceRow: sourceRow,
        targetDirectory: 'target-name',
      );
      expect(result.outcome, MergeTargetRowWriteOutcome.inserted);
      expect(result.ok, isTrue);
      expect(result.inserted, isTrue);
      expect(result.downloadId, 'pixiv42');
      expect(result.targetDirectory, 'target-name');
      expect(result.targetDbPath, p.join(folder, 'download.db'));
      expect(result.targetRowDigest, isNotNull);
      expect(
        result.targetRowDigest,
        pixivMergeDownloadRowDigest(
          mergeExpectedTargetRow(sourceRow, 'target-name'),
        ),
      );
      final row = _readRow(folder, 'pixiv42');
      expect(row['title'], '作品四十二');
      expect(row['subtitle'], '副标题');
      expect(row['time'], 123456);
      expect(row['directory'], 'target-name');
      expect(row['size'], 55);
      expect(row['json'], '{"raw":true}');
      expect(_rowCount(folder), 1);

      final again = registerMergeTargetDownloadRow(
        targetFolderPath: folder,
        sourceRow: sourceRow,
        targetDirectory: 'target-name',
      );
      expect(again.outcome, MergeTargetRowWriteOutcome.alreadyRegistered);
      expect(again.ok, isTrue);
      expect(again.alreadyRegistered, isTrue);
      expect(again.targetRowDigest, result.targetRowDigest);
      expect(again.existingRow?['title'], '作品四十二');
      expect(_rowCount(folder), 1);
    });

    test('同 ID 已存在不同字段：conflictExistingRow，原行不被 UPDATE/REPLACE', () {
      final root = _makeLibrary('reg-conflict-id');
      final folder = _addFolder(root, id: 'f1', name: '目标夹', position: 1);
      const accepted = MergeSourceRowSnapshot(
        id: 'pixiv42',
        title: '已存在版本',
        directory: 'source-name',
        time: 111,
        size: 55,
        json: '{"old":1}',
      );
      expect(
        registerMergeTargetDownloadRow(
          targetFolderPath: folder,
          sourceRow: accepted,
          targetDirectory: 'target-name',
        ).inserted,
        isTrue,
      );
      final original = _readRow(folder, 'pixiv42');
      const challenger = MergeSourceRowSnapshot(
        id: 'pixiv42',
        title: '新版本（不得覆盖）',
        directory: 'source-name',
        time: 999,
        size: 77,
        json: '{"new":1}',
      );
      final conflict = registerMergeTargetDownloadRow(
        targetFolderPath: folder,
        sourceRow: challenger,
        targetDirectory: 'different-name',
      );
      expect(conflict.outcome, MergeTargetRowWriteOutcome.conflictExistingRow);
      expect(conflict.ok, isFalse);
      expect(conflict.conflicted, isTrue);
      expect(conflict.existingRow?['title'], '已存在版本');
      expect(_rowCount(folder), 1);
      expect(_readRow(folder, 'pixiv42'), equals(original));
    });

    test('其它 ID 已占用同一目标 directory：conflictDirectoryOccupied 且不插入', () {
      final root = _makeLibrary('reg-conflict-dir');
      final folder = _addFolder(root, id: 'f1', name: '目标夹', position: 1);
      _insertRow(
        folder,
        id: 'pixiv-other',
        title: '占位者',
        directory: 'same-target-name',
        size: 9,
        time: 9,
        json: '{"other":1}',
      );
      final original = _readRow(folder, 'pixiv-other');
      final result = registerMergeTargetDownloadRow(
        targetFolderPath: folder,
        sourceRow: const MergeSourceRowSnapshot(
          id: 'pixiv42',
          title: '后来者',
          directory: 'source-name',
          size: 1,
          time: 1,
          json: '{}',
        ),
        targetDirectory: 'same-target-name',
      );
      expect(
          result.outcome, MergeTargetRowWriteOutcome.conflictDirectoryOccupied);
      expect(result.ok, isFalse);
      expect(result.conflicted, isTrue);
      expect(result.existingRow?['id'], 'pixiv-other');
      expect(_rowCount(folder), 1);
      expect(_readRow(folder, 'pixiv-other'), equals(original));
      final all =
          sqlite3.open(p.join(folder, 'download.db'), mode: OpenMode.readOnly);
      try {
        expect(
          all.select('SELECT id FROM download').map((row) => row['id']),
          <String>['pixiv-other'],
        );
      } finally {
        all.dispose();
      }
    });

    test('DB 缺失/非法 relative directory：failed 且不创建 DB 或目录', () {
      final root = _makeLibrary('reg-fail');
      final folder = _addFolder(root, id: 'f1', name: '目标夹', position: 1);
      const sourceRow = MergeSourceRowSnapshot(
        id: 'pixiv42',
        directory: 'source-name',
        size: 1,
        time: 1,
        json: '{}',
      );
      final missingFolder = p.join(_sandbox.path, 'no-such-folder-reg');
      final missing = registerMergeTargetDownloadRow(
        targetFolderPath: missingFolder,
        sourceRow: sourceRow,
        targetDirectory: 'target-name',
      );
      expect(missing.outcome, MergeTargetRowWriteOutcome.failed);
      expect(missing.ok, isFalse);
      expect(Directory(missingFolder).existsSync(), isFalse);

      for (final badName in <String>['../escape', 'a/b', '', '.']) {
        final bad = registerMergeTargetDownloadRow(
          targetFolderPath: folder,
          sourceRow: sourceRow,
          targetDirectory: badName,
        );
        expect(bad.outcome, MergeTargetRowWriteOutcome.failed, reason: badName);
        expect(bad.ok, isFalse);
      }
      expect(_rowCount(folder), 0);
    });

    test('目标行 digest 对每个字段敏感且可复算', () {
      const base = MergeSourceRowSnapshot(
        id: 'pixiv1',
        title: 't',
        subtitle: 's',
        time: 7,
        directory: 'd',
        size: 10,
        json: '{"j":1}',
      );
      final digest = pixivMergeDownloadRowDigest(base);
      expect(pixivMergeDownloadRowDigest(base), digest);
      expect(
        pixivMergeDownloadRowDigest(
          const MergeSourceRowSnapshot(
            id: 'pixiv1',
            title: 't',
            subtitle: 's',
            time: 7,
            directory: 'd',
            size: 10.0,
            json: '{"j":1}',
          ),
        ),
        digest,
      );
      final variants = <MergeSourceRowSnapshot>[
        const MergeSourceRowSnapshot(
            id: 'pixiv2',
            title: 't',
            subtitle: 's',
            time: 7,
            directory: 'd',
            size: 10,
            json: '{"j":1}'),
        const MergeSourceRowSnapshot(
            id: 'pixiv1',
            title: 't2',
            subtitle: 's',
            time: 7,
            directory: 'd',
            size: 10,
            json: '{"j":1}'),
        const MergeSourceRowSnapshot(
            id: 'pixiv1',
            title: 't',
            subtitle: 's2',
            time: 7,
            directory: 'd',
            size: 10,
            json: '{"j":1}'),
        const MergeSourceRowSnapshot(
            id: 'pixiv1',
            title: 't',
            subtitle: 's',
            time: 8,
            directory: 'd',
            size: 10,
            json: '{"j":1}'),
        const MergeSourceRowSnapshot(
            id: 'pixiv1',
            title: 't',
            subtitle: 's',
            time: 7,
            directory: 'd2',
            size: 10,
            json: '{"j":1}'),
        const MergeSourceRowSnapshot(
            id: 'pixiv1',
            title: 't',
            subtitle: 's',
            time: 7,
            directory: 'd',
            size: 11,
            json: '{"j":1}'),
        const MergeSourceRowSnapshot(
            id: 'pixiv1',
            title: 't',
            subtitle: 's',
            time: 7,
            directory: 'd',
            size: 10,
            json: '{"j":2}'),
      ];
      for (final variant in variants) {
        expect(pixivMergeDownloadRowDigest(variant), isNot(digest));
      }
    });
  });

  group('ensureMergeTargetFolder（新目标夹专用创建原语）', () {
    test('创建目录+子库+identity+根 folder 行；不改默认/既有排序/operations', () {
      final root = _makeLibrary('ensure-ok', libraryId: 'lib-target');
      _addFolder(root, id: 'existing', name: '旧夹', position: 1);
      final rootDbPath = p.join(root, 'download.db');
      final beforeRoot = sqlite3.open(rootDbPath, mode: OpenMode.readOnly);
      late List<Map<String, Object?>> oldFolders;
      try {
        oldFolders = [
          for (final row in beforeRoot.select('SELECT * FROM pixiv_folders'))
            Map<String, Object?>.from(row),
        ];
      } finally {
        beforeRoot.dispose();
      }

      final result = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'new-fold-uuid',
        name: '新夹（合并）',
        position: 2,
      );
      expect(result.ok, isTrue);
      expect(result.created, isTrue);
      expect(result.directoryCreated, isTrue);
      expect(result.databaseCreated, isTrue);
      expect(result.identityInserted, isTrue);
      expect(result.folderRowInserted, isTrue);
      expect(result.folderId, 'new-fold-uuid');
      final folderPath = p.join(root, '新夹（合并）');
      expect(result.folderPath, folderPath);
      expect(Directory(folderPath).existsSync(), isTrue);
      expect(File(p.join(folderPath, 'download.db')).existsSync(), isTrue);

      final sub = sqlite3.open(
        p.join(folderPath, 'download.db'),
        mode: OpenMode.readOnly,
      );
      try {
        final identity = sub.select('SELECT * FROM pixiv_folder_identity');
        expect(identity, hasLength(1));
        expect(identity.single['library_id'], 'lib-target');
        expect(identity.single['folder_id'], 'new-fold-uuid');
        final tables = sub
            .select("SELECT name FROM sqlite_master WHERE type='table'")
            .map((row) => row['name'])
            .toSet();
        expect(tables, contains('download'));
        expect(tables, contains('pixiv_folder_identity'));
        expect(tables, isNot(contains('pixiv_operations')));
        expect(
          sub.select('SELECT count(*) AS n FROM download').single['n'],
          0,
        );
      } finally {
        sub.dispose();
      }

      final afterRoot = sqlite3.open(rootDbPath, mode: OpenMode.readOnly);
      try {
        final newRow = Map<String, Object?>.from(
          afterRoot.select(
            'SELECT * FROM pixiv_folders WHERE id=?',
            <Object?>['new-fold-uuid'],
          ).single,
        );
        expect(newRow['name'], '新夹（合并）');
        expect(newRow['path'], '新夹（合并）');
        expect(newRow['position'], 2);
        expect(newRow['is_default'], 0);
        expect(newRow['state'], 'active');
        expect(
          afterRoot
              .select('SELECT count(*) AS n FROM pixiv_folders')
              .single['n'],
          3,
        );
        expect(
          afterRoot
              .select('SELECT count(*) AS n FROM pixiv_operations')
              .single['n'],
          0,
        );
        // 既有 root/旧夹行一字未改。
        final rowsAfter = [
          for (final row in afterRoot.select('SELECT * FROM pixiv_folders'))
            Map<String, Object?>.from(row),
        ];
        for (final old in oldFolders) {
          expect(rowsAfter, anyElement(equals(old)));
        }
      } finally {
        afterRoot.dispose();
      }

      final treeAfterCreate = _treeDigest(root);
      final again = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'new-fold-uuid',
        name: '新夹（合并）',
        position: 2,
      );
      expect(again.outcome, MergeTargetFolderOutcome.alreadyProvisioned);
      expect(again.ok, isTrue);
      expect(again.alreadyProvisioned, isTrue);
      expect(again.directoryCreated, isFalse);
      expect(again.databaseCreated, isFalse);
      expect(again.identityInserted, isFalse);
      expect(again.folderRowInserted, isFalse);
      expect(_treeDigest(root), equals(treeAfterCreate));
    });

    test('默认不接管既有目录：空目录需显式 adopt=true 才可完成', () {
      final root = _makeLibrary('ensure-empty', libraryId: 'lib-target');
      final dir = Directory(p.join(root, '空名'))..createSync();
      final refused = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'empty-id',
        name: '空名',
        position: 1,
      );
      expect(refused.outcome, MergeTargetFolderOutcome.conflict);
      expect(refused.errorCode, 'existingDirectoryEmpty');
      expect(refused.ok, isFalse);
      expect(Directory(dir.path).listSync(), isEmpty);
      expect(
        _rowCount(root, table: 'pixiv_folders'),
        1,
      );

      final adopted = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'empty-id',
        name: '空名',
        position: 1,
        adoptExistingDirectory: true,
      );
      expect(adopted.created, isTrue);
      expect(adopted.directoryCreated, isFalse);
      expect(adopted.databaseCreated, isTrue);
      expect(adopted.identityInserted, isTrue);
      expect(adopted.folderRowInserted, isTrue);
      final sub = sqlite3.open(
        p.join(dir.path, 'download.db'),
        mode: OpenMode.readOnly,
      );
      try {
        expect(
          sub
              .select('SELECT library_id, folder_id FROM pixiv_folder_identity')
              .single['folder_id'],
          'empty-id',
        );
      } finally {
        sub.dispose();
      }
      final rootDb = sqlite3.open(
        p.join(root, 'download.db'),
        mode: OpenMode.readOnly,
      );
      try {
        expect(
          rootDb.select('SELECT count(*) AS n FROM pixiv_folders WHERE id=?',
              <Object?>['empty-id']).single['n'],
          1,
        );
      } finally {
        rootDb.dispose();
      }
    });

    test('既有目录含未知文件/异 identity：即使 adopt=true 也拒绝且不修改', () {
      final root = _makeLibrary('ensure-adopt-refuse', libraryId: 'lib-target');
      final dirty = Directory(p.join(root, '脏名'))..createSync();
      final foreign = File(p.join(dirty.path, 'foreign.txt'))
        ..writeAsStringSync('user data');
      final foreignBytes = foreign.readAsBytesSync();
      final dirtyRefused = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'dirty-id',
        name: '脏名',
        position: 1,
        adoptExistingDirectory: true,
      );
      expect(dirtyRefused.outcome, MergeTargetFolderOutcome.conflict);
      expect(dirtyRefused.errorCode, 'existingDirectoryNotEmpty');
      expect(foreign.readAsBytesSync(), equals(foreignBytes));
      expect(Directory(dirty.path).listSync(), hasLength(1));
      expect(Directory(dirty.path).listSync().whereType<File>().single.path,
          foreign.path);

      final mismatchDir = Directory(p.join(root, '异身份'))..createSync();
      final badDb = sqlite3.open(p.join(mismatchDir.path, 'download.db'));
      try {
        badDb.execute(_downloadTableSql);
        badDb.execute(
          'CREATE TABLE pixiv_folder_identity(library_id TEXT, folder_id TEXT)',
        );
        badDb.execute(
          'INSERT INTO pixiv_folder_identity VALUES(?,?)',
          <Object?>['another-lib', 'another-id'],
        );
      } finally {
        badDb.dispose();
      }
      final mismatchBytes =
          File(p.join(mismatchDir.path, 'download.db')).readAsBytesSync();
      final mismatchRefused = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'mismatch-new-id',
        name: '异身份',
        position: 2,
        adoptExistingDirectory: true,
      );
      expect(mismatchRefused.outcome, MergeTargetFolderOutcome.conflict);
      expect(mismatchRefused.errorCode, 'existingFolderDatabaseInvalid');
      expect(
        File(p.join(mismatchDir.path, 'download.db')).readAsBytesSync(),
        equals(mismatchBytes),
      );
      final rootDb = sqlite3.open(
        p.join(root, 'download.db'),
        mode: OpenMode.readOnly,
      );
      try {
        expect(
          rootDb.select('SELECT count(*) AS n FROM pixiv_folders WHERE id<>?',
              <Object?>['root']).single['n'],
          0,
        );
      } finally {
        rootDb.dispose();
      }
    });

    test('恢复：只有属本 mapping 的空子库（identity 匹配、0 行、根行未写）可接管完成', () {
      final root = _makeLibrary('ensure-adopt-own', libraryId: 'lib-target');
      final dir = Directory(p.join(root, '部分夹'))..createSync();
      final dbPath = p.join(dir.path, 'download.db');
      final db = sqlite3.open(dbPath);
      try {
        db.execute(_downloadTableSql);
        db.execute(
          'CREATE TABLE pixiv_folder_identity(library_id TEXT, folder_id TEXT)',
        );
        db.execute(
          'INSERT INTO pixiv_folder_identity VALUES(?,?)',
          <Object?>['lib-target', 'partial-id'],
        );
      } finally {
        db.dispose();
      }
      final identityBytes = File(dbPath).readAsBytesSync();

      final result = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'partial-id',
        name: '部分夹',
        position: 1,
        adoptExistingDirectory: true,
      );
      expect(result.created, isTrue);
      expect(result.directoryCreated, isFalse);
      expect(result.databaseCreated, isFalse);
      expect(result.identityInserted, isFalse);
      expect(result.folderRowInserted, isTrue);
      expect(File(dbPath).readAsBytesSync(), equals(identityBytes));
      final check = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      try {
        expect(
          check.select('SELECT count(*) AS n FROM download').single['n'],
          0,
        );
        expect(
          check.select('SELECT * FROM pixiv_folder_identity'),
          hasLength(1),
        );
      } finally {
        check.dispose();
      }
    });

    test('恢复 adopt 不接管已有作品行的 identity 匹配子库（不删行）', () {
      final root =
          _makeLibrary('ensure-adopt-nonempty', libraryId: 'lib-target');
      final dir = Directory(p.join(root, '有行夹'))..createSync();
      final dbPath = p.join(dir.path, 'download.db');
      final db = sqlite3.open(dbPath);
      try {
        db.execute(_downloadTableSql);
        db.execute(
          'CREATE TABLE pixiv_folder_identity(library_id TEXT, folder_id TEXT)',
        );
        db.execute(
          'INSERT INTO pixiv_folder_identity VALUES(?,?)',
          <Object?>['lib-target', 'nonempty-id'],
        );
        db.execute(
          'INSERT INTO download(id,title,directory) VALUES(?,?,?)',
          <Object?>['pixiv-left', '不能当空夹', 'pixiv-left'],
        );
      } finally {
        db.dispose();
      }
      final before = File(dbPath).readAsBytesSync();
      final refused = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'nonempty-id',
        name: '有行夹',
        position: 1,
        adoptExistingDirectory: true,
      );
      expect(refused.outcome, MergeTargetFolderOutcome.conflict);
      expect(refused.errorCode, 'existingFolderDatabaseInvalid');
      expect(File(dbPath).readAsBytesSync(), equals(before));
      expect(_readRow(dir.path, 'pixiv-left')['title'], '不能当空夹');
      expect(_rowCount(root, table: 'pixiv_folders'), 1);
    });

    test('名称冲突（大小写不敏感）/非法名/同 folderId 异字段：拒绝且不创建', () {
      final root = _makeLibrary('ensure-conflicts', libraryId: 'lib-target');
      _addFolder(root, id: 'old-id', name: 'ClashName', position: 1);
      final conflict = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'new-id',
        name: 'clashname',
        position: 2,
      );
      expect(conflict.outcome, MergeTargetFolderOutcome.conflict);
      expect(conflict.errorCode, 'nameOccupiedByOtherFolder');
      // Windows 大小写不敏感：'clashname' 路径解析到既有 'ClashName'；关键是没有
      // 新建第二个目录/第二行。用真实目录清单断言，而不是大小写敏感路径存在性。
      final dirNames = Directory(root)
          .listSync(followLinks: false)
          .whereType<Directory>()
          .map((dir) => p.basename(dir.path))
          .toList();
      expect(dirNames, <String>['ClashName']);
      expect(
        _rowCount(root, table: 'pixiv_folders'),
        2,
      );

      for (final badName in <String>['CON', 'bad/name', '..', '.', '']) {
        final bad = ensureMergeTargetFolder(
          targetRoot: root,
          targetLibraryId: 'lib-target',
          folderId: 'bad-id-$badName',
          name: badName,
          position: 9,
        );
        expect(bad.outcome, MergeTargetFolderOutcome.failed, reason: badName);
        expect(bad.errorCode, 'folderNameInvalid', reason: badName);
      }
      final rootRowMismatch = ensureMergeTargetFolder(
        targetRoot: root,
        targetLibraryId: 'lib-target',
        folderId: 'old-id',
        name: 'ClashName',
        position: 99,
      );
      expect(rootRowMismatch.outcome, MergeTargetFolderOutcome.conflict);
      expect(rootRowMismatch.errorCode, 'existingFolderRowMismatch');
      expect(
        _rowCount(root, table: 'pixiv_folders'),
        2,
      );
      expect(
        ensureMergeTargetFolder(
          targetRoot: root,
          targetLibraryId: 'lib-target',
          folderId: 'root',
          name: '另一个好名字',
          position: 5,
        ).errorCode,
        'folderIdInvalid',
      );
    });
  });

  group('deleteMergeSourceDownloadRow / cleanupMergeQuarantineEntity', () {
    test('源行快照不匹配绝不删；匹配则只删该行、不删文件/其它行/identity', () {
      final root = _makeLibrary('del-source', libraryId: 'lib-src');
      final folder = _addFolder(root, id: 'f1', name: '源夹', position: 1);
      _insertRow(
        folder,
        id: 'pixiv1',
        title: '源作品一',
        subtitle: 'sub',
        time: 11,
        directory: 'pixiv1',
        size: 5,
        json: '{"a":1}',
      );
      _insertRow(
        folder,
        id: 'pixiv2',
        title: '源作品二',
        time: 22,
        directory: 'pixiv2',
        size: 7,
        json: '{"b":2}',
      );
      final entity = File(p.join(folder, 'pixiv1'))
        ..writeAsStringSync('work-bytes-must-stay');
      final snapshot = _snapshotOf(folder, 'pixiv1');
      final mismatch = MergeSourceRowSnapshot(
        id: snapshot.id,
        title: '不是同一条',
        subtitle: snapshot.subtitle,
        time: snapshot.time,
        directory: snapshot.directory,
        size: snapshot.size,
        json: snapshot.json,
      );
      final refused = deleteMergeSourceDownloadRow(
        sourceFolderPath: folder,
        expectedRow: mismatch,
      );
      expect(refused.outcome, MergeSourceRowDeleteOutcome.snapshotMismatch);
      expect(refused.ok, isFalse);
      expect(refused.existingRow?['title'], '源作品一');
      expect(_rowCount(folder), 2);
      expect(entity.readAsStringSync(), 'work-bytes-must-stay');

      final deleted = deleteMergeSourceDownloadRow(
        sourceFolderPath: folder,
        expectedRow: snapshot,
      );
      expect(deleted.outcome, MergeSourceRowDeleteOutcome.deleted);
      expect(deleted.ok, isTrue);
      expect(deleted.deleted, isTrue);
      expect(deleted.downloadId, 'pixiv1');
      expect(deleted.existingRow?['title'], '源作品一');
      expect(_rowCount(folder), 1);
      expect(_readRow(folder, 'pixiv2')['title'], '源作品二');
      expect(entity.readAsStringSync(), 'work-bytes-must-stay');
      expect(
        _rowCount(folder, table: 'pixiv_folder_identity'),
        1,
      );
      final again = deleteMergeSourceDownloadRow(
        sourceFolderPath: folder,
        expectedRow: snapshot,
      );
      expect(again.outcome, MergeSourceRowDeleteOutcome.alreadyAbsent);
      expect(again.ok, isTrue);
      expect(_rowCount(folder), 1);

      final rootDb = sqlite3.open(
        p.join(root, 'download.db'),
        mode: OpenMode.readOnly,
      );
      try {
        expect(
            rootDb
                .select('SELECT count(*) AS n FROM pixiv_folders')
                .single['n'],
            2);
        expect(
            rootDb
                .select('SELECT count(*) AS n FROM pixiv_library')
                .single['n'],
            1);
      } finally {
        rootDb.dispose();
      }
    });

    test('源 DB 缺失：failed 且不创建文件', () {
      final missingFolder = p.join(_sandbox.path, 'no-such-source-dir');
      final result = deleteMergeSourceDownloadRow(
        sourceFolderPath: missingFolder,
        expectedRow: const MergeSourceRowSnapshot(
          id: 'pixiv1',
          directory: 'pixiv1',
        ),
      );
      expect(result.outcome, MergeSourceRowDeleteOutcome.failed);
      expect(result.ok, isFalse);
      expect(Directory(missingFolder).existsSync(), isFalse);
    });

    test('隔离目录清理：只删自己的实体与空隔离根，保留其它作品/未知文件', () {
      final root = _makeLibrary('quarantine-root');
      final folder = _addFolder(root, id: 'f1', name: '源夹', position: 1);
      const mergeId = 'merge-q';
      final quarantineRoot =
          Directory(p.join(folder, '.pixiv_merge_removed_$mergeId'))
            ..createSync();
      final work1 = Directory(p.join(quarantineRoot.path, 'pixiv1'))
        ..createSync();
      File(p.join(work1.path, 'a.jpg'))
        ..createSync(recursive: true)
        ..writeAsStringSync('one');
      Directory(p.join(work1.path, 'empty-sub')).createSync();
      final work2 = Directory(p.join(quarantineRoot.path, 'pixiv2'))
        ..createSync();
      File(p.join(work2.path, 'b.jpg')).writeAsStringSync('two');
      final unrelated = File(p.join(folder, 'unrelated.bin'))
        ..writeAsStringSync('must stay');
      final foreignRoot = Directory(p.join(root, '.pixiv_merge_removed_other'))
        ..createSync();
      final foreignFile = File(p.join(foreignRoot.path, 'other.jpg'))
        ..writeAsStringSync('other merge');

      final cleaned = cleanupMergeQuarantineEntity(
        sourceFolderPath: folder,
        mergeId: mergeId,
        workId: 'pixiv1',
      );
      expect(cleaned.outcome, MergeQuarantineCleanupOutcome.cleaned);
      expect(cleaned.ok, isTrue);
      expect(cleaned.cleaned, isTrue);
      expect(cleaned.removedFiles, 1);
      expect(cleaned.removedDirectories, 2); // empty-sub + pixiv1
      expect(cleaned.quarantineRootRemoved, isFalse);
      expect(work1.existsSync(), isFalse);
      expect(work2.existsSync(), isTrue);
      expect(quarantineRoot.existsSync(), isTrue);
      expect(unrelated.readAsStringSync(), 'must stay');
      expect(foreignFile.readAsStringSync(), 'other merge');

      final second = cleanupMergeQuarantineEntity(
        sourceFolderPath: folder,
        mergeId: mergeId,
        workId: 'pixiv2',
      );
      expect(second.outcome, MergeQuarantineCleanupOutcome.cleaned);
      expect(second.removedFiles, 1);
      expect(second.quarantineRootRemoved, isTrue);
      expect(quarantineRoot.existsSync(), isFalse);
      expect(unrelated.existsSync(), isTrue);
      expect(foreignRoot.existsSync(), isTrue);
      expect(foreignFile.existsSync(), isTrue);

      final absent = cleanupMergeQuarantineEntity(
        sourceFolderPath: folder,
        mergeId: mergeId,
        workId: 'pixiv2',
      );
      expect(absent.outcome, MergeQuarantineCleanupOutcome.alreadyAbsent);
      expect(absent.ok, isTrue);
      expect(absent.quarantineRootRemoved, isFalse);
    });

    test('隔离清理接受非法路径/链接时保守拒绝；尚未清理的链接/目录不删', () {
      final root = _makeLibrary('quarantine-link');
      final folder = _addFolder(root, id: 'f1', name: '源夹', position: 1);
      const mergeId = 'merge-link';
      final quarantineRoot =
          Directory(p.join(folder, '.pixiv_merge_removed_$mergeId'))
            ..createSync();
      final victim = File(p.join(folder, 'victim.txt'))
        ..writeAsStringSync('victim');
      final entity = Directory(p.join(quarantineRoot.path, 'pixiv-link'))
        ..createSync();
      final payload = File(p.join(entity.path, 'payload.txt'))
        ..writeAsStringSync('payload');
      Link? link;
      try {
        link = Link(p.join(entity.path, 'escape-link'))
          ..createSync(victim.path);
      } on FileSystemException {
        link = null;
      }
      if (link == null) {
        // Windows 无 symlink 权限时无法构造链接，只验证非法 workId 分支。
        final unsafe = cleanupMergeQuarantineEntity(
          sourceFolderPath: folder,
          mergeId: mergeId,
          workId: '../escape',
        );
        expect(unsafe.outcome, MergeQuarantineCleanupOutcome.unsafePath);
        expect(payload.existsSync(), isTrue);
        return;
      }
      final refused = cleanupMergeQuarantineEntity(
        sourceFolderPath: folder,
        mergeId: mergeId,
        workId: 'pixiv-link',
      );
      expect(refused.outcome, MergeQuarantineCleanupOutcome.containsLink);
      expect(refused.ok, isFalse);
      expect(payload.existsSync(), isTrue);
      expect(link.existsSync(), isTrue);
      expect(victim.readAsStringSync(), 'victim');

      final unsafe = cleanupMergeQuarantineEntity(
        sourceFolderPath: folder,
        mergeId: mergeId,
        workId: '../escape',
      );
      expect(unsafe.outcome, MergeQuarantineCleanupOutcome.unsafePath);
      expect(entity.existsSync(), isTrue);
      final unsafeMerge = cleanupMergeQuarantineEntity(
        sourceFolderPath: folder,
        mergeId: '../merge-link',
        workId: 'pixiv-link',
      );
      expect(unsafeMerge.outcome, MergeQuarantineCleanupOutcome.unsafePath);
    });
  });

  group('space estimate（纯函数/可注入探针，不写盘）', () {
    const int mib = 1024 * 1024;

    test('estimatedRequired 公式：moveBytes + max(64 MiB, ceil(moveBytes*5%)) 边界',
        () {
      expect(pixivMergeSafetyMarginBytes(0), 64 * mib);
      expect(pixivMergeEstimatedRequiredBytes(0), 64 * mib);
      expect(pixivMergeSafetyMarginBytes(100 * mib), 64 * mib);
      expect(pixivMergeEstimatedRequiredBytes(100 * mib), 164 * mib);

      const threshold = 64 * mib * 20; // 5% 正好 == 64 MiB
      expect(pixivMergeSafetyMarginBytes(threshold), 64 * mib);
      expect(
        pixivMergeEstimatedRequiredBytes(threshold),
        threshold + 64 * mib,
      );
      expect(pixivMergeSafetyMarginBytes(threshold + 1), 64 * mib + 1);
      expect(
        pixivMergeEstimatedRequiredBytes(threshold + 1),
        threshold + 1 + 64 * mib + 1,
      );

      const twoGiB = 2 * 1024 * mib;
      const fivePercent = (twoGiB * 5 + 99) ~/ 100;
      expect(fivePercent, greaterThan(64 * mib));
      expect(pixivMergeSafetyMarginBytes(twoGiB), fivePercent);
      expect(
        pixivMergeEstimatedRequiredBytes(twoGiB),
        twoGiB + fivePercent,
      );
    });

    test('注入 probe：相等即充足、少 1 字节不足、未知与异常均只警告不阻塞', () async {
      final root = Directory(p.join(_sandbox.path, 'space-known'))
        ..createSync();
      String? probed;
      final enough = await estimatePixivMergeSpace(
        5 * mib,
        root.path,
        probe: (path) {
          probed = path;
          return 5 * mib;
        },
      );
      expect(enough.requiredBytes, 5 * mib);
      expect(enough.estimatedRequired, 5 * mib);
      expect(enough.availableBytes, 5 * mib);
      expect(enough.sufficient, isTrue);
      expect(enough.unknown, isFalse);
      expect(enough.status, MergeSpaceStatus.sufficient);
      expect(enough.blocksMerge, isFalse);
      expect(enough.isSufficient, isTrue);
      expect(enough.warning, isNull);
      expect(probed, p.normalize(p.absolute(root.path)));

      final short = await estimatePixivMergeSpace(
        1000,
        root.path,
        probe: (path) async => 999,
      );
      expect(short.availableBytes, 999);
      expect(short.sufficient, isFalse);
      expect(short.unknown, isFalse);
      expect(short.status, MergeSpaceStatus.insufficient);
      expect(short.blocksMerge, isTrue);
      expect(short.isInsufficient, isTrue);
      expect(short.warning, isNotNull);
      expect(short.warning, contains('不足'));
      expect(short.warning, contains('999'));

      final unknownProbe = await estimatePixivMergeSpace(
        1000,
        root.path,
        probe: (_) => -1,
      );
      expect(unknownProbe.availableBytes, kPixivMergeSpaceAvailableUnknown);
      expect(unknownProbe.sufficient, isNull);
      expect(unknownProbe.unknown, isTrue);
      expect(unknownProbe.status, MergeSpaceStatus.unknown);
      expect(unknownProbe.blocksMerge, isFalse);
      expect(unknownProbe.warning, isNotNull);

      final negative = await estimatePixivMergeSpace(
        1000,
        root.path,
        probe: (_) => -12345,
      );
      expect(negative.unknown, isTrue);
      expect(negative.sufficient, isNull);

      final throwing = await estimatePixivMergeSpace(
        1000,
        root.path,
        probe: (path) => throw StateError('probe failed'),
      );
      expect(throwing.unknown, isTrue);
      expect(throwing.sufficient, isNull);
      expect(throwing.blocksMerge, isFalse);
      expect(throwing.warning, isNotNull);
      expect(throwing.toJson()['sufficient'], isNull);

      final zeroAvailable = await estimatePixivMergeSpace(
        0,
        root.path,
        probe: (_) => 0,
      );
      expect(zeroAvailable.sufficient, isTrue);
      expect(zeroAvailable.unknown, isFalse);
      expect(zeroAvailable.blocksMerge, isFalse);
      expect(Directory(root.path).listSync(), isEmpty);
    });

    test('targetRoot 不存在时探针拿最近存在祖先；不创建目录/文件', () async {
      final before = _treeDigest(_sandbox.path);
      final base = Directory(p.join(_sandbox.path, 'space-base'))..createSync();
      final nested = p.join(base.path, 'does', 'not', 'exist');
      String? seen;
      final result = await estimatePixivMergeSpace(
        10,
        nested,
        probe: (path) {
          seen = path;
          return 100;
        },
      );
      expect(seen, p.normalize(p.absolute(base.path)));
      expect(result.sufficient, isTrue);
      expect(result.probedPath, seen);
      expect(Directory(nested).existsSync(), isFalse);
      expect(Directory(base.path).listSync(), isEmpty);
      expect(_treeDigest(_sandbox.path), isNot(equals(before)));
      final afterBaseOnly = _treeDigest(_sandbox.path);
      final again = await estimatePixivMergeSpace(
        10,
        nested,
        probe: (_) => 100,
      );
      expect(again.sufficient, isTrue);
      expect(_treeDigest(_sandbox.path), equals(afterBaseOnly));

      var called = false;
      final blank = await estimatePixivMergeSpace(
        10,
        '   ',
        probe: (_) {
          called = true;
          return 100;
        },
      );
      expect(called, isFalse);
      expect(blank.unknown, isTrue);
      expect(blank.warning, isNotNull);
      expect(blank.probedPath, isNull);

      await expectLater(
        estimatePixivMergeSpace(-1, base.path, probe: (_) => 100),
        throwsArgumentError,
      );
    });

    test('df -k 解析：KiB→bytes、CRLF、欠列/非数字/负数/仅表头 → -1', () {
      const header =
          'Filesystem     1K-blocks    Used Available Use% Mounted on';
      expect(
        parsePixivMergeDfAvailableBytes(
          '$header\n/dev/block/dm-1 1000 200 800 20% /data\n',
        ),
        800 * 1024,
      );
      expect(
        parsePixivMergeDfAvailableBytes(
          '$header\r\n/dev/block/dm-1 1000 200 0 100% /data\r\n',
        ),
        0,
      );
      expect(
        parsePixivMergeDfAvailableBytes(
          '$header\n/dev/block/dm-1 1000 200 800 20% /data with space\n',
        ),
        800 * 1024,
      );
      expect(parsePixivMergeDfAvailableBytes('$header\n'), -1);
      expect(parsePixivMergeDfAvailableBytes(''), -1);
      expect(parsePixivMergeDfAvailableBytes('$header\n/dev/x 1 2 bad 3% /\n'),
          -1);
      expect(
          parsePixivMergeDfAvailableBytes('$header\n/dev/x 1 2 -5 3% /\n'), -1);
      expect(parsePixivMergeDfAvailableBytes('$header\n/dev/x 1 2\n'), -1);
      expect(parsePixivMergeDfAvailableBytes('only one line'), -1);
    });

    test('未注入 probe：Windows 不执行 df，未知只警告不阻塞', () async {
      if (!Platform.isWindows) return;
      final root = Directory(p.join(_sandbox.path, 'space-win'))..createSync();
      final result = await estimatePixivMergeSpace(1, root.path);
      expect(result.unknown, isTrue);
      expect(result.availableBytes, kPixivMergeSpaceAvailableUnknown);
      expect(result.sufficient, isNull);
      expect(result.status, MergeSpaceStatus.unknown);
      expect(result.blocksMerge, isFalse);
      expect(result.warning, isNotNull);
      expect(Directory(root.path).listSync(), isEmpty);
    });
  });

  group('D 预检：只读合法/路径安全/根级阻塞', () {
    test('合法目标（非空/0 作品）：摘要、映射、保留项、零写与指纹稳定', () async {
      final data = _pfData('pf_ok_data');
      final source = _makeLibrary('pf_ok_src', libraryId: 'src-lib');
      final sourceSub =
          _addFolder(source, id: 'sf1', name: '分组 A', position: 1);
      final target = _makeLibrary('pf_ok_tgt', libraryId: 'tgt-lib');
      final targetSub =
          _addFolder(target, id: 'tf1', name: '已有分组', position: 1);
      await _pfWork(source, id: 'pixiv101', name: 'd1', form: 'dir', content: 'a');
      await _pfWork(sourceSub,
          id: 'pixiv102', name: 'z.zip', form: 'zip', content: 'b');
      await _pfWork(target,
          id: 'pixiv201', name: 'targetwork', form: 'dir', content: 't');
      await _pfWork(targetSub,
          id: 'pixiv202', name: 'targetsub', form: 'dir', content: 'ts');
      File(p.join(target, 'target_unknown.bin')).writeAsStringSync('x');
      Directory(p.join(targetSub, 'otherdir')).createSync();
      File(p.join(targetSub, 'otherdir', 'a.txt')).writeAsStringSync('y');
      _insertRow(targetSub,
          id: 'target-other-1',
          directory: 'otherdir',
          json: jsonEncode(<String, Object?>{'id': 'target-other-1'}));
      File(p.join(source, 'source_unknown.txt')).writeAsStringSync('z');

      final srcBefore = _treeDigest(source);
      final tgtBefore = _treeDigest(target);
      final dataBefore = _treeDigest(data);
      final pre = await _pfRun(data, source, target);
      expect(
        pre.blockers,
        isEmpty,
        reason: pre.blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );
      expect(pre.summary.movedCount, 2);
      expect(pre.summary.duplicateCount, 0);
      expect(pre.summary.conflictCount, 0);
      expect(pre.summary.totalCount, 2);
      expect(pre.summary.moveBytes, greaterThan(0));
      expect(
        pre.summary.safetyMargin,
        pixivMergeSafetyMarginBytes(pre.summary.moveBytes),
      );
      expect(
        pre.summary.estimatedRequired,
        pre.summary.moveBytes + pre.summary.safetyMargin,
      );
      expect(pre.plan.sourceLibraryId, 'src-lib');
      expect(pre.plan.targetLibraryId, 'tgt-lib');
      expect(pre.fingerprint, isNotEmpty);

      final rootMap = pre.folders.first;
      expect(rootMap.sourceFolderId, 'root');
      expect(rootMap.targetFolderId, 'root');
      expect(rootMap.isNew, isFalse);
      expect(rootMap.targetPath, '.');
      final mapped =
          pre.folders.singleWhere((f) => f.sourceFolderId == 'sf1');
      expect(mapped.isNew, isTrue);
      expect(mapped.targetName, '分组 A（合并）');
      expect(mapped.targetPath, '分组 A（合并）');
      expect(mapped.targetPosition, 2);
      expect(mapped.state, MergeFolderState.planned);
      expect(mapped.createdByMerge, isFalse);
      expect(mapped.moveItemCount, 1);
      final zipItem = pre.items.singleWhere((i) => i.workId == 'pixiv102');
      expect(zipItem.state, MergeItemState.move);
      expect(zipItem.form, PixivForm.zip);
      expect(zipItem.targetPath,
          p.join(target, '分组 A（合并）', 'z.zip'));
      expect(zipItem.targetFolderId, mapped.targetFolderId);
      expect(zipItem.stage, MergeItemStage.planned);
      expect(zipItem.historyStatus, MergeHistoryMapStatus.mapped);
      expect(zipItem.oldTarget, isNotNull);
      expect(zipItem.newTarget, contains(mapped.targetFolderId));

      expect(
        pre.retainedItems.where((r) =>
            r.side == MergeSide.target &&
            r.kind == MergeRetainedKind.unknownEntry &&
            r.targetPath == p.join(target, 'target_unknown.bin')),
        hasLength(1),
      );
      expect(
        pre.retainedItems.where((r) =>
            r.side == MergeSide.target &&
            r.kind == MergeRetainedKind.nonPixivRow &&
            r.rowId == 'target-other-1'),
        hasLength(1),
      );
      expect(
        pre.retainedItems.where((r) =>
            r.side == MergeSide.source &&
            r.kind == MergeRetainedKind.unknownEntry &&
            r.sourcePath == p.join(source, 'source_unknown.txt')),
        hasLength(1),
      );
      expect(pre.retainedCounts.sourceTotal, 1);
      expect(pre.retainedCounts.targetTotal, 2);
      expect(pre.retainedCounts.retainedTotal, 3);

      // 只读：源/目标/数据目录逐字节未变，不建 journal/locations/目标夹。
      expect(_treeDigest(source), srcBefore);
      expect(_treeDigest(target), tgtBefore);
      expect(_treeDigest(data), dataBefore);
      expect(
          File(p.join(data, 'pixiv_library_locations.json')).existsSync(),
          isFalse);
      expect(Directory(p.join(data, 'pixiv_library_merge')).existsSync(),
          isFalse);
      expect(Directory(p.join(target, '分组 A（合并）')).existsSync(), isFalse);

      // 再次预检指纹稳定（即使新 folder UUID 不同）。
      final pre2 = await _pfRun(data, source, target);
      expect(pre2.fingerprint, pre.fingerprint);

      // 合法但 0 作品的目标库也允许（不因空库降级成普通空目录）。
      final target0 = _makeLibrary('pf_ok_tgt0', libraryId: 'tgt0-lib');
      final pre0 = await _pfRun(data, source, target0);
      expect(pre0.blockers, isEmpty);
      expect(pre0.summary.movedCount, 2);
      expect(pre0.targetLibraryId, 'tgt0-lib');
      expect(Directory(p.join(target0, '分组 A（合并）')).existsSync(), isFalse);
      expect(_treeDigest(data), dataBefore);
    });

    test('路径安全：同/嵌套/App.dataPath/普通根/盘符根/大小写/缺失', () async {
      final data = _pfData('pf_path_data');
      final base = _pfData('pf_path_base');
      Directory(p.join(base, 'src')).createSync();
      Directory(p.join(base, 'dst')).createSync();
      final src = p.join(base, 'src');
      final dst = p.join(base, 'dst');
      Directory(p.join(src, 'inner')).createSync();
      Directory(p.join(data, 'other_internal')).createSync();
      Directory(p.join(data, 'download')).createSync();
      Directory(p.join(data, 'download_pixiv')).createSync();
      final ordinaryRoot = p.join(base, 'ordinary');
      Directory(p.join(ordinaryRoot, 'child')).createSync(recursive: true);
      final ordinaryRoots = <String>[ordinaryRoot, p.join(data, 'download')];

      List<String> codes(String from, String to,
              {List<String>? ordinary}) =>
          validatePixivMergeRoots(
            from: from,
            to: to,
            dataPath: data,
            ordinaryDownloadRoots: ordinary ?? ordinaryRoots,
          ).map((b) => b.code).toList();

      expect(codes(src, src), contains('sameRoot'));
      expect(codes(src, p.join(src, 'inner')), contains('nestedRoots'));
      expect(codes(p.join(src, 'inner'), src), contains('nestedRoots'));
      expect(codes(data, dst), contains('appDataPathItself'));
      expect(codes(_sandbox.path, dst), contains('appDataPathAncestor'));
      expect(codes(p.join(data, 'other_internal'), dst),
          contains('appDataPathDisallowed'));
      expect(codes(p.join(data, 'download'), dst),
          contains('appDataPathDisallowed'));
      expect(codes(dst, p.join(data, 'other_internal')),
          contains('appDataPathDisallowed'));
      // 唯一放行：<App.dataPath>/download_pixiv
      expect(codes(p.join(data, 'download_pixiv'), dst), isEmpty);
      // 普通下载根共用（双向）
      expect(codes(p.join(ordinaryRoot, 'child'), dst, ordinary: ordinaryRoots),
          contains('ordinaryRootShared'));
      expect(codes(src, ordinaryRoot, ordinary: ordinaryRoots),
          contains('ordinaryRootShared'));
      // 文件系统根 / 相对路径 / 空 / NUL / 缺失 / 普通文件。
      expect(codes(p.rootPrefix(src), dst), contains('filesystemRoot'));
      expect(codes('relative/src', dst), contains('pathNotAbsolute'));
      expect(codes('', dst), contains('pathEmpty'));
      expect(codes('$base${p.separator}src\u0000x', dst),
          contains('pathInvalid'));
      expect(codes(p.join(base, 'missing'), dst), contains('rootMissing'));
      final file = File(p.join(base, 'plain_file'));
      file.writeAsStringSync('x');
      expect(codes(file.path, dst), contains('rootNotDirectory'));

      // Windows 大小写不敏感/规范路径。
      if (Platform.isWindows) {
        expect(
          codes(src.toUpperCase(), '$dst${p.separator}'),
          isEmpty,
        );
        // 同一路径以大小写变体传入仍是同一根。
        expect(codes(src, src.toUpperCase()), contains('sameRoot'));
      }
    });

    test('根级阻塞逐项 + 消除后预检成功', () async {
      final data = _pfData('pf_block_data');
      final source = _makeLibrary('pf_block_src', libraryId: 'src-lib');
      final sourceSub = _addFolder(source, id: 'sf1', name: '分组A', position: 1);
      final target = _makeLibrary('pf_block_tgt', libraryId: 'tgt-lib');
      _addFolder(target, id: 'tf1', name: '目标夹', position: 1);
      await _pfWork(source, id: 'pixiv301', name: 'w301', form: 'dir', content: 'a');
      await _pfWork(sourceSub,
          id: 'pixiv302', name: 'w302.zip', form: 'zip', content: 'b');
      final srcLib = _rootLibraryId(source);

      Future<List<String>> codes({PixivLibraryMergeOptions? options, String? to}) async {
        final pre = await _pfRun(data, source, to ?? target,
            options: options ?? _pfOptions(data, source));
        return _pfCodes(pre);
      }

      // M2 journal
      final rootMoveJournal = File(p.join(data, 'pixiv_root_move.json'));
      rootMoveJournal.writeAsStringSync('{}');
      expect(await codes(), contains('pendingPixivRootMove'));
      rootMoveJournal.deleteSync();

      // 运行中的迁移任务 / M4 锁
      expect(await codes(options: _pfOptions(data, source, taskRunning: true)),
          contains('migrationTaskRunning'));
      expect(await codes(options: _pfOptions(data, source, locked: true)),
          contains('downloadMigrationLocked'));

      // 相关未完成下载任务阻塞；无关/已完成任务不阻塞。
      final related = <PixivLibraryMergeTaskSnapshot>[
        PixivLibraryMergeTaskSnapshot(
          title: '相关暂停任务',
          sourceKey: 'pixiv',
          state: 'paused',
          pixivTarget: <String, String>{
            'root': source,
            'libraryId': srcLib,
            'folderId': 'root',
          },
        ),
      ];
      expect(
          await codes(options: _pfOptions(data, source, tasks: related)),
          contains('relatedDownloadTasks'));
      final unrelated = <PixivLibraryMergeTaskSnapshot>[
        PixivLibraryMergeTaskSnapshot(
          title: '无关任务',
          sourceKey: 'pixiv',
          state: 'active',
          pixivTarget: <String, String>{
            'root': p.join(_sandbox.path, 'unrelated_lib'),
            'libraryId': 'other-lib',
            'folderId': 'other-folder',
          },
        ),
        PixivLibraryMergeTaskSnapshot(
          title: '已完成相关任务',
          sourceKey: 'pixiv',
          completed: true,
          pixivTarget: <String, String>{
            'root': source,
            'libraryId': srcLib,
            'folderId': 'root',
          },
        ),
      ];
      expect(await codes(options: _pfOptions(data, source, tasks: unrelated)),
          isNot(contains('relatedDownloadTasks')));
      // 共享全局队列文件本身不误判；队列里有相关残留才阻塞。
      final queueDir = Directory(p.join(data, 'download'))..createSync();
      final queueFile = File(p.join(queueDir.path, 'download_queue.json'));
      queueFile.writeAsStringSync(jsonEncode(<Object?>[
        <String, Object?>{
          'sourceKey': 'pixiv',
          'baseName': '无关队列任务',
          'target': <String, Object?>{
            'root': p.join(_sandbox.path, 'unrelated_lib'),
            'libraryId': 'other-lib',
            'folderId': 'other-folder',
          },
        },
      ]));
      expect(await codes(), isNot(contains('relatedDownloadTasks')));
      queueFile.writeAsStringSync(jsonEncode(<Object?>[
        <String, Object?>{
          'sourceKey': 'pixiv',
          'baseName': '相关队列任务',
          'paused': true,
          'target': <String, Object?>{
            'root': source,
            'libraryId': srcLib,
            'folderId': 'root',
          },
        },
      ]));
      expect(await codes(), contains('relatedDownloadTasks'));
      queueFile.writeAsStringSync('not-json');
      expect(await codes(), contains('downloadQueueUnreadable'));
      queueFile.deleteSync();

      // 同 libraryId 的异目录副本。
      final sameIdTarget =
          _makeLibrary('pf_block_sameid', libraryId: srcLib);
      expect(await codes(to: sameIdTarget), contains('sameLibraryId'));
      // 目标 redirect key / 解析到别处 / 其它 root/redirect 指向目标。
      _pfLocations(data, redirects: <String, String>{target: target});
      expect(await codes(), contains('targetIsRedirectKey'));
      final other = _pfData('pf_block_other');
      _pfLocations(data, redirects: <String, String>{target: other});
      expect(await codes(), contains('targetResolvesElsewhere'));
      _pfLocations(data,
          roots: <String>[other], redirects: <String, String>{other: target});
      final otherCodes = await codes();
      expect(otherCodes, contains('otherRootPointsToTarget'));
      // 同 libraryId 的其它 root 副本。
      final aliasLib =
          _makeLibrary('pf_block_aliaslib', libraryId: _rootLibraryId(target));
      _pfLocations(data, roots: <String>[aliasLib]);
      expect(await codes(), contains('otherRootHasTargetLibraryId'));
      File(p.join(data, 'pixiv_library_locations.json')).deleteSync();
      expect(await codes(), isEmpty);

      // pending pixiv_operations。
      _insertOperation(source, id: 'pf-op-1', stage: 'prepared');
      expect(await codes(), contains('pendingPixivOperations'));
      final srcDb = sqlite3.open(p.join(source, 'download.db'));
      try {
        srcDb.execute(
            "UPDATE pixiv_operations SET stage='complete' WHERE id='pf-op-1'");
      } finally {
        srcDb.dispose();
      }
      expect(await codes(), isEmpty);

      // 暂存/部分产物 + 无归属 .pixiv_merge_*。
      final artifact = File(p.join(sourceSub, '.pixiv_download_tmp'));
      artifact.writeAsStringSync('x');
      expect(await codes(), contains('pendingArtifact'));
      artifact.deleteSync();
      final pending = File(p.join(target, '.pixiv_pending_part'));
      pending.writeAsStringSync('x');
      expect(await codes(), contains('pendingArtifact'));
      pending.deleteSync();
      final mergeResidual = Directory(p.join(target, '.pixiv_merge_staging_old'))
        ..createSync();
      expect(await codes(), contains('mergeArtifactResidual'));
      mergeResidual.deleteSync(recursive: true);
      expect(await codes(), isEmpty);

      // 活动 folder 有 pending 下载。
      try {
        PixivLibrary.hasPendingDownloads = (folder) => true;
        expect(await codes(), contains('folderHasPendingDownloads'));
      } finally {
        PixivLibrary.hasPendingDownloads = null;
      }
      expect(await codes(), isEmpty);

      // local_trash.db 引用源根 → 阻塞；不引用 → 不阻塞。
      final trashFile = File(p.join(data, 'local_trash.db'));
      var trashDb = sqlite3.open(trashFile.path);
      try {
        trashDb.execute('CREATE TABLE local_trash(id TEXT PRIMARY KEY, '
            'original_path TEXT, trashed_path TEXT, source_db_path TEXT, '
            'snapshot_json TEXT)');
        trashDb.execute(
          'INSERT INTO local_trash VALUES(?,?,?,?,?)',
          <Object?>['t1', p.join(source, 'w301'), '', '', '{}'],
        );
      } finally {
        trashDb.dispose();
      }
      expect(await codes(), contains('trashReferencesRoots'));
      trashDb = sqlite3.open(trashFile.path);
      try {
        trashDb.execute('DELETE FROM local_trash');
        trashDb.execute(
          'INSERT INTO local_trash VALUES(?,?,?,?,?)',
          <Object?>[
            't2',
            p.join(_sandbox.path, 'unrelated_other', 'x'),
            '',
            '',
            '{}',
          ],
        );
      } finally {
        trashDb.dispose();
      }
      expect(await codes(), isNot(contains('trashReferencesRoots')));
      trashFile.deleteSync();
      expect(await codes(), isEmpty);

      // 源没有 Pixiv 行 → 拒绝。
      final emptySource = _makeLibrary('pf_block_empty', libraryId: 'empty-lib');
      final emptyPre = await _pfRun(data, emptySource, target,
          options: _pfOptions(data, emptySource));
      expect(_pfCodes(emptyPre), contains('noPixivWorks'));
      // 源不是当前生效根。
      final wrongCurrent = await preflightPixivLibraryMerge(
        from: source,
        to: target,
        options: _pfOptions(data, target),
      );
      expect(_pfCodes(wrongCurrent), contains('sourceNotCurrentRoot'));
    });
  });

  group('D 预检：分类矩阵/文件夹命名/空间/指纹', () {
    test('分类矩阵：同 ID 异内容/异形态/多版本/损坏/同名/源多份/未知保留', () async {
      final data = _pfData('pf_matrix_data');
      final source = _makeLibrary('pf_matrix_src', libraryId: 'src-lib');
      final sf = _addFolder(source, id: 'sf', name: '重复夹', position: 1);
      final sf2 = _addFolder(source, id: 'sf2', name: '变异夹', position: 2);
      final target = _makeLibrary('pf_matrix_tgt', libraryId: 'tgt-lib');
      final tf = _addFolder(target, id: 'tf', name: '目标夹', position: 1);

      // 101：目标 root + 其它 folder 两个同内容副本 → duplicate，规范条目 root 优先。
      await _pfWork(source, id: 'pixiv101', name: 'same101', form: 'dir', content: 'k');
      await _pfWork(target,
          id: 'pixiv101', name: 'tsame101', form: 'dir', content: 'k');
      await _pfWork(tf,
          id: 'pixiv101', name: 'tsame101b', form: 'dir', content: 'k');
      // 102：同 ID 异内容。
      await _pfWork(source, id: 'pixiv102', name: 'w102', form: 'dir', content: 'a');
      await _pfWork(target,
          id: 'pixiv102', name: 'tw102', form: 'dir', content: 'b');
      // 103：同 ID 异形态（源目录 vs 目标 zip）。
      await _pfWork(source, id: 'pixiv103', name: 'w103', form: 'dir', content: 'c');
      await _pfWork(target,
          id: 'pixiv103', name: 'tw103.zip', form: 'zip', content: 'c');
      // 104：目标多版本（root+tf 异内容）。
      await _pfWork(source, id: 'pixiv104', name: 'w104', form: 'dir', content: 'd');
      await _pfWork(target,
          id: 'pixiv104', name: 'tw104a', form: 'dir', content: 'd1');
      await _pfWork(tf,
          id: 'pixiv104', name: 'tw104b', form: 'dir', content: 'd2');
      // 105：目标同 ID 行实体缺失。
      await _pfWork(source, id: 'pixiv105', name: 'w105', form: 'dir', content: 'e');
      _insertRow(target,
          id: 'pixiv105', directory: 'missing105', json: _pfJson('pixiv105'), size: 1);
      // 106：目标同名未知文件占位。
      await _pfWork(source,
          id: 'pixiv106', name: 'occupied', form: 'dir', content: 'f');
      File(p.join(target, 'occupied')).writeAsStringSync('x');
      // 107：目标同名不同 ID。
      await _pfWork(source,
          id: 'pixiv107', name: 'clashdir', form: 'dir', content: 'g');
      await _pfWork(target,
          id: 'pixiv170', name: 'clashdir', form: 'dir', content: 'other');
      // 108/109：同批同名不同 ID。
      await _pfWork(source,
          id: 'pixiv108', name: 'batchname', form: 'dir', content: 'h');
      await _pfWork(source,
          id: 'pixiv109', name: 'batchname', form: 'dir', content: 'i');
      // 110：源同 ID 同内容两份（root + sf）→ root 代表 move，另一份 duplicate。
      await _pfWork(source,
          id: 'pixiv110', name: 'identicalA', form: 'dir', content: 'x');
      await _pfWork(sf,
          id: 'pixiv110', name: 'identicalB', form: 'dir', content: 'x');
      // 111：源同 ID 异内容两份 → 全部 conflict。
      await _pfWork(source,
          id: 'pixiv111', name: 'varA', form: 'dir', content: 'x');
      await _pfWork(sf2,
          id: 'pixiv111', name: 'varB', form: 'dir', content: 'y');
      // 112：空目录；113：不支持扩展；114：损坏 zip；115：越界 directory。
      Directory(p.join(source, 'empty112')).createSync();
      _insertRow(source,
          id: 'pixiv112',
          directory: 'empty112',
          json: _pfJson('pixiv112'),
          size: 0);
      File(p.join(source, 'bad113.txt')).writeAsStringSync('no');
      _insertRow(source,
          id: 'pixiv113',
          directory: 'bad113.txt',
          json: _pfJson('pixiv113'),
          size: 2);
      File(p.join(source, 'bad114.zip')).writeAsBytesSync(<int>[1, 2, 3, 4]);
      _insertRow(source,
          id: 'pixiv114',
          directory: 'bad114.zip',
          json: _pfJson('pixiv114'),
          size: 4);
      _insertRow(source,
          id: 'pixiv115',
          directory: '../outside115',
          json: _pfJson('pixiv115'),
          size: 0);
      // 116：源行 json 含指向源根的绝对路径字段 → conflict pathInvalid。
      await _pfWork(source,
          id: 'pixiv116', name: 'ref116', form: 'dir', content: 'r');
      final sourceDb = sqlite3.open(p.join(source, 'download.db'));
      try {
        sourceDb.execute('UPDATE download SET json=? WHERE id=?', <Object?>[
          jsonEncode(<String, Object?>{
            'id': 'pixiv116',
            'comicId': '116',
            'name': 'ref116',
            'sourceKey': 'pixiv',
            'comicSize': 0.0,
            'downloadedEps': <int>[],
            'tags': <String>[],
            'cover': '',
            'sourceName': 'pixiv',
            'path': p.join(source, 'ref116', '001.jpg'),
          }),
          'pixiv116',
        ]);
      } finally {
        sourceDb.dispose();
      }
      // 117：同内容不同 mtime → duplicate。
      final src117 = await _pfWork(source,
          id: 'pixiv117', name: 'mtimeA', form: 'dir', content: 'm');
      final tgt117 = await _pfWork(target,
          id: 'pixiv117', name: 'mtimeB', form: 'dir', content: 'm');
      File(p.join(tgt117, '001.jpg'))
          .setLastModifiedSync(DateTime.utc(2001, 2, 3));
      File(p.join(src117, '001.jpg'))
          .setLastModifiedSync(DateTime.utc(2022, 3, 4));

      final pre = await _pfRun(data, source, target);
      expect(
        pre.blockers,
        isEmpty,
        reason: pre.blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );
      MergeItemPlan item(String folderId, String id) =>
          pre.items.singleWhere((i) => i.itemKey == '$folderId|$id');
      MergeItemPlan root(String id) => item('root', id);

      final dup101 = root('pixiv101');
      expect(dup101.state, MergeItemState.duplicate);
      expect(dup101.targetFolderId, 'root');
      expect(dup101.targetPath, p.join(target, 'tsame101'));
      expect(dup101.reason, MergeReasonCode.duplicateInTarget.wire);

      expect(root('pixiv102').state, MergeItemState.conflict);
      expect(root('pixiv102').reason,
          MergeReasonCode.targetSameIdDifferentContent.wire);
      expect(root('pixiv103').reason, MergeReasonCode.formMismatch.wire);
      expect(root('pixiv104').state, MergeItemState.conflict);
      expect(root('pixiv104').reason,
          MergeReasonCode.targetSameIdMultipleVersions.wire);
      expect(root('pixiv105').reason, MergeReasonCode.targetRowBroken.wire);
      expect(root('pixiv106').reason, MergeReasonCode.targetNameOccupied.wire);
      expect(root('pixiv107').reason,
          MergeReasonCode.targetSameNameDifferentId.wire);
      expect(root('pixiv108').reason,
          MergeReasonCode.sameNameDifferentIdInPlan.wire);
      expect(root('pixiv109').reason,
          MergeReasonCode.sameNameDifferentIdInPlan.wire);

      final move110 = root('pixiv110');
      final dup110 = item('sf', 'pixiv110');
      expect(move110.state, MergeItemState.move);
      expect(move110.targetPath, p.join(target, 'identicalA'));
      expect(dup110.state, MergeItemState.duplicate);
      expect(dup110.newTarget, move110.newTarget);
      expect(dup110.targetPath, move110.targetPath);
      expect(root('pixiv111').state, MergeItemState.conflict);
      expect(item('sf2', 'pixiv111').state, MergeItemState.conflict);
      expect(root('pixiv111').reason,
          MergeReasonCode.sourceIdVarianceConflict.wire);
      expect(item('sf2', 'pixiv111').reason,
          MergeReasonCode.sourceIdVarianceConflict.wire);

      expect(root('pixiv112').reason, MergeReasonCode.emptyDirectory.wire);
      expect(root('pixiv113').reason, MergeReasonCode.formUnsupported.wire);
      expect(root('pixiv114').state, MergeItemState.conflict);
      expect(
          root('pixiv114').reason, anyOf(
            MergeReasonCode.zipCorrupt.wire,
            MergeReasonCode.zipReadFailed.wire,
            MergeReasonCode.zipUnsafeEntry.wire,
            MergeReasonCode.zipDuplicateEntry.wire,
            MergeReasonCode.zipEmpty.wire,
          ));
      expect(root('pixiv115').reason, MergeReasonCode.pathInvalid.wire);
      expect(root('pixiv116').reason, MergeReasonCode.pathInvalid.wire);
      expect(root('pixiv117').state, MergeItemState.duplicate);

      expect(pre.summary.totalCount, 19);
      expect(pre.summary.movedCount, 1);
      expect(pre.summary.duplicateCount, 3);
      expect(pre.summary.conflictCount, 15);
      // 只含 duplicate/conflict 的源夹不建空目标夹。
      expect(pre.folders.any((f) => f.sourceFolderId == 'sf'), isFalse);
      expect(pre.folders.any((f) => f.sourceFolderId == 'sf2'), isFalse);
      expect(pre.folders, hasLength(1));
      // 历史映射仅 move 代表 + duplicate 项（move 项一份 + duplicate 三份）。
      expect(pre.plan.historyMappings, hasLength(4));
      expect(
        pre.plan.historyMappings
            .where((m) => m.oldTarget.contains('::sf::pixiv110')),
        hasLength(1),
      );
      expect(
        pre.plan.historyMappings.any((m) => m.oldTarget.contains('pixiv108')),
        isFalse,
      );
    });

    test('文件夹命名：后缀/清洗/保留名/240B/空名/NFC-NFD/append 顺序', () async {
      final data = _pfData('pf_name_data');
      final source = _makeLibrary('pf_name_src', libraryId: 'src-lib');
      final target = _makeLibrary('pf_name_tgt', libraryId: 'tgt-lib');
      _addFolder(target, id: 'tf1', name: '重名', position: 1);
      _addFolder(target, id: 'tf2', name: '重名（合并）', position: 2);
      _addFolder(target, id: 'tf3', name: 'café', position: 3);
      final specs = <(String, String, String)>[
        ('sf1', '重名', 'sf1'),
        ('sf2', 'CON', 'sf2'),
        ('sf3', 'download.db', 'sf3'),
        ('sf4', '长' * 80, 'sf4'),
        ('sf5', '   ', 'sf5'),
        ('sf6', 'a<b>:c|d?e', 'sf6'),
        ('sf7', 'cafe\u0301', 'sf7'),
      ];
      for (var i = 0; i < specs.length; i++) {
        final spec = specs[i];
        final dir = _addFolder(source,
            id: spec.$1,
            name: spec.$2,
            position: i + 1,
            pathOverride: spec.$3);
        await _pfWork(dir,
            id: 'pixiv${500 + i}', name: 'work_$i', form: 'dir', content: 'f$i');
      }
      final targetBefore = _treeDigest(target);
      final pre = await _pfRun(data, source, target);
      expect(
        pre.blockers,
        isEmpty,
        reason: pre.blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );
      expect(_pfTargetName(pre, 'sf1'), '重名（合并 2）');
      expect(_pfTargetName(pre, 'sf2'), 'CON_（合并）');
      expect(_pfTargetName(pre, 'sf3'), 'download.db_（合并）');
      final longName = _pfTargetName(pre, 'sf4')!;
      expect(longName, '${'长' * 76}（合并）');
      expect(utf8.encode(longName).length, 240);
      expect(_pfTargetName(pre, 'sf5'), '合并导入（合并）');
      expect(_pfTargetName(pre, 'sf6'), 'a_b__c_d_e（合并）');
      final nfd = _pfTargetName(pre, 'sf7')!;
      expect(
        nfd == 'cafe\u0301（合并）' || nfd == 'cafe\u0301（合并 2）',
        isTrue,
        reason: 'NFC/NFD 按实际文件系统占用处理，实际=$nfd',
      );
      expect(nfd == 'café（合并）' || nfd == 'café（合并 2）', isFalse);

      // 每个新名称 <=240 UTF-8 字节、合法、且不与目标既有 active folder 重名。
      final existing = <String>{'重名', '重名（合并）', 'café'};
      final created = pre.folders.where((f) => f.isNew).toList();
      expect(created, hasLength(7));
      for (final folder in created) {
        expect(utf8.encode(folder.targetName).length, lessThanOrEqualTo(240));
        expect(folder.targetName.endsWith('）'), isTrue);
        expect(existing.contains(folder.targetName.toLowerCase()), isFalse);
        expect(() => PixivLibrary.validateSegment(folder.targetName),
            returnsNormally);
      }
      // append 顺序：既有 max position 3 → 新从 4 起，按源 folder 顺序递增。
      final positions = <String, int?>{
        for (final f in created) f.sourceFolderId: f.targetPosition,
      };
      expect(positions['sf1'], 4);
      expect(positions['sf2'], 5);
      expect(positions['sf3'], 6);
      expect(positions['sf7'], 10);
      // 预检不改目标：既有排序/默认夹/目录字节不动。
      expect(_treeDigest(target), targetBefore);
    });

    test('空间估算：moveBytes 精确合计、未知只警告、已知不足阻塞、不写盘', () async {
      final data = _pfData('pf_space_data');
      final source = _makeLibrary('pf_space_src', libraryId: 'src-lib');
      final target = _makeLibrary('pf_space_tgt', libraryId: 'tgt-lib');
      await _pfWork(source,
          id: 'pixiv601', name: 'move601', form: 'dir', content: 'a');
      await _pfWork(source,
          id: 'pixiv602', name: 'move602.zip', form: 'zip', content: 'b');
      await _pfWork(source,
          id: 'pixiv603', name: 'dup603', form: 'dir', content: 'c');
      await _pfWork(target,
          id: 'pixiv603', name: 'tdup603', form: 'dir', content: 'c');

      final probed = <String>[];
      final pre = await _pfRun(data, source, target,
          options: _pfOptions(data, source, probe: (path) async {
        probed.add(path);
        return 1 << 40;
      }));
      expect(pre.blockers, isEmpty);
      final moveItems = pre.items.where((i) => i.state == MergeItemState.move);
      final expectedBytes =
          moveItems.fold<int>(0, (sum, item) => sum + item.bytes);
      expect(pre.summary.moveBytes, expectedBytes);
      expect(pre.summary.moveBytes, greaterThan(0));
      expect(pre.summary.safetyMargin,
          pixivMergeSafetyMarginBytes(pre.summary.moveBytes));
      expect(pre.summary.estimatedRequired,
          pre.summary.moveBytes + pre.summary.safetyMargin);
      expect(pre.space!.unknown, isFalse);
      expect(pre.space!.sufficient, isTrue);
      expect(pre.warnings, isEmpty);
      expect(probed, <String>[p.normalize(target)]);

      final unknown = await _pfRun(data, source, target,
          options: _pfOptions(data, source, probe: (_) async => -1));
      expect(unknown.blockers, isEmpty);
      expect(unknown.space!.unknown, isTrue);
      expect(unknown.space!.sufficient, isNull);
      expect(unknown.warnings, isNotEmpty);
      expect(unknown.summary.moveBytes, pre.summary.moveBytes);

      final insufficient = await _pfRun(data, source, target,
          options: _pfOptions(data, source, probe: (_) async => 1));
      expect(_pfCodes(insufficient), contains('insufficientSpace'));
      expect(insufficient.space!.sufficient, isFalse);
      expect(insufficient.space!.blocksMerge, isTrue);
      expect(insufficient.canStart, isFalse);
      // 空间不足也完全不写盘。
      expect(Directory(p.join(data, 'pixiv_library_merge')).existsSync(), isFalse);
      expect(Directory(p.join(target, '.pixiv_merge_probe_x')).existsSync(), isFalse);
    });

    test('指纹随源内容/目标状态变化（去时间戳，不含 mergeId/UUID）', () async {
      final data = _pfData('pf_fp_data');
      final source = _makeLibrary('pf_fp_src', libraryId: 'src-lib');
      final target = _makeLibrary('pf_fp_tgt', libraryId: 'tgt-lib');
      final work = await _pfWork(source,
          id: 'pixiv701', name: 'fpwork', form: 'dir', content: 'v1');
      final first = await _pfRun(data, source, target);
      final second = await _pfRun(data, source, target);
      expect(first.blockers, isEmpty);
      expect(second.fingerprint, first.fingerprint);
      expect(first.fingerprint.length, 64);
      // 改变源实体内容（同大小不同字节）。
      final bytes = File(p.join(work, '001.jpg')).readAsBytesSync();
      final changed = List<int>.from(bytes);
      changed[0] = changed[0] ^ 0xff;
      File(p.join(work, '001.jpg')).writeAsBytesSync(changed, flush: true);
      final third = await _pfRun(data, source, target);
      expect(third.fingerprint, isNot(first.fingerprint));
      // 再改 mtime 但内容回到相同（不影响 manifest/指纹）。
      File(p.join(work, '001.jpg')).writeAsBytesSync(bytes, flush: true);
      File(p.join(work, '001.jpg'))
          .setLastModifiedSync(DateTime.utc(2030, 1, 1));
      final fourth = await _pfRun(data, source, target);
      expect(fourth.fingerprint, first.fingerprint);
    });
  });

  group('D 路径安全：Android 默认源根系统别名（Windows junction 模拟）', () {
    test('默认源根经 /data/user/0 式 alias：路径校验与完整预检通过并真实扫描；canonical 字面量也通过', () async {
      final realRoot = _nextRoot('android_real');
      final filesReal = p.join(realRoot, 'files');
      Directory(filesReal).createSync(recursive: true);
      final aliasRoot = _nextRoot('android_alias');
      _pfCreateAlias(aliasRoot, realRoot);
      expect(
          FileSystemEntity.typeSync(aliasRoot, followLinks: false),
          FileSystemEntityType.link);
      final dataPathLexical = p.join(aliasRoot, 'files');
      final sourceLexical = p.join(dataPathLexical, 'download_pixiv');
      final sourceCanonical = p.join(filesReal, 'download_pixiv');
      _pfMakeLibraryAt(sourceLexical, libraryId: 'src-lib');
      await _pfWork(sourceLexical,
          id: 'pixiv9801', name: 'andwork', form: 'dir', content: 'a');
      final target =
          _pfMakeLibraryAt(_nextRoot('android_target'), libraryId: 'tgt-lib');
      final ordinary = <String>[p.join(dataPathLexical, 'download')];
      expect(p.equals(dataPathLexical, filesReal), isFalse);

      var blockers = validatePixivMergeRoots(
        from: sourceLexical,
        to: target,
        dataPath: dataPathLexical,
        ordinaryDownloadRoots: ordinary,
      );
      expect(
        blockers,
        isEmpty,
        reason: blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );

      final pre = await preflightPixivLibraryMerge(
        from: sourceLexical,
        to: target,
        options: _pfOptions(dataPathLexical, sourceLexical,
            ordinaryRoots: ordinary),
      );
      expect(
        pre.blockers,
        isEmpty,
        reason: pre.blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );
      // 不是 emptyPlan：真实 inspect/scan 出了源作品。
      expect(pre.items, hasLength(1));
      expect(pre.items.single.workId, 'pixiv9801');
      expect(pre.items.single.state, MergeItemState.move);
      expect(pre.summary.totalCount, 1);
      expect(pre.summary.movedCount, 1);
      expect(pre.summary.moveBytes, greaterThan(0));
      expect(pre.fingerprint, hasLength(64));
      // 显示/存储仍使用用户/词法路径，而不是内部 canonical。
      expect(pre.plan.sourceRoot, p.normalize(sourceLexical));
      expect(pre.items.single.sourcePath,
          p.normalize(p.join(sourceLexical, 'andwork')));

      // settings 若保存了 canonical 默认根（别名真实路径）也必须通过。
      blockers = validatePixivMergeRoots(
        from: sourceCanonical,
        to: target,
        dataPath: dataPathLexical,
        ordinaryDownloadRoots: ordinary,
      );
      expect(
        blockers,
        isEmpty,
        reason: blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );
      final preCanonical = await preflightPixivLibraryMerge(
        from: sourceCanonical,
        to: target,
        options: _pfOptions(dataPathLexical, sourceCanonical,
            ordinaryRoots: ordinary),
      );
      expect(
        preCanonical.blockers,
        isEmpty,
        reason: preCanonical.blockers
            .map((b) => '${b.code}: ${b.message}')
            .join('\n'),
      );
      expect(preCanonical.items, hasLength(1));
      expect(preCanonical.summary.movedCount, 1);
    });

    test('alias 例外不放宽：自定义/他 app symlink 源、别名到默认真实路径、默认根自身 link、D 无法解析均拒', () async {
      // (a) 任意自定义 symlink source（非默认词法/canonical）。
      final realDir = _nextRoot('alias_custom_real');
      Directory(p.join(realDir, 'download_pixiv')).createSync(recursive: true);
      final alias = _nextRoot('alias_custom_link');
      _pfCreateAlias(alias, realDir);
      final data = _nextRoot('alias_custom_data');
      Directory(data).createSync(recursive: true);
      final target =
          _pfMakeLibraryAt(_nextRoot('alias_custom_target'), libraryId: 'tgt-lib');
      var blockers = validatePixivMergeRoots(
        from: p.join(alias, 'download_pixiv'),
        to: target,
        dataPath: data,
        ordinaryDownloadRoots: <String>[p.join(data, 'download')],
      );
      expect(blockers, isNotEmpty);
      expect(
        blockers.any((b) =>
            b.code == 'pathAncestorIsLink' || b.code == 'pathAlias' || b.code == 'rootIsLink'),
        isTrue,
        reason: blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );

      // (b) 另一个 lexical alias 指向本 app 的同一真实默认根：真实路径虽等于
      // canonicalDefault，但输入既非 lexicalDefault 也非 canonicalDefault → 拒。
      final altReal = _nextRoot('alias_alt_real');
      Directory(p.join(altReal, 'files', 'download_pixiv'))
          .createSync(recursive: true);
      final altData = _nextRoot('alias_alt_data');
      _pfCreateAlias(altData, altReal);
      final altDataPath = p.join(altData, 'files');
      final altOther = _nextRoot('alias_alt_other');
      _pfCreateAlias(altOther, altReal);
      blockers = validatePixivMergeRoots(
        from: p.join(altOther, 'files', 'download_pixiv'),
        to: target,
        dataPath: altDataPath,
        ordinaryDownloadRoots: <String>[p.join(altDataPath, 'download')],
      );
      expect(blockers, isNotEmpty);
      expect(
          blockers.any((b) =>
              b.code == 'pathAncestorIsLink' || b.code == 'pathAlias'),
          isTrue);

      // (c) 另一个 app 的 /data/user/N 式别名默认根（不在本 dataPath 下）→ 拒。
      final ourReal = _nextRoot('alias_other_our_real');
      Directory(p.join(ourReal, 'files')).createSync(recursive: true);
      final ourAlias = _nextRoot('alias_other_our_data');
      _pfCreateAlias(ourAlias, ourReal);
      final ourDataPath = p.join(ourAlias, 'files');
      final otherReal = _nextRoot('alias_other_app_real');
      Directory(p.join(otherReal, 'files', 'download_pixiv'))
          .createSync(recursive: true);
      final otherAlias = _nextRoot('alias_other_app_link');
      _pfCreateAlias(otherAlias, otherReal);
      blockers = validatePixivMergeRoots(
        from: p.join(otherAlias, 'files', 'download_pixiv'),
        to: target,
        dataPath: ourDataPath,
        ordinaryDownloadRoots: <String>[p.join(ourDataPath, 'download')],
      );
      expect(blockers, isNotEmpty);
      expect(
          blockers.any((b) =>
              b.code == 'pathAncestorIsLink' || b.code == 'pathAlias'),
          isTrue);

      // (d) 默认根 <D>/download_pixiv 自身是 junction/link → 拒（不被例外放行）。
      final selfReal = _nextRoot('alias_selflink_real');
      final selfFiles = p.join(selfReal, 'files');
      Directory(selfFiles).createSync(recursive: true);
      final selfAlias = _nextRoot('alias_selflink_data');
      _pfCreateAlias(selfAlias, selfReal);
      final selfDataPath = p.join(selfAlias, 'files');
      final worksDir = _nextRoot('alias_selflink_works');
      Directory(worksDir).createSync(recursive: true);
      _pfCreateAlias(p.join(selfFiles, 'download_pixiv'), worksDir);
      blockers = validatePixivMergeRoots(
        from: p.join(selfDataPath, 'download_pixiv'),
        to: target,
        dataPath: selfDataPath,
        ordinaryDownloadRoots: <String>[p.join(selfDataPath, 'download')],
      );
      expect(blockers, isNotEmpty);
      expect(
        blockers.any((b) =>
            b.code == 'rootIsLink' ||
            b.code == 'pathAncestorIsLink' ||
            b.code == 'pathAlias'),
        isTrue,
        reason: blockers.map((b) => '${b.code}: ${b.message}').join('\n'),
      );

      // (e) dataPath 真实路径解析失败（不存在）→ fail-closed，不放行默认别名。
      final missingData = _nextRoot('alias_missing_data');
      blockers = validatePixivMergeRoots(
        from: p.join(missingData, 'download_pixiv'),
        to: target,
        dataPath: missingData,
        ordinaryDownloadRoots: <String>[p.join(missingData, 'download')],
      );
      expect(blockers, isNotEmpty);
      expect(
        blockers.any((b) =>
            b.code == 'rootMissing' ||
            b.code == 'pathResolveFailed' ||
            b.code == 'pathUnreadable'),
        isTrue,
      );
    });

    test('默认 alias 场景仍按真实路径拒绝 sameRoot / nestedRoots / ordinaryRootShared / appDataPath / alias target', () async {
      final realRoot = _nextRoot('alias_cmp_real');
      final filesReal = p.join(realRoot, 'files');
      Directory(filesReal).createSync(recursive: true);
      final aliasRoot = _nextRoot('alias_cmp_data_root');
      _pfCreateAlias(aliasRoot, realRoot);
      final dataPath = p.join(aliasRoot, 'files');
      final sourceLexical = p.join(dataPath, 'download_pixiv');
      _pfMakeLibraryAt(sourceLexical, libraryId: 'src-lib');
      await _pfWork(sourceLexical,
          id: 'pixiv9811', name: 'cmpwork', form: 'dir', content: 'a');
      final sourceCanonical = p.join(filesReal, 'download_pixiv');
      final target =
          _pfMakeLibraryAt(_nextRoot('alias_cmp_target'), libraryId: 'tgt-lib');
      final ordinary = <String>[p.join(dataPath, 'download')];

      List<String> codes(String from, String to,
              {List<String>? ordinaryOverride}) =>
          validatePixivMergeRoots(
            from: from,
            to: to,
            dataPath: dataPath,
            ordinaryDownloadRoots: ordinaryOverride ?? ordinary,
          ).map((b) => b.code).toList();

      // 目标=源真实 canonical 路径 → sameRoot（按真实路径比较）。
      expect(codes(sourceLexical, sourceCanonical), contains('sameRoot'));
      // 目标在源真实目录内 → nestedRoots（同时命中 appDataPathDisallowed）。
      final nestedTarget = p.join(sourceCanonical, 'nested_target');
      Directory(nestedTarget).createSync();
      final nestedCodes = codes(sourceLexical, nestedTarget);
      expect(nestedCodes, contains('nestedRoots'));
      expect(nestedCodes, contains('appDataPathDisallowed'));
      // 普通根通过 alias 指向源所在真实目录（或其父）→ ordinaryRootShared。
      final ordinaryAlias = _nextRoot('alias_cmp_ordinary_alias');
      _pfCreateAlias(ordinaryAlias, filesReal);
      expect(
        codes(sourceLexical, target,
            ordinaryOverride: <String>[ordinaryAlias]),
        contains('ordinaryRootShared'),
      );
      // App.dataPath 自身（canonical D）与 D 内非默认目录仍拒。
      expect(codes(sourceLexical, filesReal), contains('appDataPathItself'));
      final insideOther = p.join(filesReal, 'other_inside');
      Directory(insideOther).createSync();
      expect(codes(sourceLexical, insideOther),
          contains('appDataPathDisallowed'));
      // 目标本身是 alias/link 仍严格拒（不因默认源根例外而放宽 target）。
      final targetAlias = _nextRoot('alias_cmp_target_alias');
      _pfCreateAlias(targetAlias, sourceCanonical);
      final targetAliasCodes = codes(sourceLexical, targetAlias);
      expect(targetAliasCodes, isNotEmpty);
      expect(
        targetAliasCodes.any((c) =>
            c == 'rootIsLink' || c == 'pathAncestorIsLink' || c == 'pathAlias'),
        isTrue,
      );
    });
  });

  // 其余原语测试在文件后续 group 中。
}
