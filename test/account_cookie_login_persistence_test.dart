import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/nhentai_network/nhentai_main_network.dart';
import 'package:picakeep/pages/accounts/account_operation_scope.dart';
import 'package:picakeep/pages/online_comic/account_webview_login.dart';
import 'package:picakeep/pages/online_comic/nhentai_login_page.dart';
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

class _CancelledBrowser implements AccountLoginWebview {
  _CancelledBrowser(this.onClosed);
  final VoidCallback onClosed;
  @override
  bool get requiresLoginTransition => false;
  @override
  Future<void> open() async {}
  @override
  void requestClose() => onClosed();
  @override
  void dispose() => onClosed();
}

class _TitleBrowser implements AccountLoginWebview {
  _TitleBrowser(this.onTitle, this.onClosed);
  final AccountLoginTitle onTitle;
  final VoidCallback onClosed;
  bool closed = false;
  @override
  bool get requiresLoginTransition => false;
  @override
  Future<void> open() async {}
  @override
  void requestClose() => finish();
  @override
  void dispose() => finish();
  void finish() {
    if (closed) return;
    closed = true;
    onClosed();
  }
}

class _Reader implements AccountLoginReader {
  _Reader(this.values, this._userAgent);
  final Map<String, String> values;
  final String _userAgent;
  @override
  Future<Map<String, String>> cookies(String url) async => values;
  @override
  Future<String?> userAgent() async => _userAgent;
}

/// 打开内置 NHentai 登录页并点击「在 Webview 中登录」，停在 WebView 打开状态。
///
/// 之后由测试调用 `browser.onTitle(...)` 投递候选 cookie/UA、`browser.finish()`
/// 完成登录；返回的 jar/source/network 供断言。所有被替换的全局状态通过
/// `addTearDown` 还原（与既有成功登录用例同口径）。
Future<({
  _TitleBrowser browser,
  SingleInstanceCookieJar jar,
  NhentaiNetwork network,
  ComicSource source,
  int Function() writes,
})> _openNhentaiLogin(
  WidgetTester tester, {
  required String dbPath,
  required Map<String, String> seedCookies,
  Map<String, dynamic> sourceData = const {},
  bool failFirstSave = false,
}) async {
  LogManager.clear();
  final originalSources = List<ComicSource>.of(ComicSource.sources);
  final originalShared = SingleInstanceCookieJar.instance;
  final network = NhentaiNetwork();
  final originalJar = network.cookieJar;
  final originalLogged = network.logged;
  final originalUa = appdata.implicitData[3];
  SingleInstanceCookieJar.instance = null;
  final shared = SingleInstanceCookieJar(dbPath);
  network.cookieJar = shared;
  network.logged = false;
  final uri = Uri.parse('https://nhentai.net/');
  shared.saveFromResponse(uri, [
    for (final entry in seedCookies.entries)
      Cookie(entry.key, entry.value)
        ..domain = '.nhentai.net'
        ..path = '/',
  ]);
  final source = ComicSource.named(
    key: 'nhentai',
    name: 'Nhentai',
    data: Map<String, dynamic>.of(sourceData),
  );
  var writes = 0;
  source.writeDataFile = (_, __) async {
    writes++;
    if (failFirstSave && writes == 1) {
      throw StateError('disk failure');
    }
  };
  ComicSource.sources
    ..clear()
    ..add(source);
  final operations = AccountOperationController();
  addTearDown(() {
    operations.dispose();
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    network.cookieJar = originalJar;
    network.logged = originalLogged;
    appdata.implicitData[3] = originalUa;
    shared.dispose();
    SingleInstanceCookieJar.instance = originalShared;
  });

  late _TitleBrowser browser;
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) =>
        AccountOperationScope(controller: operations, child: child!),
    home: Builder(
      builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () =>
              Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => NhentaiLoginPage(
              prepareWebview: () async {},
              webviewFactory: (context, url, event, close) =>
                  browser = _TitleBrowser(event, close),
            ),
          )),
          child: const Text('open-login'),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('open-login'));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text('在 Webview 中登录'));
  await tester.tap(find.text('在 Webview 中登录'));
  await tester.pump();
  return (
    browser: browser,
    jar: shared,
    network: network,
    source: source,
    writes: () => writes,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
  final originalPaths = PathProviderPlatform.instance;
  late Directory directory;
  late CookieJarSql jar;
  var counter = 0;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('picakeep_login_commit_');
    PathProviderPlatform.instance = _Paths(directory.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${directory.path}/data');
  });
  setUp(() {
    jar = CookieJarSql('${directory.path}/cookies-${counter++}.db');
  });
  tearDown(() => jar.dispose());
  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    await directory.delete(recursive: true);
  });

  test(
      'failed credential save restores root cookies, identity, attributes and UA',
      () async {
    final uri = Uri.parse('https://e-hentai.org/');
    final other = Uri.parse('https://exhentai.org/');
    final expiry = DateTime(2099);
    jar.saveFromResponse(uri, [
      Cookie('ipb_member_id', 'old-id')
        ..domain = 'e-hentai.org'
        ..path = '/',
      Cookie('ipb_pass_hash', 'old-hash')
        ..domain = '.e-hentai.org'
        ..path = '/'
        ..secure = true
        ..httpOnly = true
        ..expires = expiry,
      Cookie('nw', '1')..path = '/',
    ]);
    final originalUa = appdata.implicitData[3];
    final source = ComicSource.named(key: 'test-eh', name: 'Test', data: {
      'token': 'old-token',
      'name': 'old-name',
      'preference': 'keep',
    });
    var attempts = 0;
    final writes = <Map<String, dynamic>>[];
    source.writeDataFile = (path, value) async {
      attempts++;
      if (attempts == 1) throw StateError('disk failure');
      writes.add(jsonDecode(value) as Map<String, dynamic>);
    };
    await expectLater(
        persistAccountCookies(
          jar: jar,
          source: source,
          replacements: {
            uri: {'ipb_member_id': 'new-id', 'ipb_pass_hash': 'new-hash'},
            other: {'ipb_member_id': 'new-id', 'ipb_pass_hash': 'new-hash'},
          },
          identityCookieNames: const {
            'ipb_member_id',
            'ipb_pass_hash',
            'igneous'
          },
          userAgent: 'new-ua',
          authenticate: () async => {'token': 'new-token', 'name': 'new-name'},
        ),
        throwsA(isA<StateError>()));
    expect(source.data, {
      'token': 'old-token',
      'name': 'old-name',
      'preference': 'keep',
    });
    expect(writes.single, source.data);
    expect(appdata.implicitData[3], originalUa);
    final saved = jar.loadForRequest(uri);
    expect(saved.singleWhere((c) => c.name == 'ipb_member_id').value, 'old-id');
    final hash = saved.singleWhere((c) => c.name == 'ipb_pass_hash');
    expect(hash.value, 'old-hash');
    expect(hash.domain, '.e-hentai.org');
    expect(hash.path, '/');
    expect(hash.secure, isTrue);
    expect(hash.httpOnly, isTrue);
    expect(hash.expires, expiry);
    expect(saved.singleWhere((c) => c.name == 'nw').value, '1');
    expect(jar.loadForRequest(other), isEmpty);
  });

  test(
      'credential commit Future stays pending until the source writer completes',
      () async {
    final uri = Uri.parse('https://nhentai.net/');
    final source = ComicSource.named(key: 'test-nh', name: 'Test');
    final writer = Completer<void>();
    source.writeDataFile = (_, __) => writer.future;
    var completed = false;
    final task = persistAccountCookies(
      jar: jar,
      source: source,
      replacements: {
        uri: {'access_token': 'new-access'}
      },
      identityCookieNames: const {'access_token', 'refresh_token'},
      authenticate: () async => {'token': 'ok'},
    ).then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(completed, isFalse);
    writer.complete();
    await task;
    expect(completed, isTrue);
  });

  test('clearStaleNhentaiCfClearance 只删旧 clearance，不碰其它 cookie', () {
    final uri = Uri.parse('https://nhentai.net/');
    jar.saveFromResponse(uri, [
      Cookie('access_token', 'token')
        ..domain = '.nhentai.net'
        ..path = '/',
      Cookie('cf_clearance', 'old')
        ..domain = '.nhentai.net'
        ..path = '/',
    ]);

    expect(clearStaleNhentaiCfClearance(jar: jar, uri: uri), isTrue);
    final names = jar.loadForRequest(uri).map((cookie) => cookie.name).toList();
    expect(names, ['access_token']);
    // 再清一次：没有旧值可删，返回 false（不是「失败」）。
    expect(clearStaleNhentaiCfClearance(jar: jar, uri: uri), isFalse);
  });

  testWidgets('real NH page cancellation leaves pre-existing app JWT untouched',
      (tester) async {
    final originalSources = List<ComicSource>.of(ComicSource.sources);
    final originalShared = SingleInstanceCookieJar.instance;
    final network = NhentaiNetwork();
    final originalJar = network.cookieJar;
    final originalLogged = network.logged;
    SingleInstanceCookieJar.instance = null;
    final shared = SingleInstanceCookieJar('${directory.path}/old-session.db');
    network.cookieJar = shared;
    network.logged = false;
    final uri = Uri.parse('https://nhentai.net/');
    shared.saveFromResponse(uri, [
      Cookie('access_token', 'old-access')
        ..domain = '.nhentai.net'
        ..path = '/',
      Cookie('refresh_token', 'old-refresh')
        ..domain = '.nhentai.net'
        ..path = '/',
    ]);
    final source = ComicSource.named(key: 'nhentai', name: 'Nhentai');
    var writes = 0;
    source.writeDataFile = (_, __) async {
      writes++;
    };
    ComicSource.sources
      ..clear()
      ..add(source);
    final operations = AccountOperationController();
    addTearDown(() {
      operations.dispose();
      ComicSource.sources
        ..clear()
        ..addAll(originalSources);
      network.cookieJar = originalJar;
      network.logged = originalLogged;
      shared.dispose();
      SingleInstanceCookieJar.instance = originalShared;
    });
    late _CancelledBrowser browser;
    await tester.pumpWidget(MaterialApp(
        home: AccountOperationScope(
      controller: operations,
      child: NhentaiLoginPage(
        prepareWebview: () async {},
        webviewFactory: (context, url, event, close) =>
            browser = _CancelledBrowser(close),
      ),
    )));
    await tester.tap(find.text('在 Webview 中登录'));
    await tester.pump();
    browser.requestClose();
    await tester.pump();
    expect(source.isLoggedIn, isFalse);
    expect(network.logged, isFalse);
    expect(writes, 0);
    expect(shared.loadForRequest(uri).map((c) => c.value),
        unorderedEquals(['old-access', 'old-refresh']));
    expect(find.byType(NhentaiLoginPage), findsOneWidget);
    expect(find.text('登录成功'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'successful NH login drops cf_clearance (old cleared) and persists webview UA',
      (tester) async {
    // 2026-12-15 真机 A/B（114 §10）：旧版（不保留 cf_clearance）同节点同 URL 能打开
    // `/g/507064/`；新版即使 WebView 拿到新 clearance 仍被 CF 403 挑战。因此回滚：
    // 登录提交始终丢弃 cf_clearance，保存成功后清掉 jar 里旧值；UA 持久化是既有
    // 行为（persistAccountCookies 写 implicitData[3]），保留但不再用于请求头。
    final originalSources = List<ComicSource>.of(ComicSource.sources);
    final originalShared = SingleInstanceCookieJar.instance;
    final network = NhentaiNetwork();
    final originalJar = network.cookieJar;
    final originalLogged = network.logged;
    final originalUa = appdata.implicitData[3];
    SingleInstanceCookieJar.instance = null;
    final shared = SingleInstanceCookieJar('${directory.path}/cf-session.db');
    network.cookieJar = shared;
    network.logged = false;
    final uri = Uri.parse('https://nhentai.net/');
    shared.saveFromResponse(uri, [
      Cookie('access_token', 'old-access')
        ..domain = '.nhentai.net'
        ..path = '/',
      Cookie('cf_clearance', 'old-clearance')
        ..domain = '.nhentai.net'
        ..path = '/',
    ]);
    final source = ComicSource.named(key: 'nhentai', name: 'Nhentai');
    var writes = 0;
    source.writeDataFile = (_, __) async {
      writes++;
    };
    ComicSource.sources
      ..clear()
      ..add(source);
    final operations = AccountOperationController();
    addTearDown(() {
      operations.dispose();
      ComicSource.sources
        ..clear()
        ..addAll(originalSources);
      network.cookieJar = originalJar;
      network.logged = originalLogged;
      appdata.implicitData[3] = originalUa;
      shared.dispose();
      SingleInstanceCookieJar.instance = originalShared;
    });

    late _TitleBrowser browser;
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) =>
          AccountOperationScope(controller: operations, child: child!),
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () =>
                Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => NhentaiLoginPage(
                prepareWebview: () async {},
                webviewFactory: (context, url, event, close) =>
                    browser = _TitleBrowser(event, close),
              ),
            )),
            child: const Text('open-login'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open-login'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('在 Webview 中登录'));
    await tester.tap(find.text('在 Webview 中登录'));
    await tester.pump();

    browser.onTitle(
      'nhentai',
      _Reader(
        const {
          'access_token': 'new-access',
          'refresh_token': 'new-refresh',
          'cf_clearance': 'clearance-from-webview',
          'csrftoken': 'csrf',
        },
        'webview-ua',
      ),
    );
    await tester.pump();
    browser.finish();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(writes, 1, reason: '登录成功应保存一次源数据');
    expect(find.byType(NhentaiLoginPage), findsNothing);

    final stored = shared.loadForRequest(uri);
    final byName = {for (final cookie in stored) cookie.name: cookie.value};
    // 关键（回滚）：WebView 新 clearance 不写入、jar 旧 clearance 已清 → jar 无 clearance。
    expect(byName.containsKey('cf_clearance'), isFalse,
        reason: '回滚后登录成功必须保证 jar 无 cf_clearance（旧值清掉、新值不保留）');
    expect(byName['access_token'], 'new-access');
    expect(byName['refresh_token'], 'new-refresh');
    expect(byName['csrftoken'], 'csrf');

    // UA 持久化是既有行为（仍写 implicitData[3]），但不再用于请求头。
    expect(appdata.implicitData[3], 'webview-ua');
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.getStringList('implicitData')?[3], 'webview-ua');

    expect(network.logged, isTrue);
    expect(source.isLoggedIn, isTrue);

    // 诊断日志：只含 cookie 名与 UA 类别/长度，绝不输出 cookie 值或 UA 全文。
    final loginLogs = LogManager.logs
        .where((log) => log.title == 'NH Login')
        .map((log) => log.content)
        .toList();
    expect(loginLogs, isNotEmpty, reason: '登录应写 NH Login 诊断日志');
    final candidateLine =
        loginLogs.lastWhere((line) => line.contains('cfFromWebview='));
    expect(candidateLine, contains('cfFromWebview=true'));
    expect(candidateLine, contains('cf_clearance'),
        reason: '候选摘要按 WebView 原始 cookie 记录，能看到 WebView 给过 clearance');
    expect(candidateLine, contains('ua=webview'));
    expect(candidateLine, isNot(contains('clearance-from-webview')),
        reason: '不得输出 cookie 值');
    expect(candidateLine, isNot(contains('new-access')));
    expect(candidateLine, isNot(contains('webview-ua')),
        reason: '不得输出 UA 全文');
    final savedLine = loginLogs.lastWhere((line) => line.contains('cfInJar='));
    expect(savedLine, contains('cfInJar=false'));
    expect(savedLine, contains('cfCleared=true'),
        reason: '旧 clearance 被清掉，日志可自证');
    expect(savedLine, isNot(contains('cf_clearance')));
    expect(savedLine, isNot(contains('ua=')),
        reason: '落库摘要不再输出 UA（请求实际 UA 看 [NH Request]）');
    expect(savedLine, isNot(contains('clearance-from-webview')));
    expect(savedLine, isNot(contains('webview-ua')));
  });

  testWidgets(
      'WebView 未给 cf_clearance：登录成功后清理 jar 旧值（cfCleared=true）',
      (tester) async {
    // 2026-12-15 真机（114 §10）：旧 clearance 跨版本残留可能有害；回滚后无论
    // WebView 是否给新值，保存成功后都清掉 jar 旧 clearance。本用例锁定「WebView
    // 未给（cfFromWebview=false）→ 旧值被清、cfCleared=true」。
    final ctx = await _openNhentaiLogin(
      tester,
      dbPath: '${directory.path}/clear-old.db',
      seedCookies: {
        'access_token': 'old-access',
        'refresh_token': 'old-refresh',
        'cf_clearance': 'old-clearance',
      },
    );

    ctx.browser.onTitle(
      'nhentai',
      _Reader(
        const {
          'access_token': 'new-access',
          'refresh_token': 'new-refresh',
          'age_verified': '1',
        },
        'webview-ua',
      ),
    );
    await tester.pump();
    ctx.browser.finish();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(ctx.writes(), 1, reason: '登录成功应保存一次源数据');
    expect(find.byType(NhentaiLoginPage), findsNothing);
    expect(ctx.network.logged, isTrue);
    expect(ctx.source.isLoggedIn, isTrue);
    expect(appdata.implicitData[3], 'webview-ua');

    final stored = ctx.jar.loadForRequest(Uri.parse('https://nhentai.net/'));
    final byName = {for (final cookie in stored) cookie.name: cookie.value};
    expect(byName.containsKey('cf_clearance'), isFalse,
        reason: '回滚后登录成功必须清理 jar 里残留的旧 clearance');
    expect(byName['access_token'], 'new-access');
    expect(byName['refresh_token'], 'new-refresh');
    expect(byName['age_verified'], '1');

    final loginLogs = LogManager.logs
        .where((log) => log.title == 'NH Login')
        .map((log) => log.content)
        .toList();
    final candidateLine =
        loginLogs.lastWhere((line) => line.contains('cfFromWebview='));
    expect(
      candidateLine,
      contains('webview cookies=[access_token, age_verified, refresh_token]'),
    );
    expect(candidateLine, contains('cfFromWebview=false'));
    expect(candidateLine, contains('ua=webview'));
    final savedLine = loginLogs.lastWhere((line) => line.contains('cfInJar='));
    expect(
      savedLine,
      contains('saved jar=[access_token, age_verified, refresh_token]'),
    );
    expect(savedLine, contains('cfInJar=false'));
    expect(savedLine, contains('cfCleared=true'),
        reason: '日志要能体现「已清理旧 clearance」');
    expect(savedLine, isNot(contains('ua=')),
        reason: '落库摘要不再输出 UA（请求实际 UA 看 [NH Request]）');
    for (final line in [candidateLine, savedLine]) {
      expect(line, isNot(contains('old-clearance')));
      expect(line, isNot(contains('new-access')));
      expect(line, isNot(contains('webview-ua')),
          reason: '不得输出 cookie 值或 UA 全文');
    }
  });

  testWidgets(
      'WebView 给了新 cf_clearance 也不保留：新值不写、jar 无 clearance',
      (tester) async {
    // 2026-12-15 真机（114 §10）：主力机 15:47 重登拿到新 clearance 后，`/g/` 仍
    // 被 CF 403 挑战。回滚后即使 WebView 给了新 clearance 也丢弃；jar 原本没有
    // 旧值时，`cfCleared=false`（没有旧值可清），jar 仍无 clearance。
    final ctx = await _openNhentaiLogin(
      tester,
      dbPath: '${directory.path}/new-cf.db',
      seedCookies: {
        'access_token': 'old-access',
        'refresh_token': 'old-refresh',
      },
    );

    ctx.browser.onTitle(
      'nhentai',
      _Reader(
        const {
          'access_token': 'new-access',
          'refresh_token': 'new-refresh',
          'cf_clearance': 'new-clearance',
          'csrftoken': 'csrf',
        },
        'webview-ua',
      ),
    );
    await tester.pump();
    ctx.browser.finish();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(ctx.writes(), 1);
    final stored = ctx.jar.loadForRequest(Uri.parse('https://nhentai.net/'));
    final byName = {for (final cookie in stored) cookie.name: cookie.value};
    expect(byName.containsKey('cf_clearance'), isFalse,
        reason: '回滚后 WebView 的新 clearance 不写入 jar');
    expect(byName['access_token'], 'new-access');
    expect(byName['refresh_token'], 'new-refresh');
    expect(byName['csrftoken'], 'csrf');

    final loginLogs = LogManager.logs
        .where((log) => log.title == 'NH Login')
        .map((log) => log.content)
        .toList();
    final candidateLine =
        loginLogs.lastWhere((line) => line.contains('cfFromWebview='));
    expect(candidateLine, contains('cfFromWebview=true'));
    expect(candidateLine, contains('cf_clearance'));
    final savedLine = loginLogs.lastWhere((line) => line.contains('cfInJar='));
    expect(savedLine, contains('cfInJar=false'));
    expect(savedLine, contains('cfCleared=false'),
        reason: 'jar 原本没有旧 clearance，无需清理（不是清理失败）');
    expect(savedLine, isNot(contains('cf_clearance')));
    for (final line in [candidateLine, savedLine]) {
      expect(line, isNot(contains('old-clearance')));
      expect(line, isNot(contains('new-clearance')));
      expect(line, isNot(contains('webview-ua')));
    }
  });

  testWidgets(
      'WebView 的 cf_clearance 为空值：不算拿到 clearance，旧值仍被清',
      (tester) async {
    final ctx = await _openNhentaiLogin(
      tester,
      dbPath: '${directory.path}/empty-cf.db',
      seedCookies: {
        'access_token': 'old-access',
        'cf_clearance': 'old-clearance',
      },
    );

    ctx.browser.onTitle(
      'nhentai',
      _Reader(
        const {'access_token': 'new-access', 'cf_clearance': ''},
        'webview-ua',
      ),
    );
    await tester.pump();
    ctx.browser.finish();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final stored = ctx.jar.loadForRequest(Uri.parse('https://nhentai.net/'));
    final byName = {for (final cookie in stored) cookie.name: cookie.value};
    expect(byName.containsKey('cf_clearance'), isFalse,
        reason: '空值不算 WebView 给过 clearance；回滚后旧值在保存成功后无条件清理');
    expect(byName['access_token'], 'new-access');

    final loginLogs = LogManager.logs
        .where((log) => log.title == 'NH Login')
        .map((log) => log.content)
        .toList();
    final candidateLine =
        loginLogs.lastWhere((line) => line.contains('cfFromWebview='));
    expect(candidateLine, contains('cfFromWebview=false'));
    expect(candidateLine, isNot(contains('cf_clearance')));
    final savedLine = loginLogs.lastWhere((line) => line.contains('cfInJar='));
    expect(savedLine, contains('cfInJar=false'));
    expect(savedLine, contains('cfCleared=true'));
  });

  testWidgets(
      '登录保存失败时不清理旧 cf_clearance（不影响回滚语义）',
      (tester) async {
    // 删除旧 clearance 必须发生在 persistAccountCookies 成功之后：保存失败时
    // 回滚只恢复 replacements 里的 cookie，旧 clearance 不应被提前删掉。
    final ctx = await _openNhentaiLogin(
      tester,
      dbPath: '${directory.path}/rollback.db',
      seedCookies: {
        'access_token': 'old-access',
        'refresh_token': 'old-refresh',
        'cf_clearance': 'old-clearance',
      },
      sourceData: {'token': 'old-token'},
      failFirstSave: true,
    );

    ctx.browser.onTitle(
      'nhentai',
      _Reader(
        const {'access_token': 'new-access', 'refresh_token': 'new-refresh'},
        'webview-ua',
      ),
    );
    await tester.pump();
    ctx.browser.finish();
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(NhentaiLoginPage), findsOneWidget,
        reason: '登录失败应留在登录页');
    expect(find.textContaining('disk failure'), findsOneWidget);
    expect(find.text('登录成功'), findsNothing);
    expect(ctx.writes(), 2, reason: '首次保存失败 + 回滚时恢复源数据');
    expect(ctx.network.logged, isFalse);
    expect(ctx.source.data['token'], 'old-token',
        reason: '源数据回滚到登录前的 token');

    final stored = ctx.jar.loadForRequest(Uri.parse('https://nhentai.net/'));
    final byName = {for (final cookie in stored) cookie.name: cookie.value};
    // 回滚：旧 token 与旧 clearance 都原样保留，新 token 未残留。
    expect(byName['access_token'], 'old-access');
    expect(byName['refresh_token'], 'old-refresh');
    expect(byName['cf_clearance'], 'old-clearance');

    final loginLogs = LogManager.logs
        .where((log) => log.title == 'NH Login')
        .map((log) => log.content)
        .toList();
    expect(loginLogs.any((line) => line.contains('cfFromWebview=false')), isTrue,
        reason: '候选摘要仍在保存前记录');
    expect(loginLogs.any((line) => line.contains('saved jar=')), isFalse,
        reason: '保存失败不应写落库摘要');
    expect(loginLogs.any((line) => line.contains('cfCleared=')), isFalse,
        reason: '清理只在保存成功后执行');
  });
}
