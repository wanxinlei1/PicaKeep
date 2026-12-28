import 'package:picakeep/foundation/pixiv_library.dart';
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart' show ScaffoldMessenger, SnackBar, Text;
import 'package:picakeep/foundation/query_collections.dart';
import 'dart:io';

import 'foundation/archive/archive_memory_cache.dart';
import 'foundation/archive/archive_password_store.dart';
import 'foundation/ai/ai_prompt_tags.dart';
import 'foundation/ai/ai_settings.dart';
import 'foundation/app.dart';
import 'foundation/comic_source_settings.dart';
import 'foundation/cover_motion_settings.dart';
import 'foundation/jm_download_image_encoding.dart';
import 'foundation/jm_recombine_memory.dart';
import 'foundation/jm_recombine_schedule.dart';
import 'foundation/favorite_query_display.dart';
import 'foundation/app_runtime_mode.dart';
import 'foundation/illust_card_info_config.dart';
import 'foundation/local_data_source.dart';
import 'foundation/local_library_illust_view.dart';
import 'foundation/local_library_settings.dart';
import 'foundation/log.dart';
import 'foundation/explore/explore_cache_policy.dart';
import 'foundation/explore/explore_selection_state.dart';
import 'foundation/pixiv_download_naming.dart';
import 'foundation/pixiv_bookmark_feedback_settings.dart';
import 'foundation/pixiv_detail_feed_settings.dart';
import 'foundation/reader_background.dart';
import 'foundation/reader_image_quality.dart';
import 'foundation/history.dart';
import 'foundation/history_open_mode.dart';
import 'foundation/pixiv_library_merge_history_barrier.dart';
import 'foundation/image_loader/jm_image_recombine.dart';
import 'foundation/local_favorite_group_service.dart';
import 'foundation/operation_queue_notification_settings.dart';
import 'foundation/settings_commit_coordinator.dart';
import 'foundation/settings_layout_map.dart';
import 'foundation/settings_layout_migration.dart';
// JM API 域名清单默认值：与 `JmNetwork._domains` fallback 共用同一常量，
// 避免两处各写一份再次漂移（30 计划 P0-1）。该常量是纯字符串 const，
// 不会把网络栈依赖带进启动期。
import 'network/jm_network/jm_headers.dart';
import 'tools/io_tools.dart' as io_tools;
import 'package:shared_preferences/shared_preferences.dart';

import 'foundation/def.dart';
import 'foundation/download.dart';
export 'foundation/def.dart';

String get pathSep => Platform.pathSeparator;

var downloadManager = DownloadManager();

class Appdata {
  List<String> searchHistory = [];
  Set<String> favoriteTags = {};
  Map<String, FavoriteQueryMetadata> favoriteQueryMetadata = {};

  /// 本地标签点击后填入搜索框的内容：`'zh'` = 中文译文（默认），`'raw'` = 英文原文。
  ///
  /// **不放进 `settings` 数组**：settings 是版本化布局（`kSettingsSlotCount = 233`），
  /// 在尾部随意追加槽位会改变 live 长度、触发 `settings_layout_migration` 的永久
  /// 阻断（`liveSettings.length != kSettingsSlotCount`），并让导出/导入的布局判读
  /// 失效。新增正式槽必须走一次布局版本变更（108 计划：232 → 233、版本章 `'4'`、
  /// 扩展段 227..232 在 `settings_layout_map.dart` 登记），并同批更新本文件默认
  /// 数组与三处归一化。这里沿用 [searchHistory] / [favoriteTags] 的「独立 prefs
  /// 字段」模式。
  String localTagClickMode = 'zh';

  /// 本地搜索智能匹配（英文别名拆分）：默认关。
  ///
  /// 开启后 `tagAliasesForTag` 的结果会额外补上「每个别名的首词」（如 `mari iochi`
  /// → `mari`），让中文查询也能命中标题只有英文短名的作品；代价是结果变宽。
  bool localSearchSmartMatch = false;

  /// Pixiv 专属阅读模式（`'1'..'6'`，默认 `'1'`）。
  ///
  /// **与公共 `settings[9]` 完全隔离**：改这里不写 `settings[9]`，改公共也不
  /// 影响本值（2026-12-06 用户口径「Pixiv 独立、不与其他源互通」）。沿用
  /// [localTagClickMode] 的「独立 prefs 字段」模式，存 SharedPreferences 独立键
  /// `pixiv_reader_page_mode`，不占 settings 槽、不触发布局迁移、不随
  /// `.picadata` 导出。默认 `'1'` 保持存量 Pixiv 单页体验；无 key 的旧用户读取
  /// 回落 `'1'`，无需迁移脚本。
  String pixivReaderPageMode = '1';

  var history = HistoryManager();

  List<String> settings = [
    "1", //0
    "dd", //1
    "1", //2
    "0", //3
    "1", //4
    "1", //5
    "1", //6
    "1", //7
    "", //8 代理地址 host:port，空=不使用手动代理（自动跟随系统代理）
    "1", //9
    "0", //10
    "0", //11
    "0", //12
    "0", //13
    "1", //14
    "1", //15
    "0", //16
    "0", //17
    "0", //18
    "0", //19
    "0", //20
    "111111", //21
    "", //22
    "0", //23
    "1111111111", //24
    "0", //25
    "00", //26
    "0", //27
    "2", //28
    "0", //29
    "1", //30
    "https://www.wnacg.com", //31
    "0", //32
    "5", //33
    "1000", //34
    "500", //35
    "1", //36
    "0", //37
    "0", //38
    "0", //39
    "25", //40
    "0", //41
    "0", //42
    "1", //43
    "0,1.0", //44
    "", //45
    "0", //46
    "0", //47
    "https://nhentai.net", //48
    "1", //49
    "", //50
    "", //51
    "0", //52
    "0", //53
    "0", //54
    "1", //55
    "https://18comic.vip", //56
    "1", //57
    "0", //58
    "012345678", //59
    "0", //60
    "0", //61
    "10000", //62
    "0", //63
    "0", //64
    "0", //65
    "0", //66
    "picacg,ehentai,jm,htmanga,nhentai", //67
    "picacg,ehentai,jm,htmanga,nhentai", //68
    "0", //69
    "0", //70
    "1", // 71
    "1", //72
    "0", //73
    "1.0", //74
    "0", //75
    "0", //76
    "picacg,Eh主页,Eh热门,禁漫主页,禁漫最新,hitomi,绅士漫画,nhentai", //77
    "0", //78
    "6", //79
    "1", //80
    "2", //81 readerBackground: 0=白(旧值)/1=黑(旧值)/2=跟随深色(默认)/3=主题色/4=自定义[#RRGGBB]
    "111111", //82
    "1", //83
    "0", //84
    kDefaultJmApiDomains, //85 JM API 域名清单（逗号分隔，默认值单一来源见 jm_headers.dart；索引冻结，勿动顺序）
    "https://cdn-msp.jmapiproxy3.cc", //86
    "gold-usergeneratedcontent.net", //87
    "0", //88
    "2.0.11", //89
    "", //90 原应用下载目录
    "[]", //91 本地漫画路径列表
    "0", //92 本地图集图片排序
    "time_desc", //93 本地图集列表排序
    "1", //94 本地图集页仅显示图集
    '0', //95 本地详情页相关推荐模式（原 95）
    '0', //96 无文件也按下载数据库显示（原 96）
    '0', //97 安卓 Root 浏览模式（原 101）
    '0', //98 安卓 Shizuku 浏览模式（原 102）
    'local', //99 已下载页来源视图（原 103）
    'local', //100 资源库页来源视图（原 104）
    'trash', //101 删除行为（trash/permanent；原 105）
    '{}', //102 图集合集外壳目录识别 JSON（原 118）
    '0', //103 originalDirUsageMode 原应用下载目录使用方式：0=直接使用（原地读取，默认，不占额外空间）；1=复制到本应用下载目录后再使用（摆脱对原目录与权限的依赖，但占用双倍空间）（原 151）
    '', //104 预留：本地库与浏览段（阶段二预留，owner 见 057 登记表）
    '', //105 预留：本地库与浏览段（阶段二预留，owner 见 057 登记表）
    '', //106 预留：本地库与浏览段（阶段二预留，owner 见 057 登记表）
    '', //107 预留：本地库与浏览段（阶段二预留，owner 见 057 登记表）
    'jpeg-original100', //108 JM 下载图片编码；默认 = 原项目 JPEG q100，任务快照此值（原 172）
    '', //109 预留：下载与迁移段（原 177 空占位转正：048「下载后自动刷新」书面预留；阶段二预留，owner 见 057 登记表）
    '', //110 预留：下载与迁移段（阶段二预留，owner 见 057 登记表）
    '', //111 预留：下载与迁移段（阶段二预留，owner 见 057 登记表）
    '[]', //112 压缩包默认密码列表 JSON（原 108）
    '1', //113 压缩包自动解密开关（原 109）
    '32', //114 压缩包阅读缓存上限 MB（原 110）
    '0', //115 压缩包章节使用序号（原 111）
    '', //116 预留：压缩包段（阶段二预留，owner 见 057 登记表）
    '', //117 预留：压缩包段（阶段二预留，owner 见 057 登记表）
    'album', //118 illustLibraryView 图集页当前视图：album=图集（默认）/illust=Pixiv 插画瀑布流；与三档来源（settings[localLibraryViewSettingIndex]）正交，见 foundation/local_library_illust_view.dart（原 155）
    '2', //119 illustWaterfallColumns 插画瀑布流列数（2 或 3）；默认 2 列（原 156）
    'right', //120 illustViewSwitcherPosition 视图切换悬浮按钮位置：right（默认）/left（原 157）
    '{title}_{author}_{pages}_{size}', //121 illustCardInfo 插画卡片底部信息模板，支持 {title}/{author}/{pages}/{size}；默认四字段全选 + 下划线分隔，见 foundation/illust_card_info_config.dart（原 158）
    '0', //122 illustSearchMatchTags 插画搜索关键词是否同时匹配作品标签：0=只匹配标题/作者（默认）；1=标题/作者/标签任一命中，见 foundation/local_library_illust_view.dart（原 163）
    '', //123 预留：图集与插画段（阶段二预留，owner 见 057 登记表）
    '', //124 预留：图集与插画段（阶段二预留，owner 见 057 登记表）
    '6', //125 阅读时远程图片并发上限（原 114）
    '8', //126 浏览时远程图片并发上限（原 115）
    '980', //127 阅读最大显示宽度 px（原 116）
    '0', //128 readerHighQualityComic 漫画阅读高清模式（legacy 输入）：1=按图片自身分辨率解码（原图）；0=按屏幕宽度降采样（默认，省内存），见 foundation/reader_image_quality.dart（原 159）
    '1', //129 readerHighQualityIllust 插画/图集阅读高清模式（legacy 输入）：1=原图（默认开）；0=降采样；与 128 分开是用户要求两类内容各自控制，默认方向相反（原 160）
    '', //130 readerImagePipelineSettings 阅读器图像管线策略（版本化派生槽，由 128/129 派生）（原 165）
    '128', //131 JM image recombine memory ceiling (MiB)，默认 128，见 foundation/jm_recombine_memory.dart（原 179）
    '{}', //132 jmRecombineSchedule JM 图片重组调度策略（模式/并发/内存预算，JSON）；缺省/脏值逐项回落 智能/3/768，见 foundation/jm_recombine_schedule.dart
    '', //133 预留：阅读器与图像段（阶段二预留，owner 见 057 登记表；132 已转正为 JM 重组调度策略）
    '', //134 预留：阅读器与图像段（阶段二预留，owner 见 057 登记表）
    'local', //135 收藏页来源视图（原 112）
    'local', //136 图片收藏页来源视图（原 113）
    'type-content-source', //137 收藏查询显示字段顺序（favorite query display field order；原 173）
    '0', //138 sourceOpenPrioritySettingIndex 本地收藏打开时的源优先度：0=内置源优先（默认）/1=JS 源优先，见 foundation/comic_source_settings.dart（2026-12-11 从预留转正）
    '', //139 预留：收藏与查询段（阶段二预留，owner 见 057 登记表）
    '0', //140 historyOpenMode 历史记录点击打开方式：0=详情页优先（默认）/1=直接阅读/2=每次询问，见 foundation/history_open_mode.dart（原 178）
    '', //141 预留：历史与记录段（阶段二预留，owner 见 057 登记表）
    '', //142 预留：历史与记录段（阶段二预留，owner 见 057 登记表）
    '0', //143 探索页缓存策略：0=off 1=session 2=persistent，见 foundation/explore/explore_cache_policy.dart（原 175）
    '', //144 预留：探索与搜索段（阶段二预留，owner 见 057 登记表）
    '', //145 预留：探索与搜索段（阶段二预留，owner 见 057 登记表）
    '', //146 pixivDownloadDir Pixiv 专属下载目录；空=跟随「本应用下载目录」（settings[22]）（原 152）
    kDefaultPixivDirNameTemplate, //147 pixivDirNameTemplate 默认模板：作者+标题+作品ID+页数、下划线分隔，见 foundation/pixiv_download_naming.dart（原 153）
    '0', //148 pixivMultiPageZip Pixiv 多图打包：1=多图打成一个 zip（仅存储不加密）；0=一个作品一个目录（默认），读取侧必须同时认两种形态，见 local_library_static.dart（原 154）
    'ask', //149 pixivTransferPolicy（原 161）
    'ask', //150 pixivFolderDeletePolicy（原 162）
    '{}', //151 exploreSelectionState Pixiv 探索页分区/入口/榜单范围选择状态 JSON（原 164）
    '0', //152 pixivBookmarkQueueCounts 显示收藏队列数量（默认关闭；原 166）
    '5', //153 pixivAuthorPreviewCount 详情作者横排作品数（1..30；原 168）
    '5', //154 pixivRelatedBatchSize 相关推荐自定义每轮数量（1..18），Pixiv 模式保留此值（原 169）
    pixivRelatedModePixiv, //155 pixivRelatedMode 默认由 Pixiv 返回，custom 使用 154（原 170）
    '', //156 预留：Pixiv 段（阶段二预留，owner 见 057 登记表）
    '', //157 预留：Pixiv 段（阶段二预留，owner 见 057 登记表）
    '', //158 预留：Pixiv 段（阶段二预留，owner 见 057 登记表）
    '', //159 预留：Pixiv 段（阶段二预留，owner 见 057 登记表）
    '0', //160 showAiTab（原 120）
    '0', //161 aiCapabilitySearchOnline AI 能力：在线搜索（原 121）
    '0', //162 aiCapabilityDownloadComic AI 能力：下载漫画（原 122）
    '0', //163 aiCapabilitySearchLocal AI 能力：本地搜索（原 123）
    '0', //164 aiCapabilityQueryLocalLibrary AI 能力：查询本地库（原 124）
    '0', //165 aiCapabilityResolveLocalItems AI 能力：解析本地条目（原 125）
    '0', //166 aiCapabilityGetDownloadStatus AI 能力：获取下载状态（原 126）
    '0', //167 aiCapabilityQueryRemoteLibrary AI 能力：查询远程库（原 133）
    '0', //168 aiCapabilityDisplayResultList AI 能力：展示结果列表（原 134）
    '0', //169 aiCapabilityManageFavorites AI 能力：管理收藏（原 135）
    '0', //170 aiCapabilityGetComicDetail AI 能力：获取漫画详情（原 139）
    '0', //171 aiCapabilitySearchByImage AI 能力：以图搜源（原 145）
    '0', //172 aiCapabilityReadAppLogs AI 能力：读取应用日志（默认关闭；049 号计划；原 176）
    '', //173 aiProviderTemplate AI 服务商模板（原 127）
    '', //174 aiBaseUrl AI Base URL（原 128）
    '', //175 aiApiKey AI API Key（原 129）
    '', //176 aiModelId AI Model ID（原 130）
    '{}', //177 aiModelParams AI 模型参数 JSON（原 131）
    '0', //178 aiModelSupportsVision 当前模型支持图片识别（视觉；原 143）
    '{}', //179 aiOcrConfig OCR 接口配置 JSON（原 144）
    '[]', //180 aiPromptTemplates AI 提示词模板（受保护槽；原 132）
    '0', //181 aiPromptTagsLongTerm AI 长期提示词标签开关（族内普通槽；原 136）
    '0', //182 aiPromptTemplatesInitialized AI 提示词模板一次性初始化标记（受保护槽；原 137）
    '0', //183 AI 默认提示词标签迁移版本：0=未处理，1=本机已完成「解id」等内置项补装，见 foundation/ai/ai_prompt_tags.dart（受保护槽；原 180）
    '5', //184 aiMaxToolRounds AI 最大工具轮数（原 138）
    '1', //185 aiIndexUserOnly AI 消息索引仅显示用户对话（原 141）
    '6', //186 aiIndexBarMaxTicks AI 迷你索引条刻度上限，'0'=不限制（原 142）
    '1', //187 aiThinkingEnabled 开启 AI 思考（关=请求带 thinking:disabled；原 146）
    '1', //188 aiShowReasoning 会话中显示思考过程（纯 UI，不影响接收与存档；原 147）
    '0', //189 aiPersistentCardDismissed AI 长期状态卡片已了解（1=永久隐藏；原 148）
    '0', //190 aiAutoDownloadEnabled AI 自动下载（0=关闭=工具不暴露给 AI；1=允许 AI 自行入队；原 149）
    '0', //191 请求中文 AI 思考（request Chinese AI reasoning；独立于 thinking/display；原 174）
    '1', //192 aiToolRunFold AI 工具与思考折叠显示（1=折叠成一条；0=逐条显示；空串视同开，见 foundation/ai/ai_settings.dart，112 计划 2026-12-14 从预留转正）
    '0', //193 aiCapabilityJsSource AI 能力：使用 JS 自定源（0=关 默认/1=开），见 foundation/ai/ai_settings.dart（127 计划 2026-12-27 从 AI 段预留转正）
    '[]', //194 aiJsSourceKeys 给 AI 使用的 JS 源 sourceKey JSON 数组（如 ["custom_js_wnacg"]），见 foundation/ai/ai_js_sources.dart（127 计划 2026-12-27 从 AI 段预留转正）
    '', //195 预留：AI 段（阶段二预留，owner 见 057 登记表）
    '', //196 预留：AI 段（阶段二预留，owner 见 057 登记表）
    '', //197 预留：AI 段（阶段二预留，owner 见 057 登记表）
    '', //198 预留：AI 段（阶段二预留，owner 见 057 登记表）
    '', //199 预留：AI 段（阶段二预留，owner 见 057 登记表）
    '1', //200 coverMotionEnabled 封面显示动效总开关（0/1；原 181）
    '{}', //201 coverMotionList 列表卡片动效 JSON，空/损坏时读默认（原 182）
    '{}', //202 coverMotionWaterfall 瀑布流卡片动效 JSON，空/损坏时读默认（原 183）
    '25', //203 segmentedSpringFeel 分段控件弹簧手感（0–100，默认 25；原 184）
    '', //204 预留：封面动效段（阶段二预留，owner 见 057 登记表）
    '', //205 预留：封面动效段（阶段二预留，owner 见 057 登记表）
    '', //206 预留：封面动效段（阶段二预留，owner 见 057 登记表）
    '2', //207 App 字号（0 跟随系统/1 小/2 标准/3 大/4 特大；原 119）
    '{}', //208 comicTileDisplayConfig 卡片信息显示配置 JSON，结构 {"local":{...},"online":{...},"search":{"<源key>":{...}}}，每个节点 {"tagRows":2,"showTags":true,"showId":true}（tagRows 0=不限行），读写见 foundation/comic_tile_display_config.dart（原 150）
    '', //209 预留：外观与卡片段（阶段二预留，owner 见 057 登记表）
    'client', //210 运行模式（client/server；原 97）
    '', //211 客户端服务端地址（原 98）
    'mdns', //212 局域网发现方式（mdns/…；原 99）
    '9527', //213 服务端后台端口（默认值应与 defaultServiceAdminPort 一致；原 100）
    '1', //214 mDNS 失败时自动网段扫描（原 117）
    '[]', //215 服务发现自定义端口 JSON（原 140）
    '', //216 预留：服务端与运行模式段（阶段二预留，owner 见 057 登记表）
    '', //217 预留：服务端与运行模式段（阶段二预留，owner 见 057 登记表）
    '', //218 预留：服务端与运行模式段（阶段二预留，owner 见 057 登记表）
    '["service_info","local_files","app_capabilities","trash"]', //219 外显工具顺序 JSON（原 106）
    '["service_info","local_files","app_capabilities","trash"]', //220 外显工具显示 JSON（原 107）
    '', //221 versioned comic source management 版本化漫画源管理 JSON（派生槽；原 171）
    '', //222 kUpdateChannelSettingIndex 更新下载渠道（'stable'=正式 / 'beta'=测试；空串/脏值回落正式，见 foundation/update_channel.dart）（原 167 空占位，2026-12-09 按实际占用转正；默认仍空串）
    '', //223 kSettingsGuideCompletionSlot 引导完成标记（18 计划 §6.5 约定落点，owner=引导实现计划；迁移时把 186 盘的 raw[185] 搬到这里，见 foundation/onboarding_settings.dart）（2026-12-09 按实际占用转正）
    '', //224 confirmPreference 漫画源管理「停用源/删源」的「不再提示」勾选（稳定 ASCII 键名，逗号分隔）；空串=全部照常提示，见 pages/settings/comic_sources_settings.dart（原「其他/系统」段预留，2026-12-09 按实际占用转正）
    '', //225 预留：其他/系统段（阶段二预留，owner 见 057 登记表）
    '', //226 layoutVersion：空=未盖章；仅布局迁移模块可写；'a1'=阶段一过渡布局，'1'=旧 227 最终布局（必须升级），'2'=57 计划 231 布局（必须升级），'3'=101 计划 232 布局（必须升级），'4'=当前 233 布局
    '0', //227 operationQueueShowCounts 操作队列通知：计数行显示（默认关）
    '0', //228 operationQueueShowSingleText 操作队列通知：单条文案显示（默认关）
    '2000', //229 operationQueueCompletedRetentionMs 操作队列通知：完成停留毫秒（默认 2000）
    '0', //230 operationQueueBottomOffsetDp 操作队列通知：位置额外偏移 dp（默认 0）
    '', //231 kSourceRepositoryUrlSettingIndex 源仓库地址（漫画源页「漫画源列表」/「检查更新」用的 index.json）；空串=venera 官方仓库，见 foundation/source_repository.dart（101 计划：布局 231→232、版本章 '2'→'3'）
    '[]', //232 kCustomSourceOrderSettingIndex 自定源显示顺序（JS 源内部 key 的 JSON 数组，如 ["wnacg","jm"]）；空数组=按安装顺序，见 foundation/custom_source_order.dart（108 计划：布局 232→233、版本章 '3'→'4'）
  ];

  /// 当前设置数组的默认值（长度即“本版本完整数组”的长度）。
  ///
  /// 缓存一份，避免每处补齐/比对都新建一个 [Appdata]（那会连带建历史库管理器）。
  static List<String> get defaultSettingsValues =>
      _cachedDefaultSettings ??= Appdata().settings;
  static List<String>? _cachedDefaultSettings;

  /// 冷读恢复失败时保留原错误；AI 标签初始化必须先 await ensureSettingsReady。
  Object? settingsReadinessError;
  bool get settingsReady => settingsReadinessError == null;

  Future<void> ensureSettingsReady({
    SettingsCommitResetToken? resetToken,
  }) async {
    try {
      await settingsCommit.recoverPending(resetToken: resetToken);
      if (resetToken == null) settingsReadinessError = null;
    } catch (error) {
      settingsReadinessError = error;
      rethrow;
    }
  }

  /// 设置提交的唯一入口：disk 权威、prefs 镜像、按 settings 文件路径串行。
  ///
  /// 为什么挂在 `Appdata` 上：调用方（AI 标签控制器、来源偏好、导入导出）本来
  /// 就拿得到 `appdata`，不必再引入全局单例；而队列/待恢复状态本身挂在**规范化
  /// 文件路径**上（见 [SettingsCommitCoordinator]），所以重建 `Appdata` 也不会
  /// 产生第二个写者。
  ///
  /// `late final` + 字段初始化器：首次访问时才建，且此时 `App.dataPath` 可能尚未
  /// 就绪——协调器对此是容错的（降级为只写 prefs），不会在构造期抛异常。
  late final SettingsCommitCoordinator settingsCommit =
      SettingsCommitCoordinator(
    settingsPath: () => '${App.dataPath}/settings',
    readLiveSettings: () => settings,
    defaultsProvider: () => defaultSettingsValues,
  );

  List<String> implicitData = [
    "1;;",
    "0",
    "0",
    webUA,
  ];

  /// 写入 implicitData 到 SharedPreferences。
  ///
  /// 返回 Future：退出路径需要在关闭窗口前做有界等待，避免「不再提示」丢失；
  /// 其它 fire-and-forget 调用点用 `unawaited` 明确忽略。
  Future<void> writeImplicitData() async {
    var s = await SharedPreferences.getInstance();
    await s.setStringList("implicitData", implicitData);
  }

  void readImplicitData() async {
    var s = await SharedPreferences.getInstance();
    var data = s.getStringList("implicitData");
    if (data == null) {
      unawaited(writeImplicitData());
      return;
    }
    for (int i = 0; i < data.length && i < implicitData.length; i++) {
      implicitData[i] = data[i];
    }
  }

  List<String> blockingKeyword = [];

  List<String> firstUse = [
    "1",
    "1",
    "1",
    "0",
    "1",
  ];

  int getSearchMode() {
    var modes = ["dd", "da", "ld", "vd"];
    return modes.indexOf(settings[1]);
  }

  /// 切换搜索模式（settings[1]）。
  ///
  /// 06 S1：改走共享设置提交协调器——只提交槽 1 的 patch，与最新 disk 权威合并，
  /// 成功后由协调器发布 live。**不再**直接用整份内存数组覆盖 prefs，否则会回滚
  /// 别人刚提交成功、而本地快照还没看到的设置。
  ///
  /// 返回值可等待：调用方需要“落盘成功才提示成功”时 await 它；不需要时忽略即可
  /// （失败会以异常形式从返回的 Future 冒出来，而不是静默丢写）。
  Future<void> setSearchMode(int mode) {
    var modes = ["dd", "da", "ld", "vd"];
    if (mode < 0 || mode >= modes.length) {
      throw RangeError.range(mode, 0, modes.length - 1, 'mode');
    }
    return settingsCommit.commitPatch({1: modes[mode]}, reason: 'searchMode');
  }

  Future<void> readSettings(
    SharedPreferences s, {
    SettingsCommitResetToken? resetToken,
  }) async {
    // ── 设置布局迁移必须是第一行（18 计划 §6.7 / §6.1 步骤 1.3 第 7 条）────
    //
    // 为什么必须早于下面一切步骤：
    // * `_ensureCurrentSettingsLength()` 会把短盘补齐到 233 项，补齐后的盘面在
    //   结构上「看起来就是 233 项」，**原始长度**这个唯一可靠判据被永久掩盖；
    // * `ensureSettingsReady()` 会恢复 pending 并可能写盘；
    // * 下面的读盘 / 归一化 / `updateSettings` 会把归一化结果写回。
    // 判读只允许看磁盘原始文件（依据见 `settings_layout_migration.dart` 顶部），
    // 所以布局准备必须早于读盘、补齐、归一化与任何写回。
    //
    // 为什么必须采纳返回的 `settings`：返回值是迁移模块给出的 233 项最终数组，
    // 全新安装时它的 226 已盖当前章。live 若不采纳，首次「缺盘」写盘会退回到
    // live（226 = `''`）作为权威，落成「233 + 空章」——那正是下次启动会命中的
    // 阻断态（计划 §6.2 表第 7 行 / S6 / A2③）。这不是可选的优化，是把过渡章
    // 落到用户盘上的唯一路径。
    //
    // 为什么阻断时立即抛出、不继续读盘：阻断表示盘面布局无法证明（旧 / 新未知）。
    // 继续执行会按错误的槽位语义解释数据，还可能把补齐 / 归一化结果写回，制造
    // 不可恢复的混合布局。立即抛出把控制权交回 `readEssentialData` 的 catch，
    // 沿用既有「冷读失败」语义——宁可卡住也不猜（计划 §6.7 失败阻断）。
    //
    // 18 计划步骤 1.4（M5）：抛出前必须先把阻断态落到协调器的 `state.blocked`
    // （[SettingsCommitCoordinator.blockForLayoutMigration]）。只抛不落地的话，
    // 本进程后续任何不经过 `readSettings` 的写入口（`updateSettings` / 直接
    // `commitPatch` / 标签提交 / 导入）仍会按错误布局写盘；阻断态落地后这些入口
    // 全部由 `_throwIfBlocked` 自动拦截。
    final layoutPreparation = await prepareSettingsLayout(
      s,
      liveSettings: settings,
    );
    if (layoutPreparation.blocked) {
      LogManager.addLog(
        LogLevel.error,
        'Appdata.readSettings',
        '设置布局迁移阻断（${layoutPreparation.blockCode}）：'
            '${layoutPreparation.blockReason ?? '未提供原因'}；'
            '备份：${layoutPreparation.backupPath ?? '无'}。'
            '不读盘、不归一化、不改 live（计划 §6.2 补充规则 ⑥ / §6.7）',
      );
      final blockException = layoutPreparation.toCommitException();
      settingsCommit.blockForLayoutMigration(blockException);
      throw blockException;
    }
    settings = layoutPreparation.settings;
    // ── journal 布局升级（18 计划步骤 2.5 / M4）─────────────────────────────
    //
    // 为什么在这里：上一行已确认磁盘/内存的**设置数组**处于当前布局（判读完成，
    // 旧盘已按真映射重排并盖章）；而 pending journal 的槽位键还可能是重排前的
    // 旧家族索引（format=1）。升级必须早于 `ensureSettingsReady()`（它内部的
    // `recoverPending` 只接受新布局 format=2，读到 format=1 会永久阻断）以及下面
    // 的读盘 / 补齐，否则一次崩溃窗口就会让**每次启动**都恢复失败。
    //
    // 为什么无条件执行、不放进「本次刚迁移」分支：设置数组迁移与 journal 升级是
    // 两次独立写盘，「设置已迁移、journal 未转换」的窗口无法消除；若只在刚迁移
    // 时转换，下次启动会跳过设置迁移，也就永远不会转换 journal → 标签族长期不可
    // 用。协调器按 journal 当前格式判断：format=2 直接 no-op，可重复执行。
    //
    // 为什么失败时不立即中断冷读：失败会由协调器置**永久阻断**并抛出；这里沿用
    // 既有「pending 恢复失败」语义——冷读继续走到 readiness / 不写盘分支，不把一份
    // 损坏的 journal 升级成整个冷读不可恢复。所有写盘入口已被阻断门全覆盖。
    Object? journalUpgradeError;
    try {
      await settingsCommit.upgradeJournalToNewLayout();
    } catch (error) {
      journalUpgradeError = error;
      LogManager.addLog(
        LogLevel.error,
        'Appdata.readSettings',
        '设置提交记录布局升级失败（永久阻断，冷读保持不写盘）：$error',
      );
    }
    _ensureCurrentSettingsLength();
    Object? pendingRecoveryError = journalUpgradeError;
    if (journalUpgradeError == null) {
      try {
        await ensureSettingsReady(resetToken: resetToken);
      } catch (error) {
        pendingRecoveryError = error;
        AppStartupTrace.log('appdata.readSettings.pendingRecoveryFailed: $error');
      }
    } else {
      // journal 升级失败已把协调器置为永久阻断，`recoverPending` 会直接拒绝；
      // 这里同步置 readiness，保证依赖 `settingsReady` 的 AI 标签初始化被门控
      // （与「pending 恢复失败」同一门禁语义）。
      settingsReadinessError = journalUpgradeError;
      AppStartupTrace.log(
          'appdata.readSettings.journalUpgradeFailed: $journalUpgradeError');
    }
    var settingsFile = File("${App.dataPath}/settings");
    List<String> st;
    if (settingsFile.existsSync()) {
      var json = jsonDecode(await settingsFile.readAsString());
      if (json is List) {
        st = List.from(json);
      } else {
        st = [];
      }
    } else {
      st = s.getStringList("settings") ?? [];
    }
    final unknownPromptTagState =
        pendingRecoveryError != null && settingsCommit.protectedSlotsUnknown;
    if (pendingRecoveryError != null && !unknownPromptTagState) {
      // 合法 prepared/committed 记录的 phase 能证明应使用旧槽或新槽。
      st = settingsCommit.applyProvisionalProtectedSlots(st);
    }
    final hadMissingSettings = st.length < settings.length;
    for (int i = 0; i < st.length && i < settings.length; i++) {
      if (unknownPromptTagState && settingsPromptTagFamilySlots.contains(i)) {
        continue;
      }
      settings[i] = st[i].toString();
    }
    final loadedSettings = List<String>.from(settings);
    settings[readerImagePipelineSettingIndex] =
        normalizeReaderImagePipelineSettings(
      st.length > readerImagePipelineSettingIndex
          ? st[readerImagePipelineSettingIndex]
          : null,
      legacyComic: st.length > readerHighQualityComicSettingIndex
          ? st[readerHighQualityComicSettingIndex]
          : null,
      legacyIllust: st.length > readerHighQualityIllustSettingIndex
          ? st[readerHighQualityIllustSettingIndex]
          : null,
    );
    if (settings[26].length < 2) {
      settings[26] += "0";
    }
    settings[managedDataSourceModeSettingIndex] =
        normalizeManagedDataSourceMode(
            settings[managedDataSourceModeSettingIndex]);
    settings[originalDownloadDirSettingIndex] =
        settings[originalDownloadDirSettingIndex].trim();
    settings[localComicPathsSettingIndex] = encodeLocalComicPathList(
      decodeLocalComicPathList(settings[localComicPathsSettingIndex]),
    );
    settings[localLibraryCollectionShellSettingIndex] =
        encodeLocalCollectionShellPathMap(
      decodeLocalCollectionShellPathMap(
          settings[localLibraryCollectionShellSettingIndex]),
    );
    settings[localAlbumImageSortSettingIndex] =
        normalizeLocalAlbumImageSort(settings[localAlbumImageSortSettingIndex]);
    settings[localLibraryListSortSettingIndex] = normalizeLocalLibraryListSort(
        settings[localLibraryListSortSettingIndex]);
    if (settings[localLibraryAlbumOnlySettingIndex] != "0") {
      settings[localLibraryAlbumOnlySettingIndex] = "1";
    }
    settings[localDetailRecommendationSettingIndex] =
        normalizeLocalDetailRecommendationMode(
            settings[localDetailRecommendationSettingIndex]);
    settings[localLibraryShowAllDatabaseRecordsSettingIndex] =
        normalizeLocalLibraryShowAllDatabaseRecords(
            settings[localLibraryShowAllDatabaseRecordsSettingIndex]);
    settings[downloadedLibraryViewSettingIndex] =
        normalizeDownloadedLibraryView(
            settings[downloadedLibraryViewSettingIndex]);
    settings[localLibraryViewSettingIndex] =
        normalizeLocalLibraryView(settings[localLibraryViewSettingIndex]);
    settings[favoritesLibraryViewSettingIndex] =
        normalizeTwoWayLibraryView(settings[favoritesLibraryViewSettingIndex]);
    settings[imageFavoritesLibraryViewSettingIndex] =
        normalizeTwoWayLibraryView(
            settings[imageFavoritesLibraryViewSettingIndex]);
    settings[appRuntimeModeSettingIndex] =
        normalizeAppRuntimeMode(settings[appRuntimeModeSettingIndex]);
    settings[remoteServerAddressSettingIndex] =
        settings[remoteServerAddressSettingIndex].trim();
    settings[serviceDiscoveryModeSettingIndex] = normalizeServiceDiscoveryMode(
        settings[serviceDiscoveryModeSettingIndex]);
    settings[serviceDiscoveryMdnsFallbackSettingIndex] =
        normalizeServiceDiscoveryMdnsFallback(
            settings[serviceDiscoveryMdnsFallbackSettingIndex]);
    settings[serviceAdminPortSettingIndex] =
        normalizeServiceAdminPortValue(settings[serviceAdminPortSettingIndex]);
    settings[serviceScanCustomPortsSettingIndex] = encodeServiceScanCustomPorts(
      decodeServiceScanCustomPorts(
        settings[serviceScanCustomPortsSettingIndex],
      ),
    );
    settings[androidRootModeSettingIndex] =
        normalizeAndroidRootMode(settings[androidRootModeSettingIndex]);
    settings[androidShizukuModeSettingIndex] =
        normalizeAndroidShizukuMode(settings[androidShizukuModeSettingIndex]);
    settings[deleteBehaviorSettingIndex] =
        normalizeDeleteBehavior(settings[deleteBehaviorSettingIndex]);
    settings[externalToolOrderSettingIndex] = normalizeExternalToolOrderSetting(
        settings[externalToolOrderSettingIndex]);
    settings[externalToolVisibilitySettingIndex] =
        normalizeExternalToolVisibilitySetting(
            settings[externalToolVisibilitySettingIndex]);
    // Pixiv 多图打包开关（`settings[pixivMultiPageZipSettingIndex]`）：值不是 '1' 就落回 '0'（关）——
    // 产物形态是兼容性变更，默认保持现状最安全。
    settings[pixivMultiPageZipSettingIndex] =
        normalizePixivMultiPageZip(settings[pixivMultiPageZipSettingIndex]);
    // 图集页「图集 / 插画」视图维度（settings[155..157]）。
    // 全部走归一化：这三个值是**页面级 UI 状态**，脏值会让图集页落到
    // "不认识的视图"或"0 列瀑布流"这类难排查的状态。
    settings[illustLibraryViewSettingIndex] =
        normalizeIllustLibraryView(settings[illustLibraryViewSettingIndex]);
    settings[illustWaterfallColumnsSettingIndex] =
        normalizeIllustWaterfallColumnsSetting(
            settings[illustWaterfallColumnsSettingIndex]);
    settings[illustViewSwitcherPositionSettingIndex] =
        normalizeIllustViewSwitcherPosition(
            settings[illustViewSwitcherPositionSettingIndex]);
    // 插画卡片底部信息模板（settings[158]）：空白（含未设置）回落到默认
    // `{title}_{author}_{pages}_{size}` —— 四字段全选、下划线分隔。
    settings[illustCardInfoSettingIndex] =
        normalizeIllustCardInfoTemplate(settings[illustCardInfoSettingIndex]);
    // 阅读清晰度两套开关（settings[159..160]）。归一化方向**刻意相反**：
    // 漫画缺省即关（只认 '1'），插画/图集缺省即开（只认 '0'）——
    // 直接写 `== '1'` 会让未设置落到关，与"默认打开"矛盾。
    settings[readerHighQualityComicSettingIndex] =
        normalizeReaderHighQualityComic(
            settings[readerHighQualityComicSettingIndex]);
    settings[readerHighQualityIllustSettingIndex] =
        normalizeReaderHighQualityIllust(
            settings[readerHighQualityIllustSettingIndex]);
    settings[pixivTransferPolicyIndex] =
        normalizePixivTransferPolicy(settings[pixivTransferPolicyIndex]);
    settings[pixivFolderDeletePolicyIndex] = normalizePixivFolderDeletePolicy(
        settings[pixivFolderDeletePolicyIndex]);
    // 插画搜索是否同时匹配标签（settings[163]，19 号）：只认 '1'，其余回落 '0'。
    settings[illustSearchMatchTagsSettingIndex] =
        normalizeIllustSearchMatchTags(
            settings[illustSearchMatchTagsSettingIndex]);
    settings[exploreSelectionSettingIndex] =
        normalizeExploreSelectionJson(settings[exploreSelectionSettingIndex]);
    settings[pixivBookmarkQueueCountsSettingIndex] =
        normalizePixivBookmarkQueueCounts(
            st.elementAtOrNull(pixivBookmarkQueueCountsSettingIndex));
    settings[pixivAuthorPreviewCountSettingIndex] =
        normalizePixivAuthorPreviewCount(
                st.elementAtOrNull(pixivAuthorPreviewCountSettingIndex))
            .toString();
    settings[pixivRelatedBatchSizeSettingIndex] =
        normalizePixivRelatedBatchSize(
                st.elementAtOrNull(pixivRelatedBatchSizeSettingIndex))
            .toString();
    // Missing modes come from the incoming array, never a stale live value.
    // Legacy numeric values cannot reveal whether the old default was chosen.
    settings[pixivRelatedModeSettingIndex] = normalizePixivRelatedMode(
        st.elementAtOrNull(pixivRelatedModeSettingIndex));
    settings[comicSourceSettingsIndex] = normalizeComicSourceSettings(settings);
    settings[jmDownloadImageEncodingSettingIndex] =
        normalizeJmDownloadImageEncoding(
            settings[jmDownloadImageEncodingSettingIndex]);
    settings[favoriteQueryDisplayOrderSettingIndex] =
        FavoriteQueryDisplayOrder.fromValue(
                st.elementAtOrNull(favoriteQueryDisplayOrderSettingIndex))
            .value;
    settings[aiChineseReasoningSettingIndex] =
        normalizeAiChineseReasoningEnabled(
            st.elementAtOrNull(aiChineseReasoningSettingIndex));
    // 探索页缓存策略（settings[exploreCachePolicySettingIndex]）：三档 `'0'`/`'1'`/`'2'`，非法回落 `'0'`。
    // 与导入路径 `readDataFromJson` 共用同一个归一化函数 —— **两处都要接**。
    settings[exploreCachePolicySettingIndex] = normalizeExploreCachePolicy(
        st.elementAtOrNull(exploreCachePolicySettingIndex));
    // 049：读取应用日志开关（settings[aiCapabilityReadAppLogsSettingIndex]）同样走归一化，旧盘缺失/空串都落 `'0'`。
    settings[aiCapabilityReadAppLogsSettingIndex] =
        normalizeAiCapabilityReadAppLogs(
            st.elementAtOrNull(aiCapabilityReadAppLogsSettingIndex));
    // 052：历史点击打开方式（方案 A = settings[historyOpenModeSettingIndex]）三档归一化；与导入路径共用同一函数。
    settings[historyOpenModeSettingIndex] = normalizeHistoryOpenMode(
        st.elementAtOrNull(historyOpenModeSettingIndex));
    // 056：JM 图片重组内存上限（settings[jmRecombineMemorySettingIndex]）三档归一化；旧盘缺失/空串落 128。
    settings[jmRecombineMemorySettingIndex] = normalizeJmRecombineMemoryLimit(
        st.elementAtOrNull(jmRecombineMemorySettingIndex));
    // JM 重组调度策略（settings[jmRecombineScheduleSettingIndex]）：JSON 单槽、
    // 逐字段吸附；旧盘缺失/空串/坏 JSON 都落 智能/3/768。归一化必须在 live
    // 赋值处，否则脏值会带进调度器预算。
    //
    // 该槽是 2026-12-09 按实际占用从「阅读器与图像」段预留区转正的（当时是
    // 132..134 的第一格，见 `settings_layout_map.dart` 段表算术），默认 `'{}'`；
    // 剩下 133–134 仍为预留。
    //
    // 这里从 `st`（**磁盘原值**）读、写进 `settings`：`st` 是布局迁移后的
    // 233 项视图，`settings` 在赋值前是默认数组。所以在这条赋值**之前**，
    // `settings` 里还没有用户自己的策略，绝不能提前同步给调度器（见文件尾部
    // `_syncJmRecombineSchedule` 的调用位置）。
    settings[jmRecombineScheduleSettingIndex] =
        normalizeJmRecombineSchedulePolicy(
            st.elementAtOrNull(jmRecombineScheduleSettingIndex));
    settings[coverMotionEnabledSettingIndex] = normalizeCoverMotionEnabled(
        st.elementAtOrNull(coverMotionEnabledSettingIndex));
    settings[coverMotionListSettingIndex] = normalizeCoverMotionSlot(
        st.elementAtOrNull(coverMotionListSettingIndex));
    settings[coverMotionWaterfallSettingIndex] = normalizeCoverMotionSlot(
        st.elementAtOrNull(coverMotionWaterfallSettingIndex));
    settings[segmentedSpringFeelSettingIndex] = normalizeSegmentedSpringFeel(
        st.elementAtOrNull(segmentedSpringFeelSettingIndex));
    // 059：阅读器背景色（settings[81]）五档归一化。旧 0/1 原样保留不迁移，
    // 只有缺失/空/非法值才落 '2'（跟随深色）。
    settings[readerBackgroundSettingIndex] = normalizeReaderBackgroundSetting(
        st.elementAtOrNull(readerBackgroundSettingIndex));
    // 57：操作队列通知 4 槽（227..230，正式扩展槽）。全部走归一化：旧盘
    // （227 项 18 计划布局）在本迁移后这 4 槽取默认值，脏值/空串同样落默认。
    settings[operationQueueShowCountsSettingIndex] =
        normalizeOperationQueueShowCounts(
            st.elementAtOrNull(operationQueueShowCountsSettingIndex));
    settings[operationQueueShowSingleTextSettingIndex] =
        normalizeOperationQueueShowSingleText(
            st.elementAtOrNull(operationQueueShowSingleTextSettingIndex));
    settings[operationQueueCompletedRetentionSettingIndex] =
        normalizeOperationQueueCompletedRetention(
            st.elementAtOrNull(operationQueueCompletedRetentionSettingIndex));
    settings[operationQueueBottomOffsetSettingIndex] =
        normalizeOperationQueueBottomOffset(
            st.elementAtOrNull(operationQueueBottomOffsetSettingIndex));
    // 冷读：把 settings[75] 应用到 runtime 的受管根指针。
    //
    // 06 §5.4：这一步只允许“幂等初始化”，不能重开在飞上下文。冷读发生在任何
    // 收藏上下文打开之前（main → readEssentialData → readSettings），此刻
    // `LocalFavoriteGroupService` 还没 ready，所以这里不申请 root 租约、也不
    // 触碰任何已打开的句柄，只把指针设成盘上值；真正的换根一律走
    // `LocalFavoriteGroupService.requestManagedDataRootSwitch`（导入、设置页）。
    setManagedDataSourceMode(settings[managedDataSourceModeSettingIndex]);
    _syncArchiveRuntimeSettings();
    // JM 重组调度策略：**在 live 已被归一化填好之后**同步一次，让冷启动第一页
    // 就用上用户存的并发/预算。放在这里而不是归一化循环开头：那时 `settings`
    // 还是默认数组，会先把默认策略塞进调度器、再被真实值覆盖一次（两次建实例，
    // 且中间那段窗口里页面可能已开始重组）。
    JmRecombine.syncSchedulePolicyFromSettings();
    var settingsChanged = hadMissingSettings;
    for (var i = 0; i < settings.length; i++) {
      if (settings[i] != loadedSettings[i]) {
        settingsChanged = true;
        break;
      }
    }
    // 仅在恢复依据足够时登记归一化前快照；未知标签 journal 不能伪造已提交基线。
    if (!unknownPromptTagState) {
      settingsCommit.registerColdReadBaseline(
        loadedSettings,
        resetToken: resetToken,
      );
    }
    if (pendingRecoveryError != null) {
      LogManager.addLog(LogLevel.warning, 'Appdata.readSettings',
          '设置待恢复记录尚未完成，标签 readiness 未就绪：$pendingRecoveryError');
      return;
    }
    if (settingsChanged && resetToken == null) {
      await updateSettings();
    }
  }

  void _syncArchiveRuntimeSettings() {
    ArchivePasswordStore.instance.configureFromRawSettings(
      defaultPasswordsJson: settings[archiveDefaultPasswordsSettingIndex],
      autoUnlockEnabledValue: settings[archiveAutoUnlockEnabledSettingIndex],
      persist: (defaultPasswords, autoUnlockEnabled) async {
        settings[archiveDefaultPasswordsSettingIndex] =
            ArchivePasswordStore.encodeDefaultPasswords(defaultPasswords);
        settings[archiveAutoUnlockEnabledSettingIndex] =
            autoUnlockEnabled ? '1' : '0';
        await updateSettings(false);
      },
    );
    ArchiveMemoryCache.instance.setLimitMB(
      int.tryParse(settings[archiveReadingCacheLimitMbSettingIndex]) ?? 32,
    );
  }

  /// Both settings UIs merge the latest configuration, never a stale snapshot.
  Future<void> setReaderLargeImagePolicy(ReaderLargeImagePolicy policy) {
    _ensureCurrentSettingsLength();
    final config = ReaderImagePipelineSettings.tryParse(
          settings[readerImagePipelineSettingIndex],
        ) ??
        const ReaderImagePipelineSettings();
    settings[readerImagePipelineSettingIndex] =
        config.withLargeImagePolicy(policy).encode();
    return updateSettings();
  }

  Future<void> updateSettings([bool syncData = true]) =>
      _updateSettings(syncData);

  Future<void> _updateSettings(bool syncData) async {
    // ── 布局迁移永久阻断门（18 计划步骤 1.4 / M5）────────────────────────────
    //
    // 为什么必须在 `captureSnapshotDelta` 与 `_ensureCurrentSettingsLength`
    // **之前**：本方法会先把 live 补齐并归一化（改写多个槽）再提交。若等协调器
    // 在 `commitCapturedSnapshot` 内部才因 blocked 抛错，live 已经被补长 / 改写，
    // 调用方看到的是「设置已改动但保存失败」；而这些改动在布局阻断下永远不可能
    // 按正确语义落盘。更糟的是 `captureSnapshotDelta` 会把归一化差异记进 pending
    // delta，后续任何恢复路径都可能按错误布局写盘。
    //
    // 为什么必须在这里**同步置** `settingsReadinessError`：`updateSettings` 有大量
    // fire-and-forget 调用方，异常可能被吞掉；只抛错不置 readiness，`settingsReady`
    // 会继续为 true，依赖它做门控的 AI 标签等流程仍会启动。布局阻断是永久阻断
    // （`retryable == false`），所以先置错误再抛，保证 readiness 与阻断态一致。
    final blocked = settingsCommit.recoveryError;
    if (blocked != null && !blocked.retryable) {
      settingsReadinessError = blocked;
      throw blocked;
    }
    // 06 S1：**在第一次 await 之前**同步捕获“本次快照相对已发布基线的非保护槽
    // 变更”。捕获之后再入队：排队期间别的代码可能又改了 live，那部分属于下一次
    // 提交，不能算进这一次（否则会把“别人还没提交的新值”当成自己的写下去）。
    //
    // 受保护三槽（132/137/180）永远不进 delta：它们的写权限只属于标签提交协议。
    final delta = settingsCommit.captureSnapshotDelta();
    // Settings may still be an old, short array when a component writes before
    // normal startup/import. Capture missing legacy facts before appending the
    // new defaults, and preserve every value already present.
    final readerPolicy =
        settings.elementAtOrNull(readerImagePipelineSettingIndex);
    final legacyComic =
        settings.elementAtOrNull(readerHighQualityComicSettingIndex);
    final legacyIllust =
        settings.elementAtOrNull(readerHighQualityIllustSettingIndex);
    _ensureCurrentSettingsLength();
    settings[pixivBookmarkQueueCountsSettingIndex] =
        normalizePixivBookmarkQueueCounts(
            settings[pixivBookmarkQueueCountsSettingIndex]);
    settings[pixivAuthorPreviewCountSettingIndex] =
        normalizePixivAuthorPreviewCount(
                settings[pixivAuthorPreviewCountSettingIndex])
            .toString();
    settings[pixivRelatedBatchSizeSettingIndex] =
        normalizePixivRelatedBatchSize(
                settings[pixivRelatedBatchSizeSettingIndex])
            .toString();
    settings[pixivRelatedModeSettingIndex] =
        normalizePixivRelatedMode(settings[pixivRelatedModeSettingIndex]);
    settings[readerImagePipelineSettingIndex] =
        normalizeReaderImagePipelineSettings(
      readerPolicy,
      legacyComic: legacyComic,
      legacyIllust: legacyIllust,
    );
    settings[serviceScanCustomPortsSettingIndex] = encodeServiceScanCustomPorts(
      decodeServiceScanCustomPorts(
          settings[serviceScanCustomPortsSettingIndex]),
    );
    settings[comicSourceSettingsIndex] = normalizeComicSourceSettings(settings);
    settings[jmDownloadImageEncodingSettingIndex] =
        normalizeJmDownloadImageEncoding(
            settings[jmDownloadImageEncodingSettingIndex]);
    settings[favoriteQueryDisplayOrderSettingIndex] =
        FavoriteQueryDisplayOrder.fromSettings(settings).value;
    settings[aiChineseReasoningSettingIndex] =
        normalizeAiChineseReasoningEnabled(
            settings[aiChineseReasoningSettingIndex]);
    // 写回也归一化：磁盘上的 settings 可能短于当前数组（老用户第一次导入），
    // `_ensureCurrentSettingsLength` 会按**当前默认值**补齐尾部；但部分槽的
    // 默认值还要经业务归一化（JSON 结构、范围 clamp 等）才与内存权威一致。
    // 不在这里归一化，盘上值会与内存不一致，成为后续误判的来源。
    settings[exploreCachePolicySettingIndex] =
        normalizeExploreCachePolicy(settings[exploreCachePolicySettingIndex]);
    settings[aiCapabilityReadAppLogsSettingIndex] =
        normalizeAiCapabilityReadAppLogs(
            settings[aiCapabilityReadAppLogsSettingIndex]);
    settings[historyOpenModeSettingIndex] =
        normalizeHistoryOpenMode(settings[historyOpenModeSettingIndex]);
    settings[jmRecombineMemorySettingIndex] = normalizeJmRecombineMemoryLimit(
        settings[jmRecombineMemorySettingIndex]);
    // JM 重组调度策略：与 readSettings 共用同一归一化，短盘补进来的空串不会留在盘上。
    settings[jmRecombineScheduleSettingIndex] =
        normalizeJmRecombineSchedulePolicy(
            settings[jmRecombineScheduleSettingIndex]);
    // 059：写回也走同一归一化，短数组补进来的空串不会长期留在盘上。
    settings[readerBackgroundSettingIndex] = normalizeReaderBackgroundSetting(
        settings[readerBackgroundSettingIndex]);
    // 57：操作队列通知 4 槽（227..230）写回同样归一化；短盘补进来的空串/脏值
    // 不会留在盘上（与 readSettings / readDataFromJson 同一组函数）。
    settings[operationQueueShowCountsSettingIndex] =
        normalizeOperationQueueShowCounts(
            settings[operationQueueShowCountsSettingIndex]);
    settings[operationQueueShowSingleTextSettingIndex] =
        normalizeOperationQueueShowSingleText(
            settings[operationQueueShowSingleTextSettingIndex]);
    settings[operationQueueCompletedRetentionSettingIndex] =
        normalizeOperationQueueCompletedRetention(
            settings[operationQueueCompletedRetentionSettingIndex]);
    settings[operationQueueBottomOffsetSettingIndex] =
        normalizeOperationQueueBottomOffset(
            settings[operationQueueBottomOffsetSettingIndex]);
    _syncArchiveRuntimeSettings();
    // JM 图片重组调度策略：**在提交前同步**到调度器，让「改完设置立刻生效」
    // 不依赖任何 UI 回调。这里是全项目唯一的 settings 落盘出口（`readSettings`
    // 的归一化写回也走它），接在这里就不会漏掉导入、恢复默认、其它页面改值。
    // 幂等：策略没变时 `applySchedulePolicy` 直接返回，不重建调度器。
    JmRecombine.syncSchedulePolicyFromSettings();
    // 归一化也可能改到某些槽（例如老盘里的空串被补成默认值），这些同样属于
    // 本次改动，必须一并提交；否则盘上会留下“内存已归一化、文件还是脏值”的
    // 分裂状态。
    //
    // **必须替换，不能累加**：归一化可能是把 live 改回**已发布权威**（例如 174 被
    // 写成 `'true'`、规范成 `'0'`）。这种槽在第二次 capture 里会被判定“与权威一致”
    // 而从 pending 中**移除**，所以它返回的权威 pending 已经不含该槽；`addAll` 只会
    // 往里加，于是首次捕获的 `'true'` 留在 delta 里、原样写盘——规范化反而被绕过。
    //
    // 替换不丢别的调用方的差量：capture 返回的是共享 pending 的**完整副本**（含此前
    // 捕获但尚未成功落盘的本地差量），而两次 capture 之间没有 `await`，live 不会被
    // peer 插入改写。这正是“第一次 await 之前同步捕获”这条不变量成立的前提。
    delta
      ..clear()
      ..addAll(settingsCommit.captureSnapshotDelta());
    if (syncData) {}
    // 实际落盘交给共享协调器：只提交 delta 涉及的槽，与最新 disk 权威合并，
    // disk 同目录替换 + flush，再写 prefs 镜像，成功后发布 live。
    //
    // 与改动前“尽力而为写盘、prefs 失败才抛”的差别：这里 disk 写失败会回滚本次
    // 涉及的槽并抛 [SettingsCommitException]（继承 StateError），不再静默吞掉
    // ——“改完开关看起来成功、重启却回到旧值”正是本次要消灭的分裂。
    await settingsCommit.commitCapturedSnapshot(
      delta,
      reason: 'updateSettings',
    );
  }

  void _ensureCurrentSettingsLength() {
    final defaults = Appdata().settings;
    if (settings.length >= defaults.length) return;
    settings = [
      ...settings,
      ...defaults.skip(settings.length),
    ];
  }

  void writeFirstUse() async {
    var s = await SharedPreferences.getInstance();
    await s.setStringList("firstUse", firstUse);
  }

  Future<void> writeHistory() async {
    await QueryCollections.persistAppdata(this);
  }

  Future<void> writeData([bool sync = true]) async {
    await updateSettings();
    await writeHistory();
  }

  /// 写入「本地标签点击模式」(`'zh'` / `'raw'`)：独立 prefs，不动 versioned settings。
  Future<void> setLocalTagClickMode(String value) async {
    localTagClickMode = value == 'raw' ? 'raw' : 'zh';
    final s = await SharedPreferences.getInstance();
    await s.setString("localTagClickMode", localTagClickMode);
  }

  /// 写入「本地搜索智能匹配」开关：独立 prefs，不动 versioned settings。
  Future<void> setLocalSearchSmartMatch(bool value) async {
    localSearchSmartMatch = value;
    final s = await SharedPreferences.getInstance();
    await s.setBool("localSearchSmartMatch", value);
  }

  /// 写入 Pixiv 专属阅读模式：独立 prefs 键，绝不写公共 `settings[9]`。
  ///
  /// 先改内存让本会话立即生效，再落盘；落盘失败回滚内存并记 error 日志，避免
  /// 「界面看着改了、重启丢」的静默失真。
  Future<void> setPixivReaderPageMode(String value) async {
    final previous = pixivReaderPageMode;
    pixivReaderPageMode = value; // 先改内存，保证本会话立即生效
    final s = await SharedPreferences.getInstance();
    final ok = await s.setString('pixiv_reader_page_mode', value);
    if (!ok) {
      pixivReaderPageMode = previous; // 失败回滚，保持内存与磁盘一致
      LogManager.addLog(LogLevel.error, 'Appdata.setPixivReaderPageMode',
          'error writing pixiv_reader_page_mode');
    }
  }

  Future<bool> readEssentialData({
    SettingsCommitResetToken? resetToken,
  }) async {
    var s = await SharedPreferences.getInstance();
    try {
      AppStartupTrace.log('appdata.readEssentialData.start');
      await readSettings(s, resetToken: resetToken);
      if (s.getStringList("firstUse") != null) {
        var st = s.getStringList("firstUse")!;
        for (int i = 0; i < st.length; i++) {
          firstUse[i] = st[i];
        }
      }
      AppStartupTrace.log('appdata.readEssentialData.done');
      return firstUse[3] == "1";
    } catch (e) {
      AppStartupTrace.log('appdata.readEssentialData.failed: $e');
      // 18 计划步骤 1.4：本方法会吞掉异常并 `return false`，GUI `main.dart:176` /
      // headless 入口又都忽略返回值。不显式把错误写进 readiness，就没有任何机制
      // 保证 `settingsReady == false`，依赖它做门控的 AI 标签初始化会照常启动。
      settingsReadinessError ??= e;
      return false;
    }
  }

  Future<void> readDeferredData() async {
    var s = await SharedPreferences.getInstance();
    try {
      AppStartupTrace.log('appdata.readDeferredData.start');
      searchHistory = s.getStringList("search") ?? [];
      favoriteTags = (s.getStringList("favoriteTags") ?? []).toSet();
      favoriteQueryMetadata = QueryCollections.metadataForFavorites(
          QueryCollections.decodeMetadata(
              s.getStringList(QueryCollections.metadataPreferenceKey) ?? []),
          favoriteTags);
      blockingKeyword = s.getStringList("blockingKeyword") ?? [];
      // 本地搜索偏好：独立 prefs 字段，不进 versioned settings 数组（见字段注释）。
      localTagClickMode = s.getString("localTagClickMode") ?? 'zh';
      localSearchSmartMatch = s.getBool("localSearchSmartMatch") ?? false;
      // Pixiv 独立阅读模式：独立 prefs 字段，不进 versioned settings 数组。
      // 须在任何 Pixiv 阅读器构造前完成预加载（见字段注释与 72 号计划风险 1）。
      pixivReaderPageMode = s.getString("pixiv_reader_page_mode") ?? '1';
      readImplicitData();
      AppStartupTrace.log('appdata.readDeferredData.done');
    } catch (e) {
      AppStartupTrace.log('appdata.readDeferredData.failed: $e');
    }
  }

  Future<bool> readData({SettingsCommitResetToken? resetToken}) async {
    try {
      final result = await readEssentialData(resetToken: resetToken);
      await readDeferredData();
      return result;
    } catch (e) {
      return false;
    }
  }

  Map<String, dynamic> toJson() => {
        "settings": settings,
        "firstUse": firstUse,
        "blockingKeywords": blockingKeyword,
        "favoriteTags": favoriteTags.toList(),
        QueryCollections.metadataPreferenceKey: QueryCollections.encodeMetadata(
            QueryCollections.metadataForFavorites(
                favoriteQueryMetadata, favoriteTags)),
      };

  bool readDataFromJson(Map<String, dynamic> json) {
    // ── 布局入口守卫（S6；计划 §6.1 步骤 1.3 第 6 条 / §6.3 步骤 2.4）─────
    //
    // 为什么只接受「233 项 + 226 == 当前版本章」：
    // * 该路径在生产链路没有调用方（机制 §8.8，仅测试保留旧契约），本计划
    //   **不为它接映射**。若放旧长度数组进来，下面的 `_ensureCurrentSettingsLength`
    //   + 逐项覆盖会把旧 95..184 的值写进 233 数组的旧位置；一旦落盘就是
    //   「233 + 空章」，下次冷启动直接命中阻断态（计划 §6.2 表第 7 行）。
    // * 为什么不能在这里自动迁移：合法迁移只允许发生在 `readSettings` 第一行、
    //   对**磁盘原始数组**按「原始长度 + 226 章」判读（依据见
    //   `settings_layout_migration.dart` 顶部）。JSON 恢复路径的入参已经丢失
    //   「原始长度 + 源章」语义（调用方可能已补齐 / 补章），在这里再判读等于
    //   制造第二套判读逻辑。若未来启用该路径，必须走同一张映射表与同一套判读。
    //
    // 拒绝时：不改 live、不调 `writeData`、不写盘，只记 error 日志并返回 false。
    final layoutRejection = _settingsLayoutInputRejection(json);
    if (layoutRejection != null) {
      LogManager.addLog(
        LogLevel.error,
        'Appdata.readDataFromJson',
        '拒绝恢复配置：$layoutRejection（计划 §6.1 步骤 1.3 第 6 条 / S6）',
      );
      return false;
    }
    if (json["history"] != null) {
      try {
        // 先检查历史写入闸门，避免设置已经在线修改后才发现历史导入被拒。
        history.ensureImportAllowed();
      } on HistoryWriteBlocked catch (error) {
        LogManager.addLog(
          LogLevel.warning,
          'Appdata.readDataFromJson',
          '阅读历史导入被拒：${error.message}',
        );
        _showHistoryWriteBlocked(error);
        return false;
      }
    }
    try {
      // 守卫已保证是 233 项、全 String、226 为当前章；这里不再做 toString
      // 猜值（与迁移模块的磁盘判读口径一致）。
      final newSettings = List<String>.from(json["settings"] as List);
      final existingReaderPolicy =
          settings.elementAtOrNull(readerImagePipelineSettingIndex);
      _ensureCurrentSettingsLength();
      var downloadPath = settings[22];
      var authRequired = settings[13];
      for (var i = 0; i < settings.length && i < newSettings.length; i++) {
        settings[i] = newSettings[i];
      }
      settings[readerImagePipelineSettingIndex] =
          normalizeReaderImagePipelineSettings(
        newSettings.length > readerImagePipelineSettingIndex
            ? newSettings[readerImagePipelineSettingIndex]
            : existingReaderPolicy,
        // Old backups may include schema2 but predate this global field.
        // Explicit (even invalid) incoming fields are normalized on their own.
        missingLargeImagePolicy:
            ReaderImagePipelineSettings.tryParse(existingReaderPolicy)
                    ?.largeImagePolicy ??
                ReaderLargeImagePolicy.safeWhole,
        legacyComic: newSettings.length > readerHighQualityComicSettingIndex
            ? newSettings[readerHighQualityComicSettingIndex]
            : null,
        legacyIllust: newSettings.length > readerHighQualityIllustSettingIndex
            ? newSettings[readerHighQualityIllustSettingIndex]
            : null,
      );
      settings[managedDataSourceModeSettingIndex] =
          normalizeManagedDataSourceMode(
              settings[managedDataSourceModeSettingIndex]);
      settings[originalDownloadDirSettingIndex] = downloadPath;
      settings[localComicPathsSettingIndex] = encodeLocalComicPathList(
        decodeLocalComicPathList(settings[localComicPathsSettingIndex]),
      );
      settings[localLibraryCollectionShellSettingIndex] =
          encodeLocalCollectionShellPathMap(
        decodeLocalCollectionShellPathMap(
            settings[localLibraryCollectionShellSettingIndex]),
      );
      settings[localAlbumImageSortSettingIndex] = normalizeLocalAlbumImageSort(
          settings[localAlbumImageSortSettingIndex]);
      settings[localLibraryListSortSettingIndex] =
          normalizeLocalLibraryListSort(
              settings[localLibraryListSortSettingIndex]);
      settings[localDetailRecommendationSettingIndex] =
          normalizeLocalDetailRecommendationMode(
              settings[localDetailRecommendationSettingIndex]);
      settings[localLibraryShowAllDatabaseRecordsSettingIndex] =
          normalizeLocalLibraryShowAllDatabaseRecords(
              settings[localLibraryShowAllDatabaseRecordsSettingIndex]);
      settings[downloadedLibraryViewSettingIndex] =
          normalizeDownloadedLibraryView(
              settings[downloadedLibraryViewSettingIndex]);
      settings[localLibraryViewSettingIndex] =
          normalizeLocalLibraryView(settings[localLibraryViewSettingIndex]);
      settings[serviceDiscoveryModeSettingIndex] =
          normalizeServiceDiscoveryMode(
              settings[serviceDiscoveryModeSettingIndex]);
      settings[serviceDiscoveryMdnsFallbackSettingIndex] =
          normalizeServiceDiscoveryMdnsFallback(
              settings[serviceDiscoveryMdnsFallbackSettingIndex]);
      settings[appRuntimeModeSettingIndex] =
          normalizeAppRuntimeMode(settings[appRuntimeModeSettingIndex]);
      settings[remoteServerAddressSettingIndex] =
          settings[remoteServerAddressSettingIndex].trim();
      settings[serviceAdminPortSettingIndex] = normalizeServiceAdminPortValue(
          settings[serviceAdminPortSettingIndex]);
      settings[serviceScanCustomPortsSettingIndex] =
          encodeServiceScanCustomPorts(
        decodeServiceScanCustomPorts(
          settings[serviceScanCustomPortsSettingIndex],
        ),
      );
      settings[deleteBehaviorSettingIndex] =
          normalizeDeleteBehavior(settings[deleteBehaviorSettingIndex]);
      settings[externalToolOrderSettingIndex] =
          normalizeExternalToolOrderSetting(
              settings[externalToolOrderSettingIndex]);
      settings[externalToolVisibilitySettingIndex] =
          normalizeExternalToolVisibilitySetting(
              settings[externalToolVisibilitySettingIndex]);
      // Pixiv 下载设置：目录去掉首尾空白（空串 = 跟随 settings[22]）；
      // 模板空值回落到默认 `{title}`，避免设置数组里留空白串。
      settings[pixivDownloadDirSettingIndex] =
          settings[pixivDownloadDirSettingIndex].trim();
      settings[pixivDirNameTemplateSettingIndex] =
          normalizePixivDirNameTemplate(
              settings[pixivDirNameTemplateSettingIndex]);
      settings[pixivMultiPageZipSettingIndex] =
          normalizePixivMultiPageZip(settings[pixivMultiPageZipSettingIndex]);
      settings[illustLibraryViewSettingIndex] =
          normalizeIllustLibraryView(settings[illustLibraryViewSettingIndex]);
      settings[illustWaterfallColumnsSettingIndex] =
          normalizeIllustWaterfallColumnsSetting(
              settings[illustWaterfallColumnsSettingIndex]);
      settings[illustViewSwitcherPositionSettingIndex] =
          normalizeIllustViewSwitcherPosition(
              settings[illustViewSwitcherPositionSettingIndex]);
      settings[illustCardInfoSettingIndex] =
          normalizeIllustCardInfoTemplate(settings[illustCardInfoSettingIndex]);
      settings[readerHighQualityComicSettingIndex] =
          normalizeReaderHighQualityComic(
              settings[readerHighQualityComicSettingIndex]);
      settings[readerHighQualityIllustSettingIndex] =
          normalizeReaderHighQualityIllust(
              settings[readerHighQualityIllustSettingIndex]);
      settings[pixivTransferPolicyIndex] =
          normalizePixivTransferPolicy(settings[pixivTransferPolicyIndex]);
      settings[pixivFolderDeletePolicyIndex] = normalizePixivFolderDeletePolicy(
          settings[pixivFolderDeletePolicyIndex]);
      // 与 readSettings 同一行：导入路径也必须归一化（漏一处就会出现"导入后不生效"）。
      settings[illustSearchMatchTagsSettingIndex] =
          normalizeIllustSearchMatchTags(
              settings[illustSearchMatchTagsSettingIndex]);
      settings[exploreSelectionSettingIndex] =
          normalizeExploreSelectionJson(settings[exploreSelectionSettingIndex]);
      settings[pixivBookmarkQueueCountsSettingIndex] =
          normalizePixivBookmarkQueueCounts(newSettings
              .elementAtOrNull(pixivBookmarkQueueCountsSettingIndex));
      settings[pixivAuthorPreviewCountSettingIndex] =
          normalizePixivAuthorPreviewCount(newSettings
                  .elementAtOrNull(pixivAuthorPreviewCountSettingIndex))
              .toString();
      settings[pixivRelatedBatchSizeSettingIndex] =
          normalizePixivRelatedBatchSize(newSettings
                  .elementAtOrNull(pixivRelatedBatchSizeSettingIndex))
              .toString();
      settings[pixivRelatedModeSettingIndex] = normalizePixivRelatedMode(
          newSettings.elementAtOrNull(pixivRelatedModeSettingIndex));
      settings[comicSourceSettingsIndex] =
          normalizeComicSourceSettings(settings);
      // 导入路径里的 settings[75] 只做**幂等指针应用**，不在这里重开收藏上下文：
      // 真正的换根由 F2 的 root 租约（导入侧 `requestManagedDataRootSwitch`）
      // 或设置页入口负责，顺序是“租约冻结 → settle → 纯设置提交 → 换 runtime”。
      // 本函数（旧 JSON 恢复路径）只可能在无在飞上下文时被调用，因此这里是安全的
      // 初始化；若收藏上下文已经打开，`requestManagedDataRootSwitch` 会重新应用
      // 同一值（幂等），不会出现“先持久新 mode 再发现旧操作没结束”。
      setManagedDataSourceMode(settings[managedDataSourceModeSettingIndex]);
      settings[22] = downloadPath;
      settings[13] = authRequired;
      var newFirstUse = List<String>.from(json["firstUse"]);
      for (var i = 0; i < firstUse.length && i < newFirstUse.length; i++) {
        firstUse[i] = newFirstUse[i];
      }
      if (json["history"] != null) {
        try {
          history.readDataFromJson(json["history"]);
        } on HistoryWriteBlocked catch (error) {
          LogManager.addLog(
            LogLevel.warning,
            'Appdata.readDataFromJson',
            '阅读历史导入被拒：${error.message}',
          );
          _showHistoryWriteBlocked(error);
          readData();
          return false;
        }
      }
      blockingKeyword = Set<String>.from(
              ((json["blockingKeywords"] ?? []) + blockingKeyword) as List)
          .toList();
      favoriteTags =
          Set.from((json["favoriteTags"] ?? []) + List.from(favoriteTags));
      favoriteQueryMetadata = QueryCollections.metadataForFavorites({
        ...favoriteQueryMetadata,
        ...QueryCollections.decodeMetadata(List<String>.from(
            json[QueryCollections.metadataPreferenceKey] ?? const <String>[])),
      }, favoriteTags);
      settings[favoriteQueryDisplayOrderSettingIndex] =
          FavoriteQueryDisplayOrder.fromSettings(settings).value;
      settings[aiChineseReasoningSettingIndex] =
          normalizeAiChineseReasoningEnabled(
              settings[aiChineseReasoningSettingIndex]);
      // 与 readSettings 同一行：导入路径也必须归一化（漏一处就会出现"导入后不生效"）。
      settings[exploreCachePolicySettingIndex] =
          normalizeExploreCachePolicy(settings[exploreCachePolicySettingIndex]);
      settings[aiCapabilityReadAppLogsSettingIndex] =
          normalizeAiCapabilityReadAppLogs(
              settings[aiCapabilityReadAppLogsSettingIndex]);
      // 052：历史点击打开方式与 readSettings 共用同一归一化函数。
      settings[historyOpenModeSettingIndex] =
          normalizeHistoryOpenMode(settings[historyOpenModeSettingIndex]);
      // 056：导入按备份值覆盖；缺失（052 之前的包）或非法值回落 128。
      settings[jmRecombineMemorySettingIndex] = normalizeJmRecombineMemoryLimit(
          newSettings.elementAtOrNull(jmRecombineMemorySettingIndex));
      // JM 重组调度策略：导入同样按备份值覆盖，缺失/脏值回落 智能/3/768。
      settings[jmRecombineScheduleSettingIndex] =
          normalizeJmRecombineSchedulePolicy(
              newSettings.elementAtOrNull(jmRecombineScheduleSettingIndex));
      settings[coverMotionEnabledSettingIndex] = normalizeCoverMotionEnabled(
          newSettings.elementAtOrNull(coverMotionEnabledSettingIndex));
      settings[coverMotionListSettingIndex] = normalizeCoverMotionSlot(
          newSettings.elementAtOrNull(coverMotionListSettingIndex));
      settings[coverMotionWaterfallSettingIndex] = normalizeCoverMotionSlot(
          newSettings.elementAtOrNull(coverMotionWaterfallSettingIndex));
      settings[segmentedSpringFeelSettingIndex] = normalizeSegmentedSpringFeel(
          newSettings.elementAtOrNull(segmentedSpringFeelSettingIndex));
      // 059：阅读器背景色与 readSettings 共用同一归一化；81 属于导入前缀
      // 0..94，旧包会覆盖本机档位（既有前缀导入语义，不改白名单）。
      settings[readerBackgroundSettingIndex] = normalizeReaderBackgroundSetting(
          settings[readerBackgroundSettingIndex]);
      // 57：操作队列通知 4 槽（227..230）与 readSettings 共用归一化。
      // 旧 227 包缺这 4 项 → elementAtOrNull 给 null → 落默认值（但正式导入
      // 路径的 covers 判据会让旧包这 4 槽保本机，见 user_data_transfer.dart）。
      settings[operationQueueShowCountsSettingIndex] =
          normalizeOperationQueueShowCounts(
              newSettings.elementAtOrNull(operationQueueShowCountsSettingIndex));
      settings[operationQueueShowSingleTextSettingIndex] =
          normalizeOperationQueueShowSingleText(newSettings
              .elementAtOrNull(operationQueueShowSingleTextSettingIndex));
      settings[operationQueueCompletedRetentionSettingIndex] =
          normalizeOperationQueueCompletedRetention(newSettings
              .elementAtOrNull(operationQueueCompletedRetentionSettingIndex));
      settings[operationQueueBottomOffsetSettingIndex] =
          normalizeOperationQueueBottomOffset(newSettings
              .elementAtOrNull(operationQueueBottomOffsetSettingIndex));
      // 导入/恢复后，live 已经是“合并结果”的候选基线；先登记再落盘，避免
      // `writeData` 的 delta 把整份数组当成“本次改动”（那会回滚别人成功写的槽）。
      settingsCommit.registerColdReadBaseline(settings);
      // 不 await：`readDataFromJson` 是同步契约（既有调用方/测试按 bool 判断）。
      // 落盘失败会通过 [SettingsCommitCoordinator] 的阻断态与日志暴露，不会把
      // 半提交状态当成功——但这条旧 JSON 恢复路径本身不是 06 的导入入口，
      // 正式导入走 `UserDataTransfer` + `commitPatch`。
      unawaited(writeData(false));
      return true;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Appdata.readDataFromJson",
          "error reading appdata$e\n$s");
      readData();
      return false;
    }
  }

  final appSettings = _Settings();

  ReaderSettings readerSettings = ReaderSettings();

  bool read(dynamic key) => true;

  void save() {
    writeData();
  }
}

/// `readDataFromJson` 的布局入口守卫（S6，计划 §6.1 步骤 1.3 第 6 条）。
///
/// 返回 `null` 表示输入可用于**当前布局**；否则返回拒绝原因（调用方原样写进
/// error 日志后 `return false`）。判定顺序与迁移模块的磁盘判读对齐：
/// 顶层是 `List` → 长度 == [kSettingsSlotCount] → 元素全 `String`（不
/// `toString()` 猜值）→ 226 是 [kCurrentSettingsLayoutVersion]。
///
/// **为什么不放宽旧长度 / 跨阶段章**：该路径不做映射（生产无调用方），放进来
/// 就会把旧布局的值按旧位置写进 233 数组并落盘成「233 + 空章」；这正是计划
/// 要求守住的阻断态。若未来要启用该路径，必须复用迁移模块的同一张映射表与
/// 同一套判读，不得在这里另写一份（计划 §6.3 步骤 2.4 末段）。
String? _settingsLayoutInputRejection(Map<String, dynamic> json) {
  final rawSettings = json["settings"];
  if (rawSettings is! List) {
    return 'settings 字段不是数组（实际 ${rawSettings.runtimeType}）；'
        '当前布局只接受 $kSettingsSlotCount 项字符串数组';
  }
  if (rawSettings.length != kSettingsSlotCount) {
    return 'settings 长度为 ${rawSettings.length}，当前布局只接受 '
        '$kSettingsSlotCount 项（旧布局必须经启动迁移；本路径不做映射）';
  }
  for (var i = 0; i < rawSettings.length; i++) {
    if (rawSettings[i] is! String) {
      return 'settings 第 $i 项不是字符串（实际 ${rawSettings[i].runtimeType}）；'
          '拒绝 toString 猜值';
    }
  }
  final version = rawSettings[kSettingsLayoutVersionSlot];
  if (version != kCurrentSettingsLayoutVersion) {
    return 'settings[$kSettingsLayoutVersionSlot] 为 "$version"，不是当前版本章 '
        '"$kCurrentSettingsLayoutVersion"（旧章 / 空章 / 跨阶段章）';
  }
  return null;
}

Appdata _createAppdata() {
  final data = Appdata();
  AiPromptTagSettingsController.instance.configureStorage(
    settingsProvider: () => data.settings,
    ensureStorageReady: () => data.ensureSettingsReady(),
    persistSettings: () => data.updateSettings(),
    // 06 S1：受保护三槽（132/137/180，含 136）的唯一提交入口。协调器负责
    // prepare/commit 两阶段、失败只撤本操作三槽、成功后才发布 live；
    // 标签控制器随后只读回并 notify，不再自己写这三槽。
    commitPromptTagSettings: (changes) =>
        data.settingsCommit.commitPromptTagPatch(changes),
  );
  return data;
}

var appdata = _createAppdata();

/// 历史写被合并写屏障拒绝时的统一用户提示。base 层没有 BuildContext，
/// 用应用的根 navigator 找当前 ScaffoldMessenger；拿不到界面时仍写日志。
void _showHistoryWriteBlocked(HistoryWriteBlocked error) {
  LogManager.addLog(
    LogLevel.warning,
    'HistoryWriteBlocked',
    error.message,
  );
  final context = App.navigatorKey.currentContext;
  if (context == null) return;
  ScaffoldMessenger.maybeOf(context)
      ?.showSnackBar(SnackBar(content: Text(error.message)));
}

class ReaderSettings {
  int readerType = 0;
  int readerDirection = 0;
  int readingDirection = 0;
  double pageTurningInterval = 0.0;
  int preload = 0;
  String readingBounds = '';
}

Future<void> eraseCache({List<String>? types, bool onlyExpired = false}) =>
    io_tools.eraseCache();

Future<void> clearAppdata() async {
  try {
    HistoryWriteBarrier.instance.ensureDeletesAllowed();
  } on HistoryWriteBlocked catch (error) {
    _showHistoryWriteBlocked(error);
    rethrow;
  }
  // 06：组服务先冻结结构写入、恢复 pending，再依序清 legacy 与组上下文；
  // 设置重置在同一冻结窗口内执行。错误向上传播，不承诺跨库失败可以整体回滚。
  await LocalFavoriteGroupService.instance.runAppdataReset(
    persistResetCallback: () async {
      await appdata.settingsCommit.resetForAppDataClear(
        duringReset: (resetToken) async {
          var s = await SharedPreferences.getInstance();
          if (!await s.clear()) {
            throw StateError('SharedPreferences 清理失败，应用数据重置未完成');
          }
          var settingsFile = File("${App.dataPath}/settings");
          if (await settingsFile.exists()) {
            await settingsFile.delete();
          }
          try {
            appdata.history.clearHistory();
          } on HistoryWriteBlocked catch (error) {
            _showHistoryWriteBlocked(error);
            rethrow;
          }
          appdata = _createAppdata();
          await appdata.readData(resetToken: resetToken);
          await eraseCache();
        },
      );
    },
  );
}

class _Settings {
  List<String> get _settings => appdata.settings;

  int get theme => int.parse(_settings[27]);

  set theme(int value) {
    appdata.settings[27] = value.toString();
  }

  int get darkMode => int.parse(appdata.settings[32]);

  set darkMode(int value) {
    appdata.settings[32] = value.toString();
  }

  int get comicTileDisplayType =>
      int.parse(appdata.settings[44].split(',').first);

  set comicTileDisplayType(int v) {
    var values = appdata.settings[44].split(',');
    if (values.length != 2) {
      values = ['0', '1.0'];
    }
    values[0] = v.toString();
    appdata.settings[44] = values.join(',');
  }

  int get comicsListDisplayType => int.parse(appdata.settings[25]);

  set comicsListDisplayType(int value) {
    appdata.settings[25] = value.toString();
  }

  String get initialSearchTarget => appdata.settings[63];

  set initialSearchTarget(String value) {
    appdata.settings[63] = value;
  }

  bool get reduceBrightnessInDarkMode => appdata.settings[18] == "1";

  set reduceBrightnessInDarkMode(bool value) {
    appdata.settings[18] = value ? "1" : "0";
  }

  bool get showPageInfoInReader => appdata.settings[57] == "1";

  set showPageInfoInReader(bool value) {
    appdata.settings[57] = value ? "1" : "0";
  }

  bool get showButtonsInReader => appdata.settings[4] == "1";

  set showButtonsInReader(bool value) {
    appdata.settings[4] = value ? "1" : "0";
  }

  bool get flipPageWithClick => appdata.settings[0] == "1";

  set flipPageWithClick(bool value) {
    appdata.settings[0] = value ? "1" : "0";
  }

  bool get fullyHideBlockedWorks => appdata.settings[83] == "1";

  set fullyHideBlockedWorks(bool value) {
    appdata.settings[83] = value ? "1" : "0";
  }

  int get cacheLimit => int.tryParse(appdata.settings[35]) ?? 500;

  set cacheLimit(int value) {
    appdata.settings[35] = value.toString();
  }
}
