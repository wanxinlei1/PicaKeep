/// 18 计划阶段二步骤 2.3：**设置槽位常量 → 新布局索引**的硬编码回归测试。
///
/// ## 为什么硬编码
///
/// `*SettingIndex` 常量散落在 20 个文件里，grep 只能看到「现在等于几」，看不到
/// 「应该等于几」。本文件把设计稿 §3 的期望值逐项写死：常量被手滑改错、或后续
/// 批次搬错槽时，测试会指出具体常量名与期望值，不依赖肉眼核对。
///
/// 这里**不从 `settings_layout_map.dart` 推导期望值**：映射表是另一份真相，若
/// 用它算期望值，两边同时改错会互相同意而假绿。映射表本身的正确性由
/// `test/settings_layout_map_test.dart` 单独校验。
///
/// 覆盖范围（计划 §6.3 步骤 2.3）：标签族 4 项、AI 31 项、本地库重排槽 19 项、
/// 运行模式 6 项、阅读器与图像 4 项，以及其余 20 组迁移常量 27 项；另加冻结
/// 前缀抽查 11 项与导入保护表 / 白名单键集 4 条断言。
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:picakeep/foundation/ai/ai_settings.dart';
import 'package:picakeep/foundation/app_runtime_mode.dart';
import 'package:picakeep/foundation/appearance_settings.dart';
import 'package:picakeep/foundation/comic_source_settings.dart';
import 'package:picakeep/foundation/comic_tile_display_config.dart';
import 'package:picakeep/foundation/comics_list_mode.dart';
import 'package:picakeep/foundation/cover_motion_settings.dart';
import 'package:picakeep/foundation/explore/explore_cache_policy.dart';
import 'package:picakeep/foundation/explore/explore_selection_state.dart';
import 'package:picakeep/foundation/favorite_query_display.dart';
import 'package:picakeep/foundation/history_open_mode.dart';
import 'package:picakeep/foundation/illust_card_info_config.dart';
import 'package:picakeep/foundation/jm_download_image_encoding.dart';
import 'package:picakeep/foundation/jm_recombine_memory.dart';
import 'package:picakeep/foundation/local_data_source.dart';
import 'package:picakeep/foundation/local_library_illust_view.dart';
import 'package:picakeep/foundation/local_library_settings.dart';
import 'package:picakeep/foundation/pixiv_bookmark_feedback_settings.dart';
import 'package:picakeep/foundation/pixiv_detail_feed_settings.dart';
import 'package:picakeep/foundation/pixiv_download_naming.dart';
import 'package:picakeep/foundation/pixiv_library.dart';
import 'package:picakeep/foundation/operation_queue_notification_settings.dart';
import 'package:picakeep/foundation/reader_background.dart';
import 'package:picakeep/foundation/reader_image_quality.dart';
import 'package:picakeep/foundation/settings_commit_coordinator.dart';
import 'package:picakeep/foundation/user_data_transfer.dart';

/// 一条「常量名 → 期望新布局索引」断言。
class _SlotExpectation {
  const _SlotExpectation({
    required this.semantic,
    required this.constantName,
    required this.actual,
    required this.expected,
  });

  /// 中文语义说明（写进测试名，失败时不必回源码猜常量含义）。
  final String semantic;

  /// 源码里的常量标识符（便于 grep 定位）。
  final String constantName;

  /// 常量当前值。
  final int actual;

  /// 设计稿 §3 规定的新布局索引。
  final int expected;
}

/// 把表里的每一项展开成一条独立测试：失败时测试名直接给出常量与期望值。
void _defineSlotTests(List<_SlotExpectation> expectations) {
  for (final expectation in expectations) {
    test(
      '${expectation.semantic}：${expectation.constantName} == '
      '${expectation.expected}',
      () {
        expect(
          expectation.actual,
          expectation.expected,
          reason: '${expectation.constantName} 必须等于新布局索引 '
              '${expectation.expected}（实际 ${expectation.actual}）',
        );
      },
    );
  }
}

void main() {
  group('标签族四常量（settings_commit_coordinator.dart）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: 'AI 提示词模板（旧 132）',
        constantName: 'settingsPromptTemplatesSlot',
        actual: settingsPromptTemplatesSlot,
        expected: 180,
      ),
      _SlotExpectation(
        semantic: 'AI 提示词长期开关（旧 136）',
        constantName: 'settingsPromptTagsLongTermSlot',
        actual: settingsPromptTagsLongTermSlot,
        expected: 181,
      ),
      _SlotExpectation(
        semantic: 'AI 标签一次性初始化标记（旧 137）',
        constantName: 'settingsPromptTemplatesInitializedSlot',
        actual: settingsPromptTemplatesInitializedSlot,
        expected: 182,
      ),
      _SlotExpectation(
        semantic: 'AI 默认标签迁移版本（旧 180）',
        constantName: 'settingsPromptDefaultsMigrationSlot',
        actual: settingsPromptDefaultsMigrationSlot,
        expected: 183,
      ),
    ]);

    test('受保护标签槽 = {180,182,183}（模板/初始化/迁移版本）', () {
      expect(settingsProtectedTagSlots, <int>{180, 182, 183});
    });

    test('标签同族槽 = {180,181,182,183}', () {
      expect(settingsPromptTagFamilySlots, <int>{180, 181, 182, 183});
    });
  });

  group('AI 设置（ai_settings.dart，31 项）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: 'AI Tab 可见性（旧 120）',
        constantName: 'showAiTabSettingIndex',
        actual: showAiTabSettingIndex,
        expected: 160,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：在线搜索（旧 121）',
        constantName: 'aiCapabilitySearchOnlineSettingIndex',
        actual: aiCapabilitySearchOnlineSettingIndex,
        expected: 161,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：下载漫画（旧 122）',
        constantName: 'aiCapabilityDownloadComicSettingIndex',
        actual: aiCapabilityDownloadComicSettingIndex,
        expected: 162,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：本地搜索（旧 123）',
        constantName: 'aiCapabilitySearchLocalSettingIndex',
        actual: aiCapabilitySearchLocalSettingIndex,
        expected: 163,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：查询本地库（旧 124）',
        constantName: 'aiCapabilityQueryLocalLibrarySettingIndex',
        actual: aiCapabilityQueryLocalLibrarySettingIndex,
        expected: 164,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：解析本地条目（旧 125）',
        constantName: 'aiCapabilityResolveLocalItemsSettingIndex',
        actual: aiCapabilityResolveLocalItemsSettingIndex,
        expected: 165,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：获取下载状态（旧 126）',
        constantName: 'aiCapabilityGetDownloadStatusSettingIndex',
        actual: aiCapabilityGetDownloadStatusSettingIndex,
        expected: 166,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：查询远程库（旧 133）',
        constantName: 'aiCapabilityQueryRemoteLibrarySettingIndex',
        actual: aiCapabilityQueryRemoteLibrarySettingIndex,
        expected: 167,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：展示结果列表（旧 134）',
        constantName: 'aiCapabilityDisplayResultListSettingIndex',
        actual: aiCapabilityDisplayResultListSettingIndex,
        expected: 168,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：管理收藏（旧 135）',
        constantName: 'aiCapabilityManageFavoritesSettingIndex',
        actual: aiCapabilityManageFavoritesSettingIndex,
        expected: 169,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：获取漫画详情（旧 139）',
        constantName: 'aiCapabilityGetComicDetailSettingIndex',
        actual: aiCapabilityGetComicDetailSettingIndex,
        expected: 170,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：以图搜源（旧 145）',
        constantName: 'aiCapabilitySearchByImageSettingIndex',
        actual: aiCapabilitySearchByImageSettingIndex,
        expected: 171,
      ),
      _SlotExpectation(
        semantic: 'AI 能力：读取应用日志（旧 176）',
        constantName: 'aiCapabilityReadAppLogsSettingIndex',
        actual: aiCapabilityReadAppLogsSettingIndex,
        expected: 172,
      ),
      _SlotExpectation(
        semantic: 'AI 服务商模板（旧 127）',
        constantName: 'aiProviderTemplateSettingIndex',
        actual: aiProviderTemplateSettingIndex,
        expected: 173,
      ),
      _SlotExpectation(
        semantic: 'AI Base URL（旧 128）',
        constantName: 'aiBaseUrlSettingIndex',
        actual: aiBaseUrlSettingIndex,
        expected: 174,
      ),
      _SlotExpectation(
        semantic: 'AI API Key（旧 129）',
        constantName: 'aiApiKeySettingIndex',
        actual: aiApiKeySettingIndex,
        expected: 175,
      ),
      _SlotExpectation(
        semantic: 'AI 模型 ID（旧 130）',
        constantName: 'aiModelIdSettingIndex',
        actual: aiModelIdSettingIndex,
        expected: 176,
      ),
      _SlotExpectation(
        semantic: 'AI 模型参数（旧 131）',
        constantName: 'aiModelParamsSettingIndex',
        actual: aiModelParamsSettingIndex,
        expected: 177,
      ),
      _SlotExpectation(
        semantic: 'AI 模型视觉支持声明（旧 143）',
        constantName: 'aiModelSupportsVisionSettingIndex',
        actual: aiModelSupportsVisionSettingIndex,
        expected: 178,
      ),
      _SlotExpectation(
        semantic: 'AI OCR 配置（旧 144）',
        constantName: 'aiOcrConfigSettingIndex',
        actual: aiOcrConfigSettingIndex,
        expected: 179,
      ),
      _SlotExpectation(
        semantic: 'AI 提示词模板（旧 132）',
        constantName: 'aiPromptTemplatesSettingIndex',
        actual: aiPromptTemplatesSettingIndex,
        expected: 180,
      ),
      _SlotExpectation(
        semantic: 'AI 提示词长期开关（旧 136）',
        constantName: 'aiPromptTagsLongTermSettingIndex',
        actual: aiPromptTagsLongTermSettingIndex,
        expected: 181,
      ),
      _SlotExpectation(
        semantic: 'AI 标签一次性初始化标记（旧 137）',
        constantName: 'aiPromptTemplatesInitializedSettingIndex',
        actual: aiPromptTemplatesInitializedSettingIndex,
        expected: 182,
      ),
      _SlotExpectation(
        semantic: 'AI 工具调用最大轮次（旧 138）',
        constantName: 'aiMaxToolRoundsSettingIndex',
        actual: aiMaxToolRoundsSettingIndex,
        expected: 184,
      ),
      _SlotExpectation(
        semantic: 'AI 消息索引仅列用户消息（旧 141）',
        constantName: 'aiIndexUserOnlySettingIndex',
        actual: aiIndexUserOnlySettingIndex,
        expected: 185,
      ),
      _SlotExpectation(
        semantic: 'AI 迷你索引条横线上限（旧 142）',
        constantName: 'aiIndexBarMaxTicksSettingIndex',
        actual: aiIndexBarMaxTicksSettingIndex,
        expected: 186,
      ),
      _SlotExpectation(
        semantic: 'AI 思考开关（旧 146）',
        constantName: 'aiThinkingEnabledSettingIndex',
        actual: aiThinkingEnabledSettingIndex,
        expected: 187,
      ),
      _SlotExpectation(
        semantic: 'AI 显示思考过程（旧 147）',
        constantName: 'aiShowReasoningSettingIndex',
        actual: aiShowReasoningSettingIndex,
        expected: 188,
      ),
      _SlotExpectation(
        semantic: 'AI 长期状态卡片已了解（旧 148）',
        constantName: 'aiPersistentCardDismissedSettingIndex',
        actual: aiPersistentCardDismissedSettingIndex,
        expected: 189,
      ),
      _SlotExpectation(
        semantic: 'AI 自动下载子开关（旧 149）',
        constantName: 'aiAutoDownloadEnabledSettingIndex',
        actual: aiAutoDownloadEnabledSettingIndex,
        expected: 190,
      ),
      _SlotExpectation(
        semantic: 'AI 请求中文思考（旧 174）',
        constantName: 'aiChineseReasoningSettingIndex',
        actual: aiChineseReasoningSettingIndex,
        expected: 191,
      ),
    ]);
  });

  group('本地库设置（local_library_settings.dart，19 个重排槽）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: '原应用下载目录使用方式（旧 151）',
        constantName: 'originalDirUsageModeSettingIndex',
        actual: originalDirUsageModeSettingIndex,
        expected: 103,
      ),
      _SlotExpectation(
        semantic: '本地详情页相关推荐模式（旧 95）',
        constantName: 'localDetailRecommendationSettingIndex',
        actual: localDetailRecommendationSettingIndex,
        expected: 95,
      ),
      _SlotExpectation(
        semantic: '无文件也按下载数据库显示（旧 96）',
        constantName: 'localLibraryShowAllDatabaseRecordsSettingIndex',
        actual: localLibraryShowAllDatabaseRecordsSettingIndex,
        expected: 96,
      ),
      _SlotExpectation(
        semantic: '已下载页来源视图（旧 103）',
        constantName: 'downloadedLibraryViewSettingIndex',
        actual: downloadedLibraryViewSettingIndex,
        expected: 99,
      ),
      _SlotExpectation(
        semantic: '资源库页来源视图（旧 104）',
        constantName: 'localLibraryViewSettingIndex',
        actual: localLibraryViewSettingIndex,
        expected: 100,
      ),
      _SlotExpectation(
        semantic: '删除行为（旧 105）',
        constantName: 'deleteBehaviorSettingIndex',
        actual: deleteBehaviorSettingIndex,
        expected: 101,
      ),
      _SlotExpectation(
        semantic: '外显工具顺序（旧 106）',
        constantName: 'externalToolOrderSettingIndex',
        actual: externalToolOrderSettingIndex,
        expected: 219,
      ),
      _SlotExpectation(
        semantic: '外显工具可见性（旧 107）',
        constantName: 'externalToolVisibilitySettingIndex',
        actual: externalToolVisibilitySettingIndex,
        expected: 220,
      ),
      _SlotExpectation(
        semantic: '压缩包默认密码列表（旧 108）',
        constantName: 'archiveDefaultPasswordsSettingIndex',
        actual: archiveDefaultPasswordsSettingIndex,
        expected: 112,
      ),
      _SlotExpectation(
        semantic: '压缩包自动解密开关（旧 109）',
        constantName: 'archiveAutoUnlockEnabledSettingIndex',
        actual: archiveAutoUnlockEnabledSettingIndex,
        expected: 113,
      ),
      _SlotExpectation(
        semantic: '压缩包阅读缓存上限（旧 110）',
        constantName: 'archiveReadingCacheLimitMbSettingIndex',
        actual: archiveReadingCacheLimitMbSettingIndex,
        expected: 114,
      ),
      _SlotExpectation(
        semantic: '压缩包章节使用序号（旧 111）',
        constantName: 'archiveUseChapterNumberSettingIndex',
        actual: archiveUseChapterNumberSettingIndex,
        expected: 115,
      ),
      _SlotExpectation(
        semantic: '收藏页来源视图（旧 112）',
        constantName: 'favoritesLibraryViewSettingIndex',
        actual: favoritesLibraryViewSettingIndex,
        expected: 135,
      ),
      _SlotExpectation(
        semantic: '图片收藏页来源视图（旧 113）',
        constantName: 'imageFavoritesLibraryViewSettingIndex',
        actual: imageFavoritesLibraryViewSettingIndex,
        expected: 136,
      ),
      _SlotExpectation(
        semantic: '图集合集外壳目录识别（旧 118）',
        constantName: 'localLibraryCollectionShellSettingIndex',
        actual: localLibraryCollectionShellSettingIndex,
        expected: 102,
      ),
      _SlotExpectation(
        semantic: '安卓 Root 浏览模式（旧 101）',
        constantName: 'androidRootModeSettingIndex',
        actual: androidRootModeSettingIndex,
        expected: 97,
      ),
      _SlotExpectation(
        semantic: '安卓 Shizuku 浏览模式（旧 102）',
        constantName: 'androidShizukuModeSettingIndex',
        actual: androidShizukuModeSettingIndex,
        expected: 98,
      ),
      _SlotExpectation(
        semantic: '阅读时远程图片并发（旧 114）',
        constantName: 'remoteReaderImageConcurrencySettingIndex',
        actual: remoteReaderImageConcurrencySettingIndex,
        expected: 125,
      ),
      _SlotExpectation(
        semantic: '浏览时远程图片并发（旧 115）',
        constantName: 'remoteBrowseImageConcurrencySettingIndex',
        actual: remoteBrowseImageConcurrencySettingIndex,
        expected: 126,
      ),
    ]);
  });

  group('运行模式（app_runtime_mode.dart，6 项）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: '应用运行模式（旧 97）',
        constantName: 'appRuntimeModeSettingIndex',
        actual: appRuntimeModeSettingIndex,
        expected: 210,
      ),
      _SlotExpectation(
        semantic: '远程服务端地址（旧 98）',
        constantName: 'remoteServerAddressSettingIndex',
        actual: remoteServerAddressSettingIndex,
        expected: 211,
      ),
      _SlotExpectation(
        semantic: '服务发现方式（旧 99）',
        constantName: 'serviceDiscoveryModeSettingIndex',
        actual: serviceDiscoveryModeSettingIndex,
        expected: 212,
      ),
      _SlotExpectation(
        semantic: '服务端管理端口（旧 100）',
        constantName: 'serviceAdminPortSettingIndex',
        actual: serviceAdminPortSettingIndex,
        expected: 213,
      ),
      _SlotExpectation(
        semantic: 'mDNS 补扫网段回落（旧 117）',
        constantName: 'serviceDiscoveryMdnsFallbackSettingIndex',
        actual: serviceDiscoveryMdnsFallbackSettingIndex,
        expected: 214,
      ),
      _SlotExpectation(
        semantic: '自定义扫描端口列表（旧 140）',
        constantName: 'serviceScanCustomPortsSettingIndex',
        actual: serviceScanCustomPortsSettingIndex,
        expected: 215,
      ),
    ]);
  });

  group('阅读器与图像（reader_image_quality.dart，4 项）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: '阅读最大显示宽度 px（旧 116）',
        constantName: 'readerMaxDisplayWidthSettingIndex',
        actual: readerMaxDisplayWidthSettingIndex,
        expected: 127,
      ),
      _SlotExpectation(
        semantic: '漫画阅读高清模式（旧 159）',
        constantName: 'readerHighQualityComicSettingIndex',
        actual: readerHighQualityComicSettingIndex,
        expected: 128,
      ),
      _SlotExpectation(
        semantic: '插画/图集阅读高清模式（旧 160）',
        constantName: 'readerHighQualityIllustSettingIndex',
        actual: readerHighQualityIllustSettingIndex,
        expected: 129,
      ),
      _SlotExpectation(
        semantic: '阅读器图像管线策略（旧 165）',
        constantName: 'readerImagePipelineSettingIndex',
        actual: readerImagePipelineSettingIndex,
        expected: 130,
      ),
    ]);
  });

  group('其余迁移常量（20 组中的其他文件）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: '外观字号设置（旧 119）',
        constantName: 'appTextScaleSettingIndex',
        actual: appTextScaleSettingIndex,
        expected: 207,
      ),
      _SlotExpectation(
        semantic: '漫画源设置派生槽（旧 171）',
        constantName: 'comicSourceSettingsIndex',
        actual: comicSourceSettingsIndex,
        expected: 221,
      ),
      _SlotExpectation(
        semantic: '漫画卡片信息显示配置（旧 150）',
        constantName: 'comicTileDisplayConfigSettingIndex',
        actual: comicTileDisplayConfigSettingIndex,
        expected: 208,
      ),
      _SlotExpectation(
        semantic: '收藏查询显示字段顺序（旧 173）',
        constantName: 'favoriteQueryDisplayOrderSettingIndex',
        actual: favoriteQueryDisplayOrderSettingIndex,
        expected: 137,
      ),
      _SlotExpectation(
        semantic: 'JM 下载图片编码（旧 172）',
        constantName: 'jmDownloadImageEncodingSettingIndex',
        actual: jmDownloadImageEncodingSettingIndex,
        expected: 108,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 传输策略（旧 161）',
        constantName: 'pixivTransferPolicyIndex',
        actual: pixivTransferPolicyIndex,
        expected: 149,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 文件夹删除策略（旧 162）',
        constantName: 'pixivFolderDeletePolicyIndex',
        actual: pixivFolderDeletePolicyIndex,
        expected: 150,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 专属下载目录（旧 152）',
        constantName: 'pixivDownloadDirSettingIndex',
        actual: pixivDownloadDirSettingIndex,
        expected: 146,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 目录名模板（旧 153）',
        constantName: 'pixivDirNameTemplateSettingIndex',
        actual: pixivDirNameTemplateSettingIndex,
        expected: 147,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 多图打包（旧 154）',
        constantName: 'pixivMultiPageZipSettingIndex',
        actual: pixivMultiPageZipSettingIndex,
        expected: 148,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 探索选择状态（旧 164）',
        constantName: 'exploreSelectionSettingIndex',
        actual: exploreSelectionSettingIndex,
        expected: 151,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 收藏队列数量外显（旧 166）',
        constantName: 'pixivBookmarkQueueCountsSettingIndex',
        actual: pixivBookmarkQueueCountsSettingIndex,
        expected: 152,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 作者横排作品数（旧 168）',
        constantName: 'pixivAuthorPreviewCountSettingIndex',
        actual: pixivAuthorPreviewCountSettingIndex,
        expected: 153,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 相关推荐每轮数量（旧 169）',
        constantName: 'pixivRelatedBatchSizeSettingIndex',
        actual: pixivRelatedBatchSizeSettingIndex,
        expected: 154,
      ),
      _SlotExpectation(
        semantic: 'Pixiv 相关推荐模式（旧 170）',
        constantName: 'pixivRelatedModeSettingIndex',
        actual: pixivRelatedModeSettingIndex,
        expected: 155,
      ),
      _SlotExpectation(
        semantic: '探索页缓存策略（旧 175）',
        constantName: 'exploreCachePolicySettingIndex',
        actual: exploreCachePolicySettingIndex,
        expected: 143,
      ),
      _SlotExpectation(
        semantic: '历史记录打开方式（旧 178）',
        constantName: 'historyOpenModeSettingIndex',
        actual: historyOpenModeSettingIndex,
        expected: 140,
      ),
      _SlotExpectation(
        semantic: 'JM 图片重组内存上限（旧 179）',
        constantName: 'jmRecombineMemorySettingIndex',
        actual: jmRecombineMemorySettingIndex,
        expected: 131,
      ),
      _SlotExpectation(
        semantic: '图集页当前视图（旧 155）',
        constantName: 'illustLibraryViewSettingIndex',
        actual: illustLibraryViewSettingIndex,
        expected: 118,
      ),
      _SlotExpectation(
        semantic: '插画瀑布流列数（旧 156）',
        constantName: 'illustWaterfallColumnsSettingIndex',
        actual: illustWaterfallColumnsSettingIndex,
        expected: 119,
      ),
      _SlotExpectation(
        semantic: '视图切换悬浮按钮位置（旧 157）',
        constantName: 'illustViewSwitcherPositionSettingIndex',
        actual: illustViewSwitcherPositionSettingIndex,
        expected: 120,
      ),
      _SlotExpectation(
        semantic: '插画搜索关键词匹配作品标签（旧 163）',
        constantName: 'illustSearchMatchTagsSettingIndex',
        actual: illustSearchMatchTagsSettingIndex,
        expected: 122,
      ),
      _SlotExpectation(
        semantic: '插画卡片底部信息模板（旧 158）',
        constantName: 'illustCardInfoSettingIndex',
        actual: illustCardInfoSettingIndex,
        expected: 121,
      ),
      _SlotExpectation(
        semantic: '封面动效总开关（旧 181）',
        constantName: 'coverMotionEnabledSettingIndex',
        actual: coverMotionEnabledSettingIndex,
        expected: 200,
      ),
      _SlotExpectation(
        semantic: '封面动效列表档（旧 182）',
        constantName: 'coverMotionListSettingIndex',
        actual: coverMotionListSettingIndex,
        expected: 201,
      ),
      _SlotExpectation(
        semantic: '封面动效瀑布流档（旧 183）',
        constantName: 'coverMotionWaterfallSettingIndex',
        actual: coverMotionWaterfallSettingIndex,
        expected: 202,
      ),
      _SlotExpectation(
        semantic: '分段弹簧手感档（旧 184）',
        constantName: 'segmentedSpringFeelSettingIndex',
        actual: segmentedSpringFeelSettingIndex,
        expected: 203,
      ),
    ]);
  });

  group('冻结前缀抽查（0..94 索引不得随重排变动）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: '漫画列表模式',
        constantName: 'comicsListModeSettingIndex',
        actual: comicsListModeSettingIndex,
        expected: 25,
      ),
      _SlotExpectation(
        semantic: '侧边页选择器',
        constantName: 'sidePageSelectorSettingIndex',
        actual: sidePageSelectorSettingIndex,
        expected: 64,
      ),
      _SlotExpectation(
        semantic: '托管数据源模式',
        constantName: 'managedDataSourceModeSettingIndex',
        actual: managedDataSourceModeSettingIndex,
        expected: 75,
      ),
      _SlotExpectation(
        semantic: '阅读背景设置',
        constantName: 'readerBackgroundSettingIndex',
        actual: readerBackgroundSettingIndex,
        expected: 81,
      ),
      _SlotExpectation(
        semantic: '本应用下载目录',
        constantName: 'downloadDirectorySettingIndex',
        actual: downloadDirectorySettingIndex,
        expected: 22,
      ),
      _SlotExpectation(
        semantic: '回到前台强制重新登录',
        constantName: 'requireAuthOnResumeSettingIndex',
        actual: requireAuthOnResumeSettingIndex,
        expected: 13,
      ),
      _SlotExpectation(
        semantic: '原应用下载目录',
        constantName: 'originalDownloadDirSettingIndex',
        actual: originalDownloadDirSettingIndex,
        expected: 90,
      ),
      _SlotExpectation(
        semantic: '本地漫画路径列表',
        constantName: 'localComicPathsSettingIndex',
        actual: localComicPathsSettingIndex,
        expected: 91,
      ),
      _SlotExpectation(
        semantic: '本地图集图片排序',
        constantName: 'localAlbumImageSortSettingIndex',
        actual: localAlbumImageSortSettingIndex,
        expected: 92,
      ),
      _SlotExpectation(
        semantic: '本地库列表排序',
        constantName: 'localLibraryListSortSettingIndex',
        actual: localLibraryListSortSettingIndex,
        expected: 93,
      ),
      _SlotExpectation(
        semantic: '本地图集页仅显示图集',
        constantName: 'localLibraryAlbumOnlySettingIndex',
        actual: localLibraryAlbumOnlySettingIndex,
        expected: 94,
      ),
    ]);
  });

  group('57 计划扩展段四常量（operation_queue_notification_settings.dart）', () {
    _defineSlotTests(const <_SlotExpectation>[
      _SlotExpectation(
        semantic: '操作队列通知-计数行显示',
        constantName: 'operationQueueShowCountsSettingIndex',
        actual: operationQueueShowCountsSettingIndex,
        expected: 227,
      ),
      _SlotExpectation(
        semantic: '操作队列通知-单条文案显示',
        constantName: 'operationQueueShowSingleTextSettingIndex',
        actual: operationQueueShowSingleTextSettingIndex,
        expected: 228,
      ),
      _SlotExpectation(
        semantic: '操作队列通知-完成停留时长',
        constantName: 'operationQueueCompletedRetentionSettingIndex',
        actual: operationQueueCompletedRetentionSettingIndex,
        expected: 229,
      ),
      _SlotExpectation(
        semantic: '操作队列通知-位置偏移',
        constantName: 'operationQueueBottomOffsetSettingIndex',
        actual: operationQueueBottomOffsetSettingIndex,
        expected: 230,
      ),
    ]);
  });

  group('导入保护表 / 白名单键集（user_data_transfer.dart）', () {
    test('保护表（绝不导入、保留本机）= {22,13,90,91}（新布局索引）', () {
      expect(
        kUserDataImportProtectedSettings.keys.toSet(),
        <int>{22, 13, 90, 91},
        reason: '2026-12-30 起 AI 标签族 180/182/183 不再「保留本机」：它们改为'
            '经受保护的 commitPromptTagPatch 导入；本表只剩下载目录/强制登录/'
            '原应用下载目录/本地漫画路径四个「绝不写」的前缀槽',
      );
    });

    test('高号白名单 = 108/137 + AI 普通槽 160..179、181、184..194 + 操作队列四槽',
        () {
      final expected = <int>{
        108, 137,
        ...List<int>.generate(20, (i) => 160 + i), // 160..179（除 180）
        181, // 长期开关：随标签族提交，不在普通 patch
        ...List<int>.generate(11, (i) => 184 + i), // 184..194
        227, 228, 229, 230,
      };
      expect(kUserDataImportableHighSettings.keys.toSet(), expected);
      // 受保护标签槽 180/182/183 不得进入普通白名单（它们在受保护提交通道里）。
      for (final slot in <int>[180, 182, 183]) {
        expect(kUserDataImportableHighSettings.containsKey(slot), isFalse,
            reason: '受保护标签槽 $slot 只能经 commitPromptTagPatch 导入');
      }
      // 普通 AI patch 列表 + 181 + 既有六槽，必须恰好覆盖整个白名单。
      expect(
        <int>{
          ...kUserDataImportableAiOrdinarySlots,
          aiPromptTagsLongTermSettingIndex,
          jmDownloadImageEncodingSettingIndex,
          favoriteQueryDisplayOrderSettingIndex,
          ...<int>[227, 228, 229, 230],
        },
        expected,
        reason: '白名单与普通 patch 的 AI 槽列表不得漂移（181 单独走标签族）',
      );
    });
  });
}
