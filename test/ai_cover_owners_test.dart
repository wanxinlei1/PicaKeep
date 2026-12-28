import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_cover_owners.dart';
import 'package:picakeep/foundation/ai/ai_download_queue.dart';
import 'package:picakeep/foundation/ai/ai_result_item.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/cover_identity.dart';
import 'package:picakeep/foundation/cover_lifecycle_store.dart';
import 'package:sqlite3/open.dart';

Map<String, dynamic> _item(String id, {String source = 'jm'}) => {
      'id': id,
      'title': '测试条目',
      'source': source,
      'coverUrl': 'https://example.invalid/secret-cover?token=private',
    };

Map<String, dynamic> _conversation(String id, List<Object?> messages,
        {Object? version = 2}) =>
    {
      if (version != null) 'version': version,
      'id': id,
      'displayMessages': messages,
      // 隐藏模型历史不是展示证据，即使有相同工具形状也不能登记。
      'history': [
        {
          'items': [_item('999')]
        },
      ],
    };

Map<String, dynamic> _card(List<Object?> items, {String type = 'resultList'}) =>
    {
      'type': type,
      'toolData': {'items': items},
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory workspace;
  final ledgers = <CoverLifecycleStore>[];

  setUpAll(() {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              p.join(Directory.current.path, 'windows', 'sqlite3.dll')));
    }
    workspace = Directory.systemTemp.createTempSync('ai_cover_owners_');
    App.dataPath = p.join(workspace.path, 'app');
    Directory(App.dataPath).createSync(recursive: true);
  });

  tearDown(() async {
    aiCoverOwnerAfterConversationReadForTesting = null;
    for (final ledger in ledgers) {
      await ledger.close();
    }
    ledgers.clear();
  });

  tearDownAll(() async {
    await (await CoverLifecycleStore.forCurrentRoot()).close();
    workspace.deleteSync(recursive: true);
  });

  Future<(String, CoverLifecycleStore)> fixture() async {
    final root = Directory(p.join(
        workspace.path, 'fixture-${DateTime.now().microsecondsSinceEpoch}'));
    await root.create();
    final ledger = await CoverLifecycleStore.open(root.path, sessionId: 'test');
    ledgers.add(ledger);
    return (root.path, ledger);
  }

  Future<void> writeConversation(String root, String id, Object raw) async {
    final directory = Directory(p.join(root, 'ai_conversations'));
    await directory.create(recursive: true);
    await File(p.join(directory.path, '$id.json'))
        .writeAsString(jsonEncode(raw));
  }

  Future<CoverOwnerRecovery> recovery(CoverLifecycleStore ledger,
          CoverOwnerKind kind, String scope) async =>
      (await ledger.recoveryStates())
          .singleWhere((entry) => entry.kind == kind && entry.scope == scope);

  test('恢复索引孤儿和旧版展示卡片，分别保留每张卡的位置，不扫描模型历史', () async {
    final (root, ledger) = await fixture();
    await writeConversation(
        root,
        'orphan',
        _conversation(
            'orphan',
            [
              _card([_item('123'), _item('123')]),
              _card([_item('456', source: 'pixiv')], type: 'toolResult'),
              {'type': 'assistant', 'text': '123'},
            ],
            version: null));
    // 索引为空仍须扫描实际文件。
    await File(p.join(root, 'ai_conversations_index.json')).writeAsString('[]');

    await restoreAiConversationCoverOwners(store: ledger, dataRoot: root);

    final jm = await ledger.inspect(CoverIdentity.fromSource('jm', '123')!);
    expect(jm!.references, hasLength(2));
    expect(jm.references.map((entry) => entry.ownerId).toSet(), hasLength(2));
    expect(jm.references.every((entry) => entry.scope == 'orphan'), isTrue);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('pixiv', '456')!))!
            .references,
        hasLength(1));
    expect(
        await ledger.inspect(CoverIdentity.fromSource('jm', '999')!), isNull);
    expect(
        (await recovery(ledger, CoverOwnerKind.aiConversation, 'orphan')).state,
        CoverRecoveryState.complete);
  });

  test('工具结果仅接管可展示漫画项，来源 envelope 可补全结果', () async {
    final (root, ledger) = await fixture();
    await writeConversation(
      root,
      'tool-data',
      _conversation('tool-data', [
        {
          'type': 'toolResult',
          'toolName': 'read_app_logs',
          'toolData': {
            'items': List.generate(
                10, (index) => {'title': '日志 $index', 'content': '详情'})
          },
        },
        {
          'type': 'toolResult',
          'toolName': 'get_download_status',
          'toolData': {
            'items': [
              {'title': '下载任务', 'taskId': 'task-123', 'progress': 80}
            ],
          },
        },
        {
          'type': 'toolResult',
          'toolName': 'query_local_library',
          'toolData': {
            'items': [
              {'title': '本地记录', 'entityId': 'local:jm:333'}
            ]
          },
        },
        {
          'type': 'toolResult',
          'toolName': 'search_online',
          'toolData': {
            'source': 'jm',
            'items': [
              {'id': '456', 'title': '原始搜索结果'}
            ]
          },
        },
        {
          'type': 'toolResult',
          'toolName': 'search_by_image',
          'toolData': {
            'items': [_item('987', source: 'pixiv')]
          },
        },
        {
          'type': 'resultList',
          'toolData': {
            'source': 'jm',
            'items': [
              {'id': '789', 'title': '展示结果'}
            ]
          },
        },
      ]),
    );

    await syncAiConversationCoverOwner('tool-data',
        store: ledger, dataRoot: root);

    final state =
        await recovery(ledger, CoverOwnerKind.aiConversation, 'tool-data');
    expect(state.state, CoverRecoveryState.complete);
    expect(state.unresolvedCount, 0);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '456')!))!
            .references,
        hasLength(1));
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '789')!))!
            .references,
        hasLength(1));
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('pixiv', '987')!))!
            .references,
        hasLength(1));
    expect(
        await ledger.inspect(CoverIdentity.fromSource('jm', '123')!), isNull);
    expect(
        await ledger.inspect(CoverIdentity.fromSource('jm', '333')!), isNull);
  });

  test('缺少明确来源的展示结果保持 partial 并保留旧关联', () async {
    final (root, ledger) = await fixture();
    await writeConversation(
      root,
      'missing-source',
      _conversation('missing-source', [
        _card([_item('111')]),
      ]),
    );
    await syncAiConversationCoverOwner('missing-source',
        store: ledger, dataRoot: root);
    await writeConversation(
      root,
      'missing-source',
      _conversation('missing-source', [
        _card([
          {'id': '222', 'title': '来源未知'},
          7,
        ]),
        {
          'type': 'toolResult',
          'toolName': 'search_online',
          'toolData': {
            'items': [
              {'id': '333', 'title': '工具结果来源未知'}
            ]
          },
        },
      ]),
    );
    await syncAiConversationCoverOwner('missing-source',
        store: ledger, dataRoot: root);

    final state =
        await recovery(ledger, CoverOwnerKind.aiConversation, 'missing-source');
    expect(state.state, CoverRecoveryState.partial);
    expect(state.unresolvedCount, 3);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        hasLength(1));
    expect(
        await ledger.inspect(CoverIdentity.fromSource('jm', '222')!), isNull);
    expect(
        await ledger.inspect(CoverIdentity.fromSource('jm', '333')!), isNull);
  });

  test('未知来源或损坏卡片记 partial 并保留旧引用，未知版本和坏 JSON 记 failed', () async {
    final (root, ledger) = await fixture();
    await writeConversation(
        root,
        'partial',
        _conversation('partial', [
          _card([_item('111')])
        ]));
    await syncAiConversationCoverOwner('partial',
        store: ledger, dataRoot: root);
    await writeConversation(
        root,
        'partial',
        _conversation('partial', [
          _card([_item('222'), _item('bad', source: 'unknown'), 7])
        ]));
    await syncAiConversationCoverOwner('partial',
        store: ledger, dataRoot: root);

    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        hasLength(1));
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '222')!))!
            .references,
        hasLength(1));
    final partial =
        await recovery(ledger, CoverOwnerKind.aiConversation, 'partial');
    expect(partial.state, CoverRecoveryState.partial);
    expect(partial.unresolvedCount, 2);
    await writeConversation(
        root, 'partial', _conversation('partial', [], version: 99));
    await syncAiConversationCoverOwner('partial',
        store: ledger, dataRoot: root);
    expect(
        (await recovery(ledger, CoverOwnerKind.aiConversation, 'partial'))
            .state,
        CoverRecoveryState.failed);
    await File(p.join(root, 'ai_conversations', 'partial.json'))
        .writeAsString('{');
    await syncAiConversationCoverOwner('partial',
        store: ledger, dataRoot: root);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        hasLength(1));
  });

  test('完整重存和确认删除只替换本会话，缺文件扫描不能推断已删除', () async {
    final (root, ledger) = await fixture();
    for (final id in ['a', 'b']) {
      await writeConversation(
          root,
          id,
          _conversation(id, [
            _card([_item('123')])
          ]));
    }
    await restoreAiConversationCoverOwners(store: ledger, dataRoot: root);
    await writeConversation(root, 'a', _conversation('a', []));
    await syncAiConversationCoverOwner('a', store: ledger, dataRoot: root);
    final identity = CoverIdentity.fromSource('jm', '123')!;
    expect((await ledger.inspect(identity))!.references.single.scope, 'b');
    await File(p.join(root, 'ai_conversations', 'b.json')).delete();
    await restoreAiConversationCoverOwners(store: ledger, dataRoot: root);
    expect((await ledger.inspect(identity))!.references, hasLength(1));
    await syncAiConversationCoverOwner('b',
        store: ledger, dataRoot: root, deleted: true);
    expect((await ledger.inspect(identity))!.references, isEmpty);
  });

  test('慢恢复之后的成功写入重新读当前文件，不让旧卡片成为最终引用', () async {
    final (root, ledger) = await fixture();
    await writeConversation(
        root,
        'race',
        _conversation('race', [
          _card([_item('111')])
        ]));
    final read = Completer<void>();
    final release = Completer<void>();
    aiCoverOwnerAfterConversationReadForTesting = (id) async {
      if (!read.isCompleted) {
        read.complete();
        await release.future;
      }
    };
    final restore =
        restoreAiConversationCoverOwners(store: ledger, dataRoot: root);
    await read.future;
    await writeConversation(
        root,
        'race',
        _conversation('race', [
          _card([_item('222')])
        ]));
    final saved =
        syncAiConversationCoverOwner('race', store: ledger, dataRoot: root);
    release.complete();
    await Future.wait([restore, saved]);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        isEmpty);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '222')!))!
            .references,
        hasLength(1));
  });

  test('慢恢复之后删除和新增会话的成功事件均不会被扫描覆盖或漏掉', () async {
    final (root, ledger) = await fixture();
    await writeConversation(
        root,
        'old',
        _conversation('old', [
          _card([_item('111')])
        ]));
    final read = Completer<void>();
    final release = Completer<void>();
    aiCoverOwnerAfterConversationReadForTesting = (id) async {
      if (!read.isCompleted) {
        read.complete();
        await release.future;
      }
    };
    final restore =
        restoreAiConversationCoverOwners(store: ledger, dataRoot: root);
    await read.future;
    await File(p.join(root, 'ai_conversations', 'old.json')).delete();
    await writeConversation(
        root,
        'new',
        _conversation('new', [
          _card([_item('222')])
        ]));
    final deleted = syncAiConversationCoverOwner('old',
        store: ledger, dataRoot: root, deleted: true);
    final saved =
        syncAiConversationCoverOwner('new', store: ledger, dataRoot: root);
    release.complete();
    await Future.wait([restore, deleted, saved]);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        isEmpty);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '222')!))!
            .references
            .single
            .scope,
        'new');
  });

  test('队列读取不完整或失败保留旧引用，完整空队列才解除', () async {
    final (root, ledger) = await fixture();
    final file = File(p.join(root, 'ai_download_queue.json'));
    await file.writeAsString(jsonEncode([_item('111')]));
    await syncAiDownloadQueueCoverOwners(store: ledger, dataRoot: root);
    await file.writeAsString(
        jsonEncode([_item('222'), _item('unknown', source: 'other')]));
    await syncAiDownloadQueueCoverOwners(store: ledger, dataRoot: root);
    expect(
        (await recovery(ledger, CoverOwnerKind.aiDownloadQueue,
                aiDownloadQueueCoverScope))
            .state,
        CoverRecoveryState.partial);
    await file.delete();
    await syncAiDownloadQueueCoverOwners(store: ledger, dataRoot: root);
    expect(
        (await recovery(ledger, CoverOwnerKind.aiDownloadQueue,
                aiDownloadQueueCoverScope))
            .state,
        CoverRecoveryState.failed);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        hasLength(1));
    await file.writeAsString('{');
    await syncAiDownloadQueueCoverOwners(store: ledger, dataRoot: root);
    expect(
        (await recovery(ledger, CoverOwnerKind.aiDownloadQueue,
                aiDownloadQueueCoverScope))
            .state,
        CoverRecoveryState.failed);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        hasLength(1));
    await file.writeAsString('[]');
    await syncAiDownloadQueueCoverOwners(store: ledger, dataRoot: root);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '111')!))!
            .references,
        isEmpty);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '222')!))!
            .references,
        isEmpty);
    final dbBytes =
        File(p.join(root, 'cover_lifecycle', 'ledger.db')).readAsBytesSync();
    expect(utf8.decode(dbBytes, allowMalformed: true),
        isNot(contains('secret-cover')));
    expect(utf8.decode(dbBytes, allowMalformed: true),
        isNot(contains('token=private')));
  });

  test('会话保存和删除业务入口同步 owner，存档失败保留关联', () async {
    const id = 'stored';
    await AiConversationStore.save(
        id: id,
        title: '测试会话',
        createdAt: DateTime.utc(2026),
        displayMessages: [
          AiChatMessage.resultList(items: [_item('555')])
        ],
        history: const []);
    final ledger = await CoverLifecycleStore.forCurrentRoot();
    final identity = CoverIdentity.fromSource('jm', '555')!;
    expect((await ledger.inspect(identity))!.references.single.scope, id);

    final file = File(p.join(App.dataPath, 'ai_conversations', '$id.json'));
    await file.delete();
    await Directory(file.path).create();
    await AiConversationStore.save(
        id: id,
        title: '保存失败',
        createdAt: DateTime.utc(2026),
        displayMessages: const [],
        history: const []);
    expect((await ledger.inspect(identity))!.references, hasLength(1));
    expect((await recovery(ledger, CoverOwnerKind.aiConversation, id)).state,
        CoverRecoveryState.failed);
    await Directory(file.path).delete();
    await AiConversationStore.delete(id);
    expect((await ledger.inspect(identity))!.references, isEmpty);
  });

  test('队列业务 load/save 同步 owner，失败写入不能解除已保存引用', () async {
    final queue = AiDownloadQueue.instance;
    final file = File(p.join(App.dataPath, 'ai_download_queue.json'));
    await file.writeAsString(jsonEncode([_item('777')]));
    await queue.load();
    final ledger = await CoverLifecycleStore.forCurrentRoot();
    final identity = CoverIdentity.fromSource('jm', '777')!;
    expect((await ledger.inspect(identity))!.references.single.kind,
        CoverOwnerKind.aiDownloadQueue);
    await file.delete();
    await Directory(file.path).create();
    await queue.clear();
    expect((await ledger.inspect(identity))!.references, hasLength(1));
    expect(
        (await recovery(ledger, CoverOwnerKind.aiDownloadQueue,
                aiDownloadQueueCoverScope))
            .state,
        CoverRecoveryState.failed);
    await Directory(file.path).delete();
    await queue.addItems([AiResultItem.fromJson(_item('888'))]);
    expect((await ledger.inspect(identity))!.references, isEmpty);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '888')!))!
            .references,
        hasLength(1));
  });

  test('超量淘汰成功后仅解除被淘汰会话的 owner', () async {
    const victim = 'prune-victim';
    await AiConversationStore.save(
        id: victim,
        title: '最老会话',
        createdAt: DateTime.utc(2000),
        displayMessages: [
          AiChatMessage.resultList(items: [_item('333')])
        ],
        history: const []);
    final ledger = await CoverLifecycleStore.forCurrentRoot();
    final metas = await AiConversationStore.loadIndex();
    while (metas.length < 50) {
      metas.add(AiConversationMeta(
          id: 'fake-${metas.length}',
          title: '元数据',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026)));
    }
    await File(p.join(App.dataPath, 'ai_conversations_index.json'))
        .writeAsString(jsonEncode(metas.map((meta) => meta.toJson()).toList()));
    await AiConversationStore.save(
        id: 'newest',
        title: '新会话',
        createdAt: DateTime.utc(2026, 2),
        displayMessages: [
          AiChatMessage.resultList(items: [_item('444')])
        ],
        history: const []);
    expect(
        await File(p.join(App.dataPath, 'ai_conversations', '$victim.json'))
            .exists(),
        isFalse);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '333')!))!
            .references,
        isEmpty);
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '444')!))!
            .references
            .single
            .scope,
        'newest');
  });

  test('显式读取根与注入账本必须配对且一致', () async {
    final (root, ledger) = await fixture();
    expect(() => restoreAiConversationCoverOwners(dataRoot: root),
        throwsArgumentError);
    expect(() => restoreAiConversationCoverOwners(store: ledger),
        throwsArgumentError);
    expect(
        () => restoreAiConversationCoverOwners(
            store: ledger, dataRoot: p.join(root, 'other')),
        throwsArgumentError);
  });

  test('调用方 Zone 停止处理微任务后，后续 AI owner 对账仍可完成', () async {
    final (root, ledger) = await fixture();
    await writeConversation(
        root,
        'zone',
        _conversation('zone', [
          _card([_item('321')])
        ]));
    final discarded = <void Function()>[];
    Zone.current
        .fork(
            specification: ZoneSpecification(
                scheduleMicrotask: (self, parent, zone, callback) =>
                    discarded.add(callback)))
        .run(() {
      unawaited(
          syncAiConversationCoverOwner('zone', store: ledger, dataRoot: root));
    });
    await syncAiConversationCoverOwner('zone', store: ledger, dataRoot: root)
        .timeout(const Duration(seconds: 2));
    expect(
        (await ledger.inspect(CoverIdentity.fromSource('jm', '321')!))!
            .references,
        hasLength(1));
  });

  test('AI owner 对账失败返回调用方 errorZone，队列不会留下未捕获错误', () async {
    final (root, ledger) = await fixture();
    await writeConversation(root, 'closed', _conversation('closed', []));
    await ledger.close();
    ledgers.remove(ledger);
    final completed = Completer<void>();
    final uncaught = <Object>[];
    Object? received;
    runZonedGuarded(() {
      unawaited(
          syncAiConversationCoverOwner('closed', store: ledger, dataRoot: root)
              .then((_) => completed.complete(), onError: (Object error) {
        received = error;
        completed.complete();
      }));
    }, (error, stack) => uncaught.add(error));
    await completed.future.timeout(const Duration(seconds: 2));
    expect(received, isA<StateError>());
    expect(uncaught, isEmpty);
  });

  test('账本不可写时保存和多个淘汰继续完成，旧引用留待以后恢复', () async {
    const victims = ['fault-victim-a', 'fault-victim-b'];
    await File(p.join(App.dataPath, 'ai_conversations_index.json'))
        .writeAsString('[]');
    for (var index = 0; index < victims.length; index++) {
      await AiConversationStore.save(
          id: victims[index],
          title: '待淘汰',
          createdAt: DateTime.utc(1990 + index),
          displayMessages: [
            AiChatMessage.resultList(items: [_item('${601 + index}')])
          ],
          history: const []);
    }
    final ledger = await CoverLifecycleStore.forCurrentRoot();
    await ledger.close();
    final directory = Directory(p.join(App.dataPath, 'cover_lifecycle'));
    final backupPath = '${directory.path}_saved';
    await directory.rename(backupPath);
    await File(directory.path).writeAsString('blocked');
    try {
      final metas = victims
          .map((id) => AiConversationMeta(
              id: id,
              title: id,
              createdAt: DateTime.utc(1990),
              updatedAt: DateTime.utc(2026)))
          .toList();
      for (var index = 0; index < 49; index++) {
        metas.add(AiConversationMeta(
            id: 'fault-filler-$index',
            title: '元数据',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026)));
      }
      await File(p.join(App.dataPath, 'ai_conversations_index.json'))
          .writeAsString(
              jsonEncode(metas.map((meta) => meta.toJson()).toList()));
      await AiConversationStore.save(
          id: 'fault-new',
          title: '成功存档',
          createdAt: DateTime.utc(2026, 2),
          displayMessages: [
            AiChatMessage.resultList(items: [_item('603')])
          ],
          history: const []);
      expect(
          await AiConversationStore.loadConversation('fault-new'), isNotNull);
      expect(await AiConversationStore.loadIndex(), hasLength(50));
      for (final id in victims) {
        expect(
            await File(p.join(App.dataPath, 'ai_conversations', '$id.json'))
                .exists(),
            isFalse);
      }
    } finally {
      await File(directory.path).delete();
      await Directory(backupPath).rename(directory.path);
    }
    final reopened = await CoverLifecycleStore.forCurrentRoot();
    expect(
        (await reopened.inspect(CoverIdentity.fromSource('jm', '601')!))!
            .references,
        isNotEmpty);
    expect(
        (await reopened.inspect(CoverIdentity.fromSource('jm', '602')!))!
            .references,
        isNotEmpty);
  });
}
