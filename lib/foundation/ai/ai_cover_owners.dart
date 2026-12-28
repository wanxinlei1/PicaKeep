import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../app.dart';
import '../cover_identity.dart';
import '../cover_lifecycle_store.dart';
import '../log.dart';
import 'ai_result_item.dart';
import 'ai_sources.dart';

const aiDownloadQueueCoverScope = 'queue';
const _conversationDirectory = 'ai_conversations';
final _ownerTails = <String, Future<void>>{};

@visibleForTesting
Future<void> Function(String id)? aiCoverOwnerAfterConversationReadForTesting;

/// 同一根的扫描与写入后对账按调用顺序完成。业务仍按原方式存档；
/// 这里只重新读取当前文件，不用慢扫描取得的旧快照覆盖后续成功的存档。
Future<void> _serial(String root, Future<void> Function() action) {
  final completed = Completer<void>();
  // 队列不能依附已经销毁的页面/FakeAsync Zone；错误仍通过调用方的
  // Completer 返回，不能让错误 Future 直接跨不同 errorZone。
  Zone.root.run(() {
    final previous = _ownerTails[root] ?? Future<void>.value();
    final operation = previous.then((_) async {
      try {
        await action();
        completed.complete();
      } catch (error, stack) {
        completed.completeError(error, stack);
      }
    });
    _ownerTails[root] = operation;
    unawaited(operation.then((_) {
      if (identical(_ownerTails[root], operation)) _ownerTails.remove(root);
    }));
  });
  return completed.future;
}

String _root(String? dataRoot, CoverLifecycleStore? store) {
  if ((dataRoot == null) != (store == null)) {
    throw ArgumentError('显式封面根与账本必须一起提供');
  }
  final root = p.normalize(p.absolute(dataRoot ?? App.dataPath));
  if (store != null && !p.equals(root, store.dataRoot)) {
    throw ArgumentError('封面读取根与账本根不一致');
  }
  return root;
}

Future<CoverLifecycleStore> _store(CoverLifecycleStore? store) async =>
    store ?? await CoverLifecycleStore.forCurrentRoot();

class _References {
  final values = <CoverReference>[];
  int unresolved = 0;

  void addItem(Object? raw, String ownerId, {String? source}) {
    if (raw is! Map<String, dynamic>) {
      unresolved++;
      return;
    }
    final normalizedSource = normalizeAiSource(source);
    final itemJson = Map<String, dynamic>.from(raw);
    final itemSource = normalizeAiSource(itemJson['source']);
    if (itemSource == null &&
        (itemJson['source'] == null ||
            itemJson['source'].toString().trim().isEmpty) &&
        normalizedSource != null) {
      itemJson['source'] = normalizedSource;
    }
    final item = AiResultItem.fromJson(itemJson);
    final identity = CoverIdentity.fromSource(item.source, item.id);
    if (identity == null) {
      unresolved++;
      return;
    }
    values.add(CoverReference(identity: identity, ownerId: ownerId));
  }
}

_References _conversationReferences(Object? raw, String id) {
  if (raw is! Map<String, dynamic>) {
    throw const FormatException('会话根不是对象');
  }
  final version =
      raw['version'] == null ? 1 : int.tryParse(raw['version'].toString());
  if (version != 1 && version != 2) {
    throw const FormatException('未知会话版本');
  }
  if ((raw['id'] != null && raw['id'] != id) ||
      (version == 2 && raw['id'] is! String)) {
    throw const FormatException('会话身份不一致');
  }
  final messages = raw['displayMessages'];
  if (messages is! List) {
    throw const FormatException('会话展示记录不是列表');
  }
  final result = _References();
  const knownTypes = {
    'user',
    'assistant',
    'toolCall',
    'toolResult',
    'resultList',
    'error',
    'system',
  };
  for (var messageIndex = 0; messageIndex < messages.length; messageIndex++) {
    final message = messages[messageIndex];
    if (message is! Map || !knownTypes.contains(message['type'])) {
      result.unresolved++;
      continue;
    }
    final type = message['type'];
    if (type != 'resultList' && type != 'toolResult') continue;
    final data = message['toolData'];
    final report = AiResultItem.decodeToolData(data);
    if (report.topLevelIssue != null) {
      if (type == 'resultList') result.unresolved++;
      continue;
    }
    // 两种消息都允许查看解码后的条目；工具数据中的非漫画行不构成封面证据。
    if (type == 'resultList') result.unresolved += report.issues.length;
    final items = (data as Map)['items'] as List;
    final source = normalizeAiSource(data['source']);
    for (var itemIndex = 0; itemIndex < items.length; itemIndex++) {
      final itemReport = AiResultItem.decodeToolData({
        'items': [items[itemIndex]],
      });
      if (itemReport.items.isEmpty) continue;
      final decodedItem = itemReport.items.single;
      // 仅标题或仅 ID 的行可能是任务、日志或本地元数据，不能推断为漫画。
      if (decodedItem.id.trim().isEmpty || decodedItem.title.trim().isEmpty) {
        continue;
      }
      final rawItem = items[itemIndex];
      final rawSource = rawItem is Map ? rawItem['source'] : null;
      final sourceMissing =
          rawSource == null || rawSource.toString().trim().isEmpty;
      result.addItem(
        decodedItem.toJson(),
        jsonEncode(['message', messageIndex, 'item', itemIndex]),
        source: sourceMissing ? source : null,
      );
    }
  }
  return result;
}

Future<void> _readConversation(
    CoverLifecycleStore store, String root, String id,
    {bool missingIsDeleted = false, File? sourceFile}) async {
  try {
    final file =
        sourceFile ?? File(p.join(root, _conversationDirectory, '$id.json'));
    if (missingIsDeleted &&
        await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.notFound) {
      await store.replaceOwnerScope(
          kind: CoverOwnerKind.aiConversation, scope: id, references: const []);
      return;
    }
    final raw = jsonDecode(await file.readAsString());
    await aiCoverOwnerAfterConversationReadForTesting?.call(id);
    final references = _conversationReferences(raw, id);
    await store.replaceOwnerScope(
      kind: CoverOwnerKind.aiConversation,
      scope: id,
      references: references.values,
      unresolvedCount: references.unresolved,
    );
  } catch (_) {
    // 读取失败不能当成空会话，保留最后一次已知关联。
    await store.markScopeFailed(kind: CoverOwnerKind.aiConversation, scope: id);
  }
}

/// 恢复所有实际会话文件，包含未出现在索引中的文件。
/// 只读展示卡片；模型历史中的工具参数和文本不构成封面关联证据。
/// 扫描未见的旧 scope 保持未知，不根据文件枚举推断用户已删除它。
Future<void> restoreAiConversationCoverOwners({
  CoverLifecycleStore? store,
  String? dataRoot,
}) {
  final root = _root(dataRoot, store);
  return _serial(root, () async {
    final ledger = await _store(store);
    final directory = Directory(p.join(root, _conversationDirectory));
    try {
      if (await FileSystemEntity.type(directory.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return;
      }
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is! File ||
            p.extension(entry.path).toLowerCase() != '.json') {
          continue;
        }
        await _readConversation(
            ledger, root, p.basenameWithoutExtension(entry.path),
            sourceFile: entry);
      }
    } catch (_) {
      await ledger.markScopeFailed(
          kind: CoverOwnerKind.aiConversation, scope: '*');
    }
  });
}

/// 存档、删除或淘汰完成后校对这一会话。只有确认文件已不存在才清空 scope。
Future<void> syncAiConversationCoverOwner(
  String id, {
  CoverLifecycleStore? store,
  String? dataRoot,
  bool deleted = false,
}) {
  if (id.isEmpty ||
      RegExp(r'[\\/\x00-\x1f\x7f]').hasMatch(id) ||
      id == '.' ||
      id == '..') {
    throw ArgumentError('会话封面关联需要有效会话 ID');
  }
  final root = _root(dataRoot, store);
  return _serial(root, () async {
    final ledger = await _store(store);
    await _readConversation(ledger, root, id, missingIsDeleted: deleted);
  });
}

/// 业务存档失败仅标记恢复失败，不撤销已知引用。
Future<void> markAiConversationCoverOwnerFailed(String id) async {
  try {
    final root = _root(null, null);
    await _serial(root, () async {
      final ledger = await _store(null);
      await ledger.markScopeFailed(
          kind: CoverOwnerKind.aiConversation, scope: id);
    });
  } catch (_) {
    LogManager.addLog(LogLevel.warning, 'CoverOwners', 'AI 会话封面关联标记失败');
  }
}

/// 业务存储已成功时，账本故障只记日志，不反过来中断存档或批量淘汰。
Future<void> syncAiConversationCoverOwnerAfterStorageChange(String id,
    {bool deleted = false}) async {
  try {
    await syncAiConversationCoverOwner(id, deleted: deleted);
  } catch (_) {
    LogManager.addLog(LogLevel.warning, 'CoverOwners', 'AI 会话封面关联同步失败');
  }
}

/// 队列成功读取或写入后，从同一份已保存快照恢复作品关联。
/// 无法识别的条目保留旧关联并记 partial，不保存封面 URL 或鉴权信息。
Future<void> syncAiDownloadQueueCoverOwners({
  CoverLifecycleStore? store,
  String? dataRoot,
}) {
  final root = _root(dataRoot, store);
  return _serial(root, () async {
    final ledger = await _store(store);
    Object? raw;
    try {
      final file = File(p.join(root, 'ai_download_queue.json'));
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        final previouslyKnown = await ledger.hasOwnerScopeReferences(
            CoverOwnerKind.aiDownloadQueue, aiDownloadQueueCoverScope);
        if (!previouslyKnown) {
          await ledger.replaceOwnerScope(
              kind: CoverOwnerKind.aiDownloadQueue,
              scope: aiDownloadQueueCoverScope,
              references: const []);
          return;
        }
        // 文件丢失不证明用户清空了持久队列；只有成功写入的 [] 能解除引用。
        await ledger.markScopeFailed(
            kind: CoverOwnerKind.aiDownloadQueue,
            scope: aiDownloadQueueCoverScope);
        return;
      }
      raw = jsonDecode(await file.readAsString());
    } catch (_) {
      await ledger.markScopeFailed(
          kind: CoverOwnerKind.aiDownloadQueue,
          scope: aiDownloadQueueCoverScope);
      return;
    }
    if (raw is! List) {
      await ledger.markScopeFailed(
          kind: CoverOwnerKind.aiDownloadQueue,
          scope: aiDownloadQueueCoverScope);
      return;
    }
    final references = _References();
    for (var index = 0; index < raw.length; index++) {
      references.addItem(raw[index], jsonEncode(['item', index]));
    }
    await ledger.replaceOwnerScope(
      kind: CoverOwnerKind.aiDownloadQueue,
      scope: aiDownloadQueueCoverScope,
      references: references.values,
      unresolvedCount: references.unresolved,
    );
  });
}

/// 队列存储失败不撤销已保存关联。
Future<void> markAiDownloadQueueCoverOwnersFailed() async {
  try {
    final root = _root(null, null);
    await _serial(root, () async {
      final ledger = await _store(null);
      await ledger.markScopeFailed(
          kind: CoverOwnerKind.aiDownloadQueue,
          scope: aiDownloadQueueCoverScope);
    });
  } catch (_) {
    LogManager.addLog(LogLevel.warning, 'CoverOwners', 'AI 队列封面关联标记失败');
  }
}

/// 队列业务不因账本同步失败而改变原有存储结果。
Future<void> syncAiDownloadQueueCoverOwnersAfterStorageChange() async {
  try {
    await syncAiDownloadQueueCoverOwners();
  } catch (_) {
    LogManager.addLog(LogLevel.warning, 'CoverOwners', 'AI 队列封面关联同步失败');
  }
}
