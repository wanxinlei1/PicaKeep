import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../network/online_image/online_image_cache.dart';
import '../network/online_image/online_image_manager.dart';
import 'app.dart';
import 'cover_cache_guard.dart';
import 'cover_identity.dart';
import 'cover_lifecycle_store.dart';
import 'cover_owner_bindings.dart' show coverOwnerDatabaseScope;
import 'local_cover_cache.dart';
import 'image_loader/stream_image_provider.dart';
import 'image_pipeline/derived_image_store.dart';
import 'image_pipeline/image_disk_quota.dart';
import 'log.dart';
import 'pixiv_library.dart';

/// 本次合并（lease 含 admission/hold，或持久 journal）保护的封面 owner
/// scope：源/目标根与其中每个（含非活动）folder 路径的 scope 哈希。
Set<String> pixivLibraryMergeGuardedCoverScopes() {
  final gate = PixivLibraryMergeGate.instance;
  if (!gate.isGuardInstalled) return const <String>{};
  final roots = gate.guardedRoots;
  if (roots.isEmpty) return const <String>{};
  final scopes = <String>{};
  for (final root in roots) {
    scopes.add(coverOwnerDatabaseScope(root));
    try {
      final library = PixivLibrary(root);
      if (!library.registered) continue;
      for (final folder in library.folders(includeInactive: true)) {
        scopes.add(coverOwnerDatabaseScope(folder.path));
      }
    } catch (_) {
      // 读不到 folder 列表时至少根 scope 仍受保护。
    }
  }
  return scopes;
}

bool _pixivMergeSourceIdGuarded(String sourceId) {
  const prefix = 'local:';
  if (!sourceId.startsWith(prefix)) return false;
  final rest = sourceId.substring(prefix.length);
  final separator = rest.indexOf(':');
  if (separator <= 0) return false;
  final scope = rest.substring(0, separator);
  return pixivLibraryMergeGuardedCoverScopes().contains(scope);
}

bool _pixivMergeAnyGuardedRootCoversPath(String path) {
  final value = path.trim();
  if (value.isEmpty) return false;
  final gate = PixivLibraryMergeGate.instance;
  if (!gate.isGuardInstalled) return false;
  final normalized = p.normalize(p.absolute(value));
  return PixivLibraryMergeGate.isPixivLibraryMergeRelatedPath(normalized) ||
      gate.isBlocked(normalized);
}

CoverIdentity? _coverIdentityFromWorkKey(String key) {
  try {
    final raw = jsonDecode(key);
    if (raw is List) {
      if (raw.length == 2 && raw[0] == 'local' && raw[1] is String) {
        return CoverIdentity.local(raw[1] as String);
      }
      if (raw.length == 4 &&
          raw[0] == 'source' &&
          raw[1] is String &&
          raw[3] is String) {
        return CoverIdentity.fromSource(raw[1] as String, raw[3] as String,
            installationId: raw[2] is String ? raw[2] as String : null);
      }
    }
  } catch (_) {}
  return null;
}

Future<bool> _pixivMergeCoverIdentityGuarded(
    CoverLifecycleStore store, CoverIdentity identity) async {
  final scopes = pixivLibraryMergeGuardedCoverScopes();
  if (scopes.isEmpty) return false;
  try {
    final work = await store.inspect(identity);
    if (work == null) return false;
    if (work.references.any((reference) => scopes.contains(reference.scope))) {
      return true;
    }
    for (final source in work.sources) {
      if (_pixivMergeAnyGuardedRootCoversPath(source.locator)) return true;
    }
    return false;
  } catch (_) {
    // 无法确认归属时宁可跳过缓存写/删，也不触碰可能属于合并的资料。
    return true;
  }
}

Future<bool> _pixivMergeCoverEntityGuarded(
    CoverLifecycleStore store, String key) async {
  if (pixivLibraryMergeGuardedCoverScopes().isEmpty) return false;
  try {
    final record = await store.inspectEntity(key);
    if (record == null) return false;
    for (final workKey in record.workKeys) {
      final identity = _coverIdentityFromWorkKey(workKey);
      if (identity != null &&
          await _pixivMergeCoverIdentityGuarded(store, identity)) {
        return true;
      }
    }
    return false;
  } catch (_) {
    return true;
  }
}

/// 专用传输复用账本的发布凭证；加入者继承生产者的代际，不能在下载结束
/// 后重新申请权限。这里只适配正式文件发布，不接管传输或磁盘配额。
final class CoverExternalPublication {
  CoverExternalPublication._(this._cache, this._store, this._ticket);
  final CoverCache _cache;
  final CoverLifecycleStore _store;
  final CoverEntityTicket _ticket;

  Future<CoverExternalPublication> join(CoverIdentity identity,
      {CoverOwnerKind? requestCategory}) async {
    final ticket = await _store.joinEntityPublication(_ticket, identity,
        requestCategory: requestCategory);
    return CoverExternalPublication._(_cache, _store, ticket);
  }

  Future<void> call(String path, Future<void> Function() publish) =>
      _cache._publishExternal(_store, _ticket, path, publish);
}

/// 封面字节的唯一生命周期入口。继续复用现有网络、解码和磁盘配额；
/// 只有已登记且位于管理目录的实体可以删除，下载原件只作为可用来源。
class CoverCache {
  CoverCache._();
  static final instance = CoverCache._();

  /// 封面与下载封面共用准入上限，正文仍沿用通用管线的预算。
  static const maximumNetworkBytes = 64 * 1024 * 1024;
  int _viewRevision = 0;

  /// 手动清理后新建的展示请求必须重新经过账本，不能由 Flutter 旧解码
  /// 命中跳过分类申请。只改变展示身份，不影响共享文件身份或当前画面。
  int get viewRevision => _viewRevision;
  void invalidateViewIdentity() => _viewRevision++;
  final _paths = <String, String>{};
  final _loads = <String, Future<File>>{};
  final _tickets = <String, Future<CoverEntityTicket>>{};
  final _networkWaiters = <Future<File>, Set<Object>>{};
  final _networkAborts = <Future<File>, StreamImageAbortSignal>{};
  final _validatedRevisions = <String, int>{};
  CoverLifecycleStore? _activeStore;
  String? _root;
  Future<void>? _initializing;

  Future<void> initialize() async {
    await _store();
  }

  /// 远程库沿用专用传输与磁盘文件；开始前取得发布凭证，不能在下载结束后
  /// 重新申请凭证而撤销期间发生的分类清理。返回的发布器在同一实体队列核验。
  Future<CoverExternalPublication> prepareExternalPublication(
      CoverIdentity identity,
      {required String entityKey,
      CoverOwnerKind? requestCategory}) async {
    final store = await _store();
    final ticket = await store.beginEntityPublication(identity, entityKey,
        visibleRequest: true, requestCategory: requestCategory);
    return CoverExternalPublication._(this, store, ticket);
  }

  Future<void> _publishExternal(
      CoverLifecycleStore store,
      CoverEntityTicket ticket,
      String path,
      Future<void> Function() publish) async {
    if (!identical(await _store(), store)) throw StateError('封面账本已切换');
    if (!_managedLocation(path)) throw ArgumentError('封面实体必须位于应用管理目录');
    await store.mutateEntity(ticket.entityKey, (mutation) async {
      if (!mutation.canPublish(ticket)) throw StateError('封面请求已被清理或更新');
      await publish();
      if (!mutation.publish(ticket,
          path: path, byteLength: await File(path).length())) {
        throw StateError('封面请求已被清理或更新');
      }
      _remember(ticket.entityKey, path, retention: mutation.record?.retention);
    });
  }

  Future<void> refreshProtection() async {
    final store = await _store();
    for (final entity in await store.listEntities()) {
      if (_managedLocation(entity.path)) {
        _remember(entity.key, entity.path, retention: entity.retention);
      }
    }
  }

  /// 来源恢复尚未结束时旧扫描也不能丢弃已登记文件；原规则继续处理正文。
  Future<void> flush() async {
    for (final task in _loads.values.toList()) {
      try {
        await task;
      } catch (_) {}
    }
  }

  Future<CoverLifecycleStore> _store() async {
    final store = await CoverLifecycleStore.forCurrentRoot();
    if (_root != store.dataRoot || !identical(_activeStore, store)) {
      _activeStore = store;
      _root = store.dataRoot;
      _initializing = _restorePaths(store);
    }
    await _initializing;
    return store;
  }

  Future<void> _restorePaths(CoverLifecycleStore store) async {
    _paths.clear();
    _validatedRevisions.clear();
    CoverCacheGuard.managedPaths.clear();
    CoverCacheGuard.quotaExemptPaths.clear();
    CoverCacheGuard.metadataPaths.clear();
    CoverCacheGuard.deleteManaged = _deletePath;
    ImageDiskQuota.registerDerivedRoot(
        p.join(store.dataRoot, 'cover_lifecycle', 'files'));
    for (final entity in await store.listEntities()) {
      if (_managedLocation(entity.path)) {
        _remember(entity.key, entity.path, retention: entity.retention);
      }
    }
  }

  bool _managedLocation(String path) {
    LocalCoverCache.installLegacyProtection();
    final value = p.normalize(p.absolute(path));
    if (CoverCacheGuard.legacyLocalRoots
        .any((root) => p.isWithin(root, CoverCacheGuard.key(value)))) {
      return true;
    }
    return [
      App.cachePath,
      p.join(App.dataPath, 'cache'),
      p.join(App.dataPath, 'local_library_cache', 'covers'),
      p.join(App.dataPath, 'cover_lifecycle', 'files'),
    ].any((root) => p.isWithin(p.normalize(p.absolute(root)), value));
  }

  void _remember(String key, String path, {CoverRetention? retention}) {
    final value = CoverCacheGuard.key(path);
    for (final old in _paths.keys
        .where((old) =>
            _paths[old] == key &&
            old != value &&
            old != '${p.withoutExtension(value)}.json')
        .toList()) {
      _paths.remove(old);
      CoverCacheGuard.managedPaths.remove(old);
      CoverCacheGuard.quotaExemptPaths.remove(old);
      CoverCacheGuard.metadataPaths.remove(old);
    }
    _paths[value] = key;
    CoverCacheGuard.managedPaths.add(value);
    if (retention == CoverRetention.local) {
      CoverCacheGuard.quotaExemptPaths.add(value);
    } else if (retention != null) {
      CoverCacheGuard.quotaExemptPaths.remove(value);
    }
    // 网络文件的元数据与实体一起保护，不能被旧全局扫描提前拆掉。
    if (p.isWithin(p.join(App.cachePath, 'online_images'), value)) {
      final metadata = '${p.withoutExtension(value)}.json';
      _paths[metadata] = key;
      CoverCacheGuard.managedPaths.add(metadata);
      CoverCacheGuard.metadataPaths.add(metadata);
    }
  }

  /// 可见请求重新申请当前作品的已存在分类；后台恢复不复活手动清理的申请。
  Future<StreamImageLoadResult> loadNetwork(CoverIdentity identity, String url,
          {Map<String, String> headers = const {},
          bool followRedirects = true,
          OnlineImageManager? manager,
          CoverOwnerKind? requestCategory,
          StreamImageAbortSignal? abortSignal}) =>
      _forConsumer(
          () => _loadNetworkResult(identity, url,
              headers: headers,
              followRedirects: followRedirects,
              manager: manager,
              requestCategory: requestCategory,
              abortSignal: abortSignal),
          abortSignal);

  Future<StreamImageLoadResult> _loadNetworkResult(
      CoverIdentity identity, String url,
      {required Map<String, String> headers,
      required bool followRedirects,
      OnlineImageManager? manager,
      CoverOwnerKind? requestCategory,
      StreamImageAbortSignal? abortSignal}) async {
    final store = await _store();
    if (abortSignal?.isAborted == true) throw StateError('封面请求已取消');
    final imageManager = manager ?? OnlineImageManager.instance;
    final key = CoverEntityKey.network(url,
            headers: headers,
            variant: followRedirects ? 'original' : 'original-no-redirect')
        .key;
    final running = _loads[key];
    final producerAbort =
        running == null ? StreamImageAbortSignal() : _networkAborts[running]!;
    final task = running ??
        _loadNetwork(store, identity, key, url, headers, followRedirects,
            imageManager, requestCategory, producerAbort);
    _loads[key] = task;
    _networkAborts[task] = producerAbort;
    final waiters = _networkWaiters.putIfAbsent(task, () => <Object>{});
    final consumer = Object();
    waiters.add(consumer);
    var settled = false;
    void leave() {
      if (!waiters.remove(consumer) || waiters.isNotEmpty) return;
      _networkWaiters.remove(task);
      _networkAborts.remove(task);
      if (!settled && identical(_loads[key], task)) {
        // 只有最后一个等待者退出才停止生产；先退休任务，立即重查可重新发起。
        _loads.remove(key);
        _tickets.remove(key);
        producerAbort.abort();
      }
    }

    if (abortSignal != null) {
      unawaited(abortSignal.aborted.then((_) => leave()));
    }
    final producerTicket = _tickets[key];
    CoverEntityTicket? joined;
    File file;
    try {
      // Join 也必须在这个 finally 覆盖范围内。账本切换/关闭会使旧生产者
      // 票据失效；即使 join 失败，当前等待者也必须从共享 map 退出。
      joined = running == null
          ? null
          : await store.joinEntityPublication(await producerTicket!, identity,
              requestCategory: requestCategory);
      file = await task;
      settled = true;
    } finally {
      leave();
      // 加入者可能在生产者仍运行时因账本切换失败；此时不能提前移除共享
      // 任务，否则后续请求会并发启动第二个生产者。最后等待者的 leave()
      // 仍会在未结算任务上负责退休映射。
      if (settled && identical(_loads[key], task)) {
        _loads.remove(key);
        _tickets.remove(key);
      }
    }
    if (abortSignal?.isAborted == true) throw StateError('封面请求已取消');
    if (joined != null) {
      final joinedTicket = joined;
      final size = await file.length();
      final accepted = await store.mutateEntity(
          key,
          (mutation) => mutation.publish(joinedTicket,
              path: file.path, byteLength: size));
      if (!accepted) throw StateError('封面请求已被清理或更新');
    }
    return _stream(store, key, file, onDecodeFailure: () async {
      final current = await OnlineImageCache.instance.get(
          imageManager.cacheIdentityFor(url,
              headers: headers,
              followRedirects: followRedirects,
              maximumBytes: maximumNetworkBytes));
      if (current?.file.path == file.path) {
        await imageManager.invalidateImage(url,
            headers: headers,
            followRedirects: followRedirects,
            maximumBytes: maximumNetworkBytes);
      }
      return true;
    });
  }

  Future<File> _loadNetwork(
      CoverLifecycleStore store,
      CoverIdentity identity,
      String key,
      String url,
      Map<String, String> headers,
      bool followRedirects,
      OnlineImageManager manager,
      CoverOwnerKind? requestCategory,
      StreamImageAbortSignal producerAbort) async {
    final pendingTicket = store.beginEntityPublication(identity, key,
        visibleRequest: true, requestCategory: requestCategory);
    _tickets[key] = pendingTicket;
    final ticket = await pendingTicket;
    final diskIdentity = manager.cacheIdentityFor(url,
        headers: headers,
        followRedirects: followRedirects,
        maximumBytes: maximumNetworkBytes);
    final family = p.join(App.cachePath, 'online_images',
        OnlineImageCache.instance.keyForUrl(diskIdentity));
    final stop =
        CoverCacheGuard.guardPublication(family, (path, publish) async {
      await store.mutateEntity(key, (mutation) async {
        if (producerAbort.isAborted || !mutation.canPublish(ticket)) {
          throw StateError('封面请求已取消、清理或更新');
        }
        await publish();
        if (!mutation.publish(ticket,
            path: path, byteLength: await File(path).length())) {
          throw StateError('封面发布代际失效');
        }
        _remember(key, path);
      });
    });
    try {
      final file = await manager.getImageFile(url,
          headers: headers,
          followRedirects: followRedirects,
          maximumBytes: maximumNetworkBytes,
          abortSignal: producerAbort);
      // 已有磁盘命中同样补齐作品关系，沿用请求开始时的清理代际。
      final accepted = await store.mutateEntity(key, (mutation) async {
        if (producerAbort.isAborted || !mutation.canPublish(ticket)) {
          return false;
        }
        final result = mutation.publish(ticket,
            path: file.path, byteLength: await file.length());
        if (result) _remember(key, file.path);
        return result;
      });
      if (!accepted) throw StateError('封面请求已被清理或更新');
      return file;
    } finally {
      stop();
    }
  }

  /// 声明式源仍由其受限 transport 取图。缓存命中也必须检查当前源/账号权限，
  /// scope 仅作隔离摘要，不携带或替代鉴权信息。
  Future<StreamImageLoadResult> loadValidatedSource(
          CoverIdentity identity, String url,
          {required String scope,
          required bool Function() isCurrent,
          required Future<StreamImageLoadResult> Function() load,
          CoverOwnerKind? requestCategory,
          StreamImageAbortSignal? abortSignal}) =>
      _forConsumer(
          () => _loadValidatedSourceResult(identity, url,
              scope: scope,
              isCurrent: isCurrent,
              load: load,
              requestCategory: requestCategory),
          abortSignal);

  Future<StreamImageLoadResult> _loadValidatedSourceResult(
      CoverIdentity identity, String url,
      {required String scope,
      required bool Function() isCurrent,
      required Future<StreamImageLoadResult> Function() load,
      CoverOwnerKind? requestCategory}) async {
    if (!isCurrent()) throw StateError('漫画源或账号状态已变化');
    final store = await _store();
    final key = CoverEntityKey.network(url, variant: 'validated:$scope').key;
    final revision = _validatedRevisions[key] ?? 0;
    final diskIdentity = revision == 0
        ? 'validated-cover::$key'
        : 'validated-cover::$key::$revision';
    final running = _loads[key];
    Future<File> fetch() async {
      final pending = store.beginEntityPublication(identity, key,
          visibleRequest: true, requestCategory: requestCategory);
      _tickets[key] = pending;
      final ticket = await pending;
      final family = p.join(App.cachePath, 'online_images',
          OnlineImageCache.instance.keyForUrl(diskIdentity));
      final stop =
          CoverCacheGuard.guardPublication(family, (path, publish) async {
        await store.mutateEntity(key, (mutation) async {
          if (!isCurrent() || !mutation.canPublish(ticket)) {
            throw StateError('封面请求已被清理或源已变化');
          }
          await publish();
          mutation.publish(ticket,
              path: path, byteLength: await File(path).length());
          _remember(key, path);
        });
      });
      try {
        var file = (await OnlineImageCache.instance.get(diskIdentity))?.file;
        if (file == null) {
          final response = await load();
          try {
            file = await OnlineImageCache.instance.putStream(
                diskIdentity, response.stream,
                maximumBytes: maximumNetworkBytes,
                expectedBytes: response.expectedTotalBytes,
                isCancelled: () => !isCurrent());
          } finally {
            await response.cancel?.call();
          }
        }
        final result = file;
        final accepted = await store.mutateEntity(key, (mutation) async {
          if (!isCurrent() || !mutation.canPublish(ticket)) return false;
          final accepted = mutation.publish(ticket,
              path: result.path, byteLength: await result.length());
          if (accepted) _remember(key, result.path);
          return accepted;
        });
        if (!accepted) throw StateError('封面请求已被清理或源已变化');
        return result;
      } finally {
        stop();
      }
    }

    final task = running ?? fetch();
    _loads[key] = task;
    final joined = running == null
        ? null
        : await store.joinEntityPublication(await _tickets[key]!, identity,
            requestCategory: requestCategory);
    try {
      final file = await task;
      if (!isCurrent()) throw StateError('漫画源或账号状态已变化');
      if (joined != null) {
        final size = await file.length();
        if (!await store.mutateEntity(
            key,
            (mutation) =>
                mutation.publish(joined, path: file.path, byteLength: size))) {
          throw StateError('封面请求已被清理');
        }
      }
      final result = await _stream(store, key, file, onDecodeFailure: () async {
        if (!isCurrent()) return false;
        final current = await OnlineImageCache.instance.get(diskIdentity);
        if (current?.file.path == file.path) {
          await OnlineImageCache.instance.invalidate(diskIdentity);
          _validatedRevisions[key] = revision + 1;
        }
        return true;
      });
      return StreamImageLoadResult(
          stream: result.stream.map((chunk) {
            if (!isCurrent()) throw StateError('漫画源或账号状态已变化');
            return chunk;
          }),
          expectedTotalBytes: result.expectedTotalBytes,
          cancel: result.cancel,
          onDecodeFailure: result.onDecodeFailure);
    } finally {
      if (identical(_loads[key], task)) {
        _loads.remove(key);
        _tickets.remove(key);
      }
    }
  }

  /// 取消消费者等待，不误杀共享生产者；迟到结果释放临时使用权。
  Future<StreamImageLoadResult> _forConsumer(
      Future<StreamImageLoadResult> Function() load,
      StreamImageAbortSignal? signal) async {
    if (signal == null) return load();
    if (signal.isAborted) throw StateError('封面请求已取消');
    final pending = load();
    unawaited(pending.then<void>((result) async {
      if (signal.isAborted) await result.cancel?.call();
    }, onError: (Object _, StackTrace __) {}));
    final result = await Future.any([
      pending,
      signal.aborted
          .then<StreamImageLoadResult>((_) => throw StateError('封面请求已取消')),
    ]);
    return StreamImageLoadResult(
        stream: result.stream.map((chunk) {
          if (signal.isAborted) throw StateError('封面请求已取消');
          return chunk;
        }),
        expectedTotalBytes: result.expectedTotalBytes,
        cancel: result.cancel,
        onDecodeFailure: result.onDecodeFailure);
  }

  Future<StreamImageLoadResult> _stream(
      CoverLifecycleStore store, String key, File file,
      {Future<bool> Function()? onDecodeFailure}) async {
    final lease = await store.acquireEntityLease(key);
    final releasePath = DerivedImageStore.protectPath(file.path);
    var closed = false;
    Future<void> release() async {
      if (closed) return;
      closed = true;
      releasePath();
      await lease.release();
    }

    Stream<List<int>> bytes() async* {
      try {
        if (!closed) yield* file.openRead();
      } finally {
        await release();
      }
    }

    try {
      return StreamImageLoadResult(
          stream: bytes(),
          expectedTotalBytes: await file.length(),
          cancel: release,
          onDecodeFailure: onDecodeFailure);
    } catch (_) {
      await release();
      rethrow;
    }
  }

  Future<void> _registerFile(CoverLifecycleStore store, CoverIdentity identity,
      String key, String path,
      {String? localSourceId, bool visible = false}) async {
    if (!_managedLocation(path)) throw ArgumentError('封面实体必须位于应用管理目录');
    final ticket = await store.beginEntityPublication(identity, key,
        localSourceId: localSourceId, visibleRequest: visible);
    final size = await File(path).length();
    await store.mutateEntity(key, (mutation) {
      if (!mutation.publish(ticket, path: path, byteLength: size)) {
        throw StateError('封面登记已被较新操作取代');
      }
      _remember(key, path, retention: mutation.record?.retention);
    });
  }

  Future<void> registerLocalDisplay(CoverIdentity identity,
      {required String sourceId,
      required String path,
      required bool generated}) async {
    final store = await _store();
    final stat = await File(path).stat();
    final revision = '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
    final kind = generated
        ? CoverSourceKind.localGenerated
        : CoverSourceKind.downloadOriginal;
    if (await store.registerVerifiedSource(identity, sourceId,
        kind: kind, locator: p.absolute(path), revision: revision)) {
      // 来源换版后旧缩略图已降级，配额快照也必须同步撤销一类豁免。
      for (final entity in await store.entitiesForWork(identity)) {
        _remember(entity.key, entity.path, retention: entity.retention);
      }
    }
    if (generated && _managedLocation(path)) {
      await _registerFile(store, identity,
          CoverEntityKey.local(p.normalize(p.absolute(path))).key, path,
          localSourceId: sourceId);
    }
  }

  Future<void> unregisterLocalDisplay(CoverIdentity identity,
      {required String sourceId}) async {
    final store = await _store();
    await store.forgetSource(identity, sourceId);
    for (final entity in await store.entitiesForWork(identity)) {
      _remember(entity.key, entity.path, retention: entity.retention);
    }
  }

  /// 生成开始时冻结来源，删除或重绑定后的旧缩略图不能重新成为一类。
  Future<Future<void> Function(String)> prepareLocalDerivative(
      CoverIdentity identity,
      {required String sourceId}) async {
    final store = await _store();
    if (_pixivMergeSourceIdGuarded(sourceId) ||
        await _pixivMergeCoverIdentityGuarded(store, identity)) {
      // 合并冻结期不写/不发布该 scope 的派生缓存（读取仍可继续）。
      return (_) async {};
    }
    final barrier =
        await store.captureLocalDerivativeBarrier(identity, sourceId);
    final source = barrier?.source;
    final started = barrier?.epochs;
    return (path) async {
      if (source == null || !_managedLocation(path)) return;
      final key = CoverEntityKey.local(p.normalize(p.absolute(path))).key;
      final ticket = await store.beginEntityPublication(identity, key,
          localSourceId: sourceId,
          sourceTicket: source,
          inheritedEpochs: started);
      final length = await File(path).length();
      await store.mutateEntity(key, (mutation) {
        if (mutation.publish(ticket, path: path, byteLength: length)) {
          _remember(key, path, retention: mutation.record?.retention);
        }
      });
    };
  }

  /// 正式缩略图发布必须在写入前核对来源与清理代际；预算结算由写入方在外部完成。
  Future<Future<void> Function(String, Future<void> Function())>
      prepareLocalDerivativePublisher(CoverIdentity identity,
          {required String sourceId}) async {
    final store = await _store();
    if (_pixivMergeSourceIdGuarded(sourceId) ||
        await _pixivMergeCoverIdentityGuarded(store, identity)) {
      // 不执行 publish 回调、不写缓存记录；保留旧封面可用。
      return (path, publish) async {};
    }
    final barrier =
        await store.captureLocalDerivativeBarrier(identity, sourceId);
    final source = barrier?.source;
    final started = barrier?.epochs;
    return (path, publish) async {
      if (source == null || started == null || !_managedLocation(path)) {
        throw StateError('缩略图来源尚未确认');
      }
      final key = CoverEntityKey.local(p.normalize(p.absolute(path))).key;
      final ticket = await store.beginEntityPublication(identity, key,
          localSourceId: sourceId,
          sourceTicket: source,
          inheritedEpochs: started);
      await store.mutateEntity(key, (mutation) async {
        if (!mutation.canPublish(ticket)) throw StateError('缩略图来源或清理代际已改变');
        await publish();
        if (mutation.publish(ticket,
            path: path, byteLength: await File(path).length())) {
          _remember(key, path, retention: mutation.record?.retention);
        }
      });
    };
  }

  /// 删除本地来源前先保住其它业务仍需要的封面；失败由删除流程显示并中止。
  Future<Future<void> Function()> preserveBeforeDelete(CoverIdentity identity,
      {required String coverPath}) async {
    final store = await _store();
    if (_pixivMergeAnyGuardedRootCoversPath(coverPath) ||
        await _pixivMergeCoverIdentityGuarded(store, identity)) {
      // 合并期间跳过保护性复制/写缓存；调用方删除入口本身也已受限。
      return () async {};
    }
    final work = await store.inspect(identity);
    final needsCopy = !await store.isRecoveryComplete() ||
        (work?.references.any((reference) =>
                reference.kind != CoverOwnerKind.downloadedWork &&
                reference.kind != CoverOwnerKind.localWork) ??
            false);
    if (!needsCopy) return () async {};
    final source = File(coverPath);
    if (!await source.exists() || await source.length() == 0) {
      // 已有独立副本足以保留；原下载封面缺失不能阻止删除残缺下载。
      for (final entity in await store.entitiesForWork(identity)) {
        if (!_managedLocation(entity.path) ||
            p.isWithin(p.join(App.cachePath, 'online_images'), entity.path)) {
          continue;
        }
        final file = File(entity.path);
        if (!await file.exists() || await file.length() == 0) continue;
        final releasePath = DerivedImageStore.protectPath(entity.path);
        try {
          final lease = await store.acquireEntityLease(entity.key);
          var released = false;
          return () async {
            if (released) return;
            released = true;
            releasePath();
            await lease.release();
          };
        } catch (_) {
          releasePath();
          rethrow;
        }
      }
      throw StateError('保留封面失败：来源不可读取，作品尚未删除');
    }
    final key = CoverEntityKey.local(identity.key, variant: 'preserved').key;
    final ticket = await store.beginEntityPublication(identity, key);
    final target =
        File(p.join(App.dataPath, 'cover_lifecycle', 'files', '$key.img'));
    await target.parent.create(recursive: true);
    final part = File('${target.path}.part');
    final reservation = await ImageDiskQuota.shared
        .admitWorkspace(target.path, peakBytes: await source.length());
    final releasePath = DerivedImageStore.protectPath(target.path);
    CoverEntityLease? lease;
    var released = false;
    Future<void> release() async {
      if (released) return;
      released = true;
      releasePath();
      await lease?.release();
    }

    try {
      await source.copy(part.path);
      await store.mutateEntity(key, (mutation) async {
        if (!mutation.canPublish(ticket)) throw StateError('封面保留操作已失效');
        await part.rename(target.path);
        mutation.publish(ticket,
            path: target.path, byteLength: await target.length());
        _remember(key, target.path);
      });
      lease = await store.acquireEntityLease(key);
      await reservation.commit([target.path]);
      return release;
    } catch (_) {
      if (await part.exists()) await part.delete();
      await reservation.abort();
      await release();
      rethrow;
    }
  }

  /// 原来源失效后，按作品读取已保留的应用内副本。
  Future<StreamImageLoadResult?> loadRetained(CoverIdentity identity,
      {Set<String>? rejectedPaths, CoverOwnerKind? requestCategory}) async {
    final store = await _store();
    // 网络实体必须按当前 URL/鉴权摘要读取；不能凭作品身份跨账号复用。
    final candidates = (await store.entitiesForWork(identity))
        .where((item) =>
            !p.isWithin(p.join(App.cachePath, 'online_images'), item.path))
        .toList()
      ..sort((a, b) => b.lastAccess.compareTo(a.lastAccess));
    for (final entity in candidates) {
      if (rejectedPaths?.contains(entity.path) == true) continue;
      final ticket = await store.beginEntityPublication(identity, entity.key,
          visibleRequest: true, requestCategory: requestCategory);
      if (await File(entity.path).exists()) {
        final published = await store.mutateEntity(
            entity.key,
            (mutation) => mutation.publish(ticket,
                path: entity.path, byteLength: entity.byteLength));
        if (published) {
          return _stream(store, entity.key, File(entity.path),
              onDecodeFailure: () async {
            if (rejectedPaths == null) return false;
            rejectedPaths.add(entity.path);
            return true;
          });
        }
      }
    }
    return null;
  }

  Future<bool> hasRetained(CoverIdentity identity,
      {Set<String> rejectedPaths = const {}}) async {
    for (final item in await (await _store()).entitiesForWork(identity)) {
      if (rejectedPaths.contains(item.path)) continue;
      if (p.isWithin(p.join(App.cachePath, 'online_images'), item.path)) {
        continue;
      }
      if (await File(item.path).exists()) return true;
    }
    return false;
  }

  Future<bool?> _deletePath(String path, bool manual) async {
    final key = _paths[CoverCacheGuard.key(path)];
    if (key == null) return null;
    final store = await _store();
    final current = await store.inspectEntity(key);
    if (current == null ||
        (CoverCacheGuard.key(path) != CoverCacheGuard.key(current.path) &&
            CoverCacheGuard.key(path) !=
                CoverCacheGuard.key(
                    '${p.withoutExtension(current.path)}.json'))) {
      return false;
    }
    return _deleteEntity(
        store,
        key,
        manual
            ? CoverEntityDeletionReason.manual
            : CoverEntityDeletionReason.quota);
  }

  /// 解码确认失败后只失效调用方实际读过的版本；更新结果不能被旧解码
  /// 回调删除。仍遵守管理目录、在用、一类和未知实体的保护规则。
  Future<bool> invalidateDecodedEntity(CoverEntityRecord entity) async =>
      _deleteEntity(
          await _store(), entity.key, CoverEntityDeletionReason.manual,
          expectedGeneration: entity.generation, expectedPath: entity.path);

  Future<bool> _deleteEntity(CoverLifecycleStore store, String key,
          CoverEntityDeletionReason reason,
          {bool unclaimedOnly = false,
          int? expectedGeneration,
          String? expectedPath}) async {
    if (await _pixivMergeCoverEntityGuarded(store, key)) return false;
    return store.mutateEntity(key, (mutation) async {
        final record = mutation.record;
        if (record == null ||
            (expectedGeneration != null &&
                record.generation != expectedGeneration) ||
            (expectedPath != null && record.path != expectedPath) ||
            !_managedLocation(record.path) ||
            (unclaimedOnly && record.categories.isNotEmpty) ||
            DerivedImageStore.isPathLeased(record.path) ||
            !mutation.canDelete(
                generation: record.generation, reason: reason)) {
          return false;
        }
        // 不跟随链接删除。临时忙/失去权限保留记录，下一次可重试。
        final type =
            await FileSystemEntity.type(record.path, followLinks: false);
        if (type != FileSystemEntityType.notFound &&
            type != FileSystemEntityType.file) {
          return false;
        }
        if (DerivedImageStore.isPathLeased(record.path) ||
            !await _safeParents(record.path)) {
          return false;
        }
        if (type == FileSystemEntityType.file) await File(record.path).delete();
        mutation.remove(generation: record.generation, reason: reason);
        for (final path
            in _paths.keys.where((path) => _paths[path] == key).toList()) {
          if (path != record.path &&
              path.endsWith('.json') &&
              await File(path).exists()) {
            await File(path).delete();
          }
          _paths.remove(path);
          CoverCacheGuard.managedPaths.remove(path);
          CoverCacheGuard.quotaExemptPaths.remove(path);
          CoverCacheGuard.metadataPaths.remove(path);
        }
        return true;
      });
  }

  Future<bool> _safeParents(String path) async {
    // 旧版本地生成目录在升级时会登记到 legacyLocalRoots。已由账本接管的
    // 文件仍需沿同一目录边界删除；未知文件由 Guard 继续保守拦截。
    LocalCoverCache.installLegacyProtection();
    final roots = [
      App.cachePath,
      p.join(App.dataPath, 'cache'),
      p.join(App.dataPath, 'local_library_cache', 'covers'),
      p.join(App.dataPath, 'cover_lifecycle', 'files'),
      ...CoverCacheGuard.legacyLocalRoots,
    ]
        .map(CoverCacheGuard.key)
        .where((value) => p.isWithin(value, CoverCacheGuard.key(path)))
        .toList();
    // 选择最深的匹配根，避免多个兼容目录重叠时放宽边界。
    roots.sort((a, b) => b.length.compareTo(a.length));
    final selectedRoot = roots.firstOrNull;
    if (selectedRoot == null) return false;
    final normalizedPath = CoverCacheGuard.key(path);
    var parent = p.dirname(normalizedPath);
    while (p.isWithin(selectedRoot, parent) || p.equals(selectedRoot, parent)) {
      if (await FileSystemEntity.type(parent, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
      if (p.equals(selectedRoot, parent)) return true;
      parent = p.dirname(parent);
    }
    return false;
  }

  Future<int> clear({CoverOwnerKind? category}) async {
    final store = await _store();
    // 分类清理只处理本次撤销申请关联的实体，不能顺带清其它会话缓存。
    final affected = category == null
        ? null
        : {
            for (final entity in await store.listEntities())
              if (entity.categories.contains(category)) entity.key,
          };
    if (category == null) {
      await store.clearAllClaims();
    } else {
      await store.clearCategory(category);
    }
    invalidateViewIdentity();
    var bytes = 0;
    var count = 0;
    for (final entity
        in await store.deletionCandidates(CoverEntityDeletionReason.manual)) {
      if (affected != null && !affected.contains(entity.key)) continue;
      if (await _deleteEntity(
          store, entity.key, CoverEntityDeletionReason.manual,
          unclaimedOnly: true)) {
        bytes += entity.byteLength;
        count++;
      }
    }
    _log('manual', bytes, count: count, category: category);
    return bytes;
  }

  Future<int> collectPreviousSession() async {
    final store = await _store();
    var bytes = 0;
    var count = 0;
    for (final entity in await store
        .deletionCandidates(CoverEntityDeletionReason.previousSession)) {
      if (await _deleteEntity(
          store, entity.key, CoverEntityDeletionReason.previousSession)) {
        bytes += entity.byteLength;
        count++;
      }
    }
    _log('previous-session', bytes, count: count);
    return bytes;
  }

  Future<CoverLifecycleStatistics> statistics() async =>
      (await _store()).statistics();

  void _log(String operation, int bytes,
      {required int count, CoverOwnerKind? category}) {
    final categoryText = category?.name ?? 'all';
    LogManager.addLog(LogLevel.info, 'CoverCache',
        'operation=$operation category=$categoryText count=$count bytes=$bytes');
  }
}
