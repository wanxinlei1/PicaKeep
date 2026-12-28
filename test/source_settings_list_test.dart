// 非内置源「venera 风格设置面板」的测试（组件 + 声明解析 + JS 源落盘）。
//
// 拆成两组，各自目的不同：
//
// 1. 解析 / 回退值（纯 Dart，无引擎）：venera 的默认值回退链是
//    `用户值 → default → 第一个选项 → 类型兜底`。这条链同时被"面板显示"和
//    "运行期 loadSetting"使用，错了的症状是「面板显示 A、源读到 B」，
//    必须在纯函数层就锁死。
//
// 2. 组件（widget）：select / switch / input 三种渲染 + 未知 type 不崩。
//
// 全程离线、不建 JS 引擎（`flutter_qjs` 的原生库在测试环境不可用）。JS 源的
// 落盘用内存里的 `SourceSettingsHost` 桩验证"面板改值 → 走 host 写入"，
// 真实落盘路径（`JsSourceSettingsHost`）另有一组不起引擎的用例。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/components/source_settings_list.dart';
import 'package:picakeep/foundation/source_setting_declaration.dart';
import 'package:picakeep/foundation/source_settings_host.dart';

/// 内存版 host：记录用户改动，可选让写入抛错（验证失败回滚）。
class _MemoryHost extends SourceSettingsHost {
  _MemoryHost(
    Map<String, Map<String, dynamic>> declared, {
    Map<String, dynamic>? saved,
    this.failWrites = false,
  })  : _declared = declared,
        _saved = Map<String, dynamic>.of(saved ?? const {}),
        super(sourceLabel: 'custom_js_fake');

  final Map<String, Map<String, dynamic>> _declared;
  final Map<String, dynamic> _saved;
  bool failWrites;

  /// 写入记录（键 → 值），用来断言写入的是"选项原始值"而不是显示文本。
  final List<(String, Object?)> writes = [];

  @override
  Map<String, Map<String, dynamic>> get declaredSettings => _declared;

  @override
  Map<String, dynamic> get savedSettings => Map<String, dynamic>.of(_saved);

  @override
  Future<void> writeSetting(String key, Object? value) async {
    if (failWrites) throw StateError('disk full');
    writes.add((key, value));
    if (value == null) {
      _saved.remove(key);
    } else {
      _saved[key] = value;
    }
  }
}

/// 真实源的典型声明（取自 `build/venera_backup/comic_source/*.js` 的取证结果）。
Map<String, Map<String, dynamic>> _realisticDeclared() => {
      'originalImage': {
        'title': '阅读显示原图',
        'type': 'switch',
        'default': false,
      },
      'imageQuality': {
        // picacg.js 的实际形态：只有 options，没有 default。
        'title': 'Image quality',
        'type': 'select',
        'options': [
          {'value': 'original'},
          {'value': 'low', 'text': '低画质'},
        ],
      },
      'base_url': {
        'title': 'API地址(地址末尾不要添加斜杠)',
        'type': 'input',
        'validator': null,
        'default': 'https://api.picacg.com',
      },
      'refreshDomains': {
        'title': 'Refresh Domain List',
        'type': 'callback',
        'buttonText': 'Refresh',
        // 安装期会被净化掉（函数无法序列化），这里模拟落盘后的形态。
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('声明解析与默认值回退', () {
    test('三种已知类型都解析出标题与类型，callback 也保留（是否渲染由面板决定）', () {
      final declarations = parseSourceSettings(_realisticDeclared());
      expect(declarations.map((d) => d.key).toList(),
          ['originalImage', 'imageQuality', 'base_url', 'refreshDomains']);
      expect(declarations.map((d) => d.type).toList(),
          ['switch', 'select', 'input', 'callback']);
      expect(declarations.first.title, '阅读显示原图');
      expect(declarations.last.buttonText, 'Refresh');
    });

    test('select 没有 default 时回退到第一个选项的原始值（venera 行为）', () {
      final declaration = parseSourceSettings(_realisticDeclared())
          .firstWhere((d) => d.key == 'imageQuality');
      // 用户没存过 → 面板与 loadSetting 都必须得到 'original'。
      expect(resolveSourceSettingValue(declaration, null), 'original');
      // 选项没写 text 时显示 value 本身。
      expect(sourceSettingSelectLabel(declaration, 'original'), 'original');
      expect(sourceSettingSelectLabel(declaration, 'low'), '低画质');
    });

    test('select 保存值命中选项时优先用保存值，未命中时显示原值而不是空', () {
      final declaration = parseSourceSettings(_realisticDeclared())
          .firstWhere((d) => d.key == 'imageQuality');
      expect(resolveSourceSettingValue(declaration, 'low'), 'low');
      // 源改过选项、用户存的是旧值：显示旧值，不要假装"没选过"。
      expect(sourceSettingSelectLabel(declaration, 'high'), 'high');
    });

    test('select 的选项原始值保留数字类型（写回时不能把它变成字符串）', () {
      final declarations = parseSourceSettings({
        'apiDomain': {
          'title': 'Api Domain',
          'type': 'select',
          'options': [
            {'value': 1},
            {'value': 2},
          ],
          'default': '2',
        },
      });
      final declaration = declarations.single;
      // default 写成字符串 '2'，命中数字选项 2 → 返回原始数字。
      expect(resolveSourceSettingValue(declaration, null), 2);
      expect(declaration.options.first.rawValue, 1);
    });

    test('switch 缺 default 时为 false；保存的旧形态 "1"/"0" 也认', () {
      final declaration = parseSourceSettings({
        'sw': {'title': '开关', 'type': 'switch'},
        'withDefault': {'title': '开关2', 'type': 'switch', 'default': true},
      });
      expect(resolveSourceSettingValue(declaration.first, null), isFalse);
      expect(resolveSourceSettingValue(declaration.last, null), isTrue);
      expect(resolveSourceSettingValue(declaration.first, '1'), isTrue);
      expect(resolveSourceSettingValue(declaration.first, '0'), isFalse);
    });

    test('input 缺 default 时为空串；数字保存值转成字符串显示', () {
      final declarations = parseSourceSettings({
        'empty': {'title': '空', 'type': 'input'},
        'number': {'title': '数字', 'type': 'input', 'default': 8080},
      });
      expect(resolveSourceSettingValue(declarations.first, null), '');
      expect(resolveSourceSettingValue(declarations.last, 9090), '9090');
      expect(sourceSettingSelectLabel(declarations.first, 1), '1');
    });

    test('缺 type 的声明项被跳过；未知 type 原样保留 type 字符串', () {
      final declarations = parseSourceSettings({
        'noType': {'title': '没有类型'},
        'weird': {'title': '怪类型', 'type': 'slider'},
      });
      expect(declarations.map((d) => d.key), ['weird']);
      expect(declarations.single.type, 'slider');
    });

    test('validator 是非法正则时返回 null（不在面板上炸掉）', () {
      final declaration = parseSourceSettings({
        'host': {'title': '域名', 'type': 'input', 'validator': '(?<bad'},
      }).single;
      expect(declaration.compiledValidator, isNull);
    });

    test('validator 是合法 JS 风格正则时能编译并命中', () {
      final declaration = parseSourceSettings({
        'url': {
          'title': '站点',
          'type': 'input',
          // 与 komga.js / kavita.js 一致：要求 http(s) 开头。
          'validator': r'^(https?:\/\/).+$',
        },
      }).single;
      final validator = declaration.compiledValidator;
      expect(validator, isNotNull);
      expect(validator!.hasMatch('https://example.com'), isTrue);
      expect(validator.hasMatch('example.com'), isFalse);
    });
  });

  group('SourceSettingsList 渲染', () {
    Future<void> pump(
      WidgetTester tester,
      _MemoryHost host, {
      void Function(Object error)? onError,
      Future<String?> Function(BuildContext, SourceSettingDeclaration, String)?
          onEditInput,
    }) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SourceSettingsList(
              host: host,
              onSaveError: onError,
              onEditInput: onEditInput,
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    testWidgets('select 渲染成 ListTile + 右侧下拉，选中后写入选项原始值',
        (tester) async {
      final host = _MemoryHost(_realisticDeclared());
      await pump(tester, host);
      // select 项：标题 + 当前值显示。
      expect(find.text('Image quality'), findsOneWidget);
      expect(find.text('original'), findsOneWidget);
      await tester.tap(find.text('original'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('低画质').last);
      await tester.pumpAndSettle();
      expect(host.writes, [('imageQuality', 'low')]);
      // 界面用的是朴素 ListTile，不是卡片 / 分组标题。
      expect(
        find.ancestor(
            of: find.text('Image quality'), matching: find.byType(ListTile)),
        findsOneWidget,
      );
    });

    testWidgets('switch 渲染成 ListTile + Switch，切换写入 bool', (tester) async {
      final host = _MemoryHost(_realisticDeclared());
      await pump(tester, host);
      expect(find.byType(Switch), findsOneWidget);
      // 不是 SwitchListTile：venera 的开关在最右，SwitchListTile 会随平台挪位置。
      expect(find.byType(SwitchListTile), findsNothing);
      await tester.tap(find.byType(Switch));
      await tester.pumpAndSettle();
      expect(host.writes, [('originalImage', true)]);
    });

    testWidgets('input 显示当前值，编辑确认后写入新值', (tester) async {
      final host = _MemoryHost(_realisticDeclared());
      await pump(tester, host, onEditInput: (context, declaration, current) {
        expect(current, 'https://api.picacg.com');
        return Future.value('https://example.org');
      });
      expect(find.text('https://api.picacg.com'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pumpAndSettle();
      expect(host.writes, [('base_url', 'https://example.org')]);
    });

    testWidgets('未知 type 跳过但不崩，其余项照常渲染', (tester) async {
      final host = _MemoryHost({
        'a': {'title': '正常开关', 'type': 'switch', 'default': true},
        'b': {'title': '怪类型', 'type': 'slider'},
        'c': {'title': '没有类型（安装期就被丢弃的情形）'},
        'd': {'title': '正常输入', 'type': 'input', 'default': 'x'},
      });
      await pump(tester, host);
      expect(tester.takeException(), isNull);
      expect(find.text('正常开关'), findsOneWidget);
      expect(find.text('正常输入'), findsOneWidget);
      expect(find.text('怪类型'), findsNothing);
      expect(find.text('没有类型（安装期就被丢弃的情形）'), findsNothing);
    });

    testWidgets('callback 类型：安装期明确探到没有函数时不渲染', (tester) async {
      // 2026-12-09 更新：面板现在能执行源的函数（见 77 计划 §12），判据从
      // 「callback 一律跳过」改成 `hasCallback` 三态：
      //   true  → 画按钮
      //   false → 跳过（画了也点不动）
      //   缺失  → 乐观画（老安装的源索引里没这一位，但函数本体还在 .js 里）
      // 所以这条用例固定用 `hasCallback: false` 表达「确定没有」。
      // 老源（缺失）必须渲染的正向用例在 `source_setting_callback_test.dart`。
      final host = _MemoryHost({
        'refresh': {
          'title': 'Refresh Domain List',
          'type': 'callback',
          'buttonText': 'Refresh',
          'hasCallback': false,
        },
      });
      await pump(tester, host);
      expect(find.text('Refresh Domain List'), findsNothing);
      expect(find.text('Refresh'), findsNothing);
      // 全部项都被跳过时**什么都不画**（2026-12-12 用户要求去掉那句
      // 「该源没有提供可调整的设置」灰字：源本来就没有设置，这句话是噪音）。
      expect(find.text('该源没有提供可调整的设置'), findsNothing);
    });

    testWidgets('没有任何设置项时默认什么都不画（不留空提示）', (tester) async {
      await pump(tester, _MemoryHost(const {}));
      expect(find.text('该源没有提供可调整的设置'), findsNothing);
      // 也不该留下占位的说明块（旧的 24dp 上下内边距 + 灰字）。
      expect(find.textContaining('设置'), findsNothing);
    });

    testWidgets('调用方显式传 emptyHint 时仍然显示（参数能力保留）', (tester) async {
      // 组件层只是把「默认」改成不画；需要一句说明的调用方仍然可以要。
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SourceSettingsList(
              host: _MemoryHost(const {}),
              emptyHint: '这个源现在没有可调整的设置项',
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('这个源现在没有可调整的设置项'), findsOneWidget);
    });

    testWidgets('写入失败：回调收到错误，输入框显示回滚到旧值', (tester) async {
      final host = _MemoryHost(
        _realisticDeclared(),
        failWrites: true,
      );
      Object? reported;
      await pump(
        tester,
        host,
        onError: (error) => reported = error,
        onEditInput: (context, declaration, current) =>
            Future.value('https://broken.example'),
      );
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pumpAndSettle();
      expect(reported, isA<StateError>());
      // 没存进去就不能停在新值上。
      expect(find.text('https://broken.example'), findsNothing);
      expect(find.text('https://api.picacg.com'), findsOneWidget);
    });

    testWidgets('busy 时所有控件禁用', (tester) async {
      final host = _MemoryHost(_realisticDeclared());
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SourceSettingsList(host: host, busy: true),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(find.byType(Switch)).onChanged, isNull);
      expect(
        tester
            .widget<IconButton>(
                find.widgetWithIcon(IconButton, Icons.edit))
            .onPressed,
        isNull,
      );
    });

    testWidgets('大字号 + 窄屏不出异常', (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final host = _MemoryHost(_realisticDeclared());
      await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.8)),
          child: child!,
        ),
        home: Scaffold(
          body: SingleChildScrollView(child: SourceSettingsList(host: host)),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('默认输入对话', () {
    testWidgets('validator 不命中时留在对话里并提示，命中后才关闭', (tester) async {
      final declaration = parseSourceSettings({
        'url': {
          'title': '站点地址',
          'type': 'input',
          'validator': r'^https?://.+$',
        },
      }).single;
      String? result;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () async {
              result = await defaultSourceSettingInputDialog(
                  context, declaration, '');
            },
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('站点地址'), findsOneWidget);
      // 'example.com' 不满足 http(s) 前缀：不关闭，给出提示。
      await tester.enterText(find.byType(TextField), 'example.com');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(find.text('格式不符合该源的要求'), findsOneWidget);
      expect(result, isNull);
      // 改成合法地址后可以关掉。
      await tester.enterText(find.byType(TextField), 'https://example.com');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(result, 'https://example.com');
    });
  });

  group('未装载 / 未安装的场景', () {
    test('声明为空时 declarations 为空（面板显示空提示，不抛错）', () {
      final host = _MemoryHost(const {});
      expect(host.declarations, isEmpty);
    });

    test('保存值为 null 的键按声明默认值参与回退', () {
      final host = _MemoryHost(_realisticDeclared(), saved: {'base_url': null});
      final declaration = host.declarations.firstWhere((d) => d.key == 'base_url');
      expect(host.valueOf(declaration), 'https://api.picacg.com');
    });
  });
}

