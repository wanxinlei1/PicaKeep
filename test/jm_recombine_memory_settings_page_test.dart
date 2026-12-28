// 056 · 设置页「JM 图片重组内存上限」：三档可见、取消不改值、保存失败回滚。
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

class _FailSettingsStore extends InMemorySharedPreferencesStore {
  _FailSettingsStore() : super.empty();
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      key == 'flutter.settings'
          ? false
          : await super.setValue(valueType, key, value);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  final paths = PathProviderPlatform.instance;
  final originalPreferences = SharedPreferencesStorePlatform.instance;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('jm_recombine_mem_ui_');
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
    final settingsFile = File('${App.dataPath}/settings');
    if (await settingsFile.exists()) await settingsFile.delete();
    appdata = Appdata();
    // 「禁漫 (jm) 网络」分组只在 JM 源可见时渲染（R18 源默认隐藏）。
    // 不开启它，本文件要测的那条 tile 根本不会出现在树上。
    final sources = ComicSourceSettings.fromSettings(appdata.settings)
      ..r18SourcesVisible = true;
    sources.writeTo(appdata.settings);
  });

  File settingsFile() => File('${App.dataPath}/settings');

  Future<List<String>?> readDiskOrNull() async {
    if (!await settingsFile().exists()) return null;
    final decoded = jsonDecode(await settingsFile().readAsString()) as List;
    return decoded.cast<String>();
  }

  Future<List<String>?> readPrefsOrNull() async =>
      (await SharedPreferences.getInstance()).getStringList('settings');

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

  /// 滚动设置页主体直到目标 tile 出现。
  ///
  /// 为什么不能直接 `ensureVisible`：设置页是 `ListView.builder`，目标离视口
  /// 太远时**根本没有构建**，`ensureVisible` 会先抛 `Bad state: No element`。
  /// 为什么自己算手势起点：`ListView` 的整块区域被各路 tile 覆盖，按"中心点拖"
  /// 会拖到别的可点控件上；取列表左上角往里一点（页标题下方的留白处）最稳。
  Future<void> scrollToTile(WidgetTester tester, Finder tile) async {
    final list = find.byType(ListView).first;
    final from = tester.getTopLeft(list) + const Offset(120, 40);
    for (var attempt = 0; attempt < 60 && tile.evaluate().isEmpty; attempt++) {
      await tester.dragFrom(from, const Offset(0, -300));
      await tester.pumpAndSettle();
    }
    expect(tile, findsOneWidget, reason: '滚动后应能构建出 JM 重组内存上限 tile');
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
  }

  Future<void> openDialog(WidgetTester tester) async {
    final tile = find.byKey(const ValueKey('jm-recombine-memory'));
    await scrollToTile(tester, tile);
    expect(
        find.descendant(
            of: tile, matching: find.textContaining('JM 图片重组内存上限')),
        findsOneWidget);
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }

  // NOTE: keep this test first. A failed save leaves ComicSourcePreferences'
  // static save tail completed in this test's fake-async zone; any later save
  // in the same file would wait forever. Success-path saving lives in
  // jm_recombine_memory_settings_save_test.dart (separate isolate).
  testWidgets('保存失败回滚并提示，仍使用原档位', (tester) async {
    await tester.pumpWidget(settingsApp());
    await tester.pumpAndSettle();
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = _FailSettingsStore();
    await openDialog(tester);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('192 MiB')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('确认调高')));
    await tester.pump();
    await pumpUntil(
        tester, () => find.textContaining('保存失败').evaluate().isNotEmpty,
        reason: '保存失败必须提示');
    expect(current(), JmRecombineMemoryLimit.mib128, reason: '失败后设置内存值必须回滚');
    expect(find.textContaining('保存失败，仍使用原上限'), findsOneWidget);
    final disk = await tester.runAsync(readDiskOrNull);
    expect(disk![jmRecombineMemorySettingIndex], '128',
        reason: '失败回滚后盘上 179 不能是 192');
    final prefs = await tester.runAsync(readPrefsOrNull);
    expect(prefs?[jmRecombineMemorySettingIndex] ?? '128', '128',
        reason: '失败回滚后 prefs 里 179 不能是 192');
    expect(tester.takeException(), isNull);
  });

  testWidgets('三档可见、默认选中 128，取消确认不改值也不写盘', (tester) async {
    await tester.pumpWidget(settingsApp());
    await tester.pumpAndSettle();
    final tile = find.byKey(const ValueKey('jm-recombine-memory'));
    await scrollToTile(tester, tile);
    // 只断言这条 tile 自己的副标题：同分组新增的「内存预算」tile 也含
    // 「256 MiB」等字样，整页 `textContaining` 会误判。
    final subtitle = tester.widget<ListTile>(tile).subtitle as Text;
    expect(subtitle.data, contains('128 MiB'));
    expect(subtitle.data, contains('（默认）'));
    expect(subtitle.data, contains('不影响 64 MiB 输入 / 128 MiB 输出硬上限'));

    await openDialog(tester);
    final dialog = find.byType(AlertDialog);
    expect(dialog, findsOneWidget);
    expect(find.descendant(of: dialog, matching: find.text('128 MiB（默认）')),
        findsOneWidget);
    for (final label in ['192 MiB', '256 MiB']) {
      expect(find.descendant(of: dialog, matching: find.text(label)),
          findsOneWidget);
    }
    expect(find.descendant(of: dialog, matching: find.byIcon(Icons.check)),
        findsOneWidget);

    await tester
        .tap(find.descendant(of: dialog, matching: find.text('128 MiB（默认）')));
    await tester.pumpAndSettle();
    expect(current(), JmRecombineMemoryLimit.mib128);
    expect(await tester.runAsync(() => settingsFile().exists()), isFalse,
        reason: '打开/取消弹窗不得写设置');
    final prefs = await tester.runAsync(readPrefsOrNull);
    expect(prefs, isNull, reason: '取消/选择当前档不得写 prefs');
    expect(tester.takeException(), isNull);
  });
}
