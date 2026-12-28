// 收藏分组与 legacy 收藏库的“上下文”与待恢复索引。
//
// 解决的问题（06 §5.3.9）：结构操作在 prepare 之后、提交之前可能遇到进程重启或
// 受管根切换。此时**不能**只看当前 ambient 根去找 sidecar —— 用户的 override 或
// 数据源模式可能已经变了，按新根找到的是另一份组库。因此 prepare 之前先把
// “这次操作属于哪个 sidecar、涉及哪些物理根”写进 `App.dataPath` 下的本应用专用
// 索引；启动时**先**按索引定位旧 sidecar 完成恢复，再开放新上下文。
//
// 本文件只做值对象与索引读写，不含业务判定。

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'local_favorite_group_models.dart';

/// 索引文件名；固定在 `App.dataPath` 下，不随受管根/override 漂移。
const String localFavoritePendingContextFileName =
    'favorite_group_pending_context.json';

/// 索引的格式版本；只增。
const int localFavoritePendingContextFormatVersion = 1;

/// 一份“已冻结”的存储上下文：本次操作/本次会话认的侧面库与物理根。
///
/// 冻结之后不得再重新解析 ambient 设置；切换根必须走服务的新请求入口。
class LocalFavoriteGroupContext {
  LocalFavoriteGroupContext({
    required this.sidecarPath,
    required Iterable<String> rootPaths,
    required this.generation,
    required this.originId,
  }) : rootPaths = List.unmodifiable(rootPaths);

  /// 组库（sidecar）的绝对路径。
  final String sidecarPath;

  /// 物理受管根，**主库在前**；顺序即“主库优先”的优先级。
  final List<String> rootPaths;

  /// 上下文代际；任何一次成功的根/模式切换都会自增。
  final int generation;

  /// 侧车的稳定 origin_id；未打开前为空串。
  final String originId;

  String get primaryRoot => rootPaths.first;

  bool get hasSecondaryRoot => rootPaths.length > 1;

  /// 某个物理根的 `storage_root_key`（binding 的身份）。
  String rootKey(int index) => favoriteGroupStorageRootKey(rootPaths[index]);

  List<String> get rootKeys => [for (final root in rootPaths) rootKeyOf(root)];

  static String rootKeyOf(String rootPath) =>
      favoriteGroupStorageRootKey(rootPath);

  LocalFavoriteGroupContext copyWith({
    String? originId,
    int? generation,
  }) {
    return LocalFavoriteGroupContext(
      sidecarPath: sidecarPath,
      rootPaths: rootPaths,
      generation: generation ?? this.generation,
      originId: originId ?? this.originId,
    );
  }

  @override
  String toString() =>
      'LocalFavoriteGroupContext(sidecar=$sidecarPath, roots=$rootPaths, gen=$generation)';
}

/// 索引中的一条待恢复记录。
class LocalFavoritePendingContext {
  const LocalFavoritePendingContext({
    required this.opId,
    required this.kind,
    required this.sidecarPath,
    required this.rootPaths,
    required this.recordedAtMillis,
  });

  final String opId;
  final String kind;
  final String sidecarPath;
  final List<String> rootPaths;
  final int recordedAtMillis;

  Map<String, Object?> toJson() => <String, Object?>{
        'op_id': opId,
        'kind': kind,
        'sidecar_path': sidecarPath,
        'root_paths': rootPaths,
        'recorded_at_ms': recordedAtMillis,
      };

  static LocalFavoritePendingContext fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('待恢复索引条目不是对象');
    }
    final map = raw.cast<Object?, Object?>();
    String requiredString(String key) {
      final value = map[key];
      if (value is! String || value.trim().isEmpty) {
        throw FormatException('待恢复索引缺少有效字段：$key');
      }
      return value.trim();
    }

    final opId = requiredString('op_id');
    final kind = requiredString('kind');
    final sidecar = requiredString('sidecar_path');
    final rawRoots = map['root_paths'];
    if (rawRoots is! List || rawRoots.isEmpty) {
      throw FormatException('待恢复索引缺少旧物理根：$opId');
    }
    final roots = <String>[];
    for (final value in rawRoots) {
      if (value is! String || value.trim().isEmpty) {
        throw FormatException('待恢复索引包含无效物理根：$opId');
      }
      final root = value.trim();
      if (!p.isAbsolute(root)) {
        throw FormatException('待恢复索引物理根不是绝对路径：$opId');
      }
      roots.add(root);
    }
    if (!p.isAbsolute(sidecar)) {
      throw FormatException('待恢复索引sidecar不是绝对路径：$opId');
    }
    final recordedAt = switch (map['recorded_at_ms']) {
      final int value when value >= 0 => value,
      final num value when value >= 0 => value.toInt(),
      _ => throw FormatException('待恢复索引时间戳无效：$opId'),
    };
    return LocalFavoritePendingContext(
      opId: opId,
      kind: kind,
      sidecarPath: sidecar,
      rootPaths: List.unmodifiable(roots),
      recordedAtMillis: recordedAt,
    );
  }
}

/// `App.dataPath` 下的待恢复索引。
///
/// 设计取舍：
/// - **只记录定位信息**（op_id / kind / sidecar 绝对路径 / 根清单），不记录整夹行
///   数据——大快照归组库 journal，避免这里膨胀成第二份 journal；
/// - 写入用“临时文件 + 同目录替换”；文件不存在表示空索引，损坏或未知版本则显式失败，
///   由服务层限制收藏恢复，不可伪装成空索引。
class LocalFavoritePendingContextIndex {
  LocalFavoritePendingContextIndex(this.directoryPath);

  /// index 所在目录（`App.dataPath` 或测试临时目录）。
  final String directoryPath;

  String get filePath =>
      p.join(directoryPath, localFavoritePendingContextFileName);

  File get _file => File(filePath);

  Future<List<LocalFavoritePendingContext>> read() async {
    final file = _file;
    if (!await file.exists()) return const [];
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) {
      throw const FormatException('待恢复索引根节点不是对象');
    }
    final version = decoded['format_version'];
    if (version != localFavoritePendingContextFormatVersion) {
      throw FormatException('不支持的待恢复索引版本：$version');
    }
    final entries = decoded['entries'];
    if (entries is! List) {
      throw const FormatException('待恢复索引entries不是数组');
    }
    return List.unmodifiable([
      for (final entry in entries) LocalFavoritePendingContext.fromJson(entry),
    ]);
  }

  /// 覆盖写整份索引；空列表时删除文件（避免长期留一个空壳）。
  Future<void> write(List<LocalFavoritePendingContext> entries) async {
    final file = _file;
    if (entries.isEmpty) {
      if (await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
      return;
    }
    await Directory(directoryPath).create(recursive: true);
    final payload = jsonEncode(<String, Object?>{
      'format_version': localFavoritePendingContextFormatVersion,
      'entries': [for (final entry in entries) entry.toJson()],
    });
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(payload, flush: true);
    try {
      await temporary.rename(file.path);
    } on FileSystemException {
      // Windows 上目标存在时 rename 可能失败；退化为直接覆盖写。
      await file.writeAsString(payload, flush: true);
      try {
        await temporary.delete();
      } catch (_) {}
    }
  }

  Future<void> upsert(LocalFavoritePendingContext entry) async {
    final entries = <LocalFavoritePendingContext>[
      for (final existing in await read())
        if (existing.opId != entry.opId) existing,
      entry,
    ];
    await write(entries);
  }

  Future<void> remove(String opId) async {
    final entries = [
      for (final existing in await read())
        if (existing.opId != opId) existing,
    ];
    await write(entries);
  }

  /// 索引里出现过的 sidecar 路径（去重、保持首次出现顺序）。
  ///
  /// 启动恢复用它来定位“旧侧车”：ambient 根已经变了也能找到上一次操作的组库。
  static List<String> sidecarPathsOf(
      Iterable<LocalFavoritePendingContext> entries) {
    final seen = <String>{};
    final result = <String>[];
    for (final entry in entries) {
      if (seen.add(entry.sidecarPath)) result.add(entry.sidecarPath);
    }
    return result;
  }
}
