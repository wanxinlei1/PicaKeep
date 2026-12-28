// 登录入口判据 + 退出登录（2026-12-12 真机反馈回归）。
//
// ## 用户反馈
//
// 1. 「那包子漫画的没有网址的？」（→ 见 `js_webview_login_domain_acquire_test.dart`）
// 2. 「绅士登录后没有退出登录功能吗」→ 本文件的「退出登录」组
// 3. 「对了这三个的登录没有吗」（截图里「嗨皮漫画」「H-Comic」「hitomi.la」都显示
//    「登录 > 未登录」）→ 本文件的 `sourceHasLoginEntry` 组
//
// ## 为什么判据要看安装索引而不是 `source.account`
//
// JS 源的 `AccountConfig` 是 `refreshJsSourceRegistrations` **无条件挂上**的，
// 所以 `source.account != null` 对「源有没有登录能力」零信息量：happy / hcomic /
// hitomi 这类根本没声明 `account` 的源也会得到入口。真实声明在安装索引：
// `JsSourceRecord.account`（安装期元信息）与 `declaredCapabilities`（能力位）。
//
// ## 测试环境限制
//
// `flutter_qjs` 原生库在单测里不可用，所以这里**不建引擎**：全部走安装索引这条
// 纯内存快路径（与 `comic_source_settings_capability_test.dart` 同一做法）。

import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/host/host_cookie.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/js_source_login_page.dart';
import 'package:picakeep/pages/accounts/login_page.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';

const String _jsKey = 'loginentry';
const String _prefixedKey = 'custom_js_$_jsKey';

/// 退出登录被调用了几次（`AccountConfig.logout` 是夹具里唯一能观测到的动作）。
var logoutCalls = 0;

/// 登记一条安装记录（模拟装源时写进索引的那一条）。
void installRecord({
  String jsKey = _jsKey,
  List<String> declaredCapabilities = const <String>[],
  JsAccountCapability? account,
}) {
  JsSources.index[jsKey] = JsSourceRecord(
    key: jsKey,
    name: '入口测试源',
    version: '1.0.0',
    minAppVersion: '0.0.0',
    url: '',
    installedAt: DateTime.utc(2026),
    declaredCapabilities: declaredCapabilities,
    account: account,
  );
}

/// 造一个自定源（账号配置与真实注册链路同形：无条件挂 [AccountConfig]）。
ComicSource addJsSource({
  String jsKey = _jsKey,
  String name = '入口测试源',
  void Function(ComicSource source)? onLogout,
}) {
  late final ComicSource source;
  source = ComicSource.named(
    key: 'custom_js_$jsKey',
    name: name,
    requiresLogin: false,
    account: AccountConfig(
      login: (username, password) async => const Res(true),
      logout: () async {
        logoutCalls++;
        onLogout?.call(source);
      },
    ),
  );
  ComicSource.sources.add(source);
  return source;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    logoutCalls = 0;
    appdata.settings = Appdata().settings;
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index.remove(_jsKey);
    JsSources.dataOf(_jsKey).clear();
    disposeCookieJar(_jsKey);
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index.remove(_jsKey);
    JsSources.dataOf(_jsKey).clear();
    disposeCookieJar(_jsKey);
    JsSources.resetStoreForTesting();
  });

  // ==========================================================================
  // C：登录入口判据
  // ==========================================================================
  group('sourceHasLoginEntry：源到底有没有登录能力', () {
    test('没有声明 account 的源（happy / hcomic / hitomi 形态）→ 不给入口', () {
      // 安装期能力位只有 search / comic：源里根本没有 `account` 对象。
      installRecord(declaredCapabilities: const ['search', 'comic']);
      final source = addJsSource();
      expect(sourceHasLoginEntry(source), isFalse,
          reason: '这就是用户截图里那三个源：不该显示「登录 > 未登录」');
      expect(sourceShowsAccountEntry(source), isFalse);
    });

    test('安装期登记了账号元信息（新装的账密源）→ 给入口', () {
      installRecord(
        declaredCapabilities: const ['search', 'comic', 'account'],
        account: const JsAccountCapability(hasLogin: true),
      );
      expect(sourceHasLoginEntry(addJsSource()), isTrue);
    });

    test('老源：能力位说有 account、索引里没有账号元信息 → 乐观给入口（不能误藏）', () {
      installRecord(declaredCapabilities: const ['search', 'account']);
      expect(sourceHasLoginEntry(addJsSource()), isTrue);
    });

    test('索引里连能力位都没登记（极老 / 异常索引）→ 乐观给入口', () {
      installRecord();
      expect(sourceHasLoginEntry(addJsSource()), isTrue);
    });

    test('索引里查不到这条记录（未装载 / 记录丢失）→ 乐观给入口', () {
      // 不调 installRecord。
      expect(sourceHasLoginEntry(addJsSource()), isTrue);
    });

    test('内置源：account 非 null 给入口，account 为 null 不给', () {
      final withAccount = ComicSource.named(
        key: 'picacg',
        name: 'Picacg',
        account: AccountConfig(login: (u, p) async => const Res(true)),
      );
      final withoutAccount =
          ComicSource.named(key: 'ehentai', name: 'E-Hentai');
      expect(sourceHasLoginEntry(withAccount), isTrue);
      expect(sourceHasLoginEntry(withoutAccount), isFalse);
    });
  });

  group('sourceShowsAccountEntry：已登录一定显示账号区', () {
    test('索引说没有登录能力、但源侧已登录 → 仍显示（否则用户无法退出）', () {
      installRecord(declaredCapabilities: const ['search', 'comic']);
      final source = addJsSource();
      // 源自己登着（源侧 `.data['account']` 有值），索引里的能力位是旧的。
      JsSources.dataOf(_jsKey)['account'] = ['user', 'pwd'];
      expect(sourceHasLoginEntry(source), isFalse);
      expect(sourceShowsAccountEntry(source), isTrue);
    });

    test('未登录且没有能力 → 不显示', () {
      installRecord(declaredCapabilities: const ['search']);
      expect(sourceShowsAccountEntry(addJsSource()), isFalse);
    });

    test('有能力的未登录源 → 显示', () {
      installRecord(
        declaredCapabilities: const ['search', 'account'],
        account: const JsAccountCapability(hasLogin: true),
      );
      expect(sourceShowsAccountEntry(addJsSource()), isTrue);
    });
  });

  // ==========================================================================
  // B：退出登录
  // ==========================================================================
  group('logoutSourceAccount：与内置源同语义', () {
    test('调用源自己的 logout（并通知在线列表刷新）', () async {
      installRecord(
        declaredCapabilities: const ['search', 'account'],
        account: const JsAccountCapability(hasLogin: true),
      );
      final source = addJsSource();
      await logoutSourceAccount(source);
      expect(logoutCalls, 1);
    });

    test('清掉宿主代写进该源 CookieJar 的 Cookie', () async {
      // 「网页登录 / 粘贴 Cookie」是宿主直接写 `cookieJarFor(jsKey)`：源自己的
      // logout 不知道这回事，宿主必须把它一起清掉，否则界面显示未登录、站点侧
      // 仍带着有效 Cookie（绅士漫画最典型）。
      installRecord(declaredCapabilities: const ['search', 'account']);
      final source = addJsSource();
      final uri = Uri.parse('https://example.com/');
      final jar = cookieJarFor(_jsKey);
      await jar.saveFromResponse(uri, [Cookie('sid', 'abc')]);
      expect(await jar.loadForRequest(uri), isNotEmpty);

      await logoutSourceAccount(source);

      expect(await jar.loadForRequest(uri), isEmpty);
      expect(logoutCalls, 1);
    });

    test('源没有账号配置（account == null）→ 直接返回，不抛', () async {
      final source = ComicSource.named(key: 'picacg', name: 'Picacg');
      await logoutSourceAccount(source);
      expect(logoutCalls, 0);
    });

    test('源 logout 抛错 → 异常向上抛（页面据此提示「退出失败」）', () async {
      final source = ComicSource.named(
        key: _prefixedKey,
        name: '入口测试源',
        account: AccountConfig(
          login: (u, p) async => const Res(true),
          logout: () async => throw StateError('网络不可用'),
        ),
      );
      await expectLater(
        logoutSourceAccount(source),
        throwsA(isA<StateError>()),
      );
    });
  });

  // ==========================================================================
  // 漫画源页：入口消失 / 已登录可退出的界面结果
  // ==========================================================================
  group('漫画源页：登录入口与退出登录（界面结果）', () {
    Future<void> pumpSettingsPage(WidgetTester tester) async {
      tester.view.physicalSize = const Size(900, 4000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(child: ComicSourcesSettings()))));
      await tester.pumpAndSettle();
    }

    testWidgets('三个没有登录能力的自定源不再显示「登录」入口', (tester) async {
      // 用户截图里的三个源形态：有搜索/详情能力，但没有 account 声明。
      for (final jsKey in ['happy', 'hcomic', 'hitomi']) {
        installRecord(
          jsKey: jsKey,
          declaredCapabilities: const ['search', 'comic', 'explore'],
        );
        addJsSource(jsKey: jsKey, name: '自定-$jsKey');
      }
      await pumpSettingsPage(tester);

      for (final name in ['自定-happy', '自定-hcomic', '自定-hitomi']) {
        expect(find.text(name), findsOneWidget);
      }
      expect(find.text('登录'), findsNothing,
          reason: '没有 account 声明的源不该给登录入口');
      expect(find.text('该源没有账号入口'), findsNothing);
      expect(find.text('退出登录'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('已登录的自定源显示「退出登录」，点它调用源 logout', (tester) async {
      installRecord(declaredCapabilities: const ['search', 'account']);
      addJsSource(
        onLogout: (source) => source.data.remove('token'),
      );
      final source = ComicSource.sources.last;
      source.data['token'] = 'logged_in';
      await pumpSettingsPage(tester);

      // 入口行与退出行同时存在（入口是"再登一次/换号"，退出才是解绑凭据）。
      expect(find.text('登录'), findsOneWidget);
      expect(find.text('已登录'), findsOneWidget);
      expect(find.text('退出登录'), findsOneWidget);

      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();

      expect(logoutCalls, 1);
      // 退出后行跟着变成未登录状态，不是留着一条「已登录」骗人。
      expect(find.text('退出登录'), findsNothing);
      expect(find.text('未登录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  // ==========================================================================
  // C.2：登录页对「没有登录方式」的源
  // ==========================================================================
  group('登录页：源明确没有登录方式', () {
    testWidgets('只给说明 + 返回按钮，不画表单、也不给「粘贴 Cookie」', (tester) async {
      final source = addJsSource();
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
        home: LoginPage(
          source: source,
          // `observed == true` + 能力为空 = 源明确什么都没声明。
          loginCapability: const AccountLoginCapability(
            supportsPasswordLogin: false,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text(kNoLoginMethodNotice), findsOneWidget);
      expect(find.text('返回'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('继续'), findsNothing);
      expect(find.text('粘贴 Cookie 登录'), findsNothing,
          reason: '给没有登录概念的源写 Cookie 只会造出假登录态');
      expect(tester.takeException(), isNull);
    });

    testWidgets('能力读不到（observed == false）不受影响：仍给病因 + 重试', (tester) async {
      final source = addJsSource();
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
        home: LoginPage(
          source: source,
          loginCapability: const AccountLoginCapability(
            supportsPasswordLogin: false,
            observed: false,
            unavailableReason: '该源暂时不可用，请稍后重试',
            canRetry: true,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text(kNoLoginMethodNotice), findsNothing);
      expect(find.text('该源暂时不可用，请稍后重试'), findsOneWidget);
      expect(find.text(kRetryLoginCapabilityLabel), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
