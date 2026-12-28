import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/network/eh_network/eh_main_network.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

import 'accounts_page_test_support.dart';

/// 86 计划 P1：账号页 EH 标题行的表里站切换控件。
///
/// 与 `accounts_page_test.dart` 的 harness 相比，本文件额外补：
/// - sqlite 原生库 override（`EhNetwork().cookieJar` 需要 windows/sqlite3.dll）；
/// - `SharedPreferences.setMockInitialValues({})`；
/// - `ComicSource.init()`（`App.init` 不注册内置源）；
/// - `tearDownAll` 释放 `EhNetwork().cookieJar`。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  open.overrideFor(
      OperatingSystem.windows,
      () =>
          DynamicLibrary.open('${Directory.current.path}/windows/sqlite3.dll'));
  final originalPaths = PathProviderPlatform.instance;
  late Directory root;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('picakeep_86_accounts_');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${root.path}/data');
    await ComicSource.init();
  });

  tearDownAll(() async {
    EhNetwork().cookieJar.dispose();
    PathProviderPlatform.instance = originalPaths;
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言。
    }
  });

  setUp(() async {
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata.settings[20] = '0';
    // 账号页只列 isListed 的源；内置 R18 源默认隐藏，测试显式打开。
    // 必须写盘：全新安装时协调器的权威是默认数组（R18 关闭），若只改 live，
    // 首次 ComicSourcePreferences.save 会把 221 规范化为关闭并发布回 live，
    // EH 行随后从账号页消失。
    final sourceSettings = ComicSourceSettings.fromSettings(appdata.settings)
      ..r18SourcesVisible = true;
    sourceSettings.writeTo(appdata.settings);
    final settingsFile = File('${App.dataPath}/settings');
    await settingsFile.parent.create(recursive: true);
    await settingsFile.writeAsString(jsonEncode(appdata.settings), flush: true);
    for (final source in ComicSource.sources) {
      source.data.remove('token');
      source.data.remove('name');
    }
  });

  tearDown(() {
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  Future<void> pumpFrames(WidgetTester tester, {int count = 10}) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> pumpAccountsPage(
    WidgetTester tester, {
    Size size = const Size(500, 1200),
    double textScale = 1.0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(textScale),
          ),
          child: const AccountsPage(),
        ),
      ),
    );
    await pumpFrames(tester);
  }

  AnimatedSegmentedControl<String> siteControl(WidgetTester tester) =>
      tester.widget<AnimatedSegmentedControl<String>>(
          find.byType(AnimatedSegmentedControl<String>));

  testWidgets('EH 行出现切换控件且尺寸 96x32', (tester) async {
    ComicSource.require('ehentai').data['token'] = 'ok';
    await pumpAccountsPage(tester);
    final finder = find.byType(AnimatedSegmentedControl<String>);
    expect(finder, findsOneWidget);
    expect(tester.getSize(finder), const Size(96, 32));
    expect(siteControl(tester).selected, '0');
    expect(tester.takeException(), isNull);
  });

  testWidgets('非 EH 源不出现', (tester) async {
    ComicSource.require('nhentai').data['token'] = 'ok';
    await pumpAccountsPage(tester);
    expect(find.text('Nhentai'), findsOneWidget);
    expect(find.byType(AnimatedSegmentedControl<String>), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('未登录不出现', (tester) async {
    await pumpAccountsPage(tester);
    expect(find.text('E-Hentai'), findsOneWidget);
    expect(find.byType(AnimatedSegmentedControl<String>), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换写入并落盘', (tester) async {
    ComicSource.require('ehentai').data['token'] = 'ok';
    await pumpAccountsPage(tester);
    final control = siteControl(tester);
    await tester.runAsync(() async {
      // onChanged 静态类型是 void Function(String)?，as dynamic 才能 await 真实 Future。
      await (control.onChanged as dynamic)('1');
    });
    await pumpFrames(tester);
    expect(appdata.settings[20], '1');
    final saved = await tester
        .runAsync(() => File('${App.dataPath}/settings').readAsString());
    expect((jsonDecode(saved!) as List)[20], '1');
    expect(Uri.parse(EhNetwork().ehBaseUrl).host, 'exhentai.org');
    expect(siteControl(tester).selected, '1');
    expect(tester.takeException(), isNull);
  });

  testWidgets('切换后 cookies 区同步', (tester) async {
    ComicSource.require('ehentai').data['token'] = 'ok';
    final jar = EhNetwork().cookieJar;
    jar.saveFromResponse(
        Uri.parse('https://e-hentai.org/'), [Cookie('igneous', 'aaa')..path = '/']);
    jar.saveFromResponse(
        Uri.parse('https://exhentai.org/'), [Cookie('igneous', 'bbb')..path = '/']);
    await pumpAccountsPage(tester);

    // 账号正文默认折叠（2026-12-14 起）：先点标题行展开，cookies 区才在树里。
    await expandAccountsBuiltInRow(tester, 'ehentai');

    await tester.tap(find.text('cookies'));
    await tester.pump();
    expect(find.text('aaa'), findsOneWidget);

    final control = siteControl(tester);
    await tester.runAsync(() async {
      await (control.onChanged as dynamic)('1');
    });
    // 不重建页面：_changeSite 成功后会调 _requestInfo()，同页触发
    // FutureBuilder 重新加载；等真实异步完成后 pump 观察 cookies 区刷新。
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
    }
    // _requestInfo 重建 EhCookieManagementView 后其内部 _expanded 归位为折叠，
    // 再展开一次（外层的内置源行保持展开，不受影响）。
    await tester.tap(find.text('cookies'));
    await tester.pump();
    expect(find.text('bbb'), findsOneWidget);
    expect(find.text('aaa'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点表里站切换不会连带展开内置源行（手势冲突）', (tester) async {
    // ## 这条盯的是什么
    //
    // 标题行整行现在是展开 / 折叠的 `InkWell`，里面还嵌着 EH 的表里站切换。
    // 两个手势识别器在同一个竞技场里：内层（切换控件）必须胜出——点切换只切站，
    // 不能顺带把这一行展开。
    //
    // ## 为什么用「切换控件变禁用」当作内层赢了的证据
    //
    // 点击会让 `_changeSite` 把 `_savingSite` 置 true（控件随即禁用、等待落盘）。
    // 而落盘是真实文件 IO，在 widget 测试的 fake async 里不会自己完成——所以这里
    // 不去等 `selected` 翻转（那是 `切换写入并落盘` 用例直接 await `onChanged`
    // 负责的），只断言"这一下确实进了内层、没被外层整行点击吃掉"。
    ComicSource.require('ehentai').data['token'] = 'ok';
    await pumpAccountsPage(tester);

    expect(find.byKey(AccountsPageKeys.body('ehentai')), findsNothing,
        reason: '默认折叠');
    expect(siteControl(tester).onChanged, isNotNull);

    // 点「里站」这一档：走的是真实手势路径（不是直接调 onChanged）。
    await tester.tap(find.text('里站'));
    await tester.pump();
    expect(siteControl(tester).onChanged, isNull,
        reason: '内层手势必须收到这一下：_changeSite 已把 _savingSite 置忙并禁用控件');
    expect(find.byKey(AccountsPageKeys.body('ehentai')), findsNothing,
        reason: '切站不能连带展开这一行（外层 InkWell 不能赢下这次 tap）');

    // 反过来：点标题行右侧空白处应当展开（否则整行可点就是失效的）。
    final titleRect =
        tester.getRect(find.byKey(AccountsPageKeys.title('ehentai')));
    await tester.tapAt(
        Offset(titleRect.right - 12, titleRect.center.dy));
    await pumpFrames(tester, count: 6);
    expect(find.byKey(AccountsPageKeys.body('ehentai')), findsOneWidget,
        reason: '空白处点击应展开');
    expect(tester.takeException(), isNull);
  });

  testWidgets('320dp + textScaler 1.25 与 2.0 无溢出', (tester) async {
    ComicSource.require('ehentai').data['token'] = 'ok';
    for (final scale in [1.25, 2.0]) {
      await pumpAccountsPage(
        tester,
        size: const Size(320, 640),
        textScale: scale,
      );
      final finder = find.byType(AnimatedSegmentedControl<String>);
      expect(finder, findsOneWidget);
      expect(tester.getSize(finder), const Size(96, 32));
      expect(tester.takeException(), isNull,
          reason: 'textScaler=$scale 不应有 overflow exception');
      if (scale == 1.25) {
        // badge 不套 Flexible 时应保持单行。
        expect(tester.getSize(find.text('已登录')).height, lessThan(22));
      }
      // 2026-12-14：标题行整行可点展开，新增的展开箭头不能把标题行挤爆；
      // 展开后的正文（自然高度）同样不许溢出。
      await expandAccountsBuiltInRow(tester, 'ehentai');
      expect(tester.takeException(), isNull,
          reason: 'textScaler=$scale 展开正文后也不应有 overflow exception');
    }
  });

  testWidgets('保存失败提示', (tester) async {
    ComicSource.require('ehentai').data['token'] = 'ok';
    await pumpAccountsPage(tester);
    SettingsCommitCoordinator.debugResetAllPathState();
    addTearDown(SettingsCommitCoordinator.debugResetAllPathState);
    appdata.settings[20] = '0';
    appdata.settingsCommit.blockForLayoutMigration(
      SettingsCommitException('测试：布局阻断', retryable: false),
    );
    final control = siteControl(tester);
    await tester.runAsync(() async {
      await (control.onChanged as dynamic)('1');
    });
    await pumpFrames(tester);
    expect(appdata.settings[20], '0');
    expect(find.text('站点设置保存失败，请重试'), findsOneWidget);
    expect(siteControl(tester).selected, '0', reason: '保存失败后控件必须显示回原档位');
    expect(tester.takeException(), isNull);
  });
}
