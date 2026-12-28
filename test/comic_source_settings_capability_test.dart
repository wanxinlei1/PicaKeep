// 漫画源设置页：内置源 / 自定源分区，以及自定源的「登录 >」入口。
//
// ## 这个文件验什么（2026-12-11 收敛成「一页」之后）
//
// 自定源的登录方式过去平铺在设置页展开区里，后来收成一行「登录 >」再点进一个
// **登录方式选择页**，才进表单。用户反馈「我们的点进去就是右边那样，多一级界面」
// 「而且我们的内置源也不是这样啊」——venera 的 `Log in` 与内置源点「登录」都是
// **直接进表单页**（`_LoginPage` 一页里按源声明组合渲染）。所以中间那层已删除：
//
//   1. **设置页**：自定源条目有且只有一行「登录」，没有平铺的入口；
//   2. **登录页**（`LoginPage`）：点「登录」直接看到表单，源声明什么就画什么
//      （规则是纯函数 `buildLoginFormPlan`，单测在
//      `test/js_source_login_form_plan_test.dart` 里直接断言；这里验界面结果）。
//
// ⚠️ 测试里**不能真建 JS 引擎**（`flutter_qjs` 原生库在测试环境不可用），所以
// 凡是需要能力的用例都走安装期元信息（`JsSources.index[key].account`）这条
// 纯内存快路径——它正是 `ComicSource.accountCapabilityFor` 的第一分支。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/js_source_login_page.dart';
import 'package:picakeep/pages/accounts/login_page.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';

const String _jsKey = 'capabilityuitest';
const String _prefixedKey = 'custom_js_$_jsKey';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  /// 每个用例登记一次「安装」，时间递增（见 [installDeclaredCapability]）。
  var installedAtClock = DateTime.utc(2026);

  /// `App.init` 只能调一次（`cachePath` 是 late 字段），这里记一下已调过。
  var appInitialized = false;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('capability_ui_');
    appdata.settings = Appdata().settings;
    // R18 内置源可见：内置源面板要完整渲染，「零变化」才有可比性。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    // ⚠️ 登录页的「登录成功 → 清探索快照」会读应用数据目录（测试里没有路径提供者
    // 会抛）。指向临时目录，让这条收尾在测试里也走真实代码路径，而不是在这里被跳过。
    // `App.init` 只能调一次（`cachePath` 是 late 字段，二次赋值会抛），所以只做一次。
    if (!appInitialized) {
      appInitialized = true;
      await App.init(
        dataPathOverride: '${root.path}/data',
        cachePathOverride: '${root.path}/cache',
      );
    }
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  tearDown(() async {
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index.remove(_jsKey);
    JsSources.resetStoreForTesting();
    if (await root.exists()) await root.delete(recursive: true);
  });

  /// 给 `_jsKey` 登记安装期账号能力（模拟「新装的源」，探测不建引擎）。
  ///
  /// 每次都换一个新的安装时间：`ComicSource.accountCapabilityFor` 按
  /// 「安装时间 + 缓存」复用探测结果，同一次安装才会命中缓存（见 `_JsCapabilityProbe`）。
  /// 用例之间不改时间的话，上一个用例登记的能力会被下一个用例当成缓存直接拿到。
  void installDeclaredCapability(JsAccountCapability capability) {
    installedAtClock = installedAtClock.add(const Duration(seconds: 1));
    JsSources.index[_jsKey] = JsSourceRecord(
      key: _jsKey,
      name: '能力测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: installedAtClock,
      account: capability,
    );
  }
  /// 加一个自定源（JS 源形态，账号配置与真实注册链路一致）。
  ComicSource addCustomSource(String name, {JsAccountCapability? capability}) {
    final source = ComicSource.named(
      key: _prefixedKey,
      name: name,
      requiresLogin: false,
      // 与真实注册链路（`ComicSource._jsAccountConfig`）同形：挂解析器 +
      // `openWebviewLogin`，能力来自安装索引（测试里是纯内存快路径）。
      //
      // ⚠️ 必须挂解析器：本文件的密码用例**不存**期望依赖渲染细节，靠静态字段
      // （`supportsPasswordLogin`）也能凑出一样的结果；而 Cookie 字段与网页登录
      // URL 只存在于解析结果里，不挂就什么也不显示。两套形态会让这里测不到真机路径。
      account: AccountConfig(
        login: (username, password) async => const Res(true),
        logout: () async {},
        resolveAccountCapability: () => ComicSource.accountCapabilityFor(_jsKey),
        openWebviewLogin: (context, probed) async {},
        supportsPasswordLogin: capability?.hasLogin ?? true,
      ),
    );
    ComicSource.sources.add(source);
    return source;
  }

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

  /// 展开某个源的标题行（点名字）。
  Future<void> expand(WidgetTester tester, String title) async {
    final tile = find.text(title).last;
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }

  /// 直接泵登录表单页（省掉"从设置页点登录"这一步的滚动与导航噪声）。
  ///
  /// 泵的是 `LoginPage` 本身——自定源与内置源共用同一个登录页，所以这里测到的就是
  /// 用户点「登录」后真正看到的那一页。
  Future<void> pumpLoginPage(WidgetTester tester, ComicSource source) async {
    tester.view.physicalSize = const Size(900, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(home: LoginPage(source: source)));
    // 能力是首帧后异步取的（纯内存，但仍是 Future）。
    await tester.pumpAndSettle();
  }

  group('分区标题', () {
    testWidgets('有自定源时：内置源一组、自定源一组，标题带数量', (tester) async {
      addCustomSource('自定-能力测试源');
      await pumpSettingsPage(tester);

      final builtInHeader = find.byWidgetPredicate(
          (w) => w is SourceSectionHeader && w.label == '内置源');
      final customHeader = find.byWidgetPredicate(
          (w) => w is SourceSectionHeader && w.label == '自定源');
      expect(builtInHeader, findsOneWidget);
      expect(customHeader, findsOneWidget);

      // 数量按"这次真正画出来的自定源条目"计。
      final header = tester.widget<SourceSectionHeader>(customHeader);
      expect(header.count, 1);
      expect(find.text('自定源（1）'), findsOneWidget);

      // 两个标题按顺序排列：内置源在前。
      final builtInY = tester.getTopLeft(builtInHeader).dy;
      final customY = tester.getTopLeft(customHeader).dy;
      expect(builtInY, lessThan(customY));
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有自定源时只留一句引导，不画空数量的标题', (tester) async {
      // 先清空再泵：`ComicSource.sources` 可能在别的用例里被加过源，这里要的初始
      // 条件就是「一个自定源都没有」。
      ComicSource.sources.clear();
      await pumpSettingsPage(tester);
      expect(find.text('还没有自定源'), findsOneWidget);
      expect(find.text('自定源（0）'), findsNothing);
      // 内置源标题仍在。
      expect(
          find.byWidgetPredicate(
              (w) => w is SourceSectionHeader && w.label == '内置源'),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Pixiv / Komiic 仍可见时照常画「内置源」标题', (tester) async {
      // R18 关闭时 Pixiv / Komiic 仍然可见（isSourceListed 的既有语义），
      // 所以「内置源」标题必须还在——否则它们的条目会失去归属。
      ComicSourceSettings().writeTo(appdata.settings);
      addCustomSource('自定-能力测试源');
      await pumpSettingsPage(tester);
      expect(
          find.byWidgetPredicate(
              (w) => w is SourceSectionHeader && w.label == '内置源'),
          findsOneWidget);
      expect(find.text('Pixiv'), findsWidgets);
      expect(find.text('Picacg'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('设置页：登录收敛成一行', () {
    testWidgets('自定源展开后只有一行「登录」，不再平铺三种入口', (tester) async {
      installDeclaredCapability(const JsAccountCapability(
        hasLogin: true,
        webviewUrl: 'https://example.com/login',
        cookieFields: ['sid'],
      ));
      addCustomSource('自定-能力测试源');
      await pumpSettingsPage(tester);
      await expand(tester, '自定-能力测试源');

      expect(find.text('登录'), findsOneWidget);
      // 三种入口**平铺**在设置页上的形态已不存在（它们是历史）。设置页这里只留一行
      // 「登录」，点进去直接是表单页。
      expect(find.text('账号管理'), findsNothing);
      expect(find.text('粘贴 Cookie 登录'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点「登录」直接进登录表单页（没有中间的方式选择页）', (tester) async {
      installDeclaredCapability(const JsAccountCapability(
        webviewUrl: 'https://forums.e-hentai.org/login',
        cookieFields: ['ipb_member_id', 'ipb_pass_hash'],
      ));
      addCustomSource('自定-能力测试源');
      await pumpSettingsPage(tester);
      await expand(tester, '自定-能力测试源');

      await tester.tap(find.text('登录'));
      await tester.pumpAndSettle();
      // 点一下就到表单页本身：21 号「登录」标题 + Cookie 字段，**没有**第二层入口。
      expect(find.byType(LoginPage), findsOneWidget);
      expect(find.byType(JsSourceLoginPage), findsNothing,
          reason: '旧的「登录方式选择页」不应再出现在导航栈上');
      expect(find.text('ipb_member_id'), findsOneWidget);
      expect(find.text('ipb_pass_hash'), findsOneWidget);
      // 中间层那两行入口不该出现（它们已经是历史）。
      expect(find.text('粘贴 Cookie 登录'), findsNothing);
      expect(find.text('账号密码登录'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源展开后仍是「账号管理」一行（零变化）', (tester) async {
      addCustomSource('自定-能力测试源');
      await pumpSettingsPage(tester);
      await expand(tester, 'Picacg');

      expect(find.text('账号管理'), findsOneWidget);
      // 自定源那套「登录」入口没有串到内置源这边：内置源的展开区里没有「登录」
      // 这一行。⚠️ 页面上仍会有一个「登录」——那是自定源自己的（自定源 2026-12-09
      // 起恒展开，见 `_sourceIsCollapsible`），所以这里按标题行范围断言，而不是
      // 断言整页找不到。
      final picacgRow = find
          .ancestor(
            of: find.text('Picacg').last,
            matching: find.byWidgetPredicate(
                (w) => w is ListTile && w.trailing != null),
          )
          .first;
      final picacgTop = tester.getBottomLeft(picacgRow).dy;
      final loginY = tester.getTopLeft(find.text('登录')).dy;
      expect(loginY, greaterThan(picacgTop),
          reason: '「登录」不属于内置源的展开区');
      expect(find.text('账号密码登录'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('登录页：源声明什么能力就画什么', () {
    testWidgets('只有账密 → 只画账密框，没有 Cookie 框和网页入口', (tester) async {
      installDeclaredCapability(const JsAccountCapability(hasLogin: true));
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      expect(find.text('用户名'), findsOneWidget);
      expect(find.text('密码'), findsOneWidget);
      expect(find.text('通过网页登录'), findsNothing);
      // 没有 Cookie 字段：页面上除了两个账密框不该有第三个输入框。
      expect(find.byType(TextField), findsNWidgets(2));
      expect(find.text('继续'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('网页 + Cookie、无账密（ehentai 真实形态）→ 只有 Cookie 字段 + 网页登录链接',
        (tester) async {
      const fields = ['ipb_member_id', 'ipb_pass_hash', 'igneous', 'star'];
      installDeclaredCapability(const JsAccountCapability(
        webviewUrl: 'https://forums.e-hentai.org/index.php?act=Login&CODE=00',
        cookieFields: fields,
        hasCookieValidate: true,
      ));
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      // 四个 Cookie 字段按声明顺序各一框（顺序即源 validate 的入参顺序）。
      for (final field in fields) {
        expect(find.text(field), findsOneWidget, reason: '缺字段 $field');
      }
      double y(String label) => tester.getTopLeft(find.text(label)).dy;
      expect(y('ipb_member_id'), lessThan(y('ipb_pass_hash')));
      expect(y('ipb_pass_hash'), lessThan(y('igneous')));
      expect(y('igneous'), lessThan(y('star')));
      // ⚠️ 关键回归点：**绝不**同时画账密框——源没有 account.login，画了就是
      // 让用户填完才被告知「该源不支持账号密码登录」。
      expect(find.text('用户名'), findsNothing);
      expect(find.text('密码'), findsNothing);
      expect(find.byType(TextField), findsNWidgets(fields.length));
      // 有网页登录声明：底部给「通过网页登录」，且是**同一页**的链接，不是另一层。
      expect(find.text('通过网页登录'), findsOneWidget);
      expect(find.text('继续'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Cookie 必填项没填就点「继续」：就地提示，不发起提交', (tester) async {
      const fields = ['ipb_member_id', 'ipb_pass_hash'];
      installDeclaredCapability(const JsAccountCapability(
        cookieFields: fields,
        hasCookieValidate: true,
      ));
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      // 一个字段都不填：必须在前端就拦下来。`validate` 往往带一次网络往返，
      // 不该让用户为「忘了填」等 30 秒。
      await tester.tap(find.text('继续'));
      await tester.pumpAndSettle();
      expect(find.text('请填写 ipb_member_id'), findsOneWidget);
      // 提交没有开始：表单还在，按钮仍可用（可以改正后再点）。
      expect(find.text('继续'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('源没有声明 validate：字段禁用 + 说清无法确认成败', (tester) async {
      installDeclaredCapability(
          const JsAccountCapability(cookieFields: ['sid']));
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.enabled, isFalse,
          reason: '没有 validate 就无从确认登录是否成功，字段不该让人填');
      expect(find.textContaining('无法确认'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('只有网页登录（nhentai 形态）→ 没有表单，只有网页登录入口', (tester) async {
      installDeclaredCapability(const JsAccountCapability(
        webviewUrl: 'https://nhentai.net/login/',
      ));
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      expect(find.byType(TextField), findsNothing);
      expect(find.text('通过网页登录'), findsOneWidget);
      // 没有可提交的表单时不给「继续」——点了也没有任何事会发生。
      expect(find.text('继续'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('账密 + 网页登录（ccc 形态）→ 账密框 + 「通过网页登录」', (tester) async {
      installDeclaredCapability(const JsAccountCapability(
        hasLogin: true,
        webviewUrl: 'https://example.com/login',
      ));
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      expect(find.text('用户名'), findsOneWidget);
      expect(find.text('密码'), findsOneWidget);
      expect(find.text('继续'), findsOneWidget);
      expect(find.text('通过网页登录'), findsOneWidget);
      // 账密与网页登录的先后：表单在上，网页登录链接在下（venera 的排版）。
      expect(tester.getTopLeft(find.text('继续')).dy,
          lessThan(tester.getTopLeft(find.text('通过网页登录')).dy));
      expect(tester.takeException(), isNull);
    });

    testWidgets('探测失败（只有保守估计、没登记元信息）→ 不画任何表单，且说出具体病因',
        (tester) async {
      // 模拟老安装：索引里没有 account 字段 → accountCapabilityFor 会现探；
      // 测试环境没有引擎，探测必然失败，于是拿到 `maybe()`（observed == false，
      // 且 hasLogin 被保守置真）。照着 hasLogin 画账密框就是「错误的入口」。
      //
      // ⚠️ 2026-12-11 第二轮起，失败**不再是**一句笼统的「暂时读不到」：归因层会
      // 说明真实病根（测试环境里 `JsSources` 还没装载 → 「JS 源还没有装载……」），
      // 登录页原样显示它，并按「能否重试」给按钮（未装载是暂态 → 「重试」）。
      JsSources.index[_jsKey] = JsSourceRecord(
        key: _jsKey,
        name: '能力测试源',
        version: '1.0.0',
        minAppVersion: '0.0.0',
        url: '',
        installedAt: DateTime.utc(2026),
      );
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      // 具体病因：来自归因层的整句（病因 + 出路），不是兜底常量。
      expect(find.text(kUnknownLoginCapabilityNotice), findsNothing,
          reason: '已经能归因时不该再显示那句含糊的兜底文案');
      expect(find.textContaining('JS 源还没有装载'), findsOneWidget);
      expect(find.byType(TextField), findsNothing,
          reason: '探测失败时不能凭 hasLogin 的保守估计画账密表单');
      expect(find.text('继续'), findsNothing);
      // 「还没有装载」是暂态（重启/等一等有意义）→ 给「重试」而不是「重新安装」。
      expect(find.text(kRetryLoginCapabilityLabel), findsOneWidget);
      expect(find.text(kReinstallSourceLabel), findsNothing);
      expect(find.text('前往账号管理'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('源明确什么都没声明 → 如实说明，不给任何入口', (tester) async {
      installDeclaredCapability(const JsAccountCapability());
      final source = addCustomSource('自定-能力测试源');
      await pumpLoginPage(tester, source);

      expect(find.text(kNoLoginMethodNotice), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(find.text('继续'), findsNothing);
      expect(find.text('通过网页登录'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源（Picacg 形态：只有 login）→ 账密表单，零变化', (tester) async {
      final source = ComicSource.named(
        key: 'picacg',
        name: 'Picacg',
        requiresLogin: false,
        account: AccountConfig(login: (u, p) async => const Res(true)),
      );
      await pumpLoginPage(tester, source);

      expect(find.text('用户名'), findsOneWidget);
      expect(find.text('密码'), findsOneWidget);
      expect(find.byType(TextField), findsNWidgets(2));
      expect(find.text('通过网页登录'), findsNothing);
      // 内置源没有 Cookie 声明，也不该被 JS 源那套「读不到」的说明污染。
      expect(find.text(kUnknownLoginCapabilityNotice), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('内置源零变化', () {
    testWidgets('Picacg 展开仍是原来的定制面板 + 「账号管理」一行', (tester) async {
      addCustomSource('自定-能力测试源');
      await pumpSettingsPage(tester);
      await expand(tester, 'Picacg');

      expect(find.text('API分流'), findsOneWidget);
      expect(find.text('站点图片品质'), findsOneWidget);
      expect(find.text('立即尝试签到'), findsOneWidget);
      // 内置源仍是那一条「账号管理」（没有被改成按能力拆分的入口）。
      expect(find.text('账号管理'), findsOneWidget);
      // 自定源那套表单区块没有串到内置源这边：内置源的展开区里不画任何输入框。
      //
      // ⚠️ 不能断言整页 `TextField` 为 0：设置页顶部本来就有「从该地址安装源」的
      // 输入框（与登录无关）。这里只看内置源标题行**之后**的展开区。
      final picacgTop = tester.getBottomLeft(find.text('Picacg').last).dy;
      final fieldTops = find.byType(TextField).evaluate().map((element) {
        return tester.getTopLeft(find.byWidget(element.widget)).dy;
      });
      expect(fieldTops.every((dy) => dy < picacgTop), isTrue,
          reason: '内置源展开区里不该出现登录表单的输入框');
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源不会因为自定源那块而少画或多画源条目', (tester) async {
      await pumpSettingsPage(tester);
      // 四个 R18 内置源 + Pixiv / Komiic 都在。
      for (final name in ['Picacg', 'E-Hentai', '禁漫', 'Nhentai']) {
        expect(find.text(name), findsWidgets);
      }
      expect(tester.takeException(), isNull);
    });
  });
}
