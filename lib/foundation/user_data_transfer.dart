/// 用户数据导入 / 导出。与原项目 PicaComic 的 `.picadata` 在**收藏 / 历史 /
/// cookie / 账号 / 屏蔽词 / 收藏标签**上互通；**设置不互通** —— 两边设置槽位
/// 含义并未逐项对齐，对象格式包里的设置导入会写入"看起来生效、实际不准"的值，
/// 因此产品上明确跳过并提示（见 `_importSettings` 的对象格式分支）。
///
/// ## 包格式
///
/// `.picadata` 就是一个 zip，内含（不含下载时）：
///
/// ```text
/// appdata                      旧接收端可读的公共设置前缀（最多 95 项）
/// settings_without_credentials.v2.json  去凭据设置副本（存在高号槽时）
/// ai_credentials_omitted.v1    标识凭据由导出端主动省略
/// history.db                   阅读历史
/// local_favorite.db            本地收藏（含自定义收藏夹，每个收藏夹是一张表）
/// local_favorite_groups.json   收藏分组元数据（本应用扩展；旧包/原项目包没有这一项）
/// cookies.db                   共用 cookie 库（nhentai 等走 SingleInstanceCookieJar）
/// query_collections.json       查询收藏与全局屏蔽词
/// comic_source/<name>          各源账号数据与各源独立 cookie 库
/// ```
///
/// ## 与原项目的差异（导入时必须转换，否则"数据在但显示未登录"）
///
/// 1. **cookie 库布局**
///    原项目共用一个 `cookies.db`；PicaKeep 各源独立。导入时要把那一份分发到：
///    `eh_cookies.db`、`jm_cookies.db`、`komiic/cookies.db`，以及共用的
///    `cookies.db`。分发是安全的 —— `loadForRequest(Uri)` 按域过滤，
///    某个库里多存了别的域的 cookie 不会被发出去。
///
/// 2. **账号字段**
///    - JM：原项目写 `id`，PicaKeep 要 `uid`，并需要 `token: 'logged_in'`
///      这个字面量标记（`ComicSource.isLoggedIn` 只看 `token` 非空）。
///    - nhentai：原数据常常只有 `{"account":"ok"}`，需要补 `token` 与 `name`。
///    - Komiic：文件名大小写不同（原项目 `Komiic.data` → `komiic.data`）。
///
/// 3. **settings 数组 / 对象（只导数组格式）**
///    本应用与旧版 PicaKeep 导出的 `appdata` 是按索引存值的**数组**，前 95 项
///    与原项目 PicaComic 曾是同一份数组，所以数组格式导入只覆盖 `0..94` 的前缀
///    外加下表的高号白名单，**保留 PicaKeep 自己新增的那些**。
///    包内数组可能是**任意历史布局**（旧长度 ≤186 / `227+'a1'` 过渡盘 /
///    `227+'1'` 旧最终盘 / `231+'2'` / `232+'3'` 旧当前盘）：取值一律先转成新
///    布局视图再读，**「包内是否真有某一项」一律用原始包长度 + 索引查表判断**
///    （18 计划 §6.3 步骤 2.4 / 审查 M3；绝不能用补齐后的视图长度——那会让白名单
///    与短包保护全部失真）。57 / 101 计划把布局扩到 231/232 并追加「操作队列
///    通知」四槽与源仓库地址槽：只有长度确实包含该下标的包才会覆盖这些扩展槽；
///    旧 227 最终包与更旧包都保持本机值（`settingsPackageCoversNewSlot` 的旧分支
///    对 227..232 返回 false）。
///    **AI 设置（2026-12-30）**：新布局 160..194 的普通槽（能力开关、Provider
///    配置/API Key、OCR 接口、最大工具轮次、消息索引、思考/折叠、JS 自定源等）
///    按「白名单 + covers 判据」恢复并逐槽归一化（坏值保留本机）；180/182/183
///    三个受保护的提示词标签槽不进入普通 patch，改由
///    `settingsCommit.commitPromptTagPatch` 单独提交（181 长期开关随标签族一起）。
///    192/193/194 是 2026-12-14/12-27 才转正的槽，231/232 旧包（2026-12-11 布局）
///    里它们只是预留空串——旧包不得把它们冲成默认值（见 `_coversAiSlot`）。
///    新包不含 AI 和 OCR 的密钥。旧包可能含明文凭据，导入时仍提示保管。
///    原项目包里的 `settings` 位于 appdata **对象**内
///    （`{settings, firstUse, blockingKeywords, favoriteTags}`）；对象格式的
///    设置**不导入**（槽位含义不完全对应），只导入同一对象里的屏蔽词/收藏标签。
///    前缀里的 22（本应用下载目录）、13（强制登录）、90（原应用下载目录）、
///    91（本地漫画路径列表）始终保留本机值，见
///    `kUserDataImportProtectedSettings`；146（Pixiv 专属下载目录，旧 152）在
///    前缀之外且不在导入白名单里，结构上不会被写。
///    完整副本保留原布局、长度和版本章。旧接收端只能看到公共前缀，
///    不会把主动省略的密钥当作空值覆盖本机连接。
///
/// 4. **不含下载**
///    按需求不打包 `download.db` 与漫画文件。导入时若包里意外带了下载数据，
///    也只取其中的 `comic_source/`（原项目的打包逻辑会把非源目录塞进 download/）。
///
/// ## 备份范围（本文件的核心不变量）
///
/// 所有 mode（currentOnly / currentAndOriginal / originalOnly）与任何 service
/// override 下，导出的收藏内容**只有** `App.dataPath/local_favorite.db` 这一份
/// 物理库（文件存在才导）。不因 `currentAndOriginal` 增加原应用次库，不因
/// `originalOnly` 换成原库，也不因 override 改投别的根。
///
/// 与它配对的分组元数据只取**同一物理根**的上下文 sidecar；拿不到匹配 sidecar
/// 就按旧无分组格式导出并明确提示，绝不拿 ambient override 侧的组库顶替。
/// 导入的目标同样是固定的 `App.dataPath` 与匹配 sidecar，不写原库、不改全局 mode。
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import 'package:picakeep/base.dart';
import 'package:picakeep/foundation/ai/ai_js_sources.dart' show isAiJsSourceKey;
import 'package:picakeep/foundation/ai/ai_prompt_tags.dart'
    show decodeAiPromptTags;
import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_favorite_group_service.dart';
import 'package:picakeep/foundation/local_favorite_group_models.dart'
    show asciiLowerFavoriteGroupName, localFavoriteReservedFolderNames;
import 'package:picakeep/foundation/local_favorite_groups_transfer.dart';
import 'package:picakeep/foundation/local_library_settings.dart'
    show originalDownloadDirSettingIndex, localComicPathsSettingIndex;
import 'package:picakeep/foundation/log.dart';
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';
import 'package:picakeep/foundation/query_collections.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/settings_layout_map.dart'
    show
        kSettingsLayoutPrefixLength,
        kSettingsLayoutPreviousSlotCount,
        kSettingsLayoutV2SlotCount,
        kSettingsLayoutV3SlotCount,
        kSettingsLayoutVersionSlot,
        kSettingsLayoutVersionV1,
        kSettingsLayoutVersionV2,
        kSettingsLayoutVersionV3,
        kSettingsSlotCount,
        kCurrentSettingsLayoutVersion,
        oldIndexOfNewSettingSlot,
        settingsPackageCoversNewSlot;
import 'package:picakeep/foundation/settings_layout_migration.dart';
import 'package:picakeep/foundation/user_data_transfer_sqlite.dart';
import 'package:picakeep/foundation/venera_download_list.dart';
import 'package:picakeep/foundation/venera_import_service.dart';

/// 原项目 settings 数组里与 PicaKeep **含义一致**的前缀长度（冻结区 0..94）。
///
/// 实测依据：原项目 settings 默认 95 项且带含义注释，PicaKeep 121 项（重排前）；
/// 抽查 index 8（代理）、22（下载目录）、27（颜色）、32（深色模式）、
/// 45/46（webdav）、50（语言）用法完全一致，说明是纯追加关系。
/// 导入时只覆盖这个前缀，PicaKeep 新增的设置项保持不动。
///
/// 18 计划 §6.3 步骤 2.4：布局侧的**唯一真相**是
/// [kSettingsLayoutPrefixLength]（= 95）；这里保留旧公开名作为同值别名，避免
/// 导入/测试/文档里再写第二份字面量 95。
const int kPicacomicSettingsPrefixLength = kSettingsLayoutPrefixLength;

/// 导出包名（与原项目一致）。
const String kUserDataFileExtension = 'picadata';
const String kUserDataDefaultFileName = 'userData.$kUserDataFileExtension';

/// 备份范围内唯一的收藏物理库文件名。
const String kFavoriteDatabaseFileName = 'local_favorite.db';

/// 高号设置里**允许被导入**的槽位（**新布局索引**）。
///
/// 这些是"同版本显式字段"：包里真有这一项才覆盖，旧包没有就保留本机值。
/// 不在表里的高号槽（如 143/140/131/200/128/129/130 等）一律**只保留本机值**：
///
/// - **AI 设置（2026-12-30）**：160..194 中除受保护三槽 180/182/183 之外全部列入
///   （160..179 普通设置、181 长期开关、184..194）。它们进入普通 patch 前逐槽
///   归一化（[normalizeAiImportedSettingValue]；194 走
///   [normalizeAiImportedJsSourceKeysJson]），坏值保留本机不做写入。
/// - **180/182/183（旧 132/137/180）仍在受保护标签族**：它们不进普通 patch
///   （`SettingsCommitCoordinator` 的 `settingsProtectedTagSlots` 会拒绝），
///   而是由 `_importSettings` 用 `commitPromptTagPatch` 单独提交。181（旧 136）
///   同为标签族（长期开关），也在本表里但随标签族一起提交、不走普通 patch。
///   包内 180 模板 JSON 非法时整族保留本机（不能只恢复 182/183 而模板没恢复）。
/// - 231（源仓库地址）与 232（自定源显示顺序）**刻意不在白名单**：两者都是
///   换设备不一定适用的本机来源偏好（仓库地址是网络来源；源顺序取决于本机装了
///   哪些源），旧备份里也可能没有；保持本机值即可（与 222 更新下载渠道同一取舍）。
/// - 其余高号槽是各功能的私有状态（缓存策略、日志开关、打开方式、内存上限…），
///   旧备份没有权威，跨设备搬运还可能把不合适的值抄过去。
const Map<int, String> kUserDataImportableHighSettings = <int, String>{
  jmDownloadImageEncodingSettingIndex: 'JM 下载图片编码',
  favoriteQueryDisplayOrderSettingIndex: '收藏查询显示字段顺序',
  showAiTabSettingIndex: '显示 AI 标签页',
  aiCapabilitySearchOnlineSettingIndex: 'AI 能力-在线搜索',
  aiCapabilityDownloadComicSettingIndex: 'AI 能力-下载漫画',
  aiCapabilitySearchLocalSettingIndex: 'AI 能力-本地搜索',
  aiCapabilityQueryLocalLibrarySettingIndex: 'AI 能力-查询本地库（本地库问答）',
  aiCapabilityResolveLocalItemsSettingIndex: 'AI 能力-解析本地条目',
  aiCapabilityGetDownloadStatusSettingIndex: 'AI 能力-查询下载状态',
  aiCapabilityQueryRemoteLibrarySettingIndex: 'AI 能力-查询远程库',
  aiCapabilityDisplayResultListSettingIndex: 'AI 能力-展示结果列表',
  aiCapabilityManageFavoritesSettingIndex: 'AI 能力-管理收藏',
  aiCapabilityGetComicDetailSettingIndex: 'AI 能力-获取漫画详情',
  aiCapabilitySearchByImageSettingIndex: 'AI 能力-以图搜源',
  aiCapabilityReadAppLogsSettingIndex: 'AI 能力-读取应用日志',
  aiProviderTemplateSettingIndex: 'AI Provider 模板',
  aiBaseUrlSettingIndex: 'AI Base URL',
  aiApiKeySettingIndex: 'AI API Key（敏感）',
  aiModelIdSettingIndex: 'AI Model ID',
  aiModelParamsSettingIndex: 'AI 模型参数 JSON',
  aiModelSupportsVisionSettingIndex: 'AI 模型支持视觉',
  aiOcrConfigSettingIndex: 'AI OCR 接口配置（可能含 apiKey，敏感）',
  aiPromptTagsLongTermSettingIndex: 'AI 提示词标签-长期生效开关（随标签族提交）',
  aiMaxToolRoundsSettingIndex: 'AI 最大工具调用轮次',
  aiIndexUserOnlySettingIndex: 'AI 消息索引仅显示用户对话',
  aiIndexBarMaxTicksSettingIndex: 'AI 消息索引条刻度上限',
  aiThinkingEnabledSettingIndex: 'AI 开启思考',
  aiShowReasoningSettingIndex: 'AI 显示思考过程',
  aiPersistentCardDismissedSettingIndex: 'AI 长期状态卡片已了解',
  aiAutoDownloadEnabledSettingIndex: 'AI 自动下载',
  aiChineseReasoningSettingIndex: '请求中文 AI 思考',
  aiToolRunFoldSettingIndex: 'AI 工具与思考折叠显示',
  aiCapabilityJsSourceSettingIndex: 'AI 使用 JS 自定源',
  aiJsSourceKeysSettingIndex: 'AI 已选 JS 源列表 JSON',
  operationQueueShowCountsSettingIndex: '操作队列通知-计数行显示',
  operationQueueShowSingleTextSettingIndex: '操作队列通知-单条文案显示',
  operationQueueCompletedRetentionSettingIndex: '操作队列通知-完成停留时长',
  operationQueueBottomOffsetSettingIndex: '操作队列通知-位置偏移',
};

/// 白名单里走**普通设置 patch** 的 AI 槽（按索引升序）。
///
/// 160..179 的全部 20 槽 + 184..194 的 11 槽；
/// 180/182/183 是受保护标签槽，181 随标签族一起提交——这四槽都不在此列，
/// 见 `_importSettings` 的标签族分支。194 的归一化走
/// [normalizeAiImportedJsSourceKeysJson]，其余走 [normalizeAiImportedSettingValue]。
const List<int> kUserDataImportableAiOrdinarySlots = <int>[
  showAiTabSettingIndex,
  aiCapabilitySearchOnlineSettingIndex,
  aiCapabilityDownloadComicSettingIndex,
  aiCapabilitySearchLocalSettingIndex,
  aiCapabilityQueryLocalLibrarySettingIndex,
  aiCapabilityResolveLocalItemsSettingIndex,
  aiCapabilityGetDownloadStatusSettingIndex,
  aiCapabilityQueryRemoteLibrarySettingIndex,
  aiCapabilityDisplayResultListSettingIndex,
  aiCapabilityManageFavoritesSettingIndex,
  aiCapabilityGetComicDetailSettingIndex,
  aiCapabilitySearchByImageSettingIndex,
  aiCapabilityReadAppLogsSettingIndex,
  aiProviderTemplateSettingIndex,
  aiBaseUrlSettingIndex,
  aiApiKeySettingIndex,
  aiModelIdSettingIndex,
  aiModelParamsSettingIndex,
  aiModelSupportsVisionSettingIndex,
  aiOcrConfigSettingIndex,
  aiMaxToolRoundsSettingIndex,
  aiIndexUserOnlySettingIndex,
  aiIndexBarMaxTicksSettingIndex,
  aiThinkingEnabledSettingIndex,
  aiShowReasoningSettingIndex,
  aiPersistentCardDismissedSettingIndex,
  aiAutoDownloadEnabledSettingIndex,
  aiChineseReasoningSettingIndex,
  aiToolRunFoldSettingIndex,
  aiCapabilityJsSourceSettingIndex,
  aiJsSourceKeysSettingIndex,
];

/// 194（AI 已选 JS 源 JSON 数组）的导入归一化。
///
/// 返回 null 表示**整个槽保留本机**（JSON 非法 / 顶层不是数组 / 空串）：
/// 这些情况读端按「未选择」处理，但不该让坏包把本机有效选择清空。
/// 合法数组按 `ai_js_sources.dart` 读端同口径过滤（trim、非空、
/// `custom_js_<key>` 形态、去重）后**排序**再编码——与
/// `saveAiSelectedJsSourceKeys` 写出的规范形态一致。
String? normalizeAiImportedJsSourceKeysJson(String? value) {
  final raw = value?.trim() ?? '';
  if (raw.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return null;
  }
  if (decoded is! List) return null;
  final seen = <String>{};
  final result = <String>[];
  for (final item in decoded) {
    if (item is! String) continue;
    final key = item.trim();
    if (key.isEmpty || !isAiJsSourceKey(key)) continue;
    if (!seen.add(key)) continue;
    result.add(key);
  }
  result.sort();
  return jsonEncode(result);
}

/// 180（AI 提示词模板 JSON）是否可安全导入。
///
/// 唯一校验口径是 `decodeAiPromptTags`（读端同一个解码器）：合法 JSON 数组、
/// 旧 `{tags:[...]}` 包装、旧 `{标签名: 提示词}` 映射与空串（读端语义 = 空列表）
/// 均可；坏 JSON / 元素缺 name+prompt / 重名等返回 false → 整族保留本机。
bool isImportableAiPromptTemplatesJson(String value) {
  try {
    decodeAiPromptTags(value);
    return true;
  } on FormatException {
    return false;
  }
}

/// 「本应用下载目录」设置槽（settings[22]）。
///
/// 注意与 `originalDownloadDirSettingIndex`（90，**原应用**下载目录）区分：
/// 22 是本应用自己的下载根，见 `download.dart` 等处的 `appdata.settings[22]`。
///
/// 导入时保留本机值，对齐原项目 `PicaComic/lib/base.dart:250-259` 的
/// `readDataFromJson`：它先全量覆盖、再把这两个槽恢复成本机值（等价于不导入）。
/// 否则换机导入会把备份机路径写进本机，路径不存在/无权限 ⇒ 下载直接失败。
const int downloadDirectorySettingIndex = 22;

/// 「回到前台强制重新登录」开关（settings[13]）。
///
/// 语义见 `main.dart` 的 `App._requireAuthOnResume`；导入时保留本机值，
/// 与 [downloadDirectorySettingIndex] 同源对齐原项目行为。
const int requireAuthOnResumeSettingIndex = 13;

/// 永久保留在本机、导入时**绝不写**的设置槽。
///
/// 键均为**新布局索引**；目前只剩冻结前缀里的 22/13/90/91。
///
/// **AI 提示词标签三槽（180/182/183）已不在此表（2026-12-30）**：它们不再
/// 「保留本机」——导入数据包时应随包恢复；但仍受 `settingsProtectedTagSlots`
/// 保护、**不能进入普通 patch**，只能经 `commitPromptTagPatch` 单独提交（见
/// `_importSettings` 的标签族分支）。把它们混进本表会让「保留本机」与
/// 「受保护但可导入」两种语义互相矛盾，故拆开：本表 = 绝不导入；
/// `settingsProtectedTagSlots` = 只能走标签族提交。
///
/// 与 [kUserDataImportableHighSettings] 互补：这里列的是"明确禁止"，注释说明原因，
/// 便于以后有人想顺手加回来时先看到理由。
///
/// **不要把 146（旧 152，Pixiv 专属下载目录）加进来**：它 > [kPicacomicSettingsPrefixLength]
/// 且不在 [kUserDataImportableHighSettings]，导入循环结构上根本不会写它；加进来只是
/// 改变 details 的受保护槽计数（行为空操作）。它的保障来自"前缀上限 + 白名单"这两个
/// 结构本身，测试「导入后冷启动重读」也锁了"它不在任一集合里"。
const Map<int, String> kUserDataImportProtectedSettings = <int, String>{
  downloadDirectorySettingIndex:
      '下载目录：换机导入会把备份机路径写进本机，导致下载失败（对齐原项目保留本机）',
  requireAuthOnResumeSettingIndex: '回到前台强制登录开关：对齐原项目保留本机',
  originalDownloadDirSettingIndex:
      '原应用下载目录：导入会把备份机路径写进本机，导致扫描/读取失败（保留本机）',
  localComicPathsSettingIndex:
      '本地漫画路径列表：导入只合并数据，不接管本机扫描路径（保留本机）',
};

/// 导入 / 导出的结果。
class UserDataTransferResult {
  const UserDataTransferResult({
    required this.ok,
    required this.message,
    this.details = const <String>[],
    this.warnings = const <String>[],
    this.veneraDownloadListOutcome = VeneraDownloadListOutcome.skipped,
    this.veneraDownloadListEntryCount = 0,
    this.veneraDownloadList,
    this.jsSourcesInstalled = 0,
    this.jsSourcesSkipped = const <String>[],
    this.jsSourcesFailed = const <String>[],
    this.jsSourcesConflicted = const <String>[],
  });

  final bool ok;
  final String message;

  /// 逐项结果，用于让用户看清到底搬了什么、跳过了什么。
  final List<String> details;

  /// 需要用户注意但不构成失败的情况（例如分组元数据缺失已降级、组名冲突已改名）。
  final List<String> warnings;

  /// venera「已下载清单」的认领结果；非 venera 导入恒为
  /// [VeneraDownloadListOutcome.skipped]。
  ///
  /// 单列一个枚举而不是只塞一条 warning 字符串：调用方（引导页）要据此决定
  /// 「提示哪种话、能不能一键回退到第 3 步」，字符串没法可靠判断。枚举定义在
  /// `venera_download_list.dart`（导入执行层也依赖它），这里只是持有。
  final VeneraDownloadListOutcome veneraDownloadListOutcome;

  /// 认领到的已下载清单条目数；只有 matched 时可能非 0（夹为空时是 0）。
  final int veneraDownloadListEntryCount;

  /// 认领到的已下载清单本体（夹名 + 逐条引用）；未认领到时为 null。
  ///
  /// 89 §14.14（T5）：此前 `VeneraImportOutcome.downloadList` 在
  /// [importVenera] 处被丢掉，结果页只知道「matched 了 N 条」却拿不到夹名。
  /// 转出后结果页能显示自动认领到的夹名（手动选夹的「已下载清单」展示也
  /// 遵循同一套「夹名 + 条数」口径）。
  final VeneraDownloadListClaim? veneraDownloadList;

  /// 本次真正装进本仓 JS 源注册表（`JsSources`）的自定义源数量。
  ///
  /// 为什么单独一个计数而不是只塞 answer 字符串：调用方要能一眼区分
  /// 「一个源都没装」（多半是包装错了/全被占用）和「装了一部分」（个别源
  /// 自身有问题），字符串没法可靠判断。非 venera 导入恒为 0。
  final int jsSourcesInstalled;

  /// 无法安装而被跳过的源脚本，形如 `文件名：原因`
  /// （空文件、脚本里找不到 `extends ComicSource` 的类、源 key 为空等）。
  ///
  /// 这些不是「安装器出错」，而是文件本身不构成一个源；和 [jsSourcesFailed]
  /// 分开列，用户才能区分「包里带了个坏文件」与「源装到一半炸了」。
  final List<String> jsSourcesSkipped;

  /// 安装失败的自定义源，形如 `文件名：错误摘要`（引擎报错、语法错误等）。
  ///
  /// 单个源失败不中断整体导入：失败项只进这里，其余生态照常落库。
  final List<String> jsSourcesFailed;

  /// 因 key 已被占用而**保留原有源**的脚本，形如
  /// `文件名：key 已被占用，保留原有源`。
  ///
  /// 导入绝不覆盖用户已装好的同 key 源（重装是手工安装的语义，备份导入不该
  /// 悄悄替换用户的源），冲突项在这里单独列出，方便用户决定要不要手动处理。
  final List<String> jsSourcesConflicted;

  UserDataTransferResult copyWith({
    List<String>? details,
    List<String>? warnings,
    int? jsSourcesInstalled,
    List<String>? jsSourcesSkipped,
    List<String>? jsSourcesFailed,
    List<String>? jsSourcesConflicted,
  }) =>
      UserDataTransferResult(
        ok: ok,
        message: message,
        details: details ?? this.details,
        warnings: warnings ?? this.warnings,
        veneraDownloadListOutcome: veneraDownloadListOutcome,
        veneraDownloadListEntryCount: veneraDownloadListEntryCount,
        veneraDownloadList: veneraDownloadList,
        jsSourcesInstalled: jsSourcesInstalled ?? this.jsSourcesInstalled,
        jsSourcesSkipped: jsSourcesSkipped ?? this.jsSourcesSkipped,
        jsSourcesFailed: jsSourcesFailed ?? this.jsSourcesFailed,
        jsSourcesConflicted: jsSourcesConflicted ?? this.jsSourcesConflicted,
      );
}

// ── 与 I / F2 的接缝 ────────────────────────────────────────────────────────
//
// 本文件**不**自建串行锁、**不**自建 op 状态机、**不**直接 `writeAsString`、
// **不**直接写 SharedPreferences、**不**自己 `setManagedDataSourceMode`。
// 设置提交一律走 I 的 `SettingsCommitCoordinator`（经 `Appdata.settingsCommit`
// 取得进程级唯一队列）；组结构与根切换一律走 F2 的 `LocalFavoriteGroupService`。

/// 导出侧：按**显式物理根**取已提交的组元数据。
///
/// 生产实现直接调 F2 的 `LocalFavoriteGroupService.instance.exportCommittedBackup`
/// （它自己 settle/recover 该根 pending、冲突抛错不导出）。保留这层间接是为了
/// 让单测能注入"该根没有 sidecar"这类确定性返回，而不必伪造整个组库。
typedef FavoriteGroupsSnapshotProvider = Future<FavoriteGroupsPortableSnapshot?>
    Function({
  required String dataRootPath,
  required String legacyDatabasePath,
});

/// 导入侧：F2 的 durable import op。
///
/// 生产实现调 `runImportOperation`（阶段固定为
/// `prepared → legacyApplied → metadataCommitted → committed`，同 [opId] 重入
/// 即续跑）。本文件只提供不可变输入与预校验，阶段/恢复/pending 归 F2。
/// [onDurableOwnership] 仅在输入、索引与 journal 已持久后通知；通知前失败由 T 清理。
/// [transferredInputDirectoryPath] 是已有 op 记录负责终态清理的 T 输入目录。
typedef FavoriteGroupsImportCommitter = Future<FavoriteGroupsCommitOutcome>
    Function({
  required String dataRootPath,
  required FavoriteGroupsImportInputs inputs,
  void Function()? onDurableOwnership,
  String? transferredInputDirectoryPath,
});

/// F2 提交后的结果。
class FavoriteGroupsCommitOutcome {
  const FavoriteGroupsCommitOutcome({
    this.warnings = const <String>[],
    this.defaultGroupNameChanged = false,
    this.committedGroupCount = 0,
    this.createdGroups = const <String>[],
  });

  /// 组名冲突改名等需要告知用户的情况。
  final List<String> warnings;

  /// 是否采用了包内默认组名/序（仅"全新空目标"会为真）。
  final bool defaultGroupNameChanged;

  /// 本次实际提交的组数量（含被复用的本机组），仅用于结果摘要。
  final int committedGroupCount;

  /// F2 本次实际新建的组 ID（用于结果摘要）。
  final List<String> createdGroups;
}

/// 用户数据导入 / 导出。
///
/// 所有路径都基于 [App.dataPath]，与 `ComicSource.filePath`、各 manager 的
/// 存放位置保持一致。
class UserDataTransfer {
  UserDataTransfer._();

  static String get _dataPath => App.dataPath;
  static String get _comicSourceDir => p.join(_dataPath, 'comic_source');
  static String get _favoriteDatabasePath =>
      p.join(_dataPath, kFavoriteDatabaseFileName);

  /// 导出侧接缝（**仅测试**用；生产直接走 F2 组服务）。
  ///
  /// 之所以留这个，是因为"该物理根没有 sidecar"这类分支无法用真实组库低成本
  /// 构造；正常导入导出**不**经过它。
  static FavoriteGroupsSnapshotProvider? favoriteGroupsSnapshotProvider;

  /// 导入侧接缝（**仅测试**用；生产直接走 F2 组服务）。
  static FavoriteGroupsImportCommitter? favoriteGroupsImportCommitter;

  /// durable import 记录目录（默认在 `App.dataPath` 下的私有目录）。
  ///
  /// 生产上应指向 F2 的 context 目录；未注入时用本文件自己的子目录，
  /// 二者语义相同（都只是"按 op_id 取回同一份输入"的被动仓库）。
  static String? favoriteGroupsImportDirectoryOverride;

  /// 测试专用：注入带真实文件 IO 故障点的输入仓库。
  static FavoriteGroupsImportInputStore Function(String directoryPath)?
      favoriteGroupsImportInputStoreFactory;

  /// 测试专用：把 SQLite 临时输入的 IO 故障点透传给 helper（生产恒为 null）。
  ///
  /// 生产没有"删除失败"的可控入口，而"提交后清理失败仍算成功、解除故障后同 op
  /// 收敛"正是必须验证的契约，所以只开放这一个故障点，不改变任何真实路径。
  static Future<void> Function(String path, String point)? debugSqliteIoHook;

  /// 清空测试接缝。生产代码不调用它。
  static void resetIntegrationHooks() {
    favoriteGroupsSnapshotProvider = null;
    favoriteGroupsImportCommitter = null;
    favoriteGroupsImportDirectoryOverride = null;
    favoriteGroupsImportInputStoreFactory = null;
    debugSqliteIoHook = null;
  }

  /// 需要打进包里的**共用**文件（相对 [App.dataPath]）。
  static const List<String> _sharedFiles = <String>[
    'settings',
    'history.db',
    kFavoriteDatabaseFileName,
    'cookies.db',
  ];

  // ── 导出 ─────────────────────────────────────────────────────────────────

  // 独立标记区分新版主动省略的凭据与旧包中用户明确保存的空值。
  static const _omittedCredentials = 'ai_credentials_omitted.v1';
  static const _extendedSettings = 'settings_without_credentials.v2.json';

  /// 只修改待打包的副本。遇到未知布局时不能猜密钥位置，更不能退回原始字节。
  static List<String> _portableSettings(Uint8List bytes) {
    const invalid = FormatException('设置格式无法安全识别，已停止导出，未写入备份');
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      // JSON 解析异常会附带原文，不能把它写进日志或错误提示。
      throw invalid;
    }
    if (decoded is! List || decoded.any((v) => v is! String)) throw invalid;
    final values = decoded.cast<String>();
    final layout = inspectSettingsPackageLayout(values);
    if (layout == null) throw invalid;
    final legacy = layout == SettingsPackageLayout.legacy ||
        layout == SettingsPackageLayout.legacyWithGuideMarker ||
        layout == SettingsPackageLayout.transitionIdentity;

    int indexOf(int index) => legacy ? oldIndexOfNewSettingSlot(index)! : index;

    // 将查询参数、用户信息或片段写在地址里也可能携带凭据。
    String safeUrl(String raw) {
      final uri = Uri.tryParse(raw.trim());
      if (uri == null ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment) {
        return '';
      }
      return raw;
    }

    final url = indexOf(aiBaseUrlSettingIndex);
    final key = indexOf(aiApiKeySettingIndex);
    final ocr = indexOf(aiOcrConfigSettingIndex);
    if (url < values.length) values[url] = safeUrl(values[url]);
    if (key < values.length) values[key] = '';
    if (ocr < values.length && values[ocr].isNotEmpty) {
      final Object? config;
      try {
        config = jsonDecode(values[ocr]);
      } on FormatException {
        throw invalid;
      }
      if (config is! Map<String, dynamic>) throw invalid;
      // OCR 可包含自定义请求体及认证头。仅复制已知的非凭据字段。
      final safe = <String, Object?>{};
      for (final field in const [
        'enabled',
        'type',
        'template',
        'modelId',
        'imageField',
        'imageEncoding',
        'resultPath',
      ]) {
        final value = config[field];
        if (value is String || value is bool) safe[field] = value;
      }
      final baseUrl = config['baseUrl'];
      if (baseUrl is String) safe['baseUrl'] = safeUrl(baseUrl);
      values[ocr] = jsonEncode(safe);
    }
    return values;
  }

  /// 旧包沿用原入口。新包必须有标记且两个设置副本的公共部分一致，
  /// 否则只恢复基础设置，避免混用来自不同备份的连接信息。
  static Object? _settingsForImport(
    Uint8List raw,
    Map<String, Uint8List> entries,
    List<String> warnings,
  ) {
    final base = jsonDecode(utf8.decode(raw));
    final extra = entries[_extendedSettings];
    if (extra == null) return base;
    if (base is! List ||
        base.length != kPicacomicSettingsPrefixLength ||
        base.any((value) => value is! String)) {
      throw const FormatException('无效的备份设置前缀');
    }

    final marker = entries[_omittedCredentials];
    if (marker != null && marker.length == 1 && marker.first == 0x31) {
      try {
        // 输入不可信，导入时也执行一次脱敏和布局判读。
        final values = _portableSettings(extra);
        if (values.length > base.length &&
            base.asMap().entries.every((e) => values[e.key] == e.value)) {
          return values;
        }
      } on FormatException {
        // 不转发可能附带设置原文的解析异常。
      }
    }
    warnings.add('扩展设置损坏、标记缺失或内容不一致，仅恢复基础设置，保留本机高级设置');
    return base;
  }

  /// 打包用户数据到 [outFile]。
  ///
  /// [includeDownloads] 目前恒为 false 的效果（按需求不含下载）；保留参数是为了
  /// 与原项目的两个导出选项对齐，将来若要支持下载数据可直接复用。
  static Future<UserDataTransferResult> export({
    required String outFile,
    bool includeDownloads = false,
  }) async {
    final details = <String>[];
    final warnings = <String>[];
    try {
      // 名字 → 字节。分组与数据库都以字节形式先在内存里就位，随后整包交给
      // worker 压缩：编码本身是纯 Dart，放到后台 isolate 不会卡住界面。
      final files = <String, Uint8List>{};

      files['query_collections.json'] = Uint8List.fromList(
        utf8.encode(jsonEncode(await QueryCollections.exportSnapshot())),
      );
      details.add('查询收藏与全局屏蔽词（版本2，含标签显示信息，独立于账号数据）');

      // ── 收藏库 + 分组元数据：**同一份**已提交快照 ──
      //
      // 关键不变量：包里的 `local_favorite.db` 与 `local_favorite_groups.json`
      // 必须来自**同一次**协调窗口。F2 的 `exportCommittedBackup` 在 settle
      // pending 后产出一份 closed 快照（`databasePath`）与配套元数据
      // （`groupsJson`），本文件只读那份快照，**绝不**在租约释放后再取第二份
      // —— 那时库可能已被改动，两份字节就会失配。
      final favoriteFile = File(p.join(_dataPath, kFavoriteDatabaseFileName));
      final hasFavoriteDb = await favoriteFile.exists();
      FavoriteGroupsPortableSnapshot? groupsSnapshot;
      String? ownedSnapshotPath;
      try {
        if (hasFavoriteDb) {
          final bundle = await _exportBundle();
          if (bundle != null) {
            // bundle 的快照归 T 所有：读完即删。
            ownedSnapshotPath = bundle.databasePath;
            warnings.addAll(bundle.warnings);
            final bytes = await File(bundle.databasePath).readAsBytes();
            files[kFavoriteDatabaseFileName] = bytes;
            details.add('$kFavoriteDatabaseFileName（已提交快照 '
                '${_kb(bytes.length)}）');
            final json = bundle.groupsJson;
            groupsSnapshot = json == null
                ? null
                : FavoriteGroupsPortableSnapshot.decode(json);
          } else {
            // 显式测试 provider：使用本文件自己的快照与注入 metadata。
            groupsSnapshot = await _captureFavoriteGroupsSnapshot(warnings);
            final bytes = await _snapshotFavoriteDatabase(details);
            files[kFavoriteDatabaseFileName] = bytes;
            details.add('$kFavoriteDatabaseFileName（${_kb(bytes.length)}）');
          }
        } else {
          details.add('跳过 $kFavoriteDatabaseFileName（不存在）');
        }

        if (groupsSnapshot == null) {
          details.add(hasFavoriteDb
              ? '分组元数据：无匹配的收藏分组元数据，按旧无分组格式导出'
                  '（导入后所有收藏夹归默认组）'
              : '跳过分组元数据（本次没有导出 local_favorite.db）');
        } else {
          final encoded = groupsSnapshot.encode();
          if (encoded.length > kFavoriteGroupsPortableMaxBytes) {
            throw FavoriteGroupsPortableException('分组元数据超过 4 MiB，无法导出');
          }
          files[kFavoriteGroupsPortableEntryName] = encoded;
          details.add('${groupsSnapshot.groups.length} 个组 / '
              '${groupsSnapshot.folders.length} 个夹的归属与顺序');
        }

        // 旧程序只按 appdata 的实际长度决定覆盖范围，不能在末尾补空串。
        for (final relative in _sharedFiles) {
          if (relative == kFavoriteDatabaseFileName) continue;
          final file = File(p.join(_dataPath, relative));
          if (!await file.exists()) {
            details.add('跳过 $relative（不存在）');
            continue;
          }
          final bytes = await file.readAsBytes();
          if (relative == 'settings') {
            final settings = _portableSettings(bytes);
            final prefix = settings.take(kPicacomicSettingsPrefixLength).toList();
            files['appdata'] = utf8.encode(jsonEncode(prefix));
            if (settings.length > prefix.length) {
              files[_extendedSettings] = utf8.encode(jsonEncode(settings));
            }
            files[_omittedCredentials] = utf8.encode('1');
            final size = files['appdata']!.length +
                (files[_extendedSettings]?.length ?? 0);
            details.add('appdata（${_kb(size)}；旧版仅恢复基础设置。AI 设置已排除 API Key、'
                'OCR 密钥、认证头和自定义请求体。备份仍可能含账号和 Cookie，请妥善保管数据包）');
          } else {
            files[relative] = bytes;
            details.add('$relative（${_kb(bytes.length)}）');
          }
        }

        // 各源账号数据 + 各源独立 cookie 库，保持 comic_source/ 下的相对结构。
        final sourceDir = Directory(_comicSourceDir);
        if (await sourceDir.exists()) {
          await for (final entity in sourceDir.list(recursive: true)) {
            if (entity is! File) continue;
            final relative =
                p.relative(entity.path, from: _dataPath).replaceAll('\\', '/');
            // 日志与缓存不属于用户数据。
            if (relative.contains('/logs/') || relative.contains('/cache/')) {
              continue;
            }
            final bytes = await entity.readAsBytes();
            files[relative] = bytes;
            details.add('$relative（${_kb(bytes.length)}）');
          }
        }

        if (includeDownloads) {
          // 明确不做：下载数据量大（实测原始库 507 MB），且按需求排除。
          details.add('已按设置排除下载数据');
        }

        final encoded = await _encodeArchive(files);
        final out = File(outFile);
        await out.parent.create(recursive: true);
        await out.writeAsBytes(encoded, flush: true);
        details.add('输出：${out.path}（${_kb(encoded.length)}）');
        return UserDataTransferResult(
          ok: true,
          message: '已导出 ${details.length - 1} 项',
          details: details,
          warnings: warnings,
        );
      } finally {
        // 只清理**本文件拥有**的临时快照；F2 的目录/文件不碰。
        if (ownedSnapshotPath != null) {
          try {
            await _deleteOwnedSnapshot(ownedSnapshotPath);
          } catch (cleanupError) {
            warnings.add('导出已结束，临时快照清理待重试（$ownedSnapshotPath）：$cleanupError');
          }
        }
      }
    } catch (e, s) {
      LogManager.addLog(
          LogLevel.error, 'UserDataTransfer', 'export failed: $e\n$s');
      return UserDataTransferResult(
        ok: false,
        message: '导出失败：$e',
        details: details,
        warnings: warnings,
      );
    }
  }

  /// 取 F2 的导出包（closed 快照 + 配套元数据）。
  ///
  /// 只有显式测试 provider 才走 helper 快照；生产的协调错误必须拒绝导出。
  static Future<LocalFavoriteExportBundle?> _exportBundle() async {
    if (favoriteGroupsSnapshotProvider != null) return null;
    return LocalFavoriteGroupService.instance
        .exportCommittedBackup(dataRoot: _dataPath);
  }

  /// 删除本文件自己那次导出的临时快照文件（连同其伴生文件）。
  static Future<void> _deleteOwnedSnapshot(String path) async {
    for (final candidate in <String>[
      path,
      '$path-journal',
      '$path-wal',
      '$path-shm',
    ]) {
      final type = await FileSystemEntity.type(candidate, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.file) {
        throw FileSystemException('导出快照清理对象不是普通文件', candidate);
      }
      await File(candidate).delete();
    }
  }

  /// 取 `App.dataPath/local_favorite.db` 的一致快照字节。
  ///
  /// 快照文件写在临时目录里，导出结束后即可丢弃；这里把它读成字节是为了让整包
  /// 一次性交给 worker 压缩（快照生成本身已释放对源库的持有）。
  static Future<Uint8List> _snapshotFavoriteDatabase(
      List<String> details) async {
    final sourcePath = _favoriteDatabasePath;
    final length = await File(sourcePath).length();
    if (length == 0) {
      details.add('$kFavoriteDatabaseFileName（空库，按空快照导出）');
    }
    final tempDir = await Directory.systemTemp.createTemp('pk_udt_export_');
    try {
      final snapshotPath = p.join(tempDir.path, kFavoriteDatabaseFileName);
      final snapshot = await createSqliteConsistentSnapshot(
        sourcePath: sourcePath,
        destinationPath: snapshotPath,
      );
      details.add('$kFavoriteDatabaseFileName（一致性快照 '
          '${_kb(snapshot.byteLength)}，${snapshot.mode.name}）');
      return await File(snapshotPath).readAsBytes();
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// 取匹配当前物理根的分组元数据；没有匹配就返回 null（调用方降级为旧格式）。
  static Future<FavoriteGroupsPortableSnapshot?> _captureFavoriteGroupsSnapshot(
    List<String> warnings,
  ) async {
    final provider = favoriteGroupsSnapshotProvider;
    if (provider == null) return null;
    try {
      return await provider(
        dataRootPath: _dataPath,
        legacyDatabasePath: _favoriteDatabasePath,
      );
    } catch (e) {
      // 协调冲突（pending 未 settle）必须让导出明确失败，而不是悄悄降级。
      warnings.add('收藏分组元数据不可用：$e');
      rethrow;
    }
  }

  // ── 导入 ─────────────────────────────────────────────────────────────────

  /// 从 `.picadata` 导入。
  ///
  /// 策略：**账号 / cookie / 设置按包内内容覆盖，历史与本地收藏合并**。
  /// 合并而不是覆盖，是因为这两份数据里"多"比"少"好 —— 覆盖会把用户在本应用
  /// 里积累的记录抹掉，而合并最坏只是留下一条重复的阅读记录。
  ///
  /// 收藏分组走 **durable import op**：
  /// 预校验 → 持久不可变输入（DB 副本 + 组快照 + 目标 + 映射意图）→
  /// 目标库单事务 merge → 组元数据提交 → 收据清理。每个窗口失败后重放同一 op
  /// 都得到同一结果（`INSERT OR REPLACE` + `(origin_id, source_group_id)` 映射）。
  /// ## 并发
  ///
  /// 整个导入窗口（预检回收 → 写入/合并 → 收尾）在**同一把进程级锁**内执行，见
  /// [runWithOwnedSqliteInputLock]。没有它，两个并发导入会互相破坏固定槽证据：
  /// A 的预检可能正好落在 B 的"owner 已发布、payload 未 rename"窗口，把 B 的证据
  /// 当残留删掉，B 的 rename 随之失败并留下无 owner、永久 blocked 的槽。内部对
  /// [recoverOwnedSqliteTempInputs] / merge / writeVerified 的调用可重入，不会自死锁。
  static Future<UserDataTransferResult> import(String picadataPath) {
    return runWithOwnedSqliteInputLock(() => _importLocked(picadataPath));
  }

  /// 从 venera 的 `.venera` 导出包导入。
  ///
  /// 与 [import] 分开的原因：venera 包里的 `history.db` / `local_favorite.db`
  /// 是它**自己的表结构**（列名、主键、图片收藏行粒度都与原项目不同），
  /// 不能走 [_importDatabase] 直接合库。具体落库见 [VeneraImportService]。
  ///
  /// 与 [import] 共用同一把进程级锁，保证两种包不会并发写同几张表。
  ///
  /// [guideSaidHasDownloadList] / [modeProcessesDownloads] 是引导页「有没有下载」
  /// 与「只导入数据 / 连下载目录一起」两步的选择，原样透传给导入执行层做
  /// 「已下载清单」认领判定（判定表见 [VeneraImportService.import]）。
  /// 不传时两者都按 false，即不检查——保持与既有调用点兼容。
  static Future<UserDataTransferResult> importVenera(
    String veneraPath, {
    bool guideSaidHasDownloadList = false,
    bool modeProcessesDownloads = false,
  }) {
    return runWithOwnedSqliteInputLock(() async {
      final outcome = await VeneraImportService.import(
        veneraPath,
        guideSaidHasDownloadList: guideSaidHasDownloadList,
        modeProcessesDownloads: modeProcessesDownloads,
      );
      return UserDataTransferResult(
        ok: outcome.ok,
        message: outcome.message,
        details: outcome.details,
        warnings: outcome.warnings,
        veneraDownloadListOutcome: outcome.downloadListOutcome,
        veneraDownloadListEntryCount: outcome.downloadListEntryCount,
        veneraDownloadList: outcome.downloadList,
        jsSourcesInstalled: outcome.jsSourcesInstalled,
        jsSourcesSkipped: outcome.jsSourcesSkipped,
        jsSourcesFailed: outcome.jsSourcesFailed,
        jsSourcesConflicted: outcome.jsSourcesConflicted,
      );
    });
  }

  static Future<UserDataTransferResult> _importLocked(
      String picadataPath) async {
    final details = <String>[];
    final warnings = <String>[];
    FavoriteGroupsImportInputStore? preparedStore;
    FavoriteGroupsImportInputs? preparedInputs;
    var handedToGroupsCommitter = false;
    try {
      final file = File(picadataPath);
      if (!await file.exists()) {
        return const UserDataTransferResult(
          ok: false,
          message: '文件不存在',
        );
      }
      final entries = await _decodeArchive(await file.readAsBytes());
      if (entries.isEmpty) {
        return const UserDataTransferResult(
          ok: false,
          message: '压缩包是空的',
        );
      }

      // ── 0. 预检：回收上一次导入**可验证为自有**的临时 SQLite 输入 ──
      //
      // 上一次导入可能已经提交、但 finally 删除失败（Windows 句柄/杀毒常见）。
      // 那种残留由 owner sidecar 证明归属后在这里清掉；**本包字节不同也不影响**
      // ——归属不靠"字节和这次一样"。
      //
      // 预检结果分三档，只有第一档会动文件：
      // 1. 可证明自有 → 清掉；
      // 2. 证据明确不可信（外来同名/owner 非法/不符）→ 保留 + warning，硬冲突仍由
      //    后续 `_claimOwnedSqliteInput` 明确失败；
      // 3. 读不出来（占用/权限/瞬断/非 UTF-8）→ 保留 + warning，业务改走 nonce
      //    旁路，**不让有效包失败**。
      //
      // 兜底 catch 只为"预检自身崩了"兜底；它不承担业务正确性——写/合并的失败照旧
      // 让导入返回 ok:false。
      try {
        final recovery = await recoverOwnedSqliteTempInputs(
          dataPath: _dataPath,
          databaseFileNames: const <String>[
            'history.db',
            kFavoriteDatabaseFileName,
          ],
          debugIoHook: debugSqliteIoHook,
        );
        if (recovery.cleanedSlots.isNotEmpty) {
          details.add('已回收上次导入的临时 SQLite 输入（'
              '${recovery.cleanedSlots.length} 处）');
        }
        for (final blocked in recovery.blockedSlots) {
          warnings.add('临时 SQLite 输入无法证明归属，已保留未删：$blocked');
        }
        for (final unreadable in recovery.unreadableSlots) {
          warnings.add('临时 SQLite 输入暂不可读，已保留未删并改用一次性临时文件：'
              '$unreadable');
        }
      } catch (error) {
        // 兜底：预检自身异常不得中断本次导入。
        warnings.add('临时 SQLite 输入预检未能完成，已跳过（不影响本次导入）：$error');
      }

      // ── 1. 预校验分组元数据（在动任何库之前）──
      final favoriteBytes = entries[kFavoriteDatabaseFileName];
      final groupsBytes = entries[kFavoriteGroupsPortableEntryName];
      if (groupsBytes != null && favoriteBytes == null) {
        throw FavoriteGroupsPortableException(
            '分组元数据存在，但包内缺少 $kFavoriteDatabaseFileName');
      }
      final knownFolderNames = groupsBytes == null
          ? null
          : await _legacyFolderNamesIn(favoriteBytes!);
      final groupsSnapshot = groupsBytes == null
          ? null
          : FavoriteGroupsPortableSnapshot.decode(
              groupsBytes,
              knownLegacyFolderNames: knownFolderNames,
            );
      if (groupsBytes != null && groupsSnapshot == null) {
        throw FavoriteGroupsPortableException('分组元数据解析失败');
      }

      // ── 2. 没有分组元数据的包：旧格式，全部归默认组 ──
      // 有分组元数据则必须由组服务提交；见第 4 步。

      // ── 3. durable prepare：先把不可变输入落盘（**未动任何库**）──
      //
      // 映射的最终决策归 F2：只有它知道本机现有组、既有 `(origin_id,
      // source_group_id)` 映射与"是否全新空目标"。T 不预判本机状态，
      // 只把"输入 + 固定目标"落盘；F2 在同一次提交里算出并持久化映射。
      FavoriteGroupsImportInputs? inputs;
      FavoriteGroupsImportInputStore? store;
      if (groupsSnapshot != null && favoriteBytes != null) {
        store = (favoriteGroupsImportInputStoreFactory ??
            FavoriteGroupsImportInputStore.new)(_importDirectory());
        final candidate = FavoriteGroupsImportInputs(
          opId: _newImportOpId(),
          targetRootPath: Directory(_dataPath).absolute.path,
          targetLegacyDatabasePath: _favoriteDatabasePath,
          snapshot: groupsSnapshot,
          portableGroupsBytes: groupsBytes,
          createdAtIso: DateTime.now().toIso8601String(),
        );
        inputs = await store.prepare(
          candidate,
          legacyDatabaseBytes: favoriteBytes,
          portableGroupsBytes: groupsBytes,
        );
        preparedStore = store;
        preparedInputs = inputs;
        details.add('收藏分组：已保存不可变输入（${groupsSnapshot.groups.length} 组 / '
            '${groupsSnapshot.folders.length} 夹）');
      }

      await _importSettings(entries, details, warnings);
      // 原项目对象格式 appdata 里的屏蔽词/收藏标签（数组格式没有这两项，内部直接返回）。
      await _importOriginalProjectCollections(entries, details, warnings);
      if (entries['query_collections.json'] case final Uint8List bytes) {
        if (bytes.length > 1024 * 1024) {
          throw const FormatException('查询收藏备份超过上限');
        }
        await QueryCollections.importSnapshot(
            jsonDecode(utf8.decode(bytes)) as Map);
        details.add('查询收藏与全局屏蔽词（已合并并保存）');
      }
      await _importCookies(entries, details);
      await _importComicSources(entries, details);
      await _importDatabase(entries, 'history.db', details, warnings: warnings);

      // ── 4. 收藏库与分组由 F2 在同一 durable op 内提交 ──
      // 带分组的包不得先由 T 合并目标库：F2 必须先 prepare，再合并与提交元数据。
      if (inputs != null && store != null) {
        final outcome = await _commitGroups(
          inputs,
          transferredInputDirectoryPath:
              p.normalize(p.absolute(store.directoryPath)),
          onDurableOwnership: () => handedToGroupsCommitter = true,
        );
        details.add('$kFavoriteDatabaseFileName（已合并）');
        warnings.addAll(outcome.warnings);
        if (outcome.defaultGroupNameChanged) {
          details.add('默认组采用了备份包内的名称与顺序（本次目标为新空库）');
        }
        if (outcome.createdGroups.isNotEmpty) {
          details.add('新建组：${outcome.createdGroups.join('、')}');
        }
        // F2 已返回提交成功；清理引用由它的 durable receipt/index 保留并重试。
        try {
          await store.discard(inputs.opId);
        } catch (cleanupError) {
          warnings.add('收藏分组已提交，输入清理待重试（op_id=${inputs.opId}，'
              '目录=${store.directoryPath}）：$cleanupError');
        }
        details.add('收藏分组：已按 ${outcome.committedGroupCount} 个组提交');
      } else {
        await _importDatabase(entries, kFavoriteDatabaseFileName, details,
            warnings: warnings);
        if (favoriteBytes != null) {
          details.add('收藏分组：备份包不含分组信息，所有收藏夹归默认组');
        }
      }

      return UserDataTransferResult(
        ok: true,
        message: '导入完成（${details.length} 项）',
        details: details,
        warnings: warnings,
      );
    } catch (e, s) {
      if (preparedStore != null &&
          preparedInputs != null &&
          !handedToGroupsCommitter) {
        try {
          await preparedStore.discard(preparedInputs.opId);
        } catch (cleanupError) {
          warnings.add('未交接给收藏分组服务的输入清理失败，需重试'
              '（op_id=${preparedInputs.opId}，目录=${preparedStore.directoryPath}）：'
              '$cleanupError');
        }
      }
      LogManager.addLog(
          LogLevel.error, 'UserDataTransfer', 'import failed: $e\n$s');
      return UserDataTransferResult(
        ok: false,
        message: '导入失败：$e',
        details: details,
        warnings: warnings,
      );
    }
  }

  /// 提交组结构：生产直接调 F2 的 durable import op；测试可注入替身。
  ///
  /// 生产路径**不**要求任何注册/装配：`LocalFavoriteGroupService.instance` 在
  /// 组库 context 打开后即可用，`runImportOperation` 自己 ensureReady。
  static Future<FavoriteGroupsCommitOutcome> _commitGroups(
    FavoriteGroupsImportInputs inputs, {
    required void Function() onDurableOwnership,
    required String transferredInputDirectoryPath,
  }) async {
    final hook = favoriteGroupsImportCommitter;
    if (hook != null) {
      return hook(
        dataRootPath: inputs.targetRootPath,
        inputs: inputs,
        onDurableOwnership: onDurableOwnership,
        transferredInputDirectoryPath: transferredInputDirectoryPath,
      );
    }
    final result = await LocalFavoriteGroupService.instance.runImportOperation(
      opId: inputs.opId,
      targetRoot: inputs.targetRootPath,
      sourceDatabase: inputs.packageLegacyBytes ?? Uint8List(0),
      // F2 的入口收便携 JSON 字节（它内部 decode + 预校验），不收模型对象。
      groupsJson: inputs.portableGroupsBytes ?? inputs.snapshot.encode(),
      onDurableOwnership: onDurableOwnership,
      transferredInputDirectoryPath: transferredInputDirectoryPath,
    );
    return FavoriteGroupsCommitOutcome(
      committedGroupCount: result.groupMapping.length,
      defaultGroupNameChanged: result.adoptedDefaultName,
      createdGroups: result.createdGroups,
    );
  }

  static String _importDirectory() {
    final override = favoriteGroupsImportDirectoryOverride;
    if (override != null && override.trim().isNotEmpty) return override;
    return p.join(_dataPath, 'user_data_import');
  }

  static String _newImportOpId() {
    final now = DateTime.now();
    final stamp = '${now.microsecondsSinceEpoch}';
    final random = now.hashCode.toUnsigned(32).toRadixString(16);
    return 'op-$stamp-$random';
  }

  /// 读出包内 legacy 库的用户表名（“表即夹”），用于 source token 完整性校验。
  ///
  /// 分组包必须同时携带有效收藏库；探针失败即拒绝，不能跳过夹表引用验证后继续
  /// 写设置、账号或其它数据库。
  static Future<Set<String>> _legacyFolderNamesIn(Uint8List bytes) {
    return Isolate.run(
      () => _probeLegacyFolderNames(bytes),
      debugName: 'picakeep-user-data-preflight',
    );
  }

  static Set<String> _probeLegacyFolderNames(Uint8List bytes) {
    if (bytes.isEmpty) {
      throw FavoriteGroupsPortableException('分组元数据对应的收藏库为空');
    }
    if (Platform.isWindows) {
      // 与现有收藏 worker 相同：测试使用仓库 DLL，安装产物走默认解析。
      final library =
          File(p.join(Directory.current.path, 'windows', 'sqlite3.dll'));
      if (library.existsSync()) {
        final libraryPath = library.absolute.path;
        sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.windows,
            () => DynamicLibrary.open(libraryPath));
      }
    }
    final tempDir = Directory.systemTemp.createTempSync('pk_udt_probe_');
    Database? db;
    try {
      final probePath = p.join(tempDir.path, 'probe.db');
      File(probePath).writeAsBytesSync(bytes, flush: true);
      if (!_isSqliteFileSync(probePath)) {
        throw FavoriteGroupsPortableException(
            '分组元数据对应的 $kFavoriteDatabaseFileName 不是有效 SQLite');
      }
      db = sqlite3.open(probePath, mode: OpenMode.readOnly);
      final check = db.select('PRAGMA quick_check');
      if (check.isEmpty ||
          check.any((row) =>
              (row.values.first?.toString() ?? '').toLowerCase() != 'ok')) {
        throw FavoriteGroupsPortableException('分组元数据对应的收藏库完整性校验失败');
      }
      final names = <String>{};
      final rows = db.select(
        "select name from sqlite_master where type='table'",
      );
      for (final row in rows) {
        final name = row['name'] as String? ?? '';
        final comparisonName = asciiLowerFavoriteGroupName(name);
        if (name.isEmpty || comparisonName.startsWith('sqlite_')) continue;
        // 保留表仅参与 ASCII 比较；物理夹名称必须逐字保留。
        if (localFavoriteReservedFolderNames.contains(comparisonName)) {
          continue;
        }
        names.add(name);
      }
      return names;
    } on FavoriteGroupsPortableException {
      rethrow;
    } catch (error) {
      throw FavoriteGroupsPortableException('分组元数据对应的收藏库无法验证：$error');
    } finally {
      db?.dispose();
      tempDir.deleteSync(recursive: true);
    }
  }

  /// 同步版 SQLite 头部判断（探针在同步上下文里用）。
  static bool _isSqliteFileSync(String path) {
    RandomAccessFile? handle;
    try {
      handle = File(path).openSync();
      final bytes = handle.readSync(16);
      return bytes.length == 16 &&
          bytes[15] == 0 &&
          String.fromCharCodes(bytes.take(15)) == 'SQLite format 3';
    } catch (_) {
      return false;
    } finally {
      try {
        handle?.closeSync();
      } catch (_) {}
    }
  }

  /// settings：只覆盖与原项目含义一致的前缀 + 显式高号白名单。
  ///
  /// **对象格式**（原项目 `appdata` = `{settings, firstUse, blockingKeywords,
  /// favoriteTags}`）**不导入设置**：两边槽位含义并未逐项对齐，导入会写入
  /// "看起来生效、实际不准"的值，产品上决定只提示、不覆盖；同一份 appdata 里的
  /// 屏蔽词 / 收藏标签由 [_importOriginalProjectCollections] 单独导入。
  ///
  /// ## 布局兼容（18 计划 §6.2 / §6.3 步骤 2.4，审查 M3；57 计划扩到 231；101 计划扩到 232；108 计划扩到 233）
  ///
  /// 包内 `settings` 可能是任意历史布局，取值/判覆盖分两条**互不混用**的轨道：
  /// * **取值视图 `mapped`**：233 项新布局视图，由
  ///   [mapImportedSettingsToCurrentLayout] 统一生成（旧布局/186/`'a1'` 包按
  ///   90 条真映射搬值；`227+'1'` 旧最终包复制 0..225、扩展槽取基座默认；
  ///   `231+'2'` / `232+'3'` 旧当前包按长度原样复制、更靠后的扩展槽取基座默认；
  ///   `233+'4'` 当前包原样）；只能用来**取值/提交**；
  /// * **原始长度 `importedRawLen`**：「包里到底有没有这一项」的唯一依据，全部
  ///   交给 [settingsPackageCoversNewSlot] 查表判断。
  ///
  /// **绝不能用 `mapped.length` 判覆盖**：映射会把 95/181 等旧包补成 233 项，
  /// 用它比长度会恒真——白名单高槽被默认值覆盖本机、短包保护全部失效（M3）。
  /// 重排前这里直接用 `imported.length` 与新索引常量比较，重排后常量已经是
  /// 新索引（108/137/191/221/227..232），必须改为「原始长度 + 索引查表」。
  ///
  /// 判读失败（损坏 / `233+非'4'` / `232+非'3'` / `231+非'2'` / `227+''` / 未知章 /
  /// 187..226 / 228..230 / 元素非 String）→ **该包设置不导入并告警，保留本机**，
  /// 不中断其它数据的导入（§6.2 补充规则 ⑤）。
  ///
  /// 本文件只表达需要变化的槽位；实际持久化统一交给
  /// [Appdata.settingsCommit] 的共享提交协调器。
  static Future<void> _importSettings(
    Map<String, Uint8List> entries,
    List<String> details,
    List<String> warnings,
  ) async {
    // 原项目打包时把 settings 改名为 appdata；两种名字都认。
    final raw = entries['appdata'] ?? entries['settings'];
    if (raw == null) {
      details.add('跳过 设置（包里没有 appdata/settings）');
      return;
    }

    final Object? decoded;
    try {
      decoded = _settingsForImport(raw, entries, warnings);
    } on FormatException {
      // 损坏设置包只跳过设置，不拖垮收藏/历史/cookie 等其它数据。
      warnings.add('跳过 设置（appdata/settings 不是合法 JSON 或兼容前缀不正确；'
          '保留本机设置，其它数据照常导入）');
      return;
    }
    if (decoded is! List) {
      // 原项目导出的是对象 {settings, firstUse, blockingKeywords, favoriteTags}
      // （上游 `PicaComic/lib/base.dart:243-248`）。本项目设置数组是"原项目纯追加"
      // 而来，但两边的槽位含义并未逐项对齐（且本项目有自己的新增/演化槽），
      // 导入对象格式的设置会写入"看起来生效、实际不准"的值，因此产品上决定
      // **不导入设置**；同一份 appdata 里的屏蔽词/收藏标签仍由
      // `_importOriginalProjectCollections` 导入。
      details.add(decoded is Map
          ? '跳过 设置（原项目设置与本项目槽位不完全对应，不导入；'
              '收藏、历史、屏蔽词、收藏标签仍会导入）'
          : '跳过 设置（内容不是数组）');
      return;
    }

    // 元素必须是字符串：与磁盘判读一致，**拒绝 `toString()` 猜值**（§6.2 S1）。
    // 旧实现用 `e?.toString() ?? ''`，会把数字/对象猜成看似合法的设置值。
    final values = <String>[];
    for (var i = 0; i < decoded.length; i++) {
      final item = decoded[i];
      if (item is! String) {
        warnings.add('跳过 设置（appdata/settings 第 $i 项不是字符串'
            '（实际 ${item.runtimeType}）；拒绝 toString 猜值，保留本机设置）');
        return;
      }
      values.add(item);
    }

    // 判读只认「原始长度 + 226 版本章」（§6.2 判读表；与磁盘迁移共用）。
    final importedRawLen = values.length;
    final layout = inspectSettingsPackageLayout(values);
    if (layout == null) {
      // 长度是「带版本章」的已知布局长度之一时才把章打印出来，便于用户看出
      // 是「长度对、章不对」还是「长度本身不认识」。
      final knownLength = importedRawLen == kSettingsSlotCount ||
          importedRawLen == kSettingsLayoutV3SlotCount ||
          importedRawLen == kSettingsLayoutV2SlotCount ||
          importedRawLen == kSettingsLayoutPreviousSlotCount;
      final chapter =
          knownLength ? '、版本章 "${values[kSettingsLayoutVersionSlot]}"' : '';
      warnings.add('跳过 设置（包内 settings 原始长度 $importedRawLen$chapter 不是'
          '已知布局：既非旧布局（≤186），也非 227 + "$kSettingsLayoutVersionV1"'
          '（18 计划旧最终）、$kSettingsLayoutV2SlotCount + "$kSettingsLayoutVersionV2"'
          '（57 计划）、$kSettingsLayoutV3SlotCount + "$kSettingsLayoutVersionV3"'
          '（101 计划），或 $kSettingsSlotCount + "$kCurrentSettingsLayoutVersion"'
          '（当前 108 计划布局）；保留本机设置）');
      return;
    }
    final isFinalNewLayout = layout == SettingsPackageLayout.finalNewLayout;

    // 取值视图：以当前 233 默认数组为基座，只搬包内真有的旧值；**不含版本章
    // 写入**（226 只有迁移模块能写，导入 patch 结构上也不会包含它）。
    final mapped = mapImportedSettingsToCurrentLayout(
      raw: values,
      layout: layout,
      base: Appdata.defaultSettingsValues,
    );

    // **唯一覆盖判据 = 原始长度 + 索引查表**（M3；绝不使用 `mapped.length`）。
    bool covers(int newIndex) => settingsPackageCoversNewSlot(
          newIndex,
          importedRawLen,
          isFinalNewLayout: isFinalNewLayout,
        );

    // 前缀 0..94 恒等：包内长度与「新布局前缀」同值，保持原有 `min` 语义。
    final take = importedRawLen < kPicacomicSettingsPrefixLength
        ? importedRawLen
        : kPicacomicSettingsPrefixLength;

    final patch = <int, String>{};
    for (var i = 0; i < take; i++) {
      // 受保护槽不参与导入：22（本应用下载目录）、13（强制登录）、90（原应用
      // 下载目录）、91（本地漫画路径列表）都在前 95 项内，必须保留本机值；
      // 其余受保护槽（新 180/182/183，即旧 132/137/180）本就不在前缀内，
      // 这里一并防住。
      // 必须在这里跳过，否则下方"受保护槽不应进入 patch"的断言会直接抛错。
      if (kUserDataImportProtectedSettings.containsKey(i)) continue;
      // 前缀恒等，取新布局视图与取原始包内值等价；统一走 mapped，避免两套读法。
      patch[i] = mapped[i];
    }

    // 高号白名单：**包内真有旧/新索引对应项**才取包值 + 归一化。
    // 221（漫画源派生 JSON，旧 171）不进 patch：它必须基于合并后的完整来源
    // 配置重新编码，见下方 `_normalizeImportedHighSlots`；108/137 才显式取
    // 包内 raw 值（旧 172/173；新包则是新索引）再归一化。
    if (covers(jmDownloadImageEncodingSettingIndex)) {
      patch[jmDownloadImageEncodingSettingIndex] =
          normalizeJmDownloadImageEncoding(
              mapped[jmDownloadImageEncodingSettingIndex]);
    }
    if (covers(favoriteQueryDisplayOrderSettingIndex)) {
      patch[favoriteQueryDisplayOrderSettingIndex] =
          FavoriteQueryDisplayOrder.fromValue(
                  mapped[favoriteQueryDisplayOrderSettingIndex])
              .value;
    }

    // ── AI 设置（2026-12-30）：普通槽逐槽归一化后写入 ──────────────────────
    //
    // 覆盖判据仍只认「原始包长度 + 索引查表」。归一化返回 null 表示「包内是坏
    // 值 → 保留本机」——不把坏包写进设置数组（读取端虽有容错，但会静默丢配置，
    // 或让设置页下拉拿到不在 items 里的值）。
    //
    // 192/193/194（折叠 / JS 自定源）是 2026-12-14 / 12-27 才转正的槽，此前
    // 盘上一直是预留空串。老盘导出的 233+'4' 包与 231+'2'/232+'3' 旧包都可能
    // 带着空串；空串不是「用户关掉」，**保留本机**（不能把本机已开启的折叠 /
    // JS 源冲成默认）。194 的空串在 normalizeAiImportedJsSourceKeysJson 里已经
    // 返回 null；192/193 在这里单独拦。
    // 新备份没有凭据。若本机已有连接，须成组保留它及其认证目标，
    // 不能把本机的密钥同备份里的其他地址拼接。旧包仍按原始覆盖规则导入。
    final omittedCredentials = entries.containsKey(_omittedCredentials);
    final keepAiConnection = omittedCredentials &&
        appdata.settings[aiApiKeySettingIndex].trim().isNotEmpty;
    final localOcr = appdata.settings[aiOcrConfigSettingIndex].trim();
    final keepOcr = omittedCredentials && localOcr.isNotEmpty && localOcr != '{}';
    const connectionSlots = {
      aiProviderTemplateSettingIndex,
      aiBaseUrlSettingIndex,
      aiApiKeySettingIndex,
      aiModelIdSettingIndex,
      aiModelParamsSettingIndex,
      aiModelSupportsVisionSettingIndex,
    };
    for (final index in kUserDataImportableAiOrdinarySlots) {
      if (!covers(index)) continue;
      if (keepAiConnection && connectionSlots.contains(index)) continue;
      if (keepOcr && index == aiOcrConfigSettingIndex) continue;
      final raw = mapped[index];
      if ((index == aiToolRunFoldSettingIndex ||
              index == aiCapabilityJsSourceSettingIndex) &&
          raw.isEmpty) {
        continue;
      }
      final String? normalized = index == aiJsSourceKeysSettingIndex
          ? normalizeAiImportedJsSourceKeysJson(raw)
          : normalizeAiImportedSettingValue(index, raw);
      if (normalized == null) {
        warnings.add('AI 设置槽 $index 的包内值无法安全解析，保留本机值');
        continue;
      }
      patch[index] = normalized;
    }

    // ── AI 提示词标签族（180/181/182/183）：受保护提交 ─────────────────────
    //
    // 180 模板 / 182 初始化 / 183 迁移版本是 `settingsProtectedTagSlots`，普通
    // patch 会被协调器直接拒绝；181 长期开关虽可走普通 patch，但它与模板是同一
    // 状态机，随族一起提交（`commitPromptTagPatch` 的族内四槽白名单明确接受它）。
    //
    // 整族只在「180 模板合法」时才恢复：坏模板 + 只写 182/183 会让本机初始化
    // 标记变成已完成而模板仍是旧值 → 标签列表被清空后不再补装。
    // 老包可能只覆盖 180/181/182 而不覆盖 183（旧 180 不存在）：此时只写覆盖到
    // 的槽，未覆盖的标记保持本机，初始化/补装逻辑按本机标记继续生效。
    final promptTagPatch = <int, String>{};
    if (covers(aiPromptTemplatesSettingIndex)) {
      final rawTemplate = mapped[aiPromptTemplatesSettingIndex];
      if (isImportableAiPromptTemplatesJson(rawTemplate)) {
        promptTagPatch[aiPromptTemplatesSettingIndex] = rawTemplate;
        for (final slot in <int>[
          aiPromptTagsLongTermSettingIndex,
          aiPromptTemplatesInitializedSettingIndex,
          settingsPromptDefaultsMigrationSlot,
        ]) {
          if (!covers(slot)) continue;
          promptTagPatch[slot] =
              normalizeAiImportedSettingValue(slot, mapped[slot])!;
        }
      } else {
        warnings.add('AI 提示词标签的包内模板 JSON 无法解析，标签族（模板 / 长期'
            '开关 / 初始化标记 / 迁移版本）保留本机值');
      }
    }

    // 57 / 101：操作队列通知 4 槽（227..230）与源仓库地址槽（231）中，只有
    // **长度包含该下标的包**的 covers 为 true（227 旧最终包 / ≤186 / 'a1' 包恒
    // false，旧分支的扩展槽没有旧索引来源），因此旧备份不会把这几个槽冲成默认
    // ——这是「旧备份不得把新设置冲成默认」的关键（57 计划 §9 风险 8）。
    // 231 虽然这里不处理（它不在导入白名单），但 covers 语义仍必须正确：
    // 将来若要放宽，判据不用再改。
    if (covers(operationQueueShowCountsSettingIndex)) {
      patch[operationQueueShowCountsSettingIndex] =
          normalizeOperationQueueShowCounts(
              mapped[operationQueueShowCountsSettingIndex]);
    }
    if (covers(operationQueueShowSingleTextSettingIndex)) {
      patch[operationQueueShowSingleTextSettingIndex] =
          normalizeOperationQueueShowSingleText(
              mapped[operationQueueShowSingleTextSettingIndex]);
    }
    if (covers(operationQueueCompletedRetentionSettingIndex)) {
      patch[operationQueueCompletedRetentionSettingIndex] =
          normalizeOperationQueueCompletedRetention(
              mapped[operationQueueCompletedRetentionSettingIndex]);
    }
    if (covers(operationQueueBottomOffsetSettingIndex)) {
      patch[operationQueueBottomOffsetSettingIndex] =
          normalizeOperationQueueBottomOffset(
              mapped[operationQueueBottomOffsetSettingIndex]);
    }

    // 受保护标签槽（180/182/183）与 181 都不出现于普通 patch —— 见常量注释。
    // 这里用协调器的 `settingsProtectedTagSlots`（受保护写权限的唯一真相），
    // 而不是已经只剩「保留本机」四槽的 kUserDataImportProtectedSettings。
    for (final index in settingsProtectedTagSlots) {
      if (patch.containsKey(index)) {
        throw StateError(
            '内部错误：受保护提示词标签槽 $index 不应进入普通导入 patch');
      }
    }
    if (patch.containsKey(aiPromptTagsLongTermSettingIndex)) {
      throw StateError(
          '内部错误：AI 长期开关 181 必须随标签族提交，不应进入普通导入 patch');
    }

    await _commitSettingsPatch(
      patch,
      reason: 'userDataImport',
      imported: mapped,
      importedRawLen: importedRawLen,
      isFinalNewLayout: isFinalNewLayout,
      targetMode: patch.containsKey(managedDataSourceModeSettingIndex)
          ? normalizeManagedDataSourceMode(
              patch[managedDataSourceModeSettingIndex])
          : null,
    );

    // 标签族提交放在普通设置提交之后：同一协调器队列串行，二者互不覆盖
    // （commitPromptTagPatch 以最新权威为基线只改族内四槽）。
    if (promptTagPatch.isNotEmpty) {
      await appdata.settingsCommit.commitPromptTagPatch(
        promptTagPatch,
        reason: 'userDataImport',
      );
    }

    // 覆盖项数按**原始包长度**计算（不能用 `mapped.length`）：22/13/90/91 都在
    // 前 95 项内，实际覆盖项数要先减去被保护跳过的前缀槽；高号项数则是 patch
    // 里除前缀外的部分 + 标签族实际提交的槽数。details 必须报"真正写下去"的
    // 项数，不能按补齐后的长度说。
    final protectedInPrefix = kUserDataImportProtectedSettings.keys
        .where((index) => index < take)
        .length;
    final coveredPrefix = take - protectedInPrefix;
    final coveredHigh = patch.length - coveredPrefix + promptTagPatch.length;
    final protectedKept = kUserDataImportProtectedSettings.keys.length;
    details.add('设置（覆盖前 $coveredPrefix 项与 $coveredHigh 个同版本高号项，'
        '保留本机 $protectedKept 个受保护槽及其余新增项；'
        '下载目录、原应用下载目录、本地漫画路径与强制登录保留本机值；'
        '包内 settings 原始长度 $importedRawLen，覆盖判据按原始长度 + 索引查表；'
        '4 个操作队列通知槽仅在长度包含它们的包覆盖，'
        '源仓库地址与自定源显示顺序保留本机）');
    final aiRestored = patch.keys
            .where((index) =>
                index >= showAiTabSettingIndex &&
                index <= aiJsSourceKeysSettingIndex)
            .length +
        promptTagPatch.length;
    if (omittedCredentials) {
      details.add('AI 设置：恢复 $aiRestored 项。备份已排除 AI 和 OCR 密钥，'
          '已有的本机凭据与连接配置保留，新设备需重新填写密钥。请妥善保管数据包');
    } else if (aiRestored > 0) {
      details.add('AI 设置：从包恢复 $aiRestored 项（Provider 配置/API Key、'
          'OCR 接口、能力开关、工具轮次/索引/思考/折叠、JS 自定源与提示词标签）；'
          'API Key 与 OCR apiKey 随数据包明文保存，请妥善保管数据包');
    } else {
      details.add('AI 设置：包内没有可导入的 AI 设置，保留本机值'
          '（含 API Key、OCR 接口与提示词标签）');
    }
  }

  /// 原项目对象格式 `appdata` 里的屏蔽词与收藏标签并入 `QueryCollections`。
  ///
  /// 只在**对象格式**包（原项目 PicaComic）里存在这两个字段；旧版 PicaKeep /
  /// 本应用导出的 `appdata` 是数组，没有这两项，本函数解析后直接返回。
  ///
  /// 写入走 `QueryCollections.importSnapshot` —— 它是这两个集合**唯一 owner 的
  /// 公开合并 API**：在一个串行任务里做集合合并 + 一次持久化，天然幂等；失败时
  /// 它会整体放弃（不留下半份状态），这里只记 warning，**不中断整个导入**。
  /// 不直接写 `appdata.blockingKeyword` / `appdata.favoriteTags`。
  static Future<void> _importOriginalProjectCollections(
    Map<String, Uint8List> entries,
    List<String> details,
    List<String> warnings,
  ) async {
    final raw = entries['appdata'] ?? entries['settings'];
    if (raw == null) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(raw));
    } catch (error) {
      // 同一份字节在 `_importSettings` 里已经会失败并终止导入；这里只作防御兜底。
      warnings.add('原项目屏蔽词/收藏标签未导入（appdata 解析失败）：$error');
      return;
    }
    if (decoded is! Map) return;

    final blocking = _validBlockingKeywords(decoded['blockingKeywords'], warnings);
    final favorites = _convertedFavoriteTags(decoded['favoriteTags'], warnings);
    if (blocking.isEmpty && favorites.isEmpty) return;

    final blockedBefore = appdata.blockingKeyword.length;
    final favoritesBefore = QueryCollections.favorites.length;
    try {
      await QueryCollections.importSnapshot(<String, Object>{
        'version': 2,
        // 值已逐项清洗成 List<String>；这里只借用"集合合并 + 一次写"的语义。
        'favoriteTags': favorites,
        'blockingKeyword': blocking,
      });
    } catch (error, stack) {
      LogManager.addLog(
        LogLevel.error,
        'UserDataTransfer',
        'import original project collections failed: $error\n$stack',
      );
      warnings.add('原项目屏蔽词与收藏标签合并失败（不影响其它导入）：$error');
      return;
    }

    // "本次新增"按集合差算，重复导入时是 0 —— 幂等行为在 details 里可见。
    final blockedAdded = appdata.blockingKeyword.length - blockedBefore;
    final favoritesAdded = QueryCollections.favorites.length - favoritesBefore;
    if (blocking.isNotEmpty) {
      details.add('屏蔽词 ${blocking.length} 条（原项目对象格式，已合并；'
          '本次新增 $blockedAdded 条）');
    }
    if (favorites.isNotEmpty) {
      details.add('收藏标签 ${favorites.length} 个（原项目对象格式，'
          '已按本应用来源键合并；本次新增 $favoritesAdded 个）');
    }
  }

  /// 清洗原项目 `blockingKeywords`：元素必须是字符串，空/空白项丢弃并记 warning。
  ///
  /// 原项目把**每个关键词单独存一项**（`PicaComic/lib/base.dart:150` 的
  /// `List<String> blockingKeyword`），不拆 `;`。因此这里不能沿用
  /// `QueryCollections.addBlocking` 的 `;` 拆分（那会把含分号的关键词拆散），
  /// 只按项清洗后交给集合合并去重。
  static List<String> _validBlockingKeywords(
    Object? raw,
    List<String> warnings,
  ) {
    if (raw == null) return const <String>[];
    if (raw is! List) {
      warnings.add('跳过 屏蔽词（原项目包的 blockingKeywords 不是数组）');
      return const <String>[];
    }
    final result = <String>{};
    var dropped = 0;
    for (final value in raw) {
      if (value is! String) {
        dropped++;
        continue;
      }
      final keyword = value.trim();
      if (keyword.isEmpty) {
        dropped++;
        continue;
      }
      result.add(keyword);
    }
    if (dropped > 0) {
      warnings.add('屏蔽词：跳过 $dropped 项（不是字符串或为空）');
    }
    return result.toList();
  }

  /// 清洗并转换原项目 `favoriteTags`；无法可靠转换的项丢弃并记 warning。
  ///
  /// 上游产生位置唯一：`PicaComic/lib/pages/comic_page.dart:1088-1100`
  /// （`var res = source.tlEN; ... res += ":$text"`），所以元素形如
  /// `<来源英文显示名>:<rawQuery>`，与"纯 tag"不同。本应用存
  /// `<canonical sourceKey>:<rawQuery>`（`query_collections.dart:239-241`），
  /// 两者只差来源前缀的写法；rawQuery 逐字保留 —— EHentai 的 `key:tag`、带引号
  /// 的空格查询本身就可能含冒号，因此只切**第一个**冒号。
  static List<String> _convertedFavoriteTags(
    Object? raw,
    List<String> warnings,
  ) {
    if (raw == null) return const <String>[];
    if (raw is! List) {
      warnings.add('跳过 收藏标签（原项目包的 favoriteTags 不是数组）');
      return const <String>[];
    }
    final result = <String>{};
    var dropped = 0;
    for (final value in raw) {
      final converted =
          value is String ? _convertOriginalProjectFavoriteTag(value) : null;
      if (converted == null) {
        dropped++;
        continue;
      }
      result.add(converted);
    }
    if (dropped > 0) {
      warnings.add('收藏标签：跳过 $dropped 项（缺少来源前缀 / 查询为空 / 不是字符串）');
    }
    return result.toList();
  }

  /// 原项目 favoriteTags 元素 → 本应用 `<canonical sourceKey>:<rawQuery>`。
  ///
  /// 来源显示名 → key 的映射取自上游自己的消费入口
  /// `PicaComic/lib/pages/pre_search_page.dart:713-721`（同一份 switch；其中
  /// 小写 `hitomi` 与 `HtComic` 是 `FavoriteQuery.canonicalSource` 未覆盖的写法）；
  /// 其余别名交给 `FavoriteQuery.canonicalSource`。未知前缀**保持原样**：上游对
  /// 未知前缀同样"当作已经是 key 直接用"（同处 `_ =>` 分支），本应用的收藏解析
  /// 也不校验来源是否存在，保留原值不会写坏数据。
  ///
  /// 无法可靠转换（没有冒号 / 来源为空 / 查询为空）返回 null。
  static String? _convertOriginalProjectFavoriteTag(String stored) {
    final value = stored.trim();
    final colon = value.indexOf(':');
    if (colon <= 0) return null;
    final rawQuery = value.substring(colon + 1);
    if (rawQuery.trim().isEmpty) return null;
    final displayedSource = value.substring(0, colon);
    final source = const <String, String>{
      'Picacg': 'picacg',
      'EHentai': 'ehentai',
      'JMComic': 'jm',
      'hitomi': 'hitomi',
      'HtComic': 'htmanga',
      'Nhentai': 'nhentai',
    }[displayedSource] ??
        FavoriteQuery.canonicalSource(displayedSource);
    return '$source:$rawQuery';
  }

  /// 提交设置 patch；[targetMode] 非空表示这次导入改变了数据源模式（settings[75]）。
  ///
  /// ## 顺序（§5.4.4 + 主会话 75 归属裁决）
  ///
  /// 1. 解析"目标 mode / 保留当前 override"—— 只**读** ambient，不改全局状态；
  /// 2. 用 F2 的两阶段根租约冻结结构写并 settle 相关 pending（忙时明确失败，
  ///    而不是先把 75 存下去、回头才发现旧根还有未完成操作）；
  /// 3. 租约的 `persistConfiguration` 里才 `await commitPatch(...)`，
  ///    真正把含 75 的 patch 落到 disk 权威；
  /// 4. F2 在租约内应用 runtime（切 mode/override、重开句柄），然后返回。
  ///
  /// 不改 mode 时直接 commitPatch，不走租约（不无谓冻结组结构）。
  ///
  /// ## 入参区分（18 计划 §6.3 步骤 2.4，M3）
  ///
  /// * [imported]：包内 settings 的**新布局取值视图**（233 项，只用于取值/重算）；
  /// * [importedRawLen]：包的**原始长度**，是「包内是否真有某项」的唯一判据依据；
  /// * [isFinalNewLayout]：包是否为 `233+'4'` 当前新布局（`'a1'` / 227 / 231 / 232
  ///   旧包必须传 false，否则新布局新增预留槽会被误判成「包内已有」）。
  ///
  /// **两者不得混用**：视图只取值，判覆盖一律用原始长度 + 索引查表。
  static Future<void> _commitSettingsPatch(
    Map<int, String> patch, {
    required String reason,
    required List<String> imported,
    required int importedRawLen,
    required bool isFinalNewLayout,
    String? targetMode,
  }) async {
    void normalize(List<String> merged) => _normalizeImportedHighSlots(
          merged,
          imported: imported,
          importedRawLen: importedRawLen,
          isFinalNewLayout: isFinalNewLayout,
        );

    if (targetMode == null) {
      await appdata.settingsCommit.commitPatch(
        patch,
        reason: reason,
        normalizeMerged: normalize,
      );
      return;
    }

    // override 必须传**真实当前值**：null 在 F2 的租约里表示"清除 override"，
    // 与"我不想改它"不是一回事。猜成 null 会悄悄把用户的数据源清掉。
    //
    // `getManagedDataRootOverride()` 是 `local_data_source.dart` 的只读 getter；
    // 本文件不自造 reader 注入、不复制 ambient 状态。
    await LocalFavoriteGroupService.instance.requestManagedDataRootSwitch(
      nextMode: targetMode,
      nextOverridePath: getManagedDataRootOverride(),
      persistConfiguration: () => appdata.settingsCommit.commitPatch(
        patch,
        reason: reason,
        normalizeMerged: normalize,
      ),
    );
  }

  /// 合并后的**纯值归一化**：只重算派生槽，不碰文件、不 await、不持锁回调。
  ///
  /// ## 221（漫画源派生 JSON，旧 171）的口径
  ///
  /// 221 **从来不是**"包内 raw 值直接覆盖"的槽：`sourceConfig.encode()` 是把
  /// **派生结果**写回。派生输入有两路：
  /// - 包内真有该派生值（旧 `rawLen > 171`，即 `covers(221)`）时，走
  ///   `ComicSourceSettings.fromSettings(imported)`，即包内 221（旧 171）本身
  ///   可以参与解析 —— 这条**现代长包兼容分支必须保留**；
  /// - 包内没有该派生值（短包）则按缺失字段回落到 `previous`（本机既有配置）：
  ///   enabled（含 82 的四个旧源特殊处理）、defaultSearchSource（63）、三个
  ///   section 的 pageOrder/pageVisibility（67/68/77）、以及不足 95 时的
  ///   automaticCheckIn。
  ///
  /// ## 为什么「包内有没有」必须用**原始包长度**
  ///
  /// 这里收到的是 `imported` = 新布局取值视图（233 项），它的长度恒为 233。
  /// 旧实现直接比 `imported.length <= comicSourceSettingsIndex`（旧常量 171）——
  /// 那在"包内数组"语义下等价于"包内没有派生槽"；重排后常量变成新 221，再比
  /// 视图长度会恒假，短包保护全部失效。因此：
  /// * 分支入口与 `preferLegacy` 一律用
  ///   `!settingsPackageCoversNewSlot(comicSourceSettingsIndex, importedRawLen)`
  ///   （等价于 HEAD 的 `原始长度 <= 旧 171`）；
  /// * 内部短包阈值 `importedRawLen <= 82/63/67/68/77` 与
  ///   `importedRawLen < 95` **保持原阈值与原运算符**不变——它们描述的是包内
  ///   旧布局字段的边界，跟新布局常量无关，只把比较对象换成原始长度。
  ///
  /// 派生输入里对 221 的读取因此是安全的：`fromSettings` 只在 covers 成立时才
  /// 读 `imported[221]`，否则 `preferLegacy: true` 完全不读它。
  ///
  /// 关键差别在**基线**：原实现拿的是函数开头那次 `readAuthoritative`（早快照），
  /// 而现在这段跑在协调器队列内、`merged` 是**最新权威 + 本次 patch** 的结果。
  /// 所以这里用 `merged` 当 previous，才能保证并发提交的成功字段不被回滚
  /// —— 这正是"patch/normalize 在共同队列最新权威基础上保短包未授权字段"。
  ///
  /// 108/137/191（旧 172/173/174）只做值域归一化（它们的 raw 值已由 patch 带进来）。
  ///
  /// **受保护三槽（新布局 180/182/183，旧 132/137/180）在这里一字节都不动**；
  /// 协调器另外保证普通补丁拿不到这三槽的写权限。这里再断言一次，是为了防止
  /// 有人往 patch 里偷偷加。
  static void _normalizeImportedHighSlots(
    List<String> merged, {
    required List<String> imported,
    required int importedRawLen,
    required bool isFinalNewLayout,
  }) {
    void ensureLength(int index) {
      while (merged.length <= index) {
        merged.add('');
      }
    }

    // 覆盖判据：只认原始包长度 + 索引查表（M3）。`imported` 只用于取值。
    bool covers(int newIndex) => settingsPackageCoversNewSlot(
          newIndex,
          importedRawLen,
          isFinalNewLayout: isFinalNewLayout,
        );

    // previous = 合并后（= 最新权威 + 本次前缀 patch）的数组。
    final previousSourceConfig = ComicSourceSettings.fromSettings(merged);
    final coversComicSource = covers(comicSourceSettingsIndex);
    final sourceConfig = ComicSourceSettings.fromSettings(imported,
        preferLegacy: !coversComicSource);
    if (!coversComicSource) {
      // 短包对"它根本没有的字段"没有权威：一律保合并后的本机值。
      // 即使是完整旧包也不能重新启用后来才有的 custom/Pixiv/Komiic 源。
      // 阈值 82/63/67/68/77 与 95 是**旧布局字段边界**，保持原值原运算符；
      // 只把 `imported.length` 换成 `importedRawLen`（M3）。
      for (final entry in previousSourceConfig.enabled.entries) {
        if (importedRawLen <= 82 ||
            !{'picacg', 'ehentai', 'jm', 'nhentai'}.contains(entry.key)) {
          sourceConfig.enabled[entry.key] = entry.value;
        }
      }
      if (importedRawLen <= 63) {
        sourceConfig.defaultSearchSource =
            previousSourceConfig.defaultSearchSource;
      }
      for (final section
          in {'category': 67, 'favorites': 68, 'explore': 77}.entries) {
        if (importedRawLen <= section.value) {
          if (previousSourceConfig.pageOrder[section.key] != null) {
            sourceConfig.pageOrder[section.key] =
                List.of(previousSourceConfig.pageOrder[section.key]!);
          }
          sourceConfig.pageVisibility.addEntries(previousSourceConfig
              .pageVisibility.entries
              .where((entry) => entry.key.startsWith('${section.key}/')));
        }
      }
      if (importedRawLen < kPicacomicSettingsPrefixLength) {
        sourceConfig.automaticCheckIn
            .addAll(previousSourceConfig.automaticCheckIn);
      }
    }
    // R18 内置源可见性：本机已开 OR 导入已开 = 最终开。
    // 旧包不含该字段时 fromSettings 默认为 false，因此本机已开不会被旧包关掉。
    sourceConfig.r18SourcesVisible = previousSourceConfig.r18SourcesVisible ||
        sourceConfig.r18SourcesVisible;
    ensureLength(comicSourceSettingsIndex);
    merged[comicSourceSettingsIndex] = sourceConfig.encode();

    ensureLength(jmDownloadImageEncodingSettingIndex);
    merged[jmDownloadImageEncodingSettingIndex] =
        normalizeJmDownloadImageEncoding(
            merged[jmDownloadImageEncodingSettingIndex]);
    ensureLength(favoriteQueryDisplayOrderSettingIndex);
    merged[favoriteQueryDisplayOrderSettingIndex] =
        FavoriteQueryDisplayOrder.fromSettings(merged).value;
    ensureLength(aiChineseReasoningSettingIndex);
    merged[aiChineseReasoningSettingIndex] = normalizeAiChineseReasoningEnabled(
        merged[aiChineseReasoningSettingIndex]);
    // 57 / 101：操作队列通知 4 槽（227..230）做值域归一化。仅当包内真带这 4 项
    // 时 patch 才会写入包值；这里对 merged（最新权威 + 本次 patch）
    // 再归一化一次，保证任何脏值（手改包 / 旧默认空串）都落回合法档位。
    ensureLength(operationQueueShowCountsSettingIndex);
    merged[operationQueueShowCountsSettingIndex] =
        normalizeOperationQueueShowCounts(
            merged[operationQueueShowCountsSettingIndex]);
    ensureLength(operationQueueShowSingleTextSettingIndex);
    merged[operationQueueShowSingleTextSettingIndex] =
        normalizeOperationQueueShowSingleText(
            merged[operationQueueShowSingleTextSettingIndex]);
    ensureLength(operationQueueCompletedRetentionSettingIndex);
    merged[operationQueueCompletedRetentionSettingIndex] =
        normalizeOperationQueueCompletedRetention(
            merged[operationQueueCompletedRetentionSettingIndex]);
    ensureLength(operationQueueBottomOffsetSettingIndex);
    merged[operationQueueBottomOffsetSettingIndex] =
        normalizeOperationQueueBottomOffset(
            merged[operationQueueBottomOffsetSettingIndex]);
  }

  /// 共用 cookie 库分发到各源独立库。
  static Future<void> _importCookies(
    Map<String, Uint8List> entries,
    List<String> details,
  ) async {
    final raw = entries['cookies.db'];
    if (raw == null) {
      details.add('跳过 cookie（包里没有 cookies.db）');
      return;
    }
    // 目标位置见各源的 CookieJarSql 构造：EH / JM / Komiic 各自独立，
    // nhentai 走共用库。分发是安全的：loadForRequest 按域过滤。
    final targets = <String>[
      p.join(_comicSourceDir, 'eh_cookies.db'),
      p.join(_comicSourceDir, 'jm_cookies.db'),
      p.join(_comicSourceDir, 'komiic', 'cookies.db'),
      p.join(_dataPath, 'cookies.db'),
    ];
    for (final target in targets) {
      final out = File(target);
      await out.parent.create(recursive: true);
      await out.writeAsBytes(raw, flush: true);
    }
    details.add('cookie（分发到 ${targets.length} 个源库）');
  }

  /// 各源账号数据：按目标源的字段要求做适配后写入。
  static Future<void> _importComicSources(
    Map<String, Uint8List> entries,
    List<String> details,
  ) async {
    // 源文件名映射：包里的名字 -> 本应用的文件名。
    // Komiic 在原项目里是自定义 JS 源（`Komiic.data` 大写 K），
    // 本应用是内置源（`komiic`），文件名必须改。
    const rename = <String, String>{
      'comic_source/Komiic.data': 'comic_source/komiic.data',
    };

    var count = 0;
    for (final entry in entries.entries) {
      final name = entry.key;
      if (!name.startsWith('comic_source/')) continue;
      // 只处理账号数据；cookie 库已经在上一步分发过了。
      if (!name.endsWith('.data')) continue;

      final targetName = rename[name] ?? name;
      final targetPath = p.join(_dataPath, targetName);
      final sourceKey = p.basenameWithoutExtension(targetName);

      Map<String, dynamic> data;
      try {
        final decoded = jsonDecode(utf8.decode(entry.value));
        if (decoded is! Map) {
          details.add('跳过 $targetName（不是 JSON 对象）');
          continue;
        }
        data = decoded.map((k, v) => MapEntry(k.toString(), v));
      } catch (e) {
        details.add('跳过 $targetName（解析失败）');
        continue;
      }

      data = _adaptSourceData(sourceKey, data);
      final out = File(targetPath);
      await out.parent.create(recursive: true);
      await out.writeAsString(jsonEncode(data), flush: true);
      count++;
    }
    details.add('账号数据（$count 个源）');
  }

  /// 按目标源的字段约定补齐 / 改名。
  ///
  /// 不做这步的后果是"数据明明搬过来了，界面却显示未登录" ——
  /// 因为 `ComicSource.isLoggedIn` 只看 `token` 是否非空。
  static Map<String, dynamic> _adaptSourceData(
    String sourceKey,
    Map<String, dynamic> data,
  ) {
    switch (sourceKey) {
      case 'jm':
        // 原项目：{account, name, id} → 本应用：{account, name, uid, token}
        final result = Map<String, dynamic>.of(data);
        if (!result.containsKey('uid') && result.containsKey('id')) {
          result['uid'] = result['id'];
        }
        result['token'] = 'logged_in';
        return result;
      case 'nhentai':
        // 原数据常常只有 {account:"ok"}；token 判登录、name 供显示。
        final result = Map<String, dynamic>.of(data);
        result['token'] = 'logged_in';
        final name = result['name']?.toString() ?? '';
        if (name.isEmpty) {
          // 'Nhentai' 是该源登录流程写入的固定占位（见 nhentai.dart 注释），
          // 不是真实用户名。
          result['name'] = 'Nhentai';
        }
        return result;
      default:
        return data;
    }
  }

  /// 数据库类数据（历史 / 本地收藏）：在目标库的**单个事务**里合并。
  ///
  /// 合并而不是替换：这两份数据里"多"比"少"好。用 `INSERT OR REPLACE` 让
  /// 同名主键以导入包为准，其余保留，最坏只是留下重复记录。
  ///
  /// [snapshotPath] 是 durable import 事先落盘的那份**不可变输入副本**；给了它
  /// 就只读那份（包内字节与之一致），否则用包内字节当输入。
  ///
  /// 临时输入的清理失败**不撤销**已经落地的业务结果：helper 用
  /// [SqliteInputCleanupException.committed] 区分"已发布/已提交、只剩收尾"与
  /// "本次没有业务效果"。前者按成功处理（写 [warnings]，由调用方保留重试入口），
  /// 后者照常失败，不做"清理失败就假装成功"。
  static Future<void> _importDatabase(
    Map<String, Uint8List> entries,
    String fileName,
    List<String> details, {
    String? snapshotPath,
    List<String>? warnings,
  }) async {
    final raw = entries[fileName];
    if (raw == null) {
      details.add('跳过 $fileName（包里没有）');
      return;
    }
    final target = File(p.join(_dataPath, fileName));
    if (!await target.exists() || await target.length() == 0) {
      // 目标为空：仍要证明包内字节是可打开的 SQLite 库，再原子替换到位。
      // 直接 writeAsBytes 会把损坏包伪装成"导入成功"。
      try {
        await writeVerifiedSqliteDatabase(
          destinationPath: target.path,
          bytes: raw,
          debugIoHook: debugSqliteIoHook,
        );
      } on SqliteInputCleanupException catch (error) {
        if (!error.committed) rethrow;
        warnings?.add('$fileName 已写入，临时输入清理待重试'
            '（${error.path}）：${error.message}');
      }
      details.add('$fileName（目标为空，直接写入）');
      return;
    }
    final bool merged;
    try {
      merged = snapshotPath != null
          ? await mergeSqliteDatabase(
              targetPath: target.path,
              sourcePath: snapshotPath,
            )
          : await mergeSqliteDatabases(
              targetPath: target.path,
              sourceBytes: raw,
              debugIoHook: debugSqliteIoHook,
            );
    } on SqliteInputCleanupException catch (error) {
      if (!error.committed) rethrow;
      // 合并已 COMMIT：业务结果确定，清理失败只留待重试，不改判导入失败。
      // 下次导入的预检会按 owner sidecar 回收它，即使包内容已经不同。
      warnings?.add('$fileName 已合并，临时输入清理待重试'
          '（${error.path}）：${error.message}');
      details.add('$fileName（已合并）');
      return;
    }
    details.add(merged ? '$fileName（已合并）' : '$fileName（目标为空，已写入）');
  }

  // ── zip ──────────────────────────────────────────────────────────────────

  /// 整包压缩。纯 Dart 编码放到后台 isolate，避免大库把界面卡住。
  static Future<Uint8List> _encodeArchive(Map<String, Uint8List> files) {
    return Isolate.run(() {
      final archive = Archive();
      for (final entry in files.entries) {
        archive
            .addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
      }
      return Uint8List.fromList(ZipEncoder().encode(archive));
    });
  }

  /// 整包解压。同样放到后台 isolate。
  static Future<Map<String, Uint8List>> _decodeArchive(Uint8List bytes) {
    return Isolate.run(() {
      final archive = ZipDecoder().decodeBytes(bytes);
      final entries = <String, Uint8List>{};
      for (final item in archive) {
        if (!item.isFile) continue;
        final name = item.name.replaceAll('\\', '/');
        entries[name] = Uint8List.fromList(item.content as List<int>);
      }
      return entries;
    });
  }

  static String _kb(int bytes) =>
      bytes < 1024 ? '$bytes B' : '${(bytes / 1024).toStringAsFixed(1)} KB';
}
