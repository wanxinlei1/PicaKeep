import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/declarative/definition.dart';
import 'package:picakeep/comic_source/declarative/runtime.dart';
import 'package:picakeep/comic_source/declarative/transport.dart';
import 'package:picakeep/foundation/image_loader/stream_image_provider.dart';

import 'declarative_source_workflow_test.dart' show fixture;

const _api = 'https://fixture.example';

Future<void> _until(bool Function() condition) async {
  final end = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('Fixture stalled');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<DeclarativeTransport> _serve(
    FutureOr<void> Function(HttpRequest request) respond) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final transport = DeclarativeTransport(
      SourceDefinition.parse(jsonEncode(fixture())),
      testOrigin: Uri.parse('http://127.0.0.1:${server.port}'));
  server.listen((request) async {
    try {
      await respond(request);
      await request.response.close();
    } catch (_) {
      // Rejection/abort intentionally disconnects the fixture client.
      try {
        await request.response.close();
      } catch (_) {}
    }
  });
  addTearDown(() async {
    transport.close();
    await server.close(force: true);
  });
  return transport;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => HttpOverrides.global = null);

  for (final declaredLength in [true, false]) {
    test(
        'real text response rejects oversized ${declaredLength ? 'length' : 'chunked body'} and recovers',
        () async {
      final transport = await _serve((request) async {
        if (request.uri.path == '/large') {
          final bytes =
              List<int>.filled(SourceDefinition.maxTextBytes + 1, 120);
          if (declaredLength) request.response.contentLength = bytes.length;
          request.response.add(bytes);
        } else {
          request.response.write('ok');
        }
      });
      await expectLater(
          transport.text(Uri.parse('$_api/large')), throwsFormatException);
      expect(await transport.text(Uri.parse('$_api/next')), 'ok');
    });
  }

  test('GET redirect ceiling, per-hop origin check and POST no replay',
      () async {
    final seen = <String>[];
    final transport = await _serve((request) {
      seen.add('${request.method} ${request.uri.path}');
      final path = request.uri.path;
      if (path.startsWith('/hop/')) {
        final remaining = int.parse(path.split('/').last);
        if (remaining == 0) {
          request.response.write('ok');
        } else {
          request.response.statusCode = 302;
          request.response.headers
              .set('location', '$_api/hop/${remaining - 1}');
        }
      } else {
        request.response.statusCode = 307;
        request.response.headers.set('location',
            path == '/outside' ? 'https://other.example/hop/0' : '$_api/hop/0');
      }
    });
    expect(await transport.text(Uri.parse('$_api/hop/4')), 'ok');
    expect(seen, hasLength(5));
    seen.clear();
    await expectLater(
        transport.text(Uri.parse('$_api/hop/5')), throwsFormatException);
    expect(seen, hasLength(5));
    seen.clear();
    await expectLater(
        transport.text(Uri.parse('$_api/outside')), throwsFormatException);
    expect(seen, ['GET /outside']);
    seen.clear();
    await expectLater(
        transport.text(Uri.parse('$_api/write'),
            method: 'POST', body: utf8.encode('neutral')),
        throwsFormatException);
    expect(seen, ['POST /write']);
  });

  test('only three requests are admitted; closing rejects queued work',
      () async {
    final held = <HttpRequest>[];
    final releases = <Completer<void>>[];
    final transport = await _serve((request) async {
      final release = Completer<void>();
      held.add(request);
      releases.add(release);
      await release.future;
      request.response.write('ok');
    });
    final pending =
        List.generate(5, (i) => transport.text(Uri.parse('$_api/request/$i')));
    final outcomes = pending
        .map((future) => future.then<Object>((value) => value,
            onError: (Object error) => error))
        .toList();
    await _until(() => held.length == 3);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(held, hasLength(3));
    releases.first.complete();
    expect(await pending.first, 'ok');
    await _until(() => held.length == 4);
    transport.close();
    final result =
        await Future.wait(outcomes).timeout(const Duration(seconds: 3));
    expect(result.first, 'ok');
    expect(
        result.skip(1).every((value) => value is Exception || value is Error),
        isTrue);
    await expectLater(
        transport.text(Uri.parse('$_api/after-close')), throwsStateError);
    for (final release in releases) {
      if (!release.isCompleted) release.complete();
    }
  });

  test(
      'an image cancelled while waiting for admission ends without releasing another request',
      () async {
    final held = <String>[];
    final release = Completer<void>();
    final transport = await _serve((request) async {
      held.add(request.uri.path);
      await release.future;
      request.response.headers.contentType = ContentType('image', 'png');
      request.response.add([1, 2, 3]);
    });
    final active =
        List.generate(3, (i) => transport.text(Uri.parse('$_api/active/$i')));
    await _until(() => held.length == 3);
    final signal = StreamImageAbortSignal();
    final queued = transport.image('$_api/cancelled', abortSignal: signal);
    final assertion = expectLater(
        queued.timeout(const Duration(seconds: 1)), throwsStateError);
    signal.abort();
    try {
      await assertion;
      expect(held, hasLength(3));
    } finally {
      release.complete();
      await Future.wait(active);
    }
    expect(held, isNot(contains('/cancelled')));
    expect(await transport.text(Uri.parse('$_api/next')), isNotEmpty);
  });

  for (final declaredLength in [true, false]) {
    test(
        'image limit rejects ${declaredLength ? 'headers' : 'stream'} and releases capacity',
        () async {
      final transport = await _serve((request) {
        request.response.headers.contentType = ContentType('image', 'png');
        final data = List<int>.filled(request.uri.path == '/large' ? 65 : 3, 1);
        if (declaredLength) request.response.contentLength = data.length;
        request.response.add(data);
      });
      if (declaredLength) {
        await expectLater(transport.image('$_api/large', maximumBytes: 64),
            throwsFormatException);
      } else {
        final image = await transport.image('$_api/large', maximumBytes: 64);
        await expectLater(image.stream.toList(), throwsStateError);
      }
      final image = await transport.image('$_api/next');
      expect(await image.stream.expand((chunk) => chunk).toList(), [1, 1, 1]);
    });
  }

  test(
      'non-image response is rejected; cancelling a silent body frees a waiting slot',
      () async {
    final paths = <String>[];
    final bodyRelease = Completer<void>();
    final transport = await _serve((request) async {
      paths.add(request.uri.path);
      if (request.uri.path == '/html') {
        request.response.headers.contentType = ContentType.html;
        request.response.write('<html>login page</html>');
      } else if (request.uri.path.startsWith('/silent/')) {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add([1]);
        await request.response.flush();
        await bodyRelease.future;
      } else {
        request.response.write('ok');
      }
    });
    await expectLater(transport.image('$_api/html'), throwsFormatException);
    final signals = List.generate(3, (_) => StreamImageAbortSignal());
    final images = await Future.wait(List.generate(
        3, (i) => transport.image('$_api/silent/$i', abortSignal: signals[i])));
    // The headers have arrived but no consumer has subscribed to these streams.
    final next = transport.text(Uri.parse('$_api/next'));
    signals.first.abort();
    expect(await next.timeout(const Duration(seconds: 2)), 'ok');
    expect(paths.where((path) => path == '/next'), hasLength(1));
    for (final image in images) {
      await Future.wait([image.cancel!(), image.cancel!()]);
    }
    bodyRelease.complete();
  });

  for (final html in [false, true]) {
    test(
        '${html ? 'HTML' : 'JSON'} runtime rejects malformed/oversized lists and then accepts 500 items',
        () async {
      var response = '';
      final transport =
          await _serve((request) => request.response.write(response));
      final definition =
          SourceDefinition.parse(jsonEncode(fixture(html: html)));
      final runtime = DeclarativeRuntime(definition, 'resource-fixture',
          transport: transport);
      final comic = {
        'id': 'book',
        'title': 'Neutral',
        'cover': '$_api/p.png',
        'tags': <String>[]
      };
      String payload(int count) => html
          ? '${List.filled(count, '<div class="comic"><span class="id">book</span><span class="title">Neutral</span><img src="$_api/p.png"></div>').join()}<span class="pages">1</span>'
          : jsonEncode({'items': List.filled(count, comic), 'pages': 1});
      response = html ? '<p>challenge instead of comics</p>' : '{bad json';
      await expectLater(
          runtime.page('search', keyword: 'query'), throwsFormatException);
      response = payload(501);
      await expectLater(
          runtime.page('search', keyword: 'query'), throwsFormatException);
      response = payload(500);
      final page = await runtime.page('search', keyword: 'query');
      expect(page.items, hasLength(500));
      expect(page.totalPages, 1);
      response = html
          ? List.filled(SourceDefinition.maxNodes + 1, '<i></i>').join()
          : jsonEncode({
              'items':
                  List.generate(500, (_) => {'nested': List.filled(101, 0)}),
              'pages': 1
            });
      await expectLater(
          runtime.page('search', keyword: 'query'), throwsFormatException);
      response = payload(1);
      expect(
          (await runtime.page('search', keyword: 'query')).items, hasLength(1));
    });
  }

  test('definition UTF-8 bytes and response nesting have enforced bounds', () {
    final oversized = fixture()..['name'] = List.filled(100000, '汉').join();
    expect(() => SourceDefinition.parse(jsonEncode(oversized)),
        throwsFormatException);
    Object nested = 0;
    for (var depth = 0; depth < SourceDefinition.maxDepth + 1; depth++) {
      nested = {'child': nested};
    }
    final spec =
        SourceDefinition.parse(jsonEncode(fixture())).endpoint('search')!;
    expect(
        () => MappedResponse(spec, jsonEncode(nested)), throwsFormatException);
  });

  test('real silent HTTP headers time out and a subsequent request works',
      () async {
    final release = Completer<void>();
    final transport = await _serve((request) async {
      if (request.uri.path == '/timeout') {
        await release.future;
      } else {
        request.response.write('ok');
      }
    });
    try {
      await expectLater(transport.text(Uri.parse('$_api/timeout')),
          throwsA(isA<TimeoutException>()));
      expect(await transport.text(Uri.parse('$_api/next')), 'ok');
    } finally {
      release.complete();
    }
  }, timeout: const Timeout(Duration(seconds: 35)));
}
