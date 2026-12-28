part of 'trash.dart';

/// 删除链路耗时分解打点。
///
/// 07 诊断 §7 第 5 条要求的耗时分解，用于定位热点。只记录阶段名、毫秒数与
/// 条目 id，**不打印标题与完整路径**（隐私）。格式固定为
/// `stage=<名字> ms=<整数> id=<itemId>`，便于按 `stage=` 直接 grep。
///
/// 为什么这里用 `print` 而不是 `LogManager.addLog`：本文件是 `trash.dart` 的
/// part，而 `trash.dart` 没有 import `foundation/log.dart`；part 文件里既不能
/// 新增 import（会报 `non_part_of_directive_in_part`），也看不到 `LogManager`。
/// 本文件既有的删除日志（`[PicaKeep][Trash] …`）同样走 `print`，这里沿用同一
/// 前缀风格，不为了打点去改动 `trash.dart` 的 import 面。
void _logDeletePerf(String stage, int ms, String itemId) {
  print('[PicaKeep][DeletePerf] stage=$stage ms=$ms id=$itemId');
}

/// 通用计时包装：`action` 正常返回与抛错都会打一行阶段耗时，
/// 且不吞异常、不改返回值。
Future<T> _timeDeleteStage<T>(
  String stage,
  String itemId,
  Future<T> Function() action,
) async {
  final watch = Stopwatch()..start();
  try {
    return await action();
  } finally {
    _logDeletePerf(stage, watch.elapsedMilliseconds, itemId);
  }
}

/// `synchronizeCoverOwners`（全下载根扫描）的计时包装。
///
/// 注意该方法是 in-flight 合并的：若已有同步在跑，删除这里等的是那一次，
/// 计时结果正好反映"删除被全根扫描挡了多久"。
Future<void> _synchronizeCoverOwnersTimed(String itemId) => _timeDeleteStage(
      'coverOwnersScan',
      itemId,
      () => LocalLibraryManager().synchronizeCoverOwners(),
    );

/// `synchronizeTrashCoverOwners`（回收站封面属主同步）的计时包装。
Future<void> _synchronizeTrashCoverOwnersTimed(String itemId) =>
    _timeDeleteStage(
      'trashCoverOwnersScan',
      itemId,
      () => LocalLibraryManager().synchronizeTrashCoverOwners(),
    );

extension TrashManagerDelete on TrashManager {
  /// 删除/元数据写入前的合并闸门：来源 DB、原路径、目标路径任一落在合并
  /// 源/目标根（含子路径）即抛 [PixivLibraryMergeBlocked]；无关项照常。
  void _ensurePixivMergeAllowsTrashPaths(
      String operation, Iterable<String?> paths) {
    for (final raw in paths) {
      final value = raw?.trim() ?? '';
      if (value.isEmpty) continue;
      PixivLibraryMergeGate.ensureWritersAllowed(value, operation: operation);
    }
  }

  Future<DeleteItemResult> deleteItem(DownloadedItem item) async {
    if (item is RemoteLibraryComicItem) {
      if (useTrashByDefault) {
        await item.client.trashItem(item.id);
      } else {
        await item.client.deleteItemPermanently(item.id);
      }
      App.notifyServiceRuntimeChanged();
      return DeleteItemResult.success();
    }
    // 07 诊断 §7 第 5 条要求的耗时分解：单本删除总计。
    // 这里必须 await 才能让 finally 落在链路真正结束之后（返回值与异常语义不变）。
    final totalWatch = Stopwatch()..start();
    try {
      if (!useTrashByDefault) {
        final error = await _deleteLocalItemPermanently(item);
        if (error != null) {
          return DeleteItemResult.failure(error);
        }
        return DeleteItemResult.success();
      }
      return await _moveLocalItemToTrash(item);
    } finally {
      _logDeletePerf('total', totalWatch.elapsedMilliseconds, item.id);
    }
  }

  /// 强制永久删除，不走回收站（无论设置如何）。
  Future<DeleteItemResult> forceDeletePermanently(DownloadedItem item) async {
    // 07 诊断 §7 第 5 条要求的耗时分解：单本删除总计。
    final totalWatch = Stopwatch()..start();
    try {
      final error = await _deleteLocalItemPermanently(item);
      if (error != null) {
        return DeleteItemResult.failure(error);
      }
      return DeleteItemResult.success();
    } finally {
      _logDeletePerf('total', totalWatch.elapsedMilliseconds, item.id);
    }
  }

  Future<DeleteItemResult> _moveLocalItemToTrash(DownloadedItem item) async {
    final target = await _resolveLocalDeleteTarget(item);
    if (target == null) {
      return DeleteItemResult.failure(deleteFailureLocalPathNotFound);
    }
    _ensurePixivMergeAllowsTrashPaths('移入回收站', [
      target.originalPath,
      target.sourceDbPath,
      item.fileSystemPath,
      item.localCoverPath,
    ]);
    final sourceDir = Directory(target.originalPath);
    print(
      '[PicaKeep][Trash] move local item to trash path=${target.originalPath} db=${target.sourceDbPath ?? ''} directory=${target.sourceDirectory ?? ''}',
    );
    if (await _isUnsafeLocalDeleteRoot(
        target.originalPath, target.sourceDbPath)) {
      print(
          '[PicaKeep][Trash] refuse unsafe delete root: ${target.originalPath}');
      return DeleteItemResult.failure(deleteFailureLocalPathNotFound);
    }
    final pathState = await _resolveLocalPathState(sourceDir);
    if (pathState == _LocalPathState.permissionDenied) {
      return DeleteItemResult.failure(deleteFailurePermissionDenied);
    }
    if (pathState == _LocalPathState.missing && !target.hasSourceDbRecord) {
      return DeleteItemResult.failure(deleteFailureLocalPathNotFound);
    }

    final snapshot = await _buildLocalTrashSnapshot(item, target);
    final coverIdentity = downloadedCoverIdentity(item) ??
        localCoverIdentityForPath(target.originalPath, aliases: [item.id]);
    final recordId = _generateRecordId();
    final sourceDbId = target.sourceDbId?.trim().isNotEmpty == true
        ? target.sourceDbId!.trim()
        : target.downloadDbId?.trim() ?? '';
    final sourceDirectory = target.sourceDirectory?.trim().isNotEmpty == true
        ? target.sourceDirectory!.trim()
        : _basenameTrashPath(target.originalPath);
    final sourceDbRowId = target.sourceDbRowId ?? 0;
    final deletedAt = DateTime.now();
    final trashedPath = pathState == _LocalPathState.exists
        ? _joinTrashPath(
            _joinTrashPath(sourceDir.parent.path, localTrashDirectoryName),
            recordId,
          )
        : '';

    final pendingRecord = _buildLocalTrashRecord(
      id: recordId,
      item: item,
      snapshot: snapshot,
      originalPath: target.originalPath,
      trashedPath: trashedPath,
      deletedAt: deletedAt,
      sizeBytes: _estimateItemSizeBytes(item),
      sourceDbPath: target.sourceDbPath?.trim() ?? '',
      sourceDbId: sourceDbId,
      sourceDirectory: sourceDirectory,
      sourceDbRowId: sourceDbRowId,
      sourceDbTimeMillis: target.sourceDbTimeMillis ?? 0,
      sourceDbRecordRemoved: false,
    );
    await LocalTrashStore.instance.upsert(
      pendingRecord.toLocalStoreData(state: localTrashStatePending),
    );
    // 07 诊断 §7 第 5 条要求的耗时分解：回收站封面属主同步。
    await _synchronizeTrashCoverOwnersTimed(item.id);

    var sourceDbRecordRemoved = false;
    var directoryMoved = false;
    try {
      if (target.hasSourceDbRecord) {
        sourceDbRecordRemoved = await _removeSourceDbRecord(
          target,
          perfItemId: item.id,
        );
      }

      if (pathState == _LocalPathState.exists) {
        final mustUsePrivileged =
            await _shouldForcePrivilegedIo(target.originalPath);
        final canDirectIo = !mustUsePrivileged && sourceDir.existsSync();
        // 07 诊断 §7 第 5 条要求的耗时分解：目录移入回收站。
        await _timeDeleteStage<void>(
          'fileMove',
          item.id,
          () async {
            if (canDirectIo) {
              Directory(sourceDir.parent.path).createSync(recursive: true);
              await _moveDirectory(sourceDir, Directory(trashedPath));
            } else {
              final mode = await _resolvePrivilegedWriteModeForOperation();
              if (mode == null) {
                throw StateError(deleteFailurePermissionDenied);
              }
              await _privilegedMovePath(
                target.originalPath,
                trashedPath,
                mode: mode,
              );
            }
          },
        );
        directoryMoved = true;
      }

      final record = _buildLocalTrashRecord(
        id: recordId,
        item: item,
        snapshot: snapshot,
        originalPath: target.originalPath,
        trashedPath: trashedPath,
        deletedAt: deletedAt,
        sizeBytes: pendingRecord.sizeBytes,
        sourceDbPath: target.sourceDbPath?.trim() ?? '',
        sourceDbId: sourceDbId,
        sourceDirectory: sourceDirectory,
        sourceDbRowId: sourceDbRowId,
        sourceDbTimeMillis: target.sourceDbTimeMillis ?? 0,
        sourceDbRecordRemoved: sourceDbRecordRemoved,
      );

      await LocalTrashStore.instance.upsert(record.toLocalStoreData());
      if (directoryMoved) {
        relocateLocalCoverIdentities(target.originalPath, trashedPath);
      }
      // 07 诊断 §7 第 5 条要求的耗时分解：回收站封面属主同步。
      await _synchronizeTrashCoverOwnersTimed(item.id);
      if (directoryMoved) {
        await removeLocalCoverSource(coverIdentity, target.originalPath);
      }
      if (_isServerMode) {
        LocalServerRuntime.instance.markResourceStateDirty();
      }
      App.notifyLocalDataChanged();
      return DeleteItemResult.success(record);
    } catch (e) {
      if (directoryMoved) {
        try {
          final trashedDir = Directory(trashedPath);
          final mustUsePrivileged =
              await _shouldForcePrivilegedIo(trashedPath) ||
                  await _shouldForcePrivilegedIo(target.originalPath);
          if (!mustUsePrivileged && trashedDir.existsSync()) {
            await _moveDirectory(trashedDir, Directory(target.originalPath));
            relocateLocalCoverIdentities(trashedPath, target.originalPath);
          } else if (trashedPath.isNotEmpty) {
            final mode = await _resolvePrivilegedWriteModeForOperation();
            if (mode != null) {
              await _privilegedMovePath(
                trashedPath,
                target.originalPath,
                mode: mode,
              );
              relocateLocalCoverIdentities(trashedPath, target.originalPath);
            }
          }
        } catch (rollbackError) {
          print(
              '[PicaKeep] Failed to roll back moved directory: $rollbackError');
        }
      }
      if (sourceDbRecordRemoved) {
        try {
          await _restoreSourceDbRecord(
            _buildLocalTrashRecord(
              id: recordId,
              item: item,
              snapshot: snapshot,
              originalPath: target.originalPath,
              trashedPath: trashedPath,
              deletedAt: deletedAt,
              sizeBytes: pendingRecord.sizeBytes,
              sourceDbPath: target.sourceDbPath?.trim() ?? '',
              sourceDbId: sourceDbId,
              sourceDirectory: sourceDirectory,
              sourceDbRowId: sourceDbRowId,
              sourceDbTimeMillis: target.sourceDbTimeMillis ?? 0,
              sourceDbRecordRemoved: true,
            ),
          );
        } catch (rollbackError) {
          print(
              '[PicaKeep] Failed to roll back source DB record: $rollbackError');
        }
      }
      await LocalTrashStore.instance.delete(recordId);
      if (e is StateError && e.message == deleteFailurePermissionDenied) {
        return DeleteItemResult.failure(deleteFailurePermissionDenied);
      }
      if (e is FileSystemException && _isPermissionDenied(e)) {
        return DeleteItemResult.failure(deleteFailurePermissionDenied);
      }
      rethrow;
    }
  }

  Future<String?> _deleteLocalItemPermanently(DownloadedItem item) async {
    final target = await _resolveLocalDeleteTarget(item);
    if (target == null) {
      return deleteFailureLocalPathNotFound;
    }
    _ensurePixivMergeAllowsTrashPaths('永久删除本地条目', [
      target.originalPath,
      target.sourceDbPath,
      item.fileSystemPath,
      item.localCoverPath,
    ]);
    final sourceDbId = target.sourceDbId?.trim().isNotEmpty == true
        ? target.sourceDbId!.trim()
        : target.downloadDbId?.trim() ?? '';
    final dir = Directory(target.originalPath);
    final pathState = await _resolveLocalPathState(dir);
    if (pathState == _LocalPathState.permissionDenied) {
      return deleteFailurePermissionDenied;
    }
    if (pathState == _LocalPathState.missing && !target.hasSourceDbRecord) {
      return deleteFailureLocalPathNotFound;
    }

    final Future<void> Function() release;
    try {
      release =
          await _preserveLocalCoverBeforeDelete(item, target.originalPath);
    } catch (_) {
      return deleteFailureCoverPreservation;
    }

    try {
      final mustUsePrivileged =
          await _shouldForcePrivilegedIo(target.originalPath);
      // 07 诊断 §7 第 5 条要求的耗时分解：文件移动/删除阶段。
      // 原逻辑在两处分支里各写了一遍「目录存在就删」，这里收敛成一个带计时的
      // 局部函数，执行时机与判定条件逐条保持不变（含 mode==null 直接返回
      // permission_denied 的早退，不回退成抛异常）。
      Future<String?> deleteDirectory() => _timeDeleteStage<String?>(
            'fileDelete',
            item.id,
            () async {
              if (pathState != _LocalPathState.exists) {
                return null;
              }
              if (!mustUsePrivileged && dir.existsSync()) {
                await dir.delete(recursive: true);
              } else {
                final mode = await _resolvePrivilegedWriteModeForOperation();
                if (mode == null) {
                  return deleteFailurePermissionDenied;
                }
                await _privilegedDeletePath(target.originalPath, mode: mode);
              }
              return null;
            },
          );
      if (target.hasSourceDbRecord || sourceDbId.isNotEmpty) {
        final deleteError = await deleteDirectory();
        if (deleteError != null) {
          return deleteError;
        }
        try {
          await _removeSourceDbRecord(target, perfItemId: item.id);
        } on StateError catch (e) {
          if (e.message == deleteFailurePermissionDenied) {
            return deleteFailurePermissionDenied;
          }
          rethrow;
        }
        if (_isServerMode) {
          LocalServerRuntime.instance.markResourceStateDirty();
        }
        App.notifyLocalDataChanged();
        await _finishLocalCoverDelete(item, target.originalPath);
        return null;
      }
      final deleteError = await deleteDirectory();
      if (deleteError != null) {
        return deleteError;
      }
      if (_isServerMode) {
        LocalServerRuntime.instance.markResourceStateDirty();
      }
      App.notifyLocalDataChanged();
      await _finishLocalCoverDelete(item, target.originalPath);
      return null;
    } finally {
      await release();
    }
  }

  Future<Future<void> Function()> _preserveLocalCoverBeforeDelete(
      DownloadedItem item, String workPath) async {
    // 07 诊断 §7 第 5 条要求的耗时分解：封面保留阶段。
    return _timeDeleteStage(
      'preserveBeforeDelete',
      item.id,
      () async {
        final identity =
            downloadedCoverIdentity(item) ?? localCoverIdentityForPath(workPath);
        final coverPath = item is LocalLibraryComicItem
            ? await LocalLibraryManager().resolveCoverPathForItem(item)
            : item.localCoverPath;
        return CoverCache.instance
            .preserveBeforeDelete(identity, coverPath: coverPath ?? '');
      },
    );
  }

  Future<void> _finishLocalCoverDelete(
      DownloadedItem item, String workPath) async {
    final identity =
        downloadedCoverIdentity(item) ?? localCoverIdentityForAlias(workPath);
    if (identity != null) await removeLocalCoverSource(identity, workPath);
    forgetLocalCoverLocation(workPath);
    // 07 诊断 §7 第 5 条要求的耗时分解：全下载根扫描（每删一本一次的金额项）。
    await _synchronizeCoverOwnersTimed(item.id);
  }

  Future<void> permanentlyDeleteTrashItem(String recordId) async {
    if (_isServerTrashRecordId(recordId)) {
      await LocalServerRuntime.instance.purgeTrashItem(recordId);
      return;
    }
    final storedRecord = await LocalTrashStore.instance.find(recordId);
    if (storedRecord != null && storedRecord.state == localTrashStateTrashed) {
      final record = TrashItemRecord.fromLocalStore(storedRecord);
      _ensurePixivMergeAllowsTrashPaths('永久删除回收站条目', [
        record.originalPath,
        record.trashedPath,
        record.sourceDbPath,
      ]);
      final release = await _preserveTrashCoverBeforeDelete(record);
      try {
        if (record.trashedPath.isNotEmpty) {
          final dir = Directory(record.trashedPath);
          final dirState = await _resolveLocalPathState(dir);
          if (dirState == _LocalPathState.permissionDenied) {
            throw StateError(deleteFailurePermissionDenied);
          }
          if (dirState == _LocalPathState.exists) {
            final mustUsePrivileged =
                await _shouldForcePrivilegedIo(record.trashedPath);
            if (!mustUsePrivileged && dir.existsSync()) {
              await dir.delete(recursive: true);
            } else {
              final mode = await _resolvePrivilegedWriteModeForOperation();
              if (mode == null) {
                throw StateError(deleteFailurePermissionDenied);
              }
              await _privilegedDeletePath(record.trashedPath, mode: mode);
            }
          }
        }
        if (record.sourceDbPath.trim().isNotEmpty ||
            record.sourceDbId.trim().isNotEmpty) {
          await LocalTrashStore.instance.markPurged(recordId);
        } else {
          await LocalTrashStore.instance.delete(recordId);
        }
        await _finishTrashCoverDelete(record);
        if (_isServerMode) {
          LocalServerRuntime.instance.markResourceStateDirty();
        }
        App.notifyLocalDataChanged();
        return;
      } finally {
        await release();
      }
    }
    await ensureLoaded();
    final record = _items.cast<TrashItemRecord?>().firstWhere(
          (item) => item?.id == recordId,
          orElse: () => null,
        );
    if (record == null) {
      return;
    }
    _ensurePixivMergeAllowsTrashPaths('永久删除回收站条目', [
      record.originalPath,
      record.trashedPath,
      record.sourceDbPath,
    ]);
    final release = await _preserveTrashCoverBeforeDelete(record);
    try {
      if (record.trashedPath.isNotEmpty) {
        final dir = Directory(record.trashedPath);
        final dirState = await _resolveLocalPathState(dir);
        if (dirState == _LocalPathState.permissionDenied) {
          throw StateError(deleteFailurePermissionDenied);
        }
        if (dirState == _LocalPathState.exists) {
          final mustUsePrivileged =
              await _shouldForcePrivilegedIo(record.trashedPath);
          if (!mustUsePrivileged && dir.existsSync()) {
            await dir.delete(recursive: true);
          } else {
            final mode = await _resolvePrivilegedWriteModeForOperation();
            if (mode == null) {
              throw StateError(deleteFailurePermissionDenied);
            }
            await _privilegedDeletePath(record.trashedPath, mode: mode);
          }
        }
      }
      _items.removeWhere((item) => item.id == recordId);
      await _save();
      await _finishTrashCoverDelete(record);
      if (_isServerMode) {
        LocalServerRuntime.instance.markResourceStateDirty();
      }
      App.notifyLocalDataChanged();
    } finally {
      await release();
    }
  }

  Future<Future<void> Function()> _preserveTrashCoverBeforeDelete(
      TrashItemRecord record) async {
    final item = parseDownloadedItemRecordJson(
        record.sourceDbId.isEmpty ? record.itemId : record.sourceDbId,
        record.snapshotJson,
        directory: record.sourceDirectory);
    final identity = (item == null ? null : downloadedCoverIdentity(item)) ??
        localCoverIdentityForAlias(record.itemId) ??
        localCoverIdentityForPath(record.trashedPath.isEmpty
            ? record.originalPath
            : record.trashedPath);
    // 07 诊断 §7 第 5 条要求的耗时分解：回收站永久删除的封面保留阶段。
    return _timeDeleteStage<Future<void> Function()>(
      'preserveBeforeDelete',
      record.itemId,
      () async {
        try {
          return await CoverCache.instance.preserveBeforeDelete(identity,
              coverPath: resolveLocalTrashCoverPath(
                  trashedPath: record.trashedPath,
                  coverRelativePath: record.coverRelativePath,
                  cover: record.cover));
        } catch (_) {
          throw StateError(deleteFailureMessage(deleteFailureCoverPreservation));
        }
      },
    );
  }

  Future<void> _finishTrashCoverDelete(TrashItemRecord record) async {
    final item = parseDownloadedItemRecordJson(
        record.sourceDbId.isEmpty ? record.itemId : record.sourceDbId,
        record.snapshotJson,
        directory: record.sourceDirectory);
    final identity = (item == null ? null : downloadedCoverIdentity(item)) ??
        localCoverIdentityForAlias(record.itemId);
    if (identity != null && record.trashedPath.isNotEmpty) {
      await removeLocalCoverSource(identity, record.trashedPath);
    }
    if (record.trashedPath.isNotEmpty) {
      forgetLocalCoverLocation(record.trashedPath);
    }
    // 07 诊断 §7 第 5 条要求的耗时分解：回收站封面属主同步。
    await _synchronizeTrashCoverOwnersTimed(record.itemId);
  }

  /// 07号计划"更新信息"写回入口：更新 [sourceDbPath] 对应 download.db 里
  /// 某一行的 title/subtitle/json 三列，不改动 time/directory/size（这三者
  /// 在本地"信息"区有独立于在线数据的语义——下载时间/本地文件页数/本地记录标识，
  /// 不应被在线覆盖流程改写）。
  ///
  /// 复用既有的 [_mutateSourceDbFile]（含 root/Shizuku 特权IO fallback），
  /// 不重复实现一套数据库写入基础设施——评估过直接把 [_mutateSourceDbFile]
  /// 整体提升为公开方法的成本：它依赖大量 trash 场景私有辅助
  /// （_isPermissionDenied/_resolvePrivilegedWriteModeForOperation/
  /// _privilegedReadFileBytes/_privilegedWriteFileBytes/_joinTrashPath等），
  /// 这些私有函数分散在 trash.dart/trash_io.dart 多个 part 文件里，把它们
  /// 一并公开化会扩大 TrashManager 的公开面且与 trash 场景语义混淆，故只新增
  /// 这一个职责单一的公开方法作为最小对外入口，内部仍走同一套私有实现。
  ///
  /// 返回 true 表示确认目标行存在且写入成功；false 表示数据库文件不存在、
  /// 目标行不存在，或写入过程失败（详见 [_mutateSourceDbFile] 的异常语义，
  /// 该方法本身不吞异常，调用方需自行 catch）。
  Future<bool> updateSourceDbRowMetadata({
    required String sourceDbPath,
    required String sourceDbId,
    required String newTitle,
    required String newSubtitle,
    required String newJson,
  }) async {
    final dbPath = sourceDbPath.trim();
    final dbId = sourceDbId.trim();
    if (dbPath.isEmpty || dbId.isEmpty) {
      return false;
    }
    _ensurePixivMergeAllowsTrashPaths('更新来源下载记录元数据', [dbPath]);
    var rowFound = false;
    final ok = await _mutateSourceDbFile(
      dbPath,
      mutate: (db) async {
        final existing = db.select(
          'select 1 from download where id = ? limit 1',
          [dbId],
        );
        if (existing.isEmpty) {
          return;
        }
        rowFound = true;
        db.execute(
          'update download set title = ?, subtitle = ?, json = ? where id = ?',
          [newTitle, newSubtitle, newJson, dbId],
        );
      },
    );
    return ok && rowFound;
  }

  /// [perfItemId] 只用于把本阶段耗时与同一次删除的其它阶段关联起来，
  /// 不影响任何行为。
  Future<bool> _removeSourceDbRecord(
    _LocalDeleteTarget target, {
    String perfItemId = '',
  }) async {
    final sourceDbPath = target.sourceDbPath?.trim() ?? '';
    final sourceDbId = target.sourceDbId?.trim().isNotEmpty == true
        ? target.sourceDbId!.trim()
        : target.downloadDbId?.trim() ?? '';
    final sourceDirectory = target.sourceDirectory?.trim() ?? '';
    if (sourceDbPath.isEmpty ||
        (sourceDbId.isEmpty && sourceDirectory.isEmpty)) {
      return false;
    }
    _ensurePixivMergeAllowsTrashPaths('删除来源下载记录', [sourceDbPath]);
    // 07 诊断 §7 第 5 条要求的耗时分解：整库读写（_mutateSourceDbFile 整体）。
    return _timeDeleteStage<bool>(
      'sourceDbMutate',
      perfItemId,
      () => _mutateSourceDbFile(
        sourceDbPath,
        skipIfMissing: true,
        perfItemId: perfItemId,
        mutate: (db) async {
          if (sourceDbId.isNotEmpty &&
              db.select(
                'select 1 from download where id = ? limit 1',
                [sourceDbId],
              ).isNotEmpty) {
            db.execute('delete from download where id = ?', [sourceDbId]);
            return;
          }
          if (sourceDirectory.isNotEmpty) {
            db.execute('delete from download where directory = ?', [
              sourceDirectory,
            ]);
          }
        },
      ),
    );
  }

  /// 快路径的存在性判断：异常一律当作"不存在"，交给 fallback 决定语义
  /// （`skipIfMissing` / `createIfMissing` / 特权读都由下面那段原有分支处理）。
  bool _sourceDbExistsForFastPath(File file) {
    try {
      return file.existsSync();
    } catch (_) {
      return false;
    }
  }

  /// 能否对 [file] 直接原地读写。
  ///
  /// 用 `FileMode.append` 打开后立刻关闭：append 模式**不截断**已有内容，且
  /// 关闭前不写任何字节，所以这是一次纯粹的「可写性探测」。任何异常
  /// （权限拒绝、只读挂载、文件被独占）都返回 false，由调用方回落到临时文件
  /// 方案——fallback 本身对权限拒绝 / 特权 IO 有自己的处理。
  bool _canOpenSourceDbInPlace(File file) {
    RandomAccessFile? handle;
    try {
      handle = file.openSync(mode: FileMode.append);
      return true;
    } catch (_) {
      return false;
    } finally {
      try {
        handle?.closeSync();
      } catch (_) {}
    }
  }

  /// 原地事务快路径（N4）。
  ///
  /// 返回 `true` 表示事务已 COMMIT；返回 `null` 表示**没有提交**，调用方必须
  /// 回落到原有的「整库读 → 临时文件改 → 整库写回」方案（不在这里抛错，避免
  /// 把「快路径没走成」升级成删除失败）。
  ///
  /// 为什么原地事务是安全的：
  /// 1. SQLite 自身保证「一次事务要么整体生效、要么整体不生效」。写入过程中
  ///    进程被杀 / 应用崩溃时，下次打开会依据 rollback journal（或 WAL）自动
  ///    回滚到事务前状态，不会留下半删除的 download.db。这比原来「把 552KB
  ///    在内存里改完再整文件覆盖」更强——整文件覆盖一旦中断就是截断/半新半旧。
  /// 2. 原来那条路径绕开了 SQLite 的锁与缓存：应用里 `DownloadManager` 一直
  ///    开着同一个 download.db 的连接，整文件覆盖会让它看到与自身缓存不一致的
  ///    内容；原地事务走的是同一套锁协议，另一连接最多读到旧快照，不会读到
  ///    撕裂的文件。
  /// 3. `BEGIN IMMEDIATE` 先取写锁再执行 mutate，避免「先读后写」时才发现
  ///    拿不到锁、白跑一遍 mutate。
  Future<bool?> _tryMutateSourceDbInPlace(
    String sourceDbPath, {
    required Future<void> Function(Database db) mutate,
  }) async {
    Database? db;
    var inTransaction = false;
    try {
      db = sqlite3.open(sourceDbPath);
      db.execute('PRAGMA busy_timeout = 3000');
      db.execute('BEGIN IMMEDIATE');
      inTransaction = true;
      // 与 fallback 里完全相同的建表语句：源库可能是刚被创建的空库，
      // 或缺 download 表的历史库，两条路径必须能处理同一种输入。
      db.execute('''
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
      await mutate(db);
      db.execute('COMMIT');
      inTransaction = false;
      return true;
    } catch (_) {
      if (inTransaction) {
        try {
          db?.execute('ROLLBACK');
        } catch (_) {}
      }
      return null;
    } finally {
      db?.dispose();
    }
  }

  Future<bool> _mutateSourceDbFile(
    String sourceDbPath, {
    required Future<void> Function(Database db) mutate,
    bool createIfMissing = false,
    bool skipIfMissing = false,
    String perfItemId = '',
  }) async {
    _ensurePixivMergeAllowsTrashPaths('写入来源下载库', [sourceDbPath]);
    final file = File(sourceDbPath);

    // ---- N4 快路径：源库可原地读写时走单事务，避免每删一本读写整库 3 次 ----
    //
    // 不走快路径的情况（逐条都回落到下面的原有实现，行为与改造前一致）：
    // 1. `_shouldForcePrivilegedIo` 为真——路径落在别的应用沙箱
    //    (/Android/data/<其它包>)，Dart IO 必然失败，只能由 root/Shizuku 代写；
    // 2. 快照探测 `_canOpenSourceDbInPlace` 失败——文件不存在、权限拒绝、
    //    只读挂载、被其它进程独占；
    // 3. 原地事务本身失败（打开失败、SQLITE_BUSY、mutate 抛错）——
    //    `_tryMutateSourceDbInPlace` 已 ROLLBACK，这里继续走临时文件方案。
    //
    // 文件不存在时不进快路径：`FileMode.append` 探测会顺手创建空文件，而
    // `skipIfMissing` / `createIfMissing` 的语义要求"不存在"这件事在这里被
    // 原样交给下面那段判断（skip → true，不 create → false，create → 建库）。
    if (!await _shouldForcePrivilegedIo(sourceDbPath) &&
        _sourceDbExistsForFastPath(file)) {
      if (_canOpenSourceDbInPlace(file)) {
        final fastWatch = Stopwatch()..start();
        final fastResult =
            await _tryMutateSourceDbInPlace(sourceDbPath, mutate: mutate);
        if (fastResult != null) {
          if (perfItemId.isNotEmpty) {
            _logDeletePerf(
              'sourceDbMutateInPlace',
              fastWatch.elapsedMilliseconds,
              perfItemId,
            );
          }
          return fastResult;
        }
        if (perfItemId.isNotEmpty) {
          _logDeletePerf(
            'sourceDbMutateInPlaceFallback',
            fastWatch.elapsedMilliseconds,
            perfItemId,
          );
        }
      }
    }

    Uint8List? sourceBytes;
    var exists = false;
    var needsPrivilegedRead = false;
    _PrivilegedWriteMode? mode;
    try {
      exists = await file.exists();
      if (exists) {
        try {
          sourceBytes = await file.readAsBytes();
        } on FileSystemException catch (e) {
          if (!_isPermissionDenied(e)) {
            rethrow;
          }
          needsPrivilegedRead = true;
        }
      }
    } on FileSystemException catch (e) {
      if (!_isPermissionDenied(e)) {
        rethrow;
      }
      needsPrivilegedRead = true;
    }

    if (App.isAndroid && (needsPrivilegedRead || !exists)) {
      mode = await _resolvePrivilegedWriteModeForOperation();
      if (mode != null) {
        final privilegedExists = await _privilegedPathExists(
          sourceDbPath,
          mode: mode,
        );
        if (privilegedExists) {
          exists = true;
          sourceBytes =
              await _privilegedReadFileBytes(sourceDbPath, mode: mode);
          if (sourceBytes == null) {
            throw StateError(deleteFailurePermissionDenied);
          }
        } else {
          exists = false;
        }
      }
    }

    if (exists && sourceBytes == null) {
      if (mode == null && App.isAndroid) {
        mode = await _resolvePrivilegedWriteModeForOperation();
      }
      if (mode != null) {
        sourceBytes = await _privilegedReadFileBytes(sourceDbPath, mode: mode);
      }
      if (sourceBytes == null) {
        throw StateError(deleteFailurePermissionDenied);
      }
    }

    if (!exists) {
      if (skipIfMissing) {
        return true;
      }
      if (!createIfMissing) {
        return false;
      }
    }

    final tempRoot =
        Directory(_joinTrashPath(App.dataPath, 'trash_db_mutation'));
    tempRoot.createSync(recursive: true);
    final tempFile = File(
      _joinTrashPath(
        tempRoot.path,
        'download_${DateTime.now().microsecondsSinceEpoch}.db',
      ),
    );

    try {
      if (sourceBytes != null && sourceBytes.isNotEmpty) {
        await tempFile.writeAsBytes(sourceBytes, flush: true);
      }
      final db = sqlite3.open(tempFile.path);
      try {
        db.execute('''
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
        await mutate(db);
      } finally {
        db.dispose();
      }
      final nextBytes = await tempFile.readAsBytes();
      final mustUsePrivileged = await _shouldForcePrivilegedIo(sourceDbPath);
      if (mustUsePrivileged) {
        final mode = await _resolvePrivilegedWriteModeForOperation();
        if (mode == null) {
          throw StateError(deleteFailurePermissionDenied);
        }
        await _privilegedWriteFileBytes(sourceDbPath, nextBytes, mode: mode);
        return true;
      }
      try {
        file.parent.createSync(recursive: true);
        await file.writeAsBytes(nextBytes, flush: true);
      } on FileSystemException catch (e) {
        if (!_isPermissionDenied(e)) {
          rethrow;
        }
        final mode = await _resolvePrivilegedWriteModeForOperation();
        if (mode == null) {
          throw StateError(deleteFailurePermissionDenied);
        }
        await _privilegedWriteFileBytes(sourceDbPath, nextBytes, mode: mode);
      }
      return true;
    } finally {
      if (tempFile.existsSync()) {
        try {
          tempFile.deleteSync();
        } catch (_) {}
      }
    }
  }

  Future<_TrashSnapshotPayload> _buildLocalTrashSnapshot(
    DownloadedItem item,
    _LocalDeleteTarget target,
  ) async {
    final sourceRowJson = target.sourceRowJson?.trim() ?? '';
    final sourceDbId = target.sourceDbId?.trim() ?? '';
    if (sourceRowJson.isNotEmpty && sourceDbId.isNotEmpty) {
      return _TrashSnapshotPayload(
        itemId: sourceDbId,
        snapshotJson: sourceRowJson,
      );
    }
    if (item is! LocalLibraryComicItem && target.downloadDbId != null) {
      final manager = DownloadManager();
      await manager.init();
      final original = await manager.getComicOrNull(target.downloadDbId!);
      if (original != null) {
        return _TrashSnapshotPayload(
          itemId: original.id,
          snapshotJson: jsonEncode(original.toJson()),
        );
      }
    }
    return _TrashSnapshotPayload(
      itemId: target.restoreItemId,
      snapshotJson: jsonEncode(item.toJson()),
    );
  }

  TrashItemRecord _buildLocalTrashRecord({
    required String id,
    required DownloadedItem item,
    required _TrashSnapshotPayload snapshot,
    required String originalPath,
    required String trashedPath,
    required DateTime deletedAt,
    required int sizeBytes,
    required String sourceDbPath,
    required String sourceDbId,
    required String sourceDirectory,
    required int sourceDbRowId,
    required int sourceDbTimeMillis,
    required bool sourceDbRecordRemoved,
    String? coverPathOverride,
    String? coverRelativePathOverride,
  }) {
    final coverPath = coverPathOverride ??
        resolveLocalComicCoverPath(
          item,
          legacyTargets: [
            snapshot.itemId,
            sourceDbId,
            sourceDirectory,
            originalPath,
          ],
        ).trim();
    final coverRelativePath = coverRelativePathOverride ??
        (coverPath.isEmpty
            ? ''
            : _relativeTrashPathIfInside(originalPath, coverPath));
    return TrashItemRecord(
      id: id,
      scope: TrashItemScope.local,
      // 与读取侧的 `_inferTrashItemKind` 保持同一口径：
      // 库内算图集 **或** 来源属于插画类（Pixiv）→ 落「图集」档。
      itemKind: (item is LocalLibraryComicItem && item.isAlbum) ||
              trashItemIsAlbumForSource(item.sourceDisplayName)
          ? TrashItemKind.album
          : TrashItemKind.comic,
      itemId: snapshot.itemId,
      title: item.name,
      subtitle: item.subTitle,
      cover: coverPath,
      coverRelativePath: coverRelativePath,
      sourceLabel: item.sourceDisplayName,
      originalPath: originalPath,
      trashedPath: trashedPath,
      deletedAt: deletedAt,
      sizeBytes: sizeBytes,
      snapshotJson: snapshot.snapshotJson,
      remotePath: '',
      detailUrl: '',
      rootId: '',
      sourceDbPath: sourceDbPath,
      sourceDbId: sourceDbId,
      sourceDirectory: sourceDirectory,
      sourceDbRowId: sourceDbRowId,
      sourceDbTimeMillis: sourceDbTimeMillis,
      sourceDbRecordRemoved: sourceDbRecordRemoved,
    );
  }

  int _estimateItemSizeBytes(DownloadedItem item) {
    final sizeMb = item.comicSize;
    if (sizeMb == null || !sizeMb.isFinite || sizeMb <= 0) {
      return 0;
    }
    return (sizeMb * 1024 * 1024).round();
  }

  Future<_LocalDeleteTarget?> _resolveLocalDeleteTarget(
      DownloadedItem item) async {
    if (item is LocalLibraryComicItem) {
      final path = item.fileSystemPath?.trim() ?? '';
      if (path.isEmpty) {
        return null;
      }
      return _LocalDeleteTarget(
        originalPath: path,
        downloadDbId:
            item.isManagedDownloadItem ? item.originalId.trim() : null,
        restoreItemId:
            item.isManagedDownloadItem ? item.originalId.trim() : item.id,
        sourceDbPath: item.sourceDbPath?.trim(),
        sourceDbId: item.sourceDbId?.trim().isNotEmpty == true
            ? item.sourceDbId!.trim()
            : (item.isManagedDownloadItem ? item.originalId.trim() : null),
        sourceDirectory: item.sourceDirectory?.trim().isNotEmpty == true
            ? item.sourceDirectory!.trim()
            : _basenameTrashPath(path),
        sourceDbRowId: item.sourceDbRowId,
        sourceRowJson: item.sourceRowJson,
        sourceDbTimeMillis: item.sourceRowTimeMillis,
      );
    }

    final manager = DownloadManager();
    await manager.init();
    final directory = manager.getDirectory(item.id).trim();
    if (directory.isEmpty || (manager.path?.trim().isEmpty ?? true)) {
      return null;
    }
    final dbPath =
        manager.dbFilePath ?? _joinTrashPath(manager.path!, 'download.db');
    return _LocalDeleteTarget(
      originalPath: _joinTrashPath(manager.path!, directory),
      downloadDbId: item.id,
      restoreItemId: item.id,
      sourceDbPath: dbPath,
      sourceDbId: item.id,
      sourceDirectory: directory,
      sourceDbRowId: manager.rowIdFor(item.id),
      sourceRowJson: jsonEncode(item.toJson()),
      sourceDbTimeMillis: item.time?.millisecondsSinceEpoch,
    );
  }

  bool _isServerTrashRecordId(String recordId) =>
      recordId.trim().startsWith('srvtrash_');
}
