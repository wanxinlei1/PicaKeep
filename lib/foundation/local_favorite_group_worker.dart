// 收藏分组结构操作的后台行扫描 worker。
//
// 存在的理由：复制收藏夹、以及 prepare 阶段的整夹行摘要，都要把**整张 legacy 夹表**
// 读出来。若在主 isolate 里 `select *` 再拼 JSON，大夹（数千行）会直接卡住界面；
// 06 计划 §5.3.10 要求“源全行快照、摘要/编码、复制及导出扫描在 worker 或有界分批
// 执行”。因此这里把读取、去重合并、摘要、落盘都放到独立 isolate，主 isolate 只拿
// 一个 spill 文件路径 + 行数 + 摘要，再在**单个事务**里插入。
//
// 重要边界：
// - 本文件**不**决定提交语义；它只读 legacy 库、只写一个临时 spill 文件，外加
//   本 isolate 私有的磁盘暂存库（全局排序缓冲，用完即删）。
// - 每个来源都以只读方式打开，不创建 schema、不修复 schema。
// - `IOOverrides` 生效时（测试注入内存文件系统）不 spawn isolate，改为同步执行，
//   否则 override 只在主 isolate 可见。

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

/// 一处夹表来源：某个物理库里的某张表。
///
/// 顺序即优先级：主库在前；同名同规范化类型的行以**先出现者**为准，沿用
/// `LocalFavoritesManager.getAllComics` 的“主库优先”合并口径。
class LocalFavoriteRowSource {
  const LocalFavoriteRowSource({
    required this.databasePath,
    required this.tableName,
    required this.storageRootKey,
    required this.isPrimaryRoot,
  });

  final String databasePath;
  final String tableName;
  final String storageRootKey;
  final bool isPrimaryRoot;
}

/// 一次 spill 的结果。[outputPath] 为空表示只算摘要、不落盘。
class LocalFavoriteRowSpill {
  const LocalFavoriteRowSpill({
    required this.outputPath,
    required this.rowCount,
    required this.uniqueRowCount,
    required this.digest,
  });

  final String? outputPath;

  /// 读到的物理行数（跨来源累加，含重复作品）。
  final int rowCount;

  /// 按 `(target, 规范化 type)` 去重后的行数。
  final int uniqueRowCount;

  /// 对全部访问到的行（含顺序）取的 sha256；用于 prepared 摘要比对。
  final String digest;

  bool get isEmpty => uniqueRowCount == 0;
}

/// legacy 夹表的固定列序；spill 文件按此顺序写 JSON 数组。
const List<String> localFavoriteRowColumns = <String>[
  'target',
  'name',
  'author',
  'type',
  'tags',
  'cover_path',
  'time',
  'display_order',
];

/// 读取并（可选）落盘一次逻辑夹的合并快照。
///
/// [outputPath] 非空时写“每行一个 JSON 数组”的 spill 文件；分行格式让写端能用
/// `writeStringSync` 顺序追加，读端可以逐行流式插入，不必把整份快照再读成一个大
/// 字符串。
Future<LocalFavoriteRowSpill> spillLocalFavoriteFolderRows({
  required List<LocalFavoriteRowSource> sources,
  required String? outputPath,
  int pageSize = 200,
}) async {
  final request = (
    sources: <_SpillSource>[
      for (final source in sources)
        (
          databasePath: source.databasePath,
          tableName: source.tableName,
          isPrimaryRoot: source.isPrimaryRoot,
        ),
    ],
    outputPath: outputPath,
    pageSize: pageSize < 1 ? 1 : pageSize,
  );
  if (IOOverrides.current != null) {
    return _spillRows(request);
  }
  return Isolate.run(
    () => _spillRows(request),
    debugName: 'picakeep-favorite-group-scan',
  );
}

typedef _SpillSource = ({
  String databasePath,
  String tableName,
  bool isPrimaryRoot,
});

typedef _SpillRequest = ({
  List<_SpillSource> sources,
  String? outputPath,
  int pageSize,
});

LocalFavoriteRowSpill _spillRows(_SpillRequest request) {
  _configureWindowsSqlite();
  final digestSink = _DigestSink();
  var rowCount = 0;

  RandomAccessFile? sink;
  final outputPath = request.outputPath;
  if (outputPath != null) {
    final file = File(outputPath);
    file.parent.createSync(recursive: true);
    sink = file.openSync(mode: FileMode.write);
  }
  // 全局排序缓冲：本 isolate 私有的磁盘暂存库，用完即删。
  //
  // 为什么必须落磁盘而不是内存表：一次复制可能是数千行，把所有来源的行先读进
  // Dart 列表再 `sort()` 会让大夹整表驻留内存，也正是本 worker 存在的理由。
  Directory? scratch;
  Database? stage;
  String? stagePath;
  try {
    scratch = Directory.systemTemp.createTempSync('pk_fav_scan_');
    stagePath = p.join(scratch.path, 'stage.db');
    stage = sqlite3.open(stagePath);
    stage.execute('''
      CREATE TABLE rows(
        target TEXT NOT NULL,
        type_key TEXT NOT NULL,
        display_order INTEGER NOT NULL,
        original_order INTEGER NOT NULL,
        time_sort BLOB NOT NULL,
        payload TEXT NOT NULL,
        PRIMARY KEY (target, type_key)
      );
    ''');

    // ── 1. 逐来源分页读入 stage ──
    //
    // `INSERT OR IGNORE` 配合 (target, type_key) 主键，让**先出现的来源**赢；
    // sources 的顺序即优先级（主库在前），与 `getAllComics` 的"主库优先"一致。
    //
    // 整个填充包在**一个事务**里：stage 是本 isolate 私有的临时库、不是业务写，
    // 所以不受"每个物理库单事务"的约束，但同样需要——否则每行一次隐式 commit，
    // 数千行就是数千次 fsync，比同步阻塞界面还慢。
    var firstOrdinal = 0;
    stage.execute('BEGIN');
    try {
      final insert = stage.prepare(
        'INSERT OR IGNORE INTO rows'
        '(target, type_key, display_order, original_order, time_sort, payload)'
        ' VALUES(?,?,?,?,?,?)',
      );
      try {
        for (final source in request.sources) {
          final Database db;
          try {
            db = sqlite3.open(source.databasePath, mode: OpenMode.readOnly);
          } catch (_) {
            // 来源库此刻不可读：跳过，由调用方按行数/摘要判定"与 prepared 不一致"。
            continue;
          }
          try {
            if (!_hasTable(db, source.tableName)) continue;
            final quoted = source.tableName.replaceAll('"', '""');
            var offset = 0;
            while (true) {
              // 有界分批读：每次只 materialize pageSize 行，避免大夹整表驻留内存。
              final rows = db.select(
                'SELECT * FROM "$quoted" ORDER BY display_order, rowid '
                'LIMIT ? OFFSET ?',
                [request.pageSize, offset],
              );
              if (rows.isEmpty) break;
              offset += rows.length;
              for (final row in rows) {
                final values = _rowValues(row);
                rowCount++;
                final target = values[0]?.toString() ?? '';
                final rawTime = values[6]?.toString() ?? '';
                // `_rowValues` 的第 7 项由 `readInt` 产出，必为 int。
                final displayOrder = values[7] as int;
                insert.execute(<Object?>[
                  target,
                  canonicalFavoriteRowTypeKey(values[3]),
                  displayOrder,
                  // `original_order` 存的是**首次读入的全局序号**（firstOrdinal），
                  // 不是源库里的 display_order：它只用来在 display_order 与 time
                  // 都相等时给一个稳定、可复现的兜底次序。
                  firstOrdinal++,
                  // 排序键：UTF-16 code unit 序列，每 unit 两字节大端。
                  //
                  // `getAllComics` 用 Dart 的 `String.compareTo`（UTF-16 code unit
                  // 字典序）。SQLite 的 `TEXT COLLATE BINARY` 比的是 **UTF-8 字节**，
                  // 对"非 ASCII 补充字符 vs BMP 高位"的次序并不等价，所以不能直接
                  // 拿 time 列排序。正常 ISO 时间全是 ASCII，两种比法结果相同；但空
                  // 串/非法 time 要求**原样参与、不 parse**，只有按 code unit 排才与 UI
                  // 严格一致。
                  _timeSortKey(rawTime),
                  jsonEncode(values),
                ]);
              }
              if (rows.length < request.pageSize) break;
            }
          } finally {
            db.dispose();
          }
        }
      } finally {
        insert.dispose();
      }
      stage.execute('COMMIT');
    } catch (_) {
      try {
        stage.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }

    // ── 2. 按全局排序取出并重编号 ──
    //
    // 与 `getAllComics` 完全同序：先 `display_order` 升序，同序再按 `time`
    // （Dart `String.compareTo`，即上面的 time_sort）。`original_order` 只在该
    // 两键都相等时兜底，保证结果稳定、可复现。
    //
    // 这里同样**分页**取：stage 落磁盘的意义就是不让整夹结果集再被一次性拉回
    // Dart；`OFFSET` 配合同一个确定性排序键，翻页之间不会漂移（stage 在本事务
    // 之后是只读的）。
    stage.execute(
      'CREATE INDEX rows_order ON rows'
      ' (display_order, time_sort, original_order)',
    );
    var uniqueRowCount = 0;
    var orderedOffset = 0;
    while (true) {
      final ordered = stage.select(
        'SELECT payload FROM rows'
        ' ORDER BY display_order, time_sort, original_order'
        ' LIMIT ? OFFSET ?',
        [request.pageSize, orderedOffset],
      );
      if (ordered.isEmpty) break;
      orderedOffset += ordered.length;
      for (final row in ordered) {
        final decoded = jsonDecode(row['payload'] as String) as List;
        final values = List<Object?>.of(decoded)..[7] = uniqueRowCount;
        uniqueRowCount++;
        final encoded = jsonEncode(values);
        digestSink.add('$encoded\n');
        sink?.writeStringSync('$encoded\n');
      }
      if (ordered.length < request.pageSize) break;
    }
    return LocalFavoriteRowSpill(
      outputPath: outputPath,
      rowCount: rowCount,
      uniqueRowCount: uniqueRowCount,
      digest: digestSink.digest(),
    );
  } finally {
    // 三层嵌套 finally：每个句柄都必须各自关掉，前一个关失败不能把后一个的清理
    // 也跳过（磁盘错误让 `closeSync` 抛时，stage 仍要 dispose、scratch 仍要删）。
    // scratch 删除失败只吞掉自身——它是私有临时目录，绝不能覆盖真正的业务异常；
    // 也**不碰** outputPath：那是调用方要用的 durable 产物。
    try {
      sink?.closeSync();
    } finally {
      try {
        stage?.dispose();
      } finally {
        if (scratch != null) {
          try {
            if (scratch.existsSync()) scratch.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
    }
  }
}

void _configureWindowsSqlite() {
  // 与 `migration_metadata_reader.dart` 同一约定：Windows 下测试使用仓库内
  // `windows/sqlite3.dll`；打包桌面端则该文件不存在，走 sqlite3 默认加载。
  if (!Platform.isWindows) return;
  final library = File('${Directory.current.path}/windows/sqlite3.dll');
  if (!library.existsSync()) return;
  final path = library.absolute.path;
  open.overrideFor(OperatingSystem.windows, () => DynamicLibrary.open(path));
}

/// 把 `time` 原文编成可与 Dart `String.compareTo` 判等的排序键。
///
/// `getAllComics` 用 `String.compareTo`：**UTF-16 code unit 字典序**。SQLite 的
/// `COLLATE BINARY` 比的是 UTF-8 字节，两者对"非 ASCII 补充字符（如 emoji，走代理对、
/// UTF-8 四字节）vs BMP 高位（如 U+FF01，UTF-8 三字节）"的次序**并不等价**。
///
/// 正常 ISO 时间全是 ASCII，两种比法结果一样；但既定要求是"空串/非法 time 原样参与、
/// 不 parse"，脏数据里就可能有非 ASCII，所以这里按 code unit 逐位展开成定长大端字节，
/// 让 SQLite 的字节序恰好等于 code unit 序。每个 unit 固定两字节，因此前缀关系的
/// 比较也与 `compareTo` 一致（短者小）。
///
/// 有界：每行只多 2×len(time) 字节，不改变原始 `time` 列与 8 值本身。
Uint8List _timeSortKey(String rawTime) {
  final units = rawTime.codeUnits;
  final key = Uint8List(units.length * 2);
  for (var i = 0; i < units.length; i++) {
    final unit = units[i];
    key[i * 2] = (unit >> 8) & 0xff;
    key[i * 2 + 1] = unit & 0xff;
  }
  return key;
}

bool _hasTable(Database db, String tableName) {
  final rows = db.select(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
    [tableName],
  );
  return rows.isNotEmpty;
}

List<Object?> _rowValues(Row row) {
  Object? read(String column) {
    try {
      return row[column];
    } catch (_) {
      return null;
    }
  }

  int readInt(String column, [int fallback = 0]) {
    final value = read(column);
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? fallback;
  }

  return <Object?>[
    read('target')?.toString() ?? '',
    read('name')?.toString() ?? '',
    read('author')?.toString() ?? '',
    readInt('type'),
    read('tags')?.toString() ?? '',
    read('cover_path')?.toString() ?? '',
    read('time')?.toString() ?? '',
    readInt('display_order'),
  ];
}

/// 与 [ComicSourceTypeRegistry.canonicalIdentityOf]（收藏侧）同一口径。
///
/// 复制去重、镜像行与摘要都依赖这个映射：两处口径一旦漂移，同一作品会在副本里
/// 出现两次（或副本少行），因此这里单独成函数并保留测试锚点。
String canonicalFavoriteRowTypeKey(Object? rawType) {
  final type = rawType is int ? rawType : int.tryParse('$rawType') ?? 0;
  if (type == 9 || type == 'pixiv'.hashCode) return 'type:9';
  const builtInCustom = <int, String>{7: 'copy_manga', 8: 'Komiic'};
  final builtIn = builtInCustom[type];
  if (builtIn != null) return 'custom:$builtIn';
  for (final sourceKey in const ['copy_manga', 'Komiic', 'ikmmh', 'baozi']) {
    if (type == sourceKey.hashCode) return 'custom:$sourceKey';
  }
  return 'type:$type';
}

/// 单物理库内“用一个事务把 spill 行写入目标夹表”。
///
/// 为什么在 worker 里做：整夹复制可能是数千行。若在主 isolate 的 `BEGIN IMMEDIATE`
/// 里逐行插，界面会整段冻结；而把事务拆成多批 autocommit 又违反“每个物理库单事务”
/// （06 §5.3.6、§5.4.2）。折中做法是**把事务整体搬进 worker**：worker 自己开连接、
/// 自己 BEGIN/COMMIT，主 isolate 只收进度与结果。
///
/// [replaceExisting] 为 true 时先 drop 再建表（复制新夹）；false 时向既有夹追加
/// （镜像/恢复）。两种都在**同一个**事务里。
Future<LocalFavoriteRowApplyResult> applyLocalFavoriteRows({
  required String databasePath,
  required String folderName,
  required String spillPath,
  required bool replaceExisting,
  int batchSize = 200,
  bool keepSpill = false,
  void Function(int completed)? onProgress,
}) async {
  final request = (
    databasePath: databasePath,
    folderName: folderName,
    spillPath: spillPath,
    replaceExisting: replaceExisting,
    batchSize: batchSize < 1 ? 1 : batchSize,
    keepSpill: keepSpill,
  );
  if (IOOverrides.current != null) {
    return _applyRows(request, onProgress: onProgress);
  }
  if (onProgress == null) {
    return Isolate.run(
      () => _applyRows(request),
      debugName: 'picakeep-favorite-group-apply',
    );
  }
  // 需要进度时用显式 port：Isolate.run 无法回调主 isolate。
  final replies = ReceivePort();
  final finished = Completer<LocalFavoriteRowApplyResult>();
  Object? callbackError;
  StackTrace? callbackStack;
  late final StreamSubscription<dynamic> subscription;
  subscription = replies.listen((message) {
    if (finished.isCompleted) return;
    if (message is List && message.length == 2 && message[0] == 'progress') {
      if (callbackError != null) return;
      try {
        onProgress(message[1] as int);
      } catch (error, stack) {
        callbackError = error;
        callbackStack = stack;
      }
    } else if (message is List && message.length == 2 && message[0] == 'done') {
      final value = message[1] as Map;
      finished.complete(LocalFavoriteRowApplyResult(
        insertedRows: value['inserted'] as int? ?? 0,
        totalRows: value['rows'] as int? ?? 0,
        digest: value['digest'] as String? ?? '',
      ));
    } else if (message is List &&
        message.length == 3 &&
        message[0] == 'error') {
      finished.completeError(
          RemoteError(message[1] as String, message[2] as String));
    } else if (message == null) {
      finished.completeError(StateError('收藏夹复制 worker 意外退出'));
    }
  });
  try {
    await Isolate.spawn<(SendPort, _ApplyRequest)>(
      _applyRowsInWorker,
      (replies.sendPort, request),
      debugName: 'picakeep-favorite-group-apply',
      onError: replies.sendPort,
      onExit: replies.sendPort,
      errorsAreFatal: true,
    );
    final result = await finished.future;
    if (callbackError != null) {
      Error.throwWithStackTrace(callbackError!, callbackStack!);
    }
    return result;
  } finally {
    await subscription.cancel();
    replies.close();
  }
}

class LocalFavoriteRowApplyResult {
  const LocalFavoriteRowApplyResult({
    required this.insertedRows,
    required this.totalRows,
    required this.digest,
  });

  final int insertedRows;
  final int totalRows;
  final String digest;
}

Future<({String digest, int rows})> validateLocalFavoriteSpill(
    String spillPath) async {
  if (IOOverrides.current != null) return _validateSpill(spillPath);
  return Isolate.run(
    () => _validateSpill(spillPath),
    debugName: 'picakeep-favorite-group-spill-check',
  );
}

({String digest, int rows}) _validateSpill(String spillPath) {
  final file = File(spillPath);
  if (!file.existsSync()) {
    throw FileSystemException('复制快照不存在', spillPath);
  }
  final collector = _DigestCollector();
  final digestSink = sha256.startChunkedConversion(collector);
  final source = file.openSync(mode: FileMode.read);
  var rows = 0;
  var lastByte = -1;
  try {
    while (true) {
      final chunk = source.readSync(64 * 1024);
      if (chunk.isEmpty) break;
      digestSink.add(chunk);
      for (final byte in chunk) {
        if (byte == 0x0a) rows++;
        lastByte = byte;
      }
    }
  } finally {
    source.closeSync();
  }
  digestSink.close();
  if (lastByte >= 0 && lastByte != 0x0a) rows++;
  return (digest: collector.value.toString(), rows: rows);
}

typedef _ApplyRequest = ({
  String databasePath,
  String folderName,
  String spillPath,
  bool replaceExisting,
  int batchSize,
  bool keepSpill,
});

void _applyRowsInWorker((SendPort, _ApplyRequest) message) {
  final (reply, request) = message;
  try {
    final result = _applyRows(
      request,
      onProgress: (completed) => reply.send(<Object>['progress', completed]),
    );
    reply.send(<Object>[
      'done',
      <String, Object?>{
        'inserted': result.insertedRows,
        'rows': result.totalRows,
        'digest': result.digest,
      }
    ]);
  } catch (error, stack) {
    reply.send(<Object>['error', error.toString(), stack.toString()]);
  }
}

LocalFavoriteRowApplyResult _applyRows(
  _ApplyRequest request, {
  void Function(int completed)? onProgress,
}) {
  _configureWindowsSqlite();
  final database = sqlite3.open(request.databasePath);
  try {
    database.execute('PRAGMA busy_timeout = 5000');
    database.execute('BEGIN IMMEDIATE');
    try {
      final quoted = request.folderName.replaceAll('"', '""');
      if (request.replaceExisting) {
        database.execute('DROP TABLE IF EXISTS "$quoted"');
      }
      database.execute('''
        CREATE TABLE IF NOT EXISTS "$quoted"(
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
      ''');
      final statement = database.prepare(
        'insert or replace into "$quoted" '
        '(target, name, author, type, tags, cover_path, time, display_order) '
        'values (?, ?, ?, ?, ?, ?, ?, ?)',
      );
      var inserted = 0;
      var total = 0;
      final digestSink = _DigestSink();
      try {
        final lines = File(request.spillPath).readAsLinesSync();
        for (final line in lines) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          final decoded = jsonDecode(trimmed);
          if (decoded is! List || decoded.length != 8) {
            throw const FormatException('复制快照包含无效行');
          }
          final values = List<Object?>.of(decoded)..[7] = inserted;
          digestSink.add('${jsonEncode(values)}\n');
          statement.execute(values);
          inserted++;
          total = inserted;
          if (inserted % request.batchSize == 0) onProgress?.call(inserted);
        }
      } finally {
        statement.dispose();
      }
      final digest = digestSink.digest();
      database.execute('COMMIT');
      if (!request.keepSpill) {
        try {
          File(request.spillPath).deleteSync();
        } catch (_) {}
      }
      return LocalFavoriteRowApplyResult(
        insertedRows: inserted,
        totalRows: total,
        digest: digest,
      );
    } catch (_) {
      try {
        database.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }
  } finally {
    database.dispose();
  }
}

/// 增量 sha256：逐行喂入，整份快照不以字符串形式驻留。
///
/// 摘要只覆盖**去重后**的行（与 spill 文件内容一一对应），因此“prepared 摘要”
/// 与“恢复时重算的摘要”可以直接判等，而不受多读一次重复行的影响。
class _DigestSink {
  _DigestSink() {
    _sink = sha256.startChunkedConversion(_collector);
  }

  late final ByteConversionSink _sink;
  final _DigestCollector _collector = _DigestCollector();

  void add(String value) => _sink.add(utf8.encode(value));

  String digest() {
    _sink.close();
    return _collector.value.toString();
  }
}

/// `startChunkedConversion` 的出口：只留最后一个（即唯一一个）摘要。
class _DigestCollector implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
