// 非内置源设置面板的「接入链路」测试：JS 源真实落盘 + 设置页按源类型分流。
//
// 与 `source_settings_list_test.dart` 的分工：
// - 那边验组件本身（三种渲染 / 未知 type 不崩 / 回退链）；
// - 这边验**接上真实存储之后**的行为：
//     1. `JsSourceSettingsHost` 写的是 `js_sources/<key>.data` 的 `settings` 键
//        （不是 `ComicSource.data` —— 那份源自己读不到，改了等于没改）；
//     2. 运行期 `load_setting` 与面板用的是同一份默认值口径；
//     3. 设置页里 `<key>` 是内置源、`custom_js_<key>` 走 venera 面板、
//        `custom_<key>`（声明式）不假装有设置。
//
// 不建 JS 引擎：`flutter_qjs` 的原生库在测试环境不可用。引擎那条"经源自己的
// saveData 写回"的分支靠代码里的探针兜底（探针不通过就落回宿主直写），
// 这里验的是**宿主直写**这条一定能走通的路。

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/comic_source/js_source/settings_bridge.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/storage_handlers.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/source_setting_declaration.dart';
import 'package:picakeep/network/res.dart';
import 'package:picakeep/pages/accounts/accounts_page.dart';
import 'package:picakeep/pages/settings/comic_sources_settings.dart';

const String _jsKey = 'jmsettingstest';
const String _prefixedKey = 'custom_js_$_jsKey';

/// 真实 jm.js 的声明形态（callback 项在安装期会被净化掉，落盘里没有函数）。
Map<String, Map<String, dynamic>> _jmLikeDeclared() => {
      'refreshDomainsOnStart': {
        'title': 'Refresh Domain List on Startup',
        'type': 'switch',
        'default': true,
      },
      'apiDomain': {
        'title': 'Api Domain',
        'type': 'select',
        'options': [
          {'value': '1'},
          {'value': '2'},
        ],
        'default': '1',
      },
      'customHost': {
        'title': '自定义域名',
        'type': 'input',
      },
    };

Future<Map<String, dynamic>> _readSourceData(Directory root) async {
  final file = File('${root.path}/$_jsKey.data');
  if (!await file.exists()) return {};
  return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('js_settings_');
    JsSources.index[_jsKey] = JsSourceRecord(
      key: _jsKey,
      name: 'JM 测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      declaredSettings: _jmLikeDeclared(),
    );
    appdata.settings = Appdata().settings;
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
  });

  tearDown(() async {
    ComicSource.sources
      ..clear()
      ..addAll(ComicSource.builtIn);
    JsSources.index.remove(_jsKey);
    JsSources.resetStoreForTesting();
    if (await root.exists()) await root.delete(recursive: true);
  });

  group('JsSourceSettingsHost', () {
    test('写设置落进 js_sources/<key>.data 的 settings 键（不是 ComicSource.data）',
        () async {
      JsSources.installStoreForTesting(JsSourceStore(root));
      final host = jsSourceSettingsHost(_prefixedKey);
      expect(host, isNotNull);
      await host!.writeSetting('apiDomain', '2');

      expect((await _readSourceData(root))['settings'], {'apiDomain': '2'});
      // 宿主侧内存缓存与磁盘一致：`loadSetting` 读的就是这份缓存。
      expect(JsSources.dataOf(_jsKey)['settings'], {'apiDomain': '2'});
    });

    test('只改一项不会丢掉源自己的其它数据键', () async {
      final store = JsSourceStore(root);
      JsSources.installStoreForTesting(store);
      await store.writeDataValue(_jsKey, 'account', ['u', 'p']);
      JsSources.dataOf(_jsKey)['account'] = ['u', 'p'];

      await JsSourceSettingsHost(_jsKey).writeSetting('customHost', 'a.b');
      final written = await _readSourceData(root);
      expect(written['account'], ['u', 'p']);
      expect(written['settings'], {'customHost': 'a.b'});
    });

    test('已存值与声明一起还原成「面板显示值」', () async {
      final store = JsSourceStore(root);
      JsSources.installStoreForTesting(store);
      final host = JsSourceSettingsHost(_jsKey);
      await host.writeSetting('apiDomain', '2');

      final declarations = host.declarations;
      expect(declarations.map((d) => d.key),
          ['refreshDomainsOnStart', 'apiDomain', 'customHost']);
      expect(host.valueOf(declarations[0]), isTrue); // 声明的 default
      expect(host.valueOf(declarations[1]), '2'); // 用户存的值
      expect(sourceSettingSelectLabel(declarations[1], '2'), '2');
      expect(host.valueOf(declarations[2]), ''); // 没有 default 的 input
    });

    test('不是 JS 源的 key 返回 null（声明式源不会被误认成 JS 源）', () {
      expect(jsSourceSettingsHost('custom_mydeclarative'), isNull);
      expect(jsSourceSettingsHost('custom_js_'), isNull);
      expect(jsSourceSettingsHost('jm'), isNull);
      expect(jsSourceSettingsHost(_prefixedKey), isA<JsSourceSettingsHost>());
    });
  });

  group('运行期 load_setting 与面板口径一致', () {
    Object? load(
      String settingKey, {
      Map<String, dynamic> initial = const {},
    }) {
      final cache = <String, dynamic>{
        if (initial.isNotEmpty) 'settings': Map<String, dynamic>.of(initial),
      };
      return handleStorageMessage(
        {'method': 'load_setting', 'key': _jsKey, 'settingKey': settingKey},
        dataOf: (_) => cache,
        declaredSettingsOf: (_) => JsSources.index[_jsKey]!.declaredSettings,
        persist: (_, __) {},
      );
    }

    test('没存过：select 取第一个选项、switch 取声明的 default、input 取空串',
        () {
      expect(load('apiDomain'), '1');
      expect(load('refreshDomainsOnStart'), isTrue);
      expect(load('customHost'), '');
    });

    test('存过：返回用户值', () {
      expect(load('apiDomain', initial: {'apiDomain': '2'}), '2');
    });

    test('声明里根本没有这个键：仍然抛错（不静默返回 null）', () {
      // 消息前缀必须精确是 `Setting not found: <key>`：归因层
      // （`load_outcome.dart` 的 `looksLikeStaleSettingDeclaration`）靠它把这类
      // 失败归成「设置声明与安装记录不一致」并给「重新安装」的出路。
      // 括号里的诊断后缀（这份记录里有哪些键）是后加的，只用于排查。
      expect(
        () => load('noSuchSetting'),
        throwsA(isA<StateError>()
            .having((error) => error.message, 'message',
                startsWith('Setting not found: noSuchSetting'))
            .having((error) => error.message, 'message',
                contains('apiDomain'))),
      );
    });
  });

  group('设置页按源类型分流', () {
    setUp(() {
      // 让 R18 内置源可见，保证内置源面板完整渲染（本组的"零变化"前提）。
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();
    });

    Future<void> pumpSettingsPage(WidgetTester tester) async {
      tester.view.physicalSize = const Size(900, 3000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const MaterialApp(
          home: Scaffold(
              body: SingleChildScrollView(child: ComicSourcesSettings()))));
      await tester.pumpAndSettle();
    }

    Future<void> expand(WidgetTester tester, String title) async {
      final tile = find.text(title).last;
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pumpAndSettle();
    }

    testWidgets('内置源仍然是原来的定制面板（Picacg 的 API 分流 / 图片品质在）',
        (tester) async {
      await pumpSettingsPage(tester);
      await expand(tester, 'Picacg');
      expect(find.text('API分流'), findsOneWidget);
      expect(find.text('站点图片品质'), findsOneWidget);
      expect(find.text('立即尝试签到'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('JS 源：venera 风格的设置项出现在它自己的展开区里', (tester) async {
      JsSources.installStoreForTesting(JsSourceStore(root));
      ComicSource.sources.add(ComicSource.named(
        key: _prefixedKey,
        name: '自定-JM 测试源',
        requiresLogin: false,
      ));
      await pumpSettingsPage(tester);
      await expand(tester, '自定-JM 测试源');
      // 源声明的三项按声明顺序渲染。
      expect(find.text('Refresh Domain List on Startup'), findsOneWidget);
      expect(find.text('Api Domain'), findsOneWidget);
      expect(find.text('自定义域名'), findsOneWidget);
      // 内置源的面板项不会串到非内置源这边。
      expect(find.text('API分流'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('声明式源（custom_）不假装有设置', (tester) async {
      ComicSource.sources.add(ComicSource.named(
        key: 'custom_download',
        name: '自定-声明式',
        requiresLogin: false,
      ));
      await pumpSettingsPage(tester);
      await expand(tester, '自定-声明式');
      expect(find.text('该源没有提供可调整的设置'), findsNothing);
      expect(find.text('Refresh Domain List on Startup'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    test('nonBuiltInSettingsHostFor：JS 源给 host，声明式与内置源给 null', () {      expect(
          nonBuiltInSettingsHostFor(
              ComicSource.named(key: _prefixedKey, name: 'x')),
          isA<JsSourceSettingsHost>());
      expect(
          nonBuiltInSettingsHostFor(
              ComicSource.named(key: 'custom_x', name: 'y')),
          isNull);
      expect(nonBuiltInSettingsHostFor(ComicSource.named(key: 'jm', name: 'z')),
          isNull);
    });
  });

  group('账号页：JS 源的登录态判据', () {
    // venera 把账号区按「有没有登着」分成两类 ListTile。本仓账号页的自定源块
    // 复用漫画源页那套「入口行 + 退出登录行」（`SourceActions.loginTile`）。
    // 判据是 `sourceAccountLoggedIn`：只看 `data['token']` 会让「源自己登着、
    // 镜像没写」的 JS 源显示成「未登录」，这里锁住修正后的口径。
    //
    // ⚠️ 2026-12-12 用户追加要求（原话「绅士登录后没有退出登录功能吗」）：
    // 已登录的自定源**必须**给「退出登录」。所以「登录入口行」与「退出登录行」
    // 现在**同时存在**（前者是"再登一次/换号"的入口，后者才是解绑凭据的动作），
    // 与本组旧断言（当时还没有退出登录功能）相反。
    Future<void> pumpAccountsPage(WidgetTester tester) async {
      tester.view.physicalSize = const Size(500, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const MaterialApp(home: AccountsPage()));
      await tester.pumpAndSettle();
    }

    /// 与真实 JS 源一致：账号页按 `source.account != null` 列源。
    ///
    /// 用一个**唯一**的源名：内置源的名字（如「禁漫」）会同时出现在多条
    /// 用例里，按文字定位容易抓到别的源。
    void addJsSource() => ComicSource.sources.add(ComicSource.named(
          key: _prefixedKey,
          name: '设置面板测试源',
          requiresLogin: false,
          account: AccountConfig(
            login: (username, password) async => const Res(true),
            logout: () async {},
          ),
        ));

    /// 该源**自定源整块**内部的所有文字（避免抓到其它源的同名行）。
    ///
    /// ⚠️ 2026-12-10 起账号页里的自定源按用户要求**完整套用漫画源页样式**：标题行 +
    /// 「登录 >」一行 + 源自己声明的设置项。本次又补了「退出登录」行（用户要求：
    /// 登录后必须能退出）。
    Finder ofSource(String text) => find.descendant(
          of: find.ancestor(
              of: find.text('设置面板测试源'), matching: find.byType(Column)).first,
          matching: find.text(text),
        );

    /// 该源自定源块里的「登录 >」入口行。
    Finder entryOfSource() => find.descendant(
          of: find.byKey(AccountsPageKeys.block(_prefixedKey)),
          matching: find.widgetWithText(ListTile, '登录'),
        );

    /// 该源自定源块里的「退出登录」行。
    Finder logoutOfSource() => find.descendant(
          of: find.byKey(AccountsPageKeys.block(_prefixedKey)),
          matching: find.widgetWithText(ListTile, '退出登录'),
        );

    testWidgets('源侧有 account 数据即算已登录：入口行显示已登录，并给出「退出登录」',
        (tester) async {
      JsSources.installStoreForTesting(JsSourceStore(root));
      addJsSource();
      // 只有源侧的 account，没有本仓镜像的 token。
      JsSources.dataOf(_jsKey)['account'] = ['user', 'pwd'];
      await pumpAccountsPage(tester);
      expect(find.text('设置面板测试源'), findsOneWidget);
      // 源入口那一行仍在（那是"点进去登录"的入口，与登录态无关）。
      expect(entryOfSource(), findsOneWidget);
      // 判据包含源侧数据：只看本地 token 时这里会显示「未登录」。
      expect(ofSource('已登录'), findsOneWidget);
      // 已登录 → 必须有退出登录入口，否则用户没有任何办法解绑凭据。
      expect(logoutOfSource(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('两边都没有登录数据时，自定源给的仍是「登录 >」入口且显示未登录', (tester) async {
      JsSources.installStoreForTesting(JsSourceStore(root));
      addJsSource();
      await pumpAccountsPage(tester);
      expect(entryOfSource(), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(AccountsPageKeys.block(_prefixedKey)),
          matching: find.text('未登录'),
        ),
        findsOneWidget,
      );
      expect(logoutOfSource(), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
