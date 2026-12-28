/// 052 · 设置页「浏览 → 在线浏览」组里的「点击历史记录时」三档接线测试。
///
/// 验：入口位于「浏览」页（不是 APP 页独立分组）、三档文案/索引正确、
/// 切档落库、**说明文字跟随当前选中档位变化**；三档行为由
/// `history_open_mode_test.dart`（纯决策）与
/// `history_open_mode_workflow_test.dart`（点击工作流）覆盖。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/components/select.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/pages/settings/settings_page.dart';

void main() {
  Future<void> pumpExplore(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Builder(
              builder: (context) => buildExploreSettings(360, context),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> pumpApp(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Builder(
              builder: (context) => buildAppSettings(360, context),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('浏览页在线浏览组出现「点击历史记录时」，绑定新布局 140（旧 178）三档且说明随档位变化',
      (tester) async {
    addTearDown(() {
      appdata.settings[historyOpenModeSettingIndex] = historyOpenModeDetailFirst;
    });
    appdata.settings[historyOpenModeSettingIndex] = historyOpenModeDetailFirst;

    await pumpExplore(tester);

    const entryKey = ValueKey('history-open-mode-setting');
    final entry = find.byKey(entryKey);
    // 浏览页很长，入口在折叠线以下；不先滚动到可见，tap 会 "not hit testable"。
    await tester.ensureVisible(entry);
    await tester.pump();

    expect(find.text('在线浏览'), findsOneWidget);
    expect(find.text('点击历史记录时'), findsOneWidget);
    // 旧的 APP 页独立「历史记录」分组标题已删除，不应再出现。
    expect(find.text('历史记录'), findsNothing);
    expect(
      tester.getTopLeft(find.text('点击历史记录时')).dy,
      greaterThan(tester.getTopLeft(find.text('在线浏览')).dy),
      reason: '设置项必须落在「在线浏览」组内（标题之后）',
    );

    final setting = tester.widget<SelectSetting>(entry);
    expect(setting.settingsIndex, historyOpenModeSettingIndex);
    expect(setting.settingsIndex, 140);
    expect(setting.values.length, 3);
    expect(setting.titles.length, 3);
    expect(setting.values,
        [historyOpenModeDetailFirst, historyOpenModeDirectRead, historyOpenModeAsk]);
    expect(setting.titles, ['详情页优先', '直接阅读', '每次询问']);
    // 默认档说明只描述「详情页优先」，不是三档混在一句里。
    expect(setting.subTitle, contains('先进详情页'));

    // 逐档切换：选中值落库 + 说明文字切换成该档专属描述。
    for (final (label, value, snippet) in [
      ('直接阅读', historyOpenModeDirectRead, '直接打开阅读器'),
      ('每次询问', historyOpenModeAsk, '先弹菜单'),
      ('详情页优先', historyOpenModeDetailFirst, '先进详情页'),
    ]) {
      final select = find.descendant(of: entry, matching: find.byType(Select));
      await tester.tap(select);
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();

      expect(appdata.settings[historyOpenModeSettingIndex], value,
          reason: '选中「$label」后必须落库');
      final updated = tester.widget<SelectSetting>(entry);
      expect(updated.subTitle, contains(snippet),
          reason: '选中「$label」后说明必须切换成该档描述');
    }

    // 旧 APP 页不再保留该独立分组：切到 APP 页再验一次。
    await pumpApp(tester);
    expect(find.text('点击历史记录时'), findsNothing);
    expect(find.text('历史记录'), findsNothing);
  });
}
