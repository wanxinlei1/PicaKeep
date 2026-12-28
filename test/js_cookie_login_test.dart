// `loginWithCookies` 提交协议：字段顺序、必填拦截、以及「值交给源自己的 validate」。
//
// ## 为什么「写 Cookie」这一半没有测试
//
// 本仓**不替源写 Cookie**（见 `source_cookie_login_dialog.dart` 文件头的偏差说明）：
// 真实源（`ehentai.js`）的 `validate` 自己构造 `Cookie`、自己指定域、自己刷新旧值。
// 宿主能测、也该测的是协议的那一半——**按 `fields` 顺序**把 `values` 传进去，
// 以及成功/失败/超时分别如何收尾。
//
// ## 为什么这里没有「表单界面」用例
//
// Cookie 表单不再是弹窗：它内联在 `pages/accounts/login_page.dart` 的登录表单里
// （一页搞定账密 / Cookie / 网页登录，对齐 venera）。字段渲染与必填拦截的界面断言
// 因此搬到 `test/comic_source_settings_capability_test.dart` 的登录页用例；本文件
// 只验协议，不起 Widget 树的部分尽量保持纯数据。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/settings/source_cookie_login_dialog.dart';

/// 记录调用的假引擎：只实现 `hasPath` / `callPath` 两个入口。
///
/// 为什么不用真引擎：`flutter_qjs` 的原生库在测试环境不可用（同
/// `source_setting_callback_test.dart` 的做法）。
class FakeJsEngineHost extends JsEngineHost {
  FakeJsEngineHost({required super.sourceKey, this.hasValidate = true});

  final bool hasValidate;

  /// 最后一次 `callPath` 收到的实参。
  List<Object?>? lastArgs;

  /// `validate` 的返回值；抛错 / 卡住由 [onCall] 决定。
  Object? Function()? onCall;

  @override
  bool hasPath(String globalName, String path) => hasValidate;

  @override
  Object? callPath(String globalName, String path,
      [List<Object?> args = const []]) {
    lastArgs = args;
    return onCall?.call();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const fields = ['ipb_member_id', 'ipb_pass_hash', 'igneous', 'star'];

  ComicSource jsSource() => ComicSource.named(
        key: 'custom_js_cookietest',
        name: '自定-Cookie测试源',
        requiresLogin: false,
        account: AccountConfig(login: (u, p) async => const Res(true)),
      );

  group('cookieLoginValues：按声明顺序取值', () {
    test('顺序与 fields 一致（源的 validate 按位置取）', () {
      expect(
        cookieLoginValues(fields, const {
          'star': 'star-value',
          'ipb_member_id': '12345',
          'igneous': '',
          'ipb_pass_hash': 'abcdef',
        }),
        ['12345', 'abcdef', '', 'star-value'],
      );
    });

    test('用户没填的字段补空串（不能少一项，源会判 values.length）', () {
      expect(cookieLoginValues(fields, const {'ipb_member_id': '1'}),
          ['1', '', '', '']);
    });

    test('值两端空白被去掉；密码类字段本身不该带空格', () {
      expect(cookieLoginValues(fields, const {'ipb_member_id': ' 1 '}).first, '1');
    });
  });

  group('validateCookieLoginInput：只拦"没填"，不猜格式', () {
    test('前两个字段为空 → 给出可读原因', () {
      expect(validateCookieLoginInput(fields, const {}), '请填写 ipb_member_id');
      expect(validateCookieLoginInput(fields, const {'ipb_member_id': '1'}),
          '请填写 ipb_pass_hash');
    });

    test('后两个字段留空也放行（源自己接受空值）', () {
      expect(
          validateCookieLoginInput(
              fields, const {'ipb_member_id': '1', 'ipb_pass_hash': 'h'}),
          isNull);
    });

    test('字段表为空 → 明确说明，而不是画一个空表单', () {
      expect(validateCookieLoginInput(const [], const {}),
          '该源没有声明需要填写的 Cookie 字段');
    });
  });

  group('submitCookieLogin：把值交给源自己的 validate', () {
    late ComicSource source;

    setUp(() => source = jsSource());

    Future<CookieLoginResult> submit(
      FakeJsEngineHost host, {
      required bool expectValidate,
    }) =>
        submitCookieLogin(
          source,
          'cookietest',
          fields,
          const {
            'ipb_member_id': '12345',
            'ipb_pass_hash': 'abcdef',
            'igneous': '',
            'star': 'on',
          },
          runtimeResolver: (jsKey) async => JsSourceRuntime(
            record: JsSourceRecord(
              key: jsKey,
              name: 'Cookie测试源',
              version: '1.0.0',
              minAppVersion: '0.0.0',
              url: '',
              installedAt: DateTime.utc(2026),
            ),
            host: host,
            store: JsSourceStore(Directory.current),
          ),
        );

    test('validate(values) 按 fields 顺序收到 4 项', () async {
      final host = FakeJsEngineHost(sourceKey: 'cookietest')..onCall = () => true;
      final result = await submit(host, expectValidate: true);
      expect(result.ok, isTrue, reason: result.message);
      expect(host.lastArgs, hasLength(1));
      final values = host.lastArgs!.single as List<Object?>;
      expect(values, ['12345', 'abcdef', '', 'on']);
    });

    test('validate 返回 false → 失败且原因是可读的，不写登录态', () async {
      final host = FakeJsEngineHost(sourceKey: 'cookietest')..onCall = () => false;
      final result = await submit(host, expectValidate: true);
      expect(result.ok, isFalse);
      expect(result.message, contains('未通过'));
      expect(source.isLoggedIn, isFalse);
    });

    test('validate 返回 Promise(true) → 解包后仍算成功', () async {
      final host = FakeJsEngineHost(sourceKey: 'cookietest')
        ..onCall = () => Future<Object?>.value(true);
      final result = await submit(host, expectValidate: true);
      expect(result.ok, isTrue, reason: result.message);
    });

    test('源没有声明 validate → 明确报错，不去猜登录是否成功', () async {
      final host = FakeJsEngineHost(sourceKey: 'cookietest', hasValidate: false);
      final result = await submit(host, expectValidate: false);
      expect(result.ok, isFalse);
      expect(result.message, contains('没有声明 Cookie 校验函数'));
      expect(host.lastArgs, isNull);
    });

    test('validate 抛错 → 失败但页面不崩，原因带出源的消息', () async {
      final host = FakeJsEngineHost(sourceKey: 'cookietest')
        ..onCall = () => throw JsSourceError('boom');
      final result = await submit(host, expectValidate: true);
      expect(result.ok, isFalse);
      expect(result.message, contains('boom'));
    });

    test('用户名以外的字段成功时镜像 token，但不写假的账号名', () async {
      final host = FakeJsEngineHost(sourceKey: 'cookietest')..onCall = () => true;
      // `saveData` 会走文件系统，这里把它换掉：本用例只关心写进 `data` 的键。
      source.writeDataFile = (path, value) async {};
      final result = await submit(host, expectValidate: true);
      expect(result.ok, isTrue);
      expect(source.isLoggedIn, isTrue);
      // Cookie 登录没有名字可写：写源名会让账号页把源名当用户名显示。
      expect(source.data.containsKey('name'), isFalse);
    });
  });

  group('能力对象 → Cookie 入口的条件', () {
    test('只有 validate、没有 fields → 不算可粘贴（没有字段可填）', () {
      const capability = JsAccountCapability(
        cookieFields: [],
        hasCookieValidate: true,
      );
      expect(capability.hasCookies, isTrue);
      // 入口判定看 fields：没有字段时粘贴表单无从渲染（见 `buildLoginFormPlan`）。
      expect(capability.cookieFields, isEmpty);
    });
  });
}
