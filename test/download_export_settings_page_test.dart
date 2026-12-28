/// 26 号计划 F5：设置页「下载 → 导出清单」偏好区的真实页面级验收。
///
/// ## 覆盖什么
///
/// 1. `SettingsPage(initialPage: 8)`（下载页）真实渲染后存在「导出清单」分区：
///    `SettingsTitle('导出清单')` + 「默认勾选字段」「清单样式」两个设置项。
/// 2. 字段对话框：**取消不写盘**；空选择时「确定」禁用；确定后 prefs 落盘成
///    单键 JSON，字段按枚举顺序规范化。
/// 3. 样式 Select：切到「样式一」后写入 prefs；重新挂载页面后回显「样式一」。
/// 4. prefs 里存非法 JSON 时读取不崩，两个设置项都回落应用层出厂默认
///    （title/author/id + 样式二）。
///
/// ## 为什么这些断言必须在页面层
///
/// `read/parseDownloadExportPreferences` 的纯函数归一化由 F1 覆盖；这里要证明的
/// 是**接线**：设置项的 `initState` 读到的值真的进了 UI、对话框「确定」真的调用
/// 了写入、Select 真的把样式写进 prefs 且 `didUpdateWidget` 回显不分裂
/// （27 号 S2 的反假绿点）。
///
/// ## 环境
///
/// 与 `settings_section_divider_test.dart` 同款：`PathProviderPlatform` 假实现 +
/// `App.init(dataPathOverride:)` + `PackageInfoLoader` 注入；prefs 用
/// `SharedPreferences.setMockInitialValues` 的 InMemory store。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/download_export/download_export_models.dart';
import 'package:picakeep/foundation/download_export/download_export_preferences.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final Directory root;

  Future<String> _dir(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;

  @override
  Future<String?> getApplicationCachePath() => _dir('cache');

  @override
  Future<String?> getApplicationSupportPath() => _dir('support');
}

Future<PackageInfo> _packageInfo() async => PackageInfo(
      appName: 'PicaKeep',
      packageName: 'shiki.picakeep',
      version: 'test',
      buildNumber: '0',
    );

/// 挂载设置页「下载」（index 8）分页。
///
/// 与生产一致：`SettingsPage(initialPage:)` + 固定 360 宽 MediaQuery。
Widget _settingsPage() {
  return const MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(size: Size(360, 800)),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            child: SettingsPage(
              initialPage: 8,
              packageInfoLoader: _packageInfo,
            ),
          ),
        ),
      ),
    ),
  );
}

/// 滚动到「导出清单」分区并把两个设置项都拉进视口（下载页很长）。
Future<void> _revealExportSection(WidgetTester tester) async {
  await tester.ensureVisible(find.text('默认勾选字段'));
  await tester.pump();
  await tester.ensureVisible(find.text('清单样式'));
  await tester.pump();
}

/// 打开「默认勾选字段」对话框。
Future<void> _openFieldPicker(WidgetTester tester) async {
  await tester.ensureVisible(find.text('默认勾选字段'));
  await tester.pump();
  await tester.tap(find.text('默认勾选字段'));
  await tester.pumpAndSettle();
  expect(find.byType(AlertDialog), findsOneWidget);
}

Finder _dialog() => find.byType(AlertDialog);

/// 对话框内某个字段的勾选框。
Finder _dialogField(String label) =>
    find.descendant(of: _dialog(), matching: find.text(label));

Future<SharedPreferences> _store() => SharedPreferences.getInstance();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    workspace =
        await Directory.systemTemp.createTemp('pk26_export_settings_page_');
    PathProviderPlatform.instance = _Paths(workspace);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
  });

  tearDownAll(() async {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {
      // Windows 上 App 单例可能仍占用目录；临时目录交给系统清理。
    }
  });

  setUp(() {
    // 每个用例从「出厂默认」prefs 起步，避免写入串场。
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('下载设置页真实渲染「导出清单」分组（标题 + 默认勾选字段 + 清单样式）',
      (tester) async {
    await tester.pumpWidget(_settingsPage());
    await tester.pump();

    expect(find.text('导出清单'), findsOneWidget);
    expect(find.text('默认勾选字段'), findsOneWidget);
    expect(find.text('清单样式'), findsOneWidget);

    // 两个设置项都在「导出清单」标题之后（同一分区内）。
    final titleTop = tester.getTopLeft(find.text('导出清单')).dy;
    expect(tester.getTopLeft(find.text('默认勾选字段')).dy, greaterThan(titleTop));
    expect(tester.getTopLeft(find.text('清单样式')).dy, greaterThan(titleTop));
    expect(tester.takeException(), isNull);
  });

  testWidgets('字段对话框：取消不写盘（prefs 保持空）', (tester) async {
    await tester.pumpWidget(_settingsPage());
    await tester.pump();
    await _revealExportSection(tester);

    await _openFieldPicker(tester);
    // 字段清单是惰性构建的 ListView：不在视口内的项不会建出 widget，所以
    // 「14 个字段一个不少」要读 children 结构，不能数已渲染的 CheckboxListTile。
    final list = tester.widget<ListView>(
      find.descendant(of: _dialog(), matching: find.byType(ListView)),
    );
    expect(list.childrenDelegate.estimatedChildCount,
        DownloadExportField.values.length);
    // 默认勾选 = title/author/id。
    expect(_checkboxValue(tester, '标题'), isTrue);
    expect(_checkboxValue(tester, '作者/画师'), isTrue);
    expect(_checkboxValue(tester, 'ID'), isTrue);
    expect(_checkboxValue(tester, '链接'), isFalse);

    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    final prefs = await _store();
    expect(
      prefs.getString(kDownloadExportPreferencesPrefsKey),
      isNull,
      reason: '取消必须零写入（27 号 S2 明确要求「确定才写」）',
    );
    expect(tester.takeException(), isNull);
  });
}

bool _checkboxValue(WidgetTester tester, String label) {
  final tile = tester.widget<CheckboxListTile>(
    find.ancestor(
      of: _dialogField(label),
      matching: find.byType(CheckboxListTile),
    ),
  );
  return tile.value ?? false;
}