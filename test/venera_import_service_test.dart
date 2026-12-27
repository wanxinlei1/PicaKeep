/// venera `.venera` 包导入执行层（`VeneraImportService`）的契约测试。
///
/// 覆盖：
/// - 三条整体失败路径：文件不存在 / 不是 zip / 空包；
/// - 历史导入的类型映射、`ep`/`page` 同值搬运、旧包不回退新进度；
/// - 图片收藏按章节展开、`ep == 0` 映射成第 1 话；
/// - cookie 分发到 5 个源库；
/// - 重复导入幂等。
///
/// 历史库用 [HistoryManager.withDatabasesForTesting] 注入内存库：被测服务通过
/// 单例 `HistoryManager()` 取库，内存库既能隔离用例，又不会在 Windows 上留下
/// 文件句柄阻塞临时目录清理。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_type_registry.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:picakeep/foundation/cover_owner_bindings.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorites.dart';
import 'package:picakeep/foundation/source_type_index.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';
import 'package:picakeep/foundation/venera_download_list.dart';
import 'package:picakeep/foundation/venera_import_service.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

/// 测试期间创建过的临时目录，`tearDown` 里统一兜底清理。
final List<Directory> _temporaryDirectories = <Directory>[];

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;

  Future<String> directory(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => directory('cache');
  @override
  Future<String?> getApplicationSupportPath() => directory('support');
}

/// 用真实 SQLite 写一个临时库，返回读完的字节。
Uint8List _buildSqliteDb(void Function(Database db) fill) {
  final dir = Directory.systemTemp.createTempSync('pk_venera_db_');
  _temporaryDirectories.add(dir);
  final path = p.join(dir.path, 'x.db');
  final db = sqlite3.open(path);
  try {
    fill(db);
  } finally {
    db.dispose();
  }
  final bytes = File(path).readAsBytesSync();
  try {
    dir.deleteSync(recursive: true);
  } on FileSystemException {
    // Windows 上偶发句柄延迟释放；残留目录交给系统临时目录清理。
  }
  return bytes;
}

/// 按 venera 的包布局组装一个 `.venera` zip。
Uint8List _buildVeneraZip({
  Uint8List? historyDb,
  Uint8List? favoriteDb,
  Uint8List? cookieDb,
  Map<String, Uint8List>? comicSource,
  String? appdataJson,
}) {
  final archive = Archive();
  void add(String name, Uint8List bytes) =>
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
  if (historyDb != null) add('history.db', historyDb);
  if (favoriteDb != null) add('local_favorite.db', favoriteDb);
  if (cookieDb != null) add('cookie.db', cookieDb);
  if (appdataJson != null) add('appdata.json', utf8.encode(appdataJson));
  comicSource?.forEach((key, value) => add('comic_source/$key', value));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

const String _historyTableSql = '''
CREATE TABLE history (
  id TEXT,
  title TEXT,
  subtitle TEXT,
  cover TEXT,
  time INTEGER,
  type INTEGER,
  ep INTEGER,
  page INTEGER,
  readEpisode TEXT,
  max_page INTEGER,
  chapter_group INTEGER
)
''';

const String _imageFavoriteTableSql = '''
CREATE TABLE image_favorites (
  id TEXT,
  title TEXT,
  sub_title TEXT,
  author TEXT,
  tags TEXT,
  translated_tags TEXT,
  time INTEGER,
  max_page INTEGER,
  source_key TEXT,
  image_favorites_ep TEXT,
  other TEXT
)
''';

/// 造一个 history.db；[withImageFavorites] 为 false 模拟没有该表的老版本包。
Uint8List _buildHistoryDb({
  required List<List<Object?>> historyRows,
  bool withImageFavorites = true,
  List<List<Object?>> imageFavoriteRows = const <List<Object?>>[],
}) {
  return _buildSqliteDb((db) {
    db.execute(_historyTableSql);
    for (final row in historyRows) {
      db.execute(
        'INSERT INTO history (id, title, subtitle, cover, time, type, ep, '
        'page, readEpisode, max_page, chapter_group) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        row,
      );
    }
    if (!withImageFavorites) return;
    db.execute(_imageFavoriteTableSql);
    for (final row in imageFavoriteRows) {
      db.execute(
        'INSERT INTO image_favorites (id, title, sub_title, author, tags, '
        'translated_tags, time, max_page, source_key, image_favorites_ep, '
        'other) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        row,
      );
    }
  });
}

/// 把包写到临时根目录并调用真实导入入口。
Future<UserDataTransferResult> _import(
  Directory root,
  String fileName,
  Uint8List bytes,
) {
  final file = File(p.join(root.path, fileName));
  file.writeAsBytesSync(bytes, flush: true);
  return UserDataTransfer.importVenera(file.path);
}

/// 一个注册 `jm` 源 key 的 `.js` 条目，供 `'jm'.hashCode` 形态的 type 反查。
///
/// 形状按 venera 真实源文件来写（`class X extends ComicSource`），否则会是
/// 「不是可安装的源」的形态，测试就测不到真正的代码路径。
Uint8List get _jmJsSource => Uint8List.fromList(
      utf8.encode('class Jm extends ComicSource { key = "jm"; }'),
    );

/// 初始化本地收藏链路（与 V10 相同的前置）。
Future<LocalFavoritesManager> _initFavorites(String dataPath) async {
  final manager = LocalFavoritesManager();
  await LocalFavoriteGroupService.instance.debugReset();
  await LocalFavoriteGroupService.instance.init(
    dataRoots: <String>[dataPath],
    groupRootPath: p.join(dataPath, 'groups'),
    contextIndexDirectory: p.join(dataPath, 'pending-context'),
  );
  await manager.init(dataRoots: <String>[dataPath]);
  return manager;
}

/// 造一个 local_favorite.db：固定一个收藏夹「我的收藏」+ 逐行 (id, name, type)。
///
/// [coverPath] 可按条目 id 指定封面地址；不传时沿用 `cover/<id>.jpg`。
Uint8List _buildFavoriteDb(
  List<(String, String, int)> rows, {
  String Function(String id)? coverPath,
}) {
  return _buildSqliteDb((db) {
    db.execute(
      'CREATE TABLE folder_order (folder_name TEXT, order_value INTEGER)',
    );
    db.execute(
      'CREATE TABLE folder_sync (folder_name TEXT, source_key TEXT, '
      'source_folder TEXT)',
    );
    db.execute(
      'CREATE TABLE "我的收藏" (id TEXT, name TEXT, author TEXT, '
      'cover_path TEXT, type INTEGER, tags TEXT, display_order INTEGER)',
    );
    db.execute(
      'INSERT INTO folder_order (folder_name, order_value) VALUES (?, ?)',
      <Object?>['我的收藏', 0],
    );
    var order = 0;
    for (final (id, name, type) in rows) {
      db.execute(
        'INSERT INTO "我的收藏" (id, name, author, cover_path, type, tags, '
        'display_order) VALUES (?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          id,
          name,
          '',
          coverPath?.call(id) ?? 'cover/$id.jpg',
          type,
          '[]',
          order++,
        ],
      );
    }
  });
}

/// 读「我的收藏」夹里的行（用独立连接，避免持有收藏管理器的事务）。
List<Row> _readFavoriteRows(String dataPath) {
  final db = sqlite3.open(p.join(dataPath, 'local_favorite.db'));
  try {
    return db.select('SELECT * FROM "我的收藏"');
  } finally {
    db.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 生产代码与测试辅助函数都直接用 `package:sqlite3`；Windows 测试机必须把
  // 原生库指到仓库自带的 DLL，否则 `sqlite3.open` 抛 "DynamicLibrary not found"。
  if (Platform.isWindows) {
    sqlite_open.open.overrideFor(
      sqlite_open.OperatingSystem.windows,
      () => DynamicLibrary.open(
        p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
      ),
    );
  }

  late Directory root;
  late String dataPath;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_venera_import_test_');
    PathProviderPlatform.instance = _Paths(root);
    await App.init(dataPathOverride: p.join(root.path, 'data'));
    dataPath = App.dataPath;
  });

  setUp(() async {
    final dir = Directory(dataPath);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);

    // 持久化索引是文件级全局状态：每个用例从「空表」开始，避免上个用例的
    // type→源 记录让本用例反查出意外的显示名。
    SourceTypeIndex.resetForTesting();
    ComicSourceTypeRegistry.invalidateCaches();

    // 每个用例一份干净的历史库；`VeneraImportService` 只通过单例工厂取库，
    // 因此必须把 cache 指向测试实例。
    HistoryManager.cache?.dispose();
    HistoryManager.cache = HistoryManager.withDatabasesForTesting(
      sqlite3.openInMemory(),
    );
  });

  tearDown(() async {
    HistoryManager.cache?.dispose();
    HistoryManager.cache = null;
    SourceTypeIndex.resetForTesting();
    ComicSourceTypeRegistry.invalidateCaches();

    // 收藏夹链路的句柄与 sidecar 必须在本轮临时目录删除前收敛；未初始化时
    // 这些调用都是空操作。
    await LocalFavoriteGroupService.instance.dispose();
    await LocalFavoriteGroupService.instance.debugReset();
    final favoritesManager = LocalFavoritesManager.cache;
    if (favoritesManager != null) {
      await favoritesManager.dispose();
      LocalFavoritesManager.cache = null;
    }
    await coverOwnerBindingsSettledForTesting();
    final ledgerPath = p.join(dataPath, 'cover_lifecycle', 'ledger.db');
    if (File(ledgerPath).existsSync()) {
      try {
        await (await CoverLifecycleStore.forCurrentRoot()).close();
      } catch (_) {
        // 账本已关闭或从未真正打开；不阻塞临时目录清理。
      }
    }

    for (final directory in _temporaryDirectories) {
      try {
        if (directory.existsSync()) directory.deleteSync(recursive: true);
      } on FileSystemException {
        // 交给系统临时目录清理。
      }
    }
    _temporaryDirectories.clear();

    final dir = Directory(dataPath);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });

  tearDownAll(() async {
    HistoryManager.cache?.dispose();
    HistoryManager.cache = null;
    try {
      if (await root.exists()) await root.delete(recursive: true);
    } on FileSystemException {
      // 交给系统临时目录清理。
    }
  });

  test('V1 文件不存在：ok=false 且提示文件不存在', () async {
    final result =
        await UserDataTransfer.importVenera(p.join(root.path, 'nope.venera'));

    expect(result.ok, isFalse);
    expect(result.message, contains('文件不存在'));
  });

  test('V2 不是 zip：ok=false 且提示无法解压', () async {
    final result = await _import(
      root,
      'not_zip.venera',
      Uint8List.fromList(<int>[1, 2, 3]),
    );

    expect(result.ok, isFalse);
    expect(result.message, contains('无法解压'));
  });

  test('V3 空包：合法 zip 但无已知键，ok=false', () async {
    final emptyZip = Uint8List.fromList(ZipEncoder().encode(Archive()));
    final result = await _import(root, 'empty.venera', emptyZip);

    expect(result.ok, isFalse);
    expect(result.message, contains('没有任何可导入的数据'));
  });

  test('V4 历史导入：type 映射为 jm 内置枚举，ep/page 同值搬运', () async {
    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>[
          'h1',
          '标题一',
          '',
          '',
          1700000000,
          'jm'.hashCode,
          3,
          5,
          null,
          50,
          0,
        ],
        <Object?>[
          'h2',
          '标题二',
          '',
          '',
          1700000100,
          'jm'.hashCode,
          0,
          0,
          null,
          0,
          0,
        ],
      ],
      withImageFavorites: false,
    );
    final result = await _import(
      root,
      'history.venera',
      _buildVeneraZip(
        historyDb: historyDb,
        comicSource: <String, Uint8List>{'jm.js': _jmJsSource},
      ),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final db = HistoryManager().database;
    final first =
        db.select('SELECT * FROM history WHERE target = ?', <Object?>['h1']);
    expect(first.length, 1);
    expect(first.single['target'], 'h1');
    expect(first.single['type'], 2);
    expect(first.single['ep'], 3);
    expect(first.single['page'], 5);

    final second =
        db.select('SELECT * FROM history WHERE target = ?', <Object?>['h2']);
    expect(second.length, 1);
    expect(second.single['type'], 2);
    expect(second.single['ep'], 0);
    expect(second.single['page'], 0);
  });

  test('V5 旧包不回退本机更新的进度', () async {
    final db = HistoryManager().database;
    db.execute(
      'INSERT INTO history(target, title, subtitle, cover, time, type, ep, '
      'page, readEpisode, max_page) VALUES(?,?,?,?,?,?,?,?,?,?)',
      <Object?>['h1', '本机记录', '', '', 2000, 2, 9, 9, '', 100],
    );

    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>[
          'h1',
          '包内旧记录',
          '',
          '',
          1000,
          'jm'.hashCode,
          1,
          1,
          null,
          20,
          0,
        ],
      ],
      withImageFavorites: false,
    );
    final result = await _import(
      root,
      'old_history.venera',
      _buildVeneraZip(
        historyDb: historyDb,
        comicSource: <String, Uint8List>{'jm.js': _jmJsSource},
      ),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final rows =
        db.select('SELECT * FROM history WHERE target = ?', <Object?>['h1']);
    expect(rows.single['time'], 2000);
    expect(rows.single['ep'], 9);
    expect(rows.single['page'], 9);
    expect(rows.single['title'], '本机记录');
  });

  test('V6 图片收藏展开：每张图一行，(ep,page) 正确且 other 标记来源', () async {
    final epJson = jsonEncode(<Map<String, Object?>>[
      <String, Object?>{
        'ep': 2,
        'eid': 'e1',
        'epName': '第2话',
        'maxPage': 10,
        'imageFavorites': <Map<String, Object?>>[
          <String, Object?>{'page': 1, 'imageKey': 'k1'},
          <String, Object?>{'page': 3, 'imageKey': 'k3'},
        ],
      },
    ]);
    final historyDb = _buildHistoryDb(
      historyRows: const <List<Object?>>[],
      imageFavoriteRows: <List<Object?>>[
        <Object?>[
          'img1',
          '图片标题',
          '副标题',
          '作者甲',
          '[]',
          '[]',
          1700000000,
          10,
          'jm',
          epJson,
          '{}',
        ],
      ],
    );
    final result = await _import(
      root,
      'image_favorites.venera',
      _buildVeneraZip(
        historyDb: historyDb,
        comicSource: <String, Uint8List>{'jm.js': _jmJsSource},
      ),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final rows = HistoryManager()
        .database
        .select('SELECT * FROM image_favorites ORDER BY ep, page');
    expect(rows.length, 2);
    expect(
      rows.map((row) => <Object?>[row['ep'], row['page']]).toList(),
      equals(<List<Object?>>[
        <Object?>[2, 1],
        <Object?>[2, 3],
      ]),
    );
    for (final row in rows) {
      expect(row['cover'], '');
      final other = jsonDecode(row['other'] as String) as Map<String, dynamic>;
      expect(other['veneraImport'], isTrue);
    }
    final firstOther =
        jsonDecode(rows.first['other'] as String) as Map<String, dynamic>;
    expect(firstOther['imageKey'], 'k1');
    expect(firstOther['epName'], '第2话');
  });

  test('V7 图片收藏 ep==0 映射为第 1 话', () async {
    final epJson = jsonEncode(<Map<String, Object?>>[
      <String, Object?>{
        'ep': 0,
        'eid': 'e0',
        'epName': '第一话',
        'maxPage': 5,
        'imageFavorites': <Map<String, Object?>>[
          <String, Object?>{'page': 2, 'imageKey': 'k0'},
        ],
      },
    ]);
    final historyDb = _buildHistoryDb(
      historyRows: const <List<Object?>>[],
      imageFavoriteRows: <List<Object?>>[
        <Object?>[
          'img0',
          '零话标题',
          '',
          '',
          '[]',
          '[]',
          1700000001,
          5,
          'jm',
          epJson,
          '{}',
        ],
      ],
    );
    final result = await _import(
      root,
      'image_favorites_ep0.venera',
      _buildVeneraZip(
        historyDb: historyDb,
        comicSource: <String, Uint8List>{'jm.js': _jmJsSource},
      ),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final rows =
        HistoryManager().database.select('SELECT * FROM image_favorites');
    expect(rows.length, 1);
    expect(rows.single['ep'], 1);
    expect(rows.single['page'], 2);
  });

  test('V8 cookie 分发到 5 个源库', () async {
    final cookieDb = _buildSqliteDb((db) {
      db.execute('CREATE TABLE cookies (host TEXT, value TEXT)');
      db.execute(
        'INSERT INTO cookies (host, value) VALUES (?, ?)',
        <Object?>['example.com', 'cookie-value'],
      );
    });
    final result = await _import(
      root,
      'cookie.venera',
      _buildVeneraZip(cookieDb: cookieDb),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final targets = <String>[
      p.join(dataPath, 'cookies.db'),
      p.join(dataPath, 'comic_source', 'eh_cookies.db'),
      p.join(dataPath, 'comic_source', 'jm_cookies.db'),
      p.join(dataPath, 'comic_source', 'komiic', 'cookies.db'),
      p.join(dataPath, 'comic_source', 'pixiv_cookies.db'),
    ];
    for (final target in targets) {
      final file = File(target);
      expect(file.existsSync(), isTrue, reason: '缺少 $target');
      expect(file.lengthSync(), greaterThan(0), reason: '$target 为空');
    }
    expect(
      result.details.any((detail) => detail.contains('5 个源库')),
      isTrue,
      reason: '${result.details}',
    );
  });

  test('V9 重复导入幂等：图片收藏与历史行数都不翻倍', () async {
    final epJson = jsonEncode(<Map<String, Object?>>[
      <String, Object?>{
        'ep': 1,
        'eid': 'e1',
        'epName': '第1话',
        'maxPage': 10,
        'imageFavorites': <Map<String, Object?>>[
          <String, Object?>{'page': 1, 'imageKey': 'k1'},
        ],
      },
    ]);
    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>[
          'h1',
          '标题',
          '',
          '',
          1700000000,
          'jm'.hashCode,
          1,
          2,
          null,
          10,
          0,
        ],
      ],
      imageFavoriteRows: <List<Object?>>[
        <Object?>[
          'img1',
          '图片标题',
          '',
          '',
          '[]',
          '[]',
          1700000000,
          10,
          'jm',
          epJson,
          '{}',
        ],
      ],
    );
    final bytes = _buildVeneraZip(
      historyDb: historyDb,
      comicSource: <String, Uint8List>{'jm.js': _jmJsSource},
    );
    const fileName = 'repeat.venera';

    final first = await _import(root, fileName, bytes);
    expect(first.ok, isTrue, reason: '${first.message} / ${first.warnings}');
    int count(String table) => HistoryManager()
        .database
        .select('SELECT COUNT(*) AS c FROM $table')
        .first['c'] as int;
    final historyCount = count('history');
    final imageCount = count('image_favorites');
    expect(historyCount, 1);
    expect(imageCount, 1);

    final second = await _import(root, fileName, bytes);
    expect(second.ok, isTrue, reason: '${second.message} / ${second.warnings}');
    expect(count('history'), historyCount);
    expect(count('image_favorites'), imageCount);
  });

  test('V10 收藏夹导入：创建收藏夹并写入条目', () async {
    final manager = LocalFavoritesManager();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: <String>[dataPath],
      groupRootPath: p.join(dataPath, 'groups'),
      contextIndexDirectory: p.join(dataPath, 'pending-context'),
    );
    await manager.init(dataRoots: <String>[dataPath]);

    final favoriteDb = _buildSqliteDb((db) {
      db.execute(
        'CREATE TABLE folder_order (folder_name TEXT, order_value INTEGER)',
      );
      db.execute(
        'CREATE TABLE folder_sync (folder_name TEXT, source_key TEXT, '
        'source_folder TEXT)',
      );
      db.execute(
        'CREATE TABLE "我的收藏" (id TEXT, name TEXT, author TEXT, '
        'cover_path TEXT, type INTEGER, tags TEXT, display_order INTEGER)',
      );
      db.execute(
        'INSERT INTO folder_order (folder_name, order_value) VALUES (?, ?)',
        <Object?>['我的收藏', 0],
      );
      db.execute(
        'INSERT INTO folder_sync (folder_name, source_key, source_folder) '
        'VALUES (?, ?, ?)',
        <Object?>['我的收藏', 'jm', '源内夹'],
      );
      db.execute(
        'INSERT INTO "我的收藏" (id, name, author, cover_path, type, tags, '
        'display_order) VALUES (?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          'f1',
          '条目一',
          '作者甲',
          'cover/f1.jpg',
          'jm'.hashCode,
          'a,b',
          0,
        ],
      );
      db.execute(
        'INSERT INTO "我的收藏" (id, name, author, cover_path, type, tags, '
        'display_order) VALUES (?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          'f2',
          '条目二',
          '作者乙',
          'cover/f2.jpg',
          'jm'.hashCode,
          '[]',
          1,
        ],
      );
    });

    final result = await _import(
      root,
      'favorite.venera',
      _buildVeneraZip(
        favoriteDb: favoriteDb,
        comicSource: <String, Uint8List>{'jm.js': _jmJsSource},
      ),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    expect(
      result.details.any((detail) => detail.contains('收藏（')),
      isTrue,
      reason: '${result.details}',
    );
    expect(manager.folderNames, contains('我的收藏'));

    final targetDb = sqlite3.open(p.join(dataPath, 'local_favorite.db'));
    try {
      final tables = targetDb.select(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
        <Object?>['我的收藏'],
      );
      expect(tables, isNotEmpty);
      final rows = targetDb.select('SELECT * FROM "我的收藏"');
      expect(rows.length, 2);
      expect(
        rows.map((row) => row['target']).toSet(),
        equals(<Object?>{'f1', 'f2'}),
      );
    } finally {
      targetDb.dispose();
    }
  });

  test('V10b 已下载清单：两个 bool 经 importVenera 透传，claim 转出到 UserDataTransferResult', () async {
    final manager = LocalFavoritesManager();
    await LocalFavoriteGroupService.instance.debugReset();
    await LocalFavoriteGroupService.instance.init(
      dataRoots: <String>[dataPath],
      groupRootPath: p.join(dataPath, 'groups'),
      contextIndexDirectory: p.join(dataPath, 'pending-context'),
    );
    await manager.init(dataRoots: <String>[dataPath]);

    const folderName = 'PicaKeep-已下载';
    final favoriteDb = _buildSqliteDb((db) {
      db.execute(
        'CREATE TABLE folder_order (folder_name TEXT, order_value INTEGER)',
      );
      db.execute(
        'CREATE TABLE folder_sync (folder_name TEXT, source_key TEXT, '
        'source_folder TEXT)',
      );
      db.execute(
        'CREATE TABLE "$folderName" (id TEXT, name TEXT, author TEXT, '
        'cover_path TEXT, type INTEGER, tags TEXT, display_order INTEGER)',
      );
      db.execute(
        'INSERT INTO folder_order (folder_name, order_value) VALUES (?, ?)',
        <Object?>[folderName, 0],
      );
      for (var i = 0; i < 2; i++) {
        db.execute(
          'INSERT INTO "$folderName" (id, name, author, cover_path, type, '
          'tags, display_order) VALUES (?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            'd$i',
            '已下载$i',
            '',
            'cover/d$i.jpg',
            'jm'.hashCode,
            '[]',
            i,
          ],
        );
      }
    });

    final file = File(p.join(root.path, 'download-list.venera'));
    file.writeAsBytesSync(
      _buildVeneraZip(
        favoriteDb: favoriteDb,
        comicSource: <String, Uint8List>{'jm.js': _jmJsSource},
      ),
      flush: true,
    );
    final result = await UserDataTransfer.importVenera(
      file.path,
      guideSaidHasDownloadList: true,
      modeProcessesDownloads: true,
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    expect(result.veneraDownloadListOutcome, VeneraDownloadListOutcome.matched);
    expect(result.veneraDownloadListEntryCount, 2);
    expect(result.veneraDownloadList, isNotNull);
    expect(result.veneraDownloadList!.folderName, folderName);
    expect(
      result.veneraDownloadList!.entries.map((e) => e.id).toList(),
      <String>['d0', 'd1'],
    );
  });

  // ── 来源类型索引 + 来源未知不丢数据 ──────────────────────────────────────

  test('V11 收藏：来源无法识别的行也落库（不再整行丢弃）', () async {
    final manager = await _initFavorites(dataPath);
    // 包内没有 wnacg 的 .js/.data → 哈希反查不到 key，旧实现会整行丢弃。
    final wnacgHash = 'wnacg'.hashCode;
    final favoriteDb = _buildFavoriteDb(<(String, String, int)>[
      ('f1', '条目一', wnacgHash),
    ]);

    final result = await _import(
      root,
      'unknown_source_favorite.venera',
      _buildVeneraZip(favoriteDb: favoriteDb),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final rows = _readFavoriteRows(dataPath);
    expect(rows, hasLength(1), reason: '来源不明也必须保留用户收藏');
    expect(rows.single['target'], 'f1');
    expect(rows.single['type'], wnacgHash, reason: '保留 venera 原始 type');
    expect(manager.folderNames, contains('我的收藏'));

    expect(
      result.warnings.any((warning) => warning.contains('来源无法识别')),
      isTrue,
      reason: '${result.warnings}',
    );
    // 没有 key 就不能编一条索引记录出来（那等于猜源）。
    expect(SourceTypeIndex.lookup(wnacgHash), isNull);
  });

  test('V12 收藏：成功映射时写入持久化索引，源名来自包内 .js', () async {
    await _initFavorites(dataPath);
    final wnacgHash = 'wnacg'.hashCode;
    // 89 §15.13 T3：收藏 type 统一为 JS 口径 `custom_js_<key>` 的哈希。
    final customHash = 'custom_js_wnacg'.hashCode;
    final favoriteDb = _buildFavoriteDb(<(String, String, int)>[
      ('f1', '条目一', wnacgHash),
    ]);

    final result = await _import(
      root,
      'index_favorite.venera',
      _buildVeneraZip(
        favoriteDb: favoriteDb,
        comicSource: <String, Uint8List>{
          'wnacg.js': Uint8List.fromList(utf8.encode(
            'class Wnacg extends ComicSource { '
            'name = "紳士漫畫"; key = "wnacg"; }',
          )),
        },
      ),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final rows = _readFavoriteRows(dataPath);
    expect(rows, hasLength(1));
    // 测试里没有真的装源（JsSources 未 load），`storageTypeOf` 不会归一成裸 key，
    // 所以落库的就是统一口径的 `custom_js_<key>` 哈希。
    expect(rows.single['type'], customHash);

    final record = SourceTypeIndex.lookup(customHash);
    expect(record, isNotNull, reason: '导入必须把 type→源 写进持久化索引');
    expect(record!.sourceKey, 'wnacg');
    expect(record.displayName, '紳士漫畫');
    expect(record.isBuiltIn, isFalse);
    // 裸 key 哈希形态（已装源时收藏会被归一成它，即用户实测的 823512256）也要登记。
    expect(SourceTypeIndex.lookup(wnacgHash)?.sourceKey, 'wnacg');

    // 测试环境里源天然未安装：反查必须走索引，显示名不能退化成数字。
    expect(
      ComicSourceTypeRegistry.sourceKeyOf(
        SourceTypeDomain.favorite,
        customHash,
      ),
      'wnacg',
    );
    expect(
      ComicSourceTypeRegistry.displayNameOf(
        SourceTypeDomain.favorite,
        customHash,
      ),
      '紳士漫畫',
    );
    expect(
      ComicSourceTypeRegistry.displayNameOf(
        SourceTypeDomain.favorite,
        wnacgHash,
      ),
      '紳士漫畫',
    );
  });

  test('V13 历史：来源无法识别的行也落库，并显示「未知来源」', () async {
    final hcomicHash = 'hcomic'.hashCode;
    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>[
          'h1',
          '标题',
          '',
          '',
          1700000000,
          hcomicHash,
          1,
          2,
          null,
          10,
          0,
        ],
      ],
      withImageFavorites: false,
    );

    final result = await _import(
      root,
      'unknown_history.venera',
      _buildVeneraZip(historyDb: historyDb),
    );

    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
    final rows = HistoryManager()
        .database
        .select('SELECT * FROM history WHERE target = ?', <Object?>['h1']);
    expect(rows, hasLength(1), reason: '来源不明也不能丢历史行');
    expect(rows.single['type'], hcomicHash, reason: '保留 venera 原始 type');

    expect(
      result.warnings.any((warning) => warning.contains('来源无法识别')),
      isTrue,
      reason: '${result.warnings}',
    );
    expect(HistoryType(hcomicHash).name, '未知来源(#$hcomicHash)');
  });

  test('V14 索引落盘并可在「重启」后重新加载（源名不丢）', () async {
    await _initFavorites(dataPath);
    final customHash = 'custom_js_wnacg'.hashCode;
    final favoriteDb = _buildFavoriteDb(<(String, String, int)>[
      ('f1', '条目一', 'wnacg'.hashCode),
    ]);
    await _import(
      root,
      'index_reload.venera',
      _buildVeneraZip(
        favoriteDb: favoriteDb,
        comicSource: <String, Uint8List>{
          'wnacg.js': Uint8List.fromList(utf8.encode(
            'class Wnacg extends ComicSource { '
            'name = "紳士漫畫"; key = "wnacg"; }',
          )),
        },
      ),
    );

    final indexFile = File(p.join(dataPath, SourceTypeIndex.fileName));
    expect(indexFile.existsSync(), isTrue, reason: '索引必须落到数据目录');

    // 模拟应用重启：丢弃内存表（路径仍解析到 App.dataPath）。
    SourceTypeIndex.resetForTesting();
    ComicSourceTypeRegistry.invalidateCaches();
    expect(SourceTypeIndex.isLoaded, isFalse);

    // 首帧渲染路径：displayNameOf 同步触发懒加载，不需要先 await ensureLoaded。
    expect(
      ComicSourceTypeRegistry.displayNameOf(
        SourceTypeDomain.favorite,
        customHash,
      ),
      '紳士漫畫',
    );
    expect(SourceTypeIndex.isLoaded, isTrue);
  });

  // ── 封面地址归一（nhentai 双后缀 / 协议相对） ────────────────────────────
  //
  // 真实包（12-06 导出的 local_favorite.db + history.db）里 nhentai 的收藏/历史
  // 封面大量是 `cover.webp.webp` / `cover.jpg.webp`（必然 404），或协议相对
  // `//t*.nhentai.net/...`（会被当成本地路径 → 占位）。
  // 归一在**解包层**完成，所以这里断言「落库时就已经干净」，不靠读时兜底
  // （读时兜底另见 nhentai_cover_url_normalization_test.dart）。
  test('V15 收藏/历史：nhentai 封面双后缀与协议相对在导入时归一', () async {
    await _initFavorites(dataPath);
    final nhentaiHash = 'nhentai'.hashCode;

    final favoriteDb = _buildFavoriteDb(
      <(String, String, int)>[
        ('f1', 'webp 双后缀', nhentaiHash),
        ('f2', 'jpg 双后缀', nhentaiHash),
        ('f3', '协议相对', nhentaiHash),
        ('f4', '正常地址', nhentaiHash),
        ('f5', '其它源', 'wnacg'.hashCode),
      ],
      coverPath: (id) => switch (id) {
        'f1' => 'https://t3.nhentai.net/galleries/3253883/cover.webp.webp',
        'f2' => 'https://t9.nhentai.net/galleries/3384078/cover.jpg.webp',
        'f3' => '//t1.nhentai.net/galleries/3469069/cover.webp.webp',
        'f4' => 'https://t3.nhentai.net/galleries/1/cover.jpg',
        'f5' => 'https://t4.wnimg1.ru/galleries/1/cover.webp.webp',
        _ => 'cover/$id.jpg',
      },
    );

    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>[
          'h1',
          '标题一',
          '',
          'https://t3.nhentai.net/galleries/3731454/4t.webp.webp',
          1700000000,
          nhentaiHash,
          1,
          2,
          null,
          10,
          0,
        ],
        <Object?>[
          'h2',
          '标题二',
          '',
          '//t2.nhentai.net/galleries/1/cover.webp.webp',
          1700000001,
          nhentaiHash,
          1,
          1,
          null,
          5,
          0,
        ],
      ],
      withImageFavorites: false,
    );

    final result = await _import(
      root,
      'nhentai_cover.venera',
      _buildVeneraZip(
        favoriteDb: favoriteDb,
        historyDb: historyDb,
        comicSource: <String, Uint8List>{
          'nhentai.js': Uint8List.fromList(utf8.encode(
            'class Nhentai extends ComicSource { '
            'key = "nhentai"; name = "nhentai"; }',
          )),
        },
      ),
    );
    expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');

    // 1) 收藏：落库的 cover_path 本身已是归一后的值（不是读时才修）。
    final favoritesDb = sqlite3.open(p.join(dataPath, 'local_favorite.db'));
    try {
      final rows = favoritesDb.select(
        'SELECT * FROM "我的收藏" ORDER BY target',
      );
      expect(
        <String, String>{
          for (final row in rows)
            row['target'] as String: row['cover_path'] as String,
        },
        <String, String>{
          'f1': 'https://t3.nhentai.net/galleries/3253883/cover.webp',
          'f2': 'https://t9.nhentai.net/galleries/3384078/cover.jpg',
          'f3': 'https://t1.nhentai.net/galleries/3469069/cover.webp',
          'f4': 'https://t3.nhentai.net/galleries/1/cover.jpg',
          // 非 nhentai 源即便带 `.webp.webp` 也不能动。
          'f5': 'https://t4.wnimg1.ru/galleries/1/cover.webp.webp',
        },
      );
      // 导入后由行构造出来的 FavoriteItem 也是归一的。
      expect(
        rows.map(FavoriteItem.fromRow).map((item) => item.coverPath).toSet(),
        <String>{
          'https://t3.nhentai.net/galleries/3253883/cover.webp',
          'https://t9.nhentai.net/galleries/3384078/cover.jpg',
          'https://t1.nhentai.net/galleries/3469069/cover.webp',
          'https://t3.nhentai.net/galleries/1/cover.jpg',
          'https://t4.wnimg1.ru/galleries/1/cover.webp.webp',
        },
      );
    } finally {
      favoritesDb.dispose();
    }

    // 2) 历史：同理，落库 cover 已归一（含日志里出现过的 `4t.webp.webp` 形态）。
    final historyRows = HistoryManager()
        .database
        .select('SELECT * FROM history ORDER BY target');
    expect(
      <String, String>{
        for (final row in historyRows)
          row['target'] as String: row['cover'] as String,
      },
      <String, String>{
        'h1': 'https://t3.nhentai.net/galleries/3731454/4t.webp',
        'h2': 'https://t2.nhentai.net/galleries/1/cover.webp',
      },
    );
    expect(
      historyRows.map(History.fromRow).map((item) => item.cover).toSet(),
      <String>{
        'https://t3.nhentai.net/galleries/3731454/4t.webp',
        'https://t2.nhentai.net/galleries/1/cover.webp',
      },
    );
  });

  // ── 自定义源脚本（.js）装载 ──────────────────────────────────────────────
  //
  // 安装分支依赖真实 JS 引擎，`flutter_test` 里没有原生引擎，所以用
  // `VeneraImportService.installSourceForTesting` 注入受控实现，逐条验证
  // 「成功 / 冲突 / 失败 / 跳过 / 存储未初始化」五种结果。
  group('自定义源脚本（.js）装载', () {
    tearDown(() {
      VeneraImportService.installSourceForTesting = null;
    });

    /// 一个形状合法的源脚本（导入前的前置检查靠这个判据）。
    Uint8List script(String key) => Uint8List.fromList(
          utf8.encode('class Demo extends ComicSource { key = "$key"; }'),
        );

    test('S1 装载成功：计入 jsSourcesInstalled，且强制 refuseExistingKey', () async {
      final seen = <String>[];
      var refused = <bool>[];
      VeneraImportService.installSourceForTesting = (
        jsText, {
        sourceUrl,
        initialData,
        refuseExistingKey = false,
        onFailure,
      }) async {
        seen.add(jsText);
        refused.add(refuseExistingKey);
        return 'demo';
      };

      final result = await _import(
        root,
        'scripts_ok.venera',
        _buildVeneraZip(
          comicSource: <String, Uint8List>{'demo.js': script('demo')},
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(result.jsSourcesInstalled, 1);
      expect(result.jsSourcesFailed, isEmpty, reason: '${result.jsSourcesFailed}');
      expect(result.jsSourcesSkipped, isEmpty);
      expect(result.jsSourcesConflicted, isEmpty);
      expect(seen, hasLength(1));
      // 硬要求：导入绝不覆盖同 key 的既有源。
      expect(refused, <bool>[true]);
      expect(
        result.details.any((detail) => detail.contains('demo.js')),
        isTrue,
        reason: '${result.details}',
      );
    });

    test('S2 key 冲突：保留原有源并计入 jsSourcesConflicted，不算失败', () async {
      VeneraImportService.installSourceForTesting = (
        jsText, {
        sourceUrl,
        initialData,
        refuseExistingKey = false,
        onFailure,
      }) async =>
          throw const JsSourceKeyConflict('demo');

      final result = await _import(
        root,
        'scripts_conflict.venera',
        _buildVeneraZip(
          comicSource: <String, Uint8List>{'demo.js': script('demo')},
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(result.jsSourcesInstalled, 0);
      expect(result.jsSourcesConflicted, hasLength(1));
      expect(result.jsSourcesConflicted.single, contains('demo.js'));
      expect(result.jsSourcesConflicted.single, contains('保留原有源'));
      expect(result.jsSourcesFailed, isEmpty);
      // 冲突不是错误：不能出现在 warnings 里的「安装失败」条目。
      expect(
        result.warnings.any((warning) => warning.contains('安装失败')),
        isFalse,
        reason: '${result.warnings}',
      );
    });

    test('S3 安装失败：记真实错误摘要，且不中断其它数据导入', () async {
      VeneraImportService.installSourceForTesting = (
        jsText, {
        sourceUrl,
        initialData,
        refuseExistingKey = false,
        onFailure,
      }) async {
        onFailure?.call(StateError('引擎拒绝执行'), StackTrace.current);
        return null;
      };

      final historyDb = _buildHistoryDb(
        historyRows: <List<Object?>>[
          <Object?>['h1', '标题', '', '', 1700000000, 'jm'.hashCode, 1, 1,
              null, 2, 0],
        ],
        withImageFavorites: false,
      );

      final result = await _import(
        root,
        'scripts_fail.venera',
        _buildVeneraZip(
          historyDb: historyDb,
          comicSource: <String, Uint8List>{'demo.js': script('demo')},
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(result.jsSourcesInstalled, 0);
      expect(result.jsSourcesFailed, hasLength(1));
      expect(result.jsSourcesFailed.single, contains('demo.js'));
      expect(result.jsSourcesFailed.single, contains('引擎拒绝执行'));
      // 单个源失败不中断：历史照常导入。
      expect(
        result.details.any((detail) => detail.contains('历史（')),
        isTrue,
        reason: '${result.details}',
      );
      expect(
        result.warnings.any((warning) => warning.contains('安装失败')),
        isTrue,
        reason: '${result.warnings}',
      );
    });

    test('S4 空文件 / 不是可安装的源：计入 jsSourcesSkipped，不调安装器', () async {
      var called = false;
      VeneraImportService.installSourceForTesting = (
        jsText, {
        sourceUrl,
        initialData,
        refuseExistingKey = false,
        onFailure,
      }) async {
        called = true;
        return 'x';
      };

      final result = await _import(
        root,
        'scripts_skip.venera',
        _buildVeneraZip(
          comicSource: <String, Uint8List>{
            'empty.js': Uint8List(0),
            'not_a_source.js': Uint8List.fromList(utf8.encode('console.log(1)')),
          },
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(called, isFalse, reason: '不可安装的脚本不应进入安装器');
      expect(result.jsSourcesInstalled, 0);
      expect(result.jsSourcesSkipped, hasLength(2));
      expect(
        result.jsSourcesSkipped.any((entry) => entry.contains('empty.js：空文件')),
        isTrue,
        reason: '${result.jsSourcesSkipped}',
      );
      expect(
        result.jsSourcesSkipped
            .any((entry) => entry.contains('not_a_source.js：')),
        isTrue,
        reason: '${result.jsSourcesSkipped}',
      );
      expect(result.jsSourcesFailed, isEmpty);
    });

    test('S5 存储未初始化：明确报因（不是含糊的「原因未上报」），不调安装器', () async {
      // 本用例不注入安装器：走生产实现，`flutter_test` 里 JsSources 从未 load()。
      expect(JsSources.rootDir, isNull);

      final result = await _import(
        root,
        'scripts_no_store.venera',
        _buildVeneraZip(
          comicSource: <String, Uint8List>{'demo.js': script('demo')},
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(result.jsSourcesInstalled, 0);
      expect(result.jsSourcesFailed, hasLength(1));
      expect(result.jsSourcesFailed.single, contains('JS 源存储未初始化'));
      expect(result.jsSourcesFailed.single, contains('重启应用后再导入'));
    });

    test('S6 只有 .js 的包也算有内容：不会被判成「没有任何可导入的数据」',
        () async {
      final result = await _import(
        root,
        'scripts_only.venera',
        _buildVeneraZip(
          comicSource: <String, Uint8List>{'demo.js': script('demo')},
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(result.message, isNot(contains('没有任何可导入的数据')));
    });

    test('S7 包内同 key 的多份文件：后到者算「包内重复」，不算本机冲突', () async {
      // venera 用户常见的 `nhentai.js` + `nhentai(0..4).js` 同 key 多份拷贝。
      // 第一次装成功，后面的 key 冲突来自本包刚装的那份，不能报「保留原有源」
      // （那会让用户以为本机早就有这个源）。
      var callCount = 0;
      VeneraImportService.installSourceForTesting = (
        jsText, {
        sourceUrl,
        initialData,
        refuseExistingKey = false,
        onFailure,
      }) async {
        callCount++;
        if (callCount == 1) return 'demo';
        throw const JsSourceKeyConflict('demo');
      };

      final result = await _import(
        root,
        'scripts_dup.venera',
        _buildVeneraZip(
          comicSource: <String, Uint8List>{
            'demo.js': script('demo'),
            'demo(1).js': script('demo'),
          },
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      expect(result.jsSourcesInstalled, 1);
      expect(result.jsSourcesConflicted, isEmpty,
          reason: '包内重复不该算本机冲突：${result.jsSourcesConflicted}');
      expect(result.jsSourcesSkipped, hasLength(1));
      expect(result.jsSourcesSkipped.single, contains('与本包内已导入的源'));
    });

    test('S8 源数据随安装带入 initialData：按 key 配 `comic_source/<key>.data`',
        () async {
      // JS 源的运行期数据存在 `js_sources/<key>.data`，而 venera 包里的
      // `.data` 是 `comic_source/<key>.data`；不随安装带过去，源装上后就是
      // 未登录/全默认状态。
      final seen = <String, Map<String, dynamic>?>{};
      VeneraImportService.installSourceForTesting = (
        jsText, {
        sourceUrl,
        initialData,
        refuseExistingKey = false,
        onFailure,
      }) async {
        seen[sourceUrl ?? ''] = initialData;
        return 'demo';
      };

      final result = await _import(
        root,
        'scripts_data.venera',
        _buildVeneraZip(
          comicSource: <String, Uint8List>{
            'demo.js': script('demo'),
            'demo.data': Uint8List.fromList(
              utf8.encode('{"settings":{"apiDomain":"x"},"account":["u","p"]}'),
            ),
            // 没有同名 `.data` 的源：initialData 必须是 null，不能凭空造空表。
            'nodata.js': script('nodata'),
          },
        ),
      );

      expect(result.ok, isTrue, reason: '${result.message} / ${result.warnings}');
      final fromDemo = seen['venera 导入：demo.js'];
      expect(fromDemo, isNotNull, reason: '${seen.keys}');
      expect(fromDemo!['account'], <Object?>['u', 'p']);
      expect(
        (fromDemo['settings'] as Map<String, dynamic>)['apiDomain'],
        'x',
      );
      expect(seen['venera 导入：nodata.js'], isNull);
    });
  });
}
