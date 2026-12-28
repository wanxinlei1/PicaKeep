// 「设置声明装上了却读不到」的回归测试。
//
// ## 事故背景（真机复现）
//
// 用户在设置里**删除源 → 重新安装**之后，进入该源登录页仍然看到：
//
//   该源的设置声明与安装记录不一致（源请求了未登记的设置项），导致引擎无法初始化
//   请在「设置 → 漫画源」重新安装该源
//
// 页面确实是账密表单（源声明了 `login`），所以源文件本身是好的、`settings` 声明
// 也确实写在源里（`wnacg.js` 是 getter，`jm.js` 是类字段）。坏的是**安装记录**：
//
// - 旧安装流程用 `if (rawSettings is Map)` 读声明，读不到就**静默跳过**，把空表
//   写进索引并报「安装成功」；
// - 索引里那份声明是运行期 `load_setting` 的**唯一**回退依据
//   （`storage_handlers.dart`）。空声明 = 源 `init()` 里的 `loadSetting(...)`
//   必抛 `Setting not found`，引擎永远建不起来；
// - 而界面据此提示「重新安装该源」——重装只是再走一遍同一条路径，于是用户陷入
//   「重装也修不好」的死循环。
//
// ## 本文件守什么
//
// 1. **不可再写出坏索引**：读不到完整声明时 `normalizeDeclaredSettings` 明确返回
//    null，安装期据此中止，不会留下「声明为空」的记录；
// 2. **老坏索引能自愈**：`load_setting` 发现声明残缺时，从源文本（或活着的引擎）
//    把声明读回来并写回索引，用户无需重装；
// 3. **错误信息能分辨真相**：三种「Setting not found」各自带上具体原因，
//    日志里不再只有一句话；
// 4. **静态解析认得出真实源的三种写法**：类字段、getter、带注释/粗尾逗号。
//
// 不建 JS 引擎（`flutter_qjs` 原生库在测试环境不可用），所以第 1 条的「读不到」
// 用 `normalizeDeclaredSettings(null)` 直接表达——它就是引擎读到 `undefined`
// 时 `_readSettingsValue` 的返回值。

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/comic_source/js_source/engine.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/storage_handlers.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/source_setting_declaration.dart';

const String _jsKey = 'wnacgrecovery';

/// `wnacg.js` 真实 `settings` 的形态（getter + 局部变量 + 注释 + 粗尾逗号）。
///
/// 逐字来自 `wnacg.js:762-797`：这里保留它的每一处「非 JSON」写法，正是为了
/// 证明静态解析器能吃掉它们——少一处，自愈就会在生产里静默失效。
const String _wnacgLikeSource = r'''
class Wnacg extends ComicSource {
    name = "紳士漫畫"

    key = "wnacg"

    static domains = [];

    get baseUrl() {
        let selection = this.loadSetting('domainSelection')
        return `https://${selection}`
    }

    async init() {
        if (this.loadSetting('refreshDomainsOnStart')) await this.refreshDomains(false)
    }

    get settings() {
        // 动态生成选项，总是保留 Custom Domain (0)，然后根据 Wnacg.domains 数量添加选项
        let domainOptions = [{ value: '0', text: 'Custom Domain' }]
        for (let i = 0; i < Wnacg.domains.length; i++) {
            domainOptions.push({
                value: String(i + 1),
                text: Wnacg.domains[i]
            })
        }

        return {
            refreshDomains: {
                title: "Refresh Domain List",
                type: "callback",
                buttonText: "Refresh",
                callback: () => this.refreshDomains(true)
            },
            refreshDomainsOnStart: {
                title: "Refresh Domain List on Startup",
                type: "switch",
                default: true,
            },
            domainSelection: {
                title: "Domain Selection",
                type: "select",
                options: domainOptions,
                default: "0",
            },
            domain0: {
                title: "Custom Domain",
                type: "input",
                validator: String.raw`^(?!:\/\/)(?=.{1,253})([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$`,
                default: 'wnacg.com',
            },
        }
    }

    translation = {
        'zh_CN': {
            'Refresh Domain List': '刷新域名列表',
        },
    }
}
''';

/// `jm.js` 形态：`settings` 是**类字段**（不是 getter），带 callback 函数。
const String _jmLikeSource = '''
class Jm extends ComicSource {
    name = "禁漫天堂"
    key = "jm"

    settings = {
        refreshDomains: {
            title: "Refresh Domain List",
            type: "callback",
            buttonText: "Refresh",
            callback: () => this.refreshApiDomains(true)
        },
        refreshDomainsOnStart: {
            title: "Refresh Domain List on Startup",
            type: "switch",
            default: true,
        },
        apiDomain: {
            title: "Api Domain",
            type: "select",
            options: [
                { value: '1' },
                { value: '2' },
            ],
            default: "1",
        },
    }
}
''';

/// `refreshDomainsOnStart` 的索引形态（每份声明都必须含这一项）。
Map<String, dynamic> _onStart() => {
      'title': 'Refresh Domain List on Startup',
      'type': 'switch',
      'default': true,
    };

JsSourceRecord _record(Map<String, Map<String, dynamic>> declared) =>
    JsSourceRecord(
      key: _jsKey,
      name: '紳士漫畫',
      version: '1.0.6',
      minAppVersion: '1.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      declaredSettings: declared,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('js_declared_settings_');
    JsSources.installStoreForTesting(JsSourceStore(root));
  });

  tearDown(() async {
    JsSources.index.remove(_jsKey);
    JsSources.resetStoreForTesting();
    if (await root.exists()) await root.delete(recursive: true);
  });

  group('安装期：读不到完整声明时绝不能写出坏索引', () {
    test('读到 undefined / null → 判为不可用（旧代码会静默写成空表）', () {
      expect(JsSources.normalizeDeclaredSettings(null), isNull);
    });

    test('读到空对象 → 判为不可用', () {
      expect(JsSources.normalizeDeclaredSettings(<Object?, Object?>{}), isNull);
    });

    test('读到非对象（数组 / 字符串）→ 判为不可用', () {
      expect(JsSources.normalizeDeclaredSettings(<Object?>[1, 2]), isNull);
      expect(JsSources.normalizeDeclaredSettings('settings'), isNull);
    });

    test('某一项不是对象或没有 type → 整份作废（局部接受会留下缺项声明）', () {
      expect(
          JsSources.normalizeDeclaredSettings(<Object?, Object?>{
            'refreshDomainsOnStart': _onStart(),
            'broken': 'switch', // 不是对象
          }),
          isNull);
      expect(
          JsSources.normalizeDeclaredSettings(<Object?, Object?>{
            'refreshDomainsOnStart': _onStart(),
            'noType': <Object?, Object?>{'title': '缺 type'},
          }),
          isNull);
    });

    test('字面量 Object() 不会被当成「不可序列化」整项丢掉（const 诱饵陷阱）', () {
      // 净化函数的「丢弃」标记若是 `static const Object()`，Dart 的 const 规范化
      // 会让源声明里任何一个字面量 Object() 与它 identical，从而被整项误删。
      // 这条用例锁住那个曾经真实存在的陷阱。
      final normalized =
          JsSources.normalizeDeclaredSettings(<Object?, Object?>{
        'refreshDomainsOnStart': _onStart(),
        'decoy': <Object?, Object?>{
          'title': Object(),
          'type': 'input',
        },
      });
      expect(normalized, isNotNull);
      expect(normalized!.keys, containsAll(<String>['refreshDomainsOnStart', 'decoy']));
      // Object() 本身无法序列化，只该丢**这个字段**，不该丢整项。
      expect(normalized['decoy']!['type'], 'input');
    });

    test('完整声明原样接受，并保留 callback 项（函数本体在净化时被丢掉）', () {
      final raw = <Object?, Object?>{
        'refreshDomains': <Object?, Object?>{
          'title': 'Refresh Domain List',
          'type': 'callback',
          'buttonText': 'Refresh',
          'callback': Object(), // 引擎读函数时拿到的是 _JSFunction，同样不可序列化
        },
        'refreshDomainsOnStart': _onStart(),
      };
      final normalized = JsSources.normalizeDeclaredSettings(raw);
      expect(normalized, isNotNull);
      expect(normalized!.keys,
          containsAll(<String>['refreshDomains', 'refreshDomainsOnStart']));
      expect(normalized['refreshDomains']!['type'], 'callback');
      // 没有引擎时不能探测 hasCallback，写入 false 会永久关掉面板按钮。
      expect(normalized['refreshDomains']!.containsKey('hasCallback'), isFalse);
    });
  });

  group('静态解析：从源文本里认出真实源的声明写法', () {
    test('getter 形态（wnacg.js）：局部变量、注释、String.raw 正则、粗尾逗号', () {
      final parsed = parseDeclaredSettingsFromSource(_wnacgLikeSource);
      expect(parsed, isNotNull);
      final normalized = JsSources.normalizeDeclaredSettings(parsed);
      expect(normalized, isNotNull);
      expect(normalized!.keys, <String>[
        'refreshDomains',
        'refreshDomainsOnStart',
        'domainSelection',
        'domain0',
      ]);
      expect(normalized['refreshDomainsOnStart']!['type'], 'switch');
      expect(normalized['refreshDomainsOnStart']!['default'], isTrue);
      // `domainSelection.options` 指向 getter 里的局部变量 `domainOptions`。
      // 静态解析只认字面量初值：循环 grow 出来的部分拿不到，但「Custom Domain」
      // 这一项在，足够让面板显示当前值、让 select 有选项可用。
      final options = normalized['domainSelection']!['options'];
      expect(options, isA<List>());
      if (options is List) {
        expect(options, isNotEmpty);
        expect((options.first as Map)['value'], '0');
      }
      expect(normalized['domain0']!['default'], 'wnacg.com');
    });

    test('类字段形态（jm.js）', () {
      final parsed = parseDeclaredSettingsFromSource(_jmLikeSource);
      expect(parsed, isNotNull);
      final normalized = JsSources.normalizeDeclaredSettings(parsed);
      expect(normalized, isNotNull);
      expect(normalized!.keys,
          <String>['refreshDomains', 'refreshDomainsOnStart', 'apiDomain']);
      expect(normalized['apiDomain']!['default'], '1');
    });

    test('`this.settings = null` 这类重新赋值不当成声明', () {
      const source = '''
class Broken extends ComicSource {
    key = "broken"
    constructor() { this.settings = null }
}
''';
      expect(parseDeclaredSettingsFromSource(source), isNull);
    });

    test('找不到 settings / 解析结果为空 → 返回 null（不拿假声明覆盖索引）', () {
      expect(parseDeclaredSettingsFromSource('class X extends ComicSource {}'), isNull);
      expect(
          parseDeclaredSettingsFromSource(
              'class X { settings = {} }'),
          isNull);
    });
  });

  group('运行期 load_setting：坏索引自愈 + 三种真相可分辨', () {
    /// 装一份**残缺**索引（模拟旧版本安装留下的坏记录）。
    void installBrokenIndex() {
      JsSources.index[_jsKey] = _record(const {});
      JsSources.primeSourceTextForTesting(_jsKey, _wnacgLikeSource);
    }

    /// 用与 `_dispatch` 完全相同的方式调用宿主存储方法。
    Object? load(String settingKey) => handleStorageMessage(
          {'method': 'load_setting', 'key': _jsKey, 'settingKey': settingKey},
          dataOf: (key) => JsSources.dataOf(key),
          declaredSettingsOf: (key) => JsSources.index[key]?.declaredSettings ?? const {},
          persist: (_, __) {},
          recoverDeclaredSettings: JsSources.recoverDeclaredSettings,
        );

    test('声明为空的老索引：load_setting 自动从源文件恢复并能取到值', () {
      installBrokenIndex();
      expect(JsSources.index[_jsKey]!.declaredSettings, isEmpty);

      // 修复前：这里抛 `Setting not found: refreshDomainsOnStart`，源 init() 崩，
      // 引擎建不起来，用户看到「设置声明与安装记录不一致」。
      expect(load('refreshDomainsOnStart'), isTrue);

      // 恢复后必须**写回索引**，否则下一次建引擎还会读到空表。
      expect(JsSources.index[_jsKey]!.declaredSettings.keys,
          containsAll(<String>['refreshDomainsOnStart', 'domainSelection', 'domain0']));
      // 再读一次走的是正常路径（不再需要自愈），值必须稳定。
      expect(load('domain0'), 'wnacg.com');
    });

    test('自愈后用户存过的值仍然优先', () {
      installBrokenIndex();
      JsSources.dataOf(_jsKey)['settings'] = <String, dynamic>{'domain0': 'mirror.example'};
      expect(load('domain0'), 'mirror.example');
    });

    test('无法自愈（没有源文本）时抛出带真相的错误，而不是静默返回默认值', () {
      JsSources.index[_jsKey] = _record(const {});
      expect(
        () => load('refreshDomainsOnStart'),
        throwsA(isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('没有任何设置声明'),
        )),
      );
    });

    test('声明非空但没有这一项：错误里写清有哪几项（用于分辨「装了别的源」）', () {
      JsSources.index[_jsKey] = _record(<String, Map<String, dynamic>>{
        'refreshDomainsOnStart': _onStart(),
      });
      expect(
        () => load('domainSelection'),
        throwsA(isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('Setting not found: domainSelection'), contains('refreshDomainsOnStart')),
        )),
      );
    });

    test('声明在但算不出生效值（select 无 default 无选项）：错误里带上原始声明', () {
      JsSources.index[_jsKey] = _record(<String, Map<String, dynamic>>{
        'refreshDomainsOnStart': _onStart(),
        'domainSelection': {'title': 'Domain Selection', 'type': 'select'},
      });
      expect(
        () => load('domainSelection'),
        throwsA(isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('Setting not found: domainSelection'), contains('select')),
        )),
      );
    });

    test('完整索引不该触发自愈（不读源文本、不改索引对象）', () {
      final declared = <String, Map<String, dynamic>>{
        'refreshDomainsOnStart': _onStart(),
      };
      JsSources.index[_jsKey] = _record(declared);
      var recoveryCalls = 0;
      final value = handleStorageMessage(
        {'method': 'load_setting', 'key': _jsKey, 'settingKey': 'refreshDomainsOnStart'},
        dataOf: (key) => JsSources.dataOf(key),
        declaredSettingsOf: (key) => JsSources.index[key]?.declaredSettings ?? const {},
        persist: (_, __) {},
        // 用旧的记录：若不完整才应调用。
        recoverDeclaredSettings: (key) {
          recoveryCalls++;
          return null;
        },
      );
      // 这份声明不完整（缺 type 之外还有别的键？），这里只断言「能解析出值就
      // 不进入自愈」——值取到了就说明没有回退到恢复逻辑。
      expect(value, isTrue);
      expect(recoveryCalls, 0);
    });
  });

  group('声明完整性判定与安装期同口径', () {
    test('isDeclaredSettingsIncomplete 与 normalizeDeclaredSettings 判定一致', () {
      final complete = <String, Map<String, dynamic>>{'refreshDomainsOnStart': _onStart()};
      expect(isDeclaredSettingsIncomplete(const {}), isTrue);
      expect(isDeclaredSettingsIncomplete(complete), isFalse);
      expect(
          isDeclaredSettingsIncomplete(<String, Map<String, dynamic>>{
            'noType': <String, dynamic>{'title': 'x'},
          }),
          isTrue);
    });

    test('解析器与 loadSetting 用的是同一套：能解析出的项都有非空 type', () {
      final normalized = JsSources.normalizeDeclaredSettings(
          parseDeclaredSettingsFromSource(_wnacgLikeSource));
      final parsed = parseSourceSettings(normalized!);
      expect(parsed.length, normalized.length);
      expect(parsed.every((d) => d.type.isNotEmpty), isTrue);
    });
  });

  // ───────────────────────────────────────────────────────────────────
  // 回归：「源本来就没有 settings」不得被当成「读坏了」
  //
  // ## 真机事故（2026-12-12，两轮）
  //
  // 用户从源仓库逐个安装，`CCC追漫台` / `H-Comic` / `hitomi.la` 等 9 个源全部失败，
  // 日志只有一句「设置声明读到 0 项 → 中止安装」。而它们**根本没有写 `settings`**
  // （`ccc.js` 31KB 里一处 settings 都没有），空表本来就是它们的正确记录。
  //
  // **第一版修法失败**：当时用 `"settings" in instance` 判断「源有没有这个属性」，
  // 但 `assets/js_source/init.js:701` 的 `ComicSource` **基类**有占位
  // `settings = null` —— 于是对该实例 `in` 永远成立，判据被基类占位骗过去，
  // 仍走「有声明但读不出来 → 中止」。重装日志里连新加的 info 都没出现。
  //
  // **正确判据是值**：占位是 `null`，子类没覆盖就一直 `null`。
  // 所以探测返回三态 `absent` / `present` / `broken`（见 `_settingsDeclarationState`）。
  // ───────────────────────────────────────────────────────────────────
  group('安装期：源本来就没有 settings / settings 声明为空', () {
    test('源没有设置项（基类 settings = null）→ 按空表安装，不中止', () async {
      final host = _SettingsFakeHost(
        settingsState: 'absent',
        settingsValue: null,
      );
      final result = await JsSources.collectDeclaredSettings(host);
      expect(result, isNotNull, reason: '不能因为「源没有设置项」就中止安装');
      expect(result, isEmpty);
    });

    test('源声明了 settings 但读到空对象 → 重读后仍空则接受为空表', () async {
      final host = _SettingsFakeHost(
        settingsState: 'present',
        settingsValue: <Object?, Object?>{}, // 稳定读到空对象
      );
      final result = await JsSources.collectDeclaredSettings(host);
      expect(result, isNotNull, reason: '声明了但里面没有项，是合法状态');
      expect(result, isEmpty);
    });

    test('源声明了 settings 但读值抛错（读到 null）→ 重试后仍失败则中止', () async {
      final host = _SettingsFakeHost(
        settingsState: 'broken',
        settingsValue: null, // 读不出来
      );
      final result = await JsSources.collectDeclaredSettings(host);
      expect(result, isNull,
          reason: '真的读不出来必须中止，否则写出只能用一半的索引');
    });

    test('源有 settings 且完整 → 原样返回，条数正确', () async {
      final host = _SettingsFakeHost(
        settingsState: 'present',
        settingsValue: <Object?, Object?>{
          'refreshDomainsOnStart': _onStart(),
        },
      );
      final result = await JsSources.collectDeclaredSettings(host);
      expect(result, isNotNull);
      expect(result!.length, 1);
      expect(result.containsKey('refreshDomainsOnStart'), isTrue);
    });
  });

  // ─────────────────────────────────────────────────────────────────────
  // 回归：init.js 的 ComicSource 基类**不得**有 `settings` 类字段占位
  //
  // ## 真机事故（2026-12-16）
  //
  // wnacg（紳士漫畫）的设置项全没了（日志「设置声明 0 项（）」），网页登录地址也
  // 从 wnacg.com 退化成静态扫描出来的 wn01.link。
  //
  // 根因：init.js 基类曾写 `settings = null;`。**类字段是实例自有属性**，会遮蔽
  // 子类原型上的 `get settings()` —— wnacg 正是用 getter 声明 settings 的源
  // （`build/venera_backup/comic_source/wnacg.js:762`），于是 `this.settings`
  // 永远是 null、getter 从未被调用。venera 的 ComicSource 基类没有这个字段。
  //
  // 12-12 之前能读到，是因为 `_freezeCurrentSettings` 的 `delete src.settings`
  // 顺带把基类字段的实例属性删掉、原型 getter 才暴露；而 12-12 加的「看值判
  // absent」短路让流程根本走不到 freeze。
  //
  // 修法：删掉基类占位。本用例读真实 `assets/js_source/init.js`，防止再把占位
  // 加回去（类字段遮蔽原型 getter 是 JS 语义，不会再显式报错）。
  // ─────────────────────────────────────────────────────────────────────
  group('init.js 基类：不得有会遮蔽子类 getter 的 settings 字段', () {
    test('ComicSource 类体里没有 settings 类字段声明', () async {
      final text = await File('assets/js_source/init.js').readAsString();
      final start = text.indexOf('class ComicSource {');
      expect(start, greaterThanOrEqualTo(0),
          reason: 'init.js 里应有 ComicSource 基类');
      final end = text.indexOf('\n}', start);
      expect(end, greaterThan(start));
      final body = text.substring(start, end);
      // 只匹配「行首（去空白后）就是 settings =」的字段声明；注释行以 // 开头不计。
      final hasField =
          RegExp(r'^\s*settings\s*=', multiLine: true).hasMatch(body);
      expect(
        hasField,
        isFalse,
        reason: '基类 settings 类字段会作为实例自有属性遮蔽子类的 get settings() '
            '（wnacg.js 就中招：设置声明被读成 0 项、网页登录地址推断也退化）。'
            '源自己声明 settings 即可；没有声明的源读 this.settings 得 undefined。',
      );
    });
  });
}

/// 只实现 `eval` 的假引擎：按 eval 的 name 分派「探测 settings 状态」与「读 settings」。
///
/// ## 为什么用三态 `settingsState` 而不是布尔
///
/// 判据必须看**值**而不是「属性是否存在」：源声明 settings 有两种形态（类字段 /
/// getter），而没有声明的源访问 `this.settings` 得到 `undefined`。这里直接模拟
/// 宿主真正发的那条 JS 探测脚本的返回值：`absent` / `present` / `broken`。
///
/// （曾有个 `settings = null` 的基类字段占位导致「属性存在」恒真、还遮蔽了 wnacg
/// 的 get settings()；那个字段已被移除，见文件末尾的回归用例。）
///
/// 为什么不用真引擎：`flutter_qjs` 的原生库在测试环境不可用（缺 DLL），
/// 而这里要验证的**完全是宿主侧的判断分支**，与 JS 执行无关。
class _SettingsFakeHost extends JsEngineHost {
  _SettingsFakeHost({
    required this.settingsState,
    required this.settingsValue,
  }) : super(sourceKey: _jsKey);

  /// 模拟探测脚本的返回值：`absent`（值 null）/ `present` / `broken`（抛错）。
  final String settingsState;

  /// `present` 时读到的值。
  final Object? settingsValue;

  @override
  Object? eval(String code, {String name = '<eval>'}) {
    switch (name) {
      case '<probe settings>':
        return settingsState;
      case '<read settings>':
        return settingsValue;
      default:
        // `probeSettingCallback` 等其它探测：当作没有，不影响本组断言。
        return null;
    }
  }
}
