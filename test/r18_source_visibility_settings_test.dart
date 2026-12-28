/// 40 号计划 §6.4 / §7.2.3：设置 → 浏览 → 其它最底部的「R18（18+）内置源」行。
///
/// 覆盖：行位置、开启前同意门（30 秒 + 勾选）、跳过/取消不写盘、确认写 221、
/// 关闭不弹提示直接写 false。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_preferences.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => '$root/support';

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';
}

Future<PackageInfo> _packageInfo() async => PackageInfo(
      appName: 'PicaKeep',
      packageName: 'shiki.picakeep',
      version: 'test',
      buildNumber: '0',
    );

const _settingKey = ValueKey('r18-source-visibility-setting');
const _switchKey = ValueKey('r18-source-visibility-switch');
const _confirmKey = ValueKey('consent-gate-confirm');
const _skipKey = ValueKey('consent-gate-skip');
const _ackKey = ValueKey('consent-gate-ack');
const _countdownKey = ValueKey('consent-gate-countdown');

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
              initialPage: 0,
              packageInfoLoader: _packageInfo,
            ),
          ),
        ),
      ),
    ),
  );
}

/// 等待异步 `ComicSourcePreferences.saveConfig` 把 live settings 发布出来。
///
/// settings 提交走真实文件 IO（fake clock 推不动 dart:io 的 Future），因此用
/// `runAsync` 给 IO 真实时间窗口；最多等 5 秒，避免偶发慢盘把测试拖死。
Future<void> _waitForR18(
  WidgetTester tester,
  bool expected, {
  String? reason,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    if (ComicSourceSettings.fromSettings(appdata.settings).r18SourcesVisible ==
        expected) {
      return;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  fail(
    '等待 settings[221].r18SourcesVisible == $expected 超时'
    '${reason == null ? '' : '（$reason）'}',
  );
}

/// 打开对话框并跑完进入动画（不推进倒计时）。
Future<void> _openGate(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(_switchKey));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(_switchKey));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(find.byType(AlertDialog), findsOneWidget);
  expect(find.text('开启 R18（18+）内置源'), findsOneWidget);
}

Future<void> _closeRoute(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

/// 等待 `_R18SourceVisibilitySetting._save` 完成后的 setState 重建，
/// 让 Switch 的显示值跟上已发布的 settings[221]。
Future<void> _waitForSwitch(WidgetTester tester, bool expected) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (DateTime.now().isBefore(deadline)) {
    await tester.pump();
    if (tester.widget<Switch>(find.byKey(_switchKey)).value == expected) return;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  fail('等待 R18 开关显示值 == $expected 超时');
}

String _rawSlot221() => appdata.settings.length > comicSourceSettingsIndex
    ? appdata.settings[comicSourceSettingsIndex]
    : '';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory workspace;
  final PathProviderPlatform originalPaths = PathProviderPlatform.instance;

  setUpAll(() async {
    workspace = await Directory.systemTemp.createTemp('picakeep_r18_settings_');
    PathProviderPlatform.instance = _Paths(workspace.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await App.init(dataPathOverride: '${workspace.path}/data');
  });

  tearDownAll(() async {
    PathProviderPlatform.instance = originalPaths;
    if (await workspace.exists()) await workspace.delete(recursive: true);
  });

  setUp(() async {
    SharedPreferences.resetStatic();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SettingsCommitCoordinator.debugResetAllPathState();
    final settingsFile = File('${App.dataPath}/settings');
    if (await settingsFile.exists()) await settingsFile.delete();
    appdata = Appdata();
    appdata.settings[kSettingsLayoutVersionSlot] =
        kCurrentSettingsLayoutVersion;
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    ComicSourceCheckIn.instance.requestOverride = null;
  });

  tearDown(() {
    ComicSourceCheckIn.instance.requestOverride = null;
  });

  testWidgets('设置行位于「检查剪切板中的链接」之后，默认关闭', (tester) async {
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();

    expect(find.byKey(_settingKey), findsOneWidget);
    expect(find.text('R18（18+）内置源'), findsOneWidget);

    await tester.ensureVisible(find.byKey(_settingKey));
    await tester.pumpAndSettle();

    final r18Top = tester.getTopLeft(find.byKey(_settingKey)).dy;
    final clipboardTop = tester.getTopLeft(find.text('检查剪切板中的链接')).dy;
    expect(
      r18Top,
      greaterThan(clipboardTop),
      reason: 'R18 行必须位于「检查剪切板中的链接」之后（其它分区末尾）',
    );

    final switchWidget = tester.widget<Switch>(find.byKey(_switchKey));
    expect(switchWidget.value, isFalse, reason: '默认关闭');
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击开启弹提示；30 秒内不可确认；跳过/取消保持关闭且不写盘', (tester) async {
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();

    await _openGate(tester);
    expect(find.text('（30s）'), findsOneWidget);
    expect(find.byKey(_countdownKey), findsOneWidget);

    final confirm = tester.widget<FilledButton>(find.byKey(_confirmKey));
    expect(confirm.onPressed, isNull, reason: '30 秒内确认按钮必须禁用');
    final ack = tester.widget<Checkbox>(find.byKey(_ackKey));
    expect(ack.onChanged, isNull, reason: '30 秒内复选框必须禁用');

    // 跳过：不写盘、保持关闭。
    await tester.tap(find.byKey(_skipKey));
    await _closeRoute(tester);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      ComicSourceSettings.fromSettings(appdata.settings).r18SourcesVisible,
      isFalse,
      reason: '跳过必须保持关闭',
    );
    expect(_rawSlot221().contains('"r18SourcesVisible":true'), isFalse,
        reason: '跳过不能写 true');
    expect(tester.widget<Switch>(find.byKey(_switchKey)).value, isFalse);

    // 每次手动开启都要再弹（不是只弹一次）；系统返回取消同样保持关闭。
    await _openGate(tester);
    final handled = await tester.binding.handlePopRoute();
    expect(handled, isTrue);
    await _closeRoute(tester);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      ComicSourceSettings.fromSettings(appdata.settings).r18SourcesVisible,
      isFalse,
      reason: '系统返回取消必须保持关闭',
    );
    expect(tester.widget<Switch>(find.byKey(_switchKey)).value, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('等待 30 秒后勾选并确认：settings[221] 写入 true，开关变开', (tester) async {
    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();
    await _openGate(tester);

    // 30 秒倒计时结束前：即使强行勾选也不能确认（控制器层拒绝）。
    final controllerCheckbox =
        tester.widget<Checkbox>(find.byKey(_ackKey));
    expect(controllerCheckbox.onChanged, isNull);

    await tester.pump(const Duration(seconds: 30));
    expect(find.byKey(_countdownKey), findsNothing);
    expect(tester.widget<Checkbox>(find.byKey(_ackKey)).onChanged, isNotNull);

    await tester.tap(find.byKey(_ackKey));
    await tester.pump();
    expect(
      tester.widget<FilledButton>(find.byKey(_confirmKey)).onPressed,
      isNotNull,
    );

    await tester.tap(find.byKey(_confirmKey));
    await _closeRoute(tester);
    await _waitForR18(tester, true);
    await _waitForSwitch(tester, true);

    expect(_rawSlot221(), contains('"r18SourcesVisible":true'));
    expect(
      ComicSourceSettings.fromSettings(appdata.settings).r18SourcesVisible,
      isTrue,
    );
    expect(tester.widget<Switch>(find.byKey(_switchKey)).value, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('关闭不弹提示，直接写入 false', (tester) async {
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();

    await tester.pumpWidget(_settingsPage());
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(_switchKey));
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(find.byKey(_switchKey)).value, isTrue);

    await tester.tap(find.byKey(_switchKey));
    await tester.pump();
    expect(find.byType(AlertDialog), findsNothing, reason: '关闭不弹提示');
    expect(find.text('开启 R18（18+）内置源'), findsNothing);

    await _waitForR18(tester, false);
    await _waitForSwitch(tester, false);
    expect(_rawSlot221().contains('"r18SourcesVisible":true'), isFalse);
    expect(tester.widget<Switch>(find.byKey(_switchKey)).value, isFalse);
    expect(tester.takeException(), isNull);
  });
}
