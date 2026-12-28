/// 87 计划阶段2 B 组：EH 登录链路上的 `igneous` 语义。
///
/// 不跑页面层默认 `_submit` 的 `validateCookies` 网络路径（会真实请求
/// `home.php`，需要伪造整条 dio 链，脆弱且与测试目的无关）。改为：
/// 1. 纯函数 + `persistAccountCookies` 直测「候选无 igneous 保留旧值 / 手填优先」；
/// 2. `EhLoginPage` 注入 `igneousFetcher` 计数，验证「登录成功自动触发一次」与
///    「失败不影响登录」——Webview 入口用最小 fake，手填入口用 `submitCredentials`
///    替身绕开网络。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/network/cookie_jar.dart';
import 'package:picakeep/network/eh_network/eh_igneous.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/account_operation_scope.dart';
import 'package:picakeep/pages/online_comic/account_webview_login.dart';
import 'package:picakeep/pages/online_comic/eh_login_page.dart';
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

class _Reader implements AccountLoginReader {
  _Reader(this.values);

  final Map<String, String> values;
  int reads = 0;

  @override
  Future<Map<String, String>> cookies(String url) async {
    reads++;
    return values;
  }

  @override
  Future<String?> userAgent() async => 'test-ua';
}

class _Browser implements AccountLoginWebview {
  _Browser(this.onTitle, this.onClosed);

  final AccountLoginTitle onTitle;
  final VoidCallback onClosed;
  int closeRequests = 0;
  bool closed = false;

  @override
  bool get requiresLoginTransition => false;

  @override
  Future<void> open() async {}

  @override
  void requestClose() => closeRequests++;

  void finish() {
    if (closed) return;
    closed = true;
    onClosed();
  }

  @override
  void dispose() => finish();
}

const _ehCookies = {
  'ipb_member_id': 'test-id',
  'ipb_pass_hash': 'test-hash',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late CookieJarSql jar;
  var counter = 0;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  Cookie seed(String host, String name, String value) => Cookie(name, value)
    ..domain = host
    ..path = '/';

  String valueOf(String site, String name) {
    var value = '';
    for (final cookie in jar.loadForRequest(Uri.parse(site))) {
      if (cookie.name == name) value = cookie.value;
    }
    return value;
  }

  bool hasCookie(String site, String name) =>
      jar.loadForRequest(Uri.parse(site)).any((cookie) => cookie.name == name);

  void seedOldIgneous() {
    for (final site in ['https://e-hentai.org/', 'https://exhentai.org/']) {
      final host = Uri.parse(site).host;
      jar.saveFromResponse(Uri.parse(site), <Cookie>[
        seed(host, 'ipb_member_id', 'old-id'),
        seed(host, 'ipb_pass_hash', 'old-hash'),
        seed(host, 'igneous', 'old'),
      ]);
    }
  }

  /// 与 `EhLoginPage._submit` 相同的「合并旧值 → 双域落库」序列，跳过网络校验。
  Future<void> submitMerged(Map<String, String> candidate) async {
    final stored = readStoredEhIgneous(jar, preferredHost: 'e-hentai.org');
    final merged = mergeEhIgneousCandidate(
      candidate: candidate,
      stored: stored,
    );
    await persistAccountCookies(
      jar: jar,
      source: ComicSource.named(key: 'eh-igneous-test', name: 'Test'),
      replacements: {
        Uri.parse('https://e-hentai.org/'): merged,
        Uri.parse('https://exhentai.org/'): merged,
      },
      identityCookieNames: const {
        'ipb_member_id',
        'ipb_pass_hash',
        'igneous',
        'star',
      },
      authenticate: () async => {'token': 'ok'},
    );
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
    root = await Directory.systemTemp.createTemp('picakeep_87_login_');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${root.path}/data');
    await ComicSource.init();
    appdata.settings[20] = '0';
  });

  setUp(() {
    jar = CookieJarSql(
        '${root.path}${Platform.pathSeparator}cookies-${counter++}.db');
    appdata.settings[20] = '0';
  });

  tearDown(() => jar.dispose());

  tearDownAll(() async {
    EhNetwork().cookieJar.dispose();
    PathProviderPlatform.instance = originalPaths;
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言。
    }
  });

  group('B1 候选无 igneous 时保留旧值', () {
    test('两域旧值 old 不被删除，合并后原样落库', () async {
      seedOldIgneous();

      final stored = readStoredEhIgneous(jar, preferredHost: 'e-hentai.org');
      expect(stored, 'old');
      final merged = mergeEhIgneousCandidate(
        candidate: const {
          'ipb_member_id': 'new-id',
          'ipb_pass_hash': 'new-hash'
        },
        stored: stored,
      );
      expect(merged['igneous'], 'old');

      await submitMerged(
        const {'ipb_member_id': 'new-id', 'ipb_pass_hash': 'new-hash'},
      );

      for (final site in ['https://e-hentai.org/', 'https://exhentai.org/']) {
        expect(valueOf(site, 'igneous'), 'old', reason: site);
        expect(valueOf(site, 'ipb_member_id'), 'new-id');
        expect(valueOf(site, 'ipb_pass_hash'), 'new-hash');
      }
      // 未合并时同一序列会把两域 igneous 一起删掉——这正是本计划修掉的回归。
      expect(hasCookie('https://e-hentai.org/', 'igneous'), isTrue);
    });

    test('旧值只在另一域时同样被保留', () async {
      jar.saveFromResponse(Uri.parse('https://exhentai.org/'), <Cookie>[
        seed('exhentai.org', 'igneous', 'ex-only'),
      ]);

      await submitMerged(const {
        'ipb_member_id': 'new-id',
        'ipb_pass_hash': 'new-hash',
      });

      expect(valueOf('https://e-hentai.org/', 'igneous'), 'ex-only');
      expect(valueOf('https://exhentai.org/', 'igneous'), 'ex-only');
    });
  });

  group('B4 手填 igneous 优先', () {
    test('候选带 new 时原样返回并落库，旧值不覆盖', () async {
      seedOldIgneous();

      final merged = mergeEhIgneousCandidate(
        candidate: const {
          'ipb_member_id': 'new-id',
          'ipb_pass_hash': 'new-hash',
          'igneous': 'new',
        },
        stored: readStoredEhIgneous(jar, preferredHost: 'e-hentai.org'),
      );
      expect(merged['igneous'], 'new');

      await submitMerged(const {
        'ipb_member_id': 'new-id',
        'ipb_pass_hash': 'new-hash',
        'igneous': 'new',
      });

      expect(valueOf('https://e-hentai.org/', 'igneous'), 'new');
      expect(valueOf('https://exhentai.org/', 'igneous'), 'new');
    });
  });

  group('B2/B3 Webview 登录后的 best-effort 获取', () {
    Future<(int, AccountOperationController)> openLogin(
      WidgetTester tester,
      EhLoginPage page,
    ) async {
      final operations = AccountOperationController();
      addTearDown(operations.dispose);
      await tester.pumpWidget(MaterialApp(
        builder: (context, child) =>
            AccountOperationScope(controller: operations, child: child!),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => page),
              ),
              child: const Text('open-login'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('open-login'));
      await tester.pumpAndSettle();
      return (0, operations);
    }

    Future<void> startWebview(WidgetTester tester) async {
      await tester.ensureVisible(find.text('在 Webview 中登录'));
      await tester.tap(find.text('在 Webview 中登录'));
      await tester.pump();
    }

    testWidgets('登录成功后自动触发一次 igneous 获取', (tester) async {
      var calls = 0;
      var submissions = 0;
      late _Browser browser;
      final page = EhLoginPage(
        webviewFactory: (context, url, event, close) =>
            browser = _Browser(event, close),
        submitCredentials: (_) async {
          submissions++;
        },
        igneousFetcher: () async {
          calls++;
          return const Res(true);
        },
      );
      await openLogin(tester, page);

      await startWebview(tester);
      browser.onTitle('E-Hentai Forums', _Reader(_ehCookies));
      await tester.pump();
      expect(calls, 0, reason: '页面还开着，凭据尚未提交');
      browser.finish();
      await tester.pumpAndSettle();

      expect(submissions, 1);
      expect(calls, 1, reason: '登录成功必须触发且只触发一次');
      expect(find.byType(EhLoginPage), findsNothing, reason: '登录成功应退出登录页');
      expect(tester.takeException(), isNull);
    });

    testWidgets('获取失败（返回 error）不影响登录结果', (tester) async {
      var calls = 0;
      late _Browser browser;
      await openLogin(
        tester,
        EhLoginPage(
          webviewFactory: (context, url, event, close) =>
              browser = _Browser(event, close),
          submitCredentials: (_) async {},
          igneousFetcher: () async {
            calls++;
            return const Res.error('里站权限或网络出口受限（mystery），请更换网络后重试',
                errorCode: ResErrorCode.accessDenied);
          },
        ),
      );

      await startWebview(tester);
      browser.onTitle('E-Hentai Forums', _Reader(_ehCookies));
      await tester.pump();
      browser.finish();
      await tester.pumpAndSettle();

      expect(calls, 1);
      expect(find.byType(EhLoginPage), findsNothing);
      expect(find.text('登录成功'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('获取抛异常也不外泄到登录链路', (tester) async {
      var calls = 0;
      late _Browser browser;
      await openLogin(
        tester,
        EhLoginPage(
          webviewFactory: (context, url, event, close) =>
              browser = _Browser(event, close),
          submitCredentials: (_) async {},
          igneousFetcher: () async {
            calls++;
            throw StateError('boom');
          },
        ),
      );

      await startWebview(tester);
      browser.onTitle('E-Hentai Forums', _Reader(_ehCookies));
      await tester.pump();
      browser.finish();
      await tester.pumpAndSettle();

      expect(calls, 1);
      expect(find.byType(EhLoginPage), findsNothing);
      expect(find.textContaining('boom'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('登录提交失败时不触发 igneous 获取', (tester) async {
      var calls = 0;
      late _Browser browser;
      await openLogin(
        tester,
        EhLoginPage(
          webviewFactory: (context, url, event, close) =>
              browser = _Browser(event, close),
          submitCredentials: (_) async {
            throw StateError('test storage failure');
          },
          igneousFetcher: () async {
            calls++;
            return const Res(true);
          },
        ),
      );

      await startWebview(tester);
      browser.onTitle('E-Hentai Forums', _Reader(_ehCookies));
      await tester.pump();
      browser.finish();
      await tester.pump();

      expect(calls, 0, reason: '登录没成功就不该白跑一次 igneous 请求');
      expect(find.byType(EhLoginPage), findsOneWidget);
      expect(find.textContaining('test storage failure'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('手填路径：注入 submit 替身时整体替换提交，不触发 igneous 获取', (tester) async {
      // `_loginManually` 走 `widget.submitCredentials ?? _submit`：注入替身即
      // 整段替换提交（含 `_submit` 内的合并与 best-effort 获取），这是既有语义。
      // 合并语义由 B1、B4 直测覆盖；**真实 `_submit` 手填路径的 best-effort
      // fetcher 触发受 `submitCredentials ?? _submit` 整段替换限制，无自动化覆盖**
      // （`_submit` 的 `authenticate` 会真实打 home.php，用例不走那条网络）。
      var calls = 0;
      var submissions = 0;
      await openLogin(
        tester,
        EhLoginPage(
          submitCredentials: (_) async {
            submissions++;
          },
          igneousFetcher: () async {
            calls++;
            return const Res(true);
          },
        ),
      );

      await tester.enterText(find.byType(TextField).at(0), 'test-id');
      await tester.enterText(find.byType(TextField).at(1), 'test-hash');
      await tester.ensureVisible(find.widgetWithText(FilledButton, '登录'));
      await tester.tap(find.widgetWithText(FilledButton, '登录'));
      await tester.pumpAndSettle();

      expect(submissions, 1);
      expect(find.byType(EhLoginPage), findsNothing);
      expect(calls, 0);
      expect(tester.takeException(), isNull);
    });
  });
}
