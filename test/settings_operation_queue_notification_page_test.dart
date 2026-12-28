/// 57 计划 D 组验收：设置 → 外观 →「操作队列通知」子页的真实渲染断言。
///
/// 覆盖：
/// 1. 「外观」页有入口「操作队列通知」；
/// 2. 点开后子页四个控件齐全（显示计数行 / 显示单条文案 / 完成停留时长 / 通知位置偏移）；
/// 3. 打开开关会写进扩展槽 227/228（出厂默认关）；
/// 4. 入口文案与实际页面标题一致（用户 2026-12-04 定名「操作队列通知」）。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

/// 设置页渲染需要 `App.dataPath`；与 `settings_section_divider_test.dart` 同一套最小 mock。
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

Widget _settingsPage() {
  return MaterialApp(
    home: MediaQuery(
      data: const MediaQueryData(size: Size(360, 800)),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 360,
            // 2 = 「外观」分类（categories 顺序见 settings_page.dart）。
            child: SettingsPage(
              initialPage: 2,
              packageInfoLoader: _packageInfo,
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  late PathProviderPlatform savedPaths;
  late List<String> savedSettings;

  setUpAll(() async {
    savedPaths = PathProviderPlatform.instance;
    savedSettings = List.of(appdata.settings);
    workspace = await Directory.systemTemp.createTemp('picakeep_oq_settings_');
    PathProviderPlatform.instance = _Paths(workspace);
    await App.init(dataPathOverride: p.join(workspace.path, 'data'));
  });

  tearDownAll(() async {
    appdata.settings
      ..clear()
      ..addAll(savedSettings);
    PathProviderPlatform.instance = savedPaths;
    try {
      await workspace.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() {
    // 每个用例从出厂默认（关/关/2000/0）开始。
    appdata.settings[operationQueueShowCountsSettingIndex] = '0';
    appdata.settings[operationQueueShowSingleTextSettingIndex] = '0';
    appdata.settings[operationQueueCompletedRetentionSettingIndex] = '2000';
    appdata.settings[operationQueueBottomOffsetSettingIndex] = '0';
  });

  testWidgets('外观页入口存在且点开子页四控件齐全', (tester) async {
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();

    final entry = find.text('操作队列通知');
    expect(entry, findsOneWidget, reason: '外观页必须有入口');

    await tester.tap(entry);
    await tester.pumpAndSettle();

    // 子页标题 + 四个控件。
    expect(find.text('操作队列通知'), findsWidgets);
    expect(find.text('显示计数行'), findsOneWidget);
    expect(find.text('显示单条文案'), findsOneWidget);
    expect(find.text('完成停留时长'), findsOneWidget);
    expect(find.text('通知位置偏移'), findsOneWidget);
  });

  testWidgets('打开「显示计数行」与「显示单条文案」写入 227/228', (tester) async {
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();
    await tester.tap(find.text('操作队列通知'));
    await tester.pumpAndSettle();

    final page = find.byType(OperationQueueNotificationSettingsPage);
    expect(page, findsOneWidget);
    final switches = find.descendant(of: page, matching: find.byType(Switch));
    expect(switches, findsNWidgets(2));

    await tester.tap(switches.at(0));
    await tester.pumpAndSettle();
    expect(appdata.settings[operationQueueShowCountsSettingIndex], '1',
        reason: '第一个开关 = 显示计数行（槽 227）');

    await tester.tap(switches.at(1));
    await tester.pumpAndSettle();
    expect(appdata.settings[operationQueueShowSingleTextSettingIndex], '1',
        reason: '第二个开关 = 显示单条文案（槽 228）');
  });
}
