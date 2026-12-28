import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_attachments.dart';
import 'package:picakeep/foundation/ai/ai_capabilities.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/ai_tool.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/ai/tools/download_comic_tool.dart';
import 'package:picakeep/foundation/ai/tools/manage_favorites_tool.dart';
import 'package:picakeep/foundation/app.dart';

import 'support/cover_lifecycle_fixture.dart';

class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('Only neutral fake adapter IO is permitted');
}

/// A neutral actual POST adapter that commits to disk after acceptance. The
/// scheduler cannot undo this write; interruption must wait for its receipt.
class _MutationWire implements HttpClientAdapter {
  _MutationWire(this.file);
  final File file;
  final gate = Completer<void>();
  int submitted = 0, committed = 0;
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body,
      Future<void>? cancel) async {
    expect(options.method, 'POST');
    expect(options.uri.host, 'workflow.example.org');
    submitted++;
    await gate.future;
    committed++;
    await file.writeAsString(
        jsonEncode({'count': committed, 'body': options.data}),
        flush: true);
    return ResponseBody.fromString(
        jsonEncode({'committed': true, 'count': committed}), 200,
        headers: {
          Headers.contentTypeHeader: ['application/json']
        });
  }

  @override
  void close({bool force = false}) {}
}

class _MutationTool extends AiTool {
  _MutationTool(this.name, this.wire);
  @override
  final String name;
  final _MutationWire wire;
  @override
  String get description => 'Neutral durable scheduler fixture';
  @override
  Map<String, Object?> get parametersSchema => const {'type': 'object'};
  @override
  Future<AiToolResult> execute(Map<String, dynamic> args) => _write(args);
  @override
  Future<AiToolResult> executeWithContext(
          Map<String, dynamic> args, AiToolExecutionContext context) =>
      _write({...args, 'operation_id': context.operationId});
  Future<AiToolResult> _write(Map<String, dynamic> args) async {
    final dio = Dio()..httpClientAdapter = wire;
    final response = await dio.post<Map<String, dynamic>>(
        'https://workflow.example.org/mutate',
        data: args);
    return AiToolResult.success(
        response.data, 'Neutral durable mutation committed');
  }
}

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 300 && !ready(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 4));
  }
  expect(ready(), isTrue, reason: 'bounded async scheduler wait');
}

String _query(List<LlmMessage> messages) {
  final content =
      messages.lastWhere((message) => message.role == 'user').content!;
  final decoded = jsonDecode(content);
  return decoded['user_query'] as String;
}

void _paired(List<LlmMessage> messages) {
  final pending = <String>{};
  for (final message in messages) {
    if (message.toolCalls?.isNotEmpty ?? false) {
      expect(pending, isEmpty);
      pending.addAll(message.toolCalls!.map((call) => call.id));
    } else if (message.role == 'tool') {
      expect(pending.remove(message.toolCallId), isTrue);
    } else if (message.role == 'user') {
      expect(pending, isEmpty);
    }
  }
  expect(pending, isEmpty);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final settings = List<String>.of(appdata.settings);
  final priorHttp = HttpOverrides.current;
  late Directory root;
  final controllers = <AiConversationController>[];
  setUpAll(() {
    configureCoverLifecycleSqlite();
    root = Directory.systemTemp.createTempSync('ai_steering_workflow_');
    App.dataPath = root.path;
  });
  setUp(() {
    root.createSync(recursive: true);
    HttpOverrides.global = _Offline();
    appdata.settings[aiMaxToolRoundsSettingIndex] = '10';
    appdata.settings[aiModelSupportsVisionSettingIndex] = '1';
    appdata.settings[aiCapabilityManageFavoritesSettingIndex] = '1';
    appdata.settings[aiCapabilityDownloadComicSettingIndex] = '1';
    appdata.settings[aiAutoDownloadEnabledSettingIndex] = '0';
    appdata.settings[aiChineseReasoningSettingIndex] = '0';
    AiCapabilities.ensureRegistered();
  });
  tearDown(() async {
    AiConversationStore.afterConversationReadForTesting = null;
    for (final ctrl in controllers) {
      if (!ctrl.isDisposed) ctrl.dispose();
      await ctrl.settlePendingWrites();
    }
    controllers.clear();
    AiCapabilities.registry.register(const ManageFavoritesTool());
    AiCapabilities.registry.register(const DownloadComicTool());
    appdata.settings = List<String>.of(settings);
    HttpOverrides.global = priorHttp;
    await closeCoverLifecycleFixture();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  AiConversationController make(AiChatRequestForTesting chat,
      {String id = 'steering-workflow',
      Future<void> Function()? beforeToolSchemaLoad}) {
    final ctrl = AiConversationController.restoreForTesting({
      'id': id,
      'title': 'Neutral queue',
      'version': 2,
      'displayMessages': [],
      'history': [],
    },
        chatRequestForTesting: chat,
        beforeToolSchemaLoadForTesting: beforeToolSchemaLoad);
    controllers.add(ctrl);
    return ctrl;
  }

  test(
      'promoting an existing queue ID preserves its snapshot and waits a committed tool',
      () async {
    final wire = _MutationWire(File('${root.path}/promotion.json'));
    AiCapabilities.registry.register(_MutationTool('manage_favorites', wire));
    final requests = <List<LlmMessage>>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      if (requests.length == 1) {
        return const LlmResponse(toolCalls: [
          LlmToolCall(
              id: 'commit-once', name: 'manage_favorites', arguments: {}),
          LlmToolCall(
              id: 'not-started', name: 'manage_favorites', arguments: {}),
        ]);
      }
      return const LlmResponse(content: 'promotion complete');
    });
    final first = ctrl.send('original',
        availablePromptTags: const [], persistSelections: false);
    addTearDown(() async {
      if (!wire.gate.isCompleted) wire.gate.complete();
      await first;
    });
    await _until(() => wire.submitted == 1);
    for (final text in ['ordinary A', 'ordinary B']) {
      await ctrl.send(text,
          availablePromptTags: const [],
          persistSelections: false,
          queueIfBusy: true);
    }
    final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=');
    final ref = await persistAiToolImage(ctrl.conversationId!, bytes,
        isCurrent: () => true);
    const tags = [AiPromptTag(name: 'needle', prompt: 'promotion snapshot')];
    await ctrl.send('promoted third #needle',
        availablePromptTags: tags,
        selectedPromptTags: tags,
        allowedSearchSources: {'picacg'},
        resetSourceRestriction: false,
        persistSelections: false,
        attachmentPaths: [ref],
        queueIfBusy: true);
    final before = ctrl.queuedMessages.last;
    await ctrl.send('earlier steer',
        availablePromptTags: const [],
        persistSelections: false,
        steerIfBusy: true);
    expect(ctrl.steerQueuedMessage(before.pendingId), isTrue);
    expect(ctrl.steerQueuedMessage(before.pendingId), isFalse);
    expect(ctrl.steerQueuedMessage('absent'), isFalse);
    final promoted = ctrl.queuedMessages[1];
    expect(promoted.pendingId, before.pendingId);
    expect(promoted.text, before.text);
    expect(promoted.availablePromptTags, before.availablePromptTags);
    expect(promoted.selectedPromptTags, before.selectedPromptTags);
    expect(promoted.allowedSearchSources, before.allowedSearchSources);
    expect(promoted.resetSourceRestriction, before.resetSourceRestriction);
    expect(promoted.persistSelections, before.persistSelections);
    expect(promoted.localOnly, before.localOnly);
    expect(promoted.searchByImage, before.searchByImage);
    expect(promoted.attachmentPaths, before.attachmentPaths);
    expect(promoted.isSteer, isTrue);
    expect(ctrl.queuedCount, 4);
    expect(requests, hasLength(1));
    expect(wire.committed, 0);
    final record = ctrl.displayMessages.singleWhere((m) =>
        m.toolData is Map &&
        (m.toolData as Map)['queued_id'] == before.pendingId);
    expect(record.text, contains('等待安全引导'));
    await ctrl.saveForTesting();
    final saved =
        (await AiConversationStore.loadConversation(ctrl.conversationId!))!;
    expect(jsonEncode(saved), contains('等待安全引导'));
    expect(jsonEncode(saved), contains(before.pendingId));
    wire.gate.complete();
    await first;
    expect(requests.map(_query), [
      'original',
      'earlier steer',
      'promoted third',
      'ordinary A',
      'ordinary B'
    ]);
    expect(wire.submitted, 1);
    expect(wire.committed, 1);
    final user = requests[2].lastWhere((m) => m.role == 'user');
    expect(user.imagePaths, [ref]);
    expect(jsonDecode(user.content!)['turn_context']['online_sources'],
        ['picacg']);
    expect(user.content, contains('promotion snapshot'));
    _paired(requests.last);
    expect(
        ctrl.displayMessages.where(
            (m) => m.type == AiChatMessageType.user && m.text == before.text),
        hasLength(1));
    expect(ctrl.steerQueuedMessage(before.pendingId), isFalse);
  });

  test(
      'three queued messages remain unsent then run FIFO with immutable tags/source/attachment context',
      () async {
    final gate = Completer<void>();
    final requests = <List<LlmMessage>>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      if (requests.length == 1) await gate.future;
      return const LlmResponse(content: 'Neutral completion');
    });
    final first = ctrl.send('first',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => requests.length == 1);
    final tags = [
      const AiPromptTag(name: 'needle', prompt: 'snapshot instruction')
    ];
    final sources = {'picacg'};
    // A valid tiny PNG, persisted as the same owned ref format as the composer.
    final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=');
    final ref = await persistAiToolImage(ctrl.conversationId!, bytes,
        isCurrent: () => true);
    expect(
        await ctrl.send('second #needle',
            availablePromptTags: tags,
            selectedPromptTags: tags,
            allowedSearchSources: sources,
            persistSelections: false,
            attachmentPaths: [ref],
            queueIfBusy: true),
        isTrue);
    tags.clear();
    sources.clear();
    expect(
        await ctrl.send('third',
            availablePromptTags: const [],
            persistSelections: false,
            queueIfBusy: true),
        isTrue);
    expect(
        await ctrl.send('fourth',
            availablePromptTags: const [],
            persistSelections: false,
            queueIfBusy: true),
        isTrue);
    expect(ctrl.queuedCount, 3);
    expect(
        ctrl.displayMessages
            .where((message) => message.type == AiChatMessageType.user),
        hasLength(1));
    await ctrl.settlePendingWrites();
    final saved =
        (await AiConversationStore.loadConversation(ctrl.conversationId!))!;
    expect(
        (saved['displayMessages'] as List).where(
            (message) => message['toolData']?['queued_status'] == 'queued'),
        hasLength(3));
    expect(requests, hasLength(1));
    gate.complete();
    await first;
    expect(requests.map(_query), ['first', 'second', 'third', 'fourth']);
    final secondUser =
        requests[1].lastWhere((message) => message.role == 'user');
    expect(secondUser.imagePaths, [ref]);
    final context = jsonDecode(secondUser.content!)['turn_context'];
    expect(context['online_sources'], ['picacg']);
    expect(jsonEncode(context), contains('snapshot instruction'));
    expect(ctrl.queuedCount, 0);
    expect(
        ctrl.displayMessages
            .where((message) => message.type == AiChatMessageType.system),
        isEmpty);
  });

  test(
      'immediate steer cancels actual guarded stream, preserves emitted context, then runs before queued input',
      () async {
    late AiConversationController ctrl;
    final requests = <List<LlmMessage>>[];
    late void Function({String? reasoning, String? content}) sink;
    ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      if (requests.length == 1) {
        sink = ctrl.captureStreamSinkForTesting();
        sink(
            content: 'Actual emitted partial',
            reasoning: 'Actual emitted thinking');
        await ctrl.cancellationForTesting();
        sink(content: ' late cancelled delta');
        return const LlmResponse(content: 'late final must be ignored');
      }
      return const LlmResponse(content: 'Neutral completion');
    });
    final first = ctrl.send('original request',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => requests.length == 1);
    await ctrl.send('ordinary queued',
        availablePromptTags: const [],
        persistSelections: false,
        queueIfBusy: true);
    await ctrl.send('steer now',
        availablePromptTags: const [],
        persistSelections: false,
        steerIfBusy: true);
    await first;
    expect(requests.map(_query),
        ['original request', 'steer now', 'ordinary queued']);
    expect(
        requests[1].where((message) => message.role == 'assistant').any(
            (message) =>
                message.content?.contains('Actual emitted partial') == true),
        isTrue);
    expect(
        jsonEncode(requests.last.map((message) => message.toJson()).toList()),
        isNot(contains('late cancelled delta')));
    expect(
        jsonEncode(
            ctrl.displayMessages.map((message) => message.toJson()).toList()),
        isNot(contains('late final')));
    expect(ctrl.queuedCount, 0);
  });

  test(
      'steer during committed POST waits real receipt, skips unstarted mutation, pairs all IDs before new user',
      () async {
    final wire = _MutationWire(File('${root.path}/mutation.json'));
    AiCapabilities.registry.register(_MutationTool('manage_favorites', wire));
    final requests = <List<LlmMessage>>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      if (requests.length == 1) {
        return const LlmResponse(toolCalls: [
          LlmToolCall(
              id: 'started',
              name: 'manage_favorites',
              arguments: {'action': 'add', 'id': 'neutral-A'}),
          LlmToolCall(
              id: 'not-started',
              name: 'manage_favorites',
              arguments: {'action': 'add', 'id': 'neutral-B'}),
        ]);
      }
      return const LlmResponse(content: 'Neutral completion');
    });
    final first = ctrl.send('mutate then explain',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => wire.submitted == 1);
    await ctrl.send('steer after receipt',
        availablePromptTags: const [],
        persistSelections: false,
        steerIfBusy: true);
    expect(requests, hasLength(1));
    expect(wire.committed, 0);
    wire.gate.complete();
    await first;
    expect(wire.submitted, 1);
    expect(jsonDecode(await wire.file.readAsString())['count'], 1);
    _paired(requests.last);
    final results =
        requests.last.where((message) => message.role == 'tool').toList();
    expect(jsonDecode(results.first.content!)['data']['committed'], isTrue);
    expect(jsonDecode(results.last.content!)['ok'], isFalse);
    expect(_query(requests.last), 'steer after receipt');
  });

  test(
      'stop cancels accepted pending text visibly, clears unpublished attachments, does not send queued requests',
      () async {
    late AiConversationController ctrl;
    final requests = <List<LlmMessage>>[];
    ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      await ctrl.cancellationForTesting();
      return const LlmResponse(content: 'cancelled');
    });
    final first = ctrl.send('first',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => requests.isNotEmpty);
    final file =
        File('${aiAttachmentsRoot()}/${ctrl.conversationId}/queued.png');
    await file.parent.create(recursive: true);
    await file.writeAsBytes([1, 2, 3]);
    await ctrl.send('pending text to copy',
        availablePromptTags: const [],
        persistSelections: false,
        attachmentPaths: ['${ctrl.conversationId}/queued.png'],
        queueIfBusy: true);
    ctrl.stopGeneration();
    await first;
    await ctrl.settlePendingWrites();
    await _until(() => !file.existsSync());
    expect(requests, hasLength(1));
    expect(ctrl.queuedCount, 0);
    final pending = ctrl.displayMessages
        .singleWhere((message) => message.type == AiChatMessageType.system);
    expect((pending.toolData as Map)['queued_status'], 'cancelled');
    expect(pending.text, contains('pending text to copy'));
    final saved =
        (await AiConversationStore.loadConversation(ctrl.conversationId!))!;
    expect(jsonEncode(saved), contains('cancelled'));
  });

  test(
      'cold restore marks accepted queue not sent, cleans manifest files, repairs unknown tool pair without executing',
      () async {
    const id = 'cold-queue';
    const ref = '$id/queued.png';
    final file = File(resolveAiAttachmentPath(ref));
    await file.parent.create(recursive: true);
    await file.writeAsBytes([1, 2, 3]);
    await writeAiPendingAttachments(id, [ref]);
    final saved = AiConversationStore.serializeConversationForTesting(
        id: id,
        title: 'Cold pending',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
        displayMessages: [
          AiChatMessage(type: AiChatMessageType.system, text: '已排队', toolData: {
            'queued_id': 'pending-1',
            'queued_text': 'saved input to copy',
            'queued_status': 'queued'
          })
        ],
        history: [
          LlmMessage.assistant(toolCalls: const [
            LlmToolCall(
                id: 'unfinished', name: 'manage_favorites', arguments: {})
          ])
        ]);
    var requests = 0;
    final ctrl = AiConversationController.restoreForTesting(saved,
        chatRequestForTesting: (messages,
            {tools, conversationHash, turn, round}) async {
      requests++;
      return const LlmResponse(content: 'never');
    });
    controllers.add(ctrl);
    await _until(() => !file.existsSync());
    expect(requests, 0);
    expect(ctrl.queuedCount, 0);
    expect(ctrl.displayMessages.single.text, contains('未发送'));
    expect(ctrl.displayMessages.single.text, contains('saved input to copy'));
    _paired(ctrl.historyForTesting());
    expect(ctrl.historyForTesting().last.content, contains('实际结果未知'));
    await ctrl.saveForTesting();
    expect(jsonEncode(await AiConversationStore.loadConversation(id)),
        contains('not_sent'));
  });

  test(
      'steer during actual confirmed download commit preserves receipt and cancels remaining confirmations',
      () async {
    final wire = _MutationWire(File('${root.path}/download.json'));
    AiCapabilities.registry.register(_MutationTool('download_comic', wire));
    final requests = <List<LlmMessage>>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      if (requests.length == 1) {
        return const LlmResponse(toolCalls: [
          LlmToolCall(
              id: 'download-started',
              name: 'download_comic',
              arguments: {'source': 'picacg', 'id': 'A'}),
          LlmToolCall(
              id: 'download-waiting',
              name: 'download_comic',
              arguments: {'source': 'picacg', 'id': 'B'}),
        ]);
      }
      return const LlmResponse(content: 'Neutral completion');
    });
    await ctrl.send('download',
        availablePromptTags: const [], persistSelections: false);
    final confirmation = ctrl.confirmDownload(true);
    await _until(() => wire.submitted == 1);
    await ctrl.send('guide after commit',
        availablePromptTags: const [],
        persistSelections: false,
        steerIfBusy: true);
    expect(requests, hasLength(1));
    wire.gate.complete();
    await confirmation;
    expect(wire.committed, 1);
    expect(wire.submitted, 1);
    expect(_query(requests.last), 'guide after commit');
    _paired(requests.last);
    final results =
        requests.last.where((message) => message.role == 'tool').toList();
    expect(jsonDecode(results.first.content!)['data']['committed'], isTrue);
    expect(jsonDecode(results.last.content!)['ok'], isFalse);
  });

  test(
      'queued owner continues across another registry conversation and permanent removal settles all late writes',
      () async {
    final gate = Completer<void>();
    final queries = <String>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      queries.add(_query(messages));
      if (queries.length == 1) await gate.future;
      return const LlmResponse(content: 'Neutral completion');
    });
    AiConversationRegistry.instance.cacheForTesting(ctrl);
    final first = ctrl.send('owner first',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => queries.isNotEmpty);
    await ctrl.send('owner queued',
        availablePromptTags: const [],
        persistSelections: false,
        queueIfBusy: true);
    final other = await AiConversationRegistry.instance.getOrCreate(null);
    controllers.add(other);
    expect(ctrl.queuedCount, 1);
    gate.complete();
    await first;
    expect(queries, ['owner first', 'owner queued']);
    await AiConversationRegistry.instance.removeAndSettle(ctrl.conversationId!);
    await AiConversationStore.delete(ctrl.conversationId!);
    await ctrl.saveForTesting();
    expect(await AiConversationStore.loadConversation(ctrl.conversationId!),
        isNull);
    expect(other.isDisposed, isFalse);
    AiConversationRegistry.instance.remove(other.conversationId!);
  });

  test(
      'Chinese reasoning request affects only stable system prompt on next request and keeps model output verbatim',
      () async {
    final requests = <List<LlmMessage>>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      return const LlmResponse(
          content: 'Neutral completion',
          reasoningContent: 'English model reasoning remains unchanged');
    });
    await ctrl.send('first',
        availablePromptTags: const [], persistSelections: false);
    expect(requests.first.first.content, isNot(contains('思考中的自然语言及最终回复均使用中文')));
    appdata.settings[aiChineseReasoningSettingIndex] = '1';
    await ctrl.send('second',
        availablePromptTags: const [], persistSelections: false);
    final prompt = requests.last.first.content;
    // 06 S1：开关开启时追加的是明确中文请求串（不再用「尽量」的软措辞）。
    expect(prompt, contains(aiChineseReasoningPromptSuffix));
    expect(prompt, contains('思考中的自然语言及最终回复均使用中文'));
    expect(prompt, contains('保持事实、工具规则与参数不变'));
    expect(prompt, isNot(contains('请尽量用中文进行思考')));
    expect(ctrl.buildRequestMessagesForTesting().first.content, prompt);
    expect(ctrl.displayMessages.last.reasoningText,
        'English model reasoning remains unchanged');
    appdata.settings[aiChineseReasoningSettingIndex] = '0';
    expect(ctrl.buildRequestMessagesForTesting().first.content,
        requests.first.first.content);
    expect(ctrl.buildRequestMessagesForTesting().first.content,
        isNot(contains(aiChineseReasoningPromptSuffix)));
  });

  test(
      'clear invalidates old send and drain owners without clearing a newer active turn or its queue',
      () async {
    final oldGate = Completer<void>(), newGate = Completer<void>();
    final requests = <List<LlmMessage>>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      final ordinal = requests.length;
      if (ordinal == 1) await oldGate.future;
      if (ordinal == 2) await newGate.future;
      return const LlmResponse(content: 'Neutral completion');
    });
    final oldSend = ctrl.send('old owner request',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => requests.length == 1);
    final oldId = ctrl.conversationId!;
    await ctrl.send('old queued request',
        availablePromptTags: const [],
        persistSelections: false,
        queueIfBusy: true);
    ctrl.clear();
    final newSend = ctrl.send('new owner request',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => requests.length == 2);
    await ctrl.send('new queued request',
        availablePromptTags: const [],
        persistSelections: false,
        queueIfBusy: true);
    oldGate.complete();
    expect(await oldSend, isTrue);
    expect(ctrl.isLoading, isTrue);
    expect(ctrl.queuedCount, 1);
    expect(ctrl.queuedMessages.single.text, 'new queued request');
    expect(
        ctrl.displayMessages
            .where((message) => message.type == AiChatMessageType.assistant),
        isEmpty);
    newGate.complete();
    expect(await newSend, isTrue);
    expect(requests.map(_query),
        ['old owner request', 'new owner request', 'new queued request']);
    expect(
        ctrl.displayMessages
            .where((message) => message.type == AiChatMessageType.user)
            .map((message) => message.text),
        ['new owner request', 'new queued request']);
    final saved =
        (await AiConversationStore.loadConversation(ctrl.conversationId!))!;
    expect(jsonEncode(saved), isNot(contains('old owner request')));
    final oldSaved = await AiConversationStore.loadConversation(oldId);
    if (oldSaved != null) {
      expect(jsonEncode(oldSaved), isNot(contains('new owner request')));
    }
  });

  test(
      'clear rekeys real registry ownership and loading listener so old deletion cannot dispose new conversation',
      () async {
    final gate = Completer<void>();
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      await gate.future;
      return const LlmResponse(content: 'Neutral completion');
    }, id: 'registry-before-clear');
    final registry = AiConversationRegistry.instance;
    registry.cacheForTesting(ctrl);
    final oldId = ctrl.conversationId!;
    ctrl.clear();
    final newId = ctrl.conversationId!;
    expect(newId, isNot(oldId));
    expect(registry.containsForTesting(oldId), isFalse);
    expect(registry.hasLoadingListenerForTesting(oldId), isFalse);
    expect(registry.getOrCreate(newId), completion(same(ctrl)));
    expect(registry.hasLoadingListenerForTesting(newId), isTrue);
    await registry.removeAndSettle(oldId);
    expect(ctrl.isDisposed, isFalse);
    final sending = ctrl.send('new registered request',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => registry.loadingIds.contains(newId));
    expect(registry.loadingIds, isNot(contains(oldId)));
    await registry.removeAndSettle(newId);
    expect(ctrl.isDisposed, isTrue);
    expect(registry.loadingIds, isNot(contains(newId)));
    gate.complete();
    await sending;
    await AiConversationStore.delete(newId);
    await ctrl.saveForTesting();
    expect(await AiConversationStore.loadConversation(newId), isNull);
  });

  for (final steer in [false, true]) {
    test(
        '${steer ? 'steer' : 'stop'} during schema preparation never dispatches the old request',
        () async {
      final gate = Completer<void>();
      var preparations = 0;
      final requests = <List<LlmMessage>>[];
      final ctrl =
          make((messages, {tools, conversationHash, turn, round}) async {
        requests.add(List.of(messages));
        return const LlmResponse(content: 'Neutral completion');
      }, beforeToolSchemaLoad: () async {
        preparations++;
        if (preparations == 1) await gate.future;
      });
      final first = ctrl.send('old schema request',
          availablePromptTags: const [], persistSelections: false);
      await _until(() => preparations == 1);
      expect(requests, isEmpty);
      if (steer) {
        expect(
            await ctrl.send('guide after preparation',
                availablePromptTags: const [],
                persistSelections: false,
                steerIfBusy: true),
            isTrue);
      } else {
        ctrl.stopGeneration();
      }
      gate.complete();
      await first;
      expect(
          requests.map(_query), steer ? ['guide after preparation'] : isEmpty);
      expect(ctrl.isLoading, isFalse);
      expect(ctrl.queuedCount, 0);
      expect(
          ctrl.displayMessages
              .where((message) => message.type == AiChatMessageType.assistant)
              .length,
          steer ? 1 : 0);
      for (final request in requests) {
        _paired(request);
      }
    });
  }

  test(
      'permanent deletion invalidates a gated actual file read and settles before deleting its files',
      () async {
    const id = 'registry-delete-pending';
    final saved = make(
        (messages, {tools, conversationHash, turn, round}) async =>
            const LlmResponse(content: 'unused'),
        id: id);
    await saved.saveForTesting();
    saved.dispose();
    final gate = Completer<void>();
    var read = false;
    AiConversationStore.afterConversationReadForTesting = (loadedId) async {
      if (loadedId == id) {
        read = true;
        await gate.future;
      }
    };
    final registry = AiConversationRegistry.instance;
    final loading = registry.getOrCreate(id);
    await _until(() => read);
    final deletion = registry.removeAndSettle(id);
    final rejected = await registry.getOrCreate(id);
    expect(rejected.isDisposed, isTrue);
    expect(registry.containsForTesting(id), isFalse);
    gate.complete();
    final lateController = await loading;
    expect(lateController.isDisposed, isTrue);
    await deletion;
    await AiConversationStore.delete(id);
    await lateController.saveForTesting();
    expect(await AiConversationStore.loadConversation(id), isNull);
    expect(registry.containsForTesting(id), isFalse);
    expect(registry.hasLoadingListenerForTesting(id), isFalse);
    expect(registry.loadingIds, isNot(contains(id)));
  });

  test(
      'invalidated file read cannot remove a newer pending owner or split same-ID deduplication',
      () async {
    const id = 'registry-replaced-pending';
    final saved = make(
        (messages, {tools, conversationHash, turn, round}) async =>
            const LlmResponse(content: 'unused'),
        id: id);
    await saved.saveForTesting();
    saved.dispose();
    final gates = [Completer<void>(), Completer<void>()];
    var reads = 0;
    AiConversationStore.afterConversationReadForTesting = (loadedId) async {
      if (loadedId == id) {
        final ordinal = reads++;
        await gates[ordinal].future;
      }
    };
    final registry = AiConversationRegistry.instance;
    final old = registry.getOrCreate(id);
    await _until(() => reads == 1);
    registry.remove(id);
    final current = registry.getOrCreate(id);
    await _until(() => reads == 2);
    gates[0].complete();
    expect((await old).isDisposed, isTrue);
    final samePending = registry.getOrCreate(id);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(reads, 2);
    gates[1].complete();
    final owner = await current;
    expect(await samePending, same(owner));
    expect(owner.isDisposed, isFalse);
    expect(registry.containsForTesting(id), isTrue);
    expect(registry.hasLoadingListenerForTesting(id), isTrue);
    await registry.removeAndSettle(id);
    expect(owner.isDisposed, isTrue);
  });

  // 06 S1：中文请求串必须覆盖「工具子轮」，且不得改变工具 schema/参数。
  test(
      'Chinese reasoning suffix applies to every tool subround without changing tool schema or args',
      () async {
    final requests = <List<LlmMessage>>[];
    final toolSchemas = <List<Map<String, Object?>>?>[];
    final ctrl = make((messages, {tools, conversationHash, turn, round}) async {
      requests.add(List.of(messages));
      toolSchemas.add(tools);
      if (requests.length == 1) {
        return const LlmResponse(toolCalls: [
          LlmToolCall(id: 'display-1', name: 'display_result_list', arguments: {
            'items': [
              {'id': '422311', 'title': '中性条目', 'source': 'jm'}
            ]
          }),
        ]);
      }
      return const LlmResponse(content: '核实完成');
    });
    appdata.settings[aiChineseReasoningSettingIndex] = '1';
    appdata.settings[aiCapabilityDisplayResultListSettingIndex] = '1';
    addTearDown(() =>
        appdata.settings[aiCapabilityDisplayResultListSettingIndex] = '0');

    await ctrl.send('#解id 422311',
        availablePromptTags: aiDefaultPromptTags, persistSelections: false);

    expect(requests.length, 2, reason: '应经历一次工具调用与一次收尾请求');
    for (var i = 0; i < requests.length; i++) {
      expect(requests[i].first.role, 'system');
      expect(
          requests[i].first.content, contains(aiChineseReasoningPromptSuffix),
          reason: '第 ${i + 1} 次请求（含工具子轮）都必须带明确中文请求');
    }
    // 工具 schema 与参数逐字不变：中文请求串只加在 system 末尾。
    expect(toolSchemas.first, isNotNull);
    expect(toolSchemas[1], toolSchemas.first);
    final assistantCall = requests[1]
        .firstWhere((message) => message.toolCalls?.isNotEmpty ?? false)
        .toolCalls!
        .single;
    expect(assistantCall.name, 'display_result_list');
    expect((assistantCall.arguments['items'] as List).single['id'], '422311');
    // 标签只作为 turn_context 数据下发，不进 system 规则文本。
    final user = requests.first.lastWhere((message) => message.role == 'user');
    expect(user.content, contains('提取数字，可能会是jm/pixiv/nh的id'));
    expect(requests.first.first.content, isNot(contains('提取数字')));
  });
}
