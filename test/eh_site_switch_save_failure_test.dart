import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/animated_segmented_control.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/pages/online_comic/eh_login_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';

/// 86 计划 P1：登录页表里站切换的保存失败路径。
///
/// 布局阻断下 `ComicSourcePreferences.save` 会抛永久 `SettingsCommitException`，
/// 页面必须提示失败并保持 `settings[20]` 原值（不得乐观写入）。
class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationCachePath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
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
    root = await Directory.systemTemp.createTemp('picakeep_86_save_failure_');
    PathProviderPlatform.instance = _Paths(root.path);
    SharedPreferences.setMockInitialValues({});
    await App.init(dataPathOverride: '${root.path}/data');
  });
  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    try {
      await root.delete(recursive: true);
    } catch (_) {
      // 临时目录清理失败不影响断言。
    }
  });

  testWidgets('站点保存失败时提示且不改写 settings[20]', (tester) async {
    SettingsCommitCoordinator.debugResetAllPathState();
    addTearDown(SettingsCommitCoordinator.debugResetAllPathState);
    appdata.settings[20] = '0';
    appdata.settingsCommit.blockForLayoutMigration(
      SettingsCommitException('测试：布局阻断', retryable: false),
    );
    await tester.pumpWidget(const MaterialApp(home: EhLoginPage()));
    final control = tester.widget<AnimatedSegmentedControl<String>>(
      find.byType(AnimatedSegmentedControl<String>),
    );
    await tester.runAsync(() async {
      // 同 A 组：onChanged 静态类型是 void Function(String)?，需 as dynamic 才能 await。
      await (control.onChanged as dynamic)('1');
    });
    await tester.pumpAndSettle();
    expect(appdata.settings[20], '0');
    expect(find.text('站点设置保存失败，请重试'), findsOneWidget);
    expect(
      tester.widget<AnimatedSegmentedControl<String>>(
        find.byType(AnimatedSegmentedControl<String>),
      ).selected,
      '0',
      reason: '保存失败后控件必须显示回原档位',
    );
    expect(tester.takeException(), isNull);
  });
}
