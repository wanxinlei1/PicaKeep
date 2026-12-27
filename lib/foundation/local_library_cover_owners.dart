part of 'local_library.dart';

/// 合并核心（merge-owner）登记目标封面 owner 的严格结果。
///
/// 与旧的 void `registerDownloadedCover`（吞异常、只做 best-effort 同步）
/// 独立：这里返回成功/失败与原因，调用方据此决定该项 failed、源不删、不切根。
class LocalCoverRegistrationResult {
  const LocalCoverRegistrationResult._({
    required this.ok,
    this.reason,
    this.workPath,
    this.identity,
  });

  factory LocalCoverRegistrationResult.failure(
    String reason, {
    String? workPath,
    CoverIdentity? identity,
  }) =>
      LocalCoverRegistrationResult._(
          ok: false, reason: reason, workPath: workPath, identity: identity);

  factory LocalCoverRegistrationResult.success({
    required String workPath,
    required CoverIdentity identity,
  }) =>
      LocalCoverRegistrationResult._(
          ok: true, workPath: workPath, identity: identity);

  final bool ok;
  final String? reason;
  final String? workPath;
  final CoverIdentity? identity;
}

/// 关联恢复独立于列表的数据源模式、隐藏过滤与分页。
extension LocalLibraryCoverOwners on LocalLibraryManager {
  /// 仅供已经验证完成的根迁移调用，不能用在复制或暂时失去权限时。
  Future<void> rebindVerifiedCoverRoot(String from, String to) =>
      _rebindDownloadRootCovers(from, to);
  /// 实际下载提交后即确认一类来源，不等待用户先打开某张卡片。
  Future<void> registerDownloadedCover(DownloadedItem item,
      {required String rootPath, required String directory}) async {
    try {
      final workPath =
          p.isAbsolute(directory) ? directory : p.join(rootPath, directory);
      // 合并 admission/hold/journal 下源/目标根的公共登记跳过（不改 owner）。
      // 已在飞的 barrier reader（全根封面同步）须正常收尾，由 writer 等待。
      if (!_pixivMergeAllowsInFlightReader(workPath)) return;
      final identity =
          downloadedCoverIdentity(item) ?? localCoverIdentityForPath(workPath);
      // N2：本进程已登记过同一 workPath 的来源 ⇒ 跳过解压包索引 / 开文件探测。
      //
      // 全根扫描（`_synchronizeCoverOwnerRoot`）对**每个**下载根都逐行调用本函数，
      // 而其中 `ArchiveReadingService.getIndex` / `_probeCoverSource` 都是重 IO；
      // 删除等场景下每删一本就重扫一遍，重复探测是纯浪费。
      //
      // 安全前提：`_localDisplays` 只在切换账本实例时清空，同一会话内已登记项
      // 的 workPath 不会变；封面路径变化由可见加载路径实时核对（见
      // `isLocalCoverSourceRegistered` 注释）。**账本引用收集不在这里** ——
      // 调用方仍每行 `downloadReferences.add(...)`，不受本早返回影响。
      if (isLocalCoverSourceRegistered(identity, workPath)) return;
      String? cover;
      if (isArchivePath(workPath)) {
        final index = await ArchiveReadingService.instance.getIndex(workPath);
        final entry = pickArchiveCoverEntry(index);
        if (entry != null && !index.isEncrypted) {
          cover = await ArchiveReadingService.instance
              .extractCoverToCache(workPath, entry);
        }
      } else if (_isVisibleImagePath(workPath)) {
        cover = workPath;
      } else {
        cover = await _resolveNamedCoverPath(workPath);
      }
      if (cover != null &&
          await _probeCoverSource(cover, () => true) ==
              _CoverSourceReadability.readable) {
        await registerLocalCoverSource(identity, workPath, cover);
      }
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
          '下载封面来源登记失败，保留下载结果：${error.runtimeType}');
    }
  }

  /// merge-owner 专用：严格登记并读回核验，返回可判定结果。
  ///
  /// 不走公共 `runShared`（merge writer 内不可重入），也不被 hold 写闸门拦截；
  /// 仅由持有本次 gate lease 的合并核心在发布目标封面时调用。
  Future<LocalCoverRegistrationResult> registerDownloadedCoverForMerge(
    DownloadedItem item, {
    required String rootPath,
    required String directory,
  }) async {
    final workPath =
        p.isAbsolute(directory) ? directory : p.join(rootPath, directory);
    final identity =
        downloadedCoverIdentity(item) ?? localCoverIdentityForPath(workPath);
    try {
      if (isLocalCoverSourceRegistered(identity, workPath)) {
        return LocalCoverRegistrationResult.success(
            workPath: workPath, identity: identity);
      }
      String? cover;
      if (isArchivePath(workPath)) {
        final index = await ArchiveReadingService.instance.getIndex(workPath);
        final entry = pickArchiveCoverEntry(index);
        if (entry != null && !index.isEncrypted) {
          cover = await ArchiveReadingService.instance
              .extractCoverToCache(workPath, entry);
        }
      } else if (_isVisibleImagePath(workPath)) {
        cover = workPath;
      } else {
        cover = await _resolveNamedCoverPath(workPath);
      }
      if (cover == null ||
          await _probeCoverSource(cover, () => true) !=
              _CoverSourceReadability.readable) {
        return LocalCoverRegistrationResult.failure(
          '封面来源不可读',
          workPath: workPath,
          identity: identity,
        );
      }
      await registerLocalCoverSource(identity, workPath, cover);
      if (!isLocalCoverSourceRegistered(identity, workPath)) {
        return LocalCoverRegistrationResult.failure(
          '封面登记后读回不存在',
          workPath: workPath,
          identity: identity,
        );
      }
      return LocalCoverRegistrationResult.success(
          workPath: workPath, identity: identity);
    } catch (error) {
      return LocalCoverRegistrationResult.failure(
        '封面登记失败：${error.runtimeType}',
        workPath: workPath,
        identity: identity,
      );
    }
  }

  Future<void> synchronizeTrashCoverOwners() async {
    final gate = PixivLibraryMergeGate.instance;
    if (!gate.isGuardInstalled) {
      final store = await CoverLifecycleStore.forCurrentRoot();
      await _synchronizeTrashCoverOwners(store);
      return;
    }
    final ran =
        await PixivLibraryMergeBarrier.instance.runShared<bool>(() async {
      final store = await CoverLifecycleStore.forCurrentRoot();
      await _synchronizeTrashCoverOwners(store);
      return true;
    });
    if (ran != true) return; // 合并 pending 期间不发布半结果。
  }

  Future<void> synchronizeCoverOwners() {
    final active = _coverOwnerSynchronization;
    if (active != null) return active;
    late final Future<void> task;
    task = _synchronizeCoverOwners().whenComplete(() {
      if (identical(_coverOwnerSynchronization, task)) {
        _coverOwnerSynchronization = null;
      }
    });
    return _coverOwnerSynchronization = task;
  }

  Future<void> _synchronizeCoverOwners() async {
    final gate = PixivLibraryMergeGate.instance;
    if (!gate.isGuardInstalled) {
      await _synchronizeCoverOwnersNow();
      return;
    }
    // writer 活跃时等待其结束；若结束后 journal 仍在（停止/失败）则返回
    // null，不写、不发布部分 owner 关联。
    final ran =
        await PixivLibraryMergeBarrier.instance.runShared<bool>(() async {
      await _synchronizeCoverOwnersNow();
      return true;
    });
    if (ran != true) return;
  }

  Future<void> _synchronizeCoverOwnersNow() async {
    PixivLibrary.beforeFolderPurge = preserveDownloadRootCovers;
    PixivLibrary.onFolderStorageChanged = _rebindDownloadRootCovers;
    downloadMigrationOnVerifiedMove = _rebindDownloadRootCovers;
    final store = await CoverLifecycleStore.forCurrentRoot();
    var complete = !hasPendingPixivRootMove;
    List<LocalLibrarySource> sources;
    try {
      sources = await _buildSources(includeAllConfigured: true);
      for (final root in pixivLibraryRoots(effectivePixivDownloadRoot())) {
        final library = PixivLibrary(root);
        for (final operation in library.trashedFolders()) {
          final payload = jsonDecode(operation['payload'] as String) as Map;
          final quarantine = payload['quarantine'] as String;
          if (!p.isWithin(p.join(root, '.pixiv_folder_trash'), quarantine)) {
            throw StateError('Pixiv 回收站路径无效');
          }
          sources.add(LocalLibrarySource(
              id: 'pixiv_trash_${operation['id']}',
              title: 'Pixiv 回收站',
              path: quarantine,
              kind: LocalLibrarySourceKind.currentDownload));
        }
        if (library.pending().isNotEmpty) complete = false;
      }
    } catch (_) {
      await store.markOwnerKindEnumerated(CoverOwnerKind.downloadedWork,
          complete: false);
      await store.markOwnerKindEnumerated(CoverOwnerKind.localWork,
          complete: false);
      return;
    }
    final seen = <String>{};
    for (final source in sources) {
      final scope = coverOwnerDatabaseScope(source.path);
      if (!seen.add(scope)) continue;
      try {
        await _synchronizeCoverOwnerRoot(store, source, scope);
      } catch (error) {
        complete = false;
        for (final kind in [
          CoverOwnerKind.downloadedWork,
          CoverOwnerKind.localWork
        ]) {
          await store.markScopeFailed(kind: kind, scope: scope);
        }
        LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
            '本地封面关联恢复未完成：${error.runtimeType}');
      }
    }
    try {
      await _synchronizeTrashCoverOwners(store);
    } catch (_) {
      complete = false;
      await store.markScopeFailed(
          kind: CoverOwnerKind.downloadedWork,
          scope:
              coverOwnerDatabaseScope(LocalTrashStore.instance.databasePath));
    }
    await store.markOwnerKindEnumerated(CoverOwnerKind.downloadedWork,
        complete: complete);
    await store.markOwnerKindEnumerated(CoverOwnerKind.localWork,
        complete: complete);
  }

  /// 只有设置已经成功移除的根可退休；读取失败和 UI 隐藏不能调用此入口。
  Future<void> _retireConfiguredCoverRoots(
      Iterable<String> removedRoots) async {
    for (final path in removedRoots) {
      _ensurePixivMergeLocalWriteAllowed(path, '_retireConfiguredCoverRoots');
    }
    // 先排空可能持有旧设置快照的扫描，防止退休后迟到发布旧关联。
    final active = _coverOwnerSynchronization;
    if (active != null) await active;
    final remaining = await _buildSources(includeAllConfigured: true);
    final scopes =
        remaining.map((source) => coverOwnerDatabaseScope(source.path)).toSet();
    final store = await CoverLifecycleStore.forCurrentRoot();
    for (final path in removedRoots) {
      final scope = coverOwnerDatabaseScope(path);
      if (scopes.contains(scope) ||
          configuredLocalComicPaths
              .any((current) => coverOwnerDatabaseScope(current) == scope)) {
        continue;
      }
      await removeLocalCoverSourcesWithin(path,
          keepWithin: remaining.map((source) => source.path));
      for (final kind in [
        CoverOwnerKind.localWork,
        CoverOwnerKind.downloadedWork
      ]) {
        await store.retireOwnerScope(kind, scope);
      }
    }
    // 父根退出时，仍配置的子根需要重新核实它自己的展示来源。
    await synchronizeCoverOwners();
  }

  Future<Future<void> Function()> preserveDownloadRootCovers(
      String rootPath) async {
    _ensurePixivMergeLocalWriteAllowed(rootPath, 'preserveDownloadRootCovers');
    final db =
        sqlite3.open(p.join(rootPath, 'download.db'), mode: OpenMode.readOnly);
    final releases = <Future<void> Function()>[];
    try {
      for (final row in db.select('SELECT id,directory,json FROM download')) {
        final id = row['id'] as String;
        final directory = row['directory'] as String;
        final item = parseDownloadedItemRecordJson(id, row['json'] as String,
            directory: directory);
        if (item == null) throw StateError('封面保留未完成：作品元数据不可读取');
        final workPath =
            p.isAbsolute(directory) ? directory : p.join(rootPath, directory);
        final identity = downloadedCoverIdentity(item) ??
            localCoverIdentityForPath(workPath);
        // 文件夹已移动到隔离目录时，优先采用已生成的应用内副本或隔离目录内封面。
        String? cover;
        if (_isVisibleImagePath(workPath)) {
          cover = workPath;
        } else if (isArchivePath(workPath)) {
          final index = await ArchiveReadingService.instance.getIndex(workPath);
          final entry = pickArchiveCoverEntry(index);
          if (entry != null && !index.isEncrypted) {
            cover = await ArchiveReadingService.instance
                .extractCoverToCache(workPath, entry);
          }
        } else {
          cover = await _resolveNamedCoverPath(workPath);
        }
        releases.add(await CoverCache.instance
            .preserveBeforeDelete(identity, coverPath: cover ?? ''));
      }
      return () async {
        for (final release in releases.reversed) {
          await release();
        }
      };
    } catch (_) {
      for (final release in releases.reversed) {
        await release();
      }
      rethrow;
    } finally {
      db.dispose();
    }
  }

  Future<void> _rebindDownloadRootCovers(String from, String? to) async {
    if (_pixivMergeProtectsLocalPath(from) ||
        (to != null && _pixivMergeProtectsLocalPath(to))) {
      // 合并期间不 retire/不改源或目标 owner scope；不相干根照常。
      LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
          'Pixiv 库合并期间跳过下载根封面重绑定');
      return;
    }
    try {
      if (to != null) {
        relocateLocalCoverIdentities(from, to);
      } else {
        forgetLocalCoverLocation(from);
      }
      final store = await CoverLifecycleStore.forCurrentRoot();
      await synchronizeCoverOwners();
      for (final kind in [
        CoverOwnerKind.downloadedWork,
        CoverOwnerKind.localWork
      ]) {
        await store.retireOwnerScope(kind, coverOwnerDatabaseScope(from));
      }
      await removeLocalCoverSourcesWithin(from);
    } catch (error) {
      LogManager.addLog(LogLevel.warning, 'CoverLifecycle',
          '文件夹封面关联重绑定未完成：${error.runtimeType}');
    }
  }

  Future<void> _synchronizeCoverOwnerRoot(CoverLifecycleStore store,
      LocalLibrarySource source, String scope) async {
    final children =
        await PrivilegedStorageAccess.listDirectoryEntriesStrict(source.path);
    final downloadReferences = <CoverReference>[];
    final localReferences = <CoverReference>[];
    var unresolved = 0;
    final databaseEntry =
        children.where((entry) => entry.name == 'download.db').firstOrNull;
    if (databaseEntry != null) {
      final bytes = await _readFileBytes(databaseEntry.path);
      if (bytes == null || bytes.isEmpty) throw StateError('下载数据库无法严格读取');
      final snapshot = await _writeDatabaseSnapshot(source, bytes);
      try {
        final rows = await readDownloadSnapshot(snapshot.path);
        final names = children
            .map((entry) =>
                Platform.isWindows ? entry.name.toLowerCase() : entry.name)
            .toSet();
        for (final row in rows) {
          final id = row['id'] as String? ?? '';
          final directory = row['directory'] as String? ?? '';
          if (_isMigrationArtifactName(p.basename(directory))) {
            unresolved++;
            continue;
          }
          final item = parseDownloadedItemRecordJson(
              id, row['json'] as String? ?? '',
              directory: directory);
          if (item == null) {
            unresolved++;
            continue;
          }
          final path = await _resolveDownloadItemDirectoryFromMetadata(
              source.path, id, directory, item, names);
          final identity = downloadedCoverIdentity(item) ??
              localCoverIdentityForPath(path,
                  aliases: ['local_download::${source.id}::$id']);
          downloadReferences
              .add(CoverReference(identity: identity, ownerId: id));
          await registerDownloadedCover(item,
              rootPath: source.path, directory: path);
        }
      } finally {
        try {
          await snapshot.delete();
        } on FileSystemException {/* 下次覆盖快照即可。 */}
      }
    } else {
      await _collectLocalCoverOwnerPaths(source.path, localReferences);
    }
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: scope,
        references: downloadReferences,
        unresolvedCount: unresolved);
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.localWork,
        scope: scope,
        references: localReferences,
        unresolvedCount: unresolved);
  }

  Future<bool> _collectLocalCoverOwnerPaths(
      String directory, List<CoverReference> references) async {
    final entries =
        await PrivilegedStorageAccess.listDirectoryEntriesStrict(directory);
    var hasImages = false;
    String? firstImage;
    for (final entry in entries) {
      if (entry.name == _localTrashDirectoryName) continue;
      if (_isMigrationArtifactName(entry.name)) continue;
      if (entry.isDirectory) {
        // 不读取压缩包内容，也不生成封面；只恢复已经存在的本地对象。
        hasImages =
            await _collectLocalCoverOwnerPaths(entry.path, references) ||
                hasImages;
      } else if (isArchivePath(entry.path)) {
        final identity = localCoverIdentityForPath(entry.path,
            aliases: ['local_archive::${entry.path}']);
        references
            .add(CoverReference(identity: identity, ownerId: identity.workId));
      } else if (_isVisibleImagePath(entry.path)) {
        hasImages = true;
        firstImage ??= entry.path;
      }
    }
    if (hasImages) {
      final identity = localCoverIdentityForPath(directory,
          aliases: ['local_album::$directory']);
      references
          .add(CoverReference(identity: identity, ownerId: identity.workId));
      if (firstImage != null &&
          await _probeCoverSource(firstImage, () => true) ==
              _CoverSourceReadability.readable) {
        await registerLocalCoverSource(identity, directory, firstImage);
      }
    }
    return hasImages;
  }

  Future<void> _synchronizeTrashCoverOwners(CoverLifecycleStore store) async {
    final references = <CoverReference>[];
    var unresolved = 0;
    for (final record in await LocalTrashStore.instance.listCoverOwners()) {
      final downloaded = parseDownloadedItemRecordJson(
          record.sourceDbId.isEmpty ? record.itemId : record.sourceDbId,
          record.snapshotJson,
          directory: record.sourceDirectory);
      final identity =
          (downloaded == null ? null : downloadedCoverIdentity(downloaded)) ??
              localCoverIdentityForAlias(record.itemId) ??
              localCoverIdentityForPath(record.originalPath,
                  aliases: [record.itemId]);
      references.add(CoverReference(identity: identity, ownerId: record.id));
      // pending 的落盘位置可能处于两地之间，必须阻止负向推断。
      if (record.state == localTrashStatePending) unresolved++;
      if (record.trashedPath.isNotEmpty) {
        if (record.coverRelativePath.isNotEmpty) {
          final path =
              p.normalize(p.join(record.trashedPath, record.coverRelativePath));
          if ((p.equals(path, record.trashedPath) ||
                  p.isWithin(record.trashedPath, path)) &&
              await _probeCoverSource(path, () => true) ==
                  _CoverSourceReadability.readable) {
            await registerLocalCoverSource(identity, record.trashedPath, path);
          }
        }
        for (final name in [
          'cover.jpg',
          'cover.png',
          'cover.webp',
          'cover.jpeg'
        ]) {
          final path = p.join(record.trashedPath, name);
          if (await _probeCoverSource(path, () => true) ==
              _CoverSourceReadability.readable) {
            await registerLocalCoverSource(identity, record.trashedPath, path);
            break;
          }
        }
      }
    }
    await store.replaceOwnerScope(
        kind: CoverOwnerKind.downloadedWork,
        scope: coverOwnerDatabaseScope(LocalTrashStore.instance.databasePath),
        references: references,
        unresolvedCount: unresolved);
  }
}
