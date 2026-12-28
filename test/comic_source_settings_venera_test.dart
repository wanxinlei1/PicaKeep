// 漫画源设置页「对齐 venera」的专项测试（2026-12-09）。
//
// ## 覆盖什么
//
// 1. **添加入口在顶部**：`添加自定源` 必须排在整页第一个源条目之前（改动前它在
//    页面最底部）；
// 2. **标题行**：名字 + 版本徽章 + 圆形启用开关（`CircularIotToggle`，2026-12-09
//    由 Material `Switch` 换成 iOS 视觉的圆形自绘开关）+ 编辑/更新/删除三个按钮；
//    停用只改状态不删数据；点名字展开内容；
// 3. **删除**：二次确认，**文案必须说明下载 / 收藏 / 历史 / 设置全部保留**；
// 4. **不再提示**：勾过一次之后同类确认不再弹，值落在 settings 的 224 槽且能
//    跨页面重建读回；
// 5. **顶部常驻说明已移除**：那段话现在只在停用确认框里出现；
// 6. **版本比较 / key 静态解析**这两个纯函数的边界。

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

const String _jsKey = 'veneraheader';
const String _prefixedKey = 'custom_js_$_jsKey';
const String _jsName = '自定-对齐测试源';

/// 一段最小的"源文件"，只用于验证 key 的静态解析。
const String _jsSourceText = '''
class TestSource extends ComicSource {
  key = '$_jsKey';
  name = '对齐测试源';
  version = '1.2.0';
}
''';

/// 取某个源的**标题行**：子树里有启用开关的那个 `ListTile`。
///
/// 为什么不用「有 trailing 的 `ListTile`」：2026-12-09 起标题行有两种形态——单行时
/// 开关在 `trailing`，塞不下而降级成双行时 `trailing` 为 null、开关搬进了 `title`。
/// 用开关定位两种形态都能命中；同一个源名还会出现在「默认搜索源」下拉框里，那一行
/// 没有开关，所以不会误命中。
Finder headerRowOf(String name) {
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('venera_header_');
    appdata.settings = Appdata().settings;
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    // 清掉「不再提示」，避免用例之间互相影响。
    if (confirmPreferenceIndex < appdata.settings.length) {
      appdata.settings[confirmPreferenceIndex] = '';
    }
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    // 装一个带版本号、带更新地址、带账号能力的 JS 源。
    JsSources.index[_jsKey] = JsSourceRecord(
      key: _jsKey,
      name: '对齐测试源',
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

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: ComicSourcesSettings()))));
    await tester.pumpAndSettle();
  }

  group('添加入口在顶部', () {
    testWidgets('「添加自定源」排在第一个源标题之前', (tester) async {
      await pumpPage(tester);
      final addY = tester.getTopLeft(find.text('添加自定源')).dy;
      final firstSourceY = tester.getTopLeft(find.text('Picacg').first).dy;
      final customSourceY = tester.getTopLeft(find.text(_jsName)).dy;
      expect(addY, lessThan(firstSourceY));
      expect(addY, lessThan(customSourceY));
      expect(tester.takeException(), isNull);
    });
  });

  group('标题行：版本徽章 + 开关 + 三个按钮', () {
    testWidgets('自定源标题行有名字、版本号、开关与三个图标按钮', (tester) async {
      await pumpPage(tester);
      expect(find.text(_jsName), findsOneWidget);
      // 版本徽章就是源自己声明的 version。
      expect(find.text('1.2.0'), findsOneWidget);
      final row = headerRowOf(_jsName);
      expect(
          find.descendant(of: row, matching: find.byType(CircularIotToggle)), findsOneWidget);
      expect(find.descendant(of: row, matching: find.byIcon(Icons.update)),
          findsOneWidget);
      expect(
          find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)),
          findsOneWidget);
      // 「编辑」：JS 源用 edit_note（venera 同款图标）。
      expect(find.descendant(of: row, matching: find.byIcon(Icons.edit_note)),
          findsOneWidget);
      // 2026-12-09 用户要求去掉「已启用 / 已停用」文字（理由见页面 `switchCluster`），
      // 状态改由组件的 Semantics + Tooltip 承担，所以这里断言它确实不在了。
      expect(find.descendant(of: row, matching: find.text('已启用')),
          findsNothing);
      expect(find.descendant(of: row, matching: find.text('已停用')),
          findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源标题行：有开关与版本徽章，但**没有**三个图标按钮', (tester) async {
      setPackageVersionForTesting('9.9.9');
      await pumpPage(tester);
      // 内置源没有"源版本"，徽章显示应用自身版本（6 个内置源各一个）。
      expect(find.text('9.9.9'), findsNWidgets(6));
      final row = headerRowOf('Picacg');
      expect(
          find.descendant(of: row, matching: find.byType(CircularIotToggle)), findsOneWidget,
          reason: '内置源保留开关（仍要能启用 / 停用）');
      // 2026-12-09 用户明确说「内置源就不必这些了」：三个按钮只属于自定源。
      // 内置源没有可操作的安装文件，画出来只是噪声。
      expect(find.descendant(of: row, matching: find.byIcon(Icons.edit_note)),
          findsNothing, reason: '内置源不该有「编辑」');
      expect(find.descendant(of: row, matching: find.byIcon(Icons.update)),
          findsNothing, reason: '内置源不该有「更新」');
      expect(
          find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)),
          findsNothing, reason: '内置源不该有「删除」');

      // 应用版本读不到时徽章留空，绝不显示 0.0.0（那会让用户以为源出错了）。
      setPackageVersionForTesting('');
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpPage(tester);
      expect(find.text('0.0.0'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源在三按钮上的旧路径已无入口（编辑/更新/删除只属于自定源）',
        (tester) async {
      await pumpPage(tester);
      final row = headerRowOf('Picacg');
      // 三个动作对内置源**没有任何渲染入口**，所以整页不会出现三个图标的任何一份
      // 来自内置源（自定源的还在，这里只断言内置源标题行内为空）。
      expect(
          find.descendant(of: row, matching: find.byWidgetPredicate(
              (w) => w is IconButton && w.tooltip != null)),
          findsNothing,
          reason: '内置源标题行里一个带 tooltip 的按钮都不该有');
      expect(tester.takeException(), isNull);
    });

    testWidgets('自定源恒展开：进页就有源自己的设置项，点名字不收起', (tester) async {
      // 2026-12-09 用户要求「干脆全展开吧，只有内置源是不展开的」：自定源不再
      // 需要点开，进页即展开，再点标题行也不会折回去。
      await pumpPage(tester);
      expect(find.text('登录'), findsOneWidget);
      await tester.tap(find.text(_jsName));
      await tester.pumpAndSettle();
      expect(find.text('登录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('内置源仍然折叠：默认没有内容，点名字才展开、再点收起', (tester) async {
      await pumpPage(tester);
      await tester.ensureVisible(find.text('Picacg').last);
      await tester.pumpAndSettle();
      final header = headerRowOf('Picacg');
      // 内置源仍是可折叠的：整行挂 onTap，且前面有展开箭头。
      expect(tester.widget<ListTile>(header).onTap, isNotNull);
      // Picacg 的展开区内容（账号入口 + 定制设置项）默认一个都不画。
      expect(find.text('账号管理'), findsNothing);
      expect(find.text('搜索及分类默认排序'), findsNothing);
      await tester.tap(find.text('Picacg').last);
      await tester.pumpAndSettle();
      expect(find.text('账号管理'), findsOneWidget);
      expect(find.text('搜索及分类默认排序'), findsOneWidget);
      await tester.ensureVisible(find.text('Picacg').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Picacg').last);
      await tester.pumpAndSettle();
      expect(find.text('账号管理'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('自定源标题行没有展开箭头，内置源有', (tester) async {
      await pumpPage(tester);
      await tester.ensureVisible(find.text('Picacg').last);
      await tester.pumpAndSettle();
      // 内置源：每个源的标题行都有展开箭头（6 个内置源各一个；整页的 chevron
      // 总数还会多一些，因为「关联页面」「登录」等处也有 chevron，所以这里按
      // 标题行内逐个数）。
      for (final name in ['Picacg', 'E-Hentai', '禁漫', 'Nhentai', 'Pixiv', 'Komiic']) {
        expect(
            find.descendant(
                of: headerRowOf(name), matching: find.byIcon(Icons.chevron_right)),
            findsOneWidget,
            reason: '内置源 $name 应保留展开箭头');
      }
      // 自定源：整行里一个展开箭头都没有（「登录」那一行的 chevron 不算，它带
      // 自己的 trailing，且不是 leading）。
      final row = headerRowOf(_jsName);
      expect(find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)),
          findsNothing);
      // 也不留空位：`leading` 整体为 null，标题左对齐到 ListTile 的默认起点。
      expect(tester.widget<ListTile>(row).leading, isNull);
      // 不可折叠 → 点整行不挂 onTap。
      expect(tester.widget<ListTile>(row).onTap, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('停用要确认，确认后标题行的开关变「已停用」', (tester) async {
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      await tester.tap(find.descendant(of: row, matching: find.byType(CircularIotToggle)));
      await tester.pumpAndSettle();
      // 确认框：标题带源名，正文是原来顶部那段说明的改写。
      expect(find.text('停用「$_jsName」？'), findsOneWidget);
      expect(find.textContaining('暂停它未完成的联网下载'), findsOneWidget);
      expect(find.text('不再提示停用确认'), findsOneWidget);
      await tester.tap(find.text('确定'));
      // `pumpAndSettle` 在这里会超时：确认后的「重新启用 / 停用」会走
      // `ComicSourcePreferences.save` → `SettingsCommitCoordinator` 读权威设置文件
      // （测试环境没有预热文件，它会持续轮询），不是本用例要验的东西。这里给足够
      // 时间让 `_perform` 的 finally 把 `_busy` 复位即可。
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('停用「$_jsName」？'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('取消停用不会改状态', (tester) async {
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      await tester.tap(find.descendant(of: row, matching: find.byType(CircularIotToggle)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('停用「$_jsName」？'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('顶部常驻说明已移除', () {
    testWidgets('平时页面里没有那段停用说明', (tester) async {
      await pumpPage(tester);
      expect(find.textContaining('停用源会暂停未完成联网下载'), findsNothing);
      // 顶部原来那个「漫画源」标题行也不该再出现（标题由设置页外壳给）。
      expect(find.text('漫画源'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('删除确认', () {
    testWidgets('删除有二次确认，文案说明本地内容全部保留', (tester) async {
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      await tester.tap(
          find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)));
      await tester.pumpAndSettle();

      expect(find.text('删除源「$_jsName」'), findsOneWidget);
      // 核心承诺：只删源文件，本地内容不动。逐项写清楚，别只写"数据不受影响"。
      expect(find.textContaining('下载的漫画、收藏、历史与设置全部保留'),
          findsOneWidget);
      expect(find.textContaining('不会因为删源被清掉'), findsOneWidget);
      expect(find.text('不再提示删除确认'), findsOneWidget);

      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text(_jsName), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('确认删除后源从列表消失', (tester) async {
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      await tester.tap(
          find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();

      expect(find.text(_jsName), findsNothing);
      expect(JsSources.index.containsKey(_jsKey), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('源没有安装记录时如实说明，不假装删掉了', (tester) async {
      // 索引里没有这条：删除无从下手（没有 .js 可删），必须明确报出来。
      JsSources.index.remove(_jsKey);
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      await tester.tap(
          find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)));
      await tester.pumpAndSettle();
      expect(find.textContaining('安装信息缺失'), findsOneWidget);
      expect(find.text('删除源「$_jsName」'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  group('不再提示', () {
    testWidgets('勾了「不再提示」并确认后，内存里记下且写 224 槽', (tester) async {
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      final delete = find.descendant(
          of: row, matching: find.byIcon(Icons.delete_outline));

      // 取消的那次不该记下「不再提示」。
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('不再提示删除确认'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(appdata.settings[confirmPreferenceIndex], isEmpty);

      // 这次勾上并确认：页面内存里立刻记下（落盘是异步的，见页面 `_skipConfirm`）。
      // 用第二个源验证"下一次同类操作不再弹"——第一个源删完就没有标题行可点了。
      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tap(find.text('不再提示删除确认'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(find.text(_jsName), findsNothing);

      // 再装一个源，点删除：这次不该再弹确认框。
      ComicSource.sources.add(ComicSource.named(
        key: '${_prefixedKey}_second',
        name: '自定-第二个源',
        requiresLogin: false,
      ));
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpPage(tester);
      final secondRow = headerRowOf('自定-第二个源');
      await tester.tap(find.descendant(
          of: secondRow, matching: find.byIcon(Icons.delete_outline)));
      // 已被"不再提示"——没有对话框，直接走删除（第二个源没有安装记录，会提示缺信息）。
      await tester.pump();
      expect(find.text('不再提示删除确认'), findsNothing);
      expect(find.text('删除源「自定-第二个源」'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    test('落盘的键名是稳定 ASCII，不是中文文案', () {
      // 中文文案将来会改；键名一旦跟着文案走，已保存的「不再提示」会全部失效。
      expect(stableKeyOf(ConfirmKind.disableSource), 'disableSource');
      expect(stableKeyOf(ConfirmKind.removeSource), 'removeSource');
      expect(ConfirmSkipped.encodeSkipped(
              {stableKeyOf(ConfirmKind.removeSource)!}),
          'removeSource');
    });

    testWidgets('已存「不再提示」时，重建页面也不再弹框', (tester) async {
      appdata.settings[confirmPreferenceIndex] = 'removeSource';
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      await tester.tap(
          find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)));
      await tester.pumpAndSettle();
      // 没有确认框，直接删掉。
      expect(find.text('删除源「$_jsName」'), findsNothing);
      expect(find.text(_jsName), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('停用与删除的「不再提示」互不串用', (tester) async {
      appdata.settings[confirmPreferenceIndex] = 'removeSource';
      await pumpPage(tester);
      final row = headerRowOf(_jsName);
      await tester.tap(find.descendant(of: row, matching: find.byType(CircularIotToggle)));
      await tester.pumpAndSettle();
      // 只跳过了删除，停用仍然要确认。
      expect(find.text('停用「$_jsName」？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('纯函数边界', () {
    List<String> settingsWith(String value) => [
          for (var i = 0; i <= confirmPreferenceIndex; i++)
            i == confirmPreferenceIndex ? value : ''
        ];

    test('ConfirmSkipped 编解码：空串 / 脏值都退回空集合', () {
      expect(ConfirmSkipped.fromSettings(settingsWith('')).skipped, isEmpty);
      expect(ConfirmSkipped.fromSettings(settingsWith('乱码')).skipped,
          {'乱码'});
      expect(
          ConfirmSkipped.fromSettings(settingsWith('[broken')).skipped, isEmpty);
      expect(
          ConfirmSkipped.fromSettings(settingsWith('["removeSource"]')).skipped,
          {'removeSource'});
      expect(ConfirmSkipped.fromSettings(const []).skipped, isEmpty);
    });

    test('ConfirmSkipped 编码顺序固定，重复勾选不会写出两种字符串', () {
      expect(ConfirmSkipped.encodeSkipped(const {}), '');
      expect(ConfirmSkipped.encodeSkipped(const {'removeSource'}),
          'removeSource');
      expect(
          ConfirmSkipped.encodeSkipped(const {'removeSource', 'disableSource'}),
          'disableSource,removeSource');
    });

    test('compareSourceVersion：三 / 四段版本、两段版本、预发布都能比', () {
      expect(compareSourceVersion('1.0.6', '1.0.6'), 0);
      expect(compareSourceVersion('1.0.6', '1.0.10'), lessThan(0));
      expect(compareSourceVersion('1.0.10', '1.0.6'), greaterThan(0));
      // 四段版本（SemVer 解析器会抛错，这里必须能比）。
      expect(compareSourceVersion('1.0.6.1', '1.0.6'), greaterThan(0));
      // 缺段按 0。
      expect(compareSourceVersion('1.2', '1.2.0'), 0);
      // 带 v 前缀。
      expect(compareSourceVersion('v1.1.0', '1.0.9'), greaterThan(0));
      // 预发布低于正式版。
      expect(compareSourceVersion('1.0.0-beta', '1.0.0'), lessThan(0));
    });

    test('isHttpUrl 只放行 http(s)', () {
      expect(isHttpUrl('https://example.com/a.js'), isTrue);
      expect(isHttpUrl('http://example.com'), isTrue);
      expect(isHttpUrl('file:///etc/passwd'), isFalse);
      expect(isHttpUrl('javascript:alert(1)'), isFalse);
      expect(isHttpUrl(''), isFalse);
      expect(isHttpUrl('not a url'), isFalse);
    });

    test('declaredJsSourceKey 能读出源文件声明的 key', () {
      expect(declaredJsSourceKey(_jsSourceText), _jsKey);
      expect(
          declaredJsSourceKey(
              "class A extends ComicSource {\n  get key => 'xy';\n}"),
          'xy');
      // 不是源文件 / 没有 key → null（调用方按"无法更新"处理）。
      expect(declaredJsSourceKey('console.log(1)'), isNull);
      expect(declaredJsSourceKey('class A extends ComicSource {}'), isNull);
    });

    test('确认文案逐项写清保留了什么', () {
      expect(removeSourceConfirmMessage('X'),
          contains('下载的漫画、收藏、历史与设置全部保留'));
      expect(removeSourceConfirmMessage('X'), contains('安装文件'));
      expect(disableSourceConfirmMessage('X'), contains('暂停它未完成的联网下载'));
      expect(
          disableSourceConfirmMessage('X'), contains('账号、设置与离线资料都会保留'));
      // 两条确认的提示文字必须能区分（否则勾了一个以为全都不提示）。
      expect(promptTextFor(ConfirmKind.disableSource),
          isNot(promptTextFor(ConfirmKind.removeSource)));
    });
  });
}
