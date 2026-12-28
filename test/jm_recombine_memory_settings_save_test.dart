// 056 · 设置页「JM 图片重组内存上限」：选 256 先确认，确认后保存并重进保留。
//
// 单独一个文件：同文件内先出现过失败保存时，ComicSourcePreferences 的静态
// 保存链会在上一个 testWidgets 的 fake-async zone 里完成，后续保存在同一
// isolate 内会一直等待。拆文件 = 独立 isolate，避免测试脚手架互相污染。
library;

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  final paths = PathProviderPlatform.instance;
  final originalPreferences = SharedPreferencesStorePlatform.instance;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('jm_recombine_mem_save_');
    PathProviderPlatform.instance = _Paths(directory.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${directory.path}/app');
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = paths;
    SharedPreferencesStorePlatform.instance = originalPreferences;
    await directory.delete(recursive: true);
  });
  setUp(() async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues({});
    SettingsCommitCoordinator.debugResetAllPathState();
    final settingsFile = File('${App.dataPath}/settings');
    if (await settingsFile.exists()) await settingsFile.delete();
    appdata = Appdata();
    // 18 计划：live 的版本章必须与当前布局一致；否则设置页保存把 226 的空串写
    // 回盘（「227 + 空章」阻断态），紧接着的 readData 会失败并读到默认值。
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    // 「禁漫 (jm) 网络」分组只在 JM 源可见时渲染（R18 源默认隐藏）。
    final sources = ComicSourceSettings.fromSettings(appdata.settings)
      ..r18SourcesVisible = true;
    sources.writeTo(appdata.settings);
  });

  File settingsFile() => File('${App.dataPath}/settings');

  Future<List<String>> readDiskSettings() async =>
      (jsonDecode(await settingsFile().readAsString()) as List).cast<String>();

  Widget settingsApp() => MaterialApp(
      home: Scaffold(
          body: SettingsPage(
              initialPage: 8,
              packageInfoLoader: () async => PackageInfo(
                  appName: 'Fixture',
                  packageName: 'fixture',
                  version: '1',
                  buildNumber: '1'))));

  Future<void> pumpUntil(WidgetTester tester, bool Function() ready,
      {String? reason}) async {
    for (var i = 0; i < 200 && !ready(); i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(ready(), isTrue, reason: reason);
  }

  JmRecombineMemoryLimit current() =>
      readJmRecombineMemoryLimit(appdata.settings);

  /// 找到设置页自己的**纵向**滚动容器。
  ///
  /// 为什么不能 `find.byType(Scrollable).first`：页面里还有横向滚动（页签条、
  /// 分区切换），按顺序取第一个会拖错方向，表现为「一直滚但永远找不到目标」。
  Finder verticalScrollable() {
    final candidates = find
        .descendant(
            of: find.byType(SettingsPage), matching: find.byType(Scrollable))
        .evaluate()
        .where((element) =>
            (element.widget as Scrollable).axisDirection == AxisDirection.down)
        .toList();
    expect(candidates, isNotEmpty, reason: '设置页应有纵向滚动容器');
    return find.byWidget(candidates.first.widget);
  }

  /// 滚动设置页主体直到目标 tile 出现。
  ///
  /// 用 `ListView` 左上角往里一点作为拖拽起点：设置页整块都被各种 `ListTile`
  /// 覆盖，从中心点拖会命中某个 tile，测试框架会报「offset 未命中目标 widget」。
  Future<void> scrollToTile(WidgetTester tester, Finder tile) async {
    final list = find.byType(ListView).first;
    final from = tester.getTopLeft(list) + const Offset(120, 40);
    for (var attempt = 0; attempt < 60 && tile.evaluate().isEmpty; attempt++) {
      await tester.dragFrom(from, const Offset(0, -300));
      await tester.pumpAndSettle();
    }
    expect(tile, findsOneWidget, reason: '滚动后应能构建出目标 tile');
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
  }

  Future<void> openDialog(WidgetTester tester) async {
    final tile = find.byKey(const ValueKey('jm-recombine-memory'));
    await scrollToTile(tester, tile);
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }

  testWidgets('选 256 先弹确认；取消不改值，确认后保存并重进保留', (tester) async {
    await tester.pumpWidget(settingsApp());
    await tester.pumpAndSettle();
    await openDialog(tester);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('256 MiB')));
    await tester.pumpAndSettle();
    final confirm = find.byType(AlertDialog);
    expect(
        find.descendant(of: confirm, matching: find.textContaining('256 MiB')),
        findsWidgets);
    await tester.tap(find.descendant(of: confirm, matching: find.text('取消')));
    await tester.pumpAndSettle();
    expect(current(), JmRecombineMemoryLimit.mib128);
    expect(find.byKey(const ValueKey('jm-recombine-memory')), findsOneWidget);

    await openDialog(tester);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('256 MiB')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('确认调高')));
    await tester.pump();
    await pumpUntil(tester, () => current() == JmRecombineMemoryLimit.mib256,
        reason: '确认后必须写入 256');
    final disk = await tester.runAsync(readDiskSettings);
    expect(disk![jmRecombineMemorySettingIndex], '256');
    expect(
        (await SharedPreferences.getInstance())
            .getStringList('settings')![jmRecombineMemorySettingIndex],
        '256');

    // 保存已落盘，live 也必须是新档位（设置页展示直接读 live）。
    //
    // 不在 widget 测试里再 `Appdata().readData()`：`tester.runAsync` 包一次
    // 完整冷读会与页面挂起的定时器互相等待而超时；纯 Dart 环境下同样的
    // 「save → 新 Appdata → readData」流程正常（见 jm_recombine_memory_settings_test.dart）。
    // 持久化本身由上面 `disk` / prefs 两条断言钉住。
    expect(current(), JmRecombineMemoryLimit.mib256);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
