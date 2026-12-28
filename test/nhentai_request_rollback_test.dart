/// 内置 NHentai 回滚后的请求形态与诊断日志测试。
///
/// 背景（2026-12-15 真机 A/B，见 114 §10）：同一时段、同一节点、同一 URL
/// `/g/507064/`，旧版（Dart 默认 UA + 只有 Accept/Accept-Language/Referer，登录
/// 不保留 `cf_clearance`）能打开；新版显式浏览器 UA + `Sec-Fetch-*` / Client Hints
/// 后 `/g/` 反被 CF 403 挑战（`api/v2/*` 仍通过），WebView 新 clearance 也无效。
/// 因此回滚 §8/§9 的浏览器 UA/头，恢复旧版请求特征；保留诊断日志与 CF 归类。
///
/// 本文件锁定：
/// 1. `init()` 的 BaseOptions 只有 Accept / Accept-Language / Referer，不设
///    User-Agent 或浏览器头；
/// 2. 页面/API 请求都不带显式 `user-agent`、`sec-fetch-*`、`sec-ch-ua*`、
///    `upgrade-insecure-requests`；`/api/` 也不再改用 JSON Accept；
/// 3. `implicitData[3]` 的登录 UA 不再影响请求 UA；只有旧 `cf_clearance` 残留时
///    `CloudflareInterceptor` 的公共逻辑会回填 UA，日志 `ua=` 如实反映实际类别；
/// 4. `[NH Request]` / `[NH Cloudflare]` / `[NH Login]` 诊断字段与不泄露约束。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/online_source_error/online_source_error_hints.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/pages/online_comic/nhentai_login_page.dart';
import 'package:sqlite3/open.dart';

/// 真机 WebView 实际 UA（`webview.dart` 显式设置的 121 字符 UA；日志 `uaLen=121`
/// 与之一致）：Chrome/149 Android 14 Mobile。
const _webviewUA =
    'Mozilla/5.0 (Linux; Android 14; Mobile) AppleWebKit/537.36'
    ' (KHTML, like Gecko) Chrome/149.0.7827.201 Mobile Safari/537.36';

/// 旧版 BaseOptions 的三个头（回滚基准，见 114 §10）。
const _oldAccept =
    'text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,'
    'image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7';
const _oldAcceptLanguage =
    'zh-CN,zh-TW;q=0.9,zh;q=0.8,en-US;q=0.7,en;q=0.6';

/// 不触网的 Dio 适配器：记录每个请求的 [RequestOptions]，按 [respond] 返回。
class _RecordingAdapter implements HttpClientAdapter {
  _RecordingAdapter(this.respond);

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

ResponseBody _ok(RequestOptions _) => ResponseBody.fromString('ok', 200, headers: {
      Headers.contentTypeHeader: [Headers.textPlainContentType],
    });

/// CF 5 秒盾：403 + `cf-mitigated: challenge`（[CloudflareInterceptor] 只认这个头）。
ResponseBody _challenge(RequestOptions _) => ResponseBody.fromString(
      '<html><title>Just a moment...</title></html>',
      403,
      headers: {
        Headers.contentTypeHeader: [Headers.textPlainContentType],
        'cf-mitigated': ['challenge'],
      },
    );

/// 普通 403（无 `cf-mitigated`）：不应被当成挑战。
ResponseBody _plainForbidden(RequestOptions _) => ResponseBody.fromString(
      'forbidden',
      403,
      headers: {Headers.contentTypeHeader: [Headers.textPlainContentType]},
    );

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

  group('回滚后的请求形态（旧版特征）', () {
    late Directory directory;
    late SingleInstanceCookieJar jar;
    SingleInstanceCookieJar? originalInstance;
    late List<String> originalImplicitData;
    late NhentaiNetwork network;

    final uri = Uri.parse('https://nhentai.net/');
    Cookie seed(String name, String value) => Cookie(name, value)
      ..domain = '.nhentai.net'
      ..path = '/';

    setUp(() async {
      originalInstance = SingleInstanceCookieJar.instance;
      originalImplicitData = List<String>.of(appdata.implicitData);
      SingleInstanceCookieJar.instance = null;
      directory = await Directory.systemTemp.createTemp('nh_rollback_');
      jar = SingleInstanceCookieJar('${directory.path}/cookies.db');
      SingleInstanceCookieJar.instance = jar;
      network = NhentaiNetwork()
        ..cookieJar = null
        ..logged = false;
    });

    tearDown(() async {
      appdata.implicitData = List<String>.of(originalImplicitData);
      network.cookieJar = null;
      network.logged = false;
      jar.dispose();
      SingleInstanceCookieJar.instance = originalInstance;
      await directory.delete(recursive: true);
    });

    /// 走生产 `init()` 建出真实 dio（含 CookieManagerSql / CloudflareInterceptor
    /// / 链尾日志拦截器），再把底层适配器换成不触网的记录器。
    Future<_RecordingAdapter> initDio(
        [ResponseBody Function(RequestOptions)? respond]) async {
      await network.init();
      final adapter = _RecordingAdapter(respond ?? _ok);
      network.dio.httpClientAdapter = adapter;
      return adapter;
    }

    /// 断言请求头里没有任何浏览器特征头（回滚目标）。
    void expectNoBrowserHeaders(Map<String, dynamic> headers) {
      final names = headers.keys.map((key) => key.toLowerCase()).toSet();
      expect(names, isNot(contains('user-agent')),
          reason: '回滚后不显式设 User-Agent，由 Dart HttpClient 发默认 UA');
      expect(
        names.where((name) =>
            name.startsWith('sec-fetch-') ||
            name.startsWith('sec-ch-ua') ||
            name == 'upgrade-insecure-requests'),
        isEmpty,
        reason: '回滚后不再发 Sec-Fetch / Client Hints / Upgrade-Insecure-Requests',
      );
    }

    test('init() 的 BaseOptions 只有 Accept / Accept-Language / Referer', () async {
      // 即使 implicitData[3] 里存着 WebView UA，也不再写进 BaseOptions。
      appdata.implicitData[3] = _webviewUA;
      await network.init();

      final headers = network.dio.options.headers;
      expect(headers.keys.map((key) => key.toLowerCase()).toSet(),
          {'accept', 'accept-language', 'referer'});
      expect(headers['Accept'], _oldAccept);
      expect(headers['Accept-Language'], _oldAcceptLanguage);
      expect(headers['Referer'], 'https://nhentai.net/');
      expectNoBrowserHeaders(headers);
    });

    test('页面 GET 不带显式 UA/浏览器头；日志 ua=dart 且 headers 可自证', () async {
      appdata.implicitData[3] = _webviewUA;
      jar.saveFromResponse(uri, [
        seed('access_token', 'secret-access-token'),
        seed('csrftoken', 'secret-csrf'),
      ]);
      final adapter = await initDio();

      final res = await network.get('https://nhentai.net/g/523003/');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      final sent = adapter.requests.single.headers;
      expectNoBrowserHeaders(sent);
      // 旧版 BaseOptions 的三个头仍在；页面请求不因 `/g/` 或 UA 改变 Accept。
      expect(sent['accept'], _oldAccept);
      expect(sent['accept-language'], _oldAcceptLanguage);
      expect(sent['referer'], 'https://nhentai.net/');
      expect('${sent['cookie']}', contains('access_token=secret-access-token'));

      final log = LogManager.logs
          .singleWhere((log) => log.title == 'NH Request');
      expect(log.level, LogLevel.info);
      expect(
        log.content,
        'nh request url=https://nhentai.net/g/523003/ ua=dart cf=false '
        'method=GET headers=[accept, accept-language, cookie, referer]',
      );
      // 只打类别/header 名：UA 全文与 cookie 值绝不出现。
      expect(log.content, isNot(contains(_webviewUA)));
      expect(log.content, isNot(contains('secret-access-token')));
      expect(log.content, isNot(contains('secret-csrf')));
    });

    test('登录后 implicitData[3] 更新不再影响请求 UA（不陈旧、不注入）', () async {
      appdata.implicitData[3] = webUA;
      final adapter = await initDio();

      await network.get('https://nhentai.net/g/1/');
      appdata.implicitData[3] = _webviewUA;
      await network.get('https://nhentai.net/g/2/');

      expect(adapter.requests, hasLength(2));
      for (final sent in adapter.requests) {
        expectNoBrowserHeaders(sent.headers);
        expect(sent.headers['accept'], _oldAccept);
      }
      final requestLogs = LogManager.logs
          .where((log) => log.title == 'NH Request')
          .toList();
      expect(requestLogs, hasLength(2));
      // 两次都是 Dart 默认 UA；不会再因 implicitData[3] 变化而改写请求头。
      for (final log in requestLogs) {
        expect(log.content, contains('ua=dart cf=false'));
      }
    });

    test('API GET/POST 同样不带浏览器头，Accept 保持旧版导航值', () async {
      appdata.implicitData[3] = _webviewUA;
      jar.saveFromResponse(uri, [seed('access_token', 'secret-access-token')]);
      final adapter = await initDio();

      final res =
          await network.get('https://nhentai.net/api/v2/galleries?page=1');

      expect(res.error, isFalse, reason: res.errorMessage ?? '');
      var sent = adapter.requests.single.headers;
      expectNoBrowserHeaders(sent);
      // 回滚删除了 `/api/` 的 JSON Accept 改写，沿用 BaseOptions 的导航 Accept。
      expect(sent['accept'], _oldAccept);
      expect(sent['accept-language'], _oldAcceptLanguage);
      expect(sent['referer'], 'https://nhentai.net/');
      final getLog =
          LogManager.logs.lastWhere((log) => log.title == 'NH Request');
      expect(
        getLog.content,
        'nh request url=https://nhentai.net/api/v2/galleries?page=1 '
        'ua=dart cf=false method=GET '
        'headers=[accept, accept-language, cookie, referer]',
      );

      // 旧版收藏回退 POST：调用方显式头保留，不额外补 Sec-Fetch / UA。
      final postRes = await network.post(
        'https://nhentai.net/api/gallery/1/favorite',
        null,
        {
          'Referer': 'https://nhentai.net/g/1',
          'X-Csrftoken': 'secret-csrf-token',
          'X-Requested-With': 'XMLHttpRequest',
        },
      );

      expect(postRes.error, isFalse, reason: postRes.errorMessage ?? '');
      sent = adapter.requests.last.headers;
      expectNoBrowserHeaders(sent);
      expect(sent['accept'], _oldAccept);
      expect(sent['referer'], 'https://nhentai.net/g/1');
      expect(sent['x-csrftoken'], 'secret-csrf-token');
      expect(sent['x-requested-with'], 'XMLHttpRequest');
      final postLog =
          LogManager.logs.lastWhere((log) => log.title == 'NH Request');
      expect(
        postLog.content,
        'nh request url=https://nhentai.net/api/gallery/1/favorite '
        'ua=dart cf=false method=POST '
        'headers=[accept, accept-language, cookie, referer, x-csrftoken, '
        'x-requested-with]',
      );
      // 头值不落日志（csrf / XHR 值不得出现）。
      expect(postLog.content, isNot(contains('secret-csrf-token')));
      expect(postLog.content, isNot(contains('XMLHttpRequest')));
    });
  });

  group('保留的诊断日志（ua= 为实际请求 UA 类别）', () {
    late Directory directory;
    late SingleInstanceCookieJar jar;
    SingleInstanceCookieJar? originalInstance;
    late List<String> originalImplicitData;
    late NhentaiNetwork network;

    final uri = Uri.parse('https://nhentai.net/');
    Cookie seed(String name, String value) => Cookie(name, value)
      ..domain = '.nhentai.net'
      ..path = '/';

    setUp(() async {
      originalInstance = SingleInstanceCookieJar.instance;
      originalImplicitData = List<String>.of(appdata.implicitData);
      SingleInstanceCookieJar.instance = null;
      directory = await Directory.systemTemp.createTemp('nh_diag_');
      jar = SingleInstanceCookieJar('${directory.path}/cookies.db');
      SingleInstanceCookieJar.instance = jar;
      network = NhentaiNetwork()
        ..cookieJar = null
        ..logged = false;
    });

    tearDown(() async {
      appdata.implicitData = List<String>.of(originalImplicitData);
      network.cookieJar = null;
      network.logged = false;
      jar.dispose();
      SingleInstanceCookieJar.instance = originalInstance;
      await directory.delete(recursive: true);
    });

    Future<_RecordingAdapter> initDio(
        [ResponseBody Function(RequestOptions)? respond]) async {
      await network.init();
      final adapter = _RecordingAdapter(respond ?? _ok);
      network.dio.httpClientAdapter = adapter;
      return adapter;
    }

    test('uaSourceOf 分类：空/Dart → dart，webUA → webUA，其它浏览器 UA → webview',
        () {
      expect(NhentaiNetwork.uaSourceOf(''), 'dart');
      expect(NhentaiNetwork.uaSourceOf('   '), 'dart');
      expect(NhentaiNetwork.uaSourceOf('Dart/3.11 (dart:io)'), 'dart');
      expect(NhentaiNetwork.uaSourceOf(webUA), 'webUA');
      expect(NhentaiNetwork.uaSourceOf(_webviewUA), 'webview');
      expect(NhentaiNetwork.uaSourceOf('Mozilla/5.0 other'), 'webview');
    });

    test('非挑战失败：补 status/cfMitigated/ua/cf，ua=dart 且不泄露值', () async {
      appdata.implicitData[3] = _webviewUA;
      jar.saveFromResponse(uri, [seed('access_token', 'secret-access-token')]);
      await initDio(_plainForbidden);

      final res = await network.get('https://nhentai.net/g/1/');

      expect(res.error, isTrue);
      expect(res.statusCode, 403);
      final requestLogs =
          LogManager.logs.where((log) => log.title == 'NH Request').toList();
      expect(requestLogs, hasLength(2), reason: '一条请求前 + 一条失败');
      final failLine = requestLogs.last;
      expect(failLine.level, LogLevel.warning);
      expect(
        failLine.content,
        'nh fail url=https://nhentai.net/g/1/ status=403 cfMitigated=false '
        'ua=dart cf=false method=GET type=badResponse',
      );
      expect(failLine.content, isNot(contains(_webviewUA)));
      expect(failLine.content, isNot(contains('secret-access-token')));
    });

    test('CF 挑战（无 clearance）：NH Cloudflare 日志带 method/ua=dart/cf=false',
        () async {
      appdata.implicitData[3] = _webviewUA;
      jar.saveFromResponse(uri, [seed('access_token', 'secret-access-token')]);
      await initDio(_challenge);

      final res = await network.get('https://nhentai.net/g/523003/');

      expect(res.error, isTrue);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiChallenge);
      expect(res.statusCode, 403);
      final challengeLogs = LogManager.logs
          .where((log) => log.title == 'NH Cloudflare')
          .toList();
      expect(challengeLogs, hasLength(1));
      final line = challengeLogs.single;
      expect(line.level, LogLevel.warning);
      expect(
        line.content,
        'kind=challenge url=https://nhentai.net/g/523003/ status=403 '
        'cfMitigated=true method=GET ua=dart cf=false',
      );
      expect(line.content, isNot(contains(_webviewUA)));
      expect(line.content, isNot(contains('secret-access-token')));
    });

    test('旧 clearance 残留：CloudflareInterceptor 回填 UA，两处日志的 ua 都如实为 webview',
        () async {
      // 回滚后正常登录会清掉 clearance；这里模拟用户升级后尚未重登的过渡态：
      // jar 仍有旧 cf_clearance，公共 CloudflareInterceptor 会按 implicitData[3]
      // 回填 UA。日志必须反映「实际发出」的 UA 类别，而不是一律写 dart。
      appdata.implicitData[3] = _webviewUA;
      jar.saveFromResponse(uri, [
        seed('access_token', 'secret-access-token'),
        seed('cf_clearance', 'secret-clearance-value'),
      ]);
      final adapter = await initDio(_challenge);

      final res = await network.get('https://nhentai.net/g/523003/');

      expect(res.error, isTrue);
      expect(res.errorMessage, OnlineSourceErrorHints.nhentaiChallenge);
      expect(res.statusCode, 403);

      final sent = adapter.requests.single.headers;
      expect('${sent['cookie']}',
          contains('cf_clearance=secret-clearance-value'));
      // 这是公共拦截器行为，不是内置源显式加头；日志需如实显示。
      expect(sent['user-agent'], _webviewUA);
      expect(
        sent.keys.map((key) => key.toLowerCase()).where(
              (name) =>
                  name.startsWith('sec-fetch-') || name.startsWith('sec-ch-ua'),
            ),
        isEmpty,
      );

      final requestLine =
          LogManager.logs.firstWhere((log) => log.title == 'NH Request');
      expect(
        requestLine.content,
        'nh request url=https://nhentai.net/g/523003/ ua=webview cf=true '
        'method=GET headers=[accept, accept-language, cookie, referer, '
        'user-agent]',
      );
      final challengeLine =
          LogManager.logs.singleWhere((log) => log.title == 'NH Cloudflare');
      expect(
        challengeLine.content,
        'kind=challenge url=https://nhentai.net/g/523003/ status=403 '
        'cfMitigated=true method=GET ua=webview cf=true',
      );
      for (final log in [requestLine, challengeLine]) {
        expect(log.content, isNot(contains(_webviewUA)));
        expect(log.content, isNot(contains('secret-clearance-value')));
        expect(log.content, isNot(contains('secret-access-token')));
      }
    });

    test('旧 clearance 残留 + implicitData[3]=webUA：日志 ua=webUA（三类齐全）',
        () async {
      appdata.implicitData[3] = webUA;
      jar.saveFromResponse(uri, [
        seed('access_token', 'secret-access-token'),
        seed('cf_clearance', 'secret-clearance-value'),
      ]);
      await initDio(_challenge);

      final res = await network.get('https://nhentai.net/g/523003/');

      expect(res.error, isTrue);
      final requestLine =
          LogManager.logs.firstWhere((log) => log.title == 'NH Request');
      expect(
        requestLine.content,
        'nh request url=https://nhentai.net/g/523003/ ua=webUA cf=true '
        'method=GET headers=[accept, accept-language, cookie, referer, '
        'user-agent]',
      );
      final challengeLine =
          LogManager.logs.singleWhere((log) => log.title == 'NH Cloudflare');
      expect(
        challengeLine.content,
        'kind=challenge url=https://nhentai.net/g/523003/ status=403 '
        'cfMitigated=true method=GET ua=webUA cf=true',
      );
      expect(requestLine.content, isNot(contains(webUA)));
      expect(challengeLine.content, isNot(contains(webUA)));
    });
  });

  group('NH Login 诊断格式（只含 cookie 名与 UA 类别/长度）', () {
    test('WebView 拿到 cf_clearance：候选摘要输出名称列表与 cfFromWebview=true', () {
      final line = nhentaiLoginCandidateDiag(
        cookieNames: [
          'refresh_token',
          'access_token',
          'cf_clearance',
          'csrftoken',
        ],
        userAgent: _webviewUA,
      );

      expect(
        line,
        'webview cookies=[access_token, cf_clearance, csrftoken, '
        'refresh_token] cfFromWebview=true ua=webview '
        'uaLen=${_webviewUA.length}',
      );
      expect(line, isNot(contains(_webviewUA)));
    });

    test('WebView 未拿到 cf_clearance（未被挑战）：cfFromWebview=false', () {
      final line = nhentaiLoginCandidateDiag(
        cookieNames: ['refresh_token', 'access_token'],
        userAgent: _webviewUA,
      );

      expect(line, contains('webview cookies=[access_token, refresh_token]'));
      expect(line, contains('cfFromWebview=false'));
      expect(line, contains('ua=webview'));
      expect(line, contains('uaLen=${_webviewUA.length}'));
      expect(line, isNot(contains('cf_clearance')));
      expect(line, isNot(contains(_webviewUA)));
    });

    test('WebView 未抓到 UA（空串）：ua=dart uaLen=0', () {
      final line = nhentaiLoginCandidateDiag(
        cookieNames: const ['access_token', 'refresh_token'],
        userAgent: '',
      );

      expect(line, contains('cfFromWebview=false'));
      expect(line, contains('ua=dart'));
      expect(line, contains('uaLen=0'));
    });

    test('落库摘要：cfInJar/cfCleared 正确，不再输出易误读为请求 UA 的 ua=', () {
      expect(
        nhentaiLoginJarDiag(['refresh_token', 'access_token'],
            cfCleared: true),
        'saved jar=[access_token, refresh_token] cfInJar=false cfCleared=true',
      );
      // 清理失败/旧值仍在时如实反映；失败标记由生产代码决定。
      expect(
        nhentaiLoginJarDiag(['cf_clearance', 'access_token']),
        'saved jar=[access_token, cf_clearance] cfInJar=true',
      );
      expect(
        nhentaiLoginJarDiag(['access_token'], cfCleared: false),
        'saved jar=[access_token] cfInJar=false cfCleared=false',
      );
      for (final line in [
        nhentaiLoginJarDiag(['access_token'], cfCleared: true),
        nhentaiLoginJarDiag(['access_token']),
      ]) {
        expect(line, isNot(contains('ua=')),
            reason: '落库摘要不再输出 UA（请求实际 UA 看 [NH Request]）');
      }
    });
  });
}
