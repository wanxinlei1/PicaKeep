import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'app.dart';
import 'cover_identity.dart';

part 'cover_lifecycle_models.dart';

/// 关联按业务对象保存，不能用一个 pin 表示多个收藏夹或会话。
enum CoverOwnerKind {
  history,
  localFavorite,
  aiConversation,
  aiDownloadQueue,
  downloadQueue,
  downloadedWork,
  comicExplore,
  illustrationExplore,
  networkFavorite,
  localWork,
  legacy,
}

enum CoverRecoveryState { unknown, partial, complete, failed }

/// 当前已知的保留需求；unknown 不能解释为三类或授权回收。
enum CoverRetention { unknown, local, persistent, session }

enum CoverSourceKind { downloadOriginal, localGenerated, onlineCache }

class CoverReference {
  const CoverReference({required this.identity, required this.ownerId});

  final CoverIdentity identity;
  final String ownerId;
}

class CoverOwnerReference {
  const CoverOwnerReference(this.kind, this.scope, this.ownerId);

  final CoverOwnerKind kind;
  final String scope;
  final String ownerId;
}

class CoverOwnerRecovery {
  const CoverOwnerRecovery(
      this.kind, this.scope, this.state, this.unresolvedCount);

  final CoverOwnerKind kind;
  final String scope;
  final CoverRecoveryState state;
  final int unresolvedCount;
}

class CoverSourceRecord {
  const CoverSourceRecord(this.id, this.kind, this.locator, this.revision,
      this.verifiedInCurrentSession);

  final String id;
  final CoverSourceKind kind;

  /// 已核实的文件位置；不保存网络地址、请求头或凭据。
  final String locator;
  final String revision;
  final bool verifiedInCurrentSession;
}

class CoverLifecycleRecord {
  const CoverLifecycleRecord(
      this.identity, this.references, this.sources, this.seenInCurrentSession,
      [this._retention]);

  final CoverIdentity identity;
  final List<CoverOwnerReference> references;
  final List<CoverSourceRecord> sources;
  final bool seenInCurrentSession;
  final CoverRetention? _retention;

  /// 正向事实可以增强保留；缺关联仍是未知，完整接管前不推断降级。
  CoverRetention get retention {
    if (_retention != null) return _retention;
    if (sources.any((source) =>
        source.verifiedInCurrentSession &&
        source.kind != CoverSourceKind.onlineCache)) {
      return CoverRetention.local;
    }
    if (references.isNotEmpty) return CoverRetention.persistent;
    return CoverRetention.unknown;
  }
}

/// 异步来源探测的发布凭证。较早的探测不能覆盖后开始的来源记录。
class CoverSourceTicket {
  const CoverSourceTicket._(
      this._owner, this.identity, this.sourceId, this.generation);

  final Object _owner;
  final CoverIdentity identity;
  final String sourceId;
  final int generation;
}

/// 本地封面直读只登记探索浏览事实，不创建字节实体或复制下载原件。
class CoverExploreObservationTicket {
  const CoverExploreObservationTicket._(
      this._owner, this.identity, this.kind, this.epoch);

  final Object _owner;
  final CoverIdentity identity;
  final CoverOwnerKind kind;
  final int epoch;
}

/// 三类封面的持久账本；业务关联、分类申请和字节实体分别保存。
///
/// 每份严格快照在一个 SQLite 事务中替换；不完整或读取失败时保留旧关联。
/// 账本在 dataPath/cover_lifecycle/，属于业务元数据，不进入图片缓存扫描范围。
/// 只登记应用管理的图片实体，原件仍通过来源记录描述。
class CoverLifecycleStore {
  CoverLifecycleStore._(this._db, this._dataRoot, this.sessionId);

  static const _schemaVersion = 2;
  static final Map<String, Future<CoverLifecycleStore>> _stores = {};
  static final Map<String, Future<void>> _rootTails = {};
  static final Map<String, Stopwatch> _rootSlices = {};
  static const _queueSlice = Duration(milliseconds: 4);
  static final String _processSession =
      '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';

  static Future<CoverLifecycleStore> forCurrentRoot() {
    final root = p.normalize(p.absolute(App.dataPath));
    final result = Completer<CoverLifecycleStore>();
    // 首次打开也不能依附页面；用调用方 Completer 传回跨 Zone 的打开错误。
    Zone.root.run(() {
      final task = _stores.putIfAbsent(root, () {
        final opening = open(root, sessionId: _processSession);
        return opening.onError((error, stack) {
          _stores.remove(root);
          Error.throwWithStackTrace(error!, stack);
        });
      });
      task.then(result.complete, onError: result.completeError);
    });
    return result.future;
  }

  /// 显式根与会话用于后台实例和隔离测试，不读取下载目录或移动图片。
  static Future<CoverLifecycleStore> open(String dataRoot,
      {required String sessionId}) async {
    if (sessionId.isEmpty) throw ArgumentError.value(sessionId, 'sessionId');
    final directory = Directory(p.join(dataRoot, 'cover_lifecycle'));
    await directory.create(recursive: true);
    final db = sqlite3.open(p.join(directory.path, 'ledger.db'));
    try {
      final store = CoverLifecycleStore._(
          db, p.normalize(p.absolute(dataRoot)), sessionId);
      store._configure();
      return store;
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  final Database _db;
  final String _dataRoot;
  String get dataRoot => _dataRoot;
  final String sessionId;
  final Object _ticketOwner = Object();
  final Map<String, int> _leases = {};
  Future<void> _tail = Zone.root.run(() => Future<void>.value());
  bool _closed = false;

  void _configure() {
    final version = _db.userVersion;
    if (version < 0 || version > _schemaVersion) {
      throw StateError('不支持的封面账本版本');
    }
    _db.execute('PRAGMA foreign_keys = ON');
    _db.execute('PRAGMA busy_timeout = 5000');
    _transaction(() {
      _db.execute('''
      CREATE TABLE IF NOT EXISTS cover_works (
        identity TEXT PRIMARY KEY,
        seen_session TEXT
      );
      CREATE TABLE IF NOT EXISTS cover_refs (
        identity TEXT NOT NULL REFERENCES cover_works(identity),
        kind TEXT NOT NULL,
        scope TEXT NOT NULL,
        owner_id TEXT NOT NULL,
        PRIMARY KEY (kind, scope, owner_id, identity)
      );
      CREATE INDEX IF NOT EXISTS cover_refs_identity ON cover_refs(identity);
      CREATE TABLE IF NOT EXISTS cover_recovery (
        kind TEXT NOT NULL,
        scope TEXT NOT NULL,
        state TEXT NOT NULL,
        unresolved_count INTEGER NOT NULL,
        recovered_session TEXT NOT NULL,
        PRIMARY KEY (kind, scope)
      );
      CREATE TABLE IF NOT EXISTS cover_sources (
        identity TEXT NOT NULL REFERENCES cover_works(identity),
        source_id TEXT NOT NULL,
        generation INTEGER NOT NULL,
        kind TEXT,
        locator TEXT,
        revision TEXT,
        verified_session TEXT,
        published_generation INTEGER,
        PRIMARY KEY (identity, source_id)
      );
      CREATE TABLE IF NOT EXISTS cover_cleanup_epochs (
        kind TEXT PRIMARY KEY,
        generation INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS cover_claims (
        identity TEXT NOT NULL,
        kind TEXT NOT NULL,
        scope TEXT NOT NULL,
        owner_id TEXT NOT NULL,
        active INTEGER NOT NULL DEFAULT 1,
        PRIMARY KEY (kind, scope, owner_id, identity),
        FOREIGN KEY (kind, scope, owner_id, identity)
          REFERENCES cover_refs(kind, scope, owner_id, identity) ON DELETE CASCADE
      );
      CREATE INDEX IF NOT EXISTS cover_claims_identity ON cover_claims(identity);
      CREATE TABLE IF NOT EXISTS cover_entities (
        entity_key TEXT PRIMARY KEY,
        generation INTEGER NOT NULL,
        path TEXT,
        byte_length INTEGER NOT NULL DEFAULT 0,
        created_session TEXT NOT NULL,
        last_used_session TEXT NOT NULL,
        last_access INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS cover_entity_works (
        entity_key TEXT NOT NULL REFERENCES cover_entities(entity_key) ON DELETE CASCADE,
        identity TEXT NOT NULL REFERENCES cover_works(identity),
        local_source_id TEXT,
        local_source_generation INTEGER,
        PRIMARY KEY (entity_key, identity)
      );
      CREATE INDEX IF NOT EXISTS cover_entity_works_identity ON cover_entity_works(identity);
      CREATE UNIQUE INDEX IF NOT EXISTS cover_entities_path ON cover_entities(path) WHERE path IS NOT NULL;
      CREATE TABLE IF NOT EXISTS cover_recovery_inventory (
        kind TEXT PRIMARY KEY,
        complete INTEGER NOT NULL,
        inventoried_session TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS cover_recovery_barrier (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        started_session TEXT NOT NULL
      );
    ''');
      if (!_db
          .select('PRAGMA table_info(cover_sources)')
          .any((column) => column['name'] == 'published_generation')) {
        _db.execute(
            'ALTER TABLE cover_sources ADD COLUMN published_generation INTEGER');
        _db.execute('''
          UPDATE cover_sources SET published_generation=generation
          WHERE kind IS NOT NULL AND verified_session IS NOT NULL
        ''');
      }
      if (!_db
          .select('PRAGMA table_info(cover_entity_works)')
          .any((column) => column['name'] == 'local_source_generation')) {
        _db.execute(
            'ALTER TABLE cover_entity_works ADD COLUMN local_source_generation INTEGER');
        _db.execute('''
          UPDATE cover_entity_works SET local_source_generation=(
            SELECT generation FROM cover_sources s
            WHERE s.identity=cover_entity_works.identity AND s.source_id=cover_entity_works.local_source_id
          ) WHERE local_source_id IS NOT NULL
        ''');
      }
      if (version < 2) {
        // 原地补申请，不清空旧引用、来源和恢复记录；中断会整体回滚。
        _db.execute('''
          INSERT OR IGNORE INTO cover_claims(identity, kind, scope, owner_id)
          SELECT identity, kind, scope, owner_id FROM cover_refs
        ''');
      }
      _db.userVersion = _schemaVersion;
    });
  }

  Future<T> _serial<T>(FutureOr<T> Function() action) {
    if (_closed) return Future.error(StateError('封面账本已关闭'));
    final result = Completer<T>();
    // 持久队列不能随页面 Zone 停止；结果和错误仍交回调用方的 Zone。
    Zone.root.run(() {
      final queueRoot =
          Platform.isWindows ? _dataRoot.toLowerCase() : _dataRoot;
      _tail = (_rootTails[queueRoot] ?? Future<void>.value()).then((_) async {
        final slice =
            _rootSlices.putIfAbsent(queueRoot, () => Stopwatch()..start());
        // 连续微任务不能独占事件循环；仅在操作之间让步，不拆开事务或文件边界。
        if (slice.elapsed >= _queueSlice) {
          await Future<void>.delayed(Duration.zero);
          slice.reset();
        }
        try {
          result.complete(await action());
        } catch (error, stack) {
          result.completeError(error, stack);
        }
      });
      final operation = _tail;
      _rootTails[queueRoot] = operation;
      unawaited(operation.then((_) {
        if (identical(_rootTails[queueRoot], operation)) {
          _rootTails.remove(queueRoot);
          _rootSlices.remove(queueRoot);
        }
      }));
    });
    return result.future;
  }

  T _transaction<T>(T Function() action) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = action();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void _ensureWork(CoverIdentity identity) {
    _db.execute('INSERT OR IGNORE INTO cover_works(identity) VALUES(?)',
        [identity.key]);
  }

  /// 调用前必须完整读取该 scope。无法识别的条目计入 unresolvedCount；
  /// 有未知条目时只补已知正向关联，不撤销旧记录。
  Future<void> replaceOwnerScope({
    required CoverOwnerKind kind,
    required String scope,
    required Iterable<CoverReference> references,
    int unresolvedCount = 0,
  }) {
    if (scope.isEmpty || unresolvedCount < 0) {
      throw ArgumentError('封面关联 scope 或未知条目数无效');
    }
    // 冻结业务快照，排队后不能再读取调用方正在变化的集合。
    final snapshot = <({String identity, String ownerId})>{
      for (final reference in references)
        (identity: reference.identity.key, ownerId: reference.ownerId),
    };
    if (snapshot.any((reference) => reference.ownerId.isEmpty)) {
      throw ArgumentError('封面关联缺少业务对象身份');
    }
    return _serial(() => _transaction(() {
          final affected = <String>{};
          final existing = {
            for (final row in _db.select('''
              SELECT r.identity, r.owner_id, c.identity AS claim_identity
              FROM cover_refs r LEFT JOIN cover_claims c
                ON c.kind=r.kind AND c.scope=r.scope AND c.owner_id=r.owner_id AND c.identity=r.identity
              WHERE r.kind=? AND r.scope=?
            ''', [kind.name, scope]))
              (
                identity: row['identity'] as String,
                ownerId: row['owner_id'] as String
              ): row['claim_identity'] != null,
          };
          final statements = <String, PreparedStatement>{};
          void execute(String sql, List<Object?> parameters) => statements
              .putIfAbsent(sql, () => _db.prepare(sql))
              .execute(parameters);
          try {
            if (unresolvedCount == 0) {
              for (final previous in existing.keys) {
                if (!snapshot.contains(previous)) {
                  affected.add(previous.identity);
                  execute('''
                    DELETE FROM cover_refs WHERE kind=? AND scope=? AND owner_id=? AND identity=?
                  ''', [kind.name, scope, previous.ownerId, previous.identity]);
                }
              }
            }
            final ensured = <String>{};
            for (final reference in snapshot) {
              final hasClaim = existing[reference];
              if (hasClaim == null) {
                if (ensured.add(reference.identity)) {
                  execute(
                      'INSERT OR IGNORE INTO cover_works(identity) VALUES(?)',
                      [reference.identity]);
                }
                execute('INSERT INTO cover_refs VALUES(?, ?, ?, ?)',
                    [reference.identity, kind.name, scope, reference.ownerId]);
              }
              if (hasClaim != true) {
                // 已被分类清理的申请保持停用；恢复快照只补缺失的申请。
                execute('''
                  INSERT INTO cover_claims(identity, kind, scope, owner_id)
                  VALUES(?, ?, ?, ?)
                ''', [reference.identity, kind.name, scope, reference.ownerId]);
              }
            }
            final state = unresolvedCount == 0
                ? CoverRecoveryState.complete.name
                : CoverRecoveryState.partial.name;
            final recovery = _db.select('''
              SELECT state, unresolved_count, recovered_session FROM cover_recovery
              WHERE kind=? AND scope=?
            ''', [kind.name, scope]).firstOrNull;
            if (recovery == null ||
                recovery['state'] != state ||
                recovery['unresolved_count'] != unresolvedCount ||
                recovery['recovered_session'] != sessionId) {
              _db.execute(
                  'INSERT OR REPLACE INTO cover_recovery VALUES(?, ?, ?, ?, ?)',
                  [kind.name, scope, state, unresolvedCount, sessionId]);
            }
          } finally {
            for (final statement in statements.values) {
              statement.dispose();
            }
          }
          for (final identity in affected) {
            _touchUnclaimedEntities(identity);
          }
        }));
  }

  /// 读取失败与空快照不同；只记失败状态，已有引用必须继续保留。
  Future<void> markScopeFailed({
    required CoverOwnerKind kind,
    required String scope,
  }) =>
      _serial(() {
        _db.execute('''
          INSERT INTO cover_recovery VALUES(?, ?, ?, 0, ?)
          ON CONFLICT(kind, scope) DO UPDATE SET
            state = excluded.state, recovered_session = excluded.recovered_session
        ''', [kind.name, scope, CoverRecoveryState.failed.name, sessionId]);
      });

  /// 仅在明确移除配置或已验证迁移后退休范围；读取失败和未扫描不能调用。
  /// 删除范围的恢复行，避免已退休旧根在下次启动继续阻塞全局恢复屏障。
  Future<void> retireOwnerScope(CoverOwnerKind kind, String scope) =>
      _serial(() => _transaction(() {
            final affected = _db
                .select(
                    'SELECT DISTINCT identity FROM cover_refs WHERE kind=? AND scope=?',
                    [kind.name, scope])
                .map((row) => row['identity'] as String)
                .toList();
            _advanceEpoch(kind);
            for (final table in [
              'cover_refs',
              'cover_claims',
              'cover_recovery'
            ]) {
              _db.execute('DELETE FROM $table WHERE kind=? AND scope=?',
                  [kind.name, scope]);
            }
            for (final identity in affected) {
              _touchUnclaimedEntities(identity);
            }
          }));

  /// 枚举范围与 scope 内容分别校验；未列全根目录不能授权自动零关联回收。
  Future<void> beginOwnerRecoveryInventory(
      Iterable<CoverOwnerKind> requiredKinds) {
    final kinds = Set<CoverOwnerKind>.of(requiredKinds);
    return _serial(() => _transaction(() {
          _db.execute('DELETE FROM cover_recovery_inventory');
          for (final kind in kinds) {
            _db.execute('INSERT INTO cover_recovery_inventory VALUES(?, 0, ?)',
                [kind.name, sessionId]);
          }
          _db.execute(
              'INSERT OR REPLACE INTO cover_recovery_barrier VALUES(1, ?)',
              [sessionId]);
        }));
  }

  Future<void> markOwnerKindEnumerated(CoverOwnerKind kind,
          {required bool complete}) =>
      _serial(() {
        _db.execute('''
          UPDATE cover_recovery_inventory SET complete=?
          WHERE kind=? AND inventoried_session=?
        ''', [complete ? 1 : 0, kind.name, sessionId]);
        if (_db.getUpdatedRows() != 1) throw StateError('封面属主尚未登记恢复范围');
      });

  Future<bool> isRecoveryComplete() => _serial(_isRecoveryComplete);

  bool _isRecoveryComplete() {
    final barrier = _db
        .select('SELECT started_session FROM cover_recovery_barrier')
        .firstOrNull;
    if (barrier == null || barrier['started_session'] != sessionId) {
      return false;
    }
    if (_db.select('''
      SELECT 1 FROM cover_recovery_inventory
      WHERE complete=0 OR inventoried_session<>? LIMIT 1
    ''', [sessionId]).isNotEmpty) {
      return false;
    }
    return _db.select('''
      SELECT 1 FROM cover_recovery WHERE state<>? OR recovered_session<>?
        OR unresolved_count<>0 LIMIT 1
    ''', [CoverRecoveryState.complete.name, sessionId]).isEmpty;
  }

  /// 清理只停用字节申请。业务记录保留，再次显式显示才会重新申请。
  Future<void> clearCategory(CoverOwnerKind kind, {String? scope}) =>
      _serial(() => _transaction(() {
            _advanceEpoch(kind);
            _db.execute('''
              UPDATE cover_claims SET active=0 WHERE kind=? ${scope == null ? '' : 'AND scope=?'}
            ''', [kind.name, if (scope != null) scope]);
          }));

  Future<void> clearAllClaims() => _serial(() => _transaction(() {
        for (final kind in CoverOwnerKind.values) {
          _advanceEpoch(kind);
        }
        _db.execute('UPDATE cover_claims SET active=0');
      }));

  /// 单项物理清理取消全部在飞封面发布，但不改变已落盘实体和分类保留申请。
  /// 物理删除范围由调用方限定；新开始的可见请求仍可正常发布。
  Future<void> invalidateEntityPublications() => _serial(() => _transaction(() {
        for (final kind in CoverOwnerKind.values) {
          _advanceEpoch(kind);
        }
      }));

  void _advanceEpoch(CoverOwnerKind kind) => _db.execute('''
    INSERT INTO cover_cleanup_epochs VALUES(?, 1)
    ON CONFLICT(kind) DO UPDATE SET generation=generation+1
  ''', [kind.name]);

  Map<CoverOwnerKind, int> _epochs() => {
        for (final kind in CoverOwnerKind.values) kind: 0,
        for (final row in _db.select('SELECT * FROM cover_cleanup_epochs'))
          CoverOwnerKind.values.byName(row['kind'] as String):
              row['generation'] as int,
      };

  /// 在本地查找开始前捕获探索清理代际；失败或没有本地封面时无需提交。
  Future<CoverExploreObservationTicket> prepareExploreObservation(
      CoverIdentity identity, CoverOwnerKind kind) {
    if (kind != CoverOwnerKind.comicExplore &&
        kind != CoverOwnerKind.illustrationExplore) {
      throw ArgumentError('本地直读观察只适用于探索封面');
    }
    return _serial(() => CoverExploreObservationTicket._(
        _ticketOwner, identity, kind, _exploreEpoch(kind)));
  }

  int _exploreEpoch(CoverOwnerKind kind) =>
      _db.select('SELECT generation FROM cover_cleanup_epochs WHERE kind=?',
          [kind.name]).firstOrNull?['generation'] as int? ??
      0;

  /// 只有已核实的本地路径才能提交，清理后的旧查找不能复活探索申请。
  Future<bool> commitExploreObservation(CoverExploreObservationTicket ticket) {
    if (!identical(ticket._owner, _ticketOwner)) return Future.value(false);
    return _serial(() => _transaction(() {
          if (_exploreEpoch(ticket.kind) != ticket.epoch) return false;
          _ensureWork(ticket.identity);
          _claimVisibleExplore(ticket.identity, ticket.kind);
          return true;
        }));
  }

  void _claimVisibleExplore(CoverIdentity identity, CoverOwnerKind kind) {
    // 账本直接持久保存可见访问事实，不参与 explore: 列表快照对账。
    const scope = 'exploreVisible';
    _db.execute('INSERT OR IGNORE INTO cover_refs VALUES(?, ?, ?, ?)',
        [identity.key, kind.name, scope, identity.key]);
    _db.execute('''
      INSERT OR IGNORE INTO cover_claims(identity, kind, scope, owner_id)
      VALUES(?, ?, ?, ?)
    ''', [identity.key, kind.name, scope, identity.key]);
    _db.execute(
        'UPDATE cover_claims SET active=1 WHERE identity=? AND kind=? AND active=0',
        [identity.key, kind.name]);
  }

  Future<CoverEntityTicket> beginEntityPublication(
      CoverIdentity identity, String entityKey,
      {bool visibleRequest = false,
      CoverOwnerKind? requestCategory,
      String? localSourceId,
      CoverSourceTicket? sourceTicket,
      CoverEntityTicket? inheritedEpochs}) {
    if (entityKey.isEmpty || localSourceId == '') {
      throw ArgumentError('封面实体身份无效');
    }
    if (inheritedEpochs != null &&
        !identical(inheritedEpochs._owner, _ticketOwner)) {
      throw ArgumentError('封面发布不能继承其它账本的清理代际');
    }
    return _serial(() => _transaction(() {
          final sourceId = localSourceId ?? sourceTicket?.sourceId;
          final capturedSource = sourceTicket ??
              (sourceId == null ? null : _captureSource(identity, sourceId));
          _ensureWork(identity);
          _db.execute('''
            INSERT INTO cover_entities(entity_key, generation, created_session, last_used_session, last_access)
            VALUES(?, 1, ?, ?, ?)
            ON CONFLICT(entity_key) DO UPDATE SET generation=generation+1
          ''', [
            entityKey,
            sessionId,
            sessionId,
            DateTime.now().millisecondsSinceEpoch
          ]);
          final generation = _db.select(
              'SELECT generation FROM cover_entities WHERE entity_key=?',
              [entityKey]).single['generation'] as int;
          return CoverEntityTicket._(
              _ticketOwner,
              identity,
              entityKey,
              generation,
              inheritedEpochs?._epochs ?? Map.unmodifiable(_epochs()),
              visibleRequest,
              requestCategory,
              sourceId,
              capturedSource);
        }));
  }

  /// 同队列覆盖最终校验、短文件操作和提交；调用方不能在回调中重入异步 API。
  Future<T> mutateEntity<T>(String entityKey,
          FutureOr<T> Function(CoverEntityMutation mutation) action) =>
      _serial(() async {
        final mutation = CoverEntityMutation._(this, entityKey);
        try {
          return await action(mutation);
        } finally {
          mutation._active = false;
        }
      });

  /// 网络共用任务沿用生产者的开始代际，等待完成的加入者不能重获清理后权限。
  Future<CoverEntityTicket> joinEntityPublication(
          CoverEntityTicket producer, CoverIdentity identity,
          {CoverOwnerKind? requestCategory}) =>
      _serial(() {
        if (!identical(producer._owner, _ticketOwner) ||
            producer.localSourceId != null) {
          throw ArgumentError('只能加入当前账本的网络封面任务');
        }
        _ensureWork(identity);
        return CoverEntityTicket._(
            _ticketOwner,
            identity,
            producer.entityKey,
            producer.generation,
            producer._epochs,
            producer.visibleRequest,
            requestCategory,
            null,
            null);
      });

  bool _canPublish(CoverEntityTicket ticket) {
    if (!identical(ticket._owner, _ticketOwner)) return false;
    final row = _db.select(
        'SELECT generation FROM cover_entities WHERE entity_key=?',
        [ticket.entityKey]).firstOrNull;
    if (row == null || row['generation'] != ticket.generation) return false;
    final source = ticket._sourceTicket;
    if (ticket.localSourceId != null &&
        (source == null ||
            !identical(source._owner, _ticketOwner) ||
            source.identity != ticket.identity ||
            source.sourceId != ticket.localSourceId ||
            !_sourceIsCurrent(source))) {
      return false;
    }
    final epochs = _epochs();
    return ticket._epochs.entries
        .every((entry) => epochs[entry.key] == entry.value);
  }

  bool _publishEntity(CoverEntityTicket ticket, String path, int byteLength) {
    if (!_canPublish(ticket)) return false;
    if (!p.isAbsolute(path) || byteLength < 0) {
      throw ArgumentError('封面实体路径或大小无效');
    }
    final normalized = p.normalize(path);
    // 即使调用方误传来源路径，也不把下载原件暴露给物理删除视图。
    if (_db.select(
        'SELECT 1 FROM cover_sources WHERE kind=? AND locator=? ${Platform.isWindows ? 'COLLATE NOCASE' : ''} LIMIT 1',
        [CoverSourceKind.downloadOriginal.name, normalized]).isNotEmpty) {
      throw ArgumentError('下载原封面不能登记为可删除实体');
    }
    if (ticket.localSourceId != null &&
        _db.select('''
      SELECT 1 FROM cover_sources WHERE identity=? AND source_id=? AND kind IS NOT NULL AND kind<>?
    ''', [
          ticket.identity.key,
          ticket.localSourceId,
          CoverSourceKind.onlineCache.name
        ]).isEmpty) {
      throw StateError('本地展示实体缺少已核实的生成来源');
    }
    return _transaction(() {
      _db.execute('''
        UPDATE cover_entities SET path=?, byte_length=?, created_session=?, last_used_session=?, last_access=?
        WHERE entity_key=? AND generation=?
      ''', [
        normalized,
        byteLength,
        sessionId,
        sessionId,
        DateTime.now().millisecondsSinceEpoch,
        ticket.entityKey,
        ticket.generation
      ]);
      _db.execute('''
        INSERT INTO cover_entity_works(entity_key, identity, local_source_id, local_source_generation)
        VALUES(?, ?, ?, ?)
        ON CONFLICT(entity_key, identity) DO UPDATE SET
          local_source_id=COALESCE(excluded.local_source_id, local_source_id),
          local_source_generation=COALESCE(excluded.local_source_generation, local_source_generation)
      ''', [
        ticket.entityKey,
        ticket.identity.key,
        ticket.localSourceId,
        ticket._sourceTicket?.generation
      ]);
      if (ticket.visibleRequest) {
        final category = ticket.requestCategory;
        if (category != null) {
          if (category == CoverOwnerKind.comicExplore ||
              category == CoverOwnerKind.illustrationExplore) {
            // 探索封面归属代表已可见访问的作品，独立于可选的列表快照。
            // 只在当前发布凭证通过清理代际校验后原子登记，旧请求不能在
            // 分类清理后补回申请。
            _claimVisibleExplore(ticket.identity, category);
          } else {
            _db.execute(
                'UPDATE cover_claims SET active=1 WHERE identity=? AND kind=?',
                [ticket.identity.key, category.name]);
          }
        }
      }
      return true;
    });
  }

  void _touchUnclaimedEntities(String identity) {
    _db.execute('''
      UPDATE cover_entities SET last_used_session=?
      WHERE entity_key IN (SELECT entity_key FROM cover_entity_works WHERE identity=?)
      AND NOT EXISTS (
        SELECT 1 FROM cover_entity_works ew JOIN cover_claims c ON c.identity=ew.identity
        WHERE ew.entity_key=cover_entities.entity_key AND c.active=1
      )
    ''', [sessionId, identity]);
  }

  Future<List<CoverEntityRecord>> listEntities() => _serial(() => [
        for (final row in _db.select(
            'SELECT entity_key FROM cover_entities WHERE path IS NOT NULL ORDER BY last_access'))
          _inspectEntity(row['entity_key'] as String)!,
      ]);

  Future<CoverEntityRecord?> inspectEntity(String entityKey) =>
      _serial(() => _inspectEntity(entityKey));

  Future<List<CoverEntityRecord>> entitiesForWork(CoverIdentity identity) =>
      _serial(() => [
            for (final row in _db.select('''
              SELECT e.entity_key FROM cover_entity_works ew
              JOIN cover_entities e ON e.entity_key=ew.entity_key
              WHERE ew.identity=? AND e.path IS NOT NULL ORDER BY e.last_access DESC
            ''', [identity.key])) _inspectEntity(row['entity_key'] as String)!,
          ]);

  CoverEntityRecord? _inspectEntity(String entityKey) {
    final row = _db.select(
        'SELECT * FROM cover_entities WHERE entity_key=? AND path IS NOT NULL',
        [entityKey]).firstOrNull;
    if (row == null) return null;
    final links = _db.select(
        'SELECT identity FROM cover_entity_works WHERE entity_key=?',
        [entityKey]);
    final categories = _db
        .select('''
      SELECT DISTINCT c.kind FROM cover_claims c JOIN cover_entity_works ew ON c.identity=ew.identity
      WHERE ew.entity_key=? AND c.active=1
    ''', [entityKey])
        .map((row) => CoverOwnerKind.values.byName(row['kind'] as String))
        .toList(growable: false);
    final local = _db.select('''
      SELECT 1 FROM cover_entity_works ew
      JOIN cover_sources s ON s.identity=ew.identity AND s.source_id=ew.local_source_id
      JOIN cover_refs r ON r.identity=ew.identity
      WHERE ew.entity_key=? AND s.kind IS NOT NULL AND s.kind<>? AND r.kind IN (?, ?)
        AND s.published_generation=ew.local_source_generation LIMIT 1
    ''', [
      entityKey,
      CoverSourceKind.onlineCache.name,
      CoverOwnerKind.downloadedWork.name,
      CoverOwnerKind.localWork.name
    ]).isNotEmpty;
    final retention = local
        ? CoverRetention.local
        : categories.isNotEmpty
            ? CoverRetention.persistent
            : _isRecoveryComplete()
                ? CoverRetention.session
                : CoverRetention.unknown;
    return CoverEntityRecord(
        key: entityKey,
        path: row['path'] as String,
        byteLength: row['byte_length'] as int,
        generation: row['generation'] as int,
        retention: retention,
        createdSession: row['created_session'] as String,
        lastUsedSession: row['last_used_session'] as String,
        lastAccess: row['last_access'] as int,
        leased: (_leases[entityKey] ?? 0) > 0,
        workKeys:
            List.unmodifiable(links.map((row) => row['identity'] as String)),
        categories: List.unmodifiable(categories));
  }

  bool _canDeleteEntity(
      String entityKey, int generation, CoverEntityDeletionReason reason) {
    final record = _inspectEntity(entityKey);
    if (record == null ||
        record.generation != generation ||
        record.leased ||
        record.retention == CoverRetention.local ||
        record.retention == CoverRetention.unknown) {
      return false;
    }
    return reason != CoverEntityDeletionReason.previousSession ||
        (_isRecoveryComplete() &&
            record.retention == CoverRetention.session &&
            record.lastUsedSession != sessionId);
  }

  void _removeEntity(String entityKey) => _transaction(() {
        // 保留代际墓碑，防止同一 key 重建后再次接受旧发布凭证。
        _db.execute(
            'DELETE FROM cover_entity_works WHERE entity_key=?', [entityKey]);
        _db.execute('''
          UPDATE cover_entities SET path=NULL, byte_length=0, generation=generation+1
          WHERE entity_key=?
        ''', [entityKey]);
      });

  Future<List<CoverEntityRecord>> deletionCandidates(
          CoverEntityDeletionReason reason) =>
      _serial(() => [
            for (final row in _db.select(
                'SELECT entity_key, generation FROM cover_entities WHERE path IS NOT NULL ORDER BY last_access'))
              if (_canDeleteEntity(row['entity_key'] as String,
                  row['generation'] as int, reason))
                _inspectEntity(row['entity_key'] as String)!,
          ]);

  Future<CoverEntityLease> acquireEntityLease(String entityKey) => _serial(() {
        if (_inspectEntity(entityKey) == null) throw StateError('封面实体尚未发布');
        _leases.update(entityKey, (value) => value + 1, ifAbsent: () => 1);
        return CoverEntityLease._(() => _serial(() {
              final count = _leases[entityKey] ?? 0;
              if (count <= 1) {
                _leases.remove(entityKey);
              } else {
                _leases[entityKey] = count - 1;
              }
            }));
      });

  Future<void> touchEntity(String entityKey) => _serial(() {
        _db.execute(
            'UPDATE cover_entities SET last_used_session=?, last_access=? WHERE entity_key=?',
            [sessionId, DateTime.now().millisecondsSinceEpoch, entityKey]);
      });

  Future<CoverLifecycleStatistics> statistics() => _serial(() {
        final entities = [
          for (final row in _db.select(
              'SELECT entity_key FROM cover_entities WHERE path IS NOT NULL'))
            _inspectEntity(row['entity_key'] as String)!,
        ];
        int bytes(CoverRetention retention) => entities
            .where((entity) => entity.retention == retention)
            .fold(0, (sum, entity) => sum + entity.byteLength);
        final categories = <CoverOwnerKind, CoverCategoryStatistics>{};
        for (final kind in CoverOwnerKind.values) {
          final members = entities
              .where((entity) => entity.categories.contains(kind))
              .toList();
          final count = _db.select(
              'SELECT COUNT(*) AS count FROM cover_refs WHERE kind=?',
              [kind.name]).single['count'] as int;
          categories[kind] = CoverCategoryStatistics(
              count,
              members.length,
              members.fold(0, (sum, entity) => sum + entity.byteLength),
              members
                  .where((entity) =>
                      entity.categories.length == 1 &&
                      !entity.leased &&
                      entity.retention != CoverRetention.local &&
                      entity.retention != CoverRetention.unknown)
                  .fold(0, (sum, entity) => sum + entity.byteLength));
        }
        return CoverLifecycleStatistics(
            entities.fold(0, (sum, entity) => sum + entity.byteLength),
            bytes(CoverRetention.local),
            bytes(CoverRetention.persistent),
            bytes(CoverRetention.session),
            bytes(CoverRetention.unknown),
            Map.unmodifiable(categories));
      });

  /// 在异步探测开始前预留代际；同一来源的新探测会使旧凭证失效。
  Future<CoverSourceTicket> beginSourceObservation(
          CoverIdentity identity, String sourceId) =>
      _serial(() =>
          _transaction(() => _beginSourceObservation(identity, sourceId)));

  CoverSourceTicket _beginSourceObservation(
      CoverIdentity identity, String sourceId) {
    if (sourceId.isEmpty) {
      throw ArgumentError.value(sourceId, 'sourceId');
    }
    _ensureWork(identity);
    _db.execute('''
      INSERT INTO cover_sources(identity, source_id, generation)
      VALUES(?, ?, 1)
      ON CONFLICT(identity, source_id)
      DO UPDATE SET generation = generation + 1, verified_session=NULL
    ''', [identity.key, sourceId]);
    final generation = _db.select(
        'SELECT generation FROM cover_sources WHERE identity=? AND source_id=?',
        [identity.key, sourceId]).single['generation'] as int;
    return CoverSourceTicket._(_ticketOwner, identity, sourceId, generation);
  }

  /// 调用方已完成文件核实时，原子登记来源；返回是否更新了来源事实。
  /// 同会话同版本只读查询，重核仍保留代际隔离与旧派生物的保留资格。
  Future<bool> registerVerifiedSource(CoverIdentity identity, String sourceId,
      {required CoverSourceKind kind,
      required String locator,
      String revision = ''}) {
    if (sourceId.isEmpty) throw ArgumentError.value(sourceId, 'sourceId');
    if (locator.isEmpty || !p.isAbsolute(locator)) {
      throw ArgumentError('封面来源必须是已核实的绝对文件路径');
    }
    final normalized = p.normalize(locator);
    return _serial(() {
      final current = _db.select('''
        SELECT kind, locator, revision, verified_session FROM cover_sources
        WHERE identity=? AND source_id=?
      ''', [identity.key, sourceId]).firstOrNull;
      if (current != null &&
          current['verified_session'] == sessionId &&
          _sameSourceVersion(current, kind, normalized, revision)) {
        return false;
      }
      return _transaction(() {
        final ticket = _beginSourceObservation(identity, sourceId);
        if (!_commitSourceObservation(ticket, kind, normalized, revision)) {
          throw StateError('原子来源登记未能提交');
        }
        return true;
      });
    });
  }

  bool _sameSourceVersion(
          Row row, CoverSourceKind kind, String locator, String revision) =>
      row['kind'] == kind.name &&
      row['locator'] is String &&
      p.equals(row['locator'] as String, locator) &&
      row['revision'] == revision;

  /// 派生工作开始时只读捕获来源与清理代际，不创建没有图片的占位实体。
  /// epochs 只用于 beginEntityPublication 的 inheritedEpochs，不能直接发布。
  Future<({CoverSourceTicket source, CoverEntityTicket epochs})?>
      captureLocalDerivativeBarrier(CoverIdentity identity, String sourceId) =>
          _serial(() {
            final source = _captureSource(identity, sourceId);
            if (source == null) return null;
            return (
              source: source,
              epochs: CoverEntityTicket._(
                  _ticketOwner,
                  identity,
                  'derivative-start::$sourceId',
                  0,
                  Map.unmodifiable(_epochs()),
                  false,
                  null,
                  sourceId,
                  source),
            );
          });

  /// 生成派生物前捕获当前来源，不改变探测代际；来源解除后旧生成结果拒绝发布。
  Future<CoverSourceTicket?> captureSource(
          CoverIdentity identity, String sourceId) =>
      _serial(() => _captureSource(identity, sourceId));

  CoverSourceTicket? _captureSource(CoverIdentity identity, String sourceId) {
    final row = _db.select('''
      SELECT generation FROM cover_sources WHERE identity=? AND source_id=? AND kind IS NOT NULL
        AND verified_session IS NOT NULL
    ''', [identity.key, sourceId]).firstOrNull;
    if (row == null) return null;
    return CoverSourceTicket._(
        _ticketOwner, identity, sourceId, row['generation'] as int);
  }

  bool _sourceIsCurrent(CoverSourceTicket ticket) => _db.select('''
    SELECT 1 FROM cover_sources WHERE identity=? AND source_id=? AND generation=? AND kind IS NOT NULL
      AND verified_session IS NOT NULL
  ''', [ticket.identity.key, ticket.sourceId, ticket.generation]).isNotEmpty;

  /// 仅登记调用方刚核实可读取的文件，不把原件登记为可回收副本。
  /// 此凭证只保护账本发布，不能替代未来物理文件删除的串行边界。
  Future<bool> commitSourceObservation(CoverSourceTicket ticket,
      {required CoverSourceKind kind,
      required String locator,
      String revision = ''}) {
    if (!identical(ticket._owner, _ticketOwner)) return Future.value(false);
    if (locator.isEmpty || !p.isAbsolute(locator)) {
      throw ArgumentError('封面来源必须是已核实的绝对文件路径');
    }
    return _serial(() => _transaction(() => _commitSourceObservation(
        ticket, kind, p.normalize(locator), revision)));
  }

  bool _commitSourceObservation(CoverSourceTicket ticket, CoverSourceKind kind,
      String locator, String revision) {
    final previous = _db.select('''
      SELECT kind, locator, revision, published_generation FROM cover_sources
      WHERE identity=? AND source_id=? AND generation=?
    ''', [ticket.identity.key, ticket.sourceId, ticket.generation]).firstOrNull;
    _db.execute('''
      UPDATE cover_sources SET kind=?, locator=?, revision=?, verified_session=?, published_generation=?
      WHERE identity=? AND source_id=? AND generation=?
    ''', [
      kind.name,
      locator,
      revision,
      sessionId,
      ticket.generation,
      ticket.identity.key,
      ticket.sourceId,
      ticket.generation,
    ]);
    final accepted = _db.getUpdatedRows() == 1;
    if (accepted) {
      if (previous != null &&
          _sameSourceVersion(previous, kind, locator, revision)) {
        // 同版本重新核实只刷新代际，不能让跨会话有效展示物被普通配额降级。
        _db.execute('''
          UPDATE cover_entity_works SET local_source_generation=?
          WHERE identity=? AND local_source_id=? AND local_source_generation=?
        ''', [
          ticket.generation,
          ticket.identity.key,
          ticket.sourceId,
          previous['published_generation']
        ]);
      }
      _db.execute('UPDATE cover_works SET seen_session=? WHERE identity=?',
          [sessionId, ticket.identity.key]);
    }
    return accepted;
  }

  /// 业务确认来源已解除后调用；保留代际以拒绝删除前开始的探测。
  Future<void> removeSourceObservation(
          CoverIdentity identity, String sourceId) =>
      forgetSource(identity, sourceId);

  Future<void> forgetSource(CoverIdentity identity, String sourceId) =>
      _serial(() => _transaction(() {
            _db.execute('''
          UPDATE cover_sources SET generation=generation+1, kind=NULL, locator=NULL,
            revision=NULL, verified_session=NULL, published_generation=NULL WHERE identity=? AND source_id=?
        ''', [identity.key, sourceId]);
            _db.execute('''
          UPDATE cover_entity_works SET local_source_id=NULL, local_source_generation=NULL
          WHERE identity=? AND local_source_id=?
        ''', [identity.key, sourceId]);
            _touchUnclaimedEntities(identity.key);
          }));

  Future<CoverLifecycleRecord?> inspect(CoverIdentity identity) => _serial(() {
        final work = _db.select('SELECT * FROM cover_works WHERE identity=?',
            [identity.key]).firstOrNull;
        if (work == null) return null;
        final references = _db
            .select('SELECT * FROM cover_refs WHERE identity=?', [identity.key])
            .map((row) => CoverOwnerReference(
                CoverOwnerKind.values.byName(row['kind'] as String),
                row['scope'] as String,
                row['owner_id'] as String))
            .toList(growable: false);
        final sources = _db
            .select(
                'SELECT * FROM cover_sources WHERE identity=? AND kind IS NOT NULL',
                [
                  identity.key
                ])
            .map((row) => CoverSourceRecord(
                row['source_id'] as String,
                CoverSourceKind.values.byName(row['kind'] as String),
                row['locator'] as String,
                row['revision'] as String,
                row['verified_session'] == sessionId))
            .toList(growable: false);
        final entities = _db
            .select(
                'SELECT entity_key FROM cover_entity_works WHERE identity=?',
                [identity.key])
            .map((row) => _inspectEntity(row['entity_key'] as String))
            .whereType<CoverEntityRecord>()
            .toList();
        final active = _db.select(
            'SELECT 1 FROM cover_claims WHERE identity=? AND active=1 LIMIT 1',
            [identity.key]).isNotEmpty;
        final retention = sources.any((source) =>
                    source.verifiedInCurrentSession &&
                    source.kind != CoverSourceKind.onlineCache) ||
                entities
                    .any((entity) => entity.retention == CoverRetention.local)
            ? CoverRetention.local
            : active
                ? CoverRetention.persistent
                : entities.isNotEmpty && _isRecoveryComplete()
                    ? CoverRetention.session
                    : CoverRetention.unknown;
        return CoverLifecycleRecord(
            identity,
            List.unmodifiable(references),
            List.unmodifiable(sources),
            work['seen_session'] == sessionId,
            retention);
      });

  /// 没有恢复过的种类不出现在结果中；上一会话的状态也不能作为启动屏障。
  Future<List<CoverOwnerRecovery>> recoveryStates() => _serial(() => [
        for (final row in _db.select('SELECT * FROM cover_recovery'))
          CoverOwnerRecovery(
              CoverOwnerKind.values.byName(row['kind'] as String),
              row['scope'] as String,
              row['recovered_session'] == sessionId
                  ? CoverRecoveryState.values.byName(row['state'] as String)
                  : CoverRecoveryState.unknown,
              row['unresolved_count'] as int),
      ]);

  Future<bool> hasOwnerScopeReferences(CoverOwnerKind kind, String scope) =>
      _serial(() => _db.select('''
        SELECT 1 FROM cover_refs WHERE kind=? AND scope=? LIMIT 1
      ''', [kind.name, scope]).isNotEmpty);

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _tail;
    _db.dispose();
    final cached = _stores[_dataRoot];
    if (cached != null && identical(await cached, this)) {
      _stores.remove(_dataRoot);
    }
  }
}
