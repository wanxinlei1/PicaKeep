// 006 · 我页历史记录多选 —— 覆盖两层契约：
//  1. `HistoryManager.removeMany` 的落库语义（**遍历 databases 两库**、
//     一次通知、不误删未选中项）；
//  2. `HistoryPage` 的多选态状态机（长按进多选 → 点选增减 → 关闭退出 →
//     批量删除确认框文案 → 删除后列表确实少掉这些条目）。
//
// 说明（计划 006「风险或注意事项」第 1 条）：`HistoryManager` 走 sqlite
// 初始化，本文件用 `HistoryManager.withDatabasesForTesting` +
// `sqlite3.openInMemory()` 把它换成内存库，因此**能真跑完整工作流**，
// 不必退回「只验多选态状态机、不碰 db」的降级交付。
//
// 未覆盖（如实记录）：
//  - 安卓系统返回键通路：本文件只能验到 `PopScope` 注册出的
//    `ModalRoute.popDisposition == doNotPop`（也就是 HistoryPage 这一层
//    确实拦得住）。「安卓根 navigator 上的 `_NaviPopScope` 会不会先把返回键
//    吃掉、根本不走到这一层」是**真机行为**，未实测。
//  - 真机「杀掉应用重开后记录不再出现」：这里用「直接读回 db 的
//    `select target`」等价验证落库，未跑真机冷启动。

import 'dart:ffi';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/components/comic_tile.dart';
import 'package:picakeep/foundation/history.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/trash.dart';
import 'package:picakeep/pages/history_page.dart';

const _insertSql = 'INSERT INTO history VALUES(?,?,?,?,?,?,?,?,?,?)';

/// 列序与 `History.fromRow` 一致：
/// target, title, subtitle, cover, time, type, ep, page, readEpisode, max_page
void _seed(Database db, String target, {int time = 1, int type = 2}) {
  db.execute(_insertSql, [
    target,
    '标题$target',
    '作者',
    '',
    time,
    type,
    1,
    5,
    '',
    10,
  ]);
}

List<String> _targets(Database db) =>
    (db.select('select target from history;').map((r) => r['target'] as String))
        .toList()
      ..sort();

Finder _tiles() => find.byWidgetPredicate((w) => w is DownloadedComicTile);

void main() {
  setUpAll(() {
    if (Platform.isWindows) {
      open.overrideFor(
          OperatingSystem.windows,
          () => DynamicLibrary.open(
              '${Directory.current.path}/windows/sqlite3.dll'));
    }
  });

  group('HistoryManager.removeMany', () {
    late Database primary;
    late Database secondary;
    late HistoryManager manager;
    late HistoryManager? savedCache;

    setUp(() {
      primary = sqlite3.openInMemory();
      secondary = sqlite3.openInMemory();
      manager =
          HistoryManager.withDatabasesForTesting(primary, secondary: secondary);
      savedCache = HistoryManager.cache;
      HistoryManager.cache = manager;
      appdata.settings[50] = 'zh';
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    });

    tearDown(() {
      HistoryManager.cache = savedCache;
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    });

    test('删除主库条目，未选中项保持不动', () {
      for (final t in ['a', 'b', 'c']) {
        _seed(primary, t);
      }
      manager.removeMany(['a', 'c']);
      expect(_targets(primary), ['b']);
    });

    test('同时遍历副库 —— 只删主库会让副库记录复活', () {
      _seed(primary, 'kept');
      _seed(primary, 'both');
      _seed(secondary, 'both');
      _seed(secondary, 'only-secondary');
      // 先确认这条记录在两库里都存在，否则本测试没验证到「两库」。
      expect(_targets(primary), ['both', 'kept']);
      expect(_targets(secondary), ['both', 'only-secondary']);

      manager.removeMany(['both']);

      expect(_targets(primary), ['kept']);
      expect(_targets(secondary), ['only-secondary']);
    });

    test('空集合与空白 target 不触发任何删除', () {
      _seed(primary, 'a');
      manager.removeMany(const <String>[]);
      manager.removeMany(['', '   ']);
      expect(_targets(primary), ['a']);
    });

    test('重复 target 去重后仍只删一次（幂等）', () {
      _seed(primary, 'a');
      manager.removeMany(['a', 'a', ' a ']);
      expect(_targets(primary), isEmpty);
    });

    test('删除不触碰同库其它已知遗留形态（候选展开由调用方负责）', () {
      // 记录这条契约：`removeMany` 只删传进来的字符串，**不**自己展开候选。
      // 候选展开在 `HistoryPage._removeSelected()` 里用
      // `History.candidateDownloadIds()` 完成。
      _seed(primary, 'jm123');
      _seed(primary, '123');
      manager.removeMany(['jm123']);
      expect(_targets(primary), ['123']);
    });
  });

  group('HistoryPage 多选态', () {
    late Database primary;
    late Database secondary;
    late HistoryManager manager;
    late HistoryManager? savedCache;

    setUp(() {
      primary = sqlite3.openInMemory();
      secondary = sqlite3.openInMemory();
      manager =
          HistoryManager.withDatabasesForTesting(primary, secondary: secondary);
      savedCache = HistoryManager.cache;
      HistoryManager.cache = manager;
      SharedPreferences.setMockInitialValues({});
      appdata.settings[50] = 'zh';
      appdata.settings[72] = '0';
      appdata.settings[73] = '0';
      // 「删除行为」默认是「移入回收站」（`normalizeDeleteBehavior` 对空值
      // 返回 `trash`）。历史记录只是引用、不占磁盘文件，走「直接删除」这句
      // 文案更贴切，也便于断言确认按钮；显式固定成 permanent。
      appdata.settings[deleteBehaviorSettingIndex] = deleteBehaviorPermanent;
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    });

    tearDown(() {
      HistoryManager.cache = savedCache;
      setManagedDataSourceMode(managedDataSourceModeCurrentOnly);
    });

    Future<void> pumpPage(WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: HistoryPage()));
      // `_loadHistoryItems()` 里有 await（`manager.init()` 之前那一层），
      // 多 pump 几帧让它落地。
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    testWidgets('长按进入多选，出现选择条；「清除」「搜索」被隐藏', (tester) async {
      _seed(primary, 'jm001', time: 2);
      _seed(primary, 'jm002', time: 1);
      await pumpPage(tester);

      expect(_tiles(), findsNWidgets(2));
      expect(find.textContaining('已选择'), findsNothing);
      expect(find.byIcon(Icons.search), findsOneWidget);

      await tester.longPress(_tiles().first);
      await tester.pump(const Duration(milliseconds: 200));

      // 选择条出现，计数为 1（长按那条已选中）。
      expect(find.text('已选择 1 个项目'), findsOneWidget);
      // 多选态下「清除」与「搜索」被隐藏，防止误触「清除全部」。
      expect(find.byIcon(Icons.search), findsNothing);
      // AppBar 的「清除全部」图标是 Icons.delete_forever（实心）；
      // 选择条上的删除是 Icons.delete_forever_outlined（描边）。
      expect(find.byIcon(Icons.delete_forever), findsNothing);
      expect(find.byIcon(Icons.delete_forever_outlined), findsOneWidget);
      // leading 换成关闭按钮。
      expect(find.byIcon(Icons.close), findsOneWidget);
    });

    testWidgets('点其它卡片增减计数，再点一次取消选中', (tester) async {
      _seed(primary, 'jm001', time: 2);
      _seed(primary, 'jm002', time: 1);
      await pumpPage(tester);

      await tester.longPress(_tiles().first);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选择 1 个项目'), findsOneWidget);

      await tester.tap(_tiles().at(1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选择 2 个项目'), findsOneWidget);

      // 再点一次 → 取消选中。
      await tester.tap(_tiles().at(1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选择 1 个项目'), findsOneWidget);
    });

    testWidgets('多选态下长按 = 切换选中（不再弹单条删除框）', (tester) async {
      _seed(primary, 'jm001', time: 2);
      _seed(primary, 'jm002', time: 1);
      await pumpPage(tester);

      await tester.longPress(_tiles().first);
      await tester.pump(const Duration(milliseconds: 200));
      // 进入多选的那一刻**不**弹确认框。
      expect(find.text('要删除这条历史记录吗'), findsNothing);

      await tester.longPress(_tiles().at(1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选择 2 个项目'), findsOneWidget);
      expect(find.text('要删除这条历史记录吗'), findsNothing);
    });

    testWidgets('点关闭退出多选，选择条消失、搜索按钮回来', (tester) async {
      _seed(primary, 'jm001');
      await pumpPage(tester);

      await tester.longPress(_tiles().first);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('已选择'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.textContaining('已选择'), findsNothing);
      expect(find.byIcon(Icons.close), findsNothing);
      expect(find.byIcon(Icons.search), findsOneWidget);
    });

    testWidgets('批量删除：确认框文案含「已选择的 N 个历史记录」，确认后真落库',
        (tester) async {
      _seed(primary, 'jm001', time: 3);
      _seed(primary, 'jm002', time: 2);
      _seed(primary, 'jm003', time: 1);
      await pumpPage(tester);
      expect(_tiles(), findsNWidgets(3));

      await tester.longPress(_tiles().first);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(_tiles().at(1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('已选择 2 个项目'), findsOneWidget);

      await tester.tap(find.byIcon(Icons.delete_forever_outlined));
      await tester.pumpAndSettle();

      // 文案来自 `buildDeleteActionTexts(itemLabel: '历史记录', count: 2)`。
      // 默认删除行为是「直接删除」，所以走永久删除那句、按钮是「直接删除」。
      expect(find.textContaining('已选择的 2 个历史记录'), findsOneWidget);
      expect(find.text('直接删除'), findsOneWidget);

      await tester.tap(find.text('直接删除'));
      await tester.pumpAndSettle();

      // 列表确实少掉这两条（只剩 jm003），且退出多选。
      expect(_tiles(), findsNWidgets(1));
      expect(find.text('标题jm003'), findsOneWidget);
      expect(find.text('标题jm001'), findsNothing);
      expect(find.text('标题jm002'), findsNothing);
      expect(find.textContaining('已选择'), findsNothing);

      // **真的落库**：直接读 db 复核。
      expect(_targets(primary), ['jm003']);
    });

    testWidgets('批量删除同时清副库的同名记录', (tester) async {
      _seed(primary, 'jm001', time: 2);
      _seed(secondary, 'jm001', time: 2);
      _seed(primary, 'jm009', time: 1);
      await pumpPage(tester);

      await tester.longPress(_tiles().first);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byIcon(Icons.delete_forever_outlined));
      await tester.pumpAndSettle();
      await tester.tap(find.text('直接删除'));
      await tester.pumpAndSettle();

      expect(_targets(primary), ['jm009']);
      expect(_targets(secondary), isEmpty);
    });

    testWidgets('多选态拦住返回：popDisposition 变 doNotPop，退出后恢复', (tester) async {
      _seed(primary, 'jm001');
      await pumpPage(tester);

      BuildContext historyContext() => tester.element(find.byType(HistoryPage));
      // 本测试里 HistoryPage 是 `MaterialApp.home`，即栈底路由，
      // `super.popDisposition` 因此返回 `bubble`（不是 `pop`）。
      // 真正要验的是「多选态把它压成 doNotPop」，所以这里只记录基线。
      final baseline = ModalRoute.of(historyContext())!.popDisposition;
      expect(baseline, isNot(RoutePopDisposition.doNotPop));

      await tester.longPress(_tiles().first);
      await tester.pump(const Duration(milliseconds: 200));

      // `ModalRoute.popDisposition` 遍历 `_popEntries`，任一
      // `canPopNotifier == false` 即返回 doNotPop —— 也就是本页的
      // `PopScope(canPop: !_selecting)` 确实把返回拦在了这一层。
      expect(ModalRoute.of(historyContext())!.popDisposition,
          RoutePopDisposition.doNotPop);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pump(const Duration(milliseconds: 200));
      expect(ModalRoute.of(historyContext())!.popDisposition, baseline);
    });
  });
}
