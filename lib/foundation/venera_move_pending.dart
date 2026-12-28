// 「搬一条」的续跑记录（89 §15.7 / §15.10 T5）。
//
// 只存「还没搬完 / 失败」的条目 id 清单与两个根，供进入页面 / 启动时提示
// 「继续上次未完成的搬迁」。**不参与「该不该搬」的判断**：引擎本身幂等
// （重跑时重新读暂存库，已搬走的行已不在；目标已存在的条目跳过），这里只
// 是提示与失败清单。
//
// 存 id 而不是路径：id 是 download 表主键，稳定唯一；目录名可能带任意字符。
// 两个根只用于提示归属（换根后旧记录不再是「本次的续跑」由调用方判断）。

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// SharedPreferences 键（带 venera 前缀，避免与其它记录串）。
const String kVeneraMovePendingPrefsKey = 'venera_move_pending';

/// 一次未搬完的搬迁记录。
class VeneraMovePending {
  const VeneraMovePending({
    required this.stagingRoot,
    required this.targetRoot,
    this.pendingIds = const <String>[],
    this.failedIds = const <String>[],
    this.updatedAt = 0,
  });

  /// venera 暂存根。
  final String stagingRoot;

  /// 本应用下载根。
  final String targetRoot;

  /// 还没搬完的条目 id（取消未处理的 + 失败的），按去重保序存。
  final List<String> pendingIds;

  /// 上次失败的条目 id（pendingIds 的子集，便于 UI 区分「失败」与「未开始」）。
  final List<String> failedIds;

  /// 最后写入时间（毫秒）。
  final int updatedAt;

  static const int schemaVersion = 1;

  /// 没有任何待办 id 的记录视为空（不写盘）。
  bool get isEmpty => pendingIds.isEmpty && failedIds.isEmpty;

  VeneraMovePending copyWith({
    List<String>? pendingIds,
    List<String>? failedIds,
    int? updatedAt,
  }) =>
      VeneraMovePending(
        stagingRoot: stagingRoot,
        targetRoot: targetRoot,
        pendingIds: pendingIds ?? this.pendingIds,
        failedIds: failedIds ?? this.failedIds,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toJson() => <String, Object?>{
        'schema': schemaVersion,
        'stagingRoot': stagingRoot,
        'targetRoot': targetRoot,
        'pendingIds': pendingIds,
        'failedIds': failedIds,
        'updatedAt': updatedAt,
      };
}

/// 解析持久化字符串；不可识别 / 缺根 / 无任何 id → null（当作没有记录）。
VeneraMovePending? parseVeneraMovePending(String? raw) {
  if (raw == null || raw.trim().isEmpty) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final stagingRoot = decoded['stagingRoot']?.toString().trim() ?? '';
    final targetRoot = decoded['targetRoot']?.toString().trim() ?? '';
    if (stagingRoot.isEmpty || targetRoot.isEmpty) return null;
    final pendingIds = _sanitizeIds(decoded['pendingIds']);
    final failedIds = _sanitizeIds(decoded['failedIds']);
    if (pendingIds.isEmpty && failedIds.isEmpty) return null;
    return VeneraMovePending(
      stagingRoot: stagingRoot,
      targetRoot: targetRoot,
      pendingIds: pendingIds,
      failedIds: failedIds,
      updatedAt: _asInt(decoded['updatedAt']),
    );
  } catch (_) {
    // 损坏 / 旧形态记录：按「没有记录」处理，不阻断搬迁入口。
    return null;
  }
}

/// 读持久化的续跑记录；偏好读不到 / 损坏 → null。
Future<VeneraMovePending?> loadVeneraMovePending() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    return parseVeneraMovePending(prefs.getString(kVeneraMovePendingPrefsKey));
  } catch (_) {
    return null;
  }
}

/// 写续跑记录：[pending] 为 null 或空 → 清掉键。
///
/// 返回是否写入成功（失败不抛：pending 只是提示信息，不能阻断搬迁）。
Future<bool> saveVeneraMovePending(VeneraMovePending? pending) async {
  try {
    final prefs = await SharedPreferences.getInstance();
    if (pending == null || pending.isEmpty) {
      return await prefs.remove(kVeneraMovePendingPrefsKey);
    }
    return await prefs.setString(
      kVeneraMovePendingPrefsKey,
      jsonEncode(pending.toJson()),
    );
  } catch (_) {
    return false;
  }
}

/// 去空、去重、保序。
List<String> _sanitizeIds(Object? raw) {
  if (raw is! List) return const <String>[];
  final seen = <String>{};
  final result = <String>[];
  for (final value in raw) {
    final id = value?.toString().trim() ?? '';
    if (id.isEmpty) continue;
    if (!seen.add(id)) continue;
    result.add(id);
  }
  return List<String>.unmodifiable(result);
}

int _asInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('${value ?? ''}') ?? 0;
}
