/// 127 号计划 §127.2 A/B/H：AI 接入 JS 自定源的基础层测试。
///
/// 覆盖：
/// - JS 源身份（`custom_js_<key>`，大小写保留）与 `normalizeAiSource` / `isSupportedAiSource`；
/// - 194 已选集合的容错读取与排序保存（落盘 / 回读）；
/// - `aiAvailableJsSourceKeys`（已安装且启用）与 `aiActiveJsSourceKeys`（开关 ∧ 已选 ∩ 可用）；
/// - `orderedAiSourceKeys` / `constrainAiToolSchemasBySources` / `disallowedSearchSourceResult`
///   的动态 JS 源顺序（内置 6 源在前、JS 源在后；127 阶段 C 起 download_comic 也含 JS）；
/// - 发送链路里的 `effectiveAllowedSearchSources` / `turn_context.online_sources` /
///   气泡来源标签回显（`#搜绅士`）；
/// - `#搜绅士` 标签协议映射与 `visibleAiPromptSourceTagNames`；
/// - `AiConversationStore` 长期来源限制序列化不丢 JS 源。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/comic_source/comic_source.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_js_sources.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/ai_sources.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart';
import 'package:shared_preferences/shared_preferences.dart';

ComicSource _jsSource(String key, String name) =>
    ComicSource.named(key: key, name: name, requiresLogin: false);

/// 只带一个槽的 settings 数组（纯读取函数测试用，不依赖全局 appdata）。
List<String> _settingsWithSlot(int index, String value) {
  final values = List<String>.filled(index + 1, '');
  values[index] = value;
  return values;
}

/// 全局 settings 的当前布局基线（冷读已盖章的盘面）。
List<String> _baseSettings() => List<String>.of(Appdata.defaultSettingsValues)
  ..[kSettingsLayoutVersionSlot] = kCurrentSettingsLayoutVersion;

Map<String, Object?> _schema(String name, {bool nestedItems = false}) {
  final source = <String, Object?>{
    'enum': <String>['picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic'],
  };
  if (nestedItems) {
    return <String, Object?>{
      'name': name,
      'parameters': <String, Object?>{
        'properties': <String, Object?>{
          'items': <String, Object?>{
            'items': <String, Object?>{
              'properties': <String, Object?>{'source': source},
            },
          },
        },
      },
    };
  }
  return <String, Object?>{
    'name': name,
    'parameters': <String, Object?>{
      'properties': <String, Object?>{'source': source},
    },
  };
}

Map<String, Object?> _sourceAt(Map<String, Object?> schema,
    {bool nestedItems = false}) {
  final properties = (schema['parameters'] as Map)['properties'] as Map;
  if (nestedItems) {
    return (((properties['items'] as Map)['items'] as Map)['properties']
        as Map)['source'] as Map<String, Object?>;
  }
  return properties['source'] as Map<String, Object?>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late List<String> savedSettings;
  late List<ComicSource> savedSources;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pk_ai_js_sources_');
    await App.init(
      dataPathOverride: '${root.path}/data',
      cachePathOverride: '${root.path}/cache',
    );
  });

  setUp(() async {
    savedSettings = List<String>.of(appdata.settings);
    savedSources = List<ComicSource>.of(ComicSource.sources);
    SharedPreferences.setMockInitialValues(<String, Object>{});
    SettingsCommitCoordinator.debugResetAllPathState();
    appdata.settings = _baseSettings();
    await File('${App.dataPath}/settings').create(recursive: true);
    await File('${App.dataPath}/settings')
        .writeAsString(jsonEncode(appdata.settings), flush: true);
  });

  tearDown(() {
    appdata.settings = savedSettings;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    SettingsCommitCoordinator.debugResetAllPathState();
  });

  tearDownAll(() async {
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });

  // ── 源身份 ────────────────────────────────────────────────────────────────

  group('JS 源身份（custom_js_<key>）', () {
    test('isAiJsSourceKey / jsKeyOfAiJsSource 只认前缀 + 非空后缀且保留大小写', () {
      expect(isAiJsSourceKey('custom_js_wnacg'), isTrue);
      expect(jsKeyOfAiJsSource('custom_js_wnacg'), 'wnacg');
      expect(isAiJsSourceKey('custom_js_MySource'), isTrue);
      expect(jsKeyOfAiJsSource('custom_js_MySource'), 'MySource',
          reason: 'JS key 区分大小写，不能 lower');
      // 前后空白先 trim（设置槽/模型参数可能带空格）。
      expect(jsKeyOfAiJsSource('  custom_js_Wnacg  '), 'Wnacg');

      for (final invalid in <String>[
        '',
        'custom_js_',
        'custom_wnacg',
        'custom_jsx_wnacg',
        'CUSTOM_JS_wnacg',
        'jm',
        'picacg',
      ]) {
        expect(isAiJsSourceKey(invalid), isFalse, reason: '“$invalid”不是 JS 源形态');
        expect(jsKeyOfAiJsSource(invalid), isNull);
      }
    });

    test('normalizeAiSource 接受 JS 源原样大小写，内置源/别名仍按大小写不敏感归一', () {
      expect(normalizeAiSource('custom_js_wnacg'), 'custom_js_wnacg');
      expect(normalizeAiSource('custom_js_Wnacg'), 'custom_js_Wnacg');
      expect(normalizeAiSource('  custom_js_Wnacg  '), 'custom_js_Wnacg');
      expect(normalizeAiSource('custom_js_MySource'), 'custom_js_MySource');

      for (final input in <String>['JM', 'jm', ' Jm ']) {
        expect(normalizeAiSource(input), 'jm');
      }
      expect(normalizeAiSource('EH'), 'ehentai');
      expect(normalizeAiSource('exhentai'), 'ehentai');
      expect(normalizeAiSource('nh'), 'nhentai');
      expect(normalizeAiSource('N-Hentai'), 'nhentai');
      expect(normalizeAiSource('Pix'), 'pixiv');
      expect(normalizeAiSource('P站'), 'pixiv');
      expect(normalizeAiSource('Komiic'), 'komiic');
      expect(normalizeAiSource('PICACG'), 'picacg');

      // 非法 / 大小写错误的前缀 / 空后缀都不接受。
      expect(normalizeAiSource('custom_js_'), isNull);
      expect(normalizeAiSource('CUSTOM_JS_wnacg'), isNull);
      expect(normalizeAiSource('custom_wnacg'), isNull);
      expect(normalizeAiSource('unknown'), isNull);
      expect(normalizeAiSource(''), isNull);
      expect(normalizeAiSource(null), isNull);
    });

    test('isSupportedAiSource = 内置 6 源 ∨ 合法 JS 源 key（不要求已安装/已选中）', () {
      for (final builtIn in aiSources) {
        expect(isSupportedAiSource(builtIn), isTrue);
      }
      expect(isSupportedAiSource('custom_js_wnacg'), isTrue);
      expect(isSupportedAiSource('custom_js_Wnacg'), isTrue);
      expect(isSupportedAiSource('custom_js_'), isFalse);
      expect(isSupportedAiSource('CUSTOM_JS_wnacg'), isFalse);
      expect(isSupportedAiSource('custom_wnacg'), isFalse);
      expect(isSupportedAiSource('unknown'), isFalse);
      expect(isAiJsSourceKey('custom_js_wnacg'), isTrue,
          reason: '身份判定与是否安装/选中无关');
    });
  });

  // ── 194 读写 ──────────────────────────────────────────────────────────────

  group('194 已选集合读写', () {
    test('默认值：193="0"、194="[]"，读出来为空且能力开关关', () {
      final defaults = Appdata.defaultSettingsValues;
      expect(defaults[aiCapabilityJsSourceSettingIndex], '0');
      expect(defaults[aiJsSourceKeysSettingIndex], '[]');
      expect(loadAiSelectedJsSourceKeys(defaults), isEmpty);
      expect(isAiJsSourceCapabilityEnabled(defaults), isFalse);
    });

    test('老盘预留空串：193="" 按关、194="" 按未选择（不影响既有用户升级）', () {
      final old = List<String>.of(Appdata.defaultSettingsValues)
        ..[aiCapabilityJsSourceSettingIndex] = ''
        ..[aiJsSourceKeysSettingIndex] = '';
      expect(isAiJsSourceCapabilityEnabled(old), isFalse);
      expect(loadAiSelectedJsSourceKeys(old), isEmpty);
    });

    test('load 容错：trim/去空/去重/丢弃非字符串与非 JS 形态，保留大小写与原顺序', () {
      const raw = '['
          '" custom_js_b ",'
          '"custom_js_a",'
          '"",'
          '"custom_js_a",'
          '123,'
          'null,'
          '"custom_js_",'
          '"jm",'
          '"custom_js_Wnacg",'
          '"  "'
          ']';
      expect(
        loadAiSelectedJsSourceKeys(
            _settingsWithSlot(aiJsSourceKeysSettingIndex, raw)),
        <String>['custom_js_b', 'custom_js_a', 'custom_js_Wnacg'],
      );
    });

    test('load 容错：空串 / 坏 JSON / 非数组 / 槽位缺失一律空表，不抛错', () {
      for (final raw in <String>['', '   ', 'not json', '{"keys":["custom_js_a"]}',
          '"custom_js_a"', '123', 'null', 'true']) {
        expect(
          loadAiSelectedJsSourceKeys(
              _settingsWithSlot(aiJsSourceKeysSettingIndex, raw)),
          isEmpty,
          reason: '“$raw” 应回退为空选择',
        );
      }
      expect(loadAiSelectedJsSourceKeys(const <String>[]), isEmpty);
      expect(
        loadAiSelectedJsSourceKeys(
            List<String>.filled(aiJsSourceKeysSettingIndex, 'x')),
        isEmpty,
        reason: '槽位缺失（数组短于 195）按未选择处理',
      );
      expect(
        loadAiSelectedJsSourceKeys(
            List<String>.filled(aiJsSourceKeysSettingIndex + 1, 'x')
              ..[aiJsSourceKeysSettingIndex] = '["custom_js_wnacg"]'),
        <String>['custom_js_wnacg'],
      );
    });

    test('save 去空/去重/排序后写 194，落盘可回读且与当前值一致时不重复写', () async {
      await saveAiSelectedJsSourceKeys(<String>[
        ' custom_js_b ',
        'custom_js_a',
        'custom_js_a',
        '',
        'jm',
        'custom_js_Wnacg',
        'custom_js_',
      ]);
      // ASCII 排序：W(87) < a(97) < b(98)；保留大小写、丢弃非 JS 形态。
      expect(appdata.settings[aiJsSourceKeysSettingIndex],
          '["custom_js_Wnacg","custom_js_a","custom_js_b"]');
      expect(
        loadAiSelectedJsSourceKeys(),
        <String>['custom_js_Wnacg', 'custom_js_a', 'custom_js_b'],
      );

      final disk = jsonDecode(
              File('${App.dataPath}/settings').readAsStringSync()) as List;
      expect(disk[aiJsSourceKeysSettingIndex],
          appdata.settings[aiJsSourceKeysSettingIndex],
          reason: '194 必须真的落盘');

      // 同一组选择再保存不应改变槽值（排序后稳定）。
      await saveAiSelectedJsSourceKeys(<String>[
        'custom_js_b',
        'custom_js_Wnacg',
        'custom_js_a',
      ]);
      expect(appdata.settings[aiJsSourceKeysSettingIndex],
          '["custom_js_Wnacg","custom_js_a","custom_js_b"]');

      // 空集合写回 '[]'（清空选择是合法状态）。
      await saveAiSelectedJsSourceKeys(const <String>[]);
      expect(appdata.settings[aiJsSourceKeysSettingIndex], '[]');
      expect(loadAiSelectedJsSourceKeys(), isEmpty);
    });
  });

  // ── 可用集合 / 最终集合 ────────────────────────────────────────────────────

  group('可用 JS 源与「给 AI 用的最终集合」', () {
    setUp(() {
      // 显示名排序：Alpha < Upper < 绅士漫画。
      ComicSource.sources.addAll(<ComicSource>[
        _jsSource('custom_js_alpha', 'Alpha'),
        _jsSource('custom_js_beta', 'Beta'),
        _jsSource('custom_js_Upper', 'Upper'),
        _jsSource('custom_js_wnacg', '绅士漫画'),
      ]);
    });

    void setCapability({required bool enabled, String? selectedJson}) {
      appdata.settings[aiCapabilityJsSourceSettingIndex] =
          enabled ? '1' : '0';
      if (selectedJson != null) {
        appdata.settings[aiJsSourceKeysSettingIndex] = selectedJson;
      }
    }

    test('aiAvailableJsSourceKeys 只含已安装且启用的 JS 源，按显示名/key 排序', () {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(enabled: <String, bool>{'custom_js_beta': false})
              .encode();
      expect(
        aiAvailableJsSourceKeys(),
        <String>[
          'custom_js_alpha',
          'custom_js_Upper',
          'custom_js_wnacg',
        ],
        reason: 'beta 已停用应排除；大写 key 保留；内置源/声明式源不在其中',
      );
    });

    test('aiAvailableJsSourceKeys 不受 R18 可见性开关影响', () {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: false).encode();
      expect(aiAvailableJsSourceKeys(), contains('custom_js_wnacg'));
    });

    test('开关 off → active 空；即使 194 已选且源可用也返回空（选择记录保留）', () {
      setCapability(
        enabled: false,
        selectedJson: '["custom_js_wnacg","custom_js_alpha"]',
      );
      expect(aiActiveJsSourceKeys(), isEmpty);
      expect(loadAiSelectedJsSourceKeys(), <String>[
        'custom_js_wnacg',
        'custom_js_alpha',
      ], reason: '关掉能力开关不清空 194');
    });

    test('开关 on → active = 已选 ∩ 可用，按源显示名排（不是 194 里的顺序）', () {
      setCapability(
        enabled: true,
        selectedJson: '["custom_js_wnacg","custom_js_alpha"]',
      );
      expect(aiActiveJsSourceKeys(), <String>[
        'custom_js_alpha',
        'custom_js_wnacg',
      ], reason: 'Alpha 显示名在前，绅士漫画在后');
    });

    test('未选 / 未安装 / 已停用 / 大小写不匹配的已选项都不进 active', () {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(enabled: <String, bool>{
        'custom_js_beta': false,
      }).encode();
      setCapability(
        enabled: true,
        selectedJson: '["custom_js_wnacg","custom_js_beta","custom_js_missing",'
            '"custom_js_Wnacg","custom_js_Upper"]',
      );
      // wnacg 可用且选中；Upper 保留大小写可用；beta 停用、missing 未安装、
      // Wnacg 与已安装的 wnacg 大小写不同 → 不算命中；alpha 未选。
      expect(aiActiveJsSourceKeys(), <String>[
        'custom_js_Upper',
        'custom_js_wnacg',
      ]);
    });

    test('开关 on 但没有可用源 / 未选任何源 → active 空', () {
      setCapability(enabled: true, selectedJson: null);
      expect(aiActiveJsSourceKeys(), isEmpty);
      ComicSource.sources.removeWhere(
          (source) => source.key.startsWith('custom_js_'));
      setCapability(enabled: true, selectedJson: '["custom_js_wnacg"]');
      expect(aiActiveJsSourceKeys(), isEmpty);
    });
  });

  // ── 动态顺序 / schema 收窄 / dispatch 白名单 ───────────────────────────────

  group('动态来源顺序与工具 schema 收窄', () {
    setUp(() {
      ComicSource.sources.addAll(<ComicSource>[
        _jsSource('custom_js_wnacg', '绅士漫画'),
        _jsSource('custom_js_alpha', 'Alpha'),
      ]);
    });

    test('orderedAiSourceKeys = 内置 6 源原序 + active JS 源（参数注入不读设置）', () {
      expect(orderedAiSourceKeys(), <String>[
        'picacg',
        'jm',
        'ehentai',
        'nhentai',
        'pixiv',
        'komiic',
      ]);
      expect(
        orderedAiSourceKeys(activeJsSourceKeys: <String>[
          'custom_js_wnacg',
          'custom_js_alpha',
          'jm',
          'custom_js_',
          'not-a-source',
          'custom_js_wnacg',
        ]),
        <String>[
          'picacg',
          'jm',
          'ehentai',
          'nhentai',
          'pixiv',
          'komiic',
          'custom_js_wnacg',
          'custom_js_alpha',
        ],
        reason: 'JS 源追加在内置 6 源之后、保持传入（active 已排序）顺序；非法项忽略',
      );
    });

    test('orderedAiSourceKeys 生产路径读 193/194 + 源注册表（仅 active 的 JS 源进表）', () {
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
      appdata.settings[aiJsSourceKeysSettingIndex] =
          '["custom_js_wnacg","custom_js_alpha","custom_js_missing"]';
      expect(
        orderedAiSourceKeys().skip(6).toList(),
        <String>['custom_js_alpha', 'custom_js_wnacg'],
        reason: '未安装的 selected key 不出现；active 顺序按源名',
      );
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
      expect(orderedAiSourceKeys(), hasLength(6),
          reason: '开关关闭时 JS 源不出现');
    });

    test('constrain：search_online / display_result_list 的 enum 含 active JS 源，内置顺序在前', () {
      final search = _schema('search_online');
      final detail = _schema('get_comic_detail');
      final list = _schema('display_result_list', nestedItems: true);

      final constrained = constrainAiToolSchemasBySources(
        <Map<String, Object?>>[search, detail, list],
        const <String>{'jm', 'custom_js_wnacg', 'picacg'},
        activeJsSourceKeys: const <String>['custom_js_wnacg'],
      );
      expect(_sourceAt(constrained[0])['enum'],
          <String>['picacg', 'jm', 'custom_js_wnacg']);
      expect(_sourceAt(constrained[1])['enum'],
          <String>['picacg', 'jm', 'custom_js_wnacg']);
      expect(_sourceAt(constrained[2], nestedItems: true)['enum'],
          <String>['picacg', 'jm', 'custom_js_wnacg']);

      // 原 schema 不被污染。
      expect(_sourceAt(search)['enum'],
          <String>['picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic']);
    });

    test('constrain：download_comic 也按动态顺序收窄，含 active JS 源（不再保留静态 6 源守卫）', () {
      final download = _schema('download_comic');
      final constrained = constrainAiToolSchemasBySources(
        <Map<String, Object?>>[download],
        const <String>{'jm', 'custom_js_wnacg'},
        activeJsSourceKeys: const <String>['custom_js_wnacg'],
      );
      expect(
        _sourceAt(constrained.single)['enum'],
        <String>['jm', 'custom_js_wnacg'],
        reason: '127 阶段 C：download_comic 已接入 JS 源，enum 与 search/detail 一样按 orderedAllowed 收窄',
      );
      // 原 schema 不被污染。
      expect(_sourceAt(download)['enum'],
          <String>['picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic']);

      // 纯内置子集时照旧收窄。
      final builtInOnly = constrainAiToolSchemasBySources(
        <Map<String, Object?>>[_schema('download_comic')],
        const <String>{'jm', 'picacg'},
        activeJsSourceKeys: const <String>[],
      );
      expect(_sourceAt(builtInOnly.single)['enum'],
          <String>['picacg', 'jm']);
    });

    test('constrain：不在动态顺序表里的 JS 源（未启用/未激活）不进 enum', () {
      final constrained = constrainAiToolSchemasBySources(
        <Map<String, Object?>>[_schema('search_online')],
        const <String>{'jm', 'custom_js_wnacg'},
        activeJsSourceKeys: const <String>[],
      );
      expect(_sourceAt(constrained.single)['enum'], <String>['jm'],
          reason: 'allowed 里出现非 active JS 源时也不能凭空进 enum');
    });

    test('constrain 生产路径（不注入）读 appdata 193/194：R18 关闭时 JS 源仍进 enum', () {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: false).encode();
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
      appdata.settings[aiJsSourceKeysSettingIndex] = '["custom_js_wnacg"]';
      final constrained = constrainAiToolSchemasBySources(
        <Map<String, Object?>>[_schema('search_online')],
        const <String>{'pixiv', 'custom_js_wnacg'},
      );
      expect(_sourceAt(constrained.single)['enum'],
          <String>['pixiv', 'custom_js_wnacg']);
    });

    test('disallowedSearchSourceResult：JS 源按 active 顺序进白名单文案，大小写敏感', () {
      const allowed = <String>{'custom_js_Wnacg', 'jm'};
      const active = <String>['custom_js_Wnacg'];

      expect(
        disallowedSearchSourceResult(
          'search_online',
          <String, dynamic>{'source': 'custom_js_Wnacg'},
          allowed,
          activeJsSourceKeys: active,
        ),
        isNull,
        reason: '合法 JS 源原样大小写命中白名单',
      );
      final caseMismatch = disallowedSearchSourceResult(
        'search_online',
        <String, dynamic>{'source': 'custom_js_wnacg'},
        allowed,
        activeJsSourceKeys: active,
      );
      expect(caseMismatch?.ok, isFalse,
          reason: 'JS key 大小写不同不是同一个源');
      expect(caseMismatch?.message, contains('当前会话/本轮仅允许：jm, custom_js_Wnacg'));

      final rejected = disallowedSearchSourceResult(
        'get_comic_detail',
        <String, dynamic>{'source': 'pixiv'},
        allowed,
        activeJsSourceKeys: active,
      );
      expect(rejected?.ok, isFalse);
      expect(rejected?.message, contains('当前会话/本轮仅允许：jm, custom_js_Wnacg'));
      expect(rejected?.message, isNot(contains('picacg')));

      // 兼容旧调用：不传 activeJsSourceKeys、无 JS allowed 时行为不变。
      expect(
        disallowedSearchSourceResult(
          'search_online',
          <String, dynamic>{'source': 'JM'},
          const <String>{'jm'},
        ),
        isNull,
      );
    });
  });

  // ── 发送链路：有效来源 / 气泡回显 / turn_context ──────────────────────────

  group('AI 对话里的动态来源', () {
    setUp(() {
      ComicSource.sources.addAll(<ComicSource>[
        _jsSource('custom_js_wnacg', '绅士漫画'),
      ]);
    });

    AiConversationController buildCtrl({
      List<String>? persistentAllowedSearchSources,
    }) {
      return AiConversationController.restoreForTesting(
        <String, dynamic>{
          'id': 'js-sources-test',
          'title': 'title',
          'createdAt': '2026-07-10T00:00:00.000Z',
          'displayMessages': <dynamic>[],
          'history': <dynamic>[],
          'version': 2,
          if (persistentAllowedSearchSources != null)
            'persistentAllowedSearchSources': persistentAllowedSearchSources,
        },
      );
    }

    void enableJs({String selected = '["custom_js_wnacg"]'}) {
      appdata.settings[aiCapabilityJsSourceSettingIndex] = '1';
      appdata.settings[aiJsSourceKeysSettingIndex] = selected;
    }

    test('effectiveAllowedSearchSources：JS 源不受 R18 关闭影响，隐藏内置源照旧被过滤', () {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: false).encode();
      enableJs();
      final ctrl = buildCtrl(
        persistentAllowedSearchSources: <String>['custom_js_wnacg', 'jm'],
      );
      addTearDown(ctrl.dispose);
      expect(ctrl.effectiveAllowedSearchSources, <String>{'custom_js_wnacg'},
          reason: 'R18 关闭时 jm 被滤掉，但 JS 源保留');
      expect(ctrl.effectiveOnlineOnly, isTrue);
    });

    test('effectiveAllowedSearchSources：能力开关 off / 源未激活时 JS 限制被滤掉（回退 null）', () {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: false).encode();
      final offCtrl = buildCtrl(
        persistentAllowedSearchSources: <String>['custom_js_wnacg'],
      );
      addTearDown(offCtrl.dispose);
      expect(offCtrl.effectiveAllowedSearchSources, isNull,
          reason: '193 关闭 → JS 源不在可见集合，交集为空回退全部可见来源');

      enableJs(selected: '[]');
      final unselectedCtrl = buildCtrl(
        persistentAllowedSearchSources: <String>['custom_js_wnacg'],
      );
      addTearDown(unselectedCtrl.dispose);
      expect(unselectedCtrl.effectiveAllowedSearchSources, isNull,
          reason: '未勾选该 JS 源 → 不在 active 集合');
    });

    test('发送 #搜绅士：turn_context.online_sources 与气泡回显都认 custom_js_wnacg', () async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: false).encode();
      enableJs();
      final captured = <List<LlmMessage>>[];
      final ctrl = AiConversationController.restoreForTesting(
        <String, dynamic>{
          'id': 'js-sources-send',
          'title': 'title',
          'createdAt': '2026-07-10T00:00:00.000Z',
          'displayMessages': <dynamic>[],
          'history': <dynamic>[],
          'version': 2,
        },
        chatRequestForTesting: (
          messages, {
          tools,
          conversationHash,
          turn,
          round,
        }) async {
          captured.add(List<LlmMessage>.of(messages));
          return const LlmResponse(content: 'ok');
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.send('#搜绅士 猫', persistSelections: false);

      final user = ctrl.displayMessages.first;
      expect(user.promptTagNames, contains('搜绅士'));
      expect(captured, hasLength(1));
      final content = jsonDecode(captured.single
          .singleWhere((message) => message.role == 'user')
          .content!) as Map<String, dynamic>;
      final context = content['turn_context'] as Map<String, dynamic>;
      expect(context['online_sources'], <String>['custom_js_wnacg']);
      expect(context['online_only'], isTrue);
    });

    test('未激活的 #搜绅士 按「未识别」滤掉：不写长期限制、turn_context 无来源；气泡仍回显', () async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: false).encode();
      // 绅士源已注册但 193 关闭（默认），属于「未激活」。
      final captured = <List<LlmMessage>>[];
      final ctrl = AiConversationController.restoreForTesting(
        <String, dynamic>{
          'id': 'js-sources-send-inactive',
          'title': 'title',
          'createdAt': '2026-07-10T00:00:00.000Z',
          'displayMessages': <dynamic>[],
          'history': <dynamic>[],
          'version': 2,
        },
        chatRequestForTesting: (
          messages, {
          tools,
          conversationHash,
          turn,
          round,
        }) async {
          captured.add(List<LlmMessage>.of(messages));
          return const LlmResponse(content: 'ok');
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.send('#搜绅士 猫', persistSelections: true);

      // 文本回显保留标签（与隐藏 R18 标签同口径：不改写文本/气泡）。
      expect(ctrl.displayMessages.first.promptTagNames, contains('搜绅士'));
      // 但不作为有效限制，也不污染长期来源状态（等价于没选）。
      expect(ctrl.persistentAllowedSearchSources, isNull);
      expect(ctrl.effectiveAllowedSearchSources, isNull);
      final content = jsonDecode(captured.single
          .singleWhere((message) => message.role == 'user')
          .content!) as Map<String, dynamic>;
      final context = content['turn_context'] as Map<String, dynamic>;
      expect(context['online_sources'], isEmpty);
      expect(context['online_only'], isFalse);
    });

    test('未激活的 JS 源结构化选择同样被滤掉；激活后才进 turn_context', () async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: false).encode();
      Future<Map<String, dynamic>> sendOnce(String id, {required bool active}) async {
        if (active) {
          enableJs();
        } else {
          appdata.settings[aiCapabilityJsSourceSettingIndex] = '0';
          appdata.settings[aiJsSourceKeysSettingIndex] = '[]';
        }
        final captured = <List<LlmMessage>>[];
        final ctrl = AiConversationController.restoreForTesting(
          <String, dynamic>{
            'id': id,
            'title': 'title',
            'createdAt': '2026-07-10T00:00:00.000Z',
            'displayMessages': <dynamic>[],
            'history': <dynamic>[],
            'version': 2,
          },
          chatRequestForTesting: (
            messages, {
            tools,
            conversationHash,
            turn,
            round,
          }) async {
            captured.add(List<LlmMessage>.of(messages));
            return const LlmResponse(content: 'ok');
          },
        );
        addTearDown(ctrl.dispose);
        await ctrl.send(
          '猫',
          allowedSearchSources: const <String>{'custom_js_wnacg'},
          persistSelections: false,
        );
        final content = jsonDecode(captured.single
            .singleWhere((message) => message.role == 'user')
            .content!) as Map<String, dynamic>;
        return content['turn_context'] as Map<String, dynamic>;
      }

      final inactive = await sendOnce('js-inactive', active: false);
      expect(inactive['online_sources'], isEmpty);
      expect(inactive['online_only'], isFalse,
          reason: '未激活的 JS 源结构化选择按未识别滤掉，不进入有效范围');

      final active = await sendOnce('js-active', active: true);
      expect(active['online_sources'], <String>['custom_js_wnacg']);
      expect(active['online_only'], isTrue);
    });

    test('结构化选择 JS 源：内置在前、JS 在后；回显标签含 #搜绅士', () async {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();
      enableJs(selected: '["custom_js_wnacg"]');
      final captured = <List<LlmMessage>>[];
      final ctrl = AiConversationController.restoreForTesting(
        <String, dynamic>{
          'id': 'js-sources-send-order',
          'title': 'title',
          'createdAt': '2026-07-10T00:00:00.000Z',
          'displayMessages': <dynamic>[],
          'history': <dynamic>[],
          'version': 2,
        },
        chatRequestForTesting: (
          messages, {
          tools,
          conversationHash,
          turn,
          round,
        }) async {
          captured.add(List<LlmMessage>.of(messages));
          return const LlmResponse(content: 'ok');
        },
      );
      addTearDown(ctrl.dispose);

      await ctrl.send(
        '猫',
        allowedSearchSources: const <String>{'custom_js_wnacg', 'jm', 'picacg'},
        persistSelections: false,
      );

      // 结构化选择没有 #搜绅士 文本，回显来自 scopeTagNames（有效来源 → 标签名）。
      expect(ctrl.displayMessages.first.promptTagNames,
          containsAll(<String>['搜pica', '搜jm', '搜绅士']));
      final content = jsonDecode(captured.single
          .singleWhere((message) => message.role == 'user')
          .content!) as Map<String, dynamic>;
      final context = content['turn_context'] as Map<String, dynamic>;
      expect(context['online_sources'],
          <String>['picacg', 'jm', 'custom_js_wnacg'],
          reason: '内置 6 源原序在前，JS 源追加在后');
    });
  });

  // ── #搜绅士 标签协议与长期序列化 ────────────────────────────────────────────

  group('#搜绅士 来源标签', () {
    test('映射放末尾：搜绅士 → custom_js_wnacg；解析/反查/保留名校验自动生效', () {
      expect(aiPromptSourceTagToSource['搜绅士'], 'custom_js_wnacg');
      expect(aiPromptSourceTagToSource.keys.last, '搜绅士',
          reason: '只保留这一个 JS 源标签，放映射末尾');
      expect(aiPromptSourceTagToSource, hasLength(7),
          reason: '不逐源加标签：6 内置 + 搜绅士');

      expect(sourceForAiPromptTagName('#搜绅士'), 'custom_js_wnacg');
      expect(sourceForAiPromptTagName('搜绅士'), 'custom_js_wnacg');
      expect(aiPromptTagNameForSource('custom_js_wnacg'), '搜绅士');
      expect(aiPromptTagNameForSource('custom_js_alpha'), isNull,
          reason: '其它 JS 源不配置 #搜xxx');

      final parsed = parseAiPromptTags('#搜绅士 猫');
      expect(parsed.sourceTags, <String>{'custom_js_wnacg'});
      expect(parsed.recognizedNames, <String>['搜绅士']);
      expect(parsed.userText, '猫');

      expect(validateAiPromptTagName('搜绅士'), isNotNull,
          reason: '固定来源标签不能再被新建为普通标签');
    });

    test('visibleAiPromptSourceTagNames：isListed 对 JS 源恒 true，搜绅士始终可见', () {
      final configOff = ComicSourceSettings(r18SourcesVisible: false);
      expect(configOff.isSourceListed('custom_js_wnacg'), isTrue,
          reason: '非内置源不在 R18 开关范围内，恒 visible');
      expect(
        visibleAiPromptSourceTagNames(configOff.isSourceListed),
        <String>['搜pixiv', '搜komiic', '搜绅士'],
        reason: 'R18 关闭只隐藏 4 个内置源标签；搜绅士不经过 R18 集合',
      );
      final configOn = ComicSourceSettings(r18SourcesVisible: true);
      expect(
        visibleAiPromptSourceTagNames(configOn.isSourceListed),
        <String>[
          '搜pica',
          '搜jm',
          '搜eh',
          '搜nh',
          '搜pixiv',
          '搜komiic',
          '搜绅士',
        ],
      );
    });

    test('AiConversationStore 长期来源序列化：内置 6 源原序 + JS key 排序追加，不丢搜绅士', () {
      final json = AiConversationStore.serializeConversationForTesting(
        id: 'id',
        title: 'title',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026, 1, 2),
        displayMessages: const <AiChatMessage>[],
        history: const <LlmMessage>[],
        persistentAllowedSearchSources: const <String>{
          'custom_js_wnacg',
          'nhentai',
          'custom_js_Alpha',
          'picacg',
        },
      );
      expect(json['persistentAllowedSearchSources'],
          <String>['picacg', 'nhentai', 'custom_js_Alpha', 'custom_js_wnacg'],
          reason: '不能沿用「只用 6 源 order 过滤」——会把 JS 源静默丢掉');

      // 只有 JS 源时也能序列化（以前 order 过滤后为空 → null）。
      final jsOnly = AiConversationStore.serializeConversationForTesting(
        id: 'id2',
        title: 'title',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026, 1, 2),
        displayMessages: const <AiChatMessage>[],
        history: const <LlmMessage>[],
        persistentAllowedSearchSources: const <String>{'custom_js_wnacg'},
      );
      expect(jsOnly['persistentAllowedSearchSources'],
          <String>['custom_js_wnacg']);
    });
  });
}
