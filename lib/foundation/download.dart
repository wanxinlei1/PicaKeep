import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import '../base.dart';
import 'android_application_id.dart';
import 'download_directory_migration.dart';
import 'download_model.dart';
import 'cover_local_owners.dart';
import 'cover_cache.dart';
import 'download_list_reader.dart';
import 'download_author_resolver.dart';
import 'download_root.dart';
import 'local_library_settings.dart';
import 'local_trash_store.dart';
import 'log.dart';
import 'pixiv_library_merge_gate.dart';

export 'pixiv_library_merge_gate.dart';

// 下载根决策（默认根 / Windows POSIX 守卫）与 DownloadManager 同源；
// 对已 import 本文件的设置页等调用方一并导出，避免第二份规则。
export 'download_root.dart';

const MethodChannel _storageAccessChannel =
    MethodChannel(kStorageAccessChannelName);

enum _PrivilegedDeleteMode {
  root,
  shizuku,
}

Future<bool> _hasRootAccess({bool forceRefresh = false}) async {
  if (!Platform.isAndroid) {
    return false;
  }
  try {
    return await _storageAccessChannel.invokeMethod<bool>(
          'hasRootAccess',
          {'forceRefresh': forceRefresh},
        ) ??
        false;
  } catch (_) {
    return false;
  }
}

Future<bool> _hasShizukuPermission({bool forceRefresh = false}) async {
  if (!Platform.isAndroid) {
    return false;
  }
  try {
    return await _storageAccessChannel.invokeMethod<bool>(
          'hasShizukuPermission',
          {'forceRefresh': forceRefresh},
        ) ??
        false;
  } catch (_) {
    return false;
  }
}

List<_PrivilegedDeleteMode> _enabledPrivilegedDeleteModes() {
  if (!Platform.isAndroid) {
    return const [];
  }
  final modes = <_PrivilegedDeleteMode>[];
  if (normalizeAndroidRootMode(appdata.settings[androidRootModeSettingIndex]) ==
      '1') {
    modes.add(_PrivilegedDeleteMode.root);
  }
  if (normalizeAndroidShizukuMode(
          appdata.settings[androidShizukuModeSettingIndex]) ==
      '1') {
    modes.add(_PrivilegedDeleteMode.shizuku);
  }
  return modes;
}

Future<_PrivilegedDeleteMode?> _resolvePrivilegedDeleteMode({
  bool forceRefresh = false,
}) async {
  for (final mode in _enabledPrivilegedDeleteModes()) {
    switch (mode) {
      case _PrivilegedDeleteMode.root:
        if (await _hasRootAccess(forceRefresh: forceRefresh)) {
          return mode;
        }
        break;
      case _PrivilegedDeleteMode.shizuku:
        if (await _hasShizukuPermission(forceRefresh: forceRefresh)) {
          return mode;
        }
        break;
    }
  }
  return null;
}

Future<bool> _pathExistsWithPrivilegedMode(
  String path, {
  required _PrivilegedDeleteMode mode,
}) async {
  final method = switch (mode) {
    _PrivilegedDeleteMode.root => 'existsWithRoot',
    _PrivilegedDeleteMode.shizuku => 'existsWithShizuku',
  };
  return await _storageAccessChannel.invokeMethod<bool>(
        method,
        {'path': path},
      ) ??
      false;
}

String _normalizeAndroidStoragePath(String path) {
  var normalized = path.trim().replaceAll('\\', '/');
  while (normalized.contains('//')) {
    normalized = normalized.replaceAll('//', '/');
  }
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

/// 路径是否落在**别的应用**的 `Android/data/<pkg>` 或 `Android/obb/<pkg>` 里。
///
/// 自身包名运行时从 [AndroidApplicationId.resolve] 取，不再写死——换
/// applicationId 后新包自己的容器不会被误判成「别人的应用」。
///
/// 自身包名取不到（非 Android / 通道不可用 / 返回空）时返回 `false`，即**按
/// 安全侧当作自己的容器**：不启用 root / Shizuku。理由见
/// [AndroidApplicationId] 的类注释——误判成别人的代价是主动申请特权越权，
/// 误判成自己的最多只是这次直接 IO 失败后走既有错误分支。
Future<bool> _isOtherAppAndroidContainerRoot(String path) async {
  if (!Platform.isAndroid) {
    return false;
  }
  final normalized = _normalizeAndroidStoragePath(path);
  final segments =
      normalized.split('/').where((entry) => entry.isNotEmpty).toList();
  final androidIndex = segments.indexOf('Android');
  if (androidIndex < 0 || androidIndex + 2 >= segments.length) {
    return false;
  }
  final container = segments[androidIndex + 1];
  if (container != 'data' && container != 'obb') {
    return false;
  }
  final packageName = segments[androidIndex + 2];
  if (packageName.isEmpty) {
    return false;
  }
  final ownApplicationId = await AndroidApplicationId.resolve();
  if (ownApplicationId == null) {
    // 未知 ⇒ 安全侧：当作自己的容器。
    return false;
  }
  return packageName != ownApplicationId;
}

Future<void> _deletePathWithPrivilegedMode(
  String path, {
  required _PrivilegedDeleteMode mode,
}) async {
  final method = switch (mode) {
    _PrivilegedDeleteMode.root => 'deletePathWithRoot',
    _PrivilegedDeleteMode.shizuku => 'deletePathWithShizuku',
  };
  await _storageAccessChannel.invokeMethod<void>(
    method,
    {'path': path},
  );
}

/// 081 P0（085 B4）：整目录快路径依赖的下载库生命周期默认实现。
///
/// 迁移先排空普通 init/列表读取，再关闭活动库；这里的 init 是迁移受控的
/// 重开通路，不等待普通读取的屏障。测试仍可注入原有的简单生命周期。
class _DownloadManagerLifecycle
    implements DownloadManagerLifecycle, DownloadManagerMigrationSuspension {
  const _DownloadManagerLifecycle();

  @override
  Future<void> init() => DownloadManager()._initializeCurrentRoot();

  @override
  Future<void Function()> suspendMigrationReads() =>
      DownloadManager()._suspendMigrationReads();

  @override
  void dispose() => DownloadManager().dispose();

  @override
  String? get path => DownloadManager().path;
}

/// 081 §5.3：第 4 步回滚把 `settings[22]` 写回旧根。
///
/// 调用方保证顺序：先 `to -> from` 整体 rename，再调本函数，最后 `init()`。
/// 反了就会在已经被搬走的目标上新建空库。
Future<void> _persistDownloadRootSetting(String path) async {
  PixivLibraryMergeGate.ensureNoMergeInProgress(
      operation: '_persistDownloadRootSetting');
  appdata.settings[22] = path;
  await appdata.updateSettings();
}

/// 旧下载库（`DownloadManager`，非 Pixiv 根库）写入口的统一闸门：
/// 同时按下载根与具体条目路径判定，命中合并源/目标根（含子路径）即抛
/// [PixivLibraryMergeBlocked]；无关根照常。未安装 guard 时由 gate fail-closed。
void _ensureDownloadWriteAllowed({
  required String? rootPath,
  String? directory,
  required String operation,
}) {
  final root = rootPath?.trim() ?? '';
  final dir = directory?.trim() ?? '';
  if (root.isEmpty && dir.isEmpty) {
    throw StateError('下载写屏障缺少根路径，拒绝写入：$operation');
  }
  if (root.isNotEmpty) {
    PixivLibraryMergeGate.ensureWritersAllowed(root, operation: operation);
  }
  if (dir.isNotEmpty) {
    final target = p.isAbsolute(dir) || root.isEmpty ? dir : p.join(root, dir);
    PixivLibraryMergeGate.ensureWritersAllowed(target, operation: operation);
  }
}

/// 085 B5 的崩溃自愈读点：委托迁移文件里的实现（marker 语义集中维护）。
///
/// **唯一调用点固定在 [DownloadManager.init] 的最前面**：那之前没有任何
/// `_initDb()`，是唯一能安全改目录/改设置、又不会被空库覆盖现场的时刻。
Future<void> _recoverWholeRenameMarker() =>
    recoverDownloadMigrationWholeRenameMarker();

class DownloadManager with _DownloadDb {
  static DownloadManager? cache;

  factory DownloadManager() => cache ?? (cache = DownloadManager._create());

  DownloadManager._create() {
    // 生产注册默认实现；测试先注入假实现时保留注入（??=）。
    downloadManagerLifecycle ??= const _DownloadManagerLifecycle();
    debugDownloadMigrationWriteDownloadRoot ??= _persistDownloadRootSetting;
  }

  @override
  String? path;

  @override
  Database? _db;
  String? _dbFilePath;
  int _databaseGeneration = 0;
  Future<void>? _initializationTask;
  Completer<void>? _migrationReadBarrier;
  Completer<void>? _passiveReadsDrained;
  int _passiveDatabaseOperations = 0;
  Set<String>? _downloadIdSetCache;
  final Map<String, String?> _resolvedIdCache = {};

  void _clearLookupCaches() {
    _downloadIdSetCache = null;
    _resolvedIdCache.clear();
  }

  Set<String> _knownDownloadIds() {
    final cached = _downloadIdSetCache;
    if (cached != null) {
      return cached;
    }
    if (_db == null) {
      return const <String>{};
    }
    final ids = _db!
        .select('select id from download;')
        .map((row) => (row['id'] as String? ?? '').trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    _downloadIdSetCache = ids;
    return ids;
  }

  Future<void> _getPath() async {
    _DownloadDb.clearDirectoryCache();
    final configured = appdata.settings[22];
    path = await resolvedDownloadRoot(configured: configured);
    if (isWindowsPosixDownloadPath(configured)) {
      // P1：Windows 上 Android 带过来的 POSIX 路径不可用，运行期兜底到默认根；
      // 只记日志，不写 settings、不删除任何数据。
      LogManager.addLog(
        LogLevel.warning,
        'Download',
        '配置下载路径为 Android 风格（$configured），Windows 不可用，'
        '使用默认下载根：$path',
      );
    }
    final dir = Directory(path!);
    final shouldUsePrivilegedExists =
        await _isOtherAppAndroidContainerRoot(path!);
    if (shouldUsePrivilegedExists) {
      final mode = await _resolvePrivilegedDeleteMode(forceRefresh: true);
      if (mode == null ||
          !await _pathExistsWithPrivilegedMode(path!, mode: mode)) {
        throw StateError('download_path_permission_denied');
      }
    } else if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    print('[PicaKeep] Download path: $path');
  }

  Future<void> init() => _withPassiveDatabaseAccess(_initializeCurrentRoot);

  Future<T> _withPassiveDatabaseAccess<T>(
      Future<T> Function() operation) async {
    while (_migrationReadBarrier != null) {
      await _migrationReadBarrier!.future;
    }
    // No await between the barrier check and registration: suspension cannot
    // miss an init/read that has already entered its filesystem work.
    _passiveDatabaseOperations++;
    try {
      return await operation();
    } finally {
      _passiveDatabaseOperations--;
      if (_passiveDatabaseOperations == 0) {
        _passiveReadsDrained?.complete();
        _passiveReadsDrained = null;
      }
    }
  }

  Future<void Function()> _suspendMigrationReads() async {
    if (_migrationReadBarrier != null) {
      throw StateError('Download database reads are already suspended');
    }
    final barrier = Completer<void>();
    _migrationReadBarrier = barrier;
    // An existing worker must finish and close its own connection before the
    // controller renames/seeds files. Its result is already obsolete.
    _databaseGeneration++;
    if (_passiveDatabaseOperations != 0) {
      final drained = _passiveReadsDrained ??= Completer<void>();
      await drained.future;
    }
    var released = false;
    return () {
      if (released) return;
      released = true;
      if (identical(_migrationReadBarrier, barrier)) {
        _migrationReadBarrier = null;
      }
      barrier.complete();
    };
  }

  bool get _configuredDatabaseIsOpen {
    if (_db == null || _dbFilePath == null || path == null) return false;
    final configuredPath = effectiveConfiguredDownloadRoot(appdata.settings[22]);
    final effectiveRoot = configuredPath.isEmpty ? path! : configuredPath;
    return _dbFilePath == '$effectiveRoot/download.db';
  }

  Future<void> _initializeCurrentRoot() async {
    while (true) {
      final active = _initializationTask;
      if (active != null) {
        await active;
      } else {
        late final Future<void> task;
        task = _initializeCurrentRootHere().whenComplete(() {
          if (identical(_initializationTask, task)) _initializationTask = null;
        });
        _initializationTask = task;
        await task;
      }
      // Settings may change while path access or marker recovery is awaited.
      // A joined init must not return with a connection for the previous root.
      if (_configuredDatabaseIsOpen) return;
    }
  }

  Future<void> _initializeCurrentRootHere() async {
    // 085 B5：整目录 rename 的崩溃自愈读点必须固定在**打开活动库之前**。
    // 否则 `_getPath()` 会先在错误的根上建目录、`_initDb()` 建空库，
    // 崩溃现场被覆盖后再也判断不出该恢复哪个目录。
    downloadManagerLifecycle ??= const _DownloadManagerLifecycle();
    debugDownloadMigrationWriteDownloadRoot ??= _persistDownloadRootSetting;
    await _recoverWholeRenameMarker();
    if (_db != null && _dbFilePath != null && path != null) {
      final configuredPath = effectiveConfiguredDownloadRoot(appdata.settings[22]);
      final effectiveRoot = configuredPath.isEmpty ? path! : configuredPath;
      if (_dbFilePath == "$effectiveRoot/download.db") {
        path = effectiveRoot;
        return;
      }
    }
    await _getPath();
    await _initDb();
  }

  Future<void> _initDb() async {
    final nextDbPath = "$path/download.db";
    if (_db != null && _dbFilePath == nextDbPath) {
      return;
    }
    _databaseGeneration++;
    _db?.dispose();
    _db = sqlite3.open(nextDbPath);
    _dbFilePath = nextDbPath;
    _createTable();
    _clearLookupCaches();
    await synchronizeDownloadDatabaseCoverOwners(_db!, path!);
  }

  void dispose() {
    _databaseGeneration++;
    _db?.dispose();
    _db = null;
    _dbFilePath = null;
    _clearLookupCaches();
  }

  String? get dbFilePath => _dbFilePath;

  /// Lets asynchronous consumers reject results spanning a database reopen,
  /// including a reopen at the same configured path.
  int get databaseReadGeneration => _databaseGeneration;

  String _comicPath(String relativeDir) => '${path!}$pathSep$relativeDir';

  bool _dirExists(String relativeDir) {
    if (path == null) return false;
    try {
      return Directory(_comicPath(relativeDir)).existsSync();
    } catch (_) {
      return false;
    }
  }

  String _resolveDirectoryForId(String id, String rawFromDb) {
    if (rawFromDb.isNotEmpty && _dirExists(rawFromDb)) return rawFromDb;
    if (path == null || _db == null) {
      return _DownloadDb.sanitizeFileName(
          rawFromDb.trim().isNotEmpty ? rawFromDb : id);
    }
    final raw = rawFromDb.trim();
    final sanitized = _DownloadDb.sanitizeFileName(raw.isNotEmpty ? raw : id);
    if (_dirExists(sanitized)) return sanitized;
    if (raw.isNotEmpty && raw != sanitized && _dirExists(raw)) return raw;
    try {
      final parent = Directory(path!);
      if (!parent.existsSync()) return sanitized;
      final lowerSan = sanitized.toLowerCase();
      final lowerRaw = raw.toLowerCase();
      for (final e in parent.listSync()) {
        if (e is! Directory) continue;
        final name = e.uri.pathSegments.isEmpty
            ? ''
            : e.uri.pathSegments
                .lastWhere((s) => s.isNotEmpty, orElse: () => '');
        if (name.isEmpty || name == 'download.db') continue;
        final ln = name.toLowerCase();
        if (ln == lowerSan || ln == lowerRaw) return name;
      }
    } catch (_) {}
    return sanitized;
  }

  String generateId(String source, String id) {
    return "$source-$id";
  }

  Future<DownloadedItem?> getComicOrNull(String id) async {
    return _getComicWithDb(id);
  }

  String? resolveExistingId(Iterable<String> candidates) {
    if (_db == null) return null;
    final normalized = <String>[];
    final seen = <String>{};
    for (final candidate in candidates) {
      final id = candidate.trim();
      if (id.isEmpty || !seen.add(id)) {
        continue;
      }
      normalized.add(id);
    }
    if (normalized.isEmpty) {
      return null;
    }

    final cacheKey = normalized.join('\u0001');
    if (_resolvedIdCache.containsKey(cacheKey)) {
      return _resolvedIdCache[cacheKey];
    }

    final knownIds = _knownDownloadIds();
    for (final id in normalized) {
      if (knownIds.contains(id)) {
        _resolvedIdCache[cacheKey] = id;
        return id;
      }
    }
    _resolvedIdCache[cacheKey] = null;
    return null;
  }

  Future<DownloadedItem?> getComicOrNullFromCandidates(
      Iterable<String> candidates) async {
    final id = resolveExistingId(candidates);
    if (id == null) {
      return null;
    }
    return _getComicWithDb(id);
  }

  File getCoverFromCandidates(Iterable<String> candidates) {
    final id = resolveExistingId(candidates);
    if (id == null) {
      return File('');
    }
    return getCover(id);
  }

  Future<void> delete(List<String> ids) async {
    await deletePermanentlyByIds(ids);
  }

  Future<void> deletePermanentlyByIds(List<String> ids) async {
    for (var id in ids) {
      final directory = getDirectory(id);
      _ensureDownloadWriteAllowed(
          rootPath: path, directory: directory, operation: 'deletePermanentlyByIds');
      final item = await getComicOrNull(id);
      final identity = item == null
          ? null
          : downloadedCoverIdentity(item) ??
              localCoverIdentityForPath(_comicPath(directory));
      final release = identity == null
          ? null
          : await CoverCache.instance
              .preserveBeforeDelete(identity, coverPath: getCover(id).path);
      try {
        final comic = Directory("$path/$directory");
        try {
          await comic.delete(recursive: true);
        } catch (e) {
          if (e is! PathNotFoundException) rethrow;
        }
        _deleteFromDb(id);
        if (identity != null) {
          await removeLocalCoverSource(identity, comic.path);
        }
        forgetLocalCoverLocation(comic.path);
      } finally {
        await release?.call();
      }
    }
    _clearLookupCaches();
    if (_db != null && path != null) {
      await synchronizeDownloadDatabaseCoverOwners(_db!, path!);
    }
  }

  void deleteDbRecordOnly(String id) {
    _deleteFromDb(id);
    _clearLookupCaches();
    if (_db != null && path != null) {
      unawaited(synchronizeDownloadDatabaseCoverOwners(_db!, path!));
    }
  }

  int? rowIdFor(String id) {
    if (_db == null) {
      return null;
    }
    final result = _db!.select('''
      select rowid as __rowid__
      from download
      where id = ?
      limit 1
    ''', [id]);
    if (result.isEmpty) {
      return null;
    }
    return result.first['__rowid__'] as int?;
  }

  void upsertDbRecordOnly(
    DownloadedItem item,
    String directory, [
    DateTime? time,
    int? rowId,
  ]) {
    _ensureDownloadWriteAllowed(
        rootPath: path, directory: directory, operation: 'upsertDbRecordOnly');
    if (rowId != null && rowId > 0) {
      _db!.execute('''
        insert or replace into download(
          rowid,
          id,
          title,
          subtitle,
          time,
          directory,
          size,
          json
        ) values (?,?,?,?,?,?,?,?)
      ''', [
        rowId,
        item.id,
        item.name,
        _downloadRecordSubtitle(item),
        (time ?? DateTime.now()).millisecondsSinceEpoch,
        directory,
        item.comicSize,
        jsonEncode(item.toJson()),
      ]);
    } else {
      _addToDb(item, directory, time);
    }
    _clearLookupCaches();
  }

  Future<String?> deleteEpisode(DownloadedItem comic, int ep) async {
    try {
      // 公共删除入口在任何文件/DB 副作用前拒绝合并相关根；错误走既有返回串。
      _ensureDownloadWriteAllowed(
          rootPath: path,
          directory: getDirectory(comic.id),
          operation: 'deleteEpisode');
      if (comic.downloadedEps.length == 1) {
        return "Delete Error: only one downloaded episode";
      }
      final comicDirectory = "$path/${getDirectory(comic.id)}";
      final episodeDirectory = Directory("$comicDirectory/${ep + 1}");
      var deleted = false;
      try {
        if (episodeDirectory.existsSync()) {
          await episodeDirectory.delete(recursive: true);
          deleted = true;
        }
      } on FileSystemException catch (e) {
        if (!_isPermissionDenied(e)) {
          rethrow;
        }
      }
      if (!deleted) {
        final mode = await _resolvePrivilegedDeleteMode();
        final resolvedMode = mode ??
            (_enabledPrivilegedDeleteModes().isEmpty
                ? null
                : await _resolvePrivilegedDeleteMode(forceRefresh: true));
        if (resolvedMode == null) {
          return '当前路径权限不足，无法删除。请检查 Shizuku 授权 / Root 模式，或改用可访问目录。';
        }
        await _deletePathWithPrivilegedMode(
          episodeDirectory.path,
          mode: resolvedMode,
        );
      }
      var size = comic.comicSize;
      try {
        size = Directory(comicDirectory).getMBSizeSync();
      } catch (_) {}
      comic.downloadedEps.remove(ep);
      comic.comicSize = size;
      _addToDb(comic, comic.directory ?? getDirectory(comic.id));
      _clearLookupCaches();
      return null;
    } catch (e) {
      return e.toString();
    }
  }

  bool _isPermissionDenied(FileSystemException e) {
    final message = e.message.toLowerCase();
    final osMessage = e.osError?.message.toLowerCase() ?? '';
    return e.osError?.errorCode == 13 ||
        message.contains('permission denied') ||
        osMessage.contains('permission denied');
  }

  File getCoverForDisplay(String id) {
    return getCover(id);
  }

  File getCover(String id) {
    final dir = getDirectory(id);
    final root = _comicPath(dir);
    for (final name in ['cover.jpg', 'cover.webp', 'cover.png']) {
      final f = File('$root$pathSep$name');
      if (f.existsSync()) return f;
    }
    try {
      final d = Directory(root);
      if (d.existsSync()) {
        for (final e in d.listSync()) {
          if (e is File && _isImageFile(e)) return e;
        }
      }
    } catch (_) {}
    return File('$root${pathSep}cover.jpg');
  }

  File getImage(String id, int ep, int index) {
    final dir = getDirectory(id);
    final base = _comicPath(dir);
    // 候选图片目录：
    //  - 有 ep（ep>0）：固定 {base}/{ep}/
    //  - 无 ep（ep==0）：先根目录 {base}/；若根目录无数字图片，回退 {base}/1/
    //    （JmNetwork 下载即便单章也会把图放进 1/ 子目录，根目录仅 cover.jpg）。
    final candidateDirs = ep == 0
        ? ['$base$pathSep', '$base${pathSep}1$pathSep']
        : ['$base$pathSep$ep$pathSep'];
    for (final downloadPath in candidateDirs) {
      final file = _findImageInDir(downloadPath, index);
      if (file != null) return file;
    }
    throw Exception("File not found");
  }

  /// 在 [downloadPath] 内按 0/1-based 自适应查找第 [index]（0-based）张图。
  /// 找不到返回 null。
  File? _findImageInDir(String downloadPath, int index) {
    try {
      // 收集目录内所有「纯数字文件名」的图片文件，按数字 stem 建索引。
      // 历史遗留下载为 0-based（0.jpg 起），OnlineDownloadManager 落盘为 1-based（1.png 起）。
      // 同一个 download.db 被新旧两套读取，索引基准不一致会导致整本错位 + 首页 File not found。
      // 这里按目录实际最小 stem 自适应：0-based 用 index，1-based 用 index+1。
      final byStem = <int, File>{};
      var minStem = 1 << 30;
      for (var file in Directory(downloadPath).listSync()) {
        if (file is! File) continue;
        final stem =
            file.uri.pathSegments.last.replaceFirst(RegExp(r"\..+"), "");
        final n = int.tryParse(stem);
        if (n == null) continue;
        byStem[n] = file;
        if (n < minStem) minStem = n;
      }
      if (byStem.isNotEmpty) {
        // index 为 reader 的 0-based 页序号。
        final base = minStem <= 0 ? 0 : 1;
        final target = byStem[index + base];
        if (target != null) return target;
        // 兜底：精确 index 命中（极少数混合命名）。
        final exact = byStem[index];
        if (exact != null) return exact;
      }
    } catch (_) {}
    return null;
  }

  int getComicLength(String id) {
    final base = _comicPath(getDirectory(id));
    // 无 ep 漫画：图通常在根目录；但 JmNetwork 下载即便单章也放进 1/ 子目录，
    // 根目录仅 cover.jpg。根目录无图时回退 1/ 子目录计数，保持与 getImage 一致。
    final root = _countImagesInDir('$base$pathSep');
    if (root > 0) return root;
    return _countImagesInDir('$base${pathSep}1$pathSep');
  }

  int _countImagesInDir(String downloadPath) {
    int count = 0;
    try {
      for (var file in Directory(downloadPath).listSync()) {
        if (file is! File || !_isImageFile(file)) continue;
        // 只统计「纯数字文件名」的页图片，排除 cover.jpg 等非页文件，
        // 否则根目录的封面会被误计为 1 张，导致单章 jm（图在 1/ 子目录）页数只剩 1。
        final stem =
            file.uri.pathSegments.last.replaceFirst(RegExp(r"\..+"), "");
        if (int.tryParse(stem) == null) continue;
        count++;
      }
    } catch (_) {}
    return count;
  }

  int getEpLength(String id, int ep) {
    return _countImagesInDir(
        '${_comicPath(getDirectory(id))}$pathSep$ep$pathSep');
  }

  int scanDirectoryForComics() {
    if (path == null) return 0;
    final dir = Directory(path!);
    if (!dir.existsSync()) return 0;

    int count = 0;
    final entries = dir.listSync();
    final hiddenIndex = LocalTrashStore.instance.hiddenIndexSync();
    for (final entry in entries) {
      if (entry is! Directory) continue;
      final dirName = entry.uri.pathSegments
          .lastWhere((s) => s.isNotEmpty, orElse: () => '');
      if (dirName.isEmpty ||
          dirName == 'download.db' ||
          dirName == '.picakeep_trash' ||
          hiddenIndex.matchesPath(entry.path)) {
        continue;
      }

      // Check if this directory has ANY image files (either in subdirs or flat)
      final subEntries = entry.listSync();
      final hasSubdirImages =
          subEntries.any((e) => e is Directory && _hasImageFiles(e));
      final hasFlatImages = subEntries.any((e) => e is File && _isImageFile(e));

      if (!hasSubdirImages && !hasFlatImages) continue;

      if (isExists(dirName) || _hasDirectoryRecord(dirName)) continue;

      final chapters = <String>[];
      final downloadedChapters = <int>[];

      // Mode 1: Flat images (no chapter subdirs, images in root)
      if (hasFlatImages && !hasSubdirImages) {
        chapters.add('\u7B2C1\u7AE0');
        downloadedChapters.add(0);
      }
      // Mode 2: Chapter subdirectories
      else if (hasSubdirImages) {
        for (final subEntry in subEntries) {
          if (subEntry is Directory && _hasImageFiles(subEntry)) {
            final chName = subEntry.uri.pathSegments
                .lastWhere((s) => s.isNotEmpty, orElse: () => '');
            chapters.add(chName);
            downloadedChapters.add(chapters.length - 1);
          }
        }
      }

      final totalSize = entry.getMBSizeSync();

      final comic = DownloadedComic(
        comicId: dirName,
        title: dirName,
        author: '',
        chapters: chapters,
        downloadedChapters: downloadedChapters,
        size: totalSize,
        tagList: [],
      );
      comic.time = DateTime.now();
      comic.directory = dirName;

      _addToDb(comic, dirName, DateTime.now());
      count++;
    }
    if (count > 0) {
      _clearLookupCaches();
    }
    return count;
  }

  static bool _isImageFile(FileSystemEntity e) {
    if (e is! File) return false;
    final name = e.uri.pathSegments.last.toLowerCase();
    return name.endsWith('.jpg') ||
        name.endsWith('.jpeg') ||
        name.endsWith('.png') ||
        name.endsWith('.webp');
  }

  static bool _hasImageFiles(Directory dir) {
    return dir.listSync().any((e) => _isImageFile(e));
  }

  /// Loads metadata and resolves directory aliases without blocking frames.
  /// A root change or database reopen invalidates an older in-flight result.
  Future<List<DownloadedItem>> getAllAsync(
          [String order = 'time', String direction = 'desc']) =>
      _withPassiveDatabaseAccess(() => _getAllAsyncHere(order, direction));

  Future<List<DownloadedItem>> _getAllAsyncHere(
      String order, String direction) async {
    if (_db == null || path == null || _dbFilePath == null) return [];
    final root = path!;
    final dbPath = _dbFilePath!;
    final generation = _databaseGeneration;
    final configuredRoot = appdata.settings[22];
    bool isCurrent() =>
        _databaseGeneration == generation &&
        path == root &&
        _dbFilePath == dbPath &&
        _db != null &&
        appdata.settings[22] == configuredRoot;
    final DownloadListSnapshot snapshot;
    try {
      snapshot = await readDownloadListInBackground(
        root: root,
        databasePath: dbPath,
        trashDatabasePath: LocalTrashStore.instance.databasePath,
        order: order,
        direction: direction.toLowerCase(),
      );
    } catch (_) {
      if (!isCurrent()) return [];
      rethrow;
    }
    if (!isCurrent()) return [];
    final items = await buildDownloadListWithFrameBudget<DownloadedItem>(
      rows: snapshot.rows,
      isCurrent: isCurrent,
      build: (row) => _getComicFromJson(
        row['id'] as String,
        row['json'] as String,
        DateTime.fromMillisecondsSinceEpoch(row['time'] as int),
        row['directory'] as String?,
      ),
    );
    if (!isCurrent()) return [];
    return items;
  }

  List<DownloadedItem> getAll(
      [String order = 'time', String direction = 'desc']) {
    // Auto-init if _db is null (disposed after path change)
    if (_db == null || path == null) {
      print(
          '[PicaKeep] getAll() called but _db=$_db, path=$path, auto-init...');
      return [];
    }

    var result = _db!.select('''
      select * from download
      order by $order $direction
    ''');
    int parsed = 0;
    int failed = 0;
    final bestItems = <String, DownloadedItem>{};
    final bestScores = <String, int>{};
    final orderedKeys = <String>[];
    final hiddenIndex = LocalTrashStore.instance.hiddenIndexSync();
    final dbPath = _dbFilePath ?? '$path/download.db';
    for (var e in result) {
      final rawId = (e['id'] as String? ?? '').trim();
      final rawDirectory = e['directory'] as String? ?? '';
      final item = _getComicFromJson(
        e['id'],
        e['json'],
        DateTime.fromMillisecondsSinceEpoch(e['time']),
        e['directory'],
      );
      if (item != null) {
        parsed++;
        final resolvedDirectory = _resolveDirectoryForId(rawId, rawDirectory);
        final originalPath = _comicPath(resolvedDirectory);
        if (hiddenIndex.matchesManagedDownload(
          itemId: rawId,
          sourceDbPath: dbPath,
          sourceDbId: rawId,
          sourceDirectory:
              rawDirectory.isNotEmpty ? rawDirectory : resolvedDirectory,
          originalPath: originalPath,
        )) {
          continue;
        }
        final dedupeKey = resolvedDirectory.isNotEmpty
            ? resolvedDirectory.toLowerCase()
            : rawId.toLowerCase();
        final score = _downloadRowPriority(rawId, rawDirectory);
        final previousScore = bestScores[dedupeKey];
        if (previousScore == null) {
          orderedKeys.add(dedupeKey);
          bestScores[dedupeKey] = score;
          bestItems[dedupeKey] = item;
        } else if (score > previousScore) {
          bestScores[dedupeKey] = score;
          bestItems[dedupeKey] = item;
        }
      } else {
        failed++;
      }
    }
    final items = orderedKeys.map((key) => bestItems[key]!).toList();
    print(
        '[PicaKeep] getAll() loaded: ${items.length} visible, $parsed parsed, $failed failed, total ${result.length}');

    return items;
  }
}

extension on Directory {
  double getMBSizeSync() {
    double size = 0;
    try {
      for (var entry in listSync(recursive: true)) {
        if (entry is File) {
          size += entry.lengthSync();
        }
      }
    } catch (_) {}
    return size / 1024 / 1024;
  }
}

String _downloadRecordSubtitle(DownloadedItem item) {
  if (item.type == DownloadType.ehentai || item.type == DownloadType.nhentai) {
    return resolveDownloadedAuthors(item).join(', ');
  }
  return item.subTitle;
}

abstract mixin class _DownloadDb {
  Database? get _db;
  String? get path;

  void _createTable() {
    _db!.execute('''
      create table if not exists download (
        id text primary key,
        title text,
        subtitle text,
        time int,
        directory text,
        size int,
        json text
      )
    ''');
  }

  void _addToDb(DownloadedItem item, String directory, [DateTime? time]) {
    if (item.id.isEmpty || directory.isEmpty) {
      print(
          '[PicaKeep] _addToDb: Skipping invalid data (empty id or directory)');
      return;
    }
    _ensureDownloadWriteAllowed(
        rootPath: path, directory: directory, operation: '_addToDb');
    _db!.execute('''
      insert or replace into download
      values (?,?,?,?,?,?,?)
    ''', [
      item.id,
      item.name,
      _downloadRecordSubtitle(item),
      (time ?? DateTime.now()).millisecondsSinceEpoch,
      directory,
      item.comicSize,
      jsonEncode(item.toJson()),
    ]);
    if (path != null) {
      unawaited(synchronizeDownloadDatabaseCoverOwners(_db!, path!));
    }
  }

  /// 数据库是否已打开。
  ///
  /// 供诊断使用：`isExists` / `getEpLength` 这类方法在 `_db == null` 时
  /// **静默返回 false / 0**（而不是抛异常或自动初始化），于是阅读器会安静地
  /// 落到"读不到图"的分支。把它们的状态暴露出来，才能一眼看出
  /// "列表能显示、但点进去读不了"是不是这个原因。
  bool get hasDatabase => _db != null;

  /// 当前已打开 db 里的记录数（诊断用；未打开返回 -1）。
  ///
  /// 与 [hasDatabase] 配套：`hasDb=true` 只说明"打开了某个库"，
  /// 真正要回答的是"打开的是不是那个有记录的库" —— 阅读器读不到本地图时，
  /// 这两个值的组合能立刻区分"库没打开"与"打开的库不对"。
  int get debugRecordCount {
    final db = _db;
    if (db == null) {
      return -1;
    }
    try {
      final rows = db.select('select count(*) as c from download');
      return rows.isEmpty ? -1 : (rows.first['c'] as int? ?? -1);
    } catch (_) {
      return -1;
    }
  }

  bool isExists(String id) {
    // 43 号：41 号排查时加在这里的两条诊断 `print` 已移除
    // （每次查询都打，噪音大于价值；"读到 0 张图"那类信号改由
    // `_logEmptyEpisodeFiles` 在真正列到空时记一条 warning）。
    // `hasDatabase` / `debugRecordCount` 两个 getter 保留：它们无副作用，
    // 需要时仍可直接查。
    if (_db == null) {
      return false;
    }
    var result = _db!.select('''
      select id from download
      where id = ?
    ''', [id]);
    return result.isNotEmpty;
  }

  bool _hasDirectoryRecord(String directory) {
    if (directory.isEmpty) {
      return false;
    }
    final result = _db!.select('''
      select 1 from download
      where directory = ?
      limit 1
    ''', [directory]);
    return result.isNotEmpty;
  }

  int _downloadRowPriority(String id, String directory) =>
      downloadRowPriority(id, directory);

  void _deleteFromDb(String id) {
    final directory = _db == null ? null : getDirectory(id);
    _ensureDownloadWriteAllowed(
        rootPath: path, directory: directory, operation: '_deleteFromDb');
    _db!.execute('''
      delete from download
      where id = ?
    ''', [id]);
  }

  DownloadedItem? _getComicWithDb(String id) {
    var result = _db!.select('''
      select * from download
      where id = ?
    ''', [id]);
    if (result.isEmpty) return null;
    var data = result.first;
    return _getComicFromJson(
      data['id'],
      data['json'],
      DateTime.fromMillisecondsSinceEpoch(data['time']),
      data['directory'],
    );
  }

  int get total {
    if (_db == null) return 0;
    var result = _db!.select('''
      select count(*) from download
    ''');
    return result.first['count(*)'] ?? 0;
  }

  static final _directoryCache = <String, String>{};

  static void clearDirectoryCache() {
    _directoryCache.clear();
  }

  String getDirectory(String id) {
    if (_db == null) {
      return sanitizeFileName(id);
    }
    var directory = _directoryCache[id];
    if (directory == null) {
      var result = _db!.select('''
        select directory from download
        where id = ?
      ''', [id]);
      if (result.isEmpty) {
        return sanitizeFileName(id);
      }
      final rawDb = result.first['directory'] as String? ?? '';
      directory = (this as DownloadManager)._resolveDirectoryForId(id, rawDb);
      if (_directoryCache.length > 50) {
        _directoryCache.remove(_directoryCache.keys.first);
      }
      _directoryCache[id] = directory;
    }
    return directory;
  }

  static String sanitizeFileName(String name) =>
      sanitizeDownloadDirectoryName(name);
}

DownloadedItem? _getComicFromJson(
    String id, String json, DateTime time, String? directory) {
  final comic = parseDownloadedItemRecordJson(
    id,
    json,
    time: time,
    directory: directory,
  );
  if (comic != null) {
    return comic;
  }

  final jsonSample =
      json.length > 300 ? '${json.substring(0, 300)}...[TRUNCATED]' : json;
  print(
      '[PicaKeep] _getComicFromJson FAILED for id="$id": unable to parse with any method');
  print('[PicaKeep] JSON sample: $jsonSample');
  return null;
}
