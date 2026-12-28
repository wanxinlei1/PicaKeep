import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/declarative/bindings.dart';
import 'package:picakeep/network/base_comic.dart';

import 'app.dart';
import 'cover_identity.dart';
import 'cover_lifecycle_store.dart';
import 'log.dart';

const _prefix = 'networkFavorite:';
final _tails = <String, Future<void>>{};

String _digest(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

/// 只保存账号摘要和实际访问过的收藏关系，不保存登录凭据或预取全部收藏。
final class NetworkFavoriteCoverScope {
  NetworkFavoriteCoverScope(
      {required this.sourceKey,
      required this.accountFingerprint,
      required this.folderId,
      this.installationId})
      : key =
            _digest([sourceKey, installationId, accountFingerprint, folderId]);
  final String sourceKey;
  final String accountFingerprint;
  final String folderId;
  final String? installationId;
  final String key;
}

NetworkFavoriteCoverScope networkFavoriteCoverScopeFor(ComicSource source,
    {String? folderId}) {
  final Object? user = switch (source.key) {
    'jm' => source.data['uid'],
    'pixiv' => source.data['userId'],
    'picacg' =>
      source.data['user'] is Map ? (source.data['user'] as Map)['_id'] : null,
    _ => null,
  };
  final account = source.data['account'];
  final accountName =
      account is List && account.isNotEmpty && account.first is String
          ? account.first
          : null;
  // 已核实的站点用户 ID 优先；无 ID 的源隔离实际登录标识与 token（可为 Map/List）。
  final identity = user != null && user.toString().isNotEmpty
      ? ['user', user.toString()]
      : ['credentials', accountName, source.data['token']];
  return NetworkFavoriteCoverScope(
      sourceKey: source.key,
      installationId: DeclarativeSources.runtimes[source.key]?.installationId,
      accountFingerprint:
          _digest([p.normalize(p.absolute(source.filePath)), identity]),
      folderId: folderId ?? 'all');
}

Future<void> _serial(String root, Future<void> Function() action) {
  final completed = Completer<void>();
  Zone.root.run(() {
    final previous = _tails[root] ?? Future<void>.value();
    final operation = previous.then((_) async {
      try {
        await action();
        completed.complete();
      } catch (error, stack) {
        LogManager.addLog(LogLevel.warning, 'CoverNetworkFavorite',
            '网络收藏封面关联同步未完成，保留已有记录：${error.runtimeType}');
        completed.completeError(error, stack);
      }
    });
    _tails[root] = operation;
    unawaited(operation.then((_) {
      if (identical(_tails[root], operation)) _tails.remove(root);
    }));
  });
  return completed.future;
}

String _root(String? dataRoot, CoverLifecycleStore? store) {
  final root =
      p.normalize(p.absolute(dataRoot ?? store?.dataRoot ?? App.dataPath));
  if (store != null && !p.equals(root, store.dataRoot)) {
    throw ArgumentError('网络收藏封面根不一致');
  }
  return root;
}

Directory _directory(String root) =>
    Directory(p.join(root, 'cover_lifecycle', 'network_favorites'));
File _file(String root, String key) =>
    File(p.join(_directory(root).path, '$key.json'));

Map<String, dynamic> _decode(String contents) {
  final raw = jsonDecode(contents);
  if (raw is! Map<String, dynamic> ||
      raw['version'] != 1 ||
      raw['sourceKey'] is! String ||
      raw['accountFingerprint'] is! String ||
      raw['folderId'] is! String ||
      raw['ids'] is! List ||
      (raw['installationId'] != null && raw['installationId'] is! String)) {
    throw const FormatException('网络收藏封面清单格式无效');
  }
  return raw;
}

Future<void> _publish(
    CoverLifecycleStore store, File file, Map<String, dynamic> raw) async {
  final references = <CoverReference>[];
  var unresolved = 0;
  for (final id in raw['ids'] as List) {
    final identity = id is String
        ? CoverIdentity.fromSource(raw['sourceKey'] as String, id,
            installationId: raw['installationId'] as String?)
        : null;
    if (identity == null) {
      unresolved++;
    } else {
      references.add(CoverReference(identity: identity, ownerId: identity.key));
    }
  }
  await store.replaceOwnerScope(
      kind: CoverOwnerKind.networkFavorite,
      scope: '$_prefix${p.basenameWithoutExtension(file.path)}',
      references: references,
      unresolvedCount: unresolved);
}

Future<void> _write(File file, Map<String, dynamic> raw) async {
  await file.parent.create(recursive: true);
  final part = File('${file.path}.part');
  await part.writeAsString(jsonEncode(raw), flush: true);
  await part.rename(file.path);
}

/// 分页只并入本次确认的条目，刷新第一页不能撤销未再访问的其它页。
Future<void> rememberNetworkFavoriteCovers(
    NetworkFavoriteCoverScope scope, Iterable<BaseComic> comics,
    {String? dataRoot, CoverLifecycleStore? store}) {
  return _rememberIds(scope, comics.map((comic) => comic.id),
      dataRoot: dataRoot, store: store);
}

/// 发出远端操作前捕获 scope，确认成功后提交；离页不丢失业务变更。
Future<void> recordNetworkFavoriteCoverChange(
        NetworkFavoriteCoverScope scope, String id,
        {required bool isFavorite,
        String? dataRoot,
        CoverLifecycleStore? store}) =>
    isFavorite
        ? _rememberIds(scope, [id], dataRoot: dataRoot, store: store)
        : forgetNetworkFavoriteCover(scope, id,
            dataRoot: dataRoot, store: store);

Future<void> _rememberIds(
    NetworkFavoriteCoverScope scope, Iterable<String> values,
    {String? dataRoot, CoverLifecycleStore? store}) {
  final root = _root(dataRoot, store);
  final ids = values.toList(growable: false);
  return _serial(root, () async {
    final ledger = store ?? await CoverLifecycleStore.forCurrentRoot();
    final file = _file(root, scope.key);
    try {
      final raw = await file.exists()
          ? _decode(await file.readAsString())
          : <String, dynamic>{
              'version': 1,
              'sourceKey': scope.sourceKey,
              'installationId': scope.installationId,
              'accountFingerprint': scope.accountFingerprint,
              'folderId': scope.folderId,
              'ids': <String>[],
            };
      raw['ids'] =
          <Object?>{...raw['ids'] as List, ...ids}.toList(growable: false);
      await _write(file, raw);
      await _publish(ledger, file, _decode(await file.readAsString()));
    } catch (_) {
      await ledger.markScopeFailed(
          kind: CoverOwnerKind.networkFavorite, scope: '$_prefix${scope.key}');
      rethrow;
    }
  });
}

/// 仅在远端确认取消成功后解除同账号、同来源下该作品的关系。
Future<void> forgetNetworkFavoriteCover(
    NetworkFavoriteCoverScope scope, String id,
    {String? dataRoot, CoverLifecycleStore? store}) {
  final root = _root(dataRoot, store);
  return _serial(root, () async {
    final target = CoverIdentity.fromSource(scope.sourceKey, id,
        installationId: scope.installationId);
    final ledger = store ?? await CoverLifecycleStore.forCurrentRoot();
    final directory = _directory(root);
    if (!await directory.exists()) return;
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      try {
        final raw = _decode(await entity.readAsString());
        if (raw['sourceKey'] != scope.sourceKey ||
            raw['installationId'] != scope.installationId ||
            raw['accountFingerprint'] != scope.accountFingerprint) {
          continue;
        }
        final ids = (raw['ids'] as List).toList()
          ..removeWhere((value) =>
              value == id ||
              (target != null &&
                  value is String &&
                  CoverIdentity.fromSource(scope.sourceKey, value,
                          installationId: scope.installationId) ==
                      target));
        raw['ids'] = ids;
        await _write(entity, raw);
        await _publish(ledger, entity, _decode(await entity.readAsString()));
      } catch (_) {
        await ledger.markScopeFailed(
            kind: CoverOwnerKind.networkFavorite,
            scope: '$_prefix${p.basenameWithoutExtension(entity.path)}');
      }
    }
  });
}

Future<void> synchronizeNetworkFavoriteCoverOwners(
    {String? dataRoot, CoverLifecycleStore? store, bool enumerate = false}) {
  final root = _root(dataRoot, store);
  return _serial(root, () async {
    final ledger = store ?? await CoverLifecycleStore.forCurrentRoot();
    final seen = <String>{};
    var complete = true;
    try {
      final directory = _directory(root);
      final type =
          await FileSystemEntity.type(directory.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw FileSystemException('网络收藏清单根目录类型未核实', directory.path);
      }
      if (type == FileSystemEntityType.directory) {
        await for (final entity in directory.list(followLinks: false)) {
          if (entity is Link) {
            throw FileSystemException('网络收藏清单包含未核实链接', entity.path);
          }
          if (entity is! File || !entity.path.endsWith('.json')) continue;
          final scope = '$_prefix${p.basenameWithoutExtension(entity.path)}';
          seen.add(scope);
          try {
            await _publish(
                ledger, entity, _decode(await entity.readAsString()));
          } catch (_) {
            await ledger.markScopeFailed(
                kind: CoverOwnerKind.networkFavorite, scope: scope);
          }
        }
      }
    } catch (_) {
      complete = false;
      await ledger.markScopeFailed(
          kind: CoverOwnerKind.networkFavorite, scope: '${_prefix}directory');
    }
    if (complete) {
      for (final old in await ledger.recoveryStates()) {
        if (old.kind == CoverOwnerKind.networkFavorite &&
            old.scope.startsWith(_prefix) &&
            !seen.contains(old.scope)) {
          if (await ledger.hasOwnerScopeReferences(old.kind, old.scope)) {
            // 应用取消收藏会保存空清单；旧非空清单丢失不是远端取消证据。
            await ledger.markScopeFailed(kind: old.kind, scope: old.scope);
          } else {
            await ledger.replaceOwnerScope(
                kind: old.kind, scope: old.scope, references: []);
          }
        }
      }
    }
    if (enumerate) {
      await ledger.markOwnerKindEnumerated(CoverOwnerKind.networkFavorite,
          complete: complete);
    }
  });
}
