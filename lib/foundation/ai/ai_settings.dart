import '../../base.dart';
import '../comic_source_preferences.dart';
import 'ai_tool_plugin_store.dart';

// 18 计划 §6.3 步骤 2.3：本文件所有槽位常量都是**新布局索引**（原旧索引
// 120..139、141..149、174、176 经 kOldToNewSettingsSlot 映射到新 160..191）；
// 注释里不要再引用旧索引，排查时以 settings_layout_map.dart 的映射表为准。

// AI Tab 可见性
const showAiTabSettingIndex = 160;

// 能力开关
const aiCapabilitySearchOnlineSettingIndex = 161;
const aiCapabilityDownloadComicSettingIndex = 162;
const aiCapabilitySearchLocalSettingIndex = 163;
const aiCapabilityQueryLocalLibrarySettingIndex = 164;
const aiCapabilityResolveLocalItemsSettingIndex = 165;
const aiCapabilityGetDownloadStatusSettingIndex = 166;
const aiCapabilityQueryRemoteLibrarySettingIndex = 167;
const aiCapabilityDisplayResultListSettingIndex = 168;
const aiCapabilityManageFavoritesSettingIndex = 169;

// Provider 配置
const aiProviderTemplateSettingIndex = 173;
const aiBaseUrlSettingIndex = 174;
const aiApiKeySettingIndex = 175;
const aiModelIdSettingIndex = 176;
const aiModelParamsSettingIndex = 177;

// 提示词模板
const aiPromptTemplatesSettingIndex = 180;
const aiPromptTagsLongTermSettingIndex = 181;
const aiPromptTemplatesInitializedSettingIndex = 182;
// 工具调用最大轮次；'0' 表示不限制
const aiMaxToolRoundsSettingIndex = 184;
const aiCapabilityGetComicDetailSettingIndex = 170;

// 消息索引（17号计划步骤 10）
// '1' = 索引面板只列用户消息；'0' = user + assistant 都列。
const aiIndexUserOnlySettingIndex = 185;
// 右边缘迷你索引条的横线数上限；'0' 表示不限制。
// 只截断迷你索引条，面板内条目始终与消息 1:1（保证松手跳转精确）。
const aiIndexBarMaxTicksSettingIndex = 186;

// 15轮03号计划：当前主模型是否支持图片识别（视觉）。用户手动声明，不做自动探测。
const aiModelSupportsVisionSettingIndex = 178;
// 15轮03号计划：OCR 接口配置，单个 JSON 字符串（参考 177 aiModelParams 的先例；原旧 131）。
// 键：enabled(bool)/type('vision'|'generic')/template(''|'umi'|'paddle_hub'|'paddlex')/
//     baseUrl/apiKey/modelId/authHeader/imageField/imageEncoding('b64'|'b64_array'|'data_uri')/
//     extraBody(Map)/resultPath(String)
const aiOcrConfigSettingIndex = 179;

// 15轮05号计划：以图搜源 soutubot（search_by_image 能力开关）。
const aiCapabilitySearchByImageSettingIndex = 171;

/// 127 号计划：AI 使用 JS 自定源的能力开关（193；'1'=开，默认 '0' 关）。
///
/// 只是总闸：开启后还需 194 里勾选了具体源、且该源已安装并启用，才会进 AI 的
/// 来源集合；关闭时不影响 194 的勾选记录（重新打开恢复原选择）。
/// 读取口径统一走 `foundation/ai/ai_js_sources.dart`，不要直接比较槽值。
/// ⚠️ 老用户盘上 193/194 原本是 AI 段预留空位（`''`）：按「193 非 `'1'` 即关、
/// 194 非合法 JSON 数组即空选择」处理——与新功能默认关闭/不预选任何源一致。
const aiCapabilityJsSourceSettingIndex = 193;

/// 127 号计划：给 AI 使用的 JS 源 sourceKey 列表（194；JSON 字符串数组，默认 '[]'）。
///
/// 元素是 `ComicSource.key` 形态（`custom_js_<key>`，保留大小写）；与能力开关 193
/// 独立保存，关掉开关不清空本槽。读写/容错统一走
/// `foundation/ai/ai_js_sources.dart`（`loadAiSelectedJsSourceKeys` /
/// `saveAiSelectedJsSourceKeys`）。
const aiJsSourceKeysSettingIndex = 194;

// 15轮06号计划：思考（reasoning）两个独立开关。
// 187（原旧 146）开启思考：'1'=不发 thinking 字段（服务端默认，DeepSeek 默认 enabled）；
// '0'=请求体带 thinking:{"type":"disabled"}（仅 DeepSeek 等认识该字段的服务
// 生效；OpenAI 官方对未知顶层字段报 400，故“开”绝不发显式字段）。
const aiThinkingEnabledSettingIndex = 187;
// 188（原旧 147）显示思考过程：纯 UI 开关。'0' 时思考内容仍接收+存档，只是不渲染。
const aiShowReasoningSettingIndex = 188;

/// 112 号计划：AI 工具与思考折叠显示（纯 UI 开关；'1' = 把连续的工具调用与
/// 思考过程合并成一条、点击展开，'0' = 逐条显示）。
///
/// ⚠️ **与 188 不同：本槽的空串按「开」处理**。192 在 108 号扩容时就是 AI 段的
/// 空预留值，老用户盘上它早已存在且是 `''`（不是缺失项）；改 `base.dart` 默认值
/// 只影响新装机与补齐缺失项，读盘不会把 `''` 改写成 `'1'`。若沿用「空 = 关」，
/// 升级用户会等于功能没上线（112 计划 §3 P0 第 8 条）。
const aiToolRunFoldSettingIndex = 192;

/// 折叠开关归一化：**只有精确 `'0'` 关闭**，其余（含空串 / 脏值 / 缺项）都开。
///
/// 只归一化读取结果，不改写盘上值（老盘保持 `''`）。
String normalizeAiToolRunFold(String? value) => value == '0' ? '0' : '1';

/// 读取「折叠工具与思考步骤」开关；短盘 / 缺项 / 空串一律视为**开**。
bool readAiToolRunFold([List<String>? settings]) =>
    normalizeAiToolRunFold(
      (settings ?? appdata.settings)
          .elementAtOrNull(aiToolRunFoldSettingIndex),
    ) ==
    '1';

/// 同上，供 widget 直接取当前值（不传 settings 时读当前盘）。
bool get isAiToolRunFoldEnabled => readAiToolRunFold();

/// Request Chinese reasoning from the model without changing whether reasoning
/// is enabled or displayed. Providers may ignore this language preference.
const aiChineseReasoningSettingIndex = 191;

/// 06 S1：开关开启时追加到 system prompt 末尾的明确中文请求串。
///
/// 取值范围刻意写死：只约束**用户可见**的思考与回复语言，并要求 API 名、代码
/// 标识符、专有名称、URL 与必须逐字引用的错误信息保留原文；同时说明适用范围
/// （本次回复及工具子轮）与「事实、工具规则、工具参数不变」。不新增任何请求
/// 字段，也不改工具 schema —— 第三方模型仍可能不服从，遵从度必须靠真实可见
/// 流验收，不能拿模型自述当证据。
const aiChineseReasoningPromptSuffix = '\n如当前服务提供用户可见的思考内容，思考中的自然语言及最终回复均使用中文；'
    'API名、代码标识符、专有名称、URL及必须逐字引用的错误信息保留必要原文。'
    '此要求适用于本次回复及工具子轮；保持事实、工具规则与参数不变。';

String normalizeAiChineseReasoningEnabled(String? value) =>
    value == '1' ? '1' : '0';

bool readAiChineseReasoningEnabled([List<String>? settings]) =>
    normalizeAiChineseReasoningEnabled((settings ?? appdata.settings)
        .elementAtOrNull(aiChineseReasoningSettingIndex)) ==
    '1';

bool get isAiChineseReasoningEnabled => readAiChineseReasoningEnabled();

/// Commit both authoritative stores before exposing the changed value to UI.
Future<void> setAiChineseReasoningEnabled(bool enabled) =>
    ComicSourcePreferences.save(
        {aiChineseReasoningSettingIndex: enabled ? '1' : '0'});

/// 已了解「当前会话长期状态」卡片，永久隐藏（'1'=隐藏）。
///
/// 15轮09号计划：提示词面板里那张说明性卡片点过「已了解」后不再渲染；
/// 纯 UI 开关，长期状态机制（清除长期提示/恢复来源/取消仅本地）本身不受影响。
const aiPersistentCardDismissedSettingIndex = 189;

/// 16轮05号计划：AI 自动下载子开关。
/// '0'（默认）= 下载前由用户确认；'1' = 无需确认，直接加入下载队列。
/// 必须与 aiCapabilityDownloadComicSettingIndex(162)='1' 同时满足才生效。
const aiAutoDownloadEnabledSettingIndex = 190;

/// 049 号计划：AI 读取应用日志（read_app_logs）能力开关，默认关闭。
/// 默认关闭是刻意的安全默认值：日志可能含漫画标题/URL/错误栈等隐私信息。
const aiCapabilityReadAppLogsSettingIndex = 172;

/// 读取应用日志开关归一化：只有精确 `'1'` 开启，其余（空串/脏值/缺省）关闭。
String normalizeAiCapabilityReadAppLogs(String? value) =>
    value == '1' ? '1' : '0';

/// 返回给定能力名称对应的 settings index；找不到返回 null。
int? aiCapabilitySettingIndex(String toolName) {
  return const {
    'search_online': aiCapabilitySearchOnlineSettingIndex,
    'download_comic': aiCapabilityDownloadComicSettingIndex,
    'search_local': aiCapabilitySearchLocalSettingIndex,
    'query_local_library': aiCapabilityQueryLocalLibrarySettingIndex,
    'resolve_local_items': aiCapabilityResolveLocalItemsSettingIndex,
    'get_download_status': aiCapabilityGetDownloadStatusSettingIndex,
    'query_remote_library': aiCapabilityQueryRemoteLibrarySettingIndex,
    'display_result_list': aiCapabilityDisplayResultListSettingIndex,
    'manage_favorites': aiCapabilityManageFavoritesSettingIndex,
    'get_comic_detail': aiCapabilityGetComicDetailSettingIndex,
    'search_by_image': aiCapabilitySearchByImageSettingIndex,
    'read_app_logs': aiCapabilityReadAppLogsSettingIndex,
  }[toolName];
}

/// 能力是否已开启。
bool isAiCapabilityEnabled(String toolName) {
  if (toolName == 'manage_tool_plugin') {
    return AiToolPluginStore.instance.maintenanceEnabled;
  }
  if (toolName.startsWith('plugin_')) {
    final record = AiToolPluginStore.instance.record(toolName.substring(7));
    return record != null &&
        record.enabled &&
        record.plugin.kind == 'http_json';
  }
  if (toolName == 'search_by_image' &&
      !AiToolPluginStore.instance.enabled(builtinImagePluginId)) {
    return false;
  }
  final idx = aiCapabilitySettingIndex(toolName);
  if (idx == null) return false;
  return appdata.settings[idx] == '1';
}
