import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import 'app.dart';
import 'cover_identity.dart';
import 'cover_cache.dart';
import 'cover_thumbnail_cache.dart';
import 'cover_lifecycle_store.dart';
import 'cover_owner_bindings.dart';
import 'download_model.dart';
import 'local_library.dart';
import 'log.dart';

String _pathKey(String path) {
  final normalized = p.normalize(p.absolute(path));
  return Platform.isWindows ? normalized.toLowerCase() : normalized;
}

const _localWorkPrefix = 'local_work::';

String localCoverReference(CoverIdentity identity) {
  if (!identity.isLocal) throw ArgumentError.value(identity, 'identity');
  return '$_localWorkPrefix${identity.workId}';
}

/// 在线下载仍沿用原有业务 ID；仅纯本地作品使用独立 UUID 存档。
String localCoverReferenceForItem(DownloadedItem item) {
  final identity =
      item is LocalLibraryComicItem ? downloadedCoverIdentity(item) : null;
  return identity?.isLocal == true ? localCoverReference(identity!) : item.id;
}

class _LocalIdentitySnapshot {
  _LocalIdentitySnapshot(this.databasePath, this.aliases, this.locations);
  final String databasePath;
  final Map<String, String> aliases;
  final Map<String, String> locations;
}

_LocalIdentitySnapshot? _identitySnapshot;

_LocalIdentitySnapshot _readIdentitySnapshot() {
  final String path;
  try {
    path = p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db');
  } catch (_) {
    // 纯模型调用可能早于应用初始化；没有已核实身份时保守返回空表。
    return _LocalIdentitySnapshot('', {}, {});
  }
  final cached = _identitySnapshot;
  if (cached?.databasePath == path) return cached!;
  if (!File(path).existsSync()) {
    return _identitySnapshot = _LocalIdentitySnapshot(path, {}, {});
  }
  final db = _openIdentities();
  try {
    return _identitySnapshot = _LocalIdentitySnapshot(path, {
      for (final row in db.select('SELECT alias,uuid FROM local_aliases'))
        row['alias'] as String: row['uuid'] as String
    }, {
      for (final row in db.select('SELECT uuid,locator FROM local_objects'))
        row['uuid'] as String: row['locator'] as String
    });
  } finally {
    db.dispose();
  }
}

/// 已删除作品没有当前位置；历史别名不会成为新作品的位置证据。
String? localCoverCurrentPath(CoverIdentity identity) {
  if (!identity.isLocal) return null;
  final path = _readIdentitySnapshot().locations[identity.workId];
  return path?.isNotEmpty == true ? path : null;
}

Database _openIdentities() {
  final directory = Directory(p.join(App.dataPath, 'cover_lifecycle'));
  directory.createSync(recursive: true);
  final db = sqlite3.open(p.join(directory.path, 'local_identities.db'));
  db.execute('''
    CREATE TABLE IF NOT EXISTS local_objects (
      uuid TEXT PRIMARY KEY, locator TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS local_aliases (
      alias TEXT PRIMARY KEY, uuid TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS local_displays (
      source_id TEXT PRIMARY KEY, identity TEXT NOT NULL, work_path TEXT NOT NULL
    );
  ''');
  return db;
}

/// 路径只是定位别名；身份由独立持久 UUID 表示，不从文件名猜来源。
CoverIdentity localCoverIdentityForPath(String path,
    {Iterable<String> aliases = const []}) {
  if (path.isEmpty) throw ArgumentError.value(path, 'path');
  final key = _pathKey(path);
  final db = _openIdentities();
  try {
    db.execute('BEGIN IMMEDIATE');
    final rows =
        db.select('SELECT uuid FROM local_objects WHERE locator=?', [key]);
    final uuid =
        rows.isEmpty ? const Uuid().v4() : rows.single['uuid'] as String;
    db.execute('INSERT OR IGNORE INTO local_objects VALUES(?,?)', [uuid, key]);
    for (final alias in {key, ...aliases.where((value) => value.isNotEmpty)}) {
      db.execute(
          'INSERT OR IGNORE INTO local_aliases VALUES(?,?)', [alias, uuid]);
    }
    db.execute('COMMIT');
    _identitySnapshot = null;
    return CoverIdentity.local(uuid);
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  } finally {
    db.dispose();
  }
}

/// 只查询已核实过的路径/业务别名；旧历史不能凭空创建一个本地作品。
CoverIdentity? localCoverIdentityForAlias(String alias) {
  alias = alias.trim();
  if (alias.startsWith(_localWorkPrefix)) {
    try {
      return CoverIdentity.local(alias.substring(_localWorkPrefix.length));
    } on ArgumentError {
      return null;
    }
  }
  if (alias.isEmpty) return null;
  final aliases = _readIdentitySnapshot().aliases;
  final keys = <String>{alias};
  for (final prefix in ['local_album::', 'local_archive::']) {
    if (alias.startsWith(prefix)) {
      keys.add(_pathKey(alias.substring(prefix.length)));
    }
  }
  if (p.isAbsolute(alias)) keys.add(_pathKey(alias));
  for (final key in keys) {
    final uuid = aliases[key];
    if (uuid != null) return CoverIdentity.local(uuid);
  }
  return null;
}

/// 只由应用已经确认完成的移动调用。外部搬动不做内容相同的推断。
void relocateLocalCoverIdentities(String from, String to) {
  if (!File(p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db'))
      .existsSync()) {
    return;
  }
  final source = _pathKey(from);
  final destination = _pathKey(to);
  final db = _openIdentities();
  try {
    db.execute('BEGIN IMMEDIATE');
    for (final row in db.select('SELECT uuid,locator FROM local_objects')) {
      final locator = row['locator'] as String;
      if (locator.isEmpty ||
          (locator != source && !p.isWithin(source, locator))) {
        continue;
      }
      final rebound =
          _pathKey(p.join(destination, p.relative(locator, from: source)));
      final collision = db
          .select('SELECT uuid FROM local_objects WHERE locator=?', [rebound]);
      if (collision.isNotEmpty && collision.single['uuid'] != row['uuid']) {
        throw StateError('本地封面身份目标已被另一作品占用');
      }
      db.execute('UPDATE local_objects SET locator=? WHERE uuid=?',
          [rebound, row['uuid']]);
      db.execute('INSERT OR REPLACE INTO local_aliases VALUES(?,?)',
          [rebound, row['uuid']]);
    }
    db.execute('COMMIT');
    _identitySnapshot = null;
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  } finally {
    db.dispose();
  }
}

/// 已确认删除只解除当前位置；旧历史别名仍可指向原作品的保留封面。
void forgetLocalCoverLocation(String path) {
  if (!File(p.join(App.dataPath, 'cover_lifecycle', 'local_identities.db'))
      .existsSync()) {
    return;
  }
  final source = _pathKey(path);
  final db = _openIdentities();
  try {
    db.execute('BEGIN IMMEDIATE');
    for (final row in db.select('SELECT uuid,locator FROM local_objects')) {
      final locator = row['locator'] as String;
      if (locator == source || p.isWithin(source, locator)) {
        db.execute('UPDATE local_objects SET locator=? WHERE uuid=?',
            ['', row['uuid']]);
      }
    }
    db.execute('COMMIT');
    _identitySnapshot = null;
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  } finally {
    db.dispose();
  }
}

final _itemIdentities = Expando<CoverIdentity>();

CoverIdentity? downloadedCoverIdentity(DownloadedItem item) {
  final cached = _itemIdentities[item];
  if (cached != null) return cached;
  final identity = _resolveDownloadedCoverIdentity(item);
  if (identity != null) _itemIdentities[item] = identity;
  return identity;
}

CoverIdentity? _resolveDownloadedCoverIdentity(DownloadedItem item) {
  if (item is LocalLibraryComicItem) {
    final record = item.sourceRowJson == null
        ? null
        : parseDownloadedItemRecordJson(item.originalId, item.sourceRowJson!);
    final known = record == null ? null : downloadedCoverIdentity(record);
    if (known != null) return known;
    final mapped = CoverIdentity.fromSource(
        sourceKeyForDownloadType(item.type), item.originalId);
    if (mapped != null) return mapped;
    return localCoverIdentityForPath(item.fileSystemPath!,
        aliases: [item.id, ...item.aliases]);
  }
  if (item is CustomDownloadedItem) {
    return CoverIdentity.fromSource(
        item.sourceKey, item.comicId.isEmpty ? item.id : item.comicId,
        installationId: item.installationId);
  }
  return CoverIdentity.fromSource(sourceKeyForDownloadType(item.type), item.id);
}

Future<void> _ownerTail = Zone.root.run(() => Future<void>.value());

/// 调用方传入已经成功写盘的队列快照，不使用可见任务或下载状态过滤关联。
Future<void> synchronizeOnlineDownloadCoverOwners(
    String queuePath,
    Iterable<
            ({
              String sourceKey,
              String workId,
              String ownerId,
              String? installationId
            })>
        tasks,
    {bool failed = false,
    bool missing = false,
    int unresolvedCount = 0}) {
  final references = <CoverReference>[];
  for (final task in tasks) {
    final identity = CoverIdentity.fromSource(task.sourceKey, task.workId,
        installationId: task.installationId);
    if (identity == null) {
      unresolvedCount++;
    } else {
      references.add(CoverReference(identity: identity, ownerId: task.ownerId));
    }
  }
  final unknown = unresolvedCount;
  final scope = coverOwnerDatabaseScope(queuePath);
  return Zone.root.run(() {
    final operation = _ownerTail.then((_) async {
      final store = await CoverLifecycleStore.forCurrentRoot();
      // A missing queue file is ambiguous after the first successful save.
      // Keep the last known scope; only a fresh scope may become empty.
      final missingKnown = missing &&
          await store.hasOwnerScopeReferences(
              CoverOwnerKind.downloadQueue, scope);
      if (failed || missingKnown) {
        await store.markScopeFailed(
            kind: CoverOwnerKind.downloadQueue, scope: scope);
      } else {
        await store.replaceOwnerScope(
            kind: CoverOwnerKind.downloadQueue,
            scope: scope,
            references: references,
            unresolvedCount: unknown);
      }
      await store.markOwnerKindEnumerated(CoverOwnerKind.downloadQueue,
          complete: !failed && !missingKnown && unknown == 0);
    });
    _ownerTail = operation.catchError((Object error) {
      LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
          '下载封面关联同步失败：${error.runtimeType}');
    });
    return _ownerTail;
  });
}

Future<void> flushLocalCoverOwnerPublications() => _ownerTail;

String localCoverSourceId(CoverIdentity identity, String workPath) =>
    'local:${coverOwnerDatabaseScope(workPath)}:${identity.key}';

/// 本进程是否已登记过该本地来源（N2 优化）。
///
/// 用途：全根扫描（`synchronizeCoverOwners`）会逐条调用
/// `registerDownloadedCover`，其中"解压包索引 / 打开文件探测"是重 IO。
/// 已登记且 `workPath` 未变的来源**无需重复探测** —— 封面路径若发生变化，由
/// 可见加载路径（`registerLocalDisplay` / `_persistManagedDownloadCoverPath`）
/// 实时核对，不依赖这里兜底。
///
/// `_localDisplays` 是进程级表，只在切换账本实例（`_prepareDisplaySnapshot`
/// 里 `_displaySnapshotStore` 变化）时清空，所以同一会话内第二次扫描起即可命中。
bool isLocalCoverSourceRegistered(CoverIdentity identity, String workPath) =>
    _localDisplays[localCoverSourceId(identity, workPath)]?.workPath == workPath;

final _localDisplays = <String, ({CoverIdentity identity, String workPath})>{};
CoverLifecycleStore? _displaySnapshotStore;
final _persistedDisplays = <String, (String, String)>{};

/// 已落盘的定位关系按账本实例读取一次；列表冷加载不逐卡重开同一数据库。
/// 只缓存定位索引，封面本身的来源版本仍由 registerLocalDisplay 实时核对。
void _prepareDisplaySnapshot(CoverLifecycleStore store) {
  if (identical(_displaySnapshotStore, store)) return;
  final db = _openIdentities();
  try {
    final snapshot = <String, (String, String)>{
      for (final row in db.select('SELECT * FROM local_displays'))
        row['source_id'] as String: (
          row['identity'] as String,
          row['work_path'] as String
        ),
    };
    _persistedDisplays
      ..clear()
      ..addAll(snapshot);
    _localDisplays.clear();
    _displaySnapshotStore = store;
  } finally {
    db.dispose();
  }
}

Future<void> registerLocalCoverSource(
    CoverIdentity identity, String workPath, String coverPath) async {
  final sourceId = localCoverSourceId(identity, workPath);
  try {
    final source = p.normalize(p.absolute(workPath));
    final cover = p.normalize(p.absolute(coverPath));
    final generated = !(p.equals(source, cover) || p.isWithin(source, cover));
    await CoverCache.instance.registerLocalDisplay(identity,
        sourceId: sourceId, path: coverPath, generated: generated);
    _prepareDisplaySnapshot(await CoverLifecycleStore.forCurrentRoot());
    final location = (identity.key, _pathKey(workPath));
    if (_persistedDisplays[sourceId] != location) {
      final db = _openIdentities();
      try {
        db.execute('INSERT OR REPLACE INTO local_displays VALUES(?,?,?)',
            [sourceId, location.$1, location.$2]);
        _persistedDisplays[sourceId] = location;
      } finally {
        db.dispose();
      }
    }
    _localDisplays[sourceId] = (identity: identity, workPath: workPath);
  } catch (error) {
    LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
        '本地封面来源登记未完成，保留原加载结果：${error.runtimeType}');
    return;
  }
  try {
    await CoverThumbnailCache.adoptExistingForSource(identity,
        sourceId: sourceId, sourcePath: coverPath);
  } catch (error) {
    LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
        '旧封面兼容接管稍后可重试：${error.runtimeType}');
  }
}

Future<void> removeLocalCoverSource(
    CoverIdentity identity, String workPath) async {
  await CoverCache.instance.unregisterLocalDisplay(identity,
      sourceId: localCoverSourceId(identity, workPath));
  _localDisplays.remove(localCoverSourceId(identity, workPath));
  _persistedDisplays.remove(localCoverSourceId(identity, workPath));
  final db = _openIdentities();
  try {
    db.execute('DELETE FROM local_displays WHERE source_id=?',
        [localCoverSourceId(identity, workPath)]);
  } finally {
    db.dispose();
  }
}

Future<void> removeLocalCoverSourcesWithin(String directory,
    {Iterable<String> keepWithin = const []}) async {
  final root = _pathKey(directory);
  final retained = keepWithin.map(_pathKey).toList();
  final sources = Map.of(_localDisplays);
  final db = _openIdentities();
  try {
    for (final row in db.select('SELECT * FROM local_displays')) {
      final path = _pathKey(row['work_path'] as String);
      if (path != root && !p.isWithin(root, path)) continue;
      final key = jsonDecode(row['identity'] as String) as List;
      final identity = key.first == 'local'
          ? CoverIdentity.local(key[1] as String)
          : CoverIdentity.fromSource(key[1] as String, key[3] as String,
              installationId: key[2] as String?);
      if (identity == null) throw StateError('本地封面来源身份不可读取');
      sources[row['source_id'] as String] =
          (identity: identity, workPath: path);
    }
  } finally {
    db.dispose();
  }
  final removed = sources.values.where((entry) {
    final work = _pathKey(entry.workPath);
    return (work == root || p.isWithin(root, work)) &&
        !retained.any((path) => work == path || p.isWithin(path, work));
  }).toList();
  for (final source in removed) {
    await removeLocalCoverSource(source.identity, source.workPath);
  }
}

/// 后台预热只接已经核实的来源；没有作品证据时不从文件名猜身份。
Future<Future<void> Function(String path)?>
    localCoverDerivativePublisherForPath(String path) async {
  final target = _pathKey(path);
  for (final entry in _localDisplays.entries) {
    final workPath = _pathKey(entry.value.workPath);
    if (target == workPath || p.isWithin(workPath, target)) {
      return CoverCache.instance
          .prepareLocalDerivative(entry.value.identity, sourceId: entry.key);
    }
  }
  return null;
}

Future<Future<void> Function(String, Future<void> Function())?>
    localCoverDerivativeGuardForPath(String path) async {
  final target = _pathKey(path);
  for (final entry in _localDisplays.entries) {
    final workPath = _pathKey(entry.value.workPath);
    if (target == workPath || p.isWithin(workPath, target)) {
      return CoverCache.instance.prepareLocalDerivativePublisher(
          entry.value.identity,
          sourceId: entry.key);
    }
  }
  return null;
}

Future<bool> localCoverHasLocalOwner(CoverIdentity identity) async {
  final record =
      await (await CoverLifecycleStore.forCurrentRoot()).inspect(identity);
  return record?.references.any((ref) =>
          ref.kind == CoverOwnerKind.localWork ||
          ref.kind == CoverOwnerKind.downloadedWork) ??
      false;
}

Future<bool> localCoverQuotaExemptForPath(String path) async {
  final target = _pathKey(path);
  for (final entry in _localDisplays.values) {
    final workPath = _pathKey(entry.workPath);
    if (target == workPath || p.isWithin(workPath, target)) {
      return localCoverHasLocalOwner(entry.identity);
    }
  }
  return false;
}

/// 在业务句柄仍有效时冻结全部行，发布期间不再访问可能已切根的数据库。
Future<void> synchronizeDownloadDatabaseCoverOwners(Database db, String root) {
  final references = <CoverReference>[];
  var unresolved = 0;
  try {
    for (final row in db.select('SELECT id,directory,json FROM download')) {
      final id = row['id'] as String? ?? '';
      final directory = row['directory'] as String? ?? '';
      final item = parseDownloadedItemRecordJson(
          id, row['json'] as String? ?? '',
          directory: directory);
      if (item == null || directory.isEmpty) {
        unresolved++;
        continue;
      }
      final path =
          p.isAbsolute(directory) ? directory : p.join(root, directory);
      final identity =
          downloadedCoverIdentity(item) ?? localCoverIdentityForPath(path);
      references.add(CoverReference(identity: identity, ownerId: id));
    }
  } catch (_) {
    return _publishDownloadReferences(root, references, unresolved,
        failed: true);
  }
  return _publishDownloadReferences(root, references, unresolved);
}

Future<void> _publishDownloadReferences(
        String root, List<CoverReference> references, int unresolved,
        {bool failed = false}) =>
    Zone.root.run(() {
      final operation = _ownerTail.then((_) async {
        final store = await CoverLifecycleStore.forCurrentRoot();
        final scope = coverOwnerDatabaseScope(root);
        if (failed) {
          await store.markScopeFailed(
              kind: CoverOwnerKind.downloadedWork, scope: scope);
        } else {
          await store.replaceOwnerScope(
              kind: CoverOwnerKind.downloadedWork,
              scope: scope,
              references: references,
              unresolvedCount: unresolved);
        }
      });
      _ownerTail = operation.catchError((Object error) {
        LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
            '下载库封面关联同步失败：${error.runtimeType}');
      });
      return _ownerTail;
    });
