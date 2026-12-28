// 通用「粘贴 Cookie 登录」：解析、域名规范化、写 jar、登录态镜像与登录页入口。
//
// 背景：绅士漫畫（wnacg）的登录带滑动验证码，源的 `account.login` 永远拿不到
// 「登錄成功」；源又没声明 `loginWithCookies` / `loginWithWebview`，所以 App 里
// 没有任何可用登录方式（venera 同样）。登录态最终就是一串 Cookie——用户在浏览器
// 正常登录后复制过来，宿主直接写进该源的 CookieJar，就能绕过验证码。
//
// 本文件锁三件事：
// 1. 解析标准 Cookie 串（含 DevTools 整行、Set-Cookie 属性、引号里的分号）；
// 2. 域名必须由用户确认，写进 jar 的必须**只对该 host 生效**（cookie_jar 的
//    无 domain cookie 按 `uri.host` 归档）；
// 3. 登录页只在「源没有声明 Cookie 字段」时给这条兜底入口（声明了就用源的字段表单）。

import 'dart:io';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/pages/accounts/login_page.dart';
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';

const String _jsKey = 'freepaste';
const String _prefixedKey = 'custom_js_freepaste';

/// 验证替身：单测不联网，默认让站点验证通过。
Future<CookieProbeResponse> _okProbe(Uri uri, List<Cookie> cookies) async =>
    (status: 200, body: '');

ComicSource _source() => ComicSource.named(
      key: _prefixedKey,
      name: '自由粘贴测试源',
      sourceDataPath: 'freepaste.test',
      requiresLogin: false,
    );

JsSourceRecord _record({
  Map<String, Map<String, dynamic>> declaredSettings = const {},
  Map<String, Map<String, String>>? translations,
}) =>
    JsSourceRecord(
      key: _jsKey,
      name: '自由粘贴测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      declaredSettings: declaredSettings,
      translations: translations,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('parseCookieHeader：标准 Cookie 串', () {
    test('普通 name=value; name2=value2', () {
      expect(parseCookieHeader('a=1; b=2'), {'a': '1', 'b': '2'});
    });

    test('去掉 DevTools 的「Cookie:」前缀并跳过属性项', () {
      expect(
        parseCookieHeader(
            'Cookie: ipb_member_id=12345; ipb_pass_hash=abc; Path=/; Domain=.e-hentai.org; '
            'Expires=Wed, 21 Oct 2026 07:28:00 GMT; Secure; HttpOnly; SameSite=Lax'),
        {'ipb_member_id': '12345', 'ipb_pass_hash': 'abc'},
      );
    });

    test('值里可以带等号 / 冒号 / 百分号（base64、URL 编码）', () {
      expect(parseCookieHeader('token=abc==; sig=a:b%20c'), {
        'token': 'abc==',
        'sig': 'a:b%20c',
      });
    });

    test('引号里的分号不被当成分隔符，引号本身去掉', () {
      expect(parseCookieHeader('name="a;b"; other=1'), {
        'name': 'a;b',
        'other': '1',
      });
    });

    test('空串 / 没有等号的片段被跳过，不产生假 Cookie', () {
      expect(parseCookieHeader(''), isEmpty);
      expect(parseCookieHeader(';; Secure; =x; good=1'), {'good': '1'});
    });
  });

  group('normalizeCookieHost：用户输入的域名', () {
    test('裸域名 / 带点域名 / 完整 URL / 带端口都归一成 host', () {
      expect(normalizeCookieHost('wnacg.com'), 'wnacg.com');
      expect(normalizeCookieHost('.wnacg.com'), 'wnacg.com');
      expect(normalizeCookieHost('https://wnacg.com/albums.html?a=1'), 'wnacg.com');
      expect(normalizeCookieHost('WNACG.COM:443'), 'wnacg.com');
      expect(normalizeCookieHost(' http://www.example.com:8080/x '), 'www.example.com');
    });

    test('空 / 带空格 / 明显非法 → null', () {
      expect(normalizeCookieHost(''), isNull);
      expect(normalizeCookieHost('   '), isNull);
      expect(normalizeCookieHost('not a host'), isNull);
      expect(normalizeCookieHost('..'), isNull);
      expect(normalizeCookieHost('///'), isNull);
      // 回归：不含点的值不是域名。`select` 设置的 default（`'0'`/`'1'`）就是
      // 这种形态，曾被当成 host 从而猜出 `https://0/`（真机在绅士漫画上出现过）。
      expect(normalizeCookieHost('0'), isNull);
      expect(normalizeCookieHost('1'), isNull);
      expect(normalizeCookieHost('localhost'), 'localhost',
          reason: 'localhost 是合法 host，虽然不含点');
    });
  });

  group('guessSourceCookieDomain：默认域名只从源设置默认值里猜', () {
    tearDown(() => JsSources.index.remove(_jsKey));

    test('wnacg 形态：domain0 默认 wnacg.com', () {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domainSelection': {'title': 'Domain Selection', 'type': 'select'},
        'domain0': {'title': 'Custom Domain', 'type': 'input', 'default': 'wnacg.com'},
      });
      expect(guessSourceCookieDomain(_jsKey), 'wnacg.com');
    });

    test('wnacg 真实形态：select 的 default（"0"）不得被当成域名', () {
      // 回归：真机上绅士漫画的猜测值是 `https://0/` —— `domainSelection` 是
      // `type: select`，它的 `default: "0"` 是**选项的 value**（"用第几项域名"），
      // 不是地址。两条闸共同拦住它：`select` 类型跳过 + host 必须含点。
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domainSelection': {
          'title': 'Domain Selection',
          'type': 'select',
          'default': '0',
        },
        'domain0': {
          'title': 'Custom Domain',
          'type': 'input',
          'default': 'wnacg.com',
        },
      });
      expect(guessSourceCookieDomain(_jsKey), 'wnacg.com');
      expect(guessSourceCookieDomain(_jsKey), isNot('0'));
    });

    test('设置里没有域名类默认值 → 空串，绝不拿 url（源更新地址）去猜', () {
      JsSources.index[_jsKey] = _record();
      expect(guessSourceCookieDomain(_jsKey), '');
    });

    test('未安装的源 → 空串', () {
      expect(guessSourceCookieDomain('not-installed'), '');
    });
  });

  group('guessSourceCookieDomainAsync：设置猜不到时静态扫源文件', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('free_cookie_');
      JsSources.installStoreForTesting(JsSourceStore(root));
    });

    tearDown(() async {
      JsSources.resetStoreForTesting();
      JsSources.index.remove(_jsKey);
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('baseUrl 字面量 → 取该域名', () async {
      JsSources.index[_jsKey] = _record();
      await JsSources.store!.writeSource(
          _jsKey, 'class A extends ComicSource { baseUrl = "https://example.org/" }');
      expect(await guessSourceCookieDomainAsync(_jsKey), 'example.org');
    });

    test('url 是 CDN 更新地址 → 不拿它当站点域名', () async {
      JsSources.index[_jsKey] = _record();
      await JsSources.store!.writeSource(_jsKey,
          'class A extends ComicSource { url = "https://cdn.jsdelivr.net/gh/x/y.js" }');
      expect(await guessSourceCookieDomainAsync(_jsKey), '');
    });

    test('设置默认值优先，不读源文件', () async {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      await JsSources.store!.writeSource(
          _jsKey, 'class A extends ComicSource { baseUrl = "https://example.org/" }');
      expect(await guessSourceCookieDomainAsync(_jsKey), 'wnacg.com');
    });
  });

  group('submitFreeCookieLogin：直接写进该源 CookieJar', () {
    late ComicSource source;

    setUp(() {
      source = _source();
      // 登录态镜像会走文件写入；测试只关心 data 里的键。
      source.writeDataFile = (path, contents) async {};
    });

    tearDown(() => JsSources.index.remove(_jsKey));

    test('成功：Cookie 只对填写的域名生效，并镜像 token', () async {
      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        source,
        _jsKey,
        host: 'https://wnacg.com/',
        cookieText: 'ipb_member_id=1; ipb_pass_hash=abc; other=2',
        jarOverride: jar,
        probe: _okProbe,
      );
      expect(result.ok, isTrue, reason: result.message);
      expect(result.count, 3);
      expect(source.data['token'], 'logged_in');
      expect(source.isLoggedIn, isTrue);

      final forHost = await jar.loadForRequest(Uri.parse('https://wnacg.com/'));
      expect(forHost.map((c) => c.name),
          containsAll(<String>['ipb_member_id', 'ipb_pass_hash', 'other']));
      // 另一个 host 拿不到：host-only cookie，不会把登录凭据发给别人。
      final forOther =
          await jar.loadForRequest(Uri.parse('https://example.com/'));
      expect(forOther, isEmpty);
    });

    test('验证失败：不写 jar、不标登录，原因原样回给用户', () async {
      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        source,
        _jsKey,
        host: 'wnacg.com',
        cookieText: 'a=1',
        jarOverride: jar,
        probe: (uri, cookies) async => (status: 403, body: ''),
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('HTTP 403'));
      expect(source.isLoggedIn, isFalse);
      // 验证失败不落盘：用户改正后重试不会撞上旧 Cookie。
      expect(await jar.loadForRequest(Uri.parse('https://wnacg.com/')), isEmpty);
    });

    test('验证请求带的是待写入的 Cookie 与规范后的站点地址', () async {
      Uri? probedUri;
      List<Cookie>? probedCookies;
      await submitFreeCookieLogin(
        source,
        _jsKey,
        host: 'https://wnacg.com/albums.html',
        cookieText: 'a=1; b=2',
        jarOverride: CookieJar(),
        probe: (uri, cookies) async {
          probedUri = uri;
          probedCookies = cookies;
          return (status: 200, body: '');
        },
      );
      expect(probedUri.toString(), 'https://wnacg.com/');
      expect(probedCookies!.map((c) => c.name), ['a', 'b']);
    });

    test('域名非法：不写 jar、不标登录，给出可读原因', () async {      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        source,
        _jsKey,
        host: 'not a host',
        cookieText: 'a=1',
        jarOverride: jar,
        probe: _okProbe,
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('域名'));
      expect(source.isLoggedIn, isFalse);
      expect(await jar.loadForRequest(Uri.parse('https://wnacg.com/')), isEmpty);
    });

    test('Cookie 串解析不出内容：明确报错，不写空 jar', () async {
      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        source,
        _jsKey,
        host: 'wnacg.com',
        cookieText: '   ;;  ',
        jarOverride: jar,
        probe: _okProbe,
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('没有解析出任何 Cookie'));
      expect(source.isLoggedIn, isFalse);
    });

    test('部分条目名字非法：其余照写，报告跳过条数', () async {
      final jar = CookieJar();
      final result = await submitFreeCookieLogin(
        source,
        _jsKey,
        host: 'wnacg.com',
        cookieText: 'good=1; bad name=2',
        jarOverride: jar,
        probe: _okProbe,
      );
      // `bad name` 的 key 带空格：解析阶段保留，`Cookie` 构造时被系统拒绝。
      expect(result.ok, isTrue, reason: result.message);
      expect(result.count, 1);
      expect(result.skipped, 1);
    });
  });

  group('登录页入口：只在源没声明 Cookie 字段时给', () {
    setUp(() {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'title': 'Custom Domain', 'type': 'input', 'default': 'wnacg.com'},
      });
    });

    tearDown(() => JsSources.index.remove(_jsKey));

    testWidgets('没有 Cookie 字段（wnacg 形态）→ 有折叠的粘贴入口，域名已猜好',
        (tester) async {
      final source = _source();
      await tester.pumpWidget(MaterialApp(
        home: LoginPage(
          source: source,
          // wnacg 的真实形态：有 account.login（账密框），没有 Cookie 字段。
          loginCapability: const AccountLoginCapability(
              supportsPasswordLogin: true),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('粘贴 Cookie 登录'), findsOneWidget);
      // 折叠态不占输入框：页面上只有账密两个框，自由粘贴的两个还没建出来。
      expect(find.byType(TextField), findsNWidgets(2));
      await tester.tap(find.text('粘贴 Cookie 登录'));
      await tester.pumpAndSettle();
      // 展开后再加两个：域名（默认 wnacg.com）+ Cookie。
      expect(find.byType(TextField), findsNWidgets(4));
      expect(find.text('wnacg.com'), findsOneWidget);
      expect(find.text('验证并保存 Cookie'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('源声明了 Cookie 字段 → 不显示自由粘贴（用源自己的字段表单）',
        (tester) async {
      final source = _source();
      await tester.pumpWidget(MaterialApp(
        home: LoginPage(
          source: source,
          loginCapability: const AccountLoginCapability(
            supportsPasswordLogin: false,
            cookieFields: ['ipb_member_id', 'ipb_pass_hash'],
            hasCookieValidate: true,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('粘贴 Cookie 登录'), findsNothing);
      expect(find.text('ipb_member_id'), findsOneWidget);
    });

    testWidgets('内置源（非 custom_js_ 前缀）不显示该入口', (tester) async {
      final builtIn = ComicSource.named(
        key: 'picacg',
        name: 'Picacg',
        requiresLogin: false,
      );
      await tester.pumpWidget(MaterialApp(
        home: LoginPage(
          source: builtIn,
          loginCapability: const AccountLoginCapability(
              supportsPasswordLogin: true),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('粘贴 Cookie 登录'), findsNothing);
    });
  });
}
