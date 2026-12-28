import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_attachments.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/app.dart';

const _png = <int>[
  137,
  80,
  78,
  71,
  13,
  10,
  26,
  10,
  0,
  0,
  0,
  13,
  73,
  72,
  68,
  82,
  0,
  0,
  0,
  1,
  0,
  0,
  0,
  1,
  8,
  6,
  0,
  0,
  0,
  31,
  21,
  196,
  137,
  0,
  0,
  0,
  10,
  73,
  68,
  65,
  84,
  120,
  156,
  99,
  0,
  1,
  0,
  0,
  5,
  0,
  1,
  13,
  10,
  45,
  180,
  0,
  0,
  0,
  0,
  73,
  69,
  78,
  68,
  174,
  66,
  96,
  130,
];

/// Bypass only flutter_test's fake 400 client. The fixture still pins every
/// actual connection to its neutral loopback server and never uses user data.
class _RealHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
    client.connectionFactory = (uri, _, __) {
      if (uri.host != '127.0.0.1' || uri.scheme != 'http') {
        throw StateError('Fixture only permits neutral HTTP loopback');
      }
      return Socket.startConnect(InternetAddress.loopbackIPv4, uri.port);
    };
    return client;
  }
}

HttpClient _loopbackClient() => _RealHttpOverrides().createHttpClient(null);

/// The pause only chooses the race boundary. Serialization after release uses
/// the production local-file reader, MIME sniffing and base64 message builder.
class _PausedImageMessage extends LlmMessage {
  _PausedImageMessage()
      : super(
            role: 'user',
            content: 'neutral cover',
            imagePaths: const ['owner/cover.png']);
  final entered = Completer<void>(), release = Completer<void>();
  @override
  Future<Map<String, dynamic>> toRequestJson() async {
    entered.complete();
    await release.future;
    return super.toRequestJson();
  }
}

class _LoopbackModel {
  _LoopbackModel(this.server, {required this.hold});
  final HttpServer server;
  final bool hold;
  final requests = <Map<String, dynamic>>[];
  final received = Completer<void>(), release = Completer<void>();
  final handlers = <Future<void>>[];
  late StreamSubscription<HttpRequest> subscription;
  static Future<_LoopbackModel> start({bool hold = false}) async {
    final fixture = _LoopbackModel(
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        hold: hold);
    fixture.subscription = fixture.server.listen((request) {
      fixture.handlers.add(fixture.handle(request));
    });
    return fixture;
  }

  String get baseUrl => 'http://127.0.0.1:${server.port}/v1';
  Future<void> handle(HttpRequest request) async {
    try {
      final json = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      requests.add(Map<String, dynamic>.from(json));
      if (!received.isCompleted) received.complete();
      if (hold) await release.future;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'neutral response'}
          }
        ]
      }));
      await request.response.close();
    } on HttpException {
      // The test intentionally cancels the client while headers are pending.
    } on SocketException {
      // The released fixture can race the intentionally aborted connection.
    }
  }

  Future<void> close() async {
    if (!release.isCompleted) release.complete();
    await Future.wait(handlers);
    await subscription.cancel();
    await server.close(force: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('pk_llm_dispatch_');
    await App.init(
        dataPathOverride: '${directory.path}/data',
        cachePathOverride: '${directory.path}/cache');
    final file = File(resolveAiAttachmentPath('owner/cover.png'));
    await file.parent.create(recursive: true);
    await file.writeAsBytes(_png);
  });
  setUp(() {
    appdata = Appdata();
    appdata.settings[aiApiKeySettingIndex] = 'neutral-fixture-key';
    appdata.settings[aiModelIdSettingIndex] = 'neutral-model';
    appdata.settings[aiThinkingEnabledSettingIndex] = '1';
    LlmClient.beforeDispatchForTesting = null;
    LlmClient.dioFactoryForTesting = null;
  });
  tearDown(() {
    LlmClient.beforeDispatchForTesting = null;
    LlmClient.dioFactoryForTesting = null;
  });
  tearDownAll(() => directory.delete(recursive: true));

  Future<_LoopbackModel> model({bool hold = false}) async {
    final fixture = await _LoopbackModel.start(hold: hold);
    appdata.settings[aiBaseUrlSettingIndex] = fixture.baseUrl;
    final dio = Dio()
      ..httpClientAdapter =
          IOHttpClientAdapter(createHttpClient: _loopbackClient);
    LlmClient.dioFactoryForTesting = () => dio;
    addTearDown(() async {
      dio.close(force: true);
      await fixture.close();
    });
    return fixture;
  }

  for (final streaming in [false, true]) {
    for (final finalMessage in [false, true]) {
      test(
          '${streaming ? "stream" : "JSON"} cancel during ${finalMessage ? "final" : "first"} real image serialization sends zero requests',
          () async {
        final fixture = await model();
        final paused = _PausedImageMessage();
        final plain = LlmMessage.user('neutral text');
        final token = CancelToken();
        final result = LlmClient.chat(
            finalMessage ? [plain, paused] : [paused, plain],
            cancelToken: token,
            onContentDelta: streaming ? (_) {} : null);
        await paused.entered.future;
        token.cancel('neutral serialization stop');
        paused.release.complete();
        final response = await result.timeout(const Duration(seconds: 2));
        expect(response.hasError, isFalse);
        expect(response.content, isNull);
        expect(fixture.requests, isEmpty);
      });
    }
  }

  test('already cancelled request does not even start image serialization',
      () async {
    final fixture = await model();
    final paused = _PausedImageMessage();
    final token = CancelToken()..cancel('neutral prior stop');
    final response = await LlmClient.chat([paused], cancelToken: token);
    expect(response.hasError, isFalse);
    expect(paused.entered.isCompleted, isFalse);
    expect(fixture.requests, isEmpty);
  });

  test(
      'nonstream real HTTP pending headers is cancelled before fixture response',
      () async {
    final fixture = await model(hold: true);
    final token = CancelToken();
    final result =
        LlmClient.chat([LlmMessage.user('neutral')], cancelToken: token);
    await fixture.received.future.timeout(const Duration(seconds: 2));
    token.cancel('neutral pending-header stop');
    final response = await result.timeout(const Duration(seconds: 2));
    expect(response.hasError, isFalse);
    expect(response.content, isNull);
    expect(fixture.requests, hasLength(1));
    expect(fixture.release.isCompleted, isFalse,
        reason:
            'Cancellation must finish while the server is still withholding its response');
  });

  for (final streaming in [false, true]) {
    test(
        '${streaming ? "stream" : "JSON"} source dispatch guard false sends zero actual requests',
        () async {
      final fixture = await model();
      var checks = 0;
      final response = await LlmClient.chat([
        LlmMessage.user('neutral cover', imagePaths: const ['owner/cover.png'])
      ], onContentDelta: streaming ? (_) {} : null, beforeDispatch: () {
        checks++;
        return false;
      });
      expect(checks, 1);
      expect(response.error, '封面来源或视觉设置已改变，未发送本次模型请求');
      expect(fixture.requests, isEmpty);
    });
  }

  test('cancel during dispatch gate wins before source guard or actual POST',
      () async {
    final fixture = await model();
    final entered = Completer<void>(), release = Completer<void>();
    LlmClient.beforeDispatchForTesting = () async {
      entered.complete();
      await release.future;
    };
    final token = CancelToken();
    var guards = 0;
    final result = LlmClient.chat([LlmMessage.user('neutral')],
        cancelToken: token, beforeDispatch: () {
      guards++;
      return true;
    });
    await entered.future;
    token.cancel('neutral gate stop');
    release.complete();
    expect((await result).hasError, isFalse);
    expect(guards, 0);
    expect(fixture.requests, isEmpty);
  });

  test(
      'uncancelled real image message retains OpenAI inline PNG format and JSON response',
      () async {
    final fixture = await model();
    var guards = 0;
    final response = await LlmClient.chat([
      LlmMessage.user('neutral cover', imagePaths: const ['owner/cover.png'])
    ], beforeDispatch: () {
      guards++;
      return true;
    });
    expect(guards, 1);
    expect(response.content, 'neutral response');
    expect(response.hasError, isFalse);
    final message = (fixture.requests.single['messages'] as List).single as Map;
    final parts = message['content'] as List;
    expect(parts.first, {'type': 'text', 'text': 'neutral cover'});
    expect((parts[1] as Map)['image_url'],
        {'url': 'data:image/png;base64,${base64Encode(_png)}'});
  });
}
