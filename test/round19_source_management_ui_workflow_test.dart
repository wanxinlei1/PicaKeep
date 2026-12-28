// 源管理 UI 的生产级工作流：真实 `App.init` + `SettingsPage(initialPage: 7)`，
// 验证「停用源」这条链路的写入、持久化与重启回读。
//
// ## 2026-12-09 对齐 venera 后改了什么
//
// 标题行从 `ExpansionTile` + 展开区里的「启用此源」`SwitchListTile` 变成
// 「名字 + 版本徽章 + 圆形开关 + 编辑/更新/删除」的一行，点名字才展开内容。
// 因此本文件里：
//
// - 「启用此源」开关 → 标题行上的 `CircularIotToggle`（iOS 圆形开关；用
//   `_headerRowElement` 定位，避免和「默认搜索源」下拉框里的同名项混淆）；
//   原先这里找的是 Material `Switch`，2026-12-09 换成圆形开关后一直找不到，
//   本文件随之对齐（只改测试侧的定位方式，不改断言意图）；
// - 停用确认框的标题从 `停用 Picacg` 变成 `停用「Picacg」？`，确认按钮从「确认」
//   变成「确定」，并多了一个「不再提示停用确认」勾选框；
// - 内置源的「账号管理」等设置项仍在展开区里，所以其它断言不变。

import 'dart:convert';
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

/// 等生产写盘完成：`_perform` 期间页面顶部有一条 `LinearProgressIndicator`。
Future<void> _saved(WidgetTester tester) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 15)));
    await tester.pump(const Duration(milliseconds: 30));
    if (find.byType(LinearProgressIndicator).evaluate().isEmpty) {
      await tester.pumpAndSettle();
      return;
    }
  }
  fail('Production source preference write did not finish');
}

/// 某个源**标题行**的 element：从所有"含该名字的 `ListTile`"里挑出**子树中含
/// `CircularIotToggle`** 的那个。
///
/// 为什么不能只按"名字"定位：同一个源名还会出现在「默认搜索源」下拉框里，而那一行
/// 也是 `ListTile`。标题行的可靠特征是**它里面有一个启用开关**
/// （`CircularIotToggle`）——这个特征在宽屏（开关在 trailing）与窄屏（开关被降到
/// subtitle 工具栏）下都成立。
Element _headerRowElement(WidgetTester tester, String name) {
  final tiles =
      find.ancestor(of: find.text(name), matching: find.byType(ListTile));
  for (final element in tiles.evaluate()) {
    final rowFinder =
        find.byElementPredicate((candidate) => candidate == element);
    if (find
        .descendant(of: rowFinder, matching: find.byType(CircularIotToggle))
        .evaluate()
        .isNotEmpty) {
      return element;
    }
  }
  throw StateError('找不到「$name」的标题行（子树里没有启用开关）');
}

/// 标题行上的启用开关。
Finder _headerSwitch(WidgetTester tester, String name) => find.descendant(
    of: find.byElementPredicate(
        (candidate) => candidate == _headerRowElement(tester, name)),
    matching: find.byType(CircularIotToggle));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
    directory = await Directory.systemTemp.createTemp('source_manager_ui_');
    PathProviderPlatform.instance = _Paths(directory.path);
    await App.init(dataPathOverride: '${directory.path}/data');
    await ComicSource.init();
  });
  tearDownAll(() async {
    await directory.delete(recursive: true);
  });
  setUp(() {
    appdata.settings = Appdata().settings;
    // 40 计划：本文件验的是 Picacg/E-Hentai/JM/Nhentai 的源管理 UI 工作流；
    // R18 默认关闭会隐藏这四个源，需要显式开启四源可见。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    // 清掉「不再提示」：下面的用例要真的看到确认框。
    if (confirmPreferenceIndex < appdata.settings.length) {
      appdata.settings[confirmPreferenceIndex] = '';
    }
    for (final source in ComicSource.sources) {
      source.data.clear();
    }
  });

  for (final size in [
    const Size(360, 780),
    const Size(640, 360),
    const Size(1280, 800)
  ]) {
    for (final brightness in Brightness.values) {
      for (final scale in [1.0, 2.0]) {
        testWidgets(
            'source manager persistence/confirmation $size $brightness $scale',
            (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          Widget app() => MaterialApp(
              theme: ThemeData(brightness: brightness),
              builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context)
                      .copyWith(textScaler: TextScaler.linear(scale)),
                  child: child!),
              home: SettingsPage(
                  initialPage: 7,
                  packageInfoLoader: () async => PackageInfo(
                      appName: 'Fixture',
                      packageName: 'fixture',
                      version: '1',
                      buildNumber: '1')));
          await tester.pumpWidget(app());
          await tester.pumpAndSettle();
          expect(find.byType(ComicSourcesSettings), findsOneWidget);
          expect(find.text('默认搜索源'), findsOneWidget);
          final pica = ComicSource.require('picacg');
          pica.data['retained-preference'] = 'neutral';
          final generation = pica.onlineGeneration;

          // ── 第一次停用：先取消 ──────────────────────────────────────
          //
          // ⚠️ 先滚动到 `Picacg` 这个**文本**再取标题行：`find.text('Picacg')`
          // 只命中已经布局过的 widget，`SettingsPage` 的内容是懒构建的列表，没滚
          // 到的源根本还不存在——直接对"标题行里的 Switch"求 Finder 会抛
          // `Bad state: No element`。
          await tester.ensureVisible(find.text('Picacg').last);
          await tester.pumpAndSettle();
          final enabled = _headerSwitch(tester, 'Picacg');
          await tester.ensureVisible(enabled);
          await tester.pumpAndSettle();
          expect(enabled.hitTestable(), findsOneWidget);
          // 开关的点击区域不小于 48（Material 的最小可点尺寸，`padded` 生效）。
          expect(tester.getSize(enabled).height, greaterThanOrEqualTo(48));
          await tester.runAsync(() async {
            await tester.tap(enabled);
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('停用「Picacg」？'), findsOneWidget);
          expect(find.text('不再提示停用确认'), findsOneWidget);
          await tester.runAsync(() async {
            await tester.tap(find.text('取消').last);
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          await tester.pumpAndSettle();
          expect(pica.isEnabled, isTrue);
          expect(pica.onlineGeneration, generation);

          // ── 第二次停用：确认 ────────────────────────────────────────
          await tester.runAsync(() async {
            await tester.tap(enabled);
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          await tester.pump(const Duration(milliseconds: 350));
          await tester.runAsync(() async {
            await tester.tap(find.text('确定').last);
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          await tester.pump();
          await _saved(tester);
          expect(pica.isEnabled, isFalse);
          expect(pica.data['retained-preference'], 'neutral');
          expect(pica.onlineGeneration, greaterThan(generation));
          final saved = await tester.runAsync(() async =>
              (jsonDecode(await File('${App.dataPath}/settings').readAsString())
                      as List)
                  .cast<String>());
          expect(ComicSourceSettings.fromSettings(saved!).isEnabled('picacg'),
              isFalse);
          expect(
              (await SharedPreferences.getInstance()).getStringList('settings'),
              saved);

          // ── 重启后回读：开关仍是关的，再打开 ────────────────────────
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpWidget(app());
          await tester.pumpAndSettle();
          await tester.ensureVisible(find.text('Picacg').last);
          await tester.pumpAndSettle();
          final restored = _headerSwitch(tester, 'Picacg');
          await tester.ensureVisible(restored);
          await tester.pumpAndSettle();
          expect(restored.hitTestable(), findsOneWidget);
          expect(tester.widget<CircularIotToggle>(restored).value, isFalse);
          // 启用不需要确认，直接生效。
          await tester.runAsync(() async {
            await tester.tap(restored);
            await Future<void>.delayed(const Duration(milliseconds: 30));
          });
          await _saved(tester);
          expect(pica.isEnabled, isTrue);
          expect(pica.data['retained-preference'], 'neutral');

          // ── 每个内置源的展开区都必须可达 ────────────────────────────
          for (final name in ['E-Hentai', '禁漫', 'Nhentai', 'Pixiv', 'Komiic']) {
            await tester.ensureVisible(find.text(name).last);
            await tester.pumpAndSettle();
            expect(find.text(name).last.hitTestable(), findsOneWidget);
            // 点名字 = 展开该源的设置项（改动前是 ExpansionTile 的同一行为）。
            await tester.tap(find.text(name).last);
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
          }
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }
    }
  }
}
