import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/server/server_runtime_state.dart';
import 'package:picakeep/server/web_console/remote_proxy_handler.dart';
import 'package:shelf/shelf.dart';

void main() {
  late HttpServer server;
  late Completer<void> resume;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    resume = Completer<void>();
  });

  tearDown(() async {
    if (!resume.isCompleted) resume.complete();
    await server.close(force: true);
  });

  Future<Response> proxy({bool range = false}) async {
    final uri = Uri.http('localhost', '/api/remote/proxy', {
      'target': 'http://127.0.0.1:${server.port}',
      'path': '/sample',
    });
    return (await handleRemoteProxyRequest(
      Request('GET', uri, headers: {if (range) 'range': 'bytes=2-13'}),
      state: ServerRuntimeState(),
      jsonResponse: (body, {int statusCode = 200}) =>
          Response(statusCode, body: jsonEncode(body)),
    ))!;
  }

  for (final range in [false, true]) {
    test('远程代理分段传输 ${range ? "206" : "200"}，首段可独立读取', () async {
      server.listen((req) async {
        final out = req.response;
        if (range) {
          expect(req.headers.value('range'), 'bytes=2-13');
          out.statusCode = 206;
          out.headers.set('content-range', 'bytes 2-13/20');
        }
        out.contentLength = 12;
        out.bufferOutput = false;
        out.add(utf8.encode('first-'));
        await out.flush();
        await resume.future;
        out.add(utf8.encode('second'));
        await out.close();
      });
      final response = await proxy(range: range);
      expect(response.statusCode, range ? 206 : 200);
      if (range) expect(response.headers['content-range'], 'bytes 2-13/20');
      final bytes = <int>[];
      await for (final chunk in response.read()) {
        bytes.addAll(chunk);
        if (bytes.length == 6) resume.complete();
      }
      expect(utf8.decode(bytes), 'first-second');
    }, timeout: const Timeout(Duration(seconds: 8)));
  }

  // 接管回环端的连接，精确观察对端关闭，不依赖写缓冲区何时报告失败。
  Future<Socket> partialResponse(HttpRequest req) async {
    final socket = await req.response.detachSocket(writeHeaders: false);
    socket.write('HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\nabc');
    await socket.flush();
    return socket;
  }

  test('消费者取消后上游连接释放', () async {
    final stopped = Completer<void>();
    server.listen((req) async {
      final socket = await partialResponse(req);
      try {
        await socket.drain<void>();
      } on IOException {
        // 消费者取消引发的连接中止。
      } finally {
        socket.destroy();
        stopped.complete();
      }
    });
    final response = await proxy();
    expect(await response.read().first, isNotEmpty);
    await stopped.future.timeout(const Duration(seconds: 4));
  });

  test('上游正文提前结束时保留流错误', () async {
    server.listen((req) async {
      final socket = await partialResponse(req);
      await socket.close();
      socket.destroy();
    });
    final response = await proxy();
    await expectLater(
        response.read().drain<void>(), throwsA(isA<IOException>()));
  });

  test('上游 404 保留错误映射', () async {
    server.listen((req) {
      req.response
        ..statusCode = 404
        ..write('missing')
        ..close();
    });
    final response = await proxy();
    expect(response.statusCode, 404);
    expect(jsonDecode(await response.readAsString())['body'], 'missing');
  });
}
