/// 把 Pixiv 的下载内容从旧根搬到 Pixiv 专属根（36 号）。
///
/// ## 为什么需要它
///
/// 36 号之前 Pixiv 跟随默认下载根，所以老内容都躺在 `<数据目录>/download` 里
/// —— 用户真机截图看到的就是「Pixiv 的目录 / 单图 / zip 裸露在 download 里」。
/// 把默认根改成 `<数据目录>/download_pixiv` 只影响**新**下载，
/// 已经落盘的那些必须显式搬一次，否则"裸露"的问题一点没解决。
///
/// ## 与 `download_directory_migration.dart` 的区别
///
/// 那个是"**整目录**换位置"（用户换「本应用下载目录」时把所有内容都搬走），
/// 最小单位是"根目录下的每一个条目"，没有来源过滤。
/// 本文件只挑出 **Pixiv 的那几条**搬走，其余原样留在原处 —— 两者不能互相替代。
///
/// ## 实体与记录必须成对搬
///
/// 每个下载根各有自己的 `download.db`（`OnlineDownloadManager._openDownloadDb`），
/// 记录里的 `directory` 列是**绝对路径**。所以一次搬迁要做三件事：
///
/// 1. 把实体（目录 / 单图 / zip）移到新根；
/// 2. 在新根的 db 里 upsert 该记录（`directory` 指向新路径）；
/// 3. 从旧根的 db 里删除该记录。
///
/// 只搬文件不改记录 → 列表还指向旧路径（打不开）；
/// 只改记录不搬文件 → 列表指向不存在的路径（同样打不开）。
///
/// ## 可重入
///
/// 目标已存在同名实体的直接跳过（但记录照搬）。中断后重跑不会重复搬运，
/// 也不会把已经搬过去的内容再搬一次。
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/download_directory_migration.dart'
    show kDownloadMigrationPartialSuffix;
import 'package:picakeep/foundation/download_migration_controller.dart';
import 'package:picakeep/foundation/download_model.dart';
import 'package:picakeep/foundation/file_copy_progress.dart';
import 'package:picakeep/foundation/migration_task.dart';
import 'package:picakeep/foundation/migration_metadata_reader.dart';
import 'package:picakeep/foundation/pixiv_download_root.dart';
import 'package:picakeep/foundation/pixiv_library_merge_gate.dart';
import 'package:picakeep/foundation/windows_rename_retry.dart';
import 'package:sqlite3/sqlite3.dart';

/// 下载根里的数据库文件名（与 `OnlineDownloadManager` 一致）。
const String kPixivMigrationDownloadDbName = 'download.db';

/// 迁移任务壳里的链路标识（074 P2）。`stage` / `kind` 都是本文件的字符串，
/// 壳不定义共享枚举。
const String kPixivLegacyMigrationTaskKind = 'pixiv_legacy_move';

/// 测试注入点：默认 `null` 时走 [retryWindowsRename]。
///
/// 之所以不用 `retryWindowsRename` 自身计数：它在非 Windows 直接 rethrow、
/// Windows 下也只有 errno ∈ {5,32,33} 才重试（`windows_rename_retry.dart:13-18`），
/// 测不出稳定信号。测试注入计数包装后可以断言"同盘只 rename 一次、未进 staging"。
@visibleForTesting
Future<T> Function<T>(Future<T> Function())? debugRenameRetry;

/// 目标冲突隔离后缀里用的时间戳来源（测试可替换成固定值）。
@visibleForTesting
DateTime Function() debugConflictClock = DateTime.now;

Future<T> _renameWithRetry<T>(Future<T> Function() rename) {
  final inject = debugRenameRetry;
  if (inject != null) {
    return inject<T>(rename);
  }
  return retryWindowsRename<T>(rename);
}

/// 迁移结果。
class PixivMigrationResult {
  const PixivMigrationResult({
    required this.movedEntries,
    required this.skippedEntries,
    required this.failures,
    this.failedIds = const <String>[],
  });

  /// 实际移动了实体的条数（**本次调用**的口径，不是整批累计）。
  final int movedEntries;

  /// 只搬了记录、没动实体的条数（目标已存在，或源实体已不在）。
  final int skippedEntries;

  /// 出错的条目描述（每条一句话）。
  final List<String> failures;

  /// 失败条目的 id（与 `download` 表主键同口径），供"只重试失败项"按 id 过滤。
  ///
  /// ⚠️ 与 [failures] **不是**一一对应：`failures` 里可能有一条
  /// 「迁移失败：<整体异常>」这种没有对应条目的记录（外层 catch）。那种情况下
  /// 没有可重试的 id，所以"要不要显示重试按钮"必须按 [failedIds] 判，
  /// 按 `failures` 判会出现"点了重试却一条都不搬"的空按钮。
  ///
  /// 用 `id` 而不是 `baseName` 过滤：同名条目会串（066 §8 R6）。
  final List<String> failedIds;

  /// 这次有没有需要搬的东西。
  bool get hasWork => movedEntries > 0 || skippedEntries > 0;
}

class _PixivRow {
  _PixivRow({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.time,
    required this.directory,
    required this.size,
    required this.json,
  });

  final String id;
  final String title;
  final String subtitle;
  final Object? time;
  final String directory;
  final Object? size;
  final String json;
}

/// 去掉首尾空白与**结尾的分隔符**。
///
/// ⚠️ **不要把路径里的 `\` 统一换成 `/`**：那样 `p.join(target, name)` 在 Windows 上
/// 会拼出 `C:/...\name` 这种混合分隔符的路径，写进 db 的 `directory` 就不再是
/// 规范的绝对路径（真机上表现为"列表里点不开"）。
/// 归一只用于**比较与拼接**，不改变分隔符本身。
String _normalize(String path) {
  var value = path.trim();
  while (value.length > 1 && (value.endsWith('/') || value.endsWith('\\'))) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// 打开下载根里的 `download.db`。
///
/// ⚠️ **刻意不再执行 `create table if not exists`**。
///
/// 旧实现是"在目标根建一张空表、再把记录逐行 insert 进去"。这条路有两个
/// 治不好的毛病，也正是用户否决它的原因：
/// 1. 它只认得本文件写死的 7 个列。库里如果还有本模块不认识的列、索引、
///    触发器，复制过去全部消失 —— 用户看到的"数据库完整"就成了空话；
/// 2. 它不是一个原子动作：中途崩溃/断电会在目标根留下一个**半填的库**，
///    而源库此时可能已经删掉了一部分行，两边都不完整。
///
/// 现在目标库只由 [_copyPixivDatabase] **整文件复制**生成；本函数退化成
/// 单纯的 open。调用方必须先确认文件存在（`_readPixivRows` 也对缺表做了兜底）。
Database _openDb(String rootPath) =>
    sqlite3.open(p.join(rootPath, kPixivMigrationDownloadDbName));

/// 这是不是一条 Pixiv 记录。
///
/// 判据与「已下载」页的过滤**共用** [isPixivDownloadedItem]：两处口径一旦分叉，
/// 就会出现"页面上过滤掉了、迁移却漏掉一条"（或反过来）这种对不上的现象。
bool _rowIsPixiv(String id, String rawJson) {
  if (rawJson.isNotEmpty) {
    final parsed = parseDownloadedItemRecordJson(id, rawJson);
    if (parsed != null && isPixivDownloadedItem(parsed)) {
      return true;
    }
  }
  // json 解析不出来（老式行）时只能靠 id 前缀。
  return isPixivDownloadId(id);
}

List<_PixivRow> _readPixivRows(Database db) {
  final result = db.select(
    'select id, title, subtitle, time, directory, size, json from download',
  );
  final rows = <_PixivRow>[];
  for (final row in result) {
    final id = row['id']?.toString() ?? '';
    if (id.isEmpty) {
      continue;
    }
    final json = row['json']?.toString() ?? '';
    if (!_rowIsPixiv(id, json)) {
      continue;
    }
    rows.add(
      _PixivRow(
        id: id,
        title: row['title']?.toString() ?? '',
        subtitle: row['subtitle']?.toString() ?? '',
        time: row['time'],
        directory: row['directory']?.toString() ?? '',
        size: row['size'],
        json: json,
      ),
    );
  }
  return rows;
}

/// 目标库的 `.part` 名。
///
/// 复用实体迁移的残留后缀，而不是自造 `.part`：入口的
/// [_cleanupPartialArtifacts] 与各处的残留扫描都认这个后缀，一次清理能同时
/// 带走实体残留和库残留；自造后缀会变成没人认领的孤儿文件。
String _dbPartialPath(String targetRoot) =>
    '${p.join(targetRoot, kPixivMigrationDownloadDbName)}'
    '$kDownloadMigrationPartialSuffix';

/// 目标库改名留档用的时间戳（`download.db.bak-<毫秒>`）。
///
/// 用毫秒而不是秒：本迁移可能被用户连点两次，秒级会撞名，而撞名意味着
/// "覆盖备份" —— 备份唯一的价值就是还能找回来。
String _uniqueDbBackupPath(String dbPath) {
  final stamp = debugConflictClock().millisecondsSinceEpoch;
  var candidate = '$dbPath.bak-$stamp';
  for (var i = 2;
      FileSystemEntity.typeSync(candidate) != FileSystemEntityType.notFound;
      i++) {
    candidate = '$dbPath.bak-${stamp}_$i';
  }
  return candidate;
}

/// 对 [dbPath] 跑一次 `pragma integrity_check`，只有恰好 `ok` 才算通过。
///
/// 行数对**不代表**库是好的：复制可能在写到一半时被打断，留下"页坏了但
/// 记录还在"的库。那种库一旦被当成交付物发布，用户看到的就是打不开的列表。
bool _dbIntegrityOk(String dbPath) {
  Database? db;
  try {
    if (!File(dbPath).existsSync()) return false;
    db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    final rows = db.select('pragma integrity_check');
    if (rows.isEmpty) return false;
    return rows.first.values.first == 'ok';
  } catch (_) {
    return false;
  } finally {
    db?.dispose();
  }
}

/// [dbPath] 里 Pixiv 记录的行数。读不出来返回 `null`（与 0 行区分）。
int? _pixivRowCount(String dbPath) {
  Database? db;
  try {
    if (!File(dbPath).existsSync()) return null;
    db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    return _readPixivRows(db).length;
  } catch (_) {
    return null;
  } finally {
    db?.dispose();
  }
}

/// 测试注入点：复制完成、校验之前对 `.part` 做一次变换。
///
/// 用来构造"坏库"场景 —— 真实的半写库无法在单测里稳定复现，但"校验必须
/// 拦住坏库、并且必须删掉 .part"这条契约必须有回归网。
@visibleForTesting
Future<void> Function(String partPath)? debugDbCopyTransform;

/// 把源根的 `download.db` **整文件**复制成目标根的库。
///
/// ## 为什么放弃"建空表再逐行填"
///
/// 旧做法（`create table if not exists` + 逐条 `insert or replace`）有两个
/// 治不好的问题，也是这次改动的直接原因：
///
/// 1. **结构信息丢失**：它只写自己认识的 7 个列。库里如果还有别的列、索引、
///    触发器，复制过去全部消失。用户的要求是"保持数据库完整性"，逐列搬运
///    从原理上就做不到这件事；
/// 2. **不是原子动作**：中途失败会在目标根留下一个**半填的库**。此时源库
///    可能已经删掉了部分行，两边都不完整 —— 比"没开始搬"糟得多。
///
/// 整文件复制天然解决这两点：结构原样保留，而"发布"是一次 rename，
/// 要么旧库、要么新库，不存在半填状态。
///
/// ## 步骤
///
/// 1. `File.copy(source/download.db → target/download.db.<残留后缀>)`；
/// 2. 只读打开 `.part` 跑 `integrity_check`，必须 `ok`；
/// 3. 用 [_readPixivRows] 数 Pixiv 行，必须与源库**完全一致**（复制保真的
///    硬指标：此时还没删行，少一条就说明复制坏了）；
/// 4. 只留本批真正迁移的 Pixiv 行（其余来源的行与记录里的 `directory`
///    都是相对**源根**的，跟过来就是一批打不开的孤儿）；
/// 5. 把迁移行的 `directory` 改写成相对名（与写入侧同口径）；
/// 6. 目标已有库时，把它独有的行补回来（见下方"为什么必须合并"）；
/// 7. 再校验一次，然后 rename 发布；旧目标库改名 `.bak-<stamp>` 留档。
///
/// 任何一步失败都返回 `ok=false`，并且**一定删掉 `.part`**：残留的半成品
/// 既没用，又会被下一次运行误当成"上次的成果"。
///
/// ## 为什么必须合并目标已有的行
///
/// "目标没有非 Pixiv 行"并不等于"目标库是空的"：上一次迁移搬过来的 Pixiv
/// 记录就躺在里面。只按源库覆盖会把它们整批抹掉 —— 那些作品的实体已经在
/// 目标根里，记录却没了，等于凭空制造一批孤儿文件。
///
/// 所以只要目标库存在，就把它的行按 id `insert or ignore` 补进来（`or ignore`
/// 而不是 `or replace`：同一个 id 下源库的记录更新，源版本必须赢）。
/// 这也顺带覆盖了"目标根里本来就有其它来源的记录"这种合并路径 —— 它们指向
/// 目标根内的相对目录，留着才是对的。
Future<({bool ok, int sourceRows, int targetRows})> _copyPixivDatabase({
  required String sourceRoot,
  required String targetRoot,
  Set<String>? migratedIds,
  Map<String, String>? directoryById,
}) async {
  final sourceDbPath = p.join(sourceRoot, kPixivMigrationDownloadDbName);
  final targetDbPath = p.join(targetRoot, kPixivMigrationDownloadDbName);
  final partPath = _dbPartialPath(targetRoot);
  if (!File(sourceDbPath).existsSync()) {
    return (ok: false, sourceRows: 0, targetRows: 0);
  }
  try {
    // 上一次中断留下的 .part 先清掉：`File.copy` 会覆盖文件，但残留若是个
    // 目录就直接抛，清一次让路径形状确定。
    await _deleteIfExists(partPath);
    await Directory(targetRoot).create(recursive: true);
    await File(sourceDbPath).copy(partPath);

    final transform = debugDbCopyTransform;
    if (transform != null) await transform(partPath);

    // ① 完整性：先问 sqlite 自己，再看行数。顺序不能反 —— 坏库上数行数
    // 可能抛出更难解读的异常，把"库坏了"伪装成别的错误。
    if (!_dbIntegrityOk(partPath)) {
      return (ok: false, sourceRows: 0, targetRows: 0);
    }
    // ② 保真：**刚复制出来、还没动过**的库必须与源库一条不差。
    //
    // 这一条只验证"复制本身有没有丢内容"，所以拿源库总条数比 —— 此时
    // 还没删任何行，两边就该完全相等。删行是第 ③ 步的事，删完后再验一次
    // （见 ⑥），两步分开才能定位到底是"复制坏了"还是"删多了"。
    final sourceRows = _pixivRowCount(sourceDbPath);
    final partRows = _pixivRowCount(partPath);
    if (sourceRows == null || partRows == null || partRows != sourceRows) {
      return (
        ok: false,
        sourceRows: sourceRows ?? 0,
        targetRows: partRows ?? 0,
      );
    }
    // 第 ③ 步之后要留住的条数：给了子集就按子集，否则就是全部 Pixiv 行。
    final expectedRows = migratedIds?.length ?? sourceRows;

    Database? db;
    try {
      db = sqlite3.open(partPath);
      db.execute('pragma busy_timeout=5000');
      // ③ 只保留本批迁移的 Pixiv 行。
      //
      // 用临时表而不是 `id not in (?,?,...)`：几百上千条 id 会撞上 SQLite 的
      // 参数上限（老版本 999），而且拼 SQL 还得自己转义。
      final keep = <String>{};
      for (final row in _readPixivRows(db)) {
        if (migratedIds == null || migratedIds.contains(row.id)) {
          keep.add(row.id);
        }
      }
      db.execute('create temp table _picakeep_keep (id text primary key)');
      try {
        final insert =
            db.prepare('insert or ignore into _picakeep_keep (id) values (?)');
        try {
          for (final id in keep) {
            insert.execute(<Object?>[id]);
          }
        } finally {
          insert.dispose();
        }
        db.execute(
            'delete from download where id not in (select id from _picakeep_keep)');
      } finally {
        db.execute('drop table if exists _picakeep_keep');
      }
      // ④ `directory` 改写成相对名。
      //
      // 源库里这一列指向**源根**，原样带过来就是"记录指向旧位置"，
      // 列表里点开必然打不开。写入侧存的就是相对名，这里必须同口径。
      if (directoryById != null && directoryById.isNotEmpty) {
        final update =
            db.prepare('update download set directory = ? where id = ?');
        try {
          for (final entry in directoryById.entries) {
            update.execute(<Object?>[entry.value, entry.key]);
          }
        } finally {
          update.dispose();
        }
      }
      // ⑤ 合并目标已有库独有的行（理由见函数注释）。
      if (File(targetDbPath).existsSync()) {
        db.execute('attach database ? as old', <Object?>[targetDbPath]);
        try {
          final columns = _sharedDownloadColumns(db);
          if (columns.isNotEmpty) {
            final list = columns.map((c) => '"$c"').join(', ');
            db.execute('insert or ignore into main.download ($list) '
                'select $list from old.download');
          }
        } finally {
          db.execute('detach database old');
        }
      }
    } finally {
      db?.dispose();
    }

    // ⑥ 改过结构之后必须再验一次：删行/改列本身也可能把库写坏。
    if (!_dbIntegrityOk(partPath)) {
      return (ok: false, sourceRows: sourceRows, targetRows: 0);
    }
    final publishedRows = _pixivRowCount(partPath);
    if (publishedRows == null || publishedRows < expectedRows) {
      return (
        ok: false,
        sourceRows: sourceRows,
        targetRows: publishedRows ?? 0,
      );
    }

    // ⑦ 发布。目标若有库，先改名留档 —— 不删、不静默覆盖。
    final targetFile = File(targetDbPath);
    String? backupPath;
    if (targetFile.existsSync()) {
      backupPath = _uniqueDbBackupPath(targetDbPath);
      await retryWindowsRename(() => targetFile.rename(backupPath!));
    }
    try {
      // 旧库的 `-wal` / `-shm` / `-journal` 必须一起清掉：它们描述的是**旧库**
      // 的页面状态，留在原处会被 sqlite 套到新库上，等于凭空制造一个坏库。
      for (final sidecar in const <String>['-wal', '-shm', '-journal']) {
        await _deleteIfExists('$targetDbPath$sidecar');
      }
      await retryWindowsRename(() => File(partPath).rename(targetDbPath));
    } catch (_) {
      // 发布失败：目标位置此刻没有库，而旧库已被改名 —— 必须改回来，
      // 否则用户的目标根"库没了"，比这次没迁移更糟。
      if (backupPath != null && File(backupPath).existsSync()) {
        try {
          await retryWindowsRename(
              () => File(backupPath!).rename(targetDbPath));
        } catch (_) {
          // 改不回来：旧库仍在 `.bak-*` 里，内容没丢，由用户/诊断手工处理。
        }
      }
      rethrow;
    }
    return (ok: true, sourceRows: sourceRows, targetRows: publishedRows);
  } catch (_) {
    return (ok: false, sourceRows: 0, targetRows: 0);
  } finally {
    // 无论成败，`.part` 都不该留在磁盘上：成功时它已被 rename 走
    // （此处是 no-op），失败时它就是半成品。
    try {
      await _deleteIfExists(partPath);
    } catch (_) {
      // 删不掉就留给下次入口清理；不影响本次结论。
    }
  }
}

/// 两份 `download` 表的列名交集。
///
/// 目标库可能是更老/更新的版本（列少了或多了）。直接 `select *` 会按位置
/// 对齐，列顺序一变就把 title 写进 subtitle。取交集后显式列名，写不进去的
/// 列宁可缺也不串。
List<String> _sharedDownloadColumns(Database db) {
  final main = db
      .select('pragma main.table_info(download)')
      .map((row) => row['name']?.toString() ?? '')
      .where((name) => name.isNotEmpty)
      .toSet();
  final old = db
      .select('pragma old.table_info(download)')
      .map((row) => row['name']?.toString() ?? '')
      .where((name) => name.isNotEmpty)
      .toSet();
  return main.where(old.contains).toList();
}

bool _entityExists(String path) {
  if (path.isEmpty) {
    return false;
  }
  return File(path).existsSync() || Directory(path).existsSync();
}

/// 源实体与目标实体是否**类型一致且内容匹配**。
///
/// ## 为什么必须先比类型
///
/// `File(path).lengthSync()` 在 path 其实是**目录**时会抛 `FileSystemException`。
/// 若不先判类型，异常会被调用方记成 `failures` + `failedIds` —— 那条记录永远
/// 好不了，每次重跑都失败，用户只能手动删目标（074 §4 P0-2）。
///
/// ## 判据强度
///
/// - 文件：`length` 相等（与业界 size 预筛同档，见 075 §9.1；不引入全量 hash）；
/// - 目录：递归文件数 + 总字节都相等（旧残留多一个文件就能识别出来）；
/// - 目标名带 staging 后缀：一律不匹配（残留不是完整副本）；
/// - **读不到一律 false，不抛**：让调用方走"隔离后重搬"，而不是留一条永久失败。
Future<bool> _entityMatches(String from, String to) async {
  if (from.isEmpty || to.isEmpty) {
    return false;
  }
  try {
    if (p.basename(to).endsWith(kDownloadMigrationPartialSuffix)) {
      return false;
    }
    final fromType = await FileSystemEntity.type(from, followLinks: false);
    final toType = await FileSystemEntity.type(to, followLinks: false);
    if (fromType == FileSystemEntityType.notFound ||
        toType == FileSystemEntityType.notFound ||
        fromType == FileSystemEntityType.link ||
        toType == FileSystemEntityType.link ||
        fromType != toType) {
      return false;
    }
    if (fromType == FileSystemEntityType.file) {
      return await File(from).length() == await File(to).length();
    }
    if (fromType == FileSystemEntityType.directory) {
      final source = await _summarizeDirectory(from);
      final target = await _summarizeDirectory(to);
      return source.files == target.files && source.bytes == target.bytes;
    }
    return false;
  } catch (_) {
    return false;
  }
}

/// 目录的"文件数 + 总字节"。读不到时抛给 [_entityMatches] 统一折成 false。
Future<({int files, int bytes})> _summarizeDirectory(String path) async {
  var files = 0;
  var bytes = 0;
  await for (final entity
      in Directory(path).list(recursive: true, followLinks: false)) {
    if (entity is Link) {
      throw FileSystemException('目录内含链接，不能判等', entity.path);
    }
    if (entity is File) {
      files++;
      bytes += await entity.length();
    }
  }
  return (files: files, bytes: bytes);
}

@visibleForTesting
Future<bool> debugEntityMatches(String from, String to) =>
    _entityMatches(from, to);

/// 把 [from] 的实体移动到 [to]。
///
/// ## 顺序（性能点，别改）
///
/// 1. **先同盘 `rename`**：同一分区时这是 O(1) 元数据操作，一个字节都不复制。
///    这一步是 074 §8 R12 明确要求保留的"同盘快路径"，把 [_moveEntity] 整体
///    换成"先复制"会让同盘迁移从 rename 退化成整份复制。
/// 2. 只有它抛 `FileSystemException`（EXDEV / 权限 / 占用）才进入 **staging 复制**：
///    复制到 `'$to.__picakeep_partial__'` → rename 发布 → 删源。
///
/// 发布前先删同名 staging 残留：残留是**文件**而本次要建**目录**时，
/// `Directory(staging).create()` 会直接抛（照 `download_directory_migration.dart:598-602`
/// 的模式在本文件内重写；那边的 `_entityAt`/`_cleanupPartialArtifacts` 是私有函数，
/// 不能 import、也不能改成公开 —— 会动 066 交付文件的公开面）。
Future<void> _moveEntity(String from, String to,
    {int totalBytes = 0,
    void Function(int processed, int total, String currentFile,
            int currentFileBytes, int currentFileTotal)?
        onBytes}) async {
  final fromType = await FileSystemEntity.type(from, followLinks: false);
  final isDirectory = fromType == FileSystemEntityType.directory;
  // 搬迁前先量源：rename 之后源就没了，事后无从比对。
  final expected = await _measurePath(from);
  Future<void> rename() => isDirectory
      ? _renameWithRetry(() => Directory(from).rename(to))
      : _renameWithRetry(() => File(from).rename(to));
  var movedByRename = true;
  try {
    await rename();
  } on FileSystemException {
    // 跨设备（EXDEV）/ 目标已存在 / 权限等：走 staging 复制 + 发布 + 删源。
    // 复制成功才删源，所以最坏情况只是"目标多一份副本"，不会丢数据。
    movedByRename = false;
  }
  if (movedByRename) {
    // rename 成功也要复核目标（B 类要求）：rename 是元数据操作，理论上不会
    // 少写字节，但目标位置若有一份同名残留被系统"合"掉，或走到大小写不敏感
    // / 网络文件系统上，结果就不一定等于源。只信量出来的数字，不信
    // "rename 没抛异常"。
    //
    // 复核在 try/catch **之外**：这里抛出的不一致不能被下面当成"跨盘"再
    // 复制一遍 —— 那等于拿一份已经判坏的目标当源，把错误藏起来。
    if (!await _targetMatches(from: from, to: to, expected: expected)) {
      // 不符 ⇒ 把目标改回原名，保住源（宁可这次没搬，也不能让用户两头都缺）。
      await _rollbackRename(from: from, to: to, isDirectory: isDirectory);
      throw FileSystemException(_mismatchMessage, to);
    }
    // 同盘 rename 成功：一个字节都没复制，但该项对“已处理字节”而言已完成。
    onBytes?.call(
        totalBytes, totalBytes, p.basename(from), totalBytes, totalBytes);
    return;
  }
  final staging = '$to$kDownloadMigrationPartialSuffix';
  await _deleteIfExists(staging);
  if (isDirectory) {
    await _copyDirectoryRecursively(from, staging,
        totalBytes: totalBytes, onBytes: onBytes);
    await _renameWithRetry(() => Directory(staging).rename(to));
  } else {
    if (onBytes == null) {
      await File(from).copy(staging);
    } else {
      await copyFileWithProgress(File(from), staging,
          onBytes: (processed, total) => onBytes(
              processed,
              totalBytes > 0 ? totalBytes : total,
              p.basename(from),
              processed,
              total));
    }
    await _renameWithRetry(() => File(staging).rename(to));
  }
  // 跨盘路径同样复核：删除源是**不可逆**动作，必须在删之前确认目标齐全。
  if (!await _targetMatches(from: from, to: to, expected: expected)) {
    throw FileSystemException(_mismatchMessage, to);
  }
  if (isDirectory) {
    await Directory(from).delete(recursive: true);
  } else {
    await File(from).delete();
  }
}

/// 复核失败时抛出的固定文案（调用方/测试以它区分"复核不符"与 IO 失败）。
const String _mismatchMessage = '搬迁后目标与源不一致（文件数/字节数），已保留源';

/// 目标内容与搬迁前的源是否一致。任一侧量不出来时**不阻断**：
/// 复核的目的是兜住"系统悄悄丢了内容"，而读不到 metadata 本身不算丢内容，
/// 为此失败会让网络盘/权限受限的目录永远搬不动。
Future<bool> _targetMatches({
  required String from,
  required String to,
  required ({int files, int bytes})? expected,
}) async {
  if (expected == null) return true;
  final actual = await _measurePath(to);
  if (actual == null) return true;
  return expected.files == actual.files && expected.bytes == actual.bytes;
}

/// 复核不符时把目标改回原名，保住源里的唯一完整副本。
Future<void> _rollbackRename({
  required String from,
  required String to,
  required bool isDirectory,
}) async {
  try {
    if (isDirectory) {
      await Directory(to).rename(from);
    } else {
      await File(to).rename(from);
    }
  } catch (_) {
    // 回滚失败：源已经不在原位，但目标那份还在，内容没丢。
    // 调用方照常把这个条目记成失败，用户能看到提示。
  }
}

Future<void> _deleteIfExists(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    return;
  }
  if (type == FileSystemEntityType.directory) {
    await Directory(path).delete(recursive: true);
  } else if (type == FileSystemEntityType.file) {
    await File(path).delete();
  } else {
    await Link(path).delete();
  }
}

/// 把"存在但不匹配"的目标改名隔离成 `to.conflict_<millis>`。
///
/// 隔离是**保守选项**：宁可留一份 `*.conflict_*` 让用户自己判断，也**不**
/// 静默删掉用户已有的同名作品、更不做 merge-copy（目录 merge 会让旧残留文件
/// 永远删不掉，`_entityMatches` 会永远不匹配、每次重跑都重搬）。
///
/// 顺序固定为"隔离旧目标 → 复制到 staging → rename 发布"：若在隔离后崩溃，
/// 下次运行看到的是"源在、目标不在"的普通搬运路径，不会进死循环；反之若先
/// `delete` 再复制，就丢了唯一副本（074 §4 P0-3）。
Future<String> _isolateConflict(String to) async {
  final stamp = debugConflictClock().millisecondsSinceEpoch;
  var conflict = '$to.conflict_$stamp';
  for (var i = 2;
      await FileSystemEntity.type(conflict, followLinks: false) !=
          FileSystemEntityType.notFound;
      i++) {
    conflict = '$to.conflict_${stamp}_$i';
  }
  final type = await FileSystemEntity.type(to, followLinks: false);
  if (type == FileSystemEntityType.directory) {
    await _renameWithRetry(() => Directory(to).rename(conflict));
  } else if (type == FileSystemEntityType.file) {
    await _renameWithRetry(() => File(to).rename(conflict));
  } else {
    throw FileSystemException('目标类型无法隔离，已跳过该条目', to);
  }
  return conflict;
}

/// 递归复制目录（[rename] 跨设备失败后的退路）。
///
/// 目录内部继续用**最终相对名**：整目录还没发布，半写不可见（074 §4 P0-1）。
/// 返回本目录实际写出的累计字节；`onBytes` 的 `processed` 是**整个条目**
/// 累计（含 `baseProcessed`），`currentFileBytes/Total` 只属于当前文件。
Future<int> _copyDirectoryRecursively(String from, String to,
    {int baseProcessed = 0,
    int totalBytes = 0,
    void Function(int processed, int total, String currentFile,
            int currentFileBytes, int currentFileTotal)?
        onBytes}) async {
  await Directory(to).create(recursive: true);
  var processed = 0;
  await for (final entity in Directory(from).list(followLinks: false)) {
    final target = p.join(to, p.relative(entity.path, from: from));
    if (entity is Directory) {
      final childBase = baseProcessed + processed;
      processed += await _copyDirectoryRecursively(entity.path, target,
          baseProcessed: childBase, totalBytes: totalBytes, onBytes: onBytes);
    } else if (entity is File) {
      final relative = p.relative(entity.path, from: from);
      final before = processed;
      if (onBytes == null) {
        await entity.copy(target);
        processed += await entity.length();
      } else {
        processed += await copyFileWithProgress(entity, target,
            onBytes: (currentBytes, currentTotal) => onBytes(
                baseProcessed + before + currentBytes,
                totalBytes > 0 ? totalBytes : currentTotal,
                relative,
                currentBytes,
                currentTotal));
      }
    } else {
      // 链接/socket 等不做静默跳过：跳过等于悄悄丢数据。
      throw FileSystemException('不支持的条目类型，无法迁移', entity.path);
    }
  }
  return processed;
}

/// 只读 metadata 求条目字节数（不读文件内容）。
Future<int> _entityByteSize(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.file) {
      return await File(path).length();
    }
    if (type == FileSystemEntityType.directory) {
      var total = 0;
      await for (final entity
          in Directory(path).list(recursive: true, followLinks: false)) {
        if (entity is File) total += await entity.length();
      }
      return total;
    }
  } catch (_) {
    // 预扫失败按 0 计，不阻断迁移；ETA 只作参考。
  }
  return 0;
}

/// 入口清理本批条目的 staging 残留（**不做全根盲扫**）。
///
/// Pixiv 根可能就是默认下载根（`settings[146]` 为空时等于 `settings[22]`），
/// M4 的 staging 也落在同一个目录里 —— 全根扫描会删掉 M4 正在写的 staging，
/// 等于破坏 066/M4 的在飞任务（074 §4 P0-4 / §8 R1）。
///
/// [stagingPaths] 由调用方给出**本批**要用的那几个名字；另加目标根本身那个
/// 历史残留名。单个删不掉就留给下次，不影响正确性。
Future<void> _cleanupPartialArtifacts(Iterable<String> stagingPaths) async {
  // 窄守卫（074 §4 P0-4「若确实需要扫描必须先查 isRunning」的同一理由）：
  // Pixiv 根可能与漫画下载根是**同一个目录**，M4 在飞时它的 staging 可能
  // 正好与本批某个条目同名。此时宁可把本批残留留给下次（`_moveEntity`
  // 发布前还会再删一次自己的 staging），也不要删掉 M4 正在写的半成品。
  if (DownloadMigrationController.instance.isRunning) {
    return;
  }
  for (final path in stagingPaths) {
    try {
      await _deleteIfExists(path);
    } catch (_) {
      // 删不掉就留着：下次复制同名条目时 `_moveEntity` 还会再试一次。
    }
  }
}

/// 量一个实体的「文件数 + 总字节」用于搬迁后复核。
///
/// 为什么在本文件内单独实现、不复用 `download_migration_engine.dart` 的
/// `measureDirectory`：那个只吃目录，而本迁移的条目既可能是目录也可能是
/// 单个文件/zip。这里统一按"目录递归、文件取自身"处理，调用方拿到的口径一致。
///
/// 读不到返回 `null`（不是抛）：复核失败的处理是"记失败 + 保留源"，
/// 具体原因对用户没意义，异常类型反而会污染 failures 的可读性。
Future<({int files, int bytes})?> _measurePath(String path) async {
  try {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.file) {
      return (files: 1, bytes: await File(path).length());
    }
    if (type != FileSystemEntityType.directory) {
      return null;
    }
    var files = 0;
    var bytes = 0;
    await for (final entity
        in Directory(path).list(recursive: true, followLinks: false)) {
      if (entity is File) {
        files++;
        bytes += await entity.length();
      } else if (entity is Link) {
        // 链接不计也不抛：rename 是整目录搬，链接原样过去了。
        // 这里只求"两侧口径一致"，多算或抛都会让复核误报。
        continue;
      }
    }
    return (files: files, bytes: bytes);
  } catch (_) {
    return null;
  }
}

/// 旧根里有多少条 Pixiv 记录（用于决定"要不要给用户看迁移入口"）。
///
/// 只读，不改任何东西。根目录或 db 不存在时返回 0。
Future<int> countPixivEntriesInRoot(String rootPath) {
  final root = _normalize(rootPath);
  if (root.isEmpty) {
    return Future<int>.value(0);
  }
  return readMigrationMetadata(
    'pixiv-legacy-count:${p.normalize(p.absolute(root))}',
    () => _countPixivEntriesInRoot(root),
  );
}

int _countPixivEntriesInRoot(String root) {
  final dbFile = File(p.join(root, kPixivMigrationDownloadDbName));
  if (!dbFile.existsSync()) {
    return 0;
  }
  Database? db;
  try {
    db = sqlite3.open(dbFile.path, mode: OpenMode.readOnly);
    // A visibility probe only needs source identity, not every title/path/size.
    // Keep the same Pixiv classification as migration without creating _PixivRow
    // objects for the entire library.
    var count = 0;
    for (final row in db.select('select id, json from download')) {
      final id = row['id']?.toString() ?? '';
      if (id.isNotEmpty && _rowIsPixiv(id, row['json']?.toString() ?? '')) {
        count++;
      }
    }
    return count;
  } catch (_) {
    return 0;
  } finally {
    db?.dispose();
  }
}

/// 把 Pixiv 的内容从 [fromRoot] 搬到 [toRoot]。
///
/// [onProgress] 每条回调一次（`current` 从 1 开始，`label` 是作品名）。
/// 单个条目出错只记进 [PixivMigrationResult.failures]，**不中断**其余条目 ——
/// 一条坏记录不该让用户剩下几十条都搬不动。
///
/// [onlyEntryIds] 非空时只搬这些 id 的条目（"重试失败项"用）。语义要点：
/// - **空集合在函数入口、`Directory(target).create` 之前就返回 [empty]**：
///   否则"重试 0 项"仍会创建一个空目标目录，与"什么都没做"不符；
/// - 过滤放在 [_readPixivRows] 之后、循环之前，使 `onProgress` 的 `total`
///   等于**待重试条数**而不是整批条数；
/// - `null` 时行为与改动前完全一致。
/// [shouldStop] 返回 true 时在**条目边界**停止（当前条目先做完）。
/// 为空时行为与改动前完全一致。已经搬完的条目照常写库，不会因为提前停
/// 而丢失已确认的记录。
Future<PixivMigrationResult> migratePixivDownloadEntries({
  required String fromRoot,
  required String toRoot,
  void Function(int current, int total, String label)? onProgress,
  Set<String>? onlyEntryIds,
  bool Function()? shouldStop,
}) async {
  // 合并 admission/hold/持久 journal 存在时，M1 入口在任何副作用（包括
  // 空集合早退/建目标目录/清理 staging）前拒绝；不改变正常 M1 流程。
  PixivLibraryMergeGate.ensureNoMergeInProgress(
    operation: 'migratePixivDownloadEntries',
  );
  final empty = PixivMigrationResult(
    movedEntries: 0,
    skippedEntries: 0,
    failures: const <String>[],
    failedIds: onlyEntryIds == null
        ? const <String>[]
        : List<String>.unmodifiable(onlyEntryIds),
  );
  // 空集合 = 没有可重试的条目：必须在建目录之前退出（见上面注释）。
  if (onlyEntryIds != null && onlyEntryIds.isEmpty) {
    return const PixivMigrationResult(
      movedEntries: 0,
      skippedEntries: 0,
      failures: <String>[],
      failedIds: <String>[],
    );
  }
  final source = _normalize(fromRoot);
  final target = _normalize(toRoot);
  if (source.isEmpty || target.isEmpty || source == target) {
    return empty;
  }
  if (!File(p.join(source, kPixivMigrationDownloadDbName)).existsSync()) {
    return empty;
  }
  // `onlyEntryIds` 非空时先在**只读**窗口里确认真的能命中条目，再决定要不要
  // 建目标目录。
  //
  // 理由与"空集合提前返回"同源：过滤后 0 命中同样等于"什么都没做"，若照旧
  // `Directory(target).create`，用户会在目标位置白得一个空目录。这里用一次
  // 只读查询挡掉，代价极小（同一张表、同一次过滤，见 [_readPixivRows]）。
  if (onlyEntryIds != null) {
    Database? probeDb;
    try {
      probeDb = _openDb(source);
      final hits =
          _readPixivRows(probeDb).where((row) => onlyEntryIds.contains(row.id));
      if (hits.isEmpty) {
        return const PixivMigrationResult(
          movedEntries: 0,
          skippedEntries: 0,
          failures: <String>[],
          failedIds: <String>[],
        );
      }
    } catch (_) {
      // 读不出来不在这里下结论：交给下面的主流程，让它按正常错误路径处理
      // （记录进 failures），避免把"db 打不开"误报成"没有可搬的"。
    } finally {
      probeDb?.dispose();
    }
  }
  await Directory(target).create(recursive: true);
  // 入口残留清理（074 §4 P0-4）：**只清本批条目的 staging 名**，不做全根盲扫。
  // 目标根本身那个历史残留名先清一次（验收项："预置 '$targetPath<后缀>' →
  // 跑完后磁盘上不存在"）；条目级 staging 名在读到 rows 之后再清。
  await _cleanupPartialArtifacts(<String>[
    '$target$kDownloadMigrationPartialSuffix',
  ]);

  // ⚠️ 目标库**不再在这里打开**：目标库只由迁移末尾的
  // [_copyPixivDatabase] 整文件复制生成。提前 `_openDb(target)` 会顺手建出
  // 一个只有结构的空库 —— 那正是用户明确否决的"新建空库再往里填"。
  Database? sourceDb;
  var moved = 0;
  var skipped = 0;
  final failures = <String>[];
  final failedIds = <String>[];
  // 实体已就位、记录待写入的条目。数据库在**循环之后**统一落盘，见下方注释。
  final migratedIds = <String>{};
  final directoryById = <String, String>{};
  MigrationTaskHandle? task;
  try {
    sourceDb = _openDb(source);
    var rows = _readPixivRows(sourceDb);
    // 过滤放在读表之后、循环之前：`onProgress` 的 `total` 才是待重试条数。
    if (onlyEntryIds != null) {
      rows = rows.where((row) => onlyEntryIds.contains(row.id)).toList();
    }
    // 本批条目的 staging 名（`<target>/<baseName><后缀>`），逐条清：
    // 仍不扫全根，避免删掉 M4 在飞的 staging。
    await _cleanupPartialArtifacts(<String>[
      for (final row in rows)
        if (p.basename(_normalize(row.directory.trim())).isNotEmpty)
          p.join(target,
              '${p.basename(_normalize(row.directory.trim()))}$kDownloadMigrationPartialSuffix'),
    ]);
    // 074 P2：统一迁移进度（条数 + 失败集合）。壳只上报，不碰文件。
    task = MigrationTaskController.instance.begin(
      kind: kPixivLegacyMigrationTaskKind,
      source: source,
      target: target,
      total: rows.length,
    );
    // 077 P1：只读 metadata 预扫任务总字节（不读文件内容）。预扫期间是不确定态。
    //
    // 预扫结果按行缓存（`entryBytes`）：循环里直接复用，**不再第二次
    // `_entityByteSize`**（大库 metadata 两遍会让启动明显变慢）。
    task.report(stage: 'scanning', total: 0, totalBytes: 0);
    var totalBytes = 0;
    final sourcePaths = <String?>[];
    final entryBytes = <int>[];
    for (final row in rows) {
      final rawDirectory = row.directory.trim();
      final baseName = p.basename(_normalize(rawDirectory));
      if (baseName.isEmpty) {
        // 空 baseName 不能参与 totalBytes：sourcePath 会退化成源根。
        sourcePaths.add(null);
        entryBytes.add(0);
        continue;
      }
      final sourcePath =
          p.isAbsolute(rawDirectory) ? rawDirectory : p.join(source, baseName);
      sourcePaths.add(sourcePath);
      final size = await _entityByteSize(sourcePath);
      entryBytes.add(size);
      totalBytes += size;
    }
    var bytesBefore = 0;
    for (var i = 0; i < rows.length; i++) {
      // 取消点在**条目边界**：已开始的条目先做完再停，绝不半途丢下一个
      // 只搬了一半的目录。回调为空时行为与改动前完全一致。
      if (shouldStop?.call() ?? false) {
        break;
      }
      final row = rows[i];
      onProgress?.call(i + 1, rows.length, row.title);
      task.report(
        stage: 'moving',
        completed: i,
        total: rows.length,
        currentEntry: row.title,
        processedBytes: bytesBefore,
        totalBytes: totalBytes,
        overallFraction: i / rows.length,
      );
      // 让出事件循环：几百条记录时进度条才有机会刷新。
      await Future<void>.delayed(Duration.zero);
      // ⚠️ **db 里的 `directory` 是"相对根的单段名"，不是绝对路径。**
      // 真机实测（设备 `download.db`）：
      //   `是色兔子peko` / `墨心mc_稿件_149433791_p6.zip` / `Vodyanitska🎨` …
      // 而读取侧（`local_library_scan.dart`）是把它 `p.join(root, directory)`
      // 拼成绝对路径再用的。本函数第一版直接把 `row.directory` 当绝对路径，
      // 后果是：`_entityExists` 恒为假（相对名当路径找 —— 相对 CWD）→ 实体一个
      // 都不搬；而记录却被写进新库并**从旧库删除** ⇒ 内容变成孤儿
      // （文件还躺在 `download/` 里，列表里再也看不到）。
      final rawDirectory = row.directory.trim();
      final baseName = p.basename(_normalize(rawDirectory));
      final sourcePath = sourcePaths[i];
      if (baseName.isEmpty || sourcePath == null) {
        failures.add('${row.title}（记录里的目录为空）');
        // baseName 为空的分支同样可按 id 重试（记录本身没坏，只是目录字段空）。
        failedIds.add(row.id);
        task.report(
          stage: 'moving',
          completed: i + 1,
          total: rows.length,
          currentEntry: row.title,
          processedBytes: bytesBefore,
          totalBytes: totalBytes,
          overallFraction: (i + 1) / rows.length,
        );
        continue;
      }
      final targetPath = p.join(target, baseName);
      // 复用预扫结果，避免第二次遍历目录 metadata。
      final entryTotal = entryBytes[i];
      var counted = false;
      try {
        if (!_entityExists(sourcePath)) {
          // 内容已经不在了（被删或进了回收站）：记录照搬并指向新根，
          // 否则旧 db 里会永远留着一条打不开的记录。
          skipped++;
          counted = true;
        } else if (await _entityMatches(sourcePath, targetPath)) {
          // 源仍在且目标**类型一致、内容匹配**：这才是真"已经搬好了"。
          // 只看存在会把同名半写文件/旧残留当完成，进而 skipped 掉唯一完整副本。
          skipped++;
          counted = true;
        } else {
          if (_entityExists(targetPath)) {
            // 目标存在但不匹配（半写 / 旧残留 / 类型不符）：**先隔离再重搬**。
            // 禁止 `File.copy` 直接盖、禁止目录 merge-copy；隔离失败才记失败。
            try {
              await _isolateConflict(targetPath);
            } catch (e) {
              failures.add('${row.title}：$e');
              failedIds.add(row.id);
              continue;
            }
          }
          await _moveEntity(
            sourcePath,
            targetPath,
            totalBytes: entryTotal,
            onBytes: (processed, total, file, currentBytes, currentTotal) {
              task!.report(
                stage: 'moving',
                completed: i,
                total: rows.length,
                // 保留作品标题（既有测试 label == 'A'）；当前文件字节单独给。
                currentEntry: row.title,
                unit: MigrationUnit.items,
                processedBytes: bytesBefore + processed,
                totalBytes: totalBytes,
                currentEntryBytes: currentBytes,
                currentEntryTotalBytes: currentTotal,
                overallFraction: (i +
                        (total > 0
                            ? (processed / total).clamp(0.0, 1.0)
                            : 0.0)) /
                    rows.length,
              );
            },
          );
          moved++;
          counted = true;
        }
        // 只**登记**记录改动，不在这里写库（理由见循环之后那段注释）。
        //
        // **记录里写的仍然是相对名**（与写入侧 `_upsertDownloadRecord` 同口径）：
        // 写绝对路径会让这条记录在"换根 / 根被重定位"后立刻失效，
        // 而相对名天然跟着根走。
        migratedIds.add(row.id);
        directoryById[row.id] = baseName;
      } catch (e) {
        failures.add('${row.title}：$e');
        failedIds.add(row.id);
      }
      // 关键：moved/skipped 都推进；失败条目不计入（最终 done 由 UI 置 100%）。
      if (counted) bytesBefore += entryTotal;
      task.report(
        stage: 'moving',
        completed: i + 1,
        total: rows.length,
        currentEntry: row.title,
        processedBytes: bytesBefore,
        totalBytes: totalBytes,
        overallFraction: (i + 1) / rows.length,
      );
    }

    // ---- 记录落盘：整库复制 ----
    //
    // 为什么放在循环**之后**而不是边搬边写：
    // 边搬边写等于"先把记录挪过去、再看实体能不能搬"。实体搬失败时记录已经
    // 落到目标根、源根又删掉了 —— 用户看到一条打不开的记录，且再也找不到
    // 它原来指向哪。现在先把实体全部搬完（失败的有各自独立的 try/catch），
    // 再一次性把**确认成功**的那些记录带过去。中途崩溃时目标根既没有实体
    // 也没有记录，重跑一次就恢复正常（实体已就位 → skipped → 记录补上）。
    if (migratedIds.isNotEmpty) {
      final copy = await _copyPixivDatabase(
        sourceRoot: source,
        targetRoot: target,
        migratedIds: migratedIds,
        directoryById: directoryById,
      );
      if (!copy.ok) {
        // 库没复制成功 ⇒ **一条记录都不删**。源库保持原样，下一次运行
        // 仍然能看到这些条目并重试；实体已经在目标根里，重跑走 skipped
        // 分支，不会重复搬。
        failures
            .add('数据库复制失败（源 ${copy.sourceRows} 条 / 目标 ${copy.targetRows} 条），'
                '记录仍保留在旧位置，可重试');
      } else {
        // 复制已发布到目标根，才允许从旧库删除。反过来（先删后复制）在复制
        // 失败时就是**永久丢记录**。
        //
        // 注意这里删的是**全部 migratedIds**，不是 `rows`：`onlyEntryIds`
        // 之外、上一轮已经搬走的记录不会出现在 `rows` 里，也就不会被误删。
        final delete = sourceDb.prepare('delete from download where id = ?');
        try {
          for (final id in migratedIds) {
            delete.execute(<Object?>[id]);
          }
        } finally {
          delete.dispose();
        }
      }
    }
  } catch (e) {
    // 外层这条没有对应条目（整库级异常，如 db 打不开），**不**记 failedIds。
    failures.add('迁移失败：$e');
  } finally {
    task?.finish(failures: List<String>.unmodifiable(failures));
    sourceDb?.dispose();
  }
  return PixivMigrationResult(
    movedEntries: moved,
    skippedEntries: skipped,
    failures: failures,
    failedIds: failedIds,
  );
}

/// M1 的续跑入口（074 P2 的 Checkpoint）：旧根里还有没有 Pixiv 记录。
///
/// 判据与设置页入口共用 [countPixivEntriesInRoot]，不另立一套。
class PixivLegacyMigrationCheckpoint implements MigrationCheckpoint {
  const PixivLegacyMigrationCheckpoint();

  @override
  String get kind => kPixivLegacyMigrationTaskKind;

  @override
  Future<bool> hasPending() async {
    for (final root in pixivRelocationSourceRoots()) {
      if (await countPixivEntriesInRoot(root) > 0) {
        return true;
      }
    }
    return false;
  }

  @override
  Future<void> resume() async {
    // 即使旧根候选为空，合并进行中也不得通过 checkpoint 续跑/触碰任何文件。
    PixivLibraryMergeGate.ensureNoMergeInProgress(
      operation: 'PixivLegacyMigrationCheckpoint.resume',
    );
    // M1/M2 不能像 M3 那样复用同 kind 当前任务：migratePixivDownloadEntries
    // 会自己 begin 替换当前任务，重入会丢第一条的 handle/进度。
    if (MigrationTaskController.instance.isRunning) {
      throw StateError('有迁移任务正在运行，请稍后重试');
    }
    final target = effectivePixivDownloadRoot();
    for (final root in pixivRelocationSourceRoots()) {
      if (p.equals(root, target)) {
        continue;
      }
      await migratePixivDownloadEntries(fromRoot: root, toRoot: target);
    }
  }
}
