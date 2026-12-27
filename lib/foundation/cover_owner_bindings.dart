import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import 'cover_identity.dart';
import 'cover_lifecycle_store.dart';
import 'cover_local_owners.dart';
import 'log.dart';
import 'declarative_identity.dart';
import '../comic_source/declarative/bindings.dart';

Future<void> _publicationTail = Zone.root.run(() => Future<void>.value());

/// 按物理数据库隔离恢复范围；切换数据源不会撤销另一数据库的关联。
String coverOwnerDatabaseScope(String databasePath) {
  var normalized = p.normalize(p.absolute(databasePath));
  if (Platform.isWindows) normalized = normalized.toLowerCase();
  return sha256.convert(utf8.encode(normalized)).toString();
}

/// 历史的固定类型和已存在的来源 hash 别名，不从裸 ID 或路径猜测站点。
CoverIdentity? historyCoverOwnerIdentity(int type, String target) {
  final source = switch (type) {
    0 => 'picacg',
    1 => 'ehentai',
    2 => 'jm',
    3 => 'hitomi',
    4 => 'htmanga',
    5 => 'nhentai',
    6 || 7 => null,
    8 => 'pixiv',
    _ => _legacySource(type),
  };
  final localIdentity = _localAliasIdentity(target, source);
  if (localIdentity != null) return localIdentity;
  if (_isLocalReference(target)) {
    // 本地引用查不到别名，说明它指向的本地实体已从索引里消失（下载目录被删、
    // 作品被移走），此时不能拿 `current_download` 之类的存储角色当来源猜身份。
    // 但也不能像过去那样在这里静默返回 null 当成结论：先按声明式引用兜底，
    // 兜底仍失败才返回 null（语义是「未解析」），由 _capture 再用封面文件
    // 存在性区分「确定无封面」与「真异常」。只改这里的短路是不够的——它只是
    // 把 null 换成另一种 null，真正的收敛在 _isIgnorableMissingCover。
    return _localDeclarativeFallback(target);
  }
  return source == null
      ? _declarativeIdentity(target)
      : CoverIdentity.fromSource(source, target);
}

/// 本地引用解析失败时的兜底：末段可能本身就是声明式作品引用。
///
/// `local_download::<角色>::<目录名>` 的末段是作品标识，若该作品来自声明式源，
/// 它可能直接就是 `declarative:实例:作品`。这种记录不依赖别名表就能确定身份，
/// 不应该被算成未解析。判据要求完整匹配声明式引用格式**且**实例当前仍安装
/// （由 _declarativeIdentity 保证），所以不会把普通标题猜成站点身份。
CoverIdentity? _localDeclarativeFallback(String target) {
  final direct = _declarativeIdentity(target);
  if (direct != null) return direct;
  final normalized = target.trim();
  if (!normalized.startsWith('local_download::')) return null;
  return _declarativeIdentity(
      normalized.substring(normalized.lastIndexOf('::') + 2));
}

/// 收藏类型的编号与历史不同，必须分别适配；未知来源保留为未解析项。
///
/// **`custom_js_<key>` 的 hash 故意不在这里解析**（2026-12-26 用户明确）：
/// 绅士等 JS 源收藏若没有可解析的封面 owner 身份，收藏列表就会回退到
/// `cover_path`（venera 存的是相对文件名 `cover.webp`）而显示占位封面 ——
/// 这是**有意的状态指示**，让用户一眼看出哪些收藏还没准备好 / 还没更新出
/// 封面；不要为了「列表都有图」去补 `custom_js_` 的 hash 反查（补上后占位
/// 状态会消失，用户就分不出未准备好的条目了）。同理不要在
/// `_legacySource` 里补自定义源 hash 的查表。
CoverIdentity? favoriteCoverOwnerIdentity(int type, String target) {
  final source = switch (type) {
    0 => 'picacg',
    1 => 'ehentai',
    2 => 'jm',
    3 => 'hitomi',
    4 => 'htmanga',
    6 => 'nhentai',
    7 => 'copy_manga',
    8 => 'komiic',
    9 => 'pixiv',
    _ => _legacySource(type),
  };
  final localIdentity = _localAliasIdentity(target, source);
  if (localIdentity != null || _isLocalReference(target)) {
    return localIdentity;
  }
  return source == null
      ? _declarativeIdentity(target)
      : CoverIdentity.fromSource(source, target);
}

bool _isLocalAliasReference(String target) => const [
      'local_work::',
      'local_album::',
      'local_archive::',
    ].any(target.trim().startsWith);

bool _isLocalReference(String target) =>
    target.trim().startsWith('local_download::') ||
    _isLocalAliasReference(target);

CoverIdentity? _localAliasIdentity(String target, String? source) {
  final normalized = target.trim();
  if (!normalized.startsWith('local_download::')) {
    return _isLocalAliasReference(normalized)
        ? localCoverIdentityForAlias(normalized)
        : null;
  }

  final alias = localCoverIdentityForAlias(normalized);
  if (alias != null) return alias;

  final parts = normalized.split('::');
  if (parts.length != 3 ||
      parts[0] != 'local_download' ||
      parts[1].trim().isEmpty ||
      parts[2].trim().isEmpty ||
      source == null) {
    return null;
  }
  // `current_download` / `original_download` are storage roles, not sources.
  return CoverIdentity.fromSource(source, parts[2]);
}

CoverIdentity? _declarativeIdentity(String target) {
  final reference = parseDeclarativeReference(target);
  if (reference == null) return null;
  for (final runtime in DeclarativeSources.runtimes.values) {
    if (runtime.installationId == reference.installationId) {
      return CoverIdentity.fromSource(runtime.definition.key, reference.comicId,
          installationId: reference.installationId);
    }
  }
  // 源已移除时不能把旧实例猜成新安装；恢复范围保留 partial 保护。
  return null;
}

/// 判断一条历史记录是否「确定已无封面可保」，从而不计入 unresolved。
///
/// 背景：`local_download::<角色>::<目录名>` 这类记录解析不出 owner 身份时会被
/// 计成 unresolved，只要历史上留下一条指向已删下载目录的记录，恢复屏障就永久
/// `partial`，删除漫画时每次都要真复制封面。这里给出一条**可证明**的降级路径。
///
/// 四条判据必须**同时**成立，任一条不满足就仍按 unresolved 处理（宁可多复制
/// 封面，也不能让负向推断误删）：
/// 1. [identity] 为 null：身份都解析出来了，说明能正常绑定，与降级无关；
/// 2. target 是 `local_download::` 开头的字符串：只有下载派生记录才存在「目录
///    已删、封面随之消失」这种结构，普通在线记录（type=2 等）的封面在网络或
///    缓存里，不能凭本地文件缺失就断言没有封面；
/// 3. cover 是本地绝对路径（非 http/https 等 URI）：网络 URL 的封面本来就不落
///    在本地，用本地存在性判它等于凭空认定无封面；相对路径会随进程工作目录
///    漂移，同样证明不了「这条记录没有封面」，一律按 unresolved 处理；
/// 4. 该本地路径的文件 `existsSync()` 为 false：这是唯一事实来源。
///
/// 为什么只认「封面文件不存在」而不认「下载目录不存在」或「别名表里没有」：
/// 目录与别名都只是间接证据——目录可能被删而封面已被 `preserveBeforeDelete`
/// 提前搬到别处，别名表也可能只是这次没扫描到；一旦按这两种口径降级，就会在
/// 封面其实还在的情况下放行负向推断，那是真的会误删。反之，`cover` 字段指向的
/// 就是这条记录自己要用的那张图，它不存在就说明这条记录已经没有任何封面可以
/// 阻止清理——此时不计 unresolved 不会让任何存活封面失去保护。
bool _isIgnorableMissingCover(
    CoverIdentity? identity, Object? target, Object? cover) {
  if (identity != null) return false;
  if (target is! String || !target.trim().startsWith('local_download::')) {
    return false;
  }
  if (cover is! String) return false;
  final path = cover.trim();
  if (path.isEmpty) return false;
  if (!p.isAbsolute(path)) return false;
  // 必须先判绝对路径再看 scheme：Windows 盘符会被 Uri 解析成单字符 scheme，
  // 而 http/https/file 等真正的 scheme 说明这不是文件系统路径，`existsSync`
  // 的 false 只是「没这个文件名」，不能当成「没有封面」。
  final uri = Uri.tryParse(path);
  if (uri != null && uri.hasScheme && uri.scheme.length > 1) return false;
  return !File(path).existsSync();
}

String? _legacySource(int type) {
  // 兼容现有历史/收藏存档的源名大小写，不依赖当前源是否安装或启用。
  for (final source in const [
    'picacg',
    'ehentai',
    'jm',
    'hitomi',
    'htmanga',
    'nhentai',
    'pixiv',
    'komiic',
    'Komiic',
    'copy_manga',
    'ikmmh',
    'baozi',
  ]) {
    if (source.hashCode == type) return source;
  }
  return null;
}

class _OwnerSnapshot {
  const _OwnerSnapshot(this.kind, this.scope, this.references,
      this.unresolvedCount, this.failed);

  final CoverOwnerKind kind;
  final String scope;
  final List<CoverReference> references;
  final int unresolvedCount;
  final bool failed;
}

String? _databaseScope(Database db) {
  final row = db.select('PRAGMA database_list;').firstWhere(
        (row) => row['name'] == 'main',
      );
  final path = row['file'] as String;
  // 内存数据库没有跨会话真源，不把一次测试连接伪装成可恢复 scope。
  return path.isEmpty ? null : coverOwnerDatabaseScope(path);
}

_OwnerSnapshot? _capture(Database db, CoverOwnerKind kind,
    List<CoverReference> Function(void Function()) read) {
  String? scope;
  try {
    scope = _databaseScope(db);
    if (scope == null) return null;
    var unresolved = 0;
    final references = read(() => unresolved++);
    return _OwnerSnapshot(kind, scope, references, unresolved, false);
  } catch (error) {
    _warn(kind, error);
    return scope == null
        ? null
        : _OwnerSnapshot(kind, scope, const [], 0, true);
  }
}

/// 同步捕获全部已打开历史库，再异步发布；调用返回后可安全切库或关闭句柄。
Future<void> synchronizeHistoryCoverOwners(Iterable<Database> databases) {
  final snapshots = <_OwnerSnapshot>[];
  for (final db in databases) {
    final snapshot = _capture(db, CoverOwnerKind.history, (unresolved) {
      final references = <CoverReference>[];
      // 读 cover 列是为了判断「这条记录还有没有封面可保」：只有身份解析失败时
      // 才用它做降级判据，见 _isIgnorableMissingCover。旧库与测试夹具可能没有
      // 这一列，缺列时按 NULL 读——那样判据不成立，仍然计入 unresolved，
      // 不能因为读不到 cover 就把范围整体标成 failed 或误降级。
      final hasCover = db
          .select('PRAGMA table_info(history);')
          .any((row) => row['name'] == 'cover');
      final rows = db.select(hasCover
          ? 'SELECT target, type, cover FROM history;'
          : 'SELECT target, type, NULL AS cover FROM history;');
      for (final row in rows) {
        final target = row['target'];
        final type = row['type'];
        final identity = target is String && type is int
            ? historyCoverOwnerIdentity(type, target)
            : null;
        if (identity == null) {
          if (!_isIgnorableMissingCover(identity, target, row['cover'])) {
            unresolved();
          }
        } else {
          references.add(CoverReference(
              identity: identity, ownerId: jsonEncode([type, target])));
        }
      }
      return references;
    });
    if (snapshot != null) snapshots.add(snapshot);
  }
  return _publish(snapshots);
}

/// 扫描物理收藏库中的全部文件夹；不使用 UI 的合并、筛选或分页结果。
Future<void> synchronizeFavoriteCoverOwners(Iterable<Database> databases) {
  final snapshots = <_OwnerSnapshot>[];
  for (final db in databases) {
    final snapshot = _capture(db, CoverOwnerKind.localFavorite, (unresolved) {
      final references = <CoverReference>[];
      final folders = db
          .select("SELECT name FROM sqlite_master WHERE type = 'table';")
          .map((row) => row['name'] as String)
          .where((name) =>
              !name.startsWith('sqlite_') &&
              !const {'folder_sync', 'folder_order', 'folder_meta'}
                  .contains(name));
      for (final folder in folders) {
        final quoted = folder.replaceAll('"', '""');
        for (final row in db.select('SELECT target, type FROM "$quoted";')) {
          final target = row['target'];
          final type = row['type'];
          final identity = target is String && type is int
              ? favoriteCoverOwnerIdentity(type, target)
              : null;
          if (identity == null) {
            unresolved();
          } else {
            references.add(CoverReference(
                identity: identity,
                ownerId: jsonEncode([folder, type, target])));
          }
        }
      }
      return references;
    });
    if (snapshot != null) snapshots.add(snapshot);
  }
  return _publish(snapshots);
}

Future<void> _publish(List<_OwnerSnapshot> snapshots) =>
    // 后台账本写入不继承调用页面的短生命周期 Zone；错误在本层统一处理。
    Zone.root.run(() => _publishSnapshots(snapshots));

Future<void> _publishSnapshots(List<_OwnerSnapshot> snapshots) {
  if (snapshots.isEmpty) return Future<void>.value();
  // 先取得当前根的账本；等待发布期间不再访问可能已切换或关闭的业务句柄。
  Future<CoverLifecycleStore?> store;
  try {
    store = CoverLifecycleStore.forCurrentRoot().then<CoverLifecycleStore?>(
      (value) => value,
      onError: (Object error, StackTrace _) {
        _warn(snapshots.first.kind, error);
        return null;
      },
    );
  } catch (error) {
    _warn(snapshots.first.kind, error);
    return Future<void>.value();
  }
  final operation = _publicationTail.then((_) async {
    final target = await store;
    if (target == null) return;
    for (final snapshot in snapshots) {
      if (snapshot.failed) {
        await target.markScopeFailed(
            kind: snapshot.kind, scope: snapshot.scope);
      } else {
        await target.replaceOwnerScope(
          kind: snapshot.kind,
          scope: snapshot.scope,
          references: snapshot.references,
          unresolvedCount: snapshot.unresolvedCount,
        );
      }
    }
  });
  final guarded = operation.catchError((Object error) {
    _warn(snapshots.first.kind, error);
  });
  _publicationTail = guarded;
  return guarded;
}

void _warn(CoverOwnerKind kind, Object error) => LogManager.addLog(
      LogLevel.warning,
      'CoverOwner',
      '${kind.name} 关联同步未完成，保留已有记录：${error.runtimeType}',
    );

/// 等待同步业务 API 已排队的账本发布，仅用于隔离测试。
@visibleForTesting
Future<void> coverOwnerBindingsSettledForTesting() => _publicationTail;

/// 启动恢复和关闭存储前等待同步业务 API 已提交的快照。
Future<void> flushCoverOwnerPublications() => _publicationTail;
