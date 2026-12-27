// Real GetComicDetailTool -> API parsing -> bounded loader -> controller ->
// persisted attachment -> LlmMessage.toRequestJson. No model/site is contacted.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/built_in/picacg.dart' as builtin;
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_attachments.dart';
import 'package:picakeep/foundation/ai/ai_capabilities.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/ai/tools/get_comic_detail_tool.dart';
import 'package:picakeep/foundation/ai_cover_loader.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/log_file_service.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';
import 'package:picakeep/foundation/online_detail_info.dart';

import 'support/cover_lifecycle_fixture.dart';
import 'package:picakeep/network/picacg_network/picacg_network.dart';
import 'package:picakeep/pages/ai/ai_chat_page.dart';

class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw StateError('No real HTTP is allowed in this cover fixture');
}

class _DetailWire implements HttpClientAdapter {
  final calls = <RequestOptions>[];
  Completer<void>? detailGate;
  String? gatedId;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls.add(options);
    final parts = options.uri.pathSegments;
    expect(options.uri.host, 'picaapi.picacomic.com');
    expect(parts.first, 'comics');
    final id = parts[1];
    final Object data;
    if (parts.length == 2) {
      if (gatedId == null || gatedId == id) await detailGate?.future;
      data = {
        'comic': {
          '_id': id,
          'title': 'Neutral cover $id',
          'author': 'Neutral author',
          'description': 'Text detail survives missing image',
          'thumb': {
            'fileServer': 'https://covers.example.org',
            'path': '$id.png'
          },
          'tags': ['neutral'],
          'epsCount': 1,
          'pagesCount': 1,
        }
      };
    } else if (parts.last == 'eps') {
      data = {
        'eps': {
          'pages': 1,
          'docs': [
            {'title': 'Neutral chapter'}
          ]
        }
      };
    } else if (parts.last == 'recommendation') {
      data = {'comics': []};
    } else {
      throw StateError('Unexpected fixture API ${options.uri}');
    }
    return ResponseBody.fromString(jsonEncode({'code': 200, 'data': data}), 200,
        headers: {
          Headers.contentTypeHeader: ['application/json']
        });
  }

  @override
  void close({bool force = false}) {}
}

class _ModelWire implements HttpClientAdapter {
  final bodies = <Map<String, dynamic>>[];
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body,
      Future<void>? cancel) async {
    expect(options.uri.host, 'model.example.org');
    final request = Map<String, dynamic>.from(options.data as Map);
    bodies.add(request);
    final delta = bodies.length == 1
        ? {
            'tool_calls': [
              {'index': 0, ..._detail('A').toJson()}
            ]
          }
        : {'content': 'Neutral wire completion'};
    return ResponseBody.fromString(
        'data: ${jsonEncode({
              'choices': [
                {'index': 0, 'delta': delta}
              ]
            })}\n\ndata: [DONE]\n\n',
        200,
        headers: {
          Headers.contentTypeHeader: ['text/event-stream']
        });
  }

  @override
  void close({bool force = false}) {}
}

Future<Uint8List> _png(Color color) async {
  final recorder = ui.PictureRecorder();
  Canvas(recorder)
      .drawRect(const Rect.fromLTWH(0, 0, 12, 18), Paint()..color = color);
  final picture = recorder.endRecording();
  final image = await picture.toImage(12, 18);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

LlmToolCall _detail(String id, {bool cover = true, String source = 'picacg'}) =>
    LlmToolCall(id: 'detail-$id', name: 'get_comic_detail', arguments: {
      'source': source,
      'id': id,
      if (cover) 'include_cover': true
    });

Map<String, dynamic> _detailResult(List<LlmMessage> messages, [String? id]) {
  final message = messages.lastWhere((message) =>
      message.role == 'tool' &&
      message.name == 'get_comic_detail' &&
      (id == null || message.toolCallId == 'detail-$id'));
  return Map<String, dynamic>.from(jsonDecode(message.content!) as Map);
}

void _pairedBeforeImages(List<LlmMessage> history) {
  final awaiting = <String>{};
  for (final message in history) {
    if (message.toolCalls != null) {
      expect(awaiting, isEmpty);
      awaiting.addAll(message.toolCalls!.map((call) => call.id));
    } else if (message.role == 'tool') {
      expect(awaiting.remove(message.toolCallId), isTrue);
    } else if (message.role == 'user') {
      expect(awaiting, isEmpty,
          reason: 'Image user messages follow all tool responses');
    }
  }
  expect(awaiting, isEmpty);
}

Future<void> _decodableImage(
    Map<String, dynamic> request, Color expected) async {
  final parts = request['content'] as List;
  final image = parts.singleWhere((part) => part['type'] == 'image_url');
  final url = image['image_url']['url'] as String;
  expect(url, startsWith('data:image/png;base64,'));
  final bytes = base64Decode(url.split(',').last);
  expect(bytes.length, lessThanOrEqualTo(aiAttachmentMaxBytes));
  final codec = await ui.instantiateImageCodec(bytes);
  final frame = await codec.getNextFrame();
  expect(frame.image.width, 12);
  expect(frame.image.height, 18);
  final pixels =
      (await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba))!
          .buffer
          .asUint8List();
  expect(pixels.take(4), [
    (expected.r * 255).round(),
    (expected.g * 255).round(),
    (expected.b * 255).round(),
    255
  ]);
  frame.image.dispose();
  codec.dispose();
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 250 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 4));
  }
  expect(condition(), isTrue, reason: 'bounded asynchronous fixture wait');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final savedSettings = List<String>.of(appdata.settings);
  final savedSources = List<ComicSource>.of(ComicSource.sources);
  final savedData = Map<String, dynamic>.of(builtin.picacg.data);
  final savedHttp = HttpOverrides.current;
  final savedRecording = LogManager.recordingEnabled;
  late Directory root;
  late _DetailWire wire;
  late Uint8List red, blue;
  var coverReads = 0;
  final controllers = <AiConversationController>[];
  final captured = <List<LlmMessage>>[];
  final serialized = <List<Map<String, dynamic>>>[];

  setUpAll(() async {
    configureCoverLifecycleSqlite();
    root = Directory.systemTemp.createTempSync('ai_detail_cover_');
    App.dataPath = root.path;
    SharedPreferences.setMockInitialValues({});
    LogManager.recordingEnabled = false;
    red = await _png(Colors.red);
    blue = await _png(Colors.blue);
  });
  tearDownAll(() {
    LogManager.recordingEnabled = savedRecording;
  });
  setUp(() {
    // get_comic_detail 已接入统一详情缓存（123）：每用例清空完整/partial 缓存与
    // 单飞表，避免上一用例 include_cover 写下的完整缓存让下一用例少发请求。
    clearOnlineDetailInfoCache();
    root.createSync(recursive: true);
    HttpOverrides.global = _Offline();
    ComicSource.sources
      ..clear()
      ..add(builtin.picacg);
    builtin.picacg.data.clear();
    builtin.picacg.data['token'] = 'neutral-account-A';
    appdata.settings[82] = '111111';
    // 40 计划：本文件验 picacg 详情/封面主链路，R18 默认关闭会隐藏 picacg，
    // get_comic_detail 调用会被隐藏源拦截；默认关闭的反向断言由专门用例覆盖。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    appdata.settings[aiCapabilityGetComicDetailSettingIndex] = '1';
    appdata.settings[aiModelSupportsVisionSettingIndex] = '1';
    appdata.settings[aiMaxToolRoundsSettingIndex] = '8';
    appdata.settings[aiAutoDownloadEnabledSettingIndex] = '0';
    wire = _DetailWire();
    PicacgNetwork().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = wire;
    coverReads = 0;
    captured.clear();
    serialized.clear();
    aiCoverByteLoaderForTesting = (request, abort) async {
      coverReads++;
      expect(request.sourceKey, 'picacg');
      expect(request.coverUrl,
          'https://covers.example.org/static/${request.comicId}.png');
      expect(request.imageHeadersForTesting, isNotEmpty);
      final bytes = request.comicId == 'B' ? blue : red;
      return StreamImageLoadResult(
          stream: Stream.value(bytes), expectedTotalBytes: bytes.length);
    };
    AiCapabilities.ensureRegistered();
    AiCapabilities.registry.register(const GetComicDetailTool());
  });
  tearDown(() async {
    for (final ctrl in controllers) {
      if (AiConversationRegistry.instance
          .containsForTesting(ctrl.conversationId!)) {
        await AiConversationRegistry.instance
            .removeAndSettle(ctrl.conversationId!);
      } else {
        // Controllers explicitly disposed by the deletion case are removed
        // from this list by that case.
        if (!ctrl.isDisposed) ctrl.dispose();
        await ctrl.settlePendingWrites();
      }
    }
    controllers.clear();
    aiCoverByteLoaderForTesting = null;
    aiCoverImageManagerForTesting = null;
    LlmClient.dioFactoryForTesting = null;
    LlmClient.beforeDispatchForTesting = null;
    PicacgNetwork().dioFactoryOverride = null;
    appdata.settings = List<String>.of(savedSettings);
    builtin.picacg.data
      ..clear()
      ..addAll(savedData);
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    HttpOverrides.global = savedHttp;
    await LogFileService.instance.dispose();
    await closeCoverLifecycleFixture();
    for (var attempt = 0; root.existsSync(); attempt++) {
      try {
        await root.delete(recursive: true);
      } on FileSystemException {
        if (attempt >= 9) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  });

  AiConversationController controller(List<List<LlmToolCall>> rounds,
      {String id = 'cover-workflow'}) {
    var call = 0;
    final ctrl = AiConversationController.restoreForTesting({
      'id': id,
      'title': 'Neutral conversation',
      'version': 2,
      'displayMessages': [],
      'history': [],
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      captured.add(List.of(messages));
      serialized.add(await Future.wait(
          messages.map((message) => message.toRequestJson())));
      if (call < rounds.length) return LlmResponse(toolCalls: rounds[call++]);
      return const LlmResponse(content: 'Neutral model completion');
    });
    controllers.add(ctrl);
    return ctrl;
  }

  test(
      'production detail tool round two sends decodable pixels and persists/restores refs',
      () async {
    final ctrl = controller([
      [_detail('A')]
    ]);
    await ctrl.send('查看这张封面',
        availablePromptTags: const [], persistSelections: false);
    expect(wire.calls, hasLength(3));
    expect(coverReads, 1);
    expect(captured, hasLength(2));
    _pairedBeforeImages(captured.last);
    expect(_detailResult(captured.last)['data']['cover_status'], 'attached');
    final imageMessage =
        serialized.last.singleWhere((message) => message['content'] is List);
    await _decodableImage(imageMessage, Colors.red);
    final saved =
        (await AiConversationStore.loadConversation(ctrl.conversationId!))!;
    expect(jsonEncode(saved), isNot(contains('base64,')));
    final display = ctrl.displayMessages
        .singleWhere((message) => message.type == AiChatMessageType.toolResult);
    expect(display.attachmentPaths, hasLength(1));
    final restored = AiConversationController.restoreForTesting(saved);
    controllers.add(restored);
    final requests = restored.buildRequestMessagesForTesting();
    expect(requests.where((message) => message.imagePaths.isNotEmpty),
        hasLength(1));
    await _decodableImage(
        await requests
            .singleWhere((message) => message.imagePaths.isNotEmpty)
            .toRequestJson(),
        Colors.red);
    await AiConversationStore.delete(ctrl.conversationId!);
    expect(
        await File(resolveAiAttachmentPath(display.attachmentPaths.single))
            .exists(),
        isFalse);
  });

  for (final item in [
    ('default', false, true, 'not_requested'),
    ('vision off', true, false, 'vision_disabled')
  ]) {
    test('${item.$1} returns text without fetching or claiming cover pixels',
        () async {
      appdata.settings[aiModelSupportsVisionSettingIndex] = item.$3 ? '1' : '0';
      final ctrl = controller([
        [_detail('A', cover: item.$2)]
      ]);
      await ctrl.send('漫画详情',
          availablePromptTags: const [], persistSelections: false);
      expect(coverReads, 0);
      final data = _detailResult(captured.last)['data'];
      expect(data['cover_status'], item.$4);
      expect(data['description'], 'Text detail survives missing image');
      expect(
          captured.last.every((message) => message.imagePaths.isEmpty), isTrue);
    });
  }

  test(
      'cover failure preserves successful text and resumes model without image',
      () async {
    aiCoverByteLoaderForTesting =
        (request, abort) async => throw StateError('neutral missing image');
    final ctrl = controller([
      [_detail('A')]
    ]);
    await ctrl.send('封面',
        availablePromptTags: const [], persistSelections: false);
    final result = _detailResult(captured.last);
    expect(result['ok'], isTrue);
    expect(result['data']['cover_status'], 'failed');
    expect(result['data']['title'], 'Neutral cover A');
    expect(
        captured.last.every((message) => message.imagePaths.isEmpty), isTrue);
  });

  test(
      'multi tool results pair before bounded A/B group and duplicate cover is not reloaded',
      () async {
    const duplicate = LlmToolCall(
        id: 'A-again',
        name: 'get_comic_detail',
        arguments: {'source': 'picacg', 'id': 'A', 'include_cover': true});
    final ctrl = controller([
      [_detail('A'), _detail('B'), duplicate]
    ]);
    await ctrl.send('比较两本系列的封面',
        availablePromptTags: const [], persistSelections: false);
    expect(coverReads, 2);
    _pairedBeforeImages(captured.last);
    expect(
        captured.last
            .singleWhere((message) => message.imagePaths.isNotEmpty)
            .imagePaths,
        hasLength(2));
    expect(captured.last.lastWhere((message) => message.role == 'user').content,
        contains('picacg / A / Neutral cover A'));
    expect(captured.last.lastWhere((message) => message.role == 'user').content,
        contains('picacg / B / Neutral cover B'));
  });

  test(
      'cross subround retains original user image and first cover when B is added',
      () async {
    final ctrl = controller([
      [_detail('A')],
      [_detail('B')]
    ]);
    final userRef = await persistAiToolImage(ctrl.conversationId!, blue,
        isCurrent: () => true);
    await ctrl.send('找相似',
        availablePromptTags: const [],
        persistSelections: false,
        attachmentPaths: [userRef]);
    expect(captured, hasLength(3));
    final images = captured.last
        .singleWhere((message) => message.imagePaths.isNotEmpty)
        .imagePaths;
    expect(images, hasLength(3));
    expect(images.first, userRef);
    expect(
        captured[1]
            .singleWhere((message) => message.imagePaths.isNotEmpty)
            .imagePaths,
        hasLength(2));
    _pairedBeforeImages(captured.last);
  });

  test('four user attachments consume cover budget with explicit limit status',
      () async {
    final ctrl = controller([
      [_detail('A')]
    ]);
    final refs = <String>[];
    for (var i = 0; i < 4; i++) {
      refs.add(await persistAiToolImage(ctrl.conversationId!, blue,
          isCurrent: () => true));
    }
    await ctrl.send('找相似',
        availablePromptTags: const [],
        persistSelections: false,
        attachmentPaths: refs);
    expect(coverReads, 0);
    expect(_detailResult(captured.last)['data']['cover_status'], 'limit');
    expect(
        captured.last
            .singleWhere((message) => message.imagePaths.isNotEmpty)
            .imagePaths,
        hasLength(4));
  });

  test(
      'detail disabled and local/source constraints reject hallucinated call before API',
      () async {
    for (final mode in ['capability', 'local', 'source']) {
      if (mode == 'capability') {
        appdata.settings[aiCapabilityGetComicDetailSettingIndex] = '0';
      }
      final ctrl = controller([
        [_detail('A')]
      ], id: 'blocked-$mode');
      await ctrl.send('详情',
          availablePromptTags: const [],
          persistSelections: false,
          localOnly: mode == 'local',
          allowedSearchSources: mode == 'source' ? {'jm'} : null);
      expect(_detailResult(captured.last)['ok'], isFalse);
      expect(wire.calls, isEmpty);
      appdata.settings[aiCapabilityGetComicDetailSettingIndex] = '1';
    }
  });

  test(
      'model cannot choose arbitrary HTTP/local paths including EH disguised link',
      () async {
    for (final args in [
      {'source': 'picacg', 'id': 'C:/private.png', 'include_cover': true},
      {
        'source': 'picacg',
        'id': 'https://127.0.0.1/private',
        'include_cover': true
      },
      {
        'source': 'ehentai',
        'id': 'https://evil.example/g/1/token/',
        'include_cover': true
      },
      {
        'source': 'ehentai',
        'id': 'https://e-hentai.org:443/g/1/token/',
        'include_cover': true
      },
    ]) {
      final result = await const GetComicDetailTool().execute(args);
      expect(result.ok, isFalse);
    }
    expect(wire.calls, isEmpty);
    expect(coverReads, 0);
  });

  test(
      'account changed during real detail API await rejects late detail and no cover',
      () async {
    wire.detailGate = Completer<void>();
    final ctrl = controller([
      [_detail('A')]
    ]);
    final sending = ctrl.send('封面',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => wire.calls.length == 3);
    builtin.picacg.data['token'] = 'neutral-account-B';
    wire.detailGate!.complete();
    await sending;
    expect(_detailResult(captured.last)['ok'], isFalse);
    expect(coverReads, 0);
  });

  for (final action in ['stop', 'account', 'vision', 'source']) {
    test(
        '$action during cover body suppresses late pixels and leaves no unpublished files',
        () async {
      final gate = Completer<void>();
      var entered = false;
      aiCoverByteLoaderForTesting = (request, abort) async {
        entered = true;
        return StreamImageLoadResult(stream: (() async* {
          await gate.future;
          yield red;
        })());
      };
      final ctrl = controller([
        [_detail('A'), _detail('B', cover: false)]
      ]);
      final sending = ctrl.send('封面',
          availablePromptTags: const [], persistSelections: false);
      await _until(() => entered);
      if (action == 'stop') ctrl.stopGeneration();
      if (action == 'account') {
        builtin.picacg.data['token'] = 'neutral-account-B';
      }
      if (action == 'vision') {
        appdata.settings[aiModelSupportsVisionSettingIndex] = '0';
      }
      if (action == 'source') {
        appdata.settings[comicSourceSettingsIndex] = '{"version":1,"enabled":{"picacg":false}}';
      }
      gate.complete();
      await sending.timeout(const Duration(seconds: 5));
      expect(
          ctrl
              .historyForTesting()
              .every((message) => message.imagePaths.isEmpty),
          isTrue);
      _pairedBeforeImages(ctrl.historyForTesting());
      final dir = Directory('${aiAttachmentsRoot()}/${ctrl.conversationId}');
      expect(dir.existsSync() ? dir.listSync().whereType<File>() : const [],
          isEmpty);
      if (action == 'stop') expect(captured, hasLength(1));
    });
  }

  test(
      'download confirmation pairs first then publishes cover; setting change drops pending image',
      () async {
    for (final disable in [false, true]) {
      const download = LlmToolCall(
          id: 'download',
          name: 'download_comic',
          arguments: {'source': 'picacg', 'id': 'A'});
      final ctrl = controller([
        [download, _detail('A')]
      ], id: 'confirm-$disable');
      await ctrl.send('封面并下载',
          availablePromptTags: const [], persistSelections: false);
      expect(captured, hasLength(disable ? 3 : 1));
      expect(ctrl.pendingDownloadQueueLengthForTesting, 1);
      expect(
          ctrl
              .historyForTesting()
              .every((message) => message.imagePaths.isEmpty),
          isTrue);
      if (disable) appdata.settings[aiModelSupportsVisionSettingIndex] = '0';
      await ctrl.confirmDownload(false);
      _pairedBeforeImages(captured.last);
      expect(_detailResult(captured.last)['data']['cover_status'],
          disable ? 'unavailable' : 'attached');
      expect(captured.last.where((message) => message.imagePaths.isNotEmpty),
          hasLength(disable ? 0 : 1));
      appdata.settings[aiModelSupportsVisionSettingIndex] = '1';
    }
  });

  test(
      'stop while download confirmation waits deletes prepared attachment and pairs cancellation',
      () async {
    final ctrl = controller([
      [
        const LlmToolCall(
            id: 'download',
            name: 'download_comic',
            arguments: {'source': 'picacg', 'id': 'A'}),
        _detail('A')
      ]
    ]);
    await ctrl.send('查看并下载',
        availablePromptTags: const [], persistSelections: false);
    final card = ctrl.displayMessages
        .lastWhere((message) => message.type == AiChatMessageType.toolResult);
    final ref = card.attachmentPaths.single;
    expect(await File(resolveAiAttachmentPath(ref)).exists(), isTrue);
    ctrl.stopGeneration();
    await _until(() => !ctrl.isLoading);
    expect(await File(resolveAiAttachmentPath(ref)).exists(), isFalse);
    expect(captured, hasLength(1));
    _pairedBeforeImages(ctrl.historyForTesting());
  });

  test(
      'second user turn failure for same identity never rewrites previous attached result',
      () async {
    final ctrl = controller([
      [_detail('A')]
    ]);
    await ctrl.send('封面A',
        availablePromptTags: const [], persistSelections: false);
    final first = ctrl
        .historyForTesting()
        .firstWhere((message) => message.role == 'tool')
        .content;
    // Use the real loop again through a saved scripted controller: its first
    // detail image is pending behind a download, then vision is switched off.
    final saved =
        (await AiConversationStore.loadConversation(ctrl.conversationId!))!;
    final next = AiConversationController.restoreForTesting(saved,
        chatRequestForTesting: (messages,
            {tools, conversationHash, turn, round}) async {
      if (!messages.any((message) => message.toolCallId == 'second-download')) {
        return LlmResponse(toolCalls: [
          const LlmToolCall(
              id: 'second-download',
              name: 'download_comic',
              arguments: {'source': 'picacg', 'id': 'A'}),
          _detail('A')
        ]);
      }
      return const LlmResponse(content: 'done');
    });
    controllers.add(next);
    await next.send('再次封面A',
        availablePromptTags: const [], persistSelections: false);
    appdata.settings[aiModelSupportsVisionSettingIndex] = '0';
    await next.confirmDownload(false);
    final details = next
        .historyForTesting()
        .where((message) =>
            message.role == 'tool' && message.name == 'get_comic_detail')
        .toList();
    expect(details.first.content, first);
    expect(jsonDecode(details.last.content!)['data']['cover_status'],
        'unavailable');
  });

  testWidgets(
      'current UI deletion invalidates late tool and does not recreate removed conversation',
      (tester) async {
    final ctrl = controller([
      [_detail('A')]
    ], id: 'delete-current-cover');
    AiConversationRegistry.instance.cacheForTesting(ctrl);
    await tester.runAsync(() async {
      await ctrl.saveForTesting();
      await AiConversationStore.saveLastActiveId(ctrl.conversationId!);
    });
    await tester.pumpWidget(const MaterialApp(home: AiChatPage()));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.tap(find.byIcon(Icons.menu));
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.byTooltip('更多操作').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final deleteMenu =
        find.widgetWithText(PopupMenuItem<String>, '删除').hitTestable();
    expect(deleteMenu, findsOneWidget);
    await tester.tap(deleteMenu);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final confirmDelete = find.widgetWithText(TextButton, '删除').hitTestable();
    expect(confirmDelete, findsOneWidget);
    final gate = Completer<void>();
    var entered = false;
    aiCoverByteLoaderForTesting = (request, abort) async {
      entered = true;
      return StreamImageLoadResult(stream: (() async* {
        await gate.future;
        yield red;
      })());
    };
    late Future<bool> sending;
    await tester.runAsync(() async {
      sending = ctrl.send('晚到封面',
          availablePromptTags: const [], persistSelections: false);
      await _until(() => entered);
    });
    await tester.pump();
    expect(confirmDelete, findsOneWidget);
    await tester.runAsync(() => tester.tap(confirmDelete));
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    controllers.remove(ctrl); // onDeleting disposed it through the registry.
    gate.complete();
    await tester.runAsync(() => sending);
    expect(
        await tester.runAsync(
            () => AiConversationStore.loadConversation('delete-current-cover')),
        isNull);
    expect(
        Directory('${aiAttachmentsRoot()}/delete-current-cover').existsSync(),
        isFalse);
    expect(
        AiConversationRegistry.instance
            .containsForTesting('delete-current-cover'),
        isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final phase in ['detail', 'cover']) {
    test(
        'steer waits current $phase action and preserves its pixels before skipping next tool',
        () async {
      final gate = Completer<void>();
      var coverEntered = false;
      StreamImageAbortSignal? activeAbort;
      if (phase == 'detail') wire.detailGate = gate;
      aiCoverByteLoaderForTesting = (request, abort) async {
        coverEntered = true;
        activeAbort = abort;
        return StreamImageLoadResult(
            stream: phase == 'cover'
                ? (() async* {
                    await gate.future;
                    yield red;
                  })()
                : Stream.value(red));
      };
      final ctrl = controller([
        [_detail('A'), _detail('B', cover: false)]
      ], id: 'boundary-$phase');
      final first = ctrl.send('查看封面后再查下一本',
          availablePromptTags: const [], persistSelections: false);
      await _until(
          () => phase == 'detail' ? wire.calls.length == 3 : coverEntered);
      expect(
          await ctrl.send('当前动作结束后先回答封面',
              availablePromptTags: const [],
              persistSelections: false,
              steerIfBusy: true),
          isTrue);
      expect(captured, hasLength(1));
      expect(activeAbort?.isAborted ?? false, isFalse);
      expect(gate.isCompleted, isFalse);
      gate.complete();
      await first.timeout(const Duration(seconds: 5));
      expect(captured, hasLength(2));
      expect(wire.calls, hasLength(3));
      expect(wire.calls.every((request) => request.uri.pathSegments[1] == 'A'),
          isTrue);
      _pairedBeforeImages(captured.last);
      expect(_detailResult(captured.last, 'A')['data']['cover_status'],
          'attached');
      expect(_detailResult(captured.last, 'B')['ok'], isFalse);
      await _decodableImage(
          serialized.last.singleWhere((message) => message['content'] is List),
          Colors.red);
      final lastUser =
          captured.last.lastWhere((message) => message.role == 'user');
      expect(lastUser.content, contains('当前动作结束后先回答封面'));
    });
  }

  test(
      'steer while confirmation waits preserves already completed cover and cancels unsubmitted downloads',
      () async {
    const download = LlmToolCall(
        id: 'waiting-download',
        name: 'download_comic',
        arguments: {'source': 'picacg', 'id': 'A'});
    final ctrl = controller([
      [download, _detail('A')]
    ], id: 'boundary-confirm');
    await ctrl.send('查看封面和下载',
        availablePromptTags: const [], persistSelections: false);
    expect(ctrl.pendingDownloadQueueLengthForTesting, 1);
    expect(
        await ctrl.send('先根据封面回答',
            availablePromptTags: const [],
            persistSelections: false,
            steerIfBusy: true),
        isTrue);
    await _until(() => captured.length == 2 && !ctrl.isLoading);
    expect(ctrl.pendingDownloadQueueLengthForTesting, 0);
    _pairedBeforeImages(captured.last);
    expect(_detailResult(captured.last)['data']['cover_status'], 'attached');
    await _decodableImage(
        serialized.last.singleWhere((message) => message['content'] is List),
        Colors.red);
    expect(
        jsonDecode(captured.last
            .singleWhere((message) => message.toolCallId == 'waiting-download')
            .content!)['ok'],
        isFalse);
  });

  test(
      'Stop aborts active cover immediately without waiting for the current read action boundary',
      () async {
    var entered = false, cancelled = false;
    final body = StreamController<List<int>>(onCancel: () {
      cancelled = true;
    });
    aiCoverByteLoaderForTesting = (request, abort) async {
      entered = true;
      return StreamImageLoadResult(stream: body.stream);
    };
    final ctrl = controller([
      [_detail('A'), _detail('B', cover: false)]
    ], id: 'stop-body');
    final sending = ctrl.send('封面',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => entered);
    ctrl.stopGeneration();
    await sending.timeout(const Duration(seconds: 3));
    await _until(() => cancelled);
    expect(captured, hasLength(1));
    expect(wire.calls, hasLength(3));
    _pairedBeforeImages(ctrl.historyForTesting());
    expect(
        ctrl.historyForTesting().every((message) => message.imagePaths.isEmpty),
        isTrue);
    await body.close();
  });

  for (final change in ['account', 'disabled', 'vision', 'stop']) {
    test(
        'actual wire rejects a newly serialized cover after $change before its first POST',
        () async {
      final model = _ModelWire();
      LlmClient.dioFactoryForTesting = () => Dio()..httpClientAdapter = model;
      appdata.settings[aiBaseUrlSettingIndex] = 'https://model.example.org';
      appdata.settings[aiApiKeySettingIndex] = 'neutral-key';
      appdata.settings[aiModelIdSettingIndex] = 'neutral-vision';
      final gate = Completer<void>();
      var serializations = 0;
      LlmClient.beforeDispatchForTesting = () async {
        serializations++;
        if (serializations == 2) await gate.future;
      };
      final ctrl = AiConversationController.restoreForTesting({
        'id': 'first-wire-$change',
        'title': 'Neutral wire',
        'version': 2,
        'displayMessages': [],
        'history': [],
      });
      controllers.add(ctrl);
      final sending = ctrl.send('按需核对封面',
          availablePromptTags: const [], persistSelections: false);
      await _until(() => serializations == 2);
      expect(model.bodies, hasLength(1));
      final pending =
          ctrl.historyForTesting().expand((m) => m.imagePaths).toList();
      expect(pending, hasLength(1));
      expect(
          File(resolveAiAttachmentPath(pending.single)).existsSync(), isTrue);
      switch (change) {
        case 'account':
          builtin.picacg.data['token'] = 'neutral-account-B';
        case 'disabled':
          ComicSource.notifyAvailabilityChanged('picacg');
          appdata.settings[comicSourceSettingsIndex] = '{"version":1,"enabled":{"picacg":false}}';
        case 'vision':
          appdata.settings[aiModelSupportsVisionSettingIndex] = '0';
        case 'stop':
          ctrl.stopGeneration();
      }
      gate.complete();
      await sending;
      expect(model.bodies, hasLength(1),
          reason: 'serialized data never reaches the next POST');
      final result = _detailResult(ctrl.historyForTesting());
      expect(result['ok'], isTrue);
      expect(result['data']['title'], 'Neutral cover A');
      expect(result['data']['cover_status'], 'unavailable');
      expect(ctrl.historyForTesting().expand((m) => m.imagePaths), isEmpty);
      expect(
          File(resolveAiAttachmentPath(pending.single)).existsSync(), isFalse);
      _pairedBeforeImages(ctrl.historyForTesting());
    });
  }
  test(
      'actual steer wire preserves completed cover and later account changes do not rewrite already sent pixels',
      () async {
    final model = _ModelWire();
    LlmClient.dioFactoryForTesting = () => Dio()..httpClientAdapter = model;
    appdata.settings[aiBaseUrlSettingIndex] = 'https://model.example.org';
    appdata.settings[aiApiKeySettingIndex] = 'neutral-key';
    appdata.settings[aiModelIdSettingIndex] = 'neutral-vision';
    wire.detailGate = Completer<void>();
    final ctrl = AiConversationController.restoreForTesting({
      'id': 'boundary-wire',
      'title': 'Neutral boundary wire',
      'version': 2,
      'displayMessages': [],
      'history': [],
    });
    controllers.add(ctrl);
    final first = ctrl.send('封面比较',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => wire.calls.length == 3);
    expect(
        await ctrl.send('当前封面完成后先说明画面',
            availablePromptTags: const [],
            persistSelections: false,
            steerIfBusy: true),
        isTrue);
    wire.detailGate!.complete();
    await first;
    expect(model.bodies, hasLength(2));
    final second = (model.bodies[1]['messages'] as List).cast<Map>();
    final imageMessage = second.singleWhere((m) => m['content'] is List);
    await _decodableImage(Map<String, dynamic>.from(imageMessage), Colors.red);
    expect(jsonEncode(second), contains('当前封面完成后先说明画面'));
    final before =
        ctrl.historyForTesting().firstWhere((m) => m.role == 'tool').content;
    builtin.picacg.data['token'] = 'neutral-account-B';
    await ctrl.send('继续已有图片的说明',
        availablePromptTags: const [], persistSelections: false);
    expect(model.bodies, hasLength(3));
    final third = (model.bodies[2]['messages'] as List).cast<Map>();
    await _decodableImage(
        Map<String, dynamic>.from(
            third.singleWhere((m) => m['content'] is List)),
        Colors.red);
    expect(ctrl.historyForTesting().firstWhere((m) => m.role == 'tool').content,
        before);
  });

  test(
      'old stopped tool image cleanup cannot finish a newer clear-and-send turn',
      () async {
    final cleanup = Completer<void>(), nextModel = Completer<void>();
    var cleaning = false, requests = 0;
    wire.gatedId = 'B';
    wire.detailGate = Completer<void>();
    final ctrl = AiConversationController.restoreForTesting({
      'id': 'cleanup-before-clear',
      'title': 'Neutral cleanup',
      'version': 2,
      'displayMessages': [],
      'history': [],
    }, beforeDiscardImagesForTesting: () async {
      cleaning = true;
      await cleanup.future;
    }, chatRequestForTesting: (messages,
        {tools, conversationHash, turn, round}) async {
      requests++;
      if (requests == 1) {
        return LlmResponse(
            toolCalls: [_detail('A'), _detail('B', cover: false)]);
      }
      if (requests == 2) await nextModel.future;
      return const LlmResponse(content: 'Neutral new completion');
    });
    controllers.add(ctrl);
    final old = ctrl.send('旧封面动作',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => wire.calls.length == 6);
    final prepared =
        ctrl.displayMessages.expand((m) => m.attachmentPaths).single;
    expect(File(resolveAiAttachmentPath(prepared)).existsSync(), isTrue);
    ctrl.stopGeneration();
    wire.detailGate!.complete();
    await _until(() => cleaning);
    ctrl.clear();
    final current = ctrl.send('清空后新请求',
        availablePromptTags: const [], persistSelections: false);
    await _until(() => requests == 2);
    await ctrl.send('新请求排队项',
        availablePromptTags: const [],
        persistSelections: false,
        queueIfBusy: true);
    cleanup.complete();
    await old;
    expect(ctrl.isLoading, isTrue);
    expect(ctrl.queuedMessages.single.text, '新请求排队项');
    expect(
        ctrl.displayMessages
            .where((m) => m.type == AiChatMessageType.assistant),
        isEmpty);
    nextModel.complete();
    await current;
    expect(requests, 3);
    expect(
        ctrl.displayMessages
            .where((m) => m.type == AiChatMessageType.user)
            .map((m) => m.text),
        ['清空后新请求', '新请求排队项']);
    expect(File(resolveAiAttachmentPath(prepared)).existsSync(), isFalse);
  });
}
