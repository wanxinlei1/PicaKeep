// 「源声明了什么能力，登录页就画什么」的判定规则测试（纯数据，不起 Widget 树）。
//
// ## 为什么单测 `buildLoginFormPlan`
//
// 这条规则决定**用户点「登录」后看到什么**。它过去分在两处：设置页那边的
// `resolveSourceAccountEntries`（选择页画哪几行）+ `LoginPage`（表单画哪几个框）。
// 中间那层选择页已于 2026-12-11 删除（venera 与内置源都是「点一下直接进表单页」），
// 两处规则合并成一个纯函数，对应文件与测试也一并收敛到本文件。Widget 测试只能
// 反推「界面上有没有某个框」，一旦某块内容因为布局被裁掉，失败原因就从「规则错了」
// 变成「没滚到」；在这里断言输入 → 输出最直接。
//
// ## 覆盖的能力组合（对应 venera `_LoginPage` 的那道闸）
//
// | 源 | 真实例子 | 期望 |
// |---|---|---|
// | 只有 login | jm.js / picacg.js | 账密框 |
// | 只有 loginWithCookies | 自制 Cookie 源 | Cookie 框 |
// | 只有 loginWithWebview | nhentai.js | 无表单，只有网页登录 |
// | login + webview | ccc.js | 账密框 + 网页登录 |
// | webview + cookies | **ehentai.js** | **只有 Cookie 框** + 网页登录（无账密框） |
// | 三者都声明 | lanraragi 的注释模板 | 只有 Cookie 框（账密被 Cookie 闸掉） |
// | 什么都没声明 | manga_dex.js | 一句说明 |
// | 探测失败（observed=false） | 老安装、引擎起不来 | 说明 + 账号管理入口 |

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/pages/accounts/login_page.dart';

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

void main() {
  group('「不能账号密码登录」的误报回归：只在源真有 account.login 时才画账密框', () {
    test('ehentai 真实声明（webview + cookies，无 login）→ 不画账密框', () {
      final plan = buildLoginFormPlan(declared(
        webviewUrl: 'https://forums.e-hentai.org/index.php?act=Login&CODE=00',
        cookieFields: const [
          'ipb_member_id',
          'ipb_pass_hash',
          'igneous',
          'star',
        ],
        hasCookieValidate: true,
      ));
      // 核心断言：源没有 account.login，账密框一出现，用户填完就会撞
      // 「该源不支持账号密码登录，请改用网页登录」。
      expect(plan.password, isFalse);
      expect(plan.cookieFields, [
        'ipb_member_id',
        'ipb_pass_hash',
        'igneous',
        'star',
      ]);
      expect(plan.cookieEditable, isTrue);
      expect(plan.webviewUrl,
          'https://forums.e-hentai.org/index.php?act=Login&CODE=00');
      expect(plan.hasForm, isTrue);
      // 有 Cookie 表单 → 不进入「不支持」说明分支。
      expect(plan.notice, isNull);
    });

    test('Cookie 字段非空时，即使源同时声明了 login 也不画账密框', () {
      // 与 venera `if (config.cookieFields == null)` 同一条闸：Cookie 是更具体的
      // 凭据形态，两套同时画会让用户先试一套、失败再试另一套。
      final plan = buildLoginFormPlan(declared(
        hasLogin: true,
        webviewUrl: 'https://example.com/login',
        cookieFields: const ['sid'],
        hasCookieValidate: true,
      ));
      expect(plan.password, isFalse);
      expect(plan.cookieFields, ['sid']);
      expect(plan.webviewUrl, 'https://example.com/login');
    });

    test('探测失败（observed == false，hasLogin 被保守置真）→ 不画账密框', () {
      // `JsAccountCapability.maybe()` 的保守估计：hasLogin=true 只为了「别把老源的
      // 入口整个藏掉」。登录页若照它画，用户填完才被告知不支持——正是这句误报的
      // 来源。所以这里必须一条表单都不画。
      const failed = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
      );
      final plan = buildLoginFormPlan(failed);
      expect(plan.password, isFalse);
      expect(plan.cookieFields, isEmpty);
      expect(plan.hasForm, isFalse);
      expect(plan.legacyAccounts, isTrue);
      expect(plan.notice, LoginFormNotice.unknown);
    });
  });

  group('按声明的能力组合决定画哪几块', () {
    test('只有 login（jm / picacg 形态）→ 账密表单', () {
      final plan = buildLoginFormPlan(declared(hasLogin: true));
      expect(plan.password, isTrue);
      expect(plan.cookieFields, isEmpty);
      expect(plan.webviewUrl, isNull);
      expect(plan.notice, isNull);
      expect(plan.hasForm, isTrue);
    });

    test('只有 loginWithWebview（nhentai 形态）→ 无表单，只有网页入口', () {
      final plan = buildLoginFormPlan(
          declared(webviewUrl: 'https://nhentai.net/login/'));
      expect(plan.password, isFalse);
      expect(plan.cookieFields, isEmpty);
      expect(plan.hasForm, isFalse);
      expect(plan.webviewUrl, 'https://nhentai.net/login/');
      // 有网页登录 → 不是「什么都不支持」，只给说明会让人以为这个源不能登录。
      expect(plan.notice, isNull);
    });

    test('只有 loginWithCookies → 只有 Cookie 字段', () {
      final plan = buildLoginFormPlan(declared(
        cookieFields: const ['sid'],
        hasCookieValidate: true,
      ));
      expect(plan.password, isFalse);
      expect(plan.cookieFields, ['sid']);
      expect(plan.cookieEditable, isTrue);
      expect(plan.webviewUrl, isNull);
    });

    test('login + webview（ccc 形态）→ 账密表单 + 网页登录', () {
      final plan = buildLoginFormPlan(declared(
        hasLogin: true,
        webviewUrl: 'https://example.com/login',
      ));
      expect(plan.password, isTrue);
      expect(plan.webviewUrl, 'https://example.com/login');
      expect(plan.notice, isNull);
    });

    test('声明了 webview 但 URL 是空串 → 不给网页入口（空地址开网页只会白屏）', () {
      final plan = buildLoginFormPlan(declared(webviewUrl: ''));
      expect(plan.webviewUrl, isNull);
      expect(plan.hasForm, isFalse);
      expect(plan.notice, LoginFormNotice.noneDeclared);
    });

    test('Cookie 字段有但没有 validate → 字段禁用 + 不给「继续」（提交了也确认不了）',
        () {
      final plan = buildLoginFormPlan(
          declared(cookieFields: const ['sid'], hasCookieValidate: false));
      expect(plan.cookieFields, ['sid']);
      expect(plan.cookieEditable, isFalse);
      // 表单结构还在（说明「该源没有声明校验函数」由界面负责），但没有可提交路径。
      expect(plan.hasForm, isTrue);
    });

    test('什么都没声明 → 说明，不给任何入口', () {
      final plan = buildLoginFormPlan(declared());
      expect(plan.hasForm, isFalse);
      expect(plan.webviewUrl, isNull);
      expect(plan.legacyAccounts, isFalse);
      expect(plan.notice, LoginFormNotice.noneDeclared);
    });

    test('只有注册页（没有登录方式）→ 仍然只有说明，不画空表单', () {
      final plan =
          buildLoginFormPlan(declared(registerWebsite: 'https://x/signup'));
      expect(plan.hasForm, isFalse);
      expect(plan.notice, LoginFormNotice.noneDeclared);
      expect(plan.registerWebsite, 'https://x/signup');
    });
  });

  group('加载态', () {
    test('capability 为 null（还没解析出来）→ 加载态，不画任何表单', () {
      final plan = buildLoginFormPlan(null);
      expect(plan.capability, isNull);
      expect(plan.hasForm, isFalse);
      expect(plan.hasAnyAction, isFalse);
      expect(plan.notice, isNull);
    });
  });

  group('observed 透传：AccountLoginCapability.fromJs', () {
    test('JS 探测失败记为 observed == false，登录页据此只说明', () {
      final capability =
          AccountLoginCapability.fromJs(JsAccountCapability.maybe(
        declaresAccount: true,
      ));
      expect(capability.observed, isFalse);
      expect(capability.supportsPasswordLogin, isTrue,
          reason: '保守估计确实置真——所以登录页必须再看 observed');
      expect(buildLoginFormPlan(capability).password, isFalse);
    });

    test('读到的真实声明 observed == true', () {
      final capability = AccountLoginCapability.fromJs(
          const JsAccountCapability(hasLogin: true));
      expect(capability.observed, isTrue);
      expect(buildLoginFormPlan(capability).password, isTrue);
    });

    test('hasCookieValidate 与 cookieFields 一起映射过来', () {
      final capability = AccountLoginCapability.fromJs(
        const JsAccountCapability(
          cookieFields: ['a', 'b'],
          hasCookieValidate: true,
        ),
      );
      expect(capability.cookieFields, ['a', 'b']);
      expect(capability.hasCookieValidate, isTrue);
      expect(capability.hasCookies, isTrue);
    });
  });

  group('探测失败时必须说**具体病因**（2026-12-11 第二轮）', () {
    // 过去 `observed == false` 只有一句静态文案「暂时读不到该源的登录方式」，
    // 对「没装 / 源文件丢了 / 设置声明不一致 / 语法超引擎 / 这次没建起来」完全一样。
    // 现在病因由归因层给（`jsRuntimeFailureMessage`），探测层原样装进
    // `AccountLoginCapability.unavailableReason`，登录页原样显示。
    test('带 unavailableReason → 显示该句，而不是兜底文案', () {
      const reason = '该 JS 源未安装（可能已被删除，或来源列表还没刷新）。'
          '请在「设置 → 漫画源」重新安装该源';
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
        unavailableReason: reason,
        canRetry: false,
      );
      final plan = buildLoginFormPlan(capability);
      expect(plan.notice, LoginFormNotice.unknown);
      expect(plan.noticeMessage, reason);
      expect(plan.noticeMessage, isNot(kUnknownLoginCapabilityNotice));
      expect(plan.capabilityFailure, isTrue);
      // 仍然不按保守估计画表单。
      expect(plan.password, isFalse);
      expect(plan.hasForm, isFalse);
      // 确定性缺失 → 不可重试（页面据此给「重新安装此源」）。
      expect(plan.capability!.canRetry, isFalse);
    });

    test('unavailableReason 为空 → 回退到 kUnknownLoginCapabilityNotice', () {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
      );
      final plan = buildLoginFormPlan(capability);
      expect(plan.noticeMessage, kUnknownLoginCapabilityNotice);
      expect(plan.capabilityFailure, isFalse, reason: '没有病因时不该凭空给一个针对病因的按钮');
    });

    test('只在探测失败时携带病因：observed == true 时 noticeMessage 恒为 null', () {
      final plan = buildLoginFormPlan(declared(hasLogin: true));
      expect(plan.noticeMessage, isNull);
      expect(plan.capabilityFailure, isFalse);
    });

    test('fromJs 把探测层的病因与 canRetry 原样搬过来', () {
      final capability = AccountLoginCapability.fromJs(
        JsAccountCapability.maybe(
          declaresAccount: true,
          unavailableReason: '引擎取不到：源文件缺失。请重新安装该源',
          canRetry: false,
        ),
      );
      expect(capability.observed, isFalse);
      expect(capability.unavailableReason, '引擎取不到：源文件缺失。请重新安装该源');
      expect(capability.canRetry, isFalse);
    });

    test('JsAccountCapability 的未知构造：不认识病因，但保留重试', () {
      const unknown = JsAccountCapability.unknown();
      expect(unknown.unavailableReason, isNull);
      expect(unknown.canRetry, isTrue);
      expect(const JsAccountCapability().unavailableReason, isNull);
    });
  });

  group('AccountLoginCapability.isEmpty 的语义', () {
    test('只有 Cookie 的源不算「空的」', () {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: false,
        cookieFields: ['sid'],
      );
      expect(capability.isEmpty, isFalse);
    });

    test('只有 validate 没有字段 → 不算有 Cookie 入口（没有可填的东西）', () {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: false,
        hasCookieValidate: true,
      );
      expect(capability.hasCookies, isFalse);
      expect(capability.isEmpty, isTrue);
    });
  });

  // 从原 `source_account_entries_test.dart` 迁来的两条：它们说的是
  // `JsAccountCapability` 自身的语义（「不知道」≠「明确为空」），与选择页那一层
  // 无关，删掉选择页不该把这条保证一起丢掉。
  group('JsAccountCapability 的「未知」与「明确为空」必须能分开', () {
    test('unknown() 的 isUnknown 为真，空声明(false)的为假', () {
      expect(const JsAccountCapability.unknown().isUnknown, isTrue);
      expect(const JsAccountCapability().isUnknown, isFalse);
      // `const JsAccountCapability()` 的默认 observed 是 true：它是「探测过了」。
      expect(const JsAccountCapability().observed, isTrue);
    });

    test('unknown() 不带任何能力字段（不能借机猜测 hasLogin）', () {
      const unknown = JsAccountCapability.unknown();
      expect(unknown.hasLogin, isFalse);
      expect(unknown.webviewUrl, isNull);
      expect(unknown.cookieFields, isEmpty);
      expect(unknown.isEmpty, isTrue);
      // 映射成登录输入后：一条表单都不画，只给「读不到」+ 账号管理入口。
      final plan = buildLoginFormPlan(AccountLoginCapability.fromJs(unknown));
      expect(plan.hasForm, isFalse);
      expect(plan.legacyAccounts, isTrue);
      expect(plan.notice, LoginFormNotice.unknown);
    });

    test('loggedInWithoutProfile() 是「对源侧已登录、但本地没有资料」的表达', () {
      const logged = JsAccountCapability.loggedInWithoutProfile();
      expect(logged.observed, isTrue);
      expect(logged.isEmpty, isTrue);
    });
  });
}
