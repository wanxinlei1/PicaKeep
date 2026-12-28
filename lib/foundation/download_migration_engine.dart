/// 下载目录迁移的**可复用零件**（085/088 之后的第三版引擎）。
///
/// ## 校验先行契约
///
/// 这里的任何函数都只回答一个**当场测量出来**的问题，绝不复述别人的结论：
/// 不看 settings 里的路径、不看上一次迁移留下的标记、不看调用方传进来的
/// "应该有多少"。凡是"操作成功了没有"，一律由**操作之后再测量一次**决定。
///
/// 之所以把这条写成契约，是因为前两版引擎踩的是同一个坑：`rename` 返回成功
/// 之后就直接改 `settings[22]`，而应用在新路径上第一次 `init()` 时才去建库。
/// 一旦数据其实没到位（staging 没搬完、目标库是 0 字节、目录权限只给了壳），
/// 应用就在目标目录建出一个**空库**，列表显示 0 本，用户看到的是"下载全没了"。
/// 实测确认 `rename` 本身不损坏内容（迁移前后 md5 一致），所以快路径可以保留，
/// 但它的返回值**只能当提示**：`publishFromStaging` 之后必须重新
/// [downloadDatabaseRowCount] + [measureDirectory]，对不上就不切 settings。
///
/// 本文件刻意不 import Flutter：它要能在 `flutter test`、`dart test` 和
/// 后台 isolate 里跑同一份逻辑。
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'windows_rename_retry.dart';

/// `download.db` 的文件名（与 `download_directory_migration.dart` 同值）。
///
/// 引擎自己拿不到 Flutter 层的 settings，只能认文件名；两个常量值必须一致，
/// 因为快路径 rename 的是整目录、而这里的探针是按文件名去开库的。
const String kMigrationDatabaseFileName = 'download.db';

/// 目标库的四种结论，供"切 settings 之前"的终局校验使用。
///
/// 把 [missing] 与 [unreadable] 分开，是因为它们的处置完全不同：
/// - [missing]：目标还没有库 ⇒ 可以先 seed 一份再校验，属于可继续；
/// - [behind]：库在但行数少于源 ⇒ 说明只搬了一部分，**不能**切路径；
/// - [unreadable]：库在但打不开 / 损坏 ⇒ 再 seed 也覆盖不掉，必须报告用户。
enum DatabaseProbe {
  /// 行数达标（`expectedRows <= 0` 时无源可比，直接算达标）。
  ok,

  /// 目标根下没有 `download.db`。
  missing,

  /// 目标库能读，但行数少于期望——典型是半搬运或 seed 到一半被打断。
  behind,

  /// 目标库存在却读不了：损坏、被独占、或没有读权限。
  unreadable,
}

/// 递归统计 [path] 下的文件数与总字节。
///
/// 存在的意义是给"搬完了"一个**独立于搬运代码的判据**：迁移逻辑自己统计的
/// 数字可能漏项（比如只数了它认得的条目），而这里从磁盘重新走一遍，两边
/// 对不上就说明有东西没落到目标里。预检估算剩余空间也用它。
///
/// 空目录返回 `(0, 0)`；路径不存在、是文件而非目录、或任何一层读不动都
/// **抛异常**——返回 0 会让上层把"读失败"当成"这里什么都没有"，进而做出
/// 覆盖 / 删除的错误决定。符号链接一律视为不可测量（抛
/// [FileSystemException]）：跟随它会重复计数或绕进环，跳过它又会漏字节，
/// 两种静默结果都比报错危险。
Future<({int files, int bytes})> measureDirectory(String path) async {
  final directory = Directory(_normalize(path));
  if (!await directory.exists()) {
    throw FileSystemException('目录不存在', directory.path);
  }
  var files = 0;
  var bytes = 0;
  await for (final entity in directory.list(recursive: true, followLinks: false)) {
    if (entity is Link) {
      throw FileSystemException('目录内含链接，不能据此判等', entity.path);
    }
    if (entity is File) {
      files++;
      bytes += await entity.length();
    }
  }
  return (files: files, bytes: bytes);
}

/// 读 [dbPath] 里的 `directory` / `size`，按 `directory` 去重取 max。
///
/// 用途是两个方向都要：
/// 1. **估算**目标需要多少空间——同一本漫画的分章记录共享一个 `directory`，
///    累加会重复算，所以按目录取最大值；
/// 2. **对账**——把"库里认为应该在磁盘上的目录"和 [measureDirectory] 量到的
///    实际内容比一比，能发现"记录还在、文件没了"的丢书。
///
/// `size` 列单位是 MiB（`download.dart` 同口径），这里原样返回，不换算。
/// 库不存在或读不动返回 `null`，让调用方另外退化到 [measureDirectory]，
/// 而不是拿到一个空 map 误以为"这个目录下一本都没有"。只读打开是为了不给
/// 一次预检制造 WAL/shm 副作用——活动库可能正握着同一个文件。
Future<Map<String, double>?> readDownloadDirectorySizes(String dbPath) async {
  final path = _normalize(dbPath);
  if (path.isEmpty) return null;
  Database? db;
  try {
    // 先确认文件在：`open(mode: readOnly)` 对不存在的路径抛的是
    // "unable to open"，与"损坏"混在一起，调用方无法区分。
    if (!await File(path).exists()) return null;
    db = sqlite3.open(path, mode: OpenMode.readOnly);
    final rows = db.select('select directory, size from download;');
    final result = <String, double>{};
    for (final row in rows) {
      final directory = (row['directory'] as String? ?? '').trim();
      if (directory.isEmpty) continue;
      final raw = row['size'];
      final size = raw is num ? raw.toDouble() : 0.0;
      final previous = result[directory];
      if (previous == null || size > previous) {
        result[directory] = size;
      }
    }
    return result;
  } catch (_) {
    return null;
  } finally {
    db?.dispose();
  }
}

/// 读 [rootPath]/download.db 的下载记录数。
///
/// `null` 与 `0` **必须可区分**：前者是"没有库 / 读不了"，后者是"库在、
/// 但一条记录都没有"。终局校验靠这个区分 [DatabaseProbe.missing] 与
/// [DatabaseProbe.behind]；把二者压成 0 会诱使上层拿 seed 去覆盖一个
/// 可能更大、只是暂时打不开的库。
///
/// 只读打开：迁移期间活动库可能正握着同一个文件，创建式打开会改写 / 建表。
Future<int?> downloadDatabaseRowCount(String rootPath) async {
  final probe = await _probeDatabase(rootPath);
  return probe?.rows;
}

/// 判定目标根下的库是否已经跟上 [expectedRows]。
///
/// 这是"切 settings 之前"唯一应当相信的结论：不看搬运函数返回了什么，
/// 只重新打开目标库数一遍。[expectedRows] `<= 0` 表示调用方没有可比对的源
/// （首次迁移、或源库本来就空），此时无从判定落后，返回 [DatabaseProbe.ok]，
/// 由调用方再用 [measureDirectory] 对字节数负责。
Future<DatabaseProbe> probeTargetDatabase({
  required String rootPath,
  required int expectedRows,
}) async {
  if (expectedRows <= 0) return DatabaseProbe.ok;
  final root = _normalize(rootPath);
  if (root.isEmpty) return DatabaseProbe.missing;
  final dbFile = File(p.join(root, kMigrationDatabaseFileName));
  try {
    if (!await dbFile.exists()) return DatabaseProbe.missing;
  } catch (_) {
    // 连"在不在"都问不出来（权限 / 路径损坏）：按读不了处理，不当成"没有库"。
    return DatabaseProbe.unreadable;
  }
  final probe = await _probeDatabase(root);
  if (probe == null) return DatabaseProbe.unreadable;
  return probe.rows >= expectedRows ? DatabaseProbe.ok : DatabaseProbe.behind;
}

/// 对 [dbPath] 跑一次 `pragma integrity_check`。
///
/// 行数对得上不代表库是好的：`rename` 只搬目录项，真正的写入可能停在半路
/// （迁移前活动库没关干净、或 Android 上跨挂载点复制写到一半被杀）。行数
/// 校验会漏掉这种"页坏了但记录还在"的库，所以终局还要再问一次 sqlite 自己。
///
/// 只有结果恰好是 `ok` 才算通过；库不存在、损坏、被锁都返回 `false`——
/// 调用方对 `false` 的处置都是"不切路径 + 报告"，不需要再细分。
Future<bool> verifyDatabaseIntegrity(String dbPath) async {
  final path = _normalize(dbPath);
  if (path.isEmpty) return false;
  Database? db;
  try {
    if (!await File(path).exists()) return false;
    db = sqlite3.open(path, mode: OpenMode.readOnly);
    final rows = db.select('pragma integrity_check;');
    if (rows.isEmpty) return false;
    // 结果列名随 sqlite 版本可能是 `integrity_check` 或下标列，按首个取值。
    final value = rows.first.values.first;
    return value is String && value == 'ok';
  } catch (_) {
    return false;
  } finally {
    db?.dispose();
  }
}

/// 把准备好的 [stagingPath] 原子转正为 [targetPath]。
///
/// 先删目标同名残骸再 rename：目标若是上次中断留下的半成品，直接 rename
/// 会因"已存在"失败；先 rename 到别处再删则会多一个中间态。删掉残骸是安全的，
/// 因为**唯一副本在 staging 里**（迁移顺序固定为"复制进 staging → 发布"）。
///
/// rename 是发布边界，Windows 上文件可能被短暂占用，交给
/// [retryWindowsRename] 重试；其它错误照常抛出，绝不把失败的 rename 报成成功。
/// 返回之后调用方仍须 [downloadDatabaseRowCount] / [measureDirectory] 复测。
Future<void> publishFromStaging({
  required String stagingPath,
  required String targetPath,
}) async {
  final staging = _normalize(stagingPath);
  final target = _normalize(targetPath);
  if (staging.isEmpty || target.isEmpty) {
    throw ArgumentError('staging / target 路径为空');
  }
  final stagingType = await FileSystemEntity.type(staging, followLinks: false);
  if (stagingType != FileSystemEntityType.file &&
      stagingType != FileSystemEntityType.directory) {
    throw FileSystemException('staging 不存在或不是普通文件/目录', staging);
  }
  final targetType = await FileSystemEntity.type(target, followLinks: false);
  if (targetType != FileSystemEntityType.notFound) {
    if (targetType == FileSystemEntityType.directory) {
      await Directory(target).delete(recursive: true);
    } else {
      await File(target).delete();
    }
  }
  await retryWindowsRename(
    () => stagingType == FileSystemEntityType.directory
        ? Directory(staging).rename(target)
        : File(staging).rename(target),
  );
}

/// 库探测的结果：`null` 表示"读不了"，非 null 表示"读到了这个行数"。
///
/// 内部保留这一层，是因为 [downloadDatabaseRowCount] 的对外契约要压成
/// `int?`（步骤 1），而 [probeTargetDatabase] 需要把"没有库"和"库坏了"
/// 分开报。两条路径共用同一段打开逻辑，避免两套判定慢慢走偏。
Future<({int rows})?> _probeDatabase(String rootPath) async {
  final normalized = _normalize(rootPath);
  if (normalized.isEmpty) return null;
  final dbFile = File(p.join(normalized, kMigrationDatabaseFileName));
  Database? db;
  try {
    if (!await dbFile.exists()) return null;
    db = sqlite3.open(dbFile.path, mode: OpenMode.readOnly);
    final rows = db.select('select count(*) as c from download;');
    final value = rows.isEmpty ? 0 : rows.first['c'];
    return (rows: value is num ? value.toInt() : 0);
  } catch (_) {
    // 库损坏 / 没有 download 表 / 权限不足：一律"读不了"，
    // **绝不**当成 0 行。
    return null;
  } finally {
    db?.dispose();
  }
}

/// 去掉尾部斜杠（根目录除外），统一成 `/`。
///
/// 与迁移文件内的同名函数保持一套口径：所有拼接都在归一化之后做，否则
/// `p.join('/a/', 'download.db')` 与 `'/a/download.db'` 会在日志里看着不同，
/// 排查时白费时间。
String _normalize(String path) {
  var normalized = path.trim().replaceAll('\\', '/');
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}
