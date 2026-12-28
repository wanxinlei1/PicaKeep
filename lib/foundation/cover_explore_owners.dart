import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/network/base_comic_codec.dart';

import 'app.dart';
import 'cover_identity.dart';
import 'cover_lifecycle_store.dart';
import 'log.dart';

const _explorePrefix = 'explore:';
final _exploreTails = <String, Future<void>>{};

String _scope(String path) {
  var value = p.normalize(p.absolute(path));
  if (Platform.isWindows) value = value.toLowerCase();
  return '$_explorePrefix${sha256.convert(utf8.encode(value))}';
}

/// 严格读取全部物理快照；版本旧但可识别的作品仍作为保留证据。
/// 快照损坏、目录不可枚举和未知条目不会被当成业务删除。
Future<void> synchronizeExploreCoverOwners(
    {String? directory, CoverLifecycleStore? store, bool enumerate = false}) {
  final path = p.normalize(
      p.absolute(directory ?? p.join(App.dataPath, 'explore_snapshots')));
  final result = Completer<void>();
  Zone.root.run(() {
    final previous = _exploreTails[path] ?? Future<void>.value();
    final operation = previous.then((_) async {
      try {
        final ledger = store ?? await CoverLifecycleStore.forCurrentRoot();
        await _synchronize(ledger, path, enumerate);
        result.complete();
      } catch (error, stack) {
        LogManager.addLog(LogLevel.warning, 'CoverExplore',
            '探索封面关联同步未完成，保留已有记录：${error.runtimeType}');
        result.completeError(error, stack);
      }
    });
    _exploreTails[path] = operation;
    unawaited(operation.then((_) {
      if (identical(_exploreTails[path], operation)) _exploreTails.remove(path);
    }));
  });
  return result.future;
}

Future<void> _synchronize(
    CoverLifecycleStore store, String path, bool enumerate) async {
  const kinds = [
    CoverOwnerKind.comicExplore,
    CoverOwnerKind.illustrationExplore
  ];
  final seen = <(CoverOwnerKind, String)>{};
  var complete = true;
  try {
    final directory = Directory(path);
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.directory) {
      throw FileSystemException('探索快照根目录类型未核实', path);
    }
    if (type == FileSystemEntityType.directory) {
      await for (final entity
          in directory.list(recursive: true, followLinks: false)) {
        if (entity is Link) {
          throw FileSystemException('探索快照包含未核实链接', entity.path);
        }
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        final source = p.basename(p.dirname(entity.path));
        final kind = source == 'pixiv'
            ? CoverOwnerKind.illustrationExplore
            : CoverOwnerKind.comicExplore;
        final scope = _scope(entity.path);
        seen.add((kind, scope));
        try {
          final raw = jsonDecode(await entity.readAsString());
          if (raw is! Map ||
              !const [1, 2].contains(raw['version']) ||
              raw['items'] is! List) {
            throw const FormatException('探索快照版本或条目无效');
          }
          final references = <CoverReference>[];
          var unresolved = 0;
          final installation = raw['sourceInstallationId'];
          for (final item in raw['items'] as List) {
            try {
              if (item is! Map<String, dynamic> || item['kind'] is! String) {
                throw const FormatException('探索快照条目无效');
              }
              final itemKind = item['kind'] as String;
              final expectedKind = source == 'ehentai' ? 'eh' : source;
              if (itemKind != expectedKind && itemKind != 'declarative') {
                throw const FormatException('快照来源和条目类型不一致');
              }
              if (itemKind == 'declarative' && item['sourceKey'] != source) {
                throw const FormatException('声明式快照来源不一致');
              }
              final comic = baseComicFromJson(itemKind, item);
              if (itemKind == 'declarative' && installation is! String) {
                throw const FormatException('旧声明式快照缺少安装实例');
              }
              final identity = CoverIdentity.fromSource(source, comic.id,
                  installationId: installation is String ? installation : null);
              if (identity == null) throw const FormatException('探索作品身份未知');
              references.add(
                  CoverReference(identity: identity, ownerId: identity.key));
            } catch (_) {
              unresolved++;
            }
          }
          await store.replaceOwnerScope(
              kind: kind,
              scope: scope,
              references: references,
              unresolvedCount: unresolved);
        } catch (_) {
          await store.markScopeFailed(kind: kind, scope: scope);
        }
      }
    }
  } catch (_) {
    complete = false;
    // 即使由普通保存/清理触发扫描，也不能沿用之前已完成的恢复状态。
    for (final kind in kinds) {
      await store.markScopeFailed(kind: kind, scope: _scope(path));
    }
  }
  if (complete) {
    for (final old in await store.recoveryStates()) {
      if (kinds.contains(old.kind) &&
          old.scope.startsWith(_explorePrefix) &&
          !seen.contains((old.kind, old.scope))) {
        await store.replaceOwnerScope(
            kind: old.kind, scope: old.scope, references: []);
      }
    }
  }
  if (enumerate) {
    for (final kind in kinds) {
      await store.markOwnerKindEnumerated(kind, complete: complete);
    }
  }
}
