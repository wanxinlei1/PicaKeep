part of 'local_library.dart';

/// 迁移残留名判定（078 §P0-3）。
///
/// 迁移会留下三类**非作品**名字，扫描器不能把它们列成作品：
/// 1. `*.__picakeep_partial__` —— M1/M4 的复制暂存（半成品，不是完整副本）；
///    以及超长名字用的短暂存 `.pk_partial_<8位哈希>`（同一条 `isMigrationPartialName`
///    口径；T5 搬一条的 copy 路径也会用这两个暂存名，遗漏短前缀会让复制窗口里
///    的暂存目录在无库的目录回退模式下被列成作品）；
/// 2. `*.conflict_<13 位毫秒>[_N]` —— M1/M4 的冲突隔离副本（用户旧内容，
///    但要由用户自己判断，不自动删也不当成作品）；
/// 3. `*.pixiv_pending_<uuid>` —— M2 的临时目录（`'$to.pixiv_pending_<uuid>'`）。
///
/// ## 为什么必须精确
///
/// 放宽成"含 conflict_"会误伤用户自己起的名字（`我的漫画.conflict_2` 这种）。
/// 冲突名只认 **13 位毫秒**（`millisecondsSinceEpoch`）+ 可选 `_N`；
/// `pixiv_pending` 只认标准 8-4-4-4-12 十六进制 UUID。代价是"作品名恰好是
/// 13 位毫秒 conflict"会被隐藏 —— 极低概率取舍，回写已注明（078 R-P0-3a）。
///
/// ⚠️ 若 M2 将来改临时名格式，必须同步这里的正则（078 R-P0-3d）。
final RegExp _conflictArtifactPattern = RegExp(r'\.conflict_\d{13}(?:_\d+)?$');
final RegExp _pixivPendingArtifactPattern =
    RegExp(r'\.pixiv_pending_[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-'
        r'[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

bool _isMigrationArtifactName(String name) =>
    name.endsWith(kDownloadMigrationPartialSuffix) ||
    name.startsWith(kDownloadMigrationShortPartialPrefix) ||
    _conflictArtifactPattern.hasMatch(name) ||
    _pixivPendingArtifactPattern.hasMatch(name);

/// 写回后的下载行（json 带 `sourceKey` + `comicId`）→ 收藏侧「写回身份」别名。
///
/// venera 暂存行主键是 `venera_<sha1>`、匹配写回不改 `id`，收藏侧的候选下载 id
/// 都是真实下载 id 形态，故命中不了。把 [favoriteDownloadWritebackKey] 生成的
/// 关联键挂进 `aliases`，`findCachedByCandidates` 即可命中（89 §14.17）。
/// 写回前 `sourceKey=venera_import` / `comicId` 为空 → 不生成；非 venera 行也
/// 可能命中（同一键语义对所有「json 带 sourceKey+comicId」的下载行成立）。
List<String> _favoriteWritebackAliases(DownloadedItem item) {
  final json = item.toJson();
  final sourceKey = json['sourceKey']?.toString().trim() ?? '';
  final comicId = json['comicId']?.toString().trim() ?? '';
  if (sourceKey.isEmpty || comicId.isEmpty) return const <String>[];
  final key = favoriteDownloadWritebackKey(sourceKey, comicId);
  return key.isEmpty ? const <String>[] : <String>[key];
}

extension LocalLibraryScan on LocalLibraryManager {
  Future<void> _refreshInternal() async {
    final gate = PixivLibraryMergeGate.instance;
    if (!gate.isGuardInstalled) {
      await _refreshInternalNow();
      return;
    }
    final barrier = PixivLibraryMergeBarrier.instance;
    final full = await barrier.runShared<bool>(() async {
      await _refreshInternalNow();
      return true;
    });
    if (full == true) return;
    // 合并 pending 且无活跃 writer：只扫描未被合并的其它来源；源/目标根由
    // `_buildSources` 过滤。若有 writer 再次进入会等待其完成，不发布半结果。
    await barrier.runShared<bool>(() async {
      await _refreshInternalNow();
      return true;
    }, skipIfMergePending: false);
  }

  Future<void> _refreshInternalNow() async {
    _loaded = false;
    _items.clear();
    _storageEntries.clear();
    _idIndex.clear();
    _aliasIndex.clear();
    _coverCandidateIndex.clear();

    // ⚠️ **不要在这里清"无封面"标记**。`clearAllNoCoverSentinels` 要读每个源的
    // 缓存文件（真实 IO），而 `_refreshInternal` 处在 widget 测试的路径上 ——
    // 一加 IO，`pumpAndSettle` 就永不收敛（实测：`local_library_page_view_scope_test`
    // 等 10 条用例全部 `pumpAndSettle timed out`）。这与交接文档里
    // "testWidgets 里跑真实文件 IO 会挂死"是同一个坑。
    //
    // 需要清标记的场合在**调用侧**显式做：目前是"Pixiv 内容归位"完成后
    //（`download_settings.dart`），那里不在测试路径上。

    final sources = await _buildSources();
    for (final source in sources) {
      final sourceExists = await _directoryExists(source.path);
      if (!sourceExists) {
        continue;
      }
      final looksLikeDownload = source.isManagedDownload ||
          await _isDownloadDirectoryAsync(source.path);
      if (looksLikeDownload) {
        await _scanDownloadSource(source);
      } else {
        await _scanAlbumSource(source);
      }
    }

    _loaded = true;
    await _autoUnlockEncryptedArchives();
    _queueChangedCovers(_items);
  }

  Future<List<LocalLibraryComicItem>> getAll() async {
    await ensureLoaded();
    final items = List<LocalLibraryComicItem>.from(_items);
    _sortItems(items, localLibraryListSort);
    return items;
  }

  Future<List<LocalLibraryComicItem>> _loadManagedDownloadsInternal() async {
    final items = <LocalLibraryComicItem>[];
    final sources = await _buildSources();
    for (final source in sources.where((source) => source.isManagedDownload)) {
      if (!await _directoryExists(source.path)) {
        continue;
      }
      final trustStorageFromDatabase =
          await _shouldUsePrivilegedFallbackForDirectory(source.path);
      items.addAll(await _loadManagedDownloadSourceMetadata(
        source,
        trustStorageFromDatabase: trustStorageFromDatabase,
      ));
    }
    _sortItems(items, localLibraryListSort);
    return items;
  }

  Future<int> rescan() async {
    final gate = PixivLibraryMergeGate.instance;
    var count = 0;
    if (!gate.isGuardInstalled) {
      count = await _rescanNow();
    } else {
      final barrier = PixivLibraryMergeBarrier.instance;
      final full = await barrier.runShared<int>(_rescanNow);
      if (full != null) {
        count = full;
      } else {
        count = await barrier.runShared<int>(_rescanNow,
                skipIfMergePending: false) ??
            0;
      }
    }
    await refresh();
    return count;
  }

  Future<int> _rescanNow() async {
    final sources = await _buildSources();
    var count = 0;
    for (final source in sources) {
      // 已进入 barrier reader 的扫描必须正常收尾（writer 等待 reader 退出）；
      // 合并 pending 时新扫描的 `_buildSources` 已过滤掉被保护的根。
      if (!_pixivMergeAllowsInFlightReader(source.path)) continue;
      final sourceLooksLikeDownload = source.isManagedDownload ||
          await _isDownloadDirectoryAsync(source.path);
      if (!sourceLooksLikeDownload) {
        continue;
      }
      if (!await _directoryExists(source.path)) {
        if (!source.isManagedDownload) {
          continue;
        }
        if (await _shouldUsePrivilegedFallbackForDirectory(source.path)) {
          continue;
        }
        try {
          Directory(source.path).createSync(recursive: true);
        } catch (_) {}
        if (!await _directoryExists(source.path)) {
          continue;
        }
      }
      if (Directory(source.path).existsSync()) {
        count += await _rescanManagedDownloadSourceInBackground(source.path);
      }
    }
    return count;
  }

  Future<List<LocalLibrarySource>> _buildSources(
      {bool includeAllConfigured = false}) async {
    final sources = <LocalLibrarySource>[];
    final currentPath = await resolveCurrentDownloadPath();
    final originalPath = configuredOriginalDownloadPath;

    // 078 §P0-4：`cleaning` 阶段旧根正在被删除，扫描不能再去读它。
    //
    // 为什么只守这一处：`roots`/`redirects` 已经后移到 `cleaned` 才切换，
    // 所以 `cleaning` 期间 `effectivePixivDownloadRoot()` 仍解析到旧根；
    // 若此时 refresh，就会把正在被逐个删除的目录当成作品源（列一半、报一半，
    // 还会因为读到不存在的文件反复重试）。这里只跳过**扫描**，不改
    // `effectivePixivDownloadRoot()`（那会提前切写路径，076 §15 R1 的风险）。
    final pendingRootMove =
        hasPendingPixivRootMove ? pendingPixivRootMove : null;
    final cleaningFrom =
        pendingRootMove != null && pendingRootMove.stage == 'cleaning'
            ? pendingRootMove.from
            : null;

    // Pixiv 专属下载目录（`settings[146]`）作为**第二个"本应用下载"源**接入。
    //
    // 为什么单独成源、而不是并进 `currentPath`：`resolveCurrentDownloadPath()` 是
    // **单值**语义，被多处当作"主下载根"使用，改成集合会波及很广；而"原应用下载目录"
    // 已经给出了对称的先例 —— 多个根 = 多个源，各自有 id 与标题。
    //
    // 复用 `currentDownload` 类型而非新增枚举值：这样列表渲染、打开详情、删除、
    // 回收站等既有链路全部直接可用，不必逐个补 case。
    //
    // 只在"本应用下载目录参与"的模式下添加：`managedDataSourceModeOriginalOnly`
    // 表示用户只要原应用目录，而 Pixiv 的下载属于本应用，此时不该出现。
    Future<void> addPixivSourceIfConfigured() async {
      for (final folder in await readPixivFolders(
          pixivLibraryRoots(effectivePixivDownloadRoot()))) {
        if (folder.path == currentPath || folder.path == originalPath) continue;
        sources.add(LocalLibrarySource(
          id: folder.libraryId.isEmpty ? 'pixiv_download' : folder.sourceId,
          title: folder.name,
          path: folder.path,
          kind: LocalLibrarySourceKind.currentDownload,
        ));
      }
    }

    // venera 导入暂存区（SharedPreferences `venera_import_staging_root`）作为
    // 又一个"本应用下载"源接入。
    //
    // 为什么需要它：venera 导入采用「原路径暂存、新目录为最终归宿」的设计，
    // 暂存区里的 download.db 记录只有被当作受管源扫描，才会出现在已下载页，
    // 「-缺」后缀与「未覆盖排除」两条逻辑才有数据可判。
    //
    // 与 Pixiv 源同构：复用 `currentDownload` kind 让列表渲染、打开详情、删除、
    // 回收站等既有链路直接可用，不必逐个补 case。
    Future<void> addVeneraStagingSourceIfConfigured() async {
      final stagingRoot = await readVeneraStagingRoot();
      if (stagingRoot == null) return;
      // 与其它根重合时不重复加源：同一目录挂两遍会让列表出现重复条目。
      if (stagingRoot == currentPath || stagingRoot == originalPath) return;
      if (!await _directoryExists(stagingRoot)) return;
      sources.add(LocalLibrarySource(
        id: 'venera_staging',
        title: 'venera 导入暂存区',
        path: stagingRoot,
        kind: LocalLibrarySourceKind.currentDownload,
      ));
    }

    switch (includeAllConfigured
        ? managedDataSourceModeCurrentAndOriginal
        : normalizeManagedDataSourceMode(managedDataSourceMode)) {
      case managedDataSourceModeCurrentAndOriginal:
        sources.add(
          LocalLibrarySource(
            id: 'current_download',
            title: '本应用下载目录',
            path: currentPath,
            kind: LocalLibrarySourceKind.currentDownload,
          ),
        );
        await addPixivSourceIfConfigured();
        await addVeneraStagingSourceIfConfigured();
        if (originalPath != null && originalPath != currentPath) {
          sources.add(
            LocalLibrarySource(
              id: 'original_download',
              title: '原应用下载目录',
              path: originalPath,
              kind: LocalLibrarySourceKind.originalDownload,
            ),
          );
        }
        break;
      case managedDataSourceModeOriginalOnly:
        if (originalPath != null && originalPath.isNotEmpty) {
          sources.add(
            LocalLibrarySource(
              id: 'original_download',
              title: '原应用下载目录',
              path: originalPath,
              kind: LocalLibrarySourceKind.originalDownload,
            ),
          );
        }
        break;
      case managedDataSourceModeCurrentOnly:
      default:
        sources.add(
          LocalLibrarySource(
            id: 'current_download',
            title: '本应用下载目录',
            path: currentPath,
            kind: LocalLibrarySourceKind.currentDownload,
          ),
        );
        await addPixivSourceIfConfigured();
        await addVeneraStagingSourceIfConfigured();
        break;
    }

    if (includeAllConfigured) {
      final defaultPath = await defaultDownloadRoot();
      if (!sources.any((source) => p.equals(source.path, defaultPath)) &&
          await _directoryExists(defaultPath)) {
        sources.add(LocalLibrarySource(
            id: 'default_download',
            title: '默认下载目录',
            path: defaultPath,
            kind: LocalLibrarySourceKind.currentDownload));
      }
    }

    final customPaths = configuredLocalComicPaths;
    final collectionShellModes = decodeLocalCollectionShellPathMap(
      appdata.settings[localLibraryCollectionShellSettingIndex],
    );
    for (int i = 0; i < customPaths.length; i++) {
      final path = customPaths[i].trim();
      if (path.isEmpty) {
        continue;
      }
      final key = normalizeLocalCollectionShellPathKey(path);
      sources.add(
        LocalLibrarySource(
          id: 'custom_path_$i',
          title: _basename(path),
          path: path,
          kind: LocalLibrarySourceKind.customPath,
          collectionShellEnabled:
              key.isNotEmpty && collectionShellModes[key] == true,
        ),
      );
    }

    // 078 §P0-4：`cleaning` 阶段把旧根从源列表里摘掉。
    //
    // 这里用**最后统一 removeWhere** 而不是只挡 `addPixivSourceIfConfigured`：
    // 旧根可能同时是 `settings[22]` 的当前下载根（`currentPath`），也可能是
    // 用户自选的 `originalPath`，逐个入口挡必然漏。
    if (cleaningFrom != null) {
      sources.removeWhere((source) => p.equals(source.path, cleaningFrom));
    }

    // 合并 pending（含 stopped/失败）时源/目标根退出扫描来源；其它来源照常。
    if (PixivLibraryMergeGate.instance.isMergeActive) {
      sources.removeWhere((source) => _pixivMergeProtectsLocalPath(source.path));
    }

    return sources;
  }

  Future<List<LocalLibraryComicItem>> _loadManagedDownloadSourceMetadata(
    LocalLibrarySource source, {
    bool trustStorageFromDatabase = false,
  }) async {
    if (!_pixivMergeAllowsInFlightReader(source.path)) {
      return const <LocalLibraryComicItem>[];
    }
    final dbPath = _joinPath(source.path, 'download.db');
    final dbBytes = await _readFileBytes(dbPath);
    if (dbBytes == null || dbBytes.isEmpty) {
      return _loadDirectoryOnlyDownloadSourceMetadata(source);
    }

    final cache = await _loadSourceCache(source);
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    // ⚠️ 收的是**根下直接子项的名字**（文件与目录都要），不是"目录名"。
    //
    // Pixiv 的打包开关（settings[148]）会把一个作品落成**一个 zip 文件**，
    // download.db 的 `directory` 列里存的就是那个**文件名**。这里只收目录的话，
    // 这类记录会被判成"本地已删除"而从列表里消失 —— 症状是
    // **"下载成功、但任何列表里都看不到"**，不报错、最难排查。
    final sourceChildNames = (await _listDirectoryEntries(source.path))
        .where((entry) => entry.name != _localTrashDirectoryName)
        .map((entry) =>
            Platform.isWindows ? entry.name.toLowerCase() : entry.name)
        .toSet();
    final openDbPath = (await _writeDatabaseSnapshot(source, dbBytes)).path;

    final items = <LocalLibraryComicItem>[];
    try {
      try {
        final rows = await readDownloadSnapshot(openDbPath)
          ..sort((a, b) {
            final score = _downloadRowPriority(
              (b['id'] as String? ?? '').trim(),
              (b['directory'] as String? ?? '').trim(),
            ).compareTo(_downloadRowPriority(
              (a['id'] as String? ?? '').trim(),
              (a['directory'] as String? ?? '').trim(),
            ));
            if (score != 0) {
              return score;
            }
            return ((b['time'] as int?) ?? 0)
                .compareTo((a['time'] as int?) ?? 0);
          });
        final seenDirectories = <String>{};

        var processed = 0;
        for (final row in rows) {
          if (++processed % 32 == 0) await Future<void>.delayed(Duration.zero);
          try {
            final rawId = (row['id'] as String? ?? '').trim();
            final jsonText = row['json'] as String? ?? '{}';
            final timeValue = row['time'] as int? ?? 0;
            final rawDirectory = row['directory'] as String? ?? '';
            // 078 §P0-3：历史 bug 可能把迁移残留写进 db，db 驱动路径同样要滤。
            if (_isMigrationArtifactName(p.basename(rawDirectory))) {
              continue;
            }
            final baseItem = _parseDownloadedItem(
                  rawId,
                  jsonText,
                  DateTime.fromMillisecondsSinceEpoch(timeValue),
                  rawDirectory,
                ) ??
                _downloadedItemFromDbRow(
                  row,
                  DateTime.fromMillisecondsSinceEpoch(timeValue),
                  rawDirectory,
                );
            if (baseItem == null) {
              continue;
            }

            final itemDirectory =
                await _resolveDownloadItemDirectoryFromMetadata(
              source.path,
              rawId,
              rawDirectory,
              baseItem,
              sourceChildNames,
              trustStorageFromDatabase: trustStorageFromDatabase,
            );
            final localItemId = 'local_download::${source.id}::$rawId';
            if (hiddenIndex.matchesManagedDownload(
              itemId: localItemId,
              sourceDbPath: dbPath,
              sourceDbId: rawId,
              sourceDirectory:
                  rawDirectory.isNotEmpty ? rawDirectory : itemDirectory,
              originalPath: itemDirectory,
            )) {
              continue;
            }
            final dedupeKey = itemDirectory.toLowerCase();
            if (!seenDirectories.add(dedupeKey)) {
              continue;
            }

            final localType =
                _effectiveDownloadTypeForLocalItem(baseItem, rawId);
            final eps = baseItem.eps.isNotEmpty
                ? List<String>.from(baseItem.eps)
                : _buildLocalEpisodeNames(baseItem.downloadedEps.length);
            final downloadedEps = baseItem.downloadedEps.isNotEmpty
                ? List<int>.from(baseItem.downloadedEps)
                : List<int>.generate(eps.length, (index) => index);
            final cachedItem = cache.itemFor(rawId, itemDirectory);
            // trustStorageFromDatabase=true（root 模式）时：
            // 不再一律标 true，而是用加载开头已经列出的 sourceChildNames
            // 做纯内存匹配——目录名在 set 里的才是真正有本地内容的项，不在的
            // 是 db 有记录但本地已删除/不存在的，标为 false 使其只显示不走通道。
            // 这个检查不走 root 通道（纯字符串比对），零额外 I/O。
            final localStorageExists = trustStorageFromDatabase
                ? _managedDownloadDirectoryExistsInIndex(
                    source.path,
                    itemDirectory,
                    sourceChildNames,
                  )
                : await _managedDownloadDirectoryExists(
                    source.path,
                    itemDirectory,
                    sourceChildNames,
                  );
            if (!localStorageExists && !showAllDatabaseRecords) {
              continue;
            }
            final item = LocalLibraryComicItem(
              itemId: localItemId,
              originalId: rawId,
              type: localType,
              name: _metadataTitleForDownloadedRow(row, baseItem),
              subTitle:
                  _metadataAuthorForDownloadedRow(row, jsonText, baseItem),
              tags: _metadataTagsForDownloadedRow(row, jsonText, baseItem),
              sourceDisplayName:
                  _displayNameForDownloaded(baseItem, rawId, localType),
              fileSystemPath: itemDirectory,
              episodeFiles:
                  cachedItem?.episodeFiles ?? const <int, List<String>>{},
              downloadedEps: downloadedEps,
              eps: eps,
              localCoverPath: localStorageExists ? cachedItem?.coverPath : null,
              localStorageExists: localStorageExists,
              canDelete: false,
              aliases: [
                rawId,
                itemDirectory,
                ..._favoriteWritebackAliases(baseItem),
              ],
              favoriteTarget: _favoriteTargetForDownloaded(baseItem, rawId),
              comicSize: baseItem.comicSize,
              sourceDbPath: dbPath,
              sourceDbId: rawId,
              sourceDirectory:
                  rawDirectory.isNotEmpty ? rawDirectory : itemDirectory,
              sourceDbRowId: (row['__rowid__'] as int?) ?? 0,
              sourceRowJson: jsonText,
              sourceRowTimeMillis: timeValue,
            )..time = baseItem.time;
            items.add(item);
          } catch (e) {
            print(
                '[PicaKeep] Skip invalid download row for ${source.path}: $e');
          }
        }
      } finally {
        try {
          await File(openDbPath).delete();
        } catch (_) {}
      }
    } catch (e) {
      return _loadDirectoryOnlyDownloadSourceMetadata(source);
    }
    if (items.isEmpty && trustStorageFromDatabase) {
      return _loadDirectoryOnlyDownloadSourceMetadata(source);
    }
    return items;
  }

  Future<List<LocalLibraryComicItem>> _loadDirectoryOnlyDownloadSourceMetadata(
    LocalLibrarySource source,
  ) async {
    if (!_pixivMergeAllowsInFlightReader(source.path)) {
      return const <LocalLibraryComicItem>[];
    }
    if (await _shouldTreatAsSingleAlbumSource(source.path)) {
      final item = await _buildSingleAlbumItem(source);
      if (item == null) {
        return const <LocalLibraryComicItem>[];
      }
      return [item];
    }

    final entries = await _listDirectoryEntries(source.path);
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    final items = <LocalLibraryComicItem>[];
    for (final entry in entries.where((entry) => entry.isDirectory)) {
      if (entry.name.startsWith('.pixiv_') ||
          _isRegisteredPixivFolder(entry.path) ||
          entry.name == _localTrashDirectoryName ||
          _isMigrationArtifactName(entry.name) ||
          hiddenIndex.matchesPath(entry.path)) {
        continue;
      }
      final episodeFiles = await _buildDownloadedEpisodeFiles(entry.path, null);
      if (episodeFiles.isEmpty) {
        continue;
      }
      final orderedEpisodes = episodeFiles.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final coverPath = await _pickCoverPath(
        entry.path,
        orderedEpisodes.isEmpty
            ? const <String>[]
            : orderedEpisodes.first.value,
      );
      final sizeMb = await _computeDirectorySizeMbForPath(entry.path);
      final itemId = 'local_download::${source.id}::${entry.name}';
      final item = LocalLibraryComicItem(
        itemId: itemId,
        originalId: entry.name,
        type: DownloadType.other,
        name: entry.name,
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: '本地扫描',
        fileSystemPath: entry.path,
        episodeFiles: episodeFiles,
        downloadedEps:
            List<int>.from(orderedEpisodes.map((entry) => entry.key)),
        eps: _buildLocalEpisodeNames(episodeFiles.length),
        localCoverPath: coverPath,
        localStorageExists: true,
        canDelete: false,
        aliases: [entry.name, entry.path],
        comicSize: sizeMb,
      )..time = DateTime.now();
      items.add(item);
    }
    return items;
  }

  Future<void> _scanDownloadSource(LocalLibrarySource source) async {
    if (!_pixivMergeAllowsInFlightReader(source.path)) return;
    final dbPath = _joinPath(source.path, 'download.db');
    final dbBytes = await _readFileBytes(dbPath);
    if (dbBytes == null || dbBytes.isEmpty) {
      await _scanDirectoryOnlyDownloadSource(source);
      return;
    }

    final trustStorageFromDatabase =
        await _shouldUsePrivilegedFallbackForDirectory(source.path);
    final cache = await _loadSourceCache(source);
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    // 同 [_loadManagedDownloadSourceMetadata]：文件与目录都要收，
    // 打包开关（settings[148]）产出的 zip 是一个**文件**，它的名字就在
    // download.db 的 `directory` 列里。
    final sourceChildNames = (await _listDirectoryEntries(source.path))
        .where((entry) => entry.name != _localTrashDirectoryName)
        .map((entry) =>
            Platform.isWindows ? entry.name.toLowerCase() : entry.name)
        .toSet();
    final openDbPath = (await _writeDatabaseSnapshot(source, dbBytes)).path;

    final sourceItems = <LocalLibraryComicItem>[];
    try {
      final List<Map<String, Object?>> rows;
      if (IOOverrides.current != null) {
        final db = sqlite3.open(openDbPath, mode: OpenMode.readOnly);
        try {
          rows = db
              .select(
                  'select rowid as __rowid__, * from download order by time desc')
              .map((row) => Map<String, Object?>.from(row))
              .toList();
        } finally {
          db.dispose();
        }
      } else {
        rows = await readDownloadSnapshot(openDbPath);
      }
      rows.sort((a, b) {
        final score = _downloadRowPriority(
          (b['id'] as String? ?? '').trim(),
          (b['directory'] as String? ?? '').trim(),
        ).compareTo(_downloadRowPriority(
          (a['id'] as String? ?? '').trim(),
          (a['directory'] as String? ?? '').trim(),
        ));
        if (score != 0) {
          return score;
        }
        return ((b['time'] as int?) ?? 0).compareTo((a['time'] as int?) ?? 0);
      });
      final children = <LocalLibraryStorageChildEntry>[];
      final seenDirectories = <String>{};
      double totalSize = 0;

      for (final row in rows) {
        final rawId = (row['id'] as String? ?? '').trim();
        final jsonText = row['json'] as String? ?? '{}';
        final timeValue = row['time'] as int? ?? 0;
        final rawDirectory = row['directory'] as String? ?? '';
        // 078 §P0-3：与 `_scanDownloadSource` 同一条过滤 —— 这是「已下载」页的
        // db 驱动元数据入口，只改扫描路径会让残留在这里露出来。
        if (_isMigrationArtifactName(p.basename(rawDirectory))) {
          continue;
        }
        final baseItem = _parseDownloadedItem(
              rawId,
              jsonText,
              DateTime.fromMillisecondsSinceEpoch(timeValue),
              rawDirectory,
            ) ??
            _downloadedItemFromDbRow(
              row,
              DateTime.fromMillisecondsSinceEpoch(timeValue),
              rawDirectory,
            );
        if (baseItem == null) {
          continue;
        }

        final itemDirectory = await _resolveDownloadItemDirectoryFromMetadata(
          source.path,
          rawId,
          rawDirectory,
          baseItem,
          sourceChildNames,
          trustStorageFromDatabase: trustStorageFromDatabase,
        );
        final localItemId = 'local_download::${source.id}::$rawId';
        if (hiddenIndex.matchesManagedDownload(
          itemId: localItemId,
          sourceDbPath: dbPath,
          sourceDbId: rawId,
          sourceDirectory:
              rawDirectory.isNotEmpty ? rawDirectory : itemDirectory,
          originalPath: itemDirectory,
        )) {
          continue;
        }
        final dedupeKey = itemDirectory.toLowerCase();
        if (!seenDirectories.add(dedupeKey)) {
          continue;
        }

        final localType = _effectiveDownloadTypeForLocalItem(baseItem, rawId);
        final sizeMb = baseItem.comicSize ?? 0;
        final displayedEps = baseItem.eps.isNotEmpty
            ? List<String>.from(baseItem.eps)
            : const <String>['全部'];
        final downloadedEps = baseItem.downloadedEps.isNotEmpty
            ? List<int>.from(baseItem.downloadedEps)
            : const <int>[0];
        final cachedItem = cache.itemFor(rawId, itemDirectory);
        final localStorageExists = trustStorageFromDatabase
            ? _managedDownloadDirectoryExistsInIndex(
                source.path,
                itemDirectory,
                sourceChildNames,
              )
            : await _managedDownloadDirectoryExists(
                source.path,
                itemDirectory,
                sourceChildNames,
              );
        if (!localStorageExists && !showAllDatabaseRecords) {
          continue;
        }
        final item = LocalLibraryComicItem(
          itemId: localItemId,
          originalId: rawId,
          type: localType,
          name: _metadataTitleForDownloadedRow(row, baseItem),
          subTitle: _metadataAuthorForDownloadedRow(row, jsonText, baseItem),
          tags: _metadataTagsForDownloadedRow(row, jsonText, baseItem),
          sourceDisplayName:
              _displayNameForDownloaded(baseItem, rawId, localType),
          fileSystemPath: itemDirectory,
          episodeFiles: cachedItem?.episodeFiles ?? const <int, List<String>>{},
          downloadedEps: downloadedEps,
          eps: displayedEps,
          localCoverPath: localStorageExists ? cachedItem?.coverPath : null,
          localStorageExists: localStorageExists,
          canDelete: false,
          aliases: [
            rawId,
            itemDirectory,
            ..._favoriteWritebackAliases(baseItem),
          ],
          favoriteTarget: _favoriteTargetForDownloaded(baseItem, rawId),
          comicSize: sizeMb,
          sourceDbPath: dbPath,
          sourceDbId: rawId,
          sourceDirectory:
              rawDirectory.isNotEmpty ? rawDirectory : itemDirectory,
          sourceDbRowId: (row['__rowid__'] as int?) ?? 0,
          sourceRowJson: jsonText,
          sourceRowTimeMillis: timeValue,
        )..time = baseItem.time;

        _indexItem(item);
        _items.add(item);
        sourceItems.add(item);
        totalSize += sizeMb;
        children.add(
          LocalLibraryStorageChildEntry(
            id: item.id,
            title: item.name,
            path: itemDirectory,
            sizeMb: sizeMb,
            sourceDisplayName: item.sourceDisplayName,
          ),
        );
      }

      _storageEntries.add(
        LocalLibraryStorageEntry(
          id: source.id,
          title: source.title,
          path: source.path,
          sizeMb: totalSize,
          comicCount: children.length,
          children: children,
          source: source,
        ),
      );
    } finally {
      try {
        await File(openDbPath).delete();
      } catch (_) {}
    }
  }

  Future<void> _scanDirectoryOnlyDownloadSource(
    LocalLibrarySource source,
  ) async {
    if (await _shouldTreatAsSingleAlbumSource(source.path)) {
      final item = await _buildSingleAlbumItem(source);
      if (item == null) {
        return;
      }
      _indexItem(item);
      _items.add(item);
      _storageEntries.add(
        LocalLibraryStorageEntry(
          id: source.id,
          title: source.title,
          path: source.path,
          sizeMb: item.comicSize ?? 0,
          comicCount: 1,
          children: [
            LocalLibraryStorageChildEntry(
              id: item.id,
              title: item.name,
              path: source.path,
              sizeMb: item.comicSize ?? 0,
              sourceDisplayName: item.sourceDisplayName,
            ),
          ],
          source: source,
        ),
      );
      return;
    }

    final children = <LocalLibraryStorageChildEntry>[];
    double totalSize = 0;
    final entries = await _listDirectoryEntries(source.path);
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    for (final entry in entries.where((entry) => entry.isDirectory)) {
      if (entry.name.startsWith('.pixiv_') ||
          _isRegisteredPixivFolder(entry.path) ||
          entry.name == _localTrashDirectoryName ||
          _isMigrationArtifactName(entry.name) ||
          hiddenIndex.matchesPath(entry.path)) {
        continue;
      }
      final episodeFiles = await _buildDownloadedEpisodeFiles(
        entry.path,
        null,
      );
      if (episodeFiles.isEmpty) {
        continue;
      }
      final sizeMb = await _computeDirectorySizeMbForPath(entry.path);
      final coverPath = await _pickCoverPath(
        entry.path,
        episodeFiles[0] ?? const <String>[],
      );
      final itemId = 'local_download::${source.id}::${entry.name}';
      final item = LocalLibraryComicItem(
        itemId: itemId,
        originalId: entry.name,
        type: DownloadType.other,
        name: entry.name,
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: '本地扫描',
        fileSystemPath: entry.path,
        episodeFiles: episodeFiles,
        downloadedEps:
            List<int>.generate(episodeFiles.length, (index) => index),
        eps: _buildLocalEpisodeNames(episodeFiles.length),
        localCoverPath: coverPath,
        localStorageExists: true,
        canDelete: false,
        aliases: [entry.name, entry.path],
        comicSize: sizeMb,
      )..time = DateTime.now();
      _indexItem(item);
      _items.add(item);
      totalSize += sizeMb;
      children.add(
        LocalLibraryStorageChildEntry(
          id: item.id,
          title: item.name,
          path: entry.path,
          sizeMb: sizeMb,
          sourceDisplayName: item.sourceDisplayName,
        ),
      );
    }

    _storageEntries.add(
      LocalLibraryStorageEntry(
        id: source.id,
        title: source.title,
        path: source.path,
        sizeMb: totalSize,
        comicCount: children.length,
        children: children,
        source: source,
      ),
    );
  }

  Future<void> _scanAlbumSource(LocalLibrarySource source) async {
    if (!await _directoryExists(source.path)) {
      return;
    }

    if (await _shouldTreatAsSingleAlbumSource(source.path)) {
      await _scanSingleAlbumSource(source);
      // Still scan for archive files even when the directory itself is a single album
      final entries = await _listDirectoryEntries(source.path);
      final hasArchives =
          entries.any((e) => !e.isDirectory && isArchivePath(e.path));
      if (hasArchives) {
        await _scanArchiveFilesUnder(source, const [], 0);
      }
      return;
    }

    if (source.collectionShellEnabled) {
      final scanResult = await _scanCollectionShellAlbumSource(source);
      if (scanResult != null) {
        await _scanArchiveFilesUnder(
          source,
          scanResult.children,
          scanResult.totalSize,
        );
        return;
      }
    }

    final scanResult = await _scanLeafAlbumSource(source);

    // Scan archive files (.zip/.cbz) in the same source directory
    await _scanArchiveFilesUnder(
      source,
      scanResult.children,
      scanResult.totalSize,
    );
  }

  Future<_LocalAlbumScanResult> _scanLeafAlbumSource(
    LocalLibrarySource source,
  ) async {
    final albumDirs = await _collectLeafAlbumDirectoryPaths(source.path);
    final children = <LocalLibraryStorageChildEntry>[];
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    double totalSize = 0;

    for (final dirPath in albumDirs) {
      if (hiddenIndex.matchesPath(dirPath)) {
        continue;
      }
      final imageFiles = await _sortedAlbumImagesForPath(dirPath);
      if (imageFiles.isEmpty) {
        continue;
      }
      final coverPath = await _pickCoverPath(dirPath, imageFiles);
      final sizeMb = await _computeDirectorySizeMbForPath(dirPath);
      final displayTitle = _albumDisplayTitleForLeafDirectory(dirPath);
      final episodeTitle = _episodeTitleForLeafDirectory(dirPath, displayTitle);
      final item = LocalLibraryComicItem(
        itemId: 'local_album::$dirPath',
        originalId: dirPath,
        type: DownloadType.favorite,
        name: displayTitle,
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: '图集',
        fileSystemPath: dirPath,
        episodeFiles: {0: imageFiles},
        downloadedEps: const <int>[0],
        eps: <String>[episodeTitle],
        localCoverPath: coverPath,
        localStorageExists: true,
        canDelete: false,
        aliases: [dirPath],
        comicSize: sizeMb,
      )..time = await _computeAlbumTimeForPath(dirPath, imageFiles);
      _indexItem(item);
      _items.add(item);
      totalSize += sizeMb;
      children.add(
        LocalLibraryStorageChildEntry(
          id: item.id,
          title: item.name,
          path: dirPath,
          sizeMb: sizeMb,
          sourceDisplayName: item.sourceDisplayName,
        ),
      );
    }

    _storageEntries.add(
      LocalLibraryStorageEntry(
        id: source.id,
        title: source.title,
        path: source.path,
        sizeMb: totalSize,
        comicCount: children.length,
        children: children,
        source: source,
      ),
    );

    return _LocalAlbumScanResult(
      children: children,
      totalSize: totalSize,
    );
  }

  Future<_LocalAlbumScanResult?> _scanCollectionShellAlbumSource(
    LocalLibrarySource source,
  ) async {
    final children = <LocalLibraryStorageChildEntry>[];
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    double totalSize = 0;
    final shellEntries = (await _listDirectoryEntries(source.path))
        .where((entry) => entry.isDirectory)
        .toList()
      ..sort((a, b) => _naturalCompare(a.name, b.name));
    if (shellEntries.isEmpty) {
      return null;
    }

    for (final shellEntry in shellEntries) {
      if (shellEntry.name == _localTrashDirectoryName ||
          hiddenIndex.matchesPath(shellEntry.path)) {
        continue;
      }
      final item = await _buildCollectionShellAlbumItem(shellEntry.path);
      if (item != null) {
        _indexItem(item);
        _items.add(item);
        final sizeMb = item.comicSize ?? 0;
        totalSize += sizeMb;
        children.add(
          LocalLibraryStorageChildEntry(
            id: item.id,
            title: item.name,
            path: shellEntry.path,
            sizeMb: sizeMb,
            sourceDisplayName: item.sourceDisplayName,
          ),
        );
        continue;
      }

      final fallbackSource = LocalLibrarySource(
        id: source.id,
        title: source.title,
        path: shellEntry.path,
        kind: source.kind,
      );
      final fallback = await _scanLeafAlbumSourceWithoutStorageEntry(
        fallbackSource,
        hiddenIndex,
      );
      totalSize += fallback.totalSize;
      children.addAll(fallback.children);
    }

    if (children.isEmpty) {
      return null;
    }

    _storageEntries.add(
      LocalLibraryStorageEntry(
        id: source.id,
        title: source.title,
        path: source.path,
        sizeMb: totalSize,
        comicCount: children.length,
        children: children,
        source: source,
      ),
    );

    return _LocalAlbumScanResult(
      children: children,
      totalSize: totalSize,
    );
  }

  Future<_LocalAlbumScanResult> _scanLeafAlbumSourceWithoutStorageEntry(
    LocalLibrarySource source,
    LocalTrashHiddenIndex hiddenIndex,
  ) async {
    final albumDirs = await _collectLeafAlbumDirectoryPaths(source.path);
    final children = <LocalLibraryStorageChildEntry>[];
    double totalSize = 0;

    for (final dirPath in albumDirs) {
      if (hiddenIndex.matchesPath(dirPath)) {
        continue;
      }
      final imageFiles = await _sortedAlbumImagesForPath(dirPath);
      if (imageFiles.isEmpty) {
        continue;
      }
      final coverPath = await _pickCoverPath(dirPath, imageFiles);
      final sizeMb = await _computeDirectorySizeMbForPath(dirPath);
      final displayTitle = _albumDisplayTitleForLeafDirectory(dirPath);
      final episodeTitle = _episodeTitleForLeafDirectory(dirPath, displayTitle);
      final item = LocalLibraryComicItem(
        itemId: 'local_album::$dirPath',
        originalId: dirPath,
        type: DownloadType.favorite,
        name: displayTitle,
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: '图集',
        fileSystemPath: dirPath,
        episodeFiles: {0: imageFiles},
        downloadedEps: const <int>[0],
        eps: <String>[episodeTitle],
        localCoverPath: coverPath,
        localStorageExists: true,
        canDelete: false,
        aliases: [dirPath],
        comicSize: sizeMb,
      )..time = await _computeAlbumTimeForPath(dirPath, imageFiles);
      _indexItem(item);
      _items.add(item);
      totalSize += sizeMb;
      children.add(
        LocalLibraryStorageChildEntry(
          id: item.id,
          title: item.name,
          path: dirPath,
          sizeMb: sizeMb,
          sourceDisplayName: item.sourceDisplayName,
        ),
      );
    }

    return _LocalAlbumScanResult(
      children: children,
      totalSize: totalSize,
    );
  }

  Future<LocalLibraryComicItem?> _buildCollectionShellAlbumItem(
    String shellPath,
  ) async {
    final directImages = await _sortedContentImagesForPath(shellPath);
    if (directImages.isNotEmpty) {
      return null;
    }

    final formalEntries = (await _listDirectoryEntries(shellPath))
        .where((entry) => entry.isDirectory)
        .where((entry) => entry.name != _localTrashDirectoryName)
        .toList()
      ..sort((a, b) => _naturalCompare(a.name, b.name));
    if (formalEntries.isEmpty) {
      return null;
    }

    final episodeFiles = <int, List<String>>{};
    final episodeNames = <String>[];
    final shellTitle = _basename(shellPath);
    for (final formalEntry in formalEntries) {
      final formalEpisodes = await _buildCollectionShellEpisodesForFormalPath(
        formalEntry.path,
        _stripCollectionShellParentPrefix(shellTitle, formalEntry.name),
      );
      for (final episode in formalEpisodes) {
        final key = episodeFiles.length + 1;
        episodeFiles[key] = episode.files;
        episodeNames.add(episode.title);
      }
    }
    if (episodeFiles.isEmpty) {
      return null;
    }

    final orderedImages = episodeFiles.values.expand((entry) => entry).toList();
    final coverPath = await _pickCollectionShellCoverPath(
      shellPath,
      formalEntries,
      orderedImages,
    );
    final sizeMb = await _computeTotalSizeMbForFiles(orderedImages);
    final downloadedEps = episodeFiles.keys.toList()..sort();
    return LocalLibraryComicItem(
      itemId: 'local_album::$shellPath',
      originalId: shellPath,
      type: DownloadType.favorite,
      name: _basename(shellPath),
      subTitle: '',
      tags: const <String>[],
      sourceDisplayName: '合集图集',
      fileSystemPath: shellPath,
      episodeFiles: episodeFiles,
      downloadedEps: downloadedEps,
      eps: episodeNames,
      localCoverPath: coverPath,
      localStorageExists: true,
      canDelete: false,
      aliases: [shellPath],
      comicSize: sizeMb,
    )..time = await _computeAlbumTimeForPath(shellPath, orderedImages);
  }

  Future<void> _scanArchiveFilesUnder(
    LocalLibrarySource source,
    List<LocalLibraryStorageChildEntry> existingChildren,
    double existingTotalSize,
  ) async {
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    final entries = await _listDirectoryEntries(source.path);
    final archiveFiles =
        entries.where((e) => !e.isDirectory && isArchivePath(e.path)).toList();
    if (archiveFiles.isEmpty) return;

    final archiveChildren = <LocalLibraryStorageChildEntry>[];
    double archiveTotalSize = 0;

    // Limit concurrency to 2
    final semaphore = _Semaphore(2);
    final futures = archiveFiles.map((entry) async {
      await semaphore.acquire();
      try {
        if (hiddenIndex.matchesPath(entry.path)) return;
        await _scanSingleArchiveFile(
          source,
          entry,
          archiveChildren,
          (size) => archiveTotalSize += size,
        );
      } finally {
        semaphore.release();
      }
    });
    await Future.wait(futures);

    if (archiveChildren.isNotEmpty) {
      // Update the existing storage entry to include archive items
      final existingIdx = _storageEntries.indexWhere((e) => e.id == source.id);
      if (existingIdx >= 0) {
        final existing = _storageEntries[existingIdx];
        _storageEntries[existingIdx] = LocalLibraryStorageEntry(
          id: existing.id,
          title: existing.title,
          path: existing.path,
          sizeMb: existing.sizeMb + archiveTotalSize,
          comicCount: existing.comicCount + archiveChildren.length,
          children: [...existing.children, ...archiveChildren],
          source: existing.source,
        );
      }
    }
  }

  Future<void> _scanSingleArchiveFile(
    LocalLibrarySource source,
    _LocalDirectoryEntry entry,
    List<LocalLibraryStorageChildEntry> sink,
    void Function(double) addSize,
  ) async {
    try {
      final format = archiveFormatForPath(entry.path);
      if (format == ArchiveFormat.unknown) return;

      final ArchiveIndex? probe;
      try {
        probe = await ArchiveReadingService.instance.getIndex(entry.path);
      } catch (e) {
        return;
      }
      if (probe.imageEntries.isEmpty) return;

      final stat = await File(entry.path).stat();
      final sizeMb = stat.size / (1024 * 1024);
      final isEncrypted = probe.isEncrypted;
      final built = buildArchiveEpisodes(probe);
      final episodeFiles = built.episodeFiles;
      final itemId = 'local_archive::${entry.path}';

      String? coverPath;
      final hasSessionPassword = isEncrypted &&
          ArchivePasswordStore.instance.getSessionPassword(entry.path) != null;
      if (!isEncrypted || hasSessionPassword) {
        final coverEntry = pickArchiveCoverEntry(probe);
        if (coverEntry != null) {
          coverPath = await ArchiveReadingService.instance.extractCoverToCache(
            entry.path,
            coverEntry,
          );
        }
      }

      final item = LocalLibraryComicItem(
        itemId: itemId,
        originalId: entry.path,
        type: DownloadType.favorite,
        name: _basenameWithoutExtension(entry.name),
        subTitle: '',
        tags: const <String>[],
        sourceDisplayName: isEncrypted ? '加密压缩包' : '压缩包',
        fileSystemPath: entry.path,
        episodeFiles: episodeFiles,
        downloadedEps: episodeFiles.keys.toList()..sort(),
        eps: _buildLocalEpisodeNames(episodeFiles.length),
        localCoverPath: coverPath,
        localStorageExists: true,
        canDelete: false,
        aliases: [entry.path],
        comicSize: sizeMb,
      )..time = stat.modified;

      item._archiveFormat = format;
      item._archiveEncrypted = isEncrypted;
      item._archivePasswordMatched = !isEncrypted ||
          ArchivePasswordStore.instance.getSessionPassword(entry.path) != null;
      item._archiveChapterRealNames = built.realNames;

      _indexItem(item);
      _items.add(item);
      addSize(sizeMb);
      sink.add(LocalLibraryStorageChildEntry(
        id: item.id,
        title: item.name,
        path: entry.path,
        sizeMb: sizeMb,
        sourceDisplayName: item.sourceDisplayName,
      ));
    } catch (e) {
      // Ignore malformed archive entries and keep indexing the rest.
    }
  }

  Future<void> _scanSingleAlbumSource(LocalLibrarySource source) async {
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    if (hiddenIndex.matchesPath(source.path)) {
      return;
    }
    final episodeFiles = await _buildDownloadedEpisodeFiles(source.path, null);
    if (episodeFiles.isEmpty) {
      return;
    }
    final orderedEntries = episodeFiles.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final orderedImages =
        orderedEntries.expand((entry) => entry.value).toList();
    final coverPath = await _pickCoverPath(
      source.path,
      orderedEntries.isEmpty ? const <String>[] : orderedEntries.first.value,
    );
    final sizeMb = await _computeDirectorySizeMbForPath(source.path);
    final downloadedEps =
        orderedEntries.map((entry) => entry.key).toList(growable: false);
    final item = LocalLibraryComicItem(
      itemId: 'local_album::${source.path}',
      originalId: source.path,
      type: DownloadType.favorite,
      name: _basename(source.path),
      subTitle: '',
      tags: const <String>[],
      sourceDisplayName: '图集',
      fileSystemPath: source.path,
      episodeFiles: episodeFiles,
      downloadedEps: downloadedEps.isEmpty ? const <int>[0] : downloadedEps,
      eps: _buildLocalEpisodeNames(episodeFiles.length),
      localCoverPath: coverPath,
      localStorageExists: true,
      canDelete: false,
      aliases: [source.path],
      comicSize: sizeMb,
    )..time = await _computeAlbumTimeForPath(source.path, orderedImages);
    _indexItem(item);
    _items.add(item);
    _storageEntries.add(
      LocalLibraryStorageEntry(
        id: source.id,
        title: source.title,
        path: source.path,
        sizeMb: sizeMb,
        comicCount: 1,
        children: [
          LocalLibraryStorageChildEntry(
            id: item.id,
            title: item.name,
            path: source.path,
            sizeMb: sizeMb,
            sourceDisplayName: item.sourceDisplayName,
          ),
        ],
        source: source,
      ),
    );
  }

  Future<LocalLibraryComicItem?> _buildSingleAlbumItem(
    LocalLibrarySource source,
  ) async {
    final hiddenIndex = await LocalTrashStore.instance.hiddenIndex();
    if (hiddenIndex.matchesPath(source.path)) {
      return null;
    }
    final episodeFiles = await _buildDownloadedEpisodeFiles(source.path, null);
    if (episodeFiles.isEmpty) {
      return null;
    }
    final orderedEntries = episodeFiles.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final orderedImages =
        orderedEntries.expand((entry) => entry.value).toList();
    final coverPath = await _pickCoverPath(
      source.path,
      orderedEntries.isEmpty ? const <String>[] : orderedEntries.first.value,
    );
    final sizeMb = await _computeDirectorySizeMbForPath(source.path);
    final downloadedEps =
        orderedEntries.map((entry) => entry.key).toList(growable: false);
    return LocalLibraryComicItem(
      itemId: 'local_album::${source.path}',
      originalId: source.path,
      type: DownloadType.favorite,
      name: _basename(source.path),
      subTitle: '',
      tags: const <String>[],
      sourceDisplayName: '图集',
      fileSystemPath: source.path,
      episodeFiles: episodeFiles,
      downloadedEps: downloadedEps.isEmpty ? const <int>[0] : downloadedEps,
      eps: _buildLocalEpisodeNames(episodeFiles.length),
      localCoverPath: coverPath,
      localStorageExists: true,
      canDelete: false,
      aliases: [source.path],
      comicSize: sizeMb,
    )..time = await _computeAlbumTimeForPath(source.path, orderedImages);
  }

  void _indexItem(LocalLibraryComicItem item) {
    _idIndex[item.id] = item;
    _idIndex[localCoverReferenceForItem(item)] = item;
    for (final key in {item.id, localCoverReferenceForItem(item), ...item.aliases}) {
      if (key.trim().isEmpty) continue;
      final entries = _coverCandidateIndex.putIfAbsent(key.trim(), () => []);
      if (!entries.contains(item)) entries.add(item);
    }
    for (final alias in item.aliases) {
      final normalized = alias.trim();
      if (normalized.isNotEmpty) {
        _aliasIndex[normalized] = item;
      }
    }
  }
}
