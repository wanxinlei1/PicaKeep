// venera 的 `.venera` 导入包解码（纯解码层，不写任何业务数据库）。
//
// venera `exportAppData()` 导出的 zip 是「直接拷贝原生 SQLite 库文件 + 自定义源
// 文件」，固定布局：
//   history.db          → history / image_favorites 两张表
//   local_favorite.db   → folder_order / folder_sync + 每个收藏夹一张动态表（表名即夹名）
//   cookie.db           → cookies 表（本文件只保留原始字节，不解析）
//   comic_source/<文件> → 自定义源（.data 是账号数据、文件名即 key；.js 是源脚本本身）
//   appdata.json / syncdata.json → 设置文件，本仓不导入，只记 warning
//
// 解码容错约定：zip 整体无法解压才抛错；单库/单表失败只进 warnings。
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import 'cover_url_normalizer.dart';

/// venera 收藏夹里的一个条目。
class VeneraFavoriteItem {
  final String id;
  final String name;
  final String author;
  final String coverPath;
  final int type;
  final List<String> tags;
  const VeneraFavoriteItem({
    required this.id,
    required this.name,
    required this.author,
    required this.coverPath,
    required this.type,
    required this.tags,
  });
}

/// venera 的一个收藏夹（含条目与排序）。
class VeneraFolder {
  final String name;
  final int order;
  final String? sourceKey; // 来自 folder_sync
  final String? sourceFolder;

  /// 条目已按 venera 的 `display_order` 升序排列，导入层按列表顺序落库即可。
  final List<VeneraFavoriteItem> items;
  const VeneraFolder({
    required this.name,
    required this.order,
    this.sourceKey,
    this.sourceFolder,
    required this.items,
  });
}

/// venera 的一条阅读历史。
class VeneraHistoryRow {
  final String id;
  final String title;
  final String subtitle;
  final String cover;
  final int time;
  final int type;
  final int ep;
  final int page;
  final String? readEpisode;
  final int maxPage;
  final int chapterGroup;
  const VeneraHistoryRow({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.cover,
    required this.time,
    required this.type,
    required this.ep,
    required this.page,
    this.readEpisode,
    required this.maxPage,
    required this.chapterGroup,
  });
}

/// venera 的一条图片收藏。
class VeneraImageFavoriteRow {
  final String id;
  final String title;
  final String subTitle;
  final String author;
  final String tags;
  final String translatedTags;
  final int time;
  final int maxPage;
  final String sourceKey;
  final String imageFavoritesEp;
  final String other;
  const VeneraImageFavoriteRow({
    required this.id,
    required this.title,
    required this.subTitle,
    required this.author,
    required this.tags,
    required this.translatedTags,
    required this.time,
    required this.maxPage,
    required this.sourceKey,
    required this.imageFavoritesEp,
    required this.other,
  });
}

/// 解码后的 venera 包（纯数据，无副作用）。
class VeneraPackage {
  /// 收藏夹列表，按 venera 的 order 升序排列。
  final List<VeneraFolder> folders;
  final List<VeneraHistoryRow> histories;
  final List<VeneraImageFavoriteRow> imageFavorites;

  /// 原始 `cookie.db` 字节；本文件不解码 cookies，交给上层决定是否导入。
  final Uint8List? cookieBytes;

  /// 自定义源 `.data` 原始文件：键为包内相对路径（`comic_source/<文件名>`，
  /// 含扩展名）。`.data` 是源自己的账号/设置数据，不含脚本代码。
  final Map<String, Uint8List> sourceData;

  /// 自定义源 `.js` 脚本全文：键是**文件名**（不含 `comic_source/` 前缀，含
  /// 扩展名，如 `nhentai.js`），值是 UTF-8 解码后的脚本。
  ///
  /// 为什么保留全文：`.js` 才是「源」本身，导入必须把它装进 `JsSources`
  /// （见 `VeneraImportService._importSourceScripts`）。早先只从里面抠 key、
  /// 丢掉字节，结果是导入后 key 出现在 `sourceKeys` 里、来源列表却没有任何
  /// 可用的源——venera 用户的自定义源迁移形同虚设。
  ///
  /// 为什么是 `Map` 而不是 `List`：同名的重复条目要能被识别（解码期已按
  /// 首见者保留、后见者记 warning），用文件名做键才不会出现两条同键记录。
  final Map<String, String> sourceScripts;

  /// 从自定义源收集到的 source key 候选（去重，保持包内顺序）。
  /// `.data` 取文件名去扩展名；`.js` 从源码 key 字段提取（解析不出来时退回
  /// 文件名去扩展名）。
  /// venera 的 `type` 就是 `key.hashCode`，导入层用它在运行时还原来源。
  final List<String> sourceKeys;

  /// 源 key → 显示名（`wnacg` → `紳士漫畫`），与 [sourceKeys] 的键集合一致。
  ///
  /// 显示名来自 `.js` 源码里的 `name` 字段（venera 源普遍写成类字段
  /// `name = "..."`，见 [extractVeneraJsSourceName]）；解析不到时该 key 退化成
  /// 它自己的 key（`.data` 只有文件名、没有名字）。
  ///
  /// 为什么单独一张表而不是把 [sourceKeys] 改成 `Map`：`sourceKeys` 是
  /// `mapVeneraFavoriteType` / `mapVeneraHistoryType` 的入参（按 hashCode 反查
  /// 源 key），把可空的显示名混进映射层没有意义；并列结构让「映射」与
  /// 「展示」各自只拿需要的部分。键集合由解码层同一入口维护，不会漂移。
  ///
  /// 导入落库后的 `type` 是**不可逆哈希**，源卸载后无法再拿到 key；这份
  /// 「type → key/显示名」记录由导入层写进 `SourceTypeIndex` 持久化，
  /// 见 `comic_source_type_registry.dart` 的四级反查。
  final Map<String, String> sourceKeyNames;

  /// 解析过程中可降级的问题（缺失表/设置文件跳过/路径异常等），不阻断解码。
  final List<String> warnings;
  const VeneraPackage({
    required this.folders,
    required this.histories,
    required this.imageFavorites,
    required this.cookieBytes,
    required this.sourceData,
    this.sourceScripts = const <String, String>{},
    required this.sourceKeys,
    this.sourceKeyNames = const <String, String>{},
    required this.warnings,
  });

  /// 包内所有收藏夹名，按 venera 的 order 升序（与 [folders] 同序）。
  ///
  /// 单独暴露是因为「按名字认领」（见 `venera_download_list.dart`）只关心名字，
  /// 让它只拿 `Iterable<String>` 而不必知道 [VeneraFolder] 的结构：认领规则
  /// 与收藏夹解析解耦，单测也不必为了测一个名字比对去拼整个包。
  Iterable<String> get folderNames => folders.map((folder) => folder.name);
}

const String _historyDbFileName = 'history.db';
const String _localFavoriteDbFileName = 'local_favorite.db';
const String _cookieDbFileName = 'cookie.db';

/// venera 自定义源在 zip 内的固定前缀；源文件名只允许单段（见 zip-slip 防护）。
const String _comicSourcePrefix = 'comic_source/';

/// 设置类文件名：只提示已跳过，不解析内容。
const Set<String> _settingsFileNames = <String>{
  'appdata.json',
  'syncdata.json'
};

/// 逐列取值的列清单，顺序与类字段一致；包内缺列时用 NULL 补齐（旧版本兼容）。
const List<String> _historyColumns = <String>[
  'id',
  'title',
  'subtitle',
  'cover',
  'time',
  'type',
  'ep',
  'page',
  'readEpisode',
  'max_page',
  'chapter_group',
];

const List<String> _imageFavoriteColumns = <String>[
  'id',
  'title',
  'sub_title',
  'author',
  'tags',
  'translated_tags',
  'time',
  'max_page',
  'source_key',
  'image_favorites_ep',
  'other',
];

const List<String> _folderItemColumns = <String>[
  'id',
  'name',
  'author',
  'type',
  'tags',
  'cover_path',
];

/// 自定义源 `.js` 里的 key 声明，兼容两种真实写法：
/// - venera 源普遍用的**类字段**：`key = "jm"`（venera 的源文件就是这么写的，
///   字段初始化器里的 `=` 不是对象字面量的 `:`）；
/// - 对象字面量 / JSON 形态：`{"key": "jm"}`、`{ key: 'jm' }`。
///
/// 待核实：与 venera parser 的读取规则是否完全一致（尤其是注释/字符串里先出现
/// 同名文本时，这里按「先到先得」取第一个匹配）。
///
/// 作用范围有限：这里提取的 key 只用于 `type`→来源 的 hashCode 反查；权威值
/// 是安装器从源实例上读到的 `key`。取错最多让个别历史/收藏行因「来源不明」被
/// 跳过并记 warning，不会写坏数据。
final RegExp _jsSourceKeyPattern = RegExp(
  r'''\bkey["']?\s*[:=]\s*["']([^"']+)["']''',
);

/// 自定义源 `.js` 里的显示名声明，形状与 [_jsSourceKeyPattern] 相同：
/// venera 源普遍写成**类字段** `name = "紳士漫畫"`；也兼容
/// `static String name = "..."` 与对象字面量 `{"name": "..."}`（`name` 后面
/// 的 `=` / `:` 都接受）。
///
/// 与 key 一样是「先到先得」：类字段一般在源码顶部，正常源不会误取。取错最多
/// 让持久化索引里的显示名不理想（退化显示 key），不影响任何落库数据。
///
/// 反斜杠与引号：只认单引号 / 双引号包裹的字面量，不处理模板串（源名是字面量，
/// 没有理由用模板串）。
final RegExp _jsSourceNamePattern = RegExp(
  r'''\bname["']?\s*[:=]\s*["']([^"']+)["']''',
);

/// 解码 `.venera` 包。纯解码，不写任何业务数据库。
///
/// 抛错只发生在 zip 本身无法解码（包括空数据）时；单库/单表失败只记
/// [VeneraPackage.warnings]，对应列表为空，不中断其它数据。
Future<VeneraPackage> decodeVeneraPackage(Uint8List bytes) async {
  if (bytes.isEmpty) {
    throw const FormatException('venera 包为空，无法解码');
  }
  _ensureWindowsSqliteLibrary();

  // 解压与条目筛选放在独立 isolate，避免大包在 UI isolate 上同步解码造成卡顿。
  // isolate 只回传原始字节，SQLite 解析仍留在当前 isolate（连接不跨 isolate）。
  final raw = await Isolate.run(
    () => _extractVeneraArchive(bytes),
    debugName: 'picakeep-venera-package-decode',
  );

  final warnings = <String>[...raw.warnings];
  final folders = <VeneraFolder>[];
  final histories = <VeneraHistoryRow>[];
  final imageFavorites = <VeneraImageFavoriteRow>[];

  // 用 SQLite 只能按文件路径打开：把包内库文件写进一次性临时目录（只读打开），
  // finally 里递归删除；删除失败只记 warning，不覆盖已经解析出的结果。
  Directory? tempDir;
  try {
    tempDir = await _createTemporaryDirectory(warnings);
    if (tempDir != null) {
      final historyBytes = raw.historyDb;
      if (historyBytes != null) {
        final db = await _openTemporaryDatabase(
          tempDir,
          _historyDbFileName,
          historyBytes,
          warnings,
        );
        if (db != null) {
          try {
            _readHistories(db, histories, warnings);
            _readImageFavorites(db, imageFavorites, warnings);
          } finally {
            db.dispose();
          }
        }
      }
      final favoriteBytes = raw.localFavoriteDb;
      if (favoriteBytes != null) {
        final db = await _openTemporaryDatabase(
          tempDir,
          _localFavoriteDbFileName,
          favoriteBytes,
          warnings,
        );
        if (db != null) {
          try {
            _readFolders(db, folders, warnings);
          } finally {
            db.dispose();
          }
        }
      }
    }
  } finally {
    await _deleteTemporaryDirectory(tempDir, warnings);
  }

  return VeneraPackage(
    folders: List<VeneraFolder>.unmodifiable(folders),
    histories: List<VeneraHistoryRow>.unmodifiable(histories),
    imageFavorites: List<VeneraImageFavoriteRow>.unmodifiable(imageFavorites),
    cookieBytes: raw.cookieDb,
    sourceData: Map<String, Uint8List>.unmodifiable(raw.sourceFiles),
    sourceScripts: Map<String, String>.unmodifiable(raw.sourceScripts),
    sourceKeys: List<String>.unmodifiable(raw.sourceKeys),
    sourceKeyNames: Map<String, String>.unmodifiable(raw.sourceKeyNames),
    warnings: List<String>.unmodifiable(warnings),
  );
}

/// Windows 上 sqlite3 动态库默认解析不到：与项目其它 SQLite 读取代码保持一致，
/// 优先使用仓库/运行目录旁的 `windows/sqlite3.dll`；没有该目录（安装产物）时
/// 保留 sqlite3 包的默认解析，不强行指定路径。
void _ensureWindowsSqliteLibrary() {
  if (!Platform.isWindows) return;
  final library =
      File(p.join(Directory.current.path, 'windows', 'sqlite3.dll'));
  if (!library.existsSync()) return;
  final libraryPath = library.absolute.path;
  sqlite_open.open.overrideFor(
    sqlite_open.OperatingSystem.windows,
    () => DynamicLibrary.open(libraryPath),
  );
}

Future<Directory?> _createTemporaryDirectory(List<String> warnings) async {
  try {
    return await Directory.systemTemp.createTemp('pk_venera_import_');
  } catch (error) {
    // 临时目录不可用属于环境问题：退化成交付空列表，但 cookie/source 仍可带回。
    warnings.add('创建临时目录失败，收藏/历史/图片收藏未解析：$error');
    return null;
  }
}

Future<void> _deleteTemporaryDirectory(
  Directory? directory,
  List<String> warnings,
) async {
  if (directory == null) return;
  try {
    await directory.delete(recursive: true);
  } catch (error) {
    // 清理失败不能掩盖解码结果：只记 warning，残留目录交给系统临时目录清理。
    warnings.add('临时目录清理失败（${directory.path}）：$error');
  }
}

/// 把包内数据库写到临时目录后只读打开；任何一步失败都只记 warning 并返回 null。
Future<Database?> _openTemporaryDatabase(
  Directory directory,
  String fileName,
  Uint8List bytes,
  List<String> warnings,
) async {
  final path = p.join(directory.path, fileName);
  try {
    await File(path).writeAsBytes(bytes, flush: true);
  } on FileSystemException catch (error) {
    warnings.add('写入临时数据库 $fileName 失败，相关数据为空：$error');
    return null;
  }
  try {
    return sqlite3.open(path, mode: OpenMode.readOnly);
  } catch (error) {
    warnings.add('打开数据库 $fileName 失败，相关数据为空：$error');
    return null;
  }
}

// ---------------------------------------------------------------------------
// SQLite 表解析
// ---------------------------------------------------------------------------

void _readHistories(
  Database db,
  List<VeneraHistoryRow> out,
  List<String> warnings,
) {
  try {
    final columns = _tableColumns(db, 'history');
    if (columns.isEmpty) {
      warnings.add('history.db 中缺少 history 表，阅读历史为空');
      return;
    }
    if (!columns.contains('id')) {
      warnings.add('history 表结构不认识（缺少 id 列），阅读历史为空');
      return;
    }
    final rows = db.select(
      'SELECT ${_selectClause(columns, _historyColumns)} FROM "history"',
    );
    for (final row in rows) {
      out.add(
        VeneraHistoryRow(
          id: _asString(row['id']),
          title: _asString(row['title']),
          subtitle: _asString(row['subtitle']),
          // 归一：venera 包内 nhentai 历史封面同样带双后缀（实测 463 条），
          // 与收藏同源同因，见 cover_url_normalizer.dart 文件头。
          cover: normalizeNhentaiCoverUrl(_asString(row['cover'])),
          time: _asInt(row['time']),
          type: _asInt(row['type']),
          ep: _asInt(row['ep']),
          page: _asInt(row['page']),
          readEpisode: _asNullableString(row['readEpisode']),
          maxPage: _asInt(row['max_page']),
          chapterGroup: _asInt(row['chapter_group']),
        ),
      );
    }
  } catch (error) {
    warnings.add('解析 history 表失败，阅读历史为空：$error');
  }
}

void _readImageFavorites(
  Database db,
  List<VeneraImageFavoriteRow> out,
  List<String> warnings,
) {
  try {
    final columns = _tableColumns(db, 'image_favorites');
    if (columns.isEmpty) {
      // 旧版本 venera 的 history.db 没有这张表，属于正常兼容场景：置空 + 提示。
      warnings.add('history.db 中缺少 image_favorites 表（旧版本包可能没有），图片收藏为空');
      return;
    }
    if (!columns.contains('id') || !columns.contains('source_key')) {
      warnings.add('image_favorites 表结构不认识（缺少 id/source_key 列），图片收藏为空');
      return;
    }
    final rows = db.select(
      'SELECT ${_selectClause(columns, _imageFavoriteColumns)} '
      'FROM "image_favorites"',
    );
    for (final row in rows) {
      out.add(
        VeneraImageFavoriteRow(
          id: _asString(row['id']),
          title: _asString(row['title']),
          subTitle: _asString(row['sub_title']),
          author: _asString(row['author']),
          tags: _asString(row['tags']),
          translatedTags: _asString(row['translated_tags']),
          time: _asInt(row['time']),
          maxPage: _asInt(row['max_page']),
          sourceKey: _asString(row['source_key']),
          imageFavoritesEp: _asString(row['image_favorites_ep']),
          other: _asString(row['other']),
        ),
      );
    }
  } catch (error) {
    warnings.add('解析 image_favorites 表失败，图片收藏为空：$error');
  }
}

void _readFolders(
  Database db,
  List<VeneraFolder> out,
  List<String> warnings,
) {
  final orderByName = _readFolderOrders(db, warnings);
  final syncByName = _readFolderSyncs(db, warnings);
  final tableNames = _readFolderTableNames(db, warnings);
  tableNames.sort((a, b) => a.compareTo(b));
  final tableNameSet = tableNames.toSet();

  // 文件夹名：先按 folder_order 里登记的顺序，剩余动态表按表名排序补在后面，
  // 最后统一按 order 排序，保证输出顺序确定。
  final names = <String>[];
  final seen = <String>{};
  for (final name in orderByName.keys) {
    if (seen.add(name)) names.add(name);
  }
  for (final name in tableNames) {
    if (seen.add(name)) names.add(name);
  }
  // 只有 sync 映射、没有排序行与动态表的夹（理论上少见）也保留，避免丢数据。
  for (final name in syncByName.keys) {
    if (seen.add(name)) names.add(name);
  }

  var fallbackOrder = 0;
  if (orderByName.isNotEmpty) {
    var maxOrder = orderByName.values.first;
    for (final value in orderByName.values) {
      if (value > maxOrder) maxOrder = value;
    }
    fallbackOrder = maxOrder + 1;
  }

  for (final name in names) {
    final order = orderByName[name] ?? fallbackOrder++;
    final sync = syncByName[name];
    // folder_order 有名字但动态表不存在，是 venera 里「空收藏夹」的正常形态：
    // 老版本只在添加第一个条目时建表，这里不告警；读表失败才在下面记 warning。
    final items = tableNameSet.contains(name)
        ? _readFolderItems(db, name, warnings)
        : const <VeneraFavoriteItem>[];
    out.add(
      VeneraFolder(
        name: name,
        order: order,
        sourceKey: sync?.sourceKey,
        sourceFolder: sync?.sourceFolder,
        items: items,
      ),
    );
  }
  out.sort((a, b) {
    final byOrder = a.order.compareTo(b.order);
    if (byOrder != 0) return byOrder;
    return a.name.compareTo(b.name);
  });
}

Map<String, int> _readFolderOrders(Database db, List<String> warnings) {
  final result = <String, int>{};
  try {
    final columns = _tableColumns(db, 'folder_order');
    if (!columns.contains('folder_name')) return result;
    final hasOrderValue = columns.contains('order_value');
    final rows = db.select(
      hasOrderValue
          ? 'SELECT "folder_name", "order_value" FROM "folder_order"'
          : 'SELECT "folder_name" FROM "folder_order"',
    );
    for (final row in rows) {
      final name = _asString(row['folder_name']);
      if (name.isEmpty) continue;
      result[name] = hasOrderValue ? _asInt(row['order_value']) : 0;
    }
  } catch (error) {
    warnings.add('解析 venera 收藏夹排序（folder_order）失败：$error');
    result.clear();
  }
  return result;
}

Map<String, _FolderSync> _readFolderSyncs(
  Database db,
  List<String> warnings,
) {
  final result = <String, _FolderSync>{};
  try {
    final columns = _tableColumns(db, 'folder_sync');
    if (!columns.contains('folder_name')) return result;
    final hasSourceKey = columns.contains('source_key');
    final hasSourceFolder = columns.contains('source_folder');
    final selected = <String>['"folder_name"'];
    if (hasSourceKey) selected.add('"source_key"');
    if (hasSourceFolder) selected.add('"source_folder"');
    final rows = db.select(
      'SELECT ${selected.join(', ')} FROM "folder_sync"',
    );
    for (final row in rows) {
      final name = _asString(row['folder_name']);
      if (name.isEmpty) continue;
      result[name] = _FolderSync(
        sourceKey:
            hasSourceKey ? _asNullableNonEmptyString(row['source_key']) : null,
        sourceFolder: hasSourceFolder
            ? _asNullableNonEmptyString(row['source_folder'])
            : null,
      );
    }
  } catch (error) {
    warnings.add('解析 venera 收藏夹来源映射（folder_sync）失败：$error');
    result.clear();
  }
  return result;
}

/// 动态收藏夹表名 = 文件夹名；固定表与 SQLite 内部表不算。
List<String> _readFolderTableNames(Database db, List<String> warnings) {
  final names = <String>[];
  try {
    final rows = db.select(
      "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
    );
    for (final row in rows) {
      final name = _asString(row['name']);
      if (name.isEmpty) continue;
      if (name == 'folder_order' || name == 'folder_sync') continue;
      if (name.startsWith('sqlite_')) continue;
      names.add(name);
    }
  } catch (error) {
    warnings.add('读取 local_favorite.db 的表清单失败，收藏夹为空：$error');
    names.clear();
  }
  return names;
}

List<VeneraFavoriteItem> _readFolderItems(
  Database db,
  String tableName,
  List<String> warnings,
) {
  final items = <VeneraFavoriteItem>[];
  try {
    final columns = _tableColumns(db, tableName);
    if (columns.isEmpty) {
      warnings.add('收藏夹「$tableName」的表不存在或无法读取，条目为空');
      return items;
    }
    if (!columns.contains('id')) {
      warnings.add('收藏夹「$tableName」表结构不认识（缺少 id 列），条目为空');
      return items;
    }
    final orderClause = columns.contains('display_order')
        ? ' ORDER BY "display_order" ASC, "id" ASC'
        : ' ORDER BY "id" ASC';
    final rows = db.select(
      'SELECT ${_selectClause(columns, _folderItemColumns)} '
      'FROM ${_quoteIdentifier(tableName)}$orderClause',
    );
    for (final row in rows) {
      items.add(
        VeneraFavoriteItem(
          id: _asString(row['id']),
          name: _asString(row['name']),
          author: _asString(row['author']),
          // 归一：venera 包内 nhentai 收藏封面带双后缀（cover.webp.webp /
          // cover.jpg.webp，实测 773 条）与协议相对前缀，直接取会 404 / 被当
          // 本地路径；规则与边界见 cover_url_normalizer.dart 文件头。
          coverPath: normalizeNhentaiCoverUrl(_asString(row['cover_path'])),
          type: _asInt(row['type']),
          tags: _parseTags(row['tags']),
        ),
      );
    }
  } catch (error) {
    warnings.add('解析收藏夹「$tableName」失败，条目为空：$error');
    items.clear();
  }
  return items;
}

// ---------------------------------------------------------------------------
// 通用工具
// ---------------------------------------------------------------------------

/// 读取表的列名集合；表不存在时为空集合（不抛错）。
Set<String> _tableColumns(Database db, String tableName) {
  final rows = db.select(
    'PRAGMA table_info(${_quoteIdentifier(tableName)})',
  );
  final columns = <String>{};
  for (final row in rows) {
    final name = _asString(row['name']);
    if (name.isNotEmpty) columns.add(name);
  }
  return columns;
}

/// 生成显式列清单：包内缺列时补 `NULL AS "列名"`，避免 SELECT * 读缺列崩溃。
String _selectClause(Set<String> existingColumns, List<String> columns) {
  return columns
      .map(
        (column) => existingColumns.contains(column)
            ? _quoteIdentifier(column)
            : 'NULL AS ${_quoteIdentifier(column)}',
      )
      .join(', ');
}

String _quoteIdentifier(String name) => '"${name.replaceAll('"', '""')}"';

String _asString(Object? value) {
  if (value == null) return '';
  return value.toString();
}

String? _asNullableString(Object? value) {
  if (value == null) return null;
  return value.toString();
}

/// 空字符串归一为 null：folder_sync 的空串表示「没有来源映射」，不是真实 key。
String? _asNullableNonEmptyString(Object? value) {
  final text = _asNullableString(value);
  if (text == null || text.isEmpty) return null;
  return text;
}

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

/// 收藏夹 tags 列在 venera 里是 JSON 数组文本；非 JSON 时按逗号切分兜底。
///
/// 待核实：老版本 venera 是否可能写入非 JSON 的 tags（当前两种都容错）。
List<String> _parseTags(Object? raw) {
  if (raw == null) return const <String>[];
  final text = raw is String ? raw : raw.toString();
  final trimmed = text.trim();
  if (trimmed.isEmpty) return const <String>[];
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is List) {
      return List<String>.unmodifiable(
        decoded
            .where((element) => element != null)
            .map((element) => element.toString())
            .where((element) => element.isNotEmpty),
      );
    }
    if (decoded is String && decoded.trim().isNotEmpty) {
      return List<String>.unmodifiable(<String>[decoded.trim()]);
    }
  } on FormatException {
    // 不是 JSON：走下面的逗号切分兜底。
  }
  return List<String>.unmodifiable(
    trimmed
        .split(',')
        .map((element) => element.trim())
        .where((element) => element.isNotEmpty),
  );
}

// ---------------------------------------------------------------------------
// zip 解压（isolate 内执行）
// ---------------------------------------------------------------------------

/// isolate 解压产物：只含原始字节，不持有文件句柄/数据库连接，便于跨 isolate 回传。
class _RawVeneraArchive {
  final Uint8List? historyDb;
  final Uint8List? localFavoriteDb;
  final Uint8List? cookieDb;
  final Map<String, Uint8List> sourceFiles;
  final Map<String, String> sourceScripts;
  final List<String> sourceKeys;
  final Map<String, String> sourceKeyNames;
  final List<String> warnings;

  const _RawVeneraArchive({
    required this.historyDb,
    required this.localFavoriteDb,
    required this.cookieDb,
    required this.sourceFiles,
    required this.sourceScripts,
    required this.sourceKeys,
    required this.sourceKeyNames,
    required this.warnings,
  });
}

/// folder_sync 的一行：本机收藏夹与某个自定义源里的源内收藏夹对应关系。
class _FolderSync {
  final String? sourceKey;
  final String? sourceFolder;

  const _FolderSync({this.sourceKey, this.sourceFolder});
}

/// 字节流是否以 zip 魔数开头。
///
/// 接受三种已知签名：普通 zip（`PK\x03\x04`）、空归档（`PK\x05\x06`，
/// `ZipEncoder().encode(Archive())` 的产物）、分卷（`PK\x07\x08`）。
/// 只用于把「传错文件」和「空包」区分开，不做完整结构校验。
bool _looksLikeZip(Uint8List bytes) {
  if (bytes.length < 4) return false;
  // 'P' 'K'
  if (bytes[0] != 0x50 || bytes[1] != 0x4B) return false;
  final third = bytes[2];
  final fourth = bytes[3];
  return (third == 0x03 && fourth == 0x04) ||
      (third == 0x05 && fourth == 0x06) ||
      (third == 0x07 && fourth == 0x08);
}

/// 解压 zip 并按 venera 固定布局挑出需要的条目。
/// 只有 zip 整体无法解码时才抛 [FormatException]；单个条目解压失败、自定义源
/// 路径异常等都只记 warnings，让上层继续使用其它可用数据。
_RawVeneraArchive _extractVeneraArchive(Uint8List bytes) {
  // `ZipDecoder` 对完全不是 zip 的字节流是宽容的：它不抛错，而是返回一个
  // 空 `Archive`。那样「传错文件」会被静默当成「空包」，调用方拿到零条数据
  // 却以为导入成功。这里先按 zip 魔数拦一道，把「不是 zip」与「是空 zip」
  // 区分开 —— 后者（如 `ZipEncoder().encode(Archive())` 产出的
  // `PK\x05\x06...`）仍然放行，由上层按空包处理。
  if (!_looksLikeZip(bytes)) {
    throw const FormatException('venera 包无法解压（不是有效的 zip 或已损坏）');
  }
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } catch (error) {
    throw FormatException('venera 包无法解压（不是有效的 zip 或已损坏）：$error');
  }

  Uint8List? historyDb;
  Uint8List? localFavoriteDb;
  Uint8List? cookieDb;
  var hasHistoryDb = false;
  var hasLocalFavoriteDb = false;
  final sourceFiles = <String, Uint8List>{};
  final sourceScripts = <String, String>{};
  final sourceKeys = <String>[];
  // key → 显示名；与 `sourceKeys` 同步维护（见 `VeneraPackage.sourceKeys` 的说明）。
  final sourceKeyNames = <String, String>{};
  final settingsFiles = <String>[];
  final unknownEntries = <String>[];
  final warnings = <String>[];

  for (final file in archive.files) {
    if (!file.isFile) continue;
    final name = file.name;
    if (name.isEmpty) continue;

    if (name == _historyDbFileName) {
      hasHistoryDb = true;
      historyDb ??= _readArchiveEntryBytes(file, warnings);
    } else if (name == _localFavoriteDbFileName) {
      hasLocalFavoriteDb = true;
      localFavoriteDb ??= _readArchiveEntryBytes(file, warnings);
    } else if (name == _cookieDbFileName) {
      cookieDb ??= _readArchiveEntryBytes(file, warnings);
    } else if (_settingsFileNames.contains(name)) {
      settingsFiles.add(name);
    } else if (name.startsWith(_comicSourcePrefix)) {
      _collectComicSourceEntry(
        name,
        file,
        sourceFiles,
        sourceScripts,
        sourceKeys,
        sourceKeyNames,
        warnings,
      );
    } else {
      // venera 未来可能新增键：按计划记录后忽略，不静默丢弃。
      unknownEntries.add(name);
    }
  }

  if (!hasHistoryDb) {
    warnings.add('包内缺少 history.db，阅读历史与图片收藏为空');
  }
  if (!hasLocalFavoriteDb) {
    warnings.add('包内缺少 local_favorite.db，收藏夹为空');
  }
  if (settingsFiles.isNotEmpty) {
    // 只记一次；设置内容本仓不导入（槽位含义与 venera 未逐项对齐）。
    warnings.add('已跳过设置文件（本仓不导入设置）：${settingsFiles.join('、')}');
  }
  if (unknownEntries.isNotEmpty) {
    warnings.add('包内存在未识别条目，已忽略：${unknownEntries.join('、')}');
  }

  return _RawVeneraArchive(
    historyDb: historyDb,
    localFavoriteDb: localFavoriteDb,
    cookieDb: cookieDb,
    sourceFiles: sourceFiles,
    sourceScripts: sourceScripts,
    sourceKeys: List<String>.unmodifiable(sourceKeys),
    sourceKeyNames: Map<String, String>.unmodifiable(sourceKeyNames),
    warnings: List<String>.unmodifiable(warnings),
  );
}

Uint8List? _readArchiveEntryBytes(ArchiveFile file, List<String> warnings) {
  try {
    final bytes = file.readBytes();
    if (bytes == null) {
      warnings.add('包内条目 ${file.name} 无法解压，已跳过');
      return null;
    }
    return bytes;
  } catch (error) {
    warnings.add('包内条目 ${file.name} 无法解压，已跳过：$error');
    return null;
  }
}

/// 收集 `comic_source/` 下的自定义源：`.data` 保留原始字节，`.js` 保留脚本全文。
void _collectComicSourceEntry(
  String entryName,
  ArchiveFile file,
  Map<String, Uint8List> sourceFiles,
  Map<String, String> sourceScripts,
  List<String> sourceKeys,
  Map<String, String> sourceKeyNames,
  List<String> warnings,
) {
  final fileName = entryName.substring(_comicSourcePrefix.length);
  if (_isUnsafeArchiveFileName(fileName)) {
    // zip-slip 防护：自定义源只允许 `comic_source/<单段文件名>`。
    // 下游导入会按包内相对路径落盘账号数据，路径异常必须在解码期拒绝。
    warnings.add('自定义源条目路径异常，已跳过：$entryName');
    return;
  }
  final lowerName = fileName.toLowerCase();
  final isData = lowerName.endsWith('.data');
  final isJs = lowerName.endsWith('.js');
  if (!isData && !isJs) {
    warnings.add('未知的自定义源文件类型，已跳过：$entryName');
    return;
  }
  if (sourceFiles.containsKey(entryName) ||
      sourceScripts.containsKey(fileName)) {
    warnings.add('自定义源文件重复，已忽略后出现的同名文件：$entryName');
    return;
  }
  final bytes = _readArchiveEntryBytes(file, warnings);
  if (bytes == null) return;

  if (isData) {
    // 键保留包内相对路径，导入层可直接还原 `comic_source/<文件名>` 的落盘位置。
    sourceFiles[entryName] = bytes;
    // .data 文件名（去扩展名）即 source key。
    final key = _withoutExtension(fileName).trim();
    if (key.isEmpty) {
      warnings.add('自定义源文件名缺少 key，已保留文件但未计入 sourceKeys：$entryName');
      return;
    }
    // `.data` 只有文件名、没有显示名；同名 `.js` 若在后面出现会把名字补上。
    _addSourceKey(key, null, entryName, sourceKeys, sourceKeyNames, warnings);
    return;
  }

  // .js 是源脚本本身：整段保留，交给导入层装进 `JsSources`。
  // 用 `allowMalformed` 而不是拦下非法 UTF-8：装不上的源由安装器给出真实
  // 原因（那才是用户能看懂的失败信息），在这里先替换成 � 只会让错误更难查；
  // 真正无法解析的脚本在 install 阶段会以语法错误计入 failed。
  final text = utf8.decode(bytes, allowMalformed: true);
  sourceScripts[fileName] = text;
  // source key 仍按源码里的 key 字段提取，供 `type`→来源 映射反查
  // （venera 的 type 是 `key.hashCode`）。提取不到时退回文件名——
  // 这一步只是映射候选，不决定装不装得上。
  final key = _extractJsSourceKey(text) ?? _withoutExtension(fileName).trim();
  if (key.isEmpty) {
    warnings.add('无法从自定义源 $entryName 中解析 key，未计入 sourceKeys');
    return;
  }
  // 显示名同样从源码提取（venera 源写成 `name = "..."` 类字段）；
  // 提不到就让调用方退回 key —— 显示 `wnacg` 也比显示哈希数字有用。
  _addSourceKey(
    key,
    _extractJsSourceName(text),
    entryName,
    sourceKeys,
    sourceKeyNames,
    warnings,
  );
}

/// zip-slip 防护：拒绝空名、`..`、路径分隔符、绝对路径（含 Windows 盘符）。
bool _isUnsafeArchiveFileName(String fileName) {
  if (fileName.isEmpty || fileName == '.' || fileName == '..') return true;
  if (fileName.contains('..')) return true;
  if (fileName.contains('/') || fileName.contains('\\')) return true;
  if (p.isAbsolute(fileName)) return true;
  if (RegExp(r'^[A-Za-z]:').hasMatch(fileName)) return true;
  if (fileName.contains('\u0000')) return true;
  return false;
}

String _withoutExtension(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0) return fileName;
  return fileName.substring(0, dot);
}

String? _extractJsSourceKey(String sourceText) {
  for (final match in _jsSourceKeyPattern.allMatches(sourceText)) {
    final key = (match.group(1) ?? '').trim();
    if (key.isNotEmpty) return key;
  }
  return null;
}

/// 从自定义源 `.js` 源码里解析它声明的 source key；解析不到返回 null。
///
/// 为什么公开：导入执行层（`venera_import_service.dart`）要按同一个 key 去
/// 找该源的 `.data` 并作为安装初始数据。两边各写一条正则必然慢慢漂移，所以
/// 只留这一处实现。注意它只是「候选 key」——权威值是安装器从源实例上读到的
/// `key`，两者不一致（少见）时以安装器为准。
String? extractVeneraJsSourceKey(String sourceText) =>
    _extractJsSourceKey(sourceText);

/// 从自定义源 `.js` 源码里解析它声明的显示名（`name` 字段）；解析不到返回 null。
///
/// 与 [extractVeneraJsSourceKey] 并列且同一口径（先到先得、只认字面量）。
/// 为什么公开：解码层用它填 `VeneraPackage.sourceKeyNames`；导入层再把这份
/// 名字写进 `SourceTypeIndex`，让源卸载后收藏/历史仍能显示源名。
String? extractVeneraJsSourceName(String sourceText) =>
    _extractJsSourceName(sourceText);

String? _extractJsSourceName(String sourceText) {
  for (final match in _jsSourceNamePattern.allMatches(sourceText)) {
    final name = (match.group(1) ?? '').trim();
    if (name.isNotEmpty) return name;
  }
  return null;
}

/// 登记一个自定义源 key（并可选地登记显示名）。
///
/// `.js` 与 `.data` 常常声明同一个 key（成对出现的源与账号数据），这里按
/// 「保留先到者、名字取更具体的那份」处理：
/// - 第一次见到某个 key 时连名字一起记；`.data` 没有名字，先记为 null；
/// - 之后同名 `.js` 带来名字时，把 null / 空名字补上（反过来 `.js` 先到、
///   `.data` 后到时，已有的名字不会被空值覆盖）。
///
/// 同名重复仍记 warning（保持既有提示；用户要知道包里带了重复 key）。
void _addSourceKey(
  String key,
  String? name,
  String entryName,
  List<String> sourceKeys,
  Map<String, String> sourceKeyNames,
  List<String> warnings,
) {
  final trimmedName = name?.trim();
  if (sourceKeys.contains(key)) {
    warnings.add('自定义源 key 重复，已去重：$key（$entryName）');
    final existingName = sourceKeyNames[key];
    if ((existingName == null || existingName.isEmpty) &&
        trimmedName != null &&
        trimmedName.isNotEmpty) {
      sourceKeyNames[key] = trimmedName;
    }
    return;
  }
  sourceKeys.add(key);
  if (trimmedName != null && trimmedName.isNotEmpty) {
    sourceKeyNames[key] = trimmedName;
  }
}

// ---------------------------------------------------------------------------
// venera `type` → 本仓 `type` 的映射
//
// venera 的 type 列有两种形态：旧版 Pica 包的 0~6 枚举，以及新版 venera 的
// `sourceKey.hashCode`。两者都必须先还原成 source key，再查本仓内置源表；
// 非内置源落「JS 统一口径」`custom_js_<key>` 的哈希（89 §15.13 T3）。
// 规则与依据见 `docs/计划/round-01/69-计划-venera包导入.md` §6.2 与 89 §15。
// ---------------------------------------------------------------------------

/// venera 的 `type` int → 本仓 `type` int 的映射结果。
///
/// ## 识别失败不再丢数据
///
/// 早先识别失败返回 `type == null`，导入层据此 `continue` 丢掉整行 —— 用户
/// 因为「本机没装这个源」永久失去收藏/历史。现在失败也返回**可落库**的结果：
/// [type] 原样保留 venera 的原始值（旧枚举的一格，或 `key.hashCode` 大数），
/// [isUnknownSource] 为 true、[sourceKey] 为 null。调用方必须照常落库，只把
/// [skipReason] 汇总进 warnings。
///
/// 为什么保留原始值是安全的：它只影响「显示名」与「能不能打开」两条展示链路
/// （注册表认不出时显示 `未知来源(#...)`、打开时明确说来源不可用），不参与
/// 去重身份（`canonicalIdentityOf` 退化成 `type:<n>` 稳定值），拿不到源 key
/// 时下载 id 候选也不会拼出一个猜测的前缀。落库形态见
/// `comic_source_type_registry.dart` 的 `storageTypeOf`：它只对「旧三级能认出
/// 的 type」做归一，认不出的原样保留。
class VeneraTypeMapping {
  /// 映射后的本仓 type 值。**识别失败时也非 null**：[isUnknownSource] 为 true
  /// 时它就是 venera 的原始 type。
  ///
  /// 类型保持可空是为了兼容既有调用点：导入匹配层
  /// （`venera_import_matcher.dart`）等仍按 `type == null` 过滤「来源不可识别」
  /// 的条目（该过滤语义仍然正确：没有 key 就不给下载目录猜来源）。映射函数
  /// 现已保证非 null，判断来源是否可识别应优先看 [isUnknownSource] / [sourceKey]。
  final int? type;

  /// 是否为内置源（true 时 [type] 就是本仓枚举值）。
  final bool isBuiltin;

  /// 命中的源 key（'jm' / 'picacg' / 'custom_xxx' 等）；来源未知时为 null。
  ///
  /// 非内置源返回 venera 旧口径 `custom_<key>`（发生 collision 回退时是
  /// `custom_<key>_2`）；原始 venera key 即去掉 `custom_` 前缀后的部分
  /// （回退时还需要再剥掉末尾的 `_2`）。
  ///
  /// ⚠️ **89 §15.13 T3 起，非内置源的 [type] 不再等于 [sourceKey].hashCode**：
  /// [type] 改用 JS 统一口径 `custom_js_<key>` 的哈希（与 JS 自下收藏、
  /// 归一后下载行的 sourceKey 对齐）；[sourceKey] 仍返回旧口径，因为覆盖
  /// 线索 / 匹配基线 / 来源索引登记（`venera_import_matcher.dart`、
  /// `_collectSourceTypeRecords`）都按旧口径解析，且 `unifiedDownloadIdFor` 与
  /// `resolveVeneraDetailSourceKey` 同时接受两种前缀。需要 type 哈希串时请
  /// 用 [type]，不要自行对 [sourceKey] 取 hashCode。
  final String? sourceKey;

  /// 是否为「无法识别来源」：此时 [type] 是 venera 原始值、[sourceKey] 为 null。
  ///
  /// 记录仍要落库（不丢用户数据），但无法写进 `SourceTypeIndex`（没有 key），
  /// 显示名会退化成 `未知来源(#<type>)`。
  final bool isUnknownSource;

  /// 来源无法识别的原因（供 warnings 汇总）；识别成功时为 null。
  ///
  /// **不再是「该行应跳过」的信号**：行仍要落库，见类注释。
  final String? skipReason;

  const VeneraTypeMapping._({
    this.type,
    required this.isBuiltin,
    this.sourceKey,
    this.isUnknownSource = false,
    this.skipReason,
  });
}

/// 把 venera 收藏条目的 `type` 映射为本仓收藏 type（`FavoriteType.key`）。
///
/// [sourceKeys] 取 `VeneraPackage.sourceKeys`，用于把 hashCode 形态的 type
/// 反查回 source key。
///
/// 识别顺序：
/// 1. `type ∈ {0,1,2,3,4,5,6}` 视为旧版 Pica 枚举，收藏表为
///    `0→picacg, 1→ehentai, 2→jm, 3→hitomi, 4→wnacg, 6→nhentai`；
///    **没有 5**，命中 5 时按「来源未知」保留原值（不猜、不静默落 custom）。
/// 2. 否则把 `type` 当 `sourceKey.hashCode`，在 [sourceKeys] 里反查 key；
///    反查不到时按「来源未知」保留原始大数。
/// 3. 反查到的 key（含旧映射得到的 key）再查内置源表：
///    `picacg→0, ehentai→1, jm→2, komiic→8, nhentai→6, pixiv→9`。
/// 4. 未命中内置源 → type 取 JS 统一口径 `custom_js_<key>` 的运行时 hashCode
///    （89 §15.13 T3，与 JS 自下收藏 / 归一后下载行对齐）；若恰好撞上本仓已
///    占用枚举值 `{0,1,2,3,4,6,7,8,9}`，改用 `custom_js_<key>_2` 再算一次
///    （只回退一次，不循环）。此时 [VeneraTypeMapping.sourceKey] 仍返回 venera
///    旧口径 `custom_<key>`（回退时带 `_2`）——见该类字段注释。
///
/// 例：旧值 3 得到 key `hitomi`；命中不了内置表，最终落 `custom_hitomi`。
///
/// ⚠️ `type == 0` 有歧义：venera 的本地漫画 `ComicType.local` 也是 0。
/// 本函数只看 type、看不到 cover，**调用方必须自行处理**：`cover_path`
/// 以 `http://`/`https://` 开头才按 PicACG 导入，否则视为本地漫画跳过。
VeneraTypeMapping mapVeneraFavoriteType(
  int veneraType,
  List<String> sourceKeys,
) {
  return _mapVeneraType(
    veneraType: veneraType,
    sourceKeys: sourceKeys,
    tableLabel: '收藏',
    legacySourceKey: _legacyFavoriteSourceKey,
    builtinTypeForSourceKey: _builtinFavoriteType,
  );
}

/// 把 venera 阅读历史的 `type` 映射为本仓历史 type（`HistoryType.value`）。
///
/// 与收藏侧的差异：
/// - 旧版枚举表为 `0→picacg, 1→ehentai, 2→jm, 3→hitomi, 4→wnacg,
///   5→nhentai`，**没有 6**，命中 6 时按「来源未知」保留原值；
/// - 内置源表为 `picacg→0, ehentai→1, jm→2, nhentai→5, pixiv→8,
///   komiic→'Komiic'.hashCode`。
///
/// Komiic 在历史侧**必须**用大写 `'Komiic'.hashCode`：本仓既有历史就是这样
/// 落库的（见 `lib/pages/online_comic/komiic_comic_page_v2.dart` 的
/// `onRead`，以及 `history.dart` 的源列表）。写成小写会与既有 Komiic 历史
/// 不同源，`HistoryType.name` 还会退化成 other。
///
/// [sourceKeys] 与 type=0 歧义的约定同 [mapVeneraFavoriteType]。
VeneraTypeMapping mapVeneraHistoryType(
  int veneraType,
  List<String> sourceKeys,
) {
  return _mapVeneraType(
    veneraType: veneraType,
    sourceKeys: sourceKeys,
    tableLabel: '历史',
    legacySourceKey: _legacyHistorySourceKey,
    builtinTypeForSourceKey: _builtinHistoryType,
  );
}

/// 收藏/历史共用的映射骨架；两侧只有旧表与内置表不同。
VeneraTypeMapping _mapVeneraType({
  required int veneraType,
  required List<String> sourceKeys,
  required String tableLabel,
  required String? Function(int veneraType) legacySourceKey,
  required int? Function(String sourceKey) builtinTypeForSourceKey,
}) {
  String? sourceKey;

  if (veneraType >= 0 && veneraType <= 6) {
    sourceKey = legacySourceKey(veneraType);
    if (sourceKey == null) {
      // 旧枚举里该侧没有这一格（收藏侧 5 / 历史侧 6）：不猜来源，但保留原值。
      return VeneraTypeMapping._(
        type: veneraType,
        isBuiltin: false,
        isUnknownSource: true,
        skipReason: '未知旧 type=$veneraType（表=$tableLabel）',
      );
    }
  } else {
    for (final key in sourceKeys) {
      if (key.hashCode == veneraType) {
        sourceKey = key;
        break;
      }
    }
    if (sourceKey == null) {
      // 包内没有这个 key（没带该源的 .js / .data，或没装该源）：哈希不可逆，
      // 只能保留 venera 原始大数，让这行数据不丢。
      return VeneraTypeMapping._(
        type: veneraType,
        isBuiltin: false,
        isUnknownSource: true,
        skipReason: 'type=$veneraType 无法匹配任何已知源 key',
      );
    }
  }

  final builtinType = builtinTypeForSourceKey(sourceKey);
  if (builtinType != null) {
    return VeneraTypeMapping._(
      type: builtinType,
      isBuiltin: true,
      sourceKey: sourceKey,
    );
  }

  // 自定义源 type 统一走 JS 口径 `custom_js_<key>`（89 §15.13 T3）：JS 自下
  // 收藏、归一后下载行都用这个形态，`candidateDownloadIds` 才能自然命中
  // `js_<hash>` 统一下载 id。`sourceKey` 字段仍返回 venera 旧口径
  // `custom_<key>`：它被覆盖线索 / 匹配基线 / 来源索引登记消费，那些链路按
  // 旧口径解析；`unifiedDownloadIdFor` / `resolveVeneraDetailSourceKey` 两种
  // 前缀都接受，下游不会因此断链（本轮不改 `comic_source_type_registry` /
  // `venera_import_service` 的索引登记，避免它们只剥一层前缀的既有行为被扰动）。
  var customKey = 'custom_$sourceKey';
  var unifiedTypeKey = 'custom_js_$sourceKey';
  var customType = unifiedTypeKey.hashCode;
  if (_occupiedRepoTypeKeys.contains(customType)) {
    customKey = '${customKey}_2';
    unifiedTypeKey = '${unifiedTypeKey}_2';
    customType = unifiedTypeKey.hashCode;
  }
  return VeneraTypeMapping._(
    type: customType,
    isBuiltin: false,
    sourceKey: customKey,
  );
}

/// 计划 §6.2 指定的 collision 检查集合：本仓 `FavoriteType` 已占用的槽位。
///
/// 注意 `HistoryType` 还占用 5（nhentai）；本集合按计划只覆盖收藏侧枚举，
/// custom key 的 hashCode 恰好等于 5 的概率极低，暂未额外处理；若将来要
/// 严格按表区分，应把集合做成按调用侧传入的参数。
const Set<int> _occupiedRepoTypeKeys = <int>{0, 1, 2, 3, 4, 6, 7, 8, 9};

/// 旧版 Pica 收藏 type → source key（0/1/2/3/4/6，无 5）。
String? _legacyFavoriteSourceKey(int veneraType) {
  return switch (veneraType) {
    0 => 'picacg',
    1 => 'ehentai',
    2 => 'jm',
    3 => 'hitomi',
    4 => 'wnacg',
    6 => 'nhentai',
    _ => null,
  };
}

/// 旧版 Pica 历史 type → source key（0/1/2/3/4/5，无 6）。
String? _legacyHistorySourceKey(int veneraType) {
  return switch (veneraType) {
    0 => 'picacg',
    1 => 'ehentai',
    2 => 'jm',
    3 => 'hitomi',
    4 => 'wnacg',
    5 => 'nhentai',
    _ => null,
  };
}

/// 本仓收藏内置源 key → `FavoriteType.key`。
///
/// Komiic 同时收小写（venera 注册名）与大写（Pica 数据里既有的写法）：
/// 本仓收藏侧对两者本就按同一来源处理（见 `local_favorites.dart` 的
/// `isSameFavoriteSource`，其判定规则在 `comic_source_type_registry.dart`）。
int? _builtinFavoriteType(String sourceKey) {
  return switch (sourceKey) {
    'picacg' => 0,
    'ehentai' => 1,
    'jm' => 2,
    'komiic' || 'Komiic' => 8,
    'nhentai' => 6,
    'pixiv' => 9,
    _ => null,
  };
}

/// 本仓历史内置源 key → `HistoryType.value`。
///
/// 历史侧的 Komiic 在本仓落库为**大写** `'Komiic'.hashCode`，不是枚举 8
/// （历史枚举里 8 是 Pixiv）；这里必须与既有写入侧保持一致。
int? _builtinHistoryType(String sourceKey) {
  return switch (sourceKey) {
    'picacg' => 0,
    'ehentai' => 1,
    'jm' => 2,
    'nhentai' => 5,
    'pixiv' => 8,
    'komiic' || 'Komiic' => 'Komiic'.hashCode,
    _ => null,
  };
}
