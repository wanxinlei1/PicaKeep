// 「网页登录」地址确认框的默认地址：四级推断全空时**现建一次引擎**读 baseUrl。
//
// ## 为什么要建引擎（用户反馈「包子漫画的没有网址的？」）
//
// `baozi.js` 的 `registerWebsite` 是 getter（`${this.baseUrl}/user/signup`）：安装期
// 读它时若 `baseUrl` 依赖的设置还没就绪，索引里就没有注册页；而登录页首次打开时
// 该源的运行时也还没建，② baseUrl 被跳过——四级全空，地址框空白。点「网页登录」
// 本来就是要在这个源上打开站点登录，引擎早晚要建，所以这一条路允许现建。
//
// ## 为什么单独的用例文件
//
// 四级推断本身的语义（优先级 / 噪声过滤 / 来源文案）在
// `js_cookie_domain_inference_test.dart`；那里有一条硬约束「为一个提示值不建引擎」
// （`resolveCookieDomain` 的契约），本文件验的正好是它的**唯一例外**：网页登录这条
// 用户主动路径。分开写才不会让「什么时候允许建引擎」这条边界被两边的断言搅混。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';

const String _jsKey = 'acquireinfer';

JsSourceRecord _record({
  Map<String, Map<String, dynamic>> declaredSettings = const {},
}) =>
    JsSourceRecord(
      key: _jsKey,
      name: '包子漫画测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      declaredSettings: declaredSettings,
    );

/// 未初始化的引擎宿主：`readPath` 会抛 `JsSourceError`（等价于源里 getter 抛错）。
JsSourceRuntime _runtime() => JsSourceRuntime(
      record: _record(),
      host: JsEngineHost(sourceKey: _jsKey),
      store: JsSourceStore(
        Directory('${Directory.systemTemp.path}/_webview_login_infer_noop'),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    JsSources.index.remove(_jsKey);
    JsSources.runtimes.remove(_jsKey);
  });

  tearDown(() {
    JsSources.index.remove(_jsKey);
    JsSources.runtimes.remove(_jsKey);
    JsSources.resetStoreForTesting();
  });

  test('四级已有结论 → 不建引擎（② 已能用时也不重复建）', () async {
    JsSources.index[_jsKey] = _record(declaredSettings: {
      'domain0': {'type': 'input', 'default': 'baozimh.example.com'},
    });
    var acquireCalls = 0;
    final guess = await resolveCookieDomainForWebviewLogin(
      _jsKey,
      acquireRuntime: (_) async {
        acquireCalls++;
        return _runtime();
      },
    );
    expect(guess.host, 'baozimh.example.com');
    expect(guess.source, CookieDomainSource.settingDefault);
    expect(acquireCalls, 0, reason: '已有结论就不该为一个默认值建引擎');
  });

  test('①②③④ 全空 → 现建引擎并读 baseUrl（包子漫画的真实路径）', () async {
    // 源没声明注册页、设置默认值、源文件也扫不出站点（store 未装载）。
    JsSources.index[_jsKey] = _record();
    var acquireCalls = 0;
    final guess = await resolveCookieDomainForWebviewLogin(
      _jsKey,
      acquireRuntime: (_) async {
        acquireCalls++;
        return _runtime();
      },
      // 真实现读的是 `runtime.host.readPath('__jsSource','baseUrl')`；单测没有引擎，
      // 用同一签名注入「源算出来的 baseUrl」。
      baseUrlReader: (runtime) {
        expect(runtime.jsKey, _jsKey);
        return 'www.baozimh.example.com';
      },
    );
    expect(acquireCalls, 1);
    expect(guess.host, 'www.baozimh.example.com');
    expect(guess.source, CookieDomainSource.baseUrl);
    expect(guess.defaultUrl, 'https://www.baozimh.example.com/');
  });

  test('引擎建不起来（返回 null）→ 空结果，交给用户手填', () async {
    JsSources.index[_jsKey] = _record();
    final guess = await resolveCookieDomainForWebviewLogin(
      _jsKey,
      acquireRuntime: (_) async => null,
    );
    expect(guess.isEmpty, isTrue);
    expect(guess.source, CookieDomainSource.none);
    expect(guess.defaultUrl, '');
  });

  test('建引擎抛错 → 吞掉返回空（不打断对话框）', () async {
    JsSources.index[_jsKey] = _record();
    final guess = await resolveCookieDomainForWebviewLogin(
      _jsKey,
      acquireRuntime: (_) async => throw StateError('引擎初始化失败'),
    );
    expect(guess.isEmpty, isTrue);
  });

  test('引擎建好了但 baseUrl 读不到 / 非法 → 空结果（不硬猜）', () async {
    JsSources.index[_jsKey] = _record();
    final guess = await resolveCookieDomainForWebviewLogin(
      _jsKey,
      acquireRuntime: (_) async => _runtime(),
      baseUrlReader: (_) => null,
    );
    expect(guess.isEmpty, isTrue);
  });

  test('baseUrl 归一化失败（jm 的 https://undefined）→ 落回空，不返回假地址', () async {
    JsSources.index[_jsKey] = _record();
    final guess = await resolveCookieDomainForWebviewLogin(
      _jsKey,
      acquireRuntime: (_) async => _runtime(),
      // 真实实现内部会 normalizeCookieHost；这里模拟归一化后拿不到 host。
      baseUrlReader: (_) => null,
    );
    expect(guess.source, CookieDomainSource.none);
  });
}
