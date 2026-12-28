import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

/// 旧图片存储只通过此边界交回封面发布/删除权限，不依赖页面或业务管理器。
/// 未接管的文件保持原规则；已接管的实体必须在账本串行边界内操作。
class CoverCacheGuard {
  CoverCacheGuard._();

  static Future<bool?> Function(String path, bool manual)? deleteManaged;
  static final _publications = <String,
      Future<void> Function(String path, Future<void> Function() publish)>{};
  static final Set<String> managedPaths = {};

  /// 一类字节不占普通闲置配额；实际磁盘空间和在飞预算照常核验。
  static final Set<String> quotaExemptPaths = {};

  /// 网络元数据随实体处理，不能单独作为 LRU 项触发整份实体删除。
  static final Set<String> metadataPaths = {};

  /// 升级前的本地生成文件尚无可靠作品身份时保守保留。正式接管后立即
  /// 服从账本，不能借兼容目录绕过来源撤销、分类清理或配额规则。
  static final Set<String> legacyLocalRoots = {};
  static final Set<String> legacyLocalIndexes = {};

  static bool isLegacyLocalProtected(String path) {
    final value = key(path);
    if (isManaged(value)) return false;
    if (legacyLocalIndexes.contains(value)) return true;
    if (value.endsWith('.part') || value.endsWith('.partial')) return false;
    return legacyLocalRoots.any((root) => p.isWithin(root, value));
  }

  /// 只有账本确认的一类才免闲置配额；未知旧文件仍计入实际占用，
  /// 但由 [isLegacyLocalProtected] 阻止自动删除。
  static bool isQuotaExempt(String path) => quotaExemptPaths.contains(key(path));

  static String key(String path) {
    final normalized = p.normalize(p.absolute(path));
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  static bool isManaged(String path) => managedPaths.contains(key(path));

  static void Function() guardPublication(String family,
      Future<void> Function(String, Future<void> Function()) publish) {
    final path = key(family);
    _publications[path] = publish;
    return () {
      if (identical(_publications[path], publish)) _publications.remove(path);
    };
  }

  /// 网络数据先写 part，最后一次 rename 才进入封面的发布队列。
  static Future<void> publish(String path, Future<void> Function() action) {
    final guarded = _publications[p.withoutExtension(key(path))];
    return guarded == null ? action() : guarded(path, action);
  }

  /// null 表示旧规则继续处理；false 表示当前受保护，不能再自行删除。
  static Future<bool?> delete(String path, {bool manual = false}) async {
    if (isLegacyLocalProtected(path)) return false;
    if (!isManaged(path)) return null;
    return await deleteManaged?.call(key(path), manual) ?? false;
  }
}
