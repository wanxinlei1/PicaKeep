// venera 暂存库覆盖标记的读取端（只读：不建库、不写库、不改任何记录）。
//
// 为什么暂存根路径放 SharedPreferences 而不是 settings 槽：
// 它是**纯本机运行时状态** —— 换机 / 恢复备份没有意义（新设备上那个目录多半
// 不存在），也不该被 `.picadata` 的导入覆盖。同款先例见
// `download_media_visibility.dart` 的 `download_root_media_visible`。
//
// 所有失败路径都返回空 Map：页面拿不到标记时按「未覆盖」展示，而不是崩掉。

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/foundation/venera_import_staging.dart';

/// 暂存根在 SharedPreferences 里的键名。
///
/// 写入方（导入流程 / 设置页）应写**绝对路径**，且必须是 venera 原下载根 ——
/// 也就是 `VeneraImportStaging.build(rootPath: ...)` 收到的那一个。
const String kVeneraStagingRootPrefsKey = 'venera_import_staging_root';

/// 一条覆盖标记。
class VeneraMark {
  /// 该目录在导入包里是否有对应条目。
  final bool covered;

  /// 命中的来源 key（`jm` / `custom_hitomi` 等）；未覆盖时为 null。
  final String? sourceKey;

  /// 命中的源侧作品 id；未覆盖时为 null。
  final String? comicId;

  /// 目录名（即下载记录里的标题）；空值归一为 null。
  final String? title;

  const VeneraMark({
    required this.covered,
    this.sourceKey,
    this.comicId,
    this.title,
  });
}

/// 读取 venera 暂存根下的标记表。
///
/// 返回 Map 的 key 是下载记录主键（`venera_<sha1 前 16>`，与 `download` 表
/// 的 `id` 列一致），可以直接拿 `DownloadedItem.id` 去查。
///
/// 未配置 / 库不存在 / 表不存在 / 打开失败 → 返回空 Map（不抛）：这些失败
/// 只影响已下载页的来源标签，不值得让页面整体出错。
///
/// ⚠️ 返回值按只读使用，不要原地改（空结果是共享的 const 视图）。
Future<Map<String, VeneraMark>> loadVeneraMarks() async {
  final root = await _readStagingRoot();
  if (root.isEmpty) return const <String, VeneraMark>{};

  final dbPath = p.join(root, 'download.db');
  if (!File(dbPath).existsSync()) return const <String, VeneraMark>{};

  // 读取端是独立入口，Windows 上同样需要动态库注入（理由见 staging 侧注释）。
  ensureVeneraStagingSqliteLibrary();

  Database? db;
  try {
    // 只读打开：标记表只给 UI 看，任何写入都应发生在暂存构建里。
    db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    // 只读连接也可能撞上正在写 WAL 的进程：给一点等待余地。
    // 这是连接级设置，不会改动库内容。
    db.execute('PRAGMA busy_timeout=2000');

    final hasTable = db.select(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      <Object?>[VeneraImportStaging.marksTable],
    ).isNotEmpty;
    if (!hasTable) return const <String, VeneraMark>{};

    final rows = db.select(
      'SELECT id, covered, source_key, comic_id, title '
      'FROM "${VeneraImportStaging.marksTable}"',
    );
    final result = <String, VeneraMark>{};
    for (final row in rows) {
      final id = _asNonEmptyString(row['id']);
      // 主键不应为空；真为空的行保留下来也没有可查询的键，跳过。
      if (id == null) continue;
      result[id] = VeneraMark(
        covered: _asInt(row['covered']) != 0,
        sourceKey: _asNonEmptyString(row['source_key']),
        comicId: _asNonEmptyString(row['comic_id']),
        title: _asNonEmptyString(row['title']),
      );
    }
    return result;
  } catch (_) {
    // 打开失败（库被占用 / 损坏 / 无权限）与表结构不认识都按「没有标记」处理。
    return const <String, VeneraMark>{};
  } finally {
    db?.dispose();
  }
}

/// 读取 venera 暂存根路径（未配置 / 空白 / 读取失败 → null）。
///
/// 与 [loadVeneraMarks] 分开：本地库扫描只需要路径，不必解析整张标记表。
Future<String?> readVeneraStagingRoot() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final root = prefs.getString(kVeneraStagingRootPrefsKey)?.trim() ?? '';
    return root.isEmpty ? null : root;
  } catch (_) {
    // 平台未初始化（桌面测试 / 插件缺失）时按「未配置」处理：
    // 一个可选来源读不到偏好，不能让整个本地库扫描失败。
    return null;
  }
}

/// 读暂存根路径。偏好读不到（平台未初始化等）按「未配置」处理。
Future<String> _readStagingRoot() async {
  return await readVeneraStagingRoot() ?? '';
}

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('${value ?? ''}') ?? 0;
}

/// 空串归一为 null：DB 里 NULL 与 '' 都是「没有这个值」，调用方只判 null。
String? _asNonEmptyString(Object? value) {
  final text = value?.toString().trim() ?? '';
  return text.isEmpty ? null : text;
}
