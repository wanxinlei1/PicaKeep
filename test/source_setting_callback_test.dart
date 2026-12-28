// 任务 120：JS 源 `callback` 类型设置项——安装期探测 + 运行期执行通道 + 面板渲染。
//
// ## 为什么要用假引擎
//
// `flutter_qjs` 的原生库在测试环境不可用（`source_settings_wiring_test.dart` 也
// 因此只覆盖宿主直写那条路）。这里把 `JsEngineHost` 子类化，把 `eval` 换成可编程
// 的假实现，于是「探测有 / 没有 / 探测本身抛错」「调用成功 / 返回 Promise / 抛错 /
// 永不返回」这些路径都能在纯 Dart 下跑到，不需要真引擎。
//
// 假引擎按 `eval` 的 `name` 分派：探测用 `settingCallbackProbeEvalName`
// （`sources.dart`），调用用 `settingCallbackCallEvalName`（`settings_bridge.dart`）。
// 这两个名字是公开常量，改动时测试会立刻发现。
//
// ## 覆盖的判据
//
// 1. `hasCallback` 三态解析（true / false / 缺失 / 脏值）与「非 callback 类型」；
// 2. 探测脚本把设置键当**字符串下标**取（键里带 `.` 也不会拼坏 JS）；
// 3. 调用成功、函数不存在、探测失败仍尝试调用、超时、抛错、引擎起不来；
// 4. 面板：按钮文案取 `buttonText`、执行中显示进度并禁用、成功 / 失败都有提示、
//    明确探测到「没有函数」时不渲染。

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/settings_bridge.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/components/source_settings_list.dart';
import 'package:picakeep/foundation/source_setting_declaration.dart';
import 'package:picakeep/foundation/source_settings_host.dart';
import 'package:picakeep/network/res.dart';

const String _jsKey = 'js_callback_test';

/// 可编程的假引擎：只实现 `eval`，按名字分派探测与调用两条路径。
class _FakeHost extends JsEngineHost {
  _FakeHost() : super(sourceKey: _jsKey);

  /// 探测返回什么（`hasCallback`）。
  bool probeResult = false;

  /// 探测本身抛错（模拟 `settings` 是会抛错的 getter）。
  bool throwOnProbe = false;

  /// 调用的结果；null 表示"调用抛错"。
  Object? Function()? callResult;

  int probeCount = 0;
  int callCount = 0;

  /// 最近一次探测的源码（用来断言设置键是按字符串下标取的）。
  String? lastProbeCode;

  @override
  Object? eval(String code, {String name = '<eval>'}) {
    switch (name) {
      case settingCallbackProbeEvalName:
        probeCount++;
        lastProbeCode = code;
        if (throwOnProbe) throw JsSourceError('settings getter 抛错');
        return probeResult;
      case settingCallbackCallEvalName:
        callCount++;
        final call = callResult;
        if (call == null) throw JsSourceError('源函数抛错');
        return call();
      default:
        throw StateError('假引擎收到未预期的 eval：$name');
    }
  }
}

/// 把假引擎挂成「已建好引擎的运行时」，`invokeSettingCallback` 会直接拿到它
/// （`runtimeFor` 对已存在的运行时不会去建真引擎）。
void _installRuntime(_FakeHost host) {
  JsSources.runtimes[_jsKey] = JsSourceRuntime(
    record: JsSourceRecord(
      key: _jsKey,
      name: '回调测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
    ),
    host: host,
    store: JsSourceStore(Directory.systemTemp),
  );
}

/// 面板用的内存 host：`invokeCallback` 的结果与耗时都可由用例控制。
class _CallbackHost extends SourceSettingsHost {
  _CallbackHost(this.declared) : super(sourceLabel: 'custom_js_fake');

  final Map<String, Map<String, dynamic>> declared;

  /// 每次 `invokeCallback` 返回什么（默认成功）。
  Res<bool> result = const Res(true);

  /// 非空时 `invokeCallback` 会等它完成——用来观察"执行中"的界面。
  Completer<void>? gate;

  final List<String> invoked = [];

  @override
  Map<String, Map<String, dynamic>> get declaredSettings => declared;

  @override
  Map<String, dynamic> get savedSettings => const {};

  @override
  Future<void> writeSetting(String key, Object? value) async {}

  @override
  Future<Res<bool>> invokeCallback(String settingKey) async {
    invoked.add(settingKey);
    final pending = gate;
    if (pending != null) await pending.future;
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    JsSources.runtimes.remove(_jsKey)?.dispose();
  });

  group('hasCallback 三态解析', () {
    test('true → 画按钮；false → 跳过；缺失（老源）→ 仍然画', () {
      final declarations = parseSourceSettings({
        'withFn': {
          'title': '刷新域名列表',
          'type': 'callback',
          'buttonText': '刷新',
          'hasCallback': true,
        },
        'withoutFn': {'title': '空回调', 'type': 'callback', 'hasCallback': false},
        'legacy': {'title': '老安装的源', 'type': 'callback'},
      });
      expect(declarations.map((d) => d.canInvokeCallback).toList(),
          [true, false, true]);
      // 三态必须能区分：false 是"确定没有"，null 是"不知道"。
      expect(declarations[0].hasCallback, isTrue);
      expect(declarations[1].hasCallback, isFalse);
      expect(declarations[2].hasCallback, isNull);
    });

    test('脏值（"true" / 1）当"不知道"，不猜成真也不猜成假', () {
      final declarations = parseSourceSettings({
        'a': {'title': 'a', 'type': 'callback', 'hasCallback': 'true'},
        'b': {'title': 'b', 'type': 'callback', 'hasCallback': 1},
      });
      expect(declarations.map((d) => d.hasCallback).toList(), [null, null]);
      // 不知道 → 乐观渲染（老源同理）。
      expect(declarations.map((d) => d.canInvokeCallback).toList(), [true, true]);
    });

    test('非 callback 类型即使带 hasCallback 也不当回调项', () {
      final declaration = parseSourceSettings({
        'sw': {'title': '开关', 'type': 'switch', 'hasCallback': true},
      }).single;
      expect(declaration.canInvokeCallback, isFalse);
    });
  });

  group('安装期探测 probeSettingCallback', () {
    test('源上有函数 → true；没有 → false', () {
      final host = _FakeHost();
      host.probeResult = true;
      expect(JsSources.probeSettingCallback(host, 'refreshDomains'), isTrue);
      host.probeResult = false;
      expect(JsSources.probeSettingCallback(host, 'refreshDomains'), isFalse);
      expect(host.probeCount, 2);
    });

    test('探测本身抛错 → null（"不知道"，不冒充"没有"）', () {
      final host = _FakeHost()..throwOnProbe = true;
      expect(JsSources.probeSettingCallback(host, 'refreshDomains'), isNull);
    });

    test('设置键按字符串下标取：键里带点号也不会拼坏 JS 表达式', () {
      final host = _FakeHost()..probeResult = true;
      JsSources.probeSettingCallback(host, 'weird.key"with-quote');
      // 键必须走 `settings["..."]`，而不是 `settings.weird.key...`——后者会被
      // 引擎的路径拆分当成多级属性，指向根本不存在的对象。
      expect(host.lastProbeCode, contains('settings["weird.key\\"with-quote"]'));
      // 只取布尔：源码里不能出现把函数本体带回来的写法。
      expect(host.lastProbeCode, contains('typeof item.callback === "function"'));
    });
  });

  group('运行期执行 invokeSettingCallback', () {
    test('函数存在：执行成功并返回 Res(true)', () async {
      final host = _FakeHost()
        ..probeResult = true
        ..callResult = () => null;
      _installRuntime(host);

      final result = await invokeSettingCallback(_jsKey, 'refreshDomains');
      expect(result.success, isTrue);
      expect(host.probeCount, 1);
      expect(host.callCount, 1);
    });

    test('源的 callback 是 async（返回 Promise）也能正确 await', () async {
      final host = _FakeHost()
        ..probeResult = true
        ..callResult = () => Future<void>.delayed(Duration.zero);
      _installRuntime(host);

      final result = await invokeSettingCallback(_jsKey, 'refreshDomains');
      expect(result.success, isTrue);
    });

    test('源上没有这个函数：明确报错，且根本不去调用', () async {
      final host = _FakeHost()..probeResult = false;
      _installRuntime(host);

      final result = await invokeSettingCallback(_jsKey, 'refreshDomains');
      expect(result.error, isTrue);
      expect(result.errorMessageWithoutNull, contains('没有可执行的函数'));
      expect(host.callCount, 0);
    });

    test('探测失败（getter 抛错）时仍然尝试调用：不把"不知道"当"没有"', () async {
      final host = _FakeHost()
        ..throwOnProbe = true
        ..callResult = () => null;
      _installRuntime(host);

      final result = await invokeSettingCallback(_jsKey, 'refreshDomains');
      expect(result.success, isTrue);
      expect(host.callCount, 1);
    });

    test('超时：源函数永不返回时按上限报错，不锁死调用方', () async {
      final host = _FakeHost()
        ..probeResult = true
        ..callResult = () => Completer<Object?>().future;
      _installRuntime(host);

      final result = await invokeSettingCallback(
        _jsKey,
        'refreshDomains',
        timeout: const Duration(milliseconds: 30),
      );
      expect(result.error, isTrue);
      expect(result.errorMessageWithoutNull, contains('超时'));
      // 文案必须只说"停止等待"，不能声称已经终止了源（Dart 侧没有中断手段）。
      expect(result.errorMessageWithoutNull, isNot(contains('已终止')));
    });

    test('执行抛错：转成可读的 Res.error，不向调用方冒异常', () async {
      final host = _FakeHost()
        ..probeResult = true
        ..callResult = null;
      _installRuntime(host);

      final result = await invokeSettingCallback(_jsKey, 'refreshDomains');
      expect(result.error, isTrue);
      expect(result.errorMessageWithoutNull, contains('执行'));
      expect(result.errorMessageWithoutNull, contains('源函数抛错'));
    });

    test('引擎起不来（未安装 / 未装载）时给明确原因', () async {
      JsSources.runtimes.remove(_jsKey);
      final result = await invokeSettingCallback(_jsKey, 'refreshDomains');
      expect(result.error, isTrue);
      // 不再只说「还没装载完成」：必须带上真实原因（未装载 / 未安装 / 引擎失败）
      // 与出路，用户才知道该重启还是该重装。
      expect(result.errorMessageWithoutNull, contains('引擎取不到'));
      expect(result.errorMessageWithoutNull, isNot(contains('未安装或初始化失败')),
          reason: '「未安装」与「初始化失败」是两种真相，不能糊成一句');
    });

    test('空设置键直接拒绝', () async {
      final result = await invokeSettingCallback(_jsKey, '');
      expect(result.error, isTrue);
      expect(result.errorMessageWithoutNull, contains('不能为空'));
    });

    test('面板走的 JsSourceSettingsHost.invokeCallback 会转到同一条通道', () async {
      final host = _FakeHost()
        ..probeResult = true
        ..callResult = () => null;
      _installRuntime(host);

      final result = await JsSourceSettingsHost(_jsKey).invokeCallback('dailyCheckIn');
      expect(result.success, isTrue);
      expect(host.callCount, 1);
    });
  });

  group('面板渲染 callback 项', () {
    Future<void> pump(WidgetTester tester, SourceSettingsHost host,
        {bool busy = false}) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SourceSettingsList(host: host, busy: busy),
          ),
        ),
      ));
      await tester.pumpAndSettle();
    }

    /// 让 SnackBar 自然消失，避免用例结束时留下悬挂的计时器。
    Future<void> settleSnackBar(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
    }

    Map<String, Map<String, dynamic>> declared({bool? hasCallback}) => {
          'refreshDomains': {
            'title': 'Refresh Domain List',
            'type': 'callback',
            'buttonText': 'Refresh',
            if (hasCallback != null) 'hasCallback': hasCallback,
          },
        };

    testWidgets('渲染标题 + 源声明的按钮文字，点击执行源函数并提示成功',
        (tester) async {
      final host = _CallbackHost(declared(hasCallback: true));
      await pump(tester, host);

      expect(find.text('Refresh Domain List'), findsOneWidget);
      expect(find.text('Refresh'), findsOneWidget);
      expect(
        find.ancestor(
            of: find.text('Refresh Domain List'), matching: find.byType(ListTile)),
        findsOneWidget,
      );

      await tester.tap(find.text('Refresh'));
      await tester.pumpAndSettle();
      expect(host.invoked, ['refreshDomains']);
      expect(find.text('「Refresh Domain List」已执行'), findsOneWidget);
      await settleSnackBar(tester);
    });

    testWidgets('源没声明 buttonText 时用「执行」', (tester) async {
      final host = _CallbackHost({
        'wipeCache': {'title': '清除全部缓存', 'type': 'callback'},
      });
      await pump(tester, host);
      expect(find.text('执行'), findsOneWidget);
    });

    testWidgets('老源（索引里没有 hasCallback）照常渲染按钮', (tester) async {
      // 这是本次改动最要紧的一条：老安装的源索引里没有这一位，但源文件里的函数
      // 本体还在。若这里不渲染，用户不重装源就永远用不到这个功能。
      final host = _CallbackHost(declared());
      await pump(tester, host);
      expect(find.text('Refresh'), findsOneWidget);
      expect(find.text('该源没有提供可调整的设置'), findsNothing);
    });

    testWidgets('安装期明确探到没有函数：不渲染（画了也点不动）', (tester) async {
      final host = _CallbackHost(declared(hasCallback: false));
      await pump(tester, host);
      expect(find.text('Refresh Domain List'), findsNothing);
      expect(find.text('Refresh'), findsNothing);
      // 全部项都被跳过时**什么都不画**（2026-12-12 用户要求去掉空提示灰字）。
      expect(find.text('该源没有提供可调整的设置'), findsNothing);
    });

    testWidgets('执行中显示进度并禁用按钮，完成后恢复', (tester) async {
      final host = _CallbackHost(declared(hasCallback: true));
      host.gate = Completer<void>();
      await pump(tester, host);

      await tester.tap(find.text('Refresh'));
      await tester.pump();
      // 执行中：按钮让位给进度圈，副标题说明在跑，避免用户以为没反应。
      expect(find.text('Refresh'), findsNothing);
      expect(find.text('正在执行…'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      host.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Refresh'), findsOneWidget);
      expect(find.text('正在执行…'), findsNothing);
      // 只执行一次（连点不会重复发起）。
      expect(host.invoked, ['refreshDomains']);
      await settleSnackBar(tester);
    });

    testWidgets('执行失败时给出可读原因', (tester) async {
      final host = _CallbackHost(declared(hasCallback: true))
        ..result = const Res.error('执行超时（30 秒）');
      await pump(tester, host);

      await tester.tap(find.text('Refresh'));
      await tester.pumpAndSettle();
      expect(find.textContaining('执行超时'), findsOneWidget);
      await settleSnackBar(tester);
    });

    testWidgets('busy 时按钮禁用', (tester) async {
      final host = _CallbackHost(declared(hasCallback: true));
      await pump(tester, host, busy: true);
      final button = tester.widget<TextButton>(find.byType(TextButton));
      expect(button.onPressed, isNull);
    });
  });
}
