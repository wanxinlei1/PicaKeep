part of 'local_favorites.dart';

/// 收藏读取：全部是**只读、同步**的已提交状态查询。
///
/// 写入口不在这里（见 `local_favorites_folders.dart` / `local_favorites_comics.dart`
/// 与 `LocalFavoriteGroupService`）；读不需要排队，UI 不必等待全局同步 IO。
extension LocalFavoritesManagerQuery on LocalFavoritesManager {
  Stream<List<FavGroup>> get allFoldersStream => _foldersController.stream;

  List<Database> get _dbs => [
        if (_db != null) _db!,
        if (_secondaryDb != null) _secondaryDb!,
      ];

  bool _isPendingFolder(String folder) =>
      LocalFavoriteGroupService.instance.pendingFolderNames.contains(folder);

  void _emitFolders() {
    _synchronizeCoverOwners();
    _favoritedTargetsDirty = true;
    final names = _getFolderNameStrings();
    _foldersController.add(names.map((e) => FavGroup(e, order: 0)).toList());
  }

  /// 让收藏页重新读取列表。
  ///
  /// [_emitFolders] 是本 part 的私有实现；批量更新（`local_favorites_update.dart`
  /// 是独立库）改完库后需要通知界面，这里给一个公开入口，避免把它改成公共 API。
  void notifyFoldersChanged() => _emitFolders();

  Future<void> readData() async {
    final databasePath = _dbPath;
    // 迁移只在 init 已打开句柄后调用；两个前置条件缺一就跳过，绝不碰已关闭句柄。
    if (databasePath == null || _db == null) return;
    final db = _activeDb;
    final file = File("$databasePath.localFavorite");
    if (file.existsSync()) {
      final allComics = <String, List<FavoriteItem>>{};
      try {
        final data = (const JsonDecoder().convert(file.readAsStringSync()))
            as Map<String, dynamic>;
        for (final key in data.keys.toList()) {
          final comics = <FavoriteItem>{};
          for (final comic in data[key]!) {
            comics.add(FavoriteItem.fromJson(comic));
          }
          if (allComics.containsKey(key)) {
            comics.addAll(allComics[key]!);
          }
          allComics[key] = comics.toList();
        }
        // 内部重建：保组 ID/归属/顺序。物理表重建走 legacy 原语，**不**逐条排队，
        // 因为这段本身运行在 init 的队列动作里。
        for (final folder in _getUserTables(db)) {
          db.execute('drop table "$folder";');
        }
        db.execute('drop table if exists folder_order;');
        for (final folder in allComics.keys) {
          if (_folderTableNameInDb(folder, db) == null) {
            _createFolderTable(db, folder);
          }
          final comics = allComics[folder]!;
          for (var i = 0; i < comics.length; i++) {
            final typeKeys = _equivalentTypeList(comics[i].type.key);
            if (_hasComicInDb(db, folder, comics[i].target, typeKeys)) {
              continue;
            }
            _insertComic(db, folder, comics[i], i);
          }
        }
        _favoritedTargetsDirty = true;
        _coverOwnersDirty = true;
      } catch (_) {
        // ignore migration errors
      } finally {
        file.deleteSync();
      }
    }
  }

  /// 单字段是否命中关键词：复用 [localSearchFieldMatchesKeyword]（原样包含，或
  /// CJK 折叠+去空白后包含：`长濑彻` ≡ `長瀬彻` ≡ `長瀬 徹`）。
  ///
  /// 别名不经本函数预拆，仍由 [search] 的 `matchAny` 逐个别名传入；折叠后
  /// `長瀬 徹` 与 `长濑彻` 也能经去空白互相命中。
  bool _matchesFavoriteKeyword(FavoriteItem comic, String keyword) {
    final normalized = keyword.trim().toLowerCase();
    if (normalized.isEmpty) {
      return true;
    }
    final fields = <String>[
      comic.name,
      comic.author,
      comic.target,
      ...comic.tags,
      ...comic.candidateDownloadIds(),
    ];
    return fields.any(
      (field) => localSearchFieldMatchesKeyword(field, normalized),
    );
  }

  void updateUI() {
    _emitFolders();
  }

  bool isExist(String target) {
    final normalized = target.trim();
    if (!_storageReady || normalized.isEmpty) {
      return false;
    }
    if (_favoritedTargetsDirty) {
      _cacheFavoritedTargets();
    }
    return _cachedFavoritedTargets.containsKey(normalized);
  }

  Map<String, bool> existsMany(Iterable<String> targets) {
    if (_storageReady && _favoritedTargetsDirty) {
      _cacheFavoritedTargets();
    }
    final result = <String, bool>{};
    for (final target in targets) {
      final normalized = target.trim();
      if (normalized.isEmpty) {
        continue;
      }
      result[normalized] =
          _storageReady && _cachedFavoritedTargets.containsKey(normalized);
    }
    return result;
  }

  /// Cached membership for a source identity, independent of folder location.
  /// Numeric IDs from different sources must never share a favorite badge.
  bool isComicFavorited(String target, FavoriteType type) {
    final normalized = target.trim();
    if (!_storageReady || normalized.isEmpty) return false;
    if (_favoritedTargetsDirty) _cacheFavoritedTargets();
    final identity = ComicSourceTypeRegistry.canonicalIdentityOf(
        SourceTypeDomain.favorite, type.key);
    return _buildFavoriteDownloadIdCandidates(normalized, type.key).any(
      (candidate) =>
          _cachedFavoritedComics.contains((identity, candidate.trim())),
    );
  }

  void _cacheFavoritedTargets() {
    // Publish only a complete snapshot: a failed read must remain retryable.
    final targets = <String, bool>{};
    final comics = <(String, String)>{};
    // pending 新夹（物理已提交、metadata 未提交）不得产生“已收藏”徽标。
    final pending = LocalFavoriteGroupService.instance.pendingFolderNames;
    for (final db in _dbs) {
      for (final folder in _getFolderRecords(db)) {
        if (pending.contains(folder.folderName)) continue;
        final rows = db.select("""
            select target, type from "${folder.tableName}";
          """);
        for (final row in rows) {
          final target = row['target'] as String;
          final type = row['type'] as int;
          final identity = ComicSourceTypeRegistry.canonicalIdentityOf(
              SourceTypeDomain.favorite, type);
          final candidates = <String>{
            target,
            ..._buildFavoriteDownloadIdCandidates(target, type),
          };
          for (final candidate in candidates) {
            final normalized = candidate.trim();
            if (normalized.isEmpty) {
              continue;
            }
            comics.add((identity, normalized));
            targets[normalized] = true;
            targets['local_download::current_download::$normalized'] = true;
            targets['local_download::original_download::$normalized'] = true;
          }
        }
      }
    }
    _cachedFavoritedTargets
      ..clear()
      ..addAll(targets);
    _cachedFavoritedComics
      ..clear()
      ..addAll(comics);
    _favoritedTargetsDirty = false;
  }

  List<int> _equivalentTypeList(int type) => ComicSourceTypeRegistry
      .equivalentTypesOf(SourceTypeDomain.favorite, type)
      .toList(growable: false);

  int _maxValueInDb(Database db, String folder) {
    final tableName = _folderTableNameInDb(folder, db);
    if (tableName == null) {
      return 0;
    }
    return db.select("""
        SELECT MAX(display_order) AS max_value
        FROM "$tableName";
      """).firstOrNull?["max_value"] ?? 0;
  }

  int _minValueInDb(Database db, String folder) {
    final tableName = _folderTableNameInDb(folder, db);
    if (tableName == null) {
      return 0;
    }
    return db.select("""
        SELECT MIN(display_order) AS min_value
        FROM "$tableName";
      """).firstOrNull?["min_value"] ?? 0;
  }

  int maxValue(String folder) {
    if (_isPendingFolder(folder)) {
      return 0;
    }
    final db = _dbForFolderWrite(folder);
    return _maxValueInDb(db, folder);
  }

  int minValue(String folder) {
    if (_isPendingFolder(folder)) {
      return 0;
    }
    final dbs = _dbsForFolder(folder);
    if (dbs.isEmpty) {
      return 0;
    }
    var result = 0;
    var initialized = false;
    for (final db in dbs) {
      final value = _minValueInDb(db, folder);
      if (!initialized || value < result) {
        result = value;
        initialized = true;
      }
    }
    return result;
  }

  int count(String folderName) {
    if (_isPendingFolder(folderName)) {
      return 0;
    }
    final keys = <String>{};
    for (final db in _dbsForFolder(folderName)) {
      final tableName = _folderTableNameInDb(folderName, db);
      if (tableName == null) {
        continue;
      }
      final rows = db.select("""
          select target, type from "$tableName";
        """);
      for (final row in rows) {
        final type = row["type"] as int? ?? 0;
        keys.add('${row["target"]}|'
            '${ComicSourceTypeRegistry.canonicalIdentityOf(SourceTypeDomain.favorite, type)}');
      }
    }
    return keys.length;
  }

  List<FavoriteItem> getAllComics(String folder) {
    if (_isPendingFolder(folder)) {
      return const <FavoriteItem>[];
    }
    final merged = <String, FavoriteItem>{};
    final orders = <String, int>{};
    for (final db in _dbsForFolder(folder)) {
      final tableName = _folderTableNameInDb(folder, db);
      if (tableName == null) {
        continue;
      }
      final rows = db.select("""
          select * from "$tableName"
          ORDER BY display_order;
        """);
      for (final element in rows) {
        final item = FavoriteItem.fromRow(element);
        final key = '${item.target}|'
            '${ComicSourceTypeRegistry.canonicalIdentityOf(SourceTypeDomain.favorite, item.type.key)}';
        final order = element["display_order"] as int? ?? 0;
        if (!merged.containsKey(key) || db == _db) {
          merged[key] = item;
          orders[key] = order;
        }
      }
    }
    final keys = merged.keys.toList()
      ..sort((a, b) {
        final diff = (orders[a] ?? 0).compareTo(orders[b] ?? 0);
        if (diff != 0) {
          return diff;
        }
        return merged[a]!.time.compareTo(merged[b]!.time);
      });
    return [for (final key in keys) merged[key]!];
  }

  List<FavoriteItemWithFolderInfo> search(String keyword,
      {List<String> aliases = const []}) {
    final keywordList = normalizeLocalSearchKeyword(keyword)
        .split(" ")
        .where((e) => e.isNotEmpty)
        .toList();
    if (keywordList.isEmpty) {
      return allComics();
    }
    bool matchAny(FavoriteItem comic, String kw) =>
        _matchesFavoriteKeyword(comic, kw) ||
        aliases.any((a) => _matchesFavoriteKeyword(comic, a));
    final comics = <FavoriteItemWithFolderInfo>[];
    for (final table in _getFolderNameStrings()) {
      for (final comic in getAllComics(table)) {
        if (matchAny(comic, keywordList.first)) {
          comics.add(FavoriteItemWithFolderInfo(comic, table));
          if (comics.length > 200) {
            break;
          }
        }
      }
      if (comics.length > 200) {
        break;
      }
    }

    for (var i = 1; i < keywordList.length; i++) {
      comics.removeWhere((element) => !matchAny(element.comic, keywordList[i]));
    }

    return comics;
  }

  List<FavoriteItemWithFolderInfo> allComics() {
    final res = <FavoriteItemWithFolderInfo>[];
    for (final folder in _getFolderNameStrings()) {
      for (final comic in getAllComics(folder)) {
        res.add(FavoriteItemWithFolderInfo(comic, folder));
      }
    }
    return res;
  }
}
