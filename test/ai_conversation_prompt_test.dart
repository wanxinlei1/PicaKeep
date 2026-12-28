import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_capabilities.dart';
import 'package:picakeep/foundation/ai/ai_conversation.dart';
import 'package:picakeep/foundation/ai/ai_conversation_store.dart';
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart';
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/ai/llm_client.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';

void main() {
  setUp(() {
    // 40 计划：本文件多处用 jm/picacg 作为来源限制样本；R18 默认关闭会把
    // 这些来源过滤掉导致语义改变。统一开启四源可见，默认关闭的反向行为由
    // `#搜本地 / 仅在线有效范围` 组末尾的专门用例覆盖。
    appdata.settings[comicSourceSettingsIndex] =
        ComicSourceSettings(r18SourcesVisible: true).encode();
  });

  test('AiChatMessage 标签快照向后兼容并可往返', () {
    final old = AiChatMessage.fromJson({
      'type': 'user',
      'text': '旧消息',
      'createdAt': '2026-07-10T00:00:00.000Z',
    });
    expect(old.promptTagNames, isEmpty);

    final message = AiChatMessage.user(
      '#搜jm 测试',
      promptTagNames: const ['搜jm', '#搜角色'],
    );
    final restored = AiChatMessage.fromJson(message.toJson());
    expect(restored.promptTagNames, const ['搜jm', '搜角色']);
  });

  test('version 2 保存长期快照并按固定顺序保存来源', () {
    final json = AiConversationStore.serializeConversationForTesting(
      id: 'id',
      title: 'title',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026, 1, 2),
      displayMessages: [
        AiChatMessage.user('#搜jm', promptTagNames: const ['搜jm']),
      ],
      history: [LlmMessage.user('继续处理')],
      persistentPromptTags: const [
        AiPromptTag(name: '搜角色', prompt: '旧'),
        AiPromptTag(name: '搜角色', prompt: '新'),
      ],
      persistentAllowedSearchSources: const {'nhentai', 'picacg'},
    );

    expect(json['version'], 2);
    expect(json['persistentPromptTags'], [
      {'name': '搜角色', 'prompt': '新'},
    ]);
    expect(json['persistentAllowedSearchSources'], ['picacg', 'nhentai']);
    expect(
      (json['displayMessages'] as List).single['promptTagNames'],
      ['搜jm'],
    );
    expect(json.containsKey('persistentLocalOnly'), isFalse);
  });

  test('version 2 保存 persistentLocalOnly，仅显式为 true 时才写入该键', () {
    final jsonWithLocalOnly =
        AiConversationStore.serializeConversationForTesting(
      id: 'id',
      title: 'title',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026, 1, 2),
      displayMessages: const [],
      history: const [],
      persistentLocalOnly: true,
    );
    expect(jsonWithLocalOnly['persistentLocalOnly'], true);

    final jsonWithoutLocalOnly =
        AiConversationStore.serializeConversationForTesting(
      id: 'id',
      title: 'title',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026, 1, 2),
      displayMessages: const [],
      history: const [],
      persistentLocalOnly: null,
    );
    expect(jsonWithoutLocalOnly.containsKey('persistentLocalOnly'), isFalse);
  });

  test('缺失 persistentLocalOnly 字段时默认 false，version 2 可正常恢复 true', () {
    final base = <String, dynamic>{
      'id': 'id',
      'title': 'title',
      'createdAt': '2026-07-10T00:00:00.000Z',
      'displayMessages': <dynamic>[],
      'history': <dynamic>[],
    };

    final missingField = AiConversationController.restoreForTesting({
      ...base,
      'version': 2,
    });
    expect(missingField.effectiveLocalOnly, isFalse);

    final withLocalOnly = AiConversationController.restoreForTesting({
      ...base,
      'version': 2,
      'persistentLocalOnly': true,
    });
    expect(withLocalOnly.effectiveLocalOnly, isTrue);
  });

  test('version 1 忽略新增元数据，version 2 恢复长期状态', () {
    final base = <String, dynamic>{
      'id': 'id',
      'title': 'title',
      'createdAt': '2026-07-10T00:00:00.000Z',
      'displayMessages': <dynamic>[],
      'history': <dynamic>[],
      'persistentPromptTags': [
        {'name': '搜角色', 'prompt': '策略'},
      ],
      'persistentAllowedSearchSources': ['jm'],
    };

    final old = AiConversationController.restoreForTesting({
      ...base,
      'version': 1,
    });
    expect(old.persistentPromptTags, isEmpty);
    expect(old.persistentAllowedSearchSources, isNull);

    final current = AiConversationController.restoreForTesting({
      ...base,
      'version': 2,
    });
    expect(current.persistentPromptTags.single.prompt, '策略');
    expect(current.persistentAllowedSearchSources, {'jm'});
    final request = current.buildRequestMessagesForTesting();
    expect(request.first.content, contains('结果明显少于用户期望'));
    expect(request.length, 1);
  });

  // 06 S1：中文请求串是**追加**在 base system 末尾的一段独立文本，不是重写
  // 规则文本。这里守卫「开关关闭 = 原文、开启 = 原文 + 追加串」这一契约，
  // 并确认规则 9（JM ID 彩蛋）等既有规则原文未变。
  group('中文思考请求串（06 S1）', () {
    AiConversationController buildCtrl() =>
        AiConversationController.restoreForTesting({
          'id': 'chinese-suffix',
          'title': 'title',
          'createdAt': '2026-07-10T00:00:00.000Z',
          'displayMessages': <dynamic>[],
          'history': <dynamic>[],
          'version': 2,
        });

    test('关闭时 system 不含追加串，且规则 9 原文保持', () {
      final ctrl = buildCtrl();
      final system = ctrl.buildRequestMessagesForTesting().first.content!;
      expect(system, isNot(contains(aiChineseReasoningPromptSuffix)));
      expect(system, isNot(contains('思考中的自然语言及最终回复均使用中文')));
      expect(system, contains('"JM ID 解码"彩蛋'));
      expect(system, contains('用中文回复'));
    });

    test('开启时是原文 + 追加串，且不新增请求字段', () {
      final ctrl = buildCtrl();
      final before = ctrl.buildRequestMessagesForTesting().single;
      appdata.settings[aiChineseReasoningSettingIndex] = '1';
      addTearDown(() => appdata.settings[aiChineseReasoningSettingIndex] = '0');

      final request = ctrl.buildRequestMessagesForTesting();
      expect(request, hasLength(1), reason: '不新增 system/请求字段');
      final after = request.single;
      expect(after.role, 'system');
      expect(after.content, '${before.content}$aiChineseReasoningPromptSuffix');
      // 工具与参数不变：中文请求只影响 system 文本。
      expect(after.toolCalls, isNull);
      expect(after.toJson().keys, before.toJson().keys);
    });

    test('恢复旧会话时按当前开关重建 system，历史旧 system 被丢弃', () {
      final ctrl = AiConversationController.restoreForTesting({
        'id': 'chinese-restore',
        'title': 'title',
        'createdAt': '2026-07-10T00:00:00.000Z',
        'displayMessages': <dynamic>[],
        'history': [
          {'role': 'system', 'content': '旧的软措辞：请尽量用中文进行思考'},
          {'role': 'user', 'content': '旧消息'},
        ],
        'version': 2,
      });
      appdata.settings[aiChineseReasoningSettingIndex] = '1';
      addTearDown(() => appdata.settings[aiChineseReasoningSettingIndex] = '0');

      final request = ctrl.buildRequestMessagesForTesting();
      expect(request.first.role, 'system');
      expect(request.first.content, contains(aiChineseReasoningPromptSuffix));
      expect(request.first.content, isNot(contains('请尽量用中文进行思考')));
      expect(request.where((m) => m.role == 'system'), hasLength(1));
      expect(request.map((m) => m.content), contains('旧消息'));
    });
  });

  test('schema 收窄深复制且不污染原 schema', () {
    final original = <String, Object?>{
      'name': 'search_online',
      'parameters': <String, Object?>{
        'properties': <String, Object?>{
          'source': <String, Object?>{
            'enum': <String>['picacg', 'jm', 'ehentai', 'nhentai'],
          },
        },
      },
    };
    final constrained = constrainAiToolSchemasBySources(
      [original],
      const {'jm', 'picacg'},
    );
    final source = (((constrained.single['parameters'] as Map)['properties']
        as Map)['source'] as Map);
    expect(source['enum'], ['picacg', 'jm']);
    final originalSource = (((original['parameters'] as Map)['properties']
        as Map)['source'] as Map);
    expect(originalSource['enum'], ['picacg', 'jm', 'ehentai', 'nhentai']);
  });

  group('40 计划 §7.2.5：来源 enum 收窄、隐藏源拦截与 R18 工具暴露', () {
    late Directory schemaRoot;
    setUpAll(() async {
      // `_getEnabledToolSchemas` 会经 `AiToolPluginStore.instance` 读取
      // `${App.dataPath}/ai_tool_plugins/plugins.json`；纯逻辑用例也必须先给出
      // 一个隔离的临时数据根，不能依赖真实用户目录。
      schemaRoot = await Directory.systemTemp.createTemp('ai_prompt_schema_');
      App.dataPath = schemaRoot.path;
    });
    tearDownAll(() async {
      if (await schemaRoot.exists()) await schemaRoot.delete(recursive: true);
    });

    Map<String, Object?> sourceSchemaOf(Map<String, Object?> schema) {
      final properties = ((schema['parameters'] as Map)['properties'] as Map);
      if (schema['name'] == 'display_result_list') {
        final itemSchema = ((properties['items'] as Map)['items'] as Map);
        return ((itemSchema['properties'] as Map)['source'] as Map)
            .cast<String, Object?>();
      }
      return (properties['source'] as Map).cast<String, Object?>();
    }

    test('来源工具的 enum 收窄正确且原 schema 不被污染', () {
      const toolNames = <String>{
        'search_online',
        'get_comic_detail',
        'download_comic',
        'display_result_list',
      };
      final schemas = AiCapabilities.registry
          .toolSchemas()
          .where((schema) => toolNames.contains(schema['name']))
          .toList();
      expect(schemas.map((schema) => schema['name']), containsAll(toolNames));

      // 调用前对每个 schema 做一次 JSON 快照：收窄必须走深复制，共享/const
      // 的嵌套 Map/List 一律不能原地改写。
      final snapshots = <String, String>{
        for (final schema in schemas)
          schema['name'].toString(): jsonEncode(schema),
      };

      final constrained = constrainAiToolSchemasBySources(
        schemas,
        const {'picacg', 'pixiv', 'komiic'},
      );
      Map<String, Object?> byName(String name) =>
          constrained.singleWhere((schema) => schema['name'] == name);

      for (final name in const [
        'search_online',
        'get_comic_detail',
        'display_result_list',
      ]) {
        expect(
          sourceSchemaOf(byName(name))['enum'],
          ['picacg', 'pixiv', 'komiic'],
          reason: '$name 的 source enum 应按固定来源顺序收窄',
        );
      }
      // download_comic 的静态 enum 是六个内置源；传入集合是它的子集时同样
      // 按 `_orderedAiSources` 顺序收窄（125 号计划：pixiv / komiic 已可下载）。
      expect(
        sourceSchemaOf(byName('download_comic'))['enum'],
        ['picacg', 'pixiv', 'komiic'],
        reason: 'orderedAllowed 是六源静态 enum 子集时应收窄为该子集',
      );

      // 子集场景仍按 `_orderedAiSources` 顺序输出。
      final downloadOnly = schemas
          .singleWhere((schema) => schema['name'] == 'download_comic');
      final subset = constrainAiToolSchemasBySources(
        [downloadOnly],
        const {'jm', 'picacg'},
      );
      expect(sourceSchemaOf(subset.single)['enum'], ['picacg', 'jm']);

      // R18 开（全部 6 源可见）：download_comic 的 enum 为六源全集。
      final allSix = constrainAiToolSchemasBySources(
        [downloadOnly],
        const {'picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic'},
      );
      expect(
        sourceSchemaOf(allSix.single)['enum'],
        ['picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic'],
      );

      for (final schema in schemas) {
        expect(
          jsonEncode(schema),
          snapshots[schema['name'].toString()],
          reason: '${schema['name']} 的原 schema 被调用污染',
        );
      }
    });

    test('disallowedUnlistedSourceResult：隐藏源 failure，可见源与缺省 source 返回 null', () {
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings().encode(); // 默认 R18 关闭

      for (final toolName in const [
        'search_online',
        'get_comic_detail',
        'download_comic',
      ]) {
        final hidden = disallowedUnlistedSourceResult(
          toolName,
          <String, dynamic>{'source': 'jm'},
        );
        expect(hidden?.ok, isFalse, reason: '$toolName 的隐藏源必须被硬拦截');
        expect(hidden?.message, contains('该来源已隐藏'));

        expect(
          disallowedUnlistedSourceResult(
            toolName,
            <String, dynamic>{'source': 'pixiv'},
          ),
          isNull,
          reason: '$toolName 的可见源必须放行',
        );
      }

      final hiddenList = disallowedUnlistedSourceResult(
        'display_result_list',
        <String, dynamic>{
          'items': [
            {'id': '1', 'title': '可见', 'source': 'pixiv'},
            {'id': '2', 'title': '隐藏', 'source': 'jm'},
          ],
        },
      );
      expect(hiddenList?.ok, isFalse);
      expect(hiddenList?.message, contains('该来源已隐藏'));
      expect(
        disallowedUnlistedSourceResult(
          'display_result_list',
          <String, dynamic>{
            'items': [
              {'id': '1', 'title': '可见', 'source': 'pixiv'},
            ],
          },
        ),
        isNull,
      );

      // 以图搜源结果固定来自 nhentai / e-hentai，R18 关闭时没有可见输出源。
      expect(
        disallowedUnlistedSourceResult(
          'search_by_image',
          <String, dynamic>{},
        )?.ok,
        isFalse,
      );
      // source 缺省/非法保持原语义：交给工具自身的 unsupported source 校验。
      expect(
        disallowedUnlistedSourceResult(
          'search_online',
          <String, dynamic>{'source': 'unknown'},
        ),
        isNull,
      );

      // R18 开启后同样的隐藏源调用必须放行。
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings(r18SourcesVisible: true).encode();
      expect(
        disallowedUnlistedSourceResult(
          'search_online',
          <String, dynamic>{'source': 'jm'},
        ),
        isNull,
      );
      expect(
        disallowedUnlistedSourceResult(
          'search_by_image',
          <String, dynamic>{},
        ),
        isNull,
      );
    });

    test('R18 关闭时 download_comic 仍暴露（enum 仅 pixiv/komiic）、search_by_image 仍不暴露', () async {
      appdata.settings[aiCapabilityDownloadComicSettingIndex] = '1';
      appdata.settings[aiCapabilitySearchByImageSettingIndex] = '1';
      appdata.settings[aiCapabilitySearchOnlineSettingIndex] = '1';
      addTearDown(() {
        appdata.settings[aiCapabilityDownloadComicSettingIndex] = '0';
        appdata.settings[aiCapabilitySearchByImageSettingIndex] = '0';
        appdata.settings[aiCapabilitySearchOnlineSettingIndex] = '0';
      });

      Future<List<Map<String, Object?>>> toolsFor(bool r18Visible,
          {List<String>? allowedSearchSources}) async {
        appdata.settings[comicSourceSettingsIndex] =
            ComicSourceSettings(r18SourcesVisible: r18Visible).encode();
        List<Map<String, Object?>>? captured;
        final ctrl = AiConversationController.restoreForTesting(
          {
            'id': 'tool-schema-${r18Visible ? 'on' : 'off'}-'
                '${allowedSearchSources?.join('-') ?? 'all'}',
            'title': 'title',
            'createdAt': '2026-07-10T00:00:00.000Z',
            'displayMessages': <dynamic>[],
            'history': <dynamic>[],
            'version': 2,
            if (allowedSearchSources != null)
              'persistentAllowedSearchSources': allowedSearchSources,
          },
          chatRequestForTesting: (messages,
              {tools, conversationHash, turn, round}) async {
            captured = tools;
            return const LlmResponse(content: '完成');
          },
        );
        await ctrl.runLlmLoopForTesting();
        ctrl.dispose();
        expect(captured, isNotNull, reason: '注入请求必须拿到 tools 参数');
        return captured!;
      }

      List<String> enumOf(List<Map<String, Object?>> tools, String name) =>
          ((sourceSchemaOf(tools.singleWhere((schema) => schema['name'] == name))
                  ['enum']) as List)
              .cast<String>();

      final hiddenTools = await toolsFor(false);
      final hiddenNames = hiddenTools.map((s) => s['name']).toSet();
      expect(hiddenNames, contains('download_comic'),
          reason: 'download_comic 不再因 R18 关闭整体移除，只按可见源收窄 enum');
      expect(hiddenNames, isNot(contains('search_by_image')));
      expect(hiddenNames, contains('search_online'),
          reason: '其余工具不应被 R18 开关整体误伤');
      expect(enumOf(hiddenTools, 'download_comic'), ['pixiv', 'komiic'],
          reason: 'R18 关闭时 download_comic 的 enum 只剩可见来源');
      final hiddenSearch = hiddenTools
          .singleWhere((schema) => schema['name'] == 'search_online');
      expect(
        sourceSchemaOf(hiddenSearch)['enum'],
        ['pixiv', 'komiic'],
        reason: 'R18 关闭时来源 enum 应只保留可见来源',
      );

      // R18 关 + 历史允许源 #搜jm：允许源与可见源交集为空 → 回退全部可见源，
      // download_comic 的 enum 仍只 [pixiv, komiic]，不得漏出 R18 源。
      final hiddenWithHistoricalAllow =
          await toolsFor(false, allowedSearchSources: ['jm']);
      expect(enumOf(hiddenWithHistoricalAllow, 'download_comic'),
          ['pixiv', 'komiic'],
          reason: '历史 #搜jm 不得把已隐藏的 R18 源写回 download_comic 的 enum');

      final visibleTools = await toolsFor(true);
      final visibleNames = visibleTools.map((s) => s['name']).toSet();
      expect(visibleNames, contains('download_comic'));
      expect(visibleNames, contains('search_by_image'));
      expect(visibleNames, contains('search_online'));
      expect(
        enumOf(visibleTools, 'download_comic'),
        ['picacg', 'jm', 'ehentai', 'nhentai', 'pixiv', 'komiic'],
        reason: 'R18 开时 download_comic 的 enum 为六源全集',
      );
    });
  });

  test('dispatch 前硬拦截返回 failure，无限制与已选来源通过', () {
    final rejected = disallowedSearchSourceResult(
      'search_online',
      {'source': 'nhentai'},
      const {'jm'},
    );
    expect(rejected?.ok, isFalse);
    expect(rejected?.message, contains('当前会话/本轮仅允许：jm'));
    expect(
      disallowedSearchSourceResult(
        'search_online',
        {'source': 'JM'},
        const {'jm'},
      ),
      isNull,
    );
    expect(
      disallowedSearchSourceResult(
        'search_online',
        {'source': 'nhentai'},
        null,
      ),
      isNull,
    );
  });

  group('#搜本地 / 仅在线有效范围', () {
    AiConversationController buildCtrl({
      bool? persistentLocalOnly,
      List<String>? persistentAllowedSearchSources,
    }) {
      return AiConversationController.restoreForTesting({
        'id': 'id',
        'title': 'title',
        'createdAt': '2026-07-10T00:00:00.000Z',
        'displayMessages': <dynamic>[],
        'history': <dynamic>[],
        'version': 2,
        if (persistentLocalOnly != null)
          'persistentLocalOnly': persistentLocalOnly,
        if (persistentAllowedSearchSources != null)
          'persistentAllowedSearchSources': persistentAllowedSearchSources,
      });
    }

    test('无本地限定、无来源限制时 effectiveLocalOnly/effectiveOnlineOnly 均为 false', () {
      final ctrl = buildCtrl();
      expect(ctrl.effectiveLocalOnly, isFalse);
      expect(ctrl.effectiveOnlineOnly, isFalse);
    });

    test('长期仅本地时 effectiveLocalOnly=true，即使已选来源 effectiveOnlineOnly 仍为 false',
        () {
      final ctrl = buildCtrl(
        persistentLocalOnly: true,
        persistentAllowedSearchSources: ['jm'],
      );
      expect(ctrl.effectiveLocalOnly, isTrue);
      expect(ctrl.effectiveOnlineOnly, isFalse);
    });

    test('仅有长期来源限制、无本地限定时 effectiveOnlineOnly=true', () {
      final ctrl = buildCtrl(persistentAllowedSearchSources: ['jm', 'picacg']);
      expect(ctrl.effectiveLocalOnly, isFalse);
      expect(ctrl.effectiveOnlineOnly, isTrue);
    });

    test('isToolAllowedByScope：仅本地时拦截 search_online，放行本地库工具', () {
      expect(
        isToolAllowedByScope('search_online',
            effectiveLocalOnly: true, effectiveOnlineOnly: false),
        isFalse,
      );
      expect(
        isToolAllowedByScope('query_local_library',
            effectiveLocalOnly: true, effectiveOnlineOnly: false),
        isTrue,
      );
      expect(
        isToolAllowedByScope('get_download_status',
            effectiveLocalOnly: true, effectiveOnlineOnly: false),
        isTrue,
      );
    });

    test('isToolAllowedByScope：仅在线时拦截全部本地库工具，放行 search_online', () {
      for (final name in localLibraryToolNames) {
        expect(
          isToolAllowedByScope(name,
              effectiveLocalOnly: false, effectiveOnlineOnly: true),
          isFalse,
          reason: '$name 应被仅在线范围拦截',
        );
      }
      expect(
        isToolAllowedByScope('search_online',
            effectiveLocalOnly: false, effectiveOnlineOnly: true),
        isTrue,
      );
      expect(
        isToolAllowedByScope('get_download_status',
            effectiveLocalOnly: false, effectiveOnlineOnly: true),
        isTrue,
      );
    });

    test('isToolAllowedByScope：都不限制时全部放行', () {
      expect(
        isToolAllowedByScope('search_online',
            effectiveLocalOnly: false, effectiveOnlineOnly: false),
        isTrue,
      );
      for (final name in localLibraryToolNames) {
        expect(
          isToolAllowedByScope(name,
              effectiveLocalOnly: false, effectiveOnlineOnly: false),
          isTrue,
        );
      }
    });

    test('disallowedScopeResult 三种状态下的通过/拒绝与 isToolAllowedByScope 一致', () {
      // 仅本地：search_online 被拒绝
      final blockedOnline = disallowedScopeResult('search_online', true, false);
      expect(blockedOnline?.ok, isFalse);
      expect(blockedOnline?.message, contains('仅本地'));

      // 仅本地：本地库工具通过
      expect(disallowedScopeResult('query_local_library', true, false), isNull);

      // 仅在线：本地库工具被拒绝
      final blockedLocal = disallowedScopeResult('search_local', false, true);
      expect(blockedLocal?.ok, isFalse);
      expect(blockedLocal?.message, contains('仅在线'));

      // 仅在线：search_online 通过
      expect(disallowedScopeResult('search_online', false, true), isNull);

      // 都不限制：任何工具通过
      expect(disallowedScopeResult('search_online', false, false), isNull);
      expect(
        disallowedScopeResult('query_local_library', false, false),
        isNull,
      );
    });

    test('仅本地状态不再作为动态 system 插入全部历史之前', () {
      final ctrl = buildCtrl(persistentLocalOnly: true);
      final request = ctrl.buildRequestMessagesForTesting();
      expect(ctrl.effectiveLocalOnly, isTrue);
      expect(request.length, 1);
      expect(request.single.role, 'system');
      expect(request.single.content, isNot(contains('本轮范围限定')));
    });

    test('仅在线来源状态不再作为动态 system 插入全部历史之前', () {
      final ctrl = buildCtrl(persistentAllowedSearchSources: ['jm']);
      final request = ctrl.buildRequestMessagesForTesting();
      expect(ctrl.effectiveOnlineOnly, isTrue);
      expect(request.length, 1);
      expect(request.single.content, isNot(contains('本轮范围限定')));
    });

    test('47号：单一来源仍保留来源限制状态', () {
      final ctrl = buildCtrl(persistentAllowedSearchSources: ['jm']);
      expect(ctrl.effectiveAllowedSearchSources, {'jm'});
      expect(ctrl.effectiveOnlineOnly, isTrue);
    });

    test('47号：多来源状态保持有序', () {
      final ctrl = buildCtrl(persistentAllowedSearchSources: ['jm', 'picacg']);
      expect(ctrl.effectiveAllowedSearchSources, {'jm', 'picacg'});
      expect(ctrl.effectiveOnlineOnly, isTrue);
    });

    test('同时选中仅本地与来源标签时，工具范围仍以仅本地为准', () {
      final ctrl = buildCtrl(
        persistentLocalOnly: true,
        persistentAllowedSearchSources: ['jm'],
      );
      expect(ctrl.effectiveLocalOnly, isTrue);
      expect(ctrl.effectiveOnlineOnly, isFalse);
    });

    test('R18 内置源默认关闭时隐藏来源限制被过滤，回退为全部可见来源', () {
      // 反向断言：默认 false 时 jm 被隐藏，交集为空回退 null；pixiv 仍生效。
      appdata.settings[comicSourceSettingsIndex] =
          ComicSourceSettings().encode();
      final hiddenOnly = buildCtrl(persistentAllowedSearchSources: ['jm']);
      expect(hiddenOnly.effectiveAllowedSearchSources, isNull);
      expect(hiddenOnly.effectiveOnlineOnly, isFalse);

      final mixed =
          buildCtrl(persistentAllowedSearchSources: ['jm', 'pixiv']);
      expect(mixed.effectiveAllowedSearchSources, {'pixiv'});
      expect(mixed.effectiveOnlineOnly, isTrue);
    });
  });
}
