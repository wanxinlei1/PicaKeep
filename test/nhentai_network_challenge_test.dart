/// NH 网络层对 Cloudflare 挑战的**归类**与公共 `CloudflareInterceptor` 行为测试。
///
/// 真机 2026-12-14：登录内置 NH 后进详情页仍被 403 `Just a moment...` 拦住，
/// 日志是「服务端返回异常状态：CloudflareException: https://nhentai.net/g/…」——
/// [CloudflareException] 虽然实现了 [DioException]，但 `response == null`、
/// `error` 指向自身，`get()` 的 catch 一条分支都不命中，最后落到
/// `describeNetworkError` 的 badResponse 分支，把「需要人机验证」说成「网络连接
/// 失败」。这里锁住三件事：
///
/// 1. `get()` / `post()` 把挑战归为 `nhentaiChallenge`（network + 403），
///    错误页据此显示「站点验证页」；
/// 2. 普通 403（没有 `cf-mitigated: challenge`）不会被误归成挑战；
/// 3. 请求 Cookie 含 `cf_clearance` 时，公共 [CloudflareInterceptor] 会把
///    `appdata.implicitData[3]` 的 UA 覆盖到请求头。**注意（114 §10 回滚后）**：
///    内置 NH 登录已恢复为**丢弃** `cf_clearance` 并在保存成功后清掉 jar 旧值，
///    请求也不再显式设 UA；本组用例仅锁定公共拦截器的既有契约（旧 clearance 残留
///    时仍会回填 UA），不再是内置 NH 的过盾方案。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/cloudflare.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:sqlite3/open.dart';

/// 不触网的 Dio 适配器：记录每个请求的 [RequestOptions]，按 [respond] 返回。
class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.respond);

  final ResponseBody Function(RequestOptions options) respond;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _challenge(RequestOptions _) => ResponseBody.fromString(
      '<html><title>Just a moment...</title></html>',
      403,
      headers: {
        Headers.contentTypeHeader: [Headers.textPlainContentType],
        // Cloudflare 5 秒盾的真实标记；CloudflareInterceptor 只认这个头。
        'cf-mitigated': ['challenge'],
      },
    );

/// 生产同构的 Dio：同一条 validateStatus + CloudflareInterceptor。
Dio _dioWith(ResponseBody Function(RequestOptions) respond) {
  final adapter = _FakeAdapter(respond);
  final dio = Dio(BaseOptions(
    validateStatus: (i) => i == 200 || i == 301 || i == 302 || i == 308,
  ));
  dio.httpClientAdapter = adapter;
  dio.interceptors.add(CloudflareInterceptor());
  return dio;
}

List<String> _logContents(String title) => LogManager.logs
    .where((log) => log.title == title)
    .map((log) => log.content)
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 本机 sqlite3 动态库随仓库放在 windows/ 下（与其它 cookie 持久化测试一致）。
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open(
      '${Directory.current.path}${Platform.pathSeparator}windows'
      '${Platform.pathSeparator}sqlite3.dll',
    ),
  );
  setUp(LogManager.clear);

  group('CF 挑战归类（get / post）', () {
    test('get() → nhentaiChallenge + network + 403，而不是「连接失败」', () async {
      final network = NhentaiNetwork.forTesting(dio: _dioWith(_challenge));

      final res = await network.get('https://nhentai.net/g/622086/');

      expect(res.error, isTrue);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiChallenge);
      expect(res.errorCode, ResErrorCode.network);
      expect(res.statusCode, 403);
      // 旧实现拼出的原文案：把 CF 挑战说成服务端异常状态。
      expect(res.errorMessage, isNot(contains('CloudflareException')));
      // 日志留痕：真实 URL 与 kind=challenge（MyLogInterceptor 拿不到 URL，
      // 因为 CloudflareException.requestOptions 是空 RequestOptions）。
      final logs = _logContents('NH Cloudflare');
      expect(logs, isNotEmpty);
      expect(logs.last, contains('kind=challenge'));
      expect(logs.last, contains('https://nhentai.net/g/622086/'));
    });

    test('post() 同样归类（收藏/取消收藏的旧版 CSRF 回退走这里）', () async {
      final network = NhentaiNetwork.forTesting(dio: _dioWith(_challenge));

      final res = await network.post(
        'https://nhentai.net/api/gallery/622086/favorite',
        null,
      );

      expect(res.error, isTrue);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiChallenge);
      expect(res.errorCode, ResErrorCode.network);
      expect(res.statusCode, 403);
    });

    test('普通 403（无 cf-mitigated: challenge）不被误判成人机验证', () async {
      final network = NhentaiNetwork.forTesting(
        dio: _dioWith(
          (_) => ResponseBody.fromString('forbidden', 403, headers: {
            Headers.contentTypeHeader: [Headers.textPlainContentType],
          }),
        ),
      );

      final res = await network.get('https://nhentai.net/g/622086/');

      expect(res.error, isTrue);
      expect(res.errorMessage, isNot(OnlineSourceErrorHints.nhentaiChallenge));
      expect(res.errorMessage, contains('服务端返回异常状态'));
    });

    test('注入 Dio 后正常 200 仍返回正文与状态码', () async {
      final network = NhentaiNetwork.forTesting(
        dio: _dioWith(
          (_) => ResponseBody.fromString('<html>ok</html>', 200, headers: {
            Headers.contentTypeHeader: [Headers.textPlainContentType],
          }),
        ),
      );

      final res = await network.get('https://nhentai.net/');

      expect(res.error, isFalse);
      expect(res.data, '<html>ok</html>');
      expect(res.statusCode, 200);
    });

    test('错误页归类：nhentaiChallenge → 「站点验证页」+ retry/web/copy', () async {
      final network = NhentaiNetwork.forTesting(dio: _dioWith(_challenge));
      final res = await network.get('https://nhentai.net/g/622086/');

      final error = describeOnlineSourceError(
        sourceKey: 'nhentai',
        context: OnlineSourceErrorContext.detail,
        rawMessage: res.errorMessageWithoutNull,
        errorCode: res.errorCode,
        statusCode: res.statusCode,
        itemId: '622086',
      );

      expect(error.kind, OnlineSourceErrorKind.pageMismatch);
      expect(error.variant, OnlineSourceErrorVariant.challenge);
      expect(error.title, '站点验证页');
      expect(
        error.actions,
        containsAll([
          OnlineSourceErrorAction.retry,
          OnlineSourceErrorAction.openWebDiagnostics,
          OnlineSourceErrorAction.copyDiagnostics,
        ]),
      );
      // 不再显示「服务端返回异常状态：CloudflareException…」这类网络文案。
      expect(error.message, isNot(contains('CloudflareException')));
      expect(error.message, contains('Cloudflare'));
    });
  });

  group('CloudflareInterceptor 的 clearance→UA 行为（公共契约）', () {
    late Directory directory;
    late CookieJarSql jar;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('nh_cf_ua_');
      jar = CookieJarSql('${directory.path}/cookies.db');
    });

    tearDown(() async {
      jar.dispose();
      await directory.delete(recursive: true);
    });

    /// 同生产：CookieManagerSql 先写 cookie 头，CloudflareInterceptor 再补 UA。
    (Dio, _FakeAdapter) dioWithJar() {
      final adapter = _FakeAdapter(
        (_) => ResponseBody.fromString('ok', 200, headers: {
          Headers.contentTypeHeader: [Headers.textPlainContentType],
        }),
      );
      final dio = Dio(BaseOptions(validateStatus: (i) => i == 200));
      dio.httpClientAdapter = adapter;
      dio.interceptors.add(CookieManagerSql(jar));
      dio.interceptors.add(CloudflareInterceptor());
      return (dio, adapter);
    }

    Cookie seed(String name, String value) => Cookie(name, value)
      ..domain = '.nhentai.net'
      ..path = '/';

    test('Cookie 含 cf_clearance → CloudflareInterceptor 用 implicitData[3] 覆盖 UA',
        () async {
      jar.saveFromResponse(Uri.parse('https://nhentai.net/'), [
        seed('access_token', 'token'),
        seed('cf_clearance', 'clearance-from-webview'),
      ]);
      final previousUa = appdata.implicitData[3];
      appdata.implicitData[3] = 'webview-ua';
      addTearDown(() => appdata.implicitData[3] = previousUa);

      final (dio, adapter) = dioWithJar();
      final res = await NhentaiNetwork.forTesting(dio: dio)
          .get('https://nhentai.net/g/1/');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      final sent = adapter.requests.single;
      expect('${sent.headers['cookie']}', contains('cf_clearance=clearance-from-webview'));
      expect(sent.headers['user-agent'], 'webview-ua');
    });

    test('Cookie 不含 cf_clearance → 不写 UA（回滚后内置请求即此形态）', () async {
      jar.saveFromResponse(Uri.parse('https://nhentai.net/'), [
        seed('access_token', 'token'),
      ]);
      final previousUa = appdata.implicitData[3];
      appdata.implicitData[3] = 'webview-ua';
      addTearDown(() => appdata.implicitData[3] = previousUa);

      final (dio, adapter) = dioWithJar();
      final res = await NhentaiNetwork.forTesting(dio: dio)
          .get('https://nhentai.net/g/1/');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      final sent = adapter.requests.single;
      expect('${sent.headers['cookie']}', isNot(contains('cf_clearance')));
      expect(sent.headers.containsKey('user-agent'), isFalse);
    });
  });
}
