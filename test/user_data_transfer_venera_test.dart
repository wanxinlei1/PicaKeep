/// venera `.venera` 导入包解码层（`lib/foundation/user_data_transfer_venera.dart`）
/// 的契约测试。
///
/// 用例在测试内现场用 `sqlite3` 造真实库字节，再按 venera 的固定 zip 布局
/// （history.db / local_favorite.db / cookie.db / comic_source/<文件> / appdata.json）
/// 打包，覆盖完整包、空包、旧版本缺表、zip-slip 与非 zip 输入等边界。
/// 全部是解码层行为，不写任何生产数据。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/user_data_transfer_venera.dart';
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

/// 测试期间创建过的临时目录，`tearDown` 里统一兜底清理。
final List<Directory> _temporaryDirectories = <Directory>[];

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

  tearDown(() {
    // helper 已即时删除；这里兜底处理 Windows 句柄延迟释放导致的删除失败。
    for (final directory in _temporaryDirectories) {
      try {
        if (directory.existsSync()) directory.deleteSync(recursive: true);
      } on FileSystemException {
        // 交给系统临时目录清理。
      }
    }
    _temporaryDirectories.clear();
  });

  test('D1 完整包：收藏夹 / 历史 / 图片收藏 / cookie / 自定义源全部解出', () async {
    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>[
          'h1',
          '标题一',
          '副标题一',
          'cover/h1.jpg',
          1700000000,
          7,
          3,
          12,
          '第3话',
          50,
          2,
        ],
        <Object?>[
          'h2',
          '标题二',
          '',
          'cover/h2.jpg',
          1700000100,
          9,
          5,
          20,
          null,
          60,
          0,
        ],
      ],
      imageFavoriteRows: <List<Object?>>[
        <Object?>[
          'i1',
          '图片标题',
          '图片副标题',
          '作者甲',
          '["tag1","tag2"]',
          '["译1"]',
          1700000200,
          8,
          'source-a',
          '1-3',
          '{"k":1}',
        ],
      ],
    );

    final favoriteDb = _buildSqliteDb((db) {
      db.execute(
        'CREATE TABLE folder_order (folder_name TEXT, order_value INTEGER)',
      );
      db.execute(
        'CREATE TABLE folder_sync (folder_name TEXT, source_key TEXT, '
        'source_folder TEXT)',
      );
      db.execute(
        'CREATE TABLE "我的收藏夹" (id TEXT, name TEXT, author TEXT, '
        'cover_path TEXT, type INTEGER, tags TEXT, display_order INTEGER)',
      );
      db.execute(
        'INSERT INTO folder_order (folder_name, order_value) VALUES (?, ?)',
        <Object?>['我的收藏夹', 0],
      );
      db.execute(
        'INSERT INTO folder_sync (folder_name, source_key, source_folder) '
        'VALUES (?, ?, ?)',
        <Object?>['我的收藏夹', 'source-a', '源内夹'],
      );
      db.execute(
        'INSERT INTO "我的收藏夹" (id, name, author, cover_path, type, tags, '
        'display_order) VALUES (?, ?, ?, ?, ?, ?, ?)',
        <Object?>['f2', '条目二', '作者乙', 'cover/f2.jpg', 1, '["x"]', 1],
      );
      db.execute(
        'INSERT INTO "我的收藏夹" (id, name, author, cover_path, type, tags, '
        'display_order) VALUES (?, ?, ?, ?, ?, ?, ?)',
        <Object?>['f1', '条目一', '作者甲', 'cover/f1.jpg', 2, 'a,b', 2],
      );
    });

    final cookieDb = _buildSqliteDb((db) {
      db.execute('CREATE TABLE cookies (host TEXT, value TEXT)');
      db.execute(
        'INSERT INTO cookies (host, value) VALUES (?, ?)',
        <Object?>['example.com', 'cookie-value'],
      );
    });

    final package = await decodeVeneraPackage(
      _buildVeneraZip(
        historyDb: historyDb,
        favoriteDb: favoriteDb,
        cookieDb: cookieDb,
        comicSource: <String, Uint8List>{
          'demo-source.data': Uint8List.fromList(
            utf8.encode('{"name":"demo"}'),
          ),
          'script.js': Uint8List.fromList(
            utf8.encode('export default { key: "js-source-key" };'),
          ),
        },
        appdataJson: '{"theme":"dark"}',
      ),
    );

    // 收藏夹与条目。
    expect(package.folders.length, 1);
    final folder = package.folders.single;
    expect(folder.name, '我的收藏夹');
    expect(folder.order, 0);
    expect(folder.sourceKey, 'source-a');
    expect(folder.sourceFolder, '源内夹');
    expect(folder.items.length, 2);
    expect(folder.items.map((item) => item.id).toList(), <String>['f2', 'f1']);
    expect(folder.items.first.name, '条目二');
    expect(folder.items.first.author, '作者乙');
    expect(folder.items.first.coverPath, 'cover/f2.jpg');
    expect(folder.items.first.type, 1);
    expect(folder.items.first.tags, <String>['x']);
    expect(folder.items.last.tags, <String>['a', 'b']);

    // 阅读历史。
    expect(package.histories.length, 2);
    final firstHistory = package.histories.first;
    expect(firstHistory.id, 'h1');
    expect(firstHistory.title, '标题一');
    expect(firstHistory.subtitle, '副标题一');
    expect(firstHistory.cover, 'cover/h1.jpg');
    expect(firstHistory.time, 1700000000);
    expect(firstHistory.type, 7);
    expect(firstHistory.ep, 3);
    expect(firstHistory.page, 12);
    expect(firstHistory.readEpisode, '第3话');
    expect(firstHistory.maxPage, 50);
    expect(firstHistory.chapterGroup, 2);
    expect(package.histories[1].readEpisode, isNull);

    // 图片收藏。
    expect(package.imageFavorites.length, 1);
    final imageFavorite = package.imageFavorites.single;
    expect(imageFavorite.id, 'i1');
    expect(imageFavorite.title, '图片标题');
    expect(imageFavorite.subTitle, '图片副标题');
    expect(imageFavorite.author, '作者甲');
    expect(imageFavorite.tags, '["tag1","tag2"]');
    expect(imageFavorite.translatedTags, '["译1"]');
    expect(imageFavorite.time, 1700000200);
    expect(imageFavorite.maxPage, 8);
    expect(imageFavorite.sourceKey, 'source-a');
    expect(imageFavorite.imageFavoritesEp, '1-3');
    expect(imageFavorite.other, '{"k":1}');

    // cookie 原始字节原样带回。
    expect(package.cookieBytes, isNotNull);
    expect(package.cookieBytes, equals(cookieDb));

    // 自定义源：.data 保留字节并取文件名作 key；.js 保留脚本全文（导入要装它）。
    expect(package.sourceData.keys, contains('comic_source/demo-source.data'));
    expect(package.sourceData.keys, isNot(contains('comic_source/script.js')));
    expect(package.sourceScripts.keys, contains('script.js'));
    expect(
      package.sourceScripts['script.js'],
      equals('export default { key: "js-source-key" };'),
    );
    expect(package.sourceKeys, containsAll(<String>['demo-source', 'js-source-key']));
    expect(package.sourceKeys.length, 2);

    // `.js` 不再记「本仓不能运行 JS 源」的过时警告。
    expect(
      package.warnings.any((warning) => warning.contains('不能运行')),
      isFalse,
    );

    // 设置文件不导入，只记 warning。
    expect(
      package.warnings.any((warning) => warning.contains('跳过设置文件')),
      isTrue,
    );
  });

  test('D2 空包：不抛异常，各列表为空', () async {
    final package = await decodeVeneraPackage(_buildVeneraZip());

    expect(package.folders, isEmpty);
    expect(package.histories, isEmpty);
    expect(package.imageFavorites, isEmpty);
    expect(package.cookieBytes, isNull);
    expect(package.sourceData, isEmpty);
    expect(package.sourceScripts, isEmpty);
    expect(package.sourceKeys, isEmpty);
    expect(package.warnings, isNotEmpty);
  });

  test('D3 只有 history.db 且无 image_favorites 表：不抛，图片收藏为空并记 warning', () async {
    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>['h1', '标题', '', '', 0, 7, 1, 1, null, 10, 0],
      ],
      withImageFavorites: false,
    );

    final package = await decodeVeneraPackage(
      _buildVeneraZip(historyDb: historyDb),
    );

    expect(package.histories.length, 1);
    expect(package.imageFavorites, isEmpty);
    expect(
      package.warnings.any((warning) => warning.contains('缺少 image_favorites 表')),
      isTrue,
    );
  });

  test('D4 local_favorite.db 缺 folder_order：降级不抛，动态表仍作为收藏夹', () async {
    final favoriteDb = _buildSqliteDb((db) {
      db.execute(
        'CREATE TABLE folder_sync (folder_name TEXT, source_key TEXT, '
        'source_folder TEXT)',
      );
      db.execute('CREATE TABLE "无排序收藏夹" (id TEXT, display_order INTEGER)');
      db.execute(
        'INSERT INTO folder_sync (folder_name, source_key, source_folder) '
        'VALUES (?, ?, ?)',
        <Object?>['无排序收藏夹', 'source-k', null],
      );
    });

    final package = await decodeVeneraPackage(
      _buildVeneraZip(favoriteDb: favoriteDb),
    );

    expect(package.folders.length, 1);
    final folder = package.folders.single;
    expect(folder.name, '无排序收藏夹');
    expect(folder.order, 0);
    expect(folder.sourceKey, 'source-k');
    expect(folder.items, isEmpty);
  });

  test('D5 zip-slip：comic_source 下的多段路径被拒绝并记 warning', () async {
    final package = await decodeVeneraPackage(
      _buildVeneraZip(
        comicSource: <String, Uint8List>{
          '../../etc/passwd.data': Uint8List.fromList(utf8.encode('bad')),
          'ok-source.data': Uint8List.fromList(utf8.encode('ok')),
        },
      ),
    );

    // 合法条目正常保留，证明不是整包被丢弃造成的「假通过」。
    expect(package.sourceData.keys, contains('comic_source/ok-source.data'));
    expect(package.sourceKeys, contains('ok-source'));
    expect(
      package.sourceData.keys.any((key) => key.contains('passwd')),
      isFalse,
    );
    expect(package.sourceScripts.keys.any((key) => key.contains('passwd')),
        isFalse);
    expect(package.sourceKeys.any((key) => key.contains('passwd')), isFalse);
    expect(
      package.warnings.any((warning) => warning.contains('自定义源条目路径异常')),
      isTrue,
    );
  });

  test('D6 非 zip 字节：抛 FormatException', () async {
    // archive 4.0.9 的 `ZipDirectory.read` 在找不到 EOCD 签名时直接 return，
    // `ZipDecoder` 因此返回空 Archive 而不抛错。解码层为此加了 zip 魔数前置
    // 校验（`_looksLikeZip`），把「不是 zip」与「是空 zip」区分开：前者抛
    // `FormatException`，后者（D2 用例）仍放行。
    await expectLater(
      decodeVeneraPackage(Uint8List.fromList(<int>[1, 2, 3])),
      throwsA(isA<FormatException>()),
    );
  });

  test('D7 收藏夹顺序：按 folder_order 的 order 升序输出', () async {
    final favoriteDb = _buildSqliteDb((db) {
      db.execute(
        'CREATE TABLE folder_order (folder_name TEXT, order_value INTEGER)',
      );
      db.execute(
        "INSERT INTO folder_order (folder_name, order_value) VALUES ('夹A', 5)",
      );
      db.execute(
        "INSERT INTO folder_order (folder_name, order_value) VALUES ('夹B', 1)",
      );
    });

    final package = await decodeVeneraPackage(
      _buildVeneraZip(favoriteDb: favoriteDb),
    );

    expect(package.folders.map((folder) => folder.name).toList(),
        <String>['夹B', '夹A']);
    expect(package.folders.map((folder) => folder.order).toList(),
        <int>[1, 5]);
  });

  test('D8 type 原样保留：history 的 type = 12345 解出仍是 12345', () async {
    final historyDb = _buildHistoryDb(
      historyRows: <List<Object?>>[
        <Object?>['h1', '标题', '', '', 0, 12345, 1, 1, null, 2, 0],
      ],
      withImageFavorites: false,
    );

    final package = await decodeVeneraPackage(
      _buildVeneraZip(historyDb: historyDb),
    );

    expect(package.histories.single.type, 12345);
  });

  test('D9 .js 脚本：保留全文，key 解析不出时退回文件名', () async {
    const script = 'class Demo extends ComicSource {\n'
        '  name = "演示源";\n'
        '  // 没有声明 key 字段\n'
        '}\n';
    final package = await decodeVeneraPackage(
      _buildVeneraZip(
        comicSource: <String, Uint8List>{
          'demo_script.js': Uint8List.fromList(utf8.encode(script)),
          // venera 真实源的类字段写法（`key = "tk"`，不是 `key:`）。
          'tiny.js': Uint8List.fromList(
              utf8.encode('class T extends ComicSource { key = "tk"; }')),
          // 兼容对象字面量 / JSON 形态的老写法。
          'legacy.js': Uint8List.fromList(
              utf8.encode('export default { key: "legacy-key" };')),
        },
      ),
    );

    // 全文保留（换行、注释、代码都不能丢）：导入要把它原样装进 JsSources。
    expect(package.sourceScripts['demo_script.js'], equals(script));
    expect(package.sourceScripts['tiny.js'],
        contains('class T extends ComicSource'));

    // key 有则用源码里的；没有则退回文件名去扩展名——两种都要能进 sourceKeys，
    // 否则历史/收藏的 `type`（= key.hashCode）就反查不回来源。
    expect(
      package.sourceKeys,
      containsAll(<String>['demo_script', 'tk', 'legacy-key']),
    );
    expect(package.sourceKeys.length, 3);

    // 显示名按同一口径从源码 `name` 字段抄下来（导入时要写进持久化索引，
    // 源卸载后收藏/历史才能继续显示真名）。没有 name 的源不登记名字，
    // 由调用方退化成 key。
    expect(package.sourceKeyNames['demo_script'], '演示源');
    expect(package.sourceKeyNames.containsKey('tk'), isFalse);
    expect(package.sourceKeyNames.containsKey('legacy-key'), isFalse);
  });

  test('D10 同名不同扩展名：.js 与 .data 各存各的，互不覆盖', () async {
    // venera 里 `nhentai.js`（源）与 `nhentai.data`（该源的账号/状态数据）
    // 是成对出现的，两个都必须保留：脚本要装、数据要给源读。
    final package = await decodeVeneraPackage(
      _buildVeneraZip(
        comicSource: <String, Uint8List>{
          'pair.js': Uint8List.fromList(
              utf8.encode('class Pair extends ComicSource { key = "pair"; }')),
          'pair.data': Uint8List.fromList(utf8.encode('{"token":"t"}')),
        },
      ),
    );

    expect(package.sourceScripts.keys, <String>['pair.js']);
    expect(package.sourceData.keys, <String>['comic_source/pair.data']);
    // 两个条目声明同一个 key：只保留一份（去重），并记 warning。
    expect(package.sourceKeys, <String>['pair']);
    expect(
      package.warnings.any((warning) => warning.contains('自定义源 key 重复')),
      isTrue,
      reason: '${package.warnings}',
    );
  });

  test('D11 .data 先出现、.js 后出现时，显示名取 .js 的 name', () async {
    // zip 条目顺序不保证：`.data`（只有文件名、没有名字）可能先被遍历到，
    // 后面同名 `.js` 必须能把显示名补上，否则索引里会记成源 key。
    final package = await decodeVeneraPackage(
      _buildVeneraZip(
        comicSource: <String, Uint8List>{
          'pair.data': Uint8List.fromList(utf8.encode('{"token":"t"}')),
          'pair.js': Uint8List.fromList(utf8.encode(
            'class Pair extends ComicSource { '
            'name = "配对源"; key = "pair"; }',
          )),
        },
      ),
    );

    expect(package.sourceKeys, <String>['pair']);
    expect(package.sourceKeyNames['pair'], '配对源');
  });

  test('D12 extractVeneraJsSourceName：类字段 / static / 对象字面量 / 提不到', () {
    // venera 真实源写法（类字段）。
    expect(
      extractVeneraJsSourceName(
          'class W extends ComicSource { name = "紳士漫畫"; key = "wnacg"; }'),
      '紳士漫畫',
    );
    // TypeScript 风格静态字段。
    expect(
      extractVeneraJsSourceName(
          "class D extends ComicSource { static String name = 'Demo'; }"),
      'Demo',
    );
    // 对象字面量 / JSON 形态。
    expect(
      extractVeneraJsSourceName('export default { name: "Legacy Name" };'),
      'Legacy Name',
    );
    // 提不到 / 空名 → null；`filename` 这种词内片段不能被误匹配。
    expect(extractVeneraJsSourceName('class X extends ComicSource {}'), isNull);
    expect(extractVeneraJsSourceName('const filename = "abc";'), isNull);
    expect(extractVeneraJsSourceName('class X { name = ""; }'), isNull);
  });
}
