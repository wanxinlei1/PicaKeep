// 源设置页「自定源全部展开、内置源保持折叠」的专项测试（2026-12-09）。
//
// ## 需求
//
// 用户原话：「不行啊，干脆全展开吧，只有内置源是不展开的，然后这个展开的图标就
// 不用显示了」。落到代码上是两条规则：
//
// 1. **自定源恒展开**：进页即画内容（「登录」一行 + 源声明的设置项），标题行前面
//    没有展开箭头，点标题行不会折回去；
// 2. **内置源行为零变化**：仍然默认折叠、有箭头、点标题行切换。
//
// ## 为什么单独一个文件（而不是塞进 venera 测试）
//
// 这个文件额外验一条**性能不变量**：31 个自定源全展开时，进页不能建任何 JS 引擎。
// 那条断言的夹具（31 个源 + 假运行时/索引）与本页其它用例完全不同，混在功能用例里
// 会让「这条为什么失败」变得难读。
//
// ## 怎么证明「没建引擎」
//
// 建引擎的唯一去处是 `JsSources.runtimeFor` → `JsSources.runtimes[jsKey]`。所以
// 进页前后把 `JsSources.runtimes` 的键集合各取一次；**它必须始终为空**。同时断言
// 展开区里画出来的设置项确实来自安装索引（源声明的设置真的渲染了），避免"因为
// 什么都没画所以没建引擎"这种假通过。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/circular_iot_toggle.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';

/// 造一个"已安装、未建引擎"的 JS 源：索引里一条记录 + 来源表里一项。
///
/// [declaredSettings] 是安装期登记进索引的声明——设置页展开区渲染的就是它，
/// 不发任何 IO，也不建引擎（见 `JsSourceSettingsHost.declarations`）。
void _installFakeJsSource(
  int index, {
  List<Map<String, dynamic>> declaredSettings = const [],
}) {
  final jsKey = 'expandall$index';
  JsSources.index[jsKey] = JsSourceRecord(
    key: jsKey,
    name: '自定-$index',
    version: '1.0.$index',
    minAppVersion: '0.0.0',
    url: 'https://example.invalid/$jsKey.js',
    installedAt: DateTime.utc(2026),
    declaredSettings: {
      for (final setting in declaredSettings) '${setting['key']}': setting,
    },
  );
  ComicSource.sources.add(ComicSource.named(
    key: 'custom_js_$jsKey',
    name: '自定-$index',
    requiresLogin: false,
    account: AccountConfig(
      login: (username, password) async => const Res(true),
      logout: () async {},
    ),
  ));
}

/// 某个源**标题行**（那个带 trailing 的 `ListTile`）。
///
/// 不能直接 `find.ancestor(...).first`：同一个名字还会出现在「默认搜索源」下拉里，
/// 而那一行也是 `ListTile`（且没有 trailing）。标题行的特征是它有 trailing。
Finder _headerRowOf(String name) => find
    .ancestor(
      of: find.text(name),
      matching: find
          .byWidgetPredicate((widget) => widget is ListTile && widget.trailing != null),
    )
    .first;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const int customCount = 31;

  setUp(() {
    appdata.settings = Appdata().settings;
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    for (var i = 1; i <= customCount; i++) {
      // 只有第 1 个源带一个可渲染的设置项：断言"内容真的画出来了"；
      // 其余源没有任何设置（真实形态之一），2026-12-12 起**什么都不画**。
      _installFakeJsSource(
        i,
        declaredSettings: i == 1
            ? [
                {
                  'key': 'quality',
                  'title': '画质偏好',
                  'type': 'select',
                  'defaultValue': 'high',
                  'options': [
                    {'value': 'high', 'title': '高'},
                    {'value': 'low', 'title': '低'},
                  ],
                }
              ]
            : const [],
      );
    }
  });

  tearDown(() {
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index = {};
    JsSources.resetStoreForTesting();
  });

  /// 视口够高，让 31 个源 + 6 个内置源一次性布局完（页面本身在长滚动容器里）。
  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 12000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: ComicSourcesSettings()))));
    await tester.pumpAndSettle();
  }

  testWidgets('31 个自定源全部展开：每个都有内容，且一个引擎都没建', (tester) async {
    expect(JsSources.runtimes, isEmpty, reason: '夹具前提：进页前没有运行时');

    await pumpPage(tester);

    // 31 个源的标题行都在。
    for (var i = 1; i <= customCount; i++) {
      expect(find.text('自定-$i'), findsOneWidget, reason: '第 $i 个源没有标题行');
    }
    // 内容确实展开了（不是"什么都没画"的假通过）：
    // - 每个自定源都有「登录」一行；
    // - 第 1 个源声明的设置项被渲染；
    // - 没声明设置项的源**不再出现任何空提示**（2026-12-12 用户要求去掉那句灰字）。
    expect(find.text('登录'), findsNWidgets(customCount));
    expect(find.text('画质偏好'), findsOneWidget);
    expect(find.text('该源没有提供可调整的设置'), findsNothing);

    // ⚠️ 性能不变量：全展开不能让进页时批量建 JS 引擎。
    expect(JsSources.runtimes, isEmpty,
        reason: '展开 31 个源不应该建任何 JS 引擎（见页面 _sourceContent 的文档）');
    expect(tester.takeException(), isNull);
  });

  testWidgets('自定源标题行没有展开箭头，点它不会折叠内容', (tester) async {
    await pumpPage(tester);
    final row = _headerRowOf('自定-1');
    expect(find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)),
        findsNothing);
    expect(tester.widget<ListTile>(row).leading, isNull);
    expect(tester.widget<ListTile>(row).onTap, isNull);

    // ListTile 的 disabled 态是由 `onTap == null` 内部推导出来的（`enabled` 默认
    // 也是 true，所以 `onTap` 为空才是可观测的那一条）：没有水波纹、没有"可点"
    // 语义。别改成 no-op 回调——no-op 会画出"点了有用"的涟漪。
    final tile = tester.widget<ListTile>(row);
    expect(tile.onTap, isNull);
    // 点标题行：没有 onTap，内容原样留着。
    await tester.tap(find.text('自定-1'));
    await tester.pumpAndSettle();
    expect(find.text('画质偏好'), findsOneWidget);
    expect(find.text('登录'), findsNWidgets(customCount));
    // 标题行上的开关与三个按钮仍是独立热区，不受整行没有 onTap 影响。
    expect(
        find.descendant(of: row, matching: find.byType(CircularIotToggle)),
        findsOneWidget);
    expect(find.descendant(of: row, matching: find.byIcon(Icons.edit_note)),
        findsOneWidget);
    expect(find.descendant(of: row, matching: find.byIcon(Icons.update)),
        findsOneWidget);
    expect(find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)),
        findsOneWidget);
    // 禁用态只影响整行语义，开关本身仍可点（`onChanged` 非空）。
    expect(
        tester
            .widget<CircularIotToggle>(
                find.descendant(of: row, matching: find.byType(CircularIotToggle)))
            .onChanged,
        isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('内置源零变化：仍然默认折叠、有箭头、点标题行切换', (tester) async {
    await pumpPage(tester);
    for (final name in ['Picacg', 'E-Hentai', '禁漫', 'Nhentai', 'Pixiv', 'Komiic']) {
      final row = _headerRowOf(name);
      expect(tester.widget<ListTile>(row).onTap, isNotNull,
          reason: '内置源 $name 必须仍可点展开');
      expect(
          find.descendant(of: row, matching: find.byIcon(Icons.chevron_right)),
          findsOneWidget,
          reason: '内置源 $name 必须保留展开箭头');
      expect(tester.widget<ListTile>(row).leading, isA<AnimatedRotation>(),
          reason: '内置源 $name 的箭头要有旋转动画');
    }
    // 默认折叠：内置源的内容一个都不画。
    expect(find.text('账号管理'), findsNothing);

    await tester.tap(find.text('Picacg').last);
    await tester.pumpAndSettle();
    expect(find.text('账号管理'), findsOneWidget);
    // 展开内置源不影响自定源：它们本来就是展开的。
    expect(find.text('登录'), findsNWidgets(customCount));
    // 展开内置源同样不建引擎。
    expect(JsSources.runtimes, isEmpty);

    await tester.tap(find.text('Picacg').last);
    await tester.pumpAndSettle();
    expect(find.text('账号管理'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('删掉一个自定源后，其余的仍然全部展开', (tester) async {
    // 折叠状态是按 key 记的（`_expanded`），自定源不进这个集合；删源时那句
    // `_expanded.remove(source.key)` 不该影响剩下的源。
    await pumpPage(tester);
    final row = _headerRowOf('自定-31');
    await tester.tap(
        find.descendant(of: row, matching: find.byIcon(Icons.delete_outline)));
    await tester.pumpAndSettle();
    // 「不再提示」可能是上次用例留下的；这里只关心源没了之后的状态。
    final confirm = find.text('删除');
    if (confirm.evaluate().isNotEmpty) {
      await tester.tap(confirm);
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
    }
    expect(find.text('登录'), findsNWidgets(customCount - 1));
    expect(JsSources.runtimes, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
