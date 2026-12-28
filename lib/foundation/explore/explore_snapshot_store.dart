/// 探索页快照的落盘与读取。
///
/// 快照 ID 格式：`sourceKey|entryId|optionId|userId`。
/// 内部按 `sourceKey` 分子目录，支持按源整体清除。
///
/// 落盘位置：`App.dataPath/explore_snapshots/<sourceKey>/<sha1(rest)>.json`
/// 不在 `eraseCache()` 扫描范围内，不会被全局清缓存误删。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_explore_owners.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';

/// 快照格式版本。
///
/// `2`：`meta` 由 `onlineGeneration`（内存态、跨进程恒为 0）换成可持久化的
/// `contextDigest`；同时载荷新增 `nextHandle` / `categoryOptionId`。
/// 老快照（`1`）在 [ExploreSnapshotStore.load] 的版本号一关就被判废 ——
/// 这是刻意的：老快照的判废键不可信，宁可多走一次网络。
const int _kSnapshotVersion = 2;

/// 把"已取好的摘要成分"拼装成 sha1 十六进制串。
///
/// 硬约束：本函数**只做归一化 + 排序 + 拼接 + sha1**。
/// - 不读 `appdata` / `ComicSource` / `DeclarativeSources`（取值一律由
///   `ExploreBindings.contextDigestFor` 完成后传入）—— 那既是为了守住本目录
///   「不引 `base.dart`、不引网络」的既有取向（见 `explore_cache_policy.dart:8`），
///   也是为了不引入任何内存态（`ComicSource.onlineGeneration` 从不落盘、
///   冷启动恒为 0，用它判废会让每一份跨进程快照都被误判作废）。
/// - 不构造任何网络层对象（`EhNetwork` / `CookieJarSql` 等）：本函数在
///   `_isSnapshotCompatible`（读侧）与 `_maybeSaveSnapshotAndPinCovers`
///   （写侧、`_load` 热路径）里**同步**调用，而 `EhNetwork()` 的构造函数即
///   `sqlite3.open`（`cookie_jar.dart:10-27`），其 `id`/`igneous` 还是实例字段、
///   冷启动存在空串窗口（`eh_main_network.dart`：`getCookies(true)` 不 await）。
///
/// 入参是调用方已拼好并已脱敏（token 已 sha1）的 `key=value` 文本；
/// 内部先 `sort()`，因此调用方给出的顺序不影响结果。
/// 本函数对任意 `List<String>` 都不抛异常。
String exploreContextDigest(List<String> components) {
  final joined = (List<String>.of(components)..sort()).join('\n');
  return sha1.convert(utf8.encode(joined)).toString();
}

class ExploreSnapshotStore {
  ExploreSnapshotStore._([String? dirOverride, this._coverStore])
      : _dirOverride = dirOverride;

  static final ExploreSnapshotStore instance = ExploreSnapshotStore._();

  /// 测试专用构造：传入临时目录，避免依赖全局 [App.dataPath]。
  @visibleForTesting
  static ExploreSnapshotStore forTesting(String dirPath,
          {CoverLifecycleStore? coverStore}) =>
      ExploreSnapshotStore._(dirPath, coverStore);

  final String? _dirOverride;
  final CoverLifecycleStore? _coverStore;

  Future<void> _synchronizeOwners() async {
    if (_dirOverride != null && _coverStore == null) return;
    try {
      await synchronizeExploreCoverOwners(
          directory: _baseDir, store: _coverStore);
    } catch (_) {
      // 封面索引失败不改变快照保存/删除的业务结果，启动时会重新对账。
    }
  }

  String get _baseDir => _dirOverride ?? '${App.dataPath}/explore_snapshots';

  /// 把 snapshotId 拆成 (sourceKey, restHash)。
  /// snapshotId = `sourceKey|entryId|optionId|userId`
  (String, String) _split(String snapshotId) {
    final sep = snapshotId.indexOf('|');
    if (sep < 0) {
      return ('_other', sha1.convert(utf8.encode(snapshotId)).toString());
    }
    final sourceKey = snapshotId.substring(0, sep);
    final rest = snapshotId.substring(sep + 1);
    return (sourceKey, sha1.convert(utf8.encode(rest)).toString());
  }

  File _file(String snapshotId) {
    final (sourceKey, hash) = _split(snapshotId);
    return File('$_baseDir/$sourceKey/$hash.json');
  }

  /// 读取快照；文件不存在、版本不符、JSON 损坏时均返回 null。
  Future<Map<String, dynamic>?> load(String snapshotId) async {
    try {
      final file = _file(snapshotId);
      if (!await file.exists()) return null;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      if (decoded['version'] != _kSnapshotVersion) return null;
      return Map<String, dynamic>.from(decoded);
    } catch (_) {
      return null;
    }
  }

  /// 原子写：先写 .part 再 rename，与 illust_cover_size.dart 保持一致。
  /// 写盘失败只静默放弃，不对调用方抛异常。
  Future<void> save(String snapshotId, Map<String, dynamic> data) async {
    try {
      final file = _file(snapshotId);
      await file.parent.create(recursive: true);
      final payload = <String, dynamic>{
        'version': _kSnapshotVersion,
        ...data,
      };
      final encoded = jsonEncode(payload);
      final part = File('${file.path}.part');
      await part.writeAsString(encoded, flush: true);
      await part.rename(file.path);
      await _synchronizeOwners();
    } catch (_) {}
  }

  /// 清除单个快照（及对应的 .part 临时文件）。
  Future<void> clear(String snapshotId) async {
    try {
      final file = _file(snapshotId);
      if (await file.exists()) await file.delete();
      final part = File('${file.path}.part');
      if (await part.exists()) await part.delete();
      await _synchronizeOwners();
    } catch (_) {}
  }

  /// 清除某个源下的所有快照（账号切换 / 源被删时调用）。
  Future<void> clearForSource(String sourceKey) async {
    try {
      final dir = Directory('$_baseDir/$sourceKey');
      if (await dir.exists()) await dir.delete(recursive: true);
      await _synchronizeOwners();
    } catch (_) {}
  }

  /// 清除所有快照（全局清缓存场景）。
  Future<void> clearAll() async {
    try {
      final dir = Directory(_baseDir);
      if (await dir.exists()) {
        await for (final entity in dir.list()) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      }
      await _synchronizeOwners();
    } catch (_) {}
  }
}
