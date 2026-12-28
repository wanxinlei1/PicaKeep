// JS 源 `translation` 表：静态解析、查找顺序、索引序列化与设置面板接线。
//
// 真机反馈的原始症状是「绅士漫畫的设置项全是英文」：源文件里明明带了
// `translation = {'zh_CN': {'Refresh Domain List': '刷新域名列表', ...}}`，
// 但本仓从没读过这个字段。这个文件把三件事锁死：
//
// 1. 解析器能从真实源的写法里把表读出来（注释 / 单引号 / 尾逗号 / 嵌套对象）；
// 2. 查找顺序与 venera `ts()` 完全一致（`zh_CN` 整表 → `zh` 整表 → 原文）；
// 3. 索引里没有这个字段（老安装）时回落原文、不崩，且面板标题 / 选项 / 按钮都过翻译。
//
// 为什么不建引擎：`flutter_qjs` 的原生库在测试环境不可用。安装期的读取路径
// （`host.readPath('__jsSource', 'translation')`）与静态解析走同一个
// `normalizeSourceTranslations`，这里用小段真实源文本覆盖静态那一路。

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/components/source_settings_list.dart';
import 'package:picakeep/comic_source/js_source/source_translation.dart';
import 'package:picakeep/comic_source/js_source/sources.dart';
import 'package:picakeep/comic_source/js_source/store.dart';
import 'package:picakeep/foundation/source_settings_host.dart';

/// wnacg.js 的真实形态（含注释、单引号、尾逗号），只截取设置相关部分。
const String _wnacgLikeSource = '''
class Wnacg extends ComicSource {
    key = "wnacg"
    name = "紳士漫畫"

    get settings() {
        let domainOptions = [{ value: '0', text: 'Custom Domain' }]
        return {
            refreshDomains: {
                title: "Refresh Domain List",
                type: "callback",
                buttonText: "Refresh",
                callback: () => this.refreshDomains(true)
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
                default: 'wnacg.com',
            },
        }
    }

    translation = {
        'zh_CN': {
            'Refresh Domain List': '刷新域名列表',
            'Refresh': '刷新',
            'Domain Selection': '域名选择',
            'Custom Domain': '自定义域名',
            'Custom domain is not set': '未设置自定义域名',
            'Day': '日',
        },
        'zh_TW': {
            'Refresh Domain List': '刷新域名列表',
            'Refresh': '刷新',
            'Domain Selection': '域名選擇',
            'Custom Domain': '自定義域名',
        },
    }
}
''';

/// 内存版 host（与 `source_settings_list_test.dart` 同形，这里只需要读）。
class _MemoryHost extends SourceSettingsHost {
  _MemoryHost(this._declared) : super(sourceLabel: 'custom_js_fake');

  final Map<String, Map<String, dynamic>> _declared;

  @override
  Map<String, Map<String, dynamic>> get declaredSettings => _declared;

  @override
  Map<String, dynamic> get savedSettings => const {};

  @override
  Future<void> writeSetting(String key, Object? value) async {}
}

const String _jsKey = 'fake';

JsSourceRecord _record({Map<String, Map<String, String>>? translations}) =>
    JsSourceRecord(
      key: _jsKey,
      name: '翻译测试源',
      version: '1.0.0',
      minAppVersion: '0.0.0',
      url: '',
      installedAt: DateTime.utc(2026),
      translations: translations,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('静态解析 translation', () {
    test('从真实源写法里解析出 zh_CN / zh_TW 两张表', () {
      final table = parseSourceTranslationsFromSource(_wnacgLikeSource);
      expect(table, isNotNull);
      expect(table!.keys, containsAll(['zh_CN', 'zh_TW']));
      expect(table['zh_CN']!['Refresh Domain List'], '刷新域名列表');
      expect(table['zh_CN']!['Custom Domain'], '自定义域名');
      expect(table['zh_CN']!['Custom domain is not set'], '未设置自定义域名');
      // 译文里本来就是繁体：原样保留（不做简繁转换）。
      expect(table['zh_TW']!['Domain Selection'], '域名選擇');
    });

    test('源里没有 translation → null（不伪造空表）', () {
      expect(
          parseSourceTranslationsFromSource(
              'class A extends ComicSource { key = "a" }'),
          isNull);
    });

    test('translation 是空对象表 → 空表（明确没有译文，与 null 区分）', () {
      // manga_dex.js 的真实写法：字段在，但三张表都是空的。
      final table = parseSourceTranslationsFromSource('''
class A extends ComicSource {
    translation = {
        'zh_CN': {},
        'zh_TW': {},
        'en': {}
    }
}
''');
      expect(table, isNotNull);
      expect(table, isEmpty);
    });

    test('非字符串译文被丢弃（函数 / 对象不可能当译名）', () {
      final normalized = normalizeSourceTranslations({
        'zh_CN': {'A': '甲', 'B': () {}, 'C': null, 'D': 1},
        'zh_TW': 'not-a-map',
      });
      expect(normalized, isNotNull);
      expect(normalized!['zh_CN'], {'A': '甲'});
      expect(normalized.containsKey('zh_TW'), isFalse);
    });
  });

  group('查找顺序与 venera ts() 一致', () {
    final table = {
      'zh_CN': {'Title': '标题', 'OnlyCn': '只有简体'},
      'zh_TW': {'Title': '標題'},
      'zh': {'Title': '通用中文', 'OnlyZh': '语言码表'},
    };

    test('完整 locale 优先：zh_CN 命中 zh_CN 表', () {
      expect(
          translateSourceTextInTable(table, 'Title',
              locale: const Locale('zh', 'CN')),
          '标题');
    });

    test('zh_TW 用户看到繁体', () {
      expect(
          translateSourceTextInTable(table, 'Title',
              locale: const Locale('zh', 'TW')),
          '標題');
    });

    test('完整 locale 表不存在时退到语言码（zh）', () {
      const noCountryTable = {
        'zh': {'Title': '通用中文'},
      };
      expect(
          translateSourceTextInTable(noCountryTable, 'Title',
              locale: const Locale('zh', 'TW')),
          '通用中文');
    });

    test('完整 locale 表存在但缺这条 → 原文，**不**掉回语言码表', () {
      // venera 写的是 `translations[key] ?? translations[lc]`：`??` 只回退整张表。
      // 若这里改成逐条回退，同一个源在 venera 与本仓会显示不同文字。
      expect(
          translateSourceTextInTable(table, 'OnlyZh',
              locale: const Locale('zh', 'TW')),
          'OnlyZh');
    });

    test('任何表都没有这条 → 原文', () {
      expect(
          translateSourceTextInTable(table, 'Unknown',
              locale: const Locale('zh', 'CN')),
          'Unknown');
    });

    test('没有翻译表 / 空表时原样返回，不崩', () {
      expect(
          translateSourceTextInTable(null, 'Title',
              locale: const Locale('zh', 'CN')),
          'Title');
      expect(
          translateSourceTextInTable(const {}, 'Title',
              locale: const Locale('zh', 'CN')),
          'Title');
    });

    test('英文 locale 走 en 表（源里用语言码而不是 en_US）', () {
      const enTable = {
        'en': {'Title': 'Title EN'},
      };
      expect(
          translateSourceTextInTable(enTable, 'Title',
              locale: const Locale('en', 'US')),
          'Title EN');
    });
  });

  group('错误消息翻译：整串优先 + 长键子串替换', () {
    final table = {
      'zh_CN': {
        'Custom domain is not set': '未设置自定义域名',
        'Selected domain is unavailable': '所选域名不可用，请先刷新域名列表',
        'Day': '日',
      },
    };

    test('整串精确命中', () {
      expect(
          translateSourceMessageInTable(table, 'Custom domain is not set',
              locale: const Locale('zh', 'CN')),
          '未设置自定义域名');
    });

    test('宿主包了一层的中文错误里也能替换源抛出的英文', () {
      expect(
          translateSourceMessageInTable(
              table, '执行源函数失败：JsSourceError: Custom domain is not set',
              locale: const Locale('zh', 'CN')),
          '执行源函数失败：JsSourceError: 未设置自定义域名');
    });

    test('短于 4 个字符的键不参与子串替换（避免 Day 误伤正常单词）', () {
      expect(
          translateSourceMessageInTable(
              table, 'Today is a good day', locale: const Locale('zh', 'CN')),
          'Today is a good day');
    });
  });

  group('索引序列化：translations 字段', () {
    test('round-trip：写入索引再读回，表保持原样', () {
      final json = _record(translations: {
        'zh_CN': {'A': '甲'},
      }).toJson();
      expect(json['translations'], {
        'zh_CN': {'A': '甲'},
      });
      final parsed = JsSourceRecord.tryParse(json);
      expect(parsed, isNotNull);
      expect(parsed!.translations, {
        'zh_CN': {'A': '甲'},
      });
    });

    test('老索引没有这个字段 → null（未知），其它字段照常解析', () {
      final parsed = JsSourceRecord.tryParse({
        'key': 'old',
        'name': '老源',
        'version': '1.0.0',
        'minAppVersion': '0.0.0',
        'url': '',
        'installedAt': '2026-01-01T00:00:00Z',
      });
      expect(parsed, isNotNull);
      expect(parsed!.translations, isNull);
      expect(parsed.name, '老源');
    });

    test('空表照写：`{}` 与「字段缺失」必须能区分（否则每次启动都重读源文件）', () {
      final json = _record(translations: const {}).toJson();
      expect(json.containsKey('translations'), isTrue);
      expect(json['translations'], isEmpty);
      expect(JsSourceRecord.tryParse(json)!.translations, isEmpty);
    });

    test('copyWith 能补写 translations，其它字段不丢', () {
      final old = JsSourceRecord.tryParse({
        'key': 'k',
        'name': '名字',
        'version': '2.0.0',
        'minAppVersion': '0.0.0',
        'url': 'https://x',
        'installedAt': '2026-01-01T00:00:00Z',
      })!;
      final next = old.copyWith(translations: {
        'zh_CN': {'A': '甲'},
      });
      expect(next.translations!['zh_CN']!['A'], '甲');
      expect(next.name, '名字');
      expect(next.version, '2.0.0');
      expect(next.url, 'https://x');
    });
  });

  group('设置面板接线：声明的标题 / 选项 / 按钮文字都过翻译', () {
    Map<String, Map<String, dynamic>> declared() => {
          'refreshDomains': {
            'title': 'Refresh Domain List',
            'type': 'callback',
            'buttonText': 'Refresh',
            'hasCallback': true,
          },
          'domainSelection': {
            'title': 'Domain Selection',
            'type': 'select',
            'options': [
              {'value': '0', 'text': 'Custom Domain'},
              {'value': '1', 'text': 'wn01.link'},
            ],
            'default': '0',
          },
          'domain0': {
            'title': 'Custom Domain',
            'type': 'input',
            'default': 'wnacg.com',
          },
        };

    Future<void> pump(WidgetTester tester, _MemoryHost host) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: SourceSettingsList(host: host)),
        ),
      ));
      await tester.pumpAndSettle();
    }

    setUp(() {
      appdata.settings = Appdata().settings;
      appdata.settings[50] = 'cn';
      JsSources.index[_jsKey] = _record(translations: {
        'zh_CN': {
          'Refresh Domain List': '刷新域名列表',
          'Refresh': '刷新',
          'Domain Selection': '域名选择',
          'Custom Domain': '自定义域名',
        },
        'zh_TW': {
          'Refresh Domain List': '刷新域名列表',
          'Refresh': '刷新',
          'Domain Selection': '域名選擇',
          'Custom Domain': '自定義域名',
        },
      });
    });

    tearDown(() {
      JsSources.index.remove(_jsKey);
    });

    testWidgets('中文用户看到中文的设置项（真机反馈的那四项）', (tester) async {
      await pump(tester, _MemoryHost(declared()));
      expect(find.text('刷新域名列表'), findsOneWidget);
      expect(find.text('刷新'), findsOneWidget); // callback 的 buttonText
      expect(find.text('域名选择'), findsOneWidget);
      // 两处都叫「自定义域名」：下拉的当前选项 + input 设置项标题。
      expect(find.text('自定义域名'), findsWidgets);
      // 选项文本也翻了：下拉当前值显示「自定义域名」而不是 Custom Domain。
      expect(find.text('Custom Domain'), findsNothing);
      expect(find.text('Refresh Domain List'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('繁体用户看到繁体（zh_TW 表）', (tester) async {
      appdata.settings[50] = 'tw';
      await pump(tester, _MemoryHost(declared()));
      expect(find.text('域名選擇'), findsOneWidget);
      expect(find.text('自定義域名'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('没有翻译表的源显示原文，不崩（老源回落）', (tester) async {
      JsSources.index[_jsKey] = _record(); // translations: null
      await pump(tester, _MemoryHost(declared()));
      expect(find.text('Refresh Domain List'), findsOneWidget);
      expect(find.text('Custom Domain'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('翻译不影响写入值：选项仍按原始 value 落盘', (tester) async {
      final host = _WritableHost(declared());
      await pump(tester, host);
      // 打开下拉并选择第二项（显示文本是域名，不需要翻译）。
      await tester.tap(find.text('自定义域名').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('wn01.link').last);
      await tester.pumpAndSettle();
      expect(host.writes, [('domainSelection', '1')]);
    });
  });

  group('JsSources.translateSourceText 对未登记源的行为', () {
    test('索引里没有该源 → 原样返回', () {
      expect(JsSources.translateSourceText('not-installed', 'Hello'), 'Hello');
    });
  });
}

/// 可写内存 host：验证「显示翻译、落盘原值」。
class _WritableHost extends _MemoryHost {
  _WritableHost(Map<String, Map<String, dynamic>> declared) : super(declared);

  final List<(String, Object?)> writes = [];

  @override
  Future<void> writeSetting(String key, Object? value) async {
    writes.add((key, value));
  }
}
