part of 'cover_lifecycle_store.dart';

/// 字节身份独立于作品；请求头只参与摘要，不把凭据保存进账本。
final class CoverEntityKey {
  const CoverEntityKey._(this.key);

  factory CoverEntityKey.network(String url,
      {Map<String, String>? headers, String variant = 'original'}) {
    if (url.isEmpty || variant.isEmpty) throw ArgumentError('封面实体身份不能为空');
    final entries = (headers?.entries.toList() ?? [])
      ..sort((a, b) {
        final order = a.key.toLowerCase().compareTo(b.key.toLowerCase());
        return order != 0 ? order : a.value.compareTo(b.value);
      });
    return CoverEntityKey._(_digest([
      'network-v1',
      url,
      entries.map((entry) => [entry.key.toLowerCase(), entry.value]).toList(),
      variant,
    ]));
  }

  factory CoverEntityKey.local(String sourceId,
      {String revision = '', String variant = 'display'}) {
    if (sourceId.isEmpty || variant.isEmpty) throw ArgumentError('封面实体身份不能为空');
    return CoverEntityKey._(_digest(['local-v1', sourceId, revision, variant]));
  }

  final String key;
  static String _digest(Object value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();
}

enum CoverEntityDeletionReason { manual, quota, previousSession }

/// 发布凭证同时捕获实体和分类代际；清理前开始的任务不能重新申请字节。
final class CoverEntityTicket {
  const CoverEntityTicket._(
      this._owner,
      this.identity,
      this.entityKey,
      this.generation,
      this._epochs,
      this.visibleRequest,
      this.requestCategory,
      this.localSourceId,
      this._sourceTicket);

  final Object _owner;
  final CoverIdentity identity;
  final String entityKey;
  final int generation;
  final Map<CoverOwnerKind, int> _epochs;
  final bool visibleRequest;

  /// 仅已知业务分类的可见请求可重新激活该分类申请；普通搜索/详情保持 null。
  final CoverOwnerKind? requestCategory;
  final String? localSourceId;
  final CoverSourceTicket? _sourceTicket;
}

final class CoverEntityRecord {
  const CoverEntityRecord(
      {required this.key,
      required this.path,
      required this.byteLength,
      required this.generation,
      required this.retention,
      required this.createdSession,
      required this.lastUsedSession,
      required this.lastAccess,
      required this.leased,
      required this.workKeys,
      required this.categories});

  final String key;

  /// 仅包含已登记的应用管理实体；下载原件不进入此表。
  final String path;
  final int byteLength;
  final int generation;
  final CoverRetention retention;
  final String createdSession;
  final String lastUsedSession;
  final int lastAccess;
  final bool leased;
  final List<String> workKeys;
  final List<CoverOwnerKind> categories;
}

final class CoverCategoryStatistics {
  const CoverCategoryStatistics(this.associationCount, this.retainedEntityCount,
      this.byteLength, this.reclaimableBytes);
  final int associationCount;
  final int retainedEntityCount;
  final int byteLength;
  final int reclaimableBytes;
}

final class CoverLifecycleStatistics {
  const CoverLifecycleStatistics(
      this.totalBytes,
      this.localBytes,
      this.persistentBytes,
      this.sessionBytes,
      this.unknownBytes,
      this.categories);
  final int totalBytes;
  final int localBytes;
  final int persistentBytes;
  final int sessionBytes;
  final int unknownBytes;
  final Map<CoverOwnerKind, CoverCategoryStatistics> categories;
}

/// 临时使用权只阻止本进程删除，不会变成持久关联。
final class CoverEntityLease {
  CoverEntityLease._(this._release);
  final Future<void> Function() _release;
  bool _released = false;
  Future<void> release() {
    if (_released) return Future<void>.value();
    _released = true;
    return _release();
  }
}

/// 只能在 mutateEntity 回调内使用，不得保存此视图或重入 store 的异步 API。
///
/// 检查、短 rename/unlink 和元数据提交共用根队列。大文件复制在回调外完成，
/// 进入回调后再核对凭证；SQLite 事务不跨文件 I/O 的 await。
final class CoverEntityMutation {
  CoverEntityMutation._(this._store, this.entityKey);
  final CoverLifecycleStore _store;
  final String entityKey;
  bool _active = true;

  void _checkActive() {
    if (!_active) throw StateError('封面实体操作视图已过期');
  }

  CoverEntityRecord? get record {
    _checkActive();
    return _store._inspectEntity(entityKey);
  }

  bool canPublish(CoverEntityTicket ticket) {
    _checkActive();
    return ticket.entityKey == entityKey && _store._canPublish(ticket);
  }

  bool publish(CoverEntityTicket ticket,
      {required String path, required int byteLength}) {
    _checkActive();
    if (ticket.entityKey != entityKey) return false;
    return _store._publishEntity(ticket, path, byteLength);
  }

  bool canDelete(
      {required int generation, required CoverEntityDeletionReason reason}) {
    _checkActive();
    return _store._canDeleteEntity(entityKey, generation, reason);
  }

  bool remove(
      {required int generation, required CoverEntityDeletionReason reason}) {
    _checkActive();
    if (!_store._canDeleteEntity(entityKey, generation, reason)) return false;
    _store._removeEntity(entityKey);
    return true;
  }
}
