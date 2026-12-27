/// 127 号计划 §127.2 G：AI 设置页「JS 自定源」能力开关 + 底部悬浮多选面板。
///
/// 真实 `AiSettingsPage` + 真实 settings 提交（临时数据根；不联网）。覆盖：
/// - 默认 193 关 → 不展开二级项；开启 → `选择 JS 源（已选/可用）`；
/// - 点开面板：`OptionChip`（显示名，在线搜索页同款）、无禁用源、全选/清空/确定；
/// - 确定后 194 排序落盘、二级项计数刷新；
/// - 关掉开关只收起二级项，194 保留；
/// - 无已安装且启用的 JS 源：二级项禁用并说明；
/// - 194 里当前不可用源的旧勾选：不计入计数、面板底部提示、确定后保留、清空可清。
///
/// 说明：页面 initState 的提示词标签初始化/插件读取走真实 IO；夹具把标签族预先
/// 标成已初始化，避免与 194 的保存提交互相干扰。断言不依赖 `pumpAndSettle`
/// （页面里 `LinearProgressIndicator` 在 FakeAsync 下可能一直转）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/components/option_chip.dart';
import 'package:picakeep/foundation/ai/ai_js_sources.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart'
    show aiPromptTagDefaultsMigrationSettingIndex;
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:picakeep/pages/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _switchKey = ValueKey('ai-js-source-switch');
const _pickerKey = ValueKey('ai-js-source-picker');
const _sheetKey = ValueKey('ai-js-source-sheet');
const _selectAllKey = ValueKey('ai-js-source-select-all');
const _clearKey = ValueKey('ai-js-source-clear');
const _confirmKey = ValueKey('ai-js-source-confirm');

ValueKey<(String, String)> _chipKey(String sourceKey) =>
    ValueKey<(String, String)>(('ai-js-source', sourceKey));

const _wnacgKey = 'custom_js_wnacg';
const _alphaKey = 'custom_js_alpha';
const _betaKey = 'custom_js_beta';
const _goneKey = 'custom_js_gone';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> savedSettings;
  late List<ComicSource> savedSources;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_ai_js_source_ui_');
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
  });

  setUp(() async {
    savedSettings = List<String>.of(appdata.settings);
    savedSources = List<ComicSource>.of(ComicSource.sources);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SettingsCommitCoordinator.debugResetAllPathState();

    // 当前布局 + 提示词标签族预置成「已初始化 + 已迁移」：页面 initState 只读不写，
    // 不与本测试对 194 的提交抢同一份 settings 文件。
    appdata.settings = List<String>.of(Appdata.defaultSettingsValues)
      ..[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion
      ..[180] = '[]'
      ..[182] = '1'
      ..[aiPromptTagDefaultsMigrationSettingIndex] = '1'
      // beta 停用：可用 JS 源 = Alpha 源、绅士漫画。
      ..[comicSourceSettingsIndex] = ComicSourceSettings(
        enabled: <String, bool>{_betaKey: false},
      ).encode();
    await File('${App.dataPath}/settings').create(recursive: true);
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(appdata.settings), flush: true);

    ComicSource.sources.addAll(<ComicSource>[
      _source(_wnacgKey, '绅士漫画'),
      _source(_alphaKey, 'Alpha 源'),
      _source(_betaKey, 'Beta 源'),
    ]);
  });

  tearDown(() {
    appdata.settings = savedSettings;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  tearDownAll(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  List<String> readDiskSettings() => (jsonDecode(
          File('${App.dataPath}/settings').readAsStringSync()) as List)
      .cast<String>();

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(child: AiSettingsPage(width: 390)),
      ),
    ));
    // 不 pumpAndSettle：提示词标签初始化在 FakeAsync 下可能一直显示进度条。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> settleSheet(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// 真实 settings 提交走文件 IO；FakeAsync 里推不动，用 runAsync 等落盘。
  Future<void> waitForSelectedJson(
    WidgetTester tester,
    String expected, {
    String? reason,
  }) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (DateTime.now().isBefore(deadline)) {
      if (appdata.settings[aiJsSourceKeysSettingIndex] == expected &&
          readDiskSettings()[aiJsSourceKeysSettingIndex] == expected) {
        // 落盘成功只说明 save 的 Future 快要完成；再给续接（返回设置页 →
        // setState）一点真实事件循环与一帧，让计数重新 build 出来。
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 60)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        return;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    fail('等待 settings[194] == $expected 超时'
        '（live=${appdata.settings[aiJsSourceKeysSettingIndex]}，'
        'disk=${readDiskSettings()[aiJsSourceKeysSettingIndex]}）'
        '${reason == null ? '' : '：$reason'}');
  }

  Future<void> tapSwitch(WidgetTester tester) async {
    final finder = find.byKey(_switchKey);
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump();
  }

  Future<void> openPicker(WidgetTester tester) async {
    final finder = find.byKey(_pickerKey);
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await settleSheet(tester);
    expect(find.byKey(_sheetKey), findsOneWidget);
  }

  testWidgets('默认关：不展开二级项；开启后显示选择 JS 源（0/2）', (tester) async {
    await pumpPage(tester);

    final tile = tester.widget<SwitchListTile>(find.byKey(_switchKey));
    expect(tile.value, isFalse, reason: '193 默认 0');
    expect(find.byKey(_pickerKey), findsNothing,
        reason: '总开关关闭时不展开二级项');

    await tapSwitch(tester);
    expect(tester.widget<SwitchListTile>(find.byKey(_switchKey)).value, isTrue);
    expect(find.byKey(_pickerKey), findsOneWidget);
    expect(find.text('选择 JS 源（0/2）'), findsOneWidget,
        reason: '可用 = Alpha 源 + 绅士漫画；beta 停用；尚未选择');

    // 193 开关本身仍按页面既有 _setSetting 路径写入（不 await）。
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (appdata.settings[aiCapabilityJsSourceSettingIndex] != '1' &&
        DateTime.now().isBefore(deadline)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
    }
    expect(appdata.settings[aiCapabilityJsSourceSettingIndex], '1');
  });

  testWidgets('面板：OptionChip 显示名、多选/全选/清空、确定保存 194 并刷新计数', (tester) async {
    await pumpPage(tester);
    await tapSwitch(tester);
    await openPicker(tester);

    // 候选 = 已安装且启用的 JS 源（显示名即 chip label，不显示 sourceKey）。
    final alphaChip = find.byKey(_chipKey(_alphaKey));
    final wnacgChip = find.byKey(_chipKey(_wnacgKey));
    expect(alphaChip, findsOneWidget);
    expect(wnacgChip, findsOneWidget);
    expect(find.byKey(_chipKey(_betaKey)), findsNothing,
        reason: '已停用的 JS 源不出现在可选项中');
    expect(find.text('Alpha 源'), findsOneWidget);
    expect(find.text('绅士漫画'), findsOneWidget);
    expect(find.byType(OptionChip), findsNWidgets(2),
        reason: '复用在线搜索页的源选择 chip');
    expect(find.text('确定（0）'), findsOneWidget);

    bool selected(String key) =>
        tester.widget<OptionChip>(find.byKey(_chipKey(key))).selected;

    // 多选：点绅士漫画 → 已选 1；再点 Alpha 源 → 2；再点绅士漫画取消 → 1。
    await tester.tap(wnacgChip);
    await tester.pump();
    expect(selected(_wnacgKey), isTrue);
    expect(find.text('确定（1）'), findsOneWidget);

    await tester.tap(alphaChip);
    await tester.pump();
    expect(selected(_alphaKey), isTrue);
    expect(find.text('确定（2）'), findsOneWidget);

    await tester.tap(wnacgChip);
    await tester.pump();
    expect(selected(_wnacgKey), isFalse);
    expect(find.text('确定（1）'), findsOneWidget);

    // 全选 → 两个都勾上；清空 → 都取消、确定（0）仍可提交（= 暂不给 AI 用 JS 源）。
    await tester.tap(find.byKey(_selectAllKey));
    await tester.pump();
    expect(selected(_alphaKey), isTrue);
    expect(selected(_wnacgKey), isTrue);
    expect(find.text('确定（2）'), findsOneWidget);

    await tester.tap(find.byKey(_clearKey));
    await tester.pump();
    expect(selected(_alphaKey), isFalse);
    expect(selected(_wnacgKey), isFalse);
    expect(find.text('确定（0）'), findsOneWidget);

    // 重新勾选两个源并确定 → 写 194（排序后）并关闭面板。
    await tester.tap(alphaChip);
    await tester.tap(wnacgChip);
    await tester.pump();
    await tester.tap(find.byKey(_confirmKey));
    await settleSheet(tester);
    expect(find.byKey(_sheetKey), findsNothing, reason: '确定后面板关闭');

    await waitForSelectedJson(
      tester,
      '["custom_js_alpha","custom_js_wnacg"]',
      reason: '按 key 排序后写 194',
    );
    expect(find.text('选择 JS 源（2/2）'), findsOneWidget,
        reason: '保存成功后 setState 刷新二级项计数');
    expect(loadAiSelectedJsSourceKeys(), <String>[_alphaKey, _wnacgKey]);
  });

  testWidgets('关掉开关只收起二级项：194 的选择保留，重开仍显示已选数', (tester) async {
    appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
    appdata.settings[aiJsSourceKeysSettingIndex] = '["$_wnacgKey"]';
    await pumpPage(tester);
    expect(find.text('选择 JS 源（1/2）'), findsOneWidget);

    await tapSwitch(tester); // 关
    expect(find.byKey(_pickerKey), findsNothing);
    expect(appdata.settings[aiJsSourceKeysSettingIndex], '["$_wnacgKey"]',
        reason: '关掉能力开关不清空 194');

    await tapSwitch(tester); // 再开
    expect(find.text('选择 JS 源（1/2）'), findsOneWidget,
        reason: '选择记录保留，重开后仍算已选 1');
  });

  testWidgets('没有已安装且启用的 JS 源：二级项禁用并说明，点击不弹面板', (tester) async {
    appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
    ComicSource.sources
        .removeWhere((source) => source.key.startsWith('custom_js_'));
    await pumpPage(tester);

    final finder = find.byKey(_pickerKey);
    await tester.ensureVisible(finder);
    await tester.pump();
    final tile = tester.widget<ListTile>(finder);
    expect(tile.enabled, isFalse, reason: '无可用源时二级项禁用');
    expect(find.text('选择 JS 源'), findsOneWidget);
    expect(find.textContaining('还没有已安装且启用的 JS 源'), findsOneWidget);

    await tester.tap(finder, warnIfMissed: false);
    await settleSheet(tester);
    expect(find.byKey(_sheetKey), findsNothing, reason: '禁用行不应弹出空面板');
  });

  testWidgets('不可用源的旧勾选：不计入计数、面板提示保留、确定后保留、清空可清', (tester) async {
    appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
    appdata.settings[aiJsSourceKeysSettingIndex] =
        '["$_wnacgKey","$_goneKey"]';
    await pumpPage(tester);
    expect(find.text('选择 JS 源（1/2）'), findsOneWidget,
        reason: '已选 ∩ 可用 = 绅士漫画 1 个；未安装的 gone 不计入');

    await openPicker(tester);
    expect(find.byKey(_chipKey(_goneKey)), findsNothing);
    expect(find.textContaining('另有 1 个已选源当前不可用（保留记录）'), findsOneWidget);
    expect(find.text('确定（1）'), findsOneWidget);

    // 只多勾 Alpha 源 → 确定：不可用源的旧勾选保留在 194 里（排序后）。
    await tester.tap(find.byKey(_chipKey(_alphaKey)));
    await tester.pump();
    await tester.tap(find.byKey(_confirmKey));
    await settleSheet(tester);
    await waitForSelectedJson(
      tester,
      '["custom_js_alpha","custom_js_gone","custom_js_wnacg"]',
      reason: '旧勾选的源临时不可用时不能丢；新增勾选一并保存',
    );
    expect(find.text('选择 JS 源（2/2）'), findsOneWidget,
        reason: '可用命中数 = alpha + wnacg；gone 仍不计入');

    // 再开 → 清空 → 确定：连不可用的旧记录一起清掉。
    await openPicker(tester);
    await tester.tap(find.byKey(_clearKey));
    await tester.pump();
    expect(find.text('确定（0）'), findsOneWidget);
    expect(find.textContaining('另有'), findsNothing,
        reason: '清空后没有隐藏的旧选择');
    await tester.tap(find.byKey(_confirmKey));
    await settleSheet(tester);
    await waitForSelectedJson(tester, '[]', reason: '清空 = 连隐藏旧记录一起清');
    expect(find.text('选择 JS 源（0/2）'), findsOneWidget);
  });
}

ComicSource _source(String key, String name) =>
    ComicSource.named(key: key, name: name, requiresLogin: false);
