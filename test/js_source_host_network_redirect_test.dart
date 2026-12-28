// host_network 手动重定向回归（2026-12-15 wnacg「登录成功却暂无收藏夹」根因）。
//
// ## 背景
//
// wnacg 源请求裸域 `https://wnacg.com/...`，站点 302 到 `https://www.wnacg.com/...`；
// 用户登录在 www、Cookie 已按父域 `.wnacg.com` 写入。若把重定向交给 `dart:io` 的
// HttpClient（`followRedirects: true`）：
// 1. Dio 拦截器不对重定向后的请求重跑，`CookieManager.onRequest` 只对初始 URI 查一次
//    jar；
// 2. Dart `shouldCopyHeaderOnRedirect` 只对「原 URL 是目标 URL 的子域」放行 `cookie`
//    （`www.wnacg.com -> wnacg.com` 才复制），`wnacg.com -> www.wnacg.com` 会丢
//    `cookie` 头。
// 结果 www 那一跳反而没有 Cookie → 200 登录页（无 `<option>`）→ `loadFolders` 空表。
//
// `host_network` 改为 `followRedirects: false` + 逐跳重新 `client.request`，每跳都
// 重新经过 `CookieManager`。本文件锁住：
// 1. 登录写父域 → 裸域 302 → www：**两跳都带 Cookie**（真实登录入口 + 假 adapter）；
// 2. 相对 Location 按当前 URI 解析；原请求 query 不追加到新目标；
// 3. 302/303 POST 转 GET 丢 body；307/308 保留方法与请求体；
// 4. 循环 / 超限 / 缺 Location / 非 http(s) Location 的兜底；
// 5. 诊断日志可定案（URL / 302 / cookie 条数 / 字节数 / redirects / options），
//    且不泄漏 Cookie 值；
// 6. `fetchBytes` 不刷「每请求」INFO（失败与重定向跳仍记录）；
// 7. 真实本地 HttpServer：302 的 Set-Cookie 下一跳即生效（逐跳走拦截器的端到端证据）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/host/host_cookie.dart';
import 'package:picakeep/comic_source/js_source/host/host_network.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';

const String _jsKey = 'wnacg';
const String _sourceKey = 'custom_js_wnacg';

/// 会员页最小 HTML：源 `loadFolders` 认 `<option>`，宿主验证认 `select[name=favc_id]`。
const String _memberPage =
    '<select name="favc_id"><option value="">选择</option>'
    '<option value="7">收藏架</option><option value="8">cos</option></select>';

/// 一次假 adapter 收到的请求快照（URI / 方法 / 头 / 请求体）。
class _Sent {
  _Sent({
    required this.uri,
    required this.method,
    required this.headers,
    required this.body,
  });

  final Uri uri;
  final String method;
  final Map<String, dynamic> headers;
  final String body;

  /// 按名取请求头（大小写不敏感；Dio 内部用 case-insensitive map，快照后再兜一层）。
  String? header(String name) {
    final lower = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) return '${entry.value}';
    }
    return null;
  }
}

/// 记录每一跳请求并按脚本返回响应的假 adapter。
///
/// 走的是真实 Dio 拦截器链（`CookieManager.onRequest/onResponse` 都会执行），
/// 所以能直接验「每跳重新从 jar 取 Cookie」「302 的 Set-Cookie 下一跳可见」。
class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter(this.respond);

  final ResponseBody Function(RequestOptions options, String body) respond;
  final List<_Sent> sent = <_Sent>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final bytes = <int>[];
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        bytes.addAll(chunk);
      }
    }
    final body = utf8.decode(bytes, allowMalformed: true);
    sent.add(_Sent(
      uri: options.uri,
      method: options.method,
      headers: Map<String, dynamic>.from(options.headers),
      body: body,
    ));
    return respond(options, body);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _response(
  String body, {
  int status = 200,
  Map<String, String> headers = const <String, String>{},
}) {
  return ResponseBody.fromString(
    body,
    status,
    headers: <String, List<String>>{
      'content-type': <String>['text/html; charset=utf-8'],
      for (final entry in headers.entries) entry.key: <String>[entry.value],
    },
  );
}

ResponseBody _redirect(String location, {int status = 302}) => ResponseBody.fromString(
      '',
      status,
      headers: <String, List<String>>{
        'location': <String>[location],
      },
    );

/// 与 `js_wnacg_cookie_domain_test.dart` 同形的最小源对象（登录态镜像会写盘）。
ComicSource _source() {
  final source = ComicSource.named(
    key: _sourceKey,
    name: '绅士漫画',
    sourceDataPath: 'wnacg-redirect.test',
    requiresLogin: false,
  );
  source.writeDataFile = (_, __) async {};
  return source;
}

Map<String, Object?> _getMessage(String url) => <String, Object?>{
      'action': 'get',
      'url': url,
      'headers': <String, Object?>{},
    };

void main() {
  // ⚠️ 不调 TestWidgetsFlutterBinding.ensureInitialized()：本文件是纯单元测试，
  // 且最后的本地 HttpServer 用例需要真实 HttpClient；TestWidgetsFlutterBinding
  // 会用 HttpOverrides 把测试内所有 HTTP 请求拦成 400，真实回环请求会失败。
  late Directory cookieDir;
  final usedKeys = <String>{};

  setUp(() async {
    LogManager.clear();
    cookieDir = await Directory.systemTemp.createTemp('js_host_network_');
    configureCookieStorage(cookieDir);
  });

  tearDown(() async {
    for (final key in usedKeys) {
      disposeClient(key);
    }
    usedKeys.clear();
    if (await cookieDir.exists()) {
      await cookieDir.delete(recursive: true);
    }
  });

  /// 取某源的 Dio 并换上假 adapter（记录到 [usedKeys] 以便 tearDown 释放）。
  Dio clientWith(String sourceKey, HttpClientAdapter adapter) {
    usedKeys.add(sourceKey);
    return clientFor(sourceKey)..httpClientAdapter = adapter;
  }

  group('wnacg 链路：父域 Cookie + 裸域 302 → www', () {
    test('登录写父域后裸域 302 到 www：两跳都带 Cookie，最终拿到收藏夹页；日志可定案且不泄漏值',
        () async {
      final login = await submitFreeCookieLogin(
        _source(),
        _jsKey,
        host: 'www.wnacg.com',
        cookieText: 'PHPSESSID=SECRET_SESSION; cf_clearance=SECRET_CF',
        probe: (_, __) async => (status: 200, body: _memberPage),
      );
      expect(login.ok, isTrue, reason: login.message);
      expect(login.verified, isTrue);

      // 登录日志带 Cookie 作用域（父域 vs host-only），且只打域名。
      final loginLog = LogManager.logs.lastWhere((log) =>
          log.title == 'JS源' && log.content.contains('已写入 2 条 Cookie'));
      expect(loginLog.content,
          contains('Cookie 域：父域 .wnacg.com（采集站点 www.wnacg.com）'));
      expect(loginLog.content, isNot(contains('SECRET_SESSION')));

      final adapter = _RecordingAdapter((options, body) {
        if (options.uri.host == 'wnacg.com') {
          return _redirect(
              'https://www.wnacg.com/users-addfav-id-210814.html');
        }
        return _response(_memberPage);
      });
      clientWith(_jsKey, adapter);

      final result = await hostHttp(
        _getMessage('https://wnacg.com/users-addfav-id-210814.html'),
        sourceKey: _jsKey,
      ) as Map<String, Object>;

      expect(result['status'], 200);
      expect('${result['body']}', contains('收藏架'));

      expect(adapter.sent.map((s) => s.uri.toString()).toList(), <String>[
        'https://wnacg.com/users-addfav-id-210814.html',
        'https://www.wnacg.com/users-addfav-id-210814.html',
      ]);
      for (final sent in adapter.sent) {
        expect(sent.header('cookie'), contains('PHPSESSID=SECRET_SESSION'),
            reason: sent.uri.toString());
        expect(sent.header('cookie'), contains('cf_clearance=SECRET_CF'),
            reason: sent.uri.toString());
      }

      final netLogs = LogManager.logs
          .where((log) => log.title == 'JS网络')
          .map((log) => log.content)
          .toList();
      final joined = netLogs.join('\n');
      expect(
          joined,
          contains(
              'wnacg GET https://wnacg.com/users-addfav-id-210814.html cookie=2'));
      expect(
          joined,
          contains('wnacg 302 https://wnacg.com/users-addfav-id-210814.html -> '
              'https://www.wnacg.com/users-addfav-id-210814.html'));
      expect(
          joined,
          contains('wnacg GET https://www.wnacg.com/users-addfav-id-210814.html '
              'cookie=2'));
      expect(
          joined,
          contains(
              'wnacg 200 https://www.wnacg.com/users-addfav-id-210814.html'));
      expect(joined, contains('bytes='));
      expect(joined, contains('redirects=1'));
      expect(joined, contains('options=3'));

      // 安全铁律：日志里只有条数 / 域名，没有 Cookie 值。
      final allLogs = LogManager.logs.map((log) => log.content).join('\n');
      expect(allLogs, isNot(contains('SECRET_SESSION')));
      expect(allLogs, isNot(contains('SECRET_CF')));
    });

    test('跨域跳转去掉源里手写的 Cookie / Authorization，由 jar 按新 URI 重新提供',
        () async {
      final adapter = _RecordingAdapter((options, body) {
        if (options.uri.host == 'a.example.test') {
          return _redirect('https://b.example.test/final');
        }
        return _response('ok');
      });
      clientWith('cross', adapter);

      await cookieJarFor('cross').saveFromResponse(
        Uri.parse('https://b.example.test/'),
        <Cookie>[Cookie('B_SESSION', 'from-jar')],
      );

      await hostHttp(<String, Object?>{
        'action': 'get',
        'url': 'https://a.example.test/start',
        'headers': <String, Object?>{
          'cookie': 'A_SECRET=leak-me',
          'authorization': 'Bearer leak-me',
          'x-custom': 'keep',
        },
      }, sourceKey: 'cross');

      expect(adapter.sent, hasLength(2));
      expect(adapter.sent[0].header('cookie'), contains('A_SECRET=leak-me'));
      // 跨域：手写旧凭据不带过去，jar 里新域名的 Cookie 由 CookieManager 带上。
      expect(adapter.sent[1].header('cookie'), contains('B_SESSION=from-jar'));
      expect(adapter.sent[1].header('cookie'), isNot(contains('A_SECRET')));
      expect(adapter.sent[1].header('authorization'), isNull);
      expect(adapter.sent[1].header('x-custom'), 'keep');
    });
  });

  group('重定向语义', () {
    test('相对 Location 按当前 URI 解析；原请求 query 不追加到新目标', () async {
      final adapter = _RecordingAdapter((options, body) {
        if (options.uri.path == '/dir/start') {
          return _redirect('../final?y=2');
        }
        return _response('done');
      });
      clientWith('relative', adapter);

      final result = await hostHttp(<String, Object?>{
        'action': 'get',
        'url': 'https://example.test/dir/start',
        'query': <String, Object?>{'x': '1'},
      }, sourceKey: 'relative') as Map<String, Object>;

      expect(result['status'], 200);
      expect(adapter.sent.map((s) => s.uri.toString()).toList(), <String>[
        'https://example.test/dir/start?x=1',
        'https://example.test/final?y=2',
      ]);
    });

    test('302：POST 转 GET 并丢弃请求体与实体头', () async {
      final adapter = _RecordingAdapter((options, body) {
        if (options.method == 'POST') return _redirect('/done');
        return _response('done');
      });
      clientWith('post302', adapter);

      final result = await hostHttp(<String, Object?>{
        'action': 'post',
        'url': 'https://example.test/submit',
        'headers': <String, Object?>{
          'content-type': 'application/x-www-form-urlencoded',
        },
        'data': 'a=1',
      }, sourceKey: 'post302') as Map<String, Object>;

      expect(result['status'], 200);
      expect(adapter.sent, hasLength(2));
      expect(adapter.sent[0].method, 'POST');
      expect(adapter.sent[0].body, 'a=1');
      expect(adapter.sent[1].method, 'GET');
      expect(adapter.sent[1].body, isEmpty);
      expect(adapter.sent[1].uri.toString(), 'https://example.test/done');
      expect(adapter.sent[1].header('content-type'), isNull);
    });

    test('303：POST 转 GET 并丢弃请求体', () async {
      final adapter = _RecordingAdapter((options, body) {
        if (options.method == 'POST') return _redirect('/done', status: 303);
        return _response('done');
      });
      clientWith('post303', adapter);

      final result = await hostHttp(<String, Object?>{
        'action': 'post',
        'url': 'https://example.test/submit',
        'headers': <String, Object?>{
          'content-type': 'application/x-www-form-urlencoded',
        },
        'data': 'a=1',
      }, sourceKey: 'post303') as Map<String, Object>;

      expect(result['status'], 200);
      expect(adapter.sent[1].method, 'GET');
      expect(adapter.sent[1].body, isEmpty);
      expect(adapter.sent[1].header('content-type'), isNull);
    });

    for (final status in <int>[307, 308]) {
      test('$status：保留 POST 方法与请求体（含 content-type）', () async {
        final adapter = _RecordingAdapter((options, body) {
          if (options.uri.path == '/submit') {
            return _redirect('/done', status: status);
          }
          return _response('done');
        });
        clientWith('post$status', adapter);

        final result = await hostHttp(<String, Object?>{
          'action': 'post',
          'url': 'https://example.test/submit',
          'headers': <String, Object?>{
            'content-type': 'application/x-www-form-urlencoded',
          },
          'data': 'a=1',
        }, sourceKey: 'post$status') as Map<String, Object>;

        expect(result['status'], 200);
        expect(adapter.sent, hasLength(2));
        expect(adapter.sent[1].method, 'POST');
        expect(adapter.sent[1].body, 'a=1');
        expect(adapter.sent[1].uri.toString(), 'https://example.test/done');
        expect(adapter.sent[1].header('content-type'),
            contains('application/x-www-form-urlencoded'));
      });
    }

    test('302 下 PUT 不属于「仅 POST 转 GET」：保留方法与请求体', () async {
      final adapter = _RecordingAdapter((options, body) {
        if (options.uri.path == '/submit') return _redirect('/done');
        return _response('done');
      });
      clientWith('put302', adapter);

      await hostHttp(<String, Object?>{
        'action': 'put',
        'url': 'https://example.test/submit',
        'headers': <String, Object?>{'content-type': 'text/plain'},
        'data': 'payload',
      }, sourceKey: 'put302');

      expect(adapter.sent[1].method, 'PUT');
      expect(adapter.sent[1].body, 'payload');
    });

    test('重定向循环 A → B → A → B：同一目标第二次出现时报错，不无限跟', () async {
      final adapter = _RecordingAdapter((options, body) =>
          _redirect(options.uri.path == '/a' ? '/b' : '/a'));
      clientWith('loop', adapter);

      await expectLater(
        hostHttp(_getMessage('https://example.test/a'), sourceKey: 'loop'),
        throwsA(isA<StateError>().having(
            (error) => error.message, 'message', contains('重定向循环'))),
      );
      // /a → /b → /a →（/a 又要去 /b，/b 已在目标表里）报错；共发 3 跳，不无限跟。
      expect(adapter.sent, hasLength(3));
      expect(
        LogManager.logs.any((log) =>
            log.title == 'JS网络' &&
            log.level == LogLevel.warning &&
            log.content.contains('重定向循环')),
        isTrue,
      );
    });

    test('302 回自身一次后成功（Set-Cookie 落库，第二跳带 Cookie）不算循环', () async {
      // 与 Dart followLoops=false 同口径：初始 URL 不算进「已出现目标」，少数站点
      // 先 302 到自身并 Set-Cookie、下一次即成功，不能一上来就判循环。
      var first = true;
      final adapter = _RecordingAdapter((options, body) {
        if (first) {
          first = false;
          return ResponseBody.fromString('', 302, headers: <String, List<String>>{
            'location': <String>['/self'],
            'set-cookie': <String>['SID=from-302; Path=/'],
          });
        }
        return _response('ok');
      });
      clientWith('self', adapter);

      final result = await hostHttp(
        _getMessage('https://example.test/self'),
        sourceKey: 'self',
      ) as Map<String, Object>;

      expect(result['status'], 200);
      expect(adapter.sent, hasLength(2));
      expect(adapter.sent[1].uri.toString(), 'https://example.test/self');
      expect(adapter.sent[1].header('cookie'), 'SID=from-302');
    });

    test('重定向超过 5 跳：报错并停止（共发 6 跳）', () async {
      final adapter = _RecordingAdapter((options, body) {
        final current = int.parse(options.uri.path.substring('/r'.length));
        return _redirect('/r${current + 1}');
      });
      clientWith('limit', adapter);

      await expectLater(
        hostHttp(_getMessage('https://example.test/r0'), sourceKey: 'limit'),
        throwsA(isA<StateError>().having((error) => error.message, 'message',
            contains('重定向次数超过 5 次'))),
      );
      expect(adapter.sent, hasLength(6));
    });

    test('3xx 缺 Location / Location 非 http(s)：不猜目标，原样返回 3xx', () async {
      final noLocation =
          _RecordingAdapter((options, body) => _response('', status: 302));
      clientWith('noloc', noLocation);
      final noLocResult = await hostHttp(
          _getMessage('https://example.test/no-location'), sourceKey: 'noloc') as Map<String, Object>;
      expect(noLocResult['status'], 302);
      expect(noLocation.sent, hasLength(1));

      final jsScheme = _RecordingAdapter(
          (options, body) => _redirect('javascript:alert(1)'));
      clientWith('jsscheme', jsScheme);
      final jsResult = await hostHttp(
          _getMessage('https://example.test/js-scheme'), sourceKey: 'jsscheme') as Map<String, Object>;
      expect(jsResult['status'], 302);
      expect(jsScheme.sent, hasLength(1));
      expect(
        LogManager.logs.any((log) =>
            log.title == 'JS网络' && log.content.contains('无法跟随的 Location')),
        isTrue,
      );
    });

    test('4xx 不抛异常：状态码与响应体原样交给源', () async {
      clientWith(
          'e401',
          _RecordingAdapter(
              (options, body) => _response('need login', status: 401)));
      final result = await hostHttp(
          _getMessage('https://example.test/private'), sourceKey: 'e401') as Map<String, Object>;
      expect(result['status'], 401);
      expect('${result['body']}', 'need login');
    });
  });

  group('诊断日志与噪声控制', () {
    test('无 Cookie 的普通请求：日志带 cookie=0 / status / bytes，且不打 cookie 头', () async {
      clientWith(
          'plain',
          _RecordingAdapter((options, body) => _response(
              '<html><body>hello</body></html>',
              headers: <String, String>{'content-type': 'text/html'})));
      await hostHttp(
          _getMessage('https://example.test/page'), sourceKey: 'plain');
      final logs = LogManager.logs
          .where((log) => log.title == 'JS网络')
          .map((log) => log.content)
          .toList();
      expect(logs, hasLength(2));
      expect(logs[0], 'plain GET https://example.test/page cookie=0');
      expect(logs[1], startsWith('plain 200 https://example.test/page'));
      expect(logs[1], contains('bytes='));
      expect(logs[1], contains('redirects=0'));
      expect(logs[1], contains('options=0'));
    });

    test('fetchBytes：跟随重定向但不刷每请求 INFO（只留重定向跳）', () async {
      final adapter = _RecordingAdapter((options, body) {
        if (options.uri.path == '/img') return _redirect('/real.png');
        return ResponseBody.fromBytes(
          <int>[1, 2, 3],
          200,
          headers: <String, List<String>>{
            'content-type': <String>['image/png'],
          },
        );
      });
      clientWith('img', adapter);

      final result = await hostHttp(<String, Object?>{
        'action': 'fetchBytes',
        'url': 'https://example.test/img',
      }, sourceKey: 'img') as Map<String, Object>;

      expect(result['status'], 200);
      expect(result['body'], <int>[1, 2, 3]);
      expect(adapter.sent, hasLength(2));
      final logs = LogManager.logs
          .where((log) => log.title == 'JS网络')
          .map((log) => log.content)
          .toList();
      expect(logs, hasLength(1));
      expect(logs.single,
          contains('302 https://example.test/img -> https://example.test/real.png'));
    });

    test('网络失败：日志含 URL 与错误摘要，不泄漏 Cookie 值', () async {
      await cookieJarFor('fail').saveFromResponse(
        Uri.parse('https://example.test/'),
        <Cookie>[Cookie('PHPSESSID', 'SECRET_FAIL')],
      );
      final adapter = _RecordingAdapter((options, body) {
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.connectionError,
          message: '连接被拒绝',
        );
      });
      clientWith('fail', adapter);

      await expectLater(
        hostHttp(_getMessage('https://example.test/fail'), sourceKey: 'fail'),
        throwsA(isA<StateError>()),
      );
      final logs = LogManager.logs
          .where((log) => log.title == 'JS网络')
          .map((log) => log.content)
          .join('\n');
      expect(logs, contains('失败'));
      expect(logs, contains('https://example.test/fail'));
      expect(logs, contains('type='));
      expect(logs, contains('连接被拒绝'));
      expect(logs, isNot(contains('SECRET_FAIL')));
    });
  });

  group('真实本地 HttpServer 端到端', () {
    test('302 的 Set-Cookie 下一跳即生效（每跳都重跑 CookieManager）', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final seen = <String>[];
      final subscription = server.listen((request) async {
        seen.add('${request.uri.path}|'
            '${request.headers.value(HttpHeaders.cookieHeader) ?? ''}');
        if (request.uri.path == '/start') {
          request.response.statusCode = HttpStatus.found;
          request.response.headers
              .add(HttpHeaders.setCookieHeader, 'SID=SECRET_REAL; Path=/');
          request.response.headers.set(HttpHeaders.locationHeader, '/final');
        } else {
          request.response.statusCode = HttpStatus.ok;
          request.response.write('ok');
        }
        await request.response.close();
      });
      try {
        usedKeys.add('real');
        final result = await hostHttp(
          _getMessage('http://127.0.0.1:${server.port}/start'),
          sourceKey: 'real',
        ) as Map<String, Object>;

        expect(result['status'], 200);
        expect('${result['body']}', 'ok');
        // 第一跳没有 Cookie；302 带 Set-Cookie，第二跳应重新读 jar 并带上。
        // 旧实现（Dart 内部跟 302）第二跳拿不到 Set-Cookie，这里会是空。
        expect(seen, <String>[
          '/start|',
          '/final|SID=SECRET_REAL',
        ]);
        final logs = LogManager.logs
            .where((log) => log.title == 'JS网络')
            .map((log) => log.content)
            .join('\n');
        expect(logs, contains('redirects=1'));
        expect(logs, contains('cookie=1'));
        expect(logs, isNot(contains('SECRET_REAL')));
      } finally {
        await subscription.cancel();
        await server.close(force: true);
      }
    });
  });
}
