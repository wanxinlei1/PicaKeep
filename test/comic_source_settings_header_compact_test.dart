// 漫画源标题行「紧凑化」的专项测试（2026-12-09）。
//
// ## 覆盖什么
//
// 用户对比 venera 后提了四条（原话）：
//
// > 「内置源就不必这些了，js的话这几个按钮的左右间距在小一点，看看能不能一行
// >   显示完，那个版本数字页也可以小一点，我们那个圆形的按钮也可以在小一点。」
//
// 以及两条后续确认：
// - 「已启用 / 已停用」文字最终**去掉**（「保留又太挤了，还是很想去掉的」）；
// - 窄屏双行只是**兜底**（「只是在我们刚刚那个调整后还塞不下的情况才这样以窄屏
//   显示」），所以判据必须是**按每个源实测**，不是固定屏宽阈值。
//
// 本文件按这些要求逐条验：
// 1. 内置源没有三个图标按钮，但有开关；
// 2. 自定源有三个图标按钮，每个 40×40（不是 48，也不是被 VisualDensity 缩成 32）；
// 3. 版本徽章字号 11（下限）、内边距 6/1、圆角 6；
// 4. 开关视觉 36（`compactSmall`）而热区 ≥ 48；
// 5. 不再渲染「已启用 / 已停用」文字，但 Tooltip 与 Semantics 仍在（可访问性）；
// 6. 单行 / 双行按源名长度**独立**判断：短名能单行、长名降级；
// 7. 降级形态：第一行名字 + 开关，第二行徽章 + 三按钮（同一行）；
// 8. 内置源不会出现"只剩一个徽章的第二行"；
// 9. 320dp + 2× 字号不溢出。
// 10. **单行形态下名字不被截断**（2026-12-10 修）：曾经名字与徽章是两个 `Flexible`
//     平分剩余宽度，`CCC追漫台` 明明放得下却被截成 `CCC追…`；现在徽章按自然宽度
//     排、名字独吞剩余宽度。
// 11. 超长版本号不把行挤爆（徽章有上限、自己省略），且不让判据高估。
//
// 运行：flutter test test/comic_source_settings_header_compact_test.dart

import 'dart:io';
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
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

/// 三个动作按钮的图标（自定源才有）。
const List<IconData> _actionIcons = <IconData>[
  Icons.edit_note,
  Icons.update,
  Icons.delete_outline,
];

/// 造一个已安装的 JS 源（索引里有一条记录 + 来源表里一项）。
void _installJsSource(String jsKey, String name, {String version = '1.1.6'}) {
  JsSources.index[jsKey] = JsSourceRecord(
    key: jsKey,
    name: name,
    version: version,
    minAppVersion: '0.0.0',
    url: 'https://example.invalid/$jsKey.js',
    installedAt: DateTime.utc(2026),
    account: const JsAccountCapability(hasLogin: true),
  );
  ComicSource.sources.add(ComicSource.named(
    key: 'custom_js_$jsKey',
    name: name,
    requiresLogin: false,
    account: AccountConfig(
      login: (username, password) async => const Res(true),
      logout: () async {},
    ),
  ));
}

/// 取某个源的标题行：子树里有启用开关的那个 `ListTile`。
///
/// 判据是**开关**而不是 `trailing`：单行时开关在 trailing、降级双行时在 title，
/// 用开关定位两种形态都能命中；「默认搜索源」下拉里的同名项没有开关，不会误命中。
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

/// 从渲染树里读出开关交给画笔的**视觉尺寸**（不是热区尺寸）。
///
/// 画笔是私有实现细节，用 `dynamic` 读公开字段：只依赖「视觉尺寸」这个可观察契约。
double _painterVisualSize(Finder inside) {
  final matches = find
      .descendant(of: inside, matching: find.byType(CustomPaint))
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

/// 标题行里某个文本的实际字号（从渲染出的 `Text` 上读）。
double _fontSizeOf(WidgetTester tester, Finder textFinder) =>
    tester.widget<Text>(textFinder).style?.fontSize ?? 0;

/// 按**当前生效的** TextStyle / textScaler 量出一段文字的自然宽度（单行）。
///
/// 和 `Text` 内部 `RenderParagraph` 用的是同一套测量：`DefaultTextStyle`（全局主题
/// 是 `bodyMedium` 14 号）叠上控件自己写的 `fontWeight.w600`。用它作为
/// 「名字不被截断」的基准——如果布局给名字的宽度小于这个值，`Text` 必然打省略号。
///
/// ⚠️ 页面用的是测试环境默认的 Ahem 字体：每个字符都是字号的 1 倍宽，所以宽度只
/// 取决于**字符数 × 字号**，与具体字形无关。这对断言是好事（稳定），但也意味着
/// 不能拿真机截图的像素去对——判据只比大小关系。
double _naturalNameWidth(WidgetTester tester, String name) {
  final BuildContext context = tester.element(find.text(name).last);
  final Text text = tester.widget<Text>(find.text(name).last);
  final TextStyle style = DefaultTextStyle.of(context).style.merge(text.style);
  final painter = TextPainter(
    text: TextSpan(text: name, style: style),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    maxLines: 1,
  )..layout();
  final double width = painter.width;
  painter.dispose();
  return width;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  /// 短名（4 字）与长名（12 字）各一个，用来验证「按名字长度独立判断」。
  const String shortName = 'カドコミ';
  const String longName = '一个名字比较长的自定源哦';

  setUp(() async {
    root = await Directory.systemTemp.createTemp('header_compact_');
    appdata.settings = Appdata().settings;
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    if (confirmPreferenceIndex < appdata.settings.length) {
      appdata.settings[confirmPreferenceIndex] = '';
    }
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    _installJsSource('compactshort', shortName);
    _installJsSource('compactlong', longName);
  });

  tearDown(() async {
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index
      ..remove('compactshort')
      ..remove('compactlong');
    JsSources.resetStoreForTesting();
    if (await root.exists()) await root.delete(recursive: true);
  });

  /// 以指定逻辑宽度与字号打开设置页。
  Future<void> pumpPage(
    WidgetTester tester, {
    double width = 1000,
    double textScale = 1,
  }) async {
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    tester.view.physicalSize = Size(width, 6000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: ComicSourcesSettings()))));
    await tester.pumpAndSettle();
    // 自定源在页面底部：滚到最后，确保它们都在布局窗口里。
    // 用 `.last`：测试装的自定源可能和内置源同名并存（撞名只影响*显示名*的构造，
    // 不影响这里的定位），`find.text` 会命中多个。
    await tester.scrollUntilVisible(find.text(longName).last, 300,
        scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
  }

  group('内置源：去掉三个图标按钮，保留开关', () {
    testWidgets('6 个内置源标题行都没有三个按钮，但都有开关', (tester) async {
      await pumpPage(tester);
      const builtInNames = [
        'Picacg',
        'E-Hentai',
        '禁漫',
        'Nhentai',
        'Pixiv',
        'Komiic',
      ];
      for (final name in builtInNames) {
        await tester.scrollUntilVisible(find.text(name).last, 200,
            scrollable: find.byType(Scrollable).first);
        await tester.pumpAndSettle();
        final row = _headerRowOf(name);
        // 开关必须保留：内置源仍要能启用 / 停用。
        expect(
          find.descendant(of: row, matching: find.byType(CircularIotToggle)),
          findsOneWidget,
          reason: '内置源 $name 必须保留启用开关',
        );
        // 三个按钮一个都不该有：内置源没有可操作的安装文件。
        for (final icon in _actionIcons) {
          expect(
            find.descendant(of: row, matching: find.byIcon(icon)),
            findsNothing,
            reason: '内置源 $name 不该有 $icon',
          );
        }
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源降到双行时也不会留"只剩徽章的空行"', (tester) async {
      // 320dp + 2× 字号：连内置源都需要降级。此时内置源没有三按钮，第二行若只剩
      // 一个徽章就很怪——实现把徽章收进第一行，`subtitle` 保持 null。
      await pumpPage(tester, width: 320, textScale: 2.0);
      await tester.scrollUntilVisible(find.text('Picacg').last, 200,
          scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      final tile = tester.widget<ListTile>(_headerRowOf('Picacg'));
      expect(tile.subtitle, isNull,
          reason: '内置源没有三按钮，不该为了放一个徽章而多占一行');
      expect(tester.takeException(), isNull);
    });
  });

  group('自定源：三个按钮紧凑到 40dp', () {
    testWidgets('三个按钮的实际盒子是 40×40（不是 48，也不是被缩成 32）', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(shortName);
      for (final icon in _actionIcons) {
        final button = find.ancestor(
          of: find.descendant(of: row, matching: find.byIcon(icon)),
          matching: find.byType(IconButton),
        );
        expect(button, findsOneWidget, reason: '$icon 应该包在一个 IconButton 里');
        final size = tester.getSize(button);
        expect(size.width, 40,
            reason: '$icon 的盒子宽度必须是 40（VisualDensity 不能把它再缩 8dp）');
        expect(size.height, 40, reason: '$icon 的盒子高度必须是 40');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('三个按钮相邻排布，中间没有多余空隙', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(shortName);
      Rect rectOf(IconData icon) => tester.getRect(find.descendant(
            of: row,
            matching: find.byIcon(icon),
          ));
      // 图标本身是 20dp、居中在 40dp 盒子里，所以两个相邻图标的左缘差 = 40。
      final edit = rectOf(Icons.edit_note);
      final update = rectOf(Icons.update);
      final delete = rectOf(Icons.delete_outline);
      expect(update.left - edit.left, 40, reason: '编辑与更新的间距应为 40（按钮宽）');
      expect(delete.left - update.left, 40, reason: '更新与删除的间距应为 40');
      expect(tester.takeException(), isNull);
    });

    testWidgets('图标视觉 20dp', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(shortName);
      final icon = tester.widget<Icon>(find.descendant(
        of: row,
        matching: find.byIcon(Icons.edit_note),
      ));
      expect(icon.size, 20, reason: '图标要跟着 40 的盒子缩到 20，否则会把盒子顶大');
    });
  });

  group('版本徽章：缩小但字号不低于 11', () {
    testWidgets('字号 11、内边距 6/1、圆角 6', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(shortName);
      final badgeText = find.descendant(of: row, matching: find.text('1.1.6'));
      expect(badgeText, findsOneWidget);
      expect(_fontSizeOf(tester, badgeText), 11,
          reason: '11 是下限：再小在高密度屏上会发虚');

      // 徽章容器：文本的父级 Container，读它的 decoration 与 padding。
      final container = tester.widget<Container>(find.ancestor(
        of: badgeText,
        matching: find.byType(Container),
      ).first);
      expect(container.padding, const EdgeInsets.symmetric(horizontal: 6, vertical: 1));
      final decoration = container.decoration! as BoxDecoration;
      expect(
        decoration.borderRadius,
        BorderRadius.circular(6),
        reason: '圆角要跟缩小的字号配套，8 会显得比文字还圆',
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('开关：视觉 36、热区 ≥ 48', () {
    testWidgets('视觉 36（compactSmall），热区盒子仍是 48', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(shortName);
      final toggleFinder =
          find.descendant(of: row, matching: find.byType(CircularIotToggle));
      final toggle = tester.widget<CircularIotToggle>(toggleFinder);
      expect(toggle.size, CircularIotToggleSize.compactSmall);
      expect(CircularIotToggleSize.compactSmall, 36);

      final box = tester.getSize(toggleFinder);
      expect(box.width, greaterThanOrEqualTo(48),
          reason: '视觉变小不能让热区低于无障碍下限');
      expect(box.height, greaterThanOrEqualTo(48));
      expect(box.width, box.height, reason: '圆形控件的热区必须是正方形');

      expect(_painterVisualSize(toggleFinder), 36,
          reason: '画笔收到的视觉尺寸必须是 36，不能被热区隐式放大');
    });
  });

  group('可访问性：去掉文字后状态语义仍在', () {
    testWidgets('Tooltip 仍在，且文案说明当前状态与动作', (tester) async {
      await pumpPage(tester);
      final row = _headerRowOf(shortName);
      // 开关外层包着 Tooltip：长按 / 悬停能读出状态与动作。
      final tooltip = tester.widget<Tooltip>(find.ancestor(
        of: find.descendant(of: row, matching: find.byType(CircularIotToggle)),
        matching: find.byType(Tooltip),
      ).first);
      expect(tooltip.message, '已启用，点击停用');
      expect(tester.takeException(), isNull);
    });

    testWidgets('开关自身报 toggled 语义（不依赖视觉文字）', (tester) async {
      final handle = tester.ensureSemantics();
      await pumpPage(tester);
      final row = _headerRowOf(shortName);
      final toggleFinder =
          find.descendant(of: row, matching: find.byType(CircularIotToggle));
      final data = tester.getSemantics(toggleFinder).getSemanticsData();
      // 用 `flagsCollection`（`hasToggledState` / `hasFlag` 已废弃，见 Flutter
      // 3.32 的迁移说明）。`Tristate.none` 表示"这个属性不适用"。
      expect(data.flagsCollection.isToggled, isNot(Tristate.none),
          reason: '组件必须报 toggled，屏幕阅读器读的是它而不是已删掉的文字');
      expect(data.flagsCollection.isToggled, Tristate.isTrue,
          reason: '源当前是启用态');
      handle.dispose();
    });

    testWidgets('页面上不再出现「已启用 / 已停用」文字', (tester) async {
      await pumpPage(tester);
      expect(find.text('已启用'), findsNothing);
      expect(find.text('已停用'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('单行 / 双行：按每个源实测决定', () {
    testWidgets('宽屏：短名与长名都单行', (tester) async {
      await pumpPage(tester, width: 1000);
      for (final name in [shortName, longName]) {
        final tile = tester.widget<ListTile>(_headerRowOf(name));
        expect(tile.trailing, isNotNull, reason: '$name 在 1000dp 下应单行');
        expect(tile.subtitle, isNull);
      }
    });

    testWidgets('390dp：短名单行、长名降级——同一个列表里两种形态并存', (tester) async {
      await pumpPage(tester, width: 390);
      final shortTile = tester.widget<ListTile>(_headerRowOf(shortName));
      final longTile = tester.widget<ListTile>(_headerRowOf(longName));
      // 这正是用户确认「可以接受」的那点：行高不一致，但每个源都用最合适的形式。
      expect(shortTile.trailing, isNotNull,
          reason: '短名（4 字）在 390dp 下应该塞得下，用单行');
      expect(shortTile.subtitle, isNull);
      expect(longTile.trailing, isNull,
          reason: '长名（12 字）在 390dp 下塞不下，应该降级');
      expect(longTile.subtitle, isNotNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('降级形态：第一行名字 + 开关，第二行徽章 + 三按钮', (tester) async {
      await pumpPage(tester, width: 390);
      final tile = tester.widget<ListTile>(_headerRowOf(longName));

      // 第一行：名字 + 开关。
      expect(find.descendant(
              of: find.byWidget(tile.title!), matching: find.text(longName)),
          findsOneWidget);
      expect(
        find.descendant(
            of: find.byWidget(tile.title!), matching: find.byType(CircularIotToggle)),
        findsOneWidget,
        reason: '开关要跟名字在第一行',
      );

      // 第二行：徽章（左）+ 三个按钮（右），且**同一行**。
      final sub = find.byWidget(tile.subtitle!);
      final badge = find.descendant(of: sub, matching: find.text('1.1.6'));
      expect(badge, findsOneWidget);
      for (final icon in _actionIcons) {
        expect(find.descendant(of: sub, matching: find.byIcon(icon)),
            findsOneWidget,
            reason: '第二行要有 $icon');
      }
      final badgeRect = tester.getRect(badge);
      final delRect = tester.getRect(
          find.descendant(of: sub, matching: find.byIcon(Icons.delete_outline)));
      expect((badgeRect.center.dy - delRect.center.dy).abs(), lessThan(8),
          reason: '徽章与三按钮必须在同一行（用户配图的形态）');
      expect(badgeRect.left, lessThan(delRect.left),
          reason: '徽章靠左、按钮靠右');
      expect(tester.takeException(), isNull);
    });

    testWidgets('降级时三按钮仍在标题行内且可点', (tester) async {
      await pumpPage(tester, width: 390);
      final row = _headerRowOf(longName);
      final deleteButton = find.descendant(
          of: row, matching: find.byIcon(Icons.delete_outline));
      expect(deleteButton, findsOneWidget);
      await tester.tap(deleteButton);
      await tester.pumpAndSettle();
      expect(find.text('删除源「$longName」'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('降级时没有 RenderFlex 溢出', (tester) async {
      for (final width in <double>[320, 360, 390, 411]) {
        await tester.pumpWidget(const SizedBox.shrink());
        await pumpPage(tester, width: width);
        expect(tester.takeException(), isNull, reason: '$width dp 不应溢出');
      }
    });
  });

  group('极端压力：320dp + 2× 字号', () {
    testWidgets('不溢出，且功能不丢', (tester) async {
      await pumpPage(tester, width: 320, textScale: 2.0);
      expect(tester.takeException(), isNull);
      final row = _headerRowOf(longName);
      // 开关与三个按钮都还在（只是换了排布）。
      expect(find.descendant(of: row, matching: find.byType(CircularIotToggle)),
          findsOneWidget);
      for (final icon in _actionIcons) {
        expect(find.descendant(of: row, matching: find.byIcon(icon)), findsOneWidget,
            reason: '大字号下 $icon 不能丢');
      }
      // 降级是必然的：这个组合下任何源都塞不进单行。
      final tile = tester.widget<ListTile>(row);
      expect(tile.trailing, isNull);
    });
  });

  group('单行形态：名字拿满剩余宽度，不与徽章平分（2026-12-10）', () {
    // ## 复现的难点（先说清楚，否则看不出这些名字为什么这么长）
    //
    // 「名字被过早截断」只在**名字 + 徽章 + 开关 + 三按钮的总宽仍然塞得下一行**时
    // 才发生。徽章宽度跟版本号直接相关：真机上的 `1.1.6` 在 Roboto 11 号下只有
    // 三十几 dp，而测试环境的 Ahem 字体是「每字宽 = 字号」，`1.1.6` 量出来 55dp
    // ——一下多吃掉 20dp，把自定源在手机上本该单行的窗口吞掉了。所以这里用
    // **短版本号 `1.0`**（Ahem 下 22 + 12 = 34dp，最接近真机）复现。
    //
    // 390dp 下，自定源单行窗口（名字宽度）约 15–136dp，也就是 1–9 个字符。
    //
    // ## 用例覆盖
    // 1. 7 字的 `CCC追漫台`（真机截图里被截的名）：**完整宽度够**，平分不够；
    // 2. 9 字的 `CCC追漫台测试源`：**完整宽度也差一点**，旧实现里"判据说够、布局
    //    却不够"的那一类——正确行为是按判据降级双行，不能既判单行又截名字。
    const String underflowName = 'CCC追漫台';
    const String overflowName = 'CCC追漫台测试源';
    const String shortVersion = '1.0';

    setUp(() {
      _installJsSource('compactccc', underflowName, version: shortVersion);
      _installJsSource('compactccc2', overflowName, version: shortVersion);
    });

    tearDown(() {
      ComicSource.sources
          .removeWhere((s) => s.name == underflowName || s.name == overflowName);
      JsSources.index
        ..remove('compactccc')
        ..remove('compactccc2');
    });

    /// 断言名字**没有被截断**，并返回「实际宽度 / 自然宽度」两个数供调用方核对。
    ///
    /// 「不截断」的判据取 `RenderParagraph.didExceedMaxLines == false`：省略号正是
    /// 这一条为真时画出来的。它比"断言 `Text.maxLines == 1`"强得多——旧实现里
    /// `maxLines` 从来没变过，是被 `Flexible` 把可用宽度砍成了自然宽度的一半。
    (double, double) expectNameNotTruncated(WidgetTester tester, String name) {
      final row = _headerRowOf(name);
      final tile = tester.widget<ListTile>(row);
      expect(tile.trailing, isNotNull, reason: '$name 在这个宽度下应该走单行形态');

      final nameFinder = find.descendant(
        of: find.byWidget(tile.title!),
        matching: find.text(name),
      );
      expect(nameFinder, findsOneWidget);

      final params = tester.renderObject<RenderParagraph>(nameFinder);
      expect(params.didExceedMaxLines, isFalse,
          reason: '$name 在单行形态下不该被截断（UI 上表现为尾部省略号）');

      final actual = tester.getSize(nameFinder).width;
      final natural = _naturalNameWidth(tester, name);
      // 两条独立的判据：一条来自实现内部（是否画了省略号），一条来自几何
      // （拿到的宽度是否覆盖了自然宽度）。后者能抓住"没画省略号但被压"的退化。
      expect(actual, greaterThanOrEqualTo(natural - 0.5),
          reason: '$name 的实际宽度 $actual 小于自然宽度 $natural，名字没拿到应有宽度');
      return (actual, natural);
    }

    testWidgets('390dp：7 字名字单行且完整显示，徽章只占自己的宽度', (tester) async {
      await pumpPage(tester, width: 390);
      expectNameNotTruncated(tester, underflowName);

      final row = _headerRowOf(underflowName);
      final badgeTextFinder =
          find.descendant(of: row, matching: find.text(shortVersion));
      final nameRect = tester.getRect(find.descendant(
        of: row,
        matching: find.text(underflowName),
      ));
      final badgeRect = tester.getRect(badgeTextFinder);
      // 名字右缘 + 8dp 间隔 = 徽章文本左缘（徽章容器自己还有 6dp 左内边距）。
      expect(badgeRect.left - nameRect.right, moreOrLessEquals(6 + 8, epsilon: 0.5),
          reason: '名字与徽章之间只该有 8dp 间隔 + 徽章自己的 6dp 内边距');

      // 徽章宽度 = 文本 + 左右 6dp 内边距；必须等于自己的自然宽度。
      //
      // Ahem 字体下 `1.0`（3 字 × 11）量出 33，加 12 内边距 = 45；旧实现两个
      // `Flexible` 平分剩余宽度时，这里会变成约 (160 - 8) / 2 ≈ 76。45 与 76 之间
      // 留了足够余量，判据不会被字体细节带偏。
      final badgeBoxWidth = badgeRect.width + 12;
      expect(badgeBoxWidth, lessThan(52),
          reason: '版本 1.0 的徽章应约 45dp（33 文本 + 12 内边距）；'
              '旧实现两名平分时它会涨到 70 以上');
      expect(tester.takeException(), isNull);
    });

    testWidgets('390dp：名字完整宽度差一点点时，判据把它判成双行而不是单行截断',
        (tester) async {
      await pumpPage(tester, width: 390);
      final row = _headerRowOf(overflowName);
      final tile = tester.widget<ListTile>(row);
      // 这条用例盯的是「判据与布局自洽」：一旦它被判成单行，名字就必须完整。
      // 旧实现里这里会判单行 → 名字被 `Flexible` 砍半 → 打省略号（正是用户看到的
      // `CCC追…`）；现在要么完整显示，要么老实降级，两种结果都不会"截着还说够"。
      if (tile.trailing != null) {
        expectNameNotTruncated(tester, overflowName);
      } else {
        expect(tile.subtitle, isNotNull, reason: '降级双行时第二行必须有徽章 + 三按钮');
      }
      expect(tester.takeException(), isNull,
          reason: '判据与布局不一致时，debug 下的一致性断言会在 pump 时抛出来');
    });

    testWidgets('390dp 扫一遍：每个自定源只要判成单行，名字都完整显示', (tester) async {
      // 名字与版本号一起扫：长度递进的名字 × 从短到「刚好会被 140 上限卡住」的
      // 版本号，把判据边界附近的情况都走一遍。
      //
      // ⚠️ 名字都选**不会与内置源撞名**的：撞名时 `resolveCustomSourceDisplayName`
      // 会追加 `(JS)` 后缀（见 comic_source.dart），显示名与这里的原始名不同，
      // `_headerRowOf` 就找不到了。每个名字再配一个唯一的短版本号，避免与页面里
      // 其它源的版本号文字撞车。
      const List<String> names = <String>[
        shortName,
        underflowName,
        overflowName,
        '测试用包子源',
        longName,
      ];
      const List<String> versions = <String>['9.1', '9.2', '9.3'];
      final List<String> installed = <String>[];
      var serial = 0;
      // 先在**内存里**把这一批源都注册好，再只 pump 一次。
      //
      // ⚠️ 不能"装一个源 → pump 一次"地循环：`JsSources.index` 是静态状态，页面
      // 首帧之后不会再重建，于是第二次循环里新加的源不会出现在已建好的列表里。
      // 只在内存里加、然后统一 pump，`initState → _load` 才能一次看到全部。
      for (final name in names) {
        final version = versions[serial % versions.length];
        final key = 'boundary${serial++}';
        _installJsSource(key, name, version: version);
        installed.add(key);
      }
      await pumpPage(tester, width: 390);

      try {
        for (var i = 0; i < names.length; i++) {
          final String name = names[i];
          final String version = versions[i % versions.length];
          await tester.scrollUntilVisible(find.text(name).last, 300,
              scrollable: find.byType(Scrollable).first);
          await tester.pumpAndSettle();
          final row = _headerRowOf(name);
          final tile = tester.widget<ListTile>(row);
          if (tile.trailing == null) continue; // 降级形态，名字允许省略
          final nameFinder = find.descendant(
            of: find.byWidget(tile.title!),
            matching: find.text(name),
          );
          expect(
            tester.renderObject<RenderParagraph>(nameFinder).didExceedMaxLines,
            isFalse,
            reason: '「$name / $version」被判成单行，名字却被打上省略号',
          );
        }
      } finally {
        final Set<String> customKeys = installed
            .map((key) => 'custom_js_$key')
            .toSet();
        ComicSource.sources.removeWhere((s) => customKeys.contains(s.key));
        for (final key in installed) {
          JsSources.index.remove(key);
        }
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('超长版本号：徽章有宽度上限、自己省略，不把行顶爆也不挤掉名字', (tester) async {
      const String longVersion = '1.0.0-beta.12+build';
      // 用一个**专属**名字，避免和同组 setUp 装的同名源抢显示名（撞名会加 `(JS)`）。
      const String badgeName = '超长版本号源';
      _installJsSource('compactlong', badgeName, version: longVersion);
      try {
        await pumpPage(tester, width: 390);
        final row = _headerRowOf(badgeName);
        final tile = tester.widget<ListTile>(row);
        // 徽章文本找不到，说明这个源降级成了双行（超长版本号吃掉了单行窗口）——
        // 那是允许的结果；要防的只有"判成单行却把名字截了"。
        if (tile.trailing == null) {
          expect(tile.subtitle, isNotNull);
          expect(tester.takeException(), isNull);
          return;
        }

        final badgeFinder =
            find.descendant(of: row, matching: find.text(longVersion));
        expect(badgeFinder, findsOneWidget);
        final badgeRect = tester.getRect(badgeFinder);
        // 徽章外框 = 文本 + 左右各 6dp，不得超过上限。
        expect(badgeRect.width + 12,
            lessThanOrEqualTo(kSourceBadgeMaxWidth + 0.5),
            reason: '徽章必须有宽度上限，否则超长版本号会把整行顶爆');
        expect(tester.takeException(), isNull);

        // 14 字符的版本号在 11 号 Ahem 下是 154 + 12 = 166 > 140，会被上限卡住——
        // 这时它自己省略，但名字仍必须完整（判据用的是同一个 min(…, 140) 值，
        // 不会因为"版本号很长"就把名字判成放不下）。
        final nameFinder = find.descendant(
          of: find.byWidget(tile.title!),
          matching: find.text(badgeName),
        );
        expect(tester.renderObject<RenderParagraph>(nameFinder).didExceedMaxLines,
            isFalse,
            reason: '徽章超限不该反过来挤掉名字');
      } finally {
        ComicSource.sources.removeWhere((s) => s.name == badgeName);
        JsSources.index.remove('compactlong');
      }
    });

    testWidgets('降级双行形态不受影响：第一行名字 + 开关，第二行徽章 + 三按钮',
        (tester) async {
      await pumpPage(tester, width: 360);
      final row = _headerRowOf(longName);
      final tile = tester.widget<ListTile>(row);
      expect(tile.trailing, isNull, reason: '360dp 下超长名字应降级');
      expect(tile.subtitle, isNotNull);
      // 第一行仍要有开关，第二行仍有徽章与三按钮——这次改动只动了单行的
      // `nameAndBadgeRow` 与判据，不能把降级形态带坏。
      expect(
        find.descendant(
            of: find.byWidget(tile.title!), matching: find.byType(CircularIotToggle)),
        findsOneWidget,
      );
      for (final icon in _actionIcons) {
        expect(
          find.descendant(of: find.byWidget(tile.subtitle!), matching: find.byIcon(icon)),
          findsOneWidget,
          reason: '降级第二行要有 $icon',
        );
      }
      expect(tester.takeException(), isNull, reason: '降级形态不应溢出');
    });
  });
}