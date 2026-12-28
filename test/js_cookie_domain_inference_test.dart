// 「网页登录 / 粘贴 Cookie」默认站点推断的四级优先级、噪声过滤与来源文案。
//
// ## 背景
//
// 两个入口都要先知道「站点在哪」：网页登录要打开一个能登录的页面，粘贴 Cookie 要
// 知道写进哪个 host。但源的能力声明里没有域名字段，只能推断。旧的推断只有两级
// （设置默认值 → 静态扫源文件），实测 12 个会显示「网页登录」的源里只有 3 个猜对：
// `jm` 扫出对象存储域名（`bytepluses.com`）、`zaimanhua` 扫出源仓库地址
// （`git.nyne.dev`）。本文件锁的就是修复后的四级链：
//
// ① 源声明的注册页（最准）→ ② 执行源的 baseUrl → ③ 设置默认值 → ④ 静态扫源文件。
//
// ## 为什么不启真实引擎
//
// `flutter_qjs` 的原生库在单测环境不可用。② 的测试用两种方式覆盖：
// - 「①有值时 ② 不被调用」/「② 结果覆盖 ③」→ 注入 `baseUrlReader` 接缝；
// - 「getter 抛错要 catch」→ 构造**未初始化**的 `JsEngineHost`，`readPath` 必然抛
//   `JsSourceError`，正好验证真实实现把异常吞成「本极无结论」而不是冒到界面。

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/cookie_domain_inference.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/pages/online_comic/generic_webview_login_page.dart';

const String _jsKey = 'infer_test';

JsSourceRecord _record({
  Map<String, Map<String, dynamic>> declaredSettings = const {},
}) =>
    JsSourceRecord(
      key: _jsKey,
      name: '推断测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      declaredSettings: declaredSettings,
    );

/// 未初始化的引擎宿主：`readPath` 会抛 `JsSourceError`。
///
/// 这正是真实 getter 抛错（`wnacg` 的 `Custom domain is not set`）的同一种失败形态，
/// 用来验证 ② 的 try/catch 真的把异常接住了。
JsSourceRuntime _uninitializedRuntime() => JsSourceRuntime(
      record: _record(),
      host: JsEngineHost(sourceKey: _jsKey),
      store: JsSourceStore(
        Directory('${Directory.systemTemp.path}/_cookie_domain_infer_noop'),
      ),
    );

void _clearGlobals() {
  JsSources.runtimes.remove(_jsKey);
  JsSources.index.remove(_jsKey);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(_clearGlobals);

  // ==========================================================================
  // ① 源声明的注册页：从 URL 取 host，**不剥前缀**
  // ==========================================================================
  group('hostFromSiteUrl：从人可访问的地址取 host', () {
    test('注册页 / 登录页 URL → 裸 host', () {
      expect(
        hostFromSiteUrl('https://www.manga2026.com/web/login/loginByAccount'),
        'www.manga2026.com',
      );
      expect(hostFromSiteUrl('https://komiic.com/api/login'), 'komiic.com');
      expect(hostFromSiteUrl('https://manhuabika.com/pregister/?x=1'),
          'manhuabika.com');
    });

    test('不剥 api 前缀：剥错比不剥更糟（如实保留原 host）', () {
      // 用户明确要求：发现注册页/登录页指向 API 子域时如实报告，不要硬剥。
      expect(
        hostFromSiteUrl('https://account-api.zaimanhua.com/v1/login/passwd'),
        'account-api.zaimanhua.com',
      );
    });

    test('空 / 非法 → null', () {
      expect(hostFromSiteUrl(null), isNull);
      expect(hostFromSiteUrl(''), isNull);
      expect(hostFromSiteUrl('   '), isNull);
      expect(hostFromSiteUrl('not a url'), isNull);
    });
  });

  group('guessCookieDomainFromRegisterWebsite：① 的猜测对象', () {
    test('给 host + 注册页来源 + https 根地址默认值', () {
      final guess = guessCookieDomainFromRegisterWebsite(
          'https://www.manhuagui.com/user/register');
      expect(guess.host, 'www.manhuagui.com');
      expect(guess.source, CookieDomainSource.registerWebsite);
      expect(guess.defaultUrl, 'https://www.manhuagui.com/');
    });

    test('没有注册页 → none（不硬猜）', () {
      final guess = guessCookieDomainFromRegisterWebsite(null);
      expect(guess.isEmpty, isTrue);
      expect(guess.source, CookieDomainSource.none);
      expect(guess.defaultUrl, '');
    });
  });

  // ==========================================================================
  // ③ 源声明的设置默认值（旧版唯一可靠的来源，行为必须保持）
  // ==========================================================================
  group('③ guessCookieDomainFromSettings：设置默认值', () {
    test('wnacg 形态：select 的 default（"0"）不是域名，取 domain0', () {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domainSelection': {'type': 'select', 'default': '0'},
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      final guess = guessCookieDomainFromSettings(_jsKey);
      expect(guess.host, 'wnacg.com');
      expect(guess.source, CookieDomainSource.settingDefault);
    });

    test('kavita / komga 形态：base_url 默认是完整 URL，取 host', () {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'base_url': {'type': 'input', 'default': 'https://demo.kavita.org'},
      });
      expect(guessCookieDomainFromSettings(_jsKey).host, 'demo.kavita.org');
    });

    test('键名像域名的优先，其次才是其它字符串默认值', () {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'nickname': {'type': 'input', 'default': 'someone.example.com'},
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      expect(guessCookieDomainFromSettings(_jsKey).host, 'wnacg.com');
    });

    test('没有域名类默认值 / 源未安装 → none', () {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'signTask': {'type': 'switch', 'default': true},
      });
      expect(guessCookieDomainFromSettings(_jsKey).isEmpty, isTrue);
      _clearGlobals();
      expect(guessCookieDomainFromSettings('not-installed').isEmpty, isTrue);
    });
  });

  // ==========================================================================
  // ② 执行源的 baseUrl
  // ==========================================================================
  group('② readJsSourceBaseUrl：执行源的 baseUrl', () {
    test('引擎未初始化（等价于 getter 抛错）→ null，不抛到调用方', () {
      expect(readJsSourceBaseUrl(_uninitializedRuntime()), isNull);
    });

    test('运行时未建 → 跳过该级，且不为此新建引擎', () async {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'setting.example.com'},
      });
      final guess = await resolveCookieDomain(_jsKey);
      expect(guess.host, 'setting.example.com');
      expect(guess.source, CookieDomainSource.settingDefault);
      // 「为一个提示值建引擎（读文件 + init()）太重」——这条断言锁住不建。
      expect(JsSources.runtimes.containsKey(_jsKey), isFalse);
    });
  });

  // ==========================================================================
  // 四级优先级：可靠性降序，第一个成功的就用
  // ==========================================================================
  group('四级优先级', () {
    test('① 有值 → 不再碰 ②，也不看 ③', () async {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'setting.example.com'},
      });
      JsSources.runtimes[_jsKey] = _uninitializedRuntime();
      var baseUrlCalls = 0;
      final guess = await resolveCookieDomain(
        _jsKey,
        registerWebsite: 'https://www.manga2026.com/web/login/loginByAccount',
        baseUrlReader: (_) {
          baseUrlCalls++;
          return 'base.example.net';
        },
      );
      expect(guess.host, 'www.manga2026.com');
      expect(guess.source, CookieDomainSource.registerWebsite);
      expect(baseUrlCalls, 0, reason: '① 命中后不该再执行源的 baseUrl');
    });

    test('① 空 → ② 覆盖 ③（源自己算的地址比设置默认值更贴近当前配置）',
        () async {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'setting.example.com'},
      });
      JsSources.runtimes[_jsKey] = _uninitializedRuntime();
      final guess = await resolveCookieDomain(
        _jsKey,
        baseUrlReader: (_) => 'base.example.net',
      );
      expect(guess.host, 'base.example.net');
      expect(guess.source, CookieDomainSource.baseUrl);
    });

    test('② getter 抛错 → 落 ③（catch 住，不阻断推断）', () async {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      // 真 readJsSourceBaseUrl：未初始化引擎必然抛 JsSourceError。
      JsSources.runtimes[_jsKey] = _uninitializedRuntime();
      final guess = await resolveCookieDomain(_jsKey);
      expect(guess.host, 'wnacg.com');
      expect(guess.source, CookieDomainSource.settingDefault);
    });

    test('② 拼出 undefined 之类非法 host → 落 ③', () async {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      JsSources.runtimes[_jsKey] = _uninitializedRuntime();
      // jm.js 在域名列表未刷新时会拼出 `https://undefined`。
      final guess = await resolveCookieDomain(
        _jsKey,
        baseUrlReader: (_) => null,
      );
      expect(guess.host, 'wnacg.com');
      expect(guess.source, CookieDomainSource.settingDefault);
    });
  });

  // ==========================================================================
  // ④ 静态扫源文件：正向模式 + 噪声过滤（jm / zaimanhua 两个错例）
  // ==========================================================================
  group('④ scanHostFromSourceText：正向模式按可靠性分档', () {
    test('registerWebsite 字面量优先于通用 url', () {
      const text = '''
class A extends ComicSource {
  url = "https://cdn.jsdelivr.net/gh/x/y.js"
  account = { registerWebsite: "https://www.example.com/register" }
}
''';
      expect(scanHostFromSourceText(text), 'www.example.com');
    });

    test('baseUrl 字面量优先于通用 url', () {
      const text = '''
class A extends ComicSource {
  url = "https://update.example.net/x.js"
  baseUrl = "https://site.example.org/"
}
''';
      expect(scanHostFromSourceText(text), 'site.example.org');
    });

    test('登录页地址（路径含 /login）作为第三档', () {
      const text = '''
class A extends ComicSource {
  async login() {
    const res = await Network.post("https://members.example.com/api/v1/login", {}, "");
  }
}
''';
      expect(scanHostFromSourceText(text), 'members.example.com');
    });

    test('空文本 / 全是噪声 → null', () {
      expect(scanHostFromSourceText(''), isNull);
      expect(scanHostFromSourceText('class A {}'), isNull);
    });
  });

  group('④ 噪声过滤：jm / zaimanhua 两个实测错例', () {
    test('jm：对象存储上的域名列表 txt 不能再被当成站点', () {
      // 旧实现扫出 `rup4a04-c02.tos-cn-hongkong.bytepluses.com`（火山 TOS 对象存储）。
      const text = '''
class JM extends ComicSource {
    url = "https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/jm.js"
    static imageUrl = "https://cdn-msp.jmapinodeudzn.net"
    async refreshApiDomains(showConfirmDialog) {
        let url = "https://rup4a04-c02.tos-cn-hongkong.bytepluses.com/newsvr-2025.txt"
        let domainSecret = "diosfjckwpqpdfjkvnqQjsik"
    }
}
''';
      expect(scanHostFromSourceText(text), isNull);
      expect(
        isNonSiteHost('rup4a04-c02.tos-cn-hongkong.bytepluses.com'),
        isTrue,
        reason: '对象存储域名必须被排除',
      );
    });

    test('zaimanhua：源仓库 git 地址不能再被当成站点', () {
      // 旧实现扫出 `git.nyne.dev`（源仓库）；文件里其余地址全是 API 子域。
      const text = '''
class Zaimanhua extends ComicSource {
  url =
    "https://git.nyne.dev/nyne/venera-configs/raw/branch/main/zaimanhua.js";
  buildUrl(path) {
    return `https://v4api.zaimanhua.com/app/v1/\${path}`;
  }
  account = {
    login: async (username, password) => {
      const res = await Network.post(
        "https://account-api.zaimanhua.com/v1/login/passwd",
        { "Content-Type": "application/x-www-form-urlencoded;charset=utf-8" },
        `username=\${username}&passwd=\${password}`
      );
    },
  };
}
''';
      expect(scanHostFromSourceText(text), isNull);
      expect(isNonSiteHost('git.nyne.dev'), isTrue);
    });

    test('源仓库文件路径（/raw/ /branch/）直接排除，不依赖 host 命名', () {
      const text = '''
class A {
  url = "https://code.example.com/repo/raw/branch/main/a.js";
}
''';
      expect(scanHostFromSourceText(text), isNull);
    });
  });

  group('isNonSiteHost：代码托管 / 对象存储 / CDN / API 子域', () {
    test('这些 host 不可能是可浏览站点', () {
      for (final host in [
        'cdn.jsdelivr.net',
        'raw.githubusercontent.com',
        'github.com',
        'git.nyne.dev',
        'rup4a04-c02.tos-cn-hongkong.bytepluses.com',
        'bucket.oss-cn-hangzhou.example.com',
        'images.cdn.example.com',
        'static.example.com',
        'api.example.com',
        'account-api.zaimanhua.com',
        'v4api.zaimanhua.com',
        'picaapi.picacg.com',
        'cdn-msp.example.net',
      ]) {
        expect(isNonSiteHost(host), isTrue, reason: host);
      }
    });

    test('真实站点不被误杀', () {
      for (final host in [
        'www.manga2026.com',
        'wnacg.com',
        'www.manhuagui.com',
        'www.ikmmh.com',
        'komiic.com',
        'manhuabika.com',
        'cn.bzmgcn.com',
        'demo.kavita.org',
        'localhost',
      ]) {
        expect(isNonSiteHost(host), isFalse, reason: host);
      }
    });
  });

  // ==========================================================================
  // ④ 兜底：① ② ③ 全空才读源文件；全失败则返回空
  // ==========================================================================
  group('④ 兜底：读源文件（只在 ①②③ 全空时）', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('cookie_domain_infer_');
      JsSources.installStoreForTesting(JsSourceStore(root));
    });

    tearDown(() async {
      JsSources.resetStoreForTesting();
      if (await root.exists()) await root.delete(recursive: true);
    });

    test('①②③ 全空 → 用静态扫描结果（来源标记 ④）', () async {
      JsSources.index[_jsKey] = _record();
      await JsSources.store!.writeSource(
        _jsKey,
        'class A extends ComicSource { baseUrl = "https://example.org/" }',
      );
      final guess = await resolveCookieDomain(_jsKey);
      expect(guess.host, 'example.org');
      expect(guess.source, CookieDomainSource.sourceTextScan);
    });

    test('③ 有值时根本不读源文件（磁盘扫描只是最后兜底）', () async {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      // 源文件里放一个更「像站点」的地址：一旦被读，结果就会是它不是 wnacg.com。
      await JsSources.store!.writeSource(
        _jsKey,
        'class A extends ComicSource { baseUrl = "https://other.example.net/" }',
      );
      final guess = await resolveCookieDomain(_jsKey);
      expect(guess.host, 'wnacg.com');
      expect(guess.source, CookieDomainSource.settingDefault);
    });

    test('四级全空 → 空结果 + 「请填写」文案（不硬猜）', () async {
      final guess = await resolveCookieDomain('never-installed');
      expect(guess.isEmpty, isTrue);
      expect(guess.defaultUrl, '');
      expect(guess.source, CookieDomainSource.none);
      expect(
        genericWebviewLoginHelperText(guess.source),
        contains('请填写站点地址'),
      );
    });

    test('读不到源文件 → 返回空（不冒错、不硬猜）', () async {
      // store 可用但没写过这个源的 .js：readSource 返回 null。
      JsSources.index[_jsKey] = _record();
      final guess = await resolveCookieDomain(_jsKey);
      expect(guess.isEmpty, isTrue);
      expect(guess.source, CookieDomainSource.none);
    });
  });

  // ==========================================================================
  // 同步入口：登录页首帧初值不能等异步磁盘扫描
  // ==========================================================================
  group('guessCookieDomainSync：同步三级（不读盘）', () {
    test('① 注册页有值 → 用它', () {
      final guess = guessCookieDomainSync(
        _jsKey,
        registerWebsite: 'https://www.manhuagui.com/user/register',
      );
      expect(guess.host, 'www.manhuagui.com');
      expect(guess.source, CookieDomainSource.registerWebsite);
    });

    test('① 空 → ③ 设置默认值（回归：wnacg 仍是 wnacg.com）', () {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domainSelection': {'type': 'select', 'default': '0'},
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      final guess = guessCookieDomainSync(_jsKey);
      expect(guess.host, 'wnacg.com');
      expect(guess.source, CookieDomainSource.settingDefault);
    });

    test('② 运行时已存在 → 同步读 baseUrl（错误被 catch，不抛）', () {
      JsSources.index[_jsKey] = _record(declaredSettings: {
        'domain0': {'type': 'input', 'default': 'wnacg.com'},
      });
      JsSources.runtimes[_jsKey] = _uninitializedRuntime();
      final guess = guessCookieDomainSync(_jsKey);
      expect(guess.host, 'wnacg.com');
      expect(guess.source, CookieDomainSource.settingDefault);
    });
  });

  // ==========================================================================
  // 来源 → 界面说明（用户要能判断默认值该不该信）
  // ==========================================================================
  group('输入框说明反映推断来源', () {
    test('每一级都有独立、可读的中文说明', () {
      final hints = {for (final source in CookieDomainSource.values) source.hint};
      expect(hints.length, CookieDomainSource.values.length);

      expect(genericWebviewLoginHelperText(CookieDomainSource.registerWebsite),
          contains('注册页'));
      expect(genericWebviewLoginHelperText(CookieDomainSource.baseUrl),
          contains('baseUrl'));
      expect(genericWebviewLoginHelperText(CookieDomainSource.settingDefault),
          contains('默认值'));
      expect(genericWebviewLoginHelperText(CookieDomainSource.sourceTextScan),
          contains('可能不准'));
      expect(genericWebviewLoginHelperText(CookieDomainSource.none),
          contains('请填写'));
    });

    test('推断中 + 暂无结论 → 显示「正在推断」而不是「请填写」', () {
      expect(
        genericWebviewLoginHelperText(CookieDomainSource.none, resolving: true),
        contains('正在'),
      );
      // 已经有结论时不显示「正在推断」（转圈只说明还在补值）。
      expect(
        genericWebviewLoginHelperText(CookieDomainSource.settingDefault,
            resolving: true),
        CookieDomainSource.settingDefault.hint,
      );
    });

    test('isMoreReliableThan：枚举声明顺序就是可靠性降序', () {
      expect(
        CookieDomainSource.registerWebsite
            .isMoreReliableThan(CookieDomainSource.baseUrl),
        isTrue,
      );
      expect(
        CookieDomainSource.baseUrl
            .isMoreReliableThan(CookieDomainSource.settingDefault),
        isTrue,
      );
      expect(
        CookieDomainSource.settingDefault
            .isMoreReliableThan(CookieDomainSource.sourceTextScan),
        isTrue,
      );
      expect(
        CookieDomainSource.sourceTextScan
            .isMoreReliableThan(CookieDomainSource.none),
        isTrue,
      );
      expect(
        CookieDomainSource.settingDefault
            .isMoreReliableThan(CookieDomainSource.registerWebsite),
        isFalse,
      );
    });
  });

  // ==========================================================================
  // 地址确认框：默认值 + 来源说明 + 异步补值规则
  // ==========================================================================
  group('GenericWebviewLoginUrlDialog', () {
    Finder dialogField() => find.byType(TextField);

    String fieldText(WidgetTester tester) =>
        tester.widget<TextField>(dialogField()).controller!.text;

    testWidgets('首帧显示同步默认值，说明文字点明来自注册页', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: GenericWebviewLoginUrlDialog(
          sourceName: '测试源',
          initialGuess: CookieDomainGuess(
            'www.manga2026.com',
            CookieDomainSource.registerWebsite,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(fieldText(tester), 'https://www.manga2026.com/');
      expect(
        find.text(genericWebviewLoginHelperText(
            CookieDomainSource.registerWebsite)),
        findsOneWidget,
      );
      // ① 已是最可信一级：不该再转圈等异步补值。
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('异步补到更可信的 baseUrl → 替换同步的「设置默认值」', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: GenericWebviewLoginUrlDialog(
          initialGuess: CookieDomainGuess(
            'demo.kavita.org',
            CookieDomainSource.settingDefault,
          ),
          resolveDefault: _resolveToBaseUrl,
        ),
      ));
      await tester.pumpAndSettle();

      expect(fieldText(tester), 'https://real.kavita.local/');
      expect(
        find.textContaining('baseUrl'),
        findsOneWidget,
        reason: '替换后说明要跟着变成 ② 的来源',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('异步结果更差（静态扫描）→ 不覆盖同步的「设置默认值」',
        (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: GenericWebviewLoginUrlDialog(
          initialGuess: CookieDomainGuess(
            'wnacg.com',
            CookieDomainSource.settingDefault,
          ),
          resolveDefault: _resolveToScannedHost,
        ),
      ));
      await tester.pumpAndSettle();

      expect(fieldText(tester), 'https://wnacg.com/');
      expect(find.textContaining('可能不准'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('用户已经输入 → 异步结果不覆盖', (tester) async {
      final completer = Completer<CookieDomainGuess>();
      await tester.pumpWidget(MaterialApp(
        home: GenericWebviewLoginUrlDialog(
          resolveDefault: () => completer.future,
        ),
      ));
      await tester.pump();
      await tester.enterText(dialogField(), 'user.example.com');
      completer.complete(
        const CookieDomainGuess('auto.example.net', CookieDomainSource.baseUrl),
      );
      await tester.pumpAndSettle();

      expect(fieldText(tester), 'user.example.com');
      expect(tester.takeException(), isNull);
    });

    testWidgets('猜不到默认值 → 输入框留空 + 「请填写」说明', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: GenericWebviewLoginUrlDialog(
          resolveDefault: _resolveToNothing,
        ),
      ));
      await tester.pumpAndSettle();

      expect(fieldText(tester), isEmpty);
      expect(
        find.text(genericWebviewLoginHelperText(CookieDomainSource.none)),
        findsOneWidget,
      );
      // 空地址点「打开」必须被拦住。
      await tester.tap(find.text('打开'));
      await tester.pump();
      expect(find.textContaining('请输入有效的站点地址'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

// 顶层函数而不是内联闭包：对话框参数在 `const MaterialApp` 里要求 const 表达式，
// 具名函数引用才是 const 的。
Future<CookieDomainGuess> _resolveToBaseUrl() async =>
    const CookieDomainGuess('real.kavita.local', CookieDomainSource.baseUrl);

Future<CookieDomainGuess> _resolveToScannedHost() async =>
    const CookieDomainGuess('scanned.example.net',
        CookieDomainSource.sourceTextScan);

Future<CookieDomainGuess> _resolveToNothing() async => CookieDomainGuess.none;
