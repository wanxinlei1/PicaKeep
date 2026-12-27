import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../settings_commit_coordinator.dart'
    show settingsPromptDefaultsMigrationSlot;

// 18 计划 §6.3 步骤 2.3：以下槽位常量已迁移到新布局（原旧 132/136/137）。
const _promptTemplatesSettingIndex = 180;
const _promptTagsLongTermSettingIndex = 181;
const _promptTemplatesInitializedSettingIndex = 182;

/// 06 S1：默认普通标签「一次性补装」的迁移版本槽（[settingsPromptDefaultsMigrationSlot]，新布局 183；旧布局 180）。
///
/// 语义只有两档：`'0'`（或缺失/脏值）= 尚未完成补装；`'1'` = 已完成。
/// 与 182（旧布局 137）分工不同：182 仍只表示「原一次初始化是否做过」，**不**借用它表达
/// 默认项集合演进，否则老用户升级时会被误判成「已初始化所以不再补装」。
///
/// 数值取自 [settingsPromptDefaultsMigrationSlot]（协调器里的单一定义），
/// 这里保留公开名称是为了让既有引用与测试不必改形态。协调器只 import
/// dart/crypto/flutter/shared_preferences/log，不反向依赖本模块，因此这条
/// `show` 引入不引入新的语义依赖。
const aiPromptTagDefaultsMigrationSettingIndex =
    settingsPromptDefaultsMigrationSlot;

/// 06 S1：内置普通标签「解 id」的名称与精确提示词（用户可见文案，逐字固定）。
const aiResolveIdPromptTagName = '解id';
const aiResolveIdPromptTagPrompt = '提取数字，可能会是jm/pixiv/nh的id';

/// 迁移版本归一化：只有精确 `'1'` 算已完成，其余（缺失/空串/脏值）都是未处理。
String normalizeAiPromptTagDefaultsMigrationVersion(String? value) =>
    value == '1' ? '1' : '0';

const aiPromptTagOnlyUserBridge = '请结合当前对话上下文，并按本轮提示词标签继续处理。';

/// 15轮03号计划：空文本+仅图片发送时的桥接语（先例 :10 的标签桥接语）。
/// 若放任空文本进 parseAiPromptTags，剥离后为空的 userText 会被自动替换成
/// [aiPromptTagOnlyUserBridge]（标签导向语），模型会收到与图片无关的语义；
/// 页面层必须抢先用本常量占位。
const aiImageOnlyUserBridge = '请查看并结合我发送的图片回答。';

const aiResetSourceRestrictionTagName = '不限来源';

/// 固定、只读的来源标签名到 `search_online.source` 的协议映射。
///
/// 映射本身**始终全量**：解析与长期持久化协议不能随 R18 可见性开关漂移。
/// UI 展示与「实际生效的来源限制」的过滤走 [visibleAiPromptSourceTagNames] /
/// [filterVisibleAiPromptSources]（由调用方注入 `isSourceListed` 谓词）。
const aiPromptSourceTagToSource = <String, String>{
  '搜pica': 'picacg',
  '搜jm': 'jm',
  '搜eh': 'ehentai',
  '搜nh': 'nhentai',
  // 第十八轮新增来源标签。标签订阅与硬拦截都读这份映射，
  // 加在这里即可获得「来源标签 + schema 过滤 + dispatch 硬拦截」全套行为。
  '搜pixiv': 'pixiv',
  '搜komiic': 'komiic',
  // 127 号计划：JS 自定源**不逐源**加标签，只保留「绅士漫画」这一个（其 JS 源
  // 内部 key 为 wnacg，注册进 ComicSource 的 sourceKey 是 custom_js_wnacg）。
  // 协议映射保持全量、不随能力开关 / 源是否安装漂移：解析与长期持久化协议不能
  // 跟着可见性变。实际生效由 `_visibleAiSourceKeys()` / `aiActiveJsSourceKeys()`
  // 决定——绅士源未启用 / 未选中 / 能力开关关闭时它不在 AI 可用 JS 源里：发送
  // 时该标签按「未识别」滤掉（与隐藏的 R18 内置源标签同口径，回退既有/全部可见
  // 来源），不会真的搜到该源；可见性标签列表仍保留它（isListed 对非内置恒 true）。
  '搜绅士': 'custom_js_wnacg',
};

/// 固定、只读的范围标签名：仅查本地设备库与已连接的远程库快照，不联网。
/// 与来源标签同属固定协议标签，不进入普通标签列表。
/// 对应可见标签为 `#搜本地`（与 `搜pica`/`搜jm` 等来源标签命名风格一致）。
const aiLocalOnlyScopeTagName = '搜本地';

/// 固定协议标签：对本轮附带的图片执行以图搜源（触发 search_by_image 工具），
/// 不进入普通标签列表。只作用于当轮，不参与长期持久化（15轮05号计划）。
const aiSearchByImageTagName = '搜图';

const aiDefaultPromptTags = <AiPromptTag>[
  AiPromptTag(
    name: '搜角色',
    prompt: '搜索角色时，除日文、罗马音、英文全名外，还要考虑以下变体：\n'
        '1. 仅用名字不带姓：包括假名形式（如"ミヨ"而非"桜井ミヨ"）和罗马音形式（如"Miyo"而非'
        '"Sakurai Miyo"）——eh、nhentai 等站点的标题/标签尤其依赖罗马音简称，这个变体对这两个源格外重要；\n'
        '2. 中文音译名：如"ミヨ"的中文常见译名"美代"——中文汉化版标题和标签大量使用音译；\n'
        '3. 玩家/粉丝昵称或简称；\n'
        '全名搜索结果偏少时，依次尝试上述变体，不要只用一种形式就结束。简称/译名结果混杂时结合所属作品名和题材消歧，'
        '排除明显不相关结果。',
  ),
  AiPromptTag(
    name: '搜题材',
    prompt: '按题材/主题搜索时，先考虑同义词、近义概念和子分类，多角度组合尝试，不只使用一个关键词。',
  ),
  AiPromptTag(
    name: '搜标签',
    prompt: '按标签搜索时尝试相关或近义标签组合；结果稀少时放宽过窄标签或更换组合后重试。',
  ),
  AiPromptTag(
    name: aiResetSourceRestrictionTagName,
    prompt: '搜索时不限定单一站点；在可用来源中尝试并汇总。该标签同时表示清除当前/长期来源硬限制。',
  ),
  AiPromptTag(
    name: '结果不足重试',
    prompt: '搜索结果明显偏少时，更换关键词、别名、语言形式或筛选条件后至少再尝试一种策略，不直接把少量结果当最终答案。',
  ),
  // 06 S1：用户截图里手动添加的那条普通标签，本轮升级为内置默认项。
  // 只追加在末尾，既有 5 项的原文与顺序逐字不变（含保存了自定义同名项的安装）。
  AiPromptTag(
    name: aiResolveIdPromptTagName,
    prompt: aiResolveIdPromptTagPrompt,
  ),
];

@immutable
class AiPromptTag {
  const AiPromptTag({required this.name, required this.prompt});

  /// 存储时不带前导 `#`。
  final String name;
  final String prompt;

  AiPromptTag copyWith({String? name, String? prompt}) => AiPromptTag(
        name: name ?? this.name,
        prompt: prompt ?? this.prompt,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name,
        'prompt': prompt,
      };

  factory AiPromptTag.fromJson(Map<String, dynamic> json) {
    final name = json['name'] ?? json['title'] ?? json['label'];
    final prompt =
        json['prompt'] ?? json['content'] ?? json['template'] ?? json['value'];
    if (name is! String || prompt is! String) {
      throw const FormatException('提示词标签必须包含字符串 name 和 prompt');
    }
    return AiPromptTag(name: name, prompt: prompt);
  }

  @override
  bool operator ==(Object other) =>
      other is AiPromptTag && other.name == name && other.prompt == prompt;

  @override
  int get hashCode => Object.hash(name, prompt);

  @override
  String toString() => 'AiPromptTag(name: $name, prompt: $prompt)';
}

@immutable
class AiPromptTagParseResult {
  AiPromptTagParseResult({
    required this.displayText,
    required this.userText,
    required Iterable<AiPromptTag> promptTags,
    required Iterable<String> sourceTags,
    required this.resetSourceRestriction,
    required Iterable<String> recognizedNames,
    this.localOnly = false,
    this.searchByImage = false,
  })  : promptTags = List<AiPromptTag>.unmodifiable(promptTags),
        sourceTags = Set<String>.unmodifiable(sourceTags),
        recognizedNames = List<String>.unmodifiable(recognizedNames);

  final String displayText;
  final String userText;
  final List<AiPromptTag> promptTags;

  /// `search_online.source` 的值，而不是可见标签名。
  final Set<String> sourceTags;
  final bool resetSourceRestriction;

  /// 不带 `#`，按首次出现顺序去重。
  final List<String> recognizedNames;

  /// 是否识别到固定范围标签 `#搜本地`（仅本地设备库/已连接远程库快照，不联网）。
  /// 与 [sourceTags] 可同时为真：本地限定优先，来源集合本身不清空，
  /// 由下游控制器在计算"有效范围"时以本地限定为准。
  final bool localOnly;

  /// 是否识别到固定功能标签 `#搜图`（对本轮附带图片执行以图搜源）。
  /// 只作用于当轮，不参与长期持久化（15轮05号计划）。
  final bool searchByImage;
}

@immutable
class AiPromptTagInitializationResult {
  AiPromptTagInitializationResult({
    required Iterable<AiPromptTag> promptTags,
    required this.promptTemplatesJson,
    required this.initializedValue,
    required this.valuesChanged,
    required this.installedDefaults,
    this.decodeError,
  }) : promptTags = List<AiPromptTag>.unmodifiable(promptTags);

  final List<AiPromptTag> promptTags;
  final String promptTemplatesJson;
  final String initializedValue;
  final bool valuesChanged;
  final bool installedDefaults;
  final String? decodeError;

  bool get hasDecodeError => decodeError != null;
}

String normalizeAiPromptTagName(String value) {
  var normalized = value.trim();
  if (normalized.startsWith('#')) {
    normalized = normalized.substring(1).trim();
  }
  return normalized;
}

/// 返回面向用户的校验错误；返回 null 表示合法。
String? validateAiPromptTagName(
  String value, {
  Iterable<String> existingNames = const <String>[],
  String? originalName,
}) {
  final name = normalizeAiPromptTagName(value);
  if (name.isEmpty) return '标签名不能为空';
  if (name.contains('#')) return '标签名不能包含额外的 #';
  if (RegExp(r'\s', unicode: true).hasMatch(name)) {
    return '标签名不能包含空格或换行';
  }
  if (aiPromptSourceTagToSource.containsKey(name)) {
    return '#$name 是固定来源标签，不能作为普通标签使用';
  }
  if (name == aiLocalOnlyScopeTagName) {
    return '#$name 是固定范围标签，不能作为普通标签使用';
  }
  if (name == aiSearchByImageTagName) {
    return '#$name 是固定功能标签，不能作为普通标签使用';
  }

  final ignoredName =
      originalName == null ? null : normalizeAiPromptTagName(originalName);
  if (existingNames.any((item) {
    final existing = normalizeAiPromptTagName(item);
    return existing == name && existing != ignoredName;
  })) {
    return '标签名 #$name 已存在';
  }
  return null;
}

List<AiPromptTag> validateAiPromptTags(Iterable<AiPromptTag> tags) {
  final result = <AiPromptTag>[];
  final names = <String>[];
  for (final tag in tags) {
    final normalizedName = normalizeAiPromptTagName(tag.name);
    final error = validateAiPromptTagName(
      normalizedName,
      existingNames: names,
    );
    if (error != null) throw FormatException(error);
    names.add(normalizedName);
    result.add(AiPromptTag(name: normalizedName, prompt: tag.prompt));
  }
  return List<AiPromptTag>.unmodifiable(result);
}

String encodeAiPromptTags(Iterable<AiPromptTag> tags) =>
    jsonEncode(validateAiPromptTags(tags).map((tag) => tag.toJson()).toList());

/// 解码当前数组格式，并兼容旧的 `{ "tags": [...] }` 包装格式、
/// `{ "标签名": "提示词" }` 映射格式以及常见旧字段名。
List<AiPromptTag> decodeAiPromptTags(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return const <AiPromptTag>[];

  final dynamic decoded;
  try {
    decoded = jsonDecode(trimmed);
  } on FormatException catch (error) {
    throw FormatException('提示词标签 JSON 无法解析：${error.message}');
  }

  late final Iterable<AiPromptTag> tags;
  if (decoded is List<dynamic>) {
    tags = decoded.map(_decodePromptTagItem);
  } else if (decoded is Map<String, dynamic>) {
    final wrappedTags = decoded['tags'];
    if (wrappedTags is List<dynamic>) {
      tags = wrappedTags.map(_decodePromptTagItem);
    } else {
      tags = decoded.entries.map((entry) {
        if (entry.value is! String) {
          throw const FormatException('旧版提示词标签映射的值必须是字符串');
        }
        return AiPromptTag(name: entry.key, prompt: entry.value as String);
      });
    }
  } else {
    throw const FormatException('提示词标签 JSON 顶层必须是数组或对象');
  }
  return validateAiPromptTags(tags);
}

AiPromptTag _decodePromptTagItem(dynamic item) {
  if (item is! Map) {
    throw const FormatException('提示词标签数组元素必须是对象');
  }
  return AiPromptTag.fromJson(Map<String, dynamic>.from(item));
}

String? sourceForAiPromptTagName(String name) =>
    aiPromptSourceTagToSource[normalizeAiPromptTagName(name)];

String? aiPromptTagNameForSource(String source) {
  for (final entry in aiPromptSourceTagToSource.entries) {
    if (entry.value == source) return entry.key;
  }
  return null;
}

/// 固定来源标签中当前可见的标签名（不含前导 `#`）。
///
/// R18 关闭时只返回 pixiv / komiic 对应的标签，供聊天页来源 chips 与设置页
/// 「固定来源标签（只读）」列表过滤；协议映射 [aiPromptSourceTagToSource]
/// 保持全量，不走这里改写。[isListed] 生产传
/// `ComicSourceSettings.fromSettings(appdata.settings).isSourceListed`，
/// 本文件因此不反向依赖 settings / appdata。
List<String> visibleAiPromptSourceTagNames(
  bool Function(String source) isListed,
) =>
    <String>[
      for (final entry in aiPromptSourceTagToSource.entries)
        if (isListed(entry.value)) entry.key,
    ];

/// 把来源集合过滤到当前可见来源；过滤后为空返回 `null`（= 无来源限制）。
///
/// 用于手输标签解析结果与结构化选中的来源落地：隐藏来源按「未识别」处理，
/// 不进入实际生效的来源限制，也不抛错。集合值必须是 `search_online.source`
/// 的规范值（调用方先做归一化）。
Set<String>? filterVisibleAiPromptSources(
  Iterable<String> sources,
  bool Function(String source) isListed,
) {
  final filtered = <String>{
    for (final source in sources)
      if (isListed(source)) source,
  };
  return filtered.isEmpty ? null : filtered;
}

/// 纯逻辑的一次性初始化决策。非法原始 JSON 会原样保留，只回退为空列表。
AiPromptTagInitializationResult initializeAiPromptTagSettings({
  required String promptTemplatesJson,
  required String initializedValue,
}) {
  List<AiPromptTag> tags;
  String? decodeError;
  try {
    tags = decodeAiPromptTags(promptTemplatesJson);
  } on FormatException catch (error) {
    tags = const <AiPromptTag>[];
    decodeError = error.message;
  }

  var nextJson = promptTemplatesJson;
  var installedDefaults = false;
  final needsInitialization = initializedValue != '1';
  if (needsInitialization && decodeError == null && tags.isEmpty) {
    tags = aiDefaultPromptTags;
    nextJson = encodeAiPromptTags(tags);
    installedDefaults = true;
  }

  final nextInitializedValue = needsInitialization ? '1' : initializedValue;
  return AiPromptTagInitializationResult(
    promptTags: tags,
    promptTemplatesJson: nextJson,
    initializedValue: nextInitializedValue,
    valuesChanged: nextJson != promptTemplatesJson ||
        nextInitializedValue != initializedValue,
    installedDefaults: installedDefaults,
    decodeError: decodeError,
  );
}

/// 06 S1 纯逻辑：默认普通标签的一次性补装决策。
///
/// 与 [initializeAiPromptTagSettings]（182 的「一次初始化」；原旧 137）分工：
/// * 182（原旧 137）只管「首次安装要不要装整套默认集合」；
/// * 本函数只管「集合后来新增的内置项，对**已初始化**的老安装补装一次」。
/// 两者都不使用 [AiPromptTagSettingsController.restoreDefaults]——那是整体替换，
/// 会把用户自定义项抹掉。
///
/// 决策规则（逐条对应 06 计划 §5.2 步骤 3、4 与 §6「普通标签」反例）：
/// 1. 迁移版本已为 `'1'`：完全 no-op（不读、不改、不标），保证「迁移后删除/
///    清空不复活」。重复调用幂等。
/// 2. 保存 JSON 损坏：**保留原文与错误**，不按空表覆盖、**不**标迁移成功，
///    交由用户在设置页「恢复默认」显式处理。
/// 3. 合法列表（只迁移新增解id）：按名字（去 `#` 归一化后）判断是否已存在同名项。已存在则原文、
///    顺序、位置一律不动（不覆盖同名自定义），只把版本标为 `'1'`。
/// 4. 缺少「解id」：把「解id」**尾部追加**，其余项顺序不变；同时标版本 `'1'`。
/// 5. 版本未处理但列表为空：视为「合法空表只有一种来源——已初始化后用户主动
///    清空」，因此补入「解id」并标版本，保证清空后重启**不再**复活；但本次
///    清空发生在补装之前，属于一次性补装的既定范围（见 05 调研 §9.6：
///    迁移前的人工删除没有墓碑，无法辨别）。
AiPromptTagDefaultsMigrationResult migrateAiPromptTagDefaults({
  required String promptTemplatesJson,
  required String migrationVersionValue,
  Iterable<AiPromptTag> defaults = aiDefaultPromptTags,
}) {
  final normalizedVersion =
      normalizeAiPromptTagDefaultsMigrationVersion(migrationVersionValue);
  if (normalizedVersion == '1') {
    // 已处理：不再解析、不再改写，连损坏 JSON 也保持原样（不额外抛错）。
    List<AiPromptTag> tags;
    String? decodeError;
    try {
      tags = decodeAiPromptTags(promptTemplatesJson);
    } on FormatException catch (error) {
      tags = const <AiPromptTag>[];
      decodeError = error.message;
    }
    return AiPromptTagDefaultsMigrationResult(
      promptTags: tags,
      promptTemplatesJson: promptTemplatesJson,
      migrationVersionValue: normalizedVersion,
      valuesChanged: false,
      appendedTagNames: const <String>[],
      decodeError: decodeError,
    );
  }

  List<AiPromptTag> tags;
  try {
    tags = decodeAiPromptTags(promptTemplatesJson);
  } on FormatException catch (error) {
    // 坏 JSON：不覆盖、不标成功。原文与错误一起交给调用方与设置页。
    return AiPromptTagDefaultsMigrationResult(
      promptTags: const <AiPromptTag>[],
      promptTemplatesJson: promptTemplatesJson,
      migrationVersionValue: normalizedVersion,
      valuesChanged: false,
      appendedTagNames: const <String>[],
      decodeError: error.message,
    );
  }

  final existingNames = <String>{
    for (final tag in tags) normalizeAiPromptTagName(tag.name),
  };
  final appended = <AiPromptTag>[];
  // 保持完整默认集作为参数契约；本次迁移只补当前新增的「解id」。
  for (final tag in defaults) {
    final name = normalizeAiPromptTagName(tag.name);
    if (name != aiResolveIdPromptTagName || existingNames.contains(name)) {
      continue;
    }
    existingNames.add(name);
    appended.add(AiPromptTag(name: name, prompt: tag.prompt));
  }

  final nextTags = appended.isEmpty
      ? <AiPromptTag>[...tags]
      : <AiPromptTag>[...tags, ...appended];
  final nextJson =
      appended.isEmpty ? promptTemplatesJson : encodeAiPromptTags(nextTags);
  return AiPromptTagDefaultsMigrationResult(
    promptTags: List<AiPromptTag>.unmodifiable(nextTags),
    promptTemplatesJson: nextJson,
    // 无论是否真的追加，都标记「本机已处理」：已存在同名项的安装若一直不标，
    // 用户之后删掉它就会被下次启动补回来（违反「删除不复活」）。
    migrationVersionValue: '1',
    valuesChanged: nextJson != promptTemplatesJson || normalizedVersion != '1',
    appendedTagNames: List<String>.unmodifiable(appended.map((t) => t.name)),
    decodeError: null,
  );
}

@immutable
class AiPromptTagDefaultsMigrationResult {
  AiPromptTagDefaultsMigrationResult({
    required Iterable<AiPromptTag> promptTags,
    required this.promptTemplatesJson,
    required this.migrationVersionValue,
    required this.valuesChanged,
    required Iterable<String> appendedTagNames,
    this.decodeError,
  })  : promptTags = List<AiPromptTag>.unmodifiable(promptTags),
        appendedTagNames = List<String>.unmodifiable(appendedTagNames);

  final List<AiPromptTag> promptTags;
  final String promptTemplatesJson;
  final String migrationVersionValue;
  final bool valuesChanged;

  /// 本次实际追加的内置项名（去 `#`）。为空表示「原本就有同名项」或「已处理」。
  final List<String> appendedTagNames;
  final String? decodeError;

  bool get hasDecodeError => decodeError != null;
}

AiPromptTagParseResult parseAiPromptTags(
  String displayText, {
  Iterable<AiPromptTag> promptTags = const <AiPromptTag>[],
  bool resetSourceRestriction = false,
}) {
  final validatedTags = validateAiPromptTags(promptTags);
  final ordinaryByName = <String, AiPromptTag>{
    for (final tag in validatedTags) tag.name: tag,
  };
  final matchNames = <String>{
    ...ordinaryByName.keys,
    ...aiPromptSourceTagToSource.keys,
    aiLocalOnlyScopeTagName,
    aiSearchByImageTagName,
  }.toList()
    ..sort((a, b) {
      final lengthOrder = b.length.compareTo(a.length);
      return lengthOrder != 0 ? lengthOrder : a.compareTo(b);
    });

  final matches = <_PromptTagMatch>[];
  var index = 0;
  while (index < displayText.length) {
    if (displayText.codeUnitAt(index) != 0x23 ||
        !_isPromptTagBoundary(displayText, index - 1)) {
      index++;
      continue;
    }

    _PromptTagMatch? found;
    for (final name in matchNames) {
      final token = '#$name';
      if (!displayText.startsWith(token, index)) continue;
      final end = index + token.length;
      if (!_isPromptTagBoundary(displayText, end)) continue;
      found = _PromptTagMatch(start: index, end: end, name: name);
      break;
    }
    if (found == null) {
      index++;
      continue;
    }
    matches.add(found);
    index = found.end;
  }

  final recognizedNames = <String>[];
  final recognizedNameSet = <String>{};
  final selectedPromptTags = <AiPromptTag>[];
  final selectedPromptNames = <String>{};
  final selectedSources = <String>{};
  var shouldResetSources = resetSourceRestriction;
  var localOnly = false;
  var searchByImage = false;

  for (final match in matches) {
    if (recognizedNameSet.add(match.name)) recognizedNames.add(match.name);
    final ordinaryTag = ordinaryByName[match.name];
    if (ordinaryTag != null && selectedPromptNames.add(match.name)) {
      selectedPromptTags.add(ordinaryTag);
    }
    final source = aiPromptSourceTagToSource[match.name];
    if (source != null) selectedSources.add(source);
    if (match.name == aiResetSourceRestrictionTagName) {
      shouldResetSources = true;
    }
    if (match.name == aiLocalOnlyScopeTagName) {
      localOnly = true;
    }
    if (match.name == aiSearchByImageTagName) {
      searchByImage = true;
    }
  }

  if (shouldResetSources) selectedSources.clear();

  final buffer = StringBuffer();
  var previousEnd = 0;
  for (final match in matches) {
    buffer.write(displayText.substring(previousEnd, match.start));
    previousEnd = match.end;
  }
  buffer.write(displayText.substring(previousEnd));
  final strippedText = _cleanPromptTagStrippedText(buffer.toString());

  return AiPromptTagParseResult(
    displayText: displayText,
    userText: strippedText.isEmpty ? aiPromptTagOnlyUserBridge : strippedText,
    promptTags: selectedPromptTags,
    sourceTags: selectedSources,
    resetSourceRestriction: shouldResetSources,
    recognizedNames: recognizedNames,
    localOnly: localOnly,
    searchByImage: searchByImage,
  );
}

bool _isPromptTagBoundary(String text, int index) {
  if (index < 0 || index >= text.length) return true;
  final character = text.substring(index, index + 1);
  return RegExp(r'''[\s#，。！？、,.!?;；:：()（）\[\]{}<>《》“”"'`~…]''')
      .hasMatch(character);
}

String _cleanPromptTagStrippedText(String value) => value
    .replaceAll(RegExp(r'[ \t]+'), ' ')
    .replaceAll(RegExp(r' *\n *'), '\n')
    .replaceAll(RegExp(r'\n{3,}'), '\n\n')
    .trim();

class _PromptTagMatch {
  const _PromptTagMatch({
    required this.start,
    required this.end,
    required this.name,
  });

  final int start;
  final int end;
  final String name;
}

/// 06 S1：把受保护槽位（新布局 180/181/182/183，原旧 132/136/137/180）交给共享提交协调器的回调签名。
///
/// 生产由 `base.dart` 注入 `SettingsCommitCoordinator`；本模块仅引用槽位常量，
/// 不依赖具体提交实现，便于隔离测试。
/// 传入时该回调是唯一提交路径；未传入只允许出现在 `detached` 隔离测试里。
typedef AiPromptTagSettingsCommit = Future<void> Function(
    Map<int, String> changes);

enum _PromptTagPersistenceOperation { defaultsMigration, save }

/// 设置页与所有已打开聊天页面应共同监听此单例。
class AiPromptTagSettingsController extends ChangeNotifier {
  AiPromptTagSettingsController._();

  static final AiPromptTagSettingsController instance =
      AiPromptTagSettingsController._();

  List<String> Function()? _settingsProvider;
  FutureOr<void> Function()? _persistSettings;
  AiPromptTagSettingsCommit? _commitPromptTagSettings;
  Future<void> Function()? _ensureStorageReady;
  bool _allowLegacyPersistFallback = false;
  List<AiPromptTag> _promptTags = const <AiPromptTag>[];
  bool _longTermEnabled = false;
  bool _isInitialized = false;
  String? _loadError;
  Future<void>? _initializing;

  /// 默认项初始化/补装提交失败，与用户编辑失败分开保存。
  String? _defaultsMigrationError;

  /// 用户新增、编辑、删除或切换长期设置时最近一次保存失败的原因。
  String? _saveError;

  /// 默认标签补装被跳过时的原因（标记槽缺席等）；正常情况下应为 null。
  String? _defaultsMigrationBlockedReason;

  /// 183（默认项补装槽，原旧 180）补装决策里发现的坏 JSON 错误（保留原文、不标成功）。
  String? _defaultsDecodeError;

  /// 绑定应用的 settings 存储。`base.dart` 在创建/重建 Appdata 时调用。
  ///
  /// [commitPromptTagSettings] 是 06 S1 的受保护三槽提交入口，生产**必须**注入。
  /// [ensureStorageReady] 由生产注入真实设置恢复入口；失败时不读取或迁移标签槽，
  /// 保持未初始化，调用方可通过 [retryPendingDefaultsMigration] 再次恢复。
  /// [allowLegacyPersistFallback] 只允许 [detached]（隔离测试）打开：它退回
  /// 全量 [persistSettings]，没有 prepare/commit 记录与崩溃恢复，**不**算 S1
  /// 完成，也绝不能出现在生产路径里。
  AiPromptTagSettingsController configureStorage({
    required List<String> Function() settingsProvider,
    FutureOr<void> Function()? persistSettings,
    AiPromptTagSettingsCommit? commitPromptTagSettings,
    Future<void> Function()? ensureStorageReady,
    bool allowLegacyPersistFallback = false,
  }) {
    _settingsProvider = settingsProvider;
    _persistSettings = persistSettings;
    _commitPromptTagSettings = commitPromptTagSettings;
    _ensureStorageReady = ensureStorageReady;
    _allowLegacyPersistFallback = allowLegacyPersistFallback;
    _promptTags = const <AiPromptTag>[];
    _longTermEnabled = false;
    _isInitialized = false;
    _loadError = null;
    _defaultsMigrationError = null;
    _saveError = null;
    _defaultsMigrationBlockedReason = null;
    _defaultsDecodeError = null;
    _initializing = null;
    return this;
  }

  /// 仅供纯逻辑测试或隔离存储环境使用；应用代码应使用 [instance]。
  @visibleForTesting
  factory AiPromptTagSettingsController.detached({
    required List<String> settings,
    FutureOr<void> Function()? persistSettings,
    AiPromptTagSettingsCommit? commitPromptTagSettings,
    Future<void> Function()? ensureStorageReady,
  }) {
    return AiPromptTagSettingsController._().configureStorage(
      settingsProvider: () => settings,
      persistSettings: persistSettings ?? () {},
      commitPromptTagSettings: commitPromptTagSettings,
      ensureStorageReady: ensureStorageReady,
      // 隔离测试没有协调器，显式允许旧 persist 回退；生产路径不传此开关。
      allowLegacyPersistFallback: true,
    );
  }

  List<AiPromptTag> get promptTags => _promptTags;
  List<AiPromptTag> get tags => promptTags;
  bool get longTermEnabled => _longTermEnabled;
  bool get isLongTermEnabled => longTermEnabled;
  bool get isInitialized => _isInitialized;
  String? get loadError => _loadError;
  bool get hasInvalidStoredJson => _loadError != null;

  /// 最近一次持久化失败的兼容查询；界面应使用下方分类后的错误。
  String? get persistenceError => _saveError ?? _defaultsMigrationError;

  /// 默认项初始化或补装失败；只允许通过迁移重试入口重新计算。
  String? get defaultsMigrationError => _defaultsMigrationError;

  /// 用户操作的保存失败；调用方仍通过抛出的异常显示本次操作反馈。
  String? get saveError => _saveError;

  /// 默认标签补装无法进行的原因（例如 183 标记槽缺失）；null 表示正常。
  String? get defaultsMigrationBlockedReason => _defaultsMigrationBlockedReason;

  /// 生产环境是否接了受保护提交入口（false 只应出现在隔离测试）。
  bool get hasProtectedCommit => _commitPromptTagSettings != null;

  /// 初始化读取失败通过可观察阻断状态通知页面，兼容页面不等待的调用。
  /// 显式重试或编辑在未就绪时仍会抛出错误，供调用方反馈本次操作失败。
  Future<void> initialize() {
    final pending = _initializing;
    if (pending != null) return pending;
    // 先登记共享 Future 再执行初始化，所有调用者观察同一任务及其清理。
    late final Future<void> future;
    future = Future<void>.microtask(_initialize).whenComplete(() {
      if (identical(_initializing, future)) _initializing = null;
    });
    _initializing = future;
    return future;
  }

  Future<void> refresh() => initialize();

  Future<void> _initialize() async {
    final previousMigrationError = _defaultsMigrationError;
    final previousBlockedReason = _defaultsMigrationBlockedReason;
    try {
      await _ensureStorageReady?.call();
    } catch (error) {
      // 旧/新提交决定尚未恢复时，live 标签槽也可能只是占位，不能据此迁移。
      _isInitialized = false;
      _defaultsMigrationBlockedReason = '设置恢复未完成：$error';
      notifyListeners();
      // 页面也会不等待地触发 initialize；失败通过状态公开，显式操作另行拒绝。
      return;
    }
    final settings = _checkedSettings();
    final storedJson = settings[_promptTemplatesSettingIndex];
    final storedInitialized = settings[_promptTemplatesInitializedSettingIndex];

    // 1) 182（原旧 137）：首次安装的一次性初始化（既有语义，不改）。合法空表才装整套默认。
    final initialization = initializeAiPromptTagSettings(
      promptTemplatesJson: storedJson,
      initializedValue: storedInitialized,
    );

    // 2) 183（原旧 180）：默认项补装（只做一次；已处理则完全 no-op）。
    //    坏 JSON 一律不补装、不标成功：保留原文，交由用户显式“恢复默认”。
    //    标记槽本身缺失时**不做任何补装决策**（不猜测、不写入），否则会替下游
    //    凭空创建槽位，把“默认数组尚未追加 183”这种部署错误伪装成已处理。
    final hasMigrationSlot =
        settings.length > aiPromptTagDefaultsMigrationSettingIndex;
    final AiPromptTagDefaultsMigrationResult? migration;
    if (!hasMigrationSlot) {
      migration = null;
      // 槽位缺失（例如下游尚未追加 183 默认项）：只把原因暴露给设置页；
      // 等默认数组补齐后下次 initialize 自然补装。
      _defaultsMigrationBlockedReason =
          '默认标签迁移标记槽（settings[$aiPromptTagDefaultsMigrationSettingIndex]）缺失，'
          '本次未执行补装';
    } else {
      _defaultsMigrationBlockedReason = null;
      migration = initialization.hasDecodeError
          ? null
          : migrateAiPromptTagDefaults(
              promptTemplatesJson: initialization.promptTemplatesJson,
              migrationVersionValue:
                  settings[aiPromptTagDefaultsMigrationSettingIndex],
            );
    }
    _defaultsDecodeError = initialization.decodeError ?? migration?.decodeError;

    // 3) 把 182 初始化与 183 补装合并成**一次**受保护提交：要么都成立，要么都
    //    不成立，避免出现「已初始化但没补装且标记仍为 0」的中间态。
    //
    //    补丁里只放**真的会变**的槽：一次 180 的“相同值写入”也会让协调器多写
    //    一次盘，属于无意义 IO；空补丁直接跳过提交。
    final patch = <int, String>{};
    if (initialization.promptTemplatesJson != storedJson) {
      patch[_promptTemplatesSettingIndex] = initialization.promptTemplatesJson;
    }
    if (initialization.initializedValue != storedInitialized) {
      patch[_promptTemplatesInitializedSettingIndex] =
          initialization.initializedValue;
    }
    if (migration != null &&
        !migration.hasDecodeError &&
        migration.valuesChanged) {
      // 只有真的追加了内置项才改写 180；仅有版本推进时不动用户标签原文。
      if (migration.appendedTagNames.isNotEmpty) {
        patch[_promptTemplatesSettingIndex] = migration.promptTemplatesJson;
      }
      patch[aiPromptTagDefaultsMigrationSettingIndex] =
          migration.migrationVersionValue;
    }

    if (patch.isNotEmpty) {
      try {
        await _commitPromptTagSlots(
          patch,
          reason: 'promptTagsInit',
          operation: _PromptTagPersistenceOperation.defaultsMigration,
          notifyOnFailure: false,
        );
      } catch (error) {
        // 提交失败：不标迁移成功（下次启动会重试），也不发布还没落盘的新列表；
        // 这里**不**把旧三槽写回 live —— 会覆盖其他已成功的标签提交。
        _defaultsMigrationError = '$error';
      }
    } else {
      // 最新权威已完成迁移时无需提交，也必须移除之前失败留下的迁移提示。
      _defaultsMigrationError = null;
    }

    // 4) 读回**最新已提交**的三槽再发布；绝不把本轮旧补丁回写覆盖更晚成功的
    //    其他标签提交。
    final published = _checkedSettings();
    final publishedLongTerm = published[_promptTagsLongTermSettingIndex] == '1';
    List<AiPromptTag> publishedTags;
    String? publishedDecodeError;
    try {
      publishedTags =
          decodeAiPromptTags(published[_promptTemplatesSettingIndex]);
      publishedDecodeError = null;
    } on FormatException catch (error) {
      publishedTags = const <AiPromptTag>[];
      publishedDecodeError = error.message;
    }
    final nextLoadError = publishedDecodeError ?? _defaultsDecodeError;
    final shouldNotify = !_isInitialized ||
        !listEquals(_promptTags, publishedTags) ||
        _longTermEnabled != publishedLongTerm ||
        _loadError != nextLoadError ||
        previousMigrationError != _defaultsMigrationError ||
        previousBlockedReason != _defaultsMigrationBlockedReason;
    _promptTags = publishedTags;
    _longTermEnabled = publishedLongTerm;
    _loadError = nextLoadError;
    _isInitialized = true;
    if (shouldNotify) notifyListeners();
  }

  /// 06 S1 供设置页显式重试：重新执行一次性初始化与默认项补装决策。
  ///
  /// 补装失败时不会标成功，因此重试仍会走到提交；成功后再进入 no-op。
  /// 若已有一次 initialize 在飞，先等它结束，避免并发双提交。
  Future<void> retryPendingDefaultsMigration() async {
    final pending = _initializing;
    if (pending != null) {
      try {
        await pending;
      } catch (_) {
        // 上一次失败已通过错误状态暴露，这里继续显式重试。
      }
    }
    // pending 结束到本续接执行之间可能已启动新任务；initialize 会复用它。
    await _initializeForMutation();
  }

  Future<void> _initializeForMutation() async {
    await initialize();
    if (!_isInitialized) {
      throw StateError(_defaultsMigrationBlockedReason ?? '提示词标签尚未就绪');
    }
  }

  Future<void> setPromptTags(Iterable<AiPromptTag> tags) async {
    await _initializeForMutation();
    final normalized = validateAiPromptTags(tags);
    if (listEquals(_promptTags, normalized) && _loadError == null) return;
    final settings = _checkedSettings();
    await _commitPromptTagSlots(
      <int, String>{
        _promptTemplatesSettingIndex: encodeAiPromptTags(normalized),
        _promptTemplatesInitializedSettingIndex: '1',
        // 用户显式编辑后视为“本机已处理”，否则删除内置项会在重启后被补回。
        // 槽位缺席时不写入（不猜测下游尚未追加的默认项），仅保留编辑本身。
        if (settings.length > aiPromptTagDefaultsMigrationSettingIndex)
          aiPromptTagDefaultsMigrationSettingIndex: '1',
      },
      reason: 'promptTagsEdit',
    );
    _applyPublishedPromptTagState();
  }

  Future<void> addTag(AiPromptTag tag) async {
    await _initializeForMutation();
    await setPromptTags(<AiPromptTag>[..._promptTags, tag]);
  }

  Future<void> updateTag(String oldName, AiPromptTag tag) async {
    await _initializeForMutation();
    final normalizedOldName = normalizeAiPromptTagName(oldName);
    final index = _promptTags.indexWhere(
      (item) => item.name == normalizedOldName,
    );
    if (index < 0) throw StateError('找不到提示词标签 #$normalizedOldName');
    final updated = List<AiPromptTag>.of(_promptTags)..[index] = tag;
    await setPromptTags(updated);
  }

  Future<void> removeTag(String name) async {
    await _initializeForMutation();
    final normalizedName = normalizeAiPromptTagName(name);
    final updated = _promptTags
        .where((tag) => tag.name != normalizedName)
        .toList(growable: false);
    if (updated.length == _promptTags.length) return;
    await setPromptTags(updated);
  }

  Future<void> deleteTag(String name) => removeTag(name);

  Future<void> clearTags() => setPromptTags(const <AiPromptTag>[]);

  Future<void> restoreDefaults() => setPromptTags(aiDefaultPromptTags);

  Future<void> setLongTermEnabled(bool value) async {
    await _initializeForMutation();
    if (_longTermEnabled == value) return;
    await _commitPromptTagSlots(
      <int, String>{_promptTagsLongTermSettingIndex: value ? '1' : '0'},
      reason: 'promptTagsLongTerm',
    );
    _applyPublishedPromptTagState();
  }

  /// 提交受保护槽位。成功路径由协调器发布最新合并 live；这里只读回、不改写。
  ///
  /// 未注入 [AiPromptTagSettingsCommit] 时退回全量 [persistSettings]（隔离测试
  /// 专用）。失败时**不**把旧的 180/182/183 快照写回 live —— 那会覆盖其他已经
  /// 成功的标签提交；只记录可观察错误并抛出。
  Future<void> _commitPromptTagSlots(
    Map<int, String> changes, {
    required String reason,
    _PromptTagPersistenceOperation operation =
        _PromptTagPersistenceOperation.save,
    bool notifyOnFailure = true,
  }) async {
    final commit = _commitPromptTagSettings;
    if (commit != null) {
      try {
        await commit(Map<int, String>.unmodifiable(changes));
      } catch (error) {
        // 协调器负责本操作的恢复；这里绝不写回旧三槽快照（会覆盖其他已成功
        // 的标签提交），只暴露可观察错误。
        _setPersistenceError(operation, '$error');
        if (notifyOnFailure) {
          notifyListeners();
        }
        rethrow;
      }
      _setPersistenceError(operation, null);
      return;
    }

    // 过渡回退：未注入受保护提交入口时退回全量 persist。**只允许隔离测试**
    // 使用（[allowLegacyPersistFallback]）；它没有 prepare/commit 记录与崩溃
    // 恢复，失败时只回滚本操作触碰的槽位（孤立测试数据里没有并发写者，才成立）。
    if (!_allowLegacyPersistFallback) {
      throw StateError(
        'AiPromptTagSettingsController 未注入受保护提交入口，'
        '拒绝以旧全量保存旁路写入 settings（仅 detached 隔离测试可用）',
      );
    }
    final settings = _checkedSettings();
    final previous = <int, String>{};
    try {
      for (final entry in changes.entries) {
        if (settings.length <= entry.key) {
          throw StateError(
            'settings 长度 ${settings.length} 不足，无法写入槽位 ${entry.key}',
          );
        }
        previous[entry.key] = settings[entry.key];
        settings[entry.key] = entry.value;
      }
      await _persist();
      _setPersistenceError(operation, null);
    } catch (error) {
      for (final entry in previous.entries) {
        settings[entry.key] = entry.value;
      }
      _setPersistenceError(operation, '$error');
      if (notifyOnFailure) {
        notifyListeners();
      }
      rethrow;
    }
  }

  void _setPersistenceError(
    _PromptTagPersistenceOperation operation,
    String? error,
  ) {
    switch (operation) {
      case _PromptTagPersistenceOperation.defaultsMigration:
        _defaultsMigrationError = error;
      case _PromptTagPersistenceOperation.save:
        _saveError = error;
    }
  }

  /// 读回权威值并发布给 UI。协调器已在提交成功后发布 live，这里不写任何旧补丁。
  void _applyPublishedPromptTagState() {
    final settings = _checkedSettings();
    try {
      _promptTags = decodeAiPromptTags(settings[_promptTemplatesSettingIndex]);
      _loadError = null;
    } on FormatException catch (error) {
      _promptTags = const <AiPromptTag>[];
      _loadError = error.message;
    }
    _longTermEnabled = settings[_promptTagsLongTermSettingIndex] == '1';
    _saveError = null;
    if (settings.length > aiPromptTagDefaultsMigrationSettingIndex &&
        settings[aiPromptTagDefaultsMigrationSettingIndex] == '1') {
      _defaultsMigrationError = null;
      _defaultsMigrationBlockedReason = null;
    }
    notifyListeners();
  }

  List<String> _checkedSettings() {
    final provider = _settingsProvider;
    if (provider == null ||
        (_persistSettings == null && _commitPromptTagSettings == null)) {
      throw StateError('AiPromptTagSettingsController 尚未绑定 settings 存储');
    }
    final settings = provider();
    if (settings.length <= _promptTemplatesInitializedSettingIndex) {
      throw StateError(
        'settings 长度 ${settings.length} 不足，至少需要 '
        '${_promptTemplatesInitializedSettingIndex + 1} 项',
      );
    }
    return settings;
  }

  Future<void> _persist() async {
    final persist = _persistSettings;
    if (persist == null) {
      throw StateError('AiPromptTagSettingsController 尚未绑定 settings 存储');
    }
    await persist();
  }
}
