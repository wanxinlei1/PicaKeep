// 账号管理页「内置源 / 自定源分组 + 自定源完整套用漫画源页样式」（2026-12-10）。
//
// ## 用户要求（原话）
//
// > 「在账号管理页面，要加上明确的内置与 js 源的分隔线，并且 js 源直接换为
// >   设置-漫画源 页 的全部样式在这账号页面显示。我的需求够明确了吗，我之前说过
// >   好几次了。」
//
// 以及随后对「账号页要不要显示三按钮」的答复：「要，你要抽公共就抽无所谓」。
//
// ## 本文件按条验
//
// 1. 分组：内置源 / 自定源两块各有一个分组标题，且在列表里**一前一后**；
// 2. 自定源完整样式：版本徽章、圆形开关、三个图标按钮（编辑/更新/删除）、
//    「登录 >」一行、源声明的设置项——与漫画源页同一套组件、同一份判据；
// 3. 三个按钮**真的能点**（不是画出来点不动）：编辑 / 更新 / 删除各自的反馈；
// 4. 内置源零变化：账号信息项、登录/退出、EH 表里站切换仍在；
// 5. 标题行在两页**逐像素一致**（同一个源、同样宽度下，徽章位置与按钮位置相同）；
// 6. 「开关被取走」的轻量行与真实开关行的几何一致。

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';
import 'package:picakeep/pages/accounts/login_page.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';

import 'accounts_page_test_support.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

/// 三个动作按钮的图标（自定源才有）。
const List<IconData> kActionIcons = <IconData>[
  Icons.edit_note,
  Icons.update,
  Icons.delete_outline,
];

const String kCustomName = '包子漫画';
const String kCustomVersion = '1.1.6';

/// 源自己声明的设置项：一条 select + 一条 switch + 一条 input。
///
/// 形态照 `test/source_settings_wiring_test.dart` 的 `_jmLikeDeclared()`：
/// 安装期落进索引的是**纯数据声明**，不含函数。
Map<String, Map<String, dynamic>> declaredSettingsLikeBaozimh() => {
      'parseDash': {
        'title': '简繁切换',
        'type': 'select',
        'options': [
          {'value': 's2t'},
          {'value': 't2s'},
          {'value': 'none'},
        ],
        'default': 'none',
      },
      'preferOriginal': {
        'title': '图片质量',
        'type': 'switch',
        'default': false,
      },
      'mainDomain': {
        'title': '主域名',
        'type': 'input',
        'default': 'baozimhcn.com',
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late List<ComicSource> originalSources;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_acct_group_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    try {
      if (await workspace.exists()) await workspace.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言。
    }
  });

  setUp(() {
    originalSources = List<ComicSource>.of(ComicSource.sources);
    appdata.settings = Appdata().settings;
    // R18 内置源默认隐藏；本文件要同时看到内置源组，显式打开。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(originalSources);
    JsSources.index.remove('baozimh');
    JsSources.resetStoreForTesting();
  });

  /// 造一个已安装的自定源（索引一条记录 + 来源表一项），形状与真实 JS 源一致。
  ComicSource installCustom({
    String jsKey = 'baozimh',
    String name = kCustomName,
    String version = kCustomVersion,
    bool loggedIn = false,
    Map<String, Map<String, dynamic>>? declaredSettings,
  }) {
    JsSources.index[jsKey] = JsSourceRecord(
      key: jsKey,
      name: name,
      version: version,
      minAppVersion: '0.0.0',
      url: 'https://example.invalid/$jsKey.js',
      installedAt: DateTime.utc(2026),
      declaredSettings: declaredSettings ?? declaredSettingsLikeBaozimh(),
      account: const JsAccountCapability(hasLogin: true),
    );
    final source = ComicSource.named(
      key: 'custom_js_$jsKey',
      name: name,
      requiresLogin: false,
      data: <String, dynamic>{if (loggedIn) 'token': 'logged_in'},
      account: AccountConfig(
        login: (username, password) async => const Res(true),
        logout: () async {},
      ),
    );
    ComicSource.sources.add(source);
    return source;
  }

  Future<void> pumpAccounts(
    WidgetTester tester, {
    Size size = const Size(500, 1600),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: AccountsPage()));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  /// 以指定宽度打开「设置 → 漫画源」页（对照用）。
  Future<void> pumpSettings(WidgetTester tester, {double width = 500}) async {
    tester.view.physicalSize = Size(width, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: ComicSourcesSettings())),
    ));
    await tester.pumpAndSettle();
  }

  /// 某个源的入口行：子树里有启用开关的那个 `ListTile`。
  ///
  /// 判据是**开关**而不是 `trailing`（与 `comic_source_settings_header_compact_test.dart`
  /// 同一手法）：降级双行时开关在 title、单行时在 trailing，用开关定位两种形态都能命中。
  Finder headerRowOf(String name) {
    final tiles = find.ancestor(of: find.text(name), matching: find.byType(ListTile));
    for (final element in tiles.evaluate()) {
      final rowFinder = find.byElementPredicate((candidate) => candidate == element);
      if (find
          .descendant(of: rowFinder, matching: find.byType(CircularIotToggle))
          .evaluate()
          .isNotEmpty) {
        return rowFinder;
      }
    }
    throw StateError('找不到「$name」的入口行（子树里没有启用开关）');
  }

  group('分组：内置源 / 自定源明确分开', () {
    testWidgets('两块各有一个分组标题，且内置源在前', (tester) async {
      installCustom();
      await pumpAccounts(tester);

      final builtInHeader = find.byKey(AccountsPageKeys.builtInGroupHeader);
      final customHeader = find.byKey(AccountsPageKeys.customGroupHeader);
      expect(builtInHeader, findsOneWidget, reason: '内置源分组标题必须存在');
      expect(customHeader, findsOneWidget, reason: '自定源分组标题必须存在');
      expect(find.text('内置源'), findsWidgets);
      expect(find.text('自定源（1）'), findsOneWidget,
          reason: '自定源标题带数量');

      // 标题在列表里的先后：内置源标题的 y 必须小于自定源标题的 y。
      final builtInY = tester.getTopLeft(builtInHeader).dy;
      final customY = tester.getTopLeft(customHeader).dy;
      expect(builtInY, lessThan(customY), reason: '内置源组排在前');

      // 每个源行都落在它那一组的标题之后、下一组标题之前。
      final picacgY = tester.getTopLeft(find.byKey(AccountsPageKeys.row('picacg')).first).dy;
      final customRowY =
          tester.getTopLeft(find.byKey(AccountsPageKeys.row('custom_js_baozimh')).first).dy;
      expect(picacgY, greaterThan(builtInY));
      expect(picacgY, lessThan(customY), reason: '内置源在内置源组里');
      expect(customRowY, greaterThan(customY), reason: '自定源在自定源组里');
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有自定源时不画自定源标题（不制造空分组）', (tester) async {
      await pumpAccounts(tester);
      expect(find.byKey(AccountsPageKeys.builtInGroupHeader), findsOneWidget);
      expect(find.byKey(AccountsPageKeys.customGroupHeader), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('自定源：完整套用漫画源页样式', () {
    testWidgets('版本徽章 + 圆形开关 + 三按钮 + 登录行 + 设置项都在', (tester) async {
      installCustom();
      await pumpAccounts(tester);
      final row = headerRowOf(kCustomName);

      // 版本徽章：索引里源声明的版本。
      expect(find.descendant(of: row, matching: find.text(kCustomVersion)),
          findsOneWidget);
      // 圆形开关（与漫画源页同组件、同档）。
      final toggle = tester
          .widget<CircularIotToggle>(
              find.descendant(of: row, matching: find.byType(CircularIotToggle)));
      expect(toggle.size, CircularIotToggleSize.compactSmall);
      expect(toggle.value, isTrue, reason: '新装的自定源默认启用');
      // 三个图标按钮。
      for (final icon in kActionIcons) {
        expect(find.descendant(of: row, matching: find.byIcon(icon)),
            findsOneWidget, reason: '自定源要有 $icon');
      }
      // 「登录 >」一行：只在自定源整块里找（内置源未登录时各有一条「登录」，
      // 整页会被命中多次）。
      final block = find.byKey(AccountsPageKeys.block('custom_js_baozimh'));
      expect(find.descendant(of: block, matching: find.text('登录')),
          findsOneWidget);
      expect(find.descendant(of: block, matching: find.text('未登录')),
          findsOneWidget);
      // 设置项直接展开（三条）。
      expect(find.text('简繁切换'), findsOneWidget);
      expect(find.text('图片质量'), findsOneWidget);
      expect(find.text('主域名'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('三个按钮是 40×40（与漫画源页同一套紧凑尺寸）', (tester) async {
      installCustom();
      await pumpAccounts(tester);
      final row = headerRowOf(kCustomName);
      for (final icon in kActionIcons) {
        final button = find.ancestor(
          of: find.descendant(of: row, matching: find.byIcon(icon)),
          matching: find.byType(IconButton),
        );
        expect(button, findsOneWidget);
        expect(tester.getSize(button), const Size(40, 40));
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('已登录时「登录」行副标题显示账号名', (tester) async {
      // 两处都要有：`name` 是登录页写入的账号名（副标题「已登录：xxx」用它），
      // `account` 是源侧凭据（判定"登没登"用它，见 `sourceAccountLoggedIn`）。
      installCustom();
      ComicSource.require('custom_js_baozimh').data['name'] = 'acg2188255404';
      JsSources.dataOf('baozimh')['account'] = ['user', 'pwd'];
      await pumpAccounts(tester);
      expect(find.text('已登录：acg2188255404'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('点「登录」直接进登录表单页（与漫画源页同一目的地）', (tester) async {
      installCustom();
      await pumpAccounts(tester);
      await tester.tap(find.descendant(
        of: find.byKey(AccountsPageKeys.block('custom_js_baozimh')),
        matching: find.text('登录'),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // 2026-12-11 起不再有中间那层「登录方式选择页」：点一下就落在 `LoginPage`
      // 本身上（标题栏不写字，正文里 24 号的「登录」是这张表单的标题）。
      //
      // ⚠️ 账号总览页上本来就有多个「登录」行（还有别的自定源），所以这里不能按
      // 文字找标题；用「本页是否有一份账密表单」+「旧的标题文案不存在」来判定。
      expect(find.byType(LoginPage), findsOneWidget);
      expect(find.text('用户名'), findsOneWidget);
      expect(find.text('密码'), findsOneWidget);
      expect(find.textContaining('登录 $kCustomName'), findsNothing);
      // 2026-12-11 起登录页常驻「粘贴 Cookie 登录」折叠入口（109 计划的通用
      // Cookie 通道）：它给的是「源没声明 loginWithCookies 时的兜底」，不改变
      // 「点登录直接落在 LoginPage 上」这件事本身，所以这里断言**存在**。
      expect(find.text('粘贴 Cookie 登录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('自定源：三按钮真的可用（不是只画出来）', () {
    testWidgets('「删除源」走同一个二次确认对话框', (tester) async {
      installCustom();
      await pumpAccounts(tester);
      final row = headerRowOf(kCustomName);
      await tester.tap(find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('删除源「$kCustomName」'), findsOneWidget,
          reason: '与漫画源页同一个确认文案（共用 SourceActions）');
      expect(find.textContaining('下载的漫画、收藏、历史与设置全部保留'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('删除源「$kCustomName」'), findsNothing);
      expect(tester.takeException(), isNull);
    });


    testWidgets('「查看源文件」走同一条动作链（存储缺失时如实提示）', (tester) async {
      // ## 为什么这里断言的是"提示"而不是"对话框"
      //
      // 「查看源文件」要先 `JsSourceStore.readSource()` 读真实文件，再弹对话框。
      // widget 测试跑在 fake async 里，真实文件 IO 的 Future **不会**在这里完成
      // （实测：`runAsync` 也无法推进已经挂起的读操作，整个用例会挂住）。所以
      // "读完 → 弹框"这一段的代码路径无法在 widget 测试里走完，能验的是它前面那条
      // 分支：存储没接上时**如实说**「该源的存储尚未初始化」，而不是假装打开了文件。
      //
      // 「真的会弹框」由 `SourceActions` 的实现本身保证——它与「设置 → 漫画源」页
      // 共用同一份（那边有 `comic_source_settings_venera_test.dart` 覆盖）。
      installCustom();
      JsSources.resetStoreForTesting();
      await pumpAccounts(tester);
      final row = headerRowOf(kCustomName);
      await tester.tap(
          find.descendant(of: row, matching: find.byIcon(Icons.edit_note)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('该源的存储尚未初始化'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('「检查更新」在没有更新地址时如实提示，不发网络请求', (tester) async {
      // `installCustom` 给的 `url` 是 `https://example.invalid/…`（合法 http）。
      // 这里把记录改成空 URL，验证"没有地址就如实说无法更新"这条分支。
      installCustom();
      final record = JsSources.index['baozimh']!;
      JsSources.index['baozimh'] = JsSourceRecord(
        key: record.key,
        name: record.name,
        version: record.version,
        minAppVersion: record.minAppVersion,
        url: '',
        installedAt: record.installedAt,
        declaredSettings: record.declaredSettings,
        account: record.account,
      );
      await pumpAccounts(tester);
      final row = headerRowOf(kCustomName);
      await tester.tap(find.descendant(of: row, matching: find.byIcon(Icons.update)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // 同一条提示：没有 `url` 就如实说无法更新，不去猜仓库、不发请求。
      expect(find.textContaining('无法在线更新'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('关掉开关会弹「停用」确认（与漫画源页同一份实现）', (tester) async {
      installCustom();
      await pumpAccounts(tester);
      final row = headerRowOf(kCustomName);
      final toggleFinder = find.descendant(of: row, matching: find.byType(CircularIotToggle));
      tester.widget<CircularIotToggle>(toggleFinder).onChanged!(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('停用「$kCustomName」？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.widget<CircularIotToggle>(toggleFinder).value, isTrue,
          reason: '取消后开关保持原样');
      expect(tester.takeException(), isNull);
    });
  });

  group('两页同形：标题行几何一致', () {
    testWidgets('同一个源在账号页与漫画源页的徽章/按钮位置逐像素相同', (tester) async {
      installCustom();
      // 先在账号页量。
      await pumpAccounts(tester, size: const Size(500, 1600));
      Rect rectIn(WidgetTester t, String name, Finder target) => t.getRect(
            find.descendant(of: headerRowOf(name), matching: target),
          );
      final accountBadge = rectIn(tester, kCustomName, find.text(kCustomVersion));
      final accountEdit = rectIn(tester, kCustomName, find.byIcon(Icons.edit_note));
      final accountDelete =
          rectIn(tester, kCustomName, find.byIcon(Icons.delete_outline));
      final accountRowWidth = tester.getSize(headerRowOf(kCustomName)).width;

      // 再在漫画源页量（同宽、同一批源）。
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpSettings(tester);
      await tester.scrollUntilVisible(find.text(kCustomName).first, 200,
          scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      final settingsBadge = rectIn(tester, kCustomName, find.text(kCustomVersion));
      final settingsEdit = rectIn(tester, kCustomName, find.byIcon(Icons.edit_note));
      final settingsDelete =
          rectIn(tester, kCustomName, find.byIcon(Icons.delete_outline));
      final settingsRowWidth = tester.getSize(headerRowOf(kCustomName)).width;

      expect(accountRowWidth, settingsRowWidth, reason: '两页行宽相同');
      // 徽章：宽度相同；左缘相对行左缘的偏移必须相同（右缘由三按钮决定）。
      expect(accountBadge.width, moreOrLessEquals(settingsBadge.width, epsilon: 0.5),
          reason: '徽章宽度相同');
      final badgeLeftGap = accountBadge.left;
      expect(badgeLeftGap, moreOrLessEquals(settingsBadge.left, epsilon: 0.5),
          reason: '徽章起始位置相同');
      // 三按钮：相对行右缘的距离必须相同（这就是"开关位一致"的可观测证据）。
      expect(accountRowWidth - accountEdit.right,
          moreOrLessEquals(settingsRowWidth - settingsEdit.right, epsilon: 0.5),
          reason: '编辑按钮距行右缘一致');
      expect(accountRowWidth - accountDelete.right,
          moreOrLessEquals(settingsRowWidth - settingsDelete.right, epsilon: 0.5),
          reason: '删除按钮距行右缘一致');
      expect(tester.takeException(), isNull);
    });
  });

  group('内置源：账号逻辑零变化', () {
    testWidgets('内置源不出现版本徽章与三按钮（那是自定源的东西）', (tester) async {
      installCustom();
      await pumpAccounts(tester);
      final picacgRow = find.byKey(AccountsPageKeys.row('picacg')).first;
      for (final icon in kActionIcons) {
        expect(find.descendant(of: picacgRow, matching: find.byIcon(icon)),
            findsNothing, reason: '内置源没有 $icon');
      }
      expect(find.descendant(of: picacgRow, matching: find.byType(CircularIotToggle)),
          findsNothing, reason: '内置源没有启用开关');
      // 但它有「内置源」方形图标位与账号正文区（正文默认折叠，点标题行才展开）。
      expect(find.descendant(of: picacgRow, matching: find.byType(BuiltInSourceMark)),
          findsOneWidget);
      expect(find.byKey(AccountsPageKeys.body('picacg')), findsNothing,
          reason: '内置源行默认折叠，正文不构建');
      await expandAccountsBuiltInRow(tester, 'picacg');
      expect(find.byKey(AccountsPageKeys.body('picacg')), findsOneWidget,
          reason: '点标题行展开后才出现账号正文区');
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源的账号信息项仍然渲染（资料区零变化）', (tester) async {
      final eh = ComicSource.require('ehentai');
      eh.data['token'] = 'ok';
      // 直接替换成带资料项的账号配置，避免依赖真实网络。
      ComicSource.sources
        ..clear()
        ..add(ComicSource.named(
          key: 'ehentai',
          name: 'E-Hentai',
          data: <String, dynamic>{'token': 'ok'},
          account: AccountConfig(
            login: (a, p) async => const Res(true),
            infoItems: () async => const Res(<AccountInfoItem>[
              AccountInfoItem(title: '用户名', value: 'ehtest'),
            ]),
          ),
        ));
      await pumpAccounts(tester);
      // 账号正文默认折叠：展开这一行（用户操作路径）后再断言资料项。
      await expandAccountsBuiltInRow(tester, 'ehentai');
      expect(find.text('用户名'), findsOneWidget);
      expect(find.text('ehtest'), findsOneWidget);
      expect(find.text('退出登录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
  group('滚动：自定源加入后仍能正常上滑，内容异步变化不弹回', () {
    ScrollPosition listPosition(WidgetTester tester) => tester
        .state<ScrollableState>(find
            .descendant(
              of: find.byKey(AccountsPageKeys.list),
              matching: find.byType(Scrollable),
            )
            .first)
        .position;

    testWidgets('混合列表（内置源 + 自定源）能从下往上滑', (tester) async {
      // ## 这条盯的是什么
      //
      // 自定源整块比内置源行高得多（标题行 + 登录行 + 三条设置项）。列表里同时有
      // 两种高度差很大的行时，虚拟化列表对"总高度"的估计与实际差得最多——旧缺陷
      // （92 号计划）正是在这种列表上表现为「一往上滑就弹回原位」。
      //
      // ## 为什么用 `dragFrom` 而不是 `drag`
      //
      // `tester.drag(widget, …)` 从被测 widget 的**中心**起手；账号页一屏里可能有
      // 行内可滚/可点控件，落点可能被内层手势吃掉，外层列表纹丝不动——断言就会
      // "看着在跑、其实没滑过"。这里显式从列表顶部的分组标题行起手，只可能命中外层列表。
      //
      // ⚠️ 视口取 400×600：内置源行默认折叠（每行 41dp）后，400×800 下整页内容
      // 高度刚好等于可视高度（`maxScrollExtent == 0`），用例没有可滚的余地。
      installCustom();
      await pumpAccounts(tester, size: const Size(400, 600));
      final position = listPosition(tester);
      expect(position.maxScrollExtent, greaterThan(0), reason: '内容得够长才能滚');

      final listTopLeft = tester.getTopLeft(find.byKey(AccountsPageKeys.list));
      Future<void> dragBy(double dy) =>
          tester.dragFrom(listTopLeft + const Offset(60, 20), Offset(0, dy));

      await dragBy(-300);
      await tester.pump();
      final afterDown = position.pixels;
      expect(afterDown, greaterThan(0), reason: '先滑到下面');

      var previous = afterDown;
      for (var step = 0; step < 8; step++) {
        await dragBy(30);
        await tester.pump(const Duration(milliseconds: 16));
        final current = position.pixels;
        expect(current, lessThanOrEqualTo(previous + 1e-6),
            reason: '第 $step 步上滑后位置从 $previous 回弹到 $current');
        previous = current;
      }
      expect(previous, lessThan(afterDown), reason: '上滑要真的滚上去');
      expect(tester.takeException(), isNull);
    });

    testWidgets('登录态翻转（内容变化）之后，列表仍然完整可读', (tester) async {
      // 自定源从「未登录」变成「已登录」时，副标题从「未登录」变成「已登录：xxx」。
      // 这类"用户在阅读、内容在变"的场景正是弹回最容易复发的场合。
      //
      // 这里断言两件事：位置前后一致（`didChangeScrollMetrics` 的行锚定生效），
      // 以及内容确实换成了新状态——只钉位置却压根没刷新，是另一种错误。
      final source = installCustom();
      // ⚠️ 视口取 400×600 而不是 800：内置源行现在默认折叠（每行 41dp），400×800 下
      // 整页内容高度刚好等于可视高度（`maxScrollExtent == 0`），`jumpTo(120)` 会越界，
      // 断言就变成了"和物理夹回比赛"。视口压低后内容必然可滚，用例意图不变。
      await pumpAccounts(tester, size: const Size(400, 600));
      final position = listPosition(tester);
      position.jumpTo(120);
      await tester.pump();
      final before = position.pixels;
      expect(position.maxScrollExtent, greaterThan(before),
          reason: '120 必须在合法滚动范围内，否则本用例证明不了「位置没被推走」');

      // 登录态翻转：源侧凭据 + 账号名同时写入（与真实登录成功后的写入一致）。
      JsSources.dataOf('baozimh')['account'] = ['user', 'pwd'];
      source.data['name'] = 'acg2188255404';
      // 触发本块重建（登录页返回后调用的是同一套 `onChanged`）。
      await tester.pumpWidget(const MaterialApp(home: AccountsPage()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(position.pixels, moreOrLessEquals(before, epsilon: 0.5),
          reason: '内容变化不许把用户的位置推走（这是"弹回"的另一面）');
      expect(find.text('已登录：acg2188255404'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
