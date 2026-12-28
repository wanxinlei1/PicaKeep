/// 87 计划阶段1：EH igneous 网络层（纯函数 + `EhNetwork.fetchIgneous`）测试。
///
/// 纯函数组不依赖 App；fetch 组通过 `EhNetwork().dioFactoryOverride` 注入
/// `_ReplayAdapter` 回放响应，不联网、不走 `RetryHttpClientAdapter`。
///
/// harness 参考 `test/eh_list_page_guard_test.dart`（PathProvider 替身 +
/// sqlite3.dll override + `App.init`），并补 `ComicSource.init()`（`App.init`
/// 不注册内置源，`sourceEnabled` 门禁用例需要 `ComicSource.require`）。
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/network/eh_network/eh_igneous.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/eh_cookie_management_view.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

/// 可配置响应、记录请求的替身适配器。
///
/// 不能用 `eh_list_page_guard_test.dart` 的 `_FixedWire`：它不支持自定义
/// 响应头也不记录请求，而本组用例要断言 `set-cookie`、请求头与请求次数。
class _ReplayAdapter implements HttpClientAdapter {
  _ReplayAdapter({
    this.statusCode = 200,
    this.body = '',
    List<String>? setCookieHeaders,
    this.throwError,
  }) : setCookieHeaders = setCookieHeaders ?? const [];

  final int statusCode;
  final String body;
  final List<String> setCookieHeaders;
  final Object? throwError;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    final error = throwError;
    if (error != null) throw error;
    return ResponseBody.fromString(
      this.body,
      statusCode,
      headers: {
        if (setCookieHeaders.isNotEmpty) 'set-cookie': setCookieHeaders,
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> originalSettings;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  EhNetwork net() => EhNetwork();

  void saveCookie(String host, String name, String value, {String? domain}) {
    net().cookieJar.saveFromResponse(
      Uri.parse('https://$host/'),
      [
        Cookie(name, value)
          ..domain = domain ?? host
          ..path = '/',
      ],
    );
  }

  List<Cookie> cookiesFor(String host) =>
      net().cookieJar.loadForRequest(Uri.parse('https://$host/'));

  String? storedValue(String host, String name) {
    final matches = cookiesFor(host).where((cookie) => cookie.name == name);
    return matches.isEmpty ? null : matches.last.value;
  }

  void seedIpbCookies({String host = 'e-hentai.org'}) {
    saveCookie(host, 'ipb_member_id', '12345');
    saveCookie(host, 'ipb_pass_hash', 'abcdef');
  }

  Future<Res<bool>> runFetch(_ReplayAdapter adapter, {bool force = false}) {
    net().dioFactoryOverride =
        (options) => Dio(options)..httpClientAdapter = adapter;
    return net().fetchIgneous(force: force);
  }

  setUpAll(() async {
    if (Platform.isWindows) {
      open.overrideFor(
        OperatingSystem.windows,
        () => DynamicLibrary.open(
          p.join(Directory.current.path, 'windows', 'sqlite3.dll'),
        ),
      );
    }
    root = Directory.systemTemp.createTempSync('eh_igneous_fetch_');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${root.path}/data');
    await ComicSource.init();
    originalSettings = List<String>.of(appdata.settings);
    // 显式选表站，避免依赖运行环境的历史设置值（ehBaseUrl 影响快照刷新）。
    appdata.settings[20] = '0';
  });

  setUp(() {
    net().dioFactoryOverride = null;
    // 每个用例从干净 jar 开始：deleteUri 覆盖 host 与父域两条记录。
    net().cookieJar.deleteUri(Uri.parse('https://e-hentai.org/'));
    net().cookieJar.deleteUri(Uri.parse('https://exhentai.org/'));
    appdata.settings[20] = '0';
  });

  tearDown(() {
    net().dioFactoryOverride = null;
  });

  tearDownAll(() async {
    net().dioFactoryOverride = null;
    net().cookieJar.dispose();
    appdata.settings = originalSettings;
    PathProviderPlatform.instance = originalPaths;
    await root.delete(recursive: true);
  });

  // ---------------------------------------------------------------------
  // 纯函数组
  // ---------------------------------------------------------------------

  test('isUsableEhIgneous：空值 / mystery / null 不可用，普通值可用', () {
    for (final value in <String?>[
      null,
      '',
      ' ',
      'mystery',
      'Mystery',
      'MYSTERY',
      'null',
      'NULL',
    ]) {
      expect(isUsableEhIgneous(value), isFalse, reason: 'value=$value');
    }
    expect(isUsableEhIgneous('abc123'), isTrue);
    expect(isUsableEhIgneous('  abc123  '), isTrue);
  });

  test('igneousValueFromSetCookieHeaders：手工切分 name=value，空值不取', () {
    expect(
      igneousValueFromSetCookieHeaders(
        ['igneous=mystery; Max-Age=43200; domain=.exhentai.org'],
      ),
      'mystery',
    );
    expect(
      igneousValueFromSetCookieHeaders(
        ['foo=bar; path=/', 'igneous=abc123; path=/; secure'],
      ),
      'abc123',
    );
    expect(
      igneousValueFromSetCookieHeaders(['foo=bar; path=/']),
      isNull,
    );
    expect(
      igneousValueFromSetCookieHeaders(['igneous=; path=/']),
      isNull,
    );
    expect(igneousValueFromSetCookieHeaders([]), isNull);
  });

  test('mergeEhIgneousCandidate：四分支且不修改入参', () {
    final candidate = <String, String>{'ipb_member_id': 'id'};

    // 候选有值：不覆盖。
    expect(
      mergeEhIgneousCandidate(
        candidate: {'igneous': 'new'},
        stored: 'old',
      )['igneous'],
      'new',
    );

    // 候选无值 + 旧值可用：合并旧值。
    final merged = mergeEhIgneousCandidate(candidate: candidate, stored: 'old');
    expect(merged['igneous'], 'old');
    expect(candidate.containsKey('igneous'), isFalse, reason: '不得修改入参');

    // 旧值 mystery：不合并。
    final mystery =
        mergeEhIgneousCandidate(candidate: candidate, stored: 'mystery');
    expect(mystery.containsKey('igneous'), isFalse);

    // 旧值 null：不合并。
    final nullStored =
        mergeEhIgneousCandidate(candidate: candidate, stored: null);
    expect(nullStored.containsKey('igneous'), isFalse);
  });

  test('ehIgneousName 与页面层 kEhIgneousCookieName 常量一致', () {
    expect(ehIgneousName, kEhIgneousCookieName);
  });

  test('readStoredEhCookie：preferredHost 优先、跨域回落、同 host 取最后一个', () {
    // 两域都有值：preferredHost 决定先读哪个域。
    saveCookie('e-hentai.org', 'igneous', 'eh-value');
    saveCookie('exhentai.org', 'igneous', 'ex-value');
    expect(
      readStoredEhIgneous(net().cookieJar, preferredHost: 'exhentai.org'),
      'ex-value',
    );
    expect(
      readStoredEhIgneous(net().cookieJar, preferredHost: 'e-hentai.org'),
      'eh-value',
    );
    // 无 preferredHost：按 e-hentai.org → exhentai.org 顺序回落。
    expect(readStoredEhIgneous(net().cookieJar), 'eh-value');

    // preferredHost 域无值 → 回落另一域。
    net().cookieJar.deleteUri(Uri.parse('https://e-hentai.org/'));
    expect(
      readStoredEhIgneous(net().cookieJar, preferredHost: 'e-hentai.org'),
      'ex-value',
    );

    // 同一 host 下 host 域与 .domain 父域并存：取列表中最后一个（父域）。
    net().cookieJar.deleteUri(Uri.parse('https://exhentai.org/'));
    saveCookie('e-hentai.org', 'igneous', 'host-value');
    net().cookieJar.saveFromResponse(
      Uri.parse('https://www.e-hentai.org/'),
      [
        Cookie('igneous', 'parent-value')
          ..domain = '.e-hentai.org'
          ..path = '/',
      ],
    );
    expect(storedValue('e-hentai.org', 'igneous'), 'parent-value');
    expect(
      readStoredEhIgneous(net().cookieJar, preferredHost: 'e-hentai.org'),
      'parent-value',
    );
  });

  // ---------------------------------------------------------------------
  // fetchIgneous 组
  // ---------------------------------------------------------------------

  test('fetchIgneous 成功：双域落库且 EhNetwork().igneous 快照更新', () async {
    seedIpbCookies();
    final adapter = _ReplayAdapter(
      statusCode: 200,
      body: '<html><body>exhentai home</body></html>',
      setCookieHeaders: [
        'igneous=abc123; Max-Age=43200; domain=.exhentai.org; path=/',
      ],
    );

    final res = await runFetch(adapter);

    expect(res.error, isFalse, reason: res.errorMessage ?? '');
    expect(storedValue('e-hentai.org', 'igneous'), 'abc123');
    expect(storedValue('exhentai.org', 'igneous'), 'abc123');
    expect(net().igneous, 'abc123');

    // §7-3 第 4 个断言：切到里站后，后续请求的 cookie 头必须带上新 igneous。
    // 成功路径已 `getCookies(true)`，按当前站点（里站）重建 `cookiesStr` 快照。
    appdata.settings[20] = '1';
    await net().getCookies(true);
    expect(net().cookiesStr, contains('igneous=abc123'));
    expect(
      net().galleryHeaders('https://exhentai.org/g/1/abc/')['Cookie'],
      contains('igneous=abc123'),
    );
  });

  test('fetchIgneous mystery：不落库且提示受限/mystery', () async {
    seedIpbCookies();
    final adapter = _ReplayAdapter(
      body: '',
      setCookieHeaders: [
        'igneous=mystery; Max-Age=43200; domain=.exhentai.org; path=/',
      ],
    );

    final res = await runFetch(adapter);

    expect(res.error, isTrue);
    expect(res.errorCode, ResErrorCode.accessDenied);
    final message = res.errorMessageWithoutNull;
    expect(
      message.contains('mystery') || message.contains('受限'),
      isTrue,
      reason: message,
    );
    expect(storedValue('e-hentai.org', 'igneous'), isNull);
    expect(storedValue('exhentai.org', 'igneous'), isNull);
  });

  test('fetchIgneous 空正文且无 set-cookie：不落库', () async {
    seedIpbCookies();
    final adapter = _ReplayAdapter(body: '', setCookieHeaders: const []);

    final res = await runFetch(adapter);

    expect(res.error, isTrue);
    expect(res.errorCode, ResErrorCode.accessDenied);
    expect(storedValue('e-hentai.org', 'igneous'), isNull);
    expect(storedValue('exhentai.org', 'igneous'), isNull);
  });

  test('fetchIgneous 适配器异常：network 错误且 jar 不变', () async {
    seedIpbCookies();
    final adapter = _ReplayAdapter(throwError: Exception('boom'));

    final res = await runFetch(adapter);

    expect(res.error, isTrue);
    expect(res.errorCode, ResErrorCode.network);
    expect(res.errorMessageWithoutNull, contains('获取 igneous 失败'));
    expect(storedValue('e-hentai.org', 'igneous'), isNull);
    expect(storedValue('exhentai.org', 'igneous'), isNull);
  });

  test('fetchIgneous force=false 且已有可用值：直接成功且不发请求', () async {
    saveCookie('e-hentai.org', 'igneous', 'old-value');
    final adapter = _ReplayAdapter(body: '<html>should not be used</html>');

    final res = await runFetch(adapter);

    expect(res.error, isFalse, reason: res.errorMessage ?? '');
    expect(adapter.requests, isEmpty);
  });

  test('fetchIgneous 请求头：含 nw/ipb、不含旧 igneous、UA 为 ehUA', () async {
    seedIpbCookies();
    saveCookie('e-hentai.org', 'igneous', 'old-value');
    final adapter = _ReplayAdapter(
      body: '<html><body>ok</body></html>',
      setCookieHeaders: ['igneous=new-value; path=/'],
    );

    final res = await runFetch(adapter, force: true);

    expect(res.error, isFalse, reason: res.errorMessage ?? '');
    final request = adapter.requests.single;
    final cookieHeader = request.headers['cookie'].toString();
    expect(cookieHeader, contains('nw=1'));
    expect(cookieHeader, contains('ipb_member_id=12345'));
    expect(cookieHeader, contains('ipb_pass_hash=abcdef'));
    expect(cookieHeader, isNot(contains('igneous')));
    expect(request.headers['user-agent'], EhNetwork.ehUA);
  });

  test('fetchIgneous force=true 且已有可用值：仍发请求并覆盖', () async {
    seedIpbCookies();
    saveCookie('e-hentai.org', 'igneous', 'old-value');
    final adapter = _ReplayAdapter(
      body: '<html><body>ok</body></html>',
      setCookieHeaders: ['igneous=forced-new; path=/'],
    );

    final res = await runFetch(adapter, force: true);

    expect(res.error, isFalse, reason: res.errorMessage ?? '');
    expect(adapter.requests, hasLength(1));
    expect(storedValue('e-hentai.org', 'igneous'), 'forced-new');
    expect(storedValue('exhentai.org', 'igneous'), 'forced-new');
  });

  test('fetchIgneous sourceEnabled=false：返回停用错误且不发请求', () async {
    final source = ComicSource.require('ehentai');
    await ComicSourcePreferences.setEnabled(source, false);
    addTearDown(() async {
      await ComicSourcePreferences.setEnabled(source, true);
    });
    final adapter = _ReplayAdapter(body: '<html><body>ok</body></html>');

    final res = await runFetch(adapter);

    expect(res.error, isTrue);
    expect(res.errorMessageWithoutNull, contains('漫画源已停用'));
    expect(adapter.requests, isEmpty);
  });
}
