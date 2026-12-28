// 通用「网页登录」：按钮显示条件、地址推断 / 规范化、抓 Cookie 序列化、
// 验证后落盘（失败不落盘）。
//
// ## 背景与判据
//
// 用户要求：**所有没配置网页登录的源**都要有「网页登录」——用 WebView 打开站点、
// 用户手动登录（含滑动验证码），宿主抓 Cookie 写进该源 CookieJar。判据是
// 「源没有声明 `loginWithWebview.url` 且确实有登录能力」，与有没有 `account.login`
// 无关（只有 `loginWithCookies` 的源同样需要它）。
//
// ## 为什么这些用例不起真实 WebView
//
// `flutter_inappwebview` 在单测环境没有平台实现，`AppWebview` 一建就报错。所以：
// - 判据、地址推断、Cookie 序列化 → 纯函数用例；
// - 「抓 Cookie → 验证 → 落盘」→ `finishGenericWebviewLogin` 顶层函数（页面 State
//   只负责把结果接回 UI），用注入的读 Cookie 假函数 + `submitFreeCookieLogin`
//   的既有测试接缝（`probe` / `jarOverride`）验证真实落盘行为；
// - 登录页按钮 → Widget 用例（只断言按钮/对话框，不点「打开」进入真实网页页）。

import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/pages/accounts/login_page.dart';
import 'package:picakeep/pages/online_comic/generic_webview_login_page.dart';
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';

const String _jsKey = 'wnacgt';
const String _prefixedKey = 'custom_js_wnacgt';

/// `observed == true`（读到了源声明的真实能力）。
AccountLoginCapability declared({
  bool hasLogin = false,
  String? webviewUrl,
  List<String> cookieFields = const <String>[],
  bool hasCookieValidate = false,
  String? registerWebsite,
}) =>
    AccountLoginCapability(
      supportsPasswordLogin: hasLogin,
      webviewLoginUrl: webviewUrl,
      cookieFields: cookieFields,
      hasCookieValidate: hasCookieValidate,
      registerWebsite: registerWebsite,
    );

ComicSource jsSource() => ComicSource.named(
      key: _prefixedKey,
      name: '绅士漫画',
      requiresLogin: false,
    );

JsSourceRecord record({
  Map<String, Map<String, dynamic>> declaredSettings = const {},
}) =>
    JsSourceRecord(
      key: _jsKey,
      name: '绅士漫画',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      declaredSettings: declaredSettings,
    );

Future<void> pumpLogin(
  WidgetTester tester,
  ComicSource source,
  AccountLoginCapability capability, {
  double width = 900,
  double textScale = 1,
}) async {
  tester.view.physicalSize = Size(width, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
      ),
      child: child!,
    ),
    home: LoginPage(source: source, loginCapability: capability),
  ));
  await tester.pumpAndSettle();
}

/// 对话框里的地址输入框（页面上还有账密两个框，必须限定在对话框内查找）。
Finder dialogUrlField() => find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ==========================================================================
  // 判据：只看源有没有声明 loginWithWebview，不看有没有 account.login
  // ==========================================================================
  group('「网页登录」入口的显示条件（纯数据）', () {
    test('只有 login（wnacg / jm 形态）→ 显示', () {
      final plan = buildLoginFormPlan(declared(hasLogin: true));
      expect(plan.password, isTrue);
      expect(plan.webviewUrl, isNull);
      expect(plan.showGenericWebviewLogin, isTrue);
    });

    test('只有 loginWithCookies（无 webview）→ 显示（用户修正后新增的场景）', () {
      // 修正前的判据是「有账密才显示」，这类源会被漏掉；而它们恰恰最需要网页
      // 登录：本来要用户从浏览器手动抠 Cookie，网页登录能自动抓。
      final plan = buildLoginFormPlan(declared(
        cookieFields: const ['sid'],
        hasCookieValidate: true,
      ));
      expect(plan.password, isFalse);
      expect(plan.hasForm, isTrue);
      expect(plan.webviewUrl, isNull);
      expect(plan.showGenericWebviewLogin, isTrue);
    });

    test('login + loginWithCookies（无 webview）→ 显示', () {
      final plan = buildLoginFormPlan(declared(
        hasLogin: true,
        cookieFields: const ['sid'],
        hasCookieValidate: true,
      ));
      // Cookie 字段非空时账密框被闸掉，但按钮与「继续」（Cookie 提交）同页。
      expect(plan.password, isFalse);
      expect(plan.cookieFields, ['sid']);
      expect(plan.showGenericWebviewLogin, isTrue);
    });

    test('只有 loginWithWebview（nhentai 形态）→ 不显示（已有「通过网页登录」）', () {
      final plan =
          buildLoginFormPlan(declared(webviewUrl: 'https://nhentai.net/login/'));
      expect(plan.hasForm, isFalse);
      expect(plan.webviewUrl, 'https://nhentai.net/login/');
      expect(plan.showGenericWebviewLogin, isFalse);
    });

    test('login + loginWithWebview（ccc 形态）→ 不显示', () {
      final plan = buildLoginFormPlan(declared(
        hasLogin: true,
        webviewUrl: 'https://www.creative-comic.tw/zh/login',
      ));
      expect(plan.password, isTrue);
      expect(plan.showGenericWebviewLogin, isFalse);
    });

    test('webview + loginWithCookies（ehentai 形态）→ 不显示', () {
      final plan = buildLoginFormPlan(declared(
        webviewUrl: 'https://forums.e-hentai.org/index.php?act=Login&CODE=00',
        cookieFields: const ['ipb_member_id', 'ipb_pass_hash'],
        hasCookieValidate: true,
      ));
      expect(plan.hasForm, isTrue);
      expect(plan.showGenericWebviewLogin, isFalse);
    });

    test('什么都没声明（manga_dex 形态、account = null）→ 不显示', () {
      // ⚠️ 不能靠 `source.account != null` 判断：JS 源的 AccountConfig 是无条件
      // 挂上的，每个 JS 源都有。这里靠「能力为空」把无登录能力的源排除掉，
      // 否则会给它写 Cookie + 标一个假的「已登录」。
      final plan = buildLoginFormPlan(declared());
      expect(plan.hasForm, isFalse);
      expect(plan.showGenericWebviewLogin, isFalse);
    });

    test('探测失败（observed == false）→ 不显示（不能把「读不到」当「没配置」）', () {
      final capability = AccountLoginCapability.fromJs(JsAccountCapability.maybe(
        declaresAccount: true,
        unavailableReason: '稍后重试，或重新安装该源',
        canRetry: true,
      ));
      final plan = buildLoginFormPlan(capability);
      expect(plan.capabilityFailure, isTrue);
      expect(plan.showGenericWebviewLogin, isFalse);
    });

    test('声明了 webview 但 URL 为空 → 显示通用入口（源的网页登录本就开不起来）', () {
      // 源写了 `loginWithWebview` 却没写 URL：`webviewLoginUrl` 被归一成 null，
      // 页面上不会有「通过网页登录」。这时通用入口是唯一能打开网页的路。
      final plan = buildLoginFormPlan(const AccountLoginCapability(
        supportsPasswordLogin: true,
        webviewCheckStatus: true,
      ));
      expect(plan.webviewUrl, isNull);
      expect(plan.showGenericWebviewLogin, isTrue);
    });

    test('加载态（capability == null）→ 不显示', () {
      expect(buildLoginFormPlan(null).showGenericWebviewLogin, isFalse);
    });
  });

  group('shouldShowGenericWebviewLogin：再挡掉非 JS 源（没有可写的 CookieJar）', () {
    final plan = buildLoginFormPlan(declared(hasLogin: true));

    test('JS 源 → 显示', () {
      expect(shouldShowGenericWebviewLogin(plan, _prefixedKey), isTrue);
    });

    test('内置源（Picacg / JM 原生源）→ 不显示', () {
      expect(shouldShowGenericWebviewLogin(plan, 'picacg'), isFalse);
      expect(shouldShowGenericWebviewLogin(plan, 'jm'), isFalse);
    });

    test('`custom_js_` 前缀后为空 → 不显示', () {
      expect(shouldShowGenericWebviewLogin(plan, 'custom_js_'), isFalse);
    });

    test('声明了 webview 的源 → 不显示（即使它是 JS 源）', () {
      final webviewPlan =
          buildLoginFormPlan(declared(webviewUrl: 'https://example.com/login'));
      expect(shouldShowGenericWebviewLogin(webviewPlan, _prefixedKey), isFalse);
    });
  });

  // ==========================================================================
  // 地址推断：默认值尽力猜（可空），用户可改
  // ==========================================================================
  group('normalizeGenericWebviewLoginUrl：用户输入的地址', () {
    test('裸域名 / 带路径的裸地址 → 补 https', () {
      expect(normalizeGenericWebviewLoginUrl('wnacg.com').toString(),
          'https://wnacg.com');
      expect(normalizeGenericWebviewLoginUrl('wnacg.com/users-login.html')
          .toString(), 'https://wnacg.com/users-login.html');
    });

    test('完整 URL 原样保留（含 http / 端口 / 查询串）', () {
      expect(normalizeGenericWebviewLoginUrl('https://wnacg.com/').toString(),
          'https://wnacg.com/');
      expect(
          normalizeGenericWebviewLoginUrl('http://localhost:8080/login?a=1')
              .toString(),
          'http://localhost:8080/login?a=1');
    });

    test('前后空白会被去掉', () {
      expect(normalizeGenericWebviewLoginUrl('  wnacg.com  ').toString(),
          'https://wnacg.com');
    });

    test('空 / 含空白 / 非 http(s) / 没有 host → null', () {
      expect(normalizeGenericWebviewLoginUrl(''), isNull);
      expect(normalizeGenericWebviewLoginUrl('   '), isNull);
      expect(normalizeGenericWebviewLoginUrl('not a host'), isNull);
      expect(normalizeGenericWebviewLoginUrl('ftp://wnacg.com/'), isNull);
      expect(normalizeGenericWebviewLoginUrl('https://'), isNull);
    });
  });

  group('defaultGenericWebviewLoginUrl：从猜出来的域名拼默认值', () {
    test('域名 → https 根地址', () {
      expect(defaultGenericWebviewLoginUrl('wnacg.com'), 'https://wnacg.com/');
      // 源设置里可能写成 URL：归一成裸域名再拼。
      expect(defaultGenericWebviewLoginUrl('https://wnacg.com/x'),
          'https://wnacg.com/');
    });

    test('猜不到 → 空串（让用户自己填，不硬猜）', () {
      expect(defaultGenericWebviewLoginUrl(''), '');
      expect(defaultGenericWebviewLoginUrl('not a host'), '');
    });
  });

  group('genericWebviewCookieOrigin：抓 Cookie 用站点根', () {
    test('去掉登录页路径与查询串，保留 scheme / host', () {
      expect(
          genericWebviewCookieOrigin(
                  Uri.parse('https://www.wnacg.com/users-login.html?x=1'))
              .toString(),
          'https://www.wnacg.com/');
    });

    test('保留端口（本地 / 自建服务）', () {
      expect(
          genericWebviewCookieOrigin(Uri.parse('http://localhost:8080/login'))
              .toString(),
          'http://localhost:8080/');
    });
  });

  // ==========================================================================
  // 抓到的 Cookie 怎么变成标准 Cookie 串
  // ==========================================================================
  group('serializeWebviewCookies', () {
    test('普通键值对拼成标准 Cookie 串', () {
      expect(serializeWebviewCookies({'a': '1', 'b': '2'}), 'a=1; b=2');
    });

    test('值里的等号 / 冒号 / 百分号原样保留', () {
      expect(serializeWebviewCookies({'token': 'abc==', 'sig': 'a:b%20c'}),
          'token=abc==; sig=a:b%20c');
    });

    test('值里的分号用引号包住，交给粘贴入口的解析器仍能取回原值', () {
      final text = serializeWebviewCookies({'name': 'a;b', 'other': '1'});
      expect(parseCookieHeader(text), {'name': 'a;b', 'other': '1'});
    });

    test('名字为空的条目跳过', () {
      expect(serializeWebviewCookies({'': 'x', 'a': '1'}), 'a=1');
    });

    test('值里有引号 / 反斜杠的条目跳过（Cookie 串无法无损转义）', () {
      expect(
        serializeWebviewCookies({'bad': 'a"b', 'worse': 'a\\b', 'good': '1'}),
        'good=1',
      );
    });
  });

  // ==========================================================================
  // 「我已登录」→ 抓 Cookie → 验证 → 落盘
  // ==========================================================================
  group('finishGenericWebviewLogin：顺序与失败边界', () {
    test('没有抓到 Cookie → 失败，且不调用落盘', () async {
      var persisted = 0;
      final outcome = await finishGenericWebviewLogin(
        readCookies: () async => const {},
        persistCookies: (text) async {
          persisted++;
          return const FreeCookieLoginResult.success();
        },
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, contains('没有读到任何 Cookie'));
      expect(persisted, 0);
    });

    test('读 Cookie 抛错 → 失败但原因可读（不把 StateError 前缀甩给用户）', () async {
      final outcome = await finishGenericWebviewLogin(
        readCookies: () async => throw StateError('网页还没加载完成，请稍候再试'),
        persistCookies: (_) async => const FreeCookieLoginResult.success(),
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, contains('读取网页 Cookie 失败'));
      expect(outcome.message, contains('网页还没加载完成'));
      expect(outcome.message, isNot(contains('Bad state')));
    });

    test('抓到的 Cookie 全部无法序列化 → 失败，不提交空串', () async {
      var persisted = 0;
      final outcome = await finishGenericWebviewLogin(
        // 只有非法值：序列化后为空串（见 serializeWebviewCookies）。
        readCookies: () async => {'PHPSESSID': 'a"b'},
        persistCookies: (text) async {
          persisted++;
          return const FreeCookieLoginResult.success();
        },
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, contains('无法写入'));
      expect(persisted, 0);
    });

    test('落盘失败（验证没过）→ 失败原因原样带回页面', () async {
      final outcome = await finishGenericWebviewLogin(
        readCookies: () async => {'PHPSESSID': '1'},
        persistCookies: (_) async =>
            const FreeCookieLoginResult.failure('站点返回 HTTP 403'),
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, '站点返回 HTTP 403');
    });

    test('成功 → 带回落盘结果（条数用于提示文案）', () async {
      final outcome = await finishGenericWebviewLogin(
        readCookies: () async => {'PHPSESSID': '1', 'auth': '2'},
        persistCookies: (text) async {
          expect(text, 'PHPSESSID=1; auth=2');
          return const FreeCookieLoginResult.success(count: 2);
        },
      );
      expect(outcome.ok, isTrue);
      expect(outcome.result?.count, 2);
    });
  });

  group('抓到的 Cookie 真的写进该源 CookieJar（复用粘贴入口的验证/落盘）', () {
    late ComicSource source;

    setUp(() {
      source = ComicSource.named(
        key: _prefixedKey,
        name: '绅士漫画',
        sourceDataPath: 'wnacgt.test',
        requiresLogin: false,
      );
      // 登录态镜像会走文件写入；本用例只关心 data 里的键。
      source.writeDataFile = (path, contents) async {};
    });

    Future<CookieProbeResponse> okProbe(Uri uri, List<Cookie> cookies) async =>
        (status: 200, body: '');

    Future<FreeCookieLoginResult> persist(
      CookieJar jar, {
      FreeCookieProbe? probe,
    }) =>
        finishGenericWebviewLogin(
          readCookies: () async => {
            'ipb_member_id': '12345',
            'ipb_pass_hash': 'abc',
            'other': '2',
          },
          persistCookies: (cookieText) => submitFreeCookieLogin(
            source,
            _jsKey,
            host: 'wnacg.com',
            cookieText: cookieText,
            jarOverride: jar,
            probe: probe ?? okProbe,
          ),
        ).then((outcome) {
          if (!outcome.ok) {
            return FreeCookieLoginResult.failure(outcome.message);
          }
          return outcome.result!;
        });

    test('成功：三条 Cookie 只对该 host 生效，并镜像 token', () async {
      final jar = CookieJar();
      final result = await persist(jar);
      expect(result.ok, isTrue, reason: result.message);
      expect(result.count, 3);
      expect(source.data['token'], 'logged_in');
      expect(source.isLoggedIn, isTrue);

      final forHost = await jar.loadForRequest(Uri.parse('https://wnacg.com/'));
      expect(forHost.map((c) => c.name),
          containsAll(<String>['ipb_member_id', 'ipb_pass_hash', 'other']));
      final forOther =
          await jar.loadForRequest(Uri.parse('https://example.com/'));
      expect(forOther, isEmpty);
    });

    test('站点验证失败：不写 jar、不标登录，失败原因回给页面', () async {
      final jar = CookieJar();
      final result = await persist(
        jar,
        probe: (uri, cookies) async => (status: 403, body: ''),
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('HTTP 403'));
      expect(source.isLoggedIn, isFalse);
      // 验证失败不落盘：用户在网页页重试不会撞上旧 Cookie。
      expect(await jar.loadForRequest(Uri.parse('https://wnacg.com/')), isEmpty);
    });
  });

  // ==========================================================================
  // 登录页 UI：按钮位置 / 显示条件 / 地址确认框
  // ==========================================================================
  group('登录页「网页登录」按钮', () {
    tearDown(() => JsSources.index.remove(_jsKey));

    testWidgets('只有 login（wnacg 形态）→ 「继续」右侧出现「网页登录」',
        (tester) async {
      await pumpLogin(tester, jsSource(), declared(hasLogin: true));

      expect(find.text('继续'), findsOneWidget);
      expect(find.text(kGenericWebviewLoginLabel), findsOneWidget);
      expect(find.widgetWithText(OutlinedButton, kGenericWebviewLoginLabel),
          findsOneWidget);

      // 位置断言：同一行，且「网页登录」在「继续」右边。
      final continueCenter = tester.getCenter(find.text('继续'));
      final webviewCenter =
          tester.getCenter(find.text(kGenericWebviewLoginLabel));
      expect(webviewCenter.dy, moreOrLessEquals(continueCenter.dy));
      expect(webviewCenter.dx, greaterThan(continueCenter.dx));
      expect(tester.takeException(), isNull);
    });

    testWidgets('只有 loginWithCookies → Cookie 框 + 「继续」+「网页登录」',
        (tester) async {
      await pumpLogin(
        tester,
        jsSource(),
        declared(cookieFields: const ['sid'], hasCookieValidate: true),
      );

      expect(find.text('sid'), findsOneWidget);
      expect(find.text('继续'), findsOneWidget);
      expect(find.text(kGenericWebviewLoginLabel), findsOneWidget);
      // Cookie 字段与账密框互斥，这里不该出现账密框。
      expect(find.text('用户名'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('已有 loginWithWebview 的源不出现「网页登录」，只保留「通过网页登录」',
        (tester) async {
      await pumpLogin(
        tester,
        jsSource(),
        declared(
          hasLogin: true,
          webviewUrl: 'https://www.creative-comic.tw/zh/login',
        ),
      );

      expect(find.text(kGenericWebviewLoginLabel), findsNothing);
      expect(find.text('通过网页登录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源（非 JS 源）不出现「网页登录」', (tester) async {
      final builtIn = ComicSource.named(
        key: 'picacg',
        name: 'Picacg',
        requiresLogin: false,
      );
      await pumpLogin(tester, builtIn, declared(hasLogin: true));

      expect(find.text('继续'), findsOneWidget);
      expect(find.text(kGenericWebviewLoginLabel), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('什么都没声明的源不出现「网页登录」', (tester) async {
      await pumpLogin(tester, jsSource(), declared());
      expect(find.text(kGenericWebviewLoginLabel), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('320dp + 2 倍字号：两个按钮不溢出', (tester) async {
      await pumpLogin(
        tester,
        jsSource(),
        declared(hasLogin: true),
        width: 320,
        textScale: 2,
      );

      expect(find.text('继续'), findsOneWidget);
      expect(find.text(kGenericWebviewLoginLabel), findsOneWidget);
      // 溢出会在测试里以 RenderFlex overflow 异常暴露出来。
      expect(tester.takeException(), isNull);
    });

    testWidgets('点「网页登录」→ 先弹地址确认框，默认值来自源设置里的域名',
        (tester) async {
      JsSources.index[_jsKey] = record(declaredSettings: {
        'domainSelection': {'title': 'Domain Selection', 'type': 'select'},
        'domain0': {
          'title': 'Custom Domain',
          'type': 'input',
          'default': 'wnacg.com',
        },
      });
      await pumpLogin(tester, jsSource(), declared(hasLogin: true));

      await tester.tap(find.text(kGenericWebviewLoginLabel));
      await tester.pumpAndSettle();

      // 地址必须摆出来让用户确认/修改，而不是猜一个直接打开。
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('打开'), findsOneWidget);
      expect(
        tester.widget<TextField>(dialogUrlField()).controller!.text,
        'https://wnacg.com/',
      );

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点「网页登录」→ 默认地址优先取源声明的注册页（① 最准）',
        (tester) async {
      // 设置里也有域名（③），但注册页（①）更可信：打开网页登录要的是「人能打开
      // 的站点」，注册页正是源作者写给用户点开的地址。
      JsSources.index[_jsKey] = record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      await pumpLogin(
        tester,
        jsSource(),
        declared(
          hasLogin: true,
          registerWebsite: 'https://www.manga2026.com/web/login/loginByAccount',
        ),
      );

      await tester.tap(find.text(kGenericWebviewLoginLabel));
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(dialogUrlField()).controller!.text,
        'https://www.manga2026.com/',
      );
      // 用户要知道这个默认值有多可信：说明文字必须点明来源。
      expect(find.textContaining('注册页'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('设置里猜不到域名 → 对话框异步补默认值（源文件静态扫描回调）',
        (tester) async {
      // 真实扫描要读磁盘，`testWidgets` 的 FakeAsync 下文件 IO 不会完成；这里只验
      // 对话框与异步默认值的接线（扫描逻辑本身在 js_cookie_domain_inference_test /
      // js_free_cookie_login_test 覆盖）。
      await tester.pumpWidget(MaterialApp(
        home: GenericWebviewLoginUrlDialog(
          resolveDefault: () async => const CookieDomainGuess(
            'example.org',
            CookieDomainSource.sourceTextScan,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'https://example.org/',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('默认值为空且猜不到时，地址框留空由用户自己填', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: GenericWebviewLoginUrlDialog(),
      ));
      await tester.pumpAndSettle();

      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      // 地址为空时点「打开」必须拦住，不能打开一个空地址。
      await tester.tap(find.text('打开'));
      await tester.pump();
      expect(find.textContaining('请输入有效的站点地址'), findsOneWidget);
    });

    testWidgets('填了非法地址 → 就地报错，不打开网页', (tester) async {
      JsSources.index[_jsKey] = record();
      await pumpLogin(tester, jsSource(), declared(hasLogin: true));
      await tester.tap(find.text(kGenericWebviewLoginLabel));
      await tester.pumpAndSettle();

      await tester.enterText(dialogUrlField(), 'not a host');
      await tester.tap(find.text('打开'));
      await tester.pump();

      expect(find.textContaining('请输入有效的站点地址'), findsOneWidget);
      // 仍在对话框里，没有跳去网页页。
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有 Cookie 字段时，粘贴 Cookie 入口仍与「网页登录」共存',
        (tester) async {
      // 两个兜底入口面向不同场景：网页登录自动抓；粘贴口在方无法打开网页（桌面无
      // webview、站点打不开）时仍可用。这里只锁它们不互相顶掉。
      JsSources.index[_jsKey] = record();
      await pumpLogin(tester, jsSource(), declared(hasLogin: true));
      expect(find.text('粘贴 Cookie 登录'), findsOneWidget);
      expect(find.text(kGenericWebviewLoginLabel), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  // ─────────────────────────────────────────────────────────────────────
  // 回归：「抓到的 Cookie 里没有登录态」不得当成登录成功
  //
  // ## 真机事故（2026-12-12）
  //
  // 用户在网页里点了**退出登录**，回 App 点「我已登录」，仍然把 Cookie 写了进去。
  // 因为 `getCookies(origin)` 拿的是该域**全部** Cookie——登出后站点仍留着
  // Cloudflare 的 `cf_clearance` / `__cf_bm`，于是「非空」就通过了；而落盘前的
  // 验证只到「请求站点根 2xx/3xx」，站点根对未登录访问同样返回 200。
  //
  // 修法：抓完先判「像不像登录态」——
  // * 源声明了 `loginWithCookies.fields` → **精确判**，每项都要有非空值；
  // * 没声明 → 会话类 Cookie 名启发式（见 `hasLikelySessionCookie`）。
  // ─────────────────────────────────────────────────────────────────────
  group('hasLikelySessionCookie：判「抓到的 Cookie 算不算登录态」', () {
    test('会话类命名命中：PHPSESSID / access_token / ipb_member_id', () {
      expect(hasLikelySessionCookie({'PHPSESSID': 'x'}), isTrue);
      expect(hasLikelySessionCookie({'access_token': 'x'}), isTrue);
      expect(hasLikelySessionCookie({'ipb_member_id': '123'}), isTrue);
      expect(hasLikelySessionCookie({'uid': '9'}), isTrue);
    });

    test('只有 Cloudflare / 统计类 Cookie → 不算登录态（本次误判的来源）', () {
      expect(
        hasLikelySessionCookie({
          'cf_clearance': 'abc',
          '__cf_bm': 'def',
          '_cfuvid': 'ghi',
          '_ga': 'GA1.2.3',
          '_gid': 'GA1.2.4',
        }),
        isFalse,
        reason: '这些在**登出后仍然存在**，不能当登录态',
      );
    });

    test('空值不算命中', () {
      expect(hasLikelySessionCookie({'PHPSESSID': ''}), isFalse);
    });

    test('空 map → 不算', () {
      expect(hasLikelySessionCookie(<String, String>{}), isFalse);
    });

    test('源声明了精确字段 → 每项都必须有非空值', () {
      const required = <String>['ipb_member_id', 'ipb_pass_hash'];
      expect(
        hasLikelySessionCookie(
          {'ipb_member_id': '1', 'ipb_pass_hash': '2'},
          requiredNames: required,
        ),
        isTrue,
      );
      // 缺一项 → 不算（哪怕有其它会话类 Cookie）
      expect(
        hasLikelySessionCookie(
          {'ipb_member_id': '1', 'PHPSESSID': 'x'},
          requiredNames: required,
        ),
        isFalse,
      );
      // 一项空值 → 不算
      expect(
        hasLikelySessionCookie(
          {'ipb_member_id': '1', 'ipb_pass_hash': ''},
          requiredNames: required,
        ),
        isFalse,
      );
    });
  });

  group('finishGenericWebviewLogin：抓取 + 判据 + 重试', () {
    /// 构造一个「按脚本逐次返回」的假读 Cookie 函数。
    ///
    /// 每一轮取下一个 map；脚本用尽后一直返回最后一个。用来验证重试行为。
    Future<Map<String, String>> Function() readCookiesSequence(
        List<Map<String, String>> sequence) {
      var index = 0;
      return () async {
        final value = sequence[index < sequence.length ? index : sequence.length - 1];
        if (index < sequence.length) index++;
        return value;
      };
    }

    test('只抓到 Cloudflare 类 Cookie → 拒绝，不落盘', () async {
      var persisted = false;
      final outcome = await finishGenericWebviewLogin(
        readCookies: readCookiesSequence([
          {'cf_clearance': 'x', '__cf_bm': 'y'},
        ]),
        persistCookies: (_) async {
          persisted = true;
          return const FreeCookieLoginResult.success(count: 2, skipped: 0);
        },
      );
      expect(outcome.ok, isFalse);
      expect(persisted, isFalse, reason: '没有登录态就不能写 jar');
      expect(outcome.message, contains('没有检测到登录状态'));
    });

    test('第一轮空 / 无会话 Cookie，第二轮拿到 → 重试后成功（登录跳转延迟）', () async {
      var persisted = false;
      final outcome = await finishGenericWebviewLogin(
        readCookies: readCookiesSequence([
          {'cf_clearance': 'x'}, // 第一轮：跳转还没落地
          {'cf_clearance': 'x', 'PHPSESSID': 'sess-1'}, // 第二轮：会话到手
        ]),
        persistCookies: (_) async {
          persisted = true;
          return const FreeCookieLoginResult.success(count: 2, skipped: 0);
        },
      );
      expect(outcome.ok, isTrue, reason: '重试必须能等到登录跳转落地');
      expect(persisted, isTrue);
    });

    test('源声明了精确字段 → 缺字段时拒绝，齐了才通过', () async {
      const required = <String>['ipb_member_id', 'ipb_pass_hash'];
      var persisted = false;
      var calls = 0;
      final outcome = await finishGenericWebviewLogin(
        readCookies: () async {
          calls++;
          // 三轮都是「有 member 缺 pass_hash」：不该通过。
          return {'ipb_member_id': '1', 'cf_clearance': 'x'};
        },
        persistCookies: (_) async {
          persisted = true;
          return const FreeCookieLoginResult.success(count: 2, skipped: 0);
        },
        requiredCookieNames: required,
      );
      expect(outcome.ok, isFalse);
      expect(persisted, isFalse);
      expect(calls, greaterThan(1), reason: '应该重试过（跳转可能还没落地）');
      expect(outcome.message, contains('ipb_member_id'));
    });

    test('读取抛错 → 报「读取网页 Cookie 失败」而不是静默成功', () async {
      final outcome = await finishGenericWebviewLogin(
        readCookies: () async => throw StateError('登录窗口还没打开'),
        persistCookies: (_) async =>
            const FreeCookieLoginResult.success(count: 1, skipped: 0),
      );
      expect(outcome.ok, isFalse);
      expect(outcome.message, contains('读取网页 Cookie 失败'));
    });
  });
}
