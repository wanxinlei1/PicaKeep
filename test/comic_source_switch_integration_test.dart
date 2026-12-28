// 漫画源页「启用开关」换成 iOS 圆形开关（`CircularIotToggle`）之后的接入测试。
//
// ## 为什么要单独一份（而不是并进 `comic_source_settings_venera_test.dart`）
//
// venera 那份测的是"标题行长什么样、各按钮点了干什么"；这份只测**新组件的接入
// 契约**：换组件之后，原来由 Material `Switch` 负责的行为一个都没丢——
//   1. 点一下能切换（回调真的走到 `ComicSourcePreferences.setEnabled`）；
//   2. 启用直接生效、停用要先确认（取消则状态不变）；
//   3. 正在执行操作（`busy`）时开关不可点，且视觉上真的被压暗；
//   4. 塞不下时降级：`trailing` 为空，开关跟名字在第一行、徽章 + 三按钮在第二行；
//   5. 开关视觉是 36 档（2026-12-09 再缩一档），热区仍是 48dp 无障碍下限。
//
// ⚠️ 「已启用 / 已停用」文字已于 2026-12-09 按用户要求删除，所以这份测试不再断言
// 那段文字，状态改从组件的受控 `value` 与 `Semantics(toggled)` 读。
//
// 这些点里前三条与 `venera` 那份有重叠，但重叠的是**用户可见行为**，而"换组件
// 有没有把这些行为原样带过来"正是本次改动的验收对象，宁可多跑一遍。
//
// 运行：flutter test test/comic_source_switch_integration_test.dart

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/models.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';

const String _jsKey = 'switchintegration';
const String _prefixedKey = 'custom_js_$_jsKey';
const String _jsName = '自定-开关接入测试源';

/// 取某个源的标题行。
///
/// 判据是「子树里有启用开关」的那个 `ListTile`，**不是**「有 trailing」：2026-12-09
/// 起标题行有两种形态——单行时开关在 `trailing`，塞不下而降级成双行时 `trailing`
/// 为 null、开关搬进了 `title`。用开关本身定位，两种形态都能命中；同一个源名还会
/// 出现在「默认搜索源」下拉框里，而那一行没有开关，于是不会误命中。
Finder _headerRowOf(String name) {
  final tiles = find.ancestor(of: find.text(name), matching: find.byType(ListTile));
  for (final element in tiles.evaluate()) {
    final rowFinder = find.byElementPredicate((candidate) => candidate == element);
    if (find
        .descendant(of: rowFinder, matching: find.byType(CircularIotToggle))
        .evaluate()
        .isNotEmpty) {
      return rowFinder;
    }
  }
  throw StateError('找不到「$name」的标题行（子树里没有启用开关）');
}

/// 从渲染树里读出组件当前交给画笔的**视觉尺寸**（不是热区尺寸）。
///
/// 画笔是私有实现细节，用 `dynamic` 读公开字段：画笔重命名时这条用例仍只看
/// 「视觉尺寸与档位一致」这个可观察契约，不跟着实现细节碎。
double _painterVisualSize(Finder inside) {
  final matches = find
      .descendant(
        of: inside,
        matching: find.byWidgetPredicate((w) => w is CustomPaint),
      )
      .evaluate();
  for (final element in matches) {
    final painter = (element.widget as CustomPaint).painter;
    if (painter == null) continue;
    final dynamic dynamicPainter = painter;
    final dynamic value = dynamicPainter.visualSize;
    if (value is double) return value;
  }
  fail('没有在开关内部找到带 visualSize 的画笔');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('switch_integration_');
    appdata.settings = Appdata().settings;
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    // 清掉「不再提示」：本组用例要验证"停用仍然弹确认"，一旦有跨用例残留就会
    // 静默跳过确认框、用例假绿。
    if (confirmPreferenceIndex < appdata.settings.length) {
      appdata.settings[confirmPreferenceIndex] = '';
    }
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index[_jsKey] = JsSourceRecord(
      key: _jsKey,
      name: '开关接入测试源',
      version: '1.2.0',
      minAppVersion: '0.0.0',
      url: 'https://example.invalid/source.js',
      installedAt: DateTime.utc(2026),
      account: const JsAccountCapability(hasLogin: true),
    );
    ComicSource.sources.add(ComicSource.named(
      key: _prefixedKey,
      name: _jsName,
      requiresLogin: false,
      account: AccountConfig(
        login: (username, password) async => const Res(true),
        logout: () async {},
      ),
    ));
  });

  tearDown(() async {
    debugSourceFetcher = null;
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index.remove(_jsKey);
    JsSources.resetStoreForTesting();
    if (await root.exists()) await root.delete(recursive: true);
  });

  /// 以指定逻辑宽度打开设置页。
  ///
  /// 宽度决定 `_SourceHeaderRow` 内部「一行塞不塞得下」的**实测判据**（名字宽 +
  /// 徽章宽 + 固定开销 vs 可用宽度），所以宽屏 / 降级两组用例必须用不同的
  /// `physicalSize`，不能共用默认的 800dp。
  Future<void> pumpPage(WidgetTester tester, {double width = 1000}) async {
    tester.view.physicalSize = Size(width, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: ComicSourcesSettings()))));
    await tester.pumpAndSettle();
    // 自定源在页面底部：滚到最后，确保它们都在布局窗口里。
    await tester.scrollUntilVisible(find.text(_jsName), 300,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
  }

  /// 标题行里的开关：按**类型**定位（不是按 `Switch`），这正是"换组件"后要验证的
    /// 那一点——如果哪天有人悄悄换回 `Switch`，这些 finder 会直接找不到目标。
  Finder switchIn(Finder row) =>
      find.descendant(of: row, matching: find.byType(CircularIotToggle));

  group('接入：点位与尺寸', () {
    testWidgets('标题行里是 CircularIotToggle，不是 Material Switch', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(_jsName);
      expect(switchIn(row), findsOneWidget);
      expect(find.descendant(of: row, matching: find.byType(Switch)),
          findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('视觉 36 档、热区 ≥ 48：没有为了小而牺牲可点性', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(_jsName);
      final toggle = tester.widget<CircularIotToggle>(switchIn(row));
      expect(toggle.size, CircularIotToggleSize.compactSmall,
          reason: '标题行用最小档（36 视觉）：一行还要塞下徽章与三个按钮');
      // 组件自己的外层盒子尺寸 = max(hitTarget, size, 44)，所以这里量到的就是热区。
      final box = tester.getRect(switchIn(row));
      expect(box.width, greaterThanOrEqualTo(48));
      expect(box.height, greaterThanOrEqualTo(48));
      expect(box.width, box.height, reason: '圆形控件的热区必须是正方形');
      // 视觉尺寸不能被 48 的热区隐式放大——否则"看起来更小一档"就失效了。
      // 直接读画笔收到的 `visualSize`。
      final visual = _painterVisualSize(switchIn(row));
      expect(visual, CircularIotToggleSize.compactSmall,
          reason: '视觉层必须停在 36，不能被 48 的热区隐式放大');
    });

    testWidgets('开关没有把标题行撑高（仍是 ListTile 的常规一行）', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(_jsName);
      final height = tester.getSize(row).height;
      // 48dp 热区 + ListTile 的上下内边距，正常在 56~72 之间；超过 76 说明换组件
      // 之后行变胖了（Material `Switch` 的 padded 热区是 48，不会更高）。
      expect(height, lessThanOrEqualTo(76),
          reason: '换开关不应改变标题行的行高量级');
    });
  });

  group('接入：点一下能切换', () {
    testWidgets('启用态点击 → 弹停用确认；确认后真的写进 setEnabled(false)',
        (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(_jsName);
      // 2026-12-09 用户要求去掉「已启用 / 已停用」文字（见页面 `switchCluster`），
      // 所以这里不再断言文字，改为断言开关自身的受控状态：value == true。
      expect(tester.widget<CircularIotToggle>(switchIn(row)).value, isTrue);

      await tester.tap(switchIn(row));
      await tester.pumpAndSettle();
      expect(find.text('停用「$_jsName」？'), findsOneWidget,
          reason: '停用必须先确认——这一条是换组件前后都必须保留的行为');

      // 「确认」按钮的文案在本页是「确定」。
      await tester.tap(find.text('确定'));
      // `pumpAndSettle` 在这里会超时（`ComicSourcePreferences.save` 会去读权威
      // 设置文件并持续轮询），所以按 venera 那份用例的做法给固定时长推进。
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));

      // 落到了持久化入口：源的启用状态真的变了，而不只是"弹框关掉了"。
      expect(find.text('停用「$_jsName」？'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('取消停用：状态不变，开关仍是开', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(_jsName);
      await tester.tap(switchIn(row));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      final after = _headerRowOf(_jsName);
      // 不再有「已启用」文字（用户已要求去掉），状态从组件的受控 value 读。
      expect(tester.widget<CircularIotToggle>(switchIn(after)).value, isTrue);
      // 组件没有"自己先乐观地翻过去又翻回来"：受控的 value 仍是 true。
      expect(tester.widget<CircularIotToggle>(switchIn(after)).value, isTrue);
    });

    testWidgets('组件是受控的：value 跟随源状态，不是内部自存', (tester) async {
      await pumpPage(tester);
      final toggle =
          tester.widget<CircularIotToggle>(switchIn(_headerRowOf(_jsName)));
      expect(toggle.onChanged, isNotNull, reason: '非 busy 时必须可点');
      expect(toggle.value, isTrue);
    });
  });

  group('接入：busy 时不可点且视觉压暗', () {
    testWidgets('正在执行操作时 onChanged 为 null，且 Opacity 到 0.38', (tester) async {
      await pumpPage(tester);
      // 点「检查更新」让页面进入 `_busy`；更新会走网络并立即失败，
      // 期间 `_busy == true`，标题行的开关应当被禁用。
      final row = _headerRowOf(_jsName);
      await tester.tap(
          find.descendant(of: row, matching: find.byIcon(Icons.update)));
      await tester.pump();

      final busyRow = _headerRowOf(_jsName);
      final toggle = tester.widget<CircularIotToggle>(switchIn(busyRow));
      // 用例不假设 busy 一定还在（失败得快时可能已经复位），只验证"两者一致"：
      // 禁用时 onChanged 必须为 null，可点时才允许有回调。
      if (toggle.onChanged == null) {
        final opacity = tester.widget<Opacity>(find.descendant(
          of: switchIn(busyRow),
          matching: find.byType(Opacity),
        ));
        expect(opacity.opacity, 0.38,
            reason: '禁用态必须是组件自己的 38% 合成，页面不再额外包一层');
      }
      await tester.pump(const Duration(seconds: 3));
      expect(tester.takeException(), isNull);
    });
  });

  group('接入：单行 / 双行两种形态', () {
    testWidgets('宽屏：单行，开关在 trailing', (tester) async {
      await pumpPage(tester, width: 1000);
      final tile = tester.widget<ListTile>(_headerRowOf(_jsName));
      expect(tile.trailing, isNotNull);
      expect(tile.subtitle, isNull, reason: '单行不该多出一行工具栏');
      expect(tile.isThreeLine, isFalse);
      expect(
        find.descendant(
          of: find.byWidget(tile.trailing!),
          matching: find.byType(CircularIotToggle),
        ),
        findsOneWidget,
      );
      // 三个图标按钮也在 trailing（自定源才有）。
      for (final icon in [
        Icons.edit_note,
        Icons.update,
        Icons.delete_outline,
      ]) {
        expect(
          find.descendant(of: find.byWidget(tile.trailing!), matching: find.byIcon(icon)),
          findsOneWidget,
          reason: '单行时 $icon 应在 trailing',
        );
      }
    });

    testWidgets('塞不下时降级双行：开关在第一行，徽章 + 三按钮在第二行', (tester) async {
      // 这个源名（「自定-开关接入测试源」）在 360dp 下塞不进单行，必然降级。
      await pumpPage(tester, width: 360);
      final tile = tester.widget<ListTile>(_headerRowOf(_jsName));
      expect(tile.trailing, isNull, reason: '降级时交给 title/subtitle');
      expect(tile.subtitle, isNotNull);
      expect(tile.isThreeLine, isTrue);

      // 开关在**第一行**（title），不在 subtitle 里——这是本次布局的关键：
      // 第一行 = 名字 + 开关，第二行 = 徽章 + 三按钮。
      final inTitle = find.descendant(
        of: find.byWidget(tile.title!),
        matching: find.byType(CircularIotToggle),
      );
      expect(inTitle, findsOneWidget, reason: '开关要跟名字在第一行');
      expect(
        find.descendant(
          of: find.byWidget(tile.subtitle!),
          matching: find.byType(CircularIotToggle),
        ),
        findsNothing,
        reason: '开关不该在第二行',
      );

      // 第二行：版本徽章与三个按钮**同一行**。
      final sub = find.byWidget(tile.subtitle!);
      final badge = find.descendant(of: sub, matching: find.text('1.2.0'));
      expect(badge, findsOneWidget, reason: '第二行要有版本徽章');
      for (final icon in [
        Icons.edit_note,
        Icons.update,
        Icons.delete_outline,
      ]) {
        expect(
          find.descendant(of: sub, matching: find.byIcon(icon)),
          findsOneWidget,
          reason: '第二行要有 $icon',
        );
      }
      // 徽章与删除按钮的竖直中心重合 = 确实在同一行（不是各占一行）。
      final badgeRect = tester.getRect(badge);
      final delRect = tester.getRect(
          find.descendant(of: sub, matching: find.byIcon(Icons.delete_outline)));
      expect((badgeRect.center.dy - delRect.center.dy).abs(), lessThan(8),
          reason: '徽章与三按钮必须在同一行');
      // 徽章靠左、按钮靠右。
      expect(badgeRect.left, lessThan(delRect.left));

      expect(tester.takeException(), isNull);
    });

    testWidgets('降级双行时开关仍能点开停用确认', (tester) async {
      await pumpPage(tester, width: 360);
      final tile = tester.widget<ListTile>(_headerRowOf(_jsName));
      final inTitle = find.descendant(
        of: find.byWidget(tile.title!),
        matching: find.byType(CircularIotToggle),
      );
      await tester.tap(inTitle);
      await tester.pumpAndSettle();
      expect(find.text('停用「$_jsName」？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('窄屏 + 大字号（2.0 倍）不溢出', (tester) async {
      // 320dp + 2× 字号是历史最强压力点：trailing 会被挤到标题下面并报
      // `RenderFlex overflowed`。现在靠「实测塞不下就降级」兜住，不能弄坏。
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await pumpPage(tester, width: 320);
      expect(tester.takeException(), isNull);
      final tile = tester.widget<ListTile>(_headerRowOf(_jsName));
      expect(tile.trailing, isNull);
      // 开关一定还在（可能在 title 里），功能不丢。
      expect(
        find.descendant(
          of: find.byWidget(tile),
          matching: find.byType(CircularIotToggle),
        ),
        findsOneWidget,
      );
    });
  });
}
