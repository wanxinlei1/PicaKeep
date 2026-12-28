import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory;

import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/cookie_login_probe.dart'
    show WnacgWebviewPage;
import 'package:picakeep/comic_source/js_source/host/host_cookie.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/source_actions.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/account_operation_scope.dart';
import 'package:picakeep/pages/accounts/js_source_login_page.dart';
import 'package:picakeep/pages/online_comic/generic_webview_login_page.dart';
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';

// 合成页面仅验证宿主分支。真实站点的表单结构仍需设备复验。
const _member = '<select name="favc_id"><option value="">选择</option>'
    '<option value="7">收藏夹</option></select>';
const _guest =
    '<form action="/users-check_login.html"><input name="login_pass"></form>';
const _key = 'custom_js_wnacg';
final _origin = Uri.parse('https://mirror.example.org/');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ComicSource source;
  late CookieJar jar;
  late int saves;
  late Directory appRoot;

  setUpAll(() async {
    appRoot = await Directory.systemTemp.createTemp('wnacg_account_test_');
    App.dataPath = appRoot.path;
  });

  tearDownAll(() => appRoot.delete(recursive: true));

  setUp(() {
    appdata.settings = Appdata().settings;
    saves = 0;
    jar = CookieJar();
    source = ComicSource.named(
        key: _key,
        name: '绅士漫画',
        requiresLogin: false,
        sourceDataPath: 'test-data/wnacg.data');
    source.writeDataFile = (_, __) async {
      saves++;
    };
  });

  tearDown(() {
    ComicSource.sources.removeWhere((s) => s.key == _key);
    JsSources.index.remove('wnacg');
    JsSources.dataOf('wnacg').clear();
    JsSources.resetStoreForTesting();
    disposeCookieJar('wnacg');
  });

  Future<FreeCookieLoginResult> submit(String body, {int status = 200}) =>
      submitFreeCookieLogin(source, 'wnacg',
          host: _origin.host,
          cookieText: 'PHPSESSID=visitor; cf_clearance=test',
          jarOverride: jar,
          probe: (uri, cookies) async => (status: status, body: body));

  Map<String, Object> snapshot(Uri pageUrl, {required bool verified}) => {
        'origin': pageUrl.origin,
        'path': pageUrl.path.isEmpty ? '/' : pageUrl.path,
        'verified': verified,
      };

  test('当前会员页已确认时，不再请求可能跳转的收藏表单', () async {
    final mobile = Uri.parse('https://m.wnacg.com/member');
    final requested = <Uri>[];
    final evidence = jsonEncode(jsonEncode(snapshot(mobile, verified: true)));
    final outcome = await finishWnacgWebviewLogin(
      loginUrl: Uri.parse('https://wnacg.com/'),
      readPage: () async => evidence,
      readCookies: (uri) async {
        requested.add(uri);
        return {'PHPSESSID': 'member'};
      },
      persistCookies: (text, page) => submitFreeCookieLogin(source, 'wnacg',
          host: page.origin.host,
          cookieText: text,
          webviewPage: page,
          jarOverride: jar,
          probe: (_, __) async => fail('当前网页已有身份证据')),
    );
    expect(outcome.ok, isTrue, reason: outcome.message);
    expect(outcome.result?.verified, isTrue);
    expect(requested, [Uri.parse('https://m.wnacg.com/')]);
    expect((await jar.loadForRequest(mobile)).single.value, 'member');
    // wnacg 官方域写父域 `.wnacg.com`：登录在 m.wnacg.com，但源默认请求裸域
    // （baseUrl = https://wnacg.com），所以裸域 / www 也必须能读回这份登录态。
    // 旧行为是 host-only（裸域读不到），那正是「登录成功却暂无收藏夹」的根因。
    for (final host in ['wnacg.com', 'www.wnacg.com', 'm.wnacg.com']) {
      final loaded = await jar.loadForRequest(Uri.parse('https://$host/'));
      expect(loaded.map((c) => c.value), ['member'], reason: host);
    }
    expect(saves, 1);
  });

  test('首页没有身份标记且收藏表单跳转，提示进我的空间，保留原状态', () async {
    final outcome = await finishWnacgWebviewLogin(
      loginUrl: _origin,
      readPage: () async => snapshot(_origin, verified: false),
      readCookies: (_) async => {'PHPSESSID': 'visitor'},
      persistCookies: (text, page) => submitFreeCookieLogin(source, 'wnacg',
          host: page.origin.host,
          cookieText: text,
          webviewPage: page,
          jarOverride: jar, probe: (uri, _) async {
        expect(uri.host, _origin.host);
        return (status: 302, body: _member);
      }),
    );
    expect(outcome.ok, isFalse);
    expect(outcome.message, contains('我的空间'));
    expect(await jar.loadForRequest(_origin), isEmpty);
    expect(saves, 0);
  });

  test('等待同站页面跳转完成，丢弃上一页快照和 Cookie', () async {
    var reads = 0;
    var harvests = 0;
    final result = await finishWnacgWebviewLogin(
      loginUrl: _origin,
      readPage: () async => snapshot(
          ++reads == 1 ? _origin : _origin.resolve('/member'),
          verified: true),
      readCookies: (_) async => {'PHPSESSID': 'session${++harvests}'},
      persistCookies: (text, page) async {
        expect(page.path, '/member');
        expect(text, 'PHPSESSID=session2');
        return const FreeCookieLoginResult.success(
            count: 1, skipped: 0, verified: true);
      },
    );
    expect(result.ok, isTrue);
    expect(reads, 4);
  });

  test('跨站跳转的页面即使显示已登录，也不读取 Cookie', () async {
    final outcome = await finishWnacgWebviewLogin(
      loginUrl: Uri.parse('https://wnacg.com/'),
      readPage: () async =>
          snapshot(Uri.parse('https://wnacg.com.other.test/'), verified: true),
      readCookies: (_) async => fail('跨站禁止读取 Cookie'),
      persistCookies: (_, __) async => fail('跨站禁止写入 Cookie'),
    );
    expect(outcome.ok, isFalse);
    expect(outcome.message, contains('实际登录域名'));
  });

  test('身份快照域名与提交域名不一致，禁止探测和落盘', () async {
    final result = await submitFreeCookieLogin(source, 'wnacg',
        host: _origin.host,
        cookieText: 'PHPSESSID=member',
        webviewPage: WnacgWebviewPage.decode(
            snapshot(Uri.parse('https://m.wnacg.com/'), verified: true)),
        jarOverride: jar,
        probe: (_, __) async => fail('域名不一致时禁止探测'));
    expect(result.ok, isFalse);
    expect(result.message, contains('站点地址不一致'));
    expect(await jar.loadForRequest(_origin), isEmpty);
  });

  test('地址检查接受同站 HTTPS 升级及已知别名，拒绝降级和任意子域', () {
    bool allowed(String requested, String actual) =>
        WnacgWebviewPage.decode(snapshot(Uri.parse(actual), verified: true))!
            .matchesLoginUrl(Uri.parse(requested));
    expect(allowed('http://mirror.example.org/', 'https://mirror.example.org/'),
        isTrue);
    expect(allowed('https://wnacg.com/', 'https://www.wnacg.com/'), isTrue);
    expect(allowed('https://wnacg.com/', 'http://wnacg.com/'), isFalse);
    expect(allowed('https://wnacg.com/', 'https://m.wnacg.com:8443/'), isFalse);
    expect(allowed('https://wnacg.com/', 'https://other.wnacg.com/'), isFalse);
  });

  test('未知或损坏的 WebView 返回值无法构建证据', () {
    expect(WnacgWebviewPage.decode('null'), isNull);
    expect(WnacgWebviewPage.decode('invalid JSON'), isNull);
    expect(WnacgWebviewPage.decode({'origin': 'about:blank', 'verified': true}),
        isNull);
  });

  test('访客会话通过名称初筛，收藏页 200 仍显示登录表单，原 jar 不变', () async {
    await jar.saveFromResponse(_origin, [Cookie('previous', 'old')]);
    Uri? target;
    List<String>? names;
    final outcome = await finishGenericWebviewLogin(
      readCookies: () async => {'PHPSESSID': 'visitor', 'cf_clearance': 'test'},
      persistCookies: (text) => submitFreeCookieLogin(source, 'wnacg',
          host: _origin.host,
          cookieText: text,
          jarOverride: jar, probe: (uri, cookies) async {
        target = uri;
        names = cookies.map((c) => c.name).toList();
        return (status: 200, body: _guest);
      }),
    );
    expect(target, _origin.resolve('/users-addfav-id-210814.html'));
    expect(names, containsAll(['PHPSESSID', 'cf_clearance']));
    expect(names, isNot(contains('previous')));
    expect(outcome.ok, isFalse);
    expect(outcome.message, contains('完成登录'));
    expect((await jar.loadForRequest(_origin)).single.name, 'previous');
    expect(sourceAccountLoggedIn(source), isFalse);
    expect(saves, 0);
  });

  for (final entry in <String, CookieProbeResponse>{
    '登录重定向': (status: 302, body: _member),
    '访问受限': (status: 403, body: _member),
    '空页面': (status: 200, body: ''),
    '无关下拉框': (
      status: 200,
      body: '<select><option value="1">语言</option></select>'
    ),
    '仅占位项': (
      status: 200,
      body: '<select id="favc_id"><option value="">请选择</option></select>'
    ),
    '登录入口与会员控件并存': (status: 200, body: '$_guest$_member'),
    '验证页': (status: 200, body: '<form id="challenge-form"></form>$_member'),
    '正文或脚本含有退出字样': (status: 200, body: '<script>"$_member"</script>退出登录'),
    '非站点根的同名路径': (
      status: 200,
      body: '<a href="/news/users-logout.html">退出</a>'
    ),
    '外站退出链接': (
      status: 200,
      body: '<a href="https://other.test/users-logout.html">退出</a>'
    ),
  }.entries) {
    test('粘贴遇到${entry.key}，不保存、不覆盖已有账号', () async {
      source.data['token'] = 'previous';
      final result = await submit(entry.value.body, status: entry.value.status);
      expect(result.ok, isFalse);
      expect(result.verified, isFalse);
      expect(result.message, isNotEmpty);
      expect(source.data['token'], 'previous');
      expect(await jar.loadForRequest(_origin), isEmpty);
      expect(saves, 0);
    });
  }

  for (final page in {
    '收藏夹选择框': _member,
    '站内退出链接': '<a href="/users-logout.html">退出</a>',
    '同域完整退出链接': '<a href="https://mirror.example.org/users-logout.html">退出</a>',
  }.entries) {
    test('识别会员页面的${page.key}后保存并确认身份', () async {
      source.data['unverifiedCookies'] = true;
      final result = await submit(page.value);
      expect(result.ok, isTrue, reason: result.message);
      expect(result.verified, isTrue);
      expect(result.confirmation, contains('已确认登录'));
      expect(source.isLoggedIn, isTrue);
      expect(sourceHasUnverifiedCookies(source), isFalse);
      expect(await jar.loadForRequest(_origin), hasLength(2));
      expect(saves, 1);
    });
  }

  test('网络异常不回显请求中的敏感值，不落盘', () async {
    final result = await submitFreeCookieLogin(source, 'wnacg',
        host: _origin.host,
        cookieText: 'PHPSESSID=visitor',
        jarOverride: jar,
        probe: (_, __) async => throw StateError('PHPSESSID=visitor'));
    expect(result.ok, isFalse);
    expect(result.message, isNot(contains('visitor')));
    expect(await jar.loadForRequest(_origin), isEmpty);
    expect(saves, 0);
  });

  test('账号镜像保存失败，撤回内存中的成功状态', () async {
    source.writeDataFile = (_, __) async => throw StateError('模拟存储失败');
    final result = await submit(_member);
    expect(result.ok, isFalse);
    expect(source.isLoggedIn, isFalse);
  });

  test('旧匿名标记降级，复验后重载保留，1.0.6 退出同步清除源侧账号且保留设置', () async {
    final store = JsSourceStore(appRoot);
    JsSources.installStoreForTesting(store);
    JsSources.index['wnacg'] = JsSourceRecord(
        key: 'wnacg',
        name: '绅士漫画',
        version: '1.0.6',
        minAppVersion: '0',
        url: '',
        installedAt: DateTime.utc(2026));
    ComicSource.refreshJsSourceRegistrations();
    source = ComicSource.find(_key)!;
    source.data['token'] = 'logged_in';
    await source.saveData();
    source.data.clear();
    await source.loadData();
    expect(source.isLoggedIn, isFalse);
    expect(sourceHasUnverifiedCookies(source), isTrue);
    expect(sourceShowsAccountEntry(source), isTrue);
    jar = cookieJarFor('wnacg');
    expect((await submit(_member)).ok, isTrue);
    source.data.clear();
    await source.loadData();
    expect(source.isLoggedIn, isTrue);
    JsSources.dataOf('wnacg')['account'] = 'imported';
    await store.writeDataValue('wnacg', 'account', 'imported');
    await store.writeDataValue('wnacg', 'settings', {'keep': true});
    await logoutSourceAccount(source);
    expect(sourceAccountLoggedIn(source), isFalse);
    expect(await store.readData('wnacg'), {
      'settings': {'keep': true}
    });
    expect(await jar.loadForRequest(_origin), isEmpty);
    expect(JsSources.runtimes['wnacg'], isNull);
    source.data.clear();
    await source.loadData();
    expect(source.isLoggedIn, isFalse);
    expect(sourceHasUnverifiedCookies(source), isFalse);
    source.data.addAll({
      'token': 'logged_in',
      'name': '用户',
      'account': ['用户']
    });
    await source.onDataLoaded!(source);
    expect(source.isLoggedIn, isTrue);
  });

  test('源退出失败仍清除本地 Cookie，随后可以重试', () async {
    var calls = 0;
    source = ComicSource.named(
        key: _key,
        name: '绅士漫画',
        account: AccountConfig(
            login: (_, __) async => const Res(true),
            logout: () async {
              if (++calls == 1) throw StateError('模拟错误');
            }));
    jar = cookieJarFor('wnacg');
    await jar.saveFromResponse(_origin, [Cookie('sid', 'fixture')]);
    await expectLater(logoutSourceAccount(source), throwsStateError);
    expect(await jar.loadForRequest(_origin), isEmpty);
    expect(jsAccountOperations.isBusy(_key), isFalse);
    await logoutSourceAccount(source);
    expect(calls, 2);
  });

  testWidgets('退出立即反馈、同源防重、其他源不受阻，清理完成后解锁', (tester) async {
    final release = Completer<void>();
    var calls = 0;
    source = ComicSource.named(
        key: _key,
        name: '绅士漫画',
        account: AccountConfig(
            login: (_, __) async => const Res(true),
            logout: () async {
              calls++;
              await release.future;
              source.data.remove('token');
            }));
    source.data['token'] = 'verified_cookie';
    final actions =
        SourceActions(onBusyChanged: null, onMessage: fail, onChanged: null);
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => actions.loginTile(context, source)))));
    await tester.tap(find.text('退出登录'));
    await tester.tap(find.text('退出登录'));
    await tester.pump();
    expect(calls, 1);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(tester.widget<ListTile>(find.widgetWithText(ListTile, '登录')).enabled,
        isFalse);
    await expectLater(logoutSourceAccount(source),
        throwsA(isA<AccountOperationBusyException>()));
    expect(jsAccountOperations.isBusy('custom_js_other'), isFalse);
    release.complete();
    await tester.pumpAndSettle();
    expect(jsAccountOperations.isBusy(_key), isFalse);
    expect(find.text('未登录'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    source.data['unverifiedCookies'] = true;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Builder(
                builder: (context) => actions.loginTile(context, source)))));
    expect(find.text('登录状态未验证'), findsOneWidget);
    expect(find.text('清除 Cookie'), findsOneWidget);
    expect(find.text('已登录'), findsNothing);
  });
}
