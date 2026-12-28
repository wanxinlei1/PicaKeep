import 'dart:convert';
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'download_model.dart';
import 'local_trash_store.dart';

typedef DownloadListSnapshot = ({
  List<Map<String, Object?>> rows,
  int parsed,
  int failed,
  int total,
  int directoryListings,
});

/// Model construction stays on the UI isolate because consumers use app-bound
/// getters. Return control to the event queue after each short CPU slice.
Future<List<T>> buildDownloadListWithFrameBudget<T>({
  required List<Map<String, Object?>> rows,
  required T? Function(Map<String, Object?> row) build,
  required bool Function() isCurrent,
}) async {
  final items = <T>[];
  final slice = Stopwatch()..start();
  for (final row in rows) {
    final item = build(row);
    if (item != null) items.add(item);
    if (slice.elapsedMicroseconds >= 8000) {
      await Future<void>.delayed(Duration.zero);
      if (!isCurrent()) return [];
      slice.reset();
    }
  }
  return isCurrent() ? items : [];
}

/// Opens worker-owned read-only connections. Only paths and plain rows cross
/// isolates; the UI's manager and SQLite handles remain on their owner isolate.
Future<DownloadListSnapshot> readDownloadListInBackground({
  required String root,
  required String databasePath,
  required String trashDatabasePath,
  required String order,
  required String direction,
}) {
  const columns = {
    'id',
    'title',
    'subtitle',
    'time',
    'directory',
    'size',
    'json'
  };
  if (!columns.contains(order) || !{'asc', 'desc'}.contains(direction)) {
    throw ArgumentError('Invalid download list ordering');
  }
  return Isolate.run(() {
    final windowsLibrary =
        p.join(Directory.current.path, 'windows', 'sqlite3.dll');
    if (Platform.isWindows && File(windowsLibrary).existsSync()) {
      open.overrideFor(
          OperatingSystem.windows, () => DynamicLibrary.open(windowsLibrary));
    }
    return readDownloadListHere(
      root: root,
      databasePath: databasePath,
      trashDatabasePath: trashDatabasePath,
      order: order,
      direction: direction,
    );
  });
}

/// Shared worker implementation, exposed for filesystem-boundary tests.
DownloadListSnapshot readDownloadListHere({
  required String root,
  required String databasePath,
  required String trashDatabasePath,
  String order = 'time',
  String direction = 'desc',
}) {
  final db = sqlite3.open(databasePath, mode: OpenMode.readOnly);
  final List<Map<String, Object?>> rows;
  try {
    rows = db
        .select('select * from download order by $order $direction')
        .map((row) => Map<String, Object?>.from(row))
        .toList();
  } finally {
    db.dispose();
  }
  final hidden = _readHiddenIndex(trashDatabasePath);
  final directories = _DownloadDirectories(root);
  final bestRows = <String, Map<String, Object?>>{};
  final bestScores = <String, int>{};
  var parsed = 0;
  var failed = 0;
  for (final row in rows) {
    final id = (row['id'] as String? ?? '').trim();
    final rawDirectory = row['directory'] as String? ?? '';
    final item = parseDownloadedItemRecordJson(
      row['id'] as String,
      row['json'] as String,
      time: DateTime.fromMillisecondsSinceEpoch(row['time'] as int),
      directory: row['directory'] as String?,
    );
    if (item == null) {
      failed++;
      continue;
    }
    parsed++;
    final directory = directories.resolve(id, rawDirectory);
    if (hidden.matchesManagedDownload(
      itemId: id,
      sourceDbPath: databasePath,
      sourceDbId: id,
      sourceDirectory: rawDirectory.isNotEmpty ? rawDirectory : directory,
      originalPath: '$root${Platform.pathSeparator}$directory',
    )) {
      continue;
    }
    final key =
        directory.isNotEmpty ? directory.toLowerCase() : id.toLowerCase();
    final score = downloadRowPriority(id, rawDirectory);
    if (!bestScores.containsKey(key) || score > bestScores[key]!) {
      bestScores[key] = score;
      bestRows[key] = row;
    }
  }
  return (
    rows: bestRows.values.toList(),
    parsed: parsed,
    failed: failed,
    total: rows.length,
    directoryListings: directories.listings,
  );
}

LocalTrashHiddenIndex _readHiddenIndex(String path) {
  final itemIds = <String>{};
  final paths = <String>{};
  final dbIds = <String>{};
  final dbDirectories = <String>{};
  if (File(path).existsSync()) {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      if (db
          .select("select 1 from sqlite_master where type='table' "
              "and name='local_trash'")
          .isNotEmpty) {
        for (final row in db.select(
            'select item_id, original_path, source_db_path, source_db_id, '
            'source_directory from local_trash where state = ?',
            [localTrashStateTrashed])) {
          final id = (row['item_id'] as String? ?? '').trim();
          if (id.isNotEmpty) itemIds.add(id);
          final original = _pathKey(row['original_path'] as String? ?? '');
          if (original.isNotEmpty) paths.add(original);
          final dbPath = row['source_db_path'] as String? ?? '';
          final dbId = (row['source_db_id'] as String? ?? '').trim();
          if (dbPath.trim().isNotEmpty && dbId.isNotEmpty) {
            dbIds.add('${_pathKey(dbPath)}\u0000$dbId');
          }
          final directory = row['source_directory'] as String? ?? '';
          if (dbPath.trim().isNotEmpty && directory.trim().isNotEmpty) {
            dbDirectories
                .add('${_pathKey(dbPath)}\u0000${_pathKey(directory)}');
          }
        }
      }
    } finally {
      db.dispose();
    }
  }
  return LocalTrashHiddenIndex(
    itemIds: itemIds,
    originalPaths: paths,
    sourceDbIds: dbIds,
    sourceDbDirectories: dbDirectories,
  );
}

String _pathKey(String value) => value
    .trim()
    .replaceAll('\\', '/')
    .replaceFirst(RegExp(r'/+$'), '')
    .toLowerCase();

int downloadRowPriority(String rawId, String directory) {
  final id = rawId.trim();
  if (id.isEmpty) return -1;
  final canonical = id.contains('-') ||
      id.startsWith('jm') ||
      id.startsWith('hitomi') ||
      id.startsWith('nhentai') ||
      id.startsWith('Ht') ||
      double.tryParse(id) != null ||
      RegExp(r'^[0-9a-fA-F]{24}$').hasMatch(id);
  return canonical ? (id != directory.trim() ? 2 : 1) : 0;
}

class _DownloadDirectories {
  _DownloadDirectories(this.root);

  final String root;
  Set<String>? _names;
  bool _listed = false;
  final _caseNames = <String, String>{};
  final _caseOrder = <String, int>{};
  final _exists = <String, bool>{};
  int listings = 0;

  bool exists(String relative) {
    if (!_listed) {
      _listed = true;
      listings++;
      try {
        _names = {};
        for (final entity in Directory(root).listSync()) {
          if (entity is! Directory) continue;
          final name = p.basename(entity.path);
          _names!.add(name);
          _caseOrder.putIfAbsent(name.toLowerCase(), () => _caseOrder.length);
          _caseNames.putIfAbsent(name.toLowerCase(), () => name);
        }
      } catch (_) {
        _names = null;
      }
    }
    // Ordinary database rows name direct children. One listing answers all of
    // their existence probes, including absent names, without per-row stat IO.
    if (_names != null && p.basename(relative) == relative) {
      return _names!.contains(relative) ||
          (Platform.isWindows &&
              _caseNames.containsKey(relative.toLowerCase()));
    }
    return _exists.putIfAbsent(relative, () {
      try {
        return Directory('$root${Platform.pathSeparator}$relative')
            .existsSync();
      } catch (_) {
        return false;
      }
    });
  }

  String resolve(String id, String rawDirectory) {
    if (rawDirectory.isNotEmpty && exists(rawDirectory)) return rawDirectory;
    final raw = rawDirectory.trim();
    final sanitized = sanitizeDownloadDirectoryName(raw.isNotEmpty ? raw : id);
    if (exists(sanitized)) return sanitized;
    if (raw.isNotEmpty && raw != sanitized && exists(raw)) return raw;
    final sanitizedKey = sanitized.toLowerCase();
    final rawKey = raw.toLowerCase();
    final first = _caseOrder[sanitizedKey];
    final second = _caseOrder[rawKey];
    if (first != null && (second == null || first <= second)) {
      return _caseNames[sanitizedKey]!;
    }
    return _caseNames[rawKey] ?? sanitized;
  }
}

/// 旧库名称回退。同步和后台读取都先精确匹配原值，再尝试此处的历史别名。
String sanitizeDownloadDirectoryName(String name) {
  final alias = name.trim()
      .replaceAll(RegExp(r'[\u3000-\u303F\uFF00-\uFFEF]'), '_')
      .replaceAll(RegExp(r'[【】《》「」『』〔〕【】〘〙〚〛]'), '_')
      .replaceAll(RegExp(r'[（）]'), '_');
  return sanitizeNewDownloadDirectoryName(alias);
}

/// 新目录保持原有的全角标点。只处理单段名称，不能用于已有路径或根目录。
/// 为去重后缀留出空间，截断时退到 UTF-8 码点边界并重新清理尾部空白。
String sanitizeNewDownloadDirectoryName(String name) {
  var value = name
      .trim()
      .replaceAll(RegExp(r'[<>:"/\\|?*\u0000-\u001F]'), '_');
  const maxBytes = 240;
  final bytes = utf8.encode(value);
  if (bytes.length > maxBytes) {
    var end = maxBytes;
    while ((bytes[end] & 0xc0) == 0x80) {
      end--;
    }
    value = utf8.decode(bytes.sublist(0, end)).trimRight();
  }
  if (value.isEmpty || value == '.' || value == '..') return 'unknown';
  return value;
}
