// 登录页在「能力探测失败」时显示**具体病因**，并给一条用户能照做的出路。
//
// ## 为什么这些用例值得存在
//
// 过去登录页只有一个静态常量：
//
//   「暂时读不到该源的登录方式，请稍后重试，或到账号管理页查看」
//
// 它对**所有**失败都说同一句话，于是「源没装」「源文件被磁盘清理」「设置声明与安装
// 记录不一致」「语法超出引擎」「这次引擎没建起来」在界面上完全一样。用户能做的只有
// 反复重试——而其中前四种重试一万次也不会变。
//
// 归因层（`comic_source/js_source/load_outcome.dart`）已经能把三种真相分开，本文件
// 验的是「它有没有真的接到登录页上」：
//
// 1. `AccountLoginCapability` 带 `unavailableReason` 时，登录页显示**那句话本身**
//    （不再显示兜底文案）；
// 2. `canRetry == true` → 「重试」按钮；`canRetry == false` → 「重新安装此源」按钮；
//    **同一时刻只有一个**，绝不把确定性缺失伪装成暂时故障；
// 3. `unavailableReason` 为空 → 回退到 `kUnknownLoginCapabilityNotice`（老形态保留）；
// 4. 内置源（能力正常）不受任何影响：没有病因句、也没有那两个按钮。
//
// ⚠️ 测试里**不能真建 JS 引擎**（`flutter_qjs` 原生库在测试环境不可用）。所以能力
// 一律由测试直接构造后经 `LoginPage(loginCapability: ...)` 注入——那条路是账号页的
// 真实路径（`accounts_page._openLogin` 先解析再推本页），注入等价于"探测层已经归因
// 完了"。探测层自己怎么填（`AccountLoginCapability.fromJs` / `JsAccountCapability.maybe`）
// 由纯数据用例覆盖。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/load_outcome.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/login_page.dart';
import 'package:picakeep/pages/settings/source_repository_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// 暂时性失败：归因给的是「稍后重试」。
  const transientReason = '稍后重试；若持续失败，可重新安装该源';

  /// 确定性缺失：设置声明与安装记录不一致（jm / wnacg 的真实病根）。
  const staleSettingReason =
      '该源的设置声明与安装记录不一致（源请求了未登记的设置项），导致引擎无法初始化。'
      '请在「设置 → 漫画源」重新安装该源';

  /// 挂了解析器的源（JS 源形态），能力由 [capability] 直接给定。
  ///
  /// `supportsPasswordLogin: true` 是刻意的：`maybe()` 的保守估计就是置真。如果
  /// 页面照着它画账密表单，用户会「填完才被告知不支持」——这正是要被锁住的回归点。
  ComicSource jsSource(AccountLoginCapability capability) => ComicSource.named(
        key: 'custom_js_failuretest',
        name: '能力失败测试源',
        requiresLogin: false,
        account: AccountConfig(
          login: (username, password) async => const Res(true),
          // 解析器返回同一个"已归因的失败"，模拟探测层刚跑完。
          resolveAccountCapability: () async => JsAccountCapability.maybe(
            declaresAccount: true,
            unavailableReason: capability.unavailableReason,
            canRetry: capability.canRetry,
          ),
          openWebviewLogin: (context, probed) async {},
          supportsPasswordLogin: true,
        ),
      );

  Future<void> pumpLogin(WidgetTester tester, ComicSource source,
      {AccountLoginCapability? capability}) async {
    tester.view.physicalSize = const Size(900, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      home: LoginPage(source: source, loginCapability: capability),
    ));
    await tester.pumpAndSettle();
  }

  group('显示具体病因（而不是笼统的「暂时读不到」）', () {
    testWidgets('暂态失败：显示归因层那句「稍后重试」，不显示兜底文案', (tester) async {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
        unavailableReason: transientReason,
      );
      await pumpLogin(tester, jsSource(capability), capability: capability);

      expect(find.text(transientReason), findsOneWidget);
      expect(find.text(kUnknownLoginCapabilityNotice), findsNothing,
          reason: '有病因时必须说病因，不能再回退到那句含糊的话');
      // 仍然不按保守估计画账密表单（「填完才被告知不支持」的回归点）。
      expect(find.text('用户名'), findsNothing);
      expect(find.text('密码'), findsNothing);
      expect(find.text('继续'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('确定性缺失（设置声明不一致）：显示「重新安装该源」那句', (tester) async {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
        unavailableReason: staleSettingReason,
        canRetry: false,
      );
      await pumpLogin(tester, jsSource(capability), capability: capability);

      expect(find.text(staleSettingReason), findsOneWidget);
      expect(find.text(kUnknownLoginCapabilityNotice), findsNothing);
      expect(find.text('用户名'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('两种病因给两种不同的按钮：重试 vs 重新安装', () {
    testWidgets('canRetry == true → 「重试」按钮，没有「重新安装此源」', (tester) async {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
        unavailableReason: transientReason,
        canRetry: true,
      );
      await pumpLogin(tester, jsSource(capability), capability: capability);

      expect(find.text(kRetryLoginCapabilityLabel), findsOneWidget);
      expect(find.text(kReinstallSourceLabel), findsNothing,
          reason: '暂态失败不该先劝用户重装');
      // 降级入口仍在（老形态保留）。
      expect(find.text('前往账号管理'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('canRetry == false → 「重新安装此源」按钮，没有「重试」', (tester) async {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
        unavailableReason: staleSettingReason,
        canRetry: false,
      );
      await pumpLogin(tester, jsSource(capability), capability: capability);

      expect(find.text(kReinstallSourceLabel), findsOneWidget);
      expect(find.text(kRetryLoginCapabilityLabel), findsNothing,
          reason: '确定性缺失给「重试」是骗人的出路：重试一万次也不会变');
      expect(tester.takeException(), isNull);
    });

    testWidgets('点「重新安装此源」→ 打开装源页（不是静默重装）', (tester) async {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
        unavailableReason: staleSettingReason,
        canRetry: false,
      );
      await pumpLogin(tester, jsSource(capability), capability: capability);

      await tester.tap(find.text(kReinstallSourceLabel));
      await tester.pumpAndSettle();
      expect(find.byType(SourceRepositoryPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('兜底：归因层没给原因时仍是那句话（老形态零变化）', () {
    testWidgets('unavailableReason 为空 → 显示 kUnknownLoginCapabilityNotice，不给新按钮',
        (tester) async {
      const capability = AccountLoginCapability(
        supportsPasswordLogin: true,
        observed: false,
      );
      await pumpLogin(tester, jsSource(capability), capability: capability);

      expect(find.text(kUnknownLoginCapabilityNotice), findsOneWidget);
      // 没有病因就没有「针对病因的按钮」：只说「稍后重试」而不给一个可能白点的
      // 重试键，比给一个点了没反应的键好（归因层没说话时，我们并不知道重试有没有用）。
      expect(find.text(kRetryLoginCapabilityLabel), findsNothing);
      expect(find.text(kReinstallSourceLabel), findsNothing);
      expect(find.text('前往账号管理'), findsOneWidget);
      expect(find.text('用户名'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('内置源不受影响', () {
    testWidgets('Picacg 形态（只有账密）→ 正常表单，没有病因句与新按钮', (tester) async {
      final source = ComicSource.named(
        key: 'picacg',
        name: 'Picacg',
        requiresLogin: false,
        account: AccountConfig(login: (u, p) async => const Res(true)),
      );
      await pumpLogin(tester, source);

      expect(find.text('用户名'), findsOneWidget);
      expect(find.text('密码'), findsOneWidget);
      expect(find.text('继续'), findsOneWidget);
      expect(find.text(kUnknownLoginCapabilityNotice), findsNothing);
      expect(find.text(kNoLoginMethodNotice), findsNothing);
      expect(find.text(kRetryLoginCapabilityLabel), findsNothing);
      expect(find.text(kReinstallSourceLabel), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源显式传了正常能力（observed == true）→ 同样零变化', (tester) async {
      final source = ComicSource.named(
        key: 'picacg',
        name: 'Picacg',
        requiresLogin: false,
        account: AccountConfig(login: (u, p) async => const Res(true)),
      );
      const healthy = AccountLoginCapability(
        supportsPasswordLogin: true,
        registerWebsite: 'https://example.com/signup',
      );
      await pumpLogin(tester, source, capability: healthy);

      expect(find.text('用户名'), findsOneWidget);
      expect(find.text('注册'), findsOneWidget);
      expect(find.text(kRetryLoginCapabilityLabel), findsNothing);
      expect(find.text(kReinstallSourceLabel), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  // ==========================================================================
  // 探测层怎么填：罪名与「能否重试」必须原样来自归因层
  // ==========================================================================
  //
  // 上面验的是「拿到病因后页面画什么」，这里验「病因是怎么拿到的」——两段接不上时，
  // 界面看起来有按钮，实际全是兜底文案。纯数据用例，不起 Widget 树。
  group('AccountLoginCapability 携带归因层的结论', () {
    test('暂时性建引擎失败 → 可重试，文案是归因层那一句', () {
      final outcome = JsRuntimeBuildFailed(cause: StateError('boom'));
      final capability = AccountLoginCapability.fromJs(JsAccountCapability.maybe(
        declaresAccount: true,
        unavailableReason: jsRuntimeFailureMessage(outcome),
        canRetry: jsRuntimeOutcomeCanRetry(outcome),
      ));

      expect(capability.observed, isFalse);
      expect(capability.unavailableReason, jsRuntimeFailureMessage(outcome),
          reason: '登录页直接显示这句，不能在别处另拼');
      expect(capability.unavailableReason, contains('稍后重试'));
      expect(capability.canRetry, isTrue);
      // 登录页据此给「重试」。
      final plan = buildLoginFormPlan(capability);
      expect(plan.notice, LoginFormNotice.unknown);
      expect(plan.noticeMessage, jsRuntimeFailureMessage(outcome));
      expect(plan.capabilityFailure, isTrue);
      expect(plan.password, isFalse);
    });

    test('设置声明与安装记录不一致 → 不可重试，文案里有「重新安装」', () {
      const outcome = JsRuntimeUnavailable(staleSettingReason);
      final capability = AccountLoginCapability.fromJs(JsAccountCapability.maybe(
        declaresAccount: true,
        unavailableReason: jsRuntimeFailureMessage(outcome),
        canRetry: jsRuntimeOutcomeCanRetry(outcome),
      ));

      expect(capability.canRetry, isFalse);
      expect(capability.unavailableReason, contains('重新安装'));
      expect(buildLoginFormPlan(capability).capabilityFailure, isTrue);
    });

    test('语法超出引擎 → 不可重试，文案说更新应用', () {
      final outcome = JsRuntimeBuildFailed(
        cause: JsSourceError(
            "x 执行 <eval> 失败：JSError: SyntaxError: unexpected token 'class'"),
      );
      final capability = AccountLoginCapability.fromJs(JsAccountCapability.maybe(
        declaresAccount: false,
        unavailableReason: jsRuntimeFailureMessage(outcome),
        canRetry: jsRuntimeOutcomeCanRetry(outcome),
      ));

      expect(capability.canRetry, isFalse);
      expect(capability.unavailableReason, contains('更新应用'));
    });

    test('没带原因（老调用路径）→ 回退到兜底文案，且 capabilityFailure 为假', () {
      // `JsAccountCapability.maybe()` 的两个新参数都有缺省值：既有调用点（测试夹具、
      // 将来其它源类型）不传也不会编译错，行为退回到改动之前的那一句。
      final capability = AccountLoginCapability.fromJs(
          JsAccountCapability.maybe(declaresAccount: true));
      expect(capability.unavailableReason, isNull);
      expect(capability.canRetry, isTrue);

      final plan = buildLoginFormPlan(capability);
      expect(plan.notice, LoginFormNotice.unknown);
      expect(plan.noticeMessage, kUnknownLoginCapabilityNotice);
      expect(plan.capabilityFailure, isFalse);
    });

    test('探到真实声明（observed == true）→ 不显示病因，也不给那两个按钮', () {
      const capability = AccountLoginCapability(supportsPasswordLogin: true);
      final plan = buildLoginFormPlan(capability);
      expect(plan.noticeMessage, isNull);
      expect(plan.capabilityFailure, isFalse);
      expect(plan.password, isTrue);
    });
  });
}
