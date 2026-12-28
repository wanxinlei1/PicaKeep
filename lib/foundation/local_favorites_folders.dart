part of 'local_favorites.dart';

/// 收藏夹结构操作（新建 / 重命名 / 删除 / 排序）。
///
/// **全部返回持久完成 Future**：结构落盘、统一 emit、封面属主同步完成之后才
/// complete（06 §5.3.5）；不存在同步写旁路。旧调用方直接把返回值加 `await` 即可。
extension LocalFavoritesManagerFolders on LocalFavoritesManager {
  List<_FolderRecord> _getFolderRecords(Database db) {
    return [
      for (final table in _getUserTables(db))
        _FolderRecord(folderName: table, tableName: table),
    ];
  }

  String? _folderTableNameInDb(String folder, Database db) {
    for (final table in _getUserTables(db)) {
      if (table == folder) {
        return table;
      }
    }
    return null;
  }

  void _migrateFolderMetaToLegacy(Database db) {
    final tables = _getTablesWithDB(db).toSet();
    if (!tables.contains('folder_meta')) {
      return;
    }

    String? findTableNameIgnoreCase(String name) {
      final normalized = name.trim().toLowerCase();
      for (final table in tables) {
        if (table.trim().toLowerCase() == normalized) {
          return table;
        }
      }
      return null;
    }

    final info = db.select('PRAGMA table_info("folder_meta");');
    final columns = <String>{
      for (final row in info) _asText(row['name']),
    };
    if (!columns.contains('folder_name') || !columns.contains('table_name')) {
      db.execute('drop table if exists folder_meta;');
      return;
    }
    final rows = db.select('select folder_name, table_name from folder_meta;');
    for (final row in rows) {
      final folderName = _asText(row['folder_name']);
      final tableName = _asText(row['table_name']);
      if (folderName.isEmpty ||
          tableName.isEmpty ||
          folderName == tableName ||
          folderName.contains('"')) {
        continue;
      }
      if (!tables.contains(tableName)) {
        continue;
      }
      final existingFolderTableName = findTableNameIgnoreCase(folderName);
      if (existingFolderTableName != null) {
        if (existingFolderTableName.toLowerCase() == tableName.toLowerCase()) {
          continue;
        }
        _ensureFolderTableSchema(db, existingFolderTableName);
        _ensureFolderTableSchema(db, tableName);
        final existingKeys = <String>{};
        final existingRows = db.select("""
            select target, type from "$existingFolderTableName";
          """);
        for (final existingRow in existingRows) {
          final target = _asText(existingRow['target']);
          if (target.isEmpty) {
            continue;
          }
          existingKeys.add('$target|${_asInt(existingRow['type'])}');
        }
        var nextOrder = db.select("""
            SELECT MAX(display_order) AS max_value
            FROM "$existingFolderTableName";
          """).firstOrNull?['max_value'] as int? ?? 0;
        final sourceRows = db.select("""
            select * from "$tableName"
            order by display_order, rowid;
          """);
        for (final sourceRow in sourceRows) {
          final target = _asText(sourceRow['target']);
          final type = _asInt(sourceRow['type']);
          if (target.isEmpty) {
            continue;
          }
          final key = '$target|$type';
          if (existingKeys.contains(key)) {
            continue;
          }
          nextOrder++;
          db.execute("""
              insert into "$existingFolderTableName"
                (target, name, author, type, tags, cover_path, time, display_order)
              values (?, ?, ?, ?, ?, ?, ?, ?);
            """, [
            target,
            _asText(sourceRow['name']),
            _asText(sourceRow['author']),
            type,
            _asText(sourceRow['tags']),
            _asText(sourceRow['cover_path']),
            _asText(sourceRow['time'], getCurTime()),
            nextOrder,
          ]);
          existingKeys.add(key);
        }
        db.execute('drop table if exists "$tableName";');
        tables.remove(tableName);
        continue;
      }
      db.execute('alter table "$tableName" rename to "$folderName";');
      tables.remove(tableName);
      tables.add(folderName);
    }
    db.execute('drop table if exists folder_meta;');
  }

  List<String> _getTablesWithDB([Database? db]) {
    final target = db ?? _activeDb;
    return target
        .select("SELECT name FROM sqlite_master WHERE type='table';")
        .map((element) => element["name"] as String)
        .toList();
  }

  List<String> _getUserTables(Database db) {
    final tables = _getTablesWithDB(db);
    tables.remove('folder_sync');
    tables.remove('folder_order');
    tables.remove('folder_meta');
    return tables;
  }

  bool _folderExistsInDb(String folder, Database db) {
    return _folderTableNameInDb(folder, db) != null;
  }

  List<Database> _dbsForFolder(String folder) {
    return _dbs.where((db) => _folderExistsInDb(folder, db)).toList();
  }

  bool get canCreateInOriginalDatabase => _secondaryDb != null;

  Database _dbForFolderWrite(String folder) {
    final primary = _activeDb;
    if (_folderExistsInDb(folder, primary)) {
      return primary;
    }
    if (_secondaryDb != null && _folderExistsInDb(folder, _secondaryDb!)) {
      return _secondaryDb!;
    }
    return primary;
  }

  void _createFolderTable(Database db, String name) {
    _favoritedTargetsDirty = true;
    db.execute("""
        create table "$name"(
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
      """);
  }

  /// 物理 drop 一张夹表。
  ///
  /// **不要**在这里挂“清组归属”钩子：漫画 reorder 也走 `_dropFolder` 重建物理表，
  /// 那不是语义删除（06 §5.3.8）。语义删除由组服务显式调用。
  void _dropFolder(Database db, String folderName) {
    _favoritedTargetsDirty = true;
    final tableName = _folderTableNameInDb(folderName, db) ?? folderName;
    db.execute('drop table if exists "$tableName";');
    _coverOwnersDirty = true;
    db.execute("""
        delete from folder_order
        where folder_name == ?;
      """, [folderName]);
  }

  /// 主库优先的可见夹名（已按 `folder_order` 排序）。
  ///
  /// 此处只负责夹名枚举与经夹名枚举实现的列表/搜索过滤。按夹名直接调用的公开
  /// 查询（条目、计数、存在性、顺序）及收藏徽标缓存各自检查 pending，不能依赖
  /// 调用方先从此列表取得夹名。
  List<String> _getFolderNameStrings() {
    final folders = <String>{};
    final folderToOrder = <String, int>{};
    for (final db in _dbs) {
      for (final folder in _getFolderRecords(db)) {
        folders.add(folder.folderName);
        final res = db.select("""
            select * from folder_order
            where folder_name == ?;
          """, [folder.folderName]);
        final order =
            res.isNotEmpty ? (res.first["order_value"] as int? ?? 0) : 0;
        folderToOrder.putIfAbsent(folder.folderName, () => order);
        if (db == _db) {
          folderToOrder[folder.folderName] = order;
        }
      }
    }
    final pending = LocalFavoriteGroupService.instance.pendingFolderNames;
    final result = folders.where((name) => !pending.contains(name)).toList();
    result.sort((a, b) {
      final diff = (folderToOrder[a] ?? 0).compareTo(folderToOrder[b] ?? 0);
      if (diff != 0) {
        return diff;
      }
      return a.compareTo(b);
    });
    return result;
  }

  List<String> get folderNames => _getFolderNameStrings();

  /// 新建收藏夹；[groupId] 只决定**新夹**的归属，已有夹的归属不受影响。
  ///
  /// 不传 `groupId`（旧 flat 调用）时新夹进入默认组。
  Future<String> createFolder(
    String name, [
    FavoriteFolderCreateTarget target = FavoriteFolderCreateTarget.current,
    String? groupId,
  ]) {
    return LocalFavoriteGroupService.instance.createFolder(
      name,
      target: target,
      groupId: groupId,
    );
  }

  Future<void> deleteFolder(String name) =>
      LocalFavoriteGroupService.instance.deleteFolder(name);

  Future<void> rename(String oldName, String newName) =>
      LocalFavoriteGroupService.instance.renameFolder(oldName, newName);
}
