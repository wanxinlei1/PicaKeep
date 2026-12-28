// JS 宿主「空路径」回归：`readPathScript` / `callPathScript` 的拼接边界。
//
// ## 这个测试锁的是哪个事故
//
// `readPath(globalName, path)` 的实现曾经是直接拼 `globalThis.$globalName.$path`，
// 因此 `readPath('__jsSource', '')` 生成 `globalThis.__jsSource.`——**末尾多一个点**，
// JS 引擎报 `SyntaxError: expecting field name`。
//
// 两个调用方（安装期 `_readAccountCapability`、运行期 `_probeJsAccountCapability`）
// 都用 `read('')` 判断「源到底有没有 account 对象」，且都把这个异常包在 try/catch
// 里当成「读不到」：
//   - 安装期 → 索引里 `account = null`（元信息永远为空）；
//   - 运行期 → 探测失败 → 回退成 `JsAccountCapability.maybe()`（hasLogin=true、
//     webviewUrl=null）。
//
// 叠加后的症状：**只声明 `loginWithWebview` 的源（ehentai / nhentai）无论清数据
// 重装多少次，登录页都只弹账密表单，网页入口永远不出现。**
// 真机日志原文：`ehentai 执行 <read account.> 失败：SyntaxError: expecting field name`。
//
// ## 为什么断言拼接结果而不是引擎行为
//
// `flutter_qjs` 的原生库在测试环境不可用（`Failed to load dynamic library
// 'flutter_qjs_plugin.dll'`），真引擎跑不了。但事故点**完全在拼接层**：只要生成
// 的表达式合法，引擎侧就没有语法问题。所以这里直接调用源码里的拼接函数
// （`readPathScript` / `callPathScript`），断言它们产出的字符串。

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';

void main() {
  group('readPathScript：空路径读实例本身', () {
    test('空路径不产生尾点', () {
      final script = readPathScript('__jsSource', '');
      expect(script, 'globalThis.__jsSource');
      // 事故形态就是这一条：曾经拼成 'globalThis.__jsSource.'。
      expect(script.endsWith('.'), isFalse,
          reason: '尾点会让 JS 报 SyntaxError: expecting field name');
    });

    test('单段路径', () {
      expect(readPathScript('__jsSource', 'account'),
          'globalThis.__jsSource.account');
    });

    test('多段路径', () {
      expect(readPathScript('__jsSource', 'account.loginWithWebview.url'),
          'globalThis.__jsSource.account.loginWithWebview.url');
    });

    test('自定义 globalName 也走同一规则', () {
      expect(readPathScript('__install__', ''), 'globalThis.__install__');
      expect(readPathScript('__install__', 'settings'),
          'globalThis.__install__.settings');
    });
  });

  group('readPathScript：不会产生非法表达式', () {
    test('任何探测路径都没有尾点或连续点', () {
      // 这些正是 `_readAccountCapability` / `_probeJsAccountCapability` 实际会读的路径。
      for (final path in const [
        '',
        'login',
        'loginWithWebview.url',
        'loginWithWebview.checkStatus',
        'loginWithWebview.onLoginSuccess',
        'loginWithCookies.fields',
        'loginWithCookies.validate',
        'registerWebsite',
      ]) {
        final script = readPathScript('__jsSource', path);
        expect(script.contains('..'), isFalse, reason: 'path="$path" 产生连续点');
        expect(script.endsWith('.'), isFalse, reason: 'path="$path" 产生尾点');
        expect(script, startsWith('globalThis.__jsSource'),
            reason: 'path="$path" 前缀不对');
      }
    });
  });

  group('callPathScript：空路径必须被拒绝', () {
    test('空路径抛 ArgumentError 而不是拼出非法 JS', () {
      // `globalThis.__jsSource.()` 一定是语法错误；与其让引擎抛一条可能被上层
      // catch 吞掉的 SyntaxError，不如在 Dart 侧给出可读原因。
      expect(() => callPathScript('__jsSource', ''), throwsArgumentError);
    });

    test('非空路径连同实参正常拼接', () {
      expect(
        callPathScript('__jsSource', 'account.login',
            encodedArgs: const ['"u"', '"p"']),
        'globalThis.__jsSource.account.login("u", "p")',
      );
    });

    test('无实参时括号里为空', () {
      expect(callPathScript('__jsSource', 'comic.loadInfo'),
          'globalThis.__jsSource.comic.loadInfo()');
    });
  });

  group('复刻两个真实调用方的路径解析，确认最终表达式合法', () {
    // 本仓两处 `read(String path)` 的规则：
    //   path.isEmpty ? 'account' : 'account.$path'
    // 装配后交给 readPath。
    String resolveAccountPath(String path) =>
        path.isEmpty ? 'account' : 'account.$path';

    test('`read(\'\')` 最终读的是 account 对象本身', () {
      final script =
          readPathScript('__jsSource', resolveAccountPath(''));
      expect(script, 'globalThis.__jsSource.account');
    });

    test('读各探测项时路径正确', () {
      const cases = <String, String>{
        'login': 'globalThis.__jsSource.account.login',
        'loginWithWebview.url':
            'globalThis.__jsSource.account.loginWithWebview.url',
        'loginWithWebview.checkStatus':
            'globalThis.__jsSource.account.loginWithWebview.checkStatus',
        'loginWithCookies.fields':
            'globalThis.__jsSource.account.loginWithCookies.fields',
        'registerWebsite': 'globalThis.__jsSource.account.registerWebsite',
      };
      cases.forEach((path, expected) {
        expect(readPathScript('__jsSource', resolveAccountPath(path)), expected);
      });
    });

    test('全部探测项都合法', () {
      for (final path in const [
        '',
        'login',
        'loginWithWebview.url',
        'loginWithWebview.checkStatus',
        'loginWithCookies.fields',
        'loginWithCookies.validate',
        'registerWebsite',
      ]) {
        final script =
            readPathScript('__jsSource', resolveAccountPath(path));
        expect(script, startsWith('globalThis.__jsSource.account'));
        expect(script.endsWith('.'), isFalse, reason: 'path="$path" 产生尾点');
        expect(script.contains('..'), isFalse, reason: 'path="$path" 产生连续点');
      }
    });
  });
}